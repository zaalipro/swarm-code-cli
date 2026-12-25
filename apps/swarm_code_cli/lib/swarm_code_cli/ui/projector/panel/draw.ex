defmodule SwarmCodeCLI.UI.Projector.Panel.Draw do
  @moduledoc """
  Row assembly for the side panel. A row is a list of segments
  `{text, role}` or `{text, role, modifiers}` on the left and the same on the
  right; `row/5` measures every segment with `Width.cells/2` under the
  state's ambiguous-width policy, elides the left side where it would meet
  the right one, and pads the row to exactly `width` cells, so no row can
  wrap or reach past the pane's edge (the owner's pass-70 bug). The optional
  background role (`:card` for the needs-you band) fills the whole row, except
  under a segment that is a chip.

  Besides a theme role a segment takes a run kind's tones (`Theme.tone/3`):
  `{:tone, kind_role, tone}` colours the text, `{:chip, kind_role, :solid}` is
  ink on the kind's colour and `{:chip, kind_role, :quiet}` the kind's colour
  on its quiet tone, both bold. A `{:tone, _, _}` is also a background.
  """
  alias SwarmCodeCLI.UI.{SafeText, Theme, Width}
  alias SwarmCodeCLI.UI.SafeText.Limits
  alias SwarmCodeCLI.UI.Scene.{Block, Span}
  alias SwarmCodeCLI.UI.Projector.Density
  alias SwarmCodeCLI.UI.Projector.Panel.Glyph

  @doc """
  A style for `role` with `modifiers`, on `background` (a role) when given; a
  chip keeps its own background.
  """
  def style(role, state, modifiers \\ [], background \\ nil) do
    caps = state.capabilities
    {foreground, own} = colors(role, caps)

    bg = if background && !chip?(role), do: background(background, caps), else: own

    modifiers =
      case role do
        {:chip, _kind, _weight} -> Enum.uniq([:bold | modifiers])
        _ -> modifiers
      end

    modifiers =
      if caps.color_mode == :monochrome and reversed?(role),
        do: Enum.uniq([:reversed | modifiers]),
        else: modifiers

    %{
      Theme.style(:plain, caps)
      | foreground: foreground,
        background: bg,
        modifiers: modifiers
    }
  end

  defp colors({:tone, kind, tone}, caps), do: {Theme.tone(kind, tone, caps), nil}

  defp colors({:chip, kind, :solid}, caps),
    do: {Theme.tone(kind, :ink, caps), Theme.tone(kind, :full, caps)}

  defp colors({:chip, kind, :quiet}, caps),
    do: {Theme.tone(kind, :full, caps), Theme.tone(kind, :quiet, caps)}

  defp colors(role, caps) do
    themed = Theme.style(role, caps)
    {themed.foreground, themed.background}
  end

  defp background({:tone, kind, tone}, caps), do: Theme.tone(kind, tone, caps)
  defp background(role, caps), do: Theme.style(role, caps).background

  defp chip?({:chip, _kind, _weight}), do: true
  defp chip?(role), do: role in [:on_accent, :on_warn]

  defp reversed?({:chip, _kind, weight}), do: weight == :solid
  defp reversed?(role), do: role in [:on_accent, :on_warn]

  @doc "Cells of `text` under the state's policy."
  def cells(text, state), do: Width.cells(text, state.capabilities.ambiguous_width)

  @doc "The glyph for `token` (see `Panel.Glyph`)."
  def g(token, state), do: Glyph.get(token, state)

  @doc "The kind mark of a run (R8): `Theme.run_mark/1` through `Support.glyph/2`."
  def mark(kind, state) do
    SwarmCodeCLI.UI.Projector.Support.glyph(Theme.run_mark(kind), state) |> SafeText.value()
  end

  @doc """
  One row exactly `width` cells wide: one blank cell, the left segments, the
  right segments flush against the last content cell, one blank cell.
  `opts`: `background:` a role for the whole row, `margin:` the blank cells on
  each side (default 1).
  """
  def row(left, right, width, state, opts \\ []) do
    bg = Keyword.get(opts, :background)
    margin = Keyword.get(opts, :margin, 1)
    inner = max(0, width - 2 * margin)
    right = normalize(right, state)
    right_cells = Enum.reduce(right, 0, fn {t, _, _, _}, acc -> acc + cells(t, state) end)

    {right, right_cells} =
      if right_cells > inner, do: {[], 0}, else: {right, right_cells}

    gap = if right == [], do: 0, else: 1
    room = max(0, inner - right_cells - gap)
    {left, left_cells} = fit(normalize(left, state), room, state)
    fill = inner - left_cells - right_cells

    spans =
      [pad(margin, state, bg)] ++
        Enum.map(left, &span(&1, state, bg)) ++
        [pad(fill, state, bg)] ++
        Enum.map(right, &span(&1, state, bg)) ++ [pad(margin, state, bg)]

    %Block.RichText{spans: Enum.reject(spans, &is_nil/1)}
  end

  @doc "A blank row (a single space: an empty text carries no cells)."
  def blank(width, state, opts \\ []), do: row([], [], width, state, opts)

  @doc "A row of `width` cells made of the rule glyph in `role`."
  def rule(width, state, role \\ :text_ghost) do
    inner = max(0, width - 2)
    row([{String.duplicate(g(:rule, state), inner), role}], [], width, state)
  end

  @doc """
  Takes segments of `normalize/2` while they fit `room` cells, eliding the one
  that does not; answers them with the cells they take.
  """
  def fit(segments, room, state) do
    Enum.reduce_while(segments, {[], 0}, fn {text, role, mods, safe}, {acc, used} ->
      c = cells(text, state)

      cond do
        used + c <= room ->
          {:cont, {[{text, role, mods, safe} | acc], used + c}}

        room - used >= 1 ->
          elided = Density.safe(safe, state, room - used)
          text = SafeText.value(elided)
          {:halt, {[{text, role, mods, elided} | acc], used + cells(text, state)}}

        true ->
          {:halt, {acc, used}}
      end
    end)
    |> then(fn {acc, used} -> {Enum.reverse(acc), used} end)
  end

  @doc "Pads `text` on the right to `n` cells, eliding it when longer."
  def pad_to(text, n, state) do
    c = cells(text, state)

    cond do
      c == n -> text
      c < n -> text <> String.duplicate(" ", n - c)
      true -> text |> Density.safe(state, n) |> SafeText.value() |> pad_to(n, state)
    end
  end

  @doc "Elides `text` to at most `n` cells (the middle when `position` is `:middle`)."
  def elide(text, n, state, position \\ :end),
    do: text |> Density.safe(state, max(0, n), position) |> SafeText.value()

  @doc "Word-wraps `text` to `n` cells, at most `rows` rows; the last row is elided."
  def wrap(text, n, rows, state) do
    n = max(1, n)
    safe = text |> Density.safe(state, 10_000) |> SafeText.value()
    lines = words(safe, n, state)

    if length(lines) <= rows do
      lines
    else
      {kept, [last | rest]} = Enum.split(lines, rows - 1)
      kept ++ [elide(Enum.join([last | rest], " "), n, state)]
    end
  end

  @doc """
  `wrap/4` for a request that is quoted, not summed up: when it does not fit, its
  last row ends in how much of it is missing. `total` is the size of the whole
  when `text` itself is only a part of it.
  """
  def quoted(text, n, rows, state, total \\ nil) do
    lines = wrap(text, n, rows, state)
    all = max(total || 0, byte_size(text))

    if total == nil and lines == wrap(text, n, rows + 1, state) do
      lines
    else
      {kept, [last | _]} = Enum.split(lines, -1)
      # The room its longest words take; what is shown decides the number.
      room = max(1, n - cells(" " <> more(all), state))
      last = if cells(last, state) > room, do: elide(last, room, state), else: last
      shown = byte_size(Enum.join(kept ++ [last], " "))
      kept ++ [last <> " " <> more(max(1, all - shown))]
    end
  end

  defp more(bytes) when bytes >= 1_024, do: "+#{Float.round(bytes / 1_024, 1)} KB"
  defp more(bytes), do: "+#{bytes} bytes"

  # Greedy word wrap by cells; a word wider than the row is cut by cells.
  defp words(text, n, state) do
    policy = state.capabilities.ambiguous_width

    text
    |> String.split(" ", trim: true)
    |> Enum.flat_map(fn word ->
      if cells(word, state) > n, do: Width.wrap(word, n, policy), else: [word]
    end)
    |> Enum.reduce([], fn
      word, [] ->
        [word]

      word, [line | done] ->
        joined = line <> " " <> word
        if cells(joined, state) <= n, do: [joined | done], else: [word, line | done]
    end)
    |> Enum.reverse()
  end

  @doc """
  The segments as `{text, role, modifiers, safe}`, without the empty ones.
  Every segment is made safe once, before it is measured (a control byte
  shown as an escape is wider than the byte), and that safe text is the
  span's: sanitising costs microseconds per grapheme, and a panel draws
  hundreds of segments a frame. A normalized segment passes unchanged, so a
  caller that measures first (`RunFrame`) hands `row/5` what it measured.
  """
  def normalize(segments, state) do
    segments
    |> Enum.map(fn
      nil -> nil
      {_text, _role, _mods, _safe} = normalized -> normalized
      {text, role} -> normalized(text, role, [], state)
      {text, role, mods} -> normalized(text, role, mods, state)
    end)
    |> Enum.reject(&(is_nil(&1) or elem(&1, 0) == ""))
  end

  defp normalized("", _role, _mods, _state), do: nil

  defp normalized(text, role, mods, state) do
    safe = safe(text, state)
    {SafeText.value(safe), role, mods, safe}
  end

  defp safe(text, state) do
    limits = %{Limits.content() | ambiguous_width: state.capabilities.ambiguous_width}
    text |> String.replace(["\r\n", "\n", "\r"], " ") |> Density.external(limits)
  end

  defp span({_text, role, mods, safe}, state, bg),
    do: %Span{text: safe, style: style(role, state, mods, bg)}

  # Runs of spaces, made safe once at compile time.
  @spaces Map.new(1..256, fn n ->
            {n, Density.external(String.duplicate(" ", n), Limits.content())}
          end)

  defp pad(n, _state, _bg) when n <= 0, do: nil

  defp pad(n, state, bg),
    do: %Span{text: spaces(n, state), style: style(:plain, state, [], bg)}

  defp spaces(n, _state) when n <= 256, do: Map.fetch!(@spaces, n)
  defp spaces(n, state), do: safe(String.duplicate(" ", n), state)
end
