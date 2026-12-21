defmodule SwarmCode.Domain.Search.Body do
  @moduledoc """
  The bounded response collector every HTTP reader shares (spec 51 §7.4, M7).

  `Req.get/2` with no `:into` buffers whatever the server sends: ten research
  workers each pulling a 300 MB asset is a multi-gigabyte spike inside the op
  tasks, and a `Content-Type` nobody can read is paid for in full before it is
  thrown away. The collector answers three questions on the *headers*, before
  the first chunk is kept:

    * is the media type text at all (`text/…`, JSON, XML, XHTML)? — otherwise
      halt with `{:skip, :type}`;
    * does `content-length` already exceed the cap? — halt with `{:skip, :length}`;
    * has the accumulated body reached the cap? — halt on exactly `@max_body`
      bytes, which the caller uses as it stands (the reader's own `max_chars`
      cut adds the "…[truncated]" the model sees).

  The bytes live in the response's `:private` map, not in `body`: `body` is what
  Req would decode, and a streamed response is never decoded.
  """

  @max_body 4_000_000
  @default_retry_delay_ms 1_000
  @max_retry_delay_ms 5_000

  # Prefix match on the media type, or suffix match for the structured-syntax
  # suffixes (`application/ld+json`, `image/svg+xml`).
  @text_types ~w(text/ application/json application/xml application/xhtml +json +xml)

  @doc "The cap, in bytes."
  @spec max_body() :: pos_integer()
  def max_body, do: @max_body

  @doc """
  A safe Req `:retry` callback that replaces Req's built-in `get_retry_after/1`.

  Req's default retry step calls `Req.Response.get_retry_after/1` on HTTP 429
  and 503 (even when `max_retries: 0`), which raises `ArgumentError` on
  unparsable HTTP dates, `CaseClauseError` on values like `"60s"` or duplicate
  `Retry-After` headers, and sleeps without bound on large values.

  Options:
    * `:methods` — `[:get, :head]` (default) or `:any`
    * `:retry_429` — whether a 429 may be retried: after its valid, in-budget
      `Retry-After`, or after the default delay when it names none (default
      `true`; `web_fetch` sets `false` when a reader fallback is eligible so the
      first 429 goes straight to the reader)
    * `:max_delay_ms` — largest `Retry-After` honoured before declining the
      retry (default `5_000`, capped by `:timeout` when given)
    * `:default_delay_ms` — delay for transport/5xx retries without
      `Retry-After` (default `1_000`)
  """
  @spec retry_policy(keyword()) ::
          (Req.Request.t(), Req.Response.t() | Exception.t() ->
             boolean() | {:delay, non_neg_integer()})
  def retry_policy(opts \\ []) do
    methods = Keyword.get(opts, :methods, [:get, :head])
    retry_429? = Keyword.get(opts, :retry_429, true)
    default_delay = Keyword.get(opts, :default_delay_ms, @default_retry_delay_ms)
    cap = Keyword.get(opts, :max_delay_ms, @max_retry_delay_ms)

    max_delay =
      case Keyword.get(opts, :timeout) do
        t when is_integer(t) and t > 0 -> min(cap, t)
        _ -> cap
      end

    fn request, response_or_exception ->
      if method_allowed?(request, methods) do
        decide_retry(request, response_or_exception, retry_429?, default_delay, max_delay)
      else
        false
      end
    end
  end

  @doc false
  @spec parse_retry_after(Req.Response.t()) :: :none | {:ok, non_neg_integer()} | :invalid
  def parse_retry_after(%Req.Response{} = resp) do
    case Req.Response.get_header(resp, "retry-after") do
      [] ->
        :none

      [raw] when is_binary(raw) ->
        parse_retry_after_value(String.trim(raw))

      _multiple_or_other ->
        :invalid
    end
  end

  @doc "The `into:` function to hand to `Req.get/2` or `Req.post/2`."
  @spec collector() :: (term(), term() -> {:cont | :halt, term()})
  def collector do
    fn {:data, chunk}, {req, resp} ->
      cond do
        not text_type?(resp) ->
          {:halt, {req, Req.Response.put_private(resp, :skip, :type)}}

        too_long?(resp) ->
          {:halt, {req, Req.Response.put_private(resp, :skip, :length)}}

        true ->
          {chunks, bytes} = resp.private[:body_chunks] || {[], 0}
          next_bytes = bytes + byte_size(chunk)

          if next_bytes > @max_body do
            keep = max(@max_body - bytes, 0)
            tail = binary_part(chunk, 0, keep)
            body = [tail | chunks] |> Enum.reverse() |> IO.iodata_to_binary()
            {:halt, {req, Req.Response.put_private(resp, :body, body)}}
          else
            {:cont,
             {req, Req.Response.put_private(resp, :body_chunks, {[chunk | chunks], next_bytes})}}
          end
      end
    end
  end

  @doc """
  What the collector kept: `{:ok, body}`, or `{:skip, :type | :length, content_type}`
  when it refused the response.

  Re-checks the headers when the collector never ran (for example a `200`
  response with `Content-Length: 0` over Finch, where no `{:data, _}` event
  fires).
  """
  @spec read(Req.Response.t()) :: {:ok, binary()} | {:skip, :type | :length, String.t()}
  def read(resp) do
    case resp.private[:skip] do
      nil ->
        cond do
          not text_type?(resp) ->
            {:skip, :type, content_type(resp)}

          too_long?(resp) ->
            {:skip, :length, content_type(resp)}

          true ->
            body =
              case resp.private[:body] do
                bin when is_binary(bin) ->
                  bin

                nil ->
                  case resp.private[:body_chunks] do
                    {chunks, _bytes} -> chunks |> Enum.reverse() |> IO.iodata_to_binary()
                    nil -> ""
                  end
              end

            {:ok, body}
        end

      reason ->
        {:skip, reason, content_type(resp)}
    end
  end

  @doc "The response's `content-type`, or `\"\"`."
  @spec content_type(Req.Response.t()) :: String.t()
  def content_type(resp),
    do: resp |> Req.Response.get_header("content-type") |> List.first() || ""

  @doc "The lower-cased media type without parameters (e.g. `\"application/pdf\"`), or `\"\"`."
  @spec media_type(String.t() | Req.Response.t()) :: String.t()
  def media_type(%Req.Response{} = resp), do: resp |> content_type() |> media_type()

  def media_type(ct) when is_binary(ct) do
    ct
    |> String.downcase()
    |> String.split(";", parts: 2)
    |> List.first()
    |> to_string()
    |> String.trim()
  end

  # A server that names no type is given the benefit of the doubt — plenty of
  # plain-text endpoints send none, and `String.replace_invalid/1` downstream
  # copes with whatever arrives.
  defp text_type?(resp) do
    media = media_type(resp)

    media == "" or
      Enum.any?(@text_types, fn type ->
        if String.starts_with?(type, "+"),
          do: String.ends_with?(media, type),
          else: String.starts_with?(media, type)
      end)
  end

  defp too_long?(resp) do
    case resp |> Req.Response.get_header("content-length") |> List.first() do
      nil -> false
      value -> match?({length, _rest} when length > @max_body, Integer.parse(value))
    end
  end

  defp method_allowed?(_request, :any), do: true
  defp method_allowed?(request, methods), do: request.method in methods

  defp decide_retry(
         request,
         %Req.TransportError{reason: reason},
         _retry_429?,
         default_delay,
         _max
       )
       when reason in [:timeout, :econnrefused, :closed],
       do: retry_with_delay(request, default_delay)

  defp decide_retry(
         request,
         %Req.HTTPError{protocol: :http2, reason: reason},
         _retry_429?,
         default_delay,
         _max
       )
       when reason in [:unprocessed, :pool_not_available],
       do: retry_with_delay(request, default_delay)

  defp decide_retry(request, %Req.Response{status: s}, _retry_429?, default_delay, _max)
       when s in [408, 500, 502, 504],
       do: retry_with_delay(request, default_delay)

  defp decide_retry(_request, %Req.Response{status: 429}, false, _default_delay, _max), do: false

  # pass 78 fix R19: a 429 that names no delay gets the one retry after the default delay, as it
  # did before this pass (and as a 503 does): with no reader selected there is nobody else to
  # ask, and a rate limit that lifts within a second no longer fails the fetch.
  defp decide_retry(request, %Req.Response{status: 429} = resp, true, default_delay, max_delay) do
    case parse_retry_after(resp) do
      :none -> retry_with_delay(request, default_delay)
      {:ok, ms} when ms <= max_delay -> retry_with_delay(request, ms)
      _invalid_or_over_budget -> false
    end
  end

  defp decide_retry(
         request,
         %Req.Response{status: 503} = resp,
         _retry_429?,
         default_delay,
         max_delay
       ) do
    case parse_retry_after(resp) do
      :none -> retry_with_delay(request, default_delay)
      {:ok, ms} when ms <= max_delay -> retry_with_delay(request, ms)
      _invalid_or_over_budget -> false
    end
  end

  defp decide_retry(_request, _other, _retry_429?, _default_delay, _max), do: false

  defp retry_with_delay(request, ms) do
    # Req raises if a `:retry` callback returns `{:delay, ms}` while `:retry_delay`
    # is also configured on the request.
    if Req.Request.get_option(request, :retry_delay) do
      true
    else
      {:delay, ms}
    end
  end

  defp parse_retry_after_value(""), do: :invalid

  defp parse_retry_after_value(value) do
    case Integer.parse(value) do
      {seconds, ""} when seconds >= 0 ->
        {:ok, :timer.seconds(seconds)}

      {_seconds, _rest} ->
        :invalid

      :error ->
        case Req.Utils.parse_http_date(value) do
          {:ok, datetime} ->
            {:ok, max(DateTime.diff(datetime, DateTime.utc_now(), :millisecond), 0)}

          {:error, _reason} ->
            :invalid
        end
    end
  end
end
