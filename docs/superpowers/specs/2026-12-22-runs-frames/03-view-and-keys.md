# Stage 3a: which view, which selection, which keys

`ui/` = `apps/swarm_code_cli/lib/swarm_code_cli/ui/`.

## 3.1 State

Add to `ui/state.ex`:

```elixir
# What the main area shows while the conversation has two or more entries.
main_view: :stream,        # :stream | :runs | {:entry, entry_key}
main_view_for: nil,        # conversation id that rule 1 of 3.3 last ran for
runs_cursor: nil,          # entry_key | :all | nil (nil = the first entry)
runs_offset: 0,            # first drawn row of All runs or of an opened swarm
agent_cursor: nil,         # agent id in an opened entry with agents
runs_side?: false,         # the side list has the arrows (Ctrl-G); read it only through side?/1
```

`entry_key`: `:assistant | {:run, run_id} | {:research, id}`.

None of them is saved. `State.surface/1` stays `:shell`, so approvals still open by themselves.

## 3.2 New module `ui/main_view.ex` (pure)

```elixir
entries(state)  :: [entry]     # [] unless destination is {:conversation, id}
many?(state)    :: boolean()   # length(entries) >= 2
key_of(state, run_id) :: entry_key | nil
of(state)       :: :stream | :runs | {:entry, key}
side?(state)    :: boolean()
selected(state) :: entry | nil # the cursor's entry; nil or :all → the first
opened(state)   :: entry | nil # the entry of {:entry, key}
current(state)  :: entry | nil
agents(state, entry) :: [view] # Panel.Model.agents/2 of the entry's run without the lead
parts(state, entry)  :: [%{state: part_state, role: atom()}]
count(state, entry)  :: binary()
```

`Panel.Model.view/7` has no `changes_stat`, `calls`, `calls_at`, `said` or `started_at` today. Copy all
five from the agent summary (`Map.get/3` with the defaults nil, `""`, nil, nil, nil): `agents/2`,
`parts/2`, `Lane.calls_window/4` and the projectors read them from the view.

`side?/1`: `runs_side?` is true, `of/1` is `{:entry, _}` **and** the side panel is drawn (its mode is
not `:hidden` and the layout has an inspector rect). So hiding the panel or a narrow terminal never
leaves an invisible cursor.

**No loop.** `Support.run/1` (3.7) now asks `current/1`, which asks `side?/1`, which asks for the
panel's mode, and in `:auto` (the launch default) that asks `Support.run/1` again. Therefore, already in
this stage, `Panel.auto_shown?/1` starts with `MainView.many?(state) or`, **before** it calls
`Model.runs/1`. `entries/1`, `many?/1` and `of/1` never call `Support.run/1`, `Panel` or `Layout`.

`current/1` is what every key, the side panel, the title and a message refer to:

| View | `current/1` |
| --- | --- |
| `:runs` | `selected/1` |
| `{:entry, _}` | the opened entry |
| `{:entry, _}` with `side?/1` | the cursor's entry; on `:all`: the opened entry |
| `:stream` | the only entry, or nil |

### Entries

Input: `read_model.runs` with this `conversation_id`, without `:superseded`, ordered by
`{created_sequence, id}`. Do not use `Panel.Model.runs/1`: it drops ended runs and mixes conversations.

1. **Author runs**: `kind == :chat` and `title` starts with `"/create-workflow"`. Each one is an
   entry `{:run, author.id}` of kind `:workflow`. It takes every `:workflow` run whose
   `parent_run_id` is the author's id. Its request is the author's `request || title` without the
   command word.
2. **Assistant**: all other `:chat` runs and all `:consensus` runs together, key `:assistant`. Its run
   is the newest live one by `{created_sequence, id}`, else the newest. (A consensus run is always a
   chat turn that judges checked: `chat_run_attrs` in `engine.ex` is the only writer of the flag.)
3. **Goals**: consecutive `:goal` runs with the same `request || title` are one entry, key
   `{:run, first.id}`; its run is the newest.
4. Every other run is its own entry `{:run, id}`. `:ultra` counts as kind `:swarm`, role
   `:run_ultra`, name `Ultra`; a `:research` run row as kind `:research`.
5. Stage 7 adds `{:research, id}` (8.2).

Entry fields: `key, kind, role, mark, name, run, runs, state, request, started_at, finished_at`.
`run` is nil for a `{:research, id}` entry: no caller may read `entry.run.id` without a check.

- `kind`: `:assistant :swarm :workflow :goal :research`.
- `role`: `:run_assistant :run_swarm :run_ultra :run_workflow :run_goal`, and `:run_research_frame`
  (02, 2.2). `mark`: `Panel.Draw.mark/2`.
- `name`: `Assistant`, `Swarm`, `Ultra`, `Workflow`, `Goal`, `Research`. When two or more entries have
  the same name, add their number in start order: `Swarm 1`, `Swarm 2`.
- `run` of a workflow entry: the newest workflow run, else the author.
- `request`: `run.request || run.title`, one line, without a leading `/swarm ` or `/goal `. For the
  assistant it is the representative run's request.
- `started_at`: the first run's; for the assistant, the representative run's.

`state` of an entry, from its run (the author's too while there is no workflow run):

| Entry state | Run state | Word | Role |
| --- | --- | --- | --- |
| `:needs_you` | `:waiting_question`, `:waiting_approval`, or `needs_you != []` | `! needs you` | `:warning` |
| `:working` | `:queued :running :streaming :retrying` | `working` (`retrying` when so) | the kind role |
| `:paused` | `:paused` | `paused` | `:text_muted` |
| `:failed` | `:failed`, or a `:workflow` with `all_failed` | `✗ failed` | `:error` |
| `:stopped` | `:stopped` and any other ended state | `stopped` | `:text_muted` |
| `:done` | `:done` | `✓ done` | `:success` |

Use the glyph tokens `done` and `failed`, not literals.

**Order**: Assistant; then entries that need you, work or are paused, by start; then ended ones,
newest end first. The cursor is a key, so a run that ends moves without losing the selection.

### `of/1`

- fewer than two entries, or another destination → `:stream`
- `main_view == :stream` with many entries → `{:entry, :assistant}` when the assistant entry exists,
  else `:runs`
- `{:entry, key}` whose key is gone, or `{:entry, {:research, _}}` → `:runs`
- else `main_view`

So with many entries the chat is always the opened Assistant. With one entry this function always
answers `:stream` and nothing below applies.

### `parts/2` and `count/2`

| Entry | Parts | Count |
| --- | --- | --- |
| Assistant with a plan | one per plan item: `:done` → ended, `:in_progress` → live (waiting when the entry needs you or is paused; ended runs: none), `:pending` → none | `step 2 of 5` = first in-progress item, else done + 1, at most the length; all done: `5 of 5 done` |
| Assistant, judged turn (`run.consensus`, `rounds` above 1) without a plan | one per round: before the current → ended, the current → live, after → none | `round 1 of 3` |
| Assistant without either | one part: live, waiting, ended or fail | `no plan` while live, else empty |
| Swarm | one per agent (without the lead), in start order | `2 of 4 ended`; no agent yet: one live part, `splitting` |
| Workflow being written | one live part | `being written` |
| Workflow with phases | one per phase: running → live, waiting/paused → waiting, done → ended, failed → fail, queued or `agent_count == 0` → none | `2 of 4 phases` = phases that ended or failed and had agents |
| Goal with `goal_iterations` | one per turn: before the current → ended, the current → live, after → none | `turn 2 of 5` |
| Goal without a limit | as the assistant | `turn 2` |

An agent's part: working or thinking → live; needs you, waiting or paused → waiting; not started →
none; `:failed`, `:stopped`, `:turn_limit` → fail; done → ended, or **warn** when
`agent.changes_stat == ""` (not nil). Never use `files_changed == 0` for yellow.

Counts are at most 13 cells; longer ones drop the last word.

## 3.3 When the main area changes by itself

New `ui/reducer/main_view.ex`. One function `after_update(before, next, action, effects)`, called in
`update/2` after `home_closed_interactions/3` and before `stamp_notice/2`, does rule 1, the notice and
the inspector watch (04, 4.6).

1. **A conversation opens.** When `destination` is `{:conversation, id}`, the workspace watch is
   `:ready`, `snapshots.workspace.conversation_id == id` and `main_view_for != id`: set
   `main_view_for: id`, and `main_view: :runs` if `many?` and an entry other than the assistant and
   research is `:working`, `:needs_you` or `:paused`, else `:stream`. This also covers the launch,
   which does not go through `navigate/3`. A resync changes nothing, because the id is the same.
2. **A run the user started appears.** `Reducer.MainView.started(state, run_id)`: when `many?` and the
   run's entry is neither `:assistant` nor the opened one, set `main_view: :runs` and `runs_cursor:`
   its key. Call it in **two** places of `ui/reducer.ex`, because the run usually arrives before the
   answer to the send:
   - `note_sent_turn/3`, in the branch where the run is already in `read_model.runs`;
   - `track_sent_turn/2`, in the branch that clears `sent_turn` because the run has appeared.

   The same for an accepted `{:retry_run, _, _}` and an accepted
   `{:feature_command, :workflows, :start | :resume, _, _}` (the Workflows page): the outcome's first
   identifier is the run. In the read model already → `started/2`; else set
   `sent_turn: {conversation, run_id}` and `track_sent_turn/2` does it.

After a send the view follows the message (06, 6.4). Nothing else moves it.

**Notice.** Only for a `:data` delta of kind `:run_update`, of the shell **or** the workspace watch (the
service sends it to both, in either order): a run of the conversation on screen that was not in the
previous `read_model.runs`, whose `parent_run_id` is not nil, that is not an author's own workflow and
whose entry is not the opened one → `<name> started. Esc shows all runs.`, once. In `:runs`:
`<name> started.` A snapshot or a resync shows no notice.

**Going to another conversation and back.** `navigate/3` with `save? == true` resets the six fields
of 3.1 to their defaults. Add them to the `Map.take` list of `navigate/3` **and** to the restore list
of `:back`; both, or `:back` crashes on `Map.fetch!`. After the restore, `:back` sets `main_view_for`
to the restored conversation's id (nil for another destination), so rule 1 does not overwrite the
view it just restored.

## 3.4 Actions

Add `{:main_view, op}` to `ui/action.ex` (type and `validate/1`, ids through `Intent.valid_id?/1`)
and one clause in the reducer that calls `ui/reducer/main_view.ex`:

| op | Effect |
| --- | --- |
| `{:move, :up \| :down}` | moves the cursor by one and stops at the ends: in `:runs` and in the side list over entries (the side list has `All runs` as its first row, cursor `:all`), in an opened entry with agents over agents. Then `keep_visible/1` (04, 4.3) |
| `:open` | `:runs` → `{:entry, cursor}`; side list → the same, or `:runs` for `:all`; opened entry with agents → `{:overlay_open, run_id, agent_id}`; a research → `{:open_layer, {:library, :research}}` |
| `{:open, key}` | opens that entry; for a `{:research, _}` key `{:open_layer, {:library, :research}}`, and `main_view` stays |
| `:back` | side list → leaves it; opened entry → `:runs` with the cursor on it; `:runs` → nothing |
| `:side` | an opened entry → `runs_side?: true`, cursor on the opened entry; again → off |

Opening an entry sets `scrolls.main` to `Scroll.new()`, `runs_offset: 0`, `agent_cursor: nil`,
`runs_side?: false`, `last_escape_at: nil`, and `focus: "composer"` when it was `"main"`. `:back` also
sets `last_escape_at: nil`, or two quick Esc presses would open the rewind list.

Old routes to a run must land here, not in the old view that cannot send:

- `{:navigate, {:run, id}}` (palette, dashboard, Alt-1..4): run `close_switcher(state)` first, as
  today. When `many?` and `id` belongs to an entry of the conversation on screen, do `{:open, key}`.
  A run of another conversation, or `destination == :activity`: today's run view.
- `{:hint, {:key, _}}` with a `{:run, id}` target: when `many?` and the run belongs to an entry, do
  `{:open, key}` instead of `reveal_run/2`, which only moves the transcript.
- `{:run_tab, n}` when `many?`: opens `Enum.at(entries, n - 1)`. `{:run_tab, :next | :previous}`: the
  entry after or before `current/1`, wrapping around and skipping research entries (g-t would stop at
  the first one). With one entry both stay as today.

**Select mode** (Ctrl-T) needs a transcript on screen. In `:runs` and when `agents_body?/1`,
`:select_mode` leaves the focus alone and sets a notice: `Open a run to select its rows.` in `:runs`,
`Enter on an agent shows its rows.` in an opened entry with agents.

## 3.5 Keys

Keep the `:composer` context. `ui/keymap/special.ex` already decides by state there, so the binding
table gets only two new rows. Two predicates in `ui/main_view.ex`:

```elixir
def keys?(state) do
  State.surface(state) == :shell and state.focus == "composer" and many?(state) and
    Keymap.draft_text(state) == ""
end

# :runs, the side list, or an opened entry with agents
def choosing?(state)
```

| Key | Where | When | Answer |
| --- | --- | --- | --- |
| Up, Down | `composer_line/3`, before the history clause and after the slash and path lists | `keys?` and `choosing?` | `{:main_view, {:move, dir}}` |
| Enter | `run(:activate, focus "composer")`, in the `nil ->` branch, first | `keys?` and `choosing?` | `{:main_view, :open}` |
| Esc | the reducer, below | `many?`, draft or not | |
| Ctrl-G | `run(:runs_dashboard)`, first | surface `:shell`, `of/1` is `{:entry, _}` | `{:main_view, :side}` when the side panel is drawn, else `{:main_view, :back}` |
| Alt-Left | `Keymap.Layers.back_action/1`, first | an opened entry or the side list, empty draft | `{:main_view, :back}` |
| Left, Right | new rows `:agent_previous`, `:agent_next`, context `:overlay` | the agent view's own input is empty, else `:ignore` | `{:overlay, {:step, :previous}}`, `{:overlay, {:step, :next}}` |

An opened entry **without** agents (the assistant, a goal) leaves Up and Down as today: Up walks the
prompt history there.

**Vim.** In NORMAL, `j` and `k` on an empty draft with `keys?` and `choosing?` choose a run
(`Vim.motion/2` answers `{:main_view, {:move, dir}}`). From INSERT, Up and Down do. Ctrl-G works in
every mode. Do not name Ctrl-R anywhere as the way to a run: in the composer it searches old prompts
and in NORMAL it is redo.

**Bursts.** With wheel reports off, a wheel notch and a held arrow reach the app as one
`{:scroll, direction, count}` event. In `:runs` and in an opened entry with agents it scrolls
`runs_offset` and leaves the cursor alone. The next single arrow brings the cursor back into view.

### Esc, exactly

Do not change `Special` or `Vim` for Esc: both already answer `{:interrupt, :escape}`. In
`transition(state, {:interrupt, :escape})` add one branch **after** `shell_running?(state)`:
`MainView.many?(state) -> Reducer.MainView.escape(state)`. The result:

1. Everything above the composer keeps its Esc (hint letters, cards, lists, dialogs, select mode).
2. A running `!cmd` is stopped first, as today.
3. An opened entry or the side list: `:back`, nothing is stopped.
4. `:runs`: the selected run is live → the notice `Ctrl-C stops <name>.` and nothing else; another
   run is live → nothing; no run is live → the `Rewind.escape/1` branch of today (Esc Esc opens the
   rewind list).
5. One entry: exactly today's behaviour.

### Ctrl-C, exactly

Only the choice of the turn changes in `transition(state, {:interrupt, :ctrl_c})`. Replace
`Keymap.live_turn(state, @live_states)` by `MainView.stop_target(state)`:

- one entry: `Keymap.live_turn/2` as today;
- many: the live run of `current(state)` that is not in `stops_asked` (an entry with several runs:
  its newest live one), else nil. A research has none.

Closing layers, clearing the draft, the unseen send and the quit stay as they are. After a stop show
`Stopping <name>.`

`Composer.esc_action/1` gets `:back` (footer word `back`) for case 3 and `:none` for case 4.

## 3.6 Footer

`Status.composer_hints/1`, only when `many?` and the draft is empty, strongest first:

- All runs: `↑↓ choose run · Enter open · Ctrl-C stop <name>` (the last one only when it is live)
- opened, with agents: `↑↓ choose agent · Enter open · Esc back · Ctrl-G runs · Ctrl-C stop`
- opened, without agents: `Esc back · Ctrl-G runs · Ctrl-C stop`
- side list: `↑↓ choose run · Enter open · Esc close list`

With a draft: `Enter send to <name>` instead of `Enter send` (stage 5).

## 3.7 `Support.run/1`

It means "the run on screen" for 14 callers (title, status line, panel, companion). For a
conversation destination with many entries it returns the run of `current(state)`, and nil for a
research, so Stop, Pause and Retry never act on a run that is not selected; the strip, the panel and
the palette fall back to the conversation's newest run (`Panel.Model.in_chat/1`). With one entry it
stays the newest run. Check each caller once and say in the commit message what each now shows.

## 3.8 Tests

New `test/swarm_code_cli/ui/main_view_test.exs`:

- entries: chat turns, judged turns and compactions fold into one; three judged turns alone are one
  entry; author and workflow fold into one; a workflow the user started alone is its own; goal turns
  fold; `:ultra` and `:research` run rows get a kind, a role and a name; numbers appear only with two
  of a name; order; a run of another conversation never appears;
- `of/1`: one entry, gone key, no assistant; `side?/1` with the panel hidden and at 100 columns;
- yellow only for `changes_stat == ""`, not for nil with 0 files, through `parts/2` from an agent
  summary.

New `test/swarm_code_cli/ui/main_view_keys_test.exs`:

- **one entry: every key of the table gives today's action** (loop over the table);
- choose, open, back, side list, Alt-Left; Esc never yields a stop with many entries, and stops a
  running `!cmd` first;
- Ctrl-C stops the selected run and arms the quit when that run has ended;
- opening a conversation with a live swarm shows All runs, also at launch; `:back` restores the
  opened entry; a resync does not move the view; a swarm started by the assistant does not move it
  and shows the notice once, with the shell's delta first and with the workspace's first;
- `panel_mode: :auto`, an opened entry, Ctrl-G: `update/2` returns and `side?/1` is true;
- a workflow started from its page and a retried swarm move the view to All runs;
- Alt-2 on a research opens the Deep Research page and leaves the view alone;
- `/swarm` typed by the user moves it in **both** orders: outcome first and run delta first (pattern:
  `pass71_send_race_test.exs`);
- the run palette, a hint digit and Alt-2 open the entry, and Enter with text there still sends;
- Ctrl-T in All runs and in an opened swarm keeps the focus in the composer.

Existing tests to adapt: `reducer_navigation_test`, `keymap_test` (77-107), `composer_first_test`,
`pass73_composer_test`, `status_hints_test`, `pass73_hints_test`, `bindings_test` (the new declining
pairs), `current_run_test`. A test that has two runs only as decoration should keep one entry (set
`parent_run_id` or `kind`), not lose its assertion.
