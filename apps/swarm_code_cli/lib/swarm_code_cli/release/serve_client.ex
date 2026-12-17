defmodule SwarmCodeCLI.Release.ServeClient do
  @moduledoc """
  pass 89a: the client of `ncode serve`'s lobby (`daemon.json`'s nonce, the
  capability `session`). It opens one session (`session.open`), whose own
  nonce and epoch the terminal's `UI.DataSource.Daemon` then connects with,
  and it answers an attached `ncode -p`'s `run.pending` checks.

  The client is a process that monitors its caller first and stops with it.
  One absolute monotonic deadline covers the connect, the hello send and the
  hello wait; the remaining time is recomputed at each stage and rechecked
  before `hello_ok` is accepted. Once ready, every request carries its own
  absolute deadline, at most 8 are in flight, an expired queued request is
  never sent, the wire timeout uses the balance at encoding and the socket
  timeout uses the balance before each write. A reply settled at or after
  its deadline is dropped. A `session.open` that expires while the serve
  works on it may have created a backend, which the serve rolls back (its
  deadline/caller-monitor logic). `hello_ok` must echo the hello's request id
  and nonce, carry no scope, sequence or time, and grant `session`; every
  reply must carry this client's nonce and the global scope, with no sequence
  or time, and the negotiated `max_frame_bytes` bounds outbound frames. A
  batch that carries one bad envelope after valid replies settles every
  waiter exactly once, with the state of the later messages kept. Every reply
  is validated against fixed tables, no atom is made from the wire, and no
  nonce ever appears in the process status or a crash report. A
  `settings_mode` that is empty or not 1-16 printable ASCII bytes becomes
  `nil` (theme fallback) rather than failing the open. Malformed non-nil
  refusal detail is `:unavailable`, never dropped rows or substituted nil.
  """
  use GenServer
  alias SwarmCode.Protocol.{Frame, FrameDecoder, Message, Scope, ServiceHandshake, ServiceRequest}

  @open_ms 60_000
  @pending_ms 5_000
  @max_in_flight 8
  @max_wire_ms 600_000
  @global %Scope{kind: :global, id: nil, generation: 0}
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @approval_modes [nil, "read_only", "auto", "full_access"]
  @open_settings [nil, "providers"]
  @setups %{
    "provider_required" => :provider_required,
    "model_required" => :model_required,
    "endpoint_required" => :endpoint_required
  }
  @busy_whys %{"open" => :open, "queued" => :queued}
  @refusals %{
    "conversation_not_found" => :conversation_not_found,
    "conversation_ambiguous" => :conversation_ambiguous,
    "conversation_busy" => :conversation_busy,
    "effort_conflict" => :effort_conflict,
    "invalid_project" => :invalid_project,
    "provider_required" => :provider_required,
    "endpoint_required" => :endpoint_required,
    "model_required" => :model_required,
    "unknown_model" => :unknown_model,
    "untrusted_approval" => :untrusted_approval,
    "capacity_exceeded" => :capacity_exceeded,
    "session_unavailable" => :session_unavailable
  }

  @type opened :: %{
          nonce: String.t(),
          source_epoch: String.t(),
          project_id: String.t(),
          project_root: String.t(),
          conversation_id: String.t(),
          trusted: boolean(),
          approval_mode: String.t() | nil,
          notice: String.t() | nil,
          setup: atom() | nil,
          open_settings: String.t() | nil,
          settings_mode: String.t() | nil
        }

  @doc "Client greeting budget, including startup of a bridge on a new connection."
  @spec connect_timeout_ms() :: pos_integer()
  def connect_timeout_ms, do: 5_000

  @doc """
  Connects and greets under one absolute deadline (`timeout:`, ms, default
  5_000). `on_start:` (tests: called with the client's pid in `init/1`,
  before it connects). A close during the hello is `{:error, :refused}`;
  every other failure is `{:error, :unavailable}`.
  """
  @spec connect(Path.t(), String.t(), keyword()) ::
          {:ok, pid(), %{source_epoch: String.t(), capabilities: [atom()]}}
          | {:error, :unavailable | :refused}
  def connect(socket_path, nonce, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, connect_timeout_ms())
    on_start = Keyword.get(opts, :on_start, fn _pid -> :ok end)
    deadline = System.monotonic_time(:millisecond) + timeout

    case GenServer.start(__MODULE__, {self(), socket_path, nonce, deadline, on_start}) do
      {:ok, client} ->
        case await_hello(client, deadline) do
          {:ok, hello} -> {:ok, client, hello}
          {:error, reason} -> {:error, reason}
        end

      _ignore ->
        {:error, :unavailable}
    end
  end

  def profile(client, params) do
    case call(client, %ServiceRequest{operation: :profile, params: params, timeout_ms: 75_000}) do
      {:ok, %{"response_kind" => "profile.v1", "value" => %{"error" => code}}} ->
        {:error, code}

      {:ok, %{"response_kind" => "profile.v1", "value" => receipt}} when is_map(receipt) ->
        {:ok, receipt}

      _ ->
        {:error, "unavailable"}
    end
  end

  @spec open_session(pid(), map()) ::
          {:ok, opened}
          | {:error, {:refused, atom(), map() | nil}}
          | {:error, :unavailable | :invalid_request}
  def open_session(client, params) do
    request = %ServiceRequest{operation: :session_open, params: params, timeout_ms: @open_ms}

    case call(client, request) do
      {:ok, %{"op" => "result", "response_kind" => "session", "value" => value} = body}
      when map_size(body) == 3 ->
        opened_or_refused(value)

      {:error, :invalid_request} ->
        {:error, :invalid_request}

      _ ->
        {:error, :unavailable}
    end
  end

  @doc """
  Whether `run_id`'s process (or a compaction chain carrying it) still lives
  in the serve: `true`, `false`, or `:unavailable` when the serve did not
  answer (closed, past the deadline, or a timeout outside 1..600_000). A run
  id that is not a UUID is `false`, decided locally before the client is
  contacted — `false` always means "not pending".
  """
  @spec run_pending?(pid(), String.t(), pos_integer()) :: boolean() | :unavailable
  def run_pending?(client, run_id, timeout_ms \\ @pending_ms) do
    cond do
      not uuid?(run_id) ->
        false

      not (is_integer(timeout_ms) and timeout_ms in 1..@max_wire_ms) ->
        :unavailable

      true ->
        request = %ServiceRequest{
          operation: :run_pending,
          params: %{"run_id" => run_id},
          timeout_ms: timeout_ms
        }

        case call(client, request) do
          {:ok,
           %{
             "op" => "result",
             "response_kind" => "run_pending",
             "value" => %{"pending" => pending} = value
           } = body}
          when is_boolean(pending) and map_size(body) == 3 and map_size(value) == 1 ->
            pending

          _ ->
            :unavailable
        end
    end
  end

  @doc "Stops the client. `:ok` only once it is down (already down is `:ok`)."
  @spec close(pid()) :: :ok
  def close(client) when is_pid(client) do
    if Process.alive?(client) do
      ref = Process.monitor(client)

      try do
        GenServer.stop(client, :normal, 5_000)
      catch
        :exit, _ ->
          unless down?(ref) do
            Process.exit(client, :kill)
            await_down(ref)
          end

          :ok
      after
        Process.demonitor(ref, [:flush])
      end
    else
      :ok
    end
  end

  def close(_client), do: :ok

  defp down?(ref) do
    receive do
      {:DOWN, ^ref, :process, _, _} -> true
    after
      0 -> false
    end
  end

  defp await_down(ref) do
    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      5_000 -> :ok
    end
  end

  defp await_hello(client, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    try do
      GenServer.call(client, :await_hello, remaining + 1_000)
    catch
      :exit, _ ->
        close(client)
        {:error, :unavailable}
    end
  end

  defp call(client, %ServiceRequest{timeout_ms: timeout_ms} = request) do
    try do
      GenServer.call(
        client,
        {:request, request, System.monotonic_time(:millisecond) + timeout_ms},
        timeout_ms + 1_000
      )
    catch
      :exit, _ -> {:error, :unavailable}
    end
  end

  # -- the process ---------------------------------------------------------------

  @impl true
  def init({owner, path, nonce, deadline, on_start}) do
    owner_ref = Process.monitor(owner)
    on_start.(self())
    hello = message(:hello, nonce, nil, ServiceHandshake.hello())

    with {:ok, remaining} <- remaining_ms(deadline),
         {:ok, socket} <-
           :gen_tcp.connect(
             {:local, path},
             0,
             [
               :binary,
               active: false,
               packet: :raw,
               send_timeout_close: true
             ],
             remaining
           ),
         :ok <- send_bounded(socket, Frame.encode!(hello), deadline),
         :ok <- :inet.setopts(socket, active: :once),
         {:ok, remaining} <- remaining_ms(deadline) do
      {:ok,
       %{
         owner: owner_ref,
         socket: socket,
         nonce: nonce,
         hello_id: hello.request_id,
         phase: :hello,
         waiter: nil,
         outcome: nil,
         timer: Process.send_after(self(), :handshake_timeout, remaining),
         decoder: FrameDecoder.new(),
         pending: %{},
         hello: nil,
         frame_limit: 1_048_576,
         deadline: deadline
       }}
    else
      _ -> :ignore
    end
  end

  # The remaining budget to the absolute deadline; `:error` when it is gone.
  defp remaining_ms(deadline) do
    left = deadline - System.monotonic_time(:millisecond)
    if left > 0, do: {:ok, left}, else: :error
  end

  # Encoding may have consumed the last of the budget. Expiry before a
  # write leaves the socket usable; a failed write may have sent a prefix.
  defp send_bounded(socket, frame, deadline) do
    with {:ok, remaining} <- remaining_ms(deadline),
         :ok <- :inet.setopts(socket, send_timeout: remaining) do
      :gen_tcp.send(socket, frame)
    end
  end

  @impl true
  def handle_call(:await_hello, from, %{phase: :hello} = state),
    do: {:noreply, %{state | waiter: from}}

  def handle_call(:await_hello, _from, %{phase: :ready} = state),
    do: {:reply, {:ok, state.hello}, state}

  def handle_call(:await_hello, _from, %{phase: :failed} = state),
    do: {:stop, :normal, state.outcome, state}

  def handle_call({:request, _request, _deadline}, _from, %{phase: phase} = state)
      when phase != :ready,
      do: {:reply, {:error, :unavailable}, state}

  def handle_call({:request, _request, _deadline}, _from, state)
      when map_size(state.pending) >= @max_in_flight,
      do: {:reply, {:error, :unavailable}, state}

  def handle_call({:request, request, deadline}, from, state) do
    with {:ok, remaining} <- remaining_ms(deadline),
         {:ok, body} <- ServiceRequest.encode(%{request | timeout_ms: remaining}, @global),
         message = message(:request, state.nonce, @global, body),
         {:ok, frame} <- Frame.encode(message),
         true <- IO.iodata_length(frame) - 4 <= state.frame_limit do
      case send_bounded(state.socket, frame, deadline) do
        :ok ->
          timer =
            Process.send_after(self(), {:request_timeout, message.request_id}, deadline,
              abs: true
            )

          entry = {from, timer, deadline}
          {:noreply, %{state | pending: Map.put(state.pending, message.request_id, entry)}}

        :error ->
          {:reply, {:error, :unavailable}, state}

        {:error, _} ->
          {:stop, :normal, {:error, :unavailable}, state}
      end
    else
      false -> {:reply, {:error, :unavailable}, state}
      :error -> {:reply, {:error, :unavailable}, state}
      _ -> {:reply, {:error, :invalid_request}, state}
    end
  end

  @impl true
  def handle_info({:tcp, socket, bytes}, %{socket: socket, phase: :hello} = state) do
    case FrameDecoder.push(state.decoder, bytes) do
      {:ok, [], decoder} ->
        # Part of a frame: keep it and wait (the handshake timer bounds it).
        _ = :inet.setopts(socket, active: :once)
        {:noreply, %{state | decoder: decoder}}

      {:ok, [reply], decoder} ->
        state = %{state | decoder: decoder}

        with {:ok, %{hello: hello, frame_limit: limit}} <- hello_ok(reply, state),
             :ok <- :inet.setopts(socket, active: :once) do
          Process.cancel_timer(state.timer)
          if state.waiter, do: GenServer.reply(state.waiter, {:ok, hello})

          {:noreply, %{state | phase: :ready, hello: hello, frame_limit: limit, waiter: nil}}
        else
          _ -> failed(state, {:error, :unavailable})
        end

      _more_or_bad ->
        failed(state, {:error, :unavailable})
    end
  end

  def handle_info({:tcp, socket, bytes}, %{socket: socket, phase: :ready} = state) do
    case FrameDecoder.push(state.decoder, bytes) do
      {:ok, messages, decoder} ->
        case settle_all(messages, %{state | decoder: decoder}) do
          {:ok, state} ->
            case :inet.setopts(socket, active: :once) do
              :ok -> {:noreply, state}
              _ -> {:stop, :normal, state}
            end

          {:error, state} ->
            {:stop, :normal, state}
        end

      _ ->
        {:stop, :normal, state}
    end
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket, phase: :hello} = state),
    do: failed(state, {:error, :refused})

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state), do: {:stop, :normal, state}
  def handle_info({:tcp_error, socket, _}, %{socket: socket} = state), do: {:stop, :normal, state}

  def handle_info(:handshake_timeout, %{phase: :hello} = state),
    do: failed(state, {:error, :unavailable})

  def handle_info({:request_timeout, id}, state) do
    case Map.pop(state.pending, id) do
      {{from, _timer, _deadline}, pending} ->
        GenServer.reply(from, {:error, :unavailable})
        {:noreply, %{state | pending: pending}}

      {nil, _pending} ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{owner: ref} = state),
    do: {:stop, :normal, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.waiter, do: GenServer.reply(state.waiter, {:error, :unavailable})

    Enum.each(state.pending, fn {_id, {from, _timer, _deadline}} ->
      GenServer.reply(from, {:error, :unavailable})
    end)

    :gen_tcp.close(state.socket)
  end

  @impl true
  def format_status(status) do
    status
    |> Map.put(:state, diagnostic_state(status.state))
    |> redact_status()
  end

  # Only allowlisted facts: the phase, how many requests are in flight and how
  # many bytes the decoder buffers (never their content, and never a nonce,
  # which the decoder can hold inside a partial frame).
  defp diagnostic_state(%{phase: phase} = state) do
    %{
      phase: phase,
      pending: pending_count(state),
      decoder_buffered: decoder_buffered(state)
    }
  end

  defp diagnostic_state(_other), do: %{phase: :unknown, pending: 0, decoder_buffered: 0}

  defp pending_count(%{pending: pending}) when is_map(pending), do: map_size(pending)
  defp pending_count(_state), do: 0

  defp decoder_buffered(%{decoder: %FrameDecoder{buffered_bytes: bytes}})
       when is_integer(bytes),
       do: bytes

  defp decoder_buffered(_state), do: 0

  defp redact_status(status) do
    Enum.reduce([:message, :log], status, fn key, acc ->
      if Map.has_key?(acc, key), do: Map.put(acc, key, :redacted), else: acc
    end)
  end

  # A handshake that failed answers the connect waiting for it (or the one
  # about to ask) once, then ends.
  defp failed(state, outcome) do
    Process.cancel_timer(state.timer)

    if state.waiter do
      GenServer.reply(state.waiter, outcome)
      {:stop, :normal, %{state | waiter: nil}}
    else
      {:noreply, %{state | phase: :failed, outcome: outcome}}
    end
  end

  defp hello_ok(
         %Message{
           type: :hello_ok,
           request_id: id,
           nonce: nonce,
           scope: nil,
           sequence: nil,
           occurred_at: nil,
           body: body
         },
         %{hello_id: id, nonce: nonce, deadline: deadline}
       ) do
    with {:ok, _remaining} <- remaining_ms(deadline),
         {:ok, ok} <- ServiceHandshake.decode_hello_ok(body),
         true <- :session in ok.capabilities do
      {:ok,
       %{
         hello: %{source_epoch: ok.source_epoch, capabilities: ok.capabilities},
         frame_limit: ok.max_frame_bytes
       }}
    else
      _ -> :error
    end
  end

  defp hello_ok(_message, _state), do: :error

  defp settle_all(messages, state) do
    Enum.reduce_while(messages, {:ok, state}, fn message, {:ok, state} ->
      case settle(message, state) do
        {:ok, state} -> {:cont, {:ok, state}}
        {:error, state} -> {:halt, {:error, state}}
      end
    end)
  end

  defp settle(%Message{type: type, request_id: id} = message, state)
       when type in [:response, :error] do
    cond do
      message.nonce != state.nonce or message.scope != @global or message.sequence != nil or
          message.occurred_at != nil ->
        {:error, state}

      Map.has_key?(state.pending, id) ->
        {{from, timer, deadline}, pending} = Map.pop(state.pending, id)
        Process.cancel_timer(timer)

        reply =
          if type == :response and System.monotonic_time(:millisecond) < deadline do
            {:ok, message.body}
          else
            {:error, :unavailable}
          end

        GenServer.reply(from, reply)
        {:ok, %{state | pending: pending}}

      true ->
        # A reply after its request's deadline (or for a request never sent):
        # dropped.
        {:ok, state}
    end
  end

  defp settle(_message, state), do: {:error, state}

  # -- replies ---------------------------------------------------------------------

  defp opened_or_refused(%{"status" => "opened"} = value), do: decode_opened(value)

  defp opened_or_refused(%{"status" => "refused"} = value) do
    cond do
      not Map.has_key?(value, "reason") or not Map.has_key?(value, "detail") or
          map_size(value) != 3 ->
        {:error, :unavailable}

      true ->
        reason = Map.get(@refusals, value["reason"], :session_unavailable)

        case detail(reason, value["detail"]) do
          {:ok, detail} -> {:error, {:refused, reason, detail}}
          :error -> {:error, :unavailable}
        end
    end
  end

  defp opened_or_refused(_value), do: {:error, :unavailable}

  @opened_keys ~w(status nonce source_epoch project_id project_root conversation_id trusted
                   approval_mode notice setup open_settings settings_mode)

  defp decode_opened(value) do
    with true <- exact_keys?(value, @opened_keys),
         nonce when is_binary(nonce) and byte_size(nonce) == 43 <- value["nonce"],
         {:ok, <<_::binary-size(32)>>} <- Base.url_decode64(nonce, padding: false),
         true <- uuid?(value["source_epoch"]) and uuid?(value["project_id"]),
         true <- uuid?(value["conversation_id"]),
         root when is_binary(root) and byte_size(root) in 1..4_096 <- value["project_root"],
         trusted when is_boolean(trusted) <- value["trusted"],
         true <- value["approval_mode"] in @approval_modes,
         true <- text_or_nil?(value["notice"]),
         {:ok, setup} <- setup(value["setup"]),
         true <- value["open_settings"] in @open_settings do
      {:ok,
       %{
         nonce: nonce,
         source_epoch: value["source_epoch"],
         project_id: value["project_id"],
         project_root: root,
         conversation_id: value["conversation_id"],
         trusted: trusted,
         approval_mode: value["approval_mode"],
         notice: value["notice"],
         setup: setup,
         open_settings: value["open_settings"],
         settings_mode: settings_mode(value["settings_mode"])
       }}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp exact_keys?(map, keys), do: Enum.sort(Map.keys(map)) == Enum.sort(keys)

  defp text_or_nil?(nil), do: true
  defp text_or_nil?(value), do: is_binary(value) and byte_size(value) <= 4_096

  # A settings_mode of "" or not 1-16 printable ASCII bytes becomes nil (the
  # terminal falls back to its default theme); it never fails the open.
  defp settings_mode(mode) when is_binary(mode) and mode != "" do
    if byte_size(mode) in 1..16 and printable_bytes?(mode), do: mode, else: nil
  end

  defp settings_mode(_mode), do: nil

  defp printable_bytes?(<<>>), do: true

  defp printable_bytes?(<<byte, rest::binary>>) when byte in 0x20..0x7E,
    do: printable_bytes?(rest)

  defp printable_bytes?(_other), do: false

  defp setup(nil), do: {:ok, nil}
  defp setup(word) when is_map_key(@setups, word), do: {:ok, Map.fetch!(@setups, word)}
  defp setup(_word), do: :error

  # Tagged detail decoding: an explicitly allowed nil is preserved; any other
  # malformed non-nil detail is an error (the caller answers :unavailable),
  # never dropped rows or a substituted nil.
  defp detail(_reason, detail) when is_nil(detail), do: {:ok, nil}

  defp detail(:conversation_ambiguous, %{"count" => count, "matches" => matches} = detail)
       when is_integer(count) and count > 0 and is_list(matches) and length(matches) in 1..5 and
              map_size(detail) == 2 do
    if valid_matches?(matches) do
      {:ok, %{count: count, matches: Enum.map(matches, fn row -> {row["id"], row["title"]} end)}}
    else
      :error
    end
  end

  defp detail(:conversation_busy, %{"why" => why} = detail)
       when is_map_key(@busy_whys, why) and map_size(detail) == 1,
       do: {:ok, %{why: Map.fetch!(@busy_whys, why)}}

  defp detail(:effort_conflict, %{"effort" => effort} = detail)
       when map_size(detail) == 1 and
              (is_nil(effort) or (is_binary(effort) and byte_size(effort) in 1..24)) do
    if is_nil(effort) or effort_key?(effort), do: {:ok, %{effort: effort}}, else: :error
  end

  defp detail(_reason, _detail), do: :error

  # The producer caps a title at 120 graphemes; ids and titles are bounded,
  # valid text, never truncated.
  defp valid_matches?(matches) do
    Enum.all?(matches, fn
      %{"id" => id, "title" => title} = row ->
        map_size(row) == 2 and valid_ref?(id) and valid_title?(title)

      _row ->
        false
    end)
  end

  defp valid_ref?(value),
    do:
      is_binary(value) and byte_size(value) in 1..64 and String.valid?(value) and
        control_free?(value)

  defp valid_title?(value),
    do:
      is_binary(value) and String.valid?(value) and String.length(value) in 1..120 and
        byte_size(value) <= 4_096 and control_free?(value)

  defp effort_key?(value), do: Regex.match?(~r/\A[a-z0-9][a-z0-9_-]{0,23}\z/, value)

  defp control_free?(<<>>), do: true

  defp control_free?(<<point::utf8, _rest::binary>>)
       when point in 0x00..0x1F or point in 0x7F..0x9F,
       do: false

  defp control_free?(<<_point::utf8, rest::binary>>), do: control_free?(rest)
  defp control_free?(_other), do: false

  defp uuid?(value), do: is_binary(value) and value =~ @uuid

  defp message(type, nonce, scope, body) do
    %Message{
      version: 1,
      type: type,
      request_id: uuid(),
      nonce: nonce,
      scope: scope,
      sequence: nil,
      occurred_at: nil,
      body: body
    }
  end

  # The same v4 layout `UI.DataSource.Daemon` sends (`daemon.ex` `uuid/0`).
  defp uuid do
    <<a::32, b::16, _::4, c::12, _::2, d::14, e::48>> = :crypto.strong_rand_bytes(16)
    hex = Base.encode16(<<a::32, b::16, 4::4, c::12, 2::2, d::14, e::48>>, case: :lower)

    <<p1::binary-size(8), p2::binary-size(4), p3::binary-size(4), p4::binary-size(4),
      p5::binary-size(12)>> = hex

    Enum.join([p1, p2, p3, p4, p5], "-")
  end
end
