defmodule SwarmCode.Daemon.Service.RequestRouter do
  @moduledoc false
  alias SwarmCode.Protocol.ServiceRequest

  # Phase gate A (G8): this call's own timeout is the request's deadline, so
  # it answers `{:indeterminate, :deadline}` (the connection answers
  # `deadline_expired`) whichever clock fires first. Any other exit (the
  # backend died, or a call of its own timed out inside it) is raised as before.
  def call(backend, connection, id, scope, %ServiceRequest{operation: :watch} = request) do
    GenServer.call(
      backend,
      {:service_watch, connection, id, scope, request},
      request.timeout_ms
    )
  catch
    :exit, {:timeout, {GenServer, :call, [^backend | _]}} -> {:indeterminate, :deadline}
  end

  def call(backend, _connection, id, scope, request) do
    GenServer.call(backend, {:service_request, id, scope, request}, request.timeout_ms)
  catch
    :exit, {:timeout, {GenServer, :call, [^backend | _]}} -> {:indeterminate, :deadline}
  end
end
