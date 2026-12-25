defmodule SwarmCode.Daemon.Service.ApprovalCall do
  @moduledoc """
  What a client shows of a tool call that waits for approval.

  A call that fits is its arguments, all of them and whole, which the client draws
  as it likes. Any other is the engine's card (`ApprovalText`): the command or the
  path first, the head and the tail of every long text, and between them a line
  that says how much is not shown. `whole/2` is what the client then opens.

  All forms hide the same credentials (`PendingInteractions.redact_args/1`) and write
  out what a terminal would hide (`ApprovalText.visible/1`). Pure. Both take time for
  a call of many values, so a card is made once, by who shows it.
  """

  alias SwarmCode.Domain.Engine.{ApprovalText, PendingInteractions}

  # What a terminal draws of one call before it cuts for itself.
  @inline 4_096
  # The arguments as JSON that are read for it, as much as a node stores.
  @json 8_192
  # What a wire reference may say of a text's size.
  @max_total 16_777_216
  @redacted "[REDACTED]"
  @ends "what follows is not shown here"
  @stopped @redacted <> "\n⋯ #{@ends} ⋯"
  # The engine's line about a cut, when that is not in an argument with its size in
  # front: of a list, which is one line, or of the text of many arguments.
  @list_cut ~r/\A⋯ [\d,]+ bytes? not shown · 1 line · .* in all ⋯\n/u
  @text_cut ~r/\A⋯ [\d,]+ bytes? not shown( · .* in all ⋯)\n/u
  # The engine's line of the files a call names. No argument begins like that: a name
  # with a blank in it is quoted.
  @files ~r/\A[\d,]+ files?: /

  @type card :: %{
          preview: String.t(),
          command: String.t() | nil,
          reason: String.t() | nil,
          total: pos_integer() | nil
        }

  @doc """
  The card of one row of `PendingInteractions.rows/4`. `total` is the size of the
  whole call when the card leaves something of it out, else nil. A card in the
  engine's words carries no `command` or `reason` beside them.
  """
  @spec card(map()) :: card()
  def card(row) do
    case inline(row[:args]) do
      nil ->
        text_card(to_string(row[:tool]), row[:card], row[:bytes])

      json ->
        %{preview: json, command: safe(row[:command]), reason: safe(row[:reason]), total: nil}
    end
  end

  defp inline(json) when is_binary(json) and byte_size(json) <= @json do
    with {:ok, %{} = args} <- Jason.decode(json),
         %{} = args <- PendingInteractions.redact_args(args),
         shown = written_out(args),
         # Two names that read the same once written out would be one argument.
         true <- weight(shown) <= @inline and entries(shown) == entries(args),
         do: Jason.encode!(shown),
         else: (_ -> nil)
  end

  defp inline(_long_or_unknown), do: nil

  defp safe(nil), do: nil
  defp safe(text), do: text |> PendingInteractions.redact_text() |> seen()

  defp seen(text), do: ApprovalText.visible(text)

  defp written_out(%{} = map), do: Map.new(map, fn {k, v} -> {seen(k), written_out(v)} end)
  defp written_out(list) when is_list(list), do: Enum.map(list, &written_out/1)
  defp written_out(text) when is_binary(text), do: seen(text)
  defp written_out(value), do: value

  defp weight(%{} = map), do: Enum.reduce(map, 0, fn {k, v}, n -> n + weight(k) + weight(v) end)
  defp weight(list) when is_list(list), do: Enum.reduce(list, 0, &(&2 + weight(&1)))
  defp weight(text) when is_binary(text), do: byte_size(text)
  defp weight(_value), do: 8

  defp entries(%{} = map),
    do: Enum.reduce(map, map_size(map), fn {_key, value}, n -> n + entries(value) end)

  defp entries(list) when is_list(list), do: Enum.reduce(list, 0, &(&2 + entries(&1)))
  defp entries(_value), do: 0

  defp text_card(tool, card, bytes) when is_binary(card) do
    {text, held?} = hold_back(card, tool, :card)
    text = text |> redact_card() |> not_json(tool)

    %{
      preview: text,
      command: nil,
      reason: nil,
      total:
        if(held? or ApprovalText.cut?(card),
          do: (bytes || 0) |> max(byte_size(text) + 1) |> min(@max_total)
        )
    }
  end

  defp text_card(tool, _none, _bytes) do
    words = "⋯ its arguments could not be read, so they are not shown ⋯"
    %{preview: tool <> "\n" <> words, command: nil, reason: nil, total: nil}
  end

  # A client takes a preview that starts like JSON for the arguments of the call.
  defp not_json(text, tool) do
    json? = text |> String.trim_leading() |> String.starts_with?("{")
    if json?, do: tool <> "\n" <> text, else: text
  end

  @doc """
  All of a call as it is read; `full` is what `RunServer.approval_text/2` answers.
  """
  @spec whole(String.t(), String.t()) :: String.t()
  def whole(full, tool) do
    {text, _held?} = hold_back(full, tool, :whole)
    text |> PendingInteractions.redact_text() |> ApprovalText.visible()
  end

  # The engine's line about a cut is no part of what stands before it. No text of a
  # call has a `⋯` on the card: `ApprovalText.visible/1` writes it out.
  defp redact_card(text) do
    [first | cuts] = Regex.split(~r/\n⋯ [^\n]* ⋯(?:\n|\z)/u, text, include_captures: true)
    parts = [["", first] | cuts |> Enum.chunk_every(2) |> Enum.map(&after_cut/1)]
    {last, before} = List.pop_at(parts, -1)

    before
    |> Enum.map(fn [mark, part] -> [mark, before_cut(part)] end)
    |> List.insert_at(-1, [hd(last), PendingInteractions.redact_text(List.last(last))])
    |> IO.iodata_to_binary()
  end

  # The engine cuts without looking what is there, so a cut can go through a credential.
  # Of its start is hidden what would be if it went on,
  @goes_on String.duplicate("a1", 8)

  defp before_cut(part) do
    shown = PendingInteractions.redact_text(part <> @goes_on)

    if String.ends_with?(shown, @goes_on),
      do: String.replace_suffix(shown, @goes_on, ""),
      else: shown
  end

  # and its rest is left out with the middle: as much of the tail as would be hidden after
  # some part of a name that was cut off. The line about the cut counts it.
  @starts for word <- ~w(api_key= access_token= password= secret=) ++ ["bearer "],
              length <- 1..byte_size(word),
              uniq: true,
              do: binary_part(word, 0, length)

  defp after_cut([mark, tail]) do
    case Regex.run(~r/\A\n⋯ ([\d,]+) bytes?( .*)\z/su, mark) do
      [_mark, bytes, words] ->
        rest = rest_of_one(tail)
        kept = binary_part(tail, rest, byte_size(tail) - rest)
        # A tail that is one word goes whole, and its line with it.
        words = if kept =~ ~r/\A(?:\n|\z)/, do: String.trim_trailing(words), else: words
        ["\n⋯ #{digits(number(bytes) + rest)} bytes#{words}", kept]

      nil ->
        [mark, tail]
    end
  end

  defp rest_of_one(tail) do
    @starts
    |> Enum.flat_map(fn start ->
      for {at, size} <- PendingInteractions.credentials(start <> tail),
          at < byte_size(start),
          do: at + size - byte_size(start)
    end)
    |> Enum.max(fn -> 0 end)
    |> max(0)
    |> past(PendingInteractions.credentials(tail))
  end

  # A credential that begins in what goes, goes with it.
  defp past(rest, found) do
    case Enum.find(found, fn {at, size} -> at < rest and at + size > rest end) do
      {at, size} -> past(at + size, found)
      nil -> rest
    end
  end

  defp number(digits), do: digits |> String.replace(",", "") |> String.to_integer()

  defp digits(n),
    do: n |> Integer.to_string() |> String.replace(~r/(?<=\d)(?=(\d{3})+$)/, ",")

  # ------------------------------------------------ variables and headers

  # The engine hides what stands under a secret name. A map of variables or headers
  # holds credentials under any name, so all of it is hidden here, as it is in a
  # call's arguments. Only calls with free arguments have one. The texts write its
  # values as `env.NAME: value`, or as `env.NAME · 2 lines · 90 bytes` with the
  # value below; in the whole call that size says where it ends. On the card, where
  # the value may be cut, nothing does, and the card stops there.
  defp hold_back(text, "mcp__" <> _, form) do
    # The first line names the server and its tool.
    {first, rest} = line(text)
    {rest, held?} = hold_lines(rest, form, [])
    {first <> rest, held?}
  end

  defp hold_back(text, "workflow_run", form), do: hold_lines(text, form, [])
  defp hold_back(text, _tool, _form), do: {text, false}

  defp hold_lines("", _form, done), do: {joined(done), false}

  defp hold_lines(text, form, done) do
    {line, rest} = line(text)

    case label(line) do
      {:sized, names, bytes} ->
        held? = held?(names, "two\nlines")

        cond do
          held? and form == :card ->
            {joined([@stopped, line | done]), true}

          form == :card ->
            {value, rest} = value_on_card(rest, bytes)
            hold_lines(rest, form, [value, line | done])

          true ->
            {value, rest} = value(rest, bytes)
            hold_lines(rest, form, [if(held?, do: @redacted <> "\n", else: value), line | done])
        end

      {:short, names, label, value} ->
        cut? = form == :card and String.starts_with?(rest, "⋯ ")

        cond do
          held?(names, value) and cut? ->
            {joined([@stopped, label | done]), true}

          held?(names, value) ->
            hold_lines(rest, form, [hidden(value), label | done])

          cut? and value =~ ~r/\A[\[{].*{/ ->
            {joined([@stopped, label | done]), true}

          cut? and rest =~ @list_cut ->
            {mark, rest} = line(rest)
            hold_lines(rest, form, [mark, json(value), label | done])

          true ->
            hold_lines(rest, form, [json(value), label | done])
        end

      nil ->
        # What comes after a cut of many arguments may be the end of a secret, or begin
        # in the middle of its name, and nothing tells.
        case form == :card and Regex.run(@text_cut, line) do
          [_line, in_all] ->
            {joined(["⋯ " <> @ends <> in_all | done]), true}

          _no_such_cut ->
            {mark, rest} =
              if line =~ @files and rest =~ @list_cut, do: line(rest), else: {"", rest}

            hold_lines(rest, form, [mark, line | done])
        end
    end
  end

  defp joined(done), do: done |> Enum.reverse() |> IO.iodata_to_binary()

  # A line with the break it ends in.
  defp line(text) do
    case String.split(text, "\n", parts: 2) do
      [line, rest] -> {line <> "\n", rest}
      [line] -> {line, ""}
    end
  end

  defp value(text, bytes) do
    case text do
      <<value::binary-size(^bytes), "\n", rest::binary>> -> {value <> "\n", rest}
      _the_last_one -> {text, ""}
    end
  end

  # The same on the card: whole, or its head and its tail around the line about the cut.
  # A text with characters that were written out has another size here, and its lines are
  # then read as the names they look like.
  defp value_on_card(text, bytes) do
    with :error <- sized(text, bytes),
         [{at, length}, {n, digits}] <-
           Regex.run(~r/^⋯ ([\d,]+) bytes? not shown ⋯\n/mu, text, return: :index),
         left = text |> binary_part(n, digits) |> number(),
         start = at + length,
         tail when tail >= 0 <- bytes - left - max(at - 1, 0),
         {value, rest} <- text |> binary_slice(start..-1//1) |> sized(tail) do
      {binary_part(text, 0, start) <> value, rest}
    else
      {value, rest} -> {value, rest}
      _of_another_size -> {"", text}
    end
  end

  defp sized(text, bytes) do
    case text do
      <<value::binary-size(^bytes), "\n", rest::binary>> -> uncut(value <> "\n", rest)
      <<value::binary-size(^bytes)>> -> uncut(value, "")
      _other -> :error
    end
  end

  defp uncut(value, rest), do: if(value =~ ~r/^⋯ /mu, do: :error, else: {value, rest})

  # `a.b[0]."odd name": value`, or the name with the size of what is below it.
  defp label(line) do
    name = ~S/(?:[\w-]+|"(?:[^"\\]|\\.)*")/
    path = "#{name}(?:\\.#{name}|\\[\\d+\\])*"

    case Regex.run(~r/\A(#{path})(?:: | · [\d,]+ lines? · ([\d,]+) bytes?\n\z)/u, line) do
      [_line, path, bytes] ->
        {:sized, names(path), number(bytes)}

      [label, path] ->
        {:short, names(path), label, String.replace_prefix(line, label, "")}

      nil ->
        nil
    end
  end

  defp names(path), do: Enum.map(Regex.scan(~r/[\w-]+|"(?:[^"\\]|\\.)*"/u, path), &hd/1)

  # Below such a name everything is held back; the last name speaks for its value.
  defp held?(names, value) do
    {above, [last]} = Enum.split(names, -1)

    Enum.any?(above, &PendingInteractions.secret?(&1, ["text"])) or
      PendingInteractions.secret?(last, plain(String.trim_trailing(value, "\n")))
  end

  defp plain(value) when value in ["null", "true", "false", ~s(""), "{}", "[]"], do: nil
  defp plain(<<first, _::binary>> = value) when first in [?{, ?[], do: [value]

  defp plain(value) do
    case Float.parse(value) do
      {number, ""} -> number
      _text -> value
    end
  end

  defp hidden(value),
    do: if(String.ends_with?(value, "\n"), do: @redacted <> "\n", else: @redacted)

  # A value deep in a call is written as JSON.
  defp json(<<first, _::binary>> = value) when first in [?{, ?[] do
    with {:ok, term} <- Jason.decode(value),
         hidden when hidden != term <- PendingInteractions.redact_args(term) do
      Jason.encode!(hidden) <> if(String.ends_with?(value, "\n"), do: "\n", else: "")
    else
      _nothing_to_hide -> value
    end
  end

  defp json(value), do: value
end
