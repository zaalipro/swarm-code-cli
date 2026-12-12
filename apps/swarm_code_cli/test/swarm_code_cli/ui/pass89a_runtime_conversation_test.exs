defmodule SwarmCodeCLI.UI.Pass89aRuntimeConversationTest do
  @moduledoc """
  pass 89a (C4, C11): the runtime tells its launcher which conversation the
  screen last showed before it stops, so the closing words name it; attached,
  a lost connection reaches the launcher as a kind, never as the own words.
  """
  use ExUnit.Case, async: false
  # The runtime logs the closes these tests cause on purpose.
  @moduletag :capture_log

  alias SwarmCodeCLI.Test.Cli020Runtime
  alias SwarmCodeCLI.UI.SessionRuntime
  alias SwarmCodeCLI.UI.DataSource.Fake.Script

  # Answers every frame like a terminal until the runtime asks it to shut down.
  defp close_like_a_terminal(runtime) do
    receive do
      {:draw, token, revision} ->
        send(runtime, {:draw_result, token, revision, :ok})
        close_like_a_terminal(runtime)

      {:terminal_control, :shutdown, token} ->
        send(runtime, {:terminal_shutdown, token, :ok})
    after
      5_000 -> flunk("the runtime never asked the terminal to shut down")
    end
  end

  defp quit(runtime) do
    monitor = Process.monitor(runtime)
    :ok = SessionRuntime.action(runtime, {:slash_local, :quit})
    close_like_a_terminal(runtime)
    assert_receive {:DOWN, ^monitor, :process, ^runtime, :normal}, 5_000
  end

  defp attached_runtime,
    do: Cli020Runtime.start(init: [attached?: true], instruction_sink: self())

  defp await_conversation(runtime, id, n \\ 200)

  defp await_conversation(runtime, _id, 0) do
    ui = SessionRuntime.snapshot(runtime)

    flunk(
      "the run never resolved: destination #{inspect(ui.destination)}, " <>
        "runs #{inspect(Map.keys(ui.read_model.runs))}"
    )
  end

  defp await_conversation(runtime, id, n) do
    if SwarmCodeCLI.UI.Home.current_conversation_id(SessionRuntime.snapshot(runtime)) == id do
      :ok
    else
      receive do
      after
        10 -> await_conversation(runtime, id, n - 1)
      end
    end
  end

  test "a quit after moving to another conversation names it" do
    b = Script.id(:b)
    runtime = attached_runtime()
    :ok = SessionRuntime.action(runtime, {:navigate, {:conversation, b}})
    quit(runtime)
    assert_received {:session_conversation, ^runtime, ^b}
  end

  test "a run on screen names its conversation" do
    b = Script.id(:b)
    runtime = attached_runtime()
    :ok = SessionRuntime.action(runtime, {:navigate, {:run, Script.id(:b1)}})
    await_conversation(runtime, b)
    quit(runtime)
    assert_received {:session_conversation, ^runtime, ^b}
  end

  test "a destination that names no conversation keeps the last one" do
    b = Script.id(:b)
    runtime = attached_runtime()
    :ok = SessionRuntime.action(runtime, {:navigate, {:conversation, b}})
    :ok = SessionRuntime.action(runtime, {:navigate, :activity})
    quit(runtime)
    assert_received {:session_conversation, ^runtime, ^b}
  end

  test "the live runtime answers its last conversation" do
    b = Script.id(:b)
    runtime = attached_runtime()
    :ok = SessionRuntime.action(runtime, {:navigate, {:conversation, b}})
    assert SessionRuntime.last_conversation(runtime) == b
    # Stopped here, inside the test's captured log, not after the test process.
    stop_supervised!(SessionRuntime)
  end

  test "a supervisor shutdown still reports the last conversation" do
    b = Script.id(:b)
    runtime = attached_runtime()
    :ok = SessionRuntime.action(runtime, {:navigate, {:conversation, b}})
    stop_supervised!(SessionRuntime)
    assert_receive {:session_conversation, ^runtime, ^b}, 5_000
  end

  test "attached, a lost connection reaches the launcher as a kind" do
    _runtime = attached_runtime()
    stop_supervised!(SwarmCodeCLI.UI.DataSource.Fake)
    assert_receive {:session_closed, :source_unavailable}, 5_000
  end

  test "owning its runtime, a lost connection keeps its own words" do
    _runtime = Cli020Runtime.start(instruction_sink: self())
    stop_supervised!(SwarmCodeCLI.UI.DataSource.Fake)
    assert_receive {:session_closed, "the daemon connection closed"}, 5_000
  end
end
