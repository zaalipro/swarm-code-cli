defmodule SwarmCode.Domain.Engine.Credentials do
  @moduledoc """
  CLI-local (not synced from the desktop): a text without the credentials it spells out,
  `password=…`, `api-key: …`, `Bearer …` and a key `sk-…`.

  A person reads the text before a call is approved, and it can be a command, or a script
  that the call writes. So a value is hidden only where no shell would run it, and that
  depends on what stands before the name: in `sudo -p password: reboot` the word after the
  colon is the command. A value is hidden

    * in one word with its name: `password=x`, `--secret=x`, `"password":"x"`;
    * after a separator that is a word of its own: `password = x`;
    * after a name that would be the command itself: at the start of a line or after `;`
      (`first?/2`), and as an item of `{user: me, password: x}` (`item?/2`);
    * before a comma: no command is called `x,`;
    * in what `curl` sends, `-H 'api-key: x'` or `-d '{"password": "x"}'` (`sent?/3`);
    * anywhere, if it can only be a key: a long run of letters and digits.

  Any other is shown, as in `the password: x`. A value ends at a blank, a quote, a
  backslash, an operator (`;`, `|`, `>` …) or an expansion (`$`, a backquote), and these are
  shown: of a quoted password with a blank in it, only the first word is hidden.

  What this cannot tell is a value that the text itself runs later (`secret=reboot; $secret`):
  there the reader sees that something hidden is run. `credentials_test.exs` asks bash and zsh
  about the rest.

  Every step goes over its own part of the text once: a call can hold megabytes.
  """

  @redacted "[REDACTED]"
  @starred "***"
  @words ~r/api[_-]?key|access[_-]?token|password|secret|bearer|sk-/i
  # The signature of a JSON web token is longer than any part of the name of a host.
  @web_token ~r/\AeyJ[\w-]+\.eyJ[\w-]+\.[\w-]{40,}\z/
  @header ~w(-H --header)
  @body ~w(-d --data --data-raw --data-binary --json)
  # How far before a name `${` is looked for, past the flags that zsh takes there.
  @flags 64
  # What a cut credential goes on with, to be told as one.
  @goes_on String.duplicate("a1", 8)

  defguardp is_blank(c) when c in [?\s, ?\t]
  defguardp is_quote(c) when c in [?", ?']
  defguardp is_alnum(c) when c in ?a..?z or c in ?A..?Z or c in ?0..?9
  # The bytes of a letter outside ASCII are of a word too.
  defguardp is_word(c) when is_alnum(c) or c in [?_, ?-] or c in 128..255
  defguardp is_name(c) when is_word(c) or c == ?.
  defguardp is_token(c) when is_name(c) or c in [?~, ?+, ?/, ?=]

  @doc "`text` with `[REDACTED]`, or `***` after `Bearer` and `sk-`, for each value."
  @spec hide(String.t()) :: String.t()
  def hide(text) do
    {shown, at, _seen} =
      @words
      |> Regex.scan(text, return: :index)
      |> Enum.reduce({[], 0, {0, nil, false}}, fn [{start, size}], {shown, at, seen} ->
        # A word in a value that is hidden is a part of it.
        if start < at do
          {shown, at, seen}
        else
          seen = read(text, start, seen)

          case value(text, start, start + size, seen) do
            {from, to, mark} -> {[shown, binary_part(text, at, from - at), mark], to, seen}
            _none -> {shown, at, seen}
          end
        end
      end)

    if at == 0,
      do: text,
      else: IO.iodata_to_binary([shown, binary_part(text, at, byte_size(text) - at)])
  end

  @doc "`hide/1` of a text whose end was cut off, maybe in a credential."
  @spec hide_start(String.t()) :: String.t()
  def hide_start(text), do: String.replace_suffix(hide(text <> @goes_on), @goes_on, "")

  # What a shell knows at `to`: the quotes (or the comment) it is in, and whether the line
  # has a redirection, whose target is no word of the command.
  defp read(text, to, {at, inside, redirects}) when at < to do
    c = :binary.at(text, at)

    case {inside, c} do
      {_any, ?\n} when inside == ?# ->
        read(text, to, {at + 1, nil, false})

      {_any, ?\n} ->
        read(text, to, {at + 1, inside, false})

      {_any, c} when c in ~c"<>" ->
        read(text, to, {at + 1, inside, true})

      {inside, ?\\} when inside in [nil, ?"] ->
        # `ssh host "x \\> y"` redirects there.
        read(text, to, {at + 2, inside, redirects or at(text, at + 1) in ~c"<>"})

      {nil, c} when is_quote(c) ->
        read(text, to, {at + 1, c, redirects})

      {quote, quote} when is_quote(quote) ->
        read(text, to, {at + 1, nil, redirects})

      {nil, ?#} ->
        read(text, to, {at + 1, comment(at(text, at - 1)), redirects})

      _other ->
        read(text, to, {at + 1, inside, redirects})
    end
  end

  defp read(_text, _to, seen), do: seen

  defp comment(before) when before == nil or before in ~c" \t\n;&|(", do: ?#
  defp comment(_before), do: nil

  # Where the value that belongs to the word is, and what to write for it.
  defp value(text, start, word_end, seen) do
    case at(text, word_end - 1) do
      ?- -> key(text, start, word_end)
      c when c in ~c"rR" -> bearer(text, start, word_end, seen)
      _name -> named(text, start, word_end, seen)
    end
  end

  # As the engine tells a key (`ApprovalText`): a branch `sk-fix-login` is what the user has
  # to read, and so is `task-1042-login`.
  defp key(text, start, from) do
    if binary_part(text, start, 3) == "sk-" and not word?(at(text, start - 1)) do
      to = forward(text, from, &word?/1)
      if long_run?(text, from, to), do: {from, to, @starred}
    end
  end

  defp bearer(text, start, word_end, seen) do
    from = blanks(text, word_end)
    to = forward(text, from, &token?/1)

    if from > word_end and to - from >= 4 do
      {name, own, opening} = header_name(text, back(text, start, &name?/1))

      if place?(text, name, {own, opening}, {from, to}, seen) or key?(text, from, to),
        do: {from, to, @starred}
    end
  end

  # `Authorization: Bearer x`, or the word alone: its start, a quote after the name, and one
  # before `Bearer`.
  defp header_name(text, bearer) do
    before = at(text, bearer - 1)

    {opening, value} =
      cond do
        not is_quote(before) -> {nil, bearer}
        at(text, bearer - 2) == ?\\ -> {before, bearer - 2}
        true -> {before, bearer - 1}
      end

    colon = blanks_before(text, value) - 1
    quoted = if is_quote(at(text, colon - 1)), do: colon - 1, else: colon
    name_end = if quoted < colon and at(text, quoted - 1) == ?\\, do: quoted - 1, else: quoted
    name = back(text, name_end, &word?/1)

    if colon < value - 1 and at(text, colon) == ?: and name < name_end,
      do: {name, own(text, name, name_end), opening},
      else: {bearer, nil, nil}
  end

  defp named(text, start, word_end, seen) do
    {_quote, name_end} = quote_at(text, word_end)
    separator = blanks(text, name_end)

    with separator_end when is_integer(separator_end) <- separator_end(text, separator),
         value = blanks(text, separator_end),
         {opening, from} = quote_at(text, value),
         to = value_end(text, from),
         true <- something?(text, from, to),
         name = back(text, start, &name?/1),
         false <- expansion?(text, name),
         own = own(text, name, word_end),
         true <-
           (case {separator > name_end, value > separator_end} do
              {false, false} -> true
              {true, true} -> argument?(text, name, own, seen)
              _one_side -> false
            end) or key?(text, from, to) or
             (at(text, separator_end - 1) == ?: and
                place?(text, name, {own, opening}, {from, to}, seen)) do
      {from, to, @redacted}
    else
      _shown -> nil
    end
  end

  # The quote that a name in quotes has on both sides, written in the same way.
  defp own(text, name, name_end) do
    case {quote_at(text, name_end), at(text, name - 1), at(text, name - 2) == ?\\} do
      {{nil, _next}, _before, _escaped} -> nil
      {{quote, next}, quote, escaped} when escaped == (next - name_end == 2) -> quote
      _other -> :one_side
    end
  end

  # After `:`, `=` or `:=`. `==`, `=~`, `=>` and `::` are something else.
  defp separator_end(text, at) do
    case {at(text, at), at(text, at + 1)} do
      {?:, ?=} -> at + 2
      {?:, ?:} -> nil
      {?=, next} when next in ~c"=~>" -> nil
      {c, _next} when c in ~c":=" -> at + 1
      _other -> nil
    end
  end

  # The braces that close what the value stands in are no part of it.
  defp value_end(text, from) do
    to = forward(text, from, &(&1 not in ~c" \t\r\n\v\f,;&|<>()`$\"'\\"))
    max(from, back(text, to, &(&1 in ~c"}]")))
  end

  # Not hidden already, not only the start of a list or a map, and not the word `Bearer`,
  # whose value comes next.
  defp something?(text, from, to) do
    first = binary_part(text, from, min(10, byte_size(text) - from))

    forward(text, from, &(&1 in ~c"[{")) < to and first != @redacted and
      not (to - from == 6 and first =~ ~r/\Abearer/i)
  end

  # `${password:-x}` stands for `x`.
  defp expansion?(text, name) do
    from = max(name - @flags, 0)

    match?(
      {_at, 2},
      text
      |> binary_part(from, name - from)
      |> :binary.matches(["${", "}", "\n"])
      |> List.last()
    )
  end

  # ------------------------------------------------------------------- places

  # Whether the name is a word that a command gets, and the separator the next one. In
  # `sudo --password = x`, `sudo -p $password = x` and `flock >password = x` the separator is
  # what an option or a file is taken for, and `x` is the command.
  defp argument?(text, name, own, {_at, _inside, redirects}) do
    word = if own, do: name - 1, else: name
    before = at(text, word - 1)

    cond do
      at(text, name) == ?- or redirects -> false
      own != nil and at(text, word) != own -> false
      before in ~c"$@" -> first?(text, word - 1)
      before == ?\n -> at(text, word - 2) != ?\\
      true -> before == nil or before in ~c" \t;&|({"
    end
  end

  # Whether the name would be a command, or the value cannot be one.
  defp place?(text, name, {own, opening}, {from, to}, {_at, inside, redirects}) do
    before = at(text, name - 1)
    quoted = if at(text, name - 2) == ?\\, do: name - 2, else: name - 1
    word = if own, do: quoted, else: name
    {ending, next} = quote_at(text, to)

    cond do
      comma?(text, {from, to}, opening) ->
        true

      own != nil and before != own ->
        false

      own != nil or not is_quote(before) ->
        # `{password: x}`
        word = if at(text, word - 1) == ?{, do: word - 1, else: word

        first?(text, word) or (not redirects and item?(text, word)) or
          (at(text, word) == ?{ and at(text, word - 1) == inside and sent?(text, word - 1, @body))

      # One quote for both. It has to end right after the value: should it be one that ends
      # before the name, the value goes on with what the next one holds.
      opening != nil or inside != before or ending != before or not apart?(at(text, next)) ->
        false

      true ->
        (not redirects and first?(text, quoted)) or sent?(text, quoted, @header)
    end
  end

  # What follows a quote that ends a word. In `reboo"t"` the quote opens one, and with these
  # after it the word is the name of no command.
  defp apart?(c), do: c == nil or c in ~c" \t\r\n;&|<>(),}]:"

  # Whether a shell would look for a command at `word`: at the start of a line, or after what
  # ends another command. Or the line is none of a shell: an item (`- password: x`), a
  # comment, a line of a diff.
  defp first?(text, word) do
    before = blanks_before(text, word)

    case at(text, before - 1) do
      c when c in ~c";&|(" ->
        # `>&`, `>|` and `\;` end nothing.
        at(text, back(text, before, &(&1 in ~c";&|(")) - 1) not in ~c"\\<>"

      c when c in ~c"-+#/" ->
        line?(text, back(text, before, &(&1 in ~c"-+#/")))

      _other ->
        line?(text, before)
    end
  end

  # A line that ends in a backslash goes on with the next one.
  defp line?(text, at) do
    before = blanks_before(text, at)
    before == 0 or (at(text, before - 1) == ?\n and at(text, before - 2) != ?\\)
  end

  # `{user: me, password: x}`: no option waits after a word that ends like this.
  defp item?(text, word) do
    before = blanks_before(text, word)
    before < word and at(text, before - 1) in ~c",{"
  end

  # Whether the quote at `at` opens what one of the options takes.
  defp sent?(text, at, options) do
    at = if at(text, at - 1) == ?\\, do: at - 1, else: at
    joined = if at(text, at - 1) == ?=, do: at - 1, else: at
    name_end = blanks_before(text, joined)
    name = back(text, name_end, &word?/1)

    binary_part(text, name, name_end - name) in options and
      (name_end < joined or (joined < at and after_word?(text, name)))
  end

  # `ssh host sudo -p --header="password: x"`: the other shell gets it without quotes, and what
  # `-p` takes ends before the last word.
  defp after_word?(text, option) do
    word_end = blanks_before(text, option)
    word = back(text, word_end, &(&1 not in ~c" \t\n\"'"))

    word < word_end and word_end < option and at(text, word) != ?- and
      not quote?(at(text, word - 1))
  end

  # A shell makes words of the parts of `{x,y}`, and `x` of `[x]`.
  defp comma?(text, {from, to}, nil),
    do:
      at(text, to) == ?, and
        :binary.match(text, ["{", "["], scope: {from, to - from}) == :nomatch

  defp comma?(text, {_from, to}, opening) do
    {closing, next} = quote_at(text, to)
    closing == opening and at(text, next) == ?,
  end

  # An address and a path are what the user has to read.
  defp key?(text, from, to) do
    (forward(text, from, &(word?(&1) or &1 in ~c"+=~")) == to and long_run?(text, from, to)) or
      (to - from < 16_384 and binary_part(text, from, to - from) =~ @web_token)
  end

  # Sixteen letters and digits in a row, and a digit in the word.
  defp long_run?(text, from, to), do: long_run?(text, from, to, 0, false, false)

  defp long_run?(_text, _at, _to, _run, true, true), do: true
  defp long_run?(_text, to, to, _run, _long, _digit), do: false

  defp long_run?(text, at, to, run, long, digit) do
    c = :binary.at(text, at)
    run = if is_alnum(c), do: run + 1, else: 0
    long_run?(text, at + 1, to, run, long or run == 16, digit or c in ?0..?9)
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
  defp name?(c), do: is_name(c)
  defp token?(c), do: is_token(c)
  defp quote?(c), do: is_quote(c)

  defp blanks(text, at), do: forward(text, at, &is_blank/1)
  defp blanks_before(text, at), do: back(text, at, &is_blank/1)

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
