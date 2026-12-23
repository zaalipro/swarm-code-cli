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

    test "that has ended is what the message is about" do
      for state <- @ended do
        run = in_state(run("s", :swarm, 2), state)

        assert shown(MainView.target(choose([run], {:run, "s"}, [lead("s")]))) == %{
                 to: {:about, "s"},
                 key: {:run, "s"},
                 name: "Swarm",
                 hint: "Ask about Swarm. The assistant answers."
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

  test "a live goal has its agent, an ended one is asked about" do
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

    assert %{to: {:about, "g"}, name: "Goal", hint: "Ask about Goal." <> _} =
             MainView.target(ended)
  end

  test "a workflow being written has its author; any other is asked about" do
    writing = choose([author("w", 2)], {:run, "w"}, [root("w")])

    assert shown(MainView.target(writing)) == %{
             to: {:lead, "w", "root-w"},
             key: {:run, "w"},
             name: "Workflow",
             hint: "Message the workflow author"
           }

    child = run("x", :workflow, 3, parent_run_id: "w")

    for runs <- [
          [ended(author("w", 2)), child],
          [ended(author("w", 2))],
          [run("x", :workflow, 2)]
        ] do
      state = choose(runs, MainView.key_of(open(runs), List.last(runs).id), [root("w")])

      about = List.last(runs).id

      assert %{to: {:about, ^about}, name: "Workflow", hint: "Ask about Workflow." <> _} =
               MainView.target(state)
    end

    # It still writes while its workflow runs.
    state = choose([author("w", 2), child], {:run, "w"}, [root("w")])
    assert %{to: {:lead, "w", "root-w"}, name: "Workflow"} = MainView.target(state)
  end

  test "a research takes no messages" do
    state = choose([run("r", :research, 2)], {:run, "r"})
    assert %{to: :assistant, key: :assistant, name: "Assistant"} = MainView.target(state)
    assert MainView.target(state).hint =~ "Research takes no messages."
  end

  describe "a message for the assistant" do
    # The service gives a message for the conversation to its newest live chat
    # turn, and a goal's turn and a workflow's author are two of them.
    test "goes to no other run, whatever chat turn is the newest" do
      goal = run("g", :goal, 2)

      for runs <- [[goal], [author("w", 2)], [goal, author("w", 3)], [run("a", :chat, 2), goal]] do
        state = choose(runs, :assistant, [root("g"), root("w"), root("a")])

        assert shown(MainView.target(state)) == %{
                 to: :assistant,
                 key: :assistant,
                 name: "Assistant",
                 hint: @today
               }

        assert MainView.dispatch_target(state) == :assistant
      end
    end

    test "says nothing of it while no other run could take it" do
      swarm = run("s", :swarm, 2)
      goal_swarm = run("g", :goal, 3)

      for runs <- [[swarm], [goal_swarm], [run("a", :chat, 3), swarm], [ended(author("w", 2))]] do
        state = choose(runs, :assistant, [lead("s"), lead("g")])
        assert MainView.dispatch_target(state) == :main
      end
    end

    test "joins the assistant's own live turn, never a compaction" do
      live = run("a", :chat, 2)
      state = choose([live, author("w", 3)], :assistant, [root("w")])
      assert MainView.assistant_turn(state).id == "a"

      compact = run("c", :chat, 4, title: "/compact keep the names")
      state = choose([author("w", 2), compact], :assistant, [root("w")])
      assert MainView.assistant_turn(state) == nil
    end
  end

  test "a message about a run names it to the service" do
    state = choose([ended(run("s", :swarm, 2)), author("w", 3)], {:run, "s"}, [root("w")])
    assert MainView.dispatch_target(state) == {:reply, "s"}
  end
end
