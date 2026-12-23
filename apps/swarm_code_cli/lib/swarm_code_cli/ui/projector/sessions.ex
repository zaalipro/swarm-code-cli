defmodule SwarmCodeCLI.UI.Projector.Sessions do
  @moduledoc """
  The /sessions page (`UI.Sessions`), from the top:

      row 0        the title and the three tabs with their counts; the search
      row 1        a rule, thick under the tab in view (the search on a narrow
                   screen)
      rows 2..     the list, and from 110 columns on the preview beside it
      rows - 3     a rule
      rows - 2     the marks and the keys that act on them, or a field's error
      rows - 1     the status row, which carries the notices

  Pure, over `Home.Canvas`. The row the selection is on has a fill and the thick
  edge, so it reads without colour. A question is drawn over the page, faint
  behind it.
  """

  alias SwarmCodeCLI.UI.{Keymap, SafeText, Sessions, Width}
  alias SwarmCodeCLI.UI.Home.{Canvas, CopyCommand, View}
  alias SwarmCodeCLI.UI.Keymap.SessionsBindings
  alias SwarmCodeCLI.UI.Projector.Panel.{Glyph, Model}
  alias SwarmCodeCLI.UI.Projector.Settings.{Popover, Text}
  alias SwarmCodeCLI.UI.Projector.Status
  alias SwarmCodeCLI.UI.Scene.{Cursor, Rect, Region}
  alias SwarmCodeCLI.UI.Settings.Buffer

  @minute 60_000
  @hour 60 * @minute
  @day 24 * @hour

  @doc "The page's region and cursor, or nil while it is closed."
  @spec project(map(), term()) :: nil | {[Region.t()], Cursor.t() | nil}
  def project(%{sessions: %Sessions{} = page} = state, layout) do
    %{columns: width, rows: height} = state.size
    grid = Sessions.grid(width, height)

    {canvas, cursor} =
      Canvas.new(state, width, height - 1)
      |> header(page, grid)
      |> list(state, page, grid)

    canvas =
      canvas
      |> preview(state, page, grid)
      |> rule(height - 3)
      |> footer(state, page, height - 2)

    {canvas, cursor} = question({canvas, cursor}, state, page)

    region = %Region{
      id: "sessions",
      role: :main,
      rect: %Rect{x: 0, y: 0, width: width, height: height},
      label: SafeText.chrome(:empty),
      blocks:
        Canvas.rows(canvas, state) ++ Status.project(state, layout.class, width, home: true),
      focus: :active
    }

    {[region], if(state.terminal_focus == :gained, do: cursor)}
  end

  def project(_state, _layout), do: nil

  # ----------------------------------------------------------------- header

  defp header(canvas, page, grid) do
    canvas = rule(canvas, 1)
    wide? = canvas.width >= 100

    {canvas, at} =
      if canvas.width >= 60,
        do: put(canvas, 0, 1, "Sessions    ", {:text_primary, [:bold]}),
        else: {canvas, 1}

    {canvas, tabs_end} =
      Enum.reduce(Sessions.tabs(), {canvas, at}, fn tab, {canvas, at} ->
        active? = tab == page.tab
        name = tab_name(tab, wide?)
        role = if active?, do: {:accent, [:bold]}, else: :text_muted
        {canvas, next} = put(canvas, 0, at, name, role)

        {canvas, next} =
          case page.counts do
            %{^tab => count} -> put(canvas, 0, next + 1, "#{count}", :text_faint)
            _ -> {canvas, next}
          end

        canvas = if active?, do: thick(canvas, 1, at, next), else: canvas
        {canvas, next + if(wide?, do: 4, else: 2)}
      end)

    search_field(canvas, page, grid, tabs_end)
  end

  defp tab_name(:project, true), do: "This project"
  defp tab_name(:project, false), do: "Project"
  defp tab_name(:archived, _), do: "Archived"
  defp tab_name(:all, true), do: "All projects"
  defp tab_name(:all, false), do: "All"

  # The search beside the tabs, or on the row under them while it is in use.
  defp search_field(canvas, page, %{search: :header}, tabs_end) do
    from = max(tabs_end, canvas.width - 38)
    search_text(canvas, page, 0, from, canvas.width - 1 - from)
  end

  defp search_field(canvas, page, _grid, _tabs_end) do
    if searching?(page) or page.query != "" do
      canvas = put(canvas, 1, 0, String.duplicate(" ", canvas.width), :text_primary) |> elem(0)
      search_text(canvas, page, 1, 1, canvas.width - 2)
    else
      {canvas, nil}
    end
  end

  defp searching?(page), do: match?({:search, _}, page.mode)

  defp search_text(canvas, %{mode: {:search, buffer}}, row, col, room) do
    {canvas, col} = put(canvas, row, col, "/ ", {:accent, [:bold]})
    field(canvas, buffer, row, col, room - 2)
  end

  defp search_text(canvas, %{query: ""}, row, col, room) do
    words = Canvas.clip(canvas, "/ search titles and your messages", room)
    {put(canvas, row, col, words, :text_faint) |> elem(0), nil}
  end

  defp search_text(canvas, %{query: query}, row, col, room) do
    {canvas, col} = put(canvas, row, col, "/ ", :text_muted)
    {put(canvas, row, col, Canvas.clip(canvas, query, room - 2), :text_primary) |> elem(0), nil}
  end

  # A text field: the part of the text around the caret that fits, on a fill.
  defp field(canvas, %Buffer{} = buffer, row, col, room) do
    {before, rest} = Buffer.split(buffer)
    before = drop_to(canvas, before, max(room - 1, 1))
    used = Canvas.cells(canvas, before)
    canvas = Canvas.paint(canvas, row, col, col + room, :card)
    canvas = put(canvas, row, col, String.duplicate(" ", max(room, 0)), :text_primary) |> elem(0)
    text = before <> take(canvas, rest, room - used)
    {canvas, _} = put(canvas, row, col, text, :text_primary)
    {canvas, %Cursor{x: col + used, y: row, shape: :bar, visible?: true}}
  end

  # The end of `text` that fits `room` cells.
  defp drop_to(canvas, text, room) do
    if Canvas.cells(canvas, text) <= room,
      do: text,
      else: drop_to(canvas, text |> String.graphemes() |> tl() |> Enum.join(), room)
  end

  defp take(canvas, text, room) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({"", 0}, fn grapheme, {acc, used} ->
      size = Canvas.cells(canvas, grapheme)

      if used + size > room,
        do: {:halt, {acc, used}},
        else: {:cont, {acc <> grapheme, used + size}}
    end)
    |> elem(0)
  end

  # ------------------------------------------------------------------- list

  defp list({canvas, cursor}, state, page, grid) do
    {top, height} = grid.body
    lines = lines(page)

    case lines do
      [] ->
        words = Text.wrap(state, empty_words(state, page), max(grid.list - 6, 10))

        canvas =
          words
          |> Enum.with_index(top + 1)
          |> Enum.reduce(canvas, fn {line, row}, canvas ->
            put(canvas, row, 4, line, :text_faint) |> elem(0)
          end)

        {canvas, cursor}

      _ ->
        cols = columns(page, grid)
        at = Enum.find_index(lines, &match?({:row, _, true}, &1)) || 0
        first = (at - div(height, 2)) |> min(length(lines) - height) |> max(0)

        lines
        |> Enum.slice(first, height)
        |> Enum.with_index(top)
        |> Enum.reduce({canvas, cursor}, fn {line, row}, acc ->
          list_line(acc, state, page, grid, cols, line, row)
        end)
    end
  end

  # The rows under their headings. Headings only where something is pinned.
  defp lines(page) do
    rows = Enum.map(Sessions.rows(page), &{:row, &1, &1.id == page.selected})
    {pinned, rest} = Enum.split_with(rows, fn {:row, row, _} -> row.pinned end)

    lines =
      if page.tab != :archived and pinned != [],
        do:
          [{:head, "Pinned"} | pinned] ++ if(rest == [], do: [], else: [{:head, "Recent"} | rest]),
        else: rows

    lines ++ tail(page, rows)
  end

  defp tail(page, rows) do
    case Sessions.list(page) do
      %{next: next} when next != nil ->
        if length(rows) >= Sessions.max_rows(),
          do: [{:note, "Older ones: / searches all of them."}],
          else: [{:note, "…"}]

      _ ->
        []
    end
  end

  defp empty_words(state, page) do
    cond do
      page.error? ->
        "The sessions could not be read. Enter tries again."

      Sessions.list(page) == nil ->
        "Reading the sessions…"

      page.query != "" ->
        "Nothing matches “#{page.query}”. Esc clears the search."

      page.tab == :archived ->
        "No archived sessions." <>
          press(state, :sessions_archive, &" Press #{&1} on a session to put it away.")

      true ->
        "No sessions yet." <> press(state, :sessions_new, &" Press #{&1} to start one.")
    end
  end

  # With the key as it is now; a key that was taken away is not named.
  defp press(state, id, words) do
    overrides = Keymap.overrides(state)

    case Status.home_key_words([id], :sessions, overrides, state.capabilities.ascii?) do
      nil -> ""
      key -> words.(key)
    end
  end

  # Where a row's parts sit, from the right edge inwards; what does not fit goes.
  defp columns(page, grid) do
    last = grid.list - 1
    all? = page.tab == :all
    runs? = grid.runs? and not (all? and grid.list < 90)
    age = last - 6
    words = if(runs?, do: age - 10, else: age) - if(grid.words?, do: 11, else: 3)
    project = if all? and grid.words?, do: words - 15

    %{
      last: last,
      runs: if(runs?, do: age),
      words: words,
      words?: grid.words?,
      project: project,
      title: 4,
      title_end: (project || words) - 1
    }
  end

  defp list_line({canvas, cursor}, _state, _page, _grid, _cols, {:head, words}, row),
    do: {put(canvas, row, 2, words, {:text_muted, [:bold]}) |> elem(0), cursor}

  defp list_line({canvas, cursor}, _state, _page, _grid, _cols, {:note, words}, row),
    do: {put(canvas, row, 4, words, :text_faint) |> elem(0), cursor}

  defp list_line({canvas, cursor}, state, page, grid, cols, {:row, entry, selected?}, row) do
    tier = Glyph.tier(state.capabilities)

    canvas =
      if selected? do
        fill = if Sessions.context(page) == :sessions_confirm, do: :hover, else: :selection

        canvas
        |> put(row, 0, Glyph.get(:frame_sel, tier), :accent)
        |> elem(0)
        |> Canvas.paint(row, 1, grid.list, fill)
      else
        canvas
      end

    canvas =
      if is_map_key(page.marks, entry.id),
        do:
          put(canvas, row, 2, if(tier == :ascii, do: "v", else: "✓"), {:accent, [:bold]})
          |> elem(0),
        else: canvas

    canvas = facts(canvas, state, page, cols, entry, row, tier)
    room = cols.title_end - cols.title

    case page.mode do
      {:rename, id, buffer, _} when id == entry.id ->
        field(canvas, buffer, row, cols.title, room)

      _ ->
        role = title_role(entry, selected?)

        {put(canvas, row, cols.title, Canvas.clip(canvas, entry.title, room), role) |> elem(0),
         cursor}
    end
  end

  defp title_role(%{unread: true}, _selected?), do: {:text_primary, [:bold]}
  defp title_role(_entry, true), do: {:text_primary, [:bold]}
  defp title_role(%{archived_at: at}, _selected?) when at != nil, do: :text_muted
  defp title_role(_entry, _selected?), do: :text_primary

  defp facts(canvas, state, page, cols, entry, row, tier) do
    canvas =
      if cols.project do
        name = if entry.project_id == nil, do: "No project", else: entry.project
        put(canvas, row, cols.project, Canvas.clip(canvas, name, 13), :text_faint) |> elem(0)
      else
        canvas
      end

    canvas =
      case state_words(entry, cols.words?, tier) do
        nil -> canvas
        {words, role} -> put(canvas, row, cols.words, words, role) |> elem(0)
      end

    canvas =
      if cols.runs,
        do:
          canvas
          |> Canvas.rputs(row, cols.runs, [{count(entry.runs, "run"), :text_faint}])
          |> elem(0),
        else: canvas

    at = if page.tab == :archived, do: entry.archived_at, else: entry.updated_at
    canvas |> Canvas.rputs(row, cols.last, [{age(at, state.now), :text_faint}]) |> elem(0)
  end

  # One word per row, the first that applies; on a small screen its glyph.
  defp state_words(entry, words?, tier) do
    dot = Glyph.get(:dot_on, tier)

    cond do
      entry.waiting > 0 -> {if(words?, do: "! waiting", else: "!"), {:warning, [:bold]}}
      entry.live -> {if(words?, do: dot <> " working", else: dot), :accent}
      not words? -> nil
      entry.current -> {"open", :text_muted}
      entry.held -> {"in use", :text_muted}
      entry.unread -> {"unread", {:text_primary, [:bold]}}
      entry.scheduled -> {"scheduled", :text_faint}
      true -> nil
    end
  end

  # ---------------------------------------------------------------- preview

  defp preview(canvas, _state, _page, %{preview: nil}), do: canvas

  defp preview(canvas, state, page, %{preview: col} = grid) do
    {top, height} = grid.body
    bar = if canvas.ascii?, do: "|", else: "│"
    width = canvas.width - col - 1

    canvas =
      Enum.reduce(top..(top + height - 1), canvas, fn row, canvas ->
        put(canvas, row, grid.list, bar, :border) |> elem(0)
      end)

    case Sessions.selected(page) do
      nil ->
        canvas

      row ->
        {head, tail} = preview_lines(canvas, state, page, row, width)
        head = Enum.take(head, height)
        tail = Enum.take(tail, -max(height - length(head), 0))

        (head ++ tail)
        |> Enum.with_index(top)
        |> Enum.reduce(canvas, fn {line, at}, canvas ->
          Canvas.puts(canvas, at, col, line) |> elem(0)
        end)
    end
  end

  defp preview_lines(canvas, state, page, row, width) do
    shown = Sessions.preview(page, row)
    clip = &Canvas.clip(canvas, &1, width)

    dates =
      [
        if(row.project_id == nil, do: "No project", else: row.project),
        "started #{day(row.created_at, state.now)}, last used #{ago(row.updated_at, state.now)}"
      ]
      |> Enum.join(" · ")

    numbers =
      case shown do
        nil ->
          count(row.runs, "run")

        preview ->
          [
            count(preview.runs, "run"),
            count(preview.messages, "message"),
            tokens(preview.tokens),
            preview.cost_usd && View.money(preview.cost_usd)
          ]
          |> Enum.filter(& &1)
          |> Enum.join(" · ")
      end

    more =
      [
        row.archived_at && "archived #{ago(row.archived_at, state.now)}",
        shown && shown.branches > 0 &&
          "#{count(shown.branches, "agent branch", "agent branches")} not merged",
        not Sessions.here?(page, row) && is_binary(row.root_path) &&
          CopyCommand.abbreviate(row.root_path, View.launch_fact(state, :home))
      ]
      |> Enum.filter(&is_binary/1)

    head =
      [[{clip.(row.title), {:text_primary, [:bold]}}], [{clip.(dates), :text_faint}]] ++
        Enum.map([numbers | more], &[{clip.(&1), :text_faint}]) ++ [[]]

    {head, said(canvas, state, page, row, shown, width)}
  end

  defp said(_canvas, _state, page, row, nil, _width) do
    if Sessions.preview_fresh?(page, row),
      do: [[{"What was said here could not be read.", :text_faint}]],
      else: [[{"Reading…", :text_faint}]]
  end

  defp said(_canvas, _state, _page, _row, %{items: []}, _width),
    do: [[{"No messages yet.", :text_faint}]]

  defp said(canvas, state, _page, _row, %{items: items}, width) do
    items
    |> Enum.map(fn item ->
      {who, role} = speaker(item.role)
      name = String.pad_trailing(who, 8)
      text = if item.cut, do: item.text <> " …", else: item.text

      body =
        text
        |> String.split(["\r\n", "\n"])
        |> Enum.reject(&(String.trim(&1) == ""))
        |> Enum.flat_map(&Text.wrap(state, &1, width))
        |> Enum.map(&[{Canvas.clip(canvas, &1, width), :text_primary}])

      [[{name, {role, [:bold]}}, {moment(item.at, state.now), :text_faint}] | body]
    end)
    |> Enum.intersperse([[]])
    |> Enum.concat()
  end

  defp speaker(:user), do: {"You", :text_primary}
  defp speaker(:assistant), do: {"ncode", :accent}
  defp speaker(:swarm), do: {"Swarm", :accent}
  defp speaker(:workflow), do: {"Workflow", :accent}
  defp speaker(:compact), do: {"Summary", :text_muted}
  defp speaker(:error), do: {"Error", :error}
  defp speaker(:shell), do: {"Shell", :text_muted}

  # ------------------------------------------------------- footer, question

  defp footer(canvas, _state, %{mode: {:rename, _, _, error}}, row) when is_binary(error),
    do: put(canvas, row, 1, Canvas.clip(canvas, error, canvas.width - 2), :error) |> elem(0)

  defp footer(canvas, state, page, row) do
    # The page's own keys, also while a window is open over it.
    context = Sessions.context(page)
    marked = map_size(page.marks)
    selected = Sessions.selected(page)

    facts = %{
      marked?: marked > 0,
      none?: selected == nil,
      archived?: page.tab == :archived,
      here?: selected == nil or Sessions.here?(page, selected),
      rename?: match?({:rename, _, _, _}, page.mode)
    }

    help = hint(state, context, {[:help], "keys"})
    right = if help, do: Canvas.parts_cells(canvas, help) + 2, else: 0

    canvas =
      if help, do: Canvas.rputs(canvas, row, canvas.width - 1, help) |> elem(0), else: canvas

    {canvas, col} =
      if marked > 0,
        do: put(canvas, row, 1, "#{marked} marked   ", {:text_primary, [:bold]}),
        else: {canvas, 1}

    context
    |> SessionsBindings.footer(facts)
    |> Enum.map(&hint(state, context, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce_while({canvas, col}, fn parts, {canvas, at} ->
      parts = if at > col, do: [{" · ", :text_ghost} | parts], else: parts

      if at + Canvas.parts_cells(canvas, parts) > canvas.width - 1 - right,
        do: {:halt, {canvas, at}},
        else: {:cont, Canvas.puts(canvas, row, at, parts)}
    end)
    |> elem(0)
  end

  defp hint(state, context, {ids, words}) do
    case Status.home_key_words(ids, context, Keymap.overrides(state), state.capabilities.ascii?) do
      nil -> nil
      key -> [{key, {:text_muted, [:bold]}}, {" " <> words, :text_faint}]
    end
  end

  # The question over the page, which stays readable behind it, faint.
  defp question({canvas, _cursor}, state, %{mode: {:confirm, %{confirm: confirm}}}) do
    width = min(canvas.width - 4, 64)
    wrapped = Enum.flat_map(confirm.lines, &Text.wrap(state, &1, width - 4))
    title = Canvas.clip(canvas, confirm.title, width - 4)
    confirm = %{confirm | lines: wrapped, title: title}

    lines =
      Popover.frame(
        state,
        Popover.lines(state, {:confirm, %{confirm: confirm}}),
        [],
        [],
        [],
        width
      )

    faint = Map.new(canvas.cells, fn {at, cell} -> {at, dim(cell)} end)
    left = div(canvas.width - width, 2)
    top = max(div(canvas.height - length(lines), 2), 0)

    lines
    |> Enum.with_index(top)
    |> Enum.reduce(%{canvas | cells: faint, bgs: %{}}, fn {line, row}, canvas ->
      {canvas, _} =
        Enum.reduce(line, {canvas, left}, fn {text, role}, {canvas, at} ->
          {role, background} = split_role(role)
          {canvas, next} = put(canvas, row, at, text, role)

          {if(background, do: Canvas.paint(canvas, row, at, next, background), else: canvas),
           next}
        end)

      canvas
    end)
    |> then(&{&1, nil})
  end

  defp question(drawn, _state, _page), do: drawn

  defp dim({text, _role}), do: {text, :text_faint}
  defp dim(:cont), do: :cont

  defp split_role({role, :on, background}), do: {role, background}
  defp split_role(role), do: {role, nil}

  # ----------------------------------------------------------------- pieces

  defp rule(canvas, row) do
    line = if canvas.ascii?, do: "-", else: "─"
    count = div(canvas.width, max(Canvas.cells(canvas, line), 1))
    put(canvas, row, 0, String.duplicate(line, count), :border) |> elem(0)
  end

  defp thick(canvas, row, from, to) do
    line = if canvas.ascii?, do: "=", else: "━"
    count = div(to - from, max(Width.cells(line, canvas.policy), 1))
    put(canvas, row, from, String.duplicate(line, max(count, 0)), :accent) |> elem(0)
  end

  defp put(canvas, row, col, text, role), do: Canvas.put(canvas, row, col, text, role)

  defp count(number, one, many \\ nil)
  defp count(1, one, _many), do: "1 " <> one
  defp count(number, one, many), do: "#{number} #{many || one <> "s"}"

  defp tokens(number) do
    case Model.tokens(number) do
      nil -> nil
      text -> text <> " tokens"
    end
  end

  # How long ago, as short as a column needs it.
  defp age(at, now) when is_integer(at) and at > 0 do
    past = max(now - at, 0)

    cond do
      past < @minute -> "now"
      past < @hour -> "#{div(past, @minute)} m"
      past < @day -> "#{div(past, @hour)} h"
      past < 60 * @day -> "#{div(past, @day)} d"
      past < 730 * @day -> "#{div(past, 30 * @day)} mo"
      true -> "#{div(past, 365 * @day)} y"
    end
  end

  defp age(_at, _now), do: ""

  defp ago(at, now) do
    case age(at, now) do
      "" -> "never"
      "now" -> "just now"
      age -> age <> " ago"
    end
  end

  # A message's moment: how long ago today, else the day and the time.
  defp moment(at, now) when now - at < 12 * @hour, do: ago(at, now)

  defp moment(at, now) do
    {_, {hour, minute, _}} = :calendar.system_time_to_local_time(at, :millisecond)
    "#{day(at, now)} #{two(hour)}:#{two(minute)}"
  end

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  defp day(at, now) do
    {{year, month, day}, _} = :calendar.system_time_to_local_time(at, :millisecond)
    {{this_year, _, _}, _} = :calendar.system_time_to_local_time(now, :millisecond)

    "#{day} #{Enum.at(@months, month - 1)}" <> if(year == this_year, do: "", else: " #{year}")
  end

  defp two(number), do: String.pad_leading(Integer.to_string(number), 2, "0")
end
