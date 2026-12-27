# ncode CLI

ncode (formerly SwarmCode) is a local-first coding harness for the terminal: a
full-screen TUI, a line presenter for pipes and CI, and one-shot `-p` runs, over
the same conversations database as the ncode desktop app. The command is `ncode`;
`swarmcode` still works as a deprecated alias. Internal names are unchanged: the
Elixir modules (`SwarmCode.*`, `SwarmCodeCLI.*`), the OTP apps and the release
(`swarm_code_*`), the data folder `~/Library/Application Support/SwarmCode` with
`swarm_code.db`, the logs in `~/Library/Logs/SwarmCode`, and `.swarm_code/` in
your projects.

## Install

```sh
curl -fsSL https://code.llmotions.com/install.sh | sh
```

The hosted installer supports Linux x86_64 and arm64 (glibc 2.35+) and Apple silicon
on macOS 15 or later. The Mac build is not signed by Apple. The installer downloads
the release for your platform from code.llmotions.com, checks its
SHA-256 and installs the `ncode` command. Bring your own model provider: an
Anthropic key or any OpenAI-compatible endpoint, added with
`ncode settings providers` or exported as `NCODE_MODEL`, `NCODE_BASE_URL` and
`NCODE_API_KEY` for the first run (the older `SWARM_*` names still work). Then run
`ncode` in a project directory. To build from this checkout instead, see
[Build from source](#build-from-source-contributors).

## Development

This repository contains a runnable terminal client connected to real
OpenAI-compatible/Anthropic providers, six coding tools, approvals, run controls,
and a local Unix-socket service. The saved development launcher uses guarded
canonical storage and resumes conversations across restart. Terminal feature forms
cover workflows, scheduled tasks, settings, and deep research. Advanced-mode
acceptance coverage is still being expanded; the packaged release launcher is
available for the verified TUI path.
The live launcher uses in-memory history. Deterministic demos and a passive
preview gallery are also available.

The saved session uses the providers and models of the shared ncode database, exactly
like the desktop app: the conversation's own choice, then the default in Settings.
Environment variables never add provider rows or change a conversation's model.
Only when the database has no usable provider at all does the first launch create
one from `SWARM_MODEL`, `SWARM_BASE_URL` and `SWARM_API_KEY`, and it says so. Start
a saved development session from this checkout (the development launchers load
`~/.secrets` automatically when no provider key is exported):

```sh
scripts/dev/check_terminal_port.sh
export SWARM_PROJECT_ROOT=/absolute/path/to/your/project
export SWARM_MODEL=your-model-id
export SWARM_BASE_URL=https://api.openai.com/v1
# OPENAI_API_KEY supplies authentication by default.
scripts/dev/run_saved_session.sh
```

You may keep the same exports in `~/.secrets`; the launcher preserves values
already exported in the calling shell, and loads only the `SWARM_*`, `NCODE_*`,
`OPENAI_*` and `ANTHROPIC_*` families from the file (never its
other secrets); inside the file an `NCODE_*` name wins over its `SWARM_*` twin.
The saved, live, and plain development launchers share this behavior. Set
`SWARM_ENV_FILE=/path/to/provider.env` to use another shell environment file.
An exported provider key, including an explicitly empty key for local servers,
skips automatic loading.

To start an unsaved development session using the same provider settings:

```sh
export SWARM_PROJECT_ROOT=/absolute/path/to/your/project
export SWARM_MODEL=your-model-id
export SWARM_BASE_URL=https://api.openai.com/v1
scripts/dev/run_live_session.sh
```

For pipes, CI, SSH sessions, or terminals where the full-screen renderer is not
available, use the persisted plain presenter:

```sh
printf 'send -- inspect this project\ndetach\n' | scripts/dev/run_plain_session.sh
```

It accepts one command per line (`send --`, `queue --`, `answer`, `pause`,
`continue`, `stop`, `retry`, `inspect`, `detail`, `back`, and `detach`). Slash
commands are sent with `send -- /command ...`. Add `--ndjson` for one JSON
object per output record:

```sh
scripts/dev/run_plain_session.sh --ndjson < commands.txt
```

`run_saved_session.sh` opens Home over the latest conversation for the selected
project (Esc continues it) and keeps transcripts across detach/restart. Set
`SWARM_CONVERSATION=new` for a new conversation, `latest` to resume without Home,
or an existing conversation UUID. The launcher
creates or migrates the database through guarded startup and refuses an active
desktop or incompatible database. On macOS, quit the desktop before starting
saved mode and exit the CLI before reopening the desktop; they share storage.

Conversation sessions open with the composer ready for typing, and the keys
stay with the composer (the full table is `docs/keybindings.md`, Ctrl-/ or F1 in the
TUI):

| Key | In the composer |
| --- | --- |
| letters | always type |
| Enter | send; pressed while the conversation loads, it sends once it has loaded (unless the draft changed). While this conversation's chat turn runs, a message goes to that turn (marked "→ to the running turn") or waits behind it ("queued"); a `/swarm`, `/plan`, `/consensus` or workflow starts at once beside it. On the `/` list Enter takes the highlighted command like Tab: one without an argument runs (`/com` Enter runs `/compact`), one that needs text waits after `/<name> ` (`/consens` Enter) |
| Ctrl-S | a message that names a *workflow* (the word is highlighted, outside backticks) goes as `/create-workflow <text>`; Ctrl-S sends that one as a plain message |
| Ctrl-J, Shift-Enter | new line |
| Ctrl-/ (the `?` key; Ctrl-? works too) | the keys window: the keys that work where you are. Typing searches it, Enter changes the chosen key (press the new one; a key another action has is offered as a swap or taken), Ctrl-R resets it, Esc closes. Saved in `cli.json`; Settings › Key bindings lists the keys of every place |
| Ctrl-Y | the next run mode of the assistant: Build → Plan → Ultra → Consensus. The mode stands in the status line and, with several runs, beside the assistant's name. Shift-Tab still changes how much may run unasked |
| Ctrl-O | the next log level: minimal, medium, verbose (as `/logs`) |
| Ctrl-X | edit the draft in `$VISUAL` / `$EDITOR` (else `vi`) |
| Esc | stop the turn that is streaming (or was just sent); close the top dialog or list first. With several runs it goes back to All runs and never stops one (see below) |
| Ctrl-C | close a dialog, else clear the draft (Ctrl-Z brings it back), else stop the turn (also the one Enter has just sent); a press that did one of these never quits. With nothing left to do, twice in 1.5 s quits (it asks when runs are live; attached to ncode serve it asks only about unsent work) |
| Tab | complete a `/command` or an `@path`; while a turn runs, queue the draft |
| Up / Down on an empty draft | walk the prompts sent in this conversation; in All runs choose a run, in an opened swarm or workflow choose an agent |
| PgUp / PgDn, Ctrl-U / Ctrl-D (empty draft) | scroll the transcript |
| Ctrl-T | select mode: `j`/`k` move, Enter opens, `y` copies, Esc or Ctrl-T back |
| Ctrl-P | palette: conversations, runs, features, the model |
| Ctrl-N | the next approval or question waiting |
| Ctrl-G | with several runs, inside an opened one: move in the side panel's list of runs (Enter opens, Esc closes the list; without a side panel: back to All runs). Otherwise the runs dashboard |
| Ctrl-F (or Ctrl-Space) | hint mode: a badge before every agent in the side panel; its letter opens that agent's overlay, a digit shows a run (`0` all runs), Ctrl-F again is Ctrl-N, Esc cancels. Hint keys never answer a request; Ctrl-F also works over an approval card, and the letter opens the overlay whose band answers it. Ctrl-F is not forward-char; Right moves the caret |
| Ctrl-B | the side panel: full, compact, hidden (under 120 columns: the strip or off); `/panel full\|compact\|hidden` sets it, and the choice is kept in `cli.json` beside the database |
| `y` `Y` `A` `d` `D` `n` | on an approval: once, this run, always this command family, deny, deny and stop, next |
| mouse wheel | scrolls the pane under the pointer: the transcript, the side panel, the agent overlay, the pager (three lines a notch). Off by default (the wheel still scrolls through alternate scroll); `/mouse on` (kept in `cli.json`; `NCODE_MOUSE=0\|1` or `SWARM_MOUSE=0\|1` overrides it) sends wheel reports to ncode, and Shift-drag (Option-drag in Terminal.app and iTerm2) still selects text |

**Several runs in one conversation.** While only the assistant works, its stream is the main
screen. Once the conversation also has a swarm, a workflow, a goal or a research of its own, every
run gets a frame in the colour of its kind, and the side panel lists the same runs in the same order
with the same selection:

- **All runs** shows a frame per run: a bar with one piece per plan step, agent, phase, turn or
  round, a count, the tool calls of the last 5 minutes, and what the run says. Up and Down choose a
  run, Enter opens it, Esc in an opened run comes back.
- **An opened swarm or workflow** has a frame per agent (Up, Down, Enter opens the agent; Left and
  Right step from agent to agent there). The opened assistant is the stream as always.
- **A message goes to the run you look at**; the input line and the footer name it. A workflow being
  written, a running swarm (its lead reads the message once its agents are done) and a goal read it
  themselves. At a running workflow, or a swarm, workflow or goal that has ended, the message asks
  the assistant about that run. With the assistant chosen it always goes to the assistant.
- **Ctrl-C stops the run you look at**, and only that one. Esc never stops a run here.
- Starting a run shows All runs; a run the assistant starts by itself only says so in a notice.
- `/logs minimal` hides the tool calls except the running and the failed ones and the files written,
  so what the agents say stands out; `medium` draws a stretch of calls as one line with their count;
  `verbose` (the default) draws every call.

The light in the bar of a working run moves only while the terminal has the focus. `Reduced motion`
in Settings holds it still, as an SSH session does unless `cli.json` says otherwise.

**`/sessions`** opens a page with every session, in three tabs: This project, Archived, and
All projects. Beside the list it shows the last messages of the selected one.

| Key | On the page |
| --- | --- |
| Enter | open it; a session of another project gives the command that opens it there |
| `r` `p` `f` `e` | rename, pin, fork (a copy of its messages), export as Markdown to Downloads |
| `a` | archive it; in the Archived tab: bring it back |
| `d` | delete it, after a question that says what goes with it |
| Space, `A` | mark one, mark all; `a` `e` `p` `d` then act on the marked ones |
| `/` | search the titles and your messages |
| `n`, `y` | a new session; copy the command that resumes the selected one |
| Tab, Esc | the next tab; one step back, then close the page |

An **archived** session keeps everything and leaves the lists, here and in the ncode app. The
search still finds it, `--resume ID` opens it, and a new message or run in it brings it back. The
automatic clean-up never deletes it. A session with unfinished work or queued messages is neither
archived nor deleted, and `/delete` in the chat is refused for the same reasons.

The agent overlay (a badge letter, or Enter on an agent in select mode) shows
one agent full screen: its request with the approval keys, its life on a time
axis, its brief and findings, what it did grouped (`o` every raw operation),
where it sits in the run, and a composer that steers only that agent. `[` `]`
step through the run's agents, Tab moves between the request, the activity and
the composer (under 120 columns also through the pages), and Esc returns to the
chat at the same scroll with the same draft. The approval letters and `o [ ]`
act only while the overlay's composer is empty.

An approval or a question opens over the conversation by itself and waits for you
(an approval never expires, a question only with a timeout the agent set); for a moment
after it opens, keys keep typing into the draft, so a sentence is never
answered by accident. Only the letters of the decisions the card offers answer
it, and only while the draft is empty, also on a card you brought up with
Ctrl-N or `n`; any other letter types, and Enter with a draft sends it (the
card stays). The approval card is a framed card above the
composer with the command in a code block of at most six lines; with the draft
empty, Enter shows every line and Enter again folds them back. What it shows is
the whole call, or it says how much is left out: Enter then opens all of it and
Esc comes back to the card. The client
answers some slash commands itself: `/new`
(`/clear`), `/resume` (pick a conversation), `/sessions` (every session, see above), `/approval read-only|auto|full`
(bare: a picker of the three, the current one checked; every change of the mode,
from here or anywhere, is said in the chat as "Approvals: auto → full access"),
`/panel full|compact|hidden`, `/diff [on|off]` (tool rows with or without their
diffs and previews), `/logs [minimal|medium|verbose]` (how much of the agents' tool
calls the conversation shows; bare: the next level), `/theme [dark|light]` (switches at once; `NCODE_THEME` or `SWARM_THEME`
still wins at the next launch), `/mouse [on|off]`, `/trust`, `/queue <text>`, `/help`
and `/quit`; `/panel`, `/diff`, `/logs`, `/theme` and `/mouse` are kept in `cli.json`.
Typing `/` lists every command above the composer. The project's approval mode is the desktop's and is always on
the status line: a new project is read-only until `/trust`; in `auto`, edits and
safe commands (`ls`, `git status`) run by themselves and other commands ask (an
unquoted `~` or glob character also asks). A request that waits in another
conversation of the session rings or notifies while the terminal is unfocused,
naming the conversation.
Without ncode serve, quitting stops the runs of every conversation of the session (the confirmation counts them
all and says how many are in other conversations) and prints a short summary that lists the
runs it stopped, naming the conversation of those from other conversations, and a
`ncode --resume <id>` hint for the conversation. Quitting, and the end of `ncode -p`, also ends the
servers and other background commands that its runs started and left running, those with their output
in a file included. Logs go to `~/Library/Logs/SwarmCode/cli.log`, never
to the terminal; a session that closes on "the daemon connection closed" says why there. Without ncode serve, a second `ncode` on the same database exits with status 3
and one sentence naming the first one's process; a Ctrl-C outside the full-screen
view (while it starts, during `-p`, after the summary) simply ends the program. Attached to ncode serve, quitting stops no run: it prints "Left ncode serve; its runs keep going there." and a `Resume:` command for the conversation on screen; when the connection to the serve is lost it prints "The connection to ncode serve closed." and a reconnect command instead.
The saved launcher performs guarded admission before accessing shared storage.

To assemble a checked BEAM release, including the native terminal-port gate:

```sh
scripts/dev/build_release.sh
```

The release is written to `_build/prod/rel/swarm_code_cli` and includes the
native terminal helper plus the `ncode` launcher described below:

```sh
_build/prod/rel/swarm_code_cli/bin/ncode --help
```

### Build from source (contributors)

```sh
scripts/install.sh
ncode            # the saved session for the current directory
ncode ~/dev/app  # or for a named project
```

The installer builds the release from this checkout, copies it to
`~/.local/share/ncode`, and writes `~/.local/bin/ncode` plus the deprecated
`swarmcode` alias beside it (set `NCODE_PREFIX`, or the older `SWARMCODE_PREFIX`,
for another prefix). An earlier install in `~/.local/share/swarmcode` is left in
place, and the installer says that it can be removed. Building needs the pinned
toolchain (`mise`, see `.tool-versions`) and Rust for the terminal port. The
contributor gate `mix precommit` also needs the maintainer's desktop checkout
(`~/dev/swarm-code`, or `SWARM_CODE_UPSTREAM`) at the pinned commit:
`provenance.verify` and `provenance.sync --check` re-derive the extracted domain
from it, so the gate cannot pass from this repository alone. `provenance.drift`
(also in the gate, and with `--strict` in `scripts/dev/build_release.sh`) fails
when the desktop's `main` has migrations the pin lacks, so no release can lock
the other app out of the shared database.

### Using `ncode`

```text
ncode [DIR] [--new | --continue | --resume ID] [--model M] [--add-dir DIR]
      [-p PROMPT [--json] [--image PATH] [-o FILE]] [--plain [--ndjson]] [--help] [--version]
ncode update [--yes]
ncode acp
```

- With no flag ncode opens Home over the latest conversation (Esc continues
  it). `--new` starts a conversation, `--continue` (`-c`) opens the latest and
  skips Home, `--resume ID` a given one; `/resume` in the TUI picks one by title.
  "Latest" is the newest one that is not archived.
- `--model M` (or `provider/model`) answers with another model for this session
  only; nothing is written to the providers or the conversation. While ncode serve runs, an attached `--model` is refused (exit 2, `usage`); pick the model with `/model`.
- `-p PROMPT` runs one turn in a new conversation (add `-c` or `--resume ID` to
  continue one) without the full-screen view and prints the answer
  as it streams (`-p -` reads the prompt from stdin). With a pipe or a file on stdin, its text is
  sent after the prompt, so ncode reads it to its end first; when a pipe sends nothing for 3 seconds,
  ncode says once on stderr that it is waiting. Give it `</dev/null` when there is no input, always
  in a loop that reads a list, or ncode takes the rest of the list:
  `while read -r f; do ncode -p "review $f" </dev/null; done < list.txt`. The project's approval mode
  applies; anything that would still need a person is denied, and a line on
  stderr says what (and, in full access, that nothing asks). A question stops the run. A swarm or workflow the
  run launches (a workflow's own continuation too) is followed to its end and named on stderr; a paused
  workflow ends the wait with a line that says why and names `ncode --resume ID`, then `/workflow resume RUN_ID`
  (with `budget=N` when it ran out of agents). `--json` prints one object at the
  end instead: `conversation_id`, `run_id`, `state`, `reason`, `text`, `error`,
  `question`, `denied`, `runs` (every run followed: `id`, `kind`, `state`, `title`, `parent_run_id`,
  `launched`, `error`), `exit_code`; `state` is that of the first run that did not finish.
  When the conversation is due for a compaction, ncode compacts it first and then
  starts the turn: that turn is the prompt's run (`run_id`, its answer and its
  state decide the exit) and the compaction is listed in `runs` before it; a
  compaction that failed is said on stderr, and the turn still runs.
- `-p … --image PATH` attaches an image to the prompt (PNG, JPEG, GIF or WebP
  inside the project folder; repeat it, up to 4) and `-o FILE` (`--output-last-message`)
  also writes the final answer to `FILE`. Relative paths are the ones of the
  directory the command ran in. A `-p` prompt takes only the images given with
  `--image`; an image left unsent on the screen stays there.
  A run whose answer cannot be read in full exits `1`
  with the reason `answer_incomplete`, and prints the partial text.
- `--add-dir DIR` lets the agents read another folder, read-only and for this
  session only (repeat it, up to 8; it works with the full-screen view and with
  `-p`). `/add-dir <folder>` adds one while ncode runs. Agents read files there by
  their absolute path; edits and commands stay in the project folder.
- `/btw <question>` asks a follow-up about the last finished run: it is threaded
  under that run in the transcript, with the run's result (a workflow's summary)
  in context, and it refuses while a turn is running or when nothing has finished.
- Long runs: a model call waits up to 30 minutes for the network to come back when no connection
  can be made (`waiting for the network`, with the time left; Esc stops it). A workflow that paused
  because its provider did not answer goes on by itself in the full-screen view and in `ncode serve`,
  at most five times without getting further; a paused workflow says why and names the command that
  resumes it (`/workflow resume RUN_ID`). On macOS the computer does not go to sleep by itself while a
  run makes progress; it may while every run waits for you, and closing the lid still puts it to sleep.
- `ncode update [--yes]` downloads the hosted installer
  (`https://code.llmotions.com/install.sh`, which checks the SHA-256 of what it
  downloads) and runs it. On a terminal it asks first; without one it needs
  `--yes`. A database from a newer ncode is refused with "Run: ncode update".
- `ncode acp` is an [Agent Client Protocol](https://agentclientprotocol.com) (v1)
  agent on stdin and stdout, for editors such as Zed: text prompts with links, answers
  streamed as they are written, and cancel (`session/cancel`). A link to a file in the
  project folder reaches the model as `@path` with its lines, any other link as its name
  and address. One prompt runs at a time; images, audio, embedded files, `mcpServers` and
  `loadSession` are not supported, and a prompt with one of the first three is refused with
  words that say so. Approvals
  follow the project's approval mode like `-p`: what would need a person is denied.
  Logs go to `cli.log`, never to stdout.
- Closing the terminal (SIGHUP) with runs still going does not stop them: they
  keep going without a screen until they finish, wait for you (an approval or a
  question) or are paused, and then ncode quits. Ctrl-C still asks "Stop N live runs?" and
  SIGTERM still stops them. Attached to ncode serve, neither the full-screen view nor `-p` stops a run on SIGHUP or SIGTERM: the runs keep going in the serve.
- A workflow's `await_user` gate shows as a question card in the full-screen view
  and can be answered there and with the feature commands; under `-p` it ends the
  run with exit `1` and the reason `question_asked` (the question is in the
  summary). Typing `/` lists the custom commands, the workflows and the builtin
  `/init` along with the builtins. In a custom command's body `$ARGUMENTS` is
  everything typed after the command and `$1` to `$9` its words one by one (a
  quoted phrase is one word, a missing one is empty).
- `--plain` is the line presenter for pipes, CI and SSH (one command per line,
  `help` lists them); it is chosen by itself when stdin or stdout is not a
  terminal. `--ndjson` prints one JSON record per line. While ncode serve runs, `--plain` is refused (exit 2, `usage`), also when ncode picks it because stdin or stdout is not a terminal.
- Exit codes: `0` done, `1` the run (or one it launched) failed or was stopped,
  or a workflow is paused, `2` usage, `3` startup refused (another instance holds
  the database, no provider, an incompatible schema: one line says which), `129`
  and `143` closed by SIGHUP or SIGTERM (SIGTERM stops the live runs and the session
  closes first; SIGHUP lets them finish first, as above; a second signal a second or
  more later halts at once). Attached to ncode serve, SIGHUP and SIGTERM end the full-screen view and `-p` with these codes and stop no run.

```sh
ncode -p "summarise the open TODOs in lib/" > todos.md
ncode -p "run the tests and fix what fails" --json | jq .state
ncode -p - --model anthropic/claude-sonnet < review-request.md
ncode -p "..." --json | jq -r '.reason // "ok"'
```

With `--json` (or `--output-format stream-json`, whose last record is the same
summary) a non-zero exit names its cause in `reason`, a snake_case word that
scripts can branch on without reading the sentence. `reason` is `null` when the
exit code is `0`. A refusal before any run began has `state: "not_started"`.
The words below never change meaning; new ones may be added, so treat an
unknown word like `startup_failed` (exit 3) or `run_failed` (exit 1).

<!-- reasons:start -->

Exit `3`, startup refused (nothing ran; the exit code and the sentence on stderr are unchanged):

| Reason | Meaning |
| --- | --- |
| `data_lease_held` | Another `ncode` session holds your conversations database. |
| `desktop_open` | The ncode app is open, and only one of them can use the database. |
| `schema_incompatible` | The database comes from another ncode version, is not a database, or is damaged. |
| `database_mode` | The database file's permissions are not `0600`. |
| `data_folder_unsafe` | The private data folder is missing, not yours, or not mode `0700`. |
| `desktop_check_failed` | `ncode` could not check whether the ncode app is running. |
| `backup_failed` | The verified backup before a database upgrade could not be made. |
| `migration_failed` | The database upgrade failed or timed out; the database was left as it was. |
| `database_unavailable` | The conversations database could not be opened. |
| `serve_version_mismatch` | `ncode serve` runs on this machine with another protocol version; stop it with the `ncode` that started it, then start it again with this one. |
| `no_provider` | No model provider is set up. |
| `no_endpoint` | `NCODE_BASE_URL` is missing. |
| `no_model` | `NCODE_MODEL` is missing. |
| `untrusted_approval` | `--approval auto` or `full` in a project that is not trusted. |
| `startup_failed` | Any other startup failure (also the fallback). |

Exit `2`, usage:

| Reason | Meaning |
| --- | --- |
| `usage` | A bad flag, a missing value or an empty prompt on stdin; while ncode serve runs, also an attached `--model` or `--plain`, an attached `-p` with `--max-turns` or `--max-budget-usd`, a valid effort level other than the serve's, session options the serve does not accept (a `--resume` title over 120 characters, say) and a prompt to `ncode acp` that would otherwise attach. |
| `unknown_model` | `--model` names a model no provider has. |
| `conversation_not_found` | `--resume` names no conversation of this project. |
| `conversation_ambiguous` | `--resume` matches several conversations. |
| `invalid_project` | The project directory cannot be opened. |

Exit `1`, the session or the run failed:

| Reason | Meaning |
| --- | --- |
| `unexpected_error` | `ncode` stopped on an error it did not expect. |
| `session_unavailable` | The saved session or the conversation could not be opened (attached to ncode serve: the serve did not answer or closed the connection while the session opened, is at capacity, the conversation is open in another session or has queued prompts an `--approval` would take over, or the serve stopped answering about a workflow's next turn; a connection lost during a turn is `session_closed`). |
| `session_closed` | The session closed before the run finished. |
| `prompt_not_sent` | The prompt was refused (for example `/settings` needs the full-screen view, and `/attach` as the prompt stages an image for a later message that `-p` never sends; also a prompt that would wait on the conversation's queue behind a running compaction or turn, a prompt with `--approval` that would join a turn another ncode session started, and a `/resume-run` or `/workflow resume` whose run would not run in that `--approval` mode). |
| `conversation_busy` | The conversation still has a turn running; use `--new`. |
| `run_not_started` | The prompt started no run (attached to ncode serve, also a prompt that went to the conversation's queue); or the conversation was compacted first and the prompt's turn after the compaction could not be followed. |
| `answer_incomplete` | The run finished, but its answer could not be read in full (the partial text is printed), or, with `--fail-on-denied` on a turn the prompt joined, not all of its tool calls could be checked. |
| `output_not_written` | `-o FILE` could not be written; the answer was printed as usual. |
| `run_failed` | A run, or one it launched, failed. |
| `run_stopped` | A run was stopped by someone else. |
| `run_interrupted` | A run was interrupted. |
| `run_paused` | A run is paused; `-p` does not resume it. |
| `paused_workflow` | A workflow is paused (provider down, paused by hand, or out of agents); `ncode --resume ID`, then `/workflow resume RUN_ID` (`budget=N` when it ran out of agents). |
| `max_turns` | `--max-turns` stopped the run. |
| `max_budget` | `--max-budget-usd` stopped the run. |
| `denied` | `--fail-on-denied` and a tool call was denied, or eight approvals were denied. |
| `approval_required` | An approval nobody could give stopped the run. |
| `question_asked` | The run asked a question and nobody could answer; `question` holds it. |
| `turn_waiting` | Attached to ncode serve, the prompt joined a turn another ncode session started, and that turn waits for an approval or a question (`question` holds it); it keeps waiting there: answer it with `ncode --resume ID`. |

Exit `129` and `143`, closed by a signal:

| Reason | Meaning |
| --- | --- |
| `sighup` | The terminal closed (SIGHUP). |
| `sigterm` | SIGTERM; the live runs were stopped (attached to ncode serve, they keep going there). |

<!-- reasons:end -->

`ncode` loads provider settings from `~/.secrets` (or `NCODE_ENV_FILE`) when
no key is exported, exactly like the development launchers, but always opens
the directory it was given or run from: a `SWARM_PROJECT_ROOT` inside the
environment file is ignored so that one project is not opened from everywhere.
Re-run the installer after pulling changes; conversations live in the
canonical database and survive reinstalls.

`ncode` reads the `NCODE_*` names first and the older `SWARM_*` names as the
fallback; when both are set, the `NCODE_*` one wins. `NCODE_CONFIG_DIR` and
`NCODE_SHELL` stand for `SWARM_CODE_CONFIG_DIR` and `SWARM_CODE_SHELL`. The
development launchers in `scripts/dev` follow the same order through the
shared provider-file loader.

| Variable | Meaning |
| --- | --- |
| `NCODE_PROVIDER` (`SWARM_PROVIDER`) | First run only: `openai` (default) or `anthropic` |
| `NCODE_MODEL` (`SWARM_MODEL`) | First run only (no usable provider in the database): the model ID; `OPENAI_MODEL` / `ANTHROPIC_MODEL` also work |
| `NCODE_BASE_URL` (`SWARM_BASE_URL`) | First run only: the endpoint; OpenAI-compatible URLs include `/v1`, Anthropic URLs omit it. `OPENAI_BASE_URL` / `ANTHROPIC_BASE_URL` also work. |
| `NCODE_API_KEY` (`SWARM_API_KEY`) | First run only: overrides `OPENAI_API_KEY` / `ANTHROPIC_API_KEY`; may be empty for local servers |
| `NCODE_EFFORT` (`SWARM_EFFORT`) | This session's chat effort while the conversation has none of its own (`/effort` wins; `/effort default` gives it back); the status line and `/effort` show it. The unsaved launcher's runs use it too |
| `SWARM_PROJECT_ROOT` | Development launchers: project directory (default: the current directory); `ncode` ignores it, name the directory instead |
| `NCODE_CONVERSATION` (`SWARM_CONVERSATION`) | `latest` (default), `new`, or a conversation id; the `ncode` flags win |
| `SWARM_MODEL_OVERRIDE` | Set by `ncode --model` only: the session's model, never written |
| `NCODE_KEYMAP` (`SWARM_KEYMAP`) | `vim` for vim keys in the composer |
| `NCODE_ASCII` (`SWARM_ASCII`) | `1` draws plain ASCII glyphs, for a terminal or font without symbols |
| `NCODE_MOUSE` (`SWARM_MOUSE`) | `0` turns mouse-wheel reports off, `1` on; wins over `/mouse` in `cli.json` (default off) |
| `NCODE_THEME` (`SWARM_THEME`) | `dark` or `light`; wins over `/theme` in `cli.json` and the desktop's mode (default dark) |
| `NCODE_COMPANION` (`SWARM_COMPANION`) | `0` turns the visual companion off |
| `SWARM_APPROVAL` | Unsaved live launcher only: `ask` (default), `read-only` or `auto`; saved sessions use the project's approval mode |
| `NCODE_ENV_FILE` (`SWARM_ENV_FILE`) | Optional shell environment file; defaults to `~/.secrets` |

Use `scripts/dev/run_live_session.sh --help` for startup help without building or
opening the TUI. For Anthropic set `NCODE_PROVIDER=anthropic`,
`NCODE_BASE_URL=https://api.anthropic.com`, `ANTHROPIC_API_KEY`, and a supported
model ID (the development launchers take the `SWARM_*` names). Local
OpenAI-compatible servers can use an empty `NCODE_API_KEY`.

Saved slash commands are parsed and dispatched through the typed service boundary.
`/swarm`, `/goal`, `/plan`, `/review`, `/effort`, `/swarm_effort`, `/rewind`,
`/stop`, `/workflow`, `/workflows`, `/create-workflow`, `/ultra`,
`/consensus`, `/deep_research`, `/compact`, `/model`, `/cost`, `/search <words>`
(this project's conversations), `/export [file]`, `/agents`, `/resume <id or title>`
and `/resume-run` have daemon execution mappings; `/new` (`/clear`), `/resume`
(the picker), `/approval`, `/trust`, `/queue`, `/panel`, `/diff`, `/logs`,
`/theme`, `/mouse`, `/help` and `/quit` are answered by the client.
`/review` looks at the uncommitted changes, or at your branch when there are none;
`/review main..feature`, `/review HEAD~3` or `/review #12` reviews what you name.
`/attach <image-path>` stages a confined project image for the next saved
message; the attachment is consumed when that message starts. `/swarm`, a swarm
goal, a swarm custom command and a workflow take text only: while an image or a
report is attached they are refused in words and it stays attached (an
`ncode -p --image` with one of them exits 1, `prompt_not_sent`). `ncode -p` refuses
`/attach` as its prompt (also written `/ attach`, with blanks after the slash)
before it sends anything (exit 1, `prompt_not_sent`),
since it never sends a later message to take the image: give the image to the
prompt with `--image`. `/btw <question>`
(a follow-up under the last finished run) is a daemon command; `/add-dir <folder>`
is answered by the session itself.
Advanced flows still require full end-to-end acceptance. The unsaved launcher
supports ordinary coding prompts and local workflow/research library navigation.

`Ctrl+P` opens the live switcher, including Workflows, Deep Research, Scheduled
Tasks, Settings, Usage, Changes, Checkpoints, and MCP Servers. Library dialogs
support bounded paging, refresh, scoped mutations, confirmation for destructive
actions, and correlated responses. `/goal` presents the conversation goal;
`/workflows`, `/deep_research`, and `/rewind` open their corresponding libraries.
Use PgUp/PgDn or Home/End to read long goal reports. The unsaved launcher reports
persisted features unavailable because it has no Domain Repo.

### Hooks and the sandbox (desktop pass 77)

These two come with the desktop's pass-77 code (the synced domain, desktop
`3c53871d`).

- A tool hook (`pre_tool_use`, `post_tool_use` in `.swarm_code/config.json`, run
  only in a trusted project) gets the call in its environment, bounded and with
  secrets redacted: `NCODE_TOOL_INPUT` (the arguments as JSON, the first 8 KB),
  `NCODE_TOOL_COMMAND` (a `run_command` command) and `NCODE_TOOL_PATH` (a file
  tool's path); `post_tool_use` also gets `NCODE_TOOL_OK` (`1` or `0`) and
  `NCODE_TOOL_OUTPUT` (the result text, the first 4 KB). `post_tool_use` is
  informational: its output never changes the call.
- `"sandbox": "workspace-write"` in `.swarm_code/config.json` is an opt-in
  sandbox for the commands the model runs (`run_command` only; macOS, through
  Seatbelt): writes stay inside the project folder and the temp folders, and the network is off
  unless the project is in full access. A sandbox that cannot be set up refuses
  the command instead of running it unsandboxed. Any other value is reported,
  never read as "off".

## Settings

Every setting the desktop app has, and this terminal's own, in one full-screen layer:
`/settings [what]` (also `/config`, `/prefs`), F2, a Settings row in Ctrl-P
(`>settings:theme` lists single settings), or `ncode settings [what]` from a shell
(`ncode settings providers` opens at Providers; it opens even when no model provider
can answer yet). `what` is a section, a key (`limits.max_agent_depth`), a label or a
synonym, and the cursor lands on that row.

- **22 sections, 170 settings**: Overview; Models & effort, Providers (presets, pasted
  keys, fetch models with the difference shown first, effort levels), Pricing; Search &
  web (engines in fallback order, readers), Deep research, MCP servers (stdio and HTTP,
  env and headers masked, `.mcp.json` import, reconnect), Language servers; Agents &
  limits, Approvals & trust, the project file (`.swarm_code/config.json`: hooks,
  profiles), Memory & instructions, Library (commands, agents, skills, workflows);
  Appearance, Layout & transcript, Keys & input (rebind any action, `ncode config
  keys`), Session & startup; Storage (measure, cleanup, vacuum, retention), Budget &
  usage; Desktop app, Files & environment (doctor), Import & export.
- **Where a value comes from** is on every row: `default`, `global` (the database the
  desktop app shares), `project`, `this conversation`, `cli` (`cli.json` beside the
  database, 0600, 64 KB at most), `flag` or `env` (`SWARM_THEME=light wins while set`).
- **Writes are compare-and-set.** A value changed elsewhere (the desktop app, another
  command) shows `changed elsewhere` instead of being overwritten; `u` undoes the last
  change of this session, also after closing and reopening the layer.
- **Keys are pasted, never typed or shown**: the row reads `●●●●●●●● set · ends 4f2a`;
  a replaced key is tested against the endpoint before it is saved (`s` saves a refused
  one anyway). Keys never reach the screen, logs, undo, search or exports.
- **Slow work runs as a task with its seconds shown** (tests, fetch models, MCP probes,
  storage) and `c` cancels it; leaving the page cancels what it started.
- `/` searches every setting, provider, server and key; `[` `]` change section; `?`
  lists the keys; below 120 columns the rail becomes a section strip, at 80 × 24 the
  pages drill down (Esc goes back one level).

`ncode config` does the same from scripts, dotfiles and SSH, through the same
service and checks (`ncode config help` lists every command):

```sh
ncode config list --modified
ncode config set limits.max_agent_depth 3
ncode config record add provider --preset deepseek
printf '%s' "$DEEPSEEK_KEY" | ncode config secret provider:DeepSeek --stdin
ncode config set models.chat DeepSeek/deepseek-v4-pro
ncode config search order tavily,exa
ncode config export settings.json && ncode config import settings.json --apply
```

An export hides keys: saved secrets, and credentials it recognises in a server's arguments or in an
address, are written as `<secret: set>`. An argument that is a longer text (a shell command, JSON, a
connection string) is hidden whole when it holds one. A password that nothing marks as one, as in
`--user admin:pass`, is not recognised, so read the file before you share it. An import keeps the value
you have saved in such a place. A server that is new here and misses one arrives turned off, and the
answer says what to paste.

Secrets are read from stdin only (an argument is refused with the sentence that says
so). While a `ncode` session is open, settings stored in the database are changed
in that session (`config set` exits 3 and says which process holds it); terminal
settings (`cli.json`) can always be set. Exit codes: 0 done, 1 failed, 2 usage or an
invalid value, 3 startup refused, 4 changed elsewhere (`--expect`).

## ncode serve (one ncode, many clients)

`ncode serve` keeps one ncode running on a machine and lets clients come and go:

- a full-screen `ncode` started in a terminal on the same machine;
- `ncode -p`;
- later, the desktop app over ssh.

Each client gets its own session, and one conversation is open in one session at a time. A client leaving stops nothing: the runs keep going in the serve, and the next `ncode --resume ID` picks them up. Run it from the same project; while another client still has that conversation open, the open is refused (exit 1, `session_unavailable`): use `ncode --new` or pick another conversation. Home, the bare `ncode --resume` picker and `ncode settings` open the newest conversation of the project that no other session has open (else a new one); naming a conversation another session has open (`--resume ID`, `-c`) is refused as above. A session hears about its own project only: the runs and waits of its other conversations, and the "Finished" and "Waiting for you" notices; Home still lists every project.

Inside an open session, switching (Home, the palette, `/resume`) to a conversation another session holds is refused and never stops that session. When the holder is a session no client is connected to any more, the notice says how to open it. It says "Open it now: ncode --resume ID in this project." when that session has no work a hand-over would cut short (a `!cmd`, settings work, prompts queued in another of its conversations, held unsaved or waiting in a recovery journal), and also when it has such work but still shows that conversation, was opened without `--approval` and has no extra read folders (none given with `--add-dir` and none added with `/add-dir`): `ncode --resume ID` then takes that session over as it is, its work included. When it has such work, shows that conversation, was opened without `--approval` and has extra read folders (given with `--add-dir` or added with `/add-dir`), it says "After pending work ends: ncode --resume ID, or now with its --add-dir folders (…), in this project.": an open given exactly those folders with `--add-dir` takes it over now (the folders are listed while the notice stays within 500 bytes). When it has such work and shows another conversation or was opened with `--approval`, or when it did not answer, it says "After pending work ends: ncode --resume ID in this project." A `!cmd` stays with the conversation it was typed in: switching away leaves it running there, and its output is saved there. A `/delete` of the conversation on screen whose replacement another session holds moves this session to a new conversation of the project (when none can be created, to the newest one free here) and says so; when there is neither, the session ends with "Deleted, but no other conversation could be opened here, so this session ends. Run ncode again to start a new one." The serve keeps at most 32 sessions; at that limit an open first retires a session nobody is connected to that has nothing left to do, otherwise it is refused (exit 1, `session_unavailable`): "ncode serve is at capacity for opening sessions."

A project's `session_end` hooks run when the serve closes, not when a client leaves: once for each trusted project opened since the serve started, at most the 20 opened most recently, each hook cut at 5 s and all of them ended within about 15 s.

While it runs, the serve holds your conversations database:

- A local `ncode` or `ncode -p` attaches to it instead of being refused. An attached `-p` keeps `--json`, `--output-format`, `--image`, `-o`, `--add-dir`, `--fail-on-denied` and `--approval` (`auto` and `full` are refused in an untrusted project with exit 3, as without a serve; `read-only` is not); `--model`, `--max-turns` and `--max-budget-usd` are refused (below).
- While the serve is starting or stopping, it holds the database without answering yet: `ncode` and `ncode -p` say "ncode serve (process N) is using your conversations; it is starting or stopping." and "Wait a moment, then run ncode again." (exit 3, `data_lease_held`). For a moment right after it takes the database, and again right before it lets go, no record names it: they then say "ncode serve is using your conversations; it is starting or stopping." and "Wait a moment, then run ncode again; if it stays, run ncode serve status." (the same advice, without a process, when no serve's record is there either); never Ctrl-C, which ends a foreground serve at once. A second serve in the foreground (`ncode serve --foreground`, or a bare `ncode serve` on macOS) while one already answers exits 3 with "ncode serve is already running (pid P)." (when that serve answers as process 1, a container's first process, it says to stop it where it runs, since `ncode serve stop` never ends process 1, and so does that serve's own "listening on" line); on Linux a bare `ncode serve` (the background start) then says "ncode serve is already running (pid P)." and exits 0.
- An attached `ncode -p` never waits on the conversation's queue: a prompt sent while a compaction is still running there (with `--image` too), or a `/compact` (also written `/ compact`) while a turn runs, is refused (exit 1, `prompt_not_sent`) and not stored. It joins a turn another ncode session started only without `--approval`; with it, the prompt is refused the same way, since that turn keeps its own approval mode. With `--approval`, `/resume-run` is refused the same way (it resumes under the project's mode), and so is `/workflow resume` unless `--approval` names the mode the workflow resumes under: the one it was launched with, or the project's current mode when it was launched without `--approval`. A `/resume-run` or such a `/workflow resume` that another session left in the conversation's queue still starts when the queue reaches it, under that mode, but it counts as another session's turn: an `--approval` prompt is refused there too. The images of an attached `-p` that is refused (by the serve, or by `ncode` itself, say when the conversation's model provider has no key), whose next `--image` fails, that ends or is killed before its prompt, or whose prompt moves the session to another conversation (`/new`, `/clear`, `/resume`), are not kept for a later prompt of the conversation they were attached in; a `-p` whose prompt is `/attach` is refused before it sends anything (exit 1, `prompt_not_sent`). `--max-turns` and `--max-budget-usd` cannot limit runs in the serve, so an attached `-p` with either is refused before it opens a session (exit 2, `usage`). A SIGTERM or SIGHUP while the serve opens the session ends `-p` with exit 143 or 129 (`sigterm`, `sighup`) when the open then fails.
- When an attached `ncode -p` message joins a turn another ncode session started and that turn waits for an approval or a question, `-p` neither answers nor stops it: it leaves the turn waiting in the serve and exits 1 (`turn_waiting`), saying what the turn waits for and to answer it with `ncode --resume ID`.
- An attached full-screen `ncode` does not hand off to the plain presenter (`P`); it says "The plain presenter cannot attach to ncode serve; use ncode -p." Settings → Import/Export resolve a relative path against your terminal's folder and `~` against your home, not the serve's.
- `ncode --plain` does not attach; it is refused (exit 2) until `ncode serve stop`, also when ncode picks it because stdin or stdout is not a terminal.
- `ncode acp` does not attach yet: a prompt that would attach is refused (exit 2, `usage`) with "ncode acp cannot attach to ncode serve yet. Stop ncode serve (ncode serve stop) to use ncode acp."; a serve that does not answer or speaks another protocol fails the prompt as it fails `-p`.
- `ncode config` commands that need the database are refused with exit 3, because the serve holds the data lease as any open session does: `config list` still prints the `cli.json` rows before it exits 3, and `config doctor` skips the database checks and exits 0 if its other checks pass. The `cli.json` settings (theme, keys, mouse, panel) still work; change the others in an attached `ncode` with `/settings`.
- The desktop’s **Update & reconnect** asks the authenticated service to close **only if idle**. Finish work, close attached sessions and allow about 30 seconds for the reconnect window to expire. A service started from another installation, pending opens, detached runs, background commands, unfinished cleanup and unconfirmed activity block the update. For a service without this safety check (including the first Linux 1.0.0 build), confirm all work has finished, run `ncode serve stop` on the host and choose **Check again** in the desktop. The desktop never signals a service PID to make room for an update. A systemd start requires a matching installation and unit, without overrides or a pending daemon reload. An unconfirmed background start (including a timeout) is not proof of exit: keep both release folders until you have checked the service.
- `ncode update` refuses while ncode serve runs (exit 3): "ncode serve is running (pid P). Run ncode serve stop, then ncode update, then start ncode serve again." It also refuses when the serve does not answer, speaks another protocol, is starting or stopping ("ncode serve (pid P) is starting or stopping."), left its `daemon.json` behind ("ncode serve is not running, but it left … behind. Start ncode serve once (it removes that file when it starts) and stop it with ncode serve stop, then run ncode update again."), or ncode cannot tell whether it runs (`ncode serve status` then says what it could not tell and what to do). It checks before its question and again after your answer, right before the download. When the check itself cannot run (a broken install), nothing is downloaded and ncode says so; stop any running serve, then reinstall with the hosted installer. Stop ncode serve before running the hosted installer directly. The Linux installer also checks for an active service before replacing an existing release.

```
ncode serve                     Linux: start it in the background; macOS: run it here
ncode serve --foreground        run it here, on Linux and on macOS
ncode serve install             Linux: a systemd user service (linger on), else nohup + @reboot
ncode serve status              running or not, the pid, how it was installed, who runs it
ncode serve stop                request an orderly shutdown and wait for the process to exit
ncode serve logs [--lines N]    up to N lines (1-5000, default 200) of the last 4 MiB of serve.log
ncode bridge                    stdin and stdout to the local ncode serve socket (ssh)
```

- The socket is `<runtime>/daemon.sock`, beside `daemon.json` (mode 0600; its nonce is new on every start). The runtime folder is `~/.local/state/swarm-code/run` on Linux and `~/Library/Caches/swarm-code` on macOS, whatever `XDG_*` (Linux) or `TMPDIR` (macOS) says.
- `ncode bridge` dials only into a private runtime folder (a 0700 folder owned by you); otherwise it exits 3 with "ncode: ncode serve's folder on this machine is not private (a 0700 folder owned by you), so ncode bridge did not connect."
- `ncode serve stop` exits 0 once the serve's process is gone, and when no serve runs (no `daemon.json`, nothing on the socket, no serve holding the database or opening it). It exits 1 when it could not stop it or could not tell; it never signals a process it could not confirm is this ncode's serve.
  - While a serve starts or stops it holds the database without a `daemon.json`: `status` says "starting or stopping (pid P)", and `stop` sends it SIGTERM once it has confirmed that process is this ncode's serve (on Linux, also when systemd is starting, restarting or stopping `ncode.service`: it runs `systemctl --user stop ncode.service`). A serve also keeps `serve-storage-<pid>-<token>.json` (the token is new for every start) beside `serve.log` from before it opens the database until it has closed it, so it is seen at the moments the database has no record of it; a start removes only the records of processes that are gone, each by its own name, so it never removes the record of a later serve that took the same number.
  - A `daemon.json` left by a serve that ended at once (Ctrl-C, a crash, a reboot) is named by `status` and `stop` (exit 0: no serve runs); neither moves nor removes it, since a serve starting at that moment would lose its own. The next serve's start removes it: start `ncode serve` once and stop it with `ncode serve stop`, then `ncode update` goes on.
  - When ncode cannot read the record of which process uses your conversations (`instance_owner.json`), `status` and `stop` say so and point to `ncode doctor`: when nothing uses them it replaces that record and removes it when it is done, and when something does it says a session is open. A folder in that record's place is one `ncode doctor` cannot replace, so they say to rename that folder once the ncode app and every ncode session and serve are closed.
  - When ncode cannot check the process one of these records names (after a hard exit, another user's process can take its number, and `kill -0` cannot answer for it), or a `serve-storage-<pid>…json` names a process that runs but is not ncode serve (it took the number right after that serve ended), trying again changes nothing, so `status` and `stop` also say what to do once you have checked that it is not ncode serve and that `ps -A -o pid=,command=` lists none: `ncode doctor` for `instance_owner.json`, removing that `serve-storage-<pid>…json` yourself (a serve's start removes only the records of processes that are gone), or starting `ncode serve` once and stopping it for `daemon.json` (one of another protocol, or one ncode cannot read: removing it yourself, since no serve's start removes it). A process whose answers change between two of these records while ncode checks it (it ended, another process took its number, or ps shows it younger than a moment before) is never stopped: try again in a moment. When such a `serve-storage-<pid>…json` sits beside a `daemon.json` ncode cannot account for, `status` and `stop` give the record's way out first, then what that `daemon.json` needs. When ncode is not allowed to connect to the socket (it or its folder belongs to someone else, or its mode keeps you out), they say how to check who owns them instead of "in a moment", also when the `daemon.json` there can be read (a serve that does not answer, or one of another protocol).
  - This ncode's serve is the one whose VM root (`-root`, read up to `-bindir`) is exactly this installation's folder: another installation in a folder named like this one plus more is never stopped by this one.
  - Only a process whose ncode arguments are `serve --foreground` counts as a serve: an `ncode -p` whose prompt happens to end with those words is never stopped. A process holding the database whose arguments are a bare `serve` (a Mac serve started by an older launcher), or that ncode cannot place, is neither "not running" nor stopped: ncode says how to check it and end it yourself. A `daemon.json` of another ncode version beside a serve that holds the database is never stopped by this one: stop it with the ncode that started it.
  - On Linux, when `ncode.service` is ncode's own unit, `status`, `stop` and `ncode update` need systemd's answer about it: when `systemctl` is missing or the unit file cannot be read, they say so (exit 1, or 3 for update) instead of "not running". After `systemctl --user stop` (also when the serve was systemd's main process and its pid went), `stop` says stopped only once systemd answers `inactive` or `failed` and nothing else answers on the socket, holds the database or leaves a `daemon.json` it cannot account for, all within the stop's deadline. While systemd is starting `ncode.service`, a `daemon.json` of another version, one naming a process that may still run, or one ncode cannot read is never overruled: nothing is stopped (exit 1).
  - A serve that answers is stopped (SIGTERM, or `systemctl --user stop` when it is systemd's main process) only once `ps` confirms that the pid it answers as is this ncode's serve on this machine, started no later than its `daemon.json` says (a serve publishes its `daemon.json` at least two seconds after its own start second, so `ps`, which counts whole seconds, can show that), and the record of which process uses your conversations, when it names one, names that pid; otherwise nothing is stopped and ncode says how to check it (a `daemon.json` whose pid was changed, or a serve in another pid namespace sharing the socket, is never someone else's process to end). Each signal and stop gets only what is left of the stop's one deadline.
  - A serve that does not answer is stopped only after ncode has confirmed that its process is this ncode's serve; otherwise it changes nothing and says "ncode serve (pid P) does not answer, and ncode could not confirm that process is it." and how to check and end it yourself.
  - A serve of another protocol body version is never stopped by this one: "ncode serve version V (pid P) speaks another protocol, so this ncode cannot stop it. Stop it with the ncode that started it." (V or P reads `unknown` when that serve did not say.)
  - A serve's start never removes a `daemon.json` of another protocol, and never takes over a socket something answers on (or one ncode cannot tell): `ncode serve` refuses (exit 3; under systemd it is started again only within the unit's start limit, below) and says what to check, and leaves both as they were. Once no serve of that version runs (`ps -A -o pid=,command=` lists no ncode serve), remove that `daemon.json` yourself. The same holds for a `daemon.json` the start cannot confirm a serve of this ncode left (another owner or mode, not a plain file, no manifest inside, or one that appears while it starts): it is never removed or replaced. A start removes a `daemon.json` or socket only while it is the very file it checked. What replaced one while it started is put back only where nothing is (never renamed over anything); when that cannot be done (a folder, or something there again) it stays under a hidden name beside it (`.daemon.json.….removing` or `.daemon.sock.….removing`), which the refusal and serve.log name; the same holds for a leftover the start moved aside and could not remove.
  - When no serve can listen on the socket path at all (it is longer than a socket path can hold, 103 bytes, because the home folder's path is long, or a file sits where the runtime folder must be), `status` and `stop` still refuse, and say what repairs it instead of "in a moment": rename the file, or use a home folder whose path is short enough. `ncode update` refuses too, with its usual words for a serve it cannot rule out, which point to `ncode serve status`.
  - When the record of which process uses your conversations names a process ncode cannot look up, and a `serve-storage-<pid>…json` names the same process, `ncode` says it may be a serve starting or stopping: wait, then `ncode serve status` (never Ctrl-C, which ends a foreground serve at once).
- On Linux, stop a running serve before `ncode serve install` (install refuses while one runs). `install`, and the background start of a bare `ncode serve`, also change nothing (exit 1) while a serve is starting or stopping, while systemd is starting or stopping `ncode.service`, or while ncode cannot tell whether one runs: they say which, as `ncode serve status` does. A bare `ncode serve` still starts over a `daemon.json` that `status` says a start removes. With a systemd user manager, `install` writes `~/.config/systemd/user/ncode.service`, turns on linger, runs `systemctl --user enable --now ncode.service` and waits until the serve answers. If it does not answer, the last lines of its log are shown; if it does not answer or enabling fails (see `journalctl --user -u ncode.service`), ncode tries to put the previous unit and its enablement back, and turns linger off again when this install turned it on (when it cannot tell whether linger was on before, it leaves it on and says so).
  - Install reads the unit, its enablement, linger and its install record before it changes anything (an install record, `serve_install.json`, that is a link, not a regular file, larger than 4 KiB or unreadable stops it there: move that file away, and install writes a new one), and checks each change against what it read: it never writes over or removes a unit that changed while it ran, enables the previous unit again only once its file is back and `systemctl --user daemon-reload` worked (when the previous unit's file could not be put back, install disables that unit so the file there does not start at boot, and says so, also when the disable fails), replaces your crontab only while `crontab -l` still lists what it read, and writes its install record only where none was or over the one it read (when another one appeared meanwhile, it leaves that one and says so; under systemd it also takes the attempt back out). Under systemd it writes its install record before it removes an earlier `@reboot` line of ncode, so a failed install keeps the earlier way ncode serve started and the earlier record. A SIGTERM or SIGHUP (an ssh session that closes) before that record is written takes the attempt back out the same way; once the record is being written the install finishes. Either way it exits 143 or 129 and says what it left.
  - The unit's `ExecStart` is the absolute path of the ncode that ran `install`. It starts the serve again 5 s after a failure, also after exit 3 (another ncode can hold your conversations for a while), but never after a usage error (exit 2); 10 starts within 10 minutes stop the restarts. None of this is verified on a real Linux system yet.
  - Without systemd or a user manager, or when linger is refused, ncode serve starts under `nohup` (with `setsid` when the system has it) and ncode tries to add an `@reboot` line to your crontab. It puts that line first, so the `PATH=`, `HOME=` or `SHELL=` lines of your crontab do not apply to it, and leaves your other lines as they are. When the crontab cannot be read or changed, the serve still starts but will not start again after a reboot; install says so.
  - ncode never replaces a `ncode.service` it did not write (install refuses: move that file away first), and switching methods tries to remove only ncode's own unit or line (switching from systemd to `nohup`, it removes the install record that described that unit with it, so `status` never names a service that is gone; when ncode's unit cannot be removed, or changed while install ran, install stops there with exit 1, removes that record only if the unit was disabled, and says what `ncode serve status` now shows).
  - `status` says which one is in use and whether systemd or another process runs the serve now.
  - The generated systemd unit and `@reboot` line do not copy the exports or the `PATH` of the shell that ran `ncode serve install`, so the commands the model runs may not find tools in `~/.local/bin` or from mise. Set the Shell setting (`shell.path`, in `/settings`) to your shell, keep Login shell (`shell.login`) on, and add those folders to `PATH` in that shell's login profile: ncode never runs `sh` as a login shell, and cron starts the serve with `SHELL=/bin/sh`.
  - A stop asked for while the serve is still opening the database (a backup, a migration and the recovery, up to 150 s after a start) waits for the opening, then closes. The unit's `TimeoutStopSec` and `ncode serve stop`'s wait cover that time plus the close, so `systemctl --user stop ncode.service` can take up to about 5 minutes in that case.
  - If the whole serve, ncode's helper processes included, is killed while it backs up the database before an upgrade (power loss, the out-of-memory killer), a later start can find `<id>.sqlite3` without its `<id>.manifest.json` in the `backups` folder beside the database. Every start that needs the upgrade then says ncode could not make a verified backup; move that one `.sqlite3` file out of the `backups` folder and start again. Hidden files left there (names starting with a dot) cost disk space only; ncode does not remove them.
  - Before you uninstall ncode on Linux, run `ncode serve status` and `ncode serve stop`. If `~/.config/systemd/user/ncode.service` starts with the line `# Written by ncode serve install; ncode replaces it.` and its `ExecStart=` names your ncode, run `systemctl --user disable --now ncode.service`, remove the file and run `systemctl --user daemon-reload`. With `crontab -e`, remove only ncode's own line, `@reboot <your ncode> serve --foreground >><its serve.out> 2>&1 # ncode serve` with the full paths ncode wrote; a line that only ends in `# ncode serve` is not enough. Leave linger and your other crontab lines as they are.
- On macOS, `ncode serve` stays in the foreground; `install` is refused. If the Mac app says ncode is open in a terminal while `ncode serve` is running, run `ncode serve stop` in another terminal, then reopen the app.
- Ctrl-C ends a foreground serve at once (its runs are marked interrupted at the next start). Use `ncode serve stop`. SIGTERM (what `ncode serve stop` sends) closes the serve in order: no queued prompt starts any more, and a message, retry or launch that reaches a session after the close began is refused with "ncode serve is closing, so this was not sent and nothing started. Send it again once ncode serve is back."; then the runs stop. SIGHUP does too, but only when both its input and its output are the terminal; under nohup, cron, systemd or with stdout redirected, SIGHUP is ignored.
- A serve that cannot finish recovering its data in time while it starts exits 1 with "ncode serve could not finish recovering its data in time." and "Run ncode serve again; if this repeats, check serve.log."
- The serve's provider settings are its own. The generated systemd unit and `@reboot` line do not copy your interactive shell's exports. The serve uses its own launch environment and, for names it lacks, loads `~/.secrets` by default or the file selected by `NCODE_ENV_FILE` or `SWARM_ENV_FILE`. An attached client's provider variables are not used.
- An attached `ncode` or `ncode -p` with `--model M` is refused (exit 2, `usage`): the serve applies no per-client model override. Pick the model with `/model`.
- An attached client's effort (`NCODE_EFFORT`, else `SWARM_EFFORT` when `NCODE_EFFORT` is unset) is compared when it is a valid effort-key format: a valid level other than the serve's own is refused (exit 2, `usage`); an invalid value is ignored, as without a serve. An empty `NCODE_EFFORT` does not fall back to `SWARM_EFFORT`. Unset both, or pick the effort with `/effort`.
- A folder named `serve` or `bridge` opens with `./serve` or `./bridge`.

Linux builds target x86_64 and arm64 with glibc 2.35 or later (Ubuntu 22.04+, Debian 12+); musl and Alpine are not supported. Starting with 1.1.0, the running service can verify that it is idle and belongs to the release being updated before accepting a restart.

## Visual companion

A saved or live session can serve a local web page that mirrors the same
session: header, run tabs, agents, the transcript stream, what is waiting for
you, and the timeline. Clicking in the page focuses the same thing in the TUI.
Open it from the `Ctrl+P` palette with `Open visual companion`; the status
notice then shows the URL long enough to copy it.

The page is served from `127.0.0.1` on a random port, and every path carries a
one-time token generated at startup, so nothing off this machine can reach it.
Set `SWARM_COMPANION=0` before launching to turn the companion off entirely.

![Visual companion rendering its fixture data](docs/superpowers/mockups/companion.png)

The page can be developed without a session: `apps/swarm_code_cli/priv/companion/index.html?fixture=1`
renders the bundled fixture, and `scripts/dev/companion_screenshot.sh <url> <out.png>` captures it headlessly.

Feature-library rows can open typed forms for workflow starts and schedule creation or
editing. Arrow keys cycle choices and booleans; Enter submits; Escape cancels. Rejected
values stay in the form with an error message. Settings have their own layer (see
Settings above).

The persisted service uses the guarded Foundation-to-Repo handoff, durable command
ledger, bounded projections, streamed deltas, and reconnect-safe request identity.
See the [persisted service checkpoint](docs/research/2026-09-09-persisted-service-checkpoint.md)
and [guarded Repo checkpoint](docs/research/2026-09-09-guarded-repo-checkpoint.md).

Run the fixed demo without starting a daemon or opening user data:

```sh
(cd apps/swarm_code_cli && MIX_QUIET=1 mise exec -- mix swarm_code.demo.plain --script complete)
```

It demonstrates conversation navigation, answering a question, failed-run Retry, agent Stop,
and detach. Output is append-only; the demo owns and cleans up its synthetic processes.

Build the guarded terminal candidate, then run the interactive demo in a terminal:

```sh
scripts/dev/check_terminal_port.sh
scripts/dev/run_terminal_demo.sh
```

The demo uses fixed synthetic conversations and the Carbon Navigator/Main/Composer
layout. Tab moves focus; Enter activates; Escape returns to content. Press `a`,
search for `Open question`, and press Enter to answer the pending question.
Question digits focus an option; Enter submits it. Outside the editor, `q`
detaches; an unsent draft shows Cancel/Confirm. Ctrl-Z remains editor undo.

Options are `--no-alt-screen`, `--ascii`, `--monochrome`,
`--ambiguous-width narrow|wide`, and `--reduced-motion`. `NO_COLOR` selects
monochrome. The launcher starts BEAM with `-noinput` so its user driver does not
compete with the native input owner. Non-TTY and `TERM=dumb` invocations reject
before terminal mode changes; use the plain demo in those environments.

The native writer has a separate restoration guard and supports resize and
external suspend/resume. Local macOS PTY checks cover cleanup after normal exit,
signals and writer failure. Full shell foreground-job control, native visual and
performance acceptance, and all four supported-target release gates remain open.
This demo does not connect to a daemon or load user data.

Export the synthetic UI as a cell preview gallery:

```sh
(cd apps/swarm_code_cli && mise exec -- mix swarm_code.demo.cells)
```

Open `index.html` in the printed directory under `_build/cell-previews/`. The command
creates 17 SVGs covering chat, swarm, consensus, research, narrow dialogs, and the
minimum-size fallback. These passive previews show the cell layout and Carbon colors;
they do not run a terminal, daemon, or provider. Each export gets a fresh directory.

The existing foundation gate covers canonical paths, identity, private directories, leases,
read-only schema admission, and verified backups. It is not a normal startup path.
Its current schema contract describes all 60 migrations at desktop `1be615c`
(desktop passes 79 and 80); a database from desktop pass 63 (53 migrations), pass 69
and CLI 0.1.0 (57), desktop 0.2.0 to pass 78 (58) or pass 79 (59) is backed up and
migrated through the contract's `forward_compatible` allowlist, and any other pending
or unknown migration is refused with one sentence
(a newer desktop's database names the CLI version to replace). The domain itself is
re-derived with `mix swarm_code.provenance.sync` (see AGENTS.md), now from desktop
`befc3d93` (desktop `main` after pass 90).

- [Approved CLI architecture](docs/superpowers/specs/2026-09-01-swarm-code-cli-design.md)
- [Foundation safety and macOS residual risk](docs/foundation-safety.md)
- [Current implementation and desktop parity audit](docs/research/2026-09-06-cli-parity-audit.md)
- [Current live harness gaps and completion criteria](docs/research/2026-09-07-live-harness-gaps.md)
- [Command discovery and local service checkpoint](docs/research/2026-09-08-command-service-checkpoint.md)
- [Renderer decision and verified source constraints](docs/decisions/tui-renderer.md)

Contributor checks: `mise exec -- mix precommit`. The Unicode terminal-width
source and generated tables can be checked offline with
`mise exec -- elixir scripts/dev/sync_unicode_width.exs --check` and
`python3 scripts/dev/sync_unicode_variants.py --check`. Both checks also run
as part of `precommit`. The native schema snapshot checks also run there, or
separately with `sh scripts/dev/check_schema_snapshot.sh`. Source builds require
a C11 compiler and Python 3 for these checks; the snapshot executable is bundled
under the daemon app’s `priv/native/` and never compiled at runtime.

The terminal Port candidate has a bounded Rust input parser, exact cell output,
credit-controlled wire protocol, restoration guard and Elixir terminal owner.
Run its separate checks with the pinned Rust toolchain, followed by the local
PTY suites (which create and clean up their own terminals and processes):

```sh
scripts/dev/check_terminal_port.sh
PYTHONDONTWRITEBYTECODE=1 python3 scripts/dev/test_terminal_port_pty.py
PYTHONDONTWRITEBYTECODE=1 python3 scripts/dev/test_terminal_demo_pty.py
```

The first command builds the debug executable, checks formatting, runs Rust tests,
and verifies the locked dependency license manifest. It keeps Cargo build/cache
output under `_build` and uses a repository-local
compiler if present, otherwise the pinned installed Rust toolchain. It installs nothing.
The parser bounds paste while reading, preserves packet boundaries and UTF-8, and
discards control strings. Legacy Alt punctuation from `!` through `/` and CSI-u
alternate-key/text extensions are currently unsupported. See the
[candidate design](docs/superpowers/specs/2026-09-06-guarded-terminal-port-design.md)
and [draw wire contract](docs/implementation/terminal-port-wire-v1.md).

- [Whole-app review (2026-10-11)](docs/research/2026-10-11-whole-app-review.md)
- [App hardening implementation spec](.specs/01_app_hardening_spec.md)

### Hardening pass (2026-10-13)

The pass in the spec above changed these behaviors:

- In `auto` mode, a command with quoted or escaped options is no longer treated as safe and asks first.
  The safety check fails closed and never uses a shell to parse the command.
- Workflow smoke checks reject forged structs, protocol-bearing values, JSON options that would create atoms
  and unsafe indirect forms. Built-in workflows still pass.
- Swarm and workflow child runs inherit the parent run's approval override, such as `ncode -p --approval read-only`.
- Each queued MCP tool call keeps one caller, one deadline and one cleanup across handshake, retry,
  timeout, reconnect and caller exit.
- `--plain` sessions give every request a fresh deadline, so long sessions no longer send already-expired requests.
- Human-readable `ncode config` output neutralizes terminal control bytes and bounds long values.
  `--json` output and stored values are unchanged.
- `ncode config record set --expect` checks the expectation's type and shape before doing anything else.
  Exit codes stay 0, 2, 3 and 4.
- Pasted text placeholders (`[Pasted text #N · L lines]`) survive undo/redo, selection deletes and Ctrl-X editing. The last 64 pastes are kept.
  If expanding pastes on send would exceed 256 KiB, the whole send is refused: `The message is over 256 KiB.`
- Joining Unicode sequences, such as Arabic lam-alef followed by a tab, and regional-indicator flag pairs measure and wrap consistently.
  A bracketed paste split across reads keeps its arrow-key bytes and never becomes scrolling. Repeated arrows outside a paste still scroll.
- Queued prompts stay with their conversation. Switching conversations neither starts nor drops them; each starts once when its own conversation's turn ends.
  After 8 failed start retries, 250 ms apart, the notice is `The queued prompt could not start.`
- Quit waits for background commands already being killed in the background, within the existing 15-second cleanup budget.
  If they do not finish in time, the log says `background reapers did not finish before shutdown deadline`.
- The status rate-limit item updates from the provider's real rate-limit headers. Run totals include usage that arrives after a run ends.
- In unsaved (live) sessions, Enter or `o` on a tool row opens its full output instead of failing on the detail reference.
- Workflow host `read_file` accepts only regular files (`Error: not a regular file`) and refuses files over 5,000,000 bytes (`Error: file exceeds 5000000 bytes`).
  It reads in 64 KiB chunks and returns at most 200,000 characters (graphemes).

The 2026-09-01 source authorization, MIT license, and NOTICE terms are recorded in
[`SOURCE_AUTHORIZATION.md`](SOURCE_AUTHORIZATION.md), [`LICENSE`](LICENSE), and [`NOTICE`](NOTICE).
The current desktop does not take the shared lease. Since its pass 76 it refuses to start
while a live CLI session owns the data (it only reads `instance_owner.json`), but concurrent
desktop/CLI operation is still not supported; follow the shutdown order in the safety note.


The live runtime component is `SwarmCode.Daemon.Runtime.Run` in the daemon app.
It is a building block for the full harness, not a canonical database startup
entrypoint. Focused integration tests run real HTTP streaming and file/shell
operations without remote API calls:

```sh
mise exec -- mix test apps/swarm_code_daemon/test/swarm_code/llm \
  apps/swarm_code_daemon/test/swarm_code/tools \
  apps/swarm_code_daemon/test/swarm_code/daemon/runtime/run_test.exs
```

The daemon application now owns the provider capability cache and a bounded run
supervisor, so submitted runs can outlive their client. Run also supports a
separate acknowledged canonical event sink: model/tool admissions, complete
outcomes, approvals and terminal events are recorded before dependent effects
or completion are published. This component belongs to the transient runtime.
Saved sessions use the extracted Domain engine and guarded Repo instead.

The client can display actual approval arguments, page transcript details and
reasoning, and represent unknown progress. The development launcher uses the real
daemon adapter; `swarm_code.demo.*` continues to use synthetic data.
See the [runtime/sink checkpoint](docs/research/2026-09-07-canonical-sink-checkpoint.md)
for exact verification and remaining scope.
The subsequent [directory and codec checkpoint](docs/research/2026-09-07-directories-codec-checkpoint.md)
adds production directory ownership/locks and a strict pure client wire codec.
The saved launcher now provides guarded database startup, command persistence,
and history across restart. The packaged release is installed with the one-line
installer (see [Install](#install)).

The CLI now also includes a bounded local Unix-socket service listener, strict
capability and nonce admission, reconnect-safe request identities, watch
sequence credit, typed snapshot/command transport tests, the six-mode slash
command registry and renderer-native slash completion. Custom project/global
Markdown commands are loaded with confinement, size, UTF-8, front-matter and
exclusive-write checks. The listener does not start with the application; the
development launchers explicitly own it with their selected backend. Socket
acceptance tests cover approvals, file editing, shell verification, final output,
and reconnect. The saved PTY smoke also verifies transcript recovery after a
second launcher process starts.

The [live harness plan](docs/superpowers/plans/2026-09-06-live-coding-harness.md)
tracks persistence, daemon/client service, real TUI wiring, advanced desktop
capabilities and packaged releases. Component tests do not close those gaps.

The live terminal smoke test runs entirely against a loopback HTTP provider:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 scripts/dev/test_live_session_pty.py
PYTHONDONTWRITEBYTECODE=1 python3 scripts/dev/test_saved_session_pty.py
```
