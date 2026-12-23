defmodule SwarmCodeCLI.UI.MainViewSendTest do
  @moduledoc """
  Runs in frames, stage 6: a message goes to the run on screen. Enter is
  resolved with the targets the projector drew, as the session does, and every
  request is the one the wire carries.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers, only: [screen: 1, screen_text: 1]
  import SwarmCodeCLI.UI.MainViewHelpers
  import SwarmCodeCLI.UI.Pass73Helpers, except: [run: 2, run: 3, send: 1]

  alias SwarmCodeCLI.Test.Cli020State

  alias SwarmCodeCLI.UI.{
    Composer,
    Input,
    Keymap,
    Layout,
    MainView,
    Projector,
    Reducer,
    SafeText,
    Scroll,
    Width
  }

  alias SwarmCodeCLI.UI.DataSource.{Daemon.Codec, Delivery, Delta, DTO}
  alias SwarmCodeCLI.UI.Projector.Status
  alias SwarmCodeCLI.UI.Reducer.PathCompletion

  @enter Input.key(:enter)
  @swarm {:run, "s"}
  @still "Still sending the last message; one moment."

  # An ended chat turn, a live swarm of a lead and two agents, an ended swarm.
  defp many(opts \\ []) do
    runs = [
      ended(run("chat", :chat, 1)),
      run("s", :swarm, 2),
      ended(run("old", :swarm, 3))
    ]

    agents = [
      agent("lead", "s", 2, role: :lead, depth: 0),
      agent("reader", "s", 3),
      agent("writer", "s", 4)
    ]

    [agents: agents]
    |> Keyword.merge(opts)
    |> then(&open(Keyword.get(opts, :runs, runs), Keyword.delete(&1, :runs)))
    |> Map.merge(%{main_view: :runs, runs_cursor: @swarm})
  end

  defp author(id, n, fields \\ []),
    do: run(id, :chat, n, [title: "/create-workflow check the links"] ++ fields)

  defp root(run), do: agent("root-" <> run, run, 1, role: :assistant, depth: 0)
  defp view(state, main_view), do: %{state | main_view: main_view}
  defp notice(state), do: with({:command_feedback, text} <- state.notice, do: text)
  defp kinds(effects), do: Enum.map(requests(effects), & &1.kind)

  # Enter, with the targets of the frame on screen.
  defp enter(state) do
    {_scene, table} = Projector.project(state)

    case Keymap.resolve(@enter, state, table) do
      {:ok, action} -> Reducer.update(state, action)
      :ignore -> {state, []}
    end
  end

  # The first row of the input line, without its gutter.
  defp input_line(state) do
    %{x: x, y: y} = Layout.for_state(state).rects.composer
    state |> screen() |> Enum.at(y) |> String.slice((x + 3)..-1//1)
  end

  # What the service sends about a message it took: on the conversation's watch.
  defp deliver(state, kind, body, run_id) do
    watch = state.watches.workspace

    delta = %Delta{
      kind: kind,
      entity_id: body.id,
      run_id: run_id,
      conversation_id: "c",
      body: body,
      revision: watch.sequence + 1,
      sequence: watch.sequence + 1
    }

    delivery = %Delivery{
      kind: :delta,
      watch_ref: watch.watch_ref,
      request_id: nil,
      scope: watch.scope,
      generation: watch.generation,
      revision: watch.sequence + 1,
      sequence: watch.sequence + 1,
      body: delta
    }

    elem(Reducer.update(state, {:data, delivery}), 0)
  end

  # The first answer of the opened run's own watch: its newest rows.
  defp run_snapshot(state, rows) do
    watch = state.watches.inspector
    assert %{status: :frozen, scope: %{kind: :run, id: id}} = watch

    delivery = %Delivery{
      kind: :watch_ready,
      watch_ref: watch.watch_ref,
      request_id: nil,
      scope: watch.scope,
      generation: watch.generation,
      revision: 1,
      sequence: nil,
      body: %DTO.RunDetailSnapshot{
        run: state.read_model.runs[id],
        transcript: %DTO.TranscriptWindow{items: rows}
      }
    }

    elem(Reducer.update(state, {:data, delivery}), 0)
  end

  # An approval card of `run`, open over the composer.
  defp card(state, run) do
    ask = %DTO.PendingInteraction{
      id: "ask",
      run_id: run,
      node_id: "reader",
      conversation_id: state.read_model.runs[run].conversation_id,
      kind: :approval,
      expected_revision: 1,
      allowed_actions: [:approve, :deny]
    }

    state = put_in(state.read_model.interactions["ask"], ask)
    %{state | layers: [{:approval, "ask"}]}
  end

  defp user_row(id, run, text),
    do: %{
      item(id, run, 0, role: :user, text: text, target_kind: :steer, target_id: run)
      | at: 1
    }

  describe "Enter on a swarm" do
    test "sends its lead the message, opens the swarm and shows the row" do
      state = type(many(), "also compare the licences")
      assert input_line(state) == "Swarm 1  also compare the licences"

      {state, effects} = enter(state)
      assert [request] = requests(effects)
      assert request.kind == {:steer, "s", "lead", "also compare the licences", []}
      assert %{main_view: {:entry, @swarm}, runs_side?: false} = state

      {state, _} = outcome(state, request, :accepted, ["s"])
      assert text(state) == ""

      state = deliver(state, :node_upsert, user_row("u", "s", "also compare the licences"), "s")
      assert screen_text(state) =~ "also compare the licences"
      assert screen_text(state) =~ "→ Swarm 1"
      refute screen_text(state) =~ "steered to"
      refute screen_text(state) =~ "to the running turn"
    end

    # More than a screen of what the lead did before the message.
    defp lead_rows do
      for n <- 1..60,
          do: words("l#{n}", "s", "lead", 200 - n, "Step #{n}.", created_sequence: n)
    end

    # The message sent and taken; the swarm it opened holds `rows` of its lead.
    defp sent(text, rows) do
      {state, effects} = many() |> put_items(rows) |> paste(text) |> enter()
      assert [%{kind: {:steer, "s", "lead", ^text, []}} = request] = requests(effects)
      {state, _} = outcome(state, request, :accepted, ["s"])
      assert text(state) == ""
      state
    end

    # The service keeps 8 KB of a message.
    defp message(text),
      do: %{
        user_row("u", "s", binary_part(text, 0, min(byte_size(text), 8_192)))
        | created_sequence: 61
      }

    test "keeps the row on screen whatever the service sends first" do
      long = "also compare the licences " <> String.duplicate("one more word ", 700)
      assert byte_size(long) > 8_192

      for text <- ["also compare the licences", long],
          held <- [[], lead_rows()],
          order <- [[:upsert, :snapshot], [:snapshot, :upsert]] do
        row = message(text)

        state =
          for step <- order, reduce: sent(text, held) do
            state ->
              state =
                if step == :upsert,
                  do: deliver(state, :node_upsert, row, "s"),
                  else: run_snapshot(state, lead_rows() ++ [row])

              assert screen_text(state) =~ "also compare the licences",
                     inspect({byte_size(text), length(held), order, step})

              state
          end

        # Nor does what comes later move it away, or a smaller window.
        late = words("l0", "s", "lead", 300, "Late.", created_sequence: 62)
        said = words("w1", "s", "reader", 9, "Page one.", created_sequence: 63)
        state = state |> deliver(:node_upsert, late, "s") |> deliver(:node_upsert, said, "s")
        state = %{state | size: %{state.size | rows: 30}}
        assert screen_text(state) =~ "also compare the licences"
      end
    end

    test "until the user moves" do
      text = "also compare the licences"
      state = text |> sent(lead_rows()) |> run_snapshot(lead_rows() ++ [message(text)])
      shown = screen_text(state)
      assert shown =~ text

      # From the row the list is at, not from where it was before.
      {up, _} = Reducer.update(state, {:scroll, "main", {:line, -1}})
      assert screen_text(up) != shown
      assert screen_text(up) =~ "Step 59."

      # The next agent is on screen already, and so the list stays where it is.
      {down, _} = Reducer.update(state, {:main_view, {:move, :down}})
      assert down.agent_cursor == "writer"
      assert screen_text(down) =~ "Step 59."

      # What arrives from now on moves nothing.
      {top, _} = Reducer.update(state, {:scroll, "main", :first})

      [_up, _down, top] =
        for moved <- [up, down, top] do
          late = deliver(moved, :node_upsert, words("w1", "s", "reader", 9, "Page one."), "s")
          assert late.runs_offset == moved.runs_offset
          assert late.runs_message == nil
          late
        end

      refute screen_text(top) =~ text

      # And of All runs, and of the run opened again, nothing is left of it.
      {back, _} = Reducer.update(state, {:main_view, :back})
      assert MainView.of(back) == :runs
      {again, _} = Reducer.update(back, {:main_view, :open})
      assert again.main_view == {:entry, @swarm}
      refute screen_text(again) =~ text
    end

    test "is not scrolled under the agent overlay, whose steer is its own" do
      long = for n <- 1..60, do: words("w#{n}", "s", "reader", 100 - n, "Step #{n}.")
      state = many() |> view({:entry, @swarm}) |> put_items(long) |> Map.put(:runs_offset, 40)
      {state, _} = Reducer.update(state, {:overlay_open, "s", "reader"})

      {state, effects} =
        "check it twice"
        |> String.graphemes()
        |> Enum.reduce(state, &press!(&2, letter(&1)))
        |> press(@enter)

      assert kinds(effects) == [{:steer, "s", "reader", "check it twice", []}]
      state = deliver(state, :node_upsert, user_row("u", "s", "check it twice"), "s")
      assert Map.has_key?(state.read_model.transcript, "u")
      assert %{runs_offset: 40, runs_message: nil} = state
    end

    test "goes while the list of paths is open: Enter is not the list's" do
      state = type(many(), "look at @lib")
      paths = [%DTO.LibraryItem{id: "lib/queue.ex", title: "lib/queue.ex", matches: []}]
      state = put_in(state.path_completion.items, paths)
      assert PathCompletion.open?(state)
      assert input_line(state) == "Swarm 1  look at @lib"
      {_state, effects} = enter(state)
      assert kinds(effects) == [{:steer, "s", "lead", "look at @lib", []}]
    end

    test "steers a lead no transcript item is loaded of" do
      state = many()
      assert state.read_model.transcript == %{}
      {_state, effects} = state |> type("hello") |> enter()
      assert kinds(effects) == [{:steer, "s", "lead", "hello", []}]
    end

    test "steers whatever its lead does meanwhile" do
      for run_state <- [:queued, :waiting_question, :waiting_approval, :retrying, :paused] do
        runs = [ended(run("chat", :chat, 1)), run("s", :swarm, 2, state: run_state)]
        {_state, effects} = [runs: runs] |> many() |> type("hello") |> enter()
        assert kinds(effects) == [{:steer, "s", "lead", "hello", []}], "#{run_state}"
      end
    end

    test "works with an approval card open, which stays" do
      state = many() |> card("s") |> type("use the test database")
      assert Status.enter_action(state) == :steer

      {state, effects} = enter(state)
      assert kinds(effects) == [{:steer, "s", "lead", "use the test database", []}]
      assert %{layers: [{:approval, "ask"}], main_view: {:entry, @swarm}} = state
    end

    test "and the palette's Send do the same" do
      state = many() |> type("hello") |> press!(ctrl("p")) |> type("send")
      assert [{:switcher, _} | _] = state.layers
      {state, effects} = enter(state)
      assert kinds(effects) == [{:steer, "s", "lead", "hello", []}]
      assert %{layers: [], main_view: {:entry, @swarm}} = state
    end

    test "sends a collapsed paste whole" do
      pasted = String.duplicate("one more line\n", 40)
      state = paste(many(), pasted)
      assert text(state) =~ "[Pasted text #1"
      {_state, effects} = enter(state)
      assert kinds(effects) == [{:steer, "s", "lead", pasted, []}]
    end

    test "sends the text as it stands in the editor, and remembers it" do
      {state, effects} = many() |> type("  two  words ") |> enter()
      assert [%{kind: {:steer, _, _, "  two  words ", []}} = request] = requests(effects)
      assert [{"s", "two  words", "lead", _name}] = state.steers
      {state, _} = outcome(state, request, :accepted, ["s"])
      assert state.prompt_history["c"] == ["  two  words "]
    end
  end

  describe "a message that cannot go to the lead stays and says why" do
    # Nothing leaves now, and nothing leaves later either.
    defp held(state, words) do
      typed = text(state)
      {held, effects} = enter(state)
      assert requests(effects) == []
      assert notice(held) == words
      assert text(held) == typed
      assert held.deferred_send == nil
      assert held.main_view == state.main_view
      held
    end

    test "while the conversation is loading" do
      state = type(many(), "hello")
      loading = put_in(state.watches.workspace.status, :resyncing)
      held = held(loading, "Still loading. Press Enter again.")

      {_state, effects} = watch_ready(held, Map.values(held.read_model.runs), %{}, 9)
      assert requests(effects) |> Enum.filter(&match?({:dispatch, _, _, _, _}, &1.kind)) == []
    end

    test "while no agent of the run is loaded" do
      state = type(many(agents: []), "hello")
      assert input_line(state) == "Swarm 1  hello"
      held(state, "Swarm 1 is still starting. Press Enter again.")
    end

    test "with an image" do
      state = type(many(), "hello")
      workspace = %{state.read_model.snapshots.workspace | staged_images: 1}
      state = put_in(state.read_model.snapshots.workspace, workspace)
      held(state, "Images go to the assistant only. Choose Assistant to send them.")

      # The assistant takes it.
      {_state, effects} = enter(%{state | runs_cursor: :assistant})
      assert kinds(effects) == [{:dispatch, :send, "hello", :main, []}]
    end

    test "over 65,000 bytes, a collapsed paste counted whole" do
      state = paste(many(), String.duplicate("a", 65_001))
      held(state, "This message is too long for a running swarm.")

      state = paste(many(), String.duplicate("long line\n", 7_000))
      assert text(state) =~ "[Pasted text #1"
      held(state, "This message is too long for a running swarm.")

      {_state, effects} = many() |> paste(String.duplicate("a", 65_000)) |> enter()
      assert [{:steer, "s", "lead", _, []}] = kinds(effects)
    end
  end

  describe "what is no message" do
    test "goes to the conversation, and the input line says so" do
      for draft <- ["/review", "/plan the next step", "fix the workflow"] do
        state = type(many(), draft)
        assert input_line(state) =~ ~r/^Assistant  /, draft
        {next, effects} = enter(state)

        assert Enum.all?(kinds(effects), &match?({:dispatch, :send, "/" <> _, :main, []}, &1)),
               draft

        # A run that starts moves the view, the command does not.
        assert next.main_view == :runs
      end
    end

    # The service takes a command only for a conversation with a UUID.
    defp in_conversation(runs),
      do: for(run <- runs, do: %{run | conversation_id: Cli020State.conversation()})

    defp with_uuid(runs),
      do: view(Cli020State.ready(runs: in_conversation(runs)), {:entry, @swarm})

    test "a `!` command opens the assistant, whose transcript has it" do
      swarms = [run("s", :swarm, 2), ended(run("old", :swarm, 3))]
      ls = {:shell_run, Cli020State.conversation(), "ls"}

      state = [ended(run("chat", :chat, 1)) | swarms] |> with_uuid() |> type("!ls")
      assert input_line(state) == "Assistant  !ls"
      {next, effects} = enter(state)
      assert kinds(effects) == [ls]
      assert next.main_view == {:entry, :assistant}
      assert next.scrolls.main == Scroll.new()

      # Without an assistant yet All runs shows it.
      {next, effects} = swarms |> with_uuid() |> type("!ls") |> enter()
      assert kinds(effects) == [ls]
      assert next.main_view == {:entry, :assistant} and MainView.of(next) == :runs
    end

    test "a `!` command typed under an approval card is one too" do
      ls = {:shell_run, Cli020State.conversation(), "ls"}
      runs = [ended(run("chat", :chat, 1)), run("g", :goal, 2)]
      state = runs |> with_uuid() |> view(:runs) |> card("g") |> type("!")

      # Alone it is nothing yet.
      assert input_line(state) == "Assistant  !"
      {next, effects} = enter(state)
      assert effects == [] and notice(next) == "Type a command after !"

      state = type(state, "ls")
      assert input_line(state) == "Assistant  !ls"
      {next, effects} = enter(state)
      assert kinds(effects) == [ls]
      assert %{main_view: {:entry, :assistant}, layers: [{:approval, "ask"}]} = next

      # The palette's Send goes where Enter does.
      state = %{state | layers: []} |> press!(ctrl("p")) |> type("send")
      assert [{:switcher, _} | _] = state.layers
      {next, effects} = enter(state)
      assert kinds(effects) == [ls]
      assert %{main_view: {:entry, :assistant}, layers: []} = next

      # With one entry it goes as a message, as before.
      {_next, effects} =
        [run("g", :goal, 2)] |> with_uuid() |> card("g") |> type("!ls") |> enter()

      assert kinds(effects) == [{:dispatch, :send, "!ls", :main, []}]
    end

    test "Tab, Alt-Enter and Ctrl-S stay with the conversation" do
      state = many() |> view({:entry, @swarm}) |> type("hello")

      for {key, operation} <- [
            {Input.key(:tab), :queue},
            {Input.key(:enter, [:alt]), :queue},
            {ctrl("s"), :send}
          ] do
        {next, effects} = press(state, key)
        assert kinds(effects) == [{:dispatch, operation, "hello", :main, []}]
        assert next.main_view == {:entry, :assistant}
      end
    end
  end

  describe "a message for the assistant" do
    test "about an ended swarm names both, and opens the assistant at its end" do
      state = %{type(many(), "and now?") | runs_cursor: {:run, "old"}}
      assert input_line(state) == "Swarm 2  and now?"
      {state, effects} = enter(state)
      assert kinds(effects) == [{:dispatch, :send, "and now?", {:reply, "old"}, []}]
      assert %{main_view: {:entry, :assistant}, runs_side?: false} = state
      assert state.scrolls.main.follow?
    end

    test "leaves the opened assistant and its side list alone" do
      state = %{view(many(), {:entry, :assistant}) | runs_side?: true, runs_cursor: :assistant}
      assert MainView.side?(state)
      {next, [_ | _]} = state |> type("hello") |> enter()
      assert %{main_view: {:entry, :assistant}, runs_side?: true, runs_cursor: :assistant} = next
    end

    test "leaves a workflow's author alone, whose own entry reaches it" do
      runs = [ended(run("chat", :chat, 1)), author("w", 2)]
      state = many(runs: runs, agents: [root("w")])

      author = %{type(state, "skip the archive") | runs_cursor: {:run, "w"}}

      assert input_line(%{state | runs_cursor: {:run, "w"}}) ==
               "Workflow  Message the workflow author"

      {next, effects} = enter(author)
      assert kinds(effects) == [{:steer, "w", "root-w", "skip the archive", []}]
      assert next.main_view == {:entry, {:run, "w"}}

      assistant = %{state | runs_cursor: :assistant}
      assert input_line(assistant) =~ ~r/^Assistant  Type a message/
      {next, effects} = assistant |> type("skip the archive") |> enter()
      assert kinds(effects) == [{:dispatch, :send, "skip the archive", :assistant, []}]
      assert next.main_view == {:entry, :assistant}
    end

    test "leaves a goal's agent alone" do
      runs = [ended(run("chat", :chat, 1)), run("g", :goal, 2)]
      state = %{many(runs: runs, agents: [root("g")]) | runs_cursor: :assistant}
      assert input_line(state) =~ ~r/^Assistant  Type a message/
      state = type(state, "run them twice")
      assert {"Enter", "send"} in Status.composer_hints(state)

      {next, effects} = enter(state)
      assert kinds(effects) == [{:dispatch, :send, "run them twice", :assistant, []}]
      assert next.main_view == {:entry, :assistant}
    end

    test "about a workflow may name it: it is no `/create-workflow`" do
      runs = [ended(run("chat", :chat, 1)), ended(author("w", 2)), ended(run("s", :swarm, 3))]
      state = type(many(runs: runs), "why did this workflow stop?")

      about = %{state | runs_cursor: {:run, "w"}}
      assert {"Enter", "ask about Workflow"} in Status.composer_hints(about)
      {_next, effects} = enter(about)

      assert kinds(effects) ==
               [{:dispatch, :send, "why did this workflow stop?", {:reply, "w"}, []}]

      {_next, effects} = enter(%{state | runs_cursor: :assistant})

      assert kinds(effects) ==
               [{:dispatch, :send, "/create-workflow why did this workflow stop?", :main, []}]
    end
  end

  describe "a second Enter while a steer is on its way" do
    test "says so, for a steer and for a message to the assistant" do
      {state, [_ | _]} = many() |> type("hello") |> enter()

      {again, effects} = enter(state)
      assert requests(effects) == [] and notice(again) == @still

      {again, effects} = enter(%{state | main_view: {:entry, :assistant}})
      assert requests(effects) == [] and notice(again) == @still
      assert text(again) == "hello"
    end
  end

  describe "the row under a message" do
    # `who` got "one more thing" in the opened `key`.
    defp marks(runs, agents, key, who) do
      state = [runs: runs, agents: agents] |> many() |> view({:entry, key})
      {run, node, name} = who

      state = put_items(state, [user_row("u", run, "one more thing")])
      rows = %{state | steers: [{run, "one more thing", node, name}]} |> screen()
      at = Enum.find_index(rows, &(&1 =~ "one more thing"))
      assert at, Enum.join(rows, "\n")
      rows |> Enum.at(at + 1) |> String.slice(0, 40) |> String.trim()
    end

    test "names the run whose lead got it, once" do
      chat = ended(run("chat", :chat, 1))

      for {run, name} <- [{run("g", :goal, 2), "Goal"}, {author("g", 2), "Workflow"}] do
        got = {"g", "root-g", "Assistant"}
        assert marks([chat, run], [root("g")], {:run, "g"}, got) =~ ~r/^\S+ #{name}$/
      end
    end

    test "names the agent of any other steer, as today" do
      runs = [ended(run("chat", :chat, 1)), run("g", :goal, 2)]
      agents = [root("g"), agent("reader", "g", 2)]
      mark = marks(runs, agents, {:run, "g"}, {"g", "reader", "Reader"})
      assert mark =~ ~r/^steered to /
    end
  end

  describe "a refused steer" do
    defp refused(code, words) do
      {state, effects} = many() |> type("hello") |> enter()
      [request] = requests(effects)
      reason = %DTO.Refusal{code: code, text: words}
      elem(outcome(state, request, :rejected, [], reason: reason), 0)
    end

    test "keeps the draft and says the service's words" do
      state = refused("agent_not_found", "That agent is not part of the run.")
      assert text(state) == "hello"
      assert notice(state) == "That agent is not part of the run."
    end

    test "of a run that has ended meanwhile says where the next one goes" do
      for code <- ["steer_finished", "not_running"] do
        state = refused(code, "That run has finished.")
        assert text(state) == "hello"
        assert notice(state) == "Swarm 1 has ended. Send again to reach the assistant."
      end

      state =
        deliver(refused("steer_finished", "x"), :run_update, ended(run("s", :swarm, 2)), "s")

      {_state, effects} = enter(state)
      assert kinds(effects) == [{:dispatch, :send, "hello", {:reply, "s"}, []}]
    end

    test "of a run that is gone meanwhile says the service's words" do
      {state, effects} = many() |> type("hello") |> enter()
      state = put_runs(state, state.read_model.runs |> Map.delete("s") |> Map.values())
      assert MainView.many?(state)

      reason = %DTO.Refusal{code: "not_running", text: "That run has finished."}
      [request] = requests(effects)
      {state, _} = outcome(state, request, :rejected, [], reason: reason)
      assert notice(state) == "That run has finished."
    end
  end

  describe "the footer over a draft" do
    test "names who gets the message" do
      state = type(many(), "hello")
      assert [{"Enter", "send to Swarm 1"} | rest] = Status.composer_hints(state)
      refute Enum.any?(rest, fn {_key, words} -> words =~ "queue" end)

      assert [{"Esc", "back"}, {"Enter", "send to Swarm 1"} | _] =
               Status.composer_hints(view(state, {:entry, @swarm}))

      assert [{"Enter", "send"} | _] = Status.composer_hints(%{state | runs_cursor: :assistant})

      assert [{"Enter", "ask about Swarm 2"} | _] =
               Status.composer_hints(%{state | runs_cursor: {:run, "old"}})

      assert Composer.enter_action(state) == :steer
      assert {"Enter", "run"} in Status.composer_hints(type(many(), "fix the workflow"))
      # The first key of every `!` command, which goes to the assistant.
      assert [{"Enter", "send"} | _] = Status.composer_hints(type(many(), "!"))
    end

    test "says it beside the way back at 80 columns too" do
      footer = fn state -> state |> screen() |> List.last() end
      state = many(columns: 80) |> view({:entry, @swarm}) |> type("hello")
      assert footer.(state) =~ "Esc back   Enter send to Swarm 1"
      # The mode is the assistant's, so a run's footer has no key for it.
      refute footer.(state) =~ "mode"

      assert footer.(%{state | main_view: :runs, runs_cursor: @swarm}) =~
               ~r/  Enter send to Swarm 1/

      assert footer.(view(state, {:entry, {:run, "old"}})) =~
               "Esc back   Enter ask about Swarm 2"
    end

    test "says today's words for a live chat turn" do
      runs = [run("chat", :chat, 1), run("s", :swarm, 2)]
      state = %{type(many(runs: runs), "hello") | runs_cursor: :assistant}
      assert [{"Enter", "steer"} | _] = Status.composer_hints(state)
    end
  end

  describe "a long draft beside the name" do
    # The rows of the input line and its cursor, `less` cells narrower than in a
    # terminal of `columns`.
    defp editor(state, columns, policy, less \\ 0) do
      state = %{
        state
        | size: %{state.size | columns: columns},
          capabilities: struct!(state.capabilities, ambiguous_width: policy)
      }

      rect = Layout.for_state(state).rects.composer
      rect = %{rect | width: rect.width - less}
      {rows, cursor} = Projector.Composer.project(state, rect)
      rows = for %{spans: spans} <- rows, do: Enum.map_join(spans, &SafeText.value(&1.text))
      {rows, cursor, rect}
    end

    # Wide characters, one whose width the terminal decides, and a word that
    # breaks where the row ends.
    @long "compare 日本語の文章 and the “quoted” words → then " <>
            String.duplicate("x", 30) <> " and the licences of every module 終わり"

    test "wraps and keeps its cursor as an input line narrower by the name" do
      many = type(many(), @long)
      one = type(open([run("s", :swarm, 1)]), @long)
      name = "Swarm 1  "

      for policy <- [:narrow, :wide], columns <- [80, 72] do
        {[first | more], cursor, rect} = editor(many, columns, policy)
        {[plain | plains], today, _rect} = editor(one, columns, policy, String.length(name))
        blank = String.duplicate(" ", 3 + String.length(name))

        assert more != []
        assert String.slice(first, 3, 9) == name
        cut = &(&1 |> String.slice(&2..-1//1) |> String.trim_trailing())
        assert Enum.all?(more, &String.starts_with?(&1, blank))

        assert [cut.(first, 12) | Enum.map(more, &cut.(&1, 12))] ==
                 [cut.(plain, 3) | Enum.map(plains, &cut.(&1, 3))]

        assert {cursor.x, cursor.y} == {today.x + String.length(name), today.y}
        # The cursor stands right after the last character.
        last = Enum.at([first | more], cursor.y - rect.y) |> String.trim_trailing()
        assert cursor.x - rect.x == Width.cells(last, policy)
        assert cursor.x < rect.x + rect.width
      end
    end

    test "keeps its cursor in the middle of a row" do
      state = type(many(), "日本語 text")
      state = Enum.reduce(1..6, state, fn _, state -> press!(state, Input.key(:left)) end)

      for policy <- [:narrow, :wide] do
        {_rows, cursor, rect} = editor(state, 80, policy)
        assert cursor.x == rect.x + 3 + 9 + Width.cells("日本", policy)
        assert cursor.y == rect.y
      end
    end

    test "has no name when the draft would keep fewer than 24 cells" do
      state = type(many(), "hello")

      row = fn width ->
        {[%{spans: spans} | _], cursor} =
          Projector.Composer.project(state, %{x: 0, y: 0, width: width, height: 3})

        {spans |> Enum.map_join(&SafeText.value(&1.text)) |> String.trim_trailing(), cursor.x}
      end

      # Four cells of gutters, nine of name, 24 for the draft.
      assert {gutter, 17} = row.(37)
      assert String.slice(gutter, 3..-1//1) == "Swarm 1  hello"
      assert {gutter, 8} = row.(36)
      assert String.slice(gutter, 3..-1//1) == "hello"
    end
  end

  describe "one entry" do
    test "has no name on the input line and never steers" do
      for run <- [run("s", :swarm, 1), run("s", :chat, 1), run("s", :goal, 1)],
          researches <- [[], [research("7")]] do
        state = open([run], agents: [agent("lead", "s", 1, role: :lead, depth: 0)])
        state = put_researches(state, researches)
        assert input_line(state) == "Type a message, or / for commands…"
        {next, effects} = state |> type("hello") |> enter()
        assert kinds(effects) == [{:dispatch, :send, "hello", :main, []}]
        assert next.main_view == state.main_view
      end
    end

    test "says no more than today under a message the palette steered" do
      working = item("w", "chat", 9, node_id: "root-chat", state: :running)
      state = open([run("chat", :chat, 1)], agents: [root("chat")]) |> put_items([working])
      {state, effects} = state |> type("hello") |> press!(ctrl("p")) |> type("steer") |> enter()
      assert kinds(effects) == [{:steer, "chat", "root-chat", "hello", []}]

      state = deliver(state, :node_upsert, user_row("u", "chat", "hello"), "chat")
      assert screen_text(state) =~ "→ to the running turn"
      refute screen_text(state) =~ "steered to"
    end
  end

  # The request as the wire has it: made-up ids are no UUIDs, so they become
  # some, and the run it names is told back by its own.
  defp wire(request, ids) do
    uuids = Map.new(ids, &{&1, Ecto.UUID.generate()})

    swap = fn
      swap, tuple when is_tuple(tuple) ->
        tuple |> Tuple.to_list() |> Enum.map(&swap.(swap, &1)) |> List.to_tuple()

      _swap, value ->
        Map.get(uuids, value, value)
    end

    request = %{
      request
      | scope: Map.update!(request.scope, :id, &Map.get(uuids, &1, &1)),
        kind: swap.(swap, request.kind),
        origin: swap.(swap, request.origin)
    }

    {:ok, %{body: body}} =
      Codec.request(request, Ecto.UUID.generate(), String.duplicate("A", 43), 0)

    names = Map.new(uuids, fn {id, uuid} -> {uuid, id} end)
    Map.replace_lazy(body, "run_id", &Map.fetch!(names, &1))
  end

  # What a service holding exactly these runs does with a request: a steer goes
  # to its run, a message to the newest live run it keeps as a chat (one for the
  # assistant to no author and no goal), else it starts a turn or waits for the
  # compaction; one about a run starts a turn. `held` is what it keeps each as.
  defp delivered_to(%{"op" => "run.steer"} = body, _runs, _held), do: body["run_id"]
  defp delivered_to(%{"op" => "shell.run"}, _runs, _held), do: :assistant

  defp delivered_to(%{"op" => "dispatch", "action" => "send", "target" => target}, runs, held) do
    takes? =
      case target["kind"] do
        "main" -> fn _run -> true end
        "assistant" -> &(&1.kind == :chat and not String.starts_with?(&1.title, "/create-"))
        "reply" -> fn _run -> false end
      end

    chats =
      for run <- runs,
          held[run.id] == :chat and takes?.(run),
          run.state not in [:done, :failed, :stopped],
          do: run

    case Enum.max_by(chats, &{&1.started_at, &1.created_sequence}, fn -> nil end) do
      nil -> :assistant
      run -> run.id
    end
  end

  # Thousands of conversations: the input line alone, and the Send target it has.
  defp quick_line(state) do
    {[%{spans: spans} | _], _cursor} =
      Projector.Composer.project(state, Layout.for_state(state).rects.composer)

    spans |> Enum.map_join(&SafeText.value(&1.text)) |> String.slice(3..-1//1) |> String.trim()
  end

  # Every pair of entries, in every state, also under an approval card and for a
  # `!` command: the name on the input line is the run the request reaches or is
  # about, and the one that gets it opens.
  test "the name on the input line is where the message goes" do
    states = [:queued, :running, :waiting_approval, :paused, :done, :failed]

    entries = [
      {:chat, fn id, n -> {[run(id, :chat, n)], [root(id)], :chat} end},
      {:compact, fn id, n -> {[run(id, :chat, n, title: "/compact")], [root(id)], :compact} end},
      {:swarm, fn id, n -> {[run(id, :swarm, n)], [lead(id)], :swarm} end},
      {:author, fn id, n -> {[author(id, n)], [root(id)], :chat} end},
      {:workflow, fn id, n -> {[run(id, :workflow, n)], [], :workflow} end},
      {:goal, fn id, n -> {[run(id, :goal, n)], [root(id)], :chat} end},
      {:goal_swarm, fn id, n -> {[run(id, :goal, n)], [lead(id)], :swarm} end},
      {:research, fn id, n -> {[run(id, :research, n)], [], :research} end}
    ]

    checked =
      for {_, first} <- entries,
          {_, second} <- entries,
          a <- states,
          b <- states,
          {[one], ones, held_one} = first.("first", 2),
          {[two], twos, held_two} = second.("second", 3),
          runs = in_conversation([ended(run("chat", :chat, 1)), as(one, a), as(two, b)]),
          state = put_agents(Cli020State.ready(runs: runs), ones ++ twos),
          MainView.many?(state),
          card <- if(b in [:done, :failed], do: [nil], else: [nil, "second"]),
          draft <- ["hello", "!ls"],
          key <- Enum.map(MainView.entries(state), & &1.key) do
        held = %{"chat" => :chat, "first" => held_one, "second" => held_two}
        state = if card, do: card(state, card), else: state
        state = type(%{state | main_view: :runs, runs_cursor: key}, draft)

        kept =
          SwarmCodeCLI.UI.Drafts.fetch(
            state.drafts,
            SwarmCodeCLI.UI.State.current_draft_key(state)
          )

        target = Keymap.dispatch_target(state, kept, :send)
        send = {:intent, {:dispatch, :send, draft, target, []}}
        {:ok, action} = Keymap.resolve(@enter, state, %{"send" => send})
        {next, effects} = Reducer.update(state, action)
        assert [request] = requests(effects)

        ids = Enum.map(runs ++ ones ++ twos, & &1.id)
        landed = request |> wire(ids) |> delivered_to(runs, held)
        landed = if landed == :assistant, do: landed, else: MainView.key_of(state, landed)

        # A research has no run here and a `!` command is the conversation's.
        entry = Enum.find(MainView.entries(state), &(&1.key == key))
        named = if draft == "hello" and entry.kind != :research, do: key, else: :assistant
        name = Enum.find(MainView.entries(state), &(&1.key == named)).name

        assert quick_line(state) == name <> "  " <> draft
        assert Composer.addressee(state).key == named
        assert next.main_view == {:entry, landed}

        case request.kind do
          {:dispatch, _, _, {:reply, run}, _} -> assert MainView.key_of(state, run) == key
          _ -> assert landed == named
        end

        landed
      end

    assert length(checked) > 1_000
    assert Enum.any?(checked, &(&1 == :assistant)) and Enum.any?(checked, &(&1 != :assistant))
  end

  defp lead(run), do: agent("lead-" <> run, run, 1, role: :lead, depth: 0)
  defp as(run, state) when state in [:done, :failed], do: ended(run, state)
  defp as(run, state), do: %{run | state: state}
end
