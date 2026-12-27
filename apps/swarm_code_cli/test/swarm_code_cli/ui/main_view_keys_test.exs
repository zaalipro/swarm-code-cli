defmodule SwarmCodeCLI.UI.MainViewKeysTest do
  @moduledoc """
  Runs in frames, stage 3: which keys choose, open and leave a run, what Esc
  and Ctrl-C do meanwhile, and when the main area moves by itself. Every key
  goes through `Keymap.resolve/3` and `Reducer.update/2`.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers, only: [plan: 1]
  import SwarmCodeCLI.UI.MainViewHelpers
  import SwarmCodeCLI.UI.Pass73Helpers, except: [run: 2, run: 3]

  alias SwarmCodeCLI.Test.Cli020State
  alias SwarmCodeCLI.UI.DataSource.{Delivery, Delta, DTO, Request}

  alias SwarmCodeCLI.UI.{
    Action,
    Composer,
    FeatureForm,
    Input,
    Keymap,
    Library,
    MainView,
    Reducer,
    Scroll,
    Size,
    State,
    Vim
  }

  alias SwarmCodeCLI.UI.Keymap.Bindings
  alias SwarmCodeCLI.UI.Projector
  alias SwarmCodeCLI.UI.Projector.Status

  @view [
    :main_view,
    :main_view_for,
    :runs_cursor,
    :runs_offset,
    :runs_message,
    :agent_cursor,
    :runs_side?
  ]
  @up Input.key(:up)
  @down Input.key(:down)
  @enter Input.key(:enter)
  @esc Input.key(:escape)
  @alt_left Input.key(:left, [:alt])
  @swarm {:run, "swarm"}

  # An ended chat turn, a live swarm of two agents and an ended workflow.
  defp many(opts \\ []) do
    runs = [
      ended(run("chat", :chat, 1)),
      run("swarm", :swarm, 2),
      ended(run("flow", :workflow, 3))
    ]

    agents = [
      agent("lead", "swarm", 2, role: :lead, depth: 0),
      agent("reader", "swarm", 3, state: :done, panel_state: :done),
      agent("writer", "swarm", 4)
    ]

    open(runs, [agents: agents] ++ opts)
  end

  defp one, do: open([run("chat", :chat, 1)], agents: [agent("helper", "chat", 1)])
  defp view(state, main_view), do: %{state | main_view: main_view}
  defp update(state, action), do: Reducer.update(state, action)
  defp update!(state, action), do: elem(update(state, action), 0)
  defp stops(effects), do: for(%{kind: {:run_control, :stop, id}} <- requests(effects), do: id)
  defp alt(digit), do: Input.text_fragment(:press, digit, [:alt])
  defp notice(state), do: with({:command_feedback, text} <- state.notice, do: text)

  # A run's update on one of the two watches the service sends it to.
  defp deliver(state, slot, run),
    do: delta(state, slot, :run_update, run, run.id, run.conversation_id)

  defp deliver_agent(state, agent),
    do: delta(state, :workspace, :agent_update, agent, agent.run_id, "c")

  defp delta(state, slot, kind, body, run_id, conversation_id) do
    watch = Map.fetch!(state.watches, slot)

    update!(
      state,
      {:data,
       %Delivery{
         kind: :delta,
         watch_ref: watch.watch_ref,
         request_id: nil,
         scope: watch.scope,
         generation: watch.generation,
         revision: watch.sequence + 1,
         sequence: watch.sequence + 1,
         body: %Delta{
           kind: kind,
           entity_id: body.id,
           run_id: run_id,
           conversation_id: conversation_id,
           body: body,
           revision: watch.sequence + 1,
           sequence: watch.sequence + 1
         }
       }}
    )
  end

  defp accept(state, request, id), do: elem(outcome(state, request, :accepted, [id]), 0)

  describe "one entry" do
    # Each context with the assistant's chat only, as a user reaches it.
    defp contexts do
      state = one()

      %{
        composer: state,
        composer_normal: %{state | keymap: :vim, vim: %Vim{mode: :normal}},
        composer_visual: %{state | keymap: :vim, vim: %Vim{mode: :visual}},
        main: %{state | focus: "main"},
        inspector: %{state | focus: "inspector"},
        overlay: update!(state, {:overlay_open, "chat", "helper"}),
        hint: update!(state, {:hint, :open}),
        picker: update!(state, {:open_layer, {:runs_dashboard, "dashboard"}}),
        dialog: update!(state, {:open_layer, :help})
      }
    end

    # Whatever the view's fields hold, they are nothing with one entry.
    defp hostile(state) do
      %{
        state
        | main_view: {:entry, :assistant},
          runs_cursor: :all,
          agent_cursor: "helper",
          runs_side?: true
      }
    end

    # Another chat of the project has a research at work, and one that ended.
    defp foreign(state) do
      put_researches(state, [research("8"), research("7", state: :done, finished_at: now())])
    end

    defp without_view(state) do
      history = Enum.map(state.history, &Map.drop(&1, @view))
      state |> foreign() |> Map.drop(@view) |> Map.put(:history, history)
    end

    test "every key of the table does what it did" do
      seen =
        for {context, state} <- contexts(),
            Keymap.Context.of(state) == context or flunk("no #{context} context"),
            binding <- Bindings.for_context(context),
            {code, mods} <- Bindings.keys_in_context(binding, context) do
          input =
            if is_binary(code),
              do: Input.text_fragment(:press, code, mods),
              else: Input.key(:press, code, mods)

          resolved = Keymap.resolve(input, state, %{})
          name = "#{binding.id} in #{context}"

          refute match?({:ok, {:main_view, _}}, resolved), name

          for other <- [hostile(state), foreign(state), state |> hostile() |> foreign()] do
            assert Keymap.resolve(input, other, %{}) == resolved, name

            with {:ok, action} <- resolved do
              {next, effects} = update(state, action)
              {other, other_effects} = update(other, action)
              assert other_effects == effects, name
              assert without_view(other) == without_view(next), name
            end
          end

          context
        end

      assert length(Enum.uniq(seen)) == 9
    end

    test "a research of another chat changes no cell of any screen" do
      for {context, state} <- contexts(), {columns, rows} <- [{170, 45}, {100, 30}, {80, 24}] do
        state = update!(state, {:resize, %Size{columns: columns, rows: rows}})
        assert length(MainView.entries(foreign(state))) == 1
        assert plan(foreign(state)) == plan(state), "#{context} at #{columns} cells"
      end
    end

    # The keys this change gives a second meaning, spelled out.
    test "the keys that choose runs elsewhere keep their action" do
      %{composer: state, composer_normal: normal, overlay: overlay} = contexts()
      key = {"c", :main}
      assert MainView.of(state) == :stream

      assert Keymap.resolve(@up, state, %{}) == {:ok, {:history, :previous}}
      assert Keymap.resolve(@down, state, %{}) == {:ok, {:editor, key, {:move, :down}}}
      assert Keymap.resolve(@enter, state, %{}) == :ignore
      assert Keymap.resolve(@esc, state, %{}) == {:ok, {:interrupt, :escape}}
      assert {:ok, {:open_layer, {:runs_dashboard, _}}} = Keymap.resolve(ctrl("g"), state, %{})
      assert Keymap.resolve(@alt_left, state, %{}) == {:ok, {:editor, key, {:move, :word_left}}}
      assert Keymap.resolve(letter("j"), normal, %{}) == {:ok, {:editor, key, {:move, :down}}}

      assert Keymap.resolve(Input.key(:right), overlay, %{}) ==
               {:ok, {:editor, {"c", {:agent, "helper"}}, {:move, :right}}}

      # Esc and Ctrl-C stop the turn, in the same words.
      for input <- [@esc, ctrl("c")] do
        {stopped, effects} = press(state, input)
        assert stops(effects) == ["chat"]
        assert notice(stopped) == "Stopping the turn."
      end
    end

    test "the footer, a run's tab and a run's row do what they did" do
      state = one()

      assert [{"Esc", "stop " <> _}, {_, "palette"} | _] =
               Status.composer_hints(state)

      assert Composer.esc_action(state) == {:stop, state.read_model.runs["chat"]}
      assert press!(state, alt("1")).destination == {:run, "chat"}
      assert update!(state, {:navigate, {:run, "chat"}}).destination == {:run, "chat"}
      assert update!(state, :select_mode).focus == "main"
      assert update!(state, {:main_view, {:move, :down}}) == state
      assert update!(state, {:main_view, :side}) == state
    end
  end

  describe "All runs" do
    test "Up and Down choose a run and stop at the ends" do
      state = many() |> view(:runs)
      assert Keymap.resolve(@down, state, %{}) == {:ok, {:main_view, {:move, :down}}}

      assert MainView.selected(state).key == :assistant
      assert press!(state, @up).runs_cursor == :assistant

      state = press!(state, @down)
      assert state.runs_cursor == @swarm
      state = state |> press!(@down) |> press!(@down)
      assert state.runs_cursor == {:run, "flow"}
      assert press!(state, @up).runs_cursor == @swarm
      assert state.main_view == :runs
    end

    test "Enter opens the selected run where its newest rows are" do
      state = %{
        view(many(), :runs)
        | runs_cursor: @swarm,
          runs_offset: 7,
          agent_cursor: "gone",
          last_escape_at: 5,
          scrolls: %{many().scrolls | main: %Scroll{follow?: false, anchor: {"old", 0, :top}}}
      }

      opened = press!(state, @enter)
      assert opened.main_view == {:entry, @swarm}
      assert opened.scrolls.main == Scroll.new()

      assert %{runs_offset: 0, agent_cursor: nil, runs_side?: false, last_escape_at: nil} = opened
      assert opened.destination == {:conversation, "c"}
    end

    test "a draft is typed, moved over and sent as before" do
      state = many() |> view(:runs) |> type("hello")
      send = {:intent, {:dispatch, :send, "hello", :main, []}}

      assert {:ok, {:editor, _, {:move, :up}}} = Keymap.resolve(@up, state, %{})

      assert {:ok, {:invoke, {:dispatch, :send, "hello", :main, []}, _}} =
               Keymap.resolve(@enter, state, %{"send" => send})
    end

    test "an open slash list keeps Up, Down and Enter" do
      state = many() |> view(:runs) |> type("/")
      assert Keymap.resolve(@down, state, %{}) == {:ok, {:move, :next}}
    end

    test "Ctrl-G opens the dashboard, as everywhere outside a run" do
      assert {:ok, {:open_layer, {:runs_dashboard, _}}} =
               Keymap.resolve(ctrl("g"), view(many(), :runs), %{})
    end
  end

  describe "an opened run" do
    test "Up and Down choose an agent, Enter opens it, Esc comes back to it" do
      state = many() |> view({:entry, @swarm})
      # Without a choice of its own the cursor is on the first that works.
      assert MainView.selected_agent(state).id == "writer"

      state = press!(state, @up)
      assert state.agent_cursor == "reader"
      assert press!(state, @up).agent_cursor == "reader"

      opened = press!(state, @enter)
      assert %{run_id: "swarm", node_id: "reader"} = opened.overlay
      back = press!(opened, @esc)
      assert back.overlay == nil
      assert %{main_view: {:entry, @swarm}, agent_cursor: "reader"} = back
    end

    test "the assistant's Up still brings back the last prompt, and Enter does nothing" do
      state = many() |> view({:entry, :assistant})
      assert Keymap.resolve(@up, state, %{}) == {:ok, {:history, :previous}}
      assert Keymap.resolve(@enter, state, %{}) == :ignore
    end

    test "Alt-Left goes back over an empty draft and moves a word over a full one" do
      state = many() |> view({:entry, @swarm})
      assert Keymap.resolve(@alt_left, state, %{}) == {:ok, {:main_view, :back}}

      assert %{main_view: :runs, runs_cursor: @swarm} = press!(state, @alt_left)

      assert {:ok, {:editor, _, {:move, :word_left}}} =
               Keymap.resolve(@alt_left, type(state, "two words"), %{})

      # From All runs it is the way back of today.
      assert {:ok, {:editor, _, {:move, :word_left}}} =
               Keymap.resolve(@alt_left, view(state, :runs), %{})
    end

    test "Ctrl-G moves to the side list and back; its first row is All runs" do
      state = many() |> view({:entry, @swarm}) |> press!(ctrl("g"))
      assert MainView.side?(state) and state.runs_cursor == @swarm

      state = state |> press!(@up) |> press!(@up) |> press!(@up)
      assert state.runs_cursor == :all
      # The opened run stays what the keys mean, and on screen.
      assert MainView.current(state).key == @swarm

      assert press!(state, @enter) |> Map.take([:main_view, :runs_cursor]) ==
               %{main_view: :runs, runs_cursor: @swarm}

      assistant = press!(state, @down)
      assert assistant.runs_cursor == :assistant and assistant.main_view == {:entry, @swarm}
      assert %{main_view: {:entry, :assistant}, runs_side?: false} = press!(assistant, @enter)

      refute press!(state, ctrl("g")).runs_side?
      assert %{runs_side?: false, main_view: {:entry, @swarm}} = press!(state, @esc)
      assert %{runs_side?: false, main_view: {:entry, @swarm}} = press!(state, @alt_left)
    end

    test "with an automatic panel Ctrl-G answers and shows the side list" do
      state = %{many() | panel_mode: :auto} |> view({:entry, @swarm})
      assert MainView.side?(press!(state, ctrl("g")))
    end

    test "without a side panel Ctrl-G goes back to All runs" do
      for state <- [%{many() | panel_mode: :hidden}, many(columns: 100)] do
        state = view(state, {:entry, @swarm})
        assert Keymap.resolve(ctrl("g"), state, %{}) == {:ok, {:main_view, :back}}
        assert %{main_view: :runs, runs_cursor: @swarm} = press!(state, ctrl("g"))
      end
    end

    test "Left and Right step through the agents while the agent's input is empty" do
      state = many() |> view({:entry, @swarm}) |> update!({:overlay_open, "swarm", "reader"})
      right = press!(state, Input.key(:right))
      assert right.overlay.node_id == "writer"
      assert press!(right, Input.key(:left)).overlay.node_id == "reader"

      typed = press!(state, letter("s"))

      assert Keymap.resolve(Input.key(:left), typed, %{}) ==
               {:ok, {:editor, {"c", {:agent, "reader"}}, {:move, :left}}}
    end

    test "Ctrl-T needs rows to select" do
      for {main_view, words} <- [
            {:runs, "Open a run to select its rows."},
            {{:entry, @swarm}, "Enter on an agent shows its rows."}
          ] do
        state = many() |> view(main_view) |> press!(ctrl("t"))
        assert state.focus == "composer" and notice(state) == words
      end

      assert press!(view(many(), {:entry, :assistant}), ctrl("t")).focus == "main"
    end
  end

  describe "vim" do
    test "j and k choose in NORMAL, the arrows in INSERT, Ctrl-G in both" do
      state = %{view(many(), :runs) | keymap: :vim, vim: %Vim{mode: :normal}}
      assert Keymap.resolve(letter("j"), state, %{}) == {:ok, {:main_view, {:move, :down}}}
      assert Keymap.resolve(letter("k"), state, %{}) == {:ok, {:main_view, {:move, :up}}}
      assert press!(state, @enter).main_view == {:entry, :assistant}

      # A pending operator or a count takes its motion, as before.
      pending = %{state | vim: %Vim{mode: :normal, pending: "d"}}
      assert {:ok, {:editor, _, {:delete, :down}}} = Keymap.resolve(letter("j"), pending, %{})

      insert = %{state | vim: %Vim{mode: :insert}}
      assert Keymap.resolve(@down, insert, %{}) == {:ok, {:main_view, {:move, :down}}}

      for state <- [state, insert] do
        assert Keymap.resolve(ctrl("g"), view(state, {:entry, @swarm}), %{}) ==
                 {:ok, {:main_view, :side}}
      end

      # Over a draft they move the caret.
      typed = type(insert, "two")
      typed = %{typed | vim: %Vim{mode: :normal}}
      assert {:ok, {:editor, _, {:move, :down}}} = Keymap.resolve(letter("j"), typed, %{})
    end
  end

  describe "Esc" do
    test "goes back one level and never stops a run" do
      side = many() |> view({:entry, @swarm}) |> press!(ctrl("g"))
      {opened, effects} = press(side, @esc)
      assert effects == [] and not opened.runs_side?
      {runs, effects} = press(opened, @esc)
      assert runs.main_view == :runs and runs.runs_cursor == @swarm
      # Only the run's own watch ends.
      assert [{:unwatch, _}] = effects

      {said, effects} = press(runs, @esc)
      assert effects == [] and said.main_view == :runs
      assert notice(said) == "Ctrl-C stops Swarm."
    end

    test "with a draft too, which stays" do
      state = many() |> view({:entry, @swarm}) |> type("half a thought")
      {state, effects} = press(state, @esc)
      assert stops(effects) == [] and state.main_view == :runs
      assert text(state) == "half a thought"
    end

    test "says nothing in All runs while only another run is live" do
      state = %{view(many(), :runs) | runs_cursor: :assistant}
      {state, effects} = press(state, @esc)
      assert effects == [] and state.notice == nil and state.last_escape_at == nil
    end

    # The rewind and shell requests name the conversation by its UUID.
    defp opened_swarm(state_of_swarm) do
      conversation = Cli020State.conversation()
      swarm = run("swarm", :swarm, 2, conversation_id: conversation)

      runs = [
        ended(run("chat", :chat, 1, conversation_id: conversation)),
        if(state_of_swarm == :done, do: ended(swarm), else: swarm)
      ]

      view(Cli020State.ready(runs: runs), {:entry, @swarm})
    end

    test "twice opens the rewind list once nothing is live, and going back does not count" do
      {state, effects} = press(opened_swarm(:done), @esc)
      assert effects == [] and state.main_view == :runs and state.last_escape_at == nil
      {state, effects} = press(state, @esc)
      assert effects == [] and state.last_escape_at == state.now
      {_state, effects} = press(state, @esc)
      assert [{:rewind_turns, _}] = Cli020State.commands(effects)
    end

    test "stops a running ! command first" do
      state = Cli020State.type(opened_swarm(:running), "!sleep 5")
      {state, effects} = press(state, @enter)
      assert [{:shell_run, _, _}] = Cli020State.commands(effects)

      # So the hint says that meanwhile, not "back", wherever Esc is pressed.
      for state <- [
            state,
            press!(state, ctrl("g")),
            view(state, :runs),
            Cli020State.type(state, "next")
          ] do
        assert Composer.esc_action(state) == :stop_command
        assert {"Esc", "stop command"} in Status.composer_hints(state)
        assert [{:shell_stop, _}] = state |> press(@esc) |> elem(1) |> Cli020State.commands()
      end

      {state, effects} = press(state, @esc)
      assert [{:shell_stop, _}] = Cli020State.commands(effects)
      # The command opened the assistant, whose transcript has it.
      assert state.main_view == {:entry, :assistant}
    end
  end

  describe "Ctrl-C" do
    test "stops the selected run by its name" do
      state = %{view(many(), :runs) | runs_cursor: @swarm}
      {state, effects} = press(state, ctrl("c"))
      assert stops(effects) == ["swarm"] and state.quit_armed == nil
      assert notice(state) == "Stopping Swarm."

      # It was asked once; the next press has nothing left to stop.
      {state, effects} = press(state, ctrl("c"))
      assert stops(effects) == [] and is_binary(state.quit_armed)
    end

    test "arms the quit when that run has ended, whatever else is live" do
      state = %{view(many(), :runs) | runs_cursor: {:run, "flow"}}
      {state, effects} = press(state, ctrl("c"))
      assert stops(effects) == [] and is_binary(state.quit_armed)
    end

    test "stops the opened run, and clears a draft first" do
      state = many() |> view({:entry, @swarm}) |> type("no")
      {state, effects} = press(state, ctrl("c"))
      assert stops(effects) == [] and text(state) == ""
      {_state, effects} = press(state, ctrl("c"))
      assert stops(effects) == ["swarm"]
    end
  end

  describe "opening a conversation" do
    test "with a live swarm shows All runs, at launch too" do
      state = open([ended(run("chat", :chat, 1)), run("swarm", :swarm, 2)])
      assert state.main_view == :runs and state.main_view_for == "c"
      assert state.notice == nil
    end

    test "with a live swarm shows All runs, gone to from Activity's list too" do
      state = many() |> view({:entry, :assistant}) |> update!({:navigate, :activity})
      runs = Map.values(state.read_model.runs)

      state = update!(%{state | focus: "main"}, {:navigate, {:conversation, "c"}})
      assert %{main_view: :stream, main_view_for: nil} = state

      {state, _} = watch_ready(state, runs)
      assert %{main_view: :runs, main_view_for: "c"} = state
      # Its arrows choose a run at once.
      assert press!(state, @down).runs_cursor == @swarm
    end

    test "at launch keeps the focus the launch asked for" do
      runs = [ended(run("chat", :chat, 1)), run("swarm", :swarm, 2)]
      assert %{main_view: :runs, focus: "main"} = open(runs, init: [focus: "main"])
    end

    test "shows the chat when nothing beside it is live" do
      chat = open([run("chat", :chat, 1), ended(run("swarm", :swarm, 2))])
      assert MainView.of(chat) == {:entry, :assistant}

      # A research has a conversation of its own and never draws the eye.
      research = open([run("chat", :chat, 1), run("deep", :research, 2)])
      assert MainView.of(research) == {:entry, :assistant}
      assert open([run("swarm", :swarm, 2)]).main_view == :stream
    end

    test "waits for that conversation's own snapshot" do
      runs = [ended(run("chat", :chat, 1)), run("swarm", :swarm, 2)]
      state = booting() |> put_runs(runs)

      assert %{main_view: :stream, main_view_for: nil} =
               update!(state, {:terminal_focus, :lost, 0})
    end

    test "a resync does not move the view" do
      state = many() |> view({:entry, :assistant})
      runs = Map.values(state.read_model.runs)
      {state, _} = watch_ready(state, runs, %{}, 9)
      assert state.main_view == {:entry, :assistant}
    end

    # The list's order changes when a run ends or the chat begins, and Ctrl-C and
    # a message go by the selection: it is an entry from the first moment on.
    test "selects the first run there is, whatever becomes of the order" do
      lead = &agent(&1, &2, &3, role: :lead, depth: 0)
      one = run("one", :swarm, 1)
      agents = [lead.("lead1", "one", 1), lead.("lead2", "two", 2)]
      opened = open([one, run("two", :swarm, 2)], agents: agents)

      # The other way into All runs: a second swarm where there is no assistant.
      alone = open([one], agents: agents)
      assert alone.main_view == :stream and alone.runs_cursor == nil
      grown = deliver(alone, :workspace, run("two", :swarm, 2))

      for state <- [opened, grown] do
        assert MainView.of(state) == :runs and state.runs_cursor == {:run, "one"}
        assert %{to: {:lead, "one", "lead1"}, name: "Swarm 1"} = MainView.target(state)

        over = deliver(state, :workspace, %{ended(one) | revision: 4})
        assert [{:run, "two"}, {:run, "one"}] = Enum.map(MainView.entries(over), & &1.key)
        assert MainView.selected(over).key == {:run, "one"}

        assert %{to: {:about, "one"}, name: "Swarm 1"} =
                 MainView.target(over)

        {quit, effects} = press(over, ctrl("c"))
        assert stops(effects) == [] and is_binary(quit.quit_armed)

        chat = deliver(state, :workspace, run("chat", :chat, 3, parent_run_id: "one"))
        assert hd(MainView.entries(chat)).key == :assistant
        assert MainView.selected(chat).key == {:run, "one"}
        {_state, effects} = press(chat, ctrl("c"))
        assert stops(effects) == ["one"]
      end
    end

    test "a selected run that is gone gives way to the first one, for good" do
      state = %{view(many(), :runs) | runs_cursor: {:run, "gone"}}
      assert deliver(state, :workspace, run("swarm", :swarm, 2)).runs_cursor == :assistant
    end

    test "another one starts afresh, and Alt-Left restores the opened run" do
      state = %{many() | runs_cursor: @swarm, agent_cursor: "reader"} |> view({:entry, @swarm})

      away = update!(state, {:navigate, {:conversation, "d"}})

      assert Map.take(away, @view) == %{
               main_view: :stream,
               main_view_for: nil,
               runs_cursor: nil,
               runs_offset: 0,
               runs_message: nil,
               agent_cursor: nil,
               runs_side?: false
             }

      back = update!(away, :back)
      assert back.main_view == {:entry, @swarm} and back.agent_cursor == "reader"
      assert back.main_view_for == "c"

      # The snapshot that arrives now leaves the restored view alone.
      {back, _} = watch_ready(back, Map.values(state.read_model.runs))
      assert back.main_view == {:entry, @swarm}
    end

    test "back to Activity leaves no conversation behind" do
      state =
        many() |> update!({:navigate, :activity}) |> update!({:navigate, {:conversation, "c"}})

      assert update!(state, :back).main_view_for == nil
    end
  end

  describe "a run that starts" do
    defp reading do
      # The user reads the chat beside an ended swarm.
      open([run("chat", :chat, 1), ended(run("swarm", :swarm, 2))])
    end

    test "from the assistant is announced once and moves nothing, whichever watch is first" do
      theirs = run("more", :swarm, 3, parent_run_id: "chat")

      for {first, second} <- [shell: :workspace, workspace: :shell] do
        state = deliver(reading(), first, theirs)
        assert MainView.of(state) == {:entry, :assistant}
        assert notice(state) == "Swarm 2 started. Esc shows all runs."

        state = deliver(%{state | notice: nil}, second, theirs)
        assert state.notice == nil and MainView.of(state) == {:entry, :assistant}
      end

      state = deliver(view(reading(), :runs), :workspace, theirs)
      assert notice(state) == "Swarm 2 started." and state.main_view == :runs
    end

    test "is not announced by a snapshot, by a user's own run or as an author's workflow" do
      theirs = run("more", :swarm, 3, parent_run_id: "chat")
      runs = Map.values(reading().read_model.runs)
      assert elem(watch_ready(reading(), [theirs | runs], %{}, 4), 0).notice == nil
      assert deliver(reading(), :workspace, run("mine", :swarm, 3)).notice == nil

      elsewhere = run("far", :swarm, 3, parent_run_id: "x", conversation_id: "d")
      assert deliver(reading(), :shell, elsewhere).notice == nil

      author = run("author", :chat, 3, title: "/create-workflow find outdated packages")
      state = deliver(reading(), :workspace, author)
      flow = run("flow", :workflow, 4, parent_run_id: "author")
      assert deliver(state, :workspace, flow).notice == nil
    end

    test "/swarm typed by the user moves the view, run delta first or answer first" do
      mine = run("mine", :swarm, 3)

      for order <- [:answer_first, :delta_first] do
        {state, effects} = reading() |> type("/swarm compare three queue libraries") |> send()
        [request] = requests(effects)

        state =
          if order == :answer_first do
            state = accept(state, request, "mine")
            assert MainView.of(state) == {:entry, :assistant}
            deliver(state, :workspace, mine)
          else
            state = deliver(state, :shell, mine)
            assert MainView.of(state) == {:entry, :assistant}
            accept(state, request, "mine")
          end

        assert %{main_view: :runs, runs_cursor: {:run, "mine"}, sent_turn: nil} = state
        assert state.notice == nil
      end
    end

    test "a message to the assistant leaves the view alone" do
      {state, effects} = reading() |> type("hello") |> send()
      [request] = requests(effects)
      state = state |> accept(request, "next") |> deliver(:workspace, run("next", :chat, 3))
      assert MainView.of(state) == {:entry, :assistant}
    end

    test "a retried swarm moves the view, also out of select mode" do
      failed = ended(run("swarm", :swarm, 2), :failed)
      state = open([run("chat", :chat, 1), failed]) |> press!(ctrl("t"))
      assert state.focus == "main"

      {state, effects} = update(state, {:invoke, {:retry_run, "swarm", 3}, "retry"})
      [request] = requests(effects)
      again = run("again", :swarm, 3)

      waiting = accept(state, request, "again")
      assert waiting.sent_turn == {"c", "again"}
      assert %{main_view: :runs, focus: "composer"} = deliver(waiting, :workspace, again)

      state = state |> deliver(:workspace, again) |> accept(request, "again")
      assert %{main_view: :runs, runs_cursor: {:run, "again"}, focus: "composer"} = state
    end

    test "under a page too: the arrows choose once it has closed" do
      reading = put_agents(reading(), [agent("helper", "chat", 1)])
      {state, effects} = reading |> type("/swarm compare three queue libraries") |> send()
      [request] = requests(effects)
      state = press!(state, ctrl("t"))
      assert state.focus == "main"

      # A page, a page over a page, Settings, an agent, and a page over an agent.
      page = {:open_layer, {:library, :workflows}}
      agent = {:overlay_open, "chat", "helper"}

      for covers <- [
            [page],
            [page, {:open_layer, :help}],
            [{:settings_open, nil}],
            [agent],
            [agent, {:open_layer, :help}]
          ] do
        covered = Enum.reduce(covers, state, &update!(&2, &1))
        refute State.surface(covered) == :shell

        # Closed at once it gives select mode back, as before.
        assert uncover(covered).focus == "main"

        arrived =
          covered |> accept(request, "mine") |> deliver(:workspace, run("mine", :swarm, 3))

        assert arrived.main_view == :runs
        assert State.surface(arrived) == State.surface(covered)

        shell = uncover(arrived)
        assert shell.focus == "composer" and shell.main_view == :runs
        assert press!(shell, @enter).main_view == {:entry, {:run, "mine"}}
      end
    end

    defp uncover(state) do
      if State.surface(state) == :shell, do: state, else: uncover(press!(state, @esc))
    end

    test "an opened swarm's first agent ends select mode, whose rows are gone" do
      state = open([run("chat", :chat, 1), run("swarm", :swarm, 2)])
      state = state |> view({:entry, @swarm}) |> press!(ctrl("t"))
      assert state.focus == "main"

      state = deliver_agent(state, agent("lead", "swarm", 2, role: :lead, depth: 0))
      assert Map.has_key?(state.read_model.agents, "lead") and state.focus == "main"

      state = deliver_agent(state, agent("reader", "swarm", 3))
      assert MainView.agents_body?(state) and state.focus == "composer"
    end

    test "a retried chat turn is not kept as an unseen one" do
      state = open([ended(run("chat", :chat, 1), :failed)])
      {state, effects} = update(state, {:invoke, {:retry_run, "chat", 3}, "retry"})
      assert accept(state, hd(requests(effects)), "again").sent_turn == nil
    end

    test "a workflow started or resumed from its page moves the view" do
      flow = run("mine", :workflow, 3)

      for origin <- [{:feature, :workflows}, {:feature_form, :workflows}],
          action <- [:start, :resume],
          order <- [:answer_first, :delta_first] do
        state = reading()
        scope = state.watches.workspace.scope

        request = %Request{
          request_id: "command",
          kind: {:feature_command, :workflows, action, "outdated-packages", %{}},
          scope: scope,
          generation: scope.generation,
          origin: origin,
          deadline: 30_000,
          expected_response: :outcome
        }

        state = %{state | requests: %{"command" => request}}

        state =
          if order == :answer_first,
            do: state |> accept(request, "mine") |> deliver(:workspace, flow),
            else: state |> deliver(:workspace, flow) |> accept(request, "mine")

        assert %{main_view: :runs, runs_cursor: {:run, "mine"}, sent_turn: nil} = state
      end
    end
  end

  describe "the old ways to a run" do
    test "the palette, the dashboard and Alt-2 open the entry, not the run view" do
      for kind <- [:run_palette, :runs_dashboard] do
        state = many() |> view(:runs) |> update!({:open_layer, {kind, "layer"}})
        state = %{state | focus: "swarm"}
        table = %{"row" => {:local, {:navigate, {:run, "swarm"}}}}
        {:ok, action} = Keymap.resolve(@enter, state, table)
        state = update!(state, action)
        assert state.layers == [] and state.main_view == {:entry, @swarm}
        assert state.destination == {:conversation, "c"}
      end

      # The place in the side list: the assistant, the live swarm, the workflow.
      state = view(many(), :runs)
      assert press!(state, alt("2")).main_view == {:entry, @swarm}
      assert press!(state, alt("3")).main_view == {:entry, {:run, "flow"}}
      assert press!(state, alt("4")) == state

      opened = state |> update!({:open_layer, {:runs_dashboard, "layer"}}) |> press!(alt("2"))
      assert opened.layers == [] and opened.main_view == {:entry, @swarm}
    end

    # No destination changes, which is what closes Home everywhere else.
    test "over Home they close it: the run would open underneath" do
      home = many(init: [home?: true])
      assert State.surface(home) == :home
      asked = home.home.overview_request
      assert is_binary(asked)

      dashboard = press!(home, ctrl("g"))
      {_scene, table} = Projector.project(dashboard)
      {:ok, action} = Keymap.resolve(@enter, dashboard, table)
      assert action == {:navigate, {:run, "swarm"}}

      {:ok, tab} = Keymap.resolve(alt("2"), dashboard, table)

      for {state, action} <- [
            {dashboard, action},
            {dashboard, tab},
            {home, {:main_view, {:open, @swarm}}}
          ],
          # Also when it is the entry that was open before Home.
          state <- [state, view(state, {:entry, @swarm})] do
        {state, effects} = update(state, action)
        assert State.surface(state) == :shell and state.home == nil
        assert state.main_view == {:entry, @swarm}
        assert {:cancel_request, asked} in effects
        refute Map.has_key?(state.requests, asked)
      end

      # Nothing opens: Home stays.
      assert update!(home, {:main_view, {:open, {:run, "gone"}}}).home != nil
      assert update!(home, {:main_view, {:open, {:research, "r"}}}).home != nil
    end

    test "a hint digit opens the entry" do
      state = many() |> view({:entry, :assistant}) |> press!(ctrl("f"))

      {digit, _} =
        Enum.find(state.hint.labels, fn {_label, target} -> target == {:run, "swarm"} end)

      state = press!(state, letter(digit))
      assert state.hint == nil and state.main_view == {:entry, @swarm}
    end

    test "a message typed in an opened run goes to that run" do
      state = many() |> view(:runs) |> press!(alt("2")) |> type("hello")
      send = {:intent, {:dispatch, :send, "hello", :main, []}}

      assert {:ok, {:invoke, {:steer, "swarm", "lead", "hello", []}, _}} =
               Keymap.resolve(@enter, state, %{"send" => send})
    end

    test "g t and g T step through the entries and wrap" do
      state = %{view(many(), {:entry, @swarm}) | focus: "main"}
      next = update!(state, {:run_tab, :next})
      assert next.main_view == {:entry, {:run, "flow"}} and next.focus == "composer"
      assert update!(next, {:run_tab, :next}).main_view == {:entry, :assistant}
      assert update!(state, {:run_tab, :previous}).main_view == {:entry, :assistant}
    end

    test "a run of another conversation keeps its run view" do
      far = run("far", :swarm, 9, conversation_id: "d")
      state = many()
      state = put_runs(state, [far | Map.values(state.read_model.runs)])
      assert update!(state, {:navigate, {:run, "far"}}).destination == {:run, "far"}
    end

    test "opening a run closes the agent overlay over it" do
      state = many() |> view({:entry, @swarm}) |> update!({:overlay_open, "swarm", "reader"})
      state = press!(state, alt("1"))
      assert state.overlay == nil and state.main_view == {:entry, :assistant}
    end

    test "a research opens its page and leaves the view alone" do
      state = many() |> view({:entry, @swarm}) |> update!({:main_view, {:open, {:research, "r"}}})
      assert [{:library, :research}] = state.layers
      assert state.main_view == {:entry, @swarm}
    end

    # The pages share one `state.library`: a second one under or over the first
    # is a page without a body once one of them closes.
    test "one page is open at a time, whatever asks for another" do
      state = many() |> view(:runs) |> put_researches([research("r")])
      assert Enum.at(MainView.entries(state), 2).key == {:research, "r"}
      research = {:library, :research}
      drawn = fn state -> assert {%{}, %{}} = Projector.project(state) end

      page = press!(state, alt("3"))
      assert page.layers == [research]
      drawn.(page)

      # Asked for again it stays as it is.
      assert press(page, alt("3")) == {page, []}

      workflows = update!(state, {:open_layer, {:library, :workflows}})
      other = press!(workflows, alt("3"))
      assert other.layers == [research] and other.library.feature == :research
      drawn.(other)

      # From the palette over a page, as from its rows.
      for {feature, layers} <- [research: [research], workflows: [{:library, :workflows}]] do
        palette = update!(page, {:open_layer, {:switcher, "palette"}})
        picked = update!(palette, {:open_layer, {:library, feature}})
        assert picked.layers == layers and picked.library.feature == feature
        drawn.(picked)
      end

      for state <- [page, press!(page, alt("3")), other] do
        shell = press!(state, @esc)
        assert %{layers: [], library: nil, focus: "composer"} = shell
        drawn.(shell)
      end
    end

    test "a form over a page keeps what is typed into it" do
      state = many() |> view(:runs) |> put_researches([research("r")])
      {page, [{:query, query}]} = update(state, {:open_layer, {:library, :schedules}})
      body = %DTO.LibrarySnapshot{feature: :schedules, request_id: query.request_id}
      {page, []} = Library.response(page, query, body)
      form = page |> update!({:open_layer, {:feature_form, :schedules, "new"}}) |> type("nightly")
      assert FeatureForm.value(form, "name") == "nightly"

      over = press!(form, alt("3"))
      assert over.layers == form.layers and FeatureForm.value(over, "name") == "nightly"
      assert {%{}, %{}} = Projector.project(over)
    end
  end

  test "only the known steps and well-formed keys are actions" do
    valid = [
      {:move, :up},
      {:move, :down},
      :open,
      :back,
      :side,
      {:open, :assistant},
      {:open, {:run, "r"}},
      {:open, {:research, "r"}}
    ]

    for op <- valid, do: assert(Action.validate({:main_view, op}) == {:ok, {:main_view, op}})

    for op <- [{:move, :next}, {:open, :all}, {:open, {:run, ""}}, {:open, {:goal, "r"}}, :close],
        do: assert(Action.validate({:main_view, op}) == {:error, :invalid_action})
  end

  test "says only why a message cannot go to a run yet" do
    for why <- [:loading, :starting, :images, :too_long],
        do: assert(Action.validate({:send_held, why}) == {:ok, {:send_held, why}})

    assert Action.validate({:send_held, "loading"}) == {:error, :invalid_action}
  end

  describe "the footer" do
    test "says the keys of the view over an empty draft" do
      state = %{view(many(), :runs) | runs_cursor: @swarm}

      keys = {"Ctrl-/", "keys"}
      mode = {"Ctrl-Y", "mode"}

      assert Status.composer_hints(state) ==
               [{"↑↓", "choose run"}, {"Enter", "open"}, {"Ctrl-C", "stop Swarm"}, keys]

      assert Status.composer_hints(%{state | runs_cursor: :assistant}) ==
               [{"↑↓", "choose run"}, {"Enter", "open"}, mode, keys]

      assert Status.composer_hints(view(state, {:entry, @swarm})) == [
               {"↑↓", "choose agent"},
               {"Enter", "open"},
               {"Esc", "back"},
               {"Ctrl-G", "runs"},
               {"Ctrl-C", "stop"},
               keys
             ]

      assert Status.composer_hints(view(state, {:entry, :assistant})) ==
               [{"Esc", "back"}, {"Ctrl-G", "runs"}, mode, keys]

      side = state |> view({:entry, @swarm}) |> press!(ctrl("g"))

      assert Status.composer_hints(side) ==
               [{"↑↓", "choose run"}, {"Enter", "open"}, {"Esc", "close list"}]
    end

    # In NORMAL the arrows do nothing there: `j` and `k` choose.
    test "says the keys of vim's NORMAL in NORMAL" do
      state = %{view(many(), :runs) | runs_cursor: @swarm, keymap: :vim}
      normal = %{state | vim: %Vim{mode: :normal}}
      opened = view(normal, {:entry, @swarm})

      assert Status.composer_hints(normal) ==
               [
                 {"j/k", "choose run"},
                 {"Enter", "open"},
                 {"Ctrl-C", "stop Swarm"},
                 {"Ctrl-/", "keys"}
               ]

      assert drawn(normal, 170) == ["j/k", "Enter", "Ctrl-C", "Ctrl-/"]
      assert drawn(opened, 170) == ["j/k", "Enter", "Esc", "Ctrl-G", "Ctrl-C", "Ctrl-/"]
      assert drawn(opened, 60) == ["j/k", "Enter", "Esc"]

      assert drawn(view(normal, {:entry, :assistant}), 170) == [
               "Esc",
               "Ctrl-G",
               "Ctrl-Y",
               "Ctrl-/"
             ]

      assert drawn(%{state | vim: %Vim{mode: :insert}}, 170) ==
               ["↑↓", "Enter", "Ctrl-C", "Ctrl-/"]

      # Each does what the row says.
      for key <- [@up, @down], do: assert(Keymap.resolve(key, normal, %{}) == :ignore)
      assert Keymap.resolve(letter("j"), normal, %{}) == {:ok, {:main_view, {:move, :down}}}
      assert press!(normal, @enter).main_view == {:entry, @swarm}
      assert press!(opened, @esc).main_view == :runs
    end

    test "over a draft Esc still says what it does" do
      state = many() |> view({:entry, @swarm}) |> type("hello")
      assert Composer.esc_action(state) == :back
      assert [{"Esc", "back"}, {"Enter", _} | _] = Status.composer_hints(state)

      state = view(state, :runs)
      assert Composer.esc_action(state) == :none
      assert [{"Enter", _} | _] = Status.composer_hints(state)
    end

    # The keys of the hints the status row draws at this width.
    defp drawn(state, columns) do
      state = update!(state, {:resize, %Size{columns: columns, rows: 40}})
      row = state |> SwarmCodeCLI.Cli020EHelpers.screen() |> List.last()

      for {key, words} <- Status.composer_hints(state),
          String.contains?(row, key <> " " <> words),
          do: key
    end

    test "draws as many of them as fit, in their order, and always the way back" do
      state = %{view(many(), {:entry, @swarm}) | runs_cursor: @swarm}
      all = ["↑↓", "Enter", "Esc", "Ctrl-G", "Ctrl-C", "Ctrl-/"]
      assert drawn(state, 170) == all
      assert drawn(state, 80) == Enum.drop(all, -1)
      assert drawn(state, 60) == ["↑↓", "Enter", "Esc"]
      assert drawn(view(state, :runs), 60) == ["↑↓", "Enter", "Ctrl-C"]
      assert drawn(press!(state, ctrl("g")), 120) == ["↑↓", "Enter", "Esc"]

      # Beside long facts fewer fit; those that go are the last ones.
      long =
        Map.put(state.read_model.snapshots.workspace, :chat_model, "a-model-with-a-long-name")

      state = put_in(state.read_model.snapshots[:workspace], long)
      assert drawn(state, 110) == Enum.drop(all, -1)
      assert drawn(state, 100) == ["↑↓", "Enter", "Esc", "Ctrl-G"]
      assert drawn(state, 80) == ["↑↓", "Enter", "Esc"]
      assert drawn(state, 70) == ["↑↓", "Esc"]
    end
  end

  test "an agent's page goes back to the chat only where that is all there is" do
    alone = update!(one(), {:overlay_open, "chat", "helper"})
    beside = many() |> view({:entry, @swarm}) |> update!({:overlay_open, "swarm", "reader"})
    gone = &%{&1 | read_model: %{&1.read_model | agents: %{}}}

    for state <- [alone, gone.(alone)],
        do: assert(Enum.any?(SwarmCodeCLI.Cli020EHelpers.screen(state), &(&1 =~ "back to chat")))

    for state <- [beside, gone.(beside)] do
      rows = SwarmCodeCLI.Cli020EHelpers.screen(state)
      assert Enum.any?(rows, &(&1 =~ "Esc back"))
      refute Enum.any?(rows, &(&1 =~ "back to chat"))
    end
  end

  test "the surface of the shell never changes" do
    for main_view <- [:runs, {:entry, @swarm}],
        do: assert(State.surface(view(many(), main_view)) == :shell)
  end

  # The DTO the notices read (a made-up one must be a real one).
  test "the made-up runs are valid" do
    for run <- Map.values(many().read_model.runs),
        do: assert(DTO.RunSummary.validate(run) == {:ok, run})
  end
end
