defmodule SwarmCodeCLI.UI.Projector.RunFrame do
  @moduledoc """
  A run's frame, its progress bar and its tool-call columns ("runs in
  frames"), for the main area, the side panel and an opened swarm. Pure.

  Segments are `Panel.Draw`'s. A `kind_role` is a run kind's role or
  `:run_research_frame`, which is no theme role: as a colour it is always
  `{:tone, kind_role, :full}`.
  """
  alias SwarmCodeCLI.UI.Projector.Panel.{Draw, Glyph}
  alias SwarmCodeCLI.UI.Projector.Workspace.Turns
  alias SwarmCodeCLI.UI.SafeText
  alias SwarmCodeCLI.UI.Scene.{Block, Span}
  alias SwarmCodeCLI.UI.State

  @type role :: atom() | {:tone | :chip, atom(), atom()}
  @type segment :: {binary(), role()} | {binary(), role(), [atom()]}
  @type part_state :: :ended | :live | :waiting | :none | :warn | :fail

  # ---------------------------------------------------------------- frame

  @doc """
  The frame's rows, each exactly `width` cells (38 or more).

  `right` is the state word as its first segment, then the blanks and the
  time (`time_text/1`). When the title row is too narrow the head goes first,
  then the time, then the end of the chip's text. A body row is `{left,
  right}` in the `width - 4` cells between the edges; `left` is elided where
  it would meet `right`, and with no `right` it may take them all. It is
  `{:spans, spans}` for a row that is drawn already and fits. `badge` is the
  hint letter before the chip.
  """
  @spec frame(
          %{
            required(:width) => pos_integer(),
            required(:kind_role) => atom(),
            required(:chip) => binary(),
            required(:head) => [segment()],
            required(:right) => [segment()],
            required(:body) => [{[segment()], [segment()]} | {:spans, [Span.t()]}],
            required(:selected?) => boolean(),
            optional(:hint?) => boolean(),
            optional(:badge) => segment() | nil
          },
          State.t()
        ) :: [Block.RichText.t()]
  def frame(%{kind_role: kind, selected?: selected?} = frame, state) do
    edge = {:tone, kind, if(selected?, do: :full, else: :dim)}
    bg = if selected?, do: {:tone, kind, :tint}

    rows =
      [title(frame, edge, state)] ++
        Enum.map(frame.body, &body(&1, frame, edge, state)) ++
        [bottom(frame, edge, state)]

    # The whole row travels as `left`: a right side would keep one cell free.
    Enum.map(rows, fn
      {:spans, spans} -> drawn(spans, frame, edge, bg, state)
      row -> Draw.row(row, [], frame.width, state, margin: 0, background: bg)
    end)
  end

  # The edges around a row of the transcript, on the frame's background; what
  # has its own (a code card) keeps it.
  defp drawn(spans, %{width: width} = frame, edge, bg, state) do
    used = Enum.sum_by(spans, &Draw.cells(SafeText.value(&1.text), state))
    side = &Draw.row(&1, [], &2, state, margin: 0, background: bg).spans
    left = side.([left_edge(frame, edge, state)], 2)
    right = side.([{blanks(width - 4 - used), :plain}, right_edge(edge, state)], width - 2 - used)
    %Block.RichText{spans: left ++ on(spans, bg, state) ++ right}
  end

  defp on(spans, nil, _state), do: spans

  defp on(spans, bg, state) do
    %{background: tint} = Draw.style(:plain, state, [], bg)
    faint = Draw.style(:text_faint, state).foreground
    muted = Draw.style(:text_muted, state).foreground

    Enum.map(spans, fn
      %{style: %{background: nil, foreground: color} = style} = span ->
        color = if color == faint, do: muted, else: color
        %{span | style: %{style | background: tint, foreground: color}}

      span ->
        span
    end)
  end

  defp title(%{kind_role: kind, selected?: selected?} = frame, edge, state) do
    badge = content(List.wrap(Map.get(frame, :badge)), selected?, state)
    {word, time} = frame.right |> content(selected?, state) |> Enum.split(1)
    chip = {:chip, kind, if(selected?, do: :solid, else: :quiet)}

    # Without the chip's text, the head and the time: the corners, the chip's
    # two blanks, one rule cell and the state word with its blank.
    room = frame.width - 8 - cells(badge, state) - spaced(word, state)
    text = Draw.elide(frame.chip, room, state)
    time? = Draw.cells(text, state) + cells(time, state) <= room
    time = if time?, do: time, else: []

    # The head goes before the time; one cell of it would only be its ellipsis.
    head_room = room - cells(time, state) - Draw.cells(text, state) - 2

    {head, head_cells} =
      if time? and head_room > 1,
        do: frame.head |> content(selected?, state) |> Draw.fit(head_room, state),
        else: {[], 0}

    head = if head_cells > 0, do: [{" ", :plain}] ++ head ++ [{" ", :plain}], else: []

    corner = {g(:frame_tl, state) <> g(:rule, state), edge}
    left = Draw.normalize([corner] ++ badge ++ [{" #{text} ", chip}] ++ head, state)
    right = if word == [], do: [], else: [{" ", :plain}] ++ word ++ time ++ [{" ", :plain}]
    right = Draw.normalize(right ++ [{g(:rule, state) <> g(:frame_tr, state), edge}], state)

    left ++ [{rule(frame.width - cells(left ++ right, state), state), edge}] ++ right
  end

  defp spaced([], _state), do: 0
  defp spaced(word, state), do: cells(word, state) + 1

  defp body({:spans, _spans} = row, _frame, _edge, _state), do: row

  defp body({left, right}, %{selected?: selected?} = frame, edge, state) do
    inner = frame.width - 4
    left = content(left, selected?, state)
    right = content(right, selected?, state)
    right = if cells(right, state) < inner, do: right, else: []
    right_cells = cells(right, state)

    {left, used} =
      Draw.fit(left, if(right == [], do: inner, else: inner - right_cells - 1), state)

    [left_edge(frame, edge, state)] ++
      left ++
      [{blanks(inner - used - right_cells), :plain}] ++ right ++ [right_edge(edge, state)]
  end

  defp left_edge(%{selected?: selected?}, edge, state),
    do: {g(if(selected?, do: :frame_sel, else: :pipe), state) <> " ", edge}

  defp right_edge(edge, state), do: {" " <> g(:pipe, state), edge}

  defp bottom(%{selected?: true, hint?: true} = frame, edge, state) do
    [
      {g(:frame_bl, state) <> rule(frame.width - 15, state), edge},
      {" Enter", :key, [:bold]},
      {" open ", :text_muted},
      {g(:rule, state) <> g(:frame_br, state), edge}
    ]
  end

  defp bottom(frame, edge, state) do
    [{g(:frame_bl, state) <> rule(frame.width - 2, state) <> g(:frame_br, state), edge}]
  end

  # Faint text is below the contrast floor on the tint.
  defp content(segments, selected?, state) do
    segments = Draw.normalize(segments, state)

    if selected? do
      Enum.map(segments, fn
        {text, :text_faint, mods, safe} -> {text, :text_muted, mods, safe}
        segment -> segment
      end)
    else
      segments
    end
  end

  @doc """
  An elapsed time as a frame's rows show it, 6 cells or more: whole seconds,
  so it changes once a second however often the light moves.
  """
  @spec time_text(non_neg_integer()) :: binary()
  def time_text(ms) do
    text =
      if ms < 10_000,
        do: "#{div(ms, 1000)}s",
        else: Turns.duration_text(div(ms, 1000) * 1000)

    String.pad_leading(text, 6)
  end

  # ------------------------------------------------------------------ bar

  @doc """
  One piece per part, exactly `cells` wide: one blank between pieces, none
  when a piece would have no cell left, and one bar in proportion to the
  states when there are more parts than cells. A live piece has a light that
  moves from end to end inside it.
  """
  @spec bar([%{state: part_state(), role: atom()}], pos_integer(), State.t()) :: [segment()]
  def bar(parts, cells, state), do: bar(parts, cells, state, tick(state))

  @doc false
  def bar([], cells, _state, _tick), do: [{blanks(cells), :plain}]

  def bar(parts, cells, state, tick) do
    n = length(parts)
    free = cells - (n - 1)

    {widths, gap} =
      cond do
        n > cells -> {proportional(parts, n, cells), []}
        free < n -> {shares(parts, n, cells), []}
        true -> {shares(parts, n, free), [{" ", :plain}]}
      end

    widths
    |> Enum.with_index(fn {part, width}, i -> piece(part, width, i, tick, state) end)
    |> Enum.intersperse(gap)
    |> List.flatten()
  end

  # The motion (`Motion.tick/1`) comes with stage 7; until then the light
  # stands still.
  defp tick(_state), do: 0

  defp shares(parts, n, cells), do: Enum.zip(parts, widths(n, cells))

  defp widths(n, cells),
    do: for(i <- 0..(n - 1), do: div(cells, n) + if(i < rem(cells, n), do: 1, else: 0))

  @doc "The cells of each of `n` pieces of a bar with a blank between them, or nil when they touch."
  @spec piece_widths(pos_integer(), pos_integer()) :: [pos_integer()] | nil
  def piece_widths(n, cells) do
    free = cells - (n - 1)
    if free >= n, do: widths(n, free)
  end

  # One bar without pieces: every state present keeps a cell, and the most
  # frequent one takes what the others leave.
  defp proportional(parts, n, cells) do
    groups =
      for state <- [:fail, :warn, :waiting, :ended, :live, :none],
          [first | _] = same <- [Enum.filter(parts, &(&1.state == state))],
          do: {first, length(same)}

    {most, _count} = Enum.max_by(groups, &elem(&1, 1))
    share = fn count -> max(1, div(count * cells, n)) end
    others = for {part, count} <- groups, part != most, do: share.(count)
    rest = max(1, cells - Enum.sum(others))

    # Where the cells are too few for that, the running total cuts the last
    # states, never the failure.
    {widths, _left} =
      Enum.map_reduce(groups, cells, fn {part, count}, left ->
        width = min(left, if(part == most, do: rest, else: share.(count)))
        {{part, width}, left - width}
      end)

    Enum.reject(widths, &(elem(&1, 1) == 0))
  end

  defp piece(%{state: :live, role: role}, width, i, tick, state) do
    {from, light} = light(width, i, tick)
    rest = {:tone, role, :half}

    [
      {glyphs(:bar_off, from, state), rest},
      {glyphs(:bar_on, light, state), {:tone, role, :full}},
      {glyphs(:bar_off, width - from - light, state), rest}
    ]
    |> Enum.reject(&(elem(&1, 0) == ""))
  end

  defp piece(%{state: part, role: role}, width, _i, _tick, state) do
    {token, color} =
      case part do
        :ended -> {:bar_on, {:tone, role, :full}}
        :warn -> {:bar_warn, :warning}
        :fail -> {:bar_fail, :error}
        :none -> {:bar_off, {:tone, role, :dark}}
        :waiting -> {:bar_wait, {:tone, role, :half}}
      end

    {glyphs(token, width, state), color}
  end

  # The light's first cell in a piece of `n` cells and its length.
  defp light(n, i, tick) do
    length = (n * 0.34) |> round() |> max(2) |> min(9) |> min(n)
    room = n - length

    if room == 0 do
      {0, length}
    else
      x = rem(tick + i * 7, 2 * room)
      {if(x > room, do: 2 * room - x, else: x), length}
    end
  end

  defp glyphs(token, count, state), do: String.duplicate(bar_glyph(token, state), count)

  # Without enough colours the pieces differ by their characters.
  defp bar_glyph(token, %{capabilities: caps} = state) do
    cond do
      caps.ascii? or caps.color_mode not in [:monochrome, :ansi16] -> Glyph.get(token, state)
      token in [:bar_on, :bar_off] -> Glyph.get(token, :measured)
      true -> Glyph.get(token, :ascii)
    end
  end

  # -------------------------------------------------------------- columns

  @doc """
  The tool-call counts of `Lane.calls_window/4` as one column each, `seconds`
  long. The scale is fixed, so two runs can be compared; nil is a blank.
  """
  @spec columns([non_neg_integer() | nil], pos_integer(), atom(), State.t()) :: [segment()]
  def columns(counts, seconds, kind_role, state) do
    counts
    |> Enum.map(&column(&1, seconds, kind_role, state))
    |> Enum.chunk_by(&elem(&1, 1))
    |> Enum.map(fn [{_glyph, role} | _] = same -> {Enum.map_join(same, &elem(&1, 0)), role} end)
  end

  defp column(nil, _seconds, _kind, _state), do: {" ", :plain}
  defp column(0, _seconds, kind, state), do: {g(:spark_1, state), {:tone, kind, :dim}}

  defp column(count, seconds, kind, state) do
    per_10s = count * 10 / seconds

    token =
      cond do
        per_10s <= 1 -> :spark_2
        per_10s <= 2 -> :spark_3
        per_10s <= 3 -> :spark_4
        per_10s <= 4 -> :spark_5
        per_10s <= 6 -> :spark_6
        per_10s <= 8 -> :spark_7
        true -> :spark_8
      end

    {g(token, state), {:tone, kind, :full}}
  end

  # -------------------------------------------------------------- helpers

  defp g(token, state), do: Glyph.get(token, state)
  defp rule(count, state), do: String.duplicate(g(:rule, state), max(0, count))
  defp blanks(count), do: String.duplicate(" ", max(0, count))
  defp cells(segments, state), do: Enum.sum_by(segments, &Draw.cells(elem(&1, 0), state))
end
