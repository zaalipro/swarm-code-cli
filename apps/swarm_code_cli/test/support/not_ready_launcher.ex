defmodule SwarmCodeCLI.Test.NotReadyLauncher do
  @moduledoc """
  pass 89a (T8-F4): stands in for a storage launcher that is no longer live
  (`RepoLauncher` after `fail/2`): its socket path answers `{:error, :not_ready}`.
  """
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(_opts), do: {:ok, nil}

  @impl true
  def handle_call(:socket_path, _from, state), do: {:reply, {:error, :not_ready}, state}
end
