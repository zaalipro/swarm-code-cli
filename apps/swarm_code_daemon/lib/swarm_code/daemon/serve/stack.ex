defmodule SwarmCode.Daemon.Serve.Stack do
  @moduledoc """
  pass 89a: the process tree of `ncode serve`, started inside the guarded
  storage that holds the data lease, and its owner (this GenServer).

  The owner monitors its caller and is linked to one supervisor
  (`:one_for_all`, `max_restarts: 0`, every child permanent): any child that
  ends, for any reason, takes the whole tree down, and the owner then removes
  its manifest and ends with `{:shutdown, :serve_failed}`, so the caller
  (which monitors the owner) closes the serve. The caller ending stops the
  tree too. In start order the children are:

  1. A Task.Supervisor (the sessions' slow work).
  2. A DynamicSupervisor of `PersistedBackend`s (one per session).
  3. `Serve.Sessions` (the lobby backend and the sessions table).
  4. `SwarmCode.Daemon.Service` on the socket path, admitting each hello
     through the sessions, with room for a lobby and a session connection per
     session (`Sessions.max_connections/1`).

  Then `daemon.json` is written. Before anything is touched the options are
  checked (stage `options`): `max_sessions` is an integer from 1 up to the
  most the Service's connection bound allows, the socket path is
  absolute and not the manifest's own path, and its folder is a 0700 folder
  of this process's uid. A socket file left by a hard exit, and a manifest
  beside it, are then removed (stage `cleanup` when that fails; a path that
  is not a socket is `:socket_path_taken` and left alone): the caller holds
  the lease, so no other serve can own them.

  The owner resolves its uid once, at start, and reads the manifest with it;
  it removes the manifest only while it is its own (same nonce), so a closing
  serve never removes a newer one's, and only once.

  Closing is two calls: `stop_accepting/1` (manifest gone, the Service and
  its connections stopped: nobody new attaches) and, after the owner has
  stopped the runs, `stop/1` (the rest of the tree, in reverse order, within
  `stop_budget_ms/0`). Nothing here stops a run. A start failure logs its
  stage only: the failure term can carry a child spec, and with it the nonce.
  """
  use GenServer, restart: :temporary
  import Bitwise
  require Logger
  alias SwarmCode.Daemon.Platform.ProcessIdentity
  alias SwarmCode.Daemon.Serve.{Manifest, Sessions}
  alias SwarmCode.Daemon.Service
  alias SwarmCode.Protocol.Envelope

  # The shutdown of each child; their sum plus a margin is the stop budget.
  @service_ms 5_000
  @sessions_ms 5_000
  # A backend's own shutdown is 10_000 (`Sessions.backend_spec/4`); its
  # supervisor gets one second more.
  @backends_ms 11_000
  @tasks_ms 5_000
  @margin_ms 5_000

  # The Service's bound on `max_connections` (`Service` refuses more): the
  # most sessions a serve takes follows from it (`Sessions.max_connections/1`).
  @service_max_connections 1_024

  @session_keys [
    :opener,
    :backend_spec,
    :discard,
    :env,
    :setup_words,
    :grace_ms,
    :idle_check_ms,
    :retirable?,
    :pending?
  ]

  @type info :: %{
          socket: Path.t(),
          manifest: Path.t(),
          nonce: String.t(),
          source_epoch: String.t(),
          sessions: pid()
        }

  @doc """
  Starts the tree. `opts`: `socket_path:` (absolute, in a 0700 folder of this
  uid), `version:`, `max_sessions:` (an integer in 1..504, 32 when absent),
  `nonce:` (tests only), and the `Sessions` options
  `#{inspect(@session_keys)}`.
  """
  @spec start(keyword()) ::
          {:ok, pid(), info()} | {:error, :socket_path_taken | :serve_unavailable}
  def start(opts) do
    if Keyword.keyword?(opts) do
      tag = make_ref()

      case GenServer.start(__MODULE__, {opts, self(), tag}) do
        {:ok, stack} -> ready(stack, tag)
        {:error, {:shutdown, :socket_path_taken}} -> {:error, :socket_path_taken}
        {:error, _reason} -> {:error, :serve_unavailable}
      end
    else
      start_failed(:options)
      {:error, :serve_unavailable}
    end
  end

  # The owner sends its info from `init/1`, before its start acknowledgement,
  # so the info is already here once `GenServer.start/2` has answered: there
  # is no second call that could time out with a published serve behind it.
  defp ready(stack, tag) do
    receive do
      {^tag, info} -> {:ok, stack, info}
    after
      0 ->
        _ = stop(stack)
        {:error, :serve_unavailable}
    end
  end

  @doc """
  Removes the manifest (only while it is this serve's) and stops the Service
  and its connections; nothing else stops. `:ok` once the listener is stopped
  and the manifest is gone or known to be another's, and for a stack that has
  already ended; `{:error, :timeout}` when that was not done within its bound
  (a manifest of this serve that could not be removed counts as not done).
  """
  @spec stop_accepting(pid()) :: :ok | {:error, :timeout}
  def stop_accepting(stack) do
    GenServer.call(stack, :stop_accepting, @service_ms + @margin_ms)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ended -> :ok
  end

  @doc "Stops the tree and the owner. Idempotent; `{:error, :timeout}` past `stop_budget_ms/0`."
  @spec stop(pid()) :: :ok | {:error, :timeout}
  def stop(stack) do
    GenServer.call(stack, :stop, stop_budget_ms())
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ended -> :ok
  end

  @doc "How long `stop/1` may take: the children's shutdowns plus a margin."
  @spec stop_budget_ms() :: pos_integer()
  def stop_budget_ms, do: @service_ms + @sessions_ms + @backends_ms + @tasks_ms + @margin_ms

  # The owner's own wait for the tree: the children's shutdowns and half the
  # margin; the other half covers the manifest and the answer.
  defp tree_ms,
    do: @service_ms + @sessions_ms + @backends_ms + @tasks_ms + div(@margin_ms, 2)

  @impl true
  def init({opts, caller, tag}) do
    Process.flag(:trap_exit, true)
    caller_ref = Process.monitor(caller)

    case options(opts) do
      {:ok, options} ->
        case clear_stale(options) do
          :ok ->
            start_tree(options, Keyword.take(opts, @session_keys), {caller, caller_ref, tag})

          {:error, :socket_path_taken} ->
            {:stop, {:shutdown, :socket_path_taken}}

          {:error, :cleanup} ->
            start_failed(:cleanup)
            {:stop, {:shutdown, :serve_unavailable}}
        end

      :error ->
        start_failed(:options)
        {:stop, {:shutdown, :serve_unavailable}}
    end
  end

  defp start_tree(options, session_opts, {caller, caller_ref, tag}) do
    %{socket: socket, manifest: manifest, nonce: nonce, max: max} = options
    epoch = Ecto.UUID.generate()
    {:ok, supervisor} = Supervisor.start_link([], strategy: :one_for_all, max_restarts: 0)

    state = %{
      supervisor: supervisor,
      caller: caller_ref,
      socket: socket,
      manifest: manifest,
      # Nothing of this serve's left to remove (`remove_own_manifest/1`).
      manifest_gone: false,
      uid: options.uid,
      nonce: nonce,
      source_epoch: epoch,
      sessions: nil
    }

    result =
      with {:tasks, {:ok, tasks}} <-
             {:tasks, child(supervisor, {Task.Supervisor, []}, :tasks, @tasks_ms)},
           {:backends, {:ok, backends}} <-
             {:backends,
              child(
                supervisor,
                {DynamicSupervisor, strategy: :one_for_one, max_children: max},
                :backends,
                @backends_ms
              )},
           {:sessions, {:ok, sessions}} <-
             {:sessions,
              child(
                supervisor,
                {Sessions,
                 [
                   tasks: tasks,
                   backends: backends,
                   nonce: nonce,
                   source_epoch: epoch,
                   max_sessions: max
                 ] ++ session_opts},
                :sessions,
                @sessions_ms
              )},
           {:service, {:ok, _service}} <-
             {:service,
              child(
                supervisor,
                {Service,
                 socket_path: socket,
                 nonce: nonce,
                 source_epoch: epoch,
                 backend: sessions,
                 capabilities: [:session],
                 admit: &Sessions.admit(sessions, &1),
                 max_connections: Sessions.max_connections(max)},
                :service,
                @service_ms
              )},
           {:manifest, :ok} <-
             {:manifest,
              Manifest.write(
                manifest,
                %{
                  version: options.version,
                  body_version: Manifest.body_version(),
                  source_epoch: epoch,
                  nonce: nonce,
                  pid: String.to_integer(System.pid()),
                  started_at:
                    DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
                },
                uid: options.uid
              )} do
        {:ok, %{state | sessions: sessions}}
      end

    case result do
      {:ok, state} ->
        send(caller, {tag, info(state)})
        {:ok, state}

      {stage, _failure} ->
        start_failed(stage)
        _ = stop_tree(supervisor, tree_ms())
        _ = remove_own_manifest(state)
        {:stop, {:shutdown, :serve_unavailable}}
    end
  end

  @impl true
  def handle_call(:stop_accepting, _from, state) do
    {removed, state} = remove_own_manifest(state)
    stopped = stop_service(state.supervisor)

    reply = if removed == :ok and stopped == :ok, do: :ok, else: {:error, :timeout}
    {:reply, reply, state}
  end

  def handle_call(:stop, _from, state) do
    {_removed, state} = remove_own_manifest(state)
    reply = stop_tree(state.supervisor, tree_ms())
    {:stop, :normal, reply, %{state | supervisor: nil}}
  end

  @impl true
  # A child ended: the one_for_all supervisor has stopped the whole tree.
  def handle_info({:EXIT, supervisor, _reason}, %{supervisor: supervisor} = state) do
    Logger.error("ncode serve: a part of the serve ended; the serve closes")
    {_removed, state} = remove_own_manifest(state)
    {:stop, {:shutdown, :serve_failed}, %{state | supervisor: nil}}
  end

  # The caller (the serve's main process) is gone: nobody owns the tree.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{caller: ref} = state) do
    {_removed, state} = remove_own_manifest(state)
    _ = stop_tree(state.supervisor, tree_ms())
    {:stop, :normal, %{state | supervisor: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    {_removed, state} = remove_own_manifest(state)
    _ = stop_tree(state.supervisor, tree_ms())
    :ok
  end

  @impl true
  def format_status(status) do
    Map.update(status, :state, nil, fn
      %{nonce: _} = state -> %{state | nonce: :redacted}
      other -> other
    end)
  end

  defp info(state) do
    %{
      socket: state.socket,
      manifest: state.manifest,
      nonce: state.nonce,
      source_epoch: state.source_epoch,
      sessions: state.sessions
    }
  end

  defp start_failed(stage), do: Logger.error("ncode serve could not start (stage: #{stage})")

  # The tree's stop, bounded: past `timeout` the supervisor is killed (its
  # children get the exit signal through their links) and the answer says so.
  defp stop_tree(nil, _timeout), do: :ok

  defp stop_tree(supervisor, timeout) do
    Supervisor.stop(supervisor, :normal, timeout)
  catch
    :exit, :timeout ->
      Process.exit(supervisor, :kill)
      {:error, :timeout}

    :exit, _gone ->
      :ok
  end

  # The Service only (its connections with it), bounded by its shutdown: the
  # supervisor kills it after `@service_ms`. A tree already gone has none.
  defp stop_service(nil), do: :ok

  defp stop_service(supervisor) do
    case Supervisor.terminate_child(supervisor, :service) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end
  catch
    :exit, _gone -> :ok
  end

  defp child(supervisor, spec, id, shutdown) do
    Supervisor.start_child(
      supervisor,
      Supervisor.child_spec(spec, id: id, restart: :permanent, shutdown: shutdown)
    )
  catch
    :exit, _gone -> {:error, :gone}
  end

  # Only a manifest that is still this serve's (same nonce) is removed, and
  # once: a manifest that is absent, another serve's, or one no client would
  # accept (`Manifest.read/2` refuses it) is not this serve's to remove.
  defp remove_own_manifest(%{manifest_gone: true} = state), do: {:ok, state}

  defp remove_own_manifest(%{manifest: manifest, nonce: nonce, uid: uid} = state) do
    result =
      case Manifest.read(manifest, uid: uid) do
        {:ok, %{nonce: ^nonce}} -> Manifest.remove(manifest)
        _not_ours -> :ok
      end

    case result do
      :ok ->
        {:ok, %{state | manifest_gone: true}}

      {:error, reason} ->
        Logger.error("ncode serve: its manifest could not be removed (#{category(reason)})")
        {{:error, reason}, state}
    end
  end

  # Checked before anything is touched (`init/1`).
  defp options(opts) do
    socket = Keyword.get(opts, :socket_path)
    version = Keyword.get(opts, :version)
    max = Keyword.get(opts, :max_sessions, Sessions.default_max_sessions())

    nonce =
      Keyword.get_lazy(opts, :nonce, fn ->
        Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      end)

    with true <- is_binary(socket) and Path.type(socket) == :absolute,
         manifest = Manifest.path(socket),
         true <- manifest != socket,
         true <- is_binary(version),
         true <- Envelope.nonce?(nonce),
         true <- max_sessions?(max),
         {:ok, %{uid: uid}} <- ProcessIdentity.current(),
         :ok <- private_dir(Path.dirname(socket), uid) do
      {:ok,
       %{
         socket: socket,
         manifest: manifest,
         version: version,
         nonce: nonce,
         max: max,
         uid: uid
       }}
    else
      _ -> :error
    end
  end

  defp max_sessions?(max),
    do: is_integer(max) and max >= 1 and Sessions.max_connections(max) <= @service_max_connections

  defp private_dir(dir, uid) do
    case File.lstat(dir) do
      {:ok, %{type: :directory, uid: ^uid, mode: mode}} when band(mode, 0o7777) == 0o700 -> :ok
      _ -> :error
    end
  end

  # A socket left by a hard exit goes, and the manifest beside it; a path
  # that is anything but a socket is taken and stays. The manifest is removed
  # first, so a failure leaves the socket as it was.
  defp clear_stale(%{socket: socket, manifest: manifest}) do
    case File.lstat(socket) do
      {:error, :enoent} -> remove_stale(manifest, nil)
      {:ok, %{mode: mode}} when band(mode, 0o170000) == 0o140000 -> remove_stale(manifest, socket)
      _ -> {:error, :socket_path_taken}
    end
  end

  defp remove_stale(manifest, socket) do
    with :ok <- Manifest.remove(manifest),
         :ok <- remove_socket(socket) do
      :ok
    else
      _ -> {:error, :cleanup}
    end
  end

  defp remove_socket(nil), do: :ok

  defp remove_socket(socket) do
    case File.rm(socket) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp category(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp category(_reason), do: "unknown"
end
