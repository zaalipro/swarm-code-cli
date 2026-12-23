# Stage 3b: the main area

`ui/` = `apps/swarm_code_cli/lib/swarm_code_cli/ui/`.

## 4.1 Routing

`Projector.Workspace.project/3` gets two branches before `Turns.view_order(state) != []`:

```elixir
MainView.of(state) == :runs -> Projector.AllRuns.content(state, rect.width, height)
MainView.agents_body?(state) -> Projector.AgentFrames.content(state, rect.width, height)
```

`agents_body?/1`: an opened entry of kind `:swarm` or `:workflow` with at least one sub-agent.
Everything else, always including the Assistant, keeps the transcript.

Both return `[%Block.VirtualList{items: [RichText, ...]}]` with **one RichText per row**. Any other
shape makes `painted_rows/1` count wrong and moves the approval card.

`head/3`: the trust and desktop banners stay. Skip `mode_panel` in `:runs` and in every opened entry
(the pinned head replaces it).

## 4.2 All runs (`ui/projector/all_runs.ex`)

`w = rect.width - 1` (the last column stays free, as in the transcript). `inner = w - 4`.

First row of the body: `tool calls, last 5 min` in `:text_faint`, right aligned to the end of the
columns; blank when no columns fit. Then the frames, one blank row between them.

### Columns by width

| inner | columns | count | bar |
| --- | --- | --- | --- |
| ≥ 90 | 32 of 10 s | 13 cells | `inner - 2 - 13 - 2 - 32` |
| 60-89 | 16 of 20 s | 13 cells | `inner - 2 - 13 - 2 - 16` |
| 36-59 | none | 13 cells | `inner - 2 - 13` |
| < 36 | no frames: one row per entry, `▌` or blank, mark, name, request, state word | | |

The bar row is: bar, two blanks, count padded to 13, two blanks, columns.

### Rows of a frame

| Row | Content |
| --- | --- |
| top | chip `mark name`; head = request, bold; right = state word, two blanks, elapsed (02, 2.4) |
| bar | bar, count, columns |
| phases (workflow only) | each phase under its piece: mark and name, cut to the piece's width; skipped when a name would get fewer than 6 cells |
| now | left: what happens now; right: extra facts |
| body | below |

**now**, left:

- needs you: `! waits for your answer` or `! waits for your approval`, `:warning`
- working: `● ` + the lead's or assistant's `now` sentence; a swarm lead with live agents:
  `● Lead waits for 2 agents`
- retrying: `retry_detail`
- ended: no row, unless there is something to say (error, stop reason)

**now**, right: the assistant's current plan step; `N turns left` in `:warning` when
`max_turns - turn <= 12` (drop the step first when both do not fit).

**body** by kind:

- **Assistant, goal**: the last 3 messages of its run, `HH:MM  text`. Older ones take one row; the
  newest wraps to at most 3 rows and is `:text_primary`, older ones `:text_muted`. Source: the
  transcript items of the run that carry words (as `Turns.context/2` finds them); when none is
  loaded, the agent's `said` without a time.
  Words the row above says whole already (`now`, or an agent's own row below) are not drawn again.
- **Needs you**: the question's first line in `:warning` bold, at most 2 rows, then
  `Ctrl-N answer` (`Ctrl-N` in `:key`). The card itself opens as today.
- **Swarm, running workflow phase**: per agent
  1. mark, name (22 cells, bold, kind role), its `now` words; right: 16 columns of 20 s (8 of 40 s when
     inner < 90, none when < 60) and the time in 9 cells;
  2. its last words (`said`, else `finding`), one row, indented to column 25; `:text_primary` while
     it works, else `:text_muted`;
  3. for an agent that wrote files: `wrote path`, at most one path and `+N more`.
     Source: `read_model.changes` with this `agent_id`.
  Yellow agent: mark `!`, words `ended, changed no files`. Failed: mark and `error` in `:error`.
  More than 6 agents: only line 1 each. More than 12: the 12 with the highest attention
  (`Panel.Model.attention/2`), then `+N agents`.
- **Workflow being written**: the author's last message, one row.
- **Failed workflow or swarm**: when all failed agents have the same `error`:
  `All 8 agents stopped on the same error: ` + the error in `:error` (at most 2 rows). When the error
  contains `unknown provider for model`:
  `Check Workflow model in Settings (F2), then run /name again.` Otherwise `N failed` in `:error`,
  then one row per different error, at most 3.
- **Ended**: at most one row: the finding or the last words. No row when there are none. Above it
  `N failed` in `:error` when agents of a swarm or workflow failed.

All runs never lists tool calls, at any level of the setting.

More than 20 entries: the first 20, then `N earlier runs · Ctrl-G` (from here Ctrl-G opens the runs
dashboard, which lists them all).

A `!cmd` needs a transcript. When the conversation has no Assistant entry, All runs draws the last one
under the frames: command, status and at most 3 rows of output (`projector/shell_items.ex`).

## 4.3 Scrolling with a cursor

`AllRuns.layout(state, width)` and `AgentFrames.layout(state, width)` return
`%{rows: [RichText], spans: [%{key: key, first: integer, height: integer}]}`. Pure, so the reducer
can call them (as `Pages.scroll` calls `ScrollMetrics`).

`window(rows, offset, height)`: rows `offset .. offset + height - 1`. When rows are cut below, the
last row is replaced by `↓ N more rows  PgDn` in `:text_faint`; when cut above, the first row by
`↑ N more rows  PgUp`.

`keep_visible(state)` after a move, with the selected span, `h` visible rows and `total` rows. The
rules leave one row free for those two lines:

1. the first span and `first + height + 1 <= h` → `offset = 0` (in an opened swarm many rows can stand
   above the first agent)
2. else `height > h - 2` → `offset = first - 1` (the title row must be visible)
3. else `first - 1 < offset` → `offset = first - 1`
4. else `first + height + 1 > offset + h` → `offset = first + height + 1 - h`
5. always clamp to `0 .. max(0, total - h)`

`{:scroll, "main", op}`: intercept in the reducer before `Pages.scroll/3` when `of/1` is `:runs` or
`agents_body?/1`. Lines and pages change `runs_offset` only. Without this the wheel moves the hidden
transcript and asks for older pages.

The offset is clamped again when drawing, because rows change while runs work.

## 4.4 The pinned head of an opened entry

`Workspace.head/3` appends, in place of `mode_panel`:

1. the bar row of 4.2 over the full width (`rect.width - 3`), columns under the same rules;
2. the phases row (workflow) or the now row; skipped for an ended entry with nothing to say;
3. a `rule` row in `{:tone, role, :dim}`.

`content_height/3` already subtracts the measured head, so paging and follow need no change.

The title row (`Shell.blocks(:title, …)`) shows the path: `project  All runs` or
`project  All runs › ⋔ Swarm 2` with a solid chip; `All runs` is dim there. The run tabs of
today are not drawn while there are many entries: the side list replaces them (Alt-1..4 follow its
order, 3.4).

## 4.5 Transcript of an opened entry

`Turns.view_runs/2`, for a conversation destination with many entries:

- opened Assistant: **exactly today's list**. A run in it that belongs to another entry is a *marker
  run* (below). Runs that belong to no entry (`!cmd` rows have the run id `"shell:…"`) draw as today;
- any other opened entry without agents: that entry's `runs`;
- one entry: unchanged.

**Marker.** In the opened Assistant, each other entry draws exactly 2 rows at its place in time: a
blank row and `⋔ Swarm 2  compare three queue libraries  ✓ done  4m 40s` (mark and name in the kind
role, the request muted). They are drawn on the **first item, in view order, of any run of that
entry**; all its other items draw nothing. So a workflow whose author turn is no longer loaded still
has its marker. The history stays readable and complete, and heights stay exact because `height` is
`length(rows(...))`.

- Put `marker` (`%{item_id => entry}` and the set of marker runs) into the context in **all three**
  places that build one: `context/2`, `height_fun/2` and `viewport/4`.
- An `Approvals: a -> b` notice that hangs on an item of a marker run is still drawn, on that item.
- `pending_run/2` first removes the marker runs from its list, or queued messages would hang under a
  hidden row. It returns nil when an opened entry other than the assistant is shown.
- `ScrollMetrics.order/3` returns `[]` instead of its fallback when an entry is opened and has no rows.
- `select_mode` (`ui/reducer.ex:776`) must take the last id of `ScrollMetrics.order/3`, not of the raw
  workspace order.

## 4.6 Opened swarm or workflow (`ui/projector/agent_frames.ex`)

Rows, scrolled as in 4.3, cursor = `agent_cursor` (default: the first agent that works, else the first):

1. The user's request as a message row, as in the transcript.
2. The rows of the entry's `runs` that belong to no sub-agent, in time order: the lead's (or author's) messages
   and tool rows by level (07), the user's later messages as user rows with `→ Swarm 2`, error rows.
3. Per agent one `RunFrame.frame/2`: chip `mark name` (the glyph of its state), then its `now` words,
   right = 16 columns and time. The kind role is the entry's: agents do not get colours of their own.
   Body: the agent's messages and tool rows by level. `:minimal`: at most its last 6 messages, the
   newest wrapped to 3 rows, older ones one row, then `wrote path` rows. No message loaded: `said`.
4. Workflow: a heading row per phase before its agents: `mark name  6 agents`.
5. All agents failed with the same error: no frames; the two rows of 4.2 (error and advice), and the
   agents' names on one muted row.
6. The run's footer rows (`Turns.footer_rows`): a failed run's error and what to do next.

To reuse the transcript's rows inside a frame, make public in `Turns`:
`agent_rows(state, items, width)` (what `prose_rows` and `tool_rows` give for one agent's items at the
level), `footer_rows(ctx, state, width)` (private today; `ctx` from `context/2`) and
`render_spans(row, width, state)`. `AgentFrames` puts those spans between the edges and
sets the frame's background on every span.

### Loading an older run

The conversation's snapshot holds the newest 200 records of all runs together, so an opened run may
have few or none. The run's own watch (its newest 200) fills the gap. One rule in
`Reducer.MainView.after_update/4` decides it after every transition:

- `wanted` = the opened entry's `run.id` when the destination is a conversation and the entry is
  neither the Assistant nor a research; else nil.
- A `:detail` or `:run_inspector` layer is open: do nothing. It uses the same watch slot; when it
  closes, this rule brings the opened run back. `close_top_layer` needs no special case.
- `wanted` differs from the scope id of the inspector watch: `Watch.open(state, :inspector, :run,
  wanted)`; for nil `Watch.close(state, :inspector)` and `ReadModel.release/2`.

So a switch of conversation, `:back`, a workflow that takes over from its author turn and the next
turn of a goal need no code of their own.

**`ReadModel.release(model, :inspector)`** is new. `Watch.close/2` leaves the slot's rows in the read
model, where they count toward the limit of 512; a later snapshot of 200 would then be refused again
and again. For every table: drop the ids in `coverage[:inspector]` that no other slot covers, delete
their chunks, set `order[:inspector]` to `[]`, remove `coverage[:inspector]` and
`snapshots[:inspector]`.

**The limit while a run is open.** `ReadModel.snapshot/3` keeps every row another slot covers, so two
watches protect each other's rows and a full table (512) could never shrink: both would stay
`:resyncing` for ever, and sending and stopping would be refused. Therefore:

- `after_update/4` opens the wanted watch only while the workspace watch is `:ready`.
- In `Reducer.Watch`, when no `:detail` or `:run_inspector` layer is open and the inspector watch is:
  - a workspace snapshot that is not `bounded?/1` first closes and releases the inspector slot, then
    installs the same snapshot again;
  - an inspector snapshot that is not bounded, or a delta in either slot refused because a table is
    full, closes and releases the inspector slot, then resyncs `:workspace`, unless that resync is
    already on its way.

The rule above opens the inspector again once the workspace is ready. Two snapshots of 200 always fit.

**`Turns.order/1`** while an entry other than the Assistant is opened: the workspace ids of the
watched run whose `created_sequence` is lower than the first inspector item's, then
`order[:inspector]`, then every other workspace id. In every other view `order[:workspace]`, as today.
(Adding the missing inspector ids at the end would put old rows after new ones.)

- While nothing is loaded yet: one muted row `loading…`.
- Older than those 200: the first row says `Older messages: Enter on an agent shows all of it.` No
  paging here in this version.

## 4.7 Opened agent

Enter on an agent sends the existing `{:overlay_open, run_id, node_id}`. Esc closes it and the opened
run is where it was: do not touch the fields of 3.1 while the overlay is up. When the user stepped to
another agent in it, set `agent_cursor` to the last one on close.

## 4.8 Tests

New `test/swarm_code_cli/ui/projector/all_runs_test.exs` and `agent_frames_test.exs`:

- every row is `w` cells at 170, 140, 120, 100 and 80 columns, both width policies, three tiers;
- golden text of the README's main-area drawing from made-up runs (same structure, same widths);
- the selected frame differs from the others in ASCII and in monochrome;
- windowing, for every cursor position at 20, 30 and 45 rows: the selected title row is drawn and is
  never replaced by a `more rows` line; a frame taller than the screen shows its top;
- the wheel changes `runs_offset` and never sends a page request;
- the marker: heights over `Turns.view_order/1` equal the painted rows; a swarm's calls are not
  drawn in the opened Assistant; a workflow whose author turn is not loaded keeps its marker; a
  `!cmd`, a queued message and an approval notice between two runs are still drawn;
- a failed swarm shows its footer rows; a message the user sent to the lead is drawn;
- an approval card over All runs sits on the composer and covers no frame title;
- the inspector watch: opened with a run, moved from the author to the workflow run, closed on Esc
  and on a switch of conversation, back after a detail layer closes; `Turns.order/1` with an overlap
  of 50 items is in time order;
- `ReadModel.release/2`: an opened run grown to 450 rows, closed, then a workspace snapshot of 200 new
  rows is installed at the first try;
- the limit: an opened live swarm gets 400 new rows and both watches end `:ready`; with 450 workspace
  rows an old swarm with 200 other rows opens and shows its rows;
- an opened swarm whose lead rows are twice the screen's height: with the cursor on the first agent its
  title row is drawn.

`scene_budget_test`: All runs with 20 entries and an opened swarm of 30 agents paint within the node
budget at every size.
