# Code survey: main_area (read-only, at commit 46b009d5)

`ui/` = apps/swarm_code_cli/lib/swarm_code_cli/ui/, `svc/` = apps/swarm_code_daemon/lib/swarm_code/daemon/service/. Notes, not decisions: where this differs from the numbered files, those win.

## a) How the main region chooses what to draw, which module builds it, header row, rects per width
Order in `Projector.project_frame/1`: too_small, Settings, Home, Overlay, else `Shell.project/2` (regions `[:title,:tabline,:main,:inspector,:activity,:composer,:status]`). `Shell.blocks(:main, state, rect, class)` calls `Projector.Workspace.project(state, rect, class)`. Its `cond`: `destination == :activity` -> `activity_content/3`; `Turns.view_order(state) != []` -> `content/3`; else `welcome_content/3`. `content/3` wraps `Turns.viewport(state, width, height)` in ONE `%Block.VirtualList{}` whose items are `%Block.RichText{}` (one per item, rows joined by "\n" spans). Output is `head ++ content ++ filler ++ popup`.

{:conversation,id} and {:run,id} share this path. Only `Turns.view_runs/1` differs: `[id]` for a run, all non-superseded runs of the conversation otherwise.

There is no path row in main. Row 0 is region `:title` (logo, project cut to width/3, then `tabline/2` run tabs and a hint). Above the transcript only `head/3`: composer facts, desktop banner, trust banner, `mode_panel` (goal, ultra, plan).

Rects at 45 rows (composer_height 3, activity 1, inspector_width 46, panel docked), main as x,y,w,h:
- 170: main 0,1,123,39; panel 124,1,46,43
- 140: main 0,1,93,39; panel 94,1,46,43
- 120: main 0,1,73,39; panel 74,1,46,43
- 100: main 0,2,100,38; strip `:tabline` 0,1,100,1
- 80: main 0,2,80,38; strip 0,1,80,1

The hairline (`:activity`) and composer have main's width. Status is the last row. Panel hidden: main takes the full width. Inspector is clamped to 38..min(56, columns-51). Classes: xl >=170x34, wide >=150x30, medium >=100x24, narrow >=72x20, small >=50x16.
refs: ui/projector.ex:47, ui/projector/shell.ex:20, ui/projector/workspace.ex:24, ui/projector/workspace.ex:158, ui/projector/workspace/turns.ex:99, ui/layout.ex

## b) What a {:run, id} destination shows, what loads it, whether the composer can send, what Enter does
All kinds use the same `Turns` transcript for that one run: prompt card, header, lead steps and tools, worker lanes, footer. There is no kind-specific view; `mode_panel` adds a goal/ultra/plan head. Research runs normally cannot be opened from the chat, because they belong to a hidden conversation (see e).

Loading: `navigate/3` -> `open_destination(state, {kind,id})` -> `Watch.open(state, :workspace, kind, id)` with `page_size: 200, byte_limit: 1_048_576`. The codec maps a workspace watch of run scope to wire slot `:inspector`, so the answer is a `DTO.RunDetailSnapshot` (run, agents, transcript, tab), not a `WorkspaceSnapshot`. Older rows page through `Pages.request(state, :workspace, :before)`, 200 at a time. The backend admits only runs of its current conversation (`member?/2`).

Composer: `Composer.actions/2` offers dispatch only for operations in the workspace snapshot's `allowed_actions`. `RunDetailSnapshot` has no such field, so there is no Send target. A `{:steer, ...}` target can still be in the table for a live run, but Enter never looks for it.

Enter: `Special.run(:activate, focus "composer")` searches for `{:intent, {:dispatch, :send, ...}}`, gets `:ignore`, and calls `unsent/1`. `deferrable_send?/1` needs a conversation destination, so with text it returns `:send_unavailable`: "This run view sends nothing; Alt-Left goes back to the chat." The draft key is `{conversation_id, :main}`, so the chat's draft shows and stays unsent.

Not checked: Enter between `navigate` and `watch_ready`, while the old WorkspaceSnapshot is still stored.
refs: ui/reducer.ex:2146, ui/reducer/watch.ex:7, ui/data_source/daemon/codec.ex:325, ui/projector/composer.ex:88, ui/keymap/special.ex:297, ui/keymap/special.ex:703, ui/reducer.ex:1463, svc/persisted_backend.ex:7118

## c) The agent overlay: content, opening and closing, data, reuse for an opened agent
`state.overlay` = `%{run_id, node_id, draft_key: {conversation, {:agent, node_id}}, focus: :band|:activity|:composer, raw_ops?, page, cursor, expanded: MapSet, restore: %{scroll, focus, draft}, detail, detail_request, detail_at}`.

It shows: header with neighbours, meta row, needs-you band, life axis, three columns (brief/findings, ACTIVITY, where it sits/files/tokens), its own composer row and footer. Below 120 terminal columns the columns become pages.

Open: `{:overlay_open, run, node}` from a hint letter, Enter on a selected panel agent, F3 picker, or `[`/`]`. Close: `{:overlay, :close}`, Ctrl-C, or `leave_modes/2` on navigate/open_conversation/new_conversation.

Data: read-model agent and items, plus query `{:agent_detail, run, node}` in the workspace watch's scope. It is re-asked on data, at most every 2,000 ms, one at a time, stale after 10,000 ms. `DTO.AgentDetail` lists include needs_you, findings, activity, operations, life, files_read, files_searched, files_changed.

Reuse as is: no. `Projector.Overlay.project/2` returns one region `agent-overlay` at 0,0 with the full terminal size, its own composer, footer and cursor. It replaces the whole Shell, so the side panel disappears. `body/3` is private, but it already takes width and height. Column or page mode depends on the terminal's columns (`OverlayState.narrow?/1`), not on the passed width; at 123 cells the three columns would be 36/47/34.

State and reducer are reusable: `request_detail`, `step`, `steer`, `cursor_rows`, `activate_target`. The missing part is a public function that returns rows for a given width and height.
refs: ui/reducer/overlay.ex:47, ui/reducer/overlay.ex:103, ui/projector/overlay.ex:51, ui/projector/overlay.ex:462, ui/projector/overlay.ex:912, ui/reducer.ex:433

## d) The Ctrl-G runs dashboard, and whether All runs can replace it
Entry: binding `:runs_dashboard` (Ctrl-G, context `:global`) -> `Special.run(:runs_dashboard, ...)` -> `toggle_layer/2`; `0` in hint mode; Home also binds it.

State: layer `{:runs_dashboard, layer_id}`, `state.focus` = the focused run id, and the filter in `state.selection["runs_dashboard_filter"]` (`State.runs_filter/1`, `put_runs_filter/2`).

Rendering: a full-width `%Scene.Dialog{}` at y 1, height rows-2. Header "All runs  N runs · M live", groups by kind (swarm, consensus, research, workflow, goal, assistant, ultra), one line per run in a `Block.Surface` card, and an overflow line.

Keys: Up/Down wrap through `focus_graph/1`; PgUp/PgDn/Home/End use `page_focus/2`; typing filters by title; Esc clears the filter, then closes; Enter -> `{:navigate, {:run, id}}`.

Runs: every non-superseded run in `read_model.runs`, in shell order. There is no conversation filter, but the backend's shell slot only lists its current conversation's newest 200, so other conversations appear only as cached leftovers. Reaching the last row asks for the next shell page (`dashboard_page/3`).

All runs can replace it for one conversation. Lost: the title filter (Ctrl-R's run palette keeps the same filter), one row per chat turn, kind grouping, paging beyond 200 runs, and an overview when only the assistant exists. Real cross-conversation listing is not lost; Home and `read_model.elsewhere` cover that.

Recommendation: keep the layer reachable from Ctrl-R or the palette and rebind Ctrl-G only while a run is opened.
refs: ui/projector/runs_dashboard.ex:62, ui/projector/runs_dashboard.ex:134, ui/projector/runs_dashboard.ex:206, ui/keymap/bindings.ex:145, ui/keymap/special.ex:62, ui/keymap.ex:900, ui/keymap/home_bindings.ex:142, ui/reducer.ex:2393

## e) Runs of one conversation from the read model, kinds, launched runs, and the Assistant group
`state.read_model.runs` is a map id => `DTO.RunSummary`. Filter `conversation_id == id and state != :superseded`; order by `{created_sequence, id}` (`created_sequence` is the row's inserted_at in microseconds). Workspace and shell each cover the newest 200. `Panel.Model.runs/1` is not enough: it lists the newest run plus live ones only.

Kinds: `presentation_kind/1` sends "goal" when goal_id is set, "consensus" when judged, "chat" for compactions, else the row's kind (chat, swarm, workflow, research). `:ultra` is in the enum but this function never sends it; an Ultra turn is `:chat`.

- Launched runs: `parent_run_id` = the launcher. A chat run can have one too (a workflow's continuation), so do not require nil.
- Compactions: `:chat`; only an automatic one chained by this backend has `chained: true`. Otherwise not distinguishable in RunSummary.
- `/btw` follow-ups: a plain `:chat` run; `reply_to_run_id` is not on the wire.
- Goals: one run per iteration, and RunSummary has no goal_id, so iterations cannot be grouped by id.
- Research: the run belongs to the research's own hidden conversation, so it is never in this conversation's runs.

Assistant entry:
```
chats = runs with kind == :chat
live = states :queued :running :streaming :retrying :waiting_question :waiting_approval :paused
rep = newest live chat by {created_sequence, id}, else newest chat
```
Key `:assistant`; needs, tokens and files aggregate over chats; state, plan and clock come from `rep`. Every other run is its own entry keyed by run id. `Turns.pending_run/2` already uses the same live-chat-else-last idea.
refs: ui/data_source/dto/run_summary.ex:41, ui/projector/panel/model.ex:43, svc/persisted_backend.ex:6019, svc/persisted_backend.ex:6025, svc/persisted_projection.ex:11, apps/swarm_code_daemon/lib/swarm_code/domain/research/server.ex:91, svc/command_dispatcher.ex:627, ui/projector/workspace/turns.ex:297

## f) Scroll model and the pattern for a body with a cursor
`state.scrolls.main` is `%Scroll{anchor: {item_id, line, :top}, follow?: true, unseen, before_cursor, after_cursor}`. The wheel gives `{:scroll, "main", {:line, n}}`; page keys from composer or main go to `{:scroll, "main", op}`. `Pages.scroll/3` takes ids from `ScrollMetrics.order(state, :main, slot)` (`Turns.view_order/1`), heights from `ScrollMetrics.height_fun/2` (`Turns.height_fun/2` = `length(rows)`), and page height from `ScrollMetrics.content_height/2` (main minus the measured `head` minus popup). `refollow/7` restores follow at the end; reaching an edge requests a page.

Opened run: change only `Turns.view_runs/1`, and viewport, heights, wheel, paging and follow all work. Put the pinned bar, count and columns in `Workspace.head/3`: its height is measured by `Paint.Metrics.height` and already subtracted. This gives design item 7 without scroll changes.

All runs: do not use `Scroll`. Keep a cursor key and a row offset. Intercept `{:scroll, "main"|"panel", ...}` in the reducer before `Pages.scroll`, as Home does. Otherwise the wheel moves the hidden transcript's anchor and can request pages.

Best patterns:
- `Projector.Overlay.window(entries, cursor, rows)` (private, overlay.ex:1185): variable-height entries, keeps the cursor's entry visible. Copy its logic. It moves by whole entries, so a frame taller than the body needs a row offset as well.
- `RunsDashboard.window/1` and `anchor/3`: scroll only as far as needed, with an overflow line. One-line rows only.
- Home and Settings cover the whole screen and are less suitable.

Return the body as `[%Block.VirtualList{items: [RichText, ...]}]` so `painted_rows/1` counts it correctly.
refs: ui/reducer/pages.ex:66, ui/reducer/pages.ex:103, ui/scroll_metrics.ex:22, ui/projector/workspace.ex:120, ui/projector/workspace.ex:137, ui/projector/overlay.ex:1185, ui/reducer.ex:1230

## g) Blocks for a multi-row frame; how ApprovalCard draws its rounded frame
Use `%Block.RichText{spans, action_id}`, one per row (or one per frame with "\n" spans, as `Turns.window/7` does). Each span carries its own foreground, background and modifiers, so it can do a coloured border, a fill and the left `▌` edge.

Build it with `Support.action_spans(spans, target)`: the id is inherited by every span without its own, so padding rows to the full width makes the whole frame one target. `Block.Text` holds one unstyled text. `Block.Surface{blocks, tone, accent, rounded, edges}` only fills with a role's background, adds an accent rail and quadrant corners; it has no line border, no border colour, no title in the border, so it does not fit.

Mouse clicks are not routed: `Keymap.route({:mouse, _, _, _, _, _}, _, _)` returns `:ignore` except for the wheel. A click target therefore needs new input routing; action ids serve keyboard lookup.

ApprovalCard: `layout/2` -> `build/5` makes `{left, right}` lists of `{text, style}`; public `block/3` turns one row into a RichText. Public `frame/1` gives glyphs: `╭ ╮ ╰ ╯ ─ │`, `⎡ ⎤ ⎣ ⎦ ⎯ ⎜` when `╭` is not one cell, `+ - |` in ASCII. Private helpers: `top_row/5`, `text_row/5`, `blank_row/3`, `code_row/4`, `keys_row/4`, `bottom_row/6`, `close/4`, `pad/3`, `clip/3`. Card width = width-3, inner = card-4. Border `tint(:warning)`, words `:text_primary/:text_muted/:text_faint`, code fill `:card`, chips `:chip_err/:chip_ok`. `tint/3` sets `background: nil`, so a filled frame must set the background on every span.

Scene style roles include no per-kind tint fill (only :card, :hover, chip_*). The left half block exists: `Support.glyph(:eighth_4, state)` and `Glyph :in_chat`.
refs: ui/scene/block/surface.ex, ui/paint/blocks.ex:97, ui/paint/blocks.ex:324, ui/projector/support.ex:177, ui/keymap.ex:259, ui/projector/approval_card.ex:552, ui/projector/approval_card.ex:706, ui/projector/approval_card.ex:1125, ui/safe_text.ex:1055

## h) Recommendation: state field or Destination variants
Recommend a state field; keep `destination: {:conversation, id}`.

```
main_view: nil | :runs | :assistant | {:run, run_id} | {:agent, run_id, node_id}
runs_cursor: nil | :assistant | run_id
runs_offset: 0
```
`nil` means automatic: All runs with two or more entries, else the stream. All readers go through a pure `UI.MainView.of(state)`.

Why not Destination: `{:run, id}` swaps the workspace watch for a RunDetailSnapshot. That removes `allowed_actions` (no Send) and the conversation facts, and drops the other runs' agents and the pending interactions from the read model, so the side panel and approval cards lose their data. It also changes `in_view?/2`, `Attention.viewed/1`, `deferrable_send?/1`, and closes Home.

- Validation: add a closed `{:main_view, op}` action and check ids with `Intent.valid_id?/1`. `Destination` stays unchanged.
- Resync: no repair code if `of/1` derives: missing run -> `:runs`; missing agent -> its run; fewer than two entries -> `:stream`; missing cursor -> first entry.
- History: `navigate/3` saves a fixed key list and `:back` restores its own fixed list with `Map.fetch!`. Add all three fields to both, and reset them on forward navigation as `scrolls.main` is reset. Alt-Left and Esc go up one level first.
- Conversation switch: `/new`, `/resume` and `open_conversation` end in `{:navigate, {:conversation, id}}`, so the same reset covers them.
- Persistence: none. `Init.Preferences` stores display preferences, not views.
- Scroll: on opening an entry set `scrolls.main` to `Scroll.new()`.
- `State.surface/1` stays `:shell`, so approvals still open by themselves.
refs: ui/destination.ex:6, ui/reducer.ex:1068, ui/reducer.ex:2146, ui/reducer.ex:1956, ui/reducer.ex:2945, ui/read_model.ex:54, ui/reducer/attention.ex:187, ui/reducer/home.ex:828, ui/init/preferences.ex:170

# TRAPS
- Research runs live in a hidden conversation of their own (`Conversations.create_for_research`), and the backend lists only runs of its current conversation, so the mockup's Research frame has no data today. It needs a new service fact or must be dropped. apps/swarm_code_daemon/lib/swarm_code/domain/research/server.ex:91 and svc/persisted_projection.ex:12
- The conversation snapshot carries only the newest 200 transcript records of ALL runs together, and its transcript cursors are nil (only slot inspector with run scope gets them), so an older opened run can have no rows at all and cannot page back. svc/persisted_backend.ex:7444 and :7900
- Paging through the inspector slot replaces the window instead of merging it: `merge_page/3` finds neither `:items` nor `:runs` on a RunDetailSnapshot and returns the page alone. Merging works only for the workspace slot, which asks for `:transcript`. ui/reducer/pages.ex:351
- Closing a `{:detail, ...}` or `{:run_inspector, ...}` layer closes the `:inspector` watch. If an opened run uses that watch, reading one tool's full output and pressing Esc stops the run's rows from updating. ui/reducer.ex:1708
- `Turns.order/1` reads only `read_model.order[:workspace]`; rows brought by the inspector watch are in `read_model.transcript` but are never drawn unless that order is extended. ui/projector/workspace/turns.ex:70
- Every read-model table is bounded at 512 rows; workspace 200 plus inspector 200 plus paging can reach it, and then an upsert returns `:snapshot_required` and forces a resync. ui/read_model.ex:194
- `Workspace.painted_rows/1` counts rows only for exactly `[%Block.VirtualList{items: [RichText...]}]` and treats a span whose text is exactly "\n" as a line break. Any other body shape gives 0 rows, and a Surface item counts as 1, which misplaces the approval card and slash popup. ui/projector/workspace.ex:120
- `ScrollMetrics.order/3` falls back to the whole workspace order when `view_order` is empty, so an opened run without rows would scroll the invisible full transcript. ui/scroll_metrics.ex:22
- `Turns.pending_run/2` falls back to the last run shown, so in an opened swarm the pending block (queued and sending messages of the conversation) is attached to the swarm. ui/projector/workspace/turns.ex:297
- `Support.run/1` means the newest run of ANY kind, and 14 call sites use it (title tab, status line, composer steer, panel, keyboard actions, hive strip, companion). In All runs or an opened run they would name a different run than the one on screen. ui/projector/support.ex:226
- `Workspace.head/3` draws the goal/plan `mode_panel` for `Support.run/1`; it must be skipped for All runs or it appears above the frames. ui/projector/workspace.ex:158
- The launch default is panel `:auto`, which hides the panel unless visible runs (`Model.runs/1`: newest plus live) have two agents, something needs you, or there is a plan. Several finished runs would leave All runs at full width with no side list. ui/projector/panel.ex:70
- Real main width at 170 columns is 123, not 121, and only 73 at 120 columns; `Turns` draws at most width-1 cells. The bar row with a 13-cell count and 32 columns needs a narrower form at 73. ui/layout.ex and ui/projector/workspace/turns.ex:2338
- `select_mode` picks the last id of the raw `read_model.order[:workspace]`, which can belong to a run that is not the opened one. Use `ScrollMetrics.order/3`. ui/reducer.ex:776
- `:back` restores its keys with `Map.fetch!(context, key)`; adding a field only to the restore list and not to `navigate/3`'s `Map.take` list crashes. ui/reducer.ex:1068 and :2146
- Up and Down on an empty composer already walk the prompt history (`composer_line/3`, `history?/2`); choosing a run with them removes that while All runs is shown. ui/keymap/special.ex:676
- Esc in the composer is `{:interrupt, :escape}`, which stops a streaming turn. The one-level-up rule must be tested before it in `Special.run(:escape, ...)`, after the completion, slash and layer cases. ui/keymap/special.ex:99
- Ctrl-C with the agent overlay open closes the overlay and does not stop the turn. If the opened agent is built on `state.overlay`, the design's Ctrl-C rule needs a changed clause. ui/reducer.ex:694
- Any non-nil `state.overlay` makes `State.surface/1` return `:overlay`: the keymap switches to context `:overlay` and approvals stop opening by themselves. ui/state.ex and ui/reducer.ex:3100
- Existing paths still navigate to `{:run, id}`: Alt-1..4 and g-t (`{:run_tab, _}`), Ctrl-R, the switcher, the dashboard, activity rows. They would open the old send-nothing view beside the new opened run. ui/reducer.ex:925 and ui/switcher.ex:134
- A goal is one run per iteration and RunSummary has no goal_id, so a long goal gives one frame per iteration. ui/data_source/dto/run_summary.ex:41
- A style's nil prefix is replaced by the theme's cue for roles such as `:run_swarm`, printing a letter in the frame. Borrow colours with `RunRow.tinted/2` onto the plain role. ui/projector/run_row.ex:195
- `RunSummary.progress` is always nil from the persisted backend, so the bar must come from phases, plan or agents. svc/persisted_backend.ex:7078

# TESTS
- apps/swarm_code_cli/test/swarm_code_cli/ui/current_run_test.exs: pins `Support.run/1` = newest run of the conversation, and the run of a run destination
- apps/swarm_code_cli/test/swarm_code_cli/ui/layout_test.exs: pins classes, main flush left with the whole band, the panel docking at 120 columns, disjoint rects
- apps/swarm_code_cli/test/swarm_code_cli/ui/reducer_navigation_test.exs: pins `:back` restoring the context, a new conversation following its tail, the Tab ring
- apps/swarm_code_cli/test/swarm_code_cli/ui/reducer_scroll_test.exs and apps/swarm_code_cli/test/swarm_code_cli/ui/pass70_qa_scroll_test.exs: pin anchors, line scrolling, refollow, and a sent prompt following the stream
- apps/swarm_code_cli/test/swarm_code_cli/ui/agent_navigation_and_scroll_test.exs: pins `height_fun/2` equal to `height/3`, F3 opening the overlay, wheel coalescing
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector_runs_dashboard_test.exs: pins dashboard rows, groups, window, filter and Enter navigating to {:run, id}
- apps/swarm_code_cli/test/swarm_code_cli/ui/pass72_overlay_keys_test.exs: pins overlay open/close/restore, `[` `]`, Ctrl-C closing it, digits revealing a run, 0 opening the dashboard, and Enter in a run view saying why nothing was sent
- apps/swarm_code_cli/test/swarm_code_cli/ui/fix_round_u_test.exs: pins Alt-Left from the composer (run view to conversation, then history, word move with a draft)
- apps/swarm_code_cli/test/swarm_code_cli/ui/state_surface_test.exs: pins the table of `State.surface/1` precedence and its match with `Keymap.Context.of/1`
- apps/swarm_code_cli/test/swarm_code_cli/ui/keymap_test.exs and apps/swarm_code_cli/test/swarm_code_cli/ui/shell_awareness_test.exs: pin run tabs navigating to {:run, id}
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector_shell_tabline_test.exs: pins the title row's tabs
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector/golden_scenes_test.exs, apps/swarm_code_cli/test/swarm_code_cli/ui/three_run_scenario_test.exs, apps/swarm_code_cli/test/swarm_code_cli/ui/representative_scenes_test.exs: by name, whole-scene tests whose several-run states may switch to All runs (file contents not read)
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector/scene_budget_test.exs: pins that scenes paint at every size under every overlay within the node ceiling
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector/pass73_transcript_test.exs and apps/swarm_code_cli/test/swarm_code_cli/ui/projector/workspace_turns_test.exs: transcript rows, including heights summed over `Turns.view_order/1`
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector/pass73_card_test.exs: approval card geometry at the bottom of main
- apps/swarm_code_cli/test/swarm_code_cli/ui/bindings_test.exs, apps/swarm_code_cli/test/swarm_code_cli/ui/help_sheet_test.exs, apps/swarm_code_cli/test/swarm_code_cli/ui/keymap_docs_test.exs: refer to the runs dashboard binding or generated key docs if Ctrl-G changes

# PLAN
- 1. Pure main-view model | ui/main_view.ex, ui/state.ex
  Add State fields `main_view: nil`, `runs_cursor: nil`, `runs_offset: 0`. New module `UI.MainView`: `entries(state)` (only for a `{:conversation, id}` destination: `:assistant` with its chat runs and representative, then every other non-superseded run of the conversation), `of(state)` -> `:stream | :runs | :assistant | {:run, id} | {:agent, run, node}` (derives fallbacks for missing rows), `selected(state)`, `runs(state)` (run ids the transcript shows, or nil for all). The entry order is a spec decision; the mockup puts Assistant first.
- 2. Action and reducer transitions | ui/action.ex, ui/reducer.ex, ui/reducer/main_view.ex
  Add `{:main_view, {:move, :up | :down} | :open | {:open, :assistant | run_id} | :up}` to the action type and to `Action.validate/1`. Opening sets `main_view` and `scrolls.main` to `Scroll.new()`. Add the three fields to the `Map.take` list in `navigate/3` and to the restore list in `:back`, and reset them in the `save?` branch. Intercept `{:scroll, "main", op}` before `Pages.scroll/3` when `State.surface(state) == :shell and MainView.of(state) == :runs`, changing `runs_offset`.
- 3. Transcript filter for an opened entry | ui/projector/workspace/turns.ex, ui/scroll_metrics.ex
  In `Turns.view_runs/2` for a conversation destination: `{:run, id}` -> `[id]`; `:assistant` -> today's list kept to kind `:chat`; otherwise unchanged. Make `pending_run/2` return nil when an opened non-chat run is shown. Make `ScrollMetrics.order/3` return `[]` instead of the fallback when an entry is opened. Use `ScrollMetrics.order/3` in `select_mode`.
- 4. Draw All runs | ui/projector/frames.ex, ui/projector/workspace.ex
  New `Projector.Frames` builds each entry as rows of `{text, style}` segments, with border glyphs from `ApprovalCard.frame/1` and the background set on every span of a selected frame. Add a pure window function (heights, selected index, offset, height) that keeps the selected frame visible and allows a row offset inside a tall frame. In `Workspace.project/3` add a cond branch for `:runs` before the `view_order` branch, returning `[%Block.VirtualList{items: rows}]` with one RichText per row. Skip `mode_panel` in `head/3` for `:runs`.
- 5. Pinned monitor of an opened run | ui/projector/workspace.ex
  In `head/3`, when an entry is opened and there are two or more entries, append the bar/count/columns row, the note row and a rule row in place of `mode_panel`. `content_height/3` already subtracts the measured head, so paging and follow stay exact.
- 6. The run in view | ui/projector/support.ex
  In `Support.run/1`, for a conversation destination: opened run -> that run; `:assistant` -> the representative chat run; `:runs` -> the selected entry's run; otherwise the newest run as today. Review all 14 callers, in particular shell.ex:67 and :339, status.ex:166, composer.ex:124, panel/model.ex:37, reducer.ex:2123 and companion/view.ex:46.
- 7. Rows of an older opened run | ui/reducer/main_view.ex, ui/reducer.ex, ui/reducer/pages.ex, ui/projector/workspace/turns.ex
  On opening a non-assistant run call `Watch.open(state, :inspector, :run, id)` (newest 200 records of that run); on leaving call `Watch.close(state, :inspector)`. Let `Turns.order/1` add `order[:inspector]` ids not already listed. In `close_top_layer`, reopen the inspector watch for the opened run instead of closing it. Merge `transcript.items` in `merge_page/3` for two RunDetailSnapshots, and page slot `:inspector` when such a run is scrolled to its top.
- 8. Opened agent | ui/projector/overlay.ex, ui/reducer/overlay.ex
  Smallest first version: Enter on an agent in an opened swarm sends the existing `{:overlay_open, run, node}`, full screen, and Esc returns to the opened run. To stay in the main area, keep `state.overlay` as the data holder, add a placement value, make `Projector.Overlay.project/2` return nil for the main placement, and add a public function returning activity rows for a given width and height. Then decide `State.surface/1`, Ctrl-C and the composer for that placement.
- 9. Keys and Ctrl-G | ui/keymap/special.ex, ui/keymap/layers.ex, ui/keymap/bindings.ex
  With two or more entries, an empty draft and focus composer: `composer_line/3` returns `{:main_view, {:move, dir}}` in `:runs`; the `nil` branch of `run(:activate)` returns `{:main_view, :open}`; `run(:escape)` returns `{:main_view, :up}` in an opened entry before the interrupt; `back_action/1` in layers.ex returns `{:main_view, :up}` first. `Special.run(:runs_dashboard)` moves focus to the side list inside an opened run, else toggles the dashboard.
- 10. Panel visibility | ui/projector/panel.ex
  In `auto_shown?/1` also return true when `length(MainView.entries(state)) >= 2`, so the side list exists whenever All runs does.