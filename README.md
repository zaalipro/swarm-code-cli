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

ncode 1.0.0 runs on macOS 15 or later on Apple silicon; it is not signed by
Apple. The installer downloads the release from code.llmotions.com, checks its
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
stay with the composer (the full table is `docs/keybindings.md`, `?` in the
TUI):

| Key | In the composer |
| --- | --- |
| letters | always type |
| Enter | send; pressed while the conversation loads, it sends once it has loaded (unless the draft changed). While this conversation's chat turn runs, a message goes to that turn (marked "→ to the running turn") or waits behind it ("queued"); a `/swarm`, `/plan`, `/consensus` or workflow starts at once beside it. On the `/` list Enter takes the highlighted command like Tab: one without an argument runs (`/com` Enter runs `/compact`), one that needs text waits after `/<name> ` (`/consens` Enter) |
| Ctrl-S | a message that names a *workflow* (the word is highlighted, outside backticks) goes as `/create-workflow <text>`; Ctrl-S sends that one as a plain message |
| Ctrl-O, Ctrl-J, Shift-Enter | new line |
| Ctrl-X | edit the draft in `$VISUAL` / `$EDITOR` (else `vi`) |
| Esc | stop the turn that is streaming (or was just sent); close the top dialog or list first |
| Ctrl-C | close a dialog, else clear the draft (Ctrl-Z brings it back), else stop the turn (also the one Enter has just sent); a press that did one of these never quits. With nothing left to do, twice in 1.5 s quits (it asks when runs are live) |
| Tab | complete a `/command` or an `@path`; while a turn runs, queue the draft |
| Up / Down on an empty draft | walk the prompts sent in this conversation |
| PgUp / PgDn, Ctrl-U / Ctrl-D (empty draft) | scroll the transcript |
| Ctrl-T | select mode: `j`/`k` move, Enter opens, `y` copies, Esc or Ctrl-T back |
| Ctrl-P | palette: conversations, runs, features, the model |
| Ctrl-N | the next approval or question waiting |
| Ctrl-F (or Ctrl-Space) | hint mode: a badge before every agent in the side panel; its letter opens that agent's overlay, a digit shows a run (`0` all runs), Ctrl-F again is Ctrl-N, Esc cancels. Hint keys never answer a request; Ctrl-F also works over an approval card, and the letter opens the overlay whose band answers it. Ctrl-F is not forward-char; Right moves the caret |
| Ctrl-B | the side panel: full, compact, hidden (under 120 columns: the strip or off); `/panel full\|compact\|hidden` sets it, and the choice is kept in `cli.json` beside the database |
| `y` `Y` `A` `d` `D` `n` | on an approval: once, this run, always this command family, deny, deny and stop, next |
| mouse wheel | scrolls the pane under the pointer: the transcript, the side panel, the agent overlay, the pager (three lines a notch). Off by default (the wheel still scrolls through alternate scroll); `/mouse on` (kept in `cli.json`; `NCODE_MOUSE=0\|1` or `SWARM_MOUSE=0\|1` overrides it) sends wheel reports to ncode, and Shift-drag (Option-drag in Terminal.app and iTerm2) still selects text |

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
empty, Enter shows every line and Enter again folds them back. The client
answers some slash commands itself: `/new`
(`/clear`), `/resume` (pick a conversation), `/approval read-only|auto|full`
(bare: a picker of the three, the current one checked; every change of the mode,
from here or anywhere, is said in the chat as "Approvals: auto → full access"),
`/panel full|compact|hidden`, `/diff [on|off]` (tool rows with or without their
diffs and previews), `/theme [dark|light]` (switches at once; `NCODE_THEME` or `SWARM_THEME`
still wins at the next launch), `/mouse [on|off]`, `/trust`, `/queue <text>`, `/help`
and `/quit`; `/panel`, `/diff`, `/theme` and `/mouse` are kept in `cli.json`.
Typing `/` lists every command above the composer. The project's approval mode is the desktop's and is always on
the status line: a new project is read-only until `/trust`; in `auto`, edits and
safe commands (`ls`, `git status`) run by themselves and other commands ask (an
unquoted `~` or glob character also asks). A request that waits in another
conversation of the session rings or notifies while the terminal is unfocused,
naming the conversation.
Quitting stops the runs of every conversation of the session (the confirmation counts them
all and says how many are in other conversations) and prints a short summary that lists the
runs it stopped, naming the conversation of those from other conversations, and a
`ncode --resume <id>` hint for the conversation. Logs go to `~/Library/Logs/SwarmCode/cli.log`, never
to the terminal; a session that closes on "the daemon connection closed" says why there. A second `ncode` on the same database exits with status 3
and one sentence naming the first one's process; a Ctrl-C outside the full-screen
view (while it starts, during `-p`, after the summary) simply ends the program.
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
- `--model M` (or `provider/model`) answers with another model for this session
  only; nothing is written to the providers or the conversation.
- `-p PROMPT` runs one turn in a new conversation (add `-c` or `--resume ID` to
  continue one) without the full-screen view and prints the answer
  as it streams (`-p -` reads the prompt from stdin). The project's approval mode
  applies; anything that would still need a person is denied, and a line on
  stderr says what (and, in full access, that nothing asks). A question stops the run. A swarm or workflow the
  run launches (a workflow's own continuation too) is followed to its end and named on stderr; a paused
  workflow ends the wait with a line that says `ncode --resume ID`, then `/resume-run`. `--json` prints one object at the
  end instead: `conversation_id`, `run_id`, `state`, `reason`, `text`, `error`,
  `question`, `denied`, `runs` (every run followed: `id`, `kind`, `state`, `title`, `parent_run_id`,
  `launched`, `error`), `exit_code`; `state` is that of the first run that did not finish.
- `-p … --image PATH` attaches an image to the prompt (PNG, JPEG, GIF or WebP
  inside the project folder; repeat it, up to 4) and `-o FILE` (`--output-last-message`)
  also writes the final answer to `FILE`. Relative paths are the ones of the
  directory the command ran in. A run whose answer cannot be read in full exits `1`
  with the reason `answer_incomplete`, and prints the partial text.
- `--add-dir DIR` lets the agents read another folder, read-only and for this
  session only (repeat it, up to 8; it works with the full-screen view and with
  `-p`). `/add-dir <folder>` adds one while ncode runs. Agents read files there by
  their absolute path; edits and commands stay in the project folder.
- `/btw <question>` asks a follow-up about the last finished run: it is threaded
  under that run in the transcript, with the run's result (a workflow's summary)
  in context, and it refuses while a turn is running or when nothing has finished.
- `ncode update [--yes]` downloads the hosted installer
  (`https://code.llmotions.com/install.sh`, which checks the SHA-256 of what it
  downloads) and runs it. On a terminal it asks first; without one it needs
  `--yes`. A database from a newer ncode is refused with "Run: ncode update".
- `ncode acp` is an [Agent Client Protocol](https://agentclientprotocol.com) (v1)
  agent on stdin and stdout, for editors such as Zed: text prompts, answers
  streamed as they are written, and cancel (`session/cancel`). One prompt runs at
  a time; images, `mcpServers` and `loadSession` are not supported. Approvals
  follow the project's approval mode like `-p`: what would need a person is denied.
  Logs go to `cli.log`, never to stdout.
- Closing the terminal (SIGHUP) with runs still going does not stop them: they
  keep going without a screen until they finish, wait for you (an approval or a
  question) or are paused, and then ncode quits. Ctrl-C still asks "Stop N live runs?" and
  SIGTERM still stops them. Attached to ncode serve, an attached `-p` stops no run on SIGHUP or SIGTERM: the runs keep going in the serve.
- A workflow's `await_user` gate shows as a question card in the full-screen view
  and can be answered there and with the feature commands; under `-p` it ends the
  run with exit `1` and the reason `question_asked` (the question is in the
  summary). Typing `/` lists the custom commands, the workflows and the builtin
  `/init` along with the builtins. In a custom command's body `$ARGUMENTS` is
  everything typed after the command and `$1` to `$9` its words one by one (a
  quoted phrase is one word, a missing one is empty).
- `--plain` is the line presenter for pipes, CI and SSH (one command per line,
  `help` lists them); it is chosen by itself when stdin or stdout is not a
  terminal. `--ndjson` prints one JSON record per line.
- Exit codes: `0` done, `1` the run (or one it launched) failed or was stopped,
  or a workflow is paused, `2` usage, `3` startup refused (another instance holds
  the database, no provider, an incompatible schema: one line says which), `129`
  and `143` closed by SIGHUP or SIGTERM (SIGTERM stops the live runs and the session
  closes first; SIGHUP lets them finish first, as above; a second signal a second or
  more later halts at once). Attached to ncode serve, `143` and `129` stop no run.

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
| `usage` | A bad flag, a missing value or an empty prompt on stdin. |
| `unknown_model` | `--model` names a model no provider has. |
| `conversation_not_found` | `--resume` names no conversation of this project. |
| `conversation_ambiguous` | `--resume` matches several conversations. |
| `invalid_project` | The project directory cannot be opened. |

Exit `1`, the session or the run failed:

| Reason | Meaning |
| --- | --- |
| `unexpected_error` | `ncode` stopped on an error it did not expect. |
| `session_unavailable` | The saved session or the conversation could not be opened. |
| `session_closed` | The session closed before the run finished. |
| `prompt_not_sent` | The prompt was refused (for example `/settings` needs the full-screen view). |
| `conversation_busy` | The conversation still has a turn running; use `--new`. |
| `run_not_started` | The prompt started no run. |
| `answer_incomplete` | The run finished, but its answer could not be read in full (the partial text is printed). |
| `output_not_written` | `-o FILE` could not be written; the answer was printed as usual. |
| `run_failed` | A run, or one it launched, failed. |
| `run_stopped` | A run was stopped by someone else. |
| `run_interrupted` | A run was interrupted. |
| `run_paused` | A run is paused; `-p` does not resume it. |
| `paused_workflow` | A workflow is paused (provider down or paused by hand); `ncode --resume ID`, then `/resume-run`. |
| `max_turns` | `--max-turns` stopped the run. |
| `max_budget` | `--max-budget-usd` stopped the run. |
| `denied` | `--fail-on-denied` and a tool call was denied, or eight approvals were denied. |
| `approval_required` | An approval nobody could give stopped the run. |
| `question_asked` | The run asked a question and nobody could answer; `question` holds it. |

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
(the picker), `/approval`, `/trust`, `/queue`, `/panel`, `/diff`, `/theme`,
`/mouse`, `/help` and `/quit` are answered by the client.
`/attach <image-path>` stages a confined project image for the next saved
message; the attachment is consumed when that message starts. `/btw <question>`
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

Secrets are read from stdin only (an argument is refused with the sentence that says
so). While a `ncode` session is open, settings stored in the database are changed
in that session (`config set` exits 3 and says which process holds it); terminal
settings (`cli.json`) can always be set. Exit codes: 0 done, 1 failed, 2 usage or an
invalid value, 3 startup refused, 4 changed elsewhere (`--expect`).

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
`c057a514` (desktop 1.0.0 on `main`).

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
