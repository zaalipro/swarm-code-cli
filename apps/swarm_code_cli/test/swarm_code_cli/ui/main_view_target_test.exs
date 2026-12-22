defmodule SwarmCodeCLI.UI.MainViewTargetTest do
  @moduledoc """
  Runs in frames, stage 6: who gets a message typed now (`MainView.target/1`)
  for every kind and state of the entry on screen. That the service delivers it
  there is `MainViewSendTest`'s property.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.UI.MainViewHelpers

  alias SwarmCodeCLI.UI.MainView

  @today "Type a message, or / for commands…"
  @live [:queued, :running, :streaming, :retrying, :waiting_question, :waiting_approval, :paused]
  @ended [:done, :failed, :stopped]

  # An ended chat turn and `runs`, with the cursor of All runs on `key`.
  defp choose(runs, key, agents \\ []) do
    [ended(run("chat", :chat, 1)) | runs]
    |> open(agents: agents)
    |> Map.merge(%{main_view: :runs, runs_cursor: key})
  end

  defp lead(run), do: agent("lead-" <> run, run, 1, role: :lead, depth: 0)
  defp root(run), do: agent("root-" <> run, run, 1, role: :assistant, depth: 0)
  defp author(id, n), do: run(id, :chat, n, title: "/create-workflow check the links")
  defp in_state(run, state) when state in @ended, do: ended(run, state)
  defp in_state(run, state), do: %{run | state: state}
  defp shown(target), do: Map.take(target, [:to, :key, :name, :hint])

  describe "one entry" do
    test "never steers, whatever it is" do
      for run <- [run("r", :chat, 1), run("r", :swarm, 1), run("r", :goal, 1), author("r", 1)],
          state <- @live ++ @ended do
        state = open([in_state(run, state)], agents: [lead("r")])

        for state <- [state, put_researches(state, [research("7")])],
            do:
              assert(
                shown(MainView.target(state)) ==
                  %{to: :assistant, key: nil, name: "Assistant", hint: @today}
              )
      end
    end
  end

  describe "a swarm" do
    test "that works, waits or is paused has its lead" do
      for state <- @live do
        run = in_state(run("s", :swarm, 2), state)

        assert shown(MainView.target(choose([run], {:run, "s"}, [lead("s")]))) == %{
                 to: {:lead, "s", "lead-s"},
                 key: {:run, "s"},
                 name: "Swarm",
                 hint: "Message the lead"
               }
      end
    end

    test "says when its lead reads the message, once it has agents" do
      agents = [agent("reader", "s", 2), lead("s")]
      target = MainView.target(choose([run("s", :swarm, 2)], {:run, "s"}, agents))
      assert target.to == {:lead, "s", "lead-s"}
      assert target.hint == "Message the lead. It reads this when all its agents are done."
    end

    test "without a loaded agent still names its lead, which is not known yet" do
      target = MainView.target(choose([run("s", :swarm, 2)], {:run, "s"}))
      assert %{to: {:lead, "s", nil}, name: "Swarm", hint: "Message the lead"} = target
    end

    test "that has ended takes no messages" do
      for state <- @ended do
        run = in_state(run("s", :swarm, 2), state)

        assert shown(MainView.target(choose([run], {:run, "s"}, [lead("s")]))) == %{
                 to: :assistant,
                 key: :assistant,
                 name: "Assistant",
                 hint: "Swarm takes no messages. This goes to the assistant."
               }
      end
    end

    test "is named with its number, and the side list's cursor counts" do
      runs = [run("s", :swarm, 2), run("t", :swarm, 3)]
      state = choose(runs, {:run, "t"}, [lead("s"), lead("t")])
      assert %{to: {:lead, "t", "lead-t"}, name: "Swarm 2"} = MainView.target(state)

      opened = %{state | main_view: {:entry, {:run, "s"}}}
      assert MainView.target(opened).name == "Swarm 1"
      assert MainView.target(%{opened | runs_side?: true}).name == "Swarm 2"
      assert MainView.target(%{opened | runs_cursor: :assistant}).name == "Swarm 1"
    end
  end

  test "a live goal has its agent, an ended one none" do
    for state <- @live do
      run = in_state(run("g", :goal, 2), state)

      assert shown(MainView.target(choose([run], {:run, "g"}, [root("g")]))) == %{
               to: {:lead, "g", "root-g"},
               key: {:run, "g"},
               name: "Goal",
               hint: "Message the goal's agent"
             }
    end

    ended = choose([ended(run("g", :goal, 2))], {:run, "g"}, [root("g")])
    assert MainView.target(ended).hint == "Goal takes no messages. This goes to the assistant."
  end

  test "a workflow being written has its author; one that runs has nobody" do
    writing = choose([author("w", 2)], {:run, "w"}, [root("w")])

    assert shown(MainView.target(writing)) == %{
             to: {:lead, "w", "root-w"},
             key: {:run, "w"},
             name: "Workflow",
             hint: "Message the workflow author"
           }

    child = run("x", :workflow, 3, parent_run_id: "w")
    nobody = "Workflow takes no messages. This goes to the assistant."

    for runs <- [
          [ended(author("w", 2)), child],
          [ended(author("w", 2))],
          [run("x", :workflow, 2)]
        ] do
      state = choose(runs, MainView.key_of(open(runs), List.last(runs).id), [root("w")])

      assert %{to: :assistant, key: :assistant, name: "Assistant", hint: hint} =
               MainView.target(state)

      assert hint == nobody
    end

    # It still writes while its workflow runs: a plain message reaches it.
    state = choose([author("w", 2), child], {:run, "w"}, [root("w")])
    assert %{to: :assistant, name: "Workflow", key: {:run, "w"}} = MainView.target(state)
    assert MainView.target(state).hint == "The workflow author reads this."
  end

  test "a research takes no messages" do
    state = choose([run("r", :research, 2)], {:run, "r"})
    assert %{to: :assistant, key: :assistant, name: "Assistant"} = MainView.target(state)
    assert MainView.target(state).hint =~ "Research takes no messages."
  end

  describe "the assistant's message that another run gets" do
    test "goes to the newest live chat turn, goal turn or workflow author" do
      goal = run("g", :goal, 2)
      state = choose([goal], :assistant, [root("g")])
      assert MainView.steered_run(state).id == "g"

      assert shown(MainView.target(state)) == %{
               to: :assistant,
               key: {:run, "g"},
               name: "Goal",
               hint: "The goal's agent reads this."
             }

      state = choose([goal, author("w", 3)], :assistant, [root("g"), root("w")])
      assert %{name: "Workflow", hint: "The workflow author reads this."} = MainView.target(state)

      # The newest by start, not by creation.
      state = choose([%{goal | started_at: 9_000}, author("w", 3)], :assistant, [root("g")])
      assert MainView.target(state).name == "Goal"

      state = choose([goal, run("later", :chat, 3)], :assistant, [root("g")])
      assert MainView.steered_run(state).id == "later"

      assert shown(MainView.target(state)) == %{
               to: :assistant,
               key: :assistant,
               name: "Assistant",
               hint: @today
             }
    end

    test "never goes to a swarm, one that works for a goal, or a compaction" do
      swarm = run("s", :swarm, 2)
      goal = run("g", :goal, 3)
      state = choose([swarm, goal], :assistant, [lead("s"), lead("g")])
      assert MainView.steered_run(state) == nil
      assert MainView.target(state).name == "Assistant"

      compact = run("c", :chat, 4, title: "/compact keep the names")
      state = choose([author("w", 2), compact], :assistant, [root("w")])
      assert MainView.steered_run(state).id == "w"
      assert MainView.target(state).name == "Workflow"
    end

    test "holds from an ended run too" do
      state = choose([ended(run("s", :swarm, 2)), author("w", 3)], {:run, "s"}, [root("w")])
      assert %{to: :assistant, key: {:run, "w"}, name: "Workflow"} = MainView.target(state)
    end
  end
end
