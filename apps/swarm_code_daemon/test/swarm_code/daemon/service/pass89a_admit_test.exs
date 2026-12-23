defmodule SwarmCode.Daemon.Service.Pass89aAdmitTest do
  @moduledoc """
  pass 89a: a Service with `:admit` binds each connection to the backend its
  hello's nonce names (`ncode serve`'s lobby or one session), with that
  binding's epoch and capabilities, and refuses any other nonce.
  """
  use ExUnit.Case, async: true
  @moduletag :capture_log
  alias SwarmCode.Daemon.Service
  alias SwarmCode.Daemon.Service.RequestRouter
  import SwarmCode.Test.ConnectionDrain
  alias SwarmCode.Test.SocketKeeper
  alias SwarmCode.Protocol.{Envelope, Frame, Message, Scope, ServiceHandshake, ServiceRequest}

  @lobby String.duplicate("L", 43)
  @session String.duplicate("S", 43)
  @stranger String.duplicate("X", 43)
  @global %Scope{kind: :global, id: nil, generation: 0}

  @held "7d01acff-9999-4999-8999-999999999999"

  # A backend that answers every request with its own name. A `run.pending`
  # for `@held` is answered only after the test sends `:release` (`:drop`
  # forgets it); the backend keeps answering meanwhile. A watch is reported to
  # the test, which answers it (or not) itself, and so is every unwatch.
  defp backend(name) do
    test = self()

    start_supervised!(
      Supervisor.child_spec({Task, fn -> answer(name, test, %{held: nil, callers: %{}}) end},
        id: {:backend, name}
      )
    )
  end

  defp answer(name, test, %{held: held} = state) do
    receive do
      {:"$gen_call", from, {:service_request, _id, _scope, %{params: %{"run_id" => @held}}}} ->
        send(test, {:held, self()})
        answer(name, test, %{state | held: from})

      :release when held != nil ->
        GenServer.reply(
          held,
          {:ok,
           %{
             "op" => "result",
             "response_kind" => "echo",
             "value" => %{"backend" => name, "op" => "held"}
           }}
        )

        answer(name, test, %{state | held: nil})

      :drop ->
        answer(name, test, %{state | held: nil})

      {:"$gen_call", {caller, _} = from, {:service_watch, _connection, _id, _scope, request}} ->
        ref = request.params["watch_ref"]
        send(test, {:watching, ref, from})
        send(test, {:watching_from, name, ref})
        answer(name, test, %{state | callers: Map.put(state.callers, ref, caller)})

      # Each unwatch also says whether the worker that asked for the watch
      # still lived when the unwatch was handled: a live worker could still
      # register the watch after it. A fact read once here, not a wait.
      {:service_unwatch, _connection, ref} ->
        send(test, {:unwatched, ref, worker_alive?(state.callers[ref])})
        send(test, {:unwatched_from, name, ref})
        answer(name, test, state)

      {:service_credit, _connection, ref, sequence} ->
        send(test, {:credit_from, name, ref, sequence})
        answer(name, test, state)

      {:service_ready, _connection, ref} ->
        send(test, {:ready_from, name, ref})
        answer(name, test, state)

      {:"$gen_call", from, {:service_request, _id, _scope, request}} ->
        GenServer.reply(
          from,
          {:ok,
           %{
             "op" => "result",
             "response_kind" => "echo",
             "value" => %{"backend" => name, "op" => Atom.to_string(request.operation)}
           }}
        )

        answer(name, test, state)

      :stop ->
        :ok

      _other ->
        answer(name, test, state)
    end
  end

  defp worker_alive?(nil), do: false
  defp worker_alive?(pid), do: Process.alive?(pid)

  # An admit function over a fixed table of bindings. It runs in the
  # connection's process, so it tells the test which connection it admitted.
  defp admitting(bindings) do
    test = self()

    fn nonce ->
      case Map.fetch(bindings, nonce) do
        {:ok, binding} ->
          send(test, {:admitted, nonce, self()})
          {:ok, binding}

        :error ->
          :error
      end
    end
  end

  defp lobby_binding(c, capabilities \\ [:session]),
    do: %{
      nonce: @lobby,
      backend: c.lobby,
      capabilities: capabilities,
      source_epoch: c.lobby_epoch
    }

  # GA2 (GA-21): a session binding distinct from the lobby backend; it holds
  # `run.pending` (:session) and a watch (:watch, already in the defaults, so
  # named explicitly here rather than duplicated).
  defp session_binding(c),
    do: %{
      nonce: @session,
      backend: c.session,
      capabilities: [:session, :watch],
      source_epoch: c.session_epoch
    }

  defp service_opts(c, name, extra),
    do:
      [
        socket_path: Path.join(c.dir, name),
        nonce: @lobby,
        source_epoch: c.lobby_epoch,
        backend: c.lobby,
        capabilities: [:session]
      ] ++ extra

  # A second Service beside the setup's, named `name`; answers its pid and path.
  defp start_service(c, name, extra) do
    opts = service_opts(c, name, extra)
    pid = start_supervised!(Supervisor.child_spec({Service, opts}, id: {:service, name}))
    {pid, opts[:socket_path]}
  end

  setup do
    dir =
      Path.join(
        "/tmp",
        "p89a-#{:os.getpid()}-#{Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)}"
      )

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    # T5-F16: before every Service, so the test's client sockets close after it.
    SocketKeeper.start!()
    lobby = backend("lobby")
    session = backend("session")
    lobby_epoch = Ecto.UUID.generate()
    session_epoch = Ecto.UUID.generate()

    admit =
      admitting(%{
        @lobby => %{
          nonce: @lobby,
          backend: lobby,
          capabilities: [:session],
          source_epoch: lobby_epoch
        },
        @session => %{
          nonce: @session,
          backend: session,
          capabilities: Service.default_capabilities(),
          source_epoch: session_epoch
        }
      })

    path = Path.join(dir, "s")

    service =
      start_supervised!(
        {Service,
         socket_path: path,
         nonce: @lobby,
         source_epoch: lobby_epoch,
         backend: lobby,
         capabilities: [:session],
         admit: admit}
      )

    %{
      service: service,
      path: path,
      dir: dir,
      lobby: lobby,
      session: session,
      lobby_epoch: lobby_epoch,
      session_epoch: session_epoch
    }
  end

  defp connect(path, nonce) do
    socket = connect!(path)
    :ok = :gen_tcp.send(socket, Frame.encode!(hello(nonce)))
    {socket, next(socket)}
  end

  # T5-F16: a client socket the keeper owns, so it closes after the Service.
  defp connect!(path) do
    {:ok, socket} =
      :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :raw], 1000)

    SocketKeeper.keep(socket)
  end

  defp hello(nonce),
    do: %Message{
      version: 1,
      type: :hello,
      request_id: Ecto.UUID.generate(),
      nonce: nonce,
      scope: nil,
      sequence: nil,
      occurred_at: nil,
      body: ServiceHandshake.hello()
    }

  defp next(socket) do
    with {:ok, <<length::32>>} <- :gen_tcp.recv(socket, 4, 5000),
         {:ok, bytes} <- :gen_tcp.recv(socket, length, 5000) do
      Envelope.decode(bytes)
    end
  end

  defp send_request(socket, nonce, %ServiceRequest{} = request) do
    {:ok, body} = ServiceRequest.encode(request, @global)

    message = %Message{
      version: 1,
      type: :request,
      request_id: Ecto.UUID.generate(),
      nonce: nonce,
      scope: @global,
      sequence: nil,
      occurred_at: nil,
      body: body
    }

    :gen_tcp.send(socket, Frame.encode!(message))
  end

  defp request(socket, nonce, %ServiceRequest{} = request) do
    :ok = send_request(socket, nonce, request)
    next(socket)
  end

  defp pending,
    do: %ServiceRequest{
      operation: :run_pending,
      params: %{"run_id" => Ecto.UUID.generate()},
      timeout_ms: 5_000
    }

  defp list,
    do: %ServiceRequest{
      operation: :conversation_list,
      params: %{"cursor" => nil, "page_size" => 50, "byte_limit" => 262_144},
      timeout_ms: 5_000
    }

  test "the lobby nonce binds the lobby: its epoch, capability session, its backend", c do
    {socket, {:ok, %Message{type: :hello_ok, body: body}}} = connect(c.path, @lobby)
    assert {:ok, hello} = ServiceHandshake.decode_hello_ok(body)
    assert hello.source_epoch == c.lobby_epoch
    assert hello.capabilities == [:session]

    expected? =
      match?(
        {:ok, %Message{type: :response, body: %{"value" => %{"backend" => "lobby"}}}},
        request(socket, @lobby, pending())
      )

    assert expected?, "unexpected service reply"
  end

  test "a session nonce binds that session's backend, epoch and capabilities", c do
    {socket, {:ok, %Message{type: :hello_ok, body: body}}} = connect(c.path, @session)
    assert {:ok, hello} = ServiceHandshake.decode_hello_ok(body)
    assert hello.source_epoch == c.session_epoch
    assert length(hello.capabilities) == length(Service.default_capabilities())

    expected? =
      match?(
        {:ok, %Message{type: :response, body: %{"value" => %{"backend" => "session"}}}},
        request(socket, @session, list())
      )

    assert expected?, "unexpected service reply"
  end

  test "an unknown nonce is closed at the hello", c do
    {_socket, reply} = connect(c.path, @stranger)
    closed? = match?({:error, :closed}, reply)
    assert closed?, "expected the hello to be refused"
  end

  test "a request must carry the nonce its connection was admitted with", c do
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @session)
    expected? = match?({:error, :closed}, request(socket, @lobby, list()))
    assert expected?, "unexpected service reply"
  end

  test "the lobby has only its own capability", c do
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @lobby)
    expected? = match?({:error, :closed}, request(socket, @lobby, list()))
    assert expected?, "unexpected service reply"
  end

  test "a session's backend ending closes its connections, not the lobby's", c do
    {lobby, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @lobby)
    {session, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @session)
    send(c.session, :stop)
    expected? = match?({:error, :closed}, next(session))
    assert expected?, "unexpected service reply"
    expected? = match?({:ok, %Message{type: :response}}, request(lobby, @lobby, pending()))
    assert expected?, "unexpected service reply"
  end

  test "admit, when given, must be a function of one argument; nil is refused", c do
    for admit <- [:nope, nil, fn -> :error end, fn _, _ -> :error end] do
      assert {:error, :service_unavailable} =
               Service.start_link(service_opts(c, "t", admit: admit))

      assert {:error, :service_unavailable} =
               Service.start_link(service_opts(c, "t", admit: admit, max_connections: 4))
    end

    refute File.exists?(Path.join(c.dir, "t"))
  end

  test "max_connections is an integer in 1..1_024, and 32 only when it is absent", c do
    admit = admitting(%{@lobby => lobby_binding(c)})

    for limit <- [0, 1_025, nil, -1, 1.0, "32"] do
      assert {:error, :service_unavailable} =
               Service.start_link(service_opts(c, "r", admit: admit, max_connections: limit))
    end

    refute File.exists?(Path.join(c.dir, "r"))

    {one, _path} = start_service(c, "one", admit: admit, max_connections: 1)
    {most, _path} = start_service(c, "most", admit: admit, max_connections: 1_024)
    {absent, _path} = start_service(c, "absent", admit: admit)

    assert max_children(one) == 1
    assert max_children(most) == 1_024
    assert max_children(absent) == 32
    assert max_children(c.service) == 32
  end

  defp max_children(service) do
    %{clients: clients} = :sys.get_state(service)
    :sys.get_state(clients).max_children
  end

  defp held_pending(timeout_ms),
    do: %ServiceRequest{
      operation: :run_pending,
      params: %{"run_id" => @held},
      timeout_ms: timeout_ms
    }

  defp watch(ref),
    do: %ServiceRequest{
      operation: :watch,
      params: %{"watch_ref" => ref, "slot" => "shell", "page_size" => 20, "byte_limit" => 65_536},
      timeout_ms: 10_000
    }

  defp unwatch(ref),
    do: %ServiceRequest{operation: :unwatch, params: %{"watch_ref" => ref}, timeout_ms: 1_000}

  test "a run.pending past its deadline is an error frame; the connection stays", c do
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @lobby)

    expected? =
      match?(
        {:ok, %Message{type: :error, body: %{"code" => "deadline_expired"}}},
        request(socket, @lobby, held_pending(200))
      )

    assert expected?, "unexpected service reply"

    assert_receive {:held, backend}, 2_000
    send(backend, :drop)

    expected? =
      match?(
        {:ok, %Message{type: :response, body: %{"value" => %{"backend" => "lobby"}}}},
        request(socket, @lobby, pending())
      )

    assert expected?, "unexpected service reply"
  end

  test "an admit that answers after the handshake deadline closes without hello_ok", c do
    test = self()
    epoch = Ecto.UUID.generate()
    slow = String.duplicate("W", 43)

    admit = fn
      ^slow ->
        send(test, {:admitting, self()})

        receive do
          :go ->
            {:ok, %{nonce: slow, backend: c.lobby, capabilities: [:session], source_epoch: epoch}}
        end

      _other ->
        :error
    end

    {_service, path} = start_service(c, "d", admit: admit)
    socket = connect!(path)
    :ok = :gen_tcp.send(socket, Frame.encode!(hello(slow)))
    assert_receive {:admitting, connection}, 2_000
    # The handshake timer has fired while the admit was held.
    wait_for_message(connection, &match?({:handshake_timeout, _}, &1), 50)
    send(connection, :go)
    expected? = match?({:error, :closed}, next(socket))
    assert expected?, "unexpected service reply"
  end

  defp wait_for_message(pid, match?, tries) when tries > 0 do
    {:messages, messages} = Process.info(pid, :messages)

    unless Enum.any?(messages, match?) do
      receive do
      after
        100 -> wait_for_message(pid, match?, tries - 1)
      end
    end
  end

  test "after the peer's EOF the request in flight is still answered, then the connection closes",
       c do
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @lobby)
    assert_receive {:admitted, @lobby, connection}, 2_000
    :ok = send_request(socket, @lobby, held_pending(5_000))
    assert_receive {:held, backend}, 2_000
    :ok = :gen_tcp.shutdown(socket, :write)
    # The connection has handled the EOF before the answer exists.
    wait_until(fn -> draining?(connection) end)
    send(backend, :release)

    expected? =
      match?(
        {:ok, %Message{type: :response, body: %{"value" => %{"op" => "held"}}}},
        next(socket)
      )

    assert expected?, "unexpected service reply"
    expected? = match?({:error, :closed}, next(socket))
    assert expected?, "unexpected service reply"
  end

  test "a frame left unfinished before the EOF does not cut the drain short", c do
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @lobby)
    assert_receive {:admitted, @lobby, connection}, 2_000
    :ok = send_request(socket, @lobby, held_pending(10_000))
    assert_receive {:held, backend}, 2_000
    # A header that names 64 bytes, then 8 of them: the partial-frame timer runs.
    :ok = :gen_tcp.send(socket, <<64::32, "01234567">>)
    wait_until(fn -> :sys.get_state(connection).partial_timer != nil end)
    assert :sys.get_state(connection).decoder.buffered_bytes == 8
    :ok = :gen_tcp.shutdown(socket, :write)
    wait_until(fn -> draining?(connection) end)
    # Phase gate A (G9): the unfinished frame's bytes went with the EOF; the
    # drain holds no input while the reply is pending.
    assert %{phase: :header, buffered_bytes: 0} = :sys.get_state(connection).decoder
    monitor = Process.monitor(connection)
    # The partial-frame timer (2 s from the partial bytes) would have closed
    # the connection inside this window.
    refute_receive {:DOWN, ^monitor, :process, _, _}, 2_500
    send(backend, :release)

    expected? =
      match?(
        {:ok, %Message{type: :response, body: %{"value" => %{"op" => "held"}}}},
        next(socket)
      )

    assert expected?, "unexpected service reply"
    expected? = match?({:error, :closed}, next(socket))
    assert expected?, "unexpected service reply"
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 2_000
  end

  test "EOF ends every watch, ready or pending, and still answers the request in flight", c do
    binding = lobby_binding(c, [:session, :watch])
    {_service, path} = start_service(c, "w", admit: admitting(%{@lobby => binding}))
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(path, @lobby)

    # A watch that became ready.
    :ok = send_request(socket, @lobby, watch("ready"))
    assert_receive {:watching, "ready", from}, 2_000
    GenServer.reply(from, {:watch, 1, 1, "shell_snapshot", %{}})

    expected? =
      match?({:ok, %Message{type: :event, body: %{"op" => "watch_ready"}}}, next(socket))

    assert expected?, "unexpected service reply"

    # Two watches whose snapshots never come; the client unwatches the second.
    :ok = send_request(socket, @lobby, watch("pending"))
    assert_receive {:watching, "pending", {pending, _}}, 2_000
    :ok = send_request(socket, @lobby, watch("dropped"))
    assert_receive {:watching, "dropped", {dropped, _}}, 2_000

    expected? =
      match?({:ok, %Message{type: :response}}, request(socket, @lobby, unwatch("dropped")))

    assert expected?, "unexpected service reply"
    # The client's own unwatch reaches the backend once that watch's worker is
    # gone: nothing can register the watch after it.
    assert_receive {:unwatched, "dropped", false}, 2_000
    refute Process.alive?(dropped)
    monitor = Process.monitor(pending)

    # A request in flight.
    :ok = send_request(socket, @lobby, held_pending(10_000))
    assert_receive {:held, backend}, 2_000

    :ok = :gen_tcp.shutdown(socket, :write)

    assert_receive {:DOWN, ^monitor, :process, ^pending, _}, 2_000
    # Every watch the client still had is unwatched, and each only once its
    # worker is gone: nothing can register after these. The one it had already
    # dropped is not unwatched twice.
    assert_receive {:unwatched, "ready", false}, 2_000
    assert_receive {:unwatched, "pending", false}, 2_000
    refute_received {:unwatched, "dropped", _}

    send(backend, :release)

    expected? =
      match?(
        {:ok, %Message{type: :response, body: %{"value" => %{"op" => "held"}}}},
        next(socket)
      )

    assert expected?, "unexpected service reply"
    expected? = match?({:error, :closed}, next(socket))
    assert expected?, "unexpected service reply"
  end

  # GA2 (GA-21): a session-bound connection's watch, ready, delta, credit
  # and unwatch all reach the session backend, not the lobby the Service was
  # configured with.
  test "GA-21: watch, delta, credit and unwatch reach the session backend", c do
    binding = session_binding(c)
    {_service, path} = start_service(c, "sb", admit: admitting(%{@session => binding}))
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(path, @session)
    assert_receive {:admitted, @session, connection}, 2_000

    :ok = send_request(socket, @session, watch("ready"))
    assert_receive {:watching_from, "session", "ready"}, 2_000
    assert_receive {:watching, "ready", from}, 2_000
    GenServer.reply(from, {:watch, 1, 1, "shell_snapshot", %{}})

    expected? =
      match?({:ok, %Message{type: :event, body: %{"op" => "watch_ready"}}}, next(socket))

    assert expected?, "unexpected service reply"
    assert_receive {:ready_from, "session", "ready"}, 2_000

    send(connection, {:service_delta, c.session, "ready", %{"vitals" => nil}})

    event =
      case next(socket) do
        {:ok, %Message{type: :event, body: body}} -> body
        _ -> flunk("expected an event")
      end

    assert event["op"] == "delta"
    sequence = event["value"]["sequence"]
    assert is_integer(sequence) and sequence >= 1

    ack = %ServiceRequest{
      operation: :ack,
      params: %{"watch_ref" => "ready", "sequence" => sequence},
      timeout_ms: 1_000
    }

    expected? = match?({:ok, %Message{type: :response}}, request(socket, @session, ack))
    assert expected?, "unexpected service reply"
    assert_receive {:credit_from, "session", "ready", ^sequence}, 2_000

    # A pending watch and the client's unwatch of it.
    :ok = send_request(socket, @session, watch("pending"))
    assert_receive {:watching_from, "session", "pending"}, 2_000
    assert_receive {:watching, "pending", pending_from}, 2_000

    expected? =
      match?({:ok, %Message{type: :response}}, request(socket, @session, unwatch("pending")))

    assert expected?, "unexpected service reply"
    assert_receive {:unwatched, "pending", false}, 2_000
    assert_receive {:unwatched_from, "session", "pending"}, 2_000

    # Its snapshot arrives after the unwatch, when its worker is gone: the
    # connection, which has answered another request since, publishes nothing.
    GenServer.reply(pending_from, {:watch, 1, 1, "shell_snapshot", %{}})
    expected? = match?({:ok, %Message{type: :response}}, request(socket, @session, ack))
    assert expected?, "unexpected service reply"
    refute_received {:ready_from, _, "pending"}
    refute_received {:unwatched_from, "session", "pending"}
    refute_received {:watching_from, "lobby", _}
    refute_received {:unwatched_from, "lobby", _}
    refute_received {:ready_from, "lobby", _}

    :gen_tcp.close(socket)
  end

  # GA2 (GA-21): the EOF drain unwatches to the bound (session) backend.
  test "GA-21: EOF unwatches reach the session backend", c do
    binding = session_binding(c)
    {_service, path} = start_service(c, "se", admit: admitting(%{@session => binding}))
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(path, @session)
    assert_receive {:admitted, @session, connection}, 2_000
    # Monitor before the half-close: with nothing in flight the connection
    # stops at once on EOF, so a later monitor could see :noproc.
    monitor = Process.monitor(connection)

    :ok = send_request(socket, @session, watch("ready"))
    assert_receive {:watching_from, "session", "ready"}, 2_000
    assert_receive {:watching, "ready", from}, 2_000
    GenServer.reply(from, {:watch, 1, 1, "shell_snapshot", %{}})

    expected? =
      match?({:ok, %Message{type: :event, body: %{"op" => "watch_ready"}}}, next(socket))

    assert expected?, "unexpected service reply"

    :gen_tcp.shutdown(socket, :write)
    assert_receive {:unwatched_from, "session", "ready"}, 2_000
    assert_receive {:unwatched, "ready", false}, 2_000
    assert_receive {:DOWN, ^monitor, :process, ^connection, :normal}, 2_000
  end

  # GA2 (GA-21): an admit that names another nonce than the hello's closes
  # the connection (the `nonce: ^nonce` pin).
  test "GA-21: a binding with another nonce closes the hello", c do
    wrong =
      "Z" |> String.duplicate(43)

    binding = %{session_binding(c) | nonce: wrong}
    {_service, path} = start_service(c, "sx", admit: admitting(%{@session => binding}))
    {socket, hello} = connect(path, @session)
    closed? = match?({:error, :closed}, hello)
    assert closed?, "expected the hello to be refused"

    # The connection never became ready: the socket stays closed.
    reason =
      case next(socket) do
        {:error, reason} -> reason
        _ -> flunk("expected the connection to close")
      end

    assert reason in [:closed, :enotconn]
    :gen_tcp.close(socket)
  end

  # Phase gate A (G11): the drain is on every connection; after the close of
  # an ordinary connection (no `:admit`) only that close is logged, at info.
  test "a full close with a request in flight logs one reason; the drain is quiet", c do
    {service, path} = start_service(c, "o", [])
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(path, @lobby)
    [{_, connection, _, _}] = DynamicSupervisor.which_children(:sys.get_state(service).clients)
    monitor = Process.monitor(connection)

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        :ok = send_request(socket, @lobby, held_pending(300))
        assert_receive {:held, backend}, 2_000
        :ok = :gen_tcp.close(socket)
        # The drain waits for the request, which times out unread.
        assert_receive {:DOWN, ^monitor, :process, _, :normal}, 3_000
        send(backend, :drop)
      end)

    reasons =
      Regex.scan(~r/the client closed its connection|closed a client connection|timed out/, log)

    client_close? = length(reasons) == 1 and log =~ "the client closed its connection"
    assert client_close?, "expected exactly one client close diagnostic"
  end

  # Gate C (V1): the same full close, but the answer comes while the
  # connection drains and meets the closed socket: still the one close line
  # (`reply/5`'s draining clause), not a second "while a reply was written".
  test "a full close whose answer meets the closed socket during the drain logs one reason", c do
    {service, path} = start_service(c, "v", [])
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(path, @lobby)
    [{_, connection, _, _}] = DynamicSupervisor.which_children(:sys.get_state(service).clients)
    monitor = Process.monitor(connection)

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        :ok = send_request(socket, @lobby, held_pending(5_000))
        assert_receive {:held, backend}, 2_000
        :ok = :gen_tcp.close(socket)
        # The connection drains (it did not stop at the EOF) ...
        wait_until(fn -> draining?(connection) end)
        # ... and the answer is written into the closed socket.
        send(backend, :release)
        assert_receive {:DOWN, ^monitor, :process, _, :normal}, 3_000
      end)

    reasons =
      Regex.scan(~r/the client closed its connection|closed a client connection|timed out/, log)

    client_close? = length(reasons) == 1 and log =~ "the client closed its connection"
    assert client_close?, "expected exactly one client close diagnostic"
  end

  # Phase gate A (G8): the router's own call timing out is the request's
  # deadline; a backend that dies is still an exit (source_unavailable).
  test "the router's own timeout is :deadline; a backend's death is not", c do
    request = held_pending(50)

    assert {:indeterminate, :deadline} =
             RequestRouter.call(c.lobby, self(), Ecto.UUID.generate(), @global, request)

    assert_receive {:held, backend}, 2_000
    send(backend, :drop)

    dying = start_supervised!({Task, fn -> receive(do: (_ -> exit(:gone))) end}, id: :dying)

    assert {:gone, {GenServer, :call, _}} =
             catch_exit(
               RequestRouter.call(dying, self(), Ecto.UUID.generate(), @global, pending())
             )
  end

  # Phase gate A (G7): out of descriptors, the listener waits and accepts
  # again; the clients it has keep their connections. The seam is keyed by
  # this test's socket path, so other tests' Services accept for real.
  test "an accept that runs out of descriptors is tried again; admitted clients stay", c do
    path = Path.join(c.dir, "e")
    test = self()
    # Accept for real (the first client), then twice out of descriptors.
    script =
      start_supervised!(
        {Agent, fn -> [:accept, {:error, :emfile}, {:error, :emfile}] end},
        id: :accept_script
      )

    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :service_accept_seam) end)

    Application.put_env(:swarm_code_daemon, :service_accept_seam, fn
      ^path ->
        case Agent.get_and_update(script, fn
               [] -> {:accept, []}
               [next | rest] -> {next, rest}
             end) do
          {:error, reason} = injected ->
            send(test, {:accept_failed, reason})
            injected

          :accept ->
            :accept
        end

      _other ->
        :accept
    end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {service, ^path} = start_service(c, "e", [])
        monitor = Process.monitor(service)
        {first, {:ok, %Message{type: :hello_ok}}} = connect(path, @lobby)
        assert_receive {:accept_failed, :emfile}, 2_000
        assert_receive {:accept_failed, :emfile}, 2_000

        # The streak ends with a real accept: a second client comes in.
        {second, {:ok, %Message{type: :hello_ok}}} = connect(path, @lobby)
        refute_received {:DOWN, ^monitor, :process, _, _}

        for socket <- [first, second] do
          expected? =
            match?(
              {:ok, %Message{type: :response, body: %{"value" => %{"backend" => "lobby"}}}},
              request(socket, @lobby, pending())
            )

          assert expected?, "unexpected service reply"
        end
      end)

    assert length(Regex.scan(~r/a connection could not be accepted \(emfile\)/, log)) == 1
  end

  test "EOF with nothing in flight closes at once", c do
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @lobby)
    :ok = :gen_tcp.shutdown(socket, :write)
    expected? = match?({:error, :closed}, next(socket))
    assert expected?, "unexpected service reply"
  end

  test "max_connections bounds the clients", c do
    admit = admitting(%{@lobby => lobby_binding(c)})
    {_service, path} = start_service(c, "m", admit: admit, max_connections: 1)
    {first, {:ok, %Message{type: :hello_ok}}} = connect(path, @lobby)

    # The second is accepted by the kernel and closed by the Service before
    # its hello is read: no hello_ok, and a close rather than a wait.
    second = connect!(path)
    _ = :gen_tcp.send(second, Frame.encode!(hello(@lobby)))
    expected? = match?({:error, :closed}, next(second))
    assert expected?, "unexpected service reply"

    expected? =
      match?(
        {:ok, %Message{type: :response, body: %{"value" => %{"backend" => "lobby"}}}},
        request(first, @lobby, pending())
      )

    assert expected?, "unexpected service reply"
  end
end
