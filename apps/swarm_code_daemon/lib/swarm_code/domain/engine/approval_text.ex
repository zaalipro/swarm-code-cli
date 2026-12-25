defmodule SwarmCode.Domain.Engine.ApprovalText do
  @moduledoc """
  What a person reads before a tool call is approved, built from the whole call.

  `build/2` gives the named fields an approval carries while it waits:

    * `:card`: at most 2,000 characters. The command or the path comes first,
      then the short arguments, then the long ones and the content of a file
      with their line count and size. A text that does not fit keeps its head
      and its tail, and a line between them says how many bytes are not shown;
    * `:full`: every argument, whole, for a copy. What shows it to a person
      passes it through `visible/1`, as the card already is;
    * `:path`: the one file the call names, else nil;
    * `:bytes`: the size of `:full`.

  Both texts are valid UTF-8 whatever the arguments hold (a byte that is not
  text shows as U+FFFD), and a value under a secret name (`MCP.Server.secret_name?/1`)
  shows as `[REDACTED]` at any depth. An MCP server takes whatever it is sent, so
  its calls name every argument and quote what could be read as something else:
  but for what is redacted, two different calls never read the same. Pure: the
  operation builds it in its own task, so the run's process never formats a large
  call.
  """

  alias SwarmCode.Domain.MCP.Server
  alias SwarmCode.Domain.Tools.Ref

  @type t :: %{
          card: String.t(),
          full: String.t(),
          path: String.t() | nil,
          bytes: non_neg_integer()
        }

  # Characters are counted as code points: four bytes at most, so a card also
  # fits the byte bound of a node's `detail`. One that is written out counts as
  # what is written.
  @card 2_000
  # The least room a cut text gets; below it the card is a head and a tail of
  # the whole text instead of one of each argument.
  @least 240
  # The longest cut mark, line breaks included.
  @mark 90
  @one_line 200
  @breaks ["\r\n", "\n", "\r"]
  # Deeper values are shown as JSON.
  @depth 6
  @redacted "[REDACTED]"
  # No other text: a shell runs the end of `Bearer x;reboot`.
  @bearer ~r/\ABearer[ \t]+[\w.~+\/=-]{4,}\z/i
  # Stricter than what hides a server's configured values: a branch `sk-fix-login`
  # or an issue `SK-1042` is what the user has to read. A key has a long run of
  # letters and digits.
  @api_key ~r/^sk-(?=.*\d)(?=[\w-]*[A-Za-z0-9]{16})[\w-]+$/

  # What says most about a call, in the order it is shown.
  @subjects ~w(command path url query)
  @order ~w(name title action run from to path branch scope message text task old_string new_string)

  # `⋯` stands in no text of a call: `visible/1` writes it out there.
  @cut ~r/^⋯ [\d,]+ bytes? not shown( · .+)? ⋯$/mu

  # What a page or a terminal would hide, act on or reorder the text by: control
  # characters (a tab and a line feed are what they look like), the marks of
  # right-to-left text, and every character that draws nothing, or nothing but a
  # blank (spaces without a width, fillers, tags, all but the last two variation
  # selectors): a model reads a sentence written in tags like any other. What
  # joins emoji and letters (U+200C, U+200D, U+FE0E, U+FE0F) stays, ordinary text
  # needs it. And the sign of a cut.
  defguardp unseen(code)
            when code in 0x00..0x08 or code in 0x0B..0x1F or code in 0x7F..0x9F or
                   code in [0x00AD, 0x034F, 0x061C, 0x200B, 0x200E, 0x200F, 0x22EF] or
                   code in [0x2800, 0x3164, 0xFEFF, 0xFFA0] or code in 0x115F..0x1160 or
                   code in 0x17B4..0x17B5 or code in 0x180B..0x180F or
                   code in 0x2028..0x202E or code in 0x2060..0x206F or
                   code in 0xFE00..0xFE0D or code in 0xFFF0..0xFFFB or
                   code in 0x1BCA0..0x1BCA3 or code in 0x1D173..0x1D17A or
                   code in 0xE0000..0xE0FFF

  @doc "The texts of one call. `tool` is the tool's ref, or its name."
  @spec build(Ref.t() | String.t(), map()) :: t()
  def build(tool, args) when is_map(args) do
    {about, others} = parts(tool, redact_call(args))
    full = join(about ++ others)
    shown = String.replace_invalid(full)

    %{
      card: about |> card(others, full) |> String.replace_invalid(),
      full: shown,
      path: path(args),
      bytes: byte_size(shown)
    }
  end

  @doc """
  A text as a person has to see it: what would be hidden, or would reorder the
  rest, is written as its code (`<U+202E>`), and both ends of line are one.
  """
  @spec visible(String.t()) :: String.t()
  def visible(text), do: visible(text, "")

  defp visible("", seen), do: seen
  defp visible("\r\n" <> rest, seen), do: visible(rest, seen <> "\n")

  defp visible(<<code::utf8, rest::binary>>, seen) when unseen(code),
    do: visible(rest, seen <> written(code))

  # Byte by byte, since a text that was cut may not be valid any more.
  defp visible(<<byte, rest::binary>>, seen), do: visible(rest, <<seen::binary, byte>>)

  # On its own it also ends a line.
  defp written(?\r), do: "<U+000D>\n"

  defp written(code),
    do: "<U+" <> (code |> Integer.to_string(16) |> String.pad_leading(4, "0")) <> ">"

  @doc "Whether a card leaves something out (it then says so in a line of its own)."
  @spec cut?(String.t() | nil) :: boolean()
  def cut?(card) when is_binary(card), do: Regex.match?(@cut, card)
  def cut?(_card), do: false

  defp path(%{"path" => path}) when is_binary(path) and path != "",
    do: String.replace_invalid(path)

  defp path(%{"files" => [%{"path" => path}]}) when is_binary(path) and path != "",
    do: String.replace_invalid(path)

  defp path(_args), do: nil

  # ------------------------------------------------------------------ secrets

  # What the call is about can look like a key without being one (a folder named
  # `sk-notes`): the command, path, url or query itself, and the path of each file.
  defp redact_call(args) do
    Map.new(args, fn
      {key, value} when key in @subjects and is_binary(value) ->
        {key, redact_subject(value)}

      {"files", files} when is_list(files) ->
        {"files", Enum.map(files, &redact_file/1)}

      {key, value} ->
        {key, redact(key, value)}
    end)
  end

  defp redact_file(%{"path" => path} = file) when is_binary(path),
    do: file |> redact() |> Map.put("path", redact_subject(path))

  defp redact_file(file), do: redact("files", file)

  defp redact_subject(value), do: if(value =~ @bearer, do: @redacted, else: value)

  defp redact(map), do: Map.new(map, fn {key, value} -> {key, redact(key, value)} end)

  defp redact(_key, value) when value in [nil, true, false, ""], do: value

  # `max_tokens: 4096` is an amount, not a credential.
  defp redact(key, value) when is_number(value) do
    name = String.replace(text(key), ~r/token/i, "")
    if Server.secret_name?(name), do: @redacted, else: value
  end

  defp redact(key, value) when is_list(value) do
    if Server.secret_name?(text(key)), do: @redacted, else: Enum.map(value, &redact(key, &1))
  end

  defp redact(key, value) when is_map(value) and not is_struct(value) do
    if Server.secret_name?(text(key)), do: @redacted, else: redact(value)
  end

  defp redact(key, value) do
    shown = text(value)

    if Server.secret_name?(text(key)) or shown =~ @bearer or shown =~ @api_key,
      do: @redacted,
      else: value
  end

  # -------------------------------------------------------------------- parts

  # `{label, text}` for everything there is to read; only the text is ever cut.
  # First what the call is about, then its other arguments.
  defp parts(tool, args) do
    mcp? = match?(%Ref{kind: :mcp}, tool)
    name = tool_name(tool)
    {subject, args} = subject(name, args, mcp?)

    {long, short} =
      args
      |> Enum.sort_by(fn {key, _value} -> rank(key) end)
      |> Enum.map(fn {key, value} ->
        value |> values(name(key), 0) |> Enum.map(&part(&1, mcp?))
      end)
      |> Enum.split_with(&Enum.any?(&1, fn {label, text} -> sized?(label) or long?(text) end))

    others = Enum.concat(short ++ long)

    cond do
      subject == [] and others == [] -> {[{"", name <> ", without arguments"}], []}
      mcp? -> {[{"", name} | subject], others}
      true -> {subject, others}
    end
  end

  # The title of an MCP call is not on the approval, so its card names the tool.
  defp tool_name(%Ref{kind: :mcp} = ref),
    do: "#{ref.server_name || "mcp"}: #{ref.tool_name || ref.name}"

  defp tool_name(%Ref{name: name}), do: name
  defp tool_name(name), do: to_string(name)

  defp subject(tool, args, mcp?) do
    case Enum.find(@subjects, &(is_binary(args[&1]) and args[&1] != "")) do
      nil ->
        {files(args), args}

      key when mcp? ->
        {[part({key, args[key]}, true)], Map.delete(args, key)}

      "command" ->
        {why, rest} = why(tool, Map.delete(args, "command"))
        {[{"", args["command"]} | why], rest}

      key ->
        {[{"", one_line(args[key])}], Map.delete(args, key)}
    end
  end

  defp why("run_command", %{"justification" => why} = args) when is_binary(why) and why != "",
    do: {[{"— ", why}], Map.delete(args, "justification")}

  defp why(_tool, args), do: {[], args}

  defp files(%{"files" => [_ | _] = files}) do
    names = for %{"path" => path} <- files, is_binary(path), do: one_line(path)
    [{count(length(files), "file") <> ": ", Enum.join(names, ", ")}]
  end

  defp files(_args), do: []

  # Every value with the way to it as its label (`files[0].path`). A very long
  # name is not repeated in front of everything below it: that is JSON, once.
  defp values(%{} = map, label, depth)
       when map_size(map) > 0 and depth < @depth and byte_size(label) <= @one_line and
              not is_struct(map) do
    map
    |> Enum.sort_by(fn {key, _value} -> rank(key) end)
    |> Enum.flat_map(fn {key, value} -> values(value, label <> "." <> name(key), depth + 1) end)
  end

  defp values([_ | _] = list, label, depth)
       when depth < @depth and byte_size(label) <= @one_line do
    if Enum.any?(list, &(is_map(&1) or is_list(&1) or (is_binary(&1) and long?(&1)))) do
      list
      |> Enum.with_index()
      |> Enum.flat_map(fn {value, i} -> values(value, "#{label}[#{i}]", depth + 1) end)
    else
      [{label, list}]
    end
  end

  defp values(value, label, _depth), do: [{label, value}]

  defp rank(key), do: {Enum.find_index(@order, &(&1 == key)) || length(@order), name(key)}

  # The content of a file has its size however short it is.
  defp part({"content", ""}, false), do: {"content · " <> size(""), ""}
  defp part({"content", text}, false) when is_binary(text), do: sized("content", text)

  defp part({label, ""}, _mcp?), do: {label <> ": ", ~s("")}

  defp part({label, value}, mcp?) when is_binary(value) do
    cond do
      long?(value) -> sized(label, value)
      mcp? and json?(value) -> {label <> ": ", quoted(value)}
      true -> {label <> ": ", value}
    end
  end

  defp part({label, value}, _mcp?), do: {label <> ": ", text(value)}

  defp sized(label, text), do: {"#{label} · #{size(text)}\n", text}
  defp sized?(label), do: String.ends_with?(label, "\n")

  defp long?(text), do: byte_size(text) > @one_line or String.contains?(text, @breaks)

  # The string "false" is not the value false.
  # Only what begins like JSON is decoded: a call can hold thousands of short texts.
  defp json?(text) do
    (text =~ ~r/\A\s*[-\d\[{"]/ or String.trim(text) in ~w(true false null)) and
      match?({:ok, _value}, Jason.decode(text))
  end

  # A name with anything but letters, digits, `_` and `-` in it is quoted: `a.b`
  # is the b of a, and `"a.b"` one name.
  defp name(key) when is_binary(key),
    do: if(key =~ ~r/\A[\w-]+\z/, do: key, else: quoted(key))

  defp name(key), do: text(key)

  defp one_line(text), do: if(String.contains?(text, @breaks), do: whole(text), else: text)

  defp quoted(text) do
    case Jason.encode(text) do
      {:ok, json} -> json
      {:error, _not_text} -> whole(text)
    end
  end

  defp text(value) when is_binary(value), do: value
  defp text(value) when is_atom(value) and value not in [nil, true, false], do: to_string(value)

  defp text(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _reason} -> whole(value)
    end
  rescue
    _not_json -> whole(value)
  end

  defp whole(value), do: inspect(value, limit: :infinity, printable_limit: :infinity)

  defp size(text), do: count(lines(text), "line") <> " · " <> count(byte_size(text), "byte")

  defp lines(""), do: 0

  defp lines(text) do
    breaks = length(:binary.matches(text, @breaks))
    if String.ends_with?(text, @breaks), do: breaks, else: breaks + 1
  end

  defp count(1, word), do: "1 " <> word
  defp count(n, word), do: digits(n) <> " " <> word <> "s"

  defp digits(n),
    do: n |> Integer.to_string() |> String.replace(~r/(?<=\d)(?=(\d{3})+$)/, ",")

  # --------------------------------------------------------------------- card

  defp join(parts), do: Enum.map_join(parts, "\n", fn {label, text} -> label <> text end)

  # Where the arguments are too many for a share each, what the call is about
  # keeps its own and they get one together.
  defp card(about, others, full) do
    if chars(full) <= @card,
      do: visible(full),
      else: shared(about ++ others) || shared(about ++ [{"", join(others)}]) || cut(full, @card)
  end

  # Every long text gets the same share of the card, each with its own head,
  # mark and tail: a long reason cannot push the end of the command off it.
  defp shared(parts) do
    labels = Enum.reduce(parts, 0, fn {label, _text}, sum -> sum + chars(label) + 1 end)
    room = room(parts |> Enum.map(fn {_label, text} -> chars(text) end) |> Enum.sort(), labels)

    if room >= @least do
      Enum.map_join(parts, "\n", fn {label, text} ->
        visible(label) <>
          if(chars(text) <= room, do: visible(text), else: cut(text, room, label))
      end)
    end
  end

  defp room(sizes, labels), do: room(sizes, length(sizes), @card - labels)

  defp room([size | rest], n, left) when size * n <= left, do: room(rest, n - 1, left - size)
  defp room([], _n, left), do: left
  defp room(_sizes, n, left), do: div(left, n)

  # The label of a long argument already says how long it is.
  defp cut(text, max, label \\ "") do
    keep = max(max - @mark, 0)
    tail = tail(text, div(keep * 2, 5))
    head = head(text, keep - div(keep * 2, 5))
    left = byte_size(text) - byte_size(head) - byte_size(tail)
    all = if sized?(label), do: "", else: " · #{size(text)} in all"

    "#{visible(head)}\n⋯ #{count(left, "byte")} not shown#{all} ⋯\n#{visible(tail)}"
  end

  # The bytes of the first and of the last `n` characters of the card.
  defp head(text, n), do: binary_part(text, 0, byte_size(text) - byte_size(drop(text, n)))

  defp drop(text, n) do
    case step(text) do
      {_bytes, width, rest} when width <= n -> drop(rest, n - width)
      _end -> text
    end
  end

  # A character is four bytes at most, so the last `n` are in the last 4n bytes.
  defp tail(text, n) do
    from = max(byte_size(text) - 4 * n, 0)

    {bytes, _left} =
      text
      |> binary_part(from, byte_size(text) - from)
      |> last_first([])
      |> Enum.reduce_while({0, n}, fn {bytes, width}, {sum, left} ->
        if width <= left, do: {:cont, {sum + bytes, left - width}}, else: {:halt, {sum, left}}
      end)

    binary_part(text, byte_size(text) - bytes, bytes)
  end

  defp last_first(text, sizes) do
    case step(text) do
      {bytes, width, rest} -> last_first(rest, [{bytes, width} | sizes])
      nil -> sizes
    end
  end

  # Counts no further than the card's size: past it every text is too long.
  defp chars(text), do: chars(text, 0)
  defp chars(_text, n) when n > @card, do: n

  defp chars(text, n) do
    case step(text) do
      {_bytes, width, rest} -> chars(rest, n + width)
      nil -> n
    end
  end

  # The next character: its bytes in the text, its characters on the card, the
  # rest. A byte that is not text counts as one.
  defp step(""), do: nil
  defp step("\r\n" <> rest), do: {2, 1, rest}

  defp step(<<code::utf8, rest::binary>>) do
    width = if unseen(code), do: byte_size(written(code)), else: 1
    {byte_size(<<code::utf8>>), width, rest}
  end

  defp step(<<_byte, rest::binary>>), do: {1, 1, rest}
end
