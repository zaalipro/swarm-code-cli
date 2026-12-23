defmodule SwarmCodeCLI.UI.RunModeKeysTest do
  @moduledoc """
  Ctrl-Y goes through the assistant's run modes and Ctrl-O through how much of
  the tool calls is shown, from the input line, with words that say so.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers, only: [screen_text: 1]
  import SwarmCodeCLI.UI.MainViewHelpers, except: [run: 2, run: 3]
  import SwarmCodeCLI.UI.Pass73Helpers, except: [run: 2, run: 3]

  alias SwarmCodeCLI.UI.Keymap.Overrides
  alias SwarmCodeCLI.UI.MainViewHelpers, as: Runs
  alias SwarmCodeCLI.UI.RunMode

  @modes [:build, :plan, :ultra, :consensus, :workflow]

  defp at(mode), do: ready([], snapshot: %{mode: mode, allowed_actions: [:send, :queue]})
  defp sent(effects), do: for({:command, request} <- effects, do: request.kind)
  defp words(state), do: with({:command_feedback, words} <- state.notice, do: words)

  # Two runs: the chat and a live swarm with its lead.
  defp many(fields) do
    [ended(Runs.run("chat", :chat, 1)), Runs.run("s", :swarm, 2)]
    |> open(agents: [agent("lead", "s", 2, role: :lead, depth: 0)])
    |> Map.merge(Map.new(fields))
    |> then(fn state ->
      snapshot = %{state.read_model.snapshots.workspace | mode: :plan}
      snapshots = Map.put(state.read_model.snapshots, :workspace, snapshot)
      %{state | read_model: %{state.read_model | snapshots: snapshots}}
    end)
  end

  describe "the run mode" do
    test "every mode leads on, and round to Build again" do
      walk = Enum.scan(1..4, :build, fn _, mode -> mode |> RunMode.next() |> elem(1) end)
      assert walk == [:plan, :ultra, :consensus, :build]
      assert {_, :build} = RunMode.next(:workflow)
      assert Enum.uniq_by(@modes, &RunMode.words/1) == @modes
    end

    test "Ctrl-Y sends the command of the next mode and says where it went" do
      for {mode, command, words} <- [
            {:build, "/plan", "Plan · read-only tools, a plan first · Ctrl-Y: Ultra"},
            {:plan, "/ultra on", "Ultra · big tasks run as workflows · Ctrl-Y: Consensus"},
            {:ultra, "/consensus",
             "Consensus · a second model judges the plan first · Ctrl-Y: Build"},
            {:consensus, "/ultra off", "Build · does the work itself · Ctrl-Y: Plan"},
            {:workflow, "/ultra off", "Build · does the work itself · Ctrl-Y: Plan"}
          ] do
        {state, effects} = press(at(mode), ctrl("y"))
        assert [{:dispatch, :send, ^command, :main, []}] = sent(effects)
        assert words(state) == words
      end
    end

    test "the draft stays, and a second Ctrl-Y waits for the first" do
      {state, _} = at(:build) |> type("half a thought") |> press(ctrl("y"))
      assert text(state) == "half a thought"
      assert {_, []} = press(state, ctrl("y"))
    end

    test "the words name the key the user gave it" do
      state = %{at(:build) | key_overrides: Overrides.compile(%{"cycle_run_mode" => ["F6"]})}
      {state, [_ | _]} = press(state, SwarmCodeCLI.UI.Input.key({:function, 6}))
      assert words(state) =~ "F6: Ultra"
    end

    test "with several runs the input line says the assistant's mode, and the footer the key" do
      state = many(main_view: {:entry, :assistant})
      assert screen_text(state) =~ "Assistant · Plan"
      assert screen_text(state) =~ "Ctrl-Y mode"

      {_state, effects} = press(state, ctrl("y"))
      assert [{:dispatch, :send, "/ultra on", :main, []}] = sent(effects)
    end

    test "a run that reads its own messages has no mode" do
      state = many(main_view: {:entry, {:run, "s"}})
      refute screen_text(state) =~ "Ctrl-Y mode"
      {state, effects} = press(state, ctrl("y"))
      assert sent(effects) == []
      assert words(state) == "Swarm has no run mode: open the assistant to change its mode."
    end
  end

  describe "the log level" do
    test "Ctrl-O goes on to the next level, saves it and says it" do
      state = at(:build)

      {_state, seen} =
        Enum.reduce([:minimal, :medium, :verbose], {%{state | tool_calls: :verbose}, []}, fn
          level, {state, seen} ->
            {state, effects} = press(state, ctrl("o"))
            assert state.tool_calls == level
            assert effects == [{:save_preferences, %{tool_calls: level}}]
            assert words(state) == "Tool calls: #{level} · Ctrl-O switches"
            {state, [level | seen]}
        end)

      assert length(seen) == 3
    end

    test "it works in the transcript too, and never writes into the draft" do
      state = at(:build) |> type("a")
      assert text(press!(state, ctrl("o"))) == "a"
      assert press!(%{state | focus: "main"}, ctrl("o")).tool_calls == :minimal
    end

    test "Ctrl-J still starts a new line" do
      assert at(:build) |> type("a") |> press!(ctrl("j")) |> text() == "a\n"
    end
  end
end
