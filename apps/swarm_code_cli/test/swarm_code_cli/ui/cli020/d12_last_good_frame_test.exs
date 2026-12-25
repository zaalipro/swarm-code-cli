defmodule SwarmCodeCLI.UI.Cli020.D12LastGoodFrameTest do
  @moduledoc """
  cli020 D12 (tui-code-8): a failed screen update keeps the last good scene
  and says so; five failures in a row close what is open over the
  conversation, and the session only when nothing is.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias SwarmCodeCLI.Test.Cli020Runtime
  alias SwarmCodeCLI.UI.{Input, Projector, SessionRuntime}

  # Fails the calls whose numbers are in `failing` (counted from 1).
  defp projector(failing) do
    counter = :counters.new(1, [])

    fun = fn ui ->
      :counters.add(counter, 1, 1)

      if :counters.get(counter, 1) in failing,
        do: raise("projector stub failure"),
        else: Projector.project(ui)
    end

    {fun, counter}
  end

  defp poke(runtime),
    do: Cli020Runtime.effect(runtime, {:paste_image, Cli020Runtime.conversation()})

  test "two failures then a success keep the session and the last good scene" do
    {fun, counter} = projector([2, 3])
    runtime = Cli020Runtime.start(projector: fun, os_type: {:unix, :linux}, env: %{})
    [{:latest, revision, _good}] = :ets.lookup(:sys.get_state(runtime).slot, :latest)
    poke(runtime)
    state = wait(runtime, fn s -> :counters.get(counter, 1) >= 4 and s.scene_failures == 0 end)
    assert state.phase == :running
    # The slot kept the good scene through the failures, then took a new one.
    assert [{:latest, newer, _}] = :ets.lookup(state.slot, :latest)
    assert newer > revision
    assert :counters.get(counter, 1) >= 4
  end

  test "the failure says so on the status line" do
    {fun, _counter} = projector([2])
    runtime = Cli020Runtime.start(projector: fun, os_type: {:unix, :linux}, env: %{})
    poke(runtime)

    state =
      wait(runtime, fn s ->
        s.ui.notice == {:command_feedback, "A screen update failed; showing the last good one."}
      end)

    assert state.phase == :running
  end

  test "five failures in a row close the session" do
    {fun, _counter} = projector(Enum.to_list(2..100))
    runtime = Cli020Runtime.start(projector: fun, os_type: {:unix, :linux}, env: %{})
    ref = Process.monitor(runtime)
    poke(runtime)
    state = wait(runtime, fn s -> s.phase != :running end)
    assert state.scene_failures == 5
    Process.demonitor(ref, [:flush])
  end

  # The error and its call hold the state that could not be drawn: the conversation.
  test "the log says what failed and where, never the text that was on screen" do
    counter = :counters.new(1, [])

    fun = fn ui ->
      :counters.add(counter, 1, 1)
      if :counters.get(counter, 1) == 2, do: only_atoms("MARKER-ON-SCREEN")
      Projector.project(ui)
    end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        runtime = Cli020Runtime.start(projector: fun, os_type: {:unix, :linux}, env: %{})
        poke(runtime)
        wait(runtime, fn s -> :counters.get(counter, 1) >= 3 and s.scene_failures == 0 end)
      end)

    assert log =~ "the screen update raised: (FunctionClauseError)"
    assert log =~ "only_atoms/1"
    assert log =~ "d12_last_good_frame_test.exs:"
    refute log =~ "MARKER"
  end

  defp only_atoms(value) when is_atom(value), do: value

  # The owner's session ended on a settings page that could not be drawn.
  test "a settings page or a dialog that cannot be drawn closes, the session goes on" do
    over? = fn ui -> ui.settings != nil or ui.layers != [] end

    fun = fn ui ->
      if over?.(ui), do: raise("projector stub failure"), else: Projector.project(ui)
    end

    runtime = Cli020Runtime.start(projector: fun, os_type: {:unix, :linux}, env: %{})

    for key <- [2, 1] do
      SessionRuntime.input(runtime, Input.key({:function, key}))
      state = wait(runtime, &(match?({_, "This page" <> _}, &1.ui.notice) and not over?.(&1.ui)))

      assert {:command_feedback, "This page could not be drawn, so it was closed." <> _} =
               state.ui.notice

      state = wait(runtime, &(&1.scene_failures == 0))
      assert state.phase == :running
      refute over?.(state.ui)
      :sys.replace_state(runtime, &put_in(&1.ui.notice, nil))
    end
  end

  defp wait(runtime, fun, attempts \\ 200)
  defp wait(runtime, _fun, 0), do: :sys.get_state(runtime)

  defp wait(runtime, fun, n) do
    state = :sys.get_state(runtime)
    if fun.(state), do: state, else: wait(runtime, fun, n - 1)
  end
end
