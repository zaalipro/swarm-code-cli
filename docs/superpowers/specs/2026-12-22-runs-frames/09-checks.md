# Stage 8: checks before it counts as done

## 9.1 After every stage

1. The stage's new tests and the existing tests its file names: one app per call,
   `env -u MIX_QUIET mise exec -- mix test <file>`.
2. `mise exec -- mix format`, `mise exec -- mix compile --warnings-as-errors`.
3. With one entry nothing changed: `golden_scenes_test`, `three_run_scenario_test`,
   `representative_scenes_test`, `workspace_turns_test`, `pass73_transcript_test`. When a golden with
   several runs changes, look at the new text by eye before accepting it, and say so in the commit.

## 9.2 At the end

1. `mise exec -- mix precommit`: 0 failures, 0 warnings. No `_build/prod`, `MIX_QUIET` unset.
2. The PTY suites of `AGENTS.md`, one after another.
3. Generated docs, from the CLI app's folder:
   `(cd apps/swarm_code_cli && mise exec -- mix swarm_code.keymap --write)` and
   `(cd apps/swarm_code_cli && mise exec -- mix swarm_code.settings --write)`.
4. `AGENTS.md`: a short "Runs in frames" facts section (view field, entries, Esc and Ctrl-C rules,
   the new wire fields, the pinned counts) and the corrected Esc, Ctrl-C and Ctrl-G lines in "TUI
   facts". `README.md`: the keys table.

## 9.3 In a real terminal (GNU screen, as `AGENTS.md` describes)

With a scratch HOME, never the real database and never a real provider. The loopback model of the serve
smoke only ever answers `smoke-ok`, so first write `scripts/dev/fake_swarm_model.py`, an
OpenAI-compatible loopback server that answers by the last user message: a `spawn_agent` call, a
`run_command` call that needs approval, slow text (keeps a run live), or plain text. Then:

1. One message: the screen is today's; Esc stops the turn; Up brings the prompt back.
2. `/swarm …`: the view moves to All runs, the swarm is selected, in both places.
3. Up, Down, Enter, Esc, Ctrl-G, PgDn; resize to 120, 100 and 80 columns and back.
4. Ctrl-C with the assistant selected stops the assistant, not the swarm.
5. A message to the swarm shows in the opened swarm.
6. `/logs minimal`, `/logs medium`, `/logs verbose`; restart; the level is still there.
7. An approval opens over All runs, `y` answers it, the view stays.
8. Quit with live runs: the question names the right number.
9. The same with `TERM=xterm-256color` without truecolor, with `NO_COLOR=1`, and in ASCII mode: the
   selected run and the bar's states can still be told apart.

**The owner's own Ghostty** (needs the owner, a minute): the bar's glyph is one unbroken line, the
fill of the selected frame is visible on their background, the light moves smoothly.

## 9.4 Numbers to reach

Fixture: `UI.Fixtures.long_conversation/3` plus three live runs with 8 agents, 170x45.

| Measure | Limit |
| --- | --- |
| projection of All runs, median of 200 | 12 ms, and at most twice the chat view's |
| bytes per light step to the terminal | 3 KB |
| CPU of the TUI with three live runs, light on | at most 6 % of one core more than without |
| `tool_calls/2` on a copy of a real database, newest 200 runs | 25 ms the first time, 5 ms after |
| backend memory for the calls cache, 200 runs | 1 MB |
| `panel_ops/2` for a live run with 5,000 calls | at most 1.3 times the time before |

Record before and after in the outcome note. A number that is missed is reported, not hidden.

## 9.5 Release

Not part of this spec: version, install, push and publish happen only when the owner asks. When
asked to install: `scripts/install.sh`, then `rm -rf _build/prod`. The desktop app does not change.

## 9.6 Risks

| Risk | What limits it |
| --- | --- |
| A daily key means something else with two runs | one predicate (`MainView.keys?/1`), one table test for one entry, the footer names the keys |
| An older ncode attached to a newer `ncode serve` refuses the new keys | keys are left out when empty; `ncode update` refuses while a serve runs; body version stays 1 |
| The transcript of an opened run is short (200 records) | the first row says so, the agent view loads the rest |
| Many golden tests change at once | stage by stage; verbose stays the default |
| The light costs too much | measured, with a fallback to 500 ms or none |
