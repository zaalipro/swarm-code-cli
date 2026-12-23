# Runs in frames: build spec

Status: design picked by the owner on 2026-12-22 ("Frames"). Checked against the code in two
rounds; the findings are worked in. Approved and built the same day on the branch
`feature/runs-in-frames`. Written against commit `46b009d5`.

## The problem

After one message, one `/swarm` and one `/create-workflow` in the same conversation, the screen
mixes three runs into one stream. You cannot see which run is which, which one is selected, or how
far each one is. Tool calls hide the few messages that matter.

## What the owner gets

1. **All runs.** When a conversation has more than the assistant's chat, the main area can show
   every run in its own rounded frame, in the colour of its kind.
2. **One clear selection.** The selected frame is bright and filled, has a thick left edge and says
   `Enter open`. The other frames are dim. The side panel shows the same runs in the same order with
   the same selection.
3. **A progress monitor per run.** A bar with one piece per plan step, agent or phase, a count, and
   small columns with the tool calls of the last 5 minutes on one shared clock.
4. **Keyboard.** Up and Down choose a run, Enter opens it, Esc goes back, Ctrl-G jumps to the side
   list from inside a run.
5. **Send where you look.** A message goes to the selected or opened run. The input line names it.
6. **Tool calls: minimal, medium or verbose**, in Settings and as `/logs`.
7. **With only the assistant, nothing changes.** Its stream stays the main screen, and every key
   keeps its meaning.

Main area, 122 cells wide (made-up data; `▒` yellow, `x` red, `░` half bright, `·` dark):

```
╭─ ✳ Assistant  review the checkout code ────────────────────────────────────────────────────────────── working  5m 19s ─╮
│ ░░░░████░░░░░ ············· ············· ············· ·············  step 1 of 5    ▃▄▅▃▂▆▇▅▃▂▄▅▃▂▁▃▅▆▄▃▂▄▅▃▂▃▄▅▃▂▄▃ │
│ ● running a command                                                                              Read the domain layer │
│ 11:46  I will start with the payment module.                                                                           │
│ 11:47  The retry path looks wrong, I am checking it.                                                                   │
╰────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╯

╭─ ⋔ Swarm  compare three queue libraries ───────────────────────────────────────────────────────────── working  4m 06s ─╮
▌ ▒▒▒▒▒▒▒▒▒▒▒▒▒▒▒▒▒▒▒▒▒▒▒ ██████████████████████ ░░░░░░░███████░░░░░░░░  2 of 3 ended           ▃▂▄▅▃▂▁▃▅▆▄▃▂▄▅▃▂▃▄▅▃▂▄▃ │
▌ ● Lead waits for 1 agent                                                                                               │
▌ ! Oban report            ended, changed no files                                                      ▆▂▂▃▂▂▁   2m 41s │
▌                          Now I will write the report.                                                                  │
▌ ✓ Broadway report        finished                                                                    ▅▂▃▂▂▃▂▁   3m 02s │
▌                          wrote docs/broadway.md                                                                        │
▌ ● Exq report             searching the web                                                         ▅▂▂▃▂▂▃▂▂▃   3m 38s │
▌                          Two of the four benchmarks are too old to use.                                                │
╰─────────────────────────────────────────────────────────────────────────────────────────────────────────── Enter open ─╯

╭─ ◫ Workflow  find outdated packages ──────────────────────────────────────────────────────────────── ✗ failed  2m 05s ─╮
│ xxxxxxxxxxxxxxxxx xxxxxxxxxxxxxxxxx ················ xxxxxxxxxxxxxxxx  3 of 4 phases          ▃▂▁▃▅▆▄▃                 │
│ ✗ Baseline        ✗ Hunt           · Verify         ✗ Report                                                           │
│ All 8 agents stopped on the same error: unknown provider for model x/y                                                 │
│ Check Workflow model in Settings (F2), then run /outdated-packages again.                                              │
╰────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╯
```

Side panel, 46 cells wide:

```
 2 working · 1 failed
 All runs                                open

╭─ ✳ Assistant ──────────── working  5m 19s ─╮
│ review the checkout code          ▃▄▅▃▂▆▇▅ │
│ ░██░░ ····· ····· ····· ·····  step 1 of 5 │
│ ● running a command                        │
╰────────────────────────────────────────────╯
╭─ ⋔ Swarm ──────────────── working  4m 06s ─╮
▌ compare three queue libraries     ▃▂▄▅▃▂▁▃ │
▌ ▒▒▒▒▒▒▒▒▒ █████████ ░░███░░░  2 of 3 ended │
▌ ● 1 working · 1 changed no files           │
▌ ! Oban report                  ▆▂▂  2m 41s │
▌ ✓ Broadway report             ▅▂▃▂  3m 02s │
▌ ● Exq report                 ▅▂▂▃▂  3m 38s │
╰────────────────────────────────────────────╯
╭─ ◫ Workflow ──────────── ✗ failed  2m 05s ─╮
│ find outdated packages               ▃▂▂   │
│ xxxxxx xxxxxx ······ xxxxxx  3 of 4 phases │
│ all 8 agents failed                        │
╰────────────────────────────────────────────╯
```

## Keys that change (only while a conversation has two or more runs)

| Key | Today | New |
| --- | --- | --- |
| Up, Down on an empty input | Up brings back the last prompt | choose a run (or an agent in an opened swarm). In the opened Assistant Up still brings back the last prompt, and Ctrl-R finds old ones everywhere |
| Enter on an empty input | nothing | opens the selected run or agent |
| Esc | stops the running turn | goes back one level and stops nothing |
| Ctrl-C | stops the newest live run | stops the selected or opened run; when that one has ended, it arms the quit as today |
| Ctrl-G inside an opened run | opens the Runs dashboard | moves to the side list. Everywhere else it opens the dashboard as today |
| Alt-1..4 | open a run tab | open the run at that place of the side list; the tabs are gone |
| Ctrl-T (select rows) in All runs or an opened swarm | selects in the chat | only a hint: open a run or an agent first |

## Decisions

| # | Decision | Why |
| --- | --- | --- |
| D1 | The view is a new state field, not a new destination. `destination` stays `{:conversation, id}` | a `{:run, id}` destination cannot send messages and drops the other runs' data |
| D2 | The main area switches to All runs by itself only twice: when you open a conversation where another run is live, and when a run **you** started appears (typed, from the Workflows page, or a retry). It never switches while you read | a jump you did not ask for loses your place. A swarm the assistant starts appears in the side panel only |
| D3 | All chat turns, `/btw` answers, compactions and turns checked by judges (consensus) are one entry, `Assistant` | each message is its own run inside ncode; you see one assistant |
| D4 | A `/create-workflow` author turn and the workflow it starts are one entry, `Workflow` | they are one piece of work |
| D5 | Two runs of the same kind get numbers, oldest first: `Swarm 1`, `Swarm 2` | the colour shows the kind, so the name must tell them apart |
| D6 | No percentage | nobody knows how long an agent still needs. The bar shows only counted facts |
| D7 | Yellow means "had its own copy of the project and changed no files" (`changes_stat == ""`) | this is a real fact. A reviewer agent without its own copy never turns yellow |
| D8 | A finished workflow phase whose agents all failed is failed; a finished workflow whose agents all failed reads failed | today both show a green tick |
| D9 | The bar never carries state by colour alone: in 16 colours, monochrome or ASCII the pieces use different characters | otherwise the bar is unreadable there |
| D10 | The moving light runs 4 times a second, only while a run works, the terminal has focus and motion is allowed. Off over SSH by default | a repaint costs CPU and bytes |
| D11 | `Tool calls` starts at `verbose`, as today. The owner sets `minimal` once and it stays | no surprise for other users, and no test churn hidden in this change |
| D12 | An opened agent uses the full-screen agent view that exists today, plus Left and Right for its neighbours. Esc returns to the opened run | it already shows everything about one agent. This differs from the mockup, where the side panel stayed visible |
| D13 | A Research frame opens the Deep Research page. It is listed when you started it from this conversation in this session, or when the conversation has two or more other runs | a research runs in a hidden conversation of its own, so there is no transcript to open here; one from another chat must not change your keys |
| D14 | Mouse clicks on frames are out of scope | ncode does not route clicks today |

## Build order

One stage at a time, each one committed on its own branch and green before the next. Stages 1 and 2
change nothing on screen.

| Stage | File | Result you can see |
| --- | --- | --- |
| 1 | [01-service.md](01-service.md) | nothing yet: the service sends tool-call counts, last words, the request and failed phases |
| 2 | [02-drawing.md](02-drawing.md) | nothing yet: colours, glyphs and the frame, bar and columns |
| 3 | [03-view-and-keys.md](03-view-and-keys.md) + [04-main-area.md](04-main-area.md) | All runs, opening a run, the new keys |
| 4 | [05-side-panel.md](05-side-panel.md) | the side list in frames |
| 5 | [06-sending.md](06-sending.md) | messages go to the selected run |
| 6 | [07-tool-calls.md](07-tool-calls.md) | the setting and `/logs` |
| 7 | [08-motion-research.md](08-motion-research.md) | the moving light, then the Research frame |
| 8 | [09-checks.md](09-checks.md) | full gate, real-terminal check, docs, install |

`facts/` holds the code survey this spec was written from (four files, with line numbers).

## Rules for the implementer

- This repository is public. Tests, docs and commits use made-up data only, never text from a real
  session or a real project name.
- All service changes are in CLI-local files. Nothing under `apps/swarm_code_daemon/lib/swarm_code/domain/`,
  no migration, no provenance change.
- Run one build or test at a time on this laptop.
- Reducer and projector stay pure. Clocks come from `state.now`.
- Every glyph goes through `Panel.Glyph` or `Support.glyph/2`; every width through `Width.cells/2`.

## Assumptions

Verified by reading the code or the data:

- The main area is 123 cells wide at 170 columns, 93 at 140, 73 at 120; the panel is 46.
- Agents with their own copy that changed nothing have `changes_stat == ""`; agents without a copy have nil.
- `▁`-`█`, `╭ ╮ ╰ ╯ ─ │ ▌` are one cell under the narrow policy and two under the wide one; U+1FB0B, `▰` and `▱` are one under both.
- A swarm's lead reads a message only after all the agents it is waiting for have ended.
- Only chat turns are ever marked as consensus runs, so they belong to the Assistant.
- The service gives every plain message to the newest live chat run, a workflow's author and a goal turn included.
- Starting a research answers its id; nothing in the database says from which chat it was started.
- In the owner's database 42 conversations have one entry, 4 have two and 2 have three, so long lists are rare.

Guessed, to be checked in stage 8:

- How U+1FB0B and the tints look in the owner's Ghostty (seen only in a browser mockup).
- The cost of 4 frames a second (about 5 ms per projection at 160x50 was measured earlier for the chat view, not for All runs).
- The cost of the new tool-call query on the real database (7 ms for 5,000 calls in a test database).
