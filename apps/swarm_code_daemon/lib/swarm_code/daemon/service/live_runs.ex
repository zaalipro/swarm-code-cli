defmodule SwarmCode.Daemon.Service.LiveRuns do
  @moduledoc """
  The one place that reads the engine registry's run entries (pass 77
  C-ARCH-11). The engine registers `{:run, run_id}` with the value
  `{conversation_id, kind}` and, for a pending automatic-compaction chain,
  `{:chain, conversation_id, compact_run_id}`; the match-specs for both live
  here so the service does not repeat them.

  Every read is one `Registry.select/2` over this VM's registry. A registry
  that is not started (a test, a shutdown) reads as empty for display, but
  never as idle for an update.
  """

  @registry SwarmCode.Domain.Registry

  @type live :: %{
          run_id: binary(),
          pid: pid(),
          conversation_id: binary(),
          kind: binary()
        }

  @doc "Every running run (all conversations)."
  @spec all() :: [live()]
  def all do
    select([{{{:run, :"$1"}, :"$2", {:"$3", :"$4"}}, [], [{{:"$1", :"$2", :"$3", :"$4"}}]}])
    |> Enum.map(fn {run_id, pid, conversation_id, kind} ->
      %{run_id: run_id, pid: pid, conversation_id: conversation_id, kind: kind}
    end)
  end

  @doc "The running runs of `conversation_id` whose kind is in `kinds`, as `{run_id, pid}`."
  @spec of_conversation(binary(), [binary()]) :: [{binary(), pid()}]
  def of_conversation(conversation_id, kinds) do
    select([
      {{{:run, :"$1"}, :"$2", {:"$3", :"$4"}}, [{:==, :"$3", conversation_id}],
       [{{:"$1", :"$2", :"$4"}}]}
    ])
    |> Enum.filter(fn {_id, _pid, kind} -> kind in kinds end)
    |> Enum.map(fn {id, pid, _kind} -> {id, pid} end)
  end

  @doc "The conversations that have a running run (with repeats, one per run)."
  @spec conversation_ids() :: [binary()]
  def conversation_ids, do: select([{{{:run, :_}, :_, {:"$1", :_}}, [], [:"$1"]}])

  @doc "The pending compaction chains of `conversation_id`, as `{compact_run_id, owner_pid}`."
  @spec chains(binary()) :: [{binary(), pid()}]
  def chains(conversation_id) do
    select([{{{:chain, conversation_id, :"$1"}, :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
  end

  @doc "Whether any compaction chain is pending (any conversation)."
  @spec any_chain?() :: boolean()
  def any_chain? do
    select([{{{:chain, :_, :_}, :"$1", :_}, [], [:"$1"]}]) |> Enum.any?(&Process.alive?/1)
  end

  @doc """
  A serve may close for an update only when no run or launch owner remains.
  Unlike the display queries, this is fail-closed: only persistent MCP/LSP
  clients are idle registrations. Include chains, reservations, workflows,
  research, cleanup and even unrecognised entries; never hide a missing registry.
  """
  @spec registry_idle?() :: boolean()
  def registry_idle? do
    Registry.select(@registry, [{{:"$1", :_, :_}, [], [:"$1"]}])
    |> Enum.all?(fn
      {:mcp, _} -> true
      {:lsp, _, _} -> true
      _ -> false
    end)
  end

  defp select(spec) do
    Registry.select(@registry, spec)
  rescue
    ArgumentError -> []
  end
end
