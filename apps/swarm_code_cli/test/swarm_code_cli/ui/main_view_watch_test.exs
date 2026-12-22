defmodule SwarmCodeCLI.UI.MainViewWatchTest do
  @moduledoc """
  Runs in frames, 4.6: an opened run is watched beside its conversation. Which
  watch is open when, and that the two never lock each other out of the read
  model's 512 rows: whatever arrives in whatever order, both end `:ready`.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import SwarmCodeCLI.UI.MainViewHelpers
  import SwarmCodeCLI.UI.Pass73Helpers, only: [press: 2, press!: 2, snapshot: 2]

  alias SwarmCodeCLI.UI.{Input, MainView, ReadModel, Reducer}
  alias SwarmCodeCLI.UI.DataSource.{DTO, Delivery, Delta}
  alias SwarmCodeCLI.UI.Projector.Workspace.Turns

  @esc Input.key(:escape)
  @swarm {:entry, {:run, "s"}}
  @old {:entry, {:run, "old"}}

  # ------------------------------------------------------- a small service

  # The service as the client sees it: every open watch has one ordered queue.
  # It begins with a snapshot, the newest 200 rows at the time it was asked
  # for, and goes on with what arrived since. A fresh snapshot replaces the
  # queue and the sequence goes on, as the daemon data source does it.
  defp world(runs, rows \\ []) do
    world = %{ui: open(runs), runs: runs, rows: [], wires: %{}, n: 0, asked: 0}
    watch = world.ui.watches.workspace
    wire = %{slot: :workspace, watch: watch, sent: 0, seen: 0, queue: []}
    world = put_in(world.wires[watch.watch_ref], wire)

    Enum.reduce(rows, world, fn {run_id, count}, acc ->
      Enum.reduce(1..count//1, acc, fn _, acc -> store(acc, Atom.to_string(run_id)) end)
    end)
    # The conversation's own first snapshot, with those rows in it.
    |> then(fn world -> world |> ask(watch.watch_ref) |> settle() |> Map.put(:asked, 0) end)
  end

  defp store(world, run_id) do
    n = world.n + 1
    id = "r#{String.pad_leading("#{n}", 5, "0")}"

    row =
      item(id, run_id, 0, kind: :thinking, text: id, created_sequence: n, revision: n, at: n)

    %{world | n: n, rows: [row | world.rows]}
  end

  # A row a run has just written: kept, and sent to every watch that covers it.
  defp arrive(world, run_id) do
    %{rows: [row | _]} = world = store(world, run_id)

    wires =
      Map.new(world.wires, fn {ref, wire} ->
        if covers?(wire, run_id) do
          sent = wire.sent + 1
          delta = delivery(wire, :delta, row.revision, sent, upsert(row, sent))
          {ref, %{wire | sent: sent, queue: wire.queue ++ [delta]}}
        else
          {ref, wire}
        end
      end)

    %{world | wires: wires}
  end

  defp arrive(world, run_id, count),
    do: Enum.reduce(1..count//1, world, fn _, world -> arrive(world, run_id) end)

  defp covers?(%{watch: %{scope: %{kind: :run, id: id}}}, run_id), do: id == run_id
  defp covers?(_wire, _run_id), do: true

  defp upsert(row, sequence) do
    %Delta{
      kind: :node_upsert,
      entity_id: row.id,
      run_id: row.run_id,
      conversation_id: "c",
      body: row,
      revision: row.revision,
      sequence: sequence
    }
  end

  defp delivery(wire, kind, revision, sequence, body) do
    %Delivery{
      kind: kind,
      watch_ref: wire.watch.watch_ref,
      request_id: nil,
      scope: wire.watch.scope,
      generation: wire.watch.generation,
      revision: revision,
      sequence: sequence,
      body: body
    }
  end

  defp ask(world, ref) do
    wire = Map.fetch!(world.wires, ref)

    rows =
      world.rows |> Enum.filter(&covers?(wire, &1.run_id)) |> Enum.take(200) |> Enum.reverse()

    transcript = %DTO.TranscriptWindow{items: rows}

    body =
      case wire.watch.scope do
        %{kind: :run, id: id} ->
          %DTO.RunDetailSnapshot{
            run: Enum.find(world.runs, &(&1.id == id)),
            transcript: transcript,
            through_sequence: wire.seen
          }

        _ ->
          snapshot(world.runs, %{transcript: transcript, through_sequence: wire.seen})
      end

    ready = delivery(wire, :watch_ready, world.n, nil, body)
    wire = %{wire | sent: wire.seen, queue: [ready]}
    %{world | wires: Map.put(world.wires, ref, wire), asked: world.asked + 1}
  end

  defp act(world, action) do
    {ui, effects} = Reducer.update(world.ui, action)
    Enum.reduce(effects, %{world | ui: ui}, &effect/2)
  end

  defp key(world, input) do
    {ui, effects} = press(world.ui, input)
    Enum.reduce(effects, %{world | ui: ui}, &effect/2)
  end

  defp effect({:watch, %{slot: slot} = watch}, world) when slot in [:workspace, :inspector] do
    wire = %{slot: slot, watch: watch, sent: 0, seen: 0, queue: []}
    ask(put_in(world.wires[watch.watch_ref], wire), watch.watch_ref)
  end

  defp effect({:unwatch, ref}, world), do: %{world | wires: Map.delete(world.wires, ref)}
  defp effect({:query, %{kind: {:resync_watch, ref}}}, world), do: ask(world, ref)
  defp effect(_effect, world), do: world

  # One delivery of one watch reaches the client.
  defp step(world, ref) do
    wire = Map.fetch!(world.wires, ref)
    [first | rest] = wire.queue
    seen = first.sequence || wire.seen
    world = put_in(world.wires[ref], %{wire | queue: rest, seen: seen})
    act(world, {:data, first})
  end

  defp waiting(world), do: for({ref, %{queue: [_ | _]}} <- world.wires, do: ref)

  # Everything on its way arrives, the watch `first` before the other: the
  # bound is what a loop would break.
  defp settle(world, first \\ :workspace, left \\ 3_000)
  defp settle(world, _first, 0), do: flunk("still #{inspect(status(world))} after 3000 steps")

  defp settle(world, first, left) do
    case Enum.sort_by(waiting(world), &{world.wires[&1].slot != first, &1}) do
      [] -> world
      [ref | _] -> world |> step(ref) |> settle(first, left - 1)
    end
  end

  # As `settle/2`, the watches taking turns as `picks` says.
  defp shuffle(world, []), do: settle(world)

  defp shuffle(world, [pick | picks]) do
    case waiting(world) do
      [] -> world
      refs -> world |> step(Enum.at(refs, rem(pick, length(refs)))) |> shuffle(picks)
    end
  end

  defp open_entry(world, {:entry, key}), do: act(world, {:main_view, {:open, key}})

  defp status(world), do: Map.new(world.ui.watches, fn {slot, watch} -> {slot, watch.status} end)
  defp watched(%{ui: ui}), do: watched(ui)
  defp watched(%{watches: %{inspector: %{scope: scope}}}), do: scope && {scope.kind, scope.id}
  defp held(world), do: map_size(world.ui.read_model.transcript)

  defp ids(world, run_id),
    do: for(%{run_id: ^run_id} = row <- Enum.reverse(world.rows), do: row.id)

  defp assert_settled(world) do
    assert %{workspace: :ready} = status(world)
    assert ReadModel.bounded?(world.ui.read_model)

    if watched(world), do: assert(%{inspector: :ready} = status(world))
    for {_ref, %{queue: queue}} <- world.wires, do: assert(queue == [])
    world
  end

  defp runs do
    [
      ended(run("chat", :chat, 1)),
      ended(run("old", :swarm, 2)),
      run("s", :swarm, 3)
    ]
  end

  # -------------------------------------------------- which run is watched

  describe "the opened run's own watch" do
    test "opens with the run and closes on Esc, with its rows" do
      world = world(runs(), old: 3, s: 2) |> open_entry(@swarm)
      assert watched(world) == {:run, "s"}
      assert status(world).inspector == :frozen

      world = settle(world)
      assert_settled(world)
      assert world.ui.read_model.order.inspector == ids(world, "s")

      world = key(world, @esc)
      assert world.ui.main_view == :runs and watched(world) == nil
      assert status(world).inspector == :closed
      assert map_size(world.wires) == 1
      refute Map.has_key?(world.ui.read_model.coverage, :inspector)
      assert Map.get(world.ui.read_model.order, :inspector, []) == []
      # The conversation's own rows stay.
      assert held(world) == 5
    end

    test "is another one for another run, and none for the assistant" do
      world = world(runs(), old: 1, s: 1) |> open_entry(@swarm) |> settle()
      world = world |> open_entry(@old) |> settle() |> assert_settled()
      assert watched(world) == {:run, "old"}
      assert map_size(world.wires) == 2

      world = open_entry(world, {:entry, :assistant})
      assert watched(world) == nil and map_size(world.wires) == 1
    end

    test "one entry has none" do
      world = world([run("chat", :chat, 1)])
      world = act(world, {:main_view, {:open, :assistant}})
      ui = %{world.ui | main_view: {:entry, {:run, "chat"}}}
      {next, effects} = Reducer.update(ui, {:focus, "main"})
      assert watched(next) == nil and effects == []
    end

    test "goes from the turn that writes a workflow to the workflow" do
      author = run("author", :chat, 2, title: "/create-workflow find old packages")
      flow = run("flow", :workflow, 3, parent_run_id: "author")

      world =
        world([ended(run("chat", :chat, 1)), author], author: 2)
        |> open_entry({:entry, {:run, "author"}})
        |> settle()

      assert watched(world) == {:run, "author"}

      wire = world.wires[world.ui.watches.workspace.watch_ref]

      delta = %Delta{
        kind: :run_update,
        entity_id: "flow",
        run_id: "flow",
        conversation_id: "c",
        body: flow,
        revision: 3,
        sequence: wire.seen + 1
      }

      world =
        %{world | runs: world.runs ++ [flow]}
        |> act({:data, delivery(wire, :delta, 3, wire.seen + 1, delta)})

      assert MainView.opened(world.ui).run.id == "flow"
      assert watched(world) == {:run, "flow"}
      assert world |> settle() |> assert_settled()
    end

    test "waits for the conversation, also after another one was on screen" do
      world = world(runs(), s: 2) |> open_entry(@swarm) |> settle()
      world = act(world, {:navigate, {:conversation, "d"}})
      assert watched(world) == nil

      world = act(world, :back)
      assert world.ui.main_view == @swarm
      assert %{workspace: :frozen, inspector: :closed} = status(world)
      assert watched(world) == nil

      world = settle(world)
      assert watched(world) == {:run, "s"}
      assert_settled(world)
    end

    test "gives its place to a page of details and comes back after it" do
      world = world(runs(), chat: 2, s: 2) |> open_entry(@swarm) |> settle()
      world = act(world, {:open_layer, {:run_inspector, "chat", :agents}})
      assert watched(world) == {:run, "chat"}
      world = world |> settle() |> arrive("s", 2) |> settle()
      assert watched(world) == {:run, "chat"}

      world = act(world, :close_top_layer)
      assert watched(world) == {:run, "s"}
      assert world |> settle() |> assert_settled()
      assert world.ui.main_view == @swarm
    end

    test "an error of its watch is no reason to open it again and again" do
      world = world(runs(), s: 2) |> open_entry(@swarm)
      wire = Enum.find(Map.values(world.wires), &(&1.slot == :inspector))
      error = SwarmCodeCLI.UI.DataSource.AdmissionError.new(:not_allowed)
      world = act(world, {:data, delivery(wire, :error, nil, nil, error)})
      assert status(world).inspector == :error

      {ui, effects} = Reducer.update(world.ui, {:main_view, {:move, :down}})
      assert effects == [] and watched(ui) == {:run, "s"}
    end
  end

  # -------------------------------------------------------------- the limit

  describe "two watches in one read model" do
    test "a closed run's rows leave room for the conversation's next 200" do
      # 200 of the conversation, then 450 of an old run that only its own
      # watch covers.
      model = world([run("chat", :chat, 1)], chat: 200).ui.read_model
      rows = fn run, range -> for n <- range, do: item("#{run}-#{n}", run, 0, revision: 1) end

      detail = fn rows ->
        %DTO.RunDetailSnapshot{transcript: %DTO.TranscriptWindow{items: rows}}
      end

      grown = ReadModel.snapshot(model, :inspector, detail.(rows.("old", 1..450)))
      fresh = snapshot([], %{transcript: %DTO.TranscriptWindow{items: rows.("chat", 1..200)}})
      refute ReadModel.bounded?(ReadModel.snapshot(grown, :workspace, fresh))

      model = ReadModel.release(grown, :inspector)
      assert map_size(model.transcript) == 200
      refute Map.has_key?(model.coverage, :inspector)
      refute Map.has_key?(model.snapshots, :inspector)
      assert model.order.inspector == []
      assert ReadModel.bounded?(ReadModel.snapshot(model, :workspace, fresh))
    end

    test "a row both watches cover stays, with what was streamed into it" do
      item = item("shared", "s", 0, state: :streaming, text: "one", revision: 1)
      own = item("own", "s", 0, state: :streaming, text: "one", revision: 1)
      window = &%DTO.TranscriptWindow{items: &1}

      stream = fn model, id ->
        delta = %Delta{
          kind: :stream_append,
          entity_id: id,
          channel: :text,
          attempt_id: "a",
          text: " two",
          revision: 2
        }

        {:ok, model, _, _} = ReadModel.delta(model, :inspector, delta)
        model
      end

      model =
        %ReadModel{}
        |> ReadModel.snapshot(:workspace, snapshot([], %{transcript: window.([item])}))
        |> ReadModel.snapshot(:inspector, %DTO.RunDetailSnapshot{
          transcript: window.([item, own])
        })
        |> stream.("shared")
        |> stream.("own")
        |> ReadModel.release(:inspector)

      assert ReadModel.transcript_item(model, "shared").text == "one two"
      assert ReadModel.transcript_item(model, "own") == nil
      assert Map.keys(model.chunks.entries) == [{"shared", :text, "a"}]
      # Nothing to let go is nothing.
      assert ReadModel.release(model, :inspector) == model
    end

    test "an opened live swarm that writes 400 rows ends with both watches ready" do
      for first <- [:workspace, :inspector], start <- [first, other(first)] do
        world =
          world(runs(), old: 250, s: 10)
          |> open_entry(@swarm)
          |> settle(start)
          |> arrive("s", 400)
          |> settle(first)
          |> assert_settled()

        assert watched(world) == {:run, "s"}
        # The newest rows of the run are there.
        newest = world |> ids("s") |> Enum.take(-100)
        assert Enum.all?(newest, &Map.has_key?(world.ui.read_model.transcript, &1))
      end
    end

    test "an old swarm opens beside a conversation that has grown to 450 rows" do
      for first <- [:workspace, :inspector] do
        world =
          world(runs(), old: 200, s: 200)
          |> arrive("s", 250)
          |> settle()

        assert held(world) == 450

        world = world |> open_entry(@old) |> settle(first) |> assert_settled()
        assert watched(world) == {:run, "old"}
        assert Enum.all?(ids(world, "old"), &Map.has_key?(world.ui.read_model.transcript, &1))
      end
    end

    test "a row that finds the table full closes the run's watch until the conversation is fresh" do
      for slot <- [:workspace, :inspector] do
        world = world(runs(), s: 200) |> open_entry(@swarm) |> settle() |> arrive("s", 320)
        refs = Map.new(world.wires, fn {ref, wire} -> {wire.slot, ref} end)
        # The other watch has all it was sent, so this one's next row is refused.
        world = Enum.reduce(1..311, world, fn _, world -> step(world, refs[other(slot)]) end)
        world = Enum.reduce(1..312, world, fn _, world -> step(world, refs[slot]) end)
        assert held(world) == 512
        assert %{workspace: :ready, inspector: :ready} = status(world)

        world = step(world, refs[slot])
        assert %{workspace: :resyncing, inspector: :closed} = status(world)
        assert map_size(world.wires) == 1 and world.asked == 2

        world = world |> settle() |> assert_settled()
        assert watched(world) == {:run, "s"} and world.asked == 3
      end
    end

    test "a page of details that finds no room waits for the conversation" do
      for first <- [:workspace, :inspector] do
        world =
          world(runs(), chat: 200, s: 200)
          |> open_entry(@swarm)
          |> settle()
          |> arrive("s", 300)
          |> settle()
          |> act({:open_layer, {:run_inspector, "chat", :agents}})

        ref = world.ui.watches.inspector.watch_ref
        world = step(world, ref)
        assert %{workspace: :resyncing, inspector: :resyncing} = status(world)
        assert waiting(world) == [world.ui.watches.workspace.watch_ref]

        world = world |> settle(first) |> assert_settled()
        assert watched(world) == {:run, "chat"}
        assert world.ui.read_model.order.inspector == ids(world, "chat")
      end
    end

    test "a page of details over an opened swarm is no dead end either" do
      for first <- [:workspace, :inspector] do
        world =
          world(runs(), chat: 200, old: 200, s: 200)
          |> open_entry(@swarm)
          |> settle()
          |> act({:open_layer, {:run_inspector, "chat", :agents}})
          |> arrive("s", 400)
          |> settle(first)
          |> assert_settled()

        assert watched(world) == {:run, "chat"}
        assert world.ui.read_model.order.inspector == ids(world, "chat")

        world = world |> act(:close_top_layer) |> settle(first) |> assert_settled()
        assert watched(world) == {:run, "s"}
      end
    end

    test "what a closed page of details left behind does not lock the conversation out" do
      world =
        world([run("chat", :chat, 1), ended(run("old", :chat, 2))], old: 200, chat: 200)
        |> act({:open_layer, {:run_inspector, "old", :agents}})
        |> settle()
        |> act(:close_top_layer)
        |> arrive("chat", 400)
        |> settle()

      assert_settled(world)
    end

    property "whatever arrives in whatever order, every watch ends ready" do
      steps =
        list_of(
          frequency([
            {4, tuple({constant(:arrive), member_of(["s", "s", "chat"]), integer(1..180)})},
            {3, tuple({constant(:deliver), list_of(integer(0..5), max_length: 40)})},
            {2, tuple({constant(:open), member_of([@swarm, @old, {:entry, :assistant}])})},
            {1, constant(:back)},
            {2, tuple({constant(:page), member_of(["chat", "old"])})},
            {1, constant(:close)},
            {1, constant(:away)}
          ]),
          min_length: 4,
          max_length: 14
        )

      check all(steps <- steps, order <- list_of(integer(0..5), max_length: 60), max_runs: 60) do
        world =
          Enum.reduce(steps, world(runs(), chat: 210, old: 210, s: 60), fn
            {:arrive, run, count}, world -> arrive(world, run, count)
            {:deliver, picks}, world -> deliver_some(world, picks)
            {:open, entry}, world -> open_entry(world, entry)
            :back, world -> key(world, @esc)
            {:page, run}, world -> act(world, {:open_layer, {:run_inspector, run, :agents}})
            :close, world -> act(world, :close_top_layer)
            :away, world -> world |> act({:navigate, {:conversation, "d"}}) |> act(:back)
          end)

        rows = world.n
        world = world |> shuffle(order) |> assert_settled()
        # Every fresh snapshot is paid for by rows that arrived: no loop.
        assert world.asked <= 4 * length(steps) + 8 + div(rows, 50)

        wanted =
          case MainView.opened(world.ui) do
            %{key: {:run, id}} -> {:run, id}
            _ -> nil
          end

        if world.ui.layers == [], do: assert(watched(world) == wanted)
      end
    end
  end

  defp other(:workspace), do: :inspector
  defp other(:inspector), do: :workspace

  defp deliver_some(world, picks) do
    Enum.reduce_while(picks, world, fn pick, world ->
      case waiting(world) do
        [] -> {:halt, world}
        refs -> {:cont, step(world, Enum.at(refs, rem(pick, length(refs))))}
      end
    end)
  end

  # --------------------------------------------------------- the reading order

  describe "the rows of both watches" do
    test "are in time order where they overlap" do
      # 200 newest of all runs: 50 of the swarm's 200 newest among them.
      world = world(runs(), chat: 5, s: 300, chat: 150) |> open_entry(@swarm)
      assert length(ids_shown(world.ui)) == 50

      world = settle(world)
      assert ids_shown(world.ui) == world |> ids("s") |> Enum.take(-200)

      # In every other view it is the conversation's order.
      runs = %{world.ui | main_view: :runs}
      assert Turns.order(runs) == Turns.order(put_in(runs.read_model.order[:inspector], []))
    end

    test "rows older than the run's own 200 come first" do
      world = world(runs(), s: 200) |> open_entry(@swarm) |> settle()
      # The conversation keeps what the run's fresh snapshot no longer has.
      world = world |> arrive("s", 20) |> settle(:workspace)
      ref = world.ui.watches.inspector.watch_ref
      world = world |> ask(ref) |> then(&put_in(&1.ui.watches.inspector.status, :resyncing))
      world = settle(world)
      assert length(world.ui.read_model.order.inspector) == 200
      assert ids_shown(world.ui) == ids(world, "s")
    end

    # Each watch joins the chunks that wait in its own queue, so the same words
    # arrive cut in two ways.
    test "words streamed to both watches stand once" do
      world = world(runs(), s: 1) |> open_entry(@swarm) |> settle()
      %{workspace: main, inspector: own} = world.ui.watches
      id = List.last(ids(world, "s"))

      chunk = fn ui, slot, revision, text ->
        watch = ui.watches[slot]
        sequence = watch.sequence + 1

        delta = %Delta{
          kind: :stream_append,
          entity_id: id,
          run_id: "s",
          conversation_id: "c",
          channel: :text,
          attempt_id: "a",
          text: text,
          revision: revision,
          sequence: sequence
        }

        {ui, []} =
          Reducer.update(
            ui,
            {:data, delivery(%{watch: watch}, :delta, revision, sequence, delta)}
          )

        ui
      end

      ui =
        world.ui
        |> chunk.(:workspace, 10, " one")
        |> chunk.(:inspector, 11, " one two")
        |> chunk.(:workspace, 11, " two")
        |> chunk.(:inspector, 12, " three")
        |> chunk.(:workspace, 12, " three")

      assert ReadModel.transcript_item(ui.read_model, id).text == id <> " one two three"
      assert %{status: :ready, sequence: 3} = ui.watches.workspace
      assert %{status: :ready, sequence: 2} = ui.watches.inspector
      assert main.watch_ref == ui.watches.workspace.watch_ref
      assert own.watch_ref == ui.watches.inspector.watch_ref
    end

    test "a row the run's watch brought first is the conversation's too" do
      world = world(runs(), s: 1) |> open_entry(@swarm) |> settle()
      row = item("new", "s", 0, revision: 9, created_sequence: 9, text: "newest")
      model = world.ui.read_model
      upsert = &upsert(%{row | revision: &1, text: &2}, 1)

      {:ok, model, ["new"], []} = ReadModel.delta(model, :inspector, upsert.(9, "newest"))
      {:ok, model, ["new"], []} = ReadModel.delta(model, :workspace, upsert.(8, "older"))
      assert List.last(model.order.workspace) == "new"
      assert model.transcript["new"].text == "newest"
      # What the slot has already it does not take twice.
      assert {:ok, ^model, [], []} = ReadModel.delta(model, :workspace, upsert.(8, "older"))
      assert Map.has_key?(ReadModel.release(model, :inspector).transcript, "new")
    end

    test "rows of a run that is no longer the opened one are left out" do
      world = world(runs(), old: 3, chat: 200, s: 3) |> open_entry(@old) |> settle()
      assert ids_shown(world.ui) == ids(world, "old")

      # The next watch is open and its rows are still to come.
      world = open_entry(world, @swarm)
      assert ids_shown(world.ui) == ids(world, "s")
      assert Turns.order(world.ui) == Enum.uniq(Turns.order(world.ui))
    end

    defp ids_shown(ui), do: Turns.view_order(ui)
  end

  test "the wheel's keys still answer while the run's rows are loading" do
    world = world(runs(), s: 1) |> open_entry(@swarm)
    assert press!(world.ui, Input.key(:page_down)).main_view == @swarm
  end
end
