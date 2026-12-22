# Stage 6: Tool calls: minimal, medium, verbose

`ui/` = `apps/swarm_code_cli/lib/swarm_code_cli/ui/`.

## 7.1 What each level shows

| Row in the transcript | minimal | medium | verbose |
| --- | --- | --- | --- |
| messages of the user, assistant and agents | yes | yes | yes |
| written, edited or deleted file | one row, no diff | one row, no diff | as today |
| running call | one row | one row | as today |
| failed, denied, stopped or interrupted call, exit code not 0 | one row | one row | as today |
| background command that still runs, or ended other than `exit 0` | one row | one row | as today |
| question the agent asked you (`ask_user`) | one row | one row | as today |
| call that waits for you | yes | yes | yes |
| error, shell row, approval notice, footer | yes | yes | yes |
| all other finished calls | nothing | one count row per message | one row each, as today |
| expanded output | on demand | on demand | on demand |

Count row (medium): `read 6 files · ran 2 commands · searched the code 3 times`. Build it from the
tool names in this order, counting different files, folders and sites once:

| Tool | Words |
| --- | --- |
| `read_file` | `read N file(s)` |
| `run_command` | `ran N command(s)` |
| `grep`, `find_files` | `searched the code once` / `N times` |
| `web_search`, MCP search | `searched the web once` / `N times` |
| `web_fetch` | `opened N page(s)` |
| `list_dir` | `listed N folder(s)` |
| `spawn_agent` | `started N agent(s)` |
| `git_*` | `checked git` |
| any other | `used N other tool(s)` |

A row that is shown on its own (failed, written, running) is not counted, and neither is a call that
verbose does not draw: a spawn whose agent has its own line or frame.

## 7.2 Where

Only inside `Turns.rows/4` (`ui/projector/workspace/turns.ex`), because heights are
`length(rows(...))`:

- `tool_shown?(item, state)`: verbose → true. Else true when any of these holds:
  - the status is running, waiting, failed, denied, `:stopped` or `:interrupted`, or the exit code is
    not 0;
  - `tool.background` is true and `exit_code` is nil, or `tool.background_state` is a string other than
    `"exit 0"`. Read it from `item.tool` in `tool_shown?/2` only: today's `background_state/1` looks at
    the item, where the field does not exist. Fixing that one changes the verbose rows, so it is a
    commit of its own, not part of this stage;
  - the name is `ask_user`;
  - it is a write: `added`, `removed` or `diff_ref` is set, or the name is `write_file`, `edit_file`,
    `edit_files`, `move_file`, `delete_file` or `integrate_agent`;
  - its group is expanded (below).
- Use it in `lead_rows(%{kind: :tool})`, in `worker_detail_rows/5` and in `drawn_work?/2`. The last
  one takes no state today: pass the level in, or an answer gets a stray blank row above it.
- medium: `context_for_items/3` adds `tool_groups: %{first_hidden_id => [items]}`; a group ends at an
  item that draws words. The count row is drawn on the group's **first** hidden item, so its height
  does not move while more calls arrive. Draw it before the `spawn_agent` clause of `lead_rows/4`,
  which returns no rows.
- `show_diffs` stays its own switch and matters only at verbose.
- Select mode steps over items without rows (`Pages.drawn/4`). When the level hides the selected
  item, move the selection to the nearest drawn one.
- Enter on a count row (select mode) shows today's rows for that group only. The expansion key is
  `"tools:" <> first_hidden_id`, not the item's own id, which would also unfold that tool's output. In
  `Keymap.content_activate/2`, **before** the `tool_row?` clause: when `Turns.count_row?(state,
  selected)`, return `result({:expand, "tools:" <> selected, true})`. Space, `h` and `l` use the same key
  on a count row.

`MarkdownRows` and `ScrollMetrics` need no change.

## 7.3 The setting

Registry entry in `apps/swarm_code_core/lib/swarm_code/settings/registry/terminal.ex`, right after
`terminal.show_diffs`:

```elixir
cli("terminal.tool_calls", :layout, "Tool calls",
  group: "transcript",
  description: "How much of the agents' tool calls the conversation shows.",
  storage: {:cli, "tool_calls"},
  type: :enum,
  choices: choices([{"minimal", "minimal"}, {"medium", "medium"}, {"verbose", "verbose"}]),
  default: "verbose",
  applies: :at_once,
  synonyms: ["tool calls", "tool rows", "logs", "quiet"],
  since: :c74,
  parity: "CLI /logs"
)
```

- `ui/init/preferences.ex`: `@keys`, a fixed string → atom map, type, `defaults/0`, `legacy/1`,
  `valid_value?/2`. Without them `Effect.validate!` raises on the first save.
- `ui/state.ex`: `tool_calls: :verbose`.
- `ui/reducer/terminal_prefs.ex`: read it like `wheel_lines`.
- `ui/settings/sections/layout.ex`: the page note, one line per level, and `/logs does the same.`

Notes on the settings page:

- minimal: `What agents say, the files they write, what they do right now, and why a run failed.`
- medium: `Minimal, plus one short count under each message.`
- verbose: `Every tool call on its own row, with its result and time.`

## 7.4 `/logs`

A client-only command like `/mouse`. Do **not** touch the core `commands.ex` (a frozen copy).

- `/logs minimal|medium|verbose` sets it; bare `/logs` goes to the next level; anything else:
  `Use /logs minimal, medium or verbose.`
- Notice: `Tool calls: minimal`.
- Files: `ui/keymap.ex` (`local_command/1`), `ui/action.ex`, `ui/reducer.ex` (the
  `[:diff, :theme, :mouse]` guard at 3705 and the transition), `ui/reducer/display.ex` (parse and
  set; set must write `state.tool_calls` itself), `ui/slash_palette.ex` (row after `diff`,
  description `Show fewer or more tool calls`), `ui/slash_args.ex` (three choices, current one
  marked), `ui/switcher.ex` (row `Tool calls: verbose`).
- `-p` and `--plain` do not know it, as with `/mouse`.

## 7.5 Tests and pinned numbers

- `c74_registry_test`: 181 → 182 entries, 141 → 142 scalar keys, 27 → 28 cli entries, the ordered
  layout list. Same numbers in this repository's `AGENTS.md`.
- `docs/settings.md`: from `apps/swarm_code_cli`, `mise exec -- mix swarm_code.settings --write`.
- `c74_keys_layout_startup_test`, `e26_terminal_settings_test`, `b3_arg_dropdown_test`,
  `slash_palette_test`, `pass73_keys_test` (the model for `/logs`).
- New: for each level the painted rows equal the heights; failed, denied, stopped, waiting and written
  rows, an answered question and a background command that still runs are visible at minimal; Enter on
  a count row opens the group and Enter on one of its rows still opens that tool's output; the count row's words; the count row stays put while calls arrive; an
  answer has no stray blank row above it; verbose is byte-for-byte today's transcript (existing
  goldens unchanged).
