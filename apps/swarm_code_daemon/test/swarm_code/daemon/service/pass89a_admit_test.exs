defmodule SwarmCode.Daemon.Service.Pass89aAdmitTest do
  @moduledoc """
  pass 89a: a Service with `:admit` binds each connection to the backend its
  hello's nonce names (`ncode serve`'s lobby or one session), with that
  binding's epoch and capabilities, and refuses any other nonce.
  """
  use ExUnit.Case, async: true
  @moduletag :capture_log
  alias SwarmCode.Daemon.Service
  alias SwarmCode.Protocol.{Envelope, Frame, Message, Scope, ServiceHandshake, ServiceRequest}

  @lobby String.duplicate("L", 43)
  @session String.duplicate("S", 43)
  @stranger String.duplicate("X", 43)
  @global %Scope{kind: :global, id: nil, generation: 0}

  @held "7d01acff-9999-4999-8999-999999999999"

  # A backend that answers every request with its own name. A `run.pending`
  # for `@held` is answered only after the test sends `:release`.
  defp backend(name) do
    test = self()

    start_supervised!(
      Supervisor.child_spec({Task, fn -> answer(name, test) end}, id: {:backend, name})
    )
  end

  defp answer(name, test) do
    receive do
      {:"$gen_call", from, {:service_request, _id, _scope, %{params: %{"run_id" => @held}}}} ->
        send(test, {:held, self()})

        receive do
          :release ->
            GenServer.reply(
              from,
              {:ok,
               %{
                 "op" => "result",
                 "response_kind" => "echo",
                 "value" => %{"backend" => name, "op" => "held"}
               }}
            )

          :drop ->
            :ok
        end

        answer(name, test)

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

        answer(name, test)

      :stop ->
        :ok

      _other ->
        answer(name, test)
    end
  end

  setup do
    dir = Path.join("/tmp", "p89a-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    lobby = backend("lobby")
    session = backend("session")
    lobby_epoch = Ecto.UUID.generate()
    session_epoch = Ecto.UUID.generate()

    admit = fn
      @lobby ->
        {:ok,
         %{nonce: @lobby, backend: lobby, capabilities: [:session], source_epoch: lobby_epoch}}

      @session ->
        {:ok,
         %{
           nonce: @session,
           backend: session,
           capabilities: Service.default_capabilities(),
           source_epoch: session_epoch
         }}

      _other ->
        :error
    end

    path = Path.join(dir, "s")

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
      path: path,
      dir: dir,
      lobby: lobby,
      session: session,
      lobby_epoch: lobby_epoch,
      session_epoch: session_epoch
    }
  end

  defp connect(path, nonce) do
    {:ok, socket} =
      :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :raw], 1000)

    hello = %Message{
      version: 1,
      type: :hello,
      request_id: Ecto.UUID.generate(),
      nonce: nonce,
      scope: nil,
      sequence: nil,
      occurred_at: nil,
      body: ServiceHandshake.hello()
    }

    :ok = :gen_tcp.send(socket, Frame.encode!(hello))
    {socket, next(socket)}
  end

  defp next(socket) do
    with {:ok, <<length::32>>} <- :gen_tcp.recv(socket, 4, 5000),
         {:ok, bytes} <- :gen_tcp.recv(socket, length, 5000) do
      Envelope.decode(bytes)
    end
  end

  defp request(socket, nonce, %ServiceRequest{} = request) do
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

    :ok = :gen_tcp.send(socket, Frame.encode!(message))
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

    assert {:ok, %Message{type: :response, body: %{"value" => %{"backend" => "lobby"}}}} =
             request(socket, @lobby, pending())
  end

  test "a session nonce binds that session's backend, epoch and capabilities", c do
    {socket, {:ok, %Message{type: :hello_ok, body: body}}} = connect(c.path, @session)
    assert {:ok, hello} = ServiceHandshake.decode_hello_ok(body)
    assert hello.source_epoch == c.session_epoch
    assert length(hello.capabilities) == length(Service.default_capabilities())

    assert {:ok, %Message{type: :response, body: %{"value" => %{"backend" => "session"}}}} =
             request(socket, @session, list())
  end

  test "an unknown nonce is closed at the hello", c do
    {_socket, reply} = connect(c.path, @stranger)
    assert {:error, :closed} = reply
  end

  test "a request must carry the nonce its connection was admitted with", c do
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @session)
    assert {:error, :closed} = request(socket, @lobby, list())
  end

  test "the lobby has only its own capability", c do
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @lobby)
    assert {:error, :closed} = request(socket, @lobby, list())
  end

  test "a session's backend ending closes its connections, not the lobby's", c do
    {lobby, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @lobby)
    {session, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @session)
    send(c.session, :stop)
    assert {:error, :closed} = next(session)
    assert {:ok, %Message{type: :response}} = request(lobby, @lobby, pending())
  end

  test "admit must be a function of one argument", c do
    assert {:error, :service_unavailable} =
             Service.start_link(
               socket_path: Path.join(c.dir, "t"),
               nonce: @lobby,
               source_epoch: c.lobby_epoch,
               backend: c.lobby,
               capabilities: [:session],
               admit: :nope
             )
  end

  defp held_pending(timeout_ms),
    do: %ServiceRequest{
      operation: :run_pending,
      params: %{"run_id" => @held},
      timeout_ms: timeout_ms
    }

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

    :ok = :gen_tcp.send(socket, Frame.encode!(message))
  end

  test "a run.pending past its deadline is an error frame; the connection stays", c do
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @lobby)

    assert {:ok, %Message{type: :error, body: %{"code" => "deadline_expired"}}} =
             request(socket, @lobby, held_pending(200))

    assert_receive {:held, backend}
    send(backend, :drop)

    assert {:ok, %Message{type: :response, body: %{"value" => %{"backend" => "lobby"}}}} =
             request(socket, @lobby, pending())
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

    path = Path.join(c.dir, "d")

    start_supervised!(
      Supervisor.child_spec(
        {Service,
         socket_path: path,
         nonce: @lobby,
         source_epoch: c.lobby_epoch,
         backend: c.lobby,
         capabilities: [:session],
         admit: admit},
        id: :delayed
      )
    )

    {:ok, socket} =
      :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :raw], 1000)

    hello = %Message{
      version: 1,
      type: :hello,
      request_id: Ecto.UUID.generate(),
      nonce: slow,
      scope: nil,
      sequence: nil,
      occurred_at: nil,
      body: ServiceHandshake.hello()
    }

    :ok = :gen_tcp.send(socket, Frame.encode!(hello))
    assert_receive {:admitting, connection}, 2_000
    # The handshake timer has fired while the admit was held.
    wait_for_message(connection, &match?({:handshake_timeout, _}, &1), 50)
    send(connection, :go)
    assert {:error, :closed} = next(socket)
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
    :ok = send_request(socket, @lobby, held_pending(5_000))
    assert_receive {:held, backend}
    :ok = :gen_tcp.shutdown(socket, :write)
    send(backend, :release)

    assert {:ok, %Message{type: :response, body: %{"value" => %{"op" => "held"}}}} = next(socket)
    assert {:error, :closed} = next(socket)
  end

  test "EOF with nothing in flight closes at once", c do
    {socket, {:ok, %Message{type: :hello_ok}}} = connect(c.path, @lobby)
    :ok = :gen_tcp.shutdown(socket, :write)
    assert {:error, :closed} = next(socket)
  end

  test "max_connections bounds the clients", c do
    path = Path.join(c.dir, "m")

    start_supervised!(
      Supervisor.child_spec(
        {Service,
         socket_path: path,
         nonce: @lobby,
         source_epoch: c.lobby_epoch,
         backend: c.lobby,
         capabilities: [:session],
         admit: fn
           @lobby ->
             {:ok,
              %{
                nonce: @lobby,
                backend: c.lobby,
                capabilities: [:session],
                source_epoch: c.lobby_epoch
              }}

           _ ->
             :error
         end,
         max_connections: 1},
        id: :bounded
      )
    )

    {_first, {:ok, %Message{type: :hello_ok}}} = connect(path, @lobby)
    # The second is accepted by the kernel and closed at once by the Service.
    {:ok, second} =
      :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :raw], 1000)

    assert {:error, _closed} = :gen_tcp.recv(second, 0, 5_000)
  end
end
