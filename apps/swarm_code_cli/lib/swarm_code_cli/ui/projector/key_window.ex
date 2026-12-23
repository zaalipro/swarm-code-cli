defmodule SwarmCodeCLI.UI.Projector.KeyWindow do
  @moduledoc """
  Draws the keys window (`UI.KeyWindow`) for `Projector.Dialog`: a row per
  action, its key at the right edge, and three lines under the list that stay
  where they are: the search, what the row does (or what became of the last
  change), and the keys of the window itself.
  """

  alias SwarmCodeCLI.UI.{KeyWindow, SafeText, Width}
  alias SwarmCodeCLI.UI.Keymap.Docs
  alias SwarmCodeCLI.UI.Projector.{Density, RunRow, Support}
  alias SwarmCodeCLI.UI.Reducer
  alias SwarmCodeCLI.UI.Scene.{Block, Span}
  alias SwarmCodeCLI.UI.Settings.Editors.KeyCapture

  # What `Dialog` puts before the focused row where there are no colours.
  @plain_cue 8

  @doc "`{title, options, footer, focus, decor}`, as `Dialog` draws its pickers."
  def contents(window, state, rect) do
    policy = state.capabilities.ambiguous_width
    rows = KeyWindow.rows(state, window)
    chosen = KeyWindow.selected(state, window)

    widest = fn field ->
      rows |> Enum.map(&Width.cells(Map.fetch!(&1, field), policy)) |> Enum.max(fn -> 0 end)
    end

    columns = {widest.(:label), min(widest.(:keys), 24)}

    {options, decor} =
      rows
      |> Enum.chunk_by(& &1.group)
      |> Enum.flat_map(fn [%{group: group} | _] = members ->
        heading = Docs.group_title(group)
        id = "heading-" <> Atom.to_string(group)

        [
          {{id, Density.safe(heading, state, rect.width), nil}, {id, %{heading: heading}}}
          | Enum.map(members, &row(&1, &1 == chosen, window, columns, state, rect))
        ]
      end)
      |> Enum.unzip()

    empty =
      if rows == [],
        do: [{"empty", Density.safe("No key here is called that.", state, rect.width), nil}],
        else: []

    {Density.safe("Keys · " <> KeyWindow.title(window), state, rect.width - 2), options ++ empty,
     footer(window, chosen, rows, state, rect.width - 2), chosen && "key-" <> chosen.id,
     Map.new(decor)}
  end

  defp row(row, chosen?, window, {column, key_column}, state, rect) do
    policy = state.capabilities.ambiguous_width

    keys =
      cond do
        chosen? and window.capture != nil and window.capture.phase == :capture -> "press a key…"
        row.changed? -> "changed · " <> row.keys
        true -> row.keys
      end

    pad = fn text, to -> text <> String.duplicate(" ", max(to - Width.cells(text, policy), 0)) end
    title = pad.(row.label, column)
    # Rail, title, gap, help, gap, keys and the last cell.
    room = rect.width - 2 - 2 - column - 2 - 2 - Width.cells(keys, policy) - 1
    help = if room >= 12, do: Width.elide(row.help, room, :end, policy), else: ""
    id = "key-" <> row.id
    plain = max(rect.width - 2 - @plain_cue, 1)

    # Without colours the row is one line of text: action, key, words.
    text =
      Width.elide(title <> "  " <> pad.(keys, key_column) <> "  " <> help, plain, :end, policy)

    {{id, Density.safe(text, state, rect.width - 2), nil},
     {id,
      %{
        title: title,
        detail: help,
        query: window.query,
        current?: false,
        marks?: false,
        right: keys,
        right_role: :key
      }}}
  end

  defp footer(%{capture: %{} = capture} = window, _chosen, _rows, state, width) do
    lines =
      capture
      |> KeyCapture.display(Reducer.KeyWindow.ctx(state))
      |> Map.fetch!(:lines)

    ways =
      case window.capture.phase do
        :capture -> "Press the new key · Esc keeps the old one"
        :taken -> "The letter chooses · Esc keeps the old one"
        _refused -> "k presses another key · Esc keeps the old one"
      end

    [blank(state)] ++
      Enum.map(lines, &line(&1, state, width)) ++ [line([{ways, :text_faint}], state, width)]
  end

  defp footer(window, chosen, rows, state, width) do
    caret = SafeText.value(Support.glyph(:caret, state))

    search =
      if window.query == "",
        do: [{"Type to search", :text_faint}],
        else: [{"Search  ", :text_faint}, {window.query <> caret, :text_primary}]

    about =
      case {window.said, chosen} do
        {{words, role}, _} -> [{words, role}]
        {nil, nil} -> [{" ", :text_faint}]
        {nil, %{fixed?: true} = row} -> [{row.help <> " · this key is fixed", :text_muted}]
        {nil, %{changed?: true} = row} -> [{row.help <> " · Ctrl-R resets it", :text_muted}]
        {nil, row} -> [{row.help, :text_muted}]
      end

    at = min(window.selected + 1, length(rows))
    ways = "#{at} of #{length(rows)} · Enter changes the key · Esc closes"

    [
      blank(state),
      line(search, state, width),
      line(about, state, width),
      line([{ways, :text_faint}], state, width)
    ]
  end

  defp blank(state), do: Support.text(" ", state, 1)

  defp line(pieces, state, width) do
    policy = state.capabilities.ambiguous_width

    {spans, _} =
      Enum.flat_map_reduce(pieces, width, fn {text, role}, room ->
        text = Width.elide(text, max(room, 0), :end, policy)
        cells = Width.cells(text, policy)

        if cells == 0,
          do: {[], room},
          else:
            {[%Span{text: Density.safe(text, state, room), style: RunRow.tinted(role, state)}],
             room - cells}
      end)

    %Block.RichText{spans: spans}
  end
end
