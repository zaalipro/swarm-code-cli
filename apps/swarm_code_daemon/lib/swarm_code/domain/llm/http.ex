defmodule SwarmCode.Domain.LLM.HTTP do
  @moduledoc """
  Streaming POST with retries and exact error mapping, shared by the LLM clients.

  Clock model (spec 51 §4.12, verified on OTP 28 defaults `multi_time_warp` +
  `CLOCK_UPTIME_RAW`): the per-call deadline below is monotonic and pauses while
  the machine sleeps; every timestamp is wall-clock and jumps at wake. Keep it
  that way; do not add `+C no_time_warp`.

  Usage totals exclude failed attempts (spec 51 §6.2): a retried attempt streams
  into an accumulator that the next attempt replaces, so whatever the provider
  may have counted for the attempt that failed is never added to the op's tokens.

  A provider that has answered before is waited for when no connection to it can be
  made, inside the same half hour as a rate limit (`wait_for_network/5`).

  ncode CLI (cli020 L2, the live runtime's copy folded in): the transport runs
  in an owned process so the deadline is exact on a silent socket too; one
  call's attempts share its hard cap (`with_call_clock/1`); a response has a
  byte ceiling while it is read; the exact key is redacted from what a
  provider answers; and no log line carries a redirect URL or host.
  """

  # Transport retries (spec 11 §7.3): 5 tries, jittered 1s -> 4s -> 15s -> 60s,
  # under three minutes in total. Only transport-shaped failures are retried;
  # 400/401/403/404/422 and model refusals come straight back.
  require Logger

  alias SwarmCode.Domain.LLM
  alias SwarmCode.Domain.LLM.{Chunks, Error, Gate}

  @max_attempts 5
  @retry_delays [1_000, 4_000, 15_000, 60_000]
  @retry_statuses [408, 409, 425, 429]
  @got_chunk_key :swarm_code_llm_got_chunk
  # pass74 (spec 74) BUGS-49: when the stream last made progress (monotonic
  # ms). Kept in the caller's process dictionary beside `@got_chunk_key`: the
  # `into` fun runs in this process, and a transport error loses `resp.private`.
  @last_progress_key :swarm_code_llm_last_progress
  # pass74 (spec 74) BUGS-49: the hard cap is this many ms per `max_tokens`
  # token (25 tokens/s), never under the idle deadline.
  @hard_ms_per_token 40
  # cli020 L2: the start and hard cap one provider call's attempts share.
  @call_clock_key {__MODULE__, :call_clock}
  # What became of the connection of the attempt that runs: `:unreached` when it could not be
  # made, `:sent` once a request went out on one.
  @connection_key {__MODULE__, :connection}
  # What the state line says while this call waits for the network: from a connection that could
  # not be made until a request is sent.
  @network_line_key {__MODULE__, :network_line}

  # Spec 51 §6.2 (b): a name that does not resolve and a port that refuses are
  # not going to answer differently four sleeps later; a TLS alert is a
  # configuration error. Two attempts, then the error.
  @permanent_attempts 2

  # Spec 51 §6.2 (a): a `retry-after` far in the future is a signal to stop
  # asking, not to hold the op for an hour.
  @max_sleep 90_000

  # A connection that was not made for one of these reasons may be made later: the network is
  # away, or the Mac has just woken up and its resolver knows no name yet. A refused TLS
  # greeting is not among them.
  @network_reasons [
    :nxdomain,
    :econnrefused,
    :ehostunreach,
    :ehostdown,
    :enetunreach,
    :enetdown,
    :eaddrnotavail,
    :etimedout,
    :timeout
  ]
  @max_network_sleep 15_000
  @network_wait "waiting for the network"

  @type on_chunk :: (binary(), term() -> term())
  @typedoc "attempt, of, reason (\"HTTP <status>\" | \"network\" | \"stream ended early\" | …), mid-stream?"
  @type on_retry :: (pos_integer(), pos_integer(), String.t(), boolean() -> any())
  @typedoc """
  Spec 51 §6.1: asked once per 200 response, with the accumulator the stream
  built. `{:retry, reason}` sends that 200 down the same path as a 529.
  """
  @type retry_if :: (term() -> :ok | {:retry, String.t()})

  @no_retry_key :swarm_code_llm_no_retry

  @doc "Process-dictionary key that turns the retries off for one call."
  def no_retry_key, do: @no_retry_key

  defp attempts, do: if(Process.get(@no_retry_key) == true, do: 1, else: @max_attempts)

  @doc """
  The default no-progress bound of one LLM call (spec 51 §6.2 (c); pass74
  (spec 74) BUGS-49).

  Generous on purpose: a thinking model can pause well past a minute before its
  first token, and the per-chunk `receive_timeout` is the tighter bound anyway.
  It is an *idle* deadline: a stream that keeps producing content (a delta, a
  new block) is never cut by it; only keep-alives and silence count against
  it. The whole call is bounded separately by `hard_cap_ms/2`.
  """
  @spec default_deadline_ms() :: pos_integer()
  def default_deadline_ms, do: Application.get_env(:swarm_code_daemon, :llm_deadline_ms, 600_000)

  @spec stream_post(
          String.t(),
          [{String.t(), String.t()}],
          map(),
          String.t(),
          term(),
          on_chunk,
          on_retry | nil,
          retry_if | nil,
          pos_integer() | nil,
          String.t() | nil
        ) :: {:ok, term()} | {:error, atom(), String.t()}
  def stream_post(
        url,
        headers,
        body,
        provider_name,
        init_acc,
        on_chunk,
        on_retry \\ nil,
        retry_if \\ nil,
        deadline_ms \\ nil,
        provider_id \\ nil
      ) do
    # spec 67 G46: a nil deadline (the `%Request{}` default) is resolved here,
    # when the call is made, so `:llm_deadline_ms` set after boot is honoured.
    # A call that brings a limit of its own (a spoken reply, a summary) has a caller that goes
    # on without it, so it does not wait for the network.
    waits_for_network? = is_nil(deadline_ms)
    deadline_ms = deadline_ms || default_deadline_ms()
    started = System.monotonic_time(:millisecond)

    # pass74 (spec 74) BUGS-49: `deadline_ms` is the no-progress bound; the
    # hard cap from the start scales with the answer budget the body asks for.
    clock =
      call_clock(%{
        started: started,
        idle_ms: deadline_ms,
        hard: started + hard_cap_ms(deadline_ms, body),
        rl_spent: 0,
        waits_for_network?: waits_for_network?
      })

    result =
      do_stream(
        url,
        headers,
        body,
        provider_name,
        init_acc,
        on_chunk,
        on_retry,
        retry_if || (&always_ok/1),
        clock,
        1,
        provider_id
      )

    Process.delete(@last_progress_key)
    Process.delete(@connection_key)
    Process.delete(@network_line_key)
    result
  end

  defp always_ok(_acc), do: :ok

  @doc """
  cli020 L2 (the CLI's call deadline): runs one provider call — its transport
  retries and its capability re-attempts (thinking, cache markers, effort,
  `max_completion_tokens`, temperature, continuation state) — on one clock.
  Every `stream_post/10` inside takes the first one's start and hard cap; each
  attempt still gets its own idle window (BUGS-49). Nested calls join the
  outer clock. The providers' `stream/2` wrap themselves in it.
  """
  @spec with_call_clock((-> result)) :: result when result: term()
  def with_call_clock(fun) do
    case Process.get(@call_clock_key) do
      nil ->
        Process.put(@call_clock_key, :open)

        try do
          fun.()
        after
          Process.delete(@call_clock_key)
        end

      _open ->
        fun.()
    end
  end

  defp call_clock(clock) do
    case Process.get(@call_clock_key) do
      %{started: started, hard: hard} = scope ->
        clock = %{clock | started: started, hard: hard}
        clock = Map.put(clock, :rl_spent, Map.get(scope, :rl_spent, 0))
        if scope[:own_until], do: Map.put(clock, :own_until, scope.own_until), else: clock

      :open ->
        Process.put(@call_clock_key, Map.take(clock, [:started, :hard]))
        clock

      nil ->
        clock
    end
  end

  @doc """
  pass74 (spec 74) BUGS-49: the hard cap of one call, from its start:
  `max(deadline_ms, max_tokens * 40)` — a 64 000-token answer may run 42 min
  as long as it keeps making progress, an 8 192-token one the idle deadline.
  """
  @spec hard_cap_ms(pos_integer(), map()) :: pos_integer()
  def hard_cap_ms(deadline_ms, body) do
    tokens =
      case body do
        %{"max_tokens" => n} when is_integer(n) -> n
        %{"max_completion_tokens" => n} when is_integer(n) -> n
        _other -> 0
      end

    max(deadline_ms, tokens * @hard_ms_per_token)
  end

  # pass74 (spec 74) BUGS-49: providers count content events in `acc.progress`
  # (Anthropic: `content_block_start`, every `content_block_delta`,
  # `message_delta`; OpenAI: every choice delta). Pings and SSE comments do not.
  defp progress(%{progress: n}), do: n
  defp progress(_acc), do: 0

  defp last_progress(started), do: Process.get(@last_progress_key, started)

  # Past the idle deadline (no progress for `idle_ms`) or the hard cap.
  defp past_deadline?(%{idle_ms: idle, hard: hard}, now, last),
    do: now - last > idle or now > hard

  # cli020 L2: the instant the owner stops waiting — no progress for
  # `idle_ms` or the hard cap, whichever comes first; a model listing has
  # one fixed deadline.
  defp deadline_at(%{deadline: deadline}), do: deadline

  defp deadline_at(%{started: started, idle_ms: idle, hard: hard}),
    do: min(last_progress(started) + idle, hard)

  @redirect_statuses [301, 302, 303, 307, 308]

  @doc """
  spec 60 T10: the one request builder for credentialed calls. Same-origin redirects behave as
  before; a redirect to another `{scheme, host, port}` is not followed (Req forwards `x-api-key`,
  custom headers and the body — `deps/req/lib/req/steps.ex:1556-1564` strips `authorization` only).

  cli020 L2: Req's own redirect log line is off — it prints the `location`,
  query and all, and a provider may put a token there.
  """
  @spec request(String.t()) :: Req.Request.t()
  def request(url) do
    Req.new(url: url, redirect_log_level: false)
    |> Req.Request.prepend_response_steps(swarm_code_redirect_guard: &guard_redirect/1)
  end

  @doc false
  def guard_redirect({request, %Req.Response{status: status} = response})
      when status in @redirect_statuses do
    with [location | _] <- Req.Response.get_header(response, "location"),
         %URI{host: host} = target when is_binary(host) <-
           URI.merge(request.url, URI.parse(location)),
         true <- origin(target) != origin(request.url) do
      # cli020 L2: the log names no target — a private host stays out of the
      # CLI's log file.
      Logger.warning("swarm_code: refused a cross-origin credentialed redirect")
      {Req.Request.put_option(request, :redirect, false), response}
    else
      _ -> {request, response}
    end
  end

  def guard_redirect(pair), do: pair

  defp origin(%URI{scheme: s, host: h, port: p}), do: {s, h, p || URI.default_port(s || "http")}

  defp do_stream(
         url,
         headers,
         body,
         name,
         init_acc,
         on_chunk,
         on_retry,
         retry_if,
         clock,
         attempt,
         provider_id
       ) do
    Process.delete(@got_chunk_key)
    cooldown_key = cooldown_key(provider_id, url)

    case await_cooldown(clock, cooldown_key) do
      {:ok, clock} ->
        do_send(
          url,
          headers,
          body,
          name,
          init_acc,
          on_chunk,
          on_retry,
          retry_if,
          clock,
          attempt,
          provider_id,
          cooldown_key
        )

      {:exhausted, clock} ->
        patience_exhausted(
          name,
          "rate limit",
          "the provider's shared cooldown outlasts the remaining patience",
          Map.get(clock, :rl_spent, 0),
          rate_limit_patience_ms(),
          attempt - 1
        )
    end
  end

  defp do_send(
         url,
         headers,
         body,
         name,
         init_acc,
         on_chunk,
         on_retry,
         retry_if,
         clock,
         attempt,
         provider_id,
         cooldown_key
       ) do
    %{started: started} = clock
    # pass74 (spec 74) BUGS-49: every attempt gets a full idle window to its
    # first token; a retry is judged against the last progress of the one before.
    Process.put(@last_progress_key, System.monotonic_time(:millisecond))
    Process.delete(@connection_key)
    max_bytes = max_response_bytes()

    into = fn {:data, data}, {req, resp} ->
      if resp.status == 200 do
        if Process.put(@got_chunk_key, true) != true,
          do: Gate.answered(cooldown_key, origin(URI.parse(url)))

        before = Map.get(resp.private, :acc, init_acc)
        acc = on_chunk.(data, before)
        resp = %{resp | private: Map.put(resp.private, :acc, acc)}
        now = System.monotonic_time(:millisecond)
        if progress(acc) != progress(before), do: Process.put(@last_progress_key, now)

        # Spec 51 §6.2 (c): a stream that dribbles a keep-alive every few
        # hundred milliseconds never trips the per-chunk idle timeout. The
        # deadline is what ends it, and the 200 clause below turns the halt
        # into the same "gave up after" error a refused retry gives.
        # pass74 (spec 74) BUGS-49: the deadline is "no progress for
        # `idle_ms`" (or the hard cap), so a healthy stream past 10 min lives.
        cond do
          # pass76 fix-m3-sse (M3-R1-002): the provider ended the stream with
          # an error it owns (an SSE event past its ceiling). Stop reading and
          # close the socket now; nothing may retry it away.
          Map.get(acc, :halt?) == true ->
            {:halt, {req, %{resp | private: Map.put(resp.private, :acc_halt, true)}}}

          past_deadline?(clock, now, last_progress(started)) ->
            {:halt, {req, %{resp | private: Map.put(resp.private, :past_deadline, true)}}}

          true ->
            {:cont, {req, resp}}
        end
      else
        # Spec 20 §9.3: drain provider errors without retaining an unbounded body.
        private =
          Map.update(resp.private, :err_body, bounded_error(data), &bounded_error(&1, data))

        resp = %{resp | private: private}

        # spec 60 T14: the deadline applies to an error body that dribbles too —
        # the halt reaches the >= 500 / 4xx arms below exactly like a plain 503.
        # An error body is never progress.
        now = System.monotonic_time(:millisecond)

        if past_deadline?(clock, now, last_progress(started)) do
          {:halt, {req, %{resp | private: Map.put(resp.private, :past_deadline, true)}}}
        else
          {:cont, {req, resp}}
        end
      end
    end

    result =
      owned_request(
        :post,
        url,
        [
          json: body,
          headers: headers,
          retry: false,
          # Spec 51 §6.2 (c): the per-chunk idle timeout never outlives the call's
          # own deadline, so a dribbling stream cannot run past it.
          receive_timeout: receive_timeout(clock),
          # pass74 (spec 74) BUGS-50: the LLM pool (256 connections) instead of
          # Finch's on-demand default of 50; a checkout waits at most this long.
          finch: Keyword.put(finch_options(), :pool_timeout, pool_timeout(clock)),
          into: bounded(into, max_bytes)
        ],
        clock
      )

    next = fn clock, attempt ->
      do_stream(
        url,
        headers,
        body,
        name,
        init_acc,
        on_chunk,
        on_retry,
        retry_if,
        clock,
        attempt,
        provider_id
      )
    end

    retry = fn reason, message, hint_ms, max_attempts, patient? ->
      now = System.monotonic_time(:millisecond)
      planned = backoff_ms(attempt, hint_ms)
      spent = Map.get(clock, :rl_spent, 0)
      patience = rate_limit_patience_ms()
      until = now + planned
      if patient? in [:patient, :signal], do: Gate.cool_down(cooldown_key, until)

      cond do
        # pass76 llm-cooldown-patience: a rate limit or an overload is waited
        # out under the provider's cooldown until the patience budget is
        # spent, not until attempt 5. The wait extends the call's hard cap
        # (it is the patience that bounds it, so the L1 clock never kills a
        # call that is legitimately waiting); the idle window restarts with
        # every attempt. Every other class keeps its 5 attempts below.
        patient? == :patient and spent + planned > patience ->
          patience_exhausted(name, reason, message, spent, patience, attempt)

        patient? == :patient ->
          left = patience - spent - planned
          shown = shown_reason(reason, message)

          shown =
            if attempt + 1 > max_attempts, do: shown <> " · " <> left_text(left), else: shown

          notify(on_retry, attempt + 1, shown, max_attempts)
          sleep_fun().(planned)

          clock =
            clock
            |> extend_hard(planned)
            |> add_spent(planned)
            |> put_own_until(until)

          next.(clock, attempt + 1)

        attempt >= max_attempts ->
          text = "#{name} request failed after #{max_attempts} attempts: " <> message
          {:error, Error.classify(nil, reason, text), text}

        # Spec 51 §6.2 (c): a retry that would land past the deadline is not a
        # retry, it is a hang the caller cannot see the end of.
        # pass74 (spec 74) BUGS-49: the idle deadline counts from the last
        # progress the failed attempt made, and the hard cap from the start.
        now + planned > min(last_progress(started) + clock.idle_ms, clock.hard) ->
          text = "#{name} gave up after #{div(now - started, 1000)} s: " <> message
          {:error, Error.classify(nil, reason, text), text}

        true ->
          notify(on_retry, attempt + 1, shown_reason(reason, message), max_attempts)
          sleep_fun().(planned)
          next.(clock, attempt + 1)
      end
    end

    # spec 67 T33 (G41): every response says how much of the window is left.
    with {:ok, %Req.Response{} = resp} <- result, do: capture_rate_limit(resp, provider_id)

    kind = refused_kind(result)

    case result do
      {:ok, %Req.Response{private: %{response_too_large: true}}} ->
        text = "#{name} response exceeded #{max_bytes} bytes"
        {:error, Error.classify(nil, nil, text), text}

      {:ok, %Req.Response{status: 200, private: %{acc_halt: true, acc: acc}}} ->
        {:ok, acc}

      {:ok, %Req.Response{status: 200, private: %{past_deadline: true}} = resp} ->
        retry.("deadline", "the stream made no progress", retry_after_ms(resp), attempts(), false)

      {:ok, %Req.Response{status: 200} = resp} ->
        acc = Map.get(resp.private, :acc, init_acc)

        case retry_if.(acc) do
          :ok ->
            {:ok, acc}

          # Spec 51 §6.1: an in-band error the provider calls transient goes
          # through the same retry as a 529 — the on_retry closure already
          # resets the half-streamed text.
          {:retry, reason} ->
            retry.(
              reason,
              "in-band " <> reason,
              retry_after_ms(resp),
              attempts(),
              patient?(reason, nil, acc)
            )
        end

      # A model the provider does not serve is not there on the next attempt
      # either, whatever status says so, and nobody else has to wait for it.
      {:ok, %Req.Response{status: status} = resp}
      when status in @retry_statuses and kind != :model_missing ->
        retry.(
          reason_for(status),
          "HTTP #{status}",
          retry_after_ms(resp),
          attempts(),
          patient?(nil, status, resp)
        )

      {:ok, %Req.Response{status: status} = resp}
      when status >= 500 and kind != :model_missing ->
        retry.(
          "server",
          "HTTP #{status}",
          retry_after_ms(resp),
          attempts(),
          patient?(nil, status, resp)
        )

      {:ok, %Req.Response{status: status} = resp} ->
        # cli020 L2: the key this request carried goes before the snippet is
        # cut (a cut key no longer matches), whatever its length.
        words = redact_key(error_body(resp), credentials(headers))
        {:error, kind, failure_text(kind, status, name, body["model"], words)}

      {:error, exception} ->
        case wait_for_network(exception, url, cooldown_key, name, clock) do
          # The try cost nothing, so it does not count as one of the attempts.
          {:ok, clock} ->
            next.(clock, attempt)

          {:error, _kind, _message} = error ->
            error

          :no ->
            retry.(
              transport_reason(exception),
              Exception.message(exception),
              nil,
              max_for(exception),
              false
            )
        end
    end
  end

  # A provider that has answered before is waited for while no connection to it can be made,
  # inside the same budget as a rate limit. Nothing was sent then, so trying again costs
  # nothing. Everything else stays with the attempts above: a connection that broke later may
  # have been paid for, a provider that never answered may be a mistyped address, and a server
  # on this machine that is off stays off.
  #
  # The sleep is this process's own, so ending the op's task ends the wait at once. The slot of
  # the gate is free meanwhile. No cooldown is raised: that is the provider's word to all its
  # callers, and this is only what one of them found.
  defp wait_for_network(exception, url, key, name, clock) do
    if waits_for_network?(exception, url, key, clock) do
      waits = Map.get(clock, :network_waits, 0)
      planned = min(backoff_ms(waits + 1), @max_network_sleep)
      # The try itself counts too: one that runs into the connect timeout takes as long as
      # the sleep after it.
      tried = System.monotonic_time(:millisecond) - last_progress(clock.started)
      left = rate_limit_patience_ms() - Map.get(clock, :rl_spent, 0) - tried - planned

      cond do
        left >= 0 ->
          Process.put(@network_line_key, @network_wait <> " · " <> left_text(left))
          notice_wait(nil)
          sleep_without_slot(clock, planned, tried + planned, name)

        waits > 0 ->
          {:error, :network, no_network_text(name, exception, clock)}

        true ->
          :no
      end
    else
      :no
    end
  end

  @doc "Whether the detail of a call's node says that the call waits for the network."
  @spec network_wait?(String.t() | nil) :: boolean()
  def network_wait?(detail), do: String.starts_with?(detail || "", @network_wait)

  defp waits_for_network?(%{reason: reason}, url, key, clock) when reason in @network_reasons do
    clock.waits_for_network? and Process.get(@no_retry_key) != true and
      Process.get(@connection_key) == :unreached and not this_machine?(url) and
      Gate.answered?(key, origin(URI.parse(url)))
  end

  defp waits_for_network?(_exception, _url, _key, _clock), do: false

  defp sleep_without_slot(clock, planned, spent, name) do
    slept =
      LLM.without_slot(fn -> sleep_fun().(planned) end,
        on_wait: fn -> notice_wait("in line for a free #{name} slot") end,
        on_acquired: fn -> notice_wait(nil) end
      )

    with {:ok, queued} <- slept do
      {:ok,
       clock
       # Waiting for a free slot is not the call's own time either, but it is no wait for
       # the network.
       |> extend_hard(spent + queued)
       |> add_spent(spent)
       |> Map.update(:network_waits, 1, &(&1 + 1))
       |> Map.update(:network_waited, spent, &(&1 + spent))}
    end
  end

  # `Error.classify/3` and `Workflows.Runner.infrastructure?/1` read this text back as a
  # failure of the network.
  defp no_network_text(name, exception, clock) do
    why =
      if exception.reason in [:timeout, :etimedout],
        do: "it could not be made in time",
        else: Exception.message(exception)

    "No network connection to #{name} after waiting #{format_span(clock.network_waited)} " <>
      "for one: #{why}. Nothing was sent in that time."
  end

  # A server on this machine: the loopback names and addresses, and the address a server
  # prints when it listens on all of them. Read as the connection reads it, which takes an
  # address in its short forms too (`127.1`).
  defp this_machine?(url) do
    host = url |> URI.parse() |> Map.get(:host) |> to_string() |> String.downcase()

    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, last}} -> last in [0, 1]
      {:ok, {0, 0, 0, 0, 0, 0xFFFF, high, _}} -> div(high, 256) == 127
      {:ok, _address} -> false
      {:error, _name} -> host |> String.trim_trailing(".") |> localhost?()
    end
  end

  defp localhost?(name), do: name == "localhost" or String.ends_with?(name, ".localhost")

  # The kind of an answer that is not a 200. Only the provider's own words are
  # classified: the sentence made of a 404 says "model" whatever was not found.
  defp refused_kind({:ok, %Req.Response{status: status, private: private}}) when status != 200,
    do: Error.classify(status, nil, Map.get(private, :err_body, ""))

  defp refused_kind(_result), do: nil

  # pass76 llm-cooldown-patience: which failures are waited out. A 429, a 529
  # and the in-band `rate_limit_error` / `overloaded_error` are; a 500 is not
  # (it keeps its 5 attempts), and a 429 whose body names a quota or credit
  # balance is a usage limit that waiting does not cure. A one-shot probe
  # (`no_retry_key`) never waits.
  #
  # pass76 fix-m3-rate-limit (M3-R1-006): `:signal` is a rate-limit/overload
  # answer this caller will not wait out (a one-shot probe); it still tells
  # the other callers of the provider to hold back.
  defp patient?(reason, status, source) do
    cond do
      not patient_failure?(reason, status, source) -> false
      Process.get(@no_retry_key) == true -> :signal
      true -> :patient
    end
  end

  defp patient_failure?(nil, status, %Req.Response{} = resp) when status in [429, 529],
    do: Error.classify(status, nil, Map.get(resp.private, :err_body, "")) != :usage_limit

  defp patient_failure?("rate limit", nil, _acc), do: true
  defp patient_failure?(_reason, nil, %{error_type: "overloaded_error"}), do: true
  # pass76 fix-m3-rate-limit (M3-R1-008): an OpenAI-compatible in-band
  # `{"error": {"code": 529}}` is the same overload an Anthropic
  # `overloaded_error` is; a plain 5xx code keeps its 5 attempts.
  defp patient_failure?(_reason, nil, %{error_code: 529}), do: true
  defp patient_failure?(_reason, _status, _source), do: false

  defp rate_limit_patience_ms do
    case Application.get_env(:swarm_code_daemon, :llm_rate_limit_patience_ms, 1_800_000) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> 1_800_000
    end
  end

  # One provider (a provider id, else the URL origin — the same key the
  # concurrency gate uses) shares one cooldown.
  defp cooldown_key(id, _url) when is_binary(id), do: id

  defp cooldown_key(_id, url) do
    case URI.parse(url) do
      %URI{scheme: s, host: h, port: p} when is_binary(h) -> {s, h, p}
      _ -> url
    end
  end

  # Waits for the key's cooldown before a request. The wait is this process's
  # own `sleep_fun` call, so killing the op task ends it at once. A wait for
  # a cooldown another call raised counts against the patience and extends
  # the hard cap, like our own backoff. `own_until` is the cooldown this call
  # already slept through, so it is not waited out twice.
  #
  # pass76 fix-m3-rate-limit (M3-R1-005): every wait, and every extension a
  # sibling adds while this call sleeps, must fit in the call's remaining
  # patience; one that does not ends the call before it sleeps or sends.
  defp await_cooldown(clock, key) do
    {result, clock, waited} = cooldown_wait(clock, key, Map.get(clock, :own_until), 0)
    if waited > 0, do: notice_wait(nil)
    {result, clock}
  end

  defp cooldown_wait(clock, key, slept_until, waited) do
    now = System.monotonic_time(:millisecond)
    until = Gate.cooldown_until(key)

    cond do
      is_nil(until) or until <= now or (slept_until != nil and until <= slept_until) ->
        {:ok, clock, waited}

      until - now > rate_limit_patience_ms() - Map.get(clock, :rl_spent, 0) ->
        {:exhausted, clock, waited}

      true ->
        remaining = until - now
        notice_wait("rate limited · retrying at " <> wall_time(remaining))
        sleep_fun().(remaining)
        clock = clock |> extend_hard(remaining) |> add_spent(remaining)
        cooldown_wait(clock, key, until, waited + remaining)
    end
  end

  # The patience spent is per provider call: with a call clock open it lives
  # in the clock, so a capability re-attempt (its own `stream_post/10`)
  # continues the budget instead of restarting it.
  defp add_spent(clock, ms) do
    clock = Map.update(clock, :rl_spent, ms, &(&1 + ms))
    carry_call_scope(%{rl_spent: clock.rl_spent})
    clock
  end

  defp put_own_until(clock, until) do
    carry_call_scope(%{own_until: until})
    Map.put(clock, :own_until, until)
  end

  defp carry_call_scope(fields) do
    case Process.get(@call_clock_key) do
      %{} = scope -> Process.put(@call_clock_key, Map.merge(scope, fields))
      _ -> :ok
    end
  end

  defp patience_exhausted(name, reason, message, spent, patience, attempt) do
    text =
      "#{name} is still rate limited after #{format_span(spent)} (patience " <>
        "#{format_span(patience)} spent, #{attempt} attempts): " <> message

    {:error, Error.classify(nil, reason, text), text}
  end

  defp wall_time(remaining_ms) do
    :calendar.local_time()
    |> NaiveDateTime.from_erl!()
    |> NaiveDateTime.add(div(remaining_ms + 999, 1000))
    |> Calendar.strftime("%H:%M:%S")
  end

  @wait_notice_key :swarm_code_llm_wait_notice

  @doc false
  def wait_notice_key, do: @wait_notice_key

  # `LLM.stream/2` stores a 1-arity fun here for the call: a detail string
  # while waiting, nil when the wait is over.
  #
  # A call that has not got through to the network can have to wait for something else before it
  # tries again. The line names both then, and goes on after that wait (`network_wait?/1`).
  defp notice_wait(words) do
    detail =
      case Process.get(@network_line_key) do
        nil -> words
        line -> if words, do: @network_wait <> " · " <> words, else: line
      end

    case Process.get(@wait_notice_key) do
      fun when is_function(fun, 1) -> fun.(detail)
      _ -> :ok
    end
  end

  defp extend_hard(clock, ms) do
    if is_map(Process.get(@call_clock_key)) do
      Process.put(@call_clock_key, Map.update!(Process.get(@call_clock_key), :hard, &(&1 + ms)))
    end

    %{clock | hard: clock.hard + ms}
  end

  defp format_span(ms) when ms >= 60_000, do: "#{div(ms, 60_000)} min"
  defp format_span(ms), do: "#{div(ms, 1000)} s"

  defp left_text(ms) when ms >= 60_000, do: "#{div(ms, 60_000)}m left"
  defp left_text(ms), do: "#{max(div(ms, 1000), 0)}s left"

  # cli020 L2: the byte ceiling holds while a response is read (an
  # unterminated SSE event or an error body included), not after it is all in
  # memory; past it the read stops and the call fails.
  defp bounded(into, max_bytes) do
    fn {:data, data}, {req, resp} ->
      received = Map.get(resp.private, :received_bytes, 0) + byte_size(data)
      resp = %{resp | private: Map.put(resp.private, :received_bytes, received)}

      if received > max_bytes,
        do: {:halt, {req, %{resp | private: Map.put(resp.private, :response_too_large, true)}}},
        else: into.({:data, data}, {req, resp})
    end
  end

  # cli020 L2 (the live runtime's transport, kept): Finch's `receive_timeout`
  # restarts on every chunk, so a keep-alive followed by silence, or a socket
  # that goes quiet mid-answer, outlived the deadline by up to one
  # `receive_timeout` (at least a second). The request runs in an owned
  # process; this one relays each chunk to the `into` callback — in this
  # process, so the progress keys, the retry state and the caller's `on_event`
  # stay here — and stops waiting at `deadline_at/1` itself, on the monotonic
  # clock (it pauses while the Mac sleeps). A guardian kills the transport if
  # its owner dies, and the owner kills it on every way out, so the socket
  # closes with the call.
  #
  # The request never crosses back: a message is copied whole, and the request is
  # the whole conversation, so sending it with every chunk made a long history
  # stream many times slower. The transport keeps it, the owner keeps what the
  # callback stores in the response's `private` (the answer so far), and what
  # goes between them is the chunk, the bare response and `:cont` or `:halt`.
  defp owned_request(method, url, options, clock) do
    if System.monotonic_time(:millisecond) >= deadline_at(clock) do
      {:error, %Req.TransportError{reason: :timeout}}
    else
      start_owned_request(method, url, options, clock)
    end
  end

  defp start_owned_request(method, url, options, clock) do
    owner = self()
    token = make_ref()
    callback = Keyword.fetch!(options, :into)

    {worker, monitor} =
      spawn_monitor(fn ->
        transport = self()
        Process.put(@connection_key, {owner, token})

        guardian =
          spawn(fn ->
            owner_monitor = Process.monitor(owner)
            transport_monitor = Process.monitor(transport)

            receive do
              {:DOWN, ^owner_monitor, :process, ^owner, _} -> Process.exit(transport, :kill)
              {:DOWN, ^transport_monitor, :process, ^transport, _} -> :ok
            end
          end)

        relay = fn data, {req, resp} ->
          send(owner, {token, :chunk, data, resp})

          receive do
            {^token, :continue, tag} -> {tag, {req, Req.Response.put_private(resp, :held, true)}}
          end
        end

        try do
          result = Req.request(request(url), Keyword.merge(options, method: method, into: relay))
          send(owner, {token, :result, result})
        rescue
          exception -> send(owner, {token, :raised, exception, __STACKTRACE__})
        after
          Process.exit(guardian, :kill)
        end
      end)

    try do
      await_request(worker, monitor, token, callback, clock, %{})
    after
      Process.exit(worker, :kill)

      receive do
        {:DOWN, ^monitor, :process, ^worker, _} -> :ok
      end

      flush_request(token)
    end
  end

  # `held` is the `private` of the answer being read. An answer that has not been
  # through the callback yet (the next one of a redirect) starts with its own.
  defp await_request(worker, monitor, token, callback, clock, held) do
    remaining = max(deadline_at(clock) - System.monotonic_time(:millisecond), 0)

    receive do
      {^token, :connection, state} ->
        connection_is(state)
        await_request(worker, monitor, token, callback, clock, held)

      # The callback may move the idle deadline; the next wait reads it again.
      {^token, :chunk, data, resp} ->
        {tag, {nil, resp}} = callback.(data, {nil, with_held(resp, held)})
        send(worker, {token, :continue, tag})
        await_request(worker, monitor, token, callback, clock, resp.private)

      {^token, :result, {:ok, resp}} ->
        {:ok, with_held(resp, held)}

      {^token, :result, result} ->
        result

      {^token, :raised, exception, stacktrace} ->
        raised(exception, stacktrace)

      {:DOWN, ^monitor, :process, ^worker, _reason} = down ->
        # Keep cleanup's single monitor settlement path, including unexpected exits.
        send(self(), down)
        {:error, %Req.TransportError{reason: :closed}}
    after
      remaining -> {:error, %Req.TransportError{reason: :timeout}}
    end
  end

  defp with_held(%Req.Response{private: %{held: true}} = resp, held), do: %{resp | private: held}
  defp with_held(resp, _held), do: resp

  # Once a request went out, a later connection that fails (after a redirect) does not take
  # that back.
  defp connection_is(:sent) do
    Process.put(@connection_key, :sent)
    if Process.delete(@network_line_key), do: notice_wait(nil)
  end

  defp connection_is(:unreached),
    do: if(Process.get(@connection_key) != :sent, do: Process.put(@connection_key, :unreached))

  @doc false
  def connection_watch, do: {__MODULE__, :connection_watch}

  @doc """
  Makes Finch's own word about each connection reach the call it belongs to; `LLM.Gate` calls
  this when it starts.

  An error alone does not say whether the request went out: a `:timeout` or an `:ehostunreach`
  comes from a connection that could not be made and from one that was being read. Finch runs
  these events in the process that sends the request, so they are told apart there. A request
  that is not one of `owned_request/4` has no owner to tell.
  """
  @spec watch_connections() :: :ok
  def watch_connections do
    events = [[:finch, :connect, :stop], [:finch, :send, :start]]
    _ = :telemetry.attach_many(connection_watch(), events, &__MODULE__.connection_event/4, nil)
    :ok
  end

  @doc false
  def connection_event([:finch, :connect, :stop], _measured, %{error: _reason}, _config),
    do: tell_owner(:unreached)

  def connection_event([:finch, :send, :start], _measured, _meta, _config), do: tell_owner(:sent)
  def connection_event(_event, _measured, _meta, _config), do: :ok

  defp tell_owner(state) do
    case Process.get(@connection_key) do
      {owner, token} -> send(owner, {token, :connection, state})
      _none -> :ok
    end
  end

  defp flush_request(token) do
    receive do
      {^token, :connection, _} -> flush_request(token)
      {^token, :chunk, _, _} -> flush_request(token)
      {^token, :result, _} -> flush_request(token)
      {^token, :raised, _, _} -> flush_request(token)
    after
      0 -> :ok
    end
  end

  # pass74 (spec 74) BUGS-50: a pool checkout that times out *raises* out of
  # Finch (`Finch.HTTP1.Pool.request/6` reraises the NimblePool exit as a
  # RuntimeError) and nothing between Req and here rescued it, so the 51st
  # concurrent stream crashed its op as a SwarmCode bug. It is a transport
  # failure: it goes down the "network" retry like a refused connection.
  # cli020 L2: it is raised in the transport process now; anything else it
  # raised is raised again here, in the caller, as before.
  defp raised(%RuntimeError{message: "Finch was unable to provide a connection" <> _}, _trace),
    do: {:error, %Req.TransportError{reason: :pool_timeout}}

  defp raised(exception, stacktrace), do: reraise(exception, stacktrace)

  @doc false
  # cli020 L2: `:llm_max_response_bytes` (tests set it small).
  def max_response_bytes,
    do: Application.get_env(:swarm_code_daemon, :llm_max_response_bytes, 16_777_216)

  # cli020 L2: the credentials a request carried, as the provider could echo them.
  defp credentials(headers) do
    for {name, value} <- headers,
        String.downcase(name) in ["authorization", "x-api-key"],
        do: String.replace_prefix(value, "Bearer ", "")
  end

  # cli020 L2: an exact secret may straddle the 64 KiB retention boundary;
  # a retained prefix of a capped error body is never rendered.
  defp error_body(%Req.Response{private: private}) do
    if Map.get(private, :received_bytes, 0) >= 65_536,
      do: "[response body omitted: size limit reached]",
      else: Map.get(private, :err_body, "")
  end

  @pool_size 256
  @connect_timeout 15_000
  @max_pool_timeout 30_000

  @doc """
  pass74 (spec 74) BUGS-50: the child spec of the named LLM connection pool
  (`SwarmCode.Domain.LLM.Finch`, 256 connections per origin). While it is running
  every LLM stream uses it; without it (it is not in the application tree yet)
  `finch_options/0` asks Req for an on-demand pool of the same size, owned by
  `Req.FinchSupervisor`.
  """
  def finch_child_spec do
    {Finch, name: SwarmCode.Domain.LLM.Finch, pools: %{default: pool_options()}}
  end

  defp pool_options,
    do: [size: @pool_size, conn_opts: [transport_opts: [timeout: @connect_timeout]]]

  @doc false
  # App env `:llm_finch` (Req `finch:` options) wins — tests start a size-1 pool.
  def finch_options do
    case Application.get_env(:swarm_code_daemon, :llm_finch) do
      nil ->
        if Process.whereis(SwarmCode.Domain.LLM.Finch),
          do: [name: SwarmCode.Domain.LLM.Finch],
          else: pool_options()

      options ->
        options
    end
  end

  # pass74 (spec 74) BUGS-50: a checkout never outlives the call's own clock,
  # and never holds the op longer than 30 s before the retry gets its turn.
  defp pool_timeout(%{idle_ms: idle, hard: hard}) do
    left = min(idle, hard - System.monotonic_time(:millisecond))
    cap = Application.get_env(:swarm_code_daemon, :llm_pool_timeout, @max_pool_timeout)
    min(cap, max(left, 100))
  end

  # pass74 (spec 74) BUGS-49: a socket that went silent past `receive_timeout`
  # is the call's own deadline (kind `:timeout`), not a dropped network.
  defp transport_reason(%{reason: :timeout}), do: "timeout"
  defp transport_reason(_exception), do: "network"

  # pass74 (spec 74) BUGS-49: silence (not even a keep-alive) for the idle
  # deadline ends the attempt; never past the hard cap.
  defp receive_timeout(%{idle_ms: idle, hard: hard}) do
    left = hard - System.monotonic_time(:millisecond)
    min(120_000, max(min(idle, left), 1_000))
  end

  ## ------------------------------------------------ rate limits (spec 67 T33)

  # spec 67 T33 (G41): both APIs say on every response how much of the window is
  # gone and when it refills, and SwarmCode read only `retry-after`, only to
  # raise a backoff floor — so the first sign of a limit was a 429 mid-run.
  #
  # Three shapes are understood: a used-percent header (`…-used-percent`, what
  # Codex reads), Anthropic's `anthropic-ratelimit-<scope>-{limit,remaining,reset}`
  # and the OpenAI-compatible `x-ratelimit-{limit,remaining,reset}-<scope>`. The
  # scope that is *most* used wins, because that is the one that will 429.
  @doc false
  @spec capture_rate_limit(Req.Response.t(), String.t() | nil) :: map() | nil
  def capture_rate_limit(_resp, nil), do: nil

  def capture_rate_limit(%Req.Response{headers: headers}, provider_id) when is_map(headers) do
    case rate_limit_snapshot(headers) do
      nil ->
        nil

      snapshot ->
        # spec 74 EFFICIENCY-68: every Anthropic response carries the headers,
        # and every LiveView and the tray woke on the "ui" topic for each one.
        # The snapshot is still cached every time (a mount reads it); the
        # broadcast goes only when the chip would change, on its own topic.
        previous = SwarmCode.Domain.Cache.get({:rate_limit, provider_id})
        SwarmCode.Domain.Cache.put({:rate_limit, provider_id}, snapshot)

        if SwarmCode.Domain.LLM.rate_limit_shown(previous) !=
             SwarmCode.Domain.LLM.rate_limit_shown(snapshot),
           do:
             SwarmCode.Domain.PubSub.broadcast(
               SwarmCode.Domain.PubSub,
               SwarmCode.Domain.LLM.rate_limit_topic(),
               {:rate_limit, provider_id, snapshot}
             )

        snapshot
    end
  end

  def capture_rate_limit(_resp, _provider_id), do: nil

  @doc false
  @spec rate_limit_snapshot(map()) :: map() | nil
  def rate_limit_snapshot(headers) do
    values = for {name, value} <- headers, into: %{}, do: {String.downcase(name), first(value)}

    values
    |> scopes()
    |> Enum.map(&scope_snapshot(values, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.max_by(& &1.used_percent, fn -> nil end)
  end

  defp first([value | _]), do: to_string(value)
  defp first(value), do: to_string(value)

  @rate_prefixes ~w(anthropic-ratelimit x-ratelimit)

  # Every `<scope>` the headers speak about, in either naming order.
  defp scopes(values) do
    for {name, _value} <- values,
        prefix <- @rate_prefixes,
        String.starts_with?(name, prefix <> "-"),
        rest = String.replace_prefix(name, prefix <> "-", ""),
        scope = scope_of(rest),
        scope != nil,
        uniq: true,
        do: {prefix, scope}
  end

  defp scope_of(rest) do
    cond do
      String.ends_with?(rest, "-used-percent") -> String.replace_suffix(rest, "-used-percent", "")
      String.ends_with?(rest, "-reset-at") -> String.replace_suffix(rest, "-reset-at", "")
      String.ends_with?(rest, "-limit") -> String.replace_suffix(rest, "-limit", "")
      String.ends_with?(rest, "-remaining") -> String.replace_suffix(rest, "-remaining", "")
      String.ends_with?(rest, "-reset") -> String.replace_suffix(rest, "-reset", "")
      String.starts_with?(rest, "limit-") -> String.replace_prefix(rest, "limit-", "")
      String.starts_with?(rest, "remaining-") -> String.replace_prefix(rest, "remaining-", "")
      String.starts_with?(rest, "reset-") -> String.replace_prefix(rest, "reset-", "")
      true -> nil
    end
  end

  defp scope_snapshot(values, {prefix, scope}) do
    used =
      case number(values["#{prefix}-#{scope}-used-percent"]) do
        nil -> percent_of(values, prefix, scope)
        percent -> percent
      end

    if used do
      %{
        used_percent: min(max(used, 0.0), 100.0),
        resets_at: reset_at(values, prefix, scope),
        scope: scope
      }
    end
  end

  defp percent_of(values, prefix, scope) do
    limit = number(values["#{prefix}-#{scope}-limit"] || values["#{prefix}-limit-#{scope}"])

    remaining =
      number(values["#{prefix}-#{scope}-remaining"] || values["#{prefix}-remaining-#{scope}"])

    if is_number(limit) and is_number(remaining) and limit > 0,
      do: (limit - remaining) / limit * 100.0
  end

  defp reset_at(values, prefix, scope) do
    raw =
      values["#{prefix}-#{scope}-reset-at"] || values["#{prefix}-#{scope}-reset"] ||
        values["#{prefix}-reset-#{scope}"]

    parse_reset(raw)
  end

  # An absolute instant (Anthropic sends RFC 3339) or a duration from now
  # (`6m0s`, `30s`, `120`, `500ms` — the OpenAI-compatible shape).
  defp parse_reset(nil), do: nil

  defp parse_reset(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, at, _offset} -> at
      _error -> duration_from_now(raw)
    end
  end

  defp duration_from_now(raw) do
    seconds =
      ~r/(\d+(?:\.\d+)?)(ms|s|m|h)?/
      |> Regex.scan(raw)
      |> Enum.reduce(nil, fn
        [_all, number], acc -> add_seconds(acc, number, "s")
        [_all, number, unit], acc -> add_seconds(acc, number, unit)
        _other, acc -> acc
      end)

    if seconds, do: DateTime.add(DateTime.utc_now(), round(seconds * 1000), :millisecond)
  end

  defp add_seconds(acc, number, unit) do
    case Float.parse(number) do
      {value, _rest} -> (acc || 0) + value * unit_seconds(unit)
      :error -> acc
    end
  end

  defp unit_seconds("ms"), do: 0.001
  defp unit_seconds("m"), do: 60
  defp unit_seconds("h"), do: 3_600
  defp unit_seconds(_other), do: 1

  defp number(nil), do: nil

  defp number(value) do
    case Float.parse(to_string(value)) do
      {number, _rest} -> number
      :error -> nil
    end
  end

  # Spec 51 §6.2 (a): the provider's own `retry-after`, in milliseconds.
  # `Req.Response.get_retry_after/1`'s docstring says seconds; its body runs the
  # value through `retry_delay_in_ms/1`, and the unit is pinned by a test. An
  # unparsable HTTP-date raises in Req, hence the rescue.
  defp retry_after_ms(%Req.Response{} = resp) do
    Req.Response.get_retry_after(resp)
  rescue
    _error -> nil
  end

  # Spec 51 §6.2 (b): a permanent transport failure gets two attempts, not five.
  defp max_for(%Req.TransportError{reason: reason}), do: max_for_reason(reason)
  defp max_for(%Mint.TransportError{reason: reason}), do: max_for_reason(reason)
  defp max_for(_exception), do: attempts()

  defp max_for_reason(reason) when reason in [:nxdomain, :econnrefused],
    do: min(attempts(), @permanent_attempts)

  defp max_for_reason({:tls_alert, _detail}), do: min(attempts(), @permanent_attempts)
  defp max_for_reason(_reason), do: attempts()

  defp bounded_error(data), do: binary_part(data, 0, min(byte_size(data), 65_536))

  defp bounded_error(current, data) do
    remaining = max(65_536 - byte_size(current), 0)

    if remaining == 0,
      do: current,
      else: current <> binary_part(data, 0, min(byte_size(data), remaining))
  end

  # A stream that died mid-way is retried too — the caller is told so it can
  # drop the half-streamed text before the next attempt replaces it.
  defp notify(nil, _attempt, _reason, _of), do: :ok

  defp notify(on_retry, attempt, reason, of) do
    on_retry.(attempt, of, reason, Process.get(@got_chunk_key) == true)
    :ok
  end

  # pass 74 K4 (the CLI 0.2.0 fix S2, upstreamed): the retry status line names
  # the HTTP status when the provider answered with one (`retrying 2/5 · HTTP
  # 500`), the reason word otherwise (`stream ended early`, `network`). `reason`
  # still classifies the final error; only what the line shows changes.
  defp shown_reason(_reason, "HTTP " <> _ = message), do: message
  defp shown_reason(reason, _message), do: reason

  defp reason_for(429), do: "rate limit"
  defp reason_for(_status), do: "network"

  @spec get_json(String.t(), [{String.t(), String.t()}], String.t()) ::
          {:ok, map()} | {:error, String.t()}
  def get_json(url, headers, name) do
    # cli020 L2: the same owned transport (30 s, absolute), the byte ceiling
    # while reading, and the request's key redacted from an error body.
    max_bytes = max_response_bytes()

    into = fn {:data, data}, {req, resp} ->
      acc = Map.get(resp.private, :json_chunks, Chunks.new())

      if acc.size + byte_size(data) > max_bytes do
        {:halt, {req, %{resp | private: Map.put(resp.private, :response_too_large, true)}}}
      else
        acc = Chunks.append(acc, data)
        {:cont, {req, %{resp | private: Map.put(resp.private, :json_chunks, acc)}}}
      end
    end

    clock = %{deadline: System.monotonic_time(:millisecond) + 30_000}
    options = [headers: headers, retry: false, receive_timeout: 30_000, into: into]
    result = owned_request(:get, url, options, clock)
    Process.delete(@connection_key)

    case result do
      {:ok, %Req.Response{private: %{response_too_large: true}}} ->
        {:error, "#{name} response exceeded #{max_bytes} bytes"}

      {:ok, %Req.Response{status: 200, private: private}} ->
        case Jason.decode(json_body(private)) do
          {:ok, %{} = json} -> {:ok, json}
          _other -> {:error, "#{name} returned a non-JSON response"}
        end

      {:ok, %Req.Response{status: status, private: private}} ->
        body = redact_key(json_body(private), credentials(headers))
        {:error, status_message(status, name, body)}

      {:error, exception} ->
        {:error, "#{name} request failed: " <> Exception.message(exception)}
    end
  end

  # `Error.classify/3` reads this sentence back to `:model_missing`.
  defp failure_text(:model_missing, status, name, model, words) when is_binary(model) do
    ~s(The model "#{model}" is not available from #{name}. ) <>
      "Choose another model, then Retry. (HTTP #{status}: #{snippet(words)})"
  end

  defp failure_text(_kind, status, name, _model, words), do: status_message(status, name, words)

  @doc false
  def status_message(401, name, _body),
    do: "Unauthorized (401): check the API key for provider \"#{name}\""

  def status_message(404, name, _body),
    do: "Not found (404): check the base URL or model for provider \"#{name}\""

  def status_message(403, name, body), do: "Forbidden (403) from #{name}: #{snippet(body)}"

  def status_message(status, name, body) when status in [400, 422],
    do: "Bad request (#{status}) from #{name}: #{snippet(body)}"

  # spec 60 T10
  def status_message(status, name, _body) when status in 301..308,
    do:
      "Redirected (#{status}) to another origin by #{name}: set the base URL to the final address"

  def status_message(status, name, body), do: "HTTP #{status} from #{name}: #{snippet(body)}"

  # Shorter than this is not a credential, it is a flag: `1`, `true`, `json`.
  @min_secret 8

  # Spec 13 §11 A-13: a provider that echoes the Authorization header back in
  # its error body must not put the key in the transcript, the logs or a
  # screenshot.
  @doc false
  def redact(text) do
    text
    |> to_string()
    |> then(&Regex.replace(~r/sk-[A-Za-z0-9_\-]{4,}/, &1, "sk-***"))
    |> then(&Regex.replace(~r/Bearer\s+[A-Za-z0-9_\-\.]{4,}/i, &1, "Bearer ***"))
  end

  @doc """
  `redact/1`, plus the exact values the caller knows are secret (spec 33 §3).

  The patterns above only catch credentials that *look* like one. An MCP server
  is configured with arbitrary header and environment values — a bare
  `glpat-…`, a session cookie — and a server that echoes its own request back
  in an error body would put them in the transcript. Longest first, so a secret
  that contains another is replaced whole.
  """
  @spec redact(term(), [String.t()]) :: String.t()
  def redact(text, secrets) when is_list(secrets) do
    redact_prepared(text, prepare_secrets(secrets))
  end

  @doc """
  Normalizes a secret list once for repeated `redact_prepared/2` calls.
  """
  @spec prepare_secrets([term()]) :: [String.t()]
  def prepare_secrets(secrets) when is_list(secrets) do
    secrets
    |> Enum.map(&to_string/1)
    |> Enum.filter(&(byte_size(&1) >= @min_secret))
    |> Enum.uniq()
    |> Enum.sort_by(&(-byte_size(&1)))
  end

  @doc """
  `redact/1`, plus exact values pre-normalized by `prepare_secrets/1`.
  """
  @spec redact_prepared(term(), [String.t()]) :: String.t()
  def redact_prepared(text, prepared) when is_list(prepared) do
    prepared
    |> Enum.reduce(to_string(text), &String.replace(&2, &1, "[REDACTED]"))
    |> redact()
  end

  @doc """
  cli020 L2: `redact/2` for the keys a provider request carried — every
  non-empty key, whatever its length. `@min_secret` exists for MCP
  environment values (a `1` flag is not a secret); a provider's API key is
  one, however short.
  """
  @spec redact_key(term(), [String.t()]) :: String.t()
  def redact_key(text, keys) when is_list(keys) do
    keys
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort_by(&(-byte_size(&1)))
    |> Enum.reduce(to_string(text), &String.replace(&2, &1, "[REDACTED]"))
    |> redact()
  end

  defp snippet(body) do
    body |> to_string() |> redact() |> String.replace(~r/\s+/, " ") |> String.slice(0, 300)
  end

  defp json_body(private),
    do: private |> Map.get(:json_chunks, Chunks.new()) |> Chunks.to_string()

  # Jittered backoff: two agents that hit the same 429 do not come back in step.
  # Spec 51 §6.2 (a): the provider's `retry-after` raises the floor — asking
  # again before it expires only earns another 429 — and 90 s caps the lot.
  @doc false
  def backoff_ms(attempt, hint_ms \\ nil) do
    base = Enum.at(@retry_delays, attempt - 1, List.last(@retry_delays))
    jittered = round(base * (0.75 + :rand.uniform() * 0.5))
    min(max(jittered, hint_ms || 0), @max_sleep)
  end

  @doc false
  def sleep_fun, do: Application.get_env(:swarm_code_daemon, :llm_retry_sleep, &Process.sleep/1)
end
