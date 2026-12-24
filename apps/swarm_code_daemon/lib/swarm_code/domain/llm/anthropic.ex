defmodule SwarmCode.Domain.LLM.Anthropic do
  @moduledoc """
  Client for the Anthropic Messages API: event-typed SSE streaming, `tool_use` block
  assembly, cumulative usage, model listing.
  """
  @behaviour SwarmCode.Domain.LLM.Provider

  alias SwarmCode.Domain.LLM.{Chunks, HTTP, ProviderCaps, Request, Result, SSE, ToolArgs}

  @anthropic_version "2023-06-01"

  @impl true
  # cli020 L2: one clock for the whole call, its re-attempts included.
  def stream(%Request{} = r, on_event),
    do: HTTP.with_call_clock(fn -> do_stream(r, on_event) end)

  defp do_stream(%Request{} = r, on_event) do
    # pass74 (spec 74) BUGS-28: whether this request carried the cache markers
    # and the fallback beta is read before it goes out. Reading the live caps
    # when the 400 comes back meant a concurrent sibling that had already
    # remembered the rejection left this one without its one-shot retry.
    sent_cache? = cache?(r)
    sent_fallbacks? = fallbacks?(r)
    # pass 80 W1: the level this request carried, read before it goes out (same rule).
    sent_level = SwarmCode.Domain.LLM.Efforts.level(r)

    case attempt(r, on_event) do
      # A missing model is not a parameter the server refused, though its name may
      # hold one ("…-thinking"): no other request to it helps.
      {:error, :model_missing, _message} = error ->
        error

      {:error, _kind, message} = error ->
        cond do
          # Spec 30 §1.4: the request carried continuation state the server would
          # not take (a trimmed history, a model without extended thinking, an
          # older gateway). Rather than fail the turn, drop the state and the
          # thinking parameter and ask once more — the same shape as the
          # OpenAI-compatible `reasoning_effort` fallback.
          thinking_rejected?(message, r) ->
            # pass74 (spec 74) EFFICIENCY-41: with no continuation state in
            # the request, what this model refused is remembered, so the next
            # turn does not pay the 400. pass 80 W1: only as wide as the 400
            # says (`thinking_refusal/1`): the `thinking` key, one level, or nothing.
            blocks? = Enum.any?(r.messages, &(Map.get(&1, :provider_blocks, []) != []))
            if not blocks?, do: remember_thinking_refusal(r, sent_level, message)

            # The "continuation state" label keys the history strip (`Operation`).
            SwarmCode.Domain.LLM.on_retry(on_event).(
              1,
              1,
              if(blocks?, do: "continuation state", else: "thinking not accepted"),
              true
            )

            attempt(without_thinking(r), on_event)

          # Spec 51 §6.4: a gateway in front of the Messages API that does not
          # know `cache_control` 400s on it. Ask once more without the markers,
          # and remember that for the rest of the session the way
          # `remember_no_effort/1` does on the OpenAI side (spec 67 B37: the
          # flag lives in `ProviderCaps`, not in the op task that dies with the call).
          cache_rejected?(message, sent_cache?) ->
            ProviderCaps.remember_no_cache_key(r.provider)
            SwarmCode.Domain.LLM.on_retry(on_event).(1, 1, "prompt cache", true)
            attempt(r, on_event)

          # Spec 53b §3: same shape for the server-side fallback beta.
          # A gateway that does not know `fallbacks` must not cost the turn.
          fallback_rejected?(message, sent_fallbacks?) ->
            ProviderCaps.remember_no_fallbacks(r.provider)
            SwarmCode.Domain.LLM.on_retry(on_event).(1, 1, "refusal fallback", true)
            attempt(r, on_event)

          true ->
            error
        end

      ok ->
        ok
    end
  end

  # Spec 51 §6.4: the "this server does not do prompt caching" flag is per
  # provider row, in `ProviderCaps` (spec 67 B37).
  # pass74 (spec 74) EFFICIENCY-42: a one-shot request writes no cache.
  defp cache?(%Request{cache: :none}), do: false
  defp cache?(%Request{provider: provider}), do: ProviderCaps.cache_key?(provider)

  @doc false
  def cache_rejected?(message, sent_cache?) do
    text = String.downcase(to_string(message))

    sent_cache? == true and String.contains?(text, "400") and
      String.contains?(text, "cache_control")
  end

  @doc false
  def thinking_rejected?(message, %Request{} = r) do
    text = String.downcase(to_string(message))

    (r.effort != nil or Enum.any?(r.messages, &(Map.get(&1, :provider_blocks, []) != []))) and
      String.contains?(text, "400") and String.contains?(text, "thinking")
  end

  # pass 80 W1: the words that make a thinking 400 a refusal (`thinking_refusal/1`).
  @thinking_refusals [
    "not supported",
    "does not support",
    "unsupported",
    "not available",
    "extra inputs are not permitted"
  ]

  @doc false
  # pass 80 W1: how far a thinking 400 without continuation state reaches. `:model` when the
  # `thinking` key itself is unknown (a gateway), `:level` when the server refused this level's
  # shape (a budget on a 4.7+ model, adaptive on a 4.5 one), nil for anything else.
  @spec thinking_refusal(term()) :: :model | :level | nil
  def thinking_refusal(message) do
    text = String.downcase(to_string(message))

    cond do
      Regex.match?(~r/(?<![\w.])thinking: extra inputs are not permitted/, text) ->
        :model

      String.contains?(text, "thinking") and
          Enum.any?(@thinking_refusals, &String.contains?(text, &1)) ->
        :level

      true ->
        nil
    end
  end

  # pass 80 W1: a refused level falls back to the model's default level from now on
  # (`Efforts.level/1`); only an unknown `thinking` key turns thinking off for the model.
  defp remember_thinking_refusal(%Request{} = r, level, message) do
    case thinking_refusal(message) do
      :model ->
        ProviderCaps.remember_no_thinking(r.provider, r.model)

      :level when is_map(level) ->
        ProviderCaps.remember_rejected_level(r.provider, r.model, level["key"])

      _other ->
        :ok
    end
  end

  defp without_thinking(%Request{} = r) do
    %{r | effort: nil, messages: Enum.map(r.messages, &Map.delete(&1, :provider_blocks))}
  end

  defp attempt(%Request{} = r, on_event) do
    on_event = on_event || fn _ -> :ok end
    name = r.provider.name
    url = base_url(r.provider) <> "/v1/messages"

    headers =
      [
        {"x-api-key", key(r.provider)},
        {"anthropic-version", @anthropic_version},
        {"content-type", "application/json"}
      ] ++ beta_headers(r)

    # Spec 53b §1: `temperature`/`top_p`/`top_k` are rejected outright
    # from Opus 4.7 on (Opus 5, Fable 5.1), so the sampling fields go on the body
    # by *model wire shape*, never unconditionally. Before this the only thing
    # that removed them was an effort level's `drop` list, which
    # `Efforts.apply/2` skips entirely for `%Request{effort: nil}` — so the
    # label request, the watchdog probe and the `without_thinking/1` retry all
    # 400'd on a current model.
    body =
      %{
        "model" => r.model,
        "max_tokens" => r.max_tokens,
        "messages" => r |> anchored_messages() |> mark_last_block(cache?(r)),
        "stream" => true
      }
      |> put_sampling(r)
      |> put_thinking(r)
      |> put_fallbacks(r)

    body = if blank?(r.system), do: body, else: Map.put(body, "system", system_block(r))
    body = if r.tools == [], do: body, else: Map.put(body, "tools", format_tools(r.tools))

    init = %{
      sse: SSE.new_pending(),
      # pass76 fix-m3-sse (M3-R1-002): set when the stream must end now; the
      # transport closes the request and does not retry.
      halt?: false,
      # pass76 fix-m3-sse (M3-R1-001): the exact key, redacted from in-band
      # error text before the heuristic masks can cut it.
      secret: key(r.provider),
      text: Chunks.new(),
      reasoning: Chunks.new(),
      # `blocks` holds the one content block that is open right now, by index;
      # `done_blocks` and `done_calls` are built newest-first and reversed once
      # (spec 30 §4).
      blocks: %{},
      done_blocks: [],
      done_calls: [],
      thinking?: false,
      signed?: true,
      usage: %{input: 0, output: 0, cache_read: 0, cache_write: 0},
      stop: nil,
      # Spec 53b §3: the refusal category rides beside the stop reason.
      stop_details: nil,
      error: nil,
      # Spec 51 §6.1: the `type` of an in-band `error` event decides whether the
      # 200 that carried it is retried.
      error_type: nil,
      # spec 55 T13 (55a A1): set by message_stop; a 200 without it is retried.
      completed?: false,
      # pass74 (spec 74) BUGS-49: content events so far; `HTTP` resets its
      # idle deadline whenever this moves (pings do not move it).
      progress: 0
    }

    on_chunk = fn data, acc -> handle_chunk(data, acc, on_event, name) end

    case HTTP.stream_post(
           url,
           headers,
           body,
           name,
           init,
           on_chunk,
           SwarmCode.Domain.LLM.on_retry(on_event),
           &retry_if/1,
           r.deadline_ms,
           # spec 67 T33 (G41): the row the rate-limit snapshot is filed under.
           provider_id(r)
         ) do
      # Spec 51 §6.10: this text becomes the op's `error` and the run's message.
      # Redact it with the key the client actually sent, not only with the
      # `sk-`/`Bearer` shapes `redact/1` can guess at.
      # spec 67 T30 (G42): with the kind the provider's own `error.type` named.
      {:ok, %{error: error} = acc} when is_binary(error) ->
        text = redact(error, r)
        {:error, SwarmCode.Domain.LLM.Error.classify(nil, acc[:error_type], text), text}

      {:ok, acc} ->
        {:ok, to_result(acc, r.model, body["max_tokens"] || r.max_tokens)}

      {:error, kind, message} ->
        {:error, kind, redact(message, r)}

      {:error, message} ->
        text = redact(message, r)
        {:error, SwarmCode.Domain.LLM.Error.classify(nil, nil, text), text}
    end
  end

  defp provider_id(%Request{provider: %{id: id}}) when is_binary(id), do: id
  defp provider_id(_request), do: nil

  # cli020 L2: the exact key, however short.
  defp redact(message, %Request{} = r), do: HTTP.redact_key(message, [key(r.provider)])

  @doc """
  The sampling fields (spec 53b §1).

  `temperature` exists only on the legacy (pre-4.6) wire shape. Opus 4.7 and
  every model after it — Opus 5, Fable 5.1 — return a 400 for
  `temperature`/`top_p`/`top_k`, whatever the effort level is, so they are put
  on the body by model rather than removed by an effort level's `drop` list.
  """
  @spec put_sampling(map(), Request.t()) :: map()
  def put_sampling(body, %Request{} = r) do
    case thinking_mode(r.model) do
      :legacy -> Map.put(body, "temperature", r.temperature)
      :adaptive -> body
    end
  end

  # Spec 51 §6.1: the Messages API documents `overloaded_error` as an event
  # inside a 200 stream — the capacity blip that used to cost an eight-worker
  # swarm every worker's history. What the API calls the caller's fault
  # (`invalid_request_error`, `authentication_error`, `permission_error`,
  # `not_found_error`) comes straight back.
  #
  # spec 55 T13 (55a A1): the body ended before `message_stop` — a proxy idle-timeout or a
  # dropped connection, not an answer. Same in-band retry as an overloaded_error.
  defp retry_if(%{error: nil, completed?: false}), do: {:retry, "stream ended early"}

  defp retry_if(%{error_type: type}) when type in ["overloaded_error", "api_error"],
    do: {:retry, "server"}

  defp retry_if(%{error_type: "rate_limit_error"}), do: {:retry, "rate limit"}
  defp retry_if(_acc), do: :ok

  @impl true
  def list_models(provider) do
    # spec 73 T76: `GET /v1/models` pages at 20 by default (limit 1–1000) and
    # the catalogue is past 20 ids, so "Fetch models" silently dropped the
    # oldest snapshots a pricing row or a workflow may be pinned to. One page
    # of 1 000 covers the catalogue.
    url = base_url(provider) <> "/v1/models?limit=1000"
    headers = [{"x-api-key", key(provider)}, {"anthropic-version", @anthropic_version}]

    case HTTP.get_json(url, headers, provider.name) do
      {:ok, %{"data" => data}} when is_list(data) ->
        {:ok, for(m <- data, is_map(m), is_binary(m["id"]), do: m["id"])}

      {:ok, _body} ->
        {:error, "unexpected models response"}

      {:error, message} ->
        {:error, message}
    end
  end

  @doc """
  Reasoning effort on the Messages API wire — the request's level merged into
  the body (spec 45 §3.4, `SwarmCode.Domain.LLM.Efforts.apply/2`).

  The built-in defaults: current Claude models (4.6 and newer, Claude 5, and
  every unknown/future model id) take adaptive thinking — `thinking: {"type":
  "adaptive", "display": "summarized"}` plus `output_config: {"effort": level}`
  and a `max_tokens` floor (spec 53b §2) — and reject the sampling fields, so
  `temperature`/`top_p`/`top_k` are dropped. Known pre-4.6 families keep the
  legacy fixed budget: `thinking: {"type": "enabled", "budget_tokens": n}` with
  `max_tokens` inflated to leave room for the answer on top of the budget.
  `thinking_mode/1` and `budget/1` are what those defaults are built from.

  Whatever the level produced then goes through `sanitise_thinking/2`, which
  takes off the two shapes the target models answer with a 400.
  """
  @spec put_thinking(map(), Request.t()) :: map()
  def put_thinking(body, %Request{} = r),
    do: body |> SwarmCode.Domain.LLM.Efforts.apply(r) |> sanitise_thinking(r.model)

  # Spec 53b §2: whatever the level list produced, two shapes are a
  # documented 400 on the target models and neither can ever help, so they are
  # taken back off here rather than trusted to the row that configured them.
  #
  #   * Fable/Mythos think always. `{"type": "disabled"}` and
  #     `{"type": "enabled", "budget_tokens": n}` are both rejected; removing
  #     the key leaves the always-on adaptive default.
  #   * On any adaptive-wire model, disabled thinking above `high` effort is
  #     rejected (Opus 5 breaking change 2). The guide's own preference is to
  #     let it think rather than to lower the effort, which is what dropping
  #     the key does.
  #
  # A legacy (pre-4.6) body is passed through untouched.
  defp sanitise_thinking(%{"thinking" => %{"type" => type}} = body, model) do
    cond do
      thinking_mode(model) == :legacy -> body
      always_thinking?(model) and type != "adaptive" -> Map.delete(body, "thinking")
      type == "disabled" and effort_of(body) in ["xhigh", "max"] -> Map.delete(body, "thinking")
      true -> body
    end
  end

  defp sanitise_thinking(body, _model), do: body

  defp effort_of(%{"output_config" => %{"effort" => effort}}) when is_binary(effort), do: effort
  defp effort_of(_body), do: nil

  @doc """
  True for the model families whose thinking is always on and whose only legal
  `thinking` value is `{"type": "adaptive"}` — `claude-fable-*` and
  `claude-mythos-*` (spec 53b §2).
  """
  @spec always_thinking?(String.t() | nil) :: boolean()
  def always_thinking?(model) when is_binary(model) do
    id = String.downcase(model)
    String.starts_with?(id, "claude-fable-") or String.starts_with?(id, "claude-mythos-")
  end

  def always_thinking?(_model), do: false

  # ------------------------------------------------- server-side fallbacks §3

  @fallback_beta "server-side-fallback-2026-07-01"

  @doc """
  True for the model families the Messages API accepts `fallbacks` for
  (spec 53b §3): Claude Opus 5, Claude Fable 5.x, Claude Mythos 5.x.
  Anything older or unknown is left alone — an unknown parameter is a 400 on a
  strict gateway and there is nothing to gain.
  """
  @spec fallback_family?(String.t() | nil) :: boolean()
  def fallback_family?(model) when is_binary(model) do
    id = String.downcase(model)

    String.starts_with?(id, "claude-opus-5") or String.starts_with?(id, "claude-fable-5") or
      String.starts_with?(id, "claude-mythos-5")
  end

  def fallback_family?(_model), do: false

  @doc """
  Whether this request carries `fallbacks: "default"` (spec 53b §3):
  the provider row's toggle (default on), a model family the API accepts it
  for, and no 400 about it earlier in this session (the flag is per provider
  row in `ProviderCaps`, the same shape as the cache-key one — spec 67 B37).
  """
  @spec fallbacks?(Request.t()) :: boolean()
  def fallbacks?(%Request{provider: provider, model: model}) do
    Map.get(provider || %{}, :fallbacks, true) != false and fallback_family?(model) and
      ProviderCaps.fallbacks?(provider)
  end

  # A refusal is a 200, not an error — the server re-runs the declined request
  # on Anthropic's recommended substitute and returns its answer instead. The
  # scalar `"default"` form is preferred over pinning a model: routing is per
  # refusal category, and a pinned target is a migration owed later.
  defp put_fallbacks(body, %Request{} = r) do
    if fallbacks?(r), do: Map.put(body, "fallbacks", "default"), else: body
  end

  defp beta_headers(%Request{} = r) do
    if fallbacks?(r), do: [{"anthropic-beta", @fallback_beta}], else: []
  end

  @doc false
  def fallback_rejected?(message, sent_fallbacks?) do
    text = String.downcase(to_string(message))

    sent_fallbacks? == true and String.contains?(text, "400") and
      (String.contains?(text, "fallback") or String.contains?(text, @fallback_beta))
  end

  @doc """
  Which thinking wire shape a model id takes.

  `:legacy` only for model ids that name a known pre-4.6 family (`claude-3*`,
  `claude-opus-4*`/`claude-sonnet-4*`/`claude-haiku-4*` up to minor 5). Anything
  else — including every unknown or future id — is `:adaptive`.
  """
  @spec thinking_mode(String.t() | nil) :: :adaptive | :legacy
  def thinking_mode(model) when is_binary(model) do
    id = String.downcase(model)

    cond do
      String.starts_with?(id, "claude-3") ->
        :legacy

      true ->
        # A trailing date snapshot (`claude-opus-4-20250514`) is not a minor
        # version, hence the one-or-two-digit group with a no-more-digits guard.
        case Regex.run(~r/^claude-(?:opus|sonnet|haiku)-(\d+)(?:-(\d{1,2})(?!\d))?/, id) do
          [_, major, minor] -> version_mode(String.to_integer(major), String.to_integer(minor))
          [_, major] -> version_mode(String.to_integer(major), 0)
          _ -> :adaptive
        end
    end
  end

  def thinking_mode(_model), do: :adaptive

  defp version_mode(major, _minor) when major < 4, do: :legacy
  defp version_mode(4, minor) when minor < 6, do: :legacy
  defp version_mode(_major, _minor), do: :adaptive

  @doc "Legacy (pre-4.6) thinking budget in tokens per effort level."
  def budget("low"), do: 1024
  def budget("medium"), do: 4096
  def budget("high"), do: 16_000
  def budget("max"), do: 32_000
  def budget(_other), do: 4096

  @doc """
  Maps messages to the Messages API format; consecutive `"tool"` messages are merged
  into one user message holding all their `tool_result` blocks, in order.
  """
  @spec format_messages([map()]) :: [map()]
  def format_messages(messages) do
    messages |> Enum.reduce([], &add_message/2) |> Enum.reverse()
  end

  # pass74 (spec 74) EFFICIENCY-43: the third breakpoint. Step 1 of a chat
  # turn writes the cache entry that ends on its opening history; from step 3
  # on the reads land on the previous step's entry, so that one expired ~5
  # minutes after step 2 and a follow-up after a long turn wrote its whole
  # history again at 1.25×. A marker on the anchor keeps it alive. It is put
  # only where the formatted anchor message is exactly what it was when the
  # anchor was formatted (a later user message merged into it would move the
  # breakpoint), and not on the last message (the second marker is there).
  defp anchored_messages(%Request{cache_anchor: anchor} = r)
       when is_integer(anchor) and anchor >= 0 do
    if cache?(r) do
      {acc, snap, _i} =
        Enum.reduce(r.messages, {[], nil, 0}, fn m, {acc, snap, i} ->
          acc = add_message(m, acc)
          snap = if i == anchor, do: {length(acc), hd(acc)}, else: snap
          {acc, snap, i + 1}
        end)

      formatted = Enum.reverse(acc)

      case snap do
        {k, head} when k < length(formatted) ->
          if Enum.at(formatted, k - 1) == head,
            do:
              List.update_at(formatted, k - 1, &%{&1 | "content" => mark_content(&1["content"])}),
            else: formatted

        _last_or_missing ->
          formatted
      end
    else
      format_messages(r.messages)
    end
  end

  defp anchored_messages(%Request{} = r), do: format_messages(r.messages)

  # Spec 51 §6.4: prompt caching. 90.9 % of every input token this app has ever
  # sent was a re-send of the previous call's prefix — the system prompt and the
  # tool specs are written once per agent and the history only grows at the end.
  # Two breakpoints do it: one after the system prompt, one on the last content
  # block of the last message, which is the whole prefix of the *next* turn.
  @ephemeral %{"type" => "ephemeral"}

  @doc """
  The `system` field: one text block carrying the cache breakpoint (spec 51 §6.4),
  or the plain string once this provider has 400'd on `cache_control`.
  """
  @spec system_block(Request.t()) :: [map()] | String.t()
  def system_block(%Request{} = r) do
    if cache?(r) do
      [%{"type" => "text", "text" => r.system, "cache_control" => @ephemeral}]
    else
      r.system
    end
  end

  @doc """
  Puts the cache breakpoint on the last content block of the last message
  (spec 51 §6.4).

  A string `content` becomes a one-element text block so it can carry the
  marker; a `tool_result` block takes it as it is. An empty string is left
  alone — the Messages API rejects an empty text block.
  """
  @spec mark_last_block([map()], boolean()) :: [map()]
  def mark_last_block(messages, cache? \\ true)
  def mark_last_block(messages, false), do: messages
  def mark_last_block([], _cache?), do: []

  def mark_last_block(messages, true) do
    {init, [last]} = Enum.split(messages, -1)
    init ++ [%{last | "content" => mark_content(last["content"])}]
  end

  defp mark_content(""), do: ""

  defp mark_content(content) when is_binary(content),
    do: [%{"type" => "text", "text" => content, "cache_control" => @ephemeral}]

  defp mark_content([_ | _] = blocks) do
    {init, [last]} = Enum.split(blocks, -1)
    init ++ [Map.put(last, "cache_control", @ephemeral)]
  end

  defp mark_content(other), do: other

  @doc "Maps tool specs to Anthropic tools (`input_schema` instead of `parameters`)."
  @spec format_tools([map()]) :: [map()]
  def format_tools(tools) do
    Enum.map(tools, fn tool ->
      %{"name" => tool.name, "description" => tool.description, "input_schema" => tool.parameters}
    end)
  end

  defp add_message(%{role: "tool"} = m, [%{"role" => "user", "content" => blocks} = last | rest])
       when is_list(blocks) do
    [%{last | "content" => blocks ++ [tool_result(m)]} | rest]
  end

  defp add_message(%{role: "tool"} = m, acc) do
    [%{"role" => "user", "content" => [tool_result(m)]} | acc]
  end

  # A steered user message can land right after tool results; the Messages API
  # wants one user turn, so consecutive user messages are merged.
  defp add_message(%{role: "user"} = m, [%{"role" => "user", "content" => blocks} = last | rest])
       when is_list(blocks) do
    [%{last | "content" => blocks ++ user_blocks(m)} | rest]
  end

  defp add_message(%{role: "user"} = m, [%{"role" => "user", "content" => text} = last | rest])
       when is_binary(text) do
    case Map.get(m, :images) || [] do
      [] ->
        [%{last | "content" => text <> "\n\n" <> (Map.get(m, :content) || "")} | rest]

      _images ->
        [%{last | "content" => [%{"type" => "text", "text" => text}] ++ user_blocks(m)} | rest]
    end
  end

  defp add_message(%{role: "user"} = m, acc) do
    case Map.get(m, :images) || [] do
      [] -> [%{"role" => "user", "content" => Map.get(m, :content) || ""} | acc]
      _images -> [%{"role" => "user", "content" => user_blocks(m)} | acc]
    end
  end

  defp add_message(%{role: "assistant"} = m, acc) do
    case assistant_blocks(m) do
      [] -> acc
      blocks -> [%{"role" => "assistant", "content" => blocks} | acc]
    end
  end

  defp add_message(%{role: role} = m, acc) do
    [%{"role" => role, "content" => Map.get(m, :content) || ""} | acc]
  end

  defp user_blocks(m) do
    text = Map.get(m, :content) || ""
    text_blocks = if text == "", do: [], else: [%{"type" => "text", "text" => text}]

    image_blocks = Enum.map(Map.get(m, :images) || [], &user_image_block/1)

    case text_blocks ++ image_blocks do
      [] -> [%{"type" => "text", "text" => ""}]
      blocks -> blocks
    end
  end

  # spec 74 BUGS-31: the Messages API refuses an image over 5 MB (decoded), and
  # an image kept in the window was a 400 on every later turn. Such an image is
  # a text block naming it; the file and the message row stay as they are.
  @max_user_image_bytes 5_242_880

  defp user_image_block(image) do
    data = image.data

    if decoded_size(data) > @max_user_image_bytes do
      %{
        "type" => "text",
        "text" =>
          "[image #{Map.get(image, :name) || "image"} omitted: over the provider's 5 MB image limit]"
      }
    else
      %{
        "type" => "image",
        "source" => %{"type" => "base64", "media_type" => image.mime, "data" => data}
      }
    end
  end

  # The decoded size of standard, padded base64 without decoding it.
  defp decoded_size(data) when is_binary(data) do
    padding =
      cond do
        String.ends_with?(data, "==") -> 2
        String.ends_with?(data, "=") -> 1
        true -> 0
      end

    div(byte_size(data) * 3, 4) - padding
  end

  defp decoded_size(_data), do: 0

  # The provider's own blocks win: they are the turn Anthropic sent, signatures
  # and all, and the Messages API wants them back unaltered (spec 30 §1).
  # pass74 (spec 74) BUGS-77: an OpenAI-compatible turn's continuation state
  # (type "openai") is not Messages API content; that turn is formatted plain.
  defp assistant_blocks(%{provider_blocks: [_ | _] = blocks} = m) do
    if Enum.any?(blocks, &(&1["type"] == "openai")),
      do: assistant_blocks(Map.delete(m, :provider_blocks)),
      else: blocks
  end

  defp assistant_blocks(m) do
    content = Map.get(m, :content)
    text = if blank?(content), do: [], else: [%{"type" => "text", "text" => content}]

    tool_use =
      for call <- Map.get(m, :tool_calls) || [] do
        %{"type" => "tool_use", "id" => call.id, "name" => call.name, "input" => call.args || %{}}
      end

    text ++ tool_use
  end

  # spec 67 T34 (G35): an MCP tool result may carry images. The Messages API
  # takes `text` and `image` blocks inside a `tool_result`, so a Playwright or
  # Figma screenshot reaches the model instead of the string `[image image/png]`.
  # Bounded on both axes: at most five images and four megabytes of base64 per
  # result, with a trailer naming what was left out.
  @max_result_images 5
  @max_result_image_bytes 4_000_000

  defp tool_result(m) do
    %{
      "type" => "tool_result",
      "tool_use_id" => Map.get(m, :tool_call_id),
      "content" => result_content(m),
      "is_error" => Map.get(m, :is_error) == true
    }
  end

  defp result_content(m) do
    text = Map.get(m, :content) || ""

    case Map.get(m, :images) || [] do
      # spec 74 EFFICIENCY-40: a result kept by an agent on the OpenAI path
      # (a prewalk hand-off can switch providers) says what it had.
      [] ->
        case Map.get(m, :image_count) || 0 do
          0 -> text
          n -> String.trim_leading(text <> "\n[#{n} image(s) omitted]", "\n")
        end

      images ->
        {kept, omitted} = take_images(images)

        trailer =
          if omitted > 0, do: "\n[ncode: #{omitted} further images omitted]", else: ""

        text_blocks =
          case text <> trailer do
            "" -> []
            body -> [%{"type" => "text", "text" => body}]
          end

        blocks =
          text_blocks ++
            for image <- kept do
              %{
                "type" => "image",
                "source" => %{
                  "type" => "base64",
                  "media_type" => Map.get(image, :mime) || "image/png",
                  "data" => Map.get(image, :data) || ""
                }
              }
            end

        if blocks == [], do: text, else: blocks
    end
  end

  defp take_images(images) do
    {kept, _bytes} =
      images
      |> Enum.take(@max_result_images)
      |> Enum.reduce({[], 0}, fn image, {kept, bytes} ->
        size = byte_size(Map.get(image, :data) || "")

        if bytes + size > @max_result_image_bytes and kept != [],
          do: {kept, bytes},
          else: {kept ++ [image], bytes + size}
      end)

    {kept, length(images) - length(kept)}
  end

  defp handle_chunk(data, acc, on_event, name) do
    case SSE.push(acc.sse, data) do
      {:ok, events, rest} ->
        Enum.reduce(events, %{acc | sse: rest}, fn event, acc ->
          handle_event(event.data, acc, on_event, name)
        end)

      {:overflow, events, limit} ->
        acc =
          Enum.reduce(events, %{acc | sse: SSE.new_pending()}, fn event, acc ->
            handle_event(event.data, acc, on_event, name)
          end)

        acc =
          if is_binary(acc.error),
            do: acc,
            else: %{
              acc
              | error: "#{name} SSE event exceeded #{limit} bytes without ending",
                error_type: "invalid_response"
            }

        %{acc | halt?: true}
    end
  end

  defp handle_event(data, acc, on_event, name) do
    case Jason.decode(data) do
      {:ok, %{} = json} ->
        json["type"] |> apply_event(json, acc, on_event, name) |> count_progress(json["type"])

      # cli020 L2: an event that is not JSON fails the call instead of losing
      # its content in silence (a blank `data:` carries none; the first error
      # stays the one reported).
      _other ->
        if String.trim(data) == "" or is_binary(acc.error),
          do: acc,
          else: %{
            acc
            | error: "#{name} invalid JSON in SSE event",
              error_type: "invalid_response"
          }
    end
  end

  # pass74 (spec 74) BUGS-49: the events that are the model producing
  # something. `ping`, `message_start` and SSE comments are not.
  @progress_events ["content_block_start", "content_block_delta", "message_delta"]

  defp count_progress(acc, type) when type in @progress_events,
    do: %{acc | progress: acc.progress + 1}

  defp count_progress(acc, _type), do: acc

  # Spec 51 §6.4: a cached prefix is billed under two other counters, so
  # `input_tokens` alone would report a 6 k prompt as 300. `input` stays "the
  # size of the prompt" — the sum of the three — and the two cache counters ride
  # beside it; cost is charged at the input rate for the whole sum.
  defp apply_event("message_start", json, acc, _on_event, _name) do
    usage = get_in(json, ["message", "usage"]) || %{}
    read = count(usage["cache_read_input_tokens"])
    write = count(usage["cache_creation_input_tokens"])

    %{
      acc
      | usage: %{
          acc.usage
          | input: count(usage["input_tokens"]) + read + write,
            cache_read: read,
            cache_write: write
        },
        # A classifier that declines before any output can name the reason on
        # the opening message; `message_delta` wins when both carry it.
        stop: get_in(json, ["message", "stop_reason"]) || acc.stop,
        stop_details: details(get_in(json, ["message", "stop_details"])) || acc.stop_details
    }
  end

  defp apply_event("content_block_start", json, acc, _on_event, _name) do
    block = json["content_block"] || %{}
    index = json["index"]

    case block["type"] do
      "tool_use" ->
        open(acc, index, %{
          type: :tool_use,
          id: block["id"],
          name: block["name"],
          json: Chunks.new()
        })

      "text" ->
        open(acc, index, %{type: :text, text: chunks(block["text"])})

      "thinking" ->
        open(acc, index, %{
          type: :thinking,
          text: chunks(block["thinking"]),
          signature: chunks(block["signature"])
        })

      "redacted_thinking" ->
        open(acc, index, %{type: :redacted_thinking, data: to_string(block["data"] || "")})

      _other ->
        acc
    end
  end

  defp apply_event("content_block_delta", json, acc, on_event, _name) do
    delta = json["delta"] || %{}

    index = json["index"]

    case delta["type"] do
      "text_delta" ->
        acc |> append_text(delta["text"], on_event) |> append_block(index, :text, delta["text"])

      "thinking_delta" ->
        acc
        |> append_reasoning(delta["thinking"], on_event)
        |> append_block(index, :text, delta["thinking"])

      # Never shown and never persisted: the signature only travels back to
      # Anthropic beside the thinking it signs.
      "signature_delta" ->
        append_block(acc, index, :signature, delta["signature"])

      "input_json_delta" ->
        append_json(acc, index, delta["partial_json"])

      _other ->
        acc
    end
  end

  defp apply_event("content_block_stop", json, acc, _on_event, _name) do
    index = json["index"]

    case Map.pop(acc.blocks, index) do
      {nil, _blocks} -> acc
      {block, blocks} -> close_block(%{acc | blocks: blocks}, index, block)
    end
  end

  # Spec 51 §6.3: no `{:usage, …}` event — nothing acted on it, and the agent
  # reads `Result.usage` when the op is done.
  defp apply_event("message_delta", json, acc, _on_event, _name) do
    stop = get_in(json, ["delta", "stop_reason"]) || acc.stop
    output = get_in(json, ["usage", "output_tokens"])
    usage = %{acc.usage | output: if(is_integer(output), do: output, else: acc.usage.output)}
    details = details(get_in(json, ["delta", "stop_details"])) || acc.stop_details
    %{acc | stop: stop, stop_details: details, usage: usage}
  end

  defp apply_event("error", json, acc, _on_event, name) do
    message = get_in(json, ["error", "message"]) || "unknown error"

    %{
      acc
      | error: "#{name} stream error: " <> HTTP.redact_key(message, [acc.secret]),
        # Spec 51 §6.1: `retry_if/1` reads the type, not the prose.
        error_type: in_band_type(json["error"])
    }
  end

  # spec 55 T13 (55a A1): the terminal event; only after it is the 200 an answer.
  defp apply_event("message_stop", _json, acc, _on_event, _name), do: %{acc | completed?: true}

  defp apply_event(_type, _json, acc, _on_event, _name), do: acc

  # The code of a missing model says more than the type beside it, which may be one
  # that is worth another try. An error without a type is still the provider's own.
  defp in_band_type(%{"code" => "model_not_found" = code}), do: code
  defp in_band_type(%{"type" => type}) when is_binary(type), do: type
  defp in_band_type(_error), do: "error"

  defp open(acc, index, entry), do: %{acc | blocks: Map.put(acc.blocks, index, entry)}

  defp chunks(nil), do: Chunks.new()
  defp chunks(text) when is_binary(text), do: Chunks.new(text)
  defp chunks(_other), do: Chunks.new()

  defp append_block(acc, index, field, text) when is_binary(text) and text != "" do
    case Map.fetch(acc.blocks, index) do
      {:ok, block} when is_map_key(block, field) ->
        entry = Map.put(block, field, Chunks.append(Map.fetch!(block, field), text))
        %{acc | blocks: Map.put(acc.blocks, index, entry)}

      _other ->
        acc
    end
  end

  defp append_block(acc, _index, _field, _text), do: acc

  defp close_block(acc, index, %{type: :tool_use} = block) do
    raw = Chunks.to_string(block.json)
    base = %{id: block.id || "toolu_#{index}", name: block.name || ""}

    call =
      case ToolArgs.decode(raw) do
        {:ok, args} ->
          Map.put(base, :args, args)

        {:error, reason} ->
          Map.merge(base, %{args: %{}, args_error: reason, args_raw: raw})
      end

    wire = %{
      "type" => "tool_use",
      "id" => call.id,
      "name" => call.name,
      "input" => call.args
    }

    %{acc | done_calls: [call | acc.done_calls], done_blocks: [wire | acc.done_blocks]}
  end

  defp close_block(acc, _index, %{type: :text} = block) do
    case Chunks.to_string(block.text) do
      # The Messages API rejects an empty text block, so an empty one is simply
      # not part of the continuation state.
      "" -> acc
      text -> %{acc | done_blocks: [%{"type" => "text", "text" => text} | acc.done_blocks]}
    end
  end

  defp close_block(acc, _index, %{type: :thinking} = block) do
    signature = Chunks.to_string(block.signature)

    wire = %{
      "type" => "thinking",
      "thinking" => Chunks.to_string(block.text),
      "signature" => signature
    }

    %{
      acc
      | done_blocks: [wire | acc.done_blocks],
        thinking?: true,
        # An unsigned thinking block cannot be sent back, and a partial set is
        # worse than none: the whole turn falls back to the plain formatter.
        signed?: acc.signed? and signature != ""
    }
  end

  defp close_block(acc, _index, %{type: :redacted_thinking} = block) do
    wire = %{"type" => "redacted_thinking", "data" => block.data}
    %{acc | done_blocks: [wire | acc.done_blocks], thinking?: true}
  end

  defp append_text(acc, text, on_event) when is_binary(text) and text != "" do
    on_event.({:text_delta, text})
    %{acc | text: Chunks.append(acc.text, text)}
  end

  defp append_text(acc, _text, _on_event), do: acc

  # `thinking` content blocks (extended thinking) stream as `thinking_delta`.
  defp append_reasoning(acc, text, on_event) when is_binary(text) and text != "" do
    on_event.({:reasoning_delta, text})
    %{acc | reasoning: Chunks.append(acc.reasoning, text)}
  end

  defp append_reasoning(acc, _text, _on_event), do: acc

  defp append_json(acc, index, partial) when is_binary(partial) do
    case Map.fetch(acc.blocks, index) do
      {:ok, block} ->
        %{
          acc
          | blocks:
              Map.put(acc.blocks, index, %{block | json: Chunks.append(block.json, partial)})
        }

      :error ->
        acc
    end
  end

  defp append_json(acc, _index, _partial), do: acc

  defp to_result(acc, model, max_tokens) do
    calls = Enum.reverse(acc.done_calls)

    # pass74 (spec 74) BUGS-29: `stop_reason: "max_tokens"` — an undecodable
    # call was cut off at the output limit, not malformed.
    calls = if acc.stop == "max_tokens", do: Result.mark_truncated(calls, max_tokens), else: calls

    %Result{
      text: Chunks.to_string(acc.text),
      reasoning: Chunks.to_string(acc.reasoning),
      tool_calls: calls,
      # Only a turn that actually thought needs its blocks back; every ordinary
      # turn keeps the existing formatter byte for byte.
      provider_blocks:
        if(acc.thinking? and acc.signed?, do: Enum.reverse(acc.done_blocks), else: []),
      usage: acc.usage,
      stop_reason: map_stop(acc.stop, calls),
      stop_details: redact_details(acc.stop_details, acc.secret),
      model: model
    }
  end

  # Spec 53b §3: `refusal` is a 200 with an empty (pre-output) or
  # partial (mid-stream) body. Flattening it to "other" is what made a declined
  # request look like a finished turn that said nothing.
  defp map_stop(stop, _calls) when stop in ["end_turn", "tool_use", "max_tokens", "refusal"],
    do: stop

  defp map_stop(nil, []), do: "end_turn"
  defp map_stop(nil, _calls), do: "tool_use"
  defp map_stop(_other, _calls), do: "other"

  defp count(value) when is_integer(value), do: value
  defp count(_value), do: 0

  # Spec 53b §3: `stop_details` is informational and can be `null` even
  # on a real refusal, so anything that is not an object is simply absent.
  defp details(%{} = map), do: map
  defp details(_other), do: nil

  # pass 78 refix LLM-V1: the category and the explanation become the agent's error and the
  # conversation's stored error message (`AgentServer.refusal_message/1`). An
  # Anthropic-compatible endpoint that echoes the request's key in either must not put it
  # there: the exact key first, then the usual shapes, as for every other provider text.
  defp redact_details(%{} = map, secret),
    do: Map.new(map, fn {k, v} -> {k, redact_details(v, secret)} end)

  defp redact_details(list, secret) when is_list(list),
    do: Enum.map(list, &redact_details(&1, secret))

  defp redact_details(text, secret) when is_binary(text), do: HTTP.redact_key(text, [secret])
  defp redact_details(other, _secret), do: other

  defp base_url(provider), do: String.trim_trailing(provider.base_url, "/")

  defp key(provider), do: provider.api_key || ""

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_value), do: false
end
