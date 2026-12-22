# Code survey: panel (read-only, at commit 46b009d5)

`ui/` = apps/swarm_code_cli/lib/swarm_code_cli/ui/, `svc/` = apps/swarm_code_daemon/lib/swarm_code/daemon/service/. Notes, not decisions: where this differs from the numbered files, those win.

## a) What does the side panel draw today in full, compact, auto and hidden modes; which functions build it; width per layout class; what is replaced and what stays?
Entry: `Projector.Panel.project/3` -> `plan/3`, which returns rows `{block, target, opts}`.

FULL, top to bottom:
- `Vitals.panel_rows/3`: speed table, RAM, one blank. Pinned.
- `run_header_full/2`: 2 rows for `hd(Model.runs)`.
- `launched_row/2`: one row per other LIVE run.
- `band_rows/1`: needs you.
- `kind_rows/2`: workflow and consensus only (`Shapes.before_agents/4`, `after_agents/4`).
- `found_rows/3`
- `PlanSection.rows/2`
- `agent_rows/3`
- `tail_rows/2`: `spent_row`, `Shapes.earlier/1`, `footer_rows/1`.

`bodies/2` builds 4 candidates (:full, :compact, :summary, :bare). `layout/2` takes the first that fits, else `cut/4` applies `panel_scroll`.

COMPACT: same width, vitals and tail. The band comes first, then `unfold_compact/2` per run; other runs fold from the last up.

AUTO: `effective_mode/1` gives :full if `auto_shown?/1` (2+ agents in `Model.runs`, a needs-you item, or a plan), else :hidden.

HIDDEN: no dock and no strip.

Width depends on columns, not class. From 120 columns: `clamp(inspector_width (46), 38, min(56, c-51))`, so 46 by default. Below 120 it is the one-row `Strip.plan/2`.

Replace, when there are several entries: `run_header_full`, `launched_row`, `kind_rows`, `found_rows`, `PlanSection.rows`, `agent_rows` and `earlier_rows` (ended runs become entries).

Keep: vitals, `band_rows`, `spent_row`, `footer_rows`, `badge_segments` with the row targets `PanelOrder.entries/1` reads, `cut`/`scrolled`, compact (one row per run), and the strip.
refs: ui/projector/panel.ex:38, ui/projector/panel.ex:56, ui/projector/panel.ex:70, ui/projector/panel.ex:90, ui/projector/panel.ex:144, ui/projector/panel.ex:165, ui/projector/panel.ex:238, ui/projector/panel.ex:275, ui/projector/panel.ex:596, ui/projector/panel.ex:944, ui/projector/panel.ex:1065, ui/layout.ex:143, ui/layout.ex:158, ui/projector/vitals.ex:193, ui/projector/strip.ex:28, ui/projector/panel_order.ex:20

## b) Panel.Model: which runs, ordering, chat folding, current run, and the fields for kind, request, state, times, plan, agents, phases, errors
`Model.runs/1`: `in_chat/1` first, then every run in `@live` states by `-created_sequence`. It has no conversation filter and leaves out ended runs. `Model.earlier/2` gives ended runs of the in-chat run's conversation; the panel uses only `:counts`.

Chat turns are NOT folded anywhere: each turn is a `kind: :chat` run.

Current run is `Support.run/1`: `{:run, id}` gives that run; `{:conversation, id}` gives the run with the highest `{created_sequence, id}` of ANY kind, so a swarm started after the chat turn becomes current.

`attention/2` orders AGENTS, not runs (0 needs you, 1 stopped, 2 quiet, 3 working, 4 waiting, 5 rest). It is applied in `Panel.agent_rows/3`. `Model.agents/2` itself returns lead first, then depth, started_at, id.

RunSummary fields:
- Kind: `kind` (:chat :goal :swarm :workflow :research :consensus :ultra), mapped by `Model.kind/1` and `kind_role/1`.
- Request: `title`, through `Model.title/1`.
- `state`, `started_at`, `finished_at`; `Model.elapsed/2`, `clock/1`.
- `plan`: `[%PlanItem{text, status: :pending|:in_progress|:done}]`, max 30.
- `phases`: `[%Phase{name, state, agent_count, live, done}]`; `phase`.
- `reported`/`total`, `needs_you`, `goal_iteration`/`goal_iterations`, `round`/`rounds`, `verdict`.
- Errors: `error`, `error_kind`, `stop_reason`, `stop_label`, `retry_detail`.
- `changes`, `parent_run_id`.

Agent view keys: `id run_id display role name_role state` (one of `@p3`) `elapsed finding error files_changed turn max_turns status_text figure attention`.

"Ended, wrote no file" is `state == :done and files_changed == 0`.
refs: ui/projector/panel/model.ex:32, ui/projector/panel/model.ex:43, ui/projector/panel/model.ex:61, ui/projector/panel/model.ex:85, ui/projector/panel/model.ex:103, ui/projector/panel/model.ex:175, ui/projector/panel/model.ex:213, ui/projector/panel/model.ex:288, ui/projector/panel/model.ex:749, ui/projector/panel/model.ex:931, ui/projector/support.ex:226, ui/projector/inspector/hive.ex:28, ui/data_source/dto/run_summary.ex:41, ui/data_source/dto/agent_summary.ex:44, ui/data_source/dto/phase.ex:9, ui/data_source/dto/plan_item.ex:6

## c) Glyph table format and rules, exact entries to add, tier choice, spark helper
`Panel.Glyph.@table` is `token: {rich, measured, ascii}`. Read it with `Glyph.get(token, state)` or `Draw.g/2`. The test requires: rich is 1 cell under :narrow; measured is 1 cell under :narrow AND :wide; ascii is exactly one byte below 128.

Panel glyphs need NO `SafeText.chrome` entry: they travel as plain text through `Draw.normalize` -> `Density.external`. Only `Support.glyph/2` and Paint tokens need chrome entries.

I measured U+1FB0B, ▰, ▱, ▐, ⎡ ⎤ ⎣ ⎦, ⎯, ⎜ as 1/1 cells, and ╭ ╮ ╰ ╯ ─ │ ▌ as 1 narrow, 2 wide. U+1FB0B passes `SafeText.external` unchanged.

Add:
```
bar_on: {"\u{1FB0B}", "▰", "#"},
bar_off: {"\u{1FB0B}", "▱", "-"},
bar_warn: {"\u{1FB0B}", "▰", "!"},
bar_fail: {"\u{1FB0B}", "▰", "x"},
frame_tl: {"╭", "⎡", "+"},
frame_tr: {"╮", "⎤", "+"},
frame_bl: {"╰", "⎣", "+"},
frame_br: {"╯", "⎦", "+"},
frame_sel: {"▌", "▐", ">"}
```
Reuse `rule` for the horizontal edge and `pipe` for the vertical.

`Capabilities.glyph_tier/4` returns :rich only with truecolor, narrow width, no ascii, and a `-`-separated TERM component in `ghostty kitty wezterm iterm iterm2`. `glyph_tier/5` lets cli.json force it. `Glyph.tier/1` adds: ascii gives :ascii; wide gives :measured.

`Vitals.spark(samples, top, cells, tier)`: `round(v/top*7)` indexes spark_1..8, padded left; a lone sample is capped at spark_4. Relative scale, so the mockup's absolute scale needs its own function.
refs: ui/projector/panel/glyph.ex:18, ui/projector/panel/glyph.ex:76, ui/projector/panel/glyph.ex:90, ui/projector/panel/draw.ex:166, ui/capabilities.ex:199, ui/capabilities.ex:212, ui/projector/vitals.ex:522, ui/projector/vitals.ex:536, apps/swarm_code_cli/test/swarm_code_cli/ui/projector/panel_test.exs:75, the mockup:112

## d) Theme roles, kind colours, how to add the six tones, blend helper, smallest honest version, pinning tests
A role is a clause `base_style(role, mode)`: `%Style{foreground: color(mode, rgb, idx256, ansi16)} |> cue(role, mode)`. It must also be in `Scene.Style.@roles` and its `@type role`; a test compares the lists. High contrast is a `:persistent_term` flag that only affects text_faint and text_ghost.

Palettes are NOT read by `Theme.style/2`: `Paint.themed/3` swaps finished palette entries, keyed by the Carbon-dark hex. An unknown hex stays dark in a light theme.

Kind colours (dark; 256; ansi16):
- run_assistant FF6A1A; 208; bright_yellow
- run_goal B08CFF; 141; bright_magenta
- run_swarm 2FD0B8; 44; bright_cyan
- run_workflow 4DA3FF; 75; bright_blue
- run_research FF9F45; 215; yellow
- run_consensus_judge B8E356; 149; bright_green
- run_ultra 9B5CFF; 135; bright_magenta

Colours are literals. The private `tint(rgb, base, amount)` is the blend helper; only the custom accent uses it.

Smallest version: add no roles. Add `Theme.tone(kind_role, tone, caps) :: Color.t() | nil`, blending over 0x111111, plus a compile-time map dark-tone-hex => {kind hex, tone}, consulted in `light/3` and `palette_value/3` to re-blend over that palette's `page`. The 35 tones are unique and collide with no existing token I checked.

Lowest contrast over 8 palettes and 7 kinds: 10% dark tint: text 11.4, muted 4.54, faint 4.03, kind 4.0. 6% light tint: text 12.9, muted 4.10, faint 3.96 (10% gives muted 3.88).

Tests: theme_test, e27_palettes_test, e23_contrast_test, c74_theme_accent_test.
refs: ui/theme.ex:48, ui/theme.ex:111, ui/theme.ex:310, ui/theme.ex:402, ui/theme.ex:726, ui/theme.ex:798, ui/theme.ex:818, ui/theme.ex:885, ui/theme.ex:1011, ui/paint.ex:28, ui/scene/style.ex:4, apps/swarm_code_cli/test/swarm_code_cli/ui/theme_test.exs:353, apps/swarm_code_cli/test/swarm_code_cli/cli020/e27_palettes_test.exs:28

## e) How do spans carry background and foreground; one span with kind foreground and tint background; Block.Surface accent/fill
`%Span{text, action_id, style: %Style{role, foreground, background, modifiers, prefix, cues}}`. `Paint.Style.resolve/3` uses the span's explicit `%Color{}` first, then the role's, then the inherited one. With `role: :plain` only the explicit colours count.

So yes, one span can hold any foreground and background. `Panel.Draw.style(role, state, mods, background)` already does it: a plain style with the foreground of one role and the background of another.

`Draw.row(left, right, width, state, background: role, margin: n)` applies ONE background to the whole row, margins and padding included, and it overrides a chip role's own background (`cond: background -> ...`). A solid chip inside a tinted row needs a small change there.

`Block.Surface{blocks, tone, accent, rounded, edges}`: `tone` is a role whose background fills every row. `accent` is a role that draws a 2-cell left gutter (rail glyph plus space): `▏` at rich, a blank `:rail_gap` at measured, `▐` in measured monochrome, `|` in ASCII. `rounded: true` or `edges: :half` adds a top and a bottom row of quadrant corners. It draws no box lines and no words in its edges, and it needs `tone` to be a listed role.

The only frame with words in its edges is the dialog `style: :note` (`Paint.Scene` private `border/4` and `edge/6`), not reusable by a block.

Therefore build run frames as `Block.RichText` rows through `Draw.row`. Rows must be exactly the region width: `RichText` wraps when longer.
refs: ui/scene/span.ex:5, ui/paint/style.ex:9, ui/projector/panel/draw.ex:18, ui/projector/panel/draw.ex:56, ui/paint/blocks.ex:324, ui/paint/blocks.ex:597, ui/paint/blocks.ex:721, ui/paint/scene.ex:91, ui/paint/scene.ex:228

## f) Animation: the clock today, repaint cost, faster timers, reduced motion, smallest way to move the light 4 times a second and stop it
`SessionRuntime.clock/1` arms one `{:clock, id}` timer of `@clock_ms 1_000`, only when `ticking?` (`wall_clock: true`) and `time_dependent?/1` (any live run, a fading notice, a settings task, a toast). The handler bumps `ui.revision` and calls `commit/2`: companion push, full projection, then a frame `frame_ms` (33) later. `@delta_coalesce_ms 33` only delays streamed-delta frames; no other faster timer exists.

Bytes: the Rust port writes, per changed row, one span from the first to the last changed cell. A non-ASCII glyph costs a cursor move plus 4 bytes, about 13, plus 19 per truecolor change. One light step is about 200 bytes, up to about 2 KB when pieces lie far apart on a row (my calculation, not measured). Recorded projection time: about 5 ms at 160x50 (E31). Paint and encode cost: not found.

`terminal.reduced_motion` only sets `capabilities.reduced_motion?`. NO UI code reads it.

Proposal: a pure `UI.Motion.light?/1`: `not reduced_motion?`, `terminal_focus == :gained`, no settings or Home, 2+ entries, one entry running. `clock/1` uses 250 ms when it is true, else 1,000. The projector takes `tick = if light?, do: div(state.now, 250), else: 0`. No new state field.

Remote: in `TerminalPreferences.launch/4` default `reduced_motion?` to true when `SSH_CONNECTION` is set and cli.json has no value. Attached sessions are local in 89a, so no other remote case exists.
refs: ui/session_runtime.ex:68, ui/session_runtime.ex:311, ui/session_runtime.ex:664, ui/session_runtime.ex:700, ui/session_runtime.ex:712, ui/session_runtime.ex:724, ui/session_runtime.ex:1580, native/terminal_port/src/output.rs:222, ui/reducer/terminal_prefs.ex:59, ui/reducer.ex:1021, apps/swarm_code_cli/lib/swarm_code_cli/release/terminal_preferences.ex:88, apps/swarm_code_cli/lib/swarm_code_cli/release/persisted_session.ex:1175, docs/superpowers/plans/2026-10-07-cli-0.2.0/notes/E.md:404

## g) Is a 46-column panel possible at 170 and at 120-139 columns; what does the framed list look like at real widths and in compact mode?
Yes. 46 is today's default at every width from 120. `inspector_dock/3` gives `clamp(46, 38, min(56, c-51))`, and `c-51` is at least 69 there. The panel sits at `x = c-46` with one blank column before it.

Main width: 170 gives 123 (the mockup draws 121 plus a 3-column gap), 139 gives 92, 120 gives 73. Panel height is `rows - 2`. A user can set the width to 38..56.

Side frame at 46: edge, blank, 42 inner cells, blank, edge. Rows: title; request (32 cells) + 2 + 8 columns; bar (42 - 2 - count) + count; note; bottom. That is 5 rows per run, plus growth, with no gap between frames.

Example: 44 terminal rows give 42 panel rows. Vitals with 3 models and memory take about 7, counts and "All runs" 3, tail 4. That leaves about 28: five frames (25) plus 3 rows of growth, so tall growth must fold.

Fold order as `layout/2` candidates: grown, no growth, ended runs on one row, all on one row, then `cut/4`.

Main frame inner width is `w - 4`: 119 at 170, 69 at 120. Tool-call columns: 32 when inner is 90 or more, else 16. At 69 that leaves a bar of 36 cells.

Compact (same 46 columns, no frames): one row per run: `▌` or blank, mark, title, right side `2/4  5m 06s`; the band first, as today. Under 120 columns the strip stays unchanged and main has the whole width.
refs: ui/layout.ex:158, ui/layout.ex:89, ui/layout/preferences.ex:17, ui/projector/panel.ex:144, ui/projector/vitals.ex:209, apps/swarm_code_cli/test/swarm_code_cli/ui/layout_test.exs:90, the mockup:4, the mockup:148

# TRAPS
- Panel.Model.runs/1 lists live runs of EVERY conversation in the read model and drops ended runs, so "1 failed · 2 done" cannot come from it. The framed list needs its own function filtered by conversation_id (ui/projector/panel/model.ex:43).
- Support.run/1 returns the newest run of any kind for a conversation destination. After the chat starts a swarm, the current run is the swarm, not the assistant. Do not use it as "the assistant" entry (ui/projector/support.ex:236).
- Under :auto the panel stays hidden with an assistant plus one agentless run, because auto_shown?/1 counts agents, needs and plans, not runs. Add "2 or more entries" (ui/projector/panel.ex:70).
- There is no wire fact for tool calls per 10 s over 320 s. AgentSummary.lane is 12 cells of 5 s holding a KIND, not a count, and is empty for done, failed or queued agents. The 32- and 8-column strips need new data from the daemon (ui/data_source/lane.ex:21).
- Shapes reads run.goal, run.research, run.positions, run.agreement and run.files_changed with Map.get, but RunSummary has none of these fields (it has goal_iteration, goal_iterations, round, rounds, verdict, changes). Those sections draw only from demo fixtures, and the found row always says "no files changed" on real data (ui/projector/panel.ex:734).
- A blended colour that is not registered for palettes stays its Carbon-dark value in light mode and in the 7 other palettes: the light twin is found by exact hex only (ui/theme.ex:798).
- A custom terminal.accent replaces FF6A1A at run time, so the assistant's tones cannot be found in a compile-time map. Compare with tint(accent, 0x111111, amount) at run time, as light_accent_tint/2 does (ui/theme.ex:818).
- Do not use on_accent text (0x111111) on a solid kind chip: Obsidian dark maps it to white, giving 1.48:1 on consensus, 1.94:1 on swarm and 2.04:1 on research. Use a separate ink value 0x121212 with a light twin 0xFFFFFF (ui/theme.ex:627).
- The assistant accent on light themes is already weak: 2.58:1 on the Carbon light page and 2.44:1 on a 6 % tint; white on the solid accent chip is 2.87:1. A 4.5 contrast floor for kind text in light would fail (ui/theme.ex:355).
- Draw.style/4 lets the row background win over a chip's own background, so an :on_accent hint badge or a solid chip in a tinted row loses its fill (ui/projector/panel/draw.ex:23).
- In the rich tier bar_on and bar_off are the same glyph. cli.json can force rich in monochrome, and then progress is invisible: Glyph.tier/1 does not look at color_mode. The bar function must use the :measured forms when color_mode is :monochrome (ui/projector/panel/glyph.ex:90).
- ╭ ╮ ╰ ╯ ─ │ ▌ are 2 cells under the wide policy. Take them only through Glyph.get, never as literals (ui/projector/panel/glyph.ex:47).
- U+1FB0B is used nowhere in the code or tests today. Its width measures as 1, but how Ghostty, kitty, WezTerm and iTerm2 draw it was not checked.
- A plan has up to 30 steps and a swarm any number of agents. In a side bar of about 27 cells, one gap per piece gives zero or negative piece widths. Follow Shapes.report_gauge/3 (one cell, no gaps when small) and draw one proportional bar when pieces outnumber cells (ui/data_source/dto/run_summary.ex:80).
- commit/2 sends the whole UI state to the companion process, and the companion is on by default. A 250 ms tick through commit/2 copies the state 4 times a second and makes the hub rebuild its view. Skip the push on light-only ticks (ui/session_runtime.ex:664).
- Every clock tick runs a full projection, not only the bar. Pass 72 recorded 40-60 ms per frame in the test environment and E31 about 5 ms at 160x50. Measure the All runs view before accepting 4 frames a second (docs/research/2026-09-24-pass72-outcome.md:147).
- The port repaints from the first to the last changed cell of a row, so a moving piece in main and one in the side panel on the same terminal row repaint everything between them (native/terminal_port/src/output.rs:316).
- Hint labels and overlay walking read the row targets from Panel.plan/3. A frame must carry its {:run, id} on exactly one row and agent rows {:agent, run_id, node_id, needs?}, or Ctrl-F badges vanish. Runs get only the digits 1..9 (ui/projector/panel_order.ex:20).
- cut/4 counts only drawn rows and keeps rows with band: true pinned. A frame cut in the middle loses its bottom border, so fold whole frames in candidates before cut/4 runs (ui/projector/panel.ex:165).
- Vitals.panel_rows/3 is prepended in Panel.plan/3 before the layout, and Vitals.placement/2 assumes the dock draws it. Dropping it in the framed list makes the vitals disappear completely (ui/projector/panel.ex:93).
- The dock is removed when Support.run/1 is nil outside :activity, and the panel module is drawn only on the inspector's :agents tab (ui/projector/shell.ex:69).

# TESTS
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector/c75_panel_test.exs: exact V2 rows at 176x45 (138), roles (147), no row filled and no ghost/border roles (289), no painted panel cell has a background (315), ASCII rows (336), compact rows (354), found and kind sections (440, 467). The two no-fill tests must allow the selected frame.
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector/panel_test.exs: glyph widths (75; new tokens are covered automatically), every row exactly the pane width in every scene, mode, policy and tier (86), swarm frame (222), band (258), compact (336), every run's header row (357), earlier row (381), hint badges (424, 450, 470), PanelOrder order (608), strip (622, 649), hidden (681), NO_COLOR and ASCII (692).
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector/golden_scenes_test.exs: paints every panel scene at 160x45, 120x36, 90x30 and 80x24 in both width policies, full and compact, checking the run title, docked section words and no non-ASCII leak in ASCII mode.
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector/pass73_panel_scroll_test.exs: wheel scrolling of an overflowing panel, the pinned band, the "more above" words.
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector/pass73_names_test.exs: agent names in the panel (it references the panel modules; I did not read it).
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector/scene_budget_test.exs: every scene paints within the node budget at every size.
- apps/swarm_code_cli/test/swarm_code_cli/cli020/e5_panel_auto_test.exs: when :auto shows the panel, and the Ctrl-B order.
- apps/swarm_code_cli/test/swarm_code_cli/cli020/e29_plan_section_test.exs: Plan 3/7 above the agents, at most 7 steps, ASCII marks, the strip's counter.
- apps/swarm_code_cli/test/swarm_code_cli/cli021/u1_vitals_test.exs and cli022/y_f6_sparkline_test.exs: vitals above the run in chat, the sparkline's scale and its half-height rule.
- apps/swarm_code_cli/test/swarm_code_cli/ui/layout_test.exs: rects at 100, 120 and 150 columns (panel 46 wide at x 74, main 73 at 120).
- apps/swarm_code_cli/test/swarm_code_cli/ui/theme_test.exs: Theme.roles equals Style.roles (353), chip values (219), 256/16-colour forms (292). Unchanged if the tones are a function and not roles.
- apps/swarm_code_cli/test/swarm_code_cli/cli020/e27_palettes_test.exs (values and contrast per palette and mode), cli020/e23_contrast_test.exs (faint and ghost floors, high contrast) and ui/c74_theme_accent_test.exs (custom accent). Put the new tone contrast test beside them.
- apps/swarm_code_cli/test/swarm_code_cli/ui/pass70_qa_clock_test.exs: the 1 s clock timer exists only with a live run, a scripted session has none (138-153). ui/settings/c74_tasks_test.exs and c74_safety_test.exs also call time_dependent?/1.
- apps/swarm_code_cli/test/swarm_code_cli/entry/c74_terminal_preferences_test.exs:209 and cli020/d13_prefs_test.exs:57: reduced_motion from cli.json. Changed by an SSH default.
- apps/swarm_code_cli/test/swarm_code_cli/ui/pass72_overlay_keys_test.exs, ui/pass73_qa2_test.exs, ui/agent_navigation_and_scroll_test.exs, ui/inspector_cards_test.exs, ui/projector_test.exs, ui/reducer_presentation_test.exs, ui/live_presentation_test.exs and ui/paint/projector_test.exs reference the panel, the strip, panel order or layout; I did not read what each one asserts.

# PLAN
- 1. Add the glyph tokens | ui/projector/panel/glyph.ex
  Add bar_on, bar_off, bar_warn, bar_fail, frame_tl, frame_tr, frame_bl, frame_br and frame_sel to @table with the exact tuples of answer c. No SafeText change. The existing test at panel_test.exs:75 checks their widths.
- 2. Add Theme.tone/3 and its palette twins, without new roles | ui/theme.ex
  `@spec tone(atom(), :tint | :quiet | :dark | :dim | :half | :full | :ink, Capabilities.t()) :: Color.t() | nil`. Amounts over 0x111111: tint 0.10, quiet 0.20, dark 0.24, dim 0.42, half 0.62; for light re-blending use tint 0.06 and the same other amounts. :full is the kind's own colour (accent() for run_assistant when set). :ink is 0x121212, index 233, ansi :black, plus `0x121212 => 0xFFFFFF` in @light_rgb. 256-colour indices: tint 235, quiet 236, dark 238, dim 240 (all have twins in @light_index); half: assistant 130, goal 97, swarm 30, workflow 61, research 131, consensus 101, ultra 61. ansi16: tint nil, quiet :black, dark, dim and half :bright_black. Monochrome: nil. Expected Carbon dark values in order assistant, goal, swarm, workflow, research, consensus, ultra. Tint: 291A12 211D29 142422 172029 291F16 222618 1F1929. Quiet: 412313 312A41 173732 1D2E41 412D1B 323B1F 2D2041. Dark: 4A2613 372F4A 183F39 1F344A 4A331D 394322 32234A. Dim: 753615 544575 1E6157 2A4E75 754D27 57692E 4B3175. Half: A54817 745DA5 248779 366CA5 A56931 79933C 6740A5. Build `@tone_of %{dark_hex => {kind_hex, tone}}` at compile time with an anonymous mix function (a module's own defp cannot be called in its body). Add `toned(palette, mode, hex)`: look up @tone_of, else compare with the custom accent's tones, then blend `palette_value(palette, mode, kind_hex)` over the page (Carbon 0x111111 or 0xF4F3F1, else @palettes[palette][mode][:page]). Call it first in the :error branch of palette_value/3 and in the :error branch of light/3.
- 3. Teach Draw the tones and chips | ui/projector/panel/draw.ex
  In style/4 accept three role forms besides atoms: `{:tone, kind_role, tone}` (foreground only), `{:chip, kind_role, :solid}` (foreground :ink, background :full, bold; :reversed in monochrome) and `{:chip, kind_role, :quiet}` (kind foreground, background :quiet). Accept `{:tone, kind_role, :tint}` as `background:`. Change the cond so the own background of :on_accent, :on_warn and {:chip, _, _} wins over the row's background. Segments stay `{text, role}` and `{text, role, mods}`.
- 4. One module for the frame, the bar and the columns, used by the main area and the panel | ui/projector/run_frame.ex (new)
  `frame(head, right, body, width, state, kind: role, selected?: bool, hint: bool)` returns RichText rows made with Draw.row(..., margin: 0, background: tint when selected). Top: `╭─`, chip, head, a rule fill computed in cells, right words, ` ─╮`. Body rows: left edge (frame_sel when selected, else pipe), blank, width-4 inner cells, blank, pipe. Bottom: `╰──╯`, or with `Enter open` when hint. Edge colour: the kind role when selected, else {:tone, kind, :dim}. `bar(parts, cells, state)` with parts `%{state: :ended|:live|:waiting|:none|:warn|:fail, role: atom}`: widths are `div(cells-(n-1), n)` plus 1 for the first `rem` pieces; under 1 cell per piece drop the gaps; with n > cells draw one proportional bar. Live piece: L = clamp(round(n*0.34), 2, 9), room = max(1, n-L), x = rem(tick + i*7, 2*room), reflected when x > room; light in the kind role, the rest in {:tone, kind, :half}. Not started: {:tone, kind, :dark}. Use Glyph.get(token, :measured) when color_mode is :monochrome. `columns(counts, slot_seconds, state)`: r = n*10/slot; heights 0→1, ≤1→2, ≤2→3, ≤3→4, ≤4→5, ≤6→6, ≤8→7, else 8 (spark_1..8); nil gives a blank. On the selected frame use :text_primary and :text_muted, never :text_faint.
- 5. The list of entries | ui/projector/panel/model.ex
  Add `entries(state)`: the runs whose conversation_id is Home.current_conversation_id(state) and whose state is not :superseded. All kind :chat runs become one entry `%{id, kind: :assistant, run: newest live chat run or else newest, runs: [...]}` placed first; every other run is its own entry by created_sequence ascending. Add `many?(state)` (2 or more entries) and `entry_parts(state, entry)`: assistant from run.plan; swarm, research and consensus from the sub-agent views (:done with files_changed 0 is :warn; :failed, :turn_limit and :stopped are :fail); workflow from run.phases; one live or ended part when the list is empty. Leave runs/1 unchanged for the strip and the single-run panel. Whether several goal iterations should also be grouped is for the owner to decide.
- 6. Draw the framed list in the panel | ui/projector/panel.ex
  In auto_shown?/1 add `or Model.many?(state)`. In bodies/2, when Model.many?(state), return candidates built from: a counts row, the All runs row, band_rows(ctx), then the frames; candidate order: grown, no growth, ended runs on one row, all on one row; each ends with tail_rows(ctx, false). In compact mode return only the one-row form. The target `{:run, entry.run.id}` goes on the frame's title row (hint badge before the chip) and `{:agent, run_id, view.id, needs?}` on each grown agent row. With one entry keep today's body unchanged. Vitals, cut/4 and panel_scroll need no change.
- 7. Move the light | ui/motion.ex (new), ui/session_runtime.ex
  `Motion.light?(ui)`: capabilities.reduced_motion? is false, terminal_focus == :gained, settings and home are nil, Model.many?(ui), and an entry's run is in [:queued, :running, :streaming, :retrying]. `Motion.tick(ui)`: `div(ui.now, 250)` when light?, else 0. In clock/1 replace @clock_ms with `if Motion.light?(state.ui), do: 250, else: @clock_ms`. In the {:clock, id} handler keep the revision bump, projection, schedule/1 and clock/1, but push to the companion only when `div(now, 1000)` changed. A slow terminal needs nothing more: schedule/1 starts no frame while one is in flight. Measure frame time and bytes for the All runs view before and after.
- 8. No motion over SSH | apps/swarm_code_cli/lib/swarm_code_cli/release/terminal_preferences.ex
  Line 88: `reduced_motion?: Map.get(prefs, "reduced_motion", Map.get(env, "SSH_CONNECTION", "") != "") == true`. An explicit false in cli.json still turns the motion on, and Reducer.TerminalPrefs keeps the launch value when the key is missing.
- 9. Tests | apps/swarm_code_cli/test/swarm_code_cli/ui/projector/c75_panel_test.exs, apps/swarm_code_cli/test/swarm_code_cli/cli020/e27_palettes_test.exs, apps/swarm_code_cli/test/swarm_code_cli/ui/pass70_qa_clock_test.exs, apps/swarm_code_cli/test/swarm_code_cli/ui/projector/run_frame_test.exs (new)
  New tests: every frame row is exactly the width at 46, 73, 92 and 123 cells for both policies and the three tiers; bars with 1, 4, 30 and 60 parts; a tone contrast test over 8 palettes and both modes with floors I measured (dark tint: text 11, muted 4.5, kind 4.0; light 6 % tint: text 12, muted 4.0; ink on solid: dark 4.2, light 2.8); every tone hex changes in light mode; the light interval is 250 ms only when Motion.light? holds and 1,000 after focus is lost or with reduced motion; bars are identical for any now when the light is off. Change the two no-fill tests to allow the selected frame only.