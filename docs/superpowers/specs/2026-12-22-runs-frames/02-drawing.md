# Stage 2: colours, glyphs, frame, bar, columns

`ui/` = `apps/swarm_code_cli/lib/swarm_code_cli/ui/`.

## 2.1 Glyphs

Add to `@table` in `ui/projector/panel/glyph.ex` (format `{rich, measured, ascii}`; no `SafeText`
entry is needed, panel glyphs travel as text):

```elixir
bar_on: {"\u{1FB0B}", "▰", "#"},
bar_off: {"\u{1FB0B}", "▱", "-"},
bar_warn: {"\u{1FB0B}", "▰", "!"},
bar_fail: {"\u{1FB0B}", "▰", "x"},
bar_wait: {"\u{1FB0B}", "▱", "?"},
frame_tl: {"╭", "⎡", "+"},
frame_tr: {"╮", "⎤", "+"},
frame_bl: {"╰", "⎣", "+"},
frame_br: {"╯", "⎦", "+"},
frame_sel: {"▌", "▐", ">"},
```

U+1FB0B is BLOCK SEXTANT-34: the middle third of the cell over its full width, so pieces join into
one line with air above and below. Reuse `rule` for the horizontal edge, `pipe` for the vertical one
and `spark_1`..`spark_8` for the columns.

In the rich tier the five bar glyphs are the same character and differ only by colour, and most of the
measured forms are equal too. So when `capabilities.color_mode` is `:monochrome` or `:ansi16`,
whatever the tier is, `RunFrame.bar/3` uses `Glyph.get(token, :measured)` for `bar_on` and `bar_off`
(`▰ ▱`) and `Glyph.get(token, :ascii)` for `bar_warn` (`!`), `bar_fail` (`x`) and `bar_wait` (`?`). With
`ascii?: true` all five use `:ascii`.

## 2.2 Tones

A tone is a kind's colour blended over the page. No new theme roles: add one function to
`ui/theme.ex`.

```elixir
@spec tone(atom(), :tint | :quiet | :dark | :dim | :half | :full | :ink, Capabilities.t()) ::
        Color.t() | nil
def tone(kind_role, tone, caps)
```

| Tone | Used for | Amount over `0x111111` | Light mode amount | 256 colours | 16 colours |
| --- | --- | --- | --- | --- | --- |
| `:tint` | fill of the selected frame | 0.10 | 0.06 | 235 | nil |
| `:quiet` | background of a chip that is not selected | 0.20 | 0.20 | 236 | `:black` |
| `:dark` | bar piece not started | 0.24 | 0.24 | 238 | `:bright_black` |
| `:dim` | border of a frame that is not selected | 0.42 | 0.42 | 240 | `:bright_black` |
| `:half` | bar piece working | 0.62 | 0.62 | per kind, below | `:bright_black` |
| `:full` | the kind's own colour | 1 | 1 | the role's | the role's |
| `:ink` | text on a solid chip | `0x121212` | `0xFFFFFF` | 233 | `:black` |

`:half` in 256 colours: assistant 130, goal 97, swarm 30, workflow 61, research 132, consensus 101,
ultra 61. Monochrome: every tone is nil.

Dark values the tests pin (Carbon), in the order assistant, goal, swarm, workflow, research (the frame
colour below), consensus, ultra:

| Tone | Values |
| --- | --- |
| tint | `291A12 211D29 142422 172029 281C22 222618 1F1929` |
| quiet | `412313 312A41 173732 1D2E41 3E2632 323B1F 2D2041` |
| dark | `4A2613 372F4A 183F39 1F344A 472A39 394322 32234A` |
| dim | `753615 544575 1E6157 2A4E75 703E57 57692E 4B3175` |
| half | `A54817 745DA5 248779 366CA5 9D5379 79933C 6740A5` |

**Palettes and light mode.** `Paint` swaps finished colours by their exact dark hex, so an
unregistered blend would stay dark in light mode and in the other seven palettes. Therefore:

- Build `@tone_of %{dark_hex => {kind_hex, tone}}` at compile time (with an anonymous function: a
  module's own `defp` cannot run in its body).
- Add `toned(palette, mode, hex)`: look `hex` up in `@tone_of`; else compare it with the custom
  accent's tones at run time (as `light_accent_tint/2` does); on a match blend
  `palette_value(palette, mode, kind_hex)` over that palette's page (`0x111111` or `0xF4F3F1` for
  Carbon, else `@palettes[palette][mode][:page]`).
- Call it first in the `:error` branch of `palette_value/3` and of `light/3`.
- `:run_assistant` uses `accent()` when a custom accent is set.
- `:ink` is not `on_accent` (`0x111111`): one palette maps that to white and the chip becomes
  unreadable. Add `0x121212 => 0xFFFFFF` to `@light_rgb`.
- 256 colours: the indexed `swap/5` changes only the five indices it knows, so with another palette a
  working piece would mix that palette's accent with Carbon orange. Add
  `@tone_indexed %{130 => {0xFF6A1A, 0.62}, 61 => {0x4DA3FF, 0.62}}` and use it in the `:error` branch:
  blend `palette_value(palette, theme, hex)` over the palette's page by the amount, then
  `nearest_index/1`. For a custom accent `tone(:run_assistant, :half, caps)` returns
  `accent_twins(blend).ansi256`.

**Research** keeps `run_research` (`0xFF9F45`) in the theme, but this orange is too close to the
assistant's and to the yellow of "changed no files". For frames only, use the tone source
`0xF27BB8` (256: 211, 16: `:bright_magenta`, monochrome: nil) under a new kind key
`:run_research_frame` inside `tone/3`. Light mode needs a twin or a solid chip is unreadable: add
`0xF27BB8 => 0xBE185D` to `@light_rgb` and `211 => 162` to `@light_index`.

`:run_research_frame` is **not** a theme role: `Theme.style/2` has no clause for it and would crash the
projector. Therefore, in this whole spec, "the kind role" as a colour always means
`{:tone, entry.role, :full}`, never the bare atom. `tone(role, :full, caps)` returns
`style(role, caps).foreground` for the seven theme roles and the values above for this one.

## 2.3 `Panel.Draw`

`style/4` and `row/5` (`ui/projector/panel/draw.ex`) accept these role forms besides atoms:

- `{:tone, kind_role, tone}`: foreground only.
- `{:chip, kind_role, :solid}`: foreground `:ink`, background `:full`, bold; `:reversed` in monochrome.
- `{:chip, kind_role, :quiet}`: foreground the kind's colour, background `:quiet`, bold.
- as `background:` also `{:tone, kind_role, :tint}`.

Change the `cond` in `style/4` so that the own background of `{:chip, _, _}`, `:on_accent` and
`:on_warn` wins over the row's background. Today the row's background wins, and a chip inside a
filled row would disappear.

## 2.4 New module `ui/projector/run_frame.ex`

Pure. Used by the main area, the side panel and the opened swarm.

### `frame/2`

```elixir
@spec frame(map(), State.t()) :: [Block.RichText.t()]
frame(%{
  width: pos_integer(),
  kind_role: atom(),               # :run_swarm
  chip: binary(),                  # "⋔ Swarm 2"
  head: [segment],                 # the request (main) or [] (side)
  right: [segment],                # state word, two blanks, time padded left to 6
  body: [{[segment], [segment]}],  # {left, right} rows, inner width = width - 4
  selected?: boolean(),
  hint?: boolean(),
  badge: segment | nil             # the Ctrl-F letter, drawn before the chip
}, state)
```

Every row is exactly `width` cells. `frame/2` measures and pads each row **itself** and passes the whole
row, both edges included, as `left` with `right = []` to
`Draw.row(left, [], width, state, margin: 0, background: bg)`: with a non-empty `right` that function
keeps one cell free, and a bar that fills the row would end in `…`. For a body row `{l, r}`: when `r`
is empty, `l` may use all `inner` cells; else `l` is elided to `inner - cells(r) - 1` and blanks fill the
gap. `bg` is `{:tone, kind_role, :tint}` when selected, else nil.

| Row | Not selected | Selected |
| --- | --- | --- |
| top | `╭─` + quiet chip + blank + head + blank + `─` fill + blank + right + ` ─╮` | the same with a solid chip |
| body | `│ ` + inner + ` │` | `▌ ` + inner + ` │` |
| bottom | `╰` + `─` + `╯` | with `hint?`: `╰───…─ Enter open ─╯` (`Enter` in `:key`, ` open` in `:text_muted`) |
| edge colour | `{:tone, kind_role, :dim}` | the kind role |

- The chip is ` ` + text + ` `.
- The head is elided so that at least one `─` stays between head and right. With `head: []` the two
  blanks around it are left out too.
- When the title row does not fit (a 38-cell panel), drop in this order: head, time, then elide the
  chip's text. The corners and the state word always stay.
- Elapsed time in `right`, here and in every row of this spec: `Turns.duration_text(div(ms, 1000) *
  1000)`, but `"#{div(ms, 1000)}s"` under 10 s (that function would print tenths and change on every
  light step), padded left to 6.
- On a selected frame use `:text_primary` and `:text_muted` only. `:text_faint` on the tint is below
  the contrast floor; `frame/2` replaces `:text_faint` by `:text_muted` when selected.
- 16 colours and monochrome have no tint. The left edge, the solid (or reversed) chip and
  `Enter open` still show the selection.

### `bar/3`

```elixir
@spec bar([%{state: part_state(), role: atom()}], pos_integer(), State.t()) :: [segment]
# part_state: :ended | :live | :waiting | :none | :warn | :fail
```

Piece widths for `n` pieces in `cells`: `free = cells - (n - 1)`; each piece gets `div(free, n)`, the
first `rem(free, n)` get one more; one blank between pieces. When `free < n`: no blanks,
`free = cells`. When `n > cells`: one bar without pieces, in the order fail, warn, waiting, ended,
live, none. Each state with at least one part gets `max(1, div(count * cells, n))` cells, and the state
with the most parts takes `cells` minus the others, so one failure among 60 agents stays visible.

| Part | Glyph | Colour |
| --- | --- | --- |
| `:ended` | `bar_on` | the kind role |
| `:warn` | `bar_warn` | `:warning` |
| `:fail` | `bar_fail` | `:error` |
| `:none` | `bar_off` | `{:tone, role, :dark}` |
| `:waiting` (waits for the user, paused) | `bar_wait` | `{:tone, role, :half}` |
| `:live` | light `bar_on`, rest `bar_off` | light: the kind role; rest: `{:tone, role, :half}` |

The light inside a live piece of width `n`: `l = round(n * 0.34)` clamped to 2..9 and to `n`;
`room = n - l`. When `room == 0`: `x = 0`. Else `x = rem(tick + i * 7, 2 * room)`, and
`2 * room - x` when `x > room` (`i` = the piece's index). The light covers the cells `x .. x + l - 1`: it
moves from end to end, never leaves the piece, and a piece of 1 or 2 cells stays lit. `tick` comes from
`Motion.tick/1`; until stage 7 it is 0.

### `columns/4`

```elixir
@spec columns([non_neg_integer() | nil], pos_integer(), atom(), State.t()) :: [segment]
# counts from Lane.calls_window/4, seconds per column, kind role, state
```

`r = count * 10 / seconds`. Height: 0 → 1, ≤ 1 → 2, ≤ 2 → 3, ≤ 3 → 4, ≤ 4 → 5, ≤ 6 → 6, ≤ 8 → 7,
else 8. Height 1 is drawn in `{:tone, role, :dim}`, the others in the kind role, nil is a blank. The
scale is fixed, so two runs can be compared.

## 2.5 Tests

New `test/swarm_code_cli/ui/projector/run_frame_test.exs`:

- every row is exactly as wide as asked, at 38, 46, 56, 72, 92 and 122 cells, both width policies, all
  three tiers, selected and not, with a request in wide characters and one of 500 bytes;
- a bar row whose content is exactly `inner` cells has no `…`;
- the bar is exactly `cells` wide for 1, 4, 5, 30 and 60 parts at 20, 35 and 69 cells; 1 failed, 1
  yellow and 58 ended parts in 20 cells show all three states;
- the light never leaves its piece for `tick` 0..200, and the bar is the same for every `now` when
  the light is off;
- monochrome and 16 colours: a finished, a yellow, a failed, a waiting and a not started piece are five
  different texts, and a live piece of 3 or more cells contains both `▰` and `▱`;
- every part state, the columns and a selected frame with the role `:run_research_frame` in all four
  colour modes: no crash, the pinned colours.

Beside `cli020/e27_palettes_test.exs`, a tone test over 8 palettes and both modes: the pinned dark
values above; every blended tone (tint, quiet, dark, dim, half) changes in light mode in truecolor;
contrast floors: on the dark tint text 11, muted 4.5, kind 4.0; on the light tint text 12, muted 4.0;
ink on a solid chip 4.1 dark and 2.8 light.
