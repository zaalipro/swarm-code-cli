defmodule SwarmCode.Daemon.Service do
  @moduledoc """
  Owned local-service listener for an already admitted backend.

  Starting this component does not open canonical storage or grant foundation
  admission. The caller supplies a private runtime directory and a fresh secret
  nonce, and starts it below the same owner as the admitted backend.

  pass 89a: an optional `:admit` function binds each connection, at its hello,
  to the backend, nonce, source epoch and capabilities its nonce names
  (`ncode serve`'s lobby or one of its sessions). When the key is given it
  must be a function of one argument (`nil` is refused). With `:admit`, an
  optional `:max_connections`, an integer in `max_connections_range/0`,
  bounds the clients' supervisor; it is 32 only when the key is absent (`nil`
  is refused). The socket path is absolute and at most
  `socket_path_max_bytes/0` bytes. A refused option makes `start_link/1`
  answer `{:error, :service_unavailable}` before the socket is opened.
  """
  # pass 89a gate C (Service.terminate): the shutdown its supervisors give
  # it (this child spec's; `Serve.Stack` gives it the same), and the part of
  # it `terminate/2` may spend stopping the clients and the desktop watch, so
  # the socket's cleanup always runs inside it.
  @shutdown_ms 5_000
  @terminate_ms 4_000
  # What the connections get to say why they close when the backend is gone.
  @goodbye_ms 250
  use GenServer, shutdown: @shutdown_ms
  import Bitwise
  require Logger
  @test_build Mix.env() == :test
  alias SwarmCode.Daemon.Service.{Connection, DesktopWatch, PersistedBackend}
  alias SwarmCode.Protocol.{Frame, Message, ServiceHandshake}

  # A socket path under 104 bytes (macOS's `sun_path` is 104 bytes).
  @socket_path_max_bytes 103
  @max_connections_range 1..1_024
  @accept_backoff_ms 50
  @accept_backoff_max_ms 1_000

  @doc "The longest socket path, in bytes, the Service accepts (pass 89a)."
  @spec socket_path_max_bytes() :: pos_integer()
  def socket_path_max_bytes, do: @socket_path_max_bytes

  @doc "The `:max_connections` values the Service accepts (pass 89a)."
  @spec max_connections_range() :: Range.t()
  def max_connections_range, do: @max_connections_range

  @doc """
  pass 89a gate C: the shutdown a supervisor gives the Service (its child
  spec's); `terminate/2` ends its clients and desktop watch within
  `terminate_ms/0` of it, then removes its socket.
  """
  @spec shutdown_ms() :: pos_integer()
  def shutdown_ms, do: @shutdown_ms

  @doc false
  @spec terminate_ms() :: pos_integer()
  def terminate_ms, do: @terminate_ms

  def start_link(opts) do
    if validate(opts) == :ok,
      do: GenServer.start_link(__MODULE__, opts),
      else: {:error, :service_unavailable}
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    with :ok <- validate(opts),
         {:ok, socket} <-
           :gen_tcp.listen(0, [
             :binary,
             {:ifaddr, {:local, opts[:socket_path]}},
             active: false,
             packet: :raw,
             backlog: 16,
             # pass73 T11: a Unix socket here buffers 8 KB each way, so a
             # client that pauses reading (its delivery queue full while the
             # terminal draws a big snapshot) blocks the next write at once.
             # Two seconds closed live sessions; the client itself allows its
             # owner thirty seconds per delivery, so the daemon waits longer.
             send_timeout: 45_000,
             send_timeout_close: true
           ]) do
      case File.lstat(opts[:socket_path]) do
        {:ok, expected} when band(expected.mode, 0o170000) == 0o140000 ->
          case initialize_endpoint(socket, opts, expected) do
            {:ok, _state} = success ->
              success

            _ ->
              :gen_tcp.close(socket)
              cleanup(opts[:socket_path], expected)
              {:stop, {:shutdown, :service_unavailable}}
          end

        _ ->
          :gen_tcp.close(socket)
          {:stop, {:shutdown, :service_unavailable}}
      end
    else
      _ -> {:stop, {:shutdown, :service_unavailable}}
    end
  end

  defp initialize_endpoint(socket, opts, expected) do
    with :ok <- File.chmod(opts[:socket_path], 0o600),
         {:ok, stat} <- File.lstat(opts[:socket_path]),
         true <- same_endpoint?(stat, expected) and band(stat.mode, 0o7777) == 0o600,
         {:ok, clients} <-
           DynamicSupervisor.start_link(
             strategy: :one_for_one,
             max_children: Keyword.get(opts, :max_connections, 32)
           ) do
      config =
        Map.new(opts)
        |> Map.put_new(:capabilities, default_capabilities())

      owner = self()
      acceptor = spawn_link(fn -> accept(socket, clients, config) end)
      desktop_watch = start_desktop_watch(opts[:backend])
      # Covers untrappable listener death. Namespace replacement is preserved.
      spawn(fn ->
        ref = Process.monitor(owner)

        receive do
          {:DOWN, ^ref, :process, ^owner, _} -> cleanup(opts[:socket_path], stat)
        end
      end)

      {:ok,
       %{
         socket: socket,
         path: opts[:socket_path],
         stat: stat,
         clients: clients,
         acceptor: acceptor,
         desktop_watch: desktop_watch,
         backend_monitor: Process.monitor(opts[:backend])
       }}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{backend_monitor: ref} = state) do
    await_clients(state.clients)
    {:stop, :normal, state}
  end

  def handle_info({:EXIT, pid, _}, %{acceptor: pid} = state), do: {:stop, :normal, state}
  def handle_info({:EXIT, pid, _}, %{clients: pid} = state), do: {:stop, :normal, state}
  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    deadline = System.monotonic_time(:millisecond) + @terminate_ms
    :gen_tcp.close(state.socket)
    if Process.alive?(state.acceptor), do: Process.exit(state.acceptor, :shutdown)
    stop_within(state.clients, &Supervisor.stop(&1, :normal, &2), deadline)
    stop_within(state[:desktop_watch], &GenServer.stop(&1, :normal, &2), deadline)
    cleanup(state.path, state.stat)
  end

  # Each connection watches the backend too, and ends by itself once it has logged why. One that
  # is ended from here says nothing. One that is still greeting has no backend to watch.
  defp await_clients(clients) do
    refs =
      for {_, pid, _, _} when is_pid(pid) <- DynamicSupervisor.which_children(clients),
          do: Process.monitor(pid)

    deadline = System.monotonic_time(:millisecond) + @goodbye_ms

    Enum.each(refs, fn ref ->
      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> :ok
      end
    end)
  catch
    :exit, _reason -> :ok
  end

  # Gate C (Service.terminate): the clients and then the watch share one
  # deadline (the clients' 5 s and the watch's 5 s once added up past the
  # Service's own shutdown, which ended it before its cleanup). One that has
  # not stopped by then, or whose stop exits (`:timeout`), is killed.
  defp stop_within(pid, stop, deadline) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        stop.(pid, max(deadline - System.monotonic_time(:millisecond), 1))
      catch
        :exit, _reason -> Process.exit(pid, :kill)
      end
    end

    :ok
  end

  defp stop_within(_none, _stop, _deadline), do: :ok

  # cli020 C4 (bugs-6): a saved session watches for the ncode app opening on
  # the same database (`DesktopWatch`, every 10 s); its backend tells the
  # client. The live backend opens no database, so it gets none. Off in test
  # builds unless a test turns it on (`:desktop_watch`).
  defp start_desktop_watch(backend) do
    with true <- Application.get_env(:swarm_code_daemon, :desktop_watch, not @test_build),
         {:dictionary, dictionary} <- Process.info(backend, :dictionary),
         {PersistedBackend, :init, 1} <- Keyword.get(dictionary, :"$initial_call"),
         {:ok, watch} <- DesktopWatch.start_link(subscriber: backend) do
      watch
    else
      _ -> nil
    end
  end

  @doc """
  The capabilities a connection is granted unless the launcher names others:
  every capability of the handshake's closed set (pass74 S1-5 adds `settings`)
  except `session` (pass 89a: `ncode serve`'s lobby connection holds only
  that one; a serve session's connection gets this default set).
  """
  @spec default_capabilities() :: [atom()]
  def default_capabilities,
    do: [
      :query,
      :detail,
      :watch,
      :conversation_open,
      :conversation_list,
      :conversation_new,
      :mark_seen,
      :project_update,
      :dispatch_send,
      :run_pause,
      :run_continue,
      :run_stop,
      :run_steer,
      :approval_resolve,
      :feature_command,
      :question_answer,
      :settings,
      # cli020 C: the queue, run retry, the shell escape, rewind, the
      # clipboard inbox and prompt history.
      :queue,
      :history,
      :rewind,
      :shell,
      :attachment,
      :run_retry,
      # orbit: home.overview and conversation.search.
      :home
    ]

  @impl true
  def format_status(status), do: %{status | state: %{status: :listening}}

  # Phase gate A (G7): running out of descriptors (or ports) is passing: the
  # loop waits (#{@accept_backoff_ms} ms, doubling to #{@accept_backoff_max_ms} ms) and
  # accepts again, every client it has keeps its connection, and the first
  # error of a streak is logged once. The listener's own close ends the loop
  # (the Service is stopping); any other error ends it as before.
  defp accept(listener, clients, config, backoff \\ nil) do
    case accept_once(listener, config) do
      {:error, reason} when reason in [:emfile, :enfile, :system_limit] ->
        if backoff == nil,
          do:
            Logger.warning(
              "SwarmCode daemon: a connection could not be accepted (#{reason}); " <>
                "the listener tries again"
            )

        wait = if backoff, do: min(backoff * 2, @accept_backoff_max_ms), else: @accept_backoff_ms

        receive do
        after
          wait -> accept(listener, clients, config, wait)
        end

      {:ok, socket} ->
        case DynamicSupervisor.start_child(clients, {Connection, config}) do
          {:ok, client} ->
            case :gen_tcp.controlling_process(socket, client) do
              :ok ->
                send(client, {:socket, socket})

              _ ->
                :gen_tcp.close(socket)
                DynamicSupervisor.terminate_child(clients, client)
            end

          _ ->
            :gen_tcp.close(socket)
        end

        accept(listener, clients, config)

      _closed_or_other ->
        :ok
    end
  end

  # The test seam (like `QueueRecovery`'s): a function of the socket path that
  # answers `:accept` (accept for real) or an accept's `{:error, reason}`.
  # Unset, every accept is real.
  defp accept_once(listener, config) do
    case Application.get_env(:swarm_code_daemon, :service_accept_seam) do
      seam when is_function(seam, 1) ->
        case seam.(config.socket_path) do
          {:error, _reason} = injected -> injected
          _accept -> :gen_tcp.accept(listener)
        end

      _none ->
        :gen_tcp.accept(listener)
    end
  end

  defp validate(opts) do
    with true <- Keyword.keyword?(opts),
         true <-
           Enum.sort(Keyword.keys(opts)) in [
             Enum.sort([:socket_path, :nonce, :source_epoch, :backend]),
             Enum.sort([:socket_path, :nonce, :source_epoch, :backend, :capabilities]),
             # pass 89a: `ncode serve` admits each hello through its sessions.
             Enum.sort([:socket_path, :nonce, :source_epoch, :backend, :capabilities, :admit]),
             Enum.sort([
               :socket_path,
               :nonce,
               :source_epoch,
               :backend,
               :capabilities,
               :admit,
               :max_connections
             ])
           ],
         path when is_binary(path) <- opts[:socket_path],
         true <- Path.type(path) == :absolute and byte_size(path) <= @socket_path_max_bytes,
         {:error, :enoent} <- File.lstat(path),
         {:ok, %{type: :directory, mode: mode}} <- File.lstat(Path.dirname(path)),
         true <- band(mode, 0o7777) == 0o700,
         true <- is_pid(opts[:backend]) and node(opts[:backend]) == node(),
         # pass 89a: a key that is given must hold a valid value; nil is not
         # "absent" (it would select the configured nonce without saying so).
         true <- not Keyword.has_key?(opts, :admit) or is_function(opts[:admit], 1),
         true <-
           not Keyword.has_key?(opts, :max_connections) or
             (is_integer(opts[:max_connections]) and
                opts[:max_connections] in @max_connections_range),
         {:ok, _} <-
           Frame.encode(%Message{
             version: 1,
             type: :hello,
             request_id: opts[:source_epoch],
             nonce: opts[:nonce],
             scope: nil,
             sequence: nil,
             occurred_at: nil,
             body: ServiceHandshake.hello()
           }) do
      :ok
    else
      _ -> :error
    end
  end

  defp cleanup(path, expected) do
    case File.lstat(path) do
      {:ok, stat} ->
        if same_endpoint?(stat, expected), do: File.rm(path), else: :ok

      _ ->
        :ok
    end
  end

  defp same_endpoint?(stat, expected) do
    band(stat.mode, 0o170000) == 0o140000 and stat.inode == expected.inode and
      stat.major_device == expected.major_device and stat.minor_device == expected.minor_device and
      stat.uid == expected.uid
  end
end
