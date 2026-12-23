defmodule SwarmCodeCLI.UI.MainViewTest do
  @moduledoc """
  Runs in frames, stage 3: a conversation's runs as entries, which of them is
  on screen, and what its bar and its count say (`UI.MainView`).
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.UI.MainViewHelpers

  alias SwarmCodeCLI.UI.DataSource.DTO.{NeedsYou, Phase, PlanItem}
  alias SwarmCodeCLI.Cli020EHelpers
  alias SwarmCodeCLI.UI.{MainView, Pass73Helpers}
  alias SwarmCodeCLI.UI.Projector.{Panel, Support}
  alias SwarmCodeCLI.UI.Projector.Panel.Draw

  defp names(state), do: Enum.map(MainView.entries(state), & &1.name)
  defp keys(state), do: Enum.map(MainView.entries(state), & &1.key)
  defp entry(state, key), do: Enum.find(MainView.entries(state), &(&1.key == key))
  defp part_states(state, key), do: Enum.map(parts(state, key), & &1.state)
  defp parts(state, key), do: MainView.parts(state, entry(state, key))
  defp count(state, key), do: MainView.count(state, entry(state, key))

  # The entry of one run beside an ended chat turn.
  defp beside(run, opts \\ []), do: open([ended(run("chat", :chat, 1)), run], opts)

  describe "entries" do
    test "chat turns, judged turns and compactions fold into one" do
      state =
        open([
          ended(run("ask", :chat, 1)),
          ended(run("compact", :chat, 2, title: "/compact")),
          run("judged", :chat, 3, consensus: true, request: "pick a queue library"),
          ended(run("votes", :consensus, 4))
        ])

      assert [entry] = MainView.entries(state)
      assert %{key: :assistant, kind: :assistant, name: "Assistant"} = entry
      assert entry.role == :run_assistant and entry.mark == Draw.mark(:assistant, state)
      assert Enum.map(entry.runs, & &1.id) == ~w(ask compact judged votes)

      # The newest live turn stands for them all.
      assert entry.run.id == "judged" and entry.request == "pick a queue library"
      assert entry.started_at == 3_000 and entry.finished_at == nil
      refute MainView.many?(state)
    end

    test "with no live turn the newest one stands for the assistant" do
      state = open([ended(run("one", :chat, 1)), ended(run("two", :chat, 2), :failed, 2_900)])
      assert [%{run: %{id: "two"}, state: :failed, finished_at: 2_900}] = MainView.entries(state)
    end

    test "a turn the engine started has the title of the last one the user typed" do
      internal = "[workflow nightly check finished]\nIt keeps its jobs. Results:"

      runs = [
        ended(run("first", :chat, 1, title: "/plan the release")),
        ended(run("typed", :chat, 2, title: "look at the queue notes")),
        ended(run("flow", :workflow, 3, title: "/nightly-check")),
        run("follow", :chat, 4, title: internal, parent_run_id: "flow", started_at: 9_000)
      ]

      # It works and counts the time of the turn that runs, whoever started it.
      assert %{request: "look at the queue notes", run: %{id: "follow"}, state: :working} =
               assistant = entry(open(runs), :assistant)

      assert assistant.started_at == 9_000

      # Two of them, and the last one has ended.
      later = ended(run("later", :chat, 5, title: internal, parent_run_id: "flow"))
      assert entry(open(runs ++ [later]), :assistant).request == "look at the queue notes"

      # A question beside a turn that works does not take its title.
      side = ended(run("side", :chat, 5, title: "/btw which port is it"))
      live = Enum.map(runs, &if(&1.id == "typed", do: %{&1 | state: :running}, else: &1))
      live = Enum.reject(live, &(&1.id == "follow"))
      assert entry(open(live ++ [side]), :assistant).request == "look at the queue notes"

      # The typed turns are no longer among the newest: its own words, as such.
      assert entry(open(Enum.drop(runs, 2)), :assistant).request == "It keeps its jobs. Results:"
    end

    test "the messages a fork copied are the assistant's, whatever else runs here" do
      copied = [
        item("q", "q", 90, role: :user, text: "how does the queue drain?", created_sequence: 1),
        item("a", "q", 90, text: "One item at a time.", created_sequence: 2)
      ]

      fork = put_items(open([]), copied)
      assert [%{key: :assistant, run: nil, state: :done} = entry] = MainView.entries(fork)
      assert entry.request == "how does the queue drain?"
      assert MainView.of(fork) == :stream and Support.run(fork) == nil
      assert MainView.entries(open([])) == []

      swarms = [run("one", :swarm, 3), run("two", :swarm, 4)]
      state = put_items(open(swarms), copied)
      assert keys(state) == [:assistant, {:run, "one"}, {:run, "two"}]

      # Every view draws, and the opened assistant has them.
      for view <- [:runs, {:entry, :assistant}, {:entry, {:run, "one"}}] do
        text = Cli020EHelpers.screen_text(%{state | main_view: view})
        assert text =~ "how does the queue drain?"
        if view == {:entry, :assistant}, do: assert(text =~ "One item at a time.")
      end

      chosen = %{state | main_view: :runs, runs_cursor: :assistant}
      assert MainView.stop_target(chosen) == nil
      assert MainView.target(chosen).to == :assistant

      # Its first own turn takes them over.
      state = put_items(open([run("ask", :chat, 5) | swarms]), copied)
      assert [%{key: :assistant, run: %{id: "ask"}} | _] = MainView.entries(state)
    end

    test "three judged turns alone are one entry" do
      state = open(for n <- 1..3, do: ended(run("judged-#{n}", :chat, n, consensus: true)))
      assert keys(state) == [:assistant]
    end

    test "a workflow's author and the workflow it started are one entry" do
      author =
        run("author", :chat, 2, title: "/create-workflow find outdated packages")

      state = open([ended(run("chat", :chat, 1)), author])

      assert %{kind: :workflow, name: "Workflow", role: :run_workflow} =
               entry(state, {:run, "author"})

      assert entry(state, {:run, "author"}).request == "find outdated packages"
      assert entry(state, {:run, "author"}).run.id == "author"

      workflow = run("flow", :workflow, 3, parent_run_id: "author", title: "outdated-packages")
      state = open([ended(run("chat", :chat, 1)), ended(author), workflow])

      assert keys(state) == [:assistant, {:run, "author"}]

      assert %{run: %{id: "flow"}, state: :working, request: "find outdated packages"} =
               entry(state, {:run, "author"})

      assert entry(state, {:run, "author"}).started_at == 2_000
      assert MainView.key_of(state, "flow") == {:run, "author"}
    end

    test "a workflow the user started alone is its own entry" do
      state = beside(run("flow", :workflow, 2, title: "outdated-packages"))
      assert %{kind: :workflow, request: "outdated-packages"} = entry(state, {:run, "flow"})
    end

    test "the turns of a goal fold, other goals do not" do
      goal = "/goal make the suite green"

      state =
        open([
          ended(run("chat", :chat, 1)),
          ended(run("turn-1", :goal, 2, title: goal)),
          ended(run("side", :swarm, 3)),
          run("turn-2", :goal, 4, title: goal),
          run("other", :goal, 5, title: "/goal write the docs")
        ])

      assert %{run: %{id: "turn-2"}, state: :working, request: "make the suite green"} =
               goal_entry = entry(state, {:run, "turn-1"})

      assert goal_entry.name == "Goal 1" and goal_entry.role == :run_goal
      assert goal_entry.started_at == 2_000 and goal_entry.finished_at == nil
      assert %{name: "Goal 2"} = entry(state, {:run, "other"})
    end

    test "ultra and research rows have a kind, a role and a name" do
      state =
        open([
          run("chat", :chat, 1),
          run("deep", :research, 2),
          run("max", :ultra, 3, title: "/swarm rebuild the index")
        ])

      assert %{kind: :swarm, role: :run_ultra, name: "Ultra", request: "rebuild the index"} =
               entry(state, {:run, "max"})

      assert %{kind: :research, role: :run_research_frame, name: "Research"} =
               entry(state, {:run, "deep"})
    end

    test "numbers appear only when a name repeats, oldest first, and do not move" do
      runs = [run("chat", :chat, 1), run("s1", :swarm, 2), run("flow", :workflow, 3)]
      assert names(open(runs)) == ["Assistant", "Swarm", "Workflow"]

      runs = [run("s2", :swarm, 4) | runs]
      assert names(open(runs)) == ["Assistant", "Swarm 1", "Workflow", "Swarm 2"]

      # The first swarm ends: it moves down and keeps its number.
      runs = Enum.map(runs, &if(&1.id == "s1", do: ended(&1), else: &1))
      assert names(open(runs)) == ["Assistant", "Workflow", "Swarm 2", "Swarm 1"]
    end

    test "the assistant first, then what works by start, then what ended, newest end first" do
      state =
        open([
          run("late", :swarm, 6),
          ended(run("first-end", :swarm, 2), :done, 5_000),
          ended(run("last-end", :swarm, 3), :stopped, 9_000),
          run("asks", :swarm, 4, state: :waiting_question),
          run("held", :swarm, 5, state: :paused),
          ended(run("chat", :chat, 7))
        ])

      assert keys(state) ==
               [:assistant | for(id <- ~w(asks held late last-end first-end), do: {:run, id})]
    end

    test "runs of other conversations and superseded runs never appear" do
      state =
        open([
          run("chat", :chat, 1),
          run("theirs", :swarm, 2, conversation_id: "d"),
          run("rewound", :swarm, 3, state: :superseded)
        ])

      assert keys(state) == [:assistant]
      assert MainView.key_of(state, "theirs") == nil
      assert MainView.entries(%{state | destination: {:run, "chat"}}) == []
      assert MainView.entries(%{state | destination: :activity}) == []
    end

    test "the state of an entry" do
      words = [
        {[state: :waiting_question], :needs_you},
        {[state: :waiting_approval], :needs_you},
        {[needs_you: [%NeedsYou{}]], :needs_you},
        {[state: :queued], :working},
        {[state: :running], :working},
        {[state: :streaming], :working},
        {[state: :retrying], :working},
        {[state: :paused], :paused},
        {[state: :failed], :failed},
        {[state: :stopped], :stopped},
        {[state: :interrupted], :stopped},
        {[state: :done], :done},
        # A finished workflow whose agents all failed reads failed (D8).
        {[state: :done, all_failed: true], :failed}
      ]

      for {fields, state} <- words do
        assert entry(beside(run("flow", :workflow, 2, fields)), {:run, "flow"}).state == state,
               inspect(fields)
      end

      swarm = run("swarm", :swarm, 2, state: :done, all_failed: true)
      assert entry(beside(swarm), {:run, "swarm"}).state == :done
    end
  end

  describe "the view" do
    test "one entry has no view to choose, whatever the fields say" do
      state = open([run("one", :chat, 1), run("two", :chat, 2)])

      for view <- [:stream, :runs, {:entry, :assistant}, {:entry, {:run, "gone"}}] do
        state = %{state | main_view: view, runs_side?: true}
        assert MainView.of(state) == :stream
        refute MainView.side?(state) or MainView.keys?(state) or MainView.choosing?(state)
        assert MainView.opened(state) == nil and MainView.current(state).key == :assistant

        # A research of another chat of the project is no second one.
        foreign = put_researches(state, [research("7")])
        assert MainView.of(foreign) == :stream
        assert MainView.entries(foreign) == MainView.entries(state)
        refute MainView.side?(foreign) or MainView.keys?(foreign) or MainView.choosing?(foreign)
      end

      assert MainView.current(open([])) == nil
      assert MainView.current(put_researches(open([]), [research("7")])) == nil
    end

    test "with many entries the chat is the opened assistant" do
      state = %{open([run("chat", :chat, 1), run("swarm", :swarm, 2)]) | main_view: :stream}
      assert MainView.of(state) == {:entry, :assistant}
      assert MainView.current(state).key == :assistant

      assert MainView.of(%{state | main_view: {:entry, {:run, "swarm"}}}) ==
               {:entry, {:run, "swarm"}}

      assert MainView.of(%{state | main_view: :runs}) == :runs
      assert MainView.of(%{state | destination: {:run, "chat"}}) == :stream
    end

    test "a key that is gone, a research and no assistant fall back to All runs" do
      state = open([run("chat", :chat, 1), run("swarm", :swarm, 2)])
      assert MainView.of(%{state | main_view: {:entry, {:run, "gone"}}}) == :runs
      assert MainView.of(%{state | main_view: {:entry, {:research, "r"}}}) == :runs

      state = open([run("one", :swarm, 1), run("two", :swarm, 2)])
      assert MainView.of(%{state | main_view: :stream}) == :runs
    end

    test "the cursor is a key: nil, All runs and a gone key select the first entry" do
      state = %{open([run("chat", :chat, 1), run("swarm", :swarm, 2)]) | main_view: :runs}

      for cursor <- [nil, :all, {:run, "gone"}],
          do: assert(MainView.selected(%{state | runs_cursor: cursor}).key == :assistant)

      state = %{state | runs_cursor: {:run, "swarm"}}
      assert MainView.selected(state).key == {:run, "swarm"}
      assert MainView.current(state).key == {:run, "swarm"}
    end

    test "with the side list on, its cursor is what every key means" do
      state = open([run("chat", :chat, 1), run("swarm", :swarm, 2)])
      state = %{state | main_view: {:entry, :assistant}, runs_side?: true}
      assert MainView.side?(state)

      assert MainView.current(%{state | runs_cursor: {:run, "swarm"}}).key == {:run, "swarm"}
      assert MainView.current(%{state | runs_cursor: :all}).key == :assistant
      refute MainView.side?(%{state | main_view: :runs})
    end

    test "there is no side list where the panel does not draw it" do
      runs = [run("chat", :chat, 1), run("swarm", :swarm, 2)]
      on = fn state -> %{state | main_view: {:entry, :assistant}, runs_side?: true} end

      assert MainView.side?(on.(open(runs)))
      refute MainView.side?(on.(%{open(runs) | panel_mode: :hidden}))
      refute MainView.side?(on.(open(runs, columns: 100)))
      # `/diff` docks the changes in its place.
      refute MainView.side?(on.(%{open(runs) | tabs: %{inspector: :changes}}))
    end

    test "an automatic panel shows itself for many entries, and nothing loops" do
      runs = [run("chat", :chat, 1), run("swarm", :swarm, 2)]
      state = %{open(runs) | panel_mode: :auto, main_view: {:entry, :assistant}, runs_side?: true}

      assert Panel.auto_shown?(state) and MainView.side?(state)
      assert Support.run(state).id == "chat"
      refute Panel.auto_shown?(%{open([run("chat", :chat, 1)]) | panel_mode: :auto})
    end

    test "an opened swarm or workflow with agents is drawn agent by agent" do
      runs = [run("chat", :chat, 1), run("swarm", :swarm, 2), run("goal", :goal, 3)]

      agents = [
        agent("lead", "swarm", 1, role: :lead, depth: 0),
        agent("reader", "swarm", 2),
        agent("helper", "goal", 3)
      ]

      opened = fn state, key -> %{state | main_view: {:entry, key}} end

      state = open(runs, agents: agents)
      assert MainView.agents_body?(opened.(state, {:run, "swarm"}))

      assert Enum.map(MainView.agents(state, entry(state, {:run, "swarm"})), & &1.id) == [
               "reader"
             ]

      refute MainView.agents_body?(opened.(state, {:run, "goal"}))
      refute MainView.agents_body?(opened.(state, :assistant))
      refute MainView.agents_body?(%{state | main_view: :runs})

      state = open(runs, agents: Enum.take(agents, 1))
      refute MainView.agents_body?(opened.(state, {:run, "swarm"}))
    end
  end

  describe "Support.run/1" do
    test "is the run every key refers to" do
      runs = [run("chat", :chat, 1), run("s1", :swarm, 2), run("s2", :swarm, 3)]
      state = open(runs)

      assert Support.run(%{state | main_view: :stream}).id == "chat"
      assert Support.run(%{state | main_view: {:entry, {:run, "s1"}}}).id == "s1"

      runs_view = %{state | main_view: :runs}
      assert Support.run(%{runs_view | runs_cursor: {:run, "s1"}}).id == "s1"
      assert Support.run(%{state | destination: {:run, "s2"}}).id == "s2"
    end

    test "with one entry it stays the newest run" do
      state = open([run("one", :chat, 1), ended(run("two", :chat, 2))])
      assert Support.run(state).id == "two"
      assert Support.run(put_researches(state, [research("7")])).id == "two"
      assert MainView.current(state).run.id == "one"
    end
  end

  describe "what the bar and the count say" do
    test "the assistant's plan" do
      plan = fn states -> Enum.map(states, &%PlanItem{text: "step", status: &1}) end

      chat = fn fields ->
        open([run("chat", :chat, 1, fields), run("swarm", :swarm, 2)])
      end

      state = chat.(plan: plan.([:done, :in_progress, :pending, :pending]))
      assert part_states(state, :assistant) == [:ended, :live, :none, :none]
      assert Enum.uniq(Enum.map(parts(state, :assistant), & &1.role)) == [:run_assistant]
      assert count(state, :assistant) == "step 2 of 4"

      state = chat.(plan: plan.([:done, :pending, :pending]))
      assert count(state, :assistant) == "step 2 of 3"

      state = chat.(plan: plan.([:done, :done]), state: :done)
      assert part_states(state, :assistant) == [:ended, :ended]
      assert count(state, :assistant) == "2 of 2 done"

      for {state_word, part} <- [
            {:waiting_question, :waiting},
            {:paused, :waiting},
            {:stopped, :none}
          ] do
        state = chat.(plan: plan.([:in_progress, :pending]), state: state_word)
        assert part_states(state, :assistant) == [part, :none]
      end
    end

    test "a judged turn, and a turn without a plan" do
      chat = fn fields -> open([run("chat", :chat, 1, fields), run("swarm", :swarm, 2)]) end

      state = chat.(consensus: true, round: 2, rounds: 3)
      assert part_states(state, :assistant) == [:ended, :live, :none]
      assert count(state, :assistant) == "round 2 of 3"

      assert part_states(chat.(consensus: true, round: 3, rounds: 3, state: :done), :assistant) ==
               [:ended, :ended, :ended]

      for {run_state, part, words} <- [
            {:running, :live, "no plan"},
            {:waiting_approval, :waiting, "no plan"},
            {:done, :ended, ""},
            {:failed, :fail, ""}
          ] do
        state = chat.(state: run_state)
        assert {part_states(state, :assistant), count(state, :assistant)} == {[part], words}
      end
    end

    test "a swarm has one piece per agent, in start order, without its lead" do
      agents = [
        agent("lead", "swarm", 1, role: :lead, depth: 0),
        agent("fifth", "swarm", 6, state: :queued, panel_state: :queued),
        agent("asks", "swarm", 5, state: :waiting_question, panel_state: :needs_you),
        agent("third", "swarm", 4, state: :failed, panel_state: :failed),
        agent("second", "swarm", 3),
        agent("first", "swarm", 2, state: :done, panel_state: :done)
      ]

      state = beside(run("swarm", :swarm, 2), agents: agents)
      assert part_states(state, {:run, "swarm"}) == [:ended, :live, :fail, :waiting, :none]
      assert count(state, {:run, "swarm"}) == "2 of 5 ended"

      state = beside(run("swarm", :swarm, 2), agents: Enum.take(agents, 1))
      assert part_states(state, {:run, "swarm"}) == [:live]
      assert count(state, {:run, "swarm"}) == "splitting"
    end

    test "yellow is an agent whose own copy has no changes, not one without files" do
      done = [state: :done, panel_state: :done, files_changed: 0]

      agents = [
        agent("nothing", "swarm", 1, done ++ [changes_stat: ""]),
        agent("no copy", "swarm", 2, done ++ [changes_stat: nil]),
        agent("wrote", "swarm", 3, done ++ [changes_stat: "2 files changed"])
      ]

      state = beside(run("swarm", :swarm, 2), agents: agents)
      assert part_states(state, {:run, "swarm"}) == [:warn, :ended, :ended]
      assert count(state, {:run, "swarm"}) == "3 of 3 ended"
    end

    test "the views carry what the frames read, and defaults for an older service" do
      agent =
        agent("a", "swarm", 1, changes_stat: "", calls: "1z", calls_at: 40_000, said: "On it.")

      state = beside(run("swarm", :swarm, 2), agents: [agent])

      assert [
               %{
                 changes_stat: "",
                 calls: "1z",
                 calls_at: 40_000,
                 said: "On it.",
                 started_at: 1_000
               }
             ] =
               MainView.agents(state, entry(state, {:run, "swarm"}))

      bare = Map.drop(agent, [:changes_stat, :calls, :calls_at, :said])
      state = put_agents(state, [bare])

      assert [%{changes_stat: nil, calls: "", calls_at: nil, said: nil}] =
               MainView.agents(state, entry(state, {:run, "swarm"}))
    end

    test "a workflow's phases" do
      phase = fn state, agents -> %Phase{name: "phase", state: state, agent_count: agents} end

      phases = [
        phase.(:failed, 3),
        phase.(:done, 2),
        phase.(:done, 0),
        phase.(:paused, 1),
        phase.(:running, 1),
        phase.(:queued, 0)
      ]

      state = beside(run("flow", :workflow, 2, phases: phases))

      assert part_states(state, {:run, "flow"}) ==
               [:fail, :ended, :none, :waiting, :live, :none]

      assert count(state, {:run, "flow"}) == "2 of 6 phases"

      # At most 13 cells: the last word goes first.
      state = beside(run("flow", :workflow, 2, phases: List.duplicate(phase.(:done, 1), 12)))
      assert count(state, {:run, "flow"}) == "12 of 12"

      # What is cut from the words is not cut from the numbers.
      state = beside(run("goal", :goal, 2, goal_iteration: 10, goal_iterations: 100))
      assert count(state, {:run, "goal"}) == "turn 10"
      assert MainView.progress(state, entry(state, {:run, "goal"})) == {10, 100}
    end

    test "a workflow being written" do
      author = run("author", :chat, 2, title: "/create-workflow find outdated packages")
      state = beside(author)
      assert part_states(state, {:run, "author"}) == [:live]
      assert count(state, {:run, "author"}) == "being written"

      # The turn's own helpers are not the workflow's agents: one piece still.
      helpers = [
        agent("lead", "author", 2, role: :lead, depth: 0),
        agent("reader", "author", 3, state: :done, panel_state: :done),
        agent("writer", "author", 4)
      ]

      state = beside(author, agents: helpers)
      assert part_states(state, {:run, "author"}) == [:live]
      assert count(state, {:run, "author"}) == "being written"

      # It ended and wrote none: the bar and the count still agree.
      state = beside(ended(author, :failed), agents: helpers)
      assert part_states(state, {:run, "author"}) == [:fail]
      assert count(state, {:run, "author"}) == ""
    end

    test "a goal's turns" do
      goal = fn fields -> beside(run("goal", :goal, 2, fields)) end

      state = goal.(goal_iteration: 2, goal_iterations: 4)
      assert part_states(state, {:run, "goal"}) == [:ended, :live, :none, :none]
      assert count(state, {:run, "goal"}) == "turn 2 of 4"

      state = goal.(goal_iteration: 2)
      assert part_states(state, {:run, "goal"}) == [:live]
      assert count(state, {:run, "goal"}) == "turn 2"
    end
  end

  describe "what Ctrl-C stops" do
    test "one entry: the turn in view, as before" do
      state = open([run("one", :chat, 1), run("two", :chat, 2)])
      assert MainView.stop_target(state).id == "two"
      assert MainView.stop_target(put_researches(state, [research("7")])).id == "two"
      assert MainView.stop_target(open([ended(run("one", :chat, 1))])) == nil
    end

    test "many: the newest live run of the entry on screen that was not asked yet" do
      runs = [
        ended(run("chat", :chat, 1)),
        run("author", :chat, 2, title: "/create-workflow find outdated packages"),
        run("flow", :workflow, 3, parent_run_id: "author")
      ]

      state = %{open(runs) | main_view: :runs, runs_cursor: {:run, "author"}}
      assert MainView.stop_target(state).id == "flow"
      assert MainView.stop_target(%{state | stops_asked: ["flow"]}).id == "author"
      assert MainView.stop_target(%{state | stops_asked: ["flow", "author"]}) == nil
      assert MainView.stop_target(%{state | runs_cursor: :assistant}) == nil
    end
  end

  test "the arrows choose only over an empty draft of the shell" do
    state = open([run("chat", :chat, 1), run("swarm", :swarm, 2)])
    state = %{state | main_view: :runs}
    assert MainView.keys?(state) and MainView.choosing?(state)

    refute MainView.keys?(Pass73Helpers.type(state, "x"))
    refute MainView.keys?(%{state | focus: "main"})
    refute MainView.keys?(%{state | layers: [:help]})
    refute MainView.choosing?(%{state | main_view: {:entry, :assistant}})
  end
end
