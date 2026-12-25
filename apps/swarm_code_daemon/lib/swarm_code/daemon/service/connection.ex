defmodule SwarmCode.Daemon.Service.Connection do
  @moduledoc false
  use GenServer, restart: :temporary
  require Logger

  alias SwarmCode.Daemon.Service.RequestRouter
  alias SwarmCode.Domain.Engine.CrashReport
  alias SwarmCode.Protocol.{Frame, FrameDecoder, Message, ServiceHandshake, ServiceRequest}

  # Requests in flight, not counting watches (bounded by @watches). pass73
  # T11: a pending watch used to take one of these, and the 33rd request of
  # any kind closed the connection; past the limit a request is now refused.
  @limit 32
  @watches 16
  # pass73 T11: request ids are refused when reused while recent. Every delta
  # the client consumes is acknowledged with a request of its own, so a fixed
  # budget of 4,096 ids per connection ran out in a busy session and closed it.
  @recent_ids 4_096
  # Write errors that mean the client has gone (its close, not ours).
  @peer_gone ~w(closed epipe enotconn econnreset)
  # A client that leaves a frame half written is given this long. Our client
  # writes each frame in one send, so only a broken peer trips it.
  @partial_ms 2_000
  @handshake_ms 2_000

  def start_link(config), do: GenServer.start_link(__MODULE__, config, hibernate_after: 15_000)

  @impl true
  def init(config) do
    {:ok, workers} = Task.Supervisor.start_link(max_children: @limit + @watches)
    token = make_ref()
    timer = Process.send_after(self(), {:handshake_timeout, token}, @handshake_ms)

    {:ok,
     %{
       config: config,
       socket: nil,
       phase: :hello,
       decoder: FrameDecoder.new(),
       workers: workers,
       requests: %{},
       used: recent(),
       used_watches: recent(),
       watches: %{},
       partial_timer: nil,
       timer: timer,
       token: token,
       handshake_deadline: now() + @handshake_ms,
       draining: false,
       backend_monitor: Process.monitor(config.backend)
     }}
  end

  @impl true
  def handle_info({:socket, socket}, %{socket: nil} = state) do
    # pass 89a: a peer that half-closes (a bridge whose input ended) still
    # reads the answers to what it asked; see the drain below.
    :ok = :inet.setopts(socket, active: :once, exit_on_close: false)
    {:noreply, %{state | socket: socket}}
  end

  def handle_info({:tcp, socket, bytes}, %{socket: socket} = state) do
    with {:decode, {:ok, messages, decoder}} <-
           {:decode, FrameDecoder.push(state.decoder, bytes)},
         {:ok, state} <- consume(messages, track_partial(%{state | decoder: decoder}, messages)),
         {:arm, :ok} <- {:arm, :inet.setopts(socket, active: :once)} do
      {:noreply, state}
    else
      {:decode, {:error, reason}} ->
        closing("a frame did not decode (#{describe_reason(reason)})")
        {:stop, :normal, state}

      {:close, why} ->
        closing(why)
        {:stop, :normal, state}

      {:gone, why} ->
        client_gone(why)
        {:stop, :normal, state}

      {:arm, reason} ->
        closing("the socket could not be re-armed (#{describe_reason(reason)})")
        {:stop, :normal, state}

      other ->
        closing("a frame could not be handled (#{describe_reason(other)})")
        {:stop, :normal, state}
    end
  end

  # pass73 T11: a write that failed (the client stopped reading past the send
  # timeout, or went away) ends the connection once, with its reason.
  # Phase gate A (G11): a draining connection has logged its close already.
  def handle_info({:write_failed, why}, state) do
    cond do
      state.draining -> drained("a write found the socket #{why}")
      why in @peer_gone -> client_gone("a write found the socket #{why}")
      true -> closing("a frame could not be written (#{why})")
    end

    {:stop, :normal, state}
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    settle_drain(
      case Map.pop(state.requests, ref) do
        {nil, _} ->
          {:noreply, state}

        {%{message: message, operation: operation, timer: timer, deadline: deadline}, requests} ->
          Process.demonitor(ref, [:flush])
          Process.cancel_timer(timer)
          state = %{state | requests: requests}

          case if(now() >= deadline, do: {:indeterminate, :deadline}, else: result) do
            {:watch, sequence, revision, kind, body} ->
              finish_watch(state, message, sequence, revision, kind, body)

            {:ok, body} when is_map(body) ->
              reply(state, message, operation, :response, body)

            {:error, %{"op" => "error"} = body} ->
              reply(state, message, operation, :error, body)

            {:indeterminate, reason} ->
              # pass70 C4: the backend call may have reached a mutation before
              # its caller failed. The request settles as unknown (a command) or
              # failed (a read); the connection and its watches stay.
              fail_request(state, message, operation, reason)

            _ ->
              # An untyped backend failure proves no particular mutation outcome.
              fail_request(state, message, operation, :untyped)
          end
      end
    )
  end

  def handle_info({:service_delta, backend, ref, delta}, %{config: %{backend: backend}} = state) do
    case state.watches[ref] do
      %{phase: :ready} = entry ->
        sequence = entry.sequence + 1

        message =
          event(entry.scope, state.config.nonce, sequence, %{
            "op" => "delta",
            "watch_ref" => ref,
            "value" => Map.put(delta, "sequence", sequence)
          })

        with {:ok, frame} <- Frame.encode(message),
             size = IO.iodata_length(frame),
             true <- length(entry.in_flight) < 16 and entry.bytes + size <= 524_288,
             :ok <- send_frame(state.socket, frame) do
          entry = %{
            entry
            | sequence: sequence,
              bytes: entry.bytes + size,
              in_flight: entry.in_flight ++ [{sequence, size}]
          }

          {:noreply, %{state | watches: Map.put(state.watches, ref, entry)}}
        else
          {:error, reason} ->
            closing("a delta could not be sent: #{inspect(reason, limit: 20)}")
            {:stop, :normal, state}

          false ->
            # pass70 C4: a slow consumer loses this watch's backlog, never the
            # connection: the client re-snapshots the watch.
            {:noreply, require_snapshot(state, ref, "overflow")}

          _ ->
            closing("a delta could not be sent")
            {:stop, :normal, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  # pass70 C4: the backend dropped a watch's queue (overflow) or its content
  # changed wholesale (another conversation opened); the client re-snapshots.
  def handle_info({:service_overflow, backend, ref}, %{config: %{backend: backend}} = state) do
    if Map.has_key?(state.watches, ref),
      do: {:noreply, require_snapshot(state, ref, "overflow", false)},
      else: {:noreply, state}
  end

  def handle_info({:service_resync, backend, ref}, %{config: %{backend: backend}} = state) do
    if Map.has_key?(state.watches, ref),
      do: {:noreply, require_snapshot(state, ref, "epoch_changed", false)},
      else: {:noreply, state}
  end

  def handle_info({:request_timeout, ref}, state) do
    settle_drain(
      case Map.pop(state.requests, ref) do
        {nil, _} ->
          {:noreply, state}

        {%{task: task, message: message, operation: operation}, requests} ->
          # pass70 C4 (rel F4): one slow request fails alone; the connection
          # and every other request and watch carry on.
          Task.Supervisor.terminate_child(state.workers, task.pid)
          Process.demonitor(ref, [:flush])

          # Phase gate A (G11): a request the closed peer can no longer read
          # times out quietly; the close was logged once already.
          if state.draining,
            do: drained("a request timed out (#{describe(message)})"),
            else: Logger.warning("SwarmCode daemon: a request timed out (#{describe(message)})")

          fail_request(%{state | requests: requests}, message, operation, :deadline)
      end
    )
  end

  def handle_info({:handshake_timeout, token}, %{phase: :hello, token: token} = state) do
    closing("the client did not complete the handshake in time")
    {:stop, :normal, state}
  end

  def handle_info({:partial_timeout, token}, %{partial_timer: {_, token}} = state) do
    closing("the client left a frame unfinished")
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{backend_monitor: ref} = state) do
    closing("the backend went away: #{CrashReport.format(:exit, reason)}")
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, state)
      when is_map_key(state.requests, ref) do
    {%{message: message, operation: operation, timer: timer}, requests} =
      Map.pop(state.requests, ref)

    Process.cancel_timer(timer)

    Logger.warning(
      "SwarmCode daemon: a request worker died (#{describe(message)}): " <>
        CrashReport.format(:exit, reason)
    )

    settle_drain(fail_request(%{state | requests: requests}, message, operation, :worker_down))
  end

  # pass73 T11: the client's own close is noted too (info: a quit does it), so
  # a log that ends a session always says which side closed. pass 89a: a
  # peer that only half-closed still gets the answers in flight; watches end.
  def handle_info({:tcp_closed, _socket}, state) do
    client_gone(
      "#{map_size(state.watches)} watches, #{map_size(state.requests)} requests in flight"
    )

    if state.phase == :ready and in_flight(state) > 0,
      do: {:noreply, start_drain(state)},
      else: {:stop, :normal, state}
  end

  def handle_info({:tcp_error, _socket, reason}, state) do
    closing("socket error #{describe_reason(reason)}")
    {:stop, :normal, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  # A connection that closes on its own says why, once, at warning level:
  # the client only sees a closed socket, and a silent close on the daemon
  # side cannot be reported by anyone. The words name a check or an
  # operation, never a payload, nonce or text.
  defp closing(words),
    do: Logger.warning("SwarmCode daemon closed a client connection: " <> words)

  # A write that finds the peer gone is the client's close (a quit closes the
  # socket while its last unwatch is answered), not the daemon's decision.
  defp client_gone(words),
    do: Logger.info("SwarmCode daemon: the client closed its connection (" <> words <> ")")

  # Phase gate A (G11): what follows the close of a draining connection (its
  # reason is logged once, at its EOF) goes at debug, so one close logs one
  # reason (pass73 T11).
  defp drained(words),
    do: Logger.debug("SwarmCode daemon: after the client's close, " <> words)

  defp describe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp describe_reason(%{__exception__: true} = error), do: inspect(error.__struct__)
  defp describe_reason(%{code: code}) when is_atom(code), do: Atom.to_string(code)
  defp describe_reason({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp describe_reason(_), do: "unknown"

  defp describe(%Message{body: body}) when is_map(body),
    do:
      "#{Map.get(body, "operation", "?")} #{inspect(Map.get(body, "params", %{}) |> Map.take(["slot", "kind"]))}"

  defp describe(_message), do: "?"

  @impl true
  def terminate(_, state) do
    if state.socket, do: :gen_tcp.close(state.socket)
    Process.cancel_timer(state.timer)
    if state.partial_timer, do: Process.cancel_timer(elem(state.partial_timer, 0))
    Enum.each(state.requests, fn {_, request} -> Process.cancel_timer(request.timer) end)

    Enum.each(state.watches, fn {ref, _} ->
      send(state.config.backend, {:service_unwatch, self(), ref})
    end)

    if Process.alive?(state.workers), do: Supervisor.stop(state.workers, :normal, 3_000)
  end

  @impl true
  def format_status(status) do
    status
    |> Map.put(:state, %{phase: status.state.phase})
    |> redact_status()
  end

  # pass74 S1-5 (M15): a crash report never holds the message in flight (a
  # settings command carries pasted secrets) or the process's log.
  defp redact_status(status) do
    Enum.reduce([:message, :log], status, fn key, acc ->
      if Map.has_key?(acc, key), do: Map.put(acc, key, :redacted), else: acc
    end)
  end

  defp consume([], state), do: {:ok, state}

  defp consume([message | rest], state),
    do: with({:ok, state} <- receive_message(message, state), do: consume(rest, state))

  defp receive_message(
         %Message{type: :hello, scope: nil, sequence: nil, occurred_at: nil} = message,
         %{phase: :hello} = state
       ) do
    with {:ok, :hello} <- ServiceHandshake.decode_hello(message.body),
         {:nonce, {:ok, state}} <- {:nonce, admit(message.nonce, state)},
         {:deadline, true} <- {:deadline, now() <= state.handshake_deadline},
         {:ok, body} <-
           ServiceHandshake.encode_hello_ok(%ServiceHandshake.HelloOk{
             source_epoch: state.config.source_epoch,
             connection_id: uuid(),
             capabilities: state.config.capabilities,
             max_frame_bytes: 1_048_576
           }),
         :ok <- write(state, %{message | type: :hello_ok, body: body}) do
      Process.cancel_timer(state.timer)
      {:ok, %{state | phase: :ready}}
    else
      {:nonce, :error} -> {:close, "the hello carried the wrong nonce"}
      {:deadline, false} -> {:close, "the client did not complete the handshake in time"}
      _ -> {:close, "the handshake failed"}
    end
  end

  defp receive_message(
         %Message{type: :request, sequence: nil, occurred_at: nil} = message,
         %{phase: :ready} = state
       ) do
    with {:nonce, true} <- {:nonce, secure_equal?(message.nonce, state.config.nonce)},
         {:reused, false} <- {:reused, recent?(state.used, message.request_id)},
         {:decode, {:ok, request}} <-
           {:decode, ServiceRequest.decode(message.body, message.scope)},
         {:capability, true} <- {:capability, capability?(request, state)},
         {:watch, :ok} <- {:watch, watch_capacity(request, state)} do
      state = %{state | used: remember(state.used, message.request_id)}

      case request.operation do
        :ack ->
          handle_ack(message, request, state)

        :unwatch ->
          handle_unwatch(message, request, state)

        :watch ->
          start_request(message, request, state)

        operation ->
          if in_flight(state) < @limit do
            start_request(message, request, state)
          else
            Logger.warning(
              "SwarmCode daemon refused a request: #{@limit} already in flight (#{operation})"
            )

            {:ok, error_reply(state, message, "capacity_exceeded")}
          end
      end
    else
      {:nonce, false} -> {:close, "a request carried the wrong nonce"}
      {:reused, true} -> {:close, "a request reused a recent id"}
      {:decode, _} -> {:close, "a request did not decode (#{op_name(message.body)})"}
      {:capability, false} -> {:close, "a request needs a capability this session lacks"}
      {:watch, why} -> {:close, why}
    end
  end

  defp receive_message(%Message{type: type}, %{phase: phase}),
    do: {:close, "an unexpected #{type} frame in phase #{phase}"}

  # pass 89a: `ncode serve` admits each hello through its sessions table
  # (`config.admit`, called here so that the table can monitor this
  # connection). The nonce names the lobby or one session, and the
  # connection binds to that backend, nonce, epoch and capabilities for its
  # whole life. Without `admit` the configured nonce is the only one.
  defp admit(nonce, %{config: %{admit: admit} = config} = state) when is_function(admit, 1) do
    case admit.(nonce) do
      {:ok, %{nonce: ^nonce, backend: backend, capabilities: capabilities, source_epoch: epoch}}
      when is_pid(backend) and is_list(capabilities) and is_binary(epoch) ->
        Process.demonitor(state.backend_monitor, [:flush])

        {:ok,
         %{
           state
           | config: %{
               config
               | backend: backend,
                 nonce: nonce,
                 capabilities: capabilities,
                 source_epoch: epoch
             },
             backend_monitor: Process.monitor(backend)
         }}

      _ ->
        :error
    end
  catch
    :exit, _ -> :error
  end

  defp admit(nonce, state),
    do: if(secure_equal?(nonce, state.config.nonce), do: {:ok, state}, else: :error)

  defp op_name(%{"op" => op}) when is_binary(op) and byte_size(op) <= 32,
    do: String.replace(op, ~r/[^a-z_.]/, "")

  defp op_name(_), do: "?"

  defp in_flight(state),
    do: Enum.count(state.requests, fn {_, %{operation: operation}} -> operation != :watch end)

  # pass 89a: the peer's EOF ends its watches (pending ones too) but not the
  # requests it is waiting for. A frame left unfinished can no longer be
  # completed, so its timer goes too: it would close the drain early, and its
  # bytes go with it (phase gate A, G9: nothing is read after the EOF, and a
  # drain may last a request's whole timeout).
  #
  # The pending watch workers are stopped before any unwatch is sent. A
  # worker's registration and this connection's unwatch reach the backend from
  # two processes; once the worker is gone, nothing can register after the
  # unwatch. The unwatches cover every watch still listed and every pending
  # watch request; one the client already unwatched is neither
  # (`cancel_pending_watch/2` stopped its worker the same way).
  defp start_drain(state) do
    if state.partial_timer, do: Process.cancel_timer(elem(state.partial_timer, 0))

    {watching, requests} =
      Enum.split_with(state.requests, fn {_ref, request} -> request.operation == :watch end)

    Enum.each(watching, fn {ref, request} ->
      Process.cancel_timer(request.timer)
      Process.demonitor(ref, [:flush])
      Task.Supervisor.terminate_child(state.workers, request.task.pid)
    end)

    pending = Enum.map(watching, fn {_ref, request} -> request.message.body["watch_ref"] end)

    (Map.keys(state.watches) ++ pending)
    |> Enum.uniq()
    |> Enum.each(&send(state.config.backend, {:service_unwatch, self(), &1}))

    %{
      state
      | watches: %{},
        requests: Map.new(requests),
        partial_timer: nil,
        decoder: FrameDecoder.new(),
        draining: true
    }
  end

  # pass 89a: once draining, the connection stops when nothing is in flight.
  defp settle_drain({:noreply, %{draining: true} = state}) do
    if in_flight(state) == 0, do: {:stop, :normal, state}, else: {:noreply, state}
  end

  defp settle_drain(result), do: result

  # A bounded window of recent ids (pass73 T11): membership refuses a replay
  # while the id is recent; the oldest id leaves as a new one comes in.
  defp recent, do: %{set: MapSet.new(), order: :queue.new()}
  defp recent?(%{set: set}, id), do: MapSet.member?(set, id)

  defp remember(%{set: set, order: order} = window, id) do
    window = %{window | set: MapSet.put(set, id), order: :queue.in(id, order)}

    if MapSet.size(window.set) > @recent_ids do
      {{:value, oldest}, order} = :queue.out(window.order)
      %{window | set: MapSet.delete(window.set, oldest), order: order}
    else
      window
    end
  end

  defp start_request(message, request, state) do
    connection = self()
    backend = state.config.backend

    task =
      Task.Supervisor.async_nolink(
        state.workers,
        fn ->
          try do
            RequestRouter.call(
              backend,
              connection,
              message.request_id,
              message.scope,
              request
            )
          catch
            _, reason -> {:indeterminate, reason}
          end
        end,
        shutdown: :brutal_kill
      )

    timer = Process.send_after(self(), {:request_timeout, task.ref}, request.timeout_ms)

    next = %{
      state
      | requests:
          Map.put(state.requests, task.ref, %{
            message: without_secrets(message),
            operation: request.operation,
            task: task,
            timer: timer,
            deadline: now() + request.timeout_ms
          })
    }

    case request.operation do
      :watch ->
        ref = request.params["watch_ref"]

        entry = %{
          scope: message.scope,
          phase: :pending,
          request_id: message.request_id,
          task_ref: task.ref
        }

        {:ok,
         %{
           next
           | watches: Map.put(next.watches, ref, entry),
             used_watches: remember(next.used_watches, ref)
         }}

      _ ->
        {:ok, next}
    end
  end

  # pass74 S1-5 (M15): a settings command's pasted secrets live only in its
  # request task; the connection keeps the message without them.
  defp without_secrets(%Message{body: body} = message) when is_map(body),
    do: %{message | body: Map.drop(body, ["secrets", "variables"])}

  defp without_secrets(message), do: message

  defp watch_capacity(%ServiceRequest{operation: :watch, params: params}, state) do
    watch_tasks =
      Enum.count(state.requests, fn {_, %{operation: operation}} -> operation == :watch end)

    cond do
      map_size(state.watches) >= @watches or watch_tasks >= @watches ->
        "a watch past the limit of #{@watches}"

      recent?(state.used_watches, params["watch_ref"]) ->
        "a watch reused its reference"

      true ->
        :ok
    end
  end

  defp watch_capacity(_, _), do: :ok

  # C-ARCH-9: the table is `ServiceRequest.capability/2`, the client's too.
  defp capability?(%ServiceRequest{operation: operation, params: params}, state) do
    ServiceRequest.capability(operation, params) in state.config.capabilities
  end

  # pass73 T11: the root cause of "the daemon connection closed". When a watch
  # overflows, the daemon drops it and writes `snapshot_required` behind the
  # deltas already on the wire. A client whose delivery queue is full (several
  # live runs, a busy terminal) consumes those deltas and acknowledges them
  # before it has read that frame, so its acks name a watch that is already
  # gone. They were a protocol violation and closed the connection without a
  # word. An ack for a watch that is gone, not ready yet, or already past that
  # sequence is acknowledged and changes nothing.
  defp handle_ack(message, request, state) do
    watch_ref = request.params["watch_ref"]
    sequence = request.params["sequence"]

    case state.watches[watch_ref] do
      %{scope: scope} when scope != message.scope ->
        {:close, "an ack named another scope's watch"}

      %{phase: :ready, sequence: latest} when sequence > latest ->
        {:close, "an ack past the last delta sent"}

      %{phase: :ready, acked: acked} = entry when sequence > acked ->
        remaining = Enum.filter(entry.in_flight, fn {number, _} -> number > sequence end)

        entry = %{
          entry
          | acked: sequence,
            in_flight: remaining,
            bytes: Enum.reduce(remaining, 0, fn {_, value}, acc -> acc + value end)
        }

        send(state.config.backend, {:service_credit, self(), watch_ref, sequence})
        acknowledge(%{state | watches: Map.put(state.watches, watch_ref, entry)}, message)

      _stale_or_gone ->
        acknowledge(state, message)
    end
  end

  defp handle_unwatch(message, request, state) do
    watch_ref = request.params["watch_ref"]

    case state.watches[watch_ref] do
      nil ->
        acknowledge(state, message)

      %{scope: scope} = entry when scope == message.scope ->
        state = cancel_pending_watch(state, entry)
        send(state.config.backend, {:service_unwatch, self(), watch_ref})
        acknowledge(%{state | watches: Map.delete(state.watches, watch_ref)}, message)

      _ ->
        {:close, "an unwatch named another scope's watch"}
    end
  end

  defp cancel_pending_watch(state, %{phase: :pending, task_ref: ref}) do
    case Map.pop(state.requests, ref) do
      {nil, _} ->
        state

      {pending, requests} ->
        Process.cancel_timer(pending.timer)
        Process.demonitor(ref, [:flush])
        Task.Supervisor.terminate_child(state.workers, pending.task.pid)
        %{state | requests: requests}
    end
  end

  defp cancel_pending_watch(state, _entry), do: state

  defp acknowledge(state, message) do
    case write(state, %{message | type: :response, body: acknowledged()}) do
      :ok -> {:ok, state}
      {:error, reason} when reason in @peer_gone -> {:gone, "while an ack was answered"}
      {:error, reason} -> {:close, "an acknowledgement could not be written (#{inspect(reason)})"}
    end
  end

  defp finish_watch(state, message, sequence, revision, kind, body) do
    ref = message.body["watch_ref"]

    if Map.has_key?(state.watches, ref) do
      publish_watch(state, message, ref, sequence, revision, kind, body)
    else
      # The watch was dropped while its snapshot was on the way (an overflow:
      # `require_snapshot/4`; the client's own unwatch stops the worker). Its
      # registration may have followed that first unwatch.
      send(state.config.backend, {:service_unwatch, self(), ref})
      {:noreply, state}
    end
  end

  defp publish_watch(state, message, ref, sequence, revision, kind, body) do
    message =
      event(message.scope, state.config.nonce, sequence, %{
        "op" => "watch_ready",
        "watch_ref" => ref,
        "revision" => revision,
        "body_kind" => kind,
        "value" => body
      })

    if map_size(state.watches) <= 16 and Map.get(state.watches, ref, %{})[:phase] == :pending and
         write(state, message) == :ok do
      entry = %{
        scope: message.scope,
        sequence: sequence,
        acked: sequence,
        in_flight: [],
        bytes: 0,
        phase: :ready
      }

      send(state.config.backend, {:service_ready, self(), ref})
      {:noreply, %{state | watches: Map.put(state.watches, ref, entry)}}
    else
      size =
        case Frame.encode(message) do
          {:ok, frame} -> "#{IO.iodata_length(frame)} bytes"
          {:error, reason} -> "encode failed: #{inspect(reason, limit: 20)}"
        end

      closing(
        "a watch snapshot could not be published (#{kind}, #{size}, " <>
          "#{map_size(state.watches)} watches, phase #{inspect(Map.get(state.watches, ref, %{})[:phase])})"
      )

      {:stop, :normal, state}
    end
  end

  @messages %{
    "capacity_exceeded" => "data source admission capacity exceeded",
    "deadline_expired" => "request deadline has expired",
    "source_unavailable" => "data source is unavailable"
  }

  # pass70 C4: settle one request without closing the connection. A command
  # may have reached its mutation, so it reads `outcome_unknown` (the client
  # refreshes); a read fails with a typed error. A watch that never became
  # ready is dropped and its client is told to re-snapshot.
  # pass74 S1-5: the operation is the one stored when the request started;
  # the stored body no longer holds a settings command's secrets, so it is
  # never decoded again here.
  defp fail_request(state, %Message{body: body} = message, operation, reason) do
    code = if reason == :deadline, do: "deadline_expired", else: "source_unavailable"

    cond do
      # A watch has no reply frame but its snapshot: the client re-watches.
      operation == :watch ->
        {:noreply, require_snapshot(state, body["watch_ref"], "overflow")}

      operation in [
        :query,
        :detail,
        :feature_query,
        :conversation_list,
        :agent_detail,
        :settings_query,
        :home_overview,
        :conversation_search,
        :conversations_page,
        :conversations_preview,
        :run_pending,
        nil
      ] ->
        {:noreply, error_reply(state, message, code)}

      true ->
        value = %{
          "status" => "outcome_unknown",
          "request_id" => message.request_id,
          "identifiers" => [],
          "interaction" => nil,
          "error" => %{
            "code" => "source_unavailable",
            "message" => @messages["source_unavailable"]
          },
          "corrective_action" => "refresh"
        }

        case write(state, %{
               message
               | type: :response,
                 body: %{"op" => "result", "response_kind" => "outcome", "value" => value}
             }) do
          :ok ->
            {:noreply, state}

          {:error, why} ->
            if state.draining,
              do:
                drained("an unknown outcome could not be written (#{describe(message)}: #{why})"),
              else:
                closing("an unknown outcome could not be written (#{describe(message)}: #{why})")

            {:stop, :normal, state}
        end
    end
  end

  # A failed write here posts `{:write_failed, why}` (see `send_frame/2`),
  # which closes the connection with its reason.
  defp error_reply(state, message, code) do
    body = %{"op" => "error", "code" => code, "message" => @messages[code]}
    _ = write(state, %{message | type: :error, body: body})
    state
  end

  # The client re-watches on `snapshot_required`; its backlog here is gone.
  defp require_snapshot(state, ref, reason, unwatch? \\ true) do
    case state.watches[ref] do
      %{scope: scope} = entry ->
        if unwatch?, do: send(state.config.backend, {:service_unwatch, self(), ref})

        message = %Message{
          version: 1,
          type: :snapshot_required,
          request_id: nil,
          nonce: state.config.nonce,
          scope: scope,
          sequence: Map.get(entry, :sequence, 0) + 1,
          occurred_at: DateTime.to_iso8601(DateTime.utc_now()),
          body: %{"op" => "snapshot_required", "watch_ref" => ref, "reason" => reason}
        }

        _ = write(state, message)
        %{state | watches: Map.delete(state.watches, ref)}

      _ ->
        state
    end
  end

  defp event(scope, nonce, sequence, body),
    do: %Message{
      version: 1,
      type: :event,
      request_id: nil,
      nonce: nonce,
      scope: scope,
      sequence: sequence,
      occurred_at: DateTime.to_iso8601(DateTime.utc_now()),
      body: body
    }

  # pass73 T11: a reply that cannot be encoded (a body past the frame limit)
  # fails its own request; only a socket that cannot be written ends the
  # connection, and it says so.
  defp reply(state, message, operation, type, body) do
    case write(state, %{message | type: type, body: body}) do
      :ok ->
        {:noreply, state}

      {:error, {:encode, why}} ->
        Logger.warning(
          "SwarmCode daemon: a reply could not be encoded (#{describe(message)}: #{why}); " <>
            "the request fails alone"
        )

        fail_request(state, message, operation, :untyped)

      {:error, why} when state.draining ->
        drained("a reply could not be written (#{describe(message)}: #{why})")
        {:stop, :normal, state}

      {:error, why} when why in @peer_gone ->
        client_gone("while a reply was written")
        {:stop, :normal, state}

      {:error, why} ->
        closing("a reply could not be written (#{describe(message)}: #{why})")
        {:stop, :normal, state}
    end
  end

  defp acknowledged, do: %{"op" => "result", "response_kind" => "acknowledged", "value" => %{}}

  defp track_partial(state, messages) do
    complete = state.decoder.phase == :header and state.decoder.buffered_bytes == 0

    if complete or messages != [] do
      if state.partial_timer, do: Process.cancel_timer(elem(state.partial_timer, 0))
      arm_partial(%{state | partial_timer: nil}, complete)
    else
      arm_partial(state, false)
    end
  end

  defp arm_partial(%{partial_timer: nil} = state, false) do
    token = make_ref()
    timer = Process.send_after(self(), {:partial_timeout, token}, @partial_ms)
    %{state | partial_timer: {timer, token}}
  end

  defp arm_partial(state, _), do: state
  defp now, do: System.monotonic_time(:millisecond)

  defp write(state, message) do
    case Frame.encode(message) do
      {:ok, frame} -> send_frame(state.socket, frame)
      {:error, reason} -> {:error, {:encode, describe_reason(reason)}}
    end
  end

  # Every socket write goes through here. A failure is returned to the caller
  # and also posted to this process, so a caller that cannot stop on its own
  # (a snapshot request, an error reply) still ends the connection with its
  # reason rather than leaving a dead socket to be found later.
  defp send_frame(socket, frame) do
    case :gen_tcp.send(socket, frame) do
      :ok ->
        :ok

      {:error, reason} ->
        why = describe_reason(reason)
        send(self(), {:write_failed, why})
        {:error, why}
    end
  end

  defp secure_equal?(a, b) when is_binary(a) and is_binary(b) and byte_size(a) == byte_size(b) do
    :crypto.hash_equals(a, b)
  end

  defp secure_equal?(_, _), do: false

  defp uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)
    [hex(a, 8), hex(b, 4), hex(c, 4), hex(d, 4), hex(e, 12)] |> Enum.join("-")
  end

  defp hex(number, size),
    do: number |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(size, "0")
end
