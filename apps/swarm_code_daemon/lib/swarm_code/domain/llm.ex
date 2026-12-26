defmodule SwarmCode.Domain.LLM do
  @moduledoc """
  Provider-neutral facade for streaming LLM calls.

  Transport failures are retried inside `SwarmCode.Domain.LLM.HTTP` (spec 11 §7.3);
  every retry is announced to the caller's `on_event` as
  `{:retry, attempt, of, reason}` so the op node can show `retrying 2/5 ·
  network`, and a retry that follows a half-streamed answer first emits
  `{:text_reset}` so the UI drops the partial text.
  """

  alias SwarmCode.Domain.LLM.{Gate, Request}
  alias SwarmCode.Domain.Providers.Provider

  def provider_module(kind) when is_binary(kind) do
    Application.get_env(:swarm_code_daemon, :llm_providers, %{})[kind]
  end

  def provider_module(_), do: nil

  @doc """
  Streams `request`.

  spec 67 T30 (G42): a failure is `{:error, kind, message}` from the two real
  providers — `kind` is one of `SwarmCode.Domain.LLM.Error.kinds/0` — and stays
  `{:error, message}` from anything that only produces text (`LLM.Fake`, an
  unknown provider kind). Every caller has to take both; `LLM.Error.of/1` and
  `LLM.Error.message/1` read either.
  """
  @spec stream(Request.t(), (term() -> any()) | nil) ::
          {:ok, term()} | {:error, atom(), String.t()} | {:error, String.t()}
  def stream(%Request{provider: p} = request, on_event) do
    on_event = on_event || fn _ -> :ok end

    case provider_module(p.kind) do
      nil -> {:error, :provider, "unknown provider kind: " <> p.kind}
      mod -> gated(p, on_event, fn -> mod.stream(request, on_event) end)
    end
  end

  # The gate's key and the slot this process holds.
  @slot_key {__MODULE__, :slot}

  # pass76 llm-gate: one slot per provider call, taken before the provider
  # module opens its call clock so a wait never eats the call's deadline.
  defp gated(provider, on_event, fun) do
    name = Map.get(provider, :name) || "provider"
    key = gate_key(provider)

    opts = [
      on_wait: fn -> on_event.({:gate_wait, "waiting for a free #{name} slot"}) end,
      on_acquired: fn -> on_event.({:gate_acquired}) end
    ]

    case Gate.acquire(key, opts) do
      {:ok, ref} ->
        Process.put(@slot_key, {key, ref})

        # pass76 llm-cooldown-patience: a wait for the provider's rate-limit
        # cooldown shows on the node through the same two events as a gate wait.
        Process.put(SwarmCode.Domain.LLM.HTTP.wait_notice_key(), fn
          nil -> on_event.({:gate_acquired})
          detail -> on_event.({:gate_wait, detail})
        end)

        try do
          fun.()
        after
          Process.delete(SwarmCode.Domain.LLM.HTTP.wait_notice_key())
          # Not always the slot from above: `without_slot/1` takes a new one.
          {_key, held} = Process.delete(@slot_key)
          Gate.release(held)
        end

      {:error, :stopped} ->
        gate_stopped()
    end
  end

  defp gate_stopped, do: {:error, :provider, "the LLM concurrency gate is not running"}

  @doc """
  Runs `wait` without the provider slot this process holds and takes a slot again after it, so
  calls that only wait do not keep others out for that long. Answers how many ms it queued for
  the new slot. `notices` are the `:on_wait` and `:on_acquired` of `Gate.acquire/2` for that.
  """
  @spec without_slot((-> any()), keyword()) ::
          {:ok, non_neg_integer()} | {:error, atom(), String.t()}
  def without_slot(wait, notices) do
    case Process.get(@slot_key) do
      nil ->
        wait.()
        {:ok, 0}

      {key, ref} ->
        Gate.release(ref)
        wait.()
        asked = System.monotonic_time(:millisecond)

        case Gate.acquire(key, notices) do
          {:ok, ref} ->
            Process.put(@slot_key, {key, ref})
            {:ok, System.monotonic_time(:millisecond) - asked}

          {:error, :stopped} ->
            gate_stopped()
        end
    end
  end

  @doc false
  def gate_key(%{id: id}) when is_binary(id), do: id

  def gate_key(%{base_url: url}) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: s, host: h, port: p} when is_binary(h) -> {s, h, p}
      _ -> url
    end
  end

  def gate_key(provider), do: Map.get(provider, :name, :unknown)

  @doc """
  The node detail of a transport retry: `retrying 2/5 · HTTP 500`. A rate limit
  is retried past the usual attempts (the patience budget), where `7/5` would
  read wrong, so past the last attempt only the count shows: `retrying 7 ·
  HTTP 429 · 25m left`.
  """
  @spec retry_detail(pos_integer(), pos_integer(), String.t()) :: String.t()
  def retry_detail(attempt, of, reason) when attempt > of, do: "retrying #{attempt} · #{reason}"
  def retry_detail(attempt, of, reason), do: "retrying #{attempt}/#{of} · #{reason}"

  @doc """
  The `on_retry` callback the HTTP layer calls before it sleeps: it turns a
  retry into the two events every caller already understands.
  """
  @spec on_retry((term() -> any())) :: (pos_integer(), pos_integer(), String.t(), boolean() ->
                                          any())
  def on_retry(on_event) do
    on_event = on_event || fn _ -> :ok end

    fn attempt, of, reason, mid_stream? ->
      if mid_stream? do
        on_event.({:text_reset})
        on_event.({:reasoning_reset})
      end

      on_event.({:retry, attempt, of, reason})
    end
  end

  @doc """
  One attempt, no transport retries — the watchdog probe (spec 11 §7.4) must
  fail fast instead of sitting in a three-minute backoff.

  spec 67 T30: this one is deliberately 2-tuple only. Its caller
  (`Workflows.Runner.Watchdog`) matches `{:error, message}` and has no use for
  the kind.
  """
  @spec stream_once(Request.t(), (term() -> any()) | nil) :: {:ok, term()} | {:error, String.t()}
  def stream_once(%Request{} = request, on_event) do
    Process.put(SwarmCode.Domain.LLM.HTTP.no_retry_key(), true)

    case stream(request, on_event) do
      {:error, kind, message} when is_atom(kind) -> {:error, message}
      other -> other
    end
  after
    Process.delete(SwarmCode.Domain.LLM.HTTP.no_retry_key())
  end

  @doc """
  The last rate-limit snapshot this provider's responses carried (spec 67 T33):
  `%{used_percent: float, resets_at: DateTime.t() | nil, scope: String.t()}`,
  or `nil` when no response has named one yet.
  """
  @spec rate_limit(String.t() | nil) :: map() | nil
  def rate_limit(nil), do: nil
  def rate_limit(provider_id), do: SwarmCode.Domain.Cache.get({:rate_limit, provider_id})

  @doc """
  spec 74 EFFICIENCY-68: the topic `{:rate_limit, provider_id, snapshot}`
  travels on — its own, not `"ui"`, so only the window that shows the chip
  wakes — and only when what the chip shows changed (`rate_limit_shown/1`).
  """
  @spec rate_limit_topic() :: String.t()
  def rate_limit_topic, do: "rate_limits"

  @doc "Subscribes the caller to `rate_limit_topic/0`."
  @spec subscribe_rate_limits() :: :ok | {:error, term()}
  def subscribe_rate_limits,
    do: SwarmCode.Domain.PubSub.subscribe(SwarmCode.Domain.PubSub, rate_limit_topic())

  @doc """
  spec 74 EFFICIENCY-68: what the rate-limit chip shows for a snapshot — nil
  under 80 % (no chip), else its scope, whole percent and reset minute.
  """
  @spec rate_limit_shown(map() | nil) :: {String.t(), integer(), term()} | nil
  def rate_limit_shown(%{used_percent: used} = snapshot) when is_number(used) and used >= 80 do
    minute =
      case snapshot[:resets_at] do
        %DateTime{} = at -> DateTime.to_unix(at, :second) |> div(60)
        _none -> nil
      end

    {snapshot[:scope], round(used), minute}
  end

  def rate_limit_shown(_snapshot), do: nil

  def list_models(%Provider{kind: kind} = provider) do
    case provider_module(kind) do
      nil -> {:error, "unknown provider kind: " <> kind}
      mod -> mod.list_models(provider)
    end
  end

  # spec 66 T14: the four shapes "this prompt does not fit" takes on the two
  # APIs SwarmCode speaks — Anthropic's `prompt is too long: N tokens > M
  # maximum` and `input length and max_tokens exceed context limit`, OpenAI's
  # `context_length_exceeded` code and its `maximum context length is N tokens`
  # sentence. Gateways pass the provider's own text through, so the phrase is a
  # more reliable signal than the status code.
  @context_overflow [
    "prompt is too long",
    "context_length_exceeded",
    "context length exceeded",
    "maximum context length",
    "exceed context limit",
    "exceeds the context limit"
  ]

  @doc """
  True when a failed call failed because the request did not fit the model's
  context window (spec 66 T14).

  The classification lives here rather than inside each provider because
  `Engine.Operation` stringifies whatever a provider returns before the agent
  ever sees it, so an `{:error, {:context_overflow, …}}` tuple could not survive
  the trip; the message text does.
  """
  @spec context_overflow?(term()) :: boolean()
  def context_overflow?(message) do
    text = message |> to_string() |> String.downcase()
    Enum.any?(@context_overflow, &String.contains?(text, &1))
  end
end
