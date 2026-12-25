defmodule SwarmCode.Daemon.Service.ApprovalCall do
  @moduledoc """
  What a client shows of a tool call that waits for approval.

  A call that fits is its arguments, all of them and whole, which the client draws
  as it likes. Any other is the engine's card (`ApprovalText`): the command or the
  path first, the head and the tail of every long text, and between them a line
  that says how much is not shown. `whole/1` is what the client then opens.

  All forms hide the same credentials (`PendingInteractions.redact_args/1`; the engine's
  texts are made without them, `approval_text/2` there) and write out what a terminal
  would hide (`ApprovalText.visible/1`). Pure. Both take time for a call of many values,
  so a card is made once, by who shows it.
  """

  alias SwarmCode.Domain.Engine.{ApprovalText, PendingInteractions}

  # What a terminal draws of one call before it cuts for itself.
  @inline 4_096
  # The arguments as JSON that are read for it, as much as a node stores.
  @json 8_192
  # What a wire reference may say of a text's size.
  @max_total 16_777_216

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
    text = not_json(card, tool)

    %{
      preview: text,
      command: nil,
      reason: nil,
      total:
        if(ApprovalText.cut?(card),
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

  @doc "All of a call as it is read; `full` is what `RunServer.approval_text/2` answers."
  @spec whole(String.t()) :: String.t()
  def whole(full), do: ApprovalText.visible(full)
end
