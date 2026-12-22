defmodule SwarmCode.Domain.Engine.Context do
  @moduledoc "Token estimation and history trimming."

  # pass 74 K1: the context window of every model without a configured one
  # (Settings → Pricing), and the trim budget that is 75 % of it. It used to be
  # 120 000 tokens of budget for most models (160 000 for `claude*`, 900 000
  # for `[1m]`); a model whose real window is smaller is caught by the
  # context-overflow retry (`overflow_budget/3`), not by a low default.
  @default_window 1_000_000
  @budget 750_000
  @window_share 0.75
  # Messages this close to the end are never compressed — the model is usually
  # still working with them.
  @keep_recent 8
  @min_compress 200
  # spec 72 B4: hysteresis for prefix stability. Trim to this fraction of the
  # budget so the prefix stays stable until the estimate grows back to the
  # budget. 0.7 means ~30% headroom.
  @low_water 0.7
  # Spec 51 §6.5: an image whose `:tokens` was never stamped (a steer built by
  # hand, an older persisted turn) is charged the provider's ceiling.
  @image_token_cap 4_784
  # Spec 51 §6.7: what is left of a tool result the second pass had to cut.
  @cut_keep 4_000
  @cut_suffix "chars); re-read a range if needed]"

  @doc "The trim budget in estimated tokens of a model with the default window (spec 51 §6.6, pass 74 K1)."
  @spec budget() :: pos_integer()
  def budget, do: @budget

  @doc "pass 74 K1: the context window, in tokens, of a model without a configured one."
  @spec default_window() :: pos_integer()
  def default_window, do: @default_window

  @doc """
  The trim budget for `model`: 75 % of its context window — the remaining
  quarter is the reply and the estimate error (spec 66 T13).

  The window is the model's own `context_window` (the optional third number on
  its `settings.pricing` row, 8 000 to 2 000 000) when Settings → Pricing has
  one, and `default_window/0` (1 000 000) for every other model (pass 74 K1;
  before, 120 000 tokens of budget for most models). A nil model or nil
  settings take the default.
  """
  @spec budget(String.t() | nil, map() | nil) :: pos_integer()
  def budget(model, settings \\ nil),
    do: trunc(effective_window(model, settings) * @window_share)

  @doc "pass 74 K1: the model's configured context window, else `default_window/0`."
  @spec effective_window(String.t() | nil, map() | nil) :: pos_integer()
  def effective_window(model, settings), do: window(model, settings) || @default_window

  @doc "The model's configured context window in tokens, or nil (spec 66 T13)."
  @spec window(String.t() | nil, map() | nil) :: pos_integer() | nil
  def window(model, settings) when is_binary(model) and is_map(settings) do
    case get_in(Map.get(settings, :pricing) || %{}, [model, "context_window"]) do
      n when is_integer(n) and n > 0 -> n
      _other -> nil
    end
  end

  def window(_model, _settings), do: nil

  @doc """
  pass 74 K1: the budget the context-overflow retry trims to, after the
  provider refused a request of `sent` estimated tokens under `budget`.

  The retry has to come in under what was *sent*: with the 1 000 000 default
  window a 128 k model's refusal arrives far below the budget, and 0.6 of the
  budget (spec 66 T14's rule) trimmed nothing. So it is 0.6 of the smaller of
  the two — the old rule exactly when the history filled the budget. When the
  error names the provider's own numbers (`N tokens > M maximum`, `maximum
  context length is M tokens … resulted in / you requested N tokens`) and they
  ask for more than that, the history shrinks by their ratio with a fifth to
  spare; a limit alone is taken at 0.6. Never below one token.
  """
  @spec overflow_budget(non_neg_integer(), pos_integer(), term()) :: pos_integer()
  def overflow_budget(sent, budget, error) do
    base = div(min(budget, max(sent, 0)) * 3, 5)

    target =
      case overflow_numbers(error) do
        {used, limit} when is_integer(used) and used > limit ->
          min(base, div(sent * limit * 4, used * 5))

        {nil, limit} ->
          min(base, div(limit * 3, 5))

        _none ->
          base
      end

    max(target, 1)
  end

  @overflow_used_limit ~r/(\d[\d,]*)\s*tokens?\s*>\s*(\d[\d,]*)\s*(?:tokens?\s*)?maximum/i
  @overflow_limit ~r/maximum context length is\s*(\d[\d,]*)/i
  @overflow_used ~r/(?:resulted in|you requested)\s*(\d[\d,]*)\s*tokens/i

  # `{used | nil, limit}` from the provider's sentence, or nil.
  defp overflow_numbers(error) when is_binary(error) do
    case Regex.run(@overflow_used_limit, error) do
      [_, used, limit] ->
        positive({number(used), number(limit)})

      nil ->
        case Regex.run(@overflow_limit, error) do
          [_, limit] ->
            used =
              case Regex.run(@overflow_used, error) do
                [_, used] -> number(used)
                nil -> nil
              end

            positive({used, number(limit)})

          nil ->
            nil
        end
    end
  end

  defp overflow_numbers(_error), do: nil

  defp positive({_used, limit} = numbers) when is_integer(limit) and limit > 0, do: numbers
  defp positive(_numbers), do: nil

  defp number(digits) do
    case Integer.parse(String.replace(digits, ",", "")) do
      {n, ""} -> n
      _other -> nil
    end
  end

  @doc """
  A conservative token estimate. Sakana task 12: images count too — a multimodal
  turn used to look free and blew the provider's real limit.
  """
  def estimate_tokens(messages) do
    Enum.sum(for m <- messages, do: m[:tokens] || tokens_of(m))
  end

  @doc """
  Stamps the message with its estimate under `:tokens` (spec 43 §1.4). The
  agent counts a message once, when it appends it; `estimate_tokens/1` then
  reads the number instead of JSON-encoding every tool call of every turn twice
  per LLM call. Anything that changes a message's payload counts it again.
  """
  @spec count(map()) :: map()
  def count(message), do: Map.put(message, :tokens, tokens_of(message))

  # Spec 51 §6.5: an image costs what the provider charges for it — the token
  # count `Attachments.image_tokens/2` read from its header — not
  # `base64_bytes / 4`. At the old rate one 1.5 MB screenshot was worth 500 781
  # tokens against a 120 000 budget, so `drop_groups/2` evicted every message
  # behind it: turn 1 sent 2 of 12 messages, and a steer with a screenshot
  # dropped the Lead's TASK.
  defp tokens_of(m), do: div(payload_bytes(m), 4) + image_tokens(m) + 4

  # Spec 30 §2: an assistant turn carrying provider continuation blocks is
  # *sent* as those blocks — they already contain its text and tool inputs, plus
  # the thinking the user never sees. Counting them beside the content would
  # charge the same turn twice and evict history that still fits.
  defp payload_bytes(%{provider_blocks: [_ | _] = blocks}), do: byte_size(Jason.encode!(blocks))

  defp payload_bytes(m) do
    content = to_string(m[:content] || "")
    byte_size(content) + byte_size(Jason.encode!(m[:tool_calls] || []))
  end

  defp image_tokens(message) do
    message
    |> Map.get(:images)
    |> List.wrap()
    |> Enum.reduce(0, fn image, acc -> acc + (image[:tokens] || @image_token_cap) end)
  end

  @doc """
  Fits `messages` into `budget` estimated tokens.

  Old tool output is compressed first (its content is replaced by a short
  placeholder, oldest first) so the conversation structure survives; only when
  that is not enough are whole messages dropped from the front, as before.

  Spec 53b §4: dropping is from the **oldest end only** (`drop_oldest/2` →
  `drop_groups/2` walks the front), which is the one removal preserved thinking
  permits — "removing a leading run of thinking blocks, oldest first". The
  compression pass does rewrite tool results in the middle of the history, which
  is a history edit, but it is idempotent and its output is written back into the
  agent's state, so it costs one prefix mismatch and one cache reset the first
  time it fires per agent rather than one per request. The documented
  replacement is server-side context editing, which needs a beta this client
  does not send yet.

  spec 72 B4 — hysteresis and prefix stability.

  Between trims the message list prefix is byte-identical: trimming happens
  only when the estimate exceeds the budget (high-water mark) and trims down
  to `budget * @low_water` (low-water mark). The gap is the hysteresis band
  that keeps the provider's KV cache warm.

  Trimming is from the oldest end only, at whole-exchange boundaries. The
  compress pass replaces old tool results with placeholders; the drop pass
  removes whole exchanges from the front. Neither pass rewrites messages
  that are not being removed or compressed — the prefix of untouched
  messages is byte-identical across calls.
  """
  def trim(messages, budget \\ @budget) do
    total = estimate_tokens(messages)

    if total > budget do
      # spec 72 B4: compress first (idempotent, does not change the prefix).
      {compressed, compressed_total} = compress_with_total(messages, budget, total)
      trim_compressed(compressed, compressed_total, budget)
    else
      # Even under budget, drop orphan tool results with no matching call.
      drop_leading_orphans(messages)
    end
  end

  @doc """
  spec 74 BUGS-53: `compress/2` then `trim/2`, and whether a message was
  rewritten on the way (a tool result compressed or cut). Dropping whole
  exchanges from the oldest end is not a rewrite — that is the one removal
  preserved thinking permits — but a rewrite in the middle invalidates every
  later signed thinking block, so the caller strips them (`strip_blocks/1`)
  once instead of repeating a rejected request on every later step.
  """
  @spec fit([map()], pos_integer()) :: {[map()], boolean()}
  def fit(messages, budget \\ @budget) do
    total = estimate_tokens(messages)

    if total > budget do
      {compressed, compressed_total} = compress_with_total(messages, budget, total)
      # `compress_with_total/3` hands back the very same terms for what it left
      # alone, so this compare is a pointer walk.
      {trim_compressed(compressed, compressed_total, budget), compressed != messages}
    else
      {drop_leading_orphans(messages), false}
    end
  end

  # If compression alone got us under budget, no dropping needed.
  # If still over, drop_oldest uses the low-water mark so it removes
  # more on each trim, leaving headroom that keeps the prefix stable
  # until the next trim event.
  defp trim_compressed(compressed, compressed_total, budget) do
    if compressed_total > budget do
      low = trunc(budget * @low_water)
      drop_oldest(compressed, low)
    else
      compressed
    end
  end

  @doc """
  spec 74 BUGS-53: the history without its provider continuation state
  (Anthropic's signed thinking blocks). Each message sends its own text and
  tool calls again and is counted again.
  """
  @spec strip_blocks([map()]) :: [map()]
  def strip_blocks(messages) do
    Enum.map(messages, fn
      %{provider_blocks: _} = message -> message |> Map.delete(:provider_blocks) |> count()
      message -> message
    end)
  end

  @doc "Replaces the content of old tool messages with a placeholder until under budget."
  def compress(messages, budget \\ @budget) do
    total = estimate_tokens(messages)

    if total <= budget do
      messages
    else
      {compressed, _total} = compress_with_total(messages, budget, total)
      compressed
    end
  end

  defp compress_with_total(messages, budget, total) do
    cutoff = max(length(messages) - @keep_recent, 0)

    {compressed, {_loop_total, real_total}} =
      messages
      |> Enum.with_index()
      |> Enum.map_reduce({total, total}, fn {message, index}, {loop_total, real_total} ->
        if loop_total > budget and index < cutoff do
          # spec 74 EFFICIENCY-40: an old result's screenshots go first —
          # the provider has already stopped sending them (OpenAI names
          # them, Anthropic keeps the newest five), yet each was charged at
          # its full token count and could only leave with its exchange.
          {message, loop_total, real_total} = reclaim_images(message, loop_total, real_total)

          if loop_total > budget and compressible?(message) do
            old_tokens = message[:tokens] || tokens_of(message)
            replaced = message |> Map.put(:content, placeholder(message[:content])) |> count()
            saved = saving(message[:content], replaced[:content])
            {replaced, {loop_total - saved, real_total - (old_tokens - replaced[:tokens])}}
          else
            {message, {loop_total, real_total}}
          end
        else
          {message, {loop_total, real_total}}
        end
      end)

    cut_recent(compressed, budget, cutoff, real_total)
  end

  # Spec 51 §6.7: six `web_fetch`es at the 100 000-char tool cap in one turn put
  # the next request at ~150 k tokens — over the budget with nothing left to
  # compress, because the first pass never touches the last `@keep_recent`
  # messages and `drop_groups/2` never drops the final exchange. The worker
  # failed and the swarm lost the work. So: the biggest recent tool results are
  # cut, largest first, until it fits. The assistant message that carries the
  # `tool_calls` is never touched — both providers reject a result whose call is
  # gone — and a content that already ends with the marker is skipped, so a
  # second `compress/2` is a no-op.
  defp cut_recent(messages, budget, _cutoff, total) when total <= budget, do: {messages, total}

  defp cut_recent(messages, budget, cutoff, total) do
    candidates =
      messages
      |> Enum.with_index()
      |> Enum.reduce([], fn {message, index}, acc ->
        if index >= cutoff do
          case cuttable_len(message) do
            nil -> acc
            len -> [{message, index, len} | acc]
          end
        else
          acc
        end
      end)
      |> Enum.reverse()
      |> Enum.sort_by(fn {message, _index, _len} -> -byte_size(message[:content]) end)

    {replacements, final_total} =
      Enum.reduce_while(candidates, {%{}, total}, fn {message, index, len}, {repls, cur_total} ->
        if cur_total <= budget do
          {:halt, {repls, cur_total}}
        else
          old_tokens = message[:tokens] || tokens_of(message)
          cut_msg = cut(message, len)
          new_total = cur_total - (old_tokens - cut_msg[:tokens])
          {:cont, {Map.put(repls, index, cut_msg), new_total}}
        end
      end)

    if map_size(replacements) == 0 do
      {messages, final_total}
    else
      updated =
        messages
        |> Enum.with_index()
        |> Enum.map(fn {message, index} -> Map.get(replacements, index, message) end)

      {updated, final_total}
    end
  end

  defp cuttable_len(message) do
    with "tool" <- message[:role],
         content when is_binary(content) and byte_size(content) > @cut_keep <- message[:content],
         false <- String.ends_with?(content, @cut_suffix),
         len when len > @cut_keep <- String.length(content) do
      len
    else
      _ -> nil
    end
  end

  defp cut(message, len) do
    content = message[:content]

    cut =
      String.slice(content, 0, @cut_keep) <>
        "…[tool output cut to fit the context (#{len} " <> @cut_suffix

    message |> Map.put(:content, cut) |> count()
  end

  defp compressible?(message) do
    message[:role] == "tool" and is_binary(message[:content]) and
      byte_size(message[:content]) > @min_compress and
      not String.starts_with?(message[:content], "[tool output omitted")
  end

  defp reclaim_images(%{role: "tool", images: [_ | _] = images} = message, loop_total, real_total) do
    n = length(images)
    marker = "[#{n} image(s) omitted — take a new screenshot if needed]"

    content =
      case to_string(message[:content] || "") do
        "" -> marker
        text -> text <> "\n" <> marker
      end

    old_tokens = message[:tokens] || tokens_of(message)
    replaced = message |> Map.delete(:images) |> Map.put(:content, content) |> count()
    delta = old_tokens - replaced[:tokens]
    {replaced, loop_total - delta, real_total - delta}
  end

  defp reclaim_images(message, loop_total, real_total), do: {message, loop_total, real_total}

  defp placeholder(content) do
    "[tool output omitted (#{String.length(content)} chars) — re-read the file if needed]"
  end

  defp saving(old, new), do: div(byte_size(old) - byte_size(new), 4)

  # Sakana task 12: dropping one message at a time could cut an assistant
  # message with `tool_calls` away from its results, and both providers reject a
  # tool result whose call is gone. History is grouped into atomic exchanges
  # first, and whole exchanges are dropped from the front.
  defp drop_oldest(messages, budget) do
    groups =
      messages
      |> group()
      |> Enum.map(&{&1, estimate_tokens(&1), length(&1)})

    total = Enum.sum(for {_group, tokens, _count} <- groups, do: tokens)
    count = Enum.sum(for {_group, _tokens, messages} <- groups, do: messages)

    groups
    |> drop_groups({budget, total, count})
    |> Enum.concat()
    |> drop_leading_orphans()
  end

  defp drop_groups([], _state), do: []

  defp drop_groups([{_group, tokens, count} | rest] = groups, {budget, total, remaining}) do
    behind = remaining - count

    # Never drop below the two most recent messages, as before.
    if total > budget and behind >= 2 do
      drop_groups(rest, {budget, total - tokens, behind})
    else
      Enum.map(groups, &elem(&1, 0))
    end
  end

  @doc """
  History as atomic exchanges: an assistant message carrying `tool_calls`
  together with the contiguous tool results that answer it; everything else is
  a group of one.
  """
  @spec group([map()]) :: [[map()]]
  def group([]), do: []

  def group([message | rest]) do
    if calls?(message) do
      {results, tail} = Enum.split_while(rest, &(&1[:role] == "tool"))
      [[message | results] | group(tail)]
    else
      [[message] | group(rest)]
    end
  end

  defp calls?(message) do
    message[:role] == "assistant" and is_list(message[:tool_calls]) and message[:tool_calls] != []
  end

  defp drop_leading_orphans([%{role: "tool"} | rest]), do: drop_leading_orphans(rest)
  defp drop_leading_orphans(messages), do: messages
end
