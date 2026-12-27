defmodule SwarmCode.Domain.MCP.Client do
  @moduledoc """
  One connection to an MCP server (JSON-RPC 2.0 over stdio or streamable HTTP).

  The handshake (`initialize` → `notifications/initialized` → `tools/list`)
  never blocks this process (pass74, spec 74 ARCHITECTURE-3): over stdio each
  step is a pending request answered in `reply_pending/3`, over HTTP the three
  steps run in one owned task whose result is adopted by generation. A
  `tools/call` that arrives meanwhile waits in `waiting` and goes out once the
  connection is ready. So a shutdown (Settings save, toggle, delete) is handled
  at once and `terminate/2` always reaps the server's process tree. The
  discovered tools land in the shared ETS table so every agent can call them.

  Steady-state `tools/call` requests may be concurrent: each one is registered in
  `pending` under its JSON-RPC id and answered through `GenServer.reply/2` when
  the matching id comes back (stdio) or when its `Task` finishes (HTTP), so a
  slow call never blocks a fast one. Replies are correlated by id only — a late
  answer for a request that already timed out is dropped, and no caller is ever
  replied to twice.

  Every in-flight call has an owner here (pass74, spec 74 ARCHITECTURE-18): its
  caller is monitored, and a caller that stops (a stopped run's operation) or a
  request that times out is cancelled with `notifications/cancelled`. An HTTP
  call's task is kept in `http_tasks`, so a reconnect, a failure, a disable or
  a delete stops it and answers its caller instead of leaving it running on
  the old session.

  Stdio servers are terminated as a process tree (`SwarmCode.Domain.OSProcess`), because
  `npx`/`uvx`/`sh -c` wrappers leave the real server as a grandchild.
  """
  use GenServer, restart: :transient
  require Logger

  alias SwarmCode.Domain.Engine.CrashReport
  alias SwarmCode.Domain.LLM.SSE
  alias SwarmCode.Domain.MCP
  alias SwarmCode.Domain.MCP.{LoginPath, Server, SSEFramer}
  alias SwarmCode.Domain.Tools.RunCommand

  @protocol_version "2025-06-18"
  # cli021 K7 (CLI patch): the CLI introduces itself with its own version.
  @client_info %{"name" => "ncode", "version" => "1.2.0"}
  @handshake_timeout 30_000
  # spec 60 T12: an HTTP body past this is refused; `tools/list` stops after this many pages.
  @max_http_body 16_000_000
  # spec 73 T14: a stdio line past this fails the transport, the way an HTTP
  # body past `@max_http_body` is refused — the bound is enforced while reading.
  @max_stdio_buffer 16_000_000
  @max_tool_pages 50
  @backoff [5_000, 15_000, 60_000]

  def start_link(%Server{} = server),
    do:
      GenServer.start_link(__MODULE__, server, name: MCP.via(server.id), hibernate_after: 15_000)

  def child_spec(%Server{} = server) do
    %{
      id: {__MODULE__, server.id},
      start: {__MODULE__, :start_link, [server]},
      restart: :transient,
      # pass74 (spec 74) ARCHITECTURE-3: the client never blocks now, so the
      # shutdown is handled at once; 10 s is only there so `OSProcess.kill_tree`
      # (TERM, then KILL, ~600 ms at worst) is never cut short by a `:kill`.
      shutdown: 10_000
    }
  end

  @doc "Connects, lists the tools and disconnects again — used by Settings → Test."
  @spec probe(Server.t()) :: {:ok, [map()]} | {:error, String.t()}
  def probe(%Server{} = server) do
    state = new_state(server)

    case open(state) do
      {:ok, state} ->
        # spec 60 T17: a raise inside the handshake used to skip `close/1` and
        # leak the stdio child tree.
        # spec 61 T4: `close/1` needs the state the handshake produced, not the
        # one it started from — the session to delete is only learned in there.
        {result, state} =
          try do
            case handshake(state) do
              {:ok, state} -> {{:ok, state.tools}, state}
              {:error, {:permanent, reason}, state} -> {{:error, reason}, state}
              {:error, reason, state} -> {{:error, safe(state, reason)}, state}
            end
          rescue
            e -> {{:error, safe(state, "malformed response: " <> Exception.message(e))}, state}
          catch
            kind, value ->
              close(state)
              :erlang.raise(kind, value, __STACKTRACE__)
          end

        close(state)
        result

      {:error, reason} ->
        {:error, safe(state, reason)}
    end
  end

  ## ------------------------------------------------------------------ server

  @impl true
  def init(%Server{} = server) do
    # Sakana task 10: without trapping exits a supervisor shutdown skips
    # `terminate/2`, so the subprocess tree was never reaped on stop/disable.
    Process.flag(:trap_exit, true)
    MCP.ensure_tables()
    send(self(), :connect)
    {:ok, new_state(server)}
  end

  defp new_state(server) do
    %{
      server: server,
      # Spec 33 §3: the configured values that must never come back out in an
      # error, a tool result, a status or a log.
      secrets: SwarmCode.Domain.LLM.HTTP.prepare_secrets(Server.secrets(server)),
      port: nil,
      # spec 73 T14: the bytes of an incomplete stdio line, newest part first,
      # joined only when a newline arrives — `buffer <> data` re-copied and
      # re-split the whole accumulation on every 64 KB port chunk.
      buffer: [],
      buffer_size: 0,
      next_id: 1,
      tools: [],
      # pass 77 D-FEAT-12: what the server's `initialize` result advertised
      # (`capabilities`), and its prompts (`prompts/list`, one page) when it
      # advertised `prompts`. Client capabilities stay `%{}`.
      capabilities: %{},
      prompts: [],
      session_id: nil,
      # spec 61 T3: the version the server negotiated in the initialize result.
      # MCP 2025-06-18 wants it back on every later HTTP request; `nil` until
      # the handshake is past its first step, so `initialize` itself is clean.
      protocol_version: nil,
      attempt: 0,
      # Failures in a row that waiting does not repair (`permanent?/1`).
      misses: 0,
      status: :connecting,
      # Sakana task 11: HTTP calls that arrive before a session exists wait
      # here while exactly one request establishes it, so two concurrent calls
      # cannot create (or pick) two different sessions.
      http_queue: :queue.new(),
      http_establishing?: false,
      http_stateless?: false,
      # spec 60 T11: bumped on every `:connect`; a settle from an older generation is ignored.
      http_gen: 0,
      # Spec 13 §11 A-9: JSON-RPC id => {caller, timeout timer} of the calls
      # that are in flight right now. Spec 51 §7.8: a health-check ping sits
      # here too, under `{:ping, timer}` — nobody is waiting for its answer.
      # User requests carry `{:call, admission_ref}`. Re-list and handshake
      # entries have no caller monitor; their timers remain internal.
      pending: %{},
      # A user call owns its lifetime before entering either queue. Internal
      # handshake/list/ping requests keep their separate pending entries.
      calls: %{},
      # pass74 (spec 74) ARCHITECTURE-18: JSON-RPC id => the HTTP round trip in
      # flight, `%{task, gen, mref, call, establishing?}` — its task, the
      # connection generation it went out on, the admission reference, and whether it is the one
      # request that establishes the session (Sakana task 11).
      http_tasks: %{},
      # The id of the one ping that may be in flight (spec 51 §7.8, R21).
      ping: nil,
      # spec 67 T8 (B11): the armed backoff `:connect`, so a reconnect that
      # overtakes it (Settings → Reconnect, a second failure) can cancel it.
      connect_timer: nil,
      # spec 67 T28 (G37): the server's own diagnostics — `notifications/message`
      # and, on stdio, whatever it wrote to stderr. Newest first, capped at
      # `@output_lines`; mirrored into the MCP output table so Settings can read
      # it without calling a client that is busy with a two-minute tool call.
      output: [],
      # pass74 (spec 74) ARCHITECTURE-3: the handshake in flight, or nil —
      # `%{gen, timer, task, then}`: the connection generation it belongs to,
      # its deadline timer, the HTTP task (nil on stdio) and what to do when
      # it succeeds (`{:retry_call, …}` after an expired HTTP session).
      handshake: nil,
      # pass74 (spec 74) ARCHITECTURE-3: the calls that arrived while a
      # handshake ran, admission references, oldest first.
      waiting: :queue.new()
    }
  end

  # spec 67 T28 (G37): a 20-line ring buffer is what a diagnostic is worth — it
  # is the last thing the server said before it broke, not a log file.
  @output_lines 20

  defp push_output(state, line) when is_binary(line) do
    line = state |> safe(line) |> String.trim_trailing() |> String.slice(0, 2_000)

    if line == "" do
      state
    else
      output = Enum.take([line | state.output], @output_lines)
      MCP.put_output(state.server.id, output)
      %{state | output: output}
    end
  end

  defp push_output(state, _other), do: state

  @impl true
  def handle_info(:connect, state) do
    # spec 36 §A3: every caller waiting on the connection we are about to drop
    # is answered here, first. Otherwise their `{:request_timeout, id}` timers
    # outlive the reconnect and, ~120 s later, tear down the *new* connection.
    # spec 60 T11: queued HTTP callers are answered too, and the generation moves on.
    # spec 67 T8 (B11): the backoff's own `:connect` goes first — a manual
    # reconnect during the backoff used to succeed and be torn down by it
    # seconds later, re-handshaking a healthy connection.
    # A reconnect settles the old handshake's callers too; they cannot
    # become new work on the replacement connection.
    # pass74 (spec 74) ARCHITECTURE-18: the HTTP round trips of the old
    # connection are stopped and answered, not left running on its session.
    state =
      state
      |> cancel_connect_timer()
      |> cancel_handshake()
      |> fail_calls("reconnecting")
      |> fail_pending("reconnecting")
      |> fail_http_tasks("reconnecting")
      |> fail_http_queue("reconnecting")
      |> close()
      |> Map.update!(:http_gen, &(&1 + 1))

    MCP.put_status(state.server.id, :connecting)
    {:noreply, connect_when_path_known(%{state | status: :connecting})}
  end

  # pass74 (spec 74) UX-10: the login PATH became known; the connect that
  # waited for it goes ahead (the calls in `waiting` keep waiting).
  def handle_info({:login_path_ready, gen}, %{http_gen: gen, port: nil, handshake: %{}} = state),
    do: {:noreply, state |> cancel_handshake() |> connect()}

  def handle_info({:login_path_ready, _gen}, state), do: {:noreply, state}

  # pass74 (spec 74) ARCHITECTURE-3: the HTTP handshake task finished. Only the
  # task of the handshake in flight is adopted; any other `{ref, _}` is stale.
  def handle_info({ref, result}, %{handshake: %{task: %Task{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, adopt_http_handshake(state, result)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{handshake: %{task: %Task{ref: ref}}} = state
      ) do
    {:noreply, handshake_failed(state, "handshake crashed: " <> inspect(reason))}
  end

  # pass74 (spec 74) ARCHITECTURE-18: an HTTP round trip finished. Only the
  # task still registered under its id is read; a late answer of a task that
  # was stopped (reconnect, failure, a caller that went away) is dropped.
  def handle_info({ref, {:mcp_http, id, result, session_id, outcome}}, state)
      when is_reference(ref) do
    case Map.pop(state.http_tasks, id) do
      {%{task: %Task{ref: ^ref}} = entry, tasks} ->
        Process.demonitor(ref, [:flush])

        {:noreply,
         settle_http(%{state | http_tasks: tasks}, id, entry, result, session_id, outcome)}

      _stale ->
        {:noreply, state}
    end
  end

  # pass74 (spec 74) ARCHITECTURE-18: a monitored process went down — a caller
  # whose call is still in flight (it is cancelled at the server) or an HTTP
  # round-trip task that crashed (its caller is answered).
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    {:noreply, down(state, ref, reason)}
  end

  def handle_info({:call_deadline, ref}, state) do
    {:noreply, abandon_call(state, ref, {:error, "timed out waiting for a response"})}
  end

  # pass74 (spec 74) ARCHITECTURE-3: the handshake of this generation took too
  # long (a server that never answers `initialize`).
  def handle_info({:handshake_timeout, gen}, %{handshake: %{gen: gen}} = state),
    do: {:noreply, handshake_failed(state, "timed out waiting for a response")}

  def handle_info({:handshake_timeout, _gen}, state), do: {:noreply, state}

  # The stdio process died while we were idle.
  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    reason = "process exited with status #{code}"
    state = fail_pending(%{state | port: nil}, reason)
    {:noreply, fail(state, reason)}
  end

  # Spec 13 §11 A-9: every answer of an in-flight `tools/call` arrives here.
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    case stdio_lines(state, data) do
      {:ok, messages, state} ->
        {:noreply, Enum.reduce(messages, state, &handle_line/2)}

      # spec 73 T14: one line over the cap is a broken server, not a big result.
      {:error, reason, state} ->
        state = fail_pending(state, reason)
        {:noreply, fail(state, reason)}
    end
  end

  # Sakana task 9: a stdio child that never answers used to leave the client
  # `:ready` for ever — the caller got its timeout and the wedged subprocess
  # kept the connection "healthy". The caller still gets the exact timeout, then
  # the transport fails, the subprocess tree is reaped and the backoff reconnects.
  def handle_info({:request_timeout, id}, state) do
    # spec 36 §A3: `Process.cancel_timer/1` cannot recall a message that is
    # already in the mailbox, so a late reply — or a reconnect that failed the
    # request first — leaves a timeout for an id nobody waits on. Acting on it
    # would kill a healthy connection.
    if Map.has_key?(state.pending, id) do
      reason = "timed out waiting for a response"
      # pass74 (spec 74) ARCHITECTURE-18: MCP 2025-06-18 — a sender that stops
      # waiting SHOULD say so, so the server can stop the work.
      state = state |> reply_pending(id, {:error, reason}) |> cancel_at_server(id, "timed out")

      case state.server.transport do
        # Spec 51 §7.8 (R21): one slow-but-healthy tool used to answer "timed
        # out" to EVERY pending caller, kill the server tree, forget its tools
        # and back off 5/15/60 s. The caller that waited is answered — as HTTP
        # always did — and the transport is asked whether it is still there.
        "stdio" -> {:noreply, send_ping(state)}
        _other -> {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  # The server never answered the ping either: it is wedged, so this is the old
  # behaviour — every caller gets its error and the subprocess tree is reaped.
  def handle_info({:ping_timeout, id}, state) do
    if Map.has_key?(state.pending, id) do
      reason = "the server stopped responding"
      state = fail_pending(state, reason)
      {:noreply, fail(state, reason)}
    else
      {:noreply, state}
    end
  end

  # spec 62 T1: the owner switched a tool on or off. The cached row is the one a
  # reconnect republishes from, so it has to learn the new set without a restart.
  def handle_info({:tools_toggled, disabled}, state) when is_list(disabled),
    do: {:noreply, switched(state, disabled)}

  def handle_info(_msg, state), do: {:noreply, state}

  ## ----------------------------------------------- notifications (spec 67 T28)

  # spec 67 T28 (G37): every JSON-RPC message without an integer `id` used to be
  # dropped on the floor, so a server's own log lines, its warnings and the
  # `tools/list_changed` that says its catalogue moved reached nobody. A line
  # that is not JSON at all is the stdio child's stderr (`:stderr_to_stdout`).
  defp handle_line(line, state) do
    case Jason.decode(line) do
      {:ok, %{} = json} -> dispatch(state, json)
      {:ok, _other} -> state
      _error -> push_output(state, line)
    end
  end

  # spec 73 T78: a message carrying both `id` and `method` is a request *from*
  # the server (`ping`, which an MCP server may send without any capability
  # negotiation). It used to match the reply clause when its id collided with
  # a pending call — answering that caller "unexpected response" — and was
  # never answered otherwise. It is answered first, so it can never be a reply.
  defp dispatch(state, %{"id" => id, "method" => method}) when not is_nil(id),
    do: server_request(state, id, method)

  defp dispatch(state, %{"id" => id} = json) when is_integer(id),
    do: reply_pending(state, id, json)

  defp dispatch(state, %{"method" => method} = json),
    do: notification(state, method, json["params"] || %{})

  defp dispatch(state, _other), do: state

  defp server_request(state, id, "ping"),
    do: send_json(state, %{"jsonrpc" => "2.0", "id" => id, "result" => %{}})

  defp server_request(state, id, method) do
    name = if is_binary(method), do: method, else: inspect(method)

    send_json(state, %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => -32601, "message" => "method not found: " <> name}
    })
  end

  defp send_json(%{port: nil} = state, _message), do: state

  defp send_json(state, message) do
    Port.command(state.port, Jason.encode!(message) <> "\n")
    state
  end

  @doc false
  def log_line(%{"level" => level, "data" => data}) when is_binary(level),
    do: "[" <> level <> "] " <> log_data(data)

  def log_line(params), do: log_data(params)

  defp log_data(data) when is_binary(data), do: data
  defp log_data(%{"message" => message}) when is_binary(message), do: message
  defp log_data(data), do: Jason.encode!(data)

  defp notification(state, "notifications/message", params) do
    line = log_line(params)
    Logger.info("swarm_code mcp #{state.server.name}: " <> safe(state, line))
    push_output(state, line)
  end

  # The server republished its catalogue. spec 73 T15: `tools/list` used to be
  # re-issued in place, blocking on the port from inside `handle_info` — and
  # `await_stdio/3` dropped every reply whose id was not the one it waited
  # for, so a worker's in-flight `tools/call` answer that landed during the
  # re-list was lost and that worker waited its full timeout. The re-list now
  # rides the pending map like a tool call, page by page, and finishes in
  # `reply_pending/3`; nothing blocks while calls are in flight. Only stdio
  # reaches here (`handle_line/2` and `await_stdio/3` read the port).
  defp notification(
         %{status: :ready, server: %Server{transport: "stdio"}} = state,
         "notifications/tools/list_changed",
         _params
       ) do
    list_tools_async(state, nil, [], MapSet.new(), 1)
  end

  # pass 77 D-FEAT-12: the same for the prompt catalogue (stdio only, like tools).
  defp notification(
         %{status: :ready, server: %Server{transport: "stdio"}} = state,
         "notifications/prompts/list_changed",
         _params
       ) do
    if prompts?(state),
      do: start_request(state, {:list_prompts, nil}, "prompts/list", %{}, @handshake_timeout),
      else: state
  end

  defp notification(state, _method, _params), do: state

  # spec 73 T15: one `tools/list` page as a pending request; the accumulator
  # rides in the pending entry and `list_tools_page/3` resumes from there.
  defp list_tools_async(state, cursor, acc, seen, pages) do
    params = if cursor, do: %{"cursor" => cursor}, else: %{}

    start_request(
      state,
      {:list_tools, {acc, seen, pages}},
      "tools/list",
      params,
      @handshake_timeout
    )
  end

  defp list_tools_page(state, {acc, seen, pages}, {:ok, result}) do
    case next_tools_page(state, result, acc, seen, pages) do
      {:done, tools} -> publish_tools(state, tools)
      {:more, next, acc, seen, pages} -> list_tools_async(state, next, acc, seen, pages)
    end
  end

  defp list_tools_page(state, _ctx, {:error, reason}),
    do: push_output(state, "tools/list_changed failed: " <> to_string(reason))

  defp publish_tools(state, tools) do
    state = put_tools(%{state | tools: tools})
    MCP.broadcast()
    push_output(state, "tools/list_changed: #{length(tools)} tools")
  rescue
    # pass74 (spec 74) BUGS-24: see `handle_info(:connect, …)`.
    e -> fail(state, "malformed response: " <> Exception.message(e))
  end

  defp rpc_reply(state, %{"result" => result}, method), do: method_result(method, state, result)
  defp rpc_reply(state, %{"error" => err}, _method), do: {:error, rpc_error(state, err)}
  defp rpc_reply(_state, _other, _method), do: {:error, "unexpected response"}

  # pass 77 D-FEAT-12: a `tools/call` result is shaped into text and images;
  # any other method (`prompts/get`) hands its result map back, redacted.
  defp method_result("tools/call", state, result), do: tool_result(state, result)

  defp method_result(_method, state, result) when is_map(result),
    do: {:ok, redact_deep(state, result)}

  defp method_result(_method, _state, _other), do: {:error, "unexpected response"}

  defp redact_deep(state, value), do: map_texts(value, &safe(state, &1))

  # Every string of a JSON value, but the keys of its objects.
  defp map_texts(value, fun) when is_binary(value), do: fun.(value)
  defp map_texts(value, fun) when is_list(value), do: Enum.map(value, &map_texts(&1, fun))

  defp map_texts(value, fun) when is_map(value),
    do: Map.new(value, fn {key, item} -> {key, map_texts(item, fun)} end)

  defp map_texts(value, _fun), do: value

  @impl true
  def handle_call(:status, _from, state), do: {:reply, state.status, state}

  def handle_call(:tools, _from, state), do: {:reply, state.tools, state}

  def handle_call(:prompts, _from, state), do: {:reply, state.prompts, state}

  # Spec 13 §11 A-9: a tool call used to hold this GenServer for up to two
  # minutes, so a second concurrent call died on the client-side call timeout
  # with a misleading "MCP server is not connected". The request is now in
  # flight while the process keeps answering; the answer comes back through
  # `GenServer.reply/2`.
  def handle_call({:call_tool, tool_name, args, timeout}, from, state) do
    params = %{"name" => tool_name, "arguments" => args || %{}}
    admit_request(state, from, "tools/call", params, timeout)
  end

  # pass 77 D-FEAT-12: `prompts/get` goes through the same admission pipeline.
  def handle_call({:get_prompt, name, args, timeout}, from, state) do
    params = %{"name" => name, "arguments" => args || %{}}
    admit_request(state, from, "prompts/get", params, timeout)
  end

  defp admit_request(state, from, method, params, timeout) do
    if state.handshake == nil and state.status != :ready do
      {:reply, {:error, "MCP server #{state.server.name} is not connected"}, state}
    else
      call = admit_call(from, method, params, timeout, System.monotonic_time(:millisecond))
      state = %{state | calls: Map.put(state.calls, call.ref, call)}

      state =
        if state.handshake,
          do: %{state | waiting: :queue.in(call.ref, state.waiting)},
          else: start_call(state, call.ref)

      {:noreply, state}
    end
  end

  defp admit_call({pid, _tag} = from, method, params, timeout, now) do
    ref = make_ref()

    %{
      ref: ref,
      from: from,
      pid: pid,
      mref: monitor_caller(from),
      timer: Process.send_after(self(), {:call_deadline, ref}, timeout),
      deadline_ms: now + timeout,
      method: method,
      params: params,
      retry?: true
    }
  end

  defp remaining_ms(call, now), do: max(call.deadline_ms - now, 0)

  defp live_call(state, ref) do
    case Map.fetch(state.calls, ref) do
      :error ->
        {:gone, state}

      {:ok, call} ->
        cond do
          not Process.alive?(call.pid) ->
            {:gone, abandon_call(state, ref, :no_reply)}

          remaining_ms(call, System.monotonic_time(:millisecond)) == 0 ->
            {:gone, abandon_call(state, ref, {:error, "timed out waiting for a response"})}

          true ->
            {:ok, call}
        end
    end
  end

  # Asked wherever a request is about to be sent, not once as it arrives: a call can wait in a
  # queue or for a new session, and an agent keeps the tools it was started with.
  defp call_to_send(state, ref) do
    state = switched(state, newest_switches())

    with {:ok, call} <- live_call(state, ref) do
      if switched_off?(state, call),
        do: {:gone, finish_call(state, ref, {:error, "this tool was switched off"})},
        else: {:ok, call, state}
    end
  end

  # What was switched while this process was busy waits in the mailbox behind the work at hand.
  # The last message has the switches as they are now; nil when there is none.
  defp newest_switches(newest \\ nil) do
    receive do
      {:tools_toggled, disabled} when is_list(disabled) -> newest_switches(disabled)
    after
      0 -> newest
    end
  end

  defp switched(state, nil), do: state

  defp switched(state, disabled),
    do: %{state | server: %{state.server | disabled_tools: disabled}}

  defp switched_off?(state, %{method: "tools/call", params: %{"name" => name}}),
    do: name in (state.server.disabled_tools || [])

  defp switched_off?(_state, _call), do: false

  defp start_call(state, ref) do
    case call_to_send(state, ref) do
      {:gone, state} ->
        state

      {:ok, call, state} ->
        case state.server.transport do
          "stdio" ->
            if state.port == nil do
              finish_call(state, ref, {:error, "not connected"})
            else
              id = state.next_id
              message = Jason.encode!(request_message(id, call.method, call.params)) <> "\n"

              case live_call(state, ref) do
                {:gone, state} ->
                  state

                {:ok, _call} ->
                  Port.command(state.port, message)
                  %{state | next_id: id + 1, pending: Map.put(state.pending, id, {:call, ref})}
              end
            end

          "http" ->
            cond do
              state.session_id != nil or state.http_stateless? ->
                dispatch_http(state, ref)

              state.http_establishing? ->
                %{state | http_queue: :queue.in(ref, state.http_queue)}

              true ->
                dispatch_http(state, ref)
            end
        end
    end
  end

  # Pop ownership before any effects or reply. Every later deadline, DOWN or
  # transport result for this identity is then a no-op.
  defp finish_call(state, ref, result) do
    case Map.pop(state.calls, ref) do
      {nil, _calls} ->
        state

      {call, calls} ->
        state = %{state | calls: calls}
        cancel_timer(call.timer)
        demonitor(call.mref)

        state = %{
          state
          | waiting: :queue.filter(&(&1 != ref), state.waiting),
            http_queue: :queue.filter(&(&1 != ref), state.http_queue)
        }

        state =
          case state.handshake do
            %{then: {:retry_call, ^ref, _error}} = hs ->
              %{state | handshake: %{hs | then: nil}}

            _ ->
              state
          end

        cancellation =
          if result == {:error, "timed out waiting for a response"},
            do: "timed out",
            else: "caller stopped"

        state =
          Enum.reduce(state.pending, state, fn
            {id, {:call, ^ref}}, state ->
              state = %{state | pending: Map.delete(state.pending, id)}
              cancel_at_server(state, id, cancellation)

            _, state ->
              state
          end)

        state =
          Enum.reduce(state.http_tasks, state, fn
            {id, %{call: ^ref, task: task}}, state ->
              stop_task(task)
              state = %{state | http_tasks: Map.delete(state.http_tasks, id)}
              cancel_at_server(state, id, cancellation)

            _, state ->
              state
          end)

        if result != :no_reply and Process.alive?(call.pid),
          do: GenServer.reply(call.from, result)

        state
    end
  end

  defp abandon_call(state, ref, result) do
    establishing =
      Enum.find_value(state.http_tasks, fn
        {_id, %{call: ^ref, establishing?: true} = entry} -> entry
        _ -> nil
      end)

    active_stdio? = Enum.any?(state.pending, &match?({_id, {:call, ^ref}}, &1))
    state = finish_call(state, ref, result)

    cond do
      establishing -> http_settled(state, establishing.gen, nil, {:call_error, "caller stopped"})
      active_stdio? and result != :no_reply -> send_ping(state)
      true -> state
    end
  end

  defp fail_calls(state, reason) do
    Enum.reduce(Map.keys(state.calls), state, &finish_call(&2, &1, {:error, reason}))
  end

  # One in-flight `tools/call`. stdio keeps the port in this process (only the
  # owner may read it) and matches the JSON-RPC id when the line arrives; HTTP
  # does its round trip in a Task.
  defp start_request(
         %{server: %Server{transport: "stdio"}} = state,
         from,
         method,
         params,
         timeout
       ) do
    id = state.next_id
    state = %{state | next_id: id + 1}

    if state.port == nil do
      answer(state, from, {:error, "not connected"})
    else
      Port.command(
        state.port,
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
          "\n"
      )

      timer = Process.send_after(self(), {:request_timeout, id}, timeout)
      %{state | pending: Map.put(state.pending, id, {from, timer, monitor_caller(from)})}
    end
  end

  # spec 61 T1: `retry?` is false for the one retry a re-handshake allows itself,
  # so a server that 404s for ever cannot loop through initialize.
  # pass74 (spec 74) ARCHITECTURE-18: the round trip is an owned task kept in
  # `http_tasks` under its JSON-RPC id, and its caller is monitored. The task
  # only returns its outcome; this process answers the caller and settles the
  # connection (`settle_http/6`), so a stopped task never answers anyone and a
  # caller is answered exactly once.
  defp dispatch_http(state, ref) do
    case call_to_send(state, ref) do
      {:gone, state} -> state
      {:ok, call, state} -> dispatch_live_http(state, call)
    end
  end

  defp dispatch_live_http(state, call) do
    id = state.next_id
    establishing? = state.session_id == nil and not state.http_stateless?

    state = %{
      state
      | next_id: id + 1,
        http_establishing?: state.http_establishing? or establishing?
    }

    # spec 73 T81: only what the round trip reads — `send_message/4`,
    # `base_headers/1`, `remember_session/2`, `safe/2` and `learned/2` — is
    # copied into the task; the tool catalogue and the output ring stay here.
    snapshot =
      Map.take(state, [:server, :secrets, :session_id, :protocol_version, :http_stateless?])

    task =
      Task.Supervisor.async_nolink(SwarmCode.Domain.TaskSupervisor, fn ->
        timeout = remaining_ms(call, System.monotonic_time(:millisecond))

        if Process.alive?(call.pid) and timeout > 0 do
          http_round_trip(snapshot, id, call.method, call.params, timeout, call.retry?)
        else
          {:mcp_http, id, {:error, "timed out waiting for a response"}, nil,
           {:timeout, "timed out waiting for a response"}}
        end
      end)

    entry = %{
      task: task,
      gen: state.http_gen,
      call: call.ref,
      establishing?: establishing?,
      # pass74 (spec 74) EFFICIENCY-56: the session this call went out with.
      session: state.session_id
    }

    %{state | http_tasks: Map.put(state.http_tasks, id, entry)}
  end

  # Runs in the round-trip task: `{:mcp_http, id, result, learned session, outcome}`.
  defp http_round_trip(snapshot, id, method, params, timeout, retry?) do
    # spec 67 T8 (B12): the settle reports only a session this call *learned*.
    # Echoing the snapshot's own id back was read, once a concurrent call had
    # re-established the session, as "conflicting mcp-session-id" — and that
    # failed a connection that was fine.
    had = snapshot.session_id

    # spec 60 T11: a raise in here used to leave the caller waiting for its whole
    # timeout and `http_establishing?` true for ever.
    {result, session, outcome} =
      try do
        case send_message(snapshot, request_message(id, method, params), id, timeout) do
          {:ok, %{"result" => result}, new_state} ->
            {method_result(method, new_state, result), learned(had, new_state.session_id), :ok}

          {:ok, %{"error" => err}, new_state} ->
            {{:error, rpc_error(new_state, err)}, learned(had, new_state.session_id), :ok}

          {:ok, _other, new_state} ->
            {{:error, "unexpected response to #{method}"}, learned(had, new_state.session_id),
             :ok}

          {:error, reason, class, new_state} ->
            class = if class == :session_expired and not retry?, do: :call_error, else: class
            {{:error, reason}, learned(had, new_state.session_id), {class, reason}}
        end
      rescue
        e ->
          {{:error, safe(snapshot, "malformed response: " <> Exception.message(e))}, nil,
           {:malformed, Exception.message(e)}}
      end

    {:mcp_http, id, result, session, outcome}
  end

  defp settle_http(state, id, entry, result, session_id, outcome) do
    %{gen: gen, call: ref} = entry

    case outcome do
      # The caller is not answered yet: the client re-handshakes and calls again.
      {:session_expired, _reason} ->
        case live_call(state, ref) do
          {:gone, state} ->
            http_settled(state, gen, nil, {:call_error, "caller stopped"})

          {:ok, call} ->
            state = %{state | calls: Map.put(state.calls, ref, %{call | retry?: false})}
            http_session_expired(state, gen, ref, Map.get(entry, :session), result)
        end

      {:timeout, _reason} ->
        state
        |> finish_call(ref, {:error, "timed out waiting for a response"})
        |> cancel_at_server(id, "timed out")
        |> http_settled(gen, session_id, outcome)

      _settled ->
        state =
          case live_call(state, ref) do
            {:gone, state} -> state
            {:ok, _call} -> finish_call(state, ref, result)
          end

        http_settled(state, gen, session_id, outcome)
    end
  end

  # Sakana task 11: one HTTP round trip finished. The session it learned (if
  # any) is adopted before the queued calls go out, and only a *transport*
  # failure reconnects — application-level error text never does.
  # spec 60 T11: only a settle of the current generation is read; a conflicting
  # session answers the queued callers instead of dropping them; a malformed
  # reply never marks the server stateless.
  defp http_settled(%{http_gen: gen} = state, gen, session_id, outcome) do
    case merge_session(state, session_id) do
      {:error, reason} ->
        fail(fail_http_queue(%{state | http_establishing?: false}, reason), reason)

      {:ok, state} ->
        state = %{state | http_establishing?: false}

        state =
          if is_nil(state.session_id) and is_nil(session_id) and outcome == :ok,
            do: %{state | http_stateless?: true},
            else: state

        case outcome do
          {:transport_error, reason} ->
            fail(fail_http_queue(state, reason), reason)

          # spec 61 T1: a revoked token is not fixed by waiting — the tools go,
          # the status says why, and nothing reconnects until Settings asks.
          {:permanent, reason} ->
            fail(fail_http_queue(state, reason), reason, permanent: true)

          # spec 61 T1: one refused call (429, 5xx, a client-side timeout) is the
          # caller's problem, not the connection's: it keeps its status and tools.
          _ok_or_call_error_or_malformed ->
            drain_http_queue(state)
        end
    end
  end

  # spec 60 T11: a settle from before the last reconnect.
  defp http_settled(state, _gen, _session, _outcome), do: state

  # spec 61 T1: the server forgot our session (404/410). Re-initialize right
  # away — no backoff, no forgotten tools — and give the call one more try.
  # pass74 (spec 74) ARCHITECTURE-3: the re-handshake is the async one; a
  # call that saw the 404 while it runs waits for it (one re-handshake however
  # many calls saw the expired session) and is retried once, without retry.
  defp http_session_expired(%{http_gen: gen, handshake: %{}} = state, gen, ref, _used, _error) do
    %{state | waiting: :queue.in(ref, state.waiting)}
  end

  # pass74 (spec 74) EFFICIENCY-56: the call went out on a session that has
  # already been replaced — a sibling saw the 404 first and its re-handshake
  # finished before this settle arrived. Five concurrent calls after an expiry
  # used to run five handshakes back to back and abandon four sessions; this
  # one only goes out again, on the new session, without a further retry.
  defp http_session_expired(
         %{http_gen: gen, session_id: current} = state,
         gen,
         ref,
         used,
         _error
       )
       when is_binary(current) and current != used do
    dispatch_http(state, ref)
  end

  defp http_session_expired(%{http_gen: gen} = state, gen, ref, _used, error) do
    state = %{
      state
      | http_establishing?: false,
        session_id: nil,
        protocol_version: nil,
        http_stateless?: false
    }

    begin_handshake(state, {:retry_call, ref, error})
  end

  # A reconnect overtook the retry: the caller gets the error it already had.
  defp http_session_expired(state, _gen, ref, _used, error),
    do: finish_call(state, ref, error)

  ## -------------------------------- caller monitors (pass74 ARCHITECTURE-18)

  # A `GenServer.call` caller is monitored while its request is in flight; a
  # re-list page or a handshake step has no caller.
  defp monitor_caller({pid, _tag}) when is_pid(pid), do: Process.monitor(pid)
  defp monitor_caller(_internal), do: nil

  defp demonitor(nil), do: :ok
  defp demonitor(ref), do: Process.demonitor(ref, [:flush])

  defp down(state, ref, reason) do
    case Enum.find(state.calls, fn {_id, call} -> call.mref == ref end) do
      {id, _call} -> abandon_call(state, id, :no_reply)
      nil -> http_down(state, ref, reason)
    end
  end

  defp http_down(state, ref, reason) do
    found =
      Enum.find_value(state.http_tasks, fn
        {id, %{task: %Task{ref: ^ref}} = entry} -> {:task, id, entry}
        _other -> nil
      end)

    case found do
      # The round-trip task crashed without an outcome (an exit or a throw the
      # `rescue` does not see): the caller is answered, the queue moves on.
      {:task, id, entry} ->
        message = safe(state, "request failed: " <> inspect(reason))
        state = %{state | http_tasks: Map.delete(state.http_tasks, id)}
        settle_http(state, id, entry, {:error, message}, nil, {:malformed, message})

      nil ->
        state
    end
  end

  # `notifications/cancelled` for a request nobody waits on any more. Stdio
  # writes it to the port; HTTP posts it from an owned, bounded task (like the
  # session DELETE), so this process never waits on the network.
  defp cancel_at_server(state, id, reason) do
    message = %{
      "jsonrpc" => "2.0",
      "method" => "notifications/cancelled",
      "params" => %{"requestId" => id, "reason" => reason}
    }

    case state.server.transport do
      "http" -> post_notification(state, message)
      _stdio -> send_json(state, message)
    end
  end

  defp post_notification(%{server: server} = state, message) do
    headers = base_headers(state)

    Task.Supervisor.start_child(SwarmCode.Domain.TaskSupervisor, fn ->
      try do
        Req.post(SwarmCode.Domain.LLM.HTTP.request(server.url),
          json: message,
          headers: headers,
          retry: false,
          receive_timeout: 2_000,
          decode_body: false,
          into: mcp_collector(nil)
        )
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    end)

    state
  catch
    # the task supervisor is already down (application shutdown)
    _, _ -> state
  end

  # Stops every HTTP round trip in flight and answers its caller once.
  defp fail_http_tasks(%{http_tasks: tasks} = state, _reason) when map_size(tasks) == 0,
    do: state

  defp fail_http_tasks(state, reason) do
    state =
      Enum.reduce(state.http_tasks, state, fn {_id, %{call: ref}}, state ->
        finish_call(state, ref, {:error, reason})
      end)

    %{state | http_tasks: %{}, http_establishing?: false}
  end

  # spec 67 T8 (B12): `nil` unless the round trip changed the id it went out
  # with — `merge_session(state, nil)` is the no-op, so a call that started
  # under a since-retired session settles without a word about it.
  defp learned(had, had), do: nil
  defp learned(_had, new), do: new

  # The response carried a session id: adopt it, unless the server contradicts
  # one we already have — that is a protocol failure, not a silent overwrite.
  defp merge_session(state, nil), do: {:ok, state}

  defp merge_session(%{session_id: nil} = state, id) when is_binary(id),
    do: {:ok, %{state | session_id: id}}

  defp merge_session(%{session_id: same} = state, same), do: {:ok, state}

  defp merge_session(_state, _other), do: {:error, "conflicting mcp-session-id"}

  defp drain_http_queue(%{http_establishing?: true} = state), do: state

  defp drain_http_queue(state) do
    case :queue.out(state.http_queue) do
      {{:value, ref}, rest} ->
        state = %{state | http_queue: rest}
        state = start_call(state, ref)
        drain_http_queue(state)

      {:empty, _rest} ->
        state
    end
  end

  defp fail_http_queue(state, reason) do
    state =
      Enum.reduce(:queue.to_list(state.http_queue), state, &finish_call(&2, &1, {:error, reason}))

    %{state | http_queue: :queue.new()}
  end

  defp request_message(id, method, params),
    do: %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

  # Spec 51 §7.8 (R21): a JSON-RPC `ping` the client sent itself after a request
  # timeout. Any answer at all — a result or a `method not found` error — proves
  # the transport is alive; the reply itself is thrown away. One at a time, and
  # never when there is no port to write to. The 10 s wait is overridable the
  # same way `@backoff` is, so a test does not have to sit through it.
  @ping_timeout 10_000

  defp ping_timeout, do: Application.get_env(:swarm_code_daemon, :mcp_ping_timeout, @ping_timeout)

  defp send_ping(%{ping: ping} = state) when ping != nil, do: state

  defp send_ping(%{port: nil} = state) do
    reason = "not connected"
    state |> fail_pending(reason) |> fail(reason)
  end

  defp send_ping(state) do
    id = state.next_id
    state = %{state | next_id: id + 1}

    Port.command(
      state.port,
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => "ping"}) <> "\n"
    )

    timer = Process.send_after(self(), {:ping_timeout, id}, ping_timeout())
    %{state | pending: Map.put(state.pending, id, {:ping, timer}), ping: id}
  end

  # `reply` is the decoded JSON-RPC message, or `{:error, reason}` from a
  # timeout or a failed transport. spec 73 T15: the entry may be a re-list
  # page (`{:list_tools, ctx}`) instead of a caller.
  defp reply_pending(state, id, reply) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        state

      {{:ping, timer}, pending} ->
        Process.cancel_timer(timer)
        %{state | pending: pending, ping: nil}

      {{:call, ref}, pending} ->
        state = %{state | pending: pending}

        case live_call(state, ref) do
          {:gone, state} -> state
          {:ok, call} -> finish_call(state, ref, read_reply(state, reply, call.method))
        end

      {{from, timer, mref}, pending} ->
        cancel_timer(timer)
        demonitor(mref)
        answer(%{state | pending: pending}, from, reply)
    end
  end

  # A handshake step has no timer of its own (the handshake has one).
  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref)

  # spec 73 T15: what a finished request does with its reply — a caller is
  # answered with the tool result, a re-list page is folded into the catalogue.
  defp answer(state, {:list_tools, ctx}, reply),
    do: list_tools_page(state, ctx, list_reply(state, reply))

  # pass74 (spec 74) ARCHITECTURE-3: one step of the stdio handshake answered.
  # pass74 (spec 74) BUGS-24: a raise here (a catalogue shape
  # `sanitize_tools/1` did not foresee) is a failed connection, not a crash.
  defp answer(state, {:handshake, step}, reply) do
    handshake_step(state, step, reply)
  rescue
    e -> handshake_failed(state, "malformed response: " <> Exception.message(e))
  end

  # pass 77 D-FEAT-12: the prompt catalogue was re-listed after
  # `notifications/prompts/list_changed`.
  defp answer(state, {:list_prompts, _ctx}, reply) do
    prompts = prompts_from(state, reply)
    state = %{state | prompts: prompts}
    MCP.put_prompts(state.server, prompts)
    MCP.broadcast()
    push_output(state, "prompts/list_changed: #{length(prompts)} prompts")
  end

  defp answer(state, from, reply) do
    GenServer.reply(from, call_reply(state, reply, "tools/call"))
    state
  end

  # A reply of a shape that nothing here expects is the error of its own call: this process has
  # the calls of other agents out, and they would end with it. It can be a mistake of ours as
  # well, so the log says what failed and where.
  defp read_reply(state, reply, method) do
    call_reply(state, reply, method)
  rescue
    e ->
      Logger.warning(
        "swarm_code mcp #{state.server.name}: a reply could not be read: " <>
          safe(state, CrashReport.format(:error, e, __STACKTRACE__))
      )

      {:error, safe(state, "malformed response: " <> Exception.message(e))}
  end

  defp call_reply(state, %{} = json, method), do: rpc_reply(state, json, method)
  defp call_reply(_state, {:error, _reason} = error, _method), do: error

  defp list_reply(_state, %{"result" => result}), do: {:ok, result}
  defp list_reply(state, %{"error" => err}), do: {:error, rpc_error(state, err)}
  defp list_reply(_state, {:error, _reason} = error), do: error
  defp list_reply(_state, _other), do: {:error, "unexpected response to tools/list"}

  defp fail_pending(state, reason) do
    state =
      Enum.reduce(state.pending, state, fn
        {_id, {:call, ref}}, state -> finish_call(state, ref, {:error, reason})
        _, state -> state
      end)

    Enum.each(state.pending, fn
      {_id, {:ping, timer}} ->
        Process.cancel_timer(timer)

      {_id, {{:list_tools, _ctx}, timer, _mref}} ->
        Process.cancel_timer(timer)

      {_id, {{:list_prompts, _ctx}, timer, _mref}} ->
        Process.cancel_timer(timer)

      # pass74 (spec 74) ARCHITECTURE-3: the handshake is failed by its owner.
      {_id, {{:handshake, _step}, _timer, _mref}} ->
        :ok

      {_id, {from, timer, mref}} ->
        Process.cancel_timer(timer)
        demonitor(mref)
        GenServer.reply(from, {:error, reason})
    end)

    %{state | pending: %{}, ping: nil}
  end

  @impl true
  def terminate(_reason, state) do
    # pass74 (spec 74) ARCHITECTURE-3: reached on every shutdown now — the
    # handshake task goes, the waiting callers are answered, and `close/1`
    # reaps the stdio process tree.
    # pass74 (spec 74) ARCHITECTURE-18: so do the calls in flight — the HTTP
    # round trips are stopped (not left running on the closed session) and
    # every caller gets the reason instead of an exit.
    reason = "MCP server #{state.server.name} stopped"

    state
    |> cancel_handshake()
    |> fail_calls(reason)
    |> fail_waiting(reason)
    |> fail_pending(reason)
    |> fail_http_tasks(reason)
    |> fail_http_queue(reason)
    |> close()

    MCP.forget(state.server.id)
    :ok
  end

  # spec 60 T13: a crash report prints the whole GenServer state — the configured
  # keys and headers live in `secrets`, so they never go into the log.
  @impl true
  def format_status(%{state: %{secrets: _} = state} = status),
    do: %{status | state: %{state | secrets: :redacted}}

  def format_status(status), do: status

  ## ------------------------------------ async handshake (pass74 ARCHITECTURE-3)

  # pass74 (spec 74) UX-10: a stdio command is looked up on the login PATH,
  # read once at boot. Until it is known the connect waits — as a handshake,
  # under its deadline, so tool calls queue and a shutdown is not held up.
  defp connect_when_path_known(%{server: %Server{transport: "stdio"}} = state) do
    case LoginPath.await(state.http_gen) do
      :ready ->
        connect(state)

      :later ->
        gen = state.http_gen
        timer = Process.send_after(self(), {:handshake_timeout, gen}, handshake_timeout())
        %{state | handshake: %{gen: gen, timer: timer, task: nil, then: nil}}
    end
  end

  defp connect_when_path_known(state), do: connect(state)

  defp connect(state) do
    case open(state) do
      {:ok, state} -> begin_handshake(state, nil)
      {:error, reason} -> fail(state, reason)
    end
  end

  defp handshake_timeout,
    do: Application.get_env(:swarm_code_daemon, :mcp_handshake_timeout, @handshake_timeout)

  defp init_params do
    %{
      "protocolVersion" => @protocol_version,
      "capabilities" => %{},
      "clientInfo" => @client_info
    }
  end

  # Stdio: `initialize` goes out as a pending request; its answer (and each
  # `tools/list` page after it) arrives through `reply_pending/3` like any
  # tool call, so nothing blocks. Each step gets the old 30 s bound.
  defp begin_handshake(%{server: %Server{transport: "stdio"}} = state, then) do
    state = %{state | handshake: %{gen: state.http_gen, timer: nil, task: nil, then: then}}
    handshake_request(state, :initialize, "initialize", init_params())
  end

  # HTTP: the three round trips run in one owned task (the blocking
  # `handshake/1` below, on a copy of what it reads); `handle_info({ref, _})`
  # adopts its result. Its deadline covers the three steps.
  defp begin_handshake(%{server: %Server{transport: "http"}} = state, then) do
    snapshot =
      Map.take(state, [
        :server,
        :secrets,
        :session_id,
        :protocol_version,
        :http_stateless?,
        :next_id,
        :tools,
        :capabilities,
        :prompts
      ])

    task =
      Task.Supervisor.async_nolink(SwarmCode.Domain.TaskSupervisor, fn ->
        try do
          handshake(%{snapshot | tools: []})
        rescue
          e -> {:error, "malformed response: " <> Exception.message(e), snapshot}
        end
      end)

    gen = state.http_gen
    timer = Process.send_after(self(), {:handshake_timeout, gen}, handshake_timeout() * 3)
    %{state | handshake: %{gen: gen, timer: timer, task: task, then: then}}
  end

  defp handshake_request(state, step, method, params) do
    id = state.next_id
    state = %{state | next_id: id + 1}

    if state.port == nil do
      handshake_failed(state, "not connected")
    else
      state = send_json(state, request_message(id, method, params))
      hs = state.handshake
      cancel_timer(hs.timer)
      timer = Process.send_after(self(), {:handshake_timeout, hs.gen}, handshake_timeout())

      %{
        state
        | pending: Map.put(state.pending, id, {{:handshake, step}, nil, nil}),
          handshake: %{hs | timer: timer}
      }
    end
  end

  defp handshake_step(state, :initialize, %{"result" => info}) do
    # spec 61 T3: from here on every request carries the negotiated version.
    state = %{
      state
      | protocol_version: negotiated_version(info),
        capabilities: capabilities(info)
    }

    state = notify(state, "notifications/initialized", %{})

    # RD-11: a prompts-only server (no `tools` capability) has no tool catalogue
    # to list; asking anyway answered "method not found" and failed the connection.
    if skip_tools?(state),
      do: handshake_request(%{state | tools: []}, :prompts, "prompts/list", %{}),
      else: handshake_request(state, {:tools, {[], MapSet.new(), 1}}, "tools/list", %{})
  end

  defp handshake_step(state, {:tools, {acc, seen, pages}}, %{"result" => result}) do
    case next_tools_page(state, result, acc, seen, pages) do
      {:done, tools} ->
        state = %{state | tools: tools}

        # pass 77 D-FEAT-12: a server that advertised `prompts` is asked for
        # them (one page); a failure there never fails the connection.
        if prompts?(state),
          do: handshake_request(state, :prompts, "prompts/list", %{}),
          else: handshake_done(state)

      {:more, next, acc, seen, pages} ->
        handshake_request(state, {:tools, {acc, seen, pages}}, "tools/list", %{"cursor" => next})
    end
  end

  defp handshake_step(state, :prompts, reply),
    do: handshake_done(%{state | prompts: prompts_from(state, reply)})

  defp handshake_step(state, step, reply),
    do: handshake_failed(state, handshake_error(state, step, reply))

  defp handshake_error(state, _step, %{"error" => err}), do: rpc_error(state, err)
  defp handshake_error(_state, _step, {:error, reason}), do: to_string(reason)
  defp handshake_error(_state, :initialize, _other), do: "unexpected response to initialize"
  defp handshake_error(_state, _step, _other), do: "unexpected response to tools/list"

  defp adopt_http_handshake(state, result) do
    {outcome, learned} =
      case result do
        {:ok, hs} -> {:ok, hs}
        {:error, reason, hs} -> {{:error, reason}, hs}
      end

    state = %{
      state
      | session_id: learned.session_id,
        protocol_version: learned.protocol_version,
        next_id: max(state.next_id, learned.next_id),
        tools: learned.tools,
        capabilities: learned.capabilities,
        prompts: learned.prompts
    }

    case outcome do
      :ok -> handshake_done(state)
      {:error, {:permanent, reason}} -> handshake_failed(state, reason, permanent: true)
      {:error, reason} -> handshake_failed(state, safe(state, reason))
    end
  rescue
    e -> handshake_failed(state, "malformed response: " <> Exception.message(e))
  end

  # The connection is ready: publish, answer the session-expired retry if
  # this was one, then send every call that waited.
  defp handshake_done(state) do
    then = state.handshake.then
    state = cancel_handshake(state)
    # A client that crashed came back with the row of its first start, and the switches of the
    # tools may have moved since.
    state = state |> switched(MCP.disabled_tools(state.server)) |> put_tools()
    MCP.put_prompts(state.server, state.prompts)
    MCP.put_status(state.server.id, :ready)
    state = %{state | status: :ready, attempt: 0, misses: 0}

    state =
      case then do
        {:retry_call, ref, _error} ->
          dispatch_http(state, ref)

        nil ->
          state
      end

    state |> drain_waiting() |> drain_http_queue()
  end

  # A tool that was switched while the rows were written can have one from before that.
  defp put_tools(state) do
    MCP.put_tools(state.server, state.tools)
    disabled = newest_switches()
    if disabled, do: MCP.switch_tools(state.server.id, disabled)
    switched(state, disabled)
  end

  defp handshake_failed(state, reason, opts \\ []) do
    state =
      case state.handshake do
        %{then: {:retry_call, ref, error}} -> finish_call(state, ref, error)
        _other -> state
      end

    state |> fail_http_queue(reason) |> fail(reason, opts)
  end

  # Drops the handshake in flight: its deadline, its HTTP task (stopped, and
  # any result it already sent flushed) and its pending stdio step.
  defp cancel_handshake(%{handshake: nil} = state), do: state

  defp cancel_handshake(%{handshake: hs} = state) do
    cancel_timer(hs.timer)
    if hs.task, do: stop_task(hs.task)

    pending =
      state.pending
      |> Enum.reject(fn {_id, entry} -> match?({{:handshake, _step}, _timer, _mref}, entry) end)
      |> Map.new()

    %{state | handshake: nil, pending: pending}
  end

  defp stop_task(%Task{ref: ref, pid: pid}) do
    Process.demonitor(ref, [:flush])
    Task.Supervisor.terminate_child(SwarmCode.Domain.TaskSupervisor, pid)
    :ok
  catch
    # the task supervisor is already down (application shutdown)
    _, _ -> :ok
  end

  defp drain_waiting(state) do
    case :queue.out(state.waiting) do
      {{:value, ref}, rest} ->
        state = %{state | waiting: rest}
        state = start_call(state, ref)
        drain_waiting(state)

      {:empty, _rest} ->
        state
    end
  end

  defp fail_waiting(state, reason) do
    state =
      Enum.reduce(:queue.to_list(state.waiting), state, &finish_call(&2, &1, {:error, reason}))

    %{state | waiting: :queue.new()}
  end

  ## --------------------------------------------------------------- handshake

  # The blocking form: Settings → Test (`probe/1`, in the caller's process)
  # and the HTTP handshake task. Never called inside this GenServer.
  defp handshake(state) do
    params = init_params()

    with {:ok, info, state} <- request(state, "initialize", params, @handshake_timeout),
         # spec 61 T3: from here on every HTTP request carries the negotiated version.
         state = %{
           state
           | protocol_version: negotiated_version(info),
             capabilities: capabilities(info)
         },
         # Its answer is not read: a list goes out next, with the same key.
         state <- notify(state, "notifications/initialized", %{}),
         {:ok, tools, state} <- initial_tools(state) do
      list_prompts(%{state | tools: tools})
    else
      {:error, reason, state} -> {:error, reason, state}
    end
  end

  # RD-11: the handshake follows what the server advertised. A server that offers
  # prompts and no tools is not asked for a tool catalogue; one that advertises
  # neither (an older or minimal server) keeps the long-standing `tools/list`.
  defp initial_tools(state) do
    if skip_tools?(state), do: {:ok, [], state}, else: list_tools(state, nil, [])
  end

  defp skip_tools?(state), do: prompts?(state) and not tools?(state)

  defp tools?(%{capabilities: %{"tools" => %{}}}), do: true
  defp tools?(_state), do: false

  # pass 77 D-FEAT-12: the blocking `prompts/list` of the HTTP handshake and the
  # probe. A server that fails it simply has no prompts. Only a refused key is told, and only
  # where no list of tools was asked for: with one, the server has just taken that key.
  defp list_prompts(state) do
    if prompts?(state) do
      case request(state, "prompts/list", %{}, @handshake_timeout) do
        {:ok, result, state} ->
          {:ok, %{state | prompts: prompts_from(state, %{"result" => result})}}

        {:error, reason, state} ->
          if match?({:permanent, _}, reason) and skip_tools?(state),
            do: {:error, reason, state},
            else: {:ok, %{state | prompts: []}}
      end
    else
      {:ok, %{state | prompts: []}}
    end
  end

  defp capabilities(%{"capabilities" => %{} = caps}), do: caps
  defp capabilities(_info), do: %{}

  defp prompts?(%{capabilities: %{"prompts" => %{}}}), do: true
  defp prompts?(_state), do: false

  @max_prompts 100
  @max_prompt_args 20

  # pass 77 D-FEAT-12: the prompt catalogue is the server's JSON, not a contract
  # (like `sanitize_tools/2`): one page, at most 100 prompts, each with a
  # non-empty name; names and descriptions are redacted and clipped.
  defp prompts_from(state, %{"result" => %{"prompts" => list}}) when is_list(list) do
    list
    |> Enum.flat_map(&sanitize_prompt(state, &1))
    |> Enum.take(@max_prompts)
  end

  defp prompts_from(_state, _reply), do: []

  defp sanitize_prompt(state, %{"name" => name} = prompt) when is_binary(name) and name != "" do
    args =
      case prompt["arguments"] do
        list when is_list(list) ->
          for %{"name" => arg} = a <- Enum.take(list, @max_prompt_args),
              is_binary(arg) and arg != "" do
            %{
              name: safe(state, arg),
              description: clipped(state, a["description"], 300),
              required: a["required"] == true
            }
          end

        _none ->
          []
      end

    [
      %{
        name: name,
        description: clipped(state, prompt["description"] || prompt["title"], 300),
        arguments: args
      }
    ]
  end

  defp sanitize_prompt(_state, _other), do: []

  defp clipped(state, text, max) when is_binary(text),
    do: state |> safe(text) |> String.slice(0, max)

  defp clipped(_state, _other, _max), do: nil

  # spec 61 T3: a server that answers without one gets the version we asked for.
  defp negotiated_version(%{"protocolVersion" => v}) when is_binary(v) and v != "", do: v
  defp negotiated_version(_info), do: @protocol_version

  # spec 60 T12: a repeated cursor or a run past @max_tool_pages keeps what it has.
  # The blocking form, used by the handshake (nothing else is in flight then).
  defp list_tools(state, cursor, acc, seen \\ MapSet.new(), pages \\ 1) do
    params = if cursor, do: %{"cursor" => cursor}, else: %{}

    case request(state, "tools/list", params, @handshake_timeout) do
      {:ok, result, state} ->
        case next_tools_page(state, result, acc, seen, pages) do
          {:done, tools} -> {:ok, tools, state}
          {:more, next, acc, seen, pages} -> list_tools(state, next, acc, seen, pages)
        end

      {:error, reason, state} ->
        {:error, reason, state}
    end
  end

  # spec 73 T15: one page of `tools/list`, shared by the handshake's blocking
  # walk and the re-list's pending-map walk.
  defp next_tools_page(state, %{"tools" => tools} = result, acc, seen, pages)
       when is_list(tools) do
    acc = acc ++ sanitize_tools(state, tools)

    case result["nextCursor"] do
      next when is_binary(next) and next != "" ->
        if MapSet.member?(seen, next) or pages >= @max_tool_pages do
          Logger.warning(
            "swarm_code mcp #{state.server.name}: tools/list cursor #{inspect(safe(state, next))} " <>
              "repeated or over #{@max_tool_pages} pages — keeping #{length(acc)} tools"
          )

          {:done, acc}
        else
          {:more, next, acc, MapSet.put(seen, next), pages + 1}
        end

      _ ->
        {:done, acc}
    end
  end

  defp next_tools_page(_state, _other, acc, _seen, _pages), do: {:done, acc}

  @doc """
  pass74 (spec 74) BUGS-24: the catalogue is the server's JSON, not a contract.
  Keeps only maps with a non-empty binary `name`; a non-map `annotations`
  (`"annotations": []` from PHP-style servers) becomes `%{}`, a non-map
  `inputSchema` is dropped (the default object schema applies), a non-binary `description`/`title` is dropped. Anything else is logged and left out.
  The configured secrets of the server are taken out of what is kept: a model reads it.
  """
  @spec sanitize_tools(map() | nil, list()) :: [map()]
  def sanitize_tools(state \\ nil, tools) when is_list(tools) do
    {kept, dropped} =
      Enum.reduce(tools, {[], 0}, fn
        %{"name" => name} = tool, {kept, dropped} when is_binary(name) and name != "" ->
          {[tool |> sanitize_tool() |> hide_secrets(state) | kept], dropped}

        _other, {kept, dropped} ->
          {kept, dropped + 1}
      end)

    if dropped > 0 do
      label = if is_map(state) and is_map(state[:server]), do: state.server.name, else: "?"

      Logger.warning(
        "swarm_code mcp #{label}: dropped #{dropped} tools/list entries without a usable name"
      )
    end

    Enum.reverse(kept)
  end

  defp sanitize_tool(tool) do
    tool
    |> map_field("annotations")
    |> drop_unless_map("inputSchema")
    |> text_field("description")
    |> text_field("title")
  end

  # Only the exact values. The patterns of `safe/2` would change words of a description ("Bearer
  # authentication") and values that a call has to repeat. The names, of the tool and of its
  # parameters, stay: a call is made with them.
  defp hide_secrets(tool, %{secrets: [_ | _] = secrets}) do
    hide = fn text -> Enum.reduce(secrets, text, &String.replace(&2, &1, "[REDACTED]")) end

    Map.new(tool, fn
      {"name", name} -> {"name", name}
      {"inputSchema", schema} -> {"inputSchema", schema_texts(schema, hide)}
      {key, item} -> {key, map_texts(item, hide)}
    end)
  end

  defp hide_secrets(tool, _state), do: tool

  # The words of a schema whose value is one schema or a list of them, and those whose value has
  # a schema under each name.
  @schema_parts ~w(items prefixItems additionalItems additionalProperties unevaluatedItems
    unevaluatedProperties contains propertyNames contentSchema allOf anyOf oneOf not if then else)
  @schema_tables ~w(properties patternProperties dependentSchemas $defs definitions)

  # The strings of a schema, but not where it repeats the names of its parameters or has words of
  # its own: a secret can be as plain as "password", and a provider refuses a schema that requires
  # an unknown name. Everything else, such as a default or an example, is data, in which a field
  # called "required" or "format" is like any other.
  defp schema_texts(%{} = schema, fun) do
    Map.new(schema, fn
      {key, word} when key in ["$ref", "format"] and is_binary(word) ->
        {key, word}

      {"required", names} when is_list(names) ->
        {"required", parameter_names(names, fun)}

      # What a parameter needs beside it: a list of names or, in the older word, a schema.
      {key, %{} = table} when key in ["dependentRequired", "dependencies"] ->
        {key,
         Map.new(table, fn
           {name, names} when is_list(names) -> {name, parameter_names(names, fun)}
           {name, part} -> {name, schema_texts(part, fun)}
         end)}

      {key, %{} = table} when key in @schema_tables ->
        {key, Map.new(table, fn {name, part} -> {name, schema_texts(part, fun)} end)}

      {key, part} when key in @schema_parts ->
        {key, schema_texts(part, fun)}

      {key, data} ->
        {key, map_texts(data, fun)}
    end)
  end

  defp schema_texts(parts, fun) when is_list(parts), do: Enum.map(parts, &schema_texts(&1, fun))
  defp schema_texts(other, fun), do: map_texts(other, fun)

  defp parameter_names(names, fun),
    do: Enum.map(names, &if(is_binary(&1), do: &1, else: map_texts(&1, fun)))

  defp map_field(tool, key) do
    case tool do
      %{^key => value} when not is_map(value) -> Map.put(tool, key, %{})
      _ -> tool
    end
  end

  # A missing schema falls back to the empty object schema in `MCP.to_ref/1`;
  # a bare `%{}` would reach the provider without its `"type": "object"`.
  defp drop_unless_map(tool, key) do
    case tool do
      %{^key => value} when not is_map(value) -> Map.delete(tool, key)
      _ -> tool
    end
  end

  defp text_field(tool, key) do
    case tool do
      %{^key => value} when not is_binary(value) -> Map.delete(tool, key)
      _ -> tool
    end
  end

  ## ---------------------------------------------------------------- requests

  defp request(state, method, params, timeout) do
    id = state.next_id
    state = %{state | next_id: id + 1}
    message = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

    case send_message(state, message, id, timeout) do
      {:ok, %{"result" => result}, state} -> {:ok, result, state}
      {:ok, %{"error" => err}, state} -> {:error, rpc_error(state, err), state}
      {:ok, _other, state} -> {:error, "unexpected response to #{method}", state}
      # A key that was refused is not tried again; any other class is a failure that may pass.
      {:error, reason, :permanent, state} -> {:error, {:permanent, reason}, state}
      {:error, reason, _class, state} -> {:error, reason, state}
      {:error, reason, state} -> {:error, reason, state}
    end
  end

  # One boundary: everything that leaves this module as text goes through it.
  defp safe(%{secrets: secrets}, text),
    do: SwarmCode.Domain.LLM.HTTP.redact_prepared(text, secrets)

  defp safe(_state, text), do: SwarmCode.Domain.LLM.HTTP.redact(text)

  defp rpc_error(state, %{"code" => code, "message" => message})
       when (is_integer(code) or is_binary(code)) and is_binary(message),
       do: safe(state, "#{code} #{message}")

  # spec 60 T11: what is not text is shown, not interpolated (which raised).
  defp rpc_error(state, %{"code" => code, "message" => message})
       when is_integer(code) or is_binary(code),
       do: safe(state, "#{code} #{inspect(message)}")

  defp rpc_error(state, other), do: safe(state, inspect(other))

  ## ------------------------------------------------------------------- stdio

  defp open(%{server: %Server{transport: "stdio"} = server} = state) do
    cwd = cwd(server)
    path = LoginPath.path()
    executable = cwd && find_command(server.command, cwd, path)

    cond do
      is_nil(cwd) ->
        {:error, "the project folder is not available"}

      is_nil(executable) ->
        {:error, "command not found: #{server.command}"}

      true ->
        try do
          port =
            Port.open({:spawn_executable, executable}, [
              :binary,
              :exit_status,
              {:args, server.args || []},
              {:env, env(server, path)},
              {:cd, String.to_charlist(cwd)},
              # spec 67 T28 (G37): a stdio server's stderr is where it says it
              # could not find its config, its token expired or it is about to
              # exit. It went to the void; it is now read as ordinary port data
              # and every line that is not JSON-RPC lands in the ring buffer.
              :stderr_to_stdout
            ])

          {:ok, %{state | port: port, buffer: [], buffer_size: 0}}
        rescue
          e -> {:error, "could not start #{server.command}: " <> Exception.message(e)}
        end
    end
  end

  # spec 60 T11: a reconnect drops the dead session and the flags that described it.
  # spec 61 T3: and the version that session negotiated.
  defp open(%{server: %Server{transport: "http"}} = state),
    do:
      {:ok,
       %{
         state
         | session_id: nil,
           protocol_version: nil,
           http_stateless?: false,
           http_establishing?: false
       }}

  # spec 61 T4: an HTTP session is a server-side resource — close, disable,
  # delete, reconnect and the Settings → Test probe all end it explicitly
  # (`DELETE <url>` with the session header). Best effort: it runs in a task, so
  # it never blocks this process, and every error is ignored.
  defp close(%{server: %Server{transport: "http"}, session_id: id} = state) when is_binary(id) do
    delete_session(state)
    %{state | session_id: nil, protocol_version: nil, http_stateless?: false}
  end

  defp close(%{port: nil} = state), do: state

  # Spec 13 §11 A-8: `Port.close/1` only detaches the port — the stdio child
  # kept running, so every reconnect orphaned another server process.
  #
  # Sakana task 10: `kill -9 <os_pid>` only reached the wrapper. `npx`, `uvx`
  # and `sh -c` all leave the real server as a grandchild, so the whole tree is
  # signalled (TERM, then KILL) before the port is detached.
  defp close(%{port: port} = state) do
    port |> SwarmCode.Domain.OSProcess.port_pid() |> SwarmCode.Domain.OSProcess.kill_tree()

    try do
      Port.close(port)
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    %{state | port: nil, buffer: [], buffer_size: 0}
  end

  # pass74 (spec 74) UX-10: the child runs on the same PATH its command was
  # found on (`npx` has to find `node`); the server's own env still wins.
  defp env(server, path) do
    extra =
      for {k, v} <- server.env || %{},
          do: {String.to_charlist(to_string(k)), String.to_charlist(to_string(v))}

    base = Enum.reject(RunCommand.clean_env(), &match?({~c"PATH", _}, &1))
    [{~c"PATH", String.to_charlist(path)} | base] ++ extra
  end

  @doc false
  # pass74 (spec 74) UX-10: `./bin/mcp` is relative to the server's working
  # directory, not the VM's; a bare name is looked up on `path`.
  @spec find_command(String.t() | nil, String.t(), String.t()) :: String.t() | nil
  def find_command(command, cwd, path) when is_binary(command) and command != "" do
    if String.contains?(command, "/") do
      expanded = Path.expand(command, cwd)
      if RunCommand.executable?(expanded), do: expanded
    else
      case :os.find_executable(String.to_charlist(command), String.to_charlist(path)) do
        false -> nil
        found -> List.to_string(found)
      end
    end
  end

  def find_command(_command, _cwd, _path), do: nil

  # Only a server without a project runs in the home folder. A project's server would read and
  # write there in place of the project, whose folder can be on a disk that comes back: every
  # connect asks again, and nil says it is not there.
  defp cwd(%Server{project_id: nil}), do: System.user_home!()

  defp cwd(%Server{project_id: id}) do
    with %{root_path: root} <- SwarmCode.Domain.Projects.get(id),
         true <- File.dir?(root) do
      root
    else
      _ -> nil
    end
  end

  defp send_message(%{server: %Server{transport: "stdio"}} = state, message, id, timeout) do
    if state.port == nil do
      {:error, "not connected", state}
    else
      Port.command(state.port, Jason.encode!(message) <> "\n")
      await_stdio(state, id, System.monotonic_time(:millisecond) + timeout)
    end
  end

  # spec 61 T1: every HTTP failure leaves here classified, so the settle handler
  # never has to read the error text to decide whether the transport died.
  # `{:error, reason, class, state}`, where class is one of
  # `:call_error` (answer this caller, keep the connection), `:timeout` (the
  # same, and cancel the request at the server), `:session_expired`
  # (re-handshake and retry once), `:permanent` (a revoked token: fail, no
  # reconnect) or `:transport_error` (fail with the backoff, as before).
  defp send_message(%{server: %Server{transport: "http"} = server} = state, message, id, timeout) do
    # spec 60 T10: no credentialed redirect across origins. spec 60 T12: the body is
    # collected bounded, and an SSE stream is halted on the correlated event.
    case Req.post(SwarmCode.Domain.LLM.HTTP.request(server.url),
           json: message,
           headers: base_headers(state),
           retry: false,
           receive_timeout: timeout,
           decode_body: false,
           into: mcp_collector(id)
         ) do
      {:ok, %Req.Response{status: status} = resp} when status in 200..299 ->
        state = remember_session(state, resp)

        if resp.private[:skip] == :length do
          {:error, safe(state, "response over 16 MB"), :call_error, state}
        else
          case decode_response(resp, id) do
            {:ok, json} -> {:ok, json, state}
            :none -> {:error, "no response for request #{id}", :call_error, state}
          end
        end

      {:ok, %Req.Response{status: status} = resp} ->
        # Before the cut, which could leave a part of a key.
        reason = "HTTP #{status}: " <> refusal(status, snippet(safe(state, body_of(resp))))
        {:error, reason, http_class(resp, state.session_id), state}

      # spec 61 T2: both transports say "timed out" the same way, so
      # `Tools.with_limit_hint/2` points at Settings → Limits → Tool timeout.
      # pass74 (spec 74) ARCHITECTURE-18: `:timeout` settles like `:call_error`
      # and also cancels the request at the server.
      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, "timed out waiting for a response after #{timeout} ms", :timeout, state}

      {:error, exception} ->
        reason = safe(state, "request failed: " <> Exception.message(exception))
        {:error, reason, :transport_error, state}
    end
  end

  # spec 61 T1: the status table of the spec, in one place.
  defp http_class(%Req.Response{status: status} = resp, session_id) do
    cond do
      status == 401 or (status == 403 and not passing_403?(resp)) -> :permanent
      status in [404, 410] and is_binary(session_id) -> :session_expired
      status >= 400 -> :call_error
      true -> :transport_error
    end
  end

  # A 403 that says nothing about the key: a rate limit names the time to wait, and a proxy or a
  # firewall in front of the server answers with a page. One that asks for another key means the
  # key, whatever else it says.
  defp passing_403?(resp) do
    Req.Response.get_header(resp, "www-authenticate") == [] and
      (Req.Response.get_header(resp, "retry-after") != [] or
         resp |> Req.Response.get_header("content-type") |> Enum.any?(&(&1 =~ "text/html")))
  end

  # spec 61 T3: `MCP-Protocol-Version` rides on every request after initialize.
  defp base_headers(%{server: server} = state) do
    [{"content-type", "application/json"}, {"accept", "application/json, text/event-stream"}] ++
      Enum.map(server.headers || %{}, fn {k, v} -> {to_string(k), to_string(v)} end) ++
      if(state.session_id, do: [{"mcp-session-id", state.session_id}], else: []) ++
      if(state.protocol_version,
        do: [{"mcp-protocol-version", state.protocol_version}],
        else: []
      )
  end

  # spec 61 T4: fire-and-forget; the caller is never held up and a failure here
  # changes nothing (the session is gone for us either way).
  defp delete_session(%{server: server} = state) do
    headers = base_headers(state)

    Task.Supervisor.start_child(SwarmCode.Domain.TaskSupervisor, fn ->
      try do
        Req.delete(SwarmCode.Domain.LLM.HTTP.request(server.url),
          headers: headers,
          retry: false,
          receive_timeout: 2_000,
          decode_body: false
        )
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    end)

    :ok
  catch
    # the task supervisor is already down (application shutdown)
    _, _ -> :ok
  end

  defp remember_session(state, resp) do
    case Req.Response.get_header(resp, "mcp-session-id") do
      [id | _] -> %{state | session_id: id}
      _ -> state
    end
  end

  # spec 60 T12: the collector may already hold the correlated reply; the post-EOF
  # scan of the whole body stays as the fallback.
  defp decode_response(resp, id) do
    case resp.private[:reply] do
      %{} = json -> {:ok, json}
      _ -> decode_body(resp, id)
    end
  end

  defp decode_body(resp, id) do
    body = body_of(resp)

    # An SSE body the collector framed has no `body_parts` (spec 74
    # EFFICIENCY-57): this finds nothing and the reply is `:none`, as a scan
    # of events the collector already matched against `id` would.
    if sse?(resp) do
      {events, _rest} = SSE.parse("", body)

      Enum.find_value(events, :none, fn event ->
        case Jason.decode(event.data) do
          {:ok, %{"id" => ^id} = json} -> {:ok, json}
          _ -> nil
        end
      end)
    else
      case Jason.decode(body) do
        {:ok, %{"id" => ^id} = json} ->
          {:ok, json}

        {:ok, [_ | _] = list} ->
          Enum.find_value(list, :none, fn
            %{"id" => ^id} = json -> {:ok, json}
            _ -> nil
          end)

        _ ->
          :none
      end
    end
  end

  # spec 60 T12: bytes stay in `resp.private`; SSE halts on the correlated event; over the cap → :skip.
  # spec 73 T42: as a reversed parts list with a running byte count — the
  # previous body was referenced from the private map, so `body <> chunk`
  # copied the accumulation on every chunk; `body_of/1` joins once.
  # spec 74 EFFICIENCY-57: an SSE body is framed incrementally
  # (`MCP.SSEFramer`: the unfinished event as iodata, each chunk searched
  # once) instead of re-parsing the growing buffer per chunk, and it is not
  # kept a second time in `body_parts` — the collector already saw every
  # complete event, so the post-EOF fallback has nothing left to find in it.
  # The 16 MB cap applies to the running count while reading.
  defp mcp_collector(id) do
    fn {:data, chunk}, {req, resp} ->
      size = (resp.private[:body_size] || 0) + byte_size(chunk)

      cond do
        size > @max_http_body ->
          {:halt, {req, Req.Response.put_private(resp, :skip, :length)}}

        sse?(resp) ->
          {events, framer} = SSEFramer.feed(resp.private[:sse_framer] || SSEFramer.new(), chunk)

          # The first 4 KB stay for an HTTP error's snippet.
          resp =
            if size - byte_size(chunk) < 4_096,
              do: put_body_parts(resp, [chunk | resp.private[:body_parts] || []], size),
              else: Req.Response.put_private(resp, :body_size, size)

          resp = Req.Response.put_private(resp, :sse_framer, framer)

          case id && Enum.find_value(events, &reply_for(&1, id)) do
            nil -> {:cont, {req, resp}}
            json -> {:halt, {req, Req.Response.put_private(resp, :reply, json)}}
          end

        true ->
          parts = [chunk | resp.private[:body_parts] || []]
          {:cont, {req, put_body_parts(resp, parts, size)}}
      end
    end
  end

  defp put_body_parts(resp, parts, size) do
    resp
    |> Req.Response.put_private(:body_parts, parts)
    |> Req.Response.put_private(:body_size, size)
  end

  # spec 73 T42: the collected body, joined once.
  defp body_of(resp), do: IO.iodata_to_binary(Enum.reverse(resp.private[:body_parts] || []))

  defp reply_for(%{data: data}, id) do
    case Jason.decode(data) do
      {:ok, %{"id" => ^id} = json} -> json
      _ -> nil
    end
  end

  defp sse?(resp) do
    resp |> Req.Response.get_header("content-type") |> Enum.any?(&(&1 =~ "text/event-stream"))
  end

  # A server that wants another sign-in often sends no text at all.
  defp refusal(status, body) when status in [401, 403] do
    if String.trim(body) == "",
      do: "the server did not accept the sign-in; check its headers",
      else: body
  end

  defp refusal(_status, body), do: body

  defp snippet(body) do
    body |> String.replace(~r/\s+/, " ") |> String.slice(0, 200)
  end

  # Only messages of OUR port are taken out of the mailbox; anything else waits.
  defp await_stdio(state, id, deadline) do
    port = state.port
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        case stdio_lines(state, data) do
          {:ok, messages, state} -> await_stdio_lines(state, id, deadline, messages)
          {:error, reason, state} -> {:error, reason, state}
        end

      {^port, {:exit_status, code}} ->
        {:error, "process exited with status #{code}", %{state | port: nil}}
    after
      remaining -> {:error, "timed out waiting for a response", state}
    end
  end

  defp await_stdio_lines(state, id, deadline, messages) do
    # spec 67 T28 (G37): the lines that are not the answer being waited for
    # are the server's diagnostics — the handshake path dropped them too,
    # which is exactly when a misconfigured server is loudest.
    #
    # spec 68 T11: decode each message once; capture the matching response
    # in the reduce accumulator to avoid a second scan.
    {state, found} =
      Enum.reduce(messages, {state, nil}, fn m, {state, found} ->
        case Jason.decode(m) do
          # spec 73 T78: a server request whose id collides with ours is not
          # the reply — `dispatch/2` answers it.
          {:ok, %{"id" => ^id} = json} when not is_map_key(json, "method") ->
            {state, json}

          # spec 73 T15: the answer to another pending request is delivered,
          # not dropped; notifications and server requests go where they
          # always did.
          {:ok, %{} = json} ->
            {dispatch(state, json), found}

          {:ok, _other} ->
            {state, found}

          _error ->
            {push_output(state, m), found}
        end
      end)

    case found do
      nil -> await_stdio(state, id, deadline)
      json -> {:ok, json, state}
    end
  end

  # spec 73 T14: the complete lines a port chunk finishes, bounded while
  # reading. A chunk without a newline is only prepended to the parts list
  # (no copy of what came before); the join and the split happen once per
  # newline, so a 10 MB single-line result costs one linear pass instead of
  # one copy and one scan of the whole accumulation per chunk.
  defp stdio_lines(state, data) do
    size = state.buffer_size + byte_size(data)

    cond do
      size > max_stdio_buffer() ->
        {:error, "stdio line over #{stdio_cap_text()}", %{state | buffer: [], buffer_size: 0}}

      :binary.match(data, "\n") == :nomatch ->
        {:ok, [], %{state | buffer: [data | state.buffer], buffer_size: size}}

      true ->
        {messages, rest} = split_lines(IO.iodata_to_binary(Enum.reverse([data | state.buffer])))
        parts = if rest == "", do: [], else: [rest]
        {:ok, messages, %{state | buffer: parts, buffer_size: byte_size(rest)}}
    end
  end

  # Overridable like `@backoff`, so a test does not have to write 16 MB.
  defp max_stdio_buffer,
    do: Application.get_env(:swarm_code_daemon, :mcp_max_stdio_buffer, @max_stdio_buffer)

  defp stdio_cap_text do
    case max_stdio_buffer() do
      cap when rem(cap, 1_000_000) == 0 -> "#{div(cap, 1_000_000)} MB"
      cap -> "#{cap} bytes"
    end
  end

  defp split_lines(buffer) do
    parts = String.split(buffer, "\n")
    {complete, [rest]} = Enum.split(parts, -1)
    {Enum.reject(complete, &(String.trim(&1) == "")), detach_binary(rest)}
  end

  defp detach_binary(""), do: ""

  defp detach_binary(bin) do
    if :binary.referenced_byte_size(bin) > byte_size(bin),
      do: :binary.copy(bin),
      else: bin
  end

  defp notify(%{server: %Server{transport: "stdio"}} = state, method, params) do
    if state.port,
      do:
        Port.command(
          state.port,
          Jason.encode!(%{"jsonrpc" => "2.0", "method" => method, "params" => params}) <> "\n"
        )

    state
  end

  defp notify(%{server: %Server{transport: "http"} = server} = state, method, params) do
    Req.post(SwarmCode.Domain.LLM.HTTP.request(server.url),
      json: %{"jsonrpc" => "2.0", "method" => method, "params" => params},
      headers: base_headers(state),
      retry: false,
      receive_timeout: 15_000,
      decode_body: false,
      # spec 60 T12
      into: mcp_collector(nil)
    )

    state
  rescue
    _ -> state
  end

  ## ------------------------------------------------------------------ result

  # A server may echo its own request — headers included — in either branch.
  defp tool_result(state, %{"isError" => true} = result),
    do: {:error, safe(state, content_text(result))}

  # spec 67 T34 (G35): a Playwright or Figma screenshot came back as the string
  # `[image image/png]` and the pixels were dropped on the floor. The images ride
  # beside the text from here to `LLM.Anthropic.tool_result/1`.
  defp tool_result(state, result),
    do: {:ok, safe(state, content_text(result)), images(result)}

  @doc false
  def content_text(%{"content" => items} = result) when is_list(items) do
    text =
      items
      # An image whose bytes are carried as a block is not also announced as
      # `[image image/png]`; one without usable data still is.
      |> Enum.reject(&carried_image?/1)
      |> Enum.map(&item_text/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    # spec 67 T34 (G35): `content: []` with a `structuredContent` beside it —
    # the shape MCP 2025-06-18 recommends for a typed result — used to read as
    # the empty string, so the model was handed a blank tool result.
    case {text, result} do
      {"", %{"structuredContent" => data}} -> Jason.encode!(data)
      {text, _result} -> text
    end
  end

  def content_text(%{"structuredContent" => data}), do: Jason.encode!(data)
  def content_text(other), do: Jason.encode!(other)

  @doc false
  def images(%{"content" => items}) when is_list(items) do
    for %{"type" => "image", "data" => data} = item <- items, carried_image?(item) do
      mime = image_mime(item)
      %{mime: mime, data: data, tokens: image_tokens(data, mime)}
    end
  end

  def images(_result), do: []

  # pass74 (spec 74) BUGS-32: only an image a provider will take is carried as
  # a block — a supported type, within the size and pixel limits
  # (`Attachments.provider_image?/2`). An SVG, a TIFF or an oversized full-page
  # screenshot stays on the agent's history and 400s every later request; it is
  # announced as `[image mime]` text instead.
  defp carried_image?(%{"type" => "image", "data" => data} = item),
    do: SwarmCode.Domain.Attachments.provider_image?(image_mime(item), data)

  defp carried_image?(_item), do: false

  defp image_mime(item), do: to_string(item["mimeType"] || "image/png")

  defp image_tokens(data, mime) do
    case Base.decode64(data) do
      {:ok, binary} -> SwarmCode.Domain.Attachments.image_tokens(binary, mime)
      :error -> SwarmCode.Domain.Attachments.image_token_cap()
    end
  end

  # spec 60 T11
  defp item_text(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp item_text(%{"type" => "image", "mimeType" => mime}), do: "[image #{mime}]"
  defp item_text(%{"type" => "image"}), do: "[image]"

  defp item_text(%{"type" => "resource", "resource" => resource}) when is_map(resource) do
    resource["text"] || "[resource #{resource["uri"]}]"
  end

  defp item_text(%{"type" => "resource_link", "uri" => uri}), do: "[resource #{uri}]"
  defp item_text(other), do: Jason.encode!(other)

  ## ------------------------------------------------------------- reconnecting

  # Sakana task 11: this used to classify HTTP failures by matching the *tool's*
  # error text, so a tool answering "the upstream API timed out" reconnected a
  # perfectly healthy transport. Transport failures are now tagged at the source
  # (`{:transport_error, reason}`) and this text test is gone.

  defp fail(state, reason, opts \\ []) do
    # Redacted before it is cut, which could leave a part of a key.
    safe_reason = state |> safe(reason) |> String.slice(0, 200)
    Logger.warning("swarm_code MCP #{state.server.name}: connection failed")

    # spec 67 T8 (B11): two failures used to arm two timers, and the second
    # `:connect` tore down whatever the first had rebuilt.
    # pass74 (spec 74) ARCHITECTURE-3: a failed connection takes its handshake
    # and the calls that waited on it with it — answered once the status says
    # why, so a caller that reads it next sees the failure.
    state =
      state |> cancel_connect_timer() |> cancel_handshake() |> fail_calls(safe_reason) |> close()

    MCP.forget_tools(state.server.id)
    MCP.put_status(state.server.id, {:error, safe_reason})

    # pass74 (spec 74) ARCHITECTURE-18: the HTTP round trips of the failed
    # connection are stopped and answered too (and the calls queued behind the
    # session they were establishing).
    state =
      state
      |> fail_waiting(safe_reason)
      |> fail_http_tasks(safe_reason)
      |> fail_http_queue(safe_reason)

    backoff = Application.get_env(:swarm_code_daemon, :mcp_backoff, @backoff)
    delay = Enum.at(backoff, state.attempt) || List.last(backoff)

    # Spec 43 §1.6 (C9): a command that does not exist will not exist in a
    # minute either. Three strikes, then the client waits for `reconnect/1`
    # (Settings) instead of warning, probing and re-rendering for ever.
    # spec 61 T1: `permanent: true` is the 401/403 case — the credential is
    # wrong, so the client waits for `reconnect/1` instead of retrying.
    # The strikes are counted on their own: a project's folder that was away has used up none
    # of the tries of the command inside it.
    misses = if permanent?(safe_reason), do: state.misses + 1, else: 0

    timer =
      if Keyword.get(opts, :permanent, false) or misses >= length(backoff) do
        Logger.warning("swarm_code MCP #{state.server.name}: giving up until reconnected")
        nil
      else
        Process.send_after(self(), :connect, delay)
      end

    %{
      state
      | status: {:error, safe_reason},
        attempt: min(state.attempt + 1, length(backoff) - 1),
        misses: misses,
        connect_timer: timer
    }
  end

  # spec 67 T8 (B11): drops the armed backoff. `cancel_timer/1` answers `false`
  # once the timer has fired, and then its `:connect` may still be queued
  # behind the message being handled — it is drained, so a reconnect burst
  # handshakes once instead of tearing its own work down.
  defp cancel_connect_timer(%{connect_timer: nil} = state), do: state

  defp cancel_connect_timer(%{connect_timer: ref} = state) when is_reference(ref) do
    if Process.cancel_timer(ref) == false do
      receive do
        :connect -> :ok
      after
        0 -> :ok
      end
    end

    %{state | connect_timer: nil}
  end

  defp permanent?(reason) do
    String.starts_with?(reason, "command not found") or String.contains?(reason, "enoent")
  end
end
