defmodule SwarmCodeCLI.Test.FakeServe do
  @moduledoc """
  pass 89a: a stand-in for `ncode serve`'s lobby on a Unix socket, built on the
  core protocol only (so a test using it does not cross into the daemon).
  One client at a time. `answer` maps each decoded request to a reply spec:

  - `{:ok, body}` or `{:ok, body, overrides}`: sent as a `response`;
  - `{:error, body}` or `{:error, body, overrides}`: sent as an `error` frame;
  - `:silent` (never answered), `:close`;
  - `{:batch, [spec]}`: the `{:ok, …}`/`{:error, …}` specs sent in one TCP write;
  - `{:wait_for, pid, spec}`: notify `pid` with `{:fake_serve_waiting, self(), ref}`,
    then send `spec` after `{:fake_serve_release, ref}` or 10 seconds.

  `overrides` is a map over `:scope`, `:sequence`, `:occurred_at`, `:nonce`,
  `:type` and `:request_id`, applied to the reply envelope.

  Options:
  - `epoch:` the lobby's source epoch;
  - `capabilities:` what `hello_ok` grants (default `[:session]`);
  - `max_frame_bytes:` what `hello_ok` advertises (default 1 MiB);
  - `hello_nonce:` the nonce put on `hello_ok`, `reply_nonce:` the one put on
    responses by plain specs (default the client's own, for each);
  - `hello_request_id:`, `hello_scope:`, `hello_sequence:`, `hello_occurred_at:`:
    envelope overrides on `hello_ok` (default the hello's own / nil);
  - `hello:` `:ok` (default), `:close` (close at the hello), `:stall` (never
    answer it), `:stall_partial` (send 3 bytes of `hello_ok`, then nothing) or
    `:stall_partial_body` (send all but the last 5 bytes, then nothing), or
    `{:delay, ms}` to model a fresh bridge starting before the first reply.

  - `events:` a pid (default nil) that receives, from the one acceptor process
    and so in order: `{:fake_serve, :accepted}` after each accept,
    `{:fake_serve, :hello}` for each decoded hello whatever its nonce (before
    it is answered or closed), `{:fake_serve, {:request, operation}}` for each
    decoded request (`ServiceRequest`'s operation atom, before `answer` is
    called) and `{:fake_serve, :closed}` once when a connection ends, whoever
    closed it. Events carry no frame contents.

  A hello whose `body_version` is not 1 is closed (`decode_hello/1`).
  """
  import ExUnit.Callbacks, only: [start_supervised!: 1, on_exit: 1]
  alias SwarmCode.Protocol.{Frame, FrameDecoder, Message, ServiceHandshake, ServiceRequest}

  def start(answer, opts \\ []) do
    # Random, not VM-local (task 1's ruling): `System.unique_integer/1` restarts
    # small in every VM, so a folder a killed run left behind collides on the
    # next run and `mkdir!` raises :eexist.
    {:ok, _} = Application.ensure_all_started(:crypto)
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    dir = Path.join("/tmp", "scl-fake-#{:os.getpid()}-#{suffix}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    socket = Path.join(dir, "daemon.sock")
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    epoch = Keyword.get(opts, :epoch, "7d01acff-5555-4555-8555-555555555555")

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, socket}}, active: false, packet: :raw])

    on_exit(fn -> :gen_tcp.close(listener) end)

    config = %{
      nonce: nonce,
      epoch: epoch,
      answer: answer,
      events: Keyword.get(opts, :events),
      capabilities: Keyword.get(opts, :capabilities, [:session]),
      max_frame_bytes: Keyword.get(opts, :max_frame_bytes, 1_048_576),
      hello_nonce: Keyword.get(opts, :hello_nonce),
      reply_nonce: Keyword.get(opts, :reply_nonce),
      hello_request_id: Keyword.get(opts, :hello_request_id),
      hello_scope: Keyword.get(opts, :hello_scope),
      hello_sequence: Keyword.get(opts, :hello_sequence),
      hello_occurred_at: Keyword.get(opts, :hello_occurred_at),
      hello: Keyword.get(opts, :hello, :ok)
    }

    start_supervised!(
      Supervisor.child_spec({Task, fn -> accept(listener, config) end}, id: {:fake_serve, socket})
    )

    %{socket: socket, nonce: nonce, source_epoch: epoch, dir: dir}
  end

  defp accept(listener, config) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        notify(config, :accepted)
        serve(socket, FrameDecoder.new(), config)
        notify(config, :closed)
        accept(listener, config)

      _closed ->
        :ok
    end
  end

  defp notify_hellos(messages, config) do
    Enum.each(messages, fn
      %Message{type: :hello} -> notify(config, :hello)
      _other -> :ok
    end)
  end

  defp notify(%{events: nil}, _event), do: :ok
  defp notify(%{events: pid}, event), do: send(pid, {:fake_serve, event})

  defp serve(socket, decoder, config) do
    with {:ok, bytes} <- :gen_tcp.recv(socket, 0),
         {:ok, messages, decoder} <- FrameDecoder.push(decoder, bytes),
         :ok <- notify_hellos(messages, config),
         :ok <- handle(messages, socket, config) do
      serve(socket, decoder, config)
    else
      :stall -> stall(socket)
      _ -> :gen_tcp.close(socket)
    end
  end

  # Holds the connection without answering until the client closes it.
  defp stall(socket) do
    _ = :gen_tcp.recv(socket, 0)
    :gen_tcp.close(socket)
  end

  defp handle([], _socket, _config), do: :ok

  defp handle(
         [%Message{type: :hello, nonce: nonce, body: body} = message | rest],
         socket,
         %{nonce: nonce} = config
       ) do
    cond do
      ServiceHandshake.decode_hello(body) != {:ok, :hello} ->
        :close

      config.hello == :close ->
        :close

      config.hello == :stall ->
        :stall

      true ->
        {:ok, ok} =
          ServiceHandshake.encode_hello_ok(%ServiceHandshake.HelloOk{
            source_epoch: config.epoch,
            connection_id: "7d01acff-6666-4666-8666-666666666666",
            capabilities: config.capabilities,
            max_frame_bytes: config.max_frame_bytes
          })

        frame =
          Frame.encode!(%{
            message
            | type: :hello_ok,
              body: ok,
              nonce: config.hello_nonce || nonce,
              request_id: config.hello_request_id || message.request_id,
              scope: config.hello_scope,
              sequence: config.hello_sequence,
              occurred_at: config.hello_occurred_at
          })

        case config.hello do
          {:delay, ms} ->
            # The client must wait for hello_ok before sending a request. Notice a close
            # during startup so a timed-out attempt doesn't hold up the next connection.
            if :gen_tcp.recv(socket, 0, ms) == {:error, :timeout} and
                 :gen_tcp.send(socket, frame) == :ok,
               do: handle(rest, socket, config),
               else: :close

          :stall_partial ->
            :ok = :gen_tcp.send(socket, binary_part(IO.iodata_to_binary(frame), 0, 3))
            :stall

          :stall_partial_body ->
            binary = IO.iodata_to_binary(frame)
            :ok = :gen_tcp.send(socket, binary_part(binary, 0, byte_size(binary) - 5))
            :stall

          _ ->
            :ok = :gen_tcp.send(socket, frame)
            handle(rest, socket, config)
        end
    end
  end

  defp handle(
         [%Message{type: :request, nonce: nonce} = message | rest],
         socket,
         %{nonce: nonce} = config
       ) do
    case ServiceRequest.decode(message.body, message.scope) do
      {:ok, request} ->
        notify(config, {:request, request.operation})

        case send_spec(socket, message, config.answer.(request), config) do
          :ok -> handle(rest, socket, config)
          :close -> :close
        end

      _ ->
        :close
    end
  end

  defp handle(_messages, _socket, _config), do: :close

  # A batch frame the caller builds raw (an envelope `reply_message/3` cannot
  # shape, e.g. a type the envelope itself rejects).
  defp batch_frame(_message, {:raw, reply}, _config), do: reply
  defp batch_frame(message, spec, config), do: reply_message(message, spec, config)

  # One reply spec. `:ok` keeps serving this connection, `:close` ends it.
  defp send_spec(_socket, _message, :silent, _config), do: :ok
  defp send_spec(_socket, _message, :close, _config), do: :close

  defp send_spec(socket, message, {:wait_for, pid, spec}, config) do
    ref = make_ref()
    send(pid, {:fake_serve_waiting, self(), ref})

    receive do
      {:fake_serve_release, ^ref} -> :ok
    after
      10_000 -> :ok
    end

    send_spec(socket, message, spec, config)
  end

  defp send_spec(socket, message, {:batch, specs}, config) do
    frames =
      Enum.map(specs, fn spec -> Frame.encode!(batch_frame(message, spec, config)) end)

    case :gen_tcp.send(socket, frames) do
      :ok -> :ok
      _ -> :close
    end
  end

  defp send_spec(socket, message, spec, config) do
    case :gen_tcp.send(socket, Frame.encode!(reply_message(message, spec, config))) do
      :ok -> :ok
      _ -> :close
    end
  end

  defp reply_message(message, {:ok, body}, config),
    do: %{message | type: :response, body: body, nonce: config.reply_nonce || message.nonce}

  defp reply_message(message, {:ok, body, overrides}, config),
    do: apply_to(overrides, reply_message(message, {:ok, body}, config))

  defp reply_message(message, {:error, body}, config),
    do: %{message | type: :error, body: body, nonce: config.reply_nonce || message.nonce}

  defp reply_message(message, {:error, body, overrides}, config),
    do: apply_to(overrides, reply_message(message, {:error, body}, config))

  defp reply_message(_message, spec, _config),
    do: raise(ArgumentError, "FakeServe reply spec: #{inspect(spec)}")

  defp apply_to(overrides, message) do
    Enum.reduce(overrides, message, fn
      {:scope, value}, acc -> %{acc | scope: value}
      {:sequence, value}, acc -> %{acc | sequence: value}
      {:occurred_at, value}, acc -> %{acc | occurred_at: value}
      {:nonce, value}, acc -> %{acc | nonce: value}
      {:type, value}, acc -> %{acc | type: value}
      {:request_id, value}, acc -> %{acc | request_id: value}
      {key, _value}, _acc -> raise ArgumentError, "FakeServe reply override: #{inspect(key)}"
    end)
  end
end
