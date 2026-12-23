defmodule SwarmCodeCLI.UI.MainViewResearchTest do
  @moduledoc """
  Runs in frames, stage 8: a deep research, which has no run in the
  conversation, as an entry of it. Which conversation lists it, what its frame
  says, and what every key does while it is the selected one. That a research
  of another chat changes nothing beside one entry is held by the "one entry"
  tests of the other files.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers, only: [screen: 1]
  import SwarmCodeCLI.UI.MainViewHelpers
  import SwarmCodeCLI.UI.Pass73Helpers, except: [run: 2, run: 3]

  alias SwarmCodeCLI.UI.{Composer, Input, Keymap, Library, MainView, Motion, Reducer}
  alias SwarmCodeCLI.UI.{Projector, SafeText, SessionRuntime, Size, Switcher, Width}
  alias SwarmCodeCLI.UI.DataSource.DTO
  alias SwarmCodeCLI.UI.Projector.{AllRuns, Panel, PanelOrder, Status, Support}

  @mine {:research, "7"}
  @enter Input.key(:enter)
  @esc Input.key(:escape)

  defp update(state, action), do: Reducer.update(state, action)
  defp update!(state, action), do: elem(update(state, action), 0)
  defp keys(state), do: Enum.map(MainView.entries(state), & &1.key)
  defp entry(state), do: Enum.find(MainView.entries(state), &(&1.key == @mine))
  defp row_text(block), do: Enum.map_join(block.spans, &SafeText.value(&1.text))

  # The assistant at work, with the research "7" started from its chat.
  defp mine(fields \\ [], opts \\ []) do
    [run("a", :chat, 1, title: "review the checkout code", started_at: now() - 60_000)]
    |> open([rows: 45] ++ opts)
    |> Map.merge(%{now: now(), panel_mode: :full})
    |> tier(glyph_tier: :rich, color_mode: :truecolor)
    |> put_researches([research("7", fields)], ["7"])
  end

  defp tier(state, caps), do: %{state | capabilities: struct!(state.capabilities, caps)}

  # The research under the cursor of All runs.
  defp chosen(state), do: %{state | main_view: :runs, runs_cursor: @mine}

  # What the frame is made of, and where.
  defp regions(state) do
    {scene, _targets} = Projector.project(state)
    Enum.map(scene.regions, &{&1.role, &1.rect})
  end

  describe "a conversation lists" do
    test "the researches it started, and those of other chats beside two entries" do
      chat = run("chat", :chat, 1)
      facts = [research("9"), research("8"), research("7")]

      # Newest first from the service, by start here.
      assert keys(put_researches(open([chat]), facts)) == [:assistant]
      assert keys(put_researches(open([chat]), facts, ["8"])) == [:assistant | ids(~w(7 8 9))]
      assert keys(put_researches(open([]), facts, ["8"])) == ids(~w(8))

      two = open([chat, run("swarm", :swarm, 2)])
      assert keys(put_researches(two, facts)) == [:assistant, {:run, "swarm"} | ids(~w(7 8 9))]

      # One started from another conversation of this session is that one's.
      state = %{put_researches(open([chat]), facts) | own_researches: %{"8" => "other"}}
      assert keys(state) == [:assistant]
      # No conversation, no entries.
      assert keys(%{put_researches(two, facts) | destination: {:run, "chat"}}) == []
    end

    test "them after the runs of their group, and one that ended still" do
      runs = [
        run("s1", :swarm, 2),
        ended(run("chat", :chat, 1)),
        ended(run("s2", :swarm, 3), :done, 9_000)
      ]

      facts = [
        research("9", state: :queued, started_at: nil),
        research("8", state: :done, finished_at: 30_000),
        research("7", state: :failed, finished_at: 40_000)
      ]

      state = put_researches(open(runs), facts)

      assert keys(state) ==
               [:assistant, {:run, "s1"}, {:research, "9"}, {:run, "s2"}] ++ ids(~w(7 8))

      # Their place by start, whatever became of them.
      assert Enum.map(MainView.entries(state), & &1.name) ==
               ["Assistant", "Swarm 1", "Research 3", "Swarm 2", "Research 1", "Research 2"]
    end

    defp ids(ids), do: Enum.map(ids, &{:research, &1})
  end

  describe "started from this conversation" do
    # As a user does it: the page, the form, the question, Start.
    defp start(state) do
      {state, [{:query, page}]} = update(state, {:open_layer, {:library, :research}})
      body = %DTO.LibrarySnapshot{feature: :research, request_id: page.request_id}
      {state, []} = Library.response(state, page, body)
      state = update!(state, {:open_layer, {:research_form, "research-form"}})

      {state, effects} = state |> type("offline markdown editors") |> update(:research_start)

      assert [%{kind: {:feature_command, :research, :start, nil, _}} = request] =
               requests(effects)

      {state, request}
    end

    test "it is this conversation's from the service's answer on" do
      {state, request} = start(open([run("a", :chat, 1)]))
      assert state.own_researches == %{}

      # The run it has in its hidden conversation comes first.
      {state, _} = outcome(state, request, :accepted, ["hidden-run", "7"])
      assert state.own_researches == %{"7" => "c"}
      assert keys(state) == [:assistant]

      state = %{state | read_model: %{state.read_model | researches: [research("7")]}}
      assert keys(state) == [:assistant, @mine]

      # Another conversation does not have it, and coming back finds it again.
      other = update!(state, {:navigate, {:conversation, "d"}})
      assert other.own_researches == %{"7" => "c"}
    end

    test "one that is refused is nobody's, the new one of a Retry is" do
      {state, request} = start(open([run("a", :chat, 1)]))
      assert elem(outcome(state, request, :rejected, []), 0).own_researches == %{}

      for {action, own} <- [retry: %{"8" => "c"}, pin: %{}, stop: %{}] do
        request = %{request | kind: {:feature_command, :research, action, "7", %{}}}
        asked = %{state | requests: %{request.request_id => request}}
        assert elem(outcome(asked, request, :accepted, ["8"]), 0).own_researches == own
      end
    end

    test "the chat stays on screen and the panel lists both" do
      state = mine()
      assert MainView.of(state) == {:entry, :assistant}

      rows = screen(state)
      assert hd(rows) =~ "All runs ›  ✳ Assistant"
      assert Enum.any?(rows, &(&1 =~ ~r/─ ✳ Assistant ─.*working  1m 00s/))
      assert Enum.any?(rows, &(&1 =~ ~r/─ ⌕ Research ─.*working  2m 00s/))
      assert Enum.any?(rows, &(&1 =~ "2 working"))
    end

    test "nor does it take a lone run off the screen, but All runs without any" do
      swarm = put_researches(open([run("s", :swarm, 1)]), [research("7")], ["7"])
      assert MainView.of(swarm) == {:entry, {:run, "s"}}
      assert MainView.of(press!(swarm, @esc)) == :runs

      two = open([run("s", :swarm, 1), run("t", :swarm, 2)])
      assert MainView.of(put_researches(two, [research("7")], ["7"])) == :runs

      facts = [research("8"), research("7")]
      state = put_researches(open([], rows: 45), facts, ["7", "8"])
      assert MainView.of(state) == :runs
      assert Support.run(state) == nil
    end

    test "the panel stands also while there is no run to look at" do
      alone = put_researches(open([], rows: 45), [research("8"), research("7")], ["7", "8"])

      for state <- [%{alone | now: now(), panel_mode: :full}, chosen(mine())] do
        assert MainView.current(state).run == nil
        assert {:inspector, %{x: x}} = List.keyfind(regions(state), :inspector, 0)
        side = Enum.map(screen(state), &String.slice(&1, x..-1//1))
        assert Enum.any?(side, &(&1 =~ "⌕ Research"))
      end
    end

    test "opening the conversation again shows its chat" do
      state = %{mine() | main_view: :runs, main_view_for: nil}
      assert update!(state, {:terminal_focus, :lost, 0}).main_view == :stream
    end

    # Before the conversation's own snapshot is back, only its researches are
    # known, which come with the project's.
    test "leaving it and coming back selects none of them" do
      runs = [run("a", :chat, 1), run("one", :swarm, 2), run("two", :swarm, 3)]
      facts = [research("8"), research("7")]
      state = put_researches(open(runs), facts, ["7", "8"])
      state = %{state | main_view: :runs, main_view_for: "c", runs_cursor: {:run, "two"}}

      {away, _} =
        state
        |> update!({:navigate, {:conversation, "d"}})
        |> watch_ready([], %{conversation_id: "d"})

      back = update!(away, :back)
      assert back.runs_cursor == {:run, "two"}
      assert elem(watch_ready(back, runs), 0).runs_cursor == {:run, "two"}

      # Opened afresh, its first entry is the selected one.
      fresh = update!(away, {:navigate, {:conversation, "c"}})
      assert fresh.runs_cursor == nil
      assert elem(watch_ready(fresh, runs), 0).runs_cursor == :assistant
    end
  end

  describe "the frame" do
    # Without its edges, and the title's words.
    defp frame(state, width) do
      %{rows: rows} = drawn(state, width)
      [title | rest] = rows
      {title, rest |> Enum.drop(-1) |> Enum.map(&inside/1)}
    end

    defp inside(row), do: row |> String.slice(2..-3//1) |> String.trim_trailing()

    defp drawn(state, width) do
      {_key, height, draw} =
        state |> AllRuns.blocks(width) |> Enum.find(&(elem(&1, 0) == @mine))

      rows = Enum.map(draw.(), &row_text/1)
      assert length(rows) == height
      policy = state.capabilities.ambiguous_width
      for row <- rows, do: assert(Width.cells(row, policy) == width - 1)
      %{rows: rows}
    end

    defp side(state) do
      state = %{state | panel_mode: :full}
      rows = for {block, _, _} <- Panel.plan(state, 46, 43), do: row_text(block)
      [title | rest] = Enum.drop_while(rows, &(not (&1 =~ "⌕ Research")))
      {title, rest |> Enum.take_while(&(not (&1 =~ "╰"))) |> Enum.map(&inside/1)}
    end

    test "says the round, who has reported and no tool calls, wide and narrow" do
      {title, [bar, now]} = frame(mine(), 122)

      assert title =~
               ~r/^╭─ ⌕ Research  which markdown editors work offline ─+ working  2m 00s ─╮$/u

      assert now == "● 5 of 9 agents reported"
      assert [pieces, "round 2 of 3"] = String.split(bar, "  ", trim: true)
      assert length(String.split(pieces, " ")) == 9

      {title, [bar, now]} = frame(mine(), 46)
      assert title =~ ~r/^╭─ ⌕ Research  which .*working  2m 00s ─╮$/u
      assert now == "● 5 of 9 agents reported"
      assert bar =~ ~r/round 2 of 3$/

      {title, [question, bar, now]} = side(mine())
      assert title =~ ~r/^╭─ ⌕ Research ─+ working  2m 00s ─╮$/u
      assert question == "which markdown editors work offline"
      assert bar =~ ~r/  round 2 of 3$/
      assert now == "● 5 of 9 agents reported"
    end

    test "has a piece per agent of the round, the ones that reported first" do
      states = fn fields ->
        state = mine(fields)

        for %{state: part, role: :run_research_frame} <- MainView.parts(state, entry(state)),
            do: part
      end

      assert states.([]) == List.duplicate(:ended, 5) ++ List.duplicate(:live, 4)
      assert states.(planned: 0, reported: 0) == [:live]
      assert states.(state: :queued, planned: 0, reported: 0) == [:live]
      assert states.(state: :reporting, planned: 3, reported: 2) == [:ended, :ended, :ended]
      assert states.(state: :reporting, planned: 0, reported: 0) == [:ended]
      assert states.(state: :done, planned: 2, reported: 2) == [:ended, :ended]
      assert states.(state: :failed, planned: 3, reported: 1) == [:ended, :fail, :fail]
      # More answers than were asked for are no more pieces.
      assert states.(planned: 2, reported: 3) == [:ended, :ended]
    end

    test "says what it does before the plan, while it writes and once it is done" do
      said = fn fields ->
        {title, [bar | now]} = frame(mine(fields), 122)
        count = with [_pieces, count] <- String.split(bar, "  ", trim: true), do: count
        [_, right] = Regex.run(~r/─ ([^─]+) ─╮$/u, title)
        {right, count, now}
      end

      none = [planned: 0, reported: 0]
      planning = said.([round: 1] ++ none)
      assert planning == {"working  2m 00s", "round 1 of 3", ["● planning"]}

      # Nothing to count and no time before it has begun.
      queued = said.([state: :queued, round: 0, started_at: nil] ++ none)
      assert {"working", [_pieces], ["● queued"]} = queued

      assert said.(state: :reporting, round: 3, reported: 9) ==
               {"working  2m 00s", "round 3 of 3", ["● writing report"]}

      ended = [finished_at: now() - 20_000]

      assert said.([state: :done, round: 3, reported: 9] ++ ended) ==
               {"✓ done  1m 40s", "round 3 of 3", ["report ready"]}

      assert {"✗ failed  1m 40s", "round 2 of 3", []} = said.([state: :failed] ++ ended)
      assert {"stopped  1m 40s", "round 2 of 3", []} = said.([state: :stopped] ++ ended)
      assert {_, _, ["● 1 of 1 agent reported"]} = said.(planned: 1, reported: 1)
    end

    test "stays inside every screen in every state and tier" do
      long = String.duplicate("比較 three long words ", 9)

      for state <- [:queued, :running, :reporting, :done, :failed, :stopped],
          caps <- [[], [glyph_tier: :measured], [ascii?: true, color_mode: :monochrome]],
          {columns, rows} <- [{170, 45}, {120, 30}, {80, 24}] do
        shown = [state: state, title: long] |> mine() |> chosen() |> tier(caps)
        shown = update!(shown, {:resize, %Size{columns: columns, rows: rows}})
        assert length(screen(shown)) == rows
        for width <- [40, 46, 60, 122], do: drawn(shown, width)
      end
    end
  end

  describe "selected" do
    test "it has no run, so nothing of another run's is on offer" do
      state = chosen(mine())
      assert MainView.current(state).key == @mine
      assert Support.run(state) == nil
      assert MainView.agents(state, entry(state)) == []
      assert MainView.stop_target(state) == nil and MainView.stoppable(state) == nil

      table = elem(SwarmCodeCLI.UI.Projector.project(state), 1)
      refute Enum.any?(Map.values(table), &match?({:intent, {:run_control, _, _}}, &1))

      # With the assistant selected they are there.
      table = elem(SwarmCodeCLI.UI.Projector.project(%{state | runs_cursor: :assistant}), 1)
      assert Enum.any?(Map.values(table), &match?({:intent, {:run_control, _, "a"}}, &1))
    end

    test "everything that shows the run on screen stands without one" do
      state = chosen(mine())

      for tab <- [:agents, :timeline, :changes],
          do: assert([_ | _] = screen(update!(state, {:set_tab, tab})))

      for kind <- [:run_palette, :runs_dashboard] do
        opened = update!(state, {:open_layer, {kind, "layer"}})
        assert [{^kind, _}] = opened.layers
        assert [_ | _] = screen(opened)
      end

      for key <- ["p", "f"], do: assert([_ | _] = state |> press!(ctrl(key)) |> screen())
      assert [_ | _] = state |> update!({:resize, %Size{columns: 100, rows: 30}}) |> screen()
      assert %{run: %{id: nil}} = SwarmCodeCLI.Companion.View.build(state, state.now)
    end

    test "the one-row strip and the rows under it stay as they were" do
      other = run("other", :swarm, 9, conversation_id: "d", title: "work of another chat")

      for columns <- [80, 100, 119, 120], others <- [[], [other]] do
        state = mine([], columns: columns)
        # The assistant has ended, and the user goes to the research below it.
        runs = [ended(state.read_model.runs["a"]) | others]
        before = state |> put_runs(runs) |> press!(@esc)
        assert MainView.current(before).key == :assistant
        later = press!(before, Input.key(:down))
        assert MainView.current(later).key == @mine

        assert regions(later) == regions(before)
        # The strip has the run of this conversation, marked as such.
        strip = &Enum.at(screen(&1), 1)
        assert strip.(later) == strip.(before)
        if columns < 120, do: assert(strip.(later) =~ "▌✳ review the checkout")
      end
    end

    test "the palette still lists the agents of its ended runs" do
      agents = [
        agent("a", "a", 1, role: :assistant, depth: 0),
        agent("one", "s", 2),
        agent("two", "s", 3)
      ]

      state =
        [ended(run("a", :chat, 1)), ended(run("s", :swarm, 2))]
        |> open(agents: agents)
        |> put_researches([research("7")], ["7"])

      listed = fn cursor ->
        entries = Switcher.catalogue(%{state | main_view: :runs, runs_cursor: cursor})
        Enum.sort(for %{id: "agent:" <> id} <- entries, do: id)
      end

      assert listed.(:assistant) == ["a:a", "s:one", "s:two"]
      assert listed.(@mine) == listed.(:assistant)
    end

    test "Enter opens the Deep Research page and leaves the view" do
      opened = press!(chosen(mine()), @enter)
      assert [{:library, :research}] = opened.layers
      assert %{main_view: :runs, runs_cursor: @mine} = opened
      assert %{main_view: :runs, runs_cursor: @mine} = update!(opened, :close_top_layer)

      # From the side list too, beside the chat.
      state = mine() |> press!(ctrl("g")) |> press!(Input.key(:down))
      assert MainView.side?(state) and MainView.current(state).key == @mine
      assert [{:library, :research}] = press!(state, @enter).layers

      # And by its place in the list.
      assert [{:library, :research}] =
               press!(mine(), Input.text_fragment(:press, "2", [:alt])).layers
    end

    test "Ctrl-C stops nothing and arms the quit, Esc arms the rewind list" do
      state = chosen(mine())
      {next, effects} = press(state, ctrl("c"))
      assert requests(effects) == [] and next.quit_armed != nil

      # The assistant works: Esc has nothing to go back to and stops nothing.
      {next, effects} = press(state, @esc)
      assert requests(effects) == [] and next.last_escape_at == nil

      # Only the research is live, and it is no turn of this conversation.
      idle = update_in(state.read_model.runs["a"], &ended/1)
      {next, effects} = press(idle, @esc)
      assert requests(effects) == [] and next.last_escape_at != nil
    end

    test "a message goes to the assistant, and opens it" do
      state = chosen(mine())
      assert %{to: :assistant, name: "Assistant", hint: hint} = MainView.target(state)
      assert hint == "Research takes no messages. This goes to the assistant."

      typed = type(state, "hello")
      assert Composer.addressee(typed).key == :assistant
      send = {:intent, {:dispatch, :send, "hello", :main, []}}
      {:ok, action} = Keymap.resolve(@enter, typed, %{"send" => send})
      {next, effects} = update(typed, action)
      assert [%{kind: {:dispatch, :send, "hello", :main, []}}] = requests(effects)
      assert next.main_view == {:entry, :assistant}
    end

    test "the footer offers to open it and to stop nothing" do
      hints = Status.composer_hints(chosen(mine()))
      assert Enum.map(hints, &elem(&1, 1)) == ["choose run", "open", "mode", "keys"]
      last = mine() |> chosen() |> screen() |> List.last()
      assert last =~ "Enter open" and not (last =~ "stop")
    end

    test "g t and g T pass over it, also when there is nothing else" do
      state = chosen(mine())
      assert update!(state, {:run_tab, :next}).main_view == {:entry, :assistant}
      assert update!(state, {:run_tab, :previous}).main_view == {:entry, :assistant}

      alone = put_researches(open([]), [research("8"), research("7")], ["7", "8"])
      stepped = update!(alone, {:run_tab, :next})
      assert %{main_view: :runs, runs_cursor: @mine} = stepped
      assert update!(stepped, {:run_tab, :next}) == stepped
    end

    test "it is a row of the panel that no hint letter opens" do
      state = %{chosen(mine()) | panel_mode: :full}
      assert PanelOrder.entries(state) == PanelOrder.entries(%{state | runs_cursor: :assistant})
      refute Enum.any?(PanelOrder.entries(state), &(inspect(&1) =~ "research"))
    end
  end

  describe "it is no run of the session" do
    test "for the quit question" do
      state = mine()
      assert Reducer.live_run_count(state) == 1
      idle = update_in(state.read_model.runs["a"], &ended/1)
      assert Reducer.live_run_count(idle) == 0

      # What the service counts is what a quit stops, the research's own run too.
      model = %{idle.read_model | elsewhere: %DTO.Elsewhere{total: 1, live: 1}}
      assert Reducer.live_run_count(%{idle | read_model: model}) == 1
    end

    test "but its light and its time move while it works" do
      idle = update_in(mine().read_model.runs["a"], &ended/1)
      assert SessionRuntime.time_dependent?(idle) and Motion.light?(idle)
      assert SessionRuntime.clock_ms(idle) == Motion.step_ms()

      for state <- [:queued, :running, :reporting, :done, :failed, :stopped] do
        only = put_researches(idle, [research("7", state: state)], ["7"])
        live? = state in [:queued, :running, :reporting]
        assert SessionRuntime.time_dependent?(only) == live?
        assert Motion.light?(only) == live?
      end

      refute SessionRuntime.time_dependent?(put_researches(idle, []))
    end
  end
end
