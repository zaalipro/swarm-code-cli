defmodule SwarmCode.Daemon.Service.RunProcesses do
  @moduledoc """
  Whether a run still has a launch of its own that no run row shows yet.

  A run's row can read `done` while the run is not over. A workflow's server
  starts its automatic continuation (a fresh chat turn that records the
  workflow as its launcher) after the row is written, and only then stops; that
  start can wait on a trusted `user_prompt_submit` hook before any row exists.
  When the conversation asked for a compaction, the start is handed on: a
  compaction run is created (it records the workflow as its launcher too) and a
  chain task, registered as `{:chain, conversation_id, compact_run_id}` with the
  workflow's id as its value, waits for it and only then writes the turn's row.
  A headless `-p` that concluded on the rows alone would close the session on a
  turn that does not exist yet.

  A user's own send can begin the same way (pass 89a E36): the conversation
  asked for a compaction, so the send answers the compaction's run and the
  turn waits in a chain task registered under that run's id, with no launcher.

  `pending?/1` is that fact, read from the registry: the run's server lives, or
  a chain task waits on its behalf or on it. The registry drops an entry only after its
  process is gone, so an entry whose pid is dead counts as gone. A server stops
  right after it has started its continuation, and a chain task ends when its
  turn's row is written (or after the chain's own wait for the compaction), so
  the fact ends with the launch and needs no time limit of its own.
  """

  @doc "True while the run's server process lives."
  @spec alive?(term()) :: boolean()
  def alive?(run_id) when is_binary(run_id) do
    SwarmCode.Domain.Registry
    |> Registry.lookup({:run, run_id})
    |> Enum.any?(fn {pid, _value} -> Process.alive?(pid) end)
  rescue
    ArgumentError -> false
  end

  def alive?(_run_id), do: false

  @doc """
  True while a turn is chained onto a compaction on behalf of the run (the
  chain's value), or onto the run itself when it is that compaction (the
  key's third element, pass 89a E36: a user's own send whose turn waits for an
  automatic compaction carries no launcher, so only the key names it).
  """
  @spec chained?(term()) :: boolean()
  def chained?(run_id) when is_binary(run_id) do
    SwarmCode.Domain.Registry
    |> Registry.select([
      {{{:chain, :_, :_}, :"$1", run_id}, [], [:"$1"]},
      {{{:chain, :_, run_id}, :"$1", :_}, [], [:"$1"]}
    ])
    |> Enum.any?(&Process.alive?/1)
  rescue
    ArgumentError -> false
  end

  def chained?(_run_id), do: false

  @doc """
  True while something of the run can still change a file, which can be after its
  server is gone: its agents and what they started (a command needs a moment to
  end), or an edit that is finished by a process of its own. That one holds the
  run's checkpoints from before it records the old file until the new one is
  written (`Checkpoints.with_edit_snapshots/4`). The commands a run left in the
  background are not part of it: `BackgroundProcs.await_reapers/1` waits for those
  that are being ended.
  """
  @spec writing?(term()) :: boolean()
  def writing?(run_id) when is_binary(run_id) do
    Enum.any?([:agents_sup, :checkpoint_run], fn key ->
      SwarmCode.Domain.Registry
      |> Registry.lookup({key, run_id})
      |> Enum.any?(fn {pid, _value} -> Process.alive?(pid) end)
    end)
  rescue
    ArgumentError -> false
  end

  def writing?(_run_id), do: false

  @doc "True while the run's server lives or a turn is chained on its behalf."
  @spec pending?(term()) :: boolean()
  def pending?(run_id), do: alive?(run_id) or chained?(run_id)
end
