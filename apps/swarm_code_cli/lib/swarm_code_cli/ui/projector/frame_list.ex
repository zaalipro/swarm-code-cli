defmodule SwarmCodeCLI.UI.Projector.FrameList do
  @moduledoc """
  A scrolled list of frames with a cursor on one of them ("runs in frames"):
  the painter takes the rows on screen from `window/5`, the reducer asks
  `keep_visible/4` which offset shows the frame it has just moved to. Pure.

  The list is made of blocks that know their height and draw their rows only
  when asked: with 20 runs most of them are not on screen.
  """
  alias SwarmCodeCLI.UI.Projector.Panel.Draw
  alias SwarmCodeCLI.UI.Scene.Block
  alias SwarmCodeCLI.UI.State

  @typedoc "What a block stands for (nil for no frame), its height and its rows."
  @type block :: {key :: term(), non_neg_integer(), (-> [Block.RichText.t()])}
  @type span :: %{key: term(), first: non_neg_integer(), height: non_neg_integer()}
  @type layout :: %{total: non_neg_integer(), spans: [span()]}

  @doc "How many rows the blocks have under each other, and where each frame stands."
  @spec layout([block()]) :: layout()
  def layout(blocks) do
    {spans, total} =
      Enum.map_reduce(blocks, 0, fn {key, height, _rows}, first ->
        {%{key: key, first: first, height: height}, first + height}
      end)

    %{total: total, spans: Enum.reject(spans, &is_nil(&1.key))}
  end

  @doc """
  The `height` rows from `offset` on, each `width` cells. Where rows are cut,
  the first or the last one says how many and which key shows them.
  """
  @spec window([block()], integer(), non_neg_integer(), pos_integer(), State.t()) ::
          [Block.RichText.t()]
  def window(blocks, offset, height, width, state) do
    %{total: total} = layout(blocks)
    offset = clamp(offset, total, height)
    below = max(0, total - offset - height)
    more = &more(&1, &2, &3, width, state)
    rows = visible(blocks, offset, height)

    # A view of one or two rows has none to give up.
    if height > 2 do
      rows
      |> replace(0, offset > 0, fn -> more.(:above, offset + 1, "PgUp") end)
      |> replace(-1, below > 0, fn -> more.(:below, below + 1, "PgDn") end)
    else
      rows
    end
  end

  defp visible(blocks, offset, height) do
    {rows, _first} =
      Enum.flat_map_reduce(blocks, 0, fn {_key, count, rows}, first ->
        from = max(0, offset - first)
        taken = min(count, offset + height - first) - from
        {if(taken > 0, do: Enum.slice(rows.(), from, taken), else: []), first + count}
      end)

    rows
  end

  defp replace(rows, at, true, row), do: List.replace_at(rows, at, row.())
  defp replace(rows, _at, false, _row), do: rows

  defp more(glyph, count, key, width, state) do
    text = "#{Draw.g(glyph, state)} #{count} more rows  #{key}"
    Draw.row([{text, :text_faint}], [], width, state)
  end

  @doc "`offset` inside a list of `total` rows of which `height` show."
  @spec clamp(integer(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def clamp(offset, total, height), do: offset |> min(total - height) |> max(0)

  @doc """
  The offset that shows the frame `key` whole, with one row to spare for each
  `more rows` line; of a frame taller than that, its top.
  """
  @spec keep_visible(integer(), layout(), term(), non_neg_integer()) :: non_neg_integer()
  def keep_visible(offset, %{total: total, spans: spans}, key, height) do
    case Enum.find(spans, &(&1.key == key)) do
      nil -> offset
      span -> follow(span, span == hd(spans), offset, height)
    end
    |> clamp(total, height)
  end

  defp follow(%{first: first, height: rows}, first?, offset, height) do
    cond do
      # What stands above the first frame comes into view with it.
      first? and first + rows + 1 <= height -> 0
      rows > height - 2 -> first - 1
      first - 1 < offset -> first - 1
      first + rows + 1 > offset + height -> first + rows + 1 - height
      true -> offset
    end
  end
end
