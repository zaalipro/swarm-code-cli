defmodule SwarmCode.Test.RunReaper do
  @moduledoc """
  pass 89a GA5: ends a test's live runs while the fixture Repo is still up.

  ExUnit stops the test supervisor (and the `start_supervised!` fixture Repo
  with it) before it runs any `on_exit` callback, so an `on_exit` that stops
  runs comes after the Repo is gone and the runs' terminal writes fail.
  Start this with `start_supervised!(SwarmCode.Test.RunReaper)` right after
  `C020Backend.setup_world/2`: children stop in reverse start order, so the
  supervisor stops the reaper before the Repo, and its `terminate/2` stops
  pending compaction chains and every live run, then waits (bounded) for the run registry to empty.
  """
  # The shutdown is above the reaper's own 10 s wait plus the stops before it,
  # so the supervisor does not kill it mid-wait.
  use GenServer, shutdown: 30_000

  require Logger

  alias SwarmCode.Daemon.Service.LiveRuns
  alias SwarmCode.Domain.Engine

  @wait_ms 10_000
  @poll_ms 20

  def start_link(_arg \\ []), do: GenServer.start_link(__MODULE__, :ok)

  @impl true
  def init(:ok) do
    Process.flag(:trap_exit, true)
    {:ok, nil}
  end

  @impl true
  def terminate(_reason, _state) do
    deadline = System.monotonic_time(:millisecond) + @wait_ms
    stop_all()
    await_none(deadline)
  end

  # A stop that raises or exits (a run already gone) must not end the wait.
  # These serial fixtures own the domain registry. The all-conversation path
  # monitors, cancels and joins even chains with no registered run before
  # taking its snapshot of runs to stop.
  defp stop_all do
    Engine.stop_all()
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp await_none(deadline) do
    case LiveRuns.all() do
      [] ->
        :ok

      runs ->
        if System.monotonic_time(:millisecond) >= deadline do
          Logger.warning("RunReaper: #{length(runs)} test runs still live after #{@wait_ms} ms")
          :ok
        else
          receive do
          after
            @poll_ms -> await_none(deadline)
          end
        end
    end
  end
end
