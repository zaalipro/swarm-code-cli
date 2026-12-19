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
  most the Service's connection bound allows, the socket path is absolute,
  no longer than the Service accepts (`Service.socket_path_max_bytes/0`) and
  not named like the manifest in any letter case, and its folder is a 0700
  folder of this process's uid. A socket file left by a hard exit, and a
  manifest beside it, are then removed (stage `cleanup` when that fails; a
  path that is not a socket is `:socket_path_taken` and left alone): the
  caller holds the lease, so no other serve of this data can own them. The
  lease does not exclude a serve of another protocol, or anything else,
  using only this folder (pass 89a updates lane round 11): a manifest of
  another body version is `:foreign_manifest` and a socket something
  accepts on, or whose dial cannot tell, is `:socket_in_use`; both are left
  alone. Only a manifest it verified as this protocol's is a leftover (round
  12): one it cannot verify (another owner or mode, not a regular file, no
  manifest inside) is `:manifest_unverified` and left alone; one it found
  absent is never removed; what it removes goes only while it is the entry
  it looked at, and its own manifest is published only where nothing is, so
  an entry that appeared meanwhile stays and the start is refused
  (`:manifest_unverified`, or `:socket_in_use` for the socket). Round 13:
  what its removal moved aside and could not put back or remove stays under
  that hidden name, which `start/1` answers (`{reason, aside}`) and the log
  says; the manifest's `started_at` is a second at least two after the VM's
  own start second (`published_at/1`).

  The owner resolves its uid once, at start, and reads the manifest with it;
  it removes the manifest only while it is its own (same nonce), so a closing
  serve never removes a newer one's, and only once. A manifest it cannot read
  safely (its mode changed, say) may still be its own: its removal stays
  pending and the close answers `{:error, :timeout}`.

  Closing is three calls: `stop_accepting/1` (manifest gone, the Service and
  its connections stopped: nobody new attaches), `quiesce/1` (every
  session's backend stops draining its queue; it takes the sessions table
  and its closing flag from `start/1`'s info and asks this owner nothing,
  gate C GCS4) and, after the caller has stopped the runs, `stop/1` (the
  rest of the tree, in reverse order, within `stop_budget_ms/0`). The
  serve's close sets `info.closing` itself before the first of them (gate
  C-4), so the sessions refuse from the close's start; `quiesce/1` sets it
  again. Nothing here stops a run. The listener counts as
  stopped only once the Service process is seen ending. The owner never waits
  on its supervisor without a bound: a supervisor that does not answer in
  time leaves the owner free to answer and to stop, and one that does not
  stop in time is killed. A start failure logs its stage only: the failure
  term can carry a child spec, and with it the nonce.
  """
  use GenServer, restart: :temporary
  import Bitwise
  require Logger
  alias SwarmCode.Daemon.Platform.ProcessIdentity
  alias SwarmCode.Daemon.Serve.{Manifest, Sessions}
  alias SwarmCode.Daemon.Service
  alias SwarmCode.Protocol.Envelope

  # The shutdown of each child; their sum plus a margin is the stop budget.
  # The Service's is its own child spec's (gate C: its `terminate/2` stops
  # its clients within `Service.terminate_ms/0` of it, then its socket).
  @service_ms Service.shutdown_ms()
  @sessions_ms 5_000
  # A backend's own shutdown is 10_000 (`Sessions.backend_spec/4`); its
  # supervisor gets one second more.
  @backends_ms 11_000
  @tasks_ms 5_000
  @margin_ms 5_000
  # Bound each cleanup dial, including the check before removing a manifest.
  @dial_ms 1_000
  # `quiesce/1`'s one bound over every session's backend.
  @quiesce_ms 5_000
  # How long a killed supervisor's end is awaited.
  @kill_ms 1_000
  # Round 13: the manifest's second is at least this many after the VM's
  # start second (`published_at/1`), waited for at most this long.
  @publication_gap_s 2
  @publication_wait_ms 3_000
  @publication_rounds 4

  # The most sessions a serve takes: the largest count whose connections
  # (`Sessions.max_connections/1`) the Service accepts. A session needs at
  # least one connection, so no larger count can fit.
  @max_sessions Service.max_connections_range()
                |> Enum.filter(&(Sessions.max_connections(&1) in Service.max_connections_range()))
                |> Enum.max()

  @session_keys [
    :installation,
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
          sessions: pid(),
          closing: :atomics.atomics_ref()
        }

  @typedoc "What `quiesce/1` takes of `info()`: the sessions table and its closing flag."
  @type closer :: %{
          required(:sessions) => pid(),
          required(:closing) => :atomics.atomics_ref(),
          optional(atom()) => term()
        }

  @doc """
  Starts the tree. `opts`: `socket_path:` (absolute, at most
  #{Service.socket_path_max_bytes()} bytes, not named like the manifest beside
  it in any letter case, in a 0700 folder of this uid), `version:`,
  `max_sessions:` (an integer in 1..#{@max_sessions},
  #{Sessions.default_max_sessions()} when absent), `nonce:` (tests only), and
  the `Sessions` options `#{inspect(@session_keys)}`.
  """
  @spec start(keyword()) ::
          {:ok, pid(), info()}
          | {:error,
             :socket_path_taken
             | :socket_in_use
             | :foreign_manifest
             | :manifest_unverified
             | :serve_unavailable
             | {:socket_in_use | :manifest_unverified | :serve_unavailable, Path.t()}}
  def start(opts) do
    if Keyword.keyword?(opts) do
      tag = make_ref()

      case GenServer.start(__MODULE__, {opts, self(), tag}) do
        {:ok, stack} ->
          ready(stack, tag)

        {:error, {:shutdown, reason}}
        when reason in [
               :socket_path_taken,
               :socket_in_use,
               :foreign_manifest,
               :manifest_unverified
             ] ->
          {:error, reason}

        # round 13: with the hidden name an entry the cleanup moved aside
        # was left under (`Manifest.remove_same/3`)
        {:error, {:shutdown, {reason, aside}}}
        when reason in [:socket_in_use, :manifest_unverified, :serve_unavailable] and
               is_binary(aside) ->
          {:error, {reason, aside}}

        {:error, _reason} ->
          {:error, :serve_unavailable}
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
  and the manifest is gone or known to be another's (including another body
  version), and for a stack that has already ended; `{:error, :timeout}` when that was not done within its bound
  (a manifest of this serve that could not be removed, or could not be read
  safely, counts as not done: the listener is still stopped, and `stop/1`
  tries the removal again).
  """
  @spec stop_accepting(pid()) :: :ok | {:error, :timeout}
  def stop_accepting(stack) do
    GenServer.call(stack, :stop_accepting, @service_ms + @margin_ms)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ended -> :ok
  end

  @doc """
  pass 89a (T8-F1): after `stop_accepting/1` and before the runs stop, every
  session's backend stops draining its queue, so a stopped turn's end starts
  no queued prompt, and from then on refuses a request that would launch a
  run.

  Gate C (GCS4): it takes what `start/1` answered (`info.sessions` and
  `info.closing`, see `closer()`) and asks the owner nothing, since the owner
  may be the very process that did not answer `stop_accepting/1`. It first
  sets the sessions' shared closing flag itself (an `:atomics` write, which
  nothing can hold up; under the serve's close already set at the close's
  start, gate C-4, so this write repeats it): every session's backend reads
  it at each drain step and before it admits a launch, and one started
  later reads it at its
  `init/1`. Then it asks every session's backend (`Sessions.quiesce/2`, one
  overall bound of #{@quiesce_ms} ms), so one that was inside a callback has
  left it. `:ok` also when the sessions table has ended (the tree, backends
  included, goes with it: `:one_for_all`); `{:error, :timeout}` when the
  table or a session did not answer within the bound (the flag is set even
  then).
  """
  @spec quiesce(closer()) :: :ok | {:error, :timeout}
  def quiesce(%{sessions: sessions, closing: closing}) do
    :ok = :atomics.put(closing, 1, 1)
    ref = Process.monitor(sessions)

    # A table seen gone is not asked (its warning would say nothing new);
    # one that ends meanwhile, or whose end is seen only after the ask (a
    # monitor is a signal), answers its own end too.
    try do
      if table_gone?(ref) do
        :ok
      else
        result = Sessions.quiesce(sessions, @quiesce_ms)
        if table_gone?(ref), do: :ok, else: result
      end
    after
      Process.demonitor(ref, [:flush])
    end
  end

  # Whether the table's end is already here (no wait).
  defp table_gone?(ref) do
    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> true
    after
      0 -> false
    end
  end

  @doc """
  Stops the tree and the owner. Idempotent. `{:error, :timeout}` past
  `stop_budget_ms/0`, when the tree had to be killed, or when a manifest of
  this serve is still in place. A removed manifest or another serve's manifest
  (including another body version) counts as `:ok`.
  """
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

  # The owner's own wait for the tree: the stop budget less half its margin,
  # which covers the manifest, the end of a killed supervisor (`@kill_ms`)
  # and the answer.
  defp tree_ms, do: stop_budget_ms() - div(@margin_ms, 2)

  # The owner's own wait for the Service's stop: its shutdown and half the
  # margin; `stop_accepting/1`'s caller waits the whole margin.
  defp service_wait_ms, do: @service_ms + div(@margin_ms, 2)

  @impl true
  def init({opts, caller, tag}) do
    Process.flag(:trap_exit, true)
    caller_ref = Process.monitor(caller)

    case options(opts) do
      {:ok, options} ->
        case clear_stale(options) do
          :ok ->
            # Only an opting-in foreground caller owns the ordered update close.
            owner = if opts[:update_owner] == caller, do: caller

            session_opts =
              [update_owner: owner, version: options.version] ++ Keyword.take(opts, @session_keys)

            start_tree(options, session_opts, {caller, caller_ref, tag})

          {:error, :socket_path_taken} ->
            {:stop, {:shutdown, :socket_path_taken}}

          # round 11 (C14/D26): left as they were
          {:error, :foreign_manifest} ->
            start_failed("foreign manifest")
            {:stop, {:shutdown, :foreign_manifest}}

          {:error, :socket_in_use} ->
            start_failed("socket in use")
            {:stop, {:shutdown, :socket_in_use}}

          # round 12 (C14/D26): a manifest it cannot verify as a leftover of
          # its own protocol, left as it was
          {:error, :manifest_unverified} ->
            start_failed("unverified manifest")
            {:stop, {:shutdown, :manifest_unverified}}

          {:error, :cleanup} ->
            start_failed(:cleanup)
            {:stop, {:shutdown, :serve_unavailable}}

          # round 13: what it moved aside stays there, and its name is said
          {:error, {why, aside}} ->
            {stage, reason, what} = left_aside(why)
            start_failed(stage)
            Logger.error("ncode serve: #{what}; it was left at #{aside}")
            {:stop, {:shutdown, {reason, aside}}}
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
      # Round 13: `{aside, stat}` once its removal moved this serve's own
      # manifest aside and could not remove it there.
      left: nil,
      seam: options.seam,
      uid: options.uid,
      nonce: nonce,
      source_epoch: epoch,
      sessions: nil,
      # Gate C (GCS4): the sessions' closing flag, made here and given to
      # the table, so `start/1`'s info carries it and the close's
      # `quiesce/1` sets it without asking this owner.
      closing: :atomics.new(1, []),
      # The listener until it is seen ending (`stop_service/1`).
      service: nil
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
                   max_sessions: max,
                   closing: state.closing
                 ] ++ session_opts},
                :sessions,
                @sessions_ms
              )},
           {:service, {:ok, service}} <-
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
           # round 12 (C14/D26): published only where nothing is, so an entry
           # that appeared after the cleanup is never replaced
           {:manifest, :ok} <-
             {:manifest,
              publish(options, %{
                version: options.version,
                body_version: Manifest.body_version(),
                source_epoch: epoch,
                nonce: nonce,
                pid: String.to_integer(System.pid()),
                started_at: published_at(options.clock)
              })} do
        {:ok, %{state | sessions: sessions, service: service}}
      end

    case result do
      {:ok, state} ->
        send(caller, {tag, info(state)})
        {:ok, state}

      # nothing of this serve's was published, and what is there stays
      {:manifest, {:error, {:pre_publication, :eexist}}} ->
        start_failed("unverified manifest")
        _ = stop_tree(supervisor, tree_ms())
        {:stop, {:shutdown, :manifest_unverified}}

      {stage, _failure} ->
        start_failed(stage)
        _ = stop_tree(supervisor, tree_ms())
        _ = remove_own_manifest(state)
        {:stop, {:shutdown, :serve_unavailable}}
    end
  end

  defp publish(options, manifest) do
    _ = options.seam.(:publish)
    Manifest.write(options.manifest, manifest, uid: options.uid, replace: false)
  end

  @impl true
  def handle_call(:stop_accepting, _from, state) do
    {removed, state} = remove_own_manifest(state)
    {stopped, state} = stop_service(state)

    reply = if removed == :ok and stopped == :ok, do: :ok, else: {:error, :timeout}
    {:reply, reply, state}
  end

  # A removal still pending (`stop_accepting/1` could not do it) is tried
  # again; one that fails again is answered, never reported as done.
  def handle_call(:stop, _from, state) do
    {removed, state} = remove_own_manifest(state)
    stopped = stop_tree(state.supervisor, tree_ms())
    reply = if removed == :ok and stopped == :ok, do: :ok, else: {:error, :timeout}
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
      sessions: state.sessions,
      closing: state.closing
    }
  end

  defp start_failed(stage), do: Logger.error("ncode serve could not start (stage: #{stage})")

  # The tree's stop, bounded: a supervisor that has not ended within
  # `timeout` (one that is stalled reads no stop) is killed, its children
  # get the exit through their links, its end is awaited for at most
  # `@kill_ms`, and the answer is a timeout. Used by every path that stops
  # the tree: `stop/1`, the caller's end, a failed start and `terminate/2`.
  defp stop_tree(nil, _timeout), do: :ok

  defp stop_tree(supervisor, timeout) do
    ref = Process.monitor(supervisor)

    stopped =
      try do
        Supervisor.stop(supervisor, :normal, timeout)
      catch
        # `GenServer.stop/3` wraps `:proc_lib.stop/3`'s timeout with its call.
        :exit, {:timeout, {GenServer, :stop, _args}} -> :timeout
        :exit, :timeout -> :timeout
        # Gone already, or ended with another reason: it has ended.
        :exit, _ended -> :ok
      end

    if stopped == :ok and ended?(ref) do
      :ok
    else
      Process.exit(supervisor, :kill)
      ended?(ref) || Process.demonitor(ref, [:flush])
      {:error, :timeout}
    end
  end

  defp ended?(ref) do
    receive do
      {:DOWN, ^ref, :process, _supervisor, _reason} -> true
    after
      @kill_ms -> false
    end
  end

  # The Service only (its connections with it). Stopped means the Service's
  # own end, seen through a monitor of it: neither the supervisor's answer
  # nor the end of the call that asked for the stop counts by itself (a
  # supervisor that dies mid-call leaves a Service that may not have read its
  # shutdown yet, its listener still open). The supervisor kills the Service
  # after `@service_ms`; the owner waits for its end at most
  # `service_wait_ms/0`. The `terminate_child` call runs in a task of the
  # owner, ended once that wait is over, so a supervisor that does not
  # answer leaves the owner free to answer and to stop. A Service seen
  # ending is not asked again.
  defp stop_service(%{service: nil} = state), do: {:ok, state}

  defp stop_service(%{supervisor: supervisor, service: service} = state) do
    ref = Process.monitor(service)

    task =
      Task.async(fn ->
        try do
          Supervisor.terminate_child(supervisor, :service)
        catch
          # The supervisor is gone; the Service's end is awaited all the same.
          :exit, _gone -> :gone
        end
      end)

    stopped =
      receive do
        {:DOWN, ^ref, :process, ^service, _reason} -> :ok
      after
        service_wait_ms() ->
          Process.demonitor(ref, [:flush])
          {:error, :timeout}
      end

    _ = Task.shutdown(task, :brutal_kill)
    {stopped, if(stopped == :ok, do: %{state | service: nil}, else: state)}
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
  # once. Nothing of this serve's is left when it is absent, holds another
  # nonce or body version, or is no manifest at all (`:invalid`). One that cannot be read
  # safely (`:unsafe`: its mode or owner changed, say) may still be this
  # serve's, under the same inode and nonce: its removal stays pending and
  # the failure is answered.
  #
  # Round 13: its removal moves it aside first (`Manifest.remove_same/3`).
  # When it cannot be removed there, it is still this serve's: the log names
  # that hidden name, the removal stays pending (never done), and the next
  # try removes it from that name, only while it is the very file.
  defp remove_own_manifest(%{manifest_gone: true} = state), do: {:ok, state}

  defp remove_own_manifest(%{left: {aside, stat}} = state) do
    opts = [seam: state.seam, retry_owner: {state.uid, state.nonce}]
    removed(state, Manifest.remove_same(aside, stat, opts), stat)
  end

  defp remove_own_manifest(%{manifest: manifest, nonce: nonce, uid: uid} = state) do
    result =
      Manifest.with_file(manifest, [uid: uid], fn
        %{nonce: ^nonce}, stat ->
          removed(state, Manifest.remove_same(manifest, stat, seam: state.seam), stat)

        _another, _stat ->
          gone(state)
      end)

    case result do
      {:ok, answer} ->
        answer

      {:error, :absent} ->
        gone(state)

      {:error, :invalid} ->
        gone(state)

      {:error, {:other_version, _}} ->
        gone(state)

      {:error, reason} ->
        not_removed(state, reason)
    end
  end

  defp removed(state, :ok, _stat), do: gone(state)
  defp removed(state, {:error, :replaced}, _stat), do: gone(state)

  # replaced after the read: nothing of this serve's is left, and what
  # replaced it stays where the removal moved it
  defp removed(state, {:error, {:replaced, aside}}, _stat) do
    Logger.error(
      "ncode serve: what replaced its manifest could not be put back; it was left at #{aside}"
    )

    gone(state)
  end

  defp removed(state, {:error, {:aside, aside, reason}}, stat) do
    Logger.error(
      "ncode serve: its manifest could not be removed (#{category(reason)}); it was left at #{aside}"
    )

    {{:error, reason}, %{state | left: {aside, stat}}}
  end

  defp removed(state, {:error, reason}, _stat), do: not_removed(state, reason)

  defp gone(state), do: {:ok, %{state | manifest_gone: true, left: nil}}

  defp not_removed(state, reason) do
    Logger.error("ncode serve: its manifest could not be removed (#{category(reason)})")
    {{:error, reason}, state}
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

    # Tests only (round 12): called with `:cleanup_read` right after the
    # cleanup looked at the manifest, `:socket_dialed` right after its dial
    # found nobody on a socket left there, and `:publish` right before the
    # manifest is published; its answer is ignored. Round 13: it also goes
    # to `Manifest.remove_same/3` (`:put_back`, `:remove`).
    seam = Keyword.get(opts, :seam, fn _step -> :ok end)

    # Tests only (round 13): the clocks of the publication floor
    # (`published_at/1`), each replacing the default's.
    clock =
      case Keyword.get(opts, :clock, %{}) do
        given when is_map(given) -> Map.merge(default_clock(), given)
        other -> other
      end

    with true <- is_function(seam, 1),
         true <- clock?(clock),
         true <- is_binary(socket) and Path.type(socket) == :absolute,
         # The Service would refuse it, after the cleanup below.
         true <- byte_size(socket) <= Service.socket_path_max_bytes(),
         manifest = Manifest.path(socket),
         # On a case-insensitive volume `DAEMON.JSON` is the manifest's entry:
         # publishing the manifest would replace the socket.
         true <- not same_name?(socket, manifest),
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
         uid: uid,
         seam: seam,
         clock: clock
       }}
    else
      _ -> :error
    end
  end

  defp max_sessions?(max), do: is_integer(max) and max in 1..@max_sessions

  # Round 13 (identity): `ncode serve stop` confirms a serve only when ps
  # shows that its process started before the manifest's `started_at`
  # beyond doubt (whole seconds, no allowance: r3-contracts R1, CQ-14.2).
  # The OS process exists before this VM starts, so a manifest published in
  # a wall-clock second at least `@publication_gap_s` after the VM's own
  # start second makes that provable for every genuine serve (ps truncating
  # or subtracting whole seconds places its start at most one second late).
  # The wait is bounded (`@publication_wait_ms` on the monotonic clock, and
  # a few rounds): a wall clock that went back publishes once it is spent,
  # and a stop then only refuses, with the words to check it by hand.
  defp published_at(clock) do
    floor_s = clock.vm_start_s.() + @publication_gap_s
    deadline = System.monotonic_time(:millisecond) + @publication_wait_ms

    floor_s
    |> await_second(clock, deadline, @publication_rounds)
    |> DateTime.from_unix!()
    |> DateTime.to_iso8601()
  end

  defp await_second(floor_s, clock, deadline, rounds) do
    now_ms = clock.wall_ms.()
    left = deadline - System.monotonic_time(:millisecond)

    if div(now_ms, 1_000) >= floor_s or left <= 0 or rounds == 0 do
      div(now_ms, 1_000)
    else
      _ = clock.wait.(min(floor_s * 1_000 - now_ms, left))
      await_second(floor_s, clock, deadline, rounds - 1)
    end
  end

  defp default_clock,
    do: %{
      vm_start_s: &vm_start_s/0,
      wall_ms: fn -> System.os_time(:millisecond) end,
      wait: &Process.sleep/1
    }

  # The wall-clock second this VM started in: the OS time now less the
  # monotonic time since the VM's start (`:erlang.system_info(:start_time)`).
  defp vm_start_s do
    started = System.os_time() - (System.monotonic_time() - :erlang.system_info(:start_time))
    System.convert_time_unit(started, :native, :second)
  end

  defp clock?(%{vm_start_s: start, wall_ms: wall, wait: wait}),
    do: is_function(start, 0) and is_function(wall, 0) and is_function(wait, 1)

  defp clock?(_clock), do: false

  # Both live in one folder; their names are compared in every letter case.
  defp same_name?(socket, manifest),
    do: String.downcase(Path.basename(socket)) == String.downcase(Path.basename(manifest))

  defp private_dir(dir, uid) do
    case File.lstat(dir) do
      {:ok, %{type: :directory, uid: ^uid, mode: mode}} when band(mode, 0o7777) == 0o700 -> :ok
      _ -> :error
    end
  end

  # A socket left by a hard exit goes, and the manifest beside it; a path
  # that is anything but a socket is taken and stays. The manifest is removed
  # first, so a failure leaves the socket as it was.
  #
  # pass 89a updates lane round 11 (C14/D26): the caller's lease excludes a
  # holder of the same data, not a serve of another protocol (or anything
  # else) using only this runtime folder. So a manifest of another body
  # version is never removed (`:foreign_manifest`), and a socket something
  # accepts on, or whose dial cannot tell, is never taken over
  # (`:socket_in_use`); both stay as they were. Only a socket nobody accepts
  # on (`econnrefused`) is a leftover.
  #
  # Round 12 (C14/D26): only a manifest this serve verified as this
  # protocol's (`Manifest.with_file/3`: a 0600 regular file of this uid, this
  # body version's exact fields) is a leftover. One it cannot verify (another
  # owner or mode, not a regular file, contents that are no manifest) is
  # `:manifest_unverified` and stays as it was. A manifest it found absent is
  # never removed (something that appears there later is not a leftover),
  # and what it removes, the manifest and the socket, goes only while it is
  # the very entry it looked at (`Manifest.remove_same/3`): a replacement
  # stays where it is and refuses the start.
  defp clear_stale(%{socket: socket, manifest: manifest, uid: uid} = options) do
    result =
      Manifest.with_file(manifest, [uid: uid], fn _leftover, stat ->
        _ = options.seam.(:cleanup_read)
        clear_socket(socket, {manifest, stat}, options.seam)
      end)

    case result do
      {:ok, answer} ->
        answer

      {:error, {:other_version, _other}} ->
        {:error, :foreign_manifest}

      {:error, :absent} ->
        _ = options.seam.(:cleanup_read)
        clear_socket(socket, :absent, options.seam)

      {:error, _unverified} ->
        {:error, :manifest_unverified}
    end
  end

  defp clear_socket(socket, found, seam) do
    case File.lstat(socket) do
      {:error, :enoent} ->
        remove_found(found, :manifest_unverified, seam)

      {:ok, %{mode: mode} = stat} when band(mode, 0o170000) == 0o140000 ->
        # A live listener is in use even where creating a pin is not permitted.
        with true <- nobody_accepts?(socket),
             :ok <- remove_found(found, :manifest_unverified, seam) do
          remove_found({socket, stat}, :socket_in_use, seam)
        else
          false -> {:error, :socket_in_use}
          error -> error
        end

      _ ->
        {:error, :socket_path_taken}
    end
  end

  # Each bounded dial: only "refused" (or the socket gone meanwhile) is
  # nobody there; a connection, a timeout or a refusal by the system is not.
  defp nobody_accepts?(socket) do
    case :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], @dial_ms) do
      {:ok, connection} ->
        _ = :gen_tcp.close(connection)
        false

      {:error, reason} ->
        reason in [:econnrefused, :enoent]
    end
  rescue
    ArgumentError -> false
  end

  defp probe_socket(path, seam) do
    if nobody_accepts?(path) do
      _ = seam.(:socket_dialed)
      true
    else
      false
    end
  end

  # What replaced the entry after the look stays (round 12): the start is
  # refused as for one found there; anything else that failed is `:cleanup`.
  # Round 13: what stays under the hidden name the removal moved it to (a
  # replacement it could not put back, or the leftover it could not remove
  # there) comes with that name, `{reason, aside}`.
  defp remove_found(:absent, _replaced, _seam), do: :ok

  defp remove_found({path, stat}, replaced, seam) do
    probe = if replaced == :socket_in_use, do: &probe_socket(&1, seam)

    case Manifest.remove_same(path, stat, seam: seam, socket_probe: probe) do
      :ok -> :ok
      {:error, :replaced} -> {:error, replaced}
      {:error, {:replaced, aside}} -> {:error, {replaced, aside}}
      {:error, {:aside, aside, _reason}} -> {:error, {:cleanup, aside}}
      {:error, _reason} -> {:error, :cleanup}
    end
  end

  # `init/1`'s stage, `start/1`'s reason and the log's words for an entry
  # the cleanup left aside (round 13); never its contents.
  defp left_aside(:manifest_unverified),
    do:
      {"unverified manifest", :manifest_unverified,
       "what replaced its manifest while it started could not be put back"}

  defp left_aside(:socket_in_use),
    do:
      {"socket in use", :socket_in_use,
       "what replaced its socket while it started could not be put back"}

  defp left_aside(:cleanup),
    do:
      {:cleanup, :serve_unavailable,
       "a manifest or socket an earlier serve left could not be removed"}

  defp category(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp category(_reason), do: "unknown"
end
