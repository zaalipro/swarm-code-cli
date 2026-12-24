defmodule SwarmCode.Domain.LLM.Error do
  @moduledoc """
  What went wrong, as something upstream can branch on (spec 67 T30, G41–G42).

  Every LLM failure used to be a free string: `Operation` stringified it,
  `RunServer` wrote it into `nodes.error`, and the only consumer that ever
  needed to *decide* on one — the context-overflow retry — matched six English
  phrases. A kind is written beside the text now (`nodes.error_kind`,
  `runs.error_kind`), so the retry, the UI and any later policy read an atom.

  The kinds, in the order they are tried:

    * `:context_overflow` — the prompt does not fit the model's window
    * `:model_missing`    — the provider does not serve the model asked for
    * `:rate_limit`       — a 429 within a refilling window
    * `:usage_limit`      — a quota, a credit balance or a spend cap
    * `:overloaded`       — the provider's capacity, a 5xx, a 529
    * `:unauthorized`     — a 401/403, a bad or revoked key
    * `:refusal`          — the model declined the request
    * `:network`          — DNS, TCP, TLS, a dropped stream
    * `:timeout`          — the call's own deadline
    * `:provider`         — the provider rejected the request (a 400/404/422)
    * `:bug`              — SwarmCode's own crash

  `classify/3` is total: an unrecognised failure is `:provider`, which is the
  honest answer for "the provider said no and we do not know why".
  """

  @kinds ~w(context_overflow model_missing rate_limit usage_limit overloaded unauthorized refusal
            network timeout provider bug)a

  # spec 72 B2: orchestration stop reasons — not provider errors but reasons an
  # agent stopped that the UI and spawn_agent return text need to distinguish.
  @orchestration_stop_reasons ~w(done user_stopped parent_stopped
    turn_budget doom_loop spawn_timeout)a

  # spec 72 B3: human-readable labels for spawn_agent result text and the UI.
  # spec 72 B3 + F1: human-readable labels for stop reasons and provider error
  # kinds. The SwarmPane chip and spawn_agent return text both read from this
  # single map — no duplicated case statements.
  @stop_reason_labels %{
    "done" => nil,
    "user_stopped" => "stopped",
    "parent_stopped" => "parent stopped",
    "turn_budget" => "turn limit",
    "doom_loop" => "doom loop",
    "spawn_timeout" => "timed out",
    # Provider error kinds (for the UI chip):
    "timeout" => "timeout",
    "rate_limit" => "rate limit",
    "provider" => "provider error",
    "context_overflow" => "context full",
    "model_missing" => "model not available",
    "usage_limit" => "usage limit",
    "overloaded" => "overloaded",
    "network" => "network error",
    "bug" => "bug"
  }

  @type kind ::
          :context_overflow
          | :model_missing
          | :rate_limit
          | :usage_limit
          | :overloaded
          | :unauthorized
          | :refusal
          | :network
          | :timeout
          | :provider
          | :bug

  @doc "Every kind, in the order `classify/3` tries them."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "True when `value` is one of the kinds."
  @spec kind?(term()) :: boolean()
  def kind?(value), do: value in @kinds

  @doc "True when `value` is an orchestration stop reason."
  @spec stop_reason?(term()) :: boolean()
  def stop_reason?(value), do: value in @orchestration_stop_reasons

  @doc "True when `value` is any kind (provider error or stop reason)."
  @spec any_kind?(term()) :: boolean()
  def any_kind?(value), do: kind?(value) or stop_reason?(value)

  @doc "Human label for an orchestration stop reason; nil for :done and unknown kinds."
  @spec stop_reason_label(String.t() | atom() | nil) :: String.t() | nil
  def stop_reason_label(nil), do: nil
  def stop_reason_label(kind) when is_atom(kind), do: stop_reason_label(Atom.to_string(kind))
  def stop_reason_label(kind), do: Map.get(@stop_reason_labels, kind)

  @usage_phrases [
    "credit balance",
    "insufficient_quota",
    "insufficient quota",
    "quota exceeded",
    "usage limit",
    "spending limit",
    "billing",
    "payment required"
  ]

  @timeout_phrases ["gave up after", "timed out", "timeout", "deadline"]

  @network_phrases [
    "nxdomain",
    "econnrefused",
    "econnreset",
    "closed",
    "tls_alert",
    "socket",
    "network",
    "stream ended early",
    "request failed"
  ]

  @doc """
  The kind of a failure, from the HTTP status, the provider's own `error.type`
  (or the retry reason the transport used) and the message text.

  Any argument may be `nil`: the message alone is enough for the shapes that
  travel as text, which is every failure that reaches `RunServer`.
  """
  @spec classify(integer() | nil, String.t() | atom() | nil, term()) :: kind()
  def classify(status, error_type, message) do
    text = message |> to_string() |> String.downcase()
    type = error_type |> to_string() |> String.downcase()

    # spec 68 T15: bind by_type result once.
    type_kind = if(type != "", do: by_type(type))

    cond do
      SwarmCode.Domain.LLM.context_overflow?(text) -> :context_overflow
      model_missing?(status, type, text) -> :model_missing
      type_kind != nil -> type_kind
      String.starts_with?(text, "crashed:") -> :bug
      any?(text, @usage_phrases) -> :usage_limit
      status && by_status(status, text) -> by_status(status, text)
      String.contains?(text, "declined this request") -> :refusal
      String.contains?(text, "rate limit") -> :rate_limit
      String.contains?(text, "overloaded") -> :overloaded
      String.contains?(text, "unauthorized") -> :unauthorized
      any?(text, @timeout_phrases) -> :timeout
      any?(text, @network_phrases) -> :network
      true -> :provider
    end
  end

  # Tool errors are classified from their text too ("file not found:
  # model_not_found", "app/models/user.rb does not exist"). So of text alone only the
  # sentence `LLM.HTTP` makes counts; every other wording needs a status or an error
  # type, which say that a provider answered.
  defp model_missing?(nil, "", text), do: advises_another_model?(text)

  defp model_missing?(status, type, text) do
    {type, words} = if status, do: provider_error(type, text), else: {type, text}

    type == "model_not_found" or advises_another_model?(words) or
      (not web_page?(text) and
         (missing_model_code?(text) or
            String.contains?(text, "unknown provider for model") or
            says_model_missing?(words) or
            says_model_invalid?(words) or
            (refused?(status, type) and says_model_unavailable?(words)) or
            ((status == 404 or type == "not_found_error") and only_names_model?(words))))
  end

  defp advises_another_model?(text) do
    Regex.match?(
      ~r/the model "[^"]+" is not available from .+?\. choose another model, then retry\./,
      text
    )
  end

  # The same beginning in a provider's own words can be about now ("… from this
  # server while it restarts"), so it counts only where the status, or the type of an
  # error inside a stream, is not one that is worth another try.
  defp says_model_unavailable?(words),
    do: Regex.match?(~r/the model "[^"]+" is not available from /, words)

  defp refused?(nil, type), do: by_type(type) == :provider
  defp refused?(status, _type), do: status in 400..499 and status not in [408, 409, 425, 429]

  # A web site answers a wrong address with a page of its own; its text is about
  # anything.
  defp web_page?(text), do: Regex.match?(~r/\A\s*<(?:!doctype|html)\b/, text)

  # The code as a word of its own, not a part of a path or of another name
  # ("file not found: test/model_not_found_test.exs").
  defp missing_model_code?(text),
    do: Regex.match?(~r/(?<![\w\/.-])model_not_found(?![\w\/-]|\.\w)/, text)

  # The model itself is what is missing: "The model `x` does not exist", "model 'x'
  # not found", "models/x is not found". Not a file or an address named beside it, so
  # a name without quotes has to look like a model's ("the model endpoint does not
  # exist" is about the endpoint).
  defp says_model_missing?(words) do
    Regex.match?(
      ~r"""
      (?<![\w/.-]) (?<!for\s)
      (?: model (?:\sid)? :? \s+
          (?: ["'`] [^"'`]{1,200} ["'`] \s+
            | [^\s"'`,;]{0,200} [\d._:/-] [^\s"'`,;]{0,200} \s+ )?
          (?: (?:does|is|was|could) \s )? not \s (?:exist|found|be\sfound)
        | models/ [^\s/]{1,200} \s (?:is|was) \s not \s found )
      \b
      """x,
      words
    )
  end

  # Gateways that check the name against their own list: "x is not a valid model ID"
  # and "Invalid model name passed in model=x".
  defp says_model_invalid?(words) do
    Regex.match?(
      ~r/\S is not a valid model id\b|\binvalid model name passed in model=\S/,
      words
    )
  end

  # Anthropic's whole message for one is "model: x".
  defp only_names_model?(words),
    do: Regex.match?(~r/(?:^|[:"]\s*)model: [^\s"]+(?:$|")/, words)

  # The type and the words of a provider's error body. What is not JSON (a
  # gateway's plain text, a body cut at its ceiling) is the words itself; a cut one
  # still has the backslashes in front of its quotes.
  defp provider_error(type, text) do
    case Jason.decode(text) do
      {:ok, json} -> error_fields(json, type, text)
      {:error, _reason} -> {type, String.replace(text, ~S(\"), ~S("))}
    end
  end

  defp error_fields([first | _rest], type, text), do: error_fields(first, type, text)
  defp error_fields(%{"error" => %{} = error}, type, text), do: error_fields(error, type, text)
  defp error_fields(%{"error" => words}, type, _text) when is_binary(words), do: {type, words}

  defp error_fields(%{"type" => type, "message" => words}, _type, _text)
       when is_binary(type) and is_binary(words),
       do: {type, words}

  defp error_fields(%{"message" => words}, type, _text) when is_binary(words), do: {type, words}
  defp error_fields(_json, type, text), do: {type, text}

  # Anthropic's `error.type` on an in-band event, and the reason string the
  # transport retry uses for the same failures ("network", "rate limit", …).
  defp by_type("rate_limit_error"), do: :rate_limit
  defp by_type("rate limit"), do: :rate_limit
  defp by_type("overloaded_error"), do: :overloaded
  defp by_type("api_error"), do: :overloaded
  defp by_type("server"), do: :overloaded
  defp by_type("authentication_error"), do: :unauthorized
  defp by_type("permission_error"), do: :unauthorized
  defp by_type("network"), do: :network
  defp by_type("deadline"), do: :timeout
  defp by_type("timeout"), do: :timeout
  defp by_type("billing_error"), do: :usage_limit
  defp by_type("refusal"), do: :refusal
  defp by_type("invalid_request_error"), do: :provider
  defp by_type("not_found_error"), do: :provider
  defp by_type(_other), do: nil

  defp by_status(status, _text) when status in [401, 403], do: :unauthorized
  defp by_status(429, _text), do: :rate_limit
  defp by_status(status, _text) when status in [408, 504], do: :timeout
  defp by_status(529, _text), do: :overloaded
  defp by_status(status, _text) when status >= 500, do: :overloaded
  defp by_status(status, _text) when status in [400, 404, 409, 413, 422], do: :provider
  defp by_status(_status, _text), do: nil

  defp any?(text, phrases), do: Enum.any?(phrases, &String.contains?(text, &1))

  @doc """
  The kind of whatever a provider (or a fake) returned, 2-tuple or 3-tuple.

  `{:error, kind, message}` keeps its kind; `{:error, message}` is classified
  from its text, which is the path `LLM.Fake` and every gateway that stringifies
  early take.
  """
  @spec of(term()) :: kind() | nil
  def of({:error, kind, _message}) when is_atom(kind), do: kind
  def of({:error, message}), do: classify(nil, nil, message)
  def of(_other), do: nil

  @doc "The message of a 2- or 3-tuple error."
  @spec message(term()) :: String.t()
  def message({:error, kind, message}) when is_atom(kind), do: to_string(message)
  def message({:error, message}), do: to_string(message)
  def message(other), do: to_string(inspect(other))
end
