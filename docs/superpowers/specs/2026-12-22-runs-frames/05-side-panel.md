# Stage 4: the side panel

File: `ui/projector/panel.ex` (`ui/` = `apps/swarm_code_cli/lib/swarm_code_cli/ui/`).

With one entry the panel is exactly today's. With two or more (`MainView.many?/1`) its body changes.

## 5.1 When it shows, and what it reads

`auto_shown?/1` already answers true first when `MainView.many?(state)` (3.2). Hidden stays hidden. Under 120 columns the one-row
strip stays as it is.

`context/2` gets `many?: MainView.many?(state)`. When it is true,
`runs = MainView.entries(state) |> Enum.flat_map(& &1.runs) |> Enum.uniq_by(& &1.id)` instead of
`Model.runs(state)`; views, needs, the band and the cost row then follow from it. Otherwise the band
and the cost would also count other conversations and leave out ended runs.

## 5.2 Rows, top to bottom

1. Vitals (speed, memory), pinned, unchanged.
2. Counts: `1 needs you · 2 working · 1 failed · 2 done`. Roles: needs you `:warning` bold, failed
   `:error`, the rest `:text_muted`. Leave out zeros. Paused and stopped count as `paused`, `stopped`.
3. `All runs`: with `▌` and `:text_primary` when the side list's cursor is on it; ` open` right
   aligned in `:text_faint` while the main area shows it. Then one blank row.
4. `band_rows(ctx)` (needs-you rows of this conversation, answered from here as today).
5. One frame per entry, in the order of `MainView.entries/1`, without blank rows between them.
6. `tail_rows/2`: cost and keys, without `earlier_rows`: ended runs are entries.

This replaces `run_header_full`, `launched_row`, `kind_rows`, `found_rows`, `PlanSection.rows` and
`agent_rows` **only** in the many-entries body.

## 5.3 A side frame

`RunFrame.frame/2` with `width` = the panel's width (46 by default, 38 to 56), inner 42:

| Row | Left | Right |
| --- | --- | --- |
| top | chip `mark name` | state word, two blanks, time |
| request | request, `:text_primary`, elided to `inner - 10` | 8 columns of 40 s |
| bar | bar of `inner - 2 - count` | count |
| note | one line, below | |

At 38 cells the title row does not fit; `frame/2` drops the time first (02, 2.4).

Note by state: needs you `asks a question  Ctrl-N answer`; assistant or goal `● ` + `now`; swarm
`● 2 working · 1 changed no files` (`1 failed` in `:error`); workflow: the live phase's name, or
`all 8 agents failed`; ended with nothing to say: no note row.

**Growth.** The frame of `MainView.current/1` grows in every view: on All runs the selected one, in an
opened entry that entry, or the side list's cursor while it has the keys.

- assistant, goal: plan steps, `▸ ` current, `✓ ` done, `· ` to do; at most 7, around the current.
  A judged turn without a plan: its judges as for a swarm
- swarm: per agent mark, name (`min(20, inner - 2 - 16 - 1)` cells), 8 columns, time in 8 cells
- workflow: per phase mark, name, and `6 of 6 failed`, `2 of 6 ended`, `not started` (queued) or
  `no agents`
- research: nothing

`selected?` is true for the same entry as in the main area. `hint?` only while the side list has the
keys.

## 5.4 When it does not fit

`layout/2` takes the first candidate that fits:

1. grown;
2. grown, ended entries on one row each (`mark name  request … ✓ done  4m 40s`);
3. no growth, ended entries on one row;
4. every entry on one row (this is also the compact mode's only form);
5. `cut/4` with `panel_scroll`, as today.

A frame is never cut in the middle by candidates 1 to 4.

For 5, both the new bodies and the split in `layout/2` must use the same tail:
`tail_rows(ctx, ctx.mode == :full and not ctx.many?)`. The split today counts the `earlier_rows` row,
which the new body does not have, and would lose the last row of the body.

One-row form at 46 cells: `▌` or blank, mark, name, request elided, right `2/4  5m 06s` or the state
word for ended ones.

## 5.5 Hints and targets

`PanelOrder.entries/1` reads the rows' targets, so they must stay:

- the title row of a frame **and** the single row of a folded entry carry `{:run, entry.run.id}`, nil
  for an entry without a run (research). The badge is drawn before the chip, in a one-row entry before
  the mark;
- each grown agent row carries `{:agent, run_id, node_id, needs?}`;
- the needs-you band keeps its targets;
- no other row has one.

Ctrl-F plus a run's digit opens the entry (3.4).

## 5.6 Tests

- `c75_panel_test`: with one entry every pinned row stays the same. The two tests that forbid a
  background (289, 315) keep holding there; with many entries only the selected frame has one.
- `panel_test`: every row is exactly the pane's width in every mode, policy and tier, now also with
  2, 5 and 12 entries at 30, 45 and 60 rows and at 38, 46 and 56 cells.
- New: golden text of the README's side-panel drawing (All runs open, the swarm selected and grown);
  the fold order; targets of a grown swarm, of folded entries and of a research; the same entry is
  selected in the main area and in the panel for every cursor position.
- 12 entries with earlier finished chat turns at 30 rows: the row above the tail is a whole frame edge
  or a one-row entry.
- A live run and a waiting question of another conversation change neither the band nor the cost row.
- `e5_panel_auto_test`: two entries without agents show the panel in `:auto`.
