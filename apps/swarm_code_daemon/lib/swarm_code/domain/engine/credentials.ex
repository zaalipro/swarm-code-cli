defmodule SwarmCode.Domain.Engine.Credentials do
  @moduledoc """
  CLI-local (not synced from the desktop): a text without the credentials it spells out.

  A person reads the text before a call is approved, and it can be a command, or a script
  that the call writes. So what could be run is never hidden, and only two things are:

    * a value in one word with its name: `password=x`, `--secret='x'`, `"password":"x"`;
    * a value that can only be a key, a long run of letters and digits (`key_end/2`), after
      a name, after `Bearer`, and `sk-…` anywhere.

  Any other is shown: in `password: x` the value can be the command. It is one in
  `sudo -p password: x`, and what stands before the name does not say (a line of a file that
  goes to `xargs`, an array, a text for another shell). An address and a path are shown too.

  A value ends at a blank, a quote, a backslash, a comma, a closing brace, an operator (`;`,
  `|`, `>` …) or an expansion (`$`, a backquote), and these are shown: of a quoted password
  with a blank in it, only the first word is hidden. What this cannot tell is a value that the
  text itself runs later, through a variable (`secret=reboot; $secret`) or as the name of a
  file: there the reader sees that something hidden is run. `credentials_test.exs` asks bash
  and zsh about the rest.

  Every step goes over its own part of the text once: a call can hold megabytes.
  """

  @redacted "[REDACTED]"
  @starred "***"
  @names "api[_-]?key|access[_-]?token|password|secret(?:[_-]?(?:access[_-]?)?key(?:[_-]?base)?)?"
  @words Regex.compile!(@names <> "|bearer|sk-", "i")
  # What a cut credential goes on with, to be told as one.
  @goes_on String.duplicate("a1", 8)
  # How much of a long value is looked at, and how far before a name `://` and `${` are.
  @look 4_096
  @near 256

  defguardp is_blank(c) when c in [?\s, ?\t]
  defguardp is_quote(c) when c in [?", ?']
  # The bytes of a letter outside ASCII are of a word too.
  defguardp is_word(c)
            when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?_, ?-] or c in 128..255

  @doc "`text` with `[REDACTED]`, or `***` after `Bearer` and `sk-`, for each value."
  @spec hide(String.t()) :: String.t()
  def hide(text) do
    {shown, at} =
      @words
      |> Regex.scan(text, return: :index)
      |> Enum.reduce({[], 0}, fn [{start, size}], {shown, at} ->
        # A word in a value that is hidden is a part of it.
        case start >= at && value(text, start, start + size) do
          {from, to, mark} -> {[shown, binary_part(text, at, from - at), mark], to}
          _none -> {shown, at}
        end
      end)

    if at == 0,
      do: text,
      else: IO.iodata_to_binary([shown, binary_part(text, at, byte_size(text) - at)])
  end

  @doc "`hide/1` of a text whose end was cut off, maybe in a credential."
  @spec hide_start(String.t()) :: String.t()
  def hide_start(text), do: String.replace_suffix(hide(text <> @goes_on), @goes_on, "")

  # Where the value that belongs to the word is, and what to write for it.
  defp value(text, start, word_end) do
    case at(text, word_end - 1) do
      ?- -> key(text, start, word_end)
      c when c in ~c"rR" -> bearer(text, word_end)
      _name -> named(text, start, word_end)
    end
  end

  # As the engine tells a key (`ApprovalText`): a branch `sk-fix-login` is what the user has
  # to read, and so is `task-1042-login`.
  defp key(text, start, from) do
    if binary_part(text, start, 3) == "sk-" and not word?(at(text, start - 1)) do
      to = forward(text, from, &word?/1)
      if long_run?(binary_part(text, from, to - from)), do: {from, to, @starred}
    end
  end

  defp bearer(text, word_end) do
    from = blanks(text, word_end)
    to = key_end(text, from)
    if from > word_end and to != nil, do: {from, to, @starred}
  end

  defp named(text, start, word_end) do
    {after_name, name_end} = quote_at(text, word_end)
    separator = blanks(text, name_end)

    with {sign, separator_end} <- separator(text, separator),
         value = blanks(text, separator_end),
         {before_value, from} = quote_at(text, value),
         false <- hidden?(text, from),
         glued? = separator == name_end and value == separator_end,
         to when is_integer(to) <-
           if(glued? and (sign == ?= or after_name != nil or before_value != nil),
             do: word_end(text, back(text, start, &name?/1), from),
             else: key_end(text, from)
           ) do
      {from, to, @redacted}
    else
      _shown -> nil
    end
  end

  # `=`, `:` or `:=`, and where it ends. `==`, `=~`, `=>` and `::` are something else.
  defp separator(text, at) do
    case {at(text, at), at(text, at + 1)} do
      {?:, ?=} -> {?=, at + 2}
      {?:, ?:} -> nil
      {?=, next} when next in ~c"=~>" -> nil
      {c, _next} when c in ~c":=" -> {c, at + 1}
      _other -> nil
    end
  end

  defp hidden?(text, from),
    do: binary_part(text, from, min(10, byte_size(text) - from)) == @redacted

  # The end of a value in one word with its name. `./password=x` and `<password=x` are files,
  # `${password=x}` stands for `x`, and in `https://password=x@host` the host is what counts.
  defp word_end(text, name, from) do
    before = back(text, name, &is_blank/1)
    near = max(name - @near, 0)
    near = binary_part(text, near, name - near)

    unless at(text, name - 1) == ?/ or at(text, before - 1) in ~c"<>" or expansion?(near) do
      to = forward(text, from, &(not ends?(&1)))
      host? = near =~ "://" and :binary.match(text, "@", scope: {from, to - from}) != :nomatch
      if to > from and not host?, do: to
    end
  end

  defp expansion?(near),
    do: match?({_at, 2}, near |> :binary.matches(["${", "}", "\n"]) |> List.last())

  # In `{,password=}x` the `x` is a word of its own.
  defp ends?(c), do: c in ~c" \t\r\n\v\f,;&|<>()]}`$\"'\\"

  # The end of what is no word, no path and no address: with 16 letters and digits in a row; a
  # UUID; or parts with dots, the last longer than that of any host (a web token).
  defp key_end(text, from) do
    to = forward(text, from, &(name?(&1) or &1 in ~c"+=~"))
    next = at(text, to)
    value = binary_part(text, from, min(to - from, @look))

    if to - from >= 16 and (next == nil or ends?(next)) and
         ((long_run?(value) and not (value =~ ".")) or
            value =~ ~r/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i or
            value =~ ~r/\A[\w.-]*\.(?=[\w-]*\d)[\w-]{40,}\z/),
       do: to
  end

  defp long_run?(value) do
    value = binary_part(value, 0, min(byte_size(value), @look))
    value =~ ~r/[A-Za-z0-9]{16}/ and value =~ ~r/\d/
  end

  # ------------------------------------------------------------------- steps

  # A quote at `at`, also one written `\"`, and where the text goes on.
  defp quote_at(text, at) do
    case {at(text, at), at(text, at + 1)} do
      {c, _next} when is_quote(c) -> {c, at + 1}
      {?\\, c} when is_quote(c) -> {c, at + 2}
      _other -> {nil, at}
    end
  end

  defp word?(c), do: is_word(c)
  defp name?(c), do: is_word(c) or c == ?.
  defp blanks(text, at), do: forward(text, at, &is_blank/1)

  defp forward(text, at, part?) do
    c = at(text, at)
    if c != nil and part?.(c), do: forward(text, at + 1, part?), else: at
  end

  # The start of what ends before `at`.
  defp back(text, at, part?) do
    c = at(text, at - 1)
    if c != nil and part?.(c), do: back(text, at - 1, part?), else: at
  end

  defp at(text, at) when at >= 0 and at < byte_size(text), do: :binary.at(text, at)
  defp at(_text, _outside), do: nil
end
