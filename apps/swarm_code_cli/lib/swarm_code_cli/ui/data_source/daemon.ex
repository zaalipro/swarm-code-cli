defmodule SwarmCodeCLI.UI.DataSource.Daemon do
  @moduledoc """
  Client-owned, bounded Unix socket transport.

  Endpoint and nonce must come from an admitted launcher. This module does not
  authenticate peer credentials or launch a daemon. Watch credit is released only
  after the bound owner consumes its delivery receipt.

  Clocks (pass71 S1): a `Request.deadline` is the owner's wall-clock
  millisecond (`state.now + deadline_ms`, the clock every producer uses). The
  source converts it once, at admission, into a remaining budget and a
  monotonic deadline; every later comparison (requests, controls, receipts,
  partial frames) is monotonic, so a wall-clock step cannot stretch or cut a
  deadline. The optional `:clock` is a one-argument function of
  `:system | :monotonic` returning milliseconds (tests inject one).
  """
  use GenServer
  require Logger
  @behaviour SwarmCodeCLI.UI.DataSource

  alias SwarmCode.Protocol.{Frame, FrameDecoder, Message, ServiceHandshake, ServiceRequest}
  alias SwarmCodeCLI.UI.Intent
  alias SwarmCodeCLI.UI.DataSource
  alias SwarmCodeCLI.UI.DataSource.{AdmissionError, Delivery, DTO, Request, Watch}
  alias SwarmCodeCLI.UI.DataSource.Daemon.Codec

  @max_watches 16
  @max_controls 256
  # pass73 T3/T8: requests in flight, counted apart from the delivery queue.
  # A full queue (a busy swarm streaming) used to refuse every new request.
  @max_requests 32
  # The delivery queue's budget. It gates reading (pass73 T11): frames already
  # read past it wait, decoded but not admitted, instead of closing the session.
  @max_deliveries 32
  @max_wire_bytes 1_048_576
  @max_decoded_bytes 2_097_152
  # pass73 T3/T8: identities are refused when reused while recent. A lifetime
  # budget of 256 refused every request after the 256th of a session.
  @recent_requests 256
  @recent_watches 256
  # pass70 C4 (rel F4): watch, control and consume deadlines. One second
  # closed the session on any stall of the daemon (a busy SQLite writer, a GC,
  # a big snapshot); thirty is the command deadline the UI already uses.
  @default_timeout 30_000

  @impl true
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  @impl true
  defdelegate bind_owner(server, owner, ref), to: DataSource
  @impl true
  defdelegate watch(server, watch), to: DataSource
  @impl true
  defdelegate unwatch(server, ref), to: DataSource
  @impl true
  defdelegate query(server, request), to: DataSource
  @impl true
  defdelegate command(server, request), to: DataSource
  @impl true
  defdelegate cancel(server, id), to: DataSource
  @impl true
  defdelegate consume(server, receipt, disposition), to: DataSource
  @impl true
  defdelegate close(server), to: DataSource

  @impl true
  def init(opts) do
    with true <- valid_options?(opts),
         hello = envelope(:hello, uuid(), opts[:nonce], nil, ServiceHandshake.hello()),
         {:ok, hello_frame} <- Frame.encode(hello) do
      {:ok,
       %{
         phase: :unbound,
         path: opts[:socket_path],
         nonce: opts[:nonce],
         epoch: opts[:source_epoch],
         timeout: Keyword.get(opts, :timeout, @default_timeout),
         clock: Keyword.get(opts, :clock, &default_clock/1),
         # pass 89a (E33): false for `ncode -p`: its sends never wait on the
         # conversation's queue (`Codec.request/5`); true for every other client.
         dispatch_queue: Keyword.get(opts, :dispatch_queue, true),
         socket: nil,
         owner: nil,
         owner_monitor: nil,
         binding: nil,
         hello: hello,
         hello_frame: hello_frame,
         timer: nil,
         decoder: FrameDecoder.new(),
         partial_since: nil,
         # pass73 T11: when this source stopped reading for backpressure; a
         # half-read frame does not age while the pause is ours.
         paused_at: nil,
         capabilities: [],
         frame_limit: @max_wire_bytes,
         watches: %{},
         # pass70 C4: a watch the daemon asks to re-snapshot is re-opened on the
         # wire under a fresh reference; the UI keeps its own.
         wire_refs: %{},
         rewatches: 0,
         used_watches: recent(),
         retired_watches: recent(),
         controls: %{},
         requests: %{},
         used_requests: recent(),
         retired_requests: recent(),
         queue: :queue.new(),
         # pass73 T11: `{message, frame_bytes}` pairs read from the socket while
         # the delivery queue was at its budget, in order; admitted as the owner makes room.
         backlog: :queue.new(),
         receipt: nil,
         delivery_count: 0,
         wire_bytes: 0,
         decoded_bytes: 0,
         closed_notified: false
       }}
    else
      _ -> {:stop, AdmissionError.new(:invalid_request)}
    end
  end

  @impl true
  def handle_call(:close, _from, state), do: {:reply, :ok, shutdown(state)}

  def handle_call({:bind, _, _}, _from, %{phase: :closed} = state),
    do: {:reply, {:error, :closed}, state}

  def handle_call({:bind, _, _}, _from, %{phase: phase} = state) when phase != :unbound,
    do: {:reply, {:error, :already_bound}, state}

  def handle_call({:bind, owner, ref}, from, state) do
    if is_pid(owner) and node(owner) == node() and Process.alive?(owner) and Intent.valid_id?(ref) do
      monitor = Process.monitor(owner)
      state = %{state | owner: owner, owner_monitor: monitor, binding: {from, ref}}

      options = [
        :binary,
        active: false,
        packet: :raw,
        send_timeout: state.timeout,
        send_timeout_close: true,
        buffer: 65_536
      ]

      case :gen_tcp.connect({:local, state.path}, 0, options, state.timeout) do
        {:ok, socket} ->
          state = %{state | socket: socket, phase: :binding}

          case write_frame(state, state.hello_frame) do
            :ok ->
              :ok = :inet.setopts(socket, active: :once)
              token = make_ref()
              timer = Process.send_after(self(), {:deadline, token}, state.timeout)
              {:noreply, %{state | timer: {timer, token}}}

            _ ->
              {:noreply, shutdown(state)}
          end

        _ ->
          {:noreply, shutdown(state)}
      end
    else
      {:reply, {:error, :binding_failed}, state}
    end
  end

  def handle_call({:consume, token, disposition}, {caller, _}, state) do
    case state.receipt do
      %{token: ^token, item: item} when caller == state.owner and disposition == :applied ->
        state = release_receipt(state, item)

        case credit(state, item) do
          {:ok, next} ->
            {:reply, :ok, next |> admit_backlog() |> dispatch_next() |> arm()}

          :error ->
            {:reply, {:error, AdmissionError.new(:source_unavailable)},
             lost(state, "no credit for the next delivery")}
        end

      %{token: ^token} when caller == state.owner and disposition == :discarded ->
        {:reply, :ok, shutdown(%{state | receipt: nil})}

      _ ->
        {:reply, {:error, AdmissionError.new(:invalid_request)}, state}
    end
  end

  def handle_call(_request, _from, %{phase: phase} = state) when phase != :bound,
    do: failure(if(phase == :closed, do: :closed, else: :not_bound), state)

  def handle_call({:watch, value}, _from, state) do
    with {:ok, watch} <- Watch.validate(value),
         true <- :watch in state.capabilities,
         false <- recent?(state.used_watches, watch.watch_ref),
         true <- map_size(state.watches) < @max_watches,
         {:ok, message, frame} <-
           Codec.watch_request_frame(watch, uuid(), state.nonce, state.timeout),
         :ok <- write_frame(state, frame) do
      entry = %{
        watch: watch,
        sequence: nil,
        acked: nil,
        phase: :pending,
        wire_id: message.request_id,
        wire_ref: watch.watch_ref,
        offset: 0
      }

      {:reply, :ok,
       %{
         state
         | watches: Map.put(state.watches, watch.watch_ref, entry),
           wire_refs: Map.put(state.wire_refs, watch.watch_ref, watch.watch_ref),
           used_watches: remember(state.used_watches, watch.watch_ref, @recent_watches)
       }}
    else
      _ -> failure(:invalid_watch, state)
    end
  end

  def handle_call({:unwatch, ref}, _from, state) do
    case state.watches[ref] do
      nil ->
        {:reply, :ok, state}

      entry ->
        case control(state, entry.watch.scope, %{"op" => "unwatch", "watch_ref" => entry.wire_ref}) do
          {:ok, next} ->
            {:reply, :ok,
             %{
               retire_pending(next, entry)
               | watches: Map.delete(next.watches, ref),
                 wire_refs: Map.delete(next.wire_refs, entry.wire_ref),
                 retired_watches: remember(next.retired_watches, entry.wire_ref, @recent_watches)
             }}

          :error ->
            {:reply, :ok, shutdown(state)}
        end
    end
  end

  # pass70 C4: a resync is a fresh snapshot on a fresh wire reference; its
  # answer is the watch's next `watch_ready`, like the fake source's.
  def handle_call({:request, :query, %Request{kind: {:resync_watch, ref}} = value}, _from, state) do
    with {:ok, request} <- Request.validate(value),
         %{watch: watch} <- state.watches[ref],
         true <- watch.scope == request.scope and watch.generation == request.generation,
         {:ok, next} <- rewatch(state, ref) do
      {:reply, :ok, next}
    else
      :error -> {:reply, {:error, AdmissionError.new(:source_unavailable)}, shutdown(state)}
      _ -> failure(:invalid_request, state)
    end
  end

  def handle_call({:request, kind, value}, _from, state) when kind in [:query, :command] do
    with {:ok, request} <- Request.validate(value),
         true <- kind == :command == command_response?(request.expected_response),
         :ok <-
           admit_check(
             not recent?(state.used_requests, request.request_id) and
               not in_flight?(state, request.request_id),
             :request_conflict
           ),
         :ok <- admit_check(map_size(state.requests) < @max_requests, :capacity_exceeded),
         wall = state.clock.(:system),
         {:ok, message, frame} <-
           Codec.request_frame(
             request,
             wire_id(state.epoch, request.request_id),
             state.nonce,
             wall,
             dispatch_queue: state.dispatch_queue
           ),
         :ok <- capability_check(request_capability(message.body), state.capabilities) do
      # pass71 S1: the wall-clock deadline becomes a monotonic one here, with
      # the same budget the wire request carries (`timeout_ms`).
      entry = %{
        request: request,
        kind: kind,
        deadline: now(state) + message.body["timeout_ms"]
      }

      next = %{
        state
        | requests: Map.put(state.requests, message.request_id, entry),
          used_requests: remember(state.used_requests, request.request_id, @recent_requests)
      }

      # Once a socket write is attempted a mutation may have reached the daemon.
      # Reserve its correlation first and settle uncertain delivery on write error.
      case write_frame(next, frame) do
        :ok -> {:reply, :ok, next}
        _ -> {:reply, :ok, shutdown(next)}
      end
    else
      {:error, %AdmissionError{} = error} -> {:reply, {:error, error}, state}
      false -> failure(:invalid_request, state)
      true -> failure(:request_conflict, state)
      _ -> failure(:invalid_request, state)
    end
  end

  def handle_call({:cancel, _}, _from, state), do: failure(:not_allowed, state)
  def handle_call(_, _from, state), do: failure(:invalid_request, state)

  @impl true
  def handle_info({:tcp, socket, bytes}, %{socket: socket} = state) do
    case FrameDecoder.push_with_bytes(state.decoder, bytes) do
      {:ok, frames, decoder} ->
        partial =
          if decoder.phase == :header and decoder.buffered_bytes == 0,
            do: nil,
            else: state.partial_since || now(state)

        backlog = Enum.reduce(frames, state.backlog, &:queue.in/2)

        next =
          admit_backlog(%{
            state
            | decoder: decoder,
              partial_since: partial,
              backlog: backlog
          })

        {:noreply, next |> dispatch_next() |> arm()}

      other ->
        Logger.warning(
          "SwarmCode: a daemon frame could not be decoded: #{inspect(other, limit: 20)}"
        )

        {:noreply, shutdown(state)}
    end
  end

  # pass73 T11: the daemon logs its own reason beside this line (same
  # cli.log); the client's side of the moment is its queue and requests.
  def handle_info({:tcp_closed, socket}, %{socket: socket} = state) do
    Logger.warning(
      "SwarmCode: the daemon closed the connection (#{state.delivery_count} deliveries queued, " <>
        "#{:queue.len(state.backlog)} read and waiting, #{map_size(state.requests)} requests and " <>
        "#{map_size(state.watches)} watches open)."
    )

    {:noreply, shutdown(state)}
  end

  def handle_info({:tcp_error, socket, reason}, %{socket: socket} = state),
    do: {:noreply, lost(state, "socket error #{inspect(reason, limit: 4)}")}

  def handle_info({:DOWN, monitor, :process, _, _}, %{owner_monitor: monitor} = state),
    do: {:noreply, shutdown(state)}

  def handle_info({:deadline, token}, %{timer: {_, token}, phase: :binding} = state),
    do: {:noreply, shutdown(state)}

  def handle_info({:deadline, token}, %{timer: {_, token}, phase: :bound} = state) do
    expired =
      partial_expired?(state, now(state)) or
        Enum.any?(state.controls, fn {_, control} -> control.deadline <= now(state) end) or
        (state.receipt != nil and state.receipt.deadline <= now(state))

    if expired do
      {:noreply, lost(state, "deadline: " <> expired_words(state))}
    else
      next = expire_requests(state)
      {:noreply, next |> dispatch_next() |> schedule_tick()}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    if state.socket, do: :gen_tcp.close(state.socket)
    :ok
  end

  @impl true
  def format_status(status),
    do:
      status
      |> Map.put(:state, %{phase: status.state.phase})
      |> redact_message()

  # pass74 §3.3.10: the last message may be a settings command with its secrets.
  defp redact_message(status),
    do: status |> Map.replace(:message, :redacted) |> Map.replace(:log, :redacted)

  defp receive_message(message, frame_bytes, %{phase: :binding} = state) do
    _ = frame_bytes

    with %Message{type: :hello_ok, sequence: nil, occurred_at: nil, scope: nil} <- message,
         true <- message.request_id == state.hello.request_id and message.nonce == state.nonce,
         {:ok, hello} <- ServiceHandshake.decode_hello_ok(message.body),
         true <- state.epoch == nil or state.epoch == hello.source_epoch do
      {from, ref} = state.binding
      GenServer.reply(from, {:ok, ref})
      cancel_timer(state.timer)

      {:ok,
       schedule_tick(%{
         state
         | phase: :bound,
           binding: nil,
           epoch: hello.source_epoch,
           capabilities: hello.capabilities,
           frame_limit: hello.max_frame_bytes
       })}
    else
      _ -> :error
    end
  end

  defp receive_message(%Message{type: type} = message, frame_bytes, %{phase: :bound} = state)
       when type in [:response, :error] and is_map_key(state.requests, message.request_id) do
    %{request: request} = state.requests[message.request_id]

    if message.nonce != state.nonce or message.scope != request.scope or
         message.sequence != nil or message.occurred_at != nil do
      {:ok, shutdown(state)}
    else
      receive_reply(message, frame_bytes, request, state)
    end
  end

  defp receive_message(
         %Message{type: type, request_id: id} = message,
         _frame_bytes,
         %{phase: :bound} = state
       )
       when type in [:response, :error] do
    if recent?(state.retired_requests, id) do
      if message.nonce == state.nonce, do: {:ok, state}, else: :error
    else
      receive_non_retired_reply(message, state)
    end
  end

  # pass70 C4: the daemon dropped this watch's backlog (a slow consumer, a
  # conversation switch). Tell the UI it is resyncing and re-open the watch
  # under a fresh wire reference; the new snapshot arrives as `watch_ready`.
  defp receive_message(
         %Message{type: :snapshot_required, request_id: nil, occurred_at: at} = message,
         _frame_bytes,
         %{phase: :bound} = state
       )
       when is_binary(at) do
    with %{"op" => "snapshot_required", "watch_ref" => wire, "reason" => reason} = body <-
           message.body,
         true <- map_size(body) == 3 and reason in ["overflow", "gap", "epoch_changed"],
         true <- message.nonce == state.nonce and is_integer(message.sequence) do
      case state.wire_refs[wire] do
        nil ->
          if recent?(state.retired_watches, wire), do: {:ok, state}, else: :error

        ui when is_binary(ui) ->
          with %{watch: watch} <- state.watches[ui],
               true <- message.scope == watch.scope,
               {:ok, next} <- rewatch(state, ui),
               {:ok, next} <- queue_delivery(next, resyncing(watch), 0) do
            # pass72 F: a resync is rare and costly; cli.log says when and why.
            Logger.info(
              "SwarmCode: the daemon asked for a fresh #{watch.slot} snapshot (#{reason})"
            )

            {:ok, next}
          else
            _ -> :error
          end
      end
    else
      _ -> :error
    end
  end

  defp receive_message(%Message{type: :event} = message, frame_bytes, %{phase: :bound} = state) do
    wire = message.body["watch_ref"]
    ref = state.wire_refs[wire]

    cond do
      is_nil(ref) and is_binary(wire) and recent?(state.retired_watches, wire) and
          message.nonce == state.nonce ->
        {:ok, state}

      true ->
        with %{watch: watch} = entry <- state.watches[ref],
             {:ok, delivery} <-
               Codec.event_decoded(message, %{watch | watch_ref: wire}, state.nonce),
             true <- admissible_sequence?(entry, delivery),
             delivery = ui_delivery(delivery, ref, entry.offset),
             decoded = :erlang.external_size(delivery) do
          sequence = message.sequence
          entry = %{entry | phase: :ready, sequence: sequence}

          item = %{
            delivery: delivery,
            wire_bytes: frame_bytes,
            decoded_bytes: decoded,
            wire_ref: wire,
            wire_sequence: sequence
          }

          {:ok,
           %{
             state
             | watches: Map.put(state.watches, ref, entry),
               queue: :queue.in(item, state.queue),
               delivery_count: state.delivery_count + 1,
               wire_bytes: state.wire_bytes + frame_bytes,
               decoded_bytes: state.decoded_bytes + decoded
           }}
        else
          reason ->
            # A message the client cannot accept closes the connection; naming it
            # in the log turns a silent exit into something that can be fixed.
            Logger.warning(
              "SwarmCode: rejected a daemon message (#{inspect(message.type)} " <>
                "#{inspect(Map.get(message.body, "op"))}): #{inspect(reason, limit: 60, printable_limit: 400)}"
            )

            :error
        end
    end
  end

  defp receive_message(_, _, _), do: :error

  defp receive_non_retired_reply(%Message{type: :response} = message, state) do
    case state.controls[message.request_id] do
      %{scope: scope} ->
        if message.nonce == state.nonce and message.scope == scope and
             message.sequence == nil and message.occurred_at == nil and
             message.body == %{
               "op" => "result",
               "response_kind" => "acknowledged",
               "value" => %{}
             } do
          {:ok, %{state | controls: Map.delete(state.controls, message.request_id)}}
        else
          :error
        end

      _ ->
        :error
    end
  end

  # A watch the service refuses (its session was deleted while the request was on its
  # way) is over, and its owner is told so. The connection goes on: what moved the
  # service tells the screen where to.
  defp receive_non_retired_reply(%Message{type: :error, request_id: id} = message, state) do
    pending =
      Enum.find(state.watches, fn {_ref, entry} ->
        entry.wire_id == id and entry.phase == :pending
      end)

    with {ref, %{watch: watch, wire_ref: wire}} <- pending,
         true <- message.nonce == state.nonce do
      Logger.warning("SwarmCode: the daemon refused a #{watch.slot} watch")

      refused = %Delivery{
        kind: :error,
        watch_ref: ref,
        request_id: nil,
        scope: watch.scope,
        generation: watch.generation,
        revision: nil,
        sequence: nil,
        body: AdmissionError.new(:invalid_request)
      }

      queue_delivery(
        %{
          state
          | watches: Map.delete(state.watches, ref),
            wire_refs: Map.delete(state.wire_refs, wire),
            retired_watches: remember(state.retired_watches, wire, @recent_watches)
        },
        refused,
        0
      )
    else
      _ -> :error
    end
  end

  defp receive_non_retired_reply(_, _), do: :error

  defp receive_reply(message, frame_bytes, request, state) do
    case Codec.response_decoded(message, request, message.request_id, state.nonce) do
      {:ok, delivery} ->
        queue_delivery(
          %{state | requests: Map.delete(state.requests, message.request_id)},
          delivery,
          frame_bytes
        )

      {:error, %AdmissionError{} = error} ->
        if message.type == :error and
             message.body == %{
               "op" => "error",
               "code" => Atom.to_string(error.code),
               "message" => error.message
             } do
          delivery = failure_delivery(request, error, :rejected, state.epoch)

          queue_delivery(
            %{state | requests: Map.delete(state.requests, message.request_id)},
            delivery,
            0
          )
        else
          {:ok, shutdown(state)}
        end

      _ ->
        :error
    end
  end

  defp admissible_sequence?(%{phase: :pending}, %Delivery{kind: :watch_ready}), do: true

  defp admissible_sequence?(%{phase: :ready, sequence: n}, %Delivery{kind: :delta, sequence: next}),
       do: next == n + 1

  defp admissible_sequence?(_, _), do: false

  defp dispatch_next(%{phase: phase, receipt: nil} = state) when phase in [:bound, :closed] do
    case :queue.out(state.queue) do
      {{:value, item}, queue} ->
        if item.delivery.kind in [:response, :error] or
             Map.has_key?(state.watches, item.delivery.watch_ref) do
          token = make_ref()
          receipt = %{token: token, item: item, deadline: now(state) + state.timeout}
          next = %{state | queue: queue, receipt: receipt}
          send(state.owner, {:swarm_code_ui_data, state.epoch, token, item.delivery})
          next
        else
          dispatch_next(release_receipt(%{state | queue: queue}, item))
        end

      {:empty, _} ->
        notify_closed(state)
    end
  end

  defp dispatch_next(state), do: state

  defp notify_closed(%{phase: :closed, closed_notified: false} = state) do
    if is_pid(state.owner) and Process.alive?(state.owner),
      do: send(state.owner, {:swarm_code_ui_closed, self(), state.epoch})

    %{state | closed_notified: true}
  end

  defp notify_closed(state), do: state

  defp release_receipt(state, item),
    do: %{
      state
      | receipt: nil,
        delivery_count: state.delivery_count - 1,
        wire_bytes: state.wire_bytes - item.wire_bytes,
        decoded_bytes: state.decoded_bytes - item.decoded_bytes
    }

  # Credit is wire credit: the wire reference and sequence the delta came on.
  # A delta of a wire watch that has since been re-opened credits nothing.
  defp credit(state, %{
         delivery: %Delivery{kind: :delta, watch_ref: ref},
         wire_ref: wire,
         wire_sequence: sequence
       }) do
    case state.watches[ref] do
      %{wire_ref: ^wire} = entry ->
        if sequence <= entry.sequence and (entry.acked == nil or sequence > entry.acked) do
          case control(state, entry.watch.scope, %{
                 "op" => "ack",
                 "watch_ref" => wire,
                 "sequence" => sequence
               }) do
            {:ok, next} -> {:ok, put_in(next.watches[ref].acked, sequence)}
            :error -> :error
          end
        else
          :error
        end

      _ ->
        {:ok, state}
    end
  end

  defp credit(state, _), do: {:ok, state}

  defp control(state, scope, body) do
    body = Map.put(body, "timeout_ms", state.timeout)
    id = uuid()

    with true <- map_size(state.controls) < @max_controls,
         {:ok, _} <- ServiceRequest.decode(body, scope),
         :ok <- write(state, envelope(:request, id, state.nonce, scope, body)) do
      {:ok,
       %{
         state
         | controls:
             Map.put(state.controls, id, %{scope: scope, deadline: now(state) + state.timeout})
       }}
    else
      _ -> :error
    end
  end

  # Re-open `ref` on a fresh wire reference; its UI sequence continues from
  # the last one the old wire delivered.
  defp rewatch(state, ref) do
    old = state.watches[ref]
    count = state.rewatches + 1
    wire = "~rw-#{count}"
    offset = (old.sequence || 0) + old.offset
    unwatch = %{"op" => "unwatch", "watch_ref" => old.wire_ref}

    with {:ok, state} <- control(state, old.watch.scope, unwatch),
         {:ok, message, frame} <-
           Codec.watch_request_frame(
             %{old.watch | watch_ref: wire},
             uuid(),
             state.nonce,
             state.timeout
           ),
         :ok <- write_frame(state, frame) do
      entry = %{
        old
        | wire_ref: wire,
          wire_id: message.request_id,
          phase: :pending,
          sequence: nil,
          acked: nil,
          offset: offset
      }

      {:ok,
       %{
         retire_pending(state, old)
         | watches: Map.put(state.watches, ref, entry),
           wire_refs: state.wire_refs |> Map.delete(old.wire_ref) |> Map.put(wire, ref),
           retired_watches: remember(state.retired_watches, old.wire_ref, @recent_watches),
           rewatches: count
       }}
    else
      _ -> :error
    end
  end

  # The service may already have refused a watch that is given up before its answer.
  defp retire_pending(state, %{phase: :pending, wire_id: id}),
    do: %{state | retired_requests: remember(state.retired_requests, id, @recent_requests)}

  defp retire_pending(state, _entry), do: state

  defp resyncing(watch),
    do: %Delivery{
      kind: :resyncing,
      watch_ref: watch.watch_ref,
      request_id: nil,
      scope: watch.scope,
      generation: watch.generation,
      revision: nil,
      sequence: nil,
      body: nil
    }

  # The UI's view of a wire delivery: its own watch reference, and sequences
  # that continue across re-opened wire watches.
  defp ui_delivery(delivery, ref, 0), do: %{delivery | watch_ref: ref}

  defp ui_delivery(%Delivery{kind: :delta, body: delta} = delivery, ref, offset),
    do: %{
      delivery
      | watch_ref: ref,
        sequence: delivery.sequence + offset,
        body: %{delta | sequence: delta.sequence + offset}
    }

  defp ui_delivery(%Delivery{body: body} = delivery, ref, offset),
    do: %{delivery | watch_ref: ref, body: shift_watermark(body, offset)}

  defp shift_watermark(%module{} = dto, offset) do
    fields =
      dto
      |> Map.from_struct()
      |> Map.new(fn
        {:through_sequence, value} when is_integer(value) -> {:through_sequence, value + offset}
        {key, value} -> {key, shift_watermark(value, offset)}
      end)

    struct(module, fields)
  end

  defp shift_watermark(values, offset) when is_list(values),
    do: Enum.map(values, &shift_watermark(&1, offset))

  defp shift_watermark(value, _offset), do: value

  # pass73 T11: read-side backpressure. One read can carry many frames; they
  # are admitted while the queue has room and the rest wait here, in order,
  # until the owner consumes a delivery. The overshoot is at most one frame.
  defp admit_backlog(%{phase: :bound} = state) do
    if room?(state) do
      case :queue.out(state.backlog) do
        {{:value, {message, frame_bytes}}, rest} ->
          case receive_message(message, frame_bytes, %{state | backlog: rest}) do
            {:ok, next} -> admit_backlog(next)
            :error -> lost(state, "a daemon message broke the protocol")
          end

        {:empty, _} ->
          state
      end
    else
      state
    end
  end

  defp admit_backlog(%{phase: :binding} = state) do
    case :queue.out(state.backlog) do
      {{:value, {message, frame_bytes}}, rest} ->
        case receive_message(message, frame_bytes, %{state | backlog: rest}) do
          {:ok, next} -> admit_backlog(next)
          :error -> lost(state, "the daemon's hello broke the protocol")
        end

      {:empty, _} ->
        state
    end
  end

  defp admit_backlog(state), do: state

  defp room?(state),
    do:
      state.delivery_count < @max_deliveries and state.wire_bytes < @max_wire_bytes and
        state.decoded_bytes < @max_decoded_bytes

  defp arm(%{phase: :bound, socket: socket} = state) do
    if :queue.is_empty(state.backlog) and room?(state) do
      state = resume_partial_clock(state)

      case :inet.setopts(socket, active: :once) do
        :ok -> state
        _ -> shutdown(state)
      end
    else
      %{state | paused_at: state.paused_at || now(state)}
    end
  end

  defp arm(%{phase: :binding, socket: socket} = state) do
    case :inet.setopts(socket, active: :once) do
      :ok -> state
      _ -> shutdown(state)
    end
  end

  defp arm(state), do: state

  defp resume_partial_clock(%{paused_at: nil} = state), do: state

  defp resume_partial_clock(%{paused_at: at, partial_since: since} = state) do
    since = if since, do: since + (now(state) - at)
    %{state | paused_at: nil, partial_since: since}
  end

  defp partial_expired?(state, t),
    do:
      state.paused_at == nil and state.partial_since != nil and
        t - state.partial_since >= state.timeout

  # pass72 F (P's request 3): a connection the client closes itself says why
  # in cli.log (a shape, never a payload), so a session that ends with "the
  # daemon connection closed" can be traced.
  defp lost(state, why) do
    Logger.warning("SwarmCode: closing the daemon connection: " <> why)
    shutdown(state)
  end

  defp expired_words(state) do
    t = now(state)

    [
      partial_expired?(state, t) &&
        "a partial frame waited too long",
      Enum.any?(state.controls, fn {_, control} -> control.deadline <= t end) &&
        "a control request got no answer",
      (state.receipt != nil and state.receipt.deadline <= t) &&
        "the session did not consume a delivery in time"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(", ")
  end

  defp shutdown(%{phase: :closed} = state), do: state

  defp shutdown(state) do
    # pass73 T11: replies already read but still waiting for room carry real
    # outcomes; they settle their requests before anything else. Waiting
    # deltas go, like queued ones: the next connection re-snapshots.
    {replies, state} =
      {state.backlog
       |> :queue.to_list()
       |> Enum.filter(fn {message, _bytes} -> message.type in [:response, :error] end),
       %{state | backlog: :queue.new()}}

    state =
      Enum.reduce(replies, state, fn {message, frame_bytes}, acc ->
        case receive_message(message, frame_bytes, acc) do
          {:ok, next} -> next
          :error -> acc
        end
      end)

    if state.phase == :closed, do: state, else: close_now(state)
  end

  defp close_now(state) do
    if state.socket, do: :gen_tcp.close(state.socket)
    cancel_timer(state.timer)
    if state.owner_monitor, do: Process.demonitor(state.owner_monitor, [:flush])

    if state.binding do
      {from, _} = state.binding
      GenServer.reply(from, {:error, :binding_failed})
    end

    pending = state.requests
    state = %{state | requests: %{}}

    # A closed transport must settle every request that was written.  When a
    # watch floods the bounded delivery queue, retaining buffered deltas can
    # consume the only slots needed for those terminal outcomes.  Keep the
    # in-flight receipt (the owner still has to consume it), retain already
    # queued responses, and discard only watch deltas; the next connection will
    # resnapshot the watch from its last acknowledged sequence.
    state = retain_shutdown_responses(state)

    state =
      if is_pid(state.owner) and Process.alive?(state.owner) do
        Enum.reduce(pending, state, fn {_, entry}, acc ->
          status = if entry.kind == :command, do: :outcome_unknown, else: :interrupted

          delivery =
            failure_delivery(
              entry.request,
              AdmissionError.new(:source_unavailable),
              status,
              state.epoch
            )

          case queue_delivery(acc, delivery, 0) do
            {:ok, next} -> next
            :error -> acc
          end
        end)
      else
        %{
          state
          | queue: :queue.new(),
            receipt: nil,
            delivery_count: 0,
            wire_bytes: 0,
            decoded_bytes: 0
        }
      end

    %{
      state
      | phase: :closed,
        socket: nil,
        binding: nil,
        owner_monitor: nil,
        watches: %{},
        controls: %{},
        timer: nil
    }
    |> dispatch_next()
  end

  defp retain_shutdown_responses(%{receipt: receipt} = state) do
    kept =
      state.queue
      |> :queue.to_list()
      |> Enum.filter(fn %{delivery: delivery} -> delivery.kind == :response end)

    receipt_bytes = if receipt, do: receipt.item.wire_bytes, else: 0
    receipt_decoded = if receipt, do: receipt.item.decoded_bytes, else: 0

    kept
    |> Enum.reduce(
      %{
        state
        | queue: :queue.new(),
          delivery_count: if(receipt, do: 1, else: 0),
          wire_bytes: receipt_bytes,
          decoded_bytes: receipt_decoded
      },
      fn item, acc ->
        %{
          acc
          | queue: :queue.in(item, acc.queue),
            delivery_count: acc.delivery_count + 1,
            wire_bytes: acc.wire_bytes + item.wire_bytes,
            decoded_bytes: acc.decoded_bytes + item.decoded_bytes
        }
      end
    )
  end

  defp write(state, message) do
    with {:ok, frame} <- Frame.encode(message), do: write_frame(state, frame)
  end

  defp write_frame(state, frame) do
    if IO.iodata_length(frame) - 4 <= state.frame_limit do
      :gen_tcp.send(state.socket, frame)
    else
      {:error, :invalid_frame}
    end
  end

  defp schedule_tick(state) do
    token = make_ref()
    timer = Process.send_after(self(), {:deadline, token}, min(state.timeout, 100))
    %{state | timer: {timer, token}}
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer({timer, _}), do: Process.cancel_timer(timer)
  defp failure(code, state), do: {:reply, {:error, AdmissionError.new(code)}, state}

  # pass74 S1-6: a settings command answers a `settings_result`, not an outcome.
  defp command_response?(expected), do: expected in [:outcome, :settings_result]

  # A daemon without the grant never sees a settings request: the layer reads
  # `not_allowed` instead of the old invalid-request refusal.
  defp capability_check(capability, capabilities) do
    cond do
      capability in capabilities -> :ok
      capability == :settings -> {:error, AdmissionError.new(:not_allowed)}
      true -> false
    end
  end

  defp now(state), do: state.clock.(:monotonic)
  defp default_clock(:system), do: System.system_time(:millisecond)
  defp default_clock(:monotonic), do: System.monotonic_time(:millisecond)
  defp admit_check(true, _), do: :ok
  defp admit_check(false, code), do: {:error, AdmissionError.new(code)}

  defp in_flight?(state, request_id),
    do: Enum.any?(state.requests, fn {_, entry} -> entry.request.request_id == request_id end)

  # A bounded window of recent identities: the oldest leaves as a new one
  # comes in, so a long session never runs out (pass73 T3/T8).
  defp recent, do: %{set: MapSet.new(), order: :queue.new()}
  defp recent?(%{set: set}, id), do: MapSet.member?(set, id)

  defp remember(%{set: set, order: order} = window, id, limit) do
    window = %{window | set: MapSet.put(set, id), order: :queue.in(id, order)}

    if MapSet.size(window.set) > limit do
      {{:value, oldest}, order} = :queue.out(window.order)
      %{window | set: MapSet.delete(window.set, oldest), order: order}
    else
      window
    end
  end

  # C-ARCH-9: the daemon's own table (`ServiceRequest.capability/2`).
  defp request_capability(body), do: ServiceRequest.capability_for_wire(body)

  defp expire_requests(state) do
    now = now(state)

    {expired, pending} =
      Enum.split_with(state.requests, fn {_, entry} -> entry.deadline <= now end)

    Enum.reduce(expired, %{state | requests: Map.new(pending)}, fn {wire_id, entry}, acc ->
      status = if entry.kind == :command, do: :outcome_unknown, else: :deadline_exceeded

      delivery =
        failure_delivery(entry.request, AdmissionError.new(:deadline_expired), status, acc.epoch)

      next = %{
        acc
        | retired_requests: remember(acc.retired_requests, wire_id, @recent_requests)
      }

      case queue_delivery(next, delivery, 0) do
        {:ok, result} -> result
        :error -> lost(next, "the delivery queue is full")
      end
    end)
  end

  # Inbound deliveries are admitted only while the queue has room (see
  # `admit_backlog/1`); local settlements (a deadline, a closed connection)
  # are at most one per request in flight. Neither is refused for space: a
  # refused settlement used to close the session ("the delivery queue is
  # full") or lose a command's outcome.
  defp queue_delivery(state, delivery, wire_bytes) do
    decoded = :erlang.external_size(delivery)

    if match?({:ok, _}, Delivery.validate(delivery)) do
      item = %{delivery: delivery, wire_bytes: wire_bytes, decoded_bytes: decoded}

      {:ok,
       %{
         state
         | queue: :queue.in(item, state.queue),
           delivery_count: state.delivery_count + 1,
           wire_bytes: state.wire_bytes + wire_bytes,
           decoded_bytes: state.decoded_bytes + decoded
       }}
    else
      :error
    end
  end

  defp failure_delivery(request, error, status, epoch) do
    attrs = [state: :error, request_id: request.request_id, error: error]

    body =
      case request.expected_response do
        # pass74 §3.4.2: `{:settings_failed, request_id, words}`; a command whose
        # fate is unknown says so (the layer re-queries what it shows).
        expected when expected in [:settings_snapshot, :settings_result] ->
          words =
            if status == :outcome_unknown,
              do: DTO.SettingsResult.unknown_words(),
              else: DTO.SettingsResult.failure_words(error)

          Codec.settings_failed(request, words)

        :outcome ->
          %DTO.Outcome{
            request_id: request.request_id,
            status: status,
            error: error,
            corrective_action: if(status == :outcome_unknown, do: :refresh, else: :none)
          }

        :transcript_window ->
          struct!(DTO.TranscriptWindow, attrs)

        :library_snapshot ->
          struct!(DTO.LibrarySnapshot, attrs ++ [feature: elem(request.kind, 1)])

        :pending_interactions ->
          struct!(DTO.PendingInteractionWindow, attrs)

        :detail_window ->
          struct!(DTO.DetailWindow, attrs ++ [offset: elem(request.kind, 2)])

        :activity_snapshot ->
          struct!(DTO.ActivitySnapshot, attrs ++ [counts: %DTO.Counts{}])

        :shell_snapshot ->
          struct!(
            DTO.ShellSnapshot,
            attrs ++
              [
                counts: %DTO.Counts{},
                connection: %DTO.Connection{state: :disconnected, source_epoch: epoch}
              ]
          )

        :workspace_snapshot ->
          struct!(
            DTO.WorkspaceSnapshot,
            attrs ++
              [
                conversation_id: request.scope.id,
                transcript: %DTO.TranscriptWindow{},
                runs_page: %DTO.PageInfo{},
                interactions_page: %DTO.PageInfo{}
              ]
          )

        :run_detail_snapshot ->
          struct!(DTO.RunDetailSnapshot, attrs ++ [transcript: %DTO.TranscriptWindow{}])

        :conversation_list ->
          struct!(DTO.ConversationList, attrs)

        :home_overview ->
          struct!(DTO.HomeOverview, attrs)

        :conversations_page ->
          struct!(DTO.ConversationsPage, attrs)

        :conversation_preview ->
          struct!(DTO.ConversationPreview, attrs)

        :agent_detail ->
          struct!(DTO.AgentDetail, attrs)
      end

    %Delivery{
      kind: :response,
      watch_ref: nil,
      request_id: request.request_id,
      scope: request.scope,
      generation: request.generation,
      revision: nil,
      sequence: nil,
      body: body
    }
  end

  defp envelope(type, id, nonce, scope, body),
    do: %Message{
      version: 1,
      type: type,
      request_id: id,
      nonce: nonce,
      scope: scope,
      sequence: nil,
      occurred_at: nil,
      body: body
    }

  defp uuid do
    <<a::32, b::16, _::4, c::12, _::2, d::14, e::48>> = :crypto.strong_rand_bytes(16)

    Base.encode16(<<a::32, b::16, 4::4, c::12, 2::2, d::14, e::48>>, case: :lower)
    |> then(fn hex ->
      <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4),
        e::binary-size(12)>> = hex

      Enum.join([a, b, c, d, e], "-")
    end)
  end

  # Stable per-client identity: retries/reconnects preserve the durable local
  # request identity while the wire still carries a canonical UUID.
  #
  # The daemon's command ledger is durable and keyed by this wire id alone, so
  # it has to differ between sessions as well as between requests. A client
  # that numbers its requests per session (the plain CLI sends "plain-request-3"
  # in every session) would otherwise hit the ledger row of an earlier session:
  # the same text replayed that session's "accepted" with nothing executed, and
  # a different text was rejected as a conflict. The source epoch is unique per
  # session and constant across reconnects within it, so it belongs in the hash.
  defp wire_id(epoch, request_id) do
    <<a::32, b::16, _::4, c::12, _::2, d::14, e::48, _::binary>> =
      :crypto.hash(:sha256, [epoch, 0, request_id])

    [hex(a, 8), hex(b, 4), "4" <> hex(c, 3), hex(Bitwise.bor(d, 0x8000), 4), hex(e, 12)]
    |> Enum.join("-")
  end

  defp hex(value, size),
    do: value |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(size, "0")

  defp valid_options?(opts) when is_list(opts) do
    Keyword.keyword?(opts) and
      MapSet.subset?(
        MapSet.new(Keyword.keys(opts)),
        MapSet.new([:socket_path, :nonce, :source_epoch, :timeout, :clock, :dispatch_queue])
      ) and Enum.all?([:socket_path, :nonce, :source_epoch], &Keyword.has_key?(opts, &1)) and
      is_boolean(Keyword.get(opts, :dispatch_queue, true)) and
      length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))) and
      is_function(Keyword.get(opts, :clock, &default_clock/1), 1) and
      is_binary(opts[:socket_path]) and byte_size(opts[:socket_path]) in 1..1_024 and
      String.valid?(opts[:socket_path]) and not String.contains?(opts[:socket_path], <<0>>) and
      Path.type(opts[:socket_path]) == :absolute and
      (opts[:source_epoch] == nil or Intent.valid_id?(opts[:source_epoch])) and
      is_integer(Keyword.get(opts, :timeout, @default_timeout)) and
      Keyword.get(opts, :timeout, @default_timeout) in 1..60_000
  end

  defp valid_options?(_), do: false
end
