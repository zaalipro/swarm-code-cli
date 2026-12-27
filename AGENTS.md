# AGENTS.md

Guidance for coding agents (Claude Code, Codex, jcode) working in this repository.
Claude Code reads this file directly when the project has no `CLAUDE.md`; do not add a
`CLAUDE.md`, `.claude/CLAUDE.md` or `CLAUDE.local.md`, they would stop this file from loading.

## What this is

Product name (v1.0.0): **ncode**, lowercase; the installed command is `ncode`
(`rel/overlays/bin/ncode`), with `swarmcode` and `swarm-code` kept as deprecated aliases that
exec it. Internal names are unchanged on purpose: modules (`SwarmCode.*`, `SwarmCodeCLI.*`), OTP
apps and the release (`swarm_code_*`), Mix tasks, the data folder
`~/Library/Application Support/SwarmCode`, `swarm_code.db`, the logs, `.swarm_code/`, the desktop
bundle id `com.zaali.swarmcode`, the `SWARM_*` names the release reads, the cli.log `SwarmCode:`
prefixes and the export format `swarmcode-settings` (import also takes `ncode-settings`). The
launcher and the provider-file loader copy `NCODE_X` over `SWARM_X` (NCODE first, SWARM the
fallback; the list is in both files, pinned by `entry/ncode_alias_test.exs`). Model-facing and
other strings inside provenance-ledger files still say SwarmCode until they are recorded as
provenance patches.

SwarmCode CLI: a standalone, local-first Elixir/OTP umbrella that gives the SwarmCode domain a
full-screen terminal UI, an append-only plain presenter and headless commands. It shares the
canonical SQLite database with the macOS desktop app (`~/dev/swarm-code`, a read-only reference;
never modify that repo). The approved architecture is
`docs/superpowers/specs/2026-09-01-swarm-code-cli-design.md`; the renderer decision (ExRatatui
rejected, project-owned Rust port adopted) is `docs/decisions/tui-renderer.md`.

Toolchain is pinned by `.tool-versions` through mise (Erlang 28.4.2, Elixir 1.18.4-otp-28,
Rust 1.101.0). Run every Mix command as `mise exec -- mix …` from the umbrella root unless a
command below says otherwise. Native builds also need `cc` (C11), `python3`, and on macOS
`/usr/bin/clang` plus `codesign`.

After completing changes, install both the CLI (`scripts/install.sh`, then `rm -rf _build/prod`
before the next `mix test`) and the desktop app (`cd ~/dev/swarm-code && MIX_ENV=prod mix
assets.deploy && MIX_ENV=prod mix desktop.installer`, then copy `_build.noindex/prod/ncode.app`
to `/Applications/ncode.app`).

## Commands

| Task | Command |
| --- | --- |
| Fetch deps | `mise exec -- mix setup` |
| Build the Rust terminal port (required before any real TUI launch or release) | `scripts/dev/check_terminal_port.sh` → `_build/terminal-port/debug/swarm-terminal-port` and the release build releases ship, `_build/terminal-port/release/swarm-terminal-port` (pass 89a; `test_terminal_port_pty.py` runs every test against both, the other PTY suites and the dev launchers use the debug one); also runs `cargo fmt --check`, `cargo test --locked` and the license-manifest check; installs nothing |
| Full contributor gate | `mise exec -- mix precommit` (runs in `MIX_ENV=test`: format check, `compile --warnings-as-errors`, `deps.unlock --check-unused`, all tests, provenance verify, `provenance.sync --check`, schema-snapshot check, Unicode source checks) |
| All tests (authoritative, ~15 min, three apps in-process) | `mise exec -- mix test` |
| One file or one test | `mise exec -- mix test apps/swarm_code_core/test/swarm_code/protocol/chunk_buffer_test.exs:6` |
| Format | `mise exec -- mix format` |
| Regenerate the keyboard reference after touching the binding table | `(cd apps/swarm_code_cli && mise exec -- mix swarm_code.keymap --write)`; `--check` verifies. Not part of precommit |
| PTY suites (create and clean their own terminals) | `PYTHONDONTWRITEBYTECODE=1 python3 scripts/dev/test_terminal_port_pty.py`, `test_terminal_demo_pty.py`, `test_live_session_pty.py`, `test_saved_session_pty.py` |
| Plain demo (no daemon, no user data) | `(cd apps/swarm_code_cli && MIX_QUIET=1 mise exec -- mix swarm_code.demo.plain --script complete)` |
| Interactive fake demo | `scripts/dev/run_terminal_demo.sh` (synthetic data; it never answers a prompt) |
| SVG cell gallery | `(cd apps/swarm_code_cli && mise exec -- mix swarm_code.demo.cells)` → `_build/cell-previews/` |
| Real saved session (canonical DB, resumes latest conversation of `SWARM_PROJECT_ROOT`) | `scripts/dev/run_saved_session.sh` |
| Real unsaved session | `scripts/dev/run_live_session.sh` |
| Headless session, one command per line on stdin | `scripts/dev/run_plain_session.sh [--ndjson]` |
| Release / install | `scripts/dev/build_release.sh` → `_build/prod/rel/swarm_code_cli`; `scripts/install.sh` installs `ncode` |
| Package a release (pass 89a) | `scripts/dev/package_release.sh [RELEASE_DIR [OUT_DIR]]` → `_build/package/ncode-<v>-<os>-<arch>.tar.gz` and its `.sha256` line (after `build_release.sh`; `rm -rf _build/prod` before the next `mix test`) |
| Serve smoke (scratch HOME, loopback model, `env -i`) | `scripts/ci/serve_smoke.sh _build/prod/rel/swarm_code_cli` (refused while the ncode app is open on the Mac; any release tree works, the CI passes the unpacked archive); its helpers are checked by `entry/pass89a_ci_scripts_test.exs` |
| Packaged entry points | `bin/ncode [DIR] [--new\|--continue\|--resume ID] [--model M] [--add-dir DIR] [-p PROMPT [--json] [--image PATH] [-o FILE]] [--plain [--ndjson]]`, `bin/ncode update [--yes]` (runs the hosted installer; `NCODE_INSTALL_URL` points it elsewhere for tests) and `bin/ncode acp` (`Release.Acp`, an Agent Client Protocol v1 agent over stdio: stdout is the protocol, logs go to `cli.log`; each prompt is one `Headless.run` `--json` turn whose group leader is an in-memory IO server and whose answer is the one-shot's own typed `sink` events; stdin is read in bounded chunks, one message at a time); the launcher validates flags in bash (usage exits 2 before any VM), the TUI is `bin/swarm_code_cli start` with `SWARM_RELEASE_TUI=1`, `-p`/`--plain` are `bin/swarm_code_cli eval 'SwarmCodeCLI.Release.main(System.argv())' …`; `-p` starts a new conversation unless `-c`/`--resume`/`SWARM_CONVERSATION` names one (pass 71). Exit codes 0 done, 1 failed, 2 usage, 3 startup refused, 4 changed elsewhere (`ncode config`), 129 SIGHUP, 143 SIGTERM (cli020 B9); `-p --json` and stream-json name the cause of a non-zero exit in `reason` (`Release.Reasons`, pass 76) |
| Settings (pass 74) | `ncode settings [QUERY]` opens the layer (`/settings`, F2); `ncode config help` lists the headless commands (`list/get/set/reset/keys/path/records/record/secret --stdin/search/mcp/export/import/doctor`) |
| Re-derive the desktop domain | `mise exec -- mix swarm_code.provenance.sync --ref <desktop sha>` (read-only `git` on `~/dev/swarm-code` or `$SWARM_CODE_UPSTREAM`); `--check` verifies (in precommit) |
| Re-pin a hand-edited ledger file outside the sync mappings | `mise exec -- mix swarm_code.provenance.repin <path> …` |

Providers (pass 70, decision D3): the database's providers and the conversation's own choice
decide the model, exactly like the desktop (`Providers.effective_model/2`). `SWARM_*` never
create provider rows or rewrite a conversation; only when the database has no usable provider at
all does the first run create one row from `SWARM_MODEL`/`SWARM_BASE_URL`/`SWARM_API_KEY` and say
so (a toast in the TUI, a stderr line headless). `ncode --model M` (env
`SWARM_MODEL_OVERRIDE`, set only by the launcher) is an in-memory session override applied at
each `Engine.start_*`; an explicit `/model` ends it. The launchers load only `SWARM_*`,
`NCODE_*`, `OPENAI_*` and `ANTHROPIC_*` from `~/.secrets` (or `NCODE_ENV_FILE` /
`SWARM_ENV_FILE`), never the whole file, and
the synced engine scrubs secrets from model-run shells. Logger output goes to
`~/Library/Logs/SwarmCode/cli.log` (0600, rotated; XDG state on Linux), never to the tty. On
macOS quit the desktop app before a saved session; they cannot share the database.

### Test gotchas

- Only the umbrella-root `mix test` is trustworthy. `mix test` inside an app directory, or
  `mix cmd --app swarm_code_daemon mix test`, fails or does not compile because cross-app test
  support modules are missing from the code path. Use those only for subsets that avoid
  cross-app test files.
- `demo/cells_test.exs` fails when `MIX_QUIET=1` is exported in the shell that runs the suite
  (the child `mix` prints nothing). Unset it.
- `ui/renderer/locked_branch_test.exs` fails whenever `_build/prod` exists (after
  `build_release.sh`; `rm -rf _build/prod` before the next `mix test`) or inside a git worktree
  whose `deps` is a symlink. A green suite means: no `_build/prod`, no `MIX_QUIET`, and a main
  checkout or a worktree prepared as below. New release tests go under
  `apps/swarm_code_cli/test/swarm_code_cli/entry/`: `test/swarm_code_cli/release/` is one of
  that test's conditional paths and must not exist.
- Git worktrees (cli020 §4.1): clone, never symlink, from the main checkout before the first
  compile (APFS copy-on-write, so a worktree costs no disk until it diverges):

  ```sh
  git worktree add ~/dev/swarm-code-cli-wt/<name> -b <branch> main
  cd ~/dev/swarm-code-cli-wt/<name>
  cp -cR /Users/zaali/dev/swarm-code-cli/deps ./deps
  cp -cR /Users/zaali/dev/swarm-code-cli/_build ./_build      # includes _build/terminal-port
  mkdir -p apps/swarm_code_daemon/priv
  cp -cR /Users/zaali/dev/swarm-code-cli/apps/swarm_code_daemon/priv/native apps/swarm_code_daemon/priv/native
  rm -rf _build/prod
  mise exec -- mix compile                                    # warning-free before you start
  ```
- Run test files as `env -u MIX_QUIET mise exec -- mix test <file>`, one app per call.
- Nothing hits a remote API: LLM and tool tests use a loopback HTTP server, and every schema test
  builds fixture databases under `apps/swarm_code_daemon/priv/schema/fixtures`, never the real one.
- `mix test` with files of two apps in one call fails ("paths given to mix test did not
  match"): run one call per app.
- The plain-demo golden `apps/swarm_code_cli/test/fixtures/plain/three_run_output.txt` is
  regenerated from `SwarmCodeCLI.Demo.Plain.run(:complete, …)` whenever the fake script changes.

## Architecture

Three umbrella apps with deliberate ownership boundaries (`apps/*/mix.exs`):

- **`swarm_code_core`**: small and dependency-light. `SwarmCode.Protocol.*` is the client/daemon
  wire (length-prefixed versioned JSON frames, envelopes, scope, `JsonLimits`, service
  handshake/request), `SwarmCode.Commands` the slash-command registry, and
  `SwarmCode.Governance.Provenance` the extraction audit.
- **`swarm_code_daemon`**: the domain extracted from the desktop app plus the daemon shell.
  `SwarmCode.Domain.*` is the desktop lineage, re-derived from desktop `e88799d7` (pass 96, settings, MCP, files and search; before it `cd7606fe`, pass 95, swarms you can undo and stop, `20596629`, pass 94, long work survives, `3ec50609`, pass 93, approval texts and crash reports, `176afd23`, pass 92, reliability fixes, `8f97fff2`, pass 91, archived sessions, desktop 1.2.0, `d243360c`, `dd14ba55`, `488189e4` and `c365d484`, the hardening waves, `befc3d93`, desktop `main` after pass 90, `3759a698`, desktop 1.1.0 with the SSH update safeguards, `32305e19`, the Linux catalog, and `32451687`, the Linux isolation, then `c057a514`, desktop 1.0.0 on `main`, then `b2982d0f`, desktop `main` after pass 87, then `f294ff0a`, desktop `main` after pass 86, then `1be615c9`, desktop passes 79 and 80, then `591f7072`, desktop pass 78, then `344acc2d`, desktop 0.3.0, then `3c53871d`, pass
  77 final, branch `r1019/Dint`, CLI review 1019, then `86f0d083`, the integration commit, `68bc97cd`, pass 76, `2552de92`, `04baeb1c` and `a93d6d8e`, pass 74, CLI 0.2.1 and 0.2.2, and
  `7b8f379f`, pass 72, CLI 0.2.0) by `mix swarm_code.provenance.sync`; CLI-local files (`domain/runtime.ex`, `paths.ex`,
  `notifications.ex`, `pub_sub.ex`, `feature_catalog.ex`, `html.ex`,
  `engine/pending_interactions.ex`, `engine/credentials.ex`, `tools/agent_title.ex`) are never synced (Ecto SQLite Repo via vendored `exqlite`,
  conversations, `Engine` with run/agent supervisors, LLM adapters, tools, workflows, research,
  scheduler, MCP, settings). `SwarmCode.Daemon.*` wraps it: `FoundationGate` (canonical paths,
  process identity, private directories, signed macOS desktop detector, `CrossAppLease`, audited
  `Schema.Contract` probe, verified backup gate), `RepoLauncher`, and `Service.*` (owner-only Unix
  socket `Connection`, `RequestRouter`, `CommandDispatcher`, durable `CommandLedger`
  (`PersistedBackend` prunes it at start and then every hour on its own timer, 5,000 rows a
  pass, as owned work; `terminate/2` cancels the timer),
  `PersistedBackend` for saved sessions vs `LiveBackend` for unsaved ones, projections).
  `Daemon.Boot` is the desktop's `Bootstrap` (interrupted runs, seeded providers, MCP, research
  sweep, attachment prune, delayed isolation sweep; never the Scheduler, which the desktop
  owns) and `Daemon.Shutdown` its `Quit` (stop runs, kill background commands, wait for the
  flush, stop run/research/MCP/LSP subtrees): quitting a session that owns its storage stops the runs of every
  conversation, not only the one on screen (a session attached to ncode serve stops none).
  `domain/runtime.ex` starts the domain's children, including `Tools.BackgroundProcs`,
  `Hooks.TaskSupervisor` (every tool call's post-hook needs it), the `OSProcess.Guards` registry
  (hook guardians; without it a hook tree runs untracked) and `LSP.Supervisor`.
  `Daemon.Runtime.Run` is the transient in-memory runtime the live launcher uses; saved sessions go
  through `Domain.Engine` and the guarded Repo. The socket listener never starts with the
  application; launchers own it. A custom Mix compiler (`:schema_snapshot`, top of
  `apps/swarm_code_daemon/mix.exs`) compiles the C helpers and the macOS helper into
  `priv/native/` (gitignored).
- **`swarm_code_cli`**: the client. `SwarmCodeCLI.UI.*` is a renderer-neutral pipeline:
  `DataSource` (`Daemon` socket transport or `Fake`) → typed `DTO`/`Delta` → `Reducer` (pure;
  owns only focus, scroll, drafts, layout, modal state, subscriptions) → `State` → `Projector`
  (pure; `State` → `Scene` plus opaque action targets) → `Paint` (Scene → bounded cell `Plan`) →
  `Renderer.RatatuiPort` (Elixir owner of the Rust process in `native/terminal_port`, credit-
  controlled wire in `docs/implementation/terminal-port-wire-v1.md`). Input flows Rust decoder →
  `UI.Input` → `Keymap` (one table, `Keymap.Bindings`) → `Action`. `SafeText` and `Width`
  (Unicode 17 tables) gate every string that reaches the terminal. Sibling presenters: `Plain.*`
  (append-only stdin/stdout), `Companion.*` (localhost web mirror served from `priv/companion`),
  `Demo.*` (synthetic fixtures), `Release` (packaged entry point). `Fake.*`, `Demo.*`,
  `UI.Fixtures` and the `swarm_code.demo.*` Mix tasks are compiled for `:dev` and `:test` only
  (`apps/swarm_code_cli/mix.exs`, `elixirc_paths(:prod)`; nothing else in `lib` may name them,
  the prod compile proves it: `MIX_ENV=prod mix compile --warnings-as-errors`, then `rm -rf
  _build/prod`). `scripts/dev/*_session.exs` are the launchers that wire daemon, data source
  and renderer together; `run_live_session.sh` is dev-only (a weaker tool policy than ncode,
  not the product path) and `Daemon.Runtime.RunSupervisor` is started by its tests, not by
  the application.
  `app_boundary` (pass 77, C-ARCH-6): `r1019_app_boundary_test.exs` in the daemon's tests pins
  which test files cross between the daemon and the CLI app; a new crossing test belongs in the
  release app.

Invariants that the code base defends and tests pin:

- Renderer structs and native key names never enter core, the reducer or persisted state.
- Reducer and projector are pure; clocks, identifiers and external facts come from the owner.
- Clients never make policy or liveness decisions; approvals are server-side compare-and-set.
  An approval row (`RunServer.pending_interactions/1`, CLI-local projection) names the waiting
  **op** node; its decisions are `approve` (`y`), `approve_run` (`Y`, the engine's `:always`),
  `always_prefix` (`A`, the server's own command family, never the client's), `deny` (`d`) and
  `deny_stop` (`D`). The project's approval mode and trust are the desktop's: a new project is
  `read_only` until `/trust`; `/approval read-only|auto|full` changes it (Shift-Tab in the
  composer cycles them), and like the desktop's `set_approval_mode` any manual pick also marks
  the project trusted (`Daemon.Service.ApprovalPick`, cli020 fix S3), saying so: `Approvals:
  read-only → auto · this project is now trusted` (the client's one Shift-Tab notice, fix U1,
  appends that remark when the answer's text contains `trusted`; keep the word). In `read_only` every write and command asks with the card's `y once ·
  d deny` (desktop pass 72 F1; the row's `allowed_decisions` are `approve`, `deny`, `deny_stop`
  and it carries `approval_mode`), headless counts the denials (`--fail-on-denied`). In `auto`,
  writes and `:safe` commands (`ls`, `git status`) run without asking and other commands ask.
  `ncode -p --approval read-only|auto|full` runs that session's runs in the mode (F8's
  `approval_mode:`, in memory; `auto`/`full` refused with exit 3 in an untrusted project). The
  project's `.swarm_code/config.json` `permissions` (`allow`/`ask`/`deny`, F10's
  `Engine.Rules`, trusted projects only) are decided before the mode.
- Runtime input never selects modules or creates atoms; JSON and text have byte, count and
  nesting ceilings that return errors rather than truncating.
- The canonical database is never reset, recreated or repaired. An unknown schema fails closed
  with `StartupError{code: :schema_incompatible}`. The domain is synced to desktop `4c7c577a`
  (desktop 0.2.0), re-synced to `7b8f379f` (desktop pass 72, no migration), then to `a93d6d8e`
  (desktop pass 74, CLI 0.2.1 and 0.2.2, no migration), then to `68bc97cd` (desktop pass 76, no
  migration), then to `86f0d083` and `3c53871d` (desktop pass 77, no migration) and `344acc2d` (desktop 0.3.0, no migration) and `591f7072` (desktop pass 78, no migration), then to `1be615c9` (desktop passes 79 and 80, two migrations), then to `f294ff0a` (desktop `main` after pass 86, pass 83 B6, no migration), then to `b2982d0f` (desktop `main` after pass 87, no migration) and `c057a514` (desktop 1.0.0, no migration), then to `32451687`, `32305e19` and `3759a698` (desktop 1.1.0, no migration) and `befc3d93` (desktop `main` after pass 90, no migration), then to `d243360c` (hardening waves 1 to 3, one migration) and `8f97fff2` (pass 91, one migration), `176afd23` (pass 92, no migration), `3ec50609` (pass 93, no migration) `20596629` (pass 94, no migration) `cd7606fe` (pass 95, no migration) and `e88799d7` (pass 96, no migration); its schema contract is
  `desktop-8f97fff` (62 migrations, `apps/swarm_code_daemon/priv/schema/desktop-8f97fff.json`),
  and `forward_compatible` lets the CLI run `20261015000004`, `20261016000001`,
  `20261016000002`, `20261017000004`, `20261018000001`, `20261124143329`, `20261125051910`,
  `20261222000000` and `20261223120000` itself after the verified backup.
  `mix swarm_code.provenance.drift` (in `mix precommit`; `--strict` in
  `scripts/dev/build_release.sh`, override `NCODE_ALLOW_DRIFT=1`) fails when the desktop's `main`
  has migrations the pin lacks: re-pin (sync, contract, manifest) before any release; the
  desktop's `mix ncode.cli_lockstep` is the same check from the other side.
  `Schema.Gate.admit_migration/2` refuses any other pending
  migration ("Open the SwarmCode app once to upgrade the database") or a database ahead of the
  manifest (`Schema.Refusal` holds both sentences). A database file (or its `-wal`/`-shm`) of
  this user whose mode is not 0600 is refused first, in `Schema.Probe`, with its own sentence
  and `chmod 600 <path>` (`Schema.Refusal.database_mode/1`, cli020 fix S4; the launcher's
  `PersistedSession.startup_words/3` lists it). When the desktop repo gains migrations,
  re-pin: sync the domain (`mix swarm_code.provenance.sync --ref <sha>`, which brings the
  migrations), add a `Schema.Contract` entry for the commit, regenerate with
  `apps/swarm_code_daemon/priv/schema/generate_manifest.exs` using absolute
  `--output`/`--fixtures-dir` paths, update the `FoundationGate` manifest source and the
  allowlist, then the pinned counts in the daemon schema tests.

## Provenance and vendored sources

`provenance/extracted-files.json` lists every file copied from the desktop repo (most of
`Domain.*`, `llm/`, `tools/`, the migrations, built-in agents/workflows/skills, pure upstream
tests) with upstream path, commit and hashes. `mix swarm_code.provenance.verify` (in precommit)
rejects drift. Files under a mapping of `provenance/sync-rules.json` (the pin, the ordered
namespace rewrite rules, mappings, exclusions) are derived as `format(rewrite(upstream@pin))`
plus a recorded CLI patch `provenance/patches/<destination>.diff`; after a deliberate edit of
one, run `mix swarm_code.provenance.sync --ref <pinned sha>` to record the patch, and
`--check` (in precommit) fails otherwise. A sync to a newer desktop commit 3-way merges patched
files and stops on a conflict, writing only `<destination>.sync-conflict` (resolve, then rerun
with `--resolved <destination>`). Ledger entries outside every mapping (the live-runtime copies
`lib/swarm_code/tools`, `providers/provider.ex`, `daemon/runtime/run.ex`, core `commands.ex`,
`service/command_dispatcher.ex`, the web shims) are frozen: after editing one, run
`mix swarm_code.provenance.repin <path>`. A frozen copy that nothing calls any more is deleted
and its entry dropped with the sync tooling's writer
(`SwarmCode.Governance.ProvenanceSync.Ledger.load/1` + `write/2` from `mix run --no-start`),
never by hand; `verify` and `sync --check` must pass after. When two branches both change the
ledger or a recorded patch, take one side of `extracted-files.json` and the `.diff`, then re-run
`sync --ref <pinned sha>` and `repin` on the union of the frozen paths both sides changed
(`git checkout --ours` drops the other side's non-conflicting repins too).
**Desktop-first fixes** (pass 77, C-ARCH-4): a bug in a synced (mapped) file is fixed in the
desktop first and then synced; a CLI patch is only for CLI-specific behaviour. Map the
desktop's DB-free regression tests for patched files into `sync-rules.json`'s test mapping, so
the next sync runs them against the patch. `mix swarm_code.provenance.drift` also lists every
ledger entry (the web-lineage ports such as `command_dispatcher.ex` from `workspace_live.ex`
included) whose upstream file changed since the commit it was synced from. `third_party/` and `vendor/exqlite` are pinned copies checked
by `scripts/dev/sync_unicode_width.exs --check`, `sync_unicode_variants.py --check` and
`verify_terminal_port_licenses.py`. Hex deps are pinned with `==` and
`deps.unlock --check-unused` is a gate: do not add packages casually.

## TUI facts that constrain changes

- Bindings live only in `UI.Keymap.Bindings`; the help sheet, status hints and
  `docs/keybindings.md` derive from it. Never bind Ctrl-K (a window-manager chord). Alt is
  unreliable on macOS ghostty, so nothing essential may be Alt-only. Enhanced keys (kitty
  protocol) are used when the terminal offers them: the port probes `CSI ? u` + DA1 on the
  first alternate-screen activation (Ready waits for the DA1 answer, at most 500 ms), pushes
  `CSI > 1 u` (disambiguate) through the guard and pops it on every restore, suspend and
  emergency exit; Ready's bit 128 reports it and Shift-Enter then inserts a newline. A terminal
  that never answers starts normally. A bare Esc resolves after 40 ms.
- Letters arrive as `{:text_fragment, …}`, only special keys as `{:key, …}`; keymap tests for
  bare letters must set `focus: "main"` or the letter is treated as typing.
- The keyboard is composer-first (pass 70, D5; with several runs on screen Esc, Ctrl-C, Ctrl-G and
  the arrows mean something else, see "Runs in frames facts"): letters always type; Esc stops the
  streaming turn or closes the top layer and never moves focus; Ctrl-C closes a layer, else clears the
  draft (Ctrl-Z restores it), else stops the turn (also the turn Enter just sent, before it
  shows), and none of those arms the quit; two idle Ctrl-C presses within 1.5 s quit (pass71
  R1, asking "Stop N live runs and quit?" when runs are live in any conversation of the
  session, and saying how many are in other conversations); attached to ncode serve (`Init.attached?`) the quit asks only about unsent work; Enter before the conversation
  has loaded is kept and sent once it has (R2); `q` closes or quits only in select
  mode (Ctrl-T), dialogs and pickers. Ctrl-J (the port decodes a bare LF as Ctrl-J) inserts a
  newline, Ctrl-O takes the next log level; Ctrl-X edits the draft in `$VISUAL`/`$EDITOR`. An approval card opens over the
  conversation by itself with `y Y A d D n`; only the letters of the decisions it offers answer it,
  and only while the draft is empty, whether it opened by itself or was focused with Ctrl-N, `n` or
  a badge (pass73 G2; there is no `a`); a draft typed under it is the composer's (pass73 G1: its
  `/` list, Enter, Tab, arrows, Ctrl-A/E/U/W, Ctrl-S, Alt-Enter; Ctrl-C clears it before it puts
  the card aside; Esc and PgUp/PgDn stay the card's), and with the draft empty Enter shows the
  whole command, then folds it (`Keymap.show_all?/2`), or opens the whole call when the card had to
  leave part of it out (pass 93). A run this session already asked to
  stop (`State.stops_asked`) is no longer "the turn", so the next Ctrl-C stops another or arms the
  quit. Wheel reports are off by default (cli020 D5, cli.json `mouse`): the port writes
  `CSI ? 1007 h` (alternate scroll), the terminal sends the wheel as arrows, and one read of two
  or more identical Up/Down arrows is the Scroll input (`{:scroll, :up | :down, 1..32}`), which
  scrolls what the wheel scrolls by `count × terminal.wheel_lines`; the terminal selects text.
  `/mouse on` (or `SWARM_MOUSE=1`) sends wheel reports instead (Shift-drag selects). Enter on the `/` list takes the highlighted command (runs it when
  it takes no argument); a message naming a workflow goes as `/create-workflow`, Ctrl-S sends it
  plain. `SwarmCodeCLI.UI.Composer.enter_action/1` is the one answer to "what does Enter do now"
  (send, steer, queue, run, complete, show all, fold) for the keymap, the footer and the pending
  marks. Pass 75: an `ask_user` call is one note, layer `{:question, node_id}` (`UI.Question`, `Projector.Interview`): digits pick or tick, Space ticks (multi-select only), Tab moves list↔other, ←/→ step questions (`:dialog_right`/`:dialog_left`, else the focus cycle), Enter confirms, steps or sends (N `question.answer` requests at the final Enter), and Esc keeps the held answers (^N reopens).
- Measure glyphs with `SwarmCodeCLI.UI.Width.cells/2` under both ambiguous-width policies before
  drawing. Box drawing, half blocks and emoji are ambiguous or wide. Progress is the `▐` tick
  bar, not a solid fill. Colours come from `UI.Theme` (the web app's Carbon tokens); never invent
  a palette. The launchers build the capabilities by hand: the rich glyph tier (thin `▏` rails)
  needs truecolor and a `TERM` naming ghostty, kitty, wezterm or iTerm
  (`Capabilities.glyph_tier/4`), and the palette starts as `Theme.mode/3` (`SWARM_THEME`, which
  `bin/ncode` sets from `NCODE_THEME`, > cli.json `theme` > the desktop settings' `mode` > dark, through
  `Release.PersistedSession.start_preferences/3`); `/theme` switches it live
  (`{:terminal_preferences, …}` to the port owner, which also sends the port's tag-8 wheel
  command for `/mouse`). `/diff off` draws every tool row on one line.
  `/logs minimal|medium|verbose` (cli.json `tool_calls`, `State.tool_calls`) says how much of the
  tool calls the transcript and an opened run show; verbose is the default. `Turns.tool_shown?/2`
  is the one rule, and heights follow because they are `length(rows(...))`.
- To drive the real TUI end to end, do not sleep inside the Python pty harness: it stops draining
  the pty and the port dies with fake `:draw`/`:restoration` errors. Use GNU screen
  (`screen -dmS name …`, then `screen -S name -p 0 -X width -w 170 45`, `-X stuff`,
  `-X hardcopy`; macOS's screen 4.00 does not pass `width -w` on to a detached window's app, so
  start it as `stty cols 170 rows 45; <command>` in the window's shell, and set
  `-X logfile flush 1` so a `-L` log holds the last frame), and always quit the TUI with its own quit path (Ctrl-C twice, and a third time if
  it asks "Stop N live runs and quit?") before closing the window. Screen sets `TERM=screen`
  inside its window, so pass `TERM=xterm-ghostty COLORTERM=truecolor` in the command to see the
  rich tier. The release prints a short exit summary to the main screen after it leaves the
  alternate screen (the runs the quit stopped, and `ncode --resume <id>` for the
  conversation on screen). `rel/env.sh.eex` starts the VM with `+Bd`, so a Ctrl-C in a cooked
  terminal (boot, `-p`, the moment after the summary) ends the process instead of opening the
  Erlang BREAK menu, and runs it under `umask 077` while keeping the user's umask in
  `SWARM_USER_UMASK` for the commands and hooks the model runs in the project
  (`RunCommand.umask_prefix/0`); the locked-branch test pins that file's hash. In screen, `hardcopy` mangles non-ASCII; the `-L` logfile keeps the raw bytes (use it
  to measure output per keystroke or per reply).
- The side panel (pass 72, direction D): `Projector.Panel` (full, compact), `Projector.Strip`
  (under 120 columns) and `Projector.PanelOrder` (the entries hint mode and the overlay walk)
  read S's wire facts (`AgentSummary.panel_state/now/lane/finding…`, `RunSummary.needs_you/
  reported/phases…`, derived in `daemon/service/panel_facts.ex`). `State.panel_mode` cycles on
  Ctrl-B and persists in `cli.json` beside the database (`Release.preferences_path/0`, 0600);
  `State.hint` (Ctrl-F, labels from `UI.Hint.labels/1`, also over an approval card) and
  `State.overlay` (`Projector.Overlay`, `Reducer.Overlay`, the `agent.detail` query, a steer
  with the agent's `node_id`) are O's. The overlay's `x` stops its agent through the undrawn
  `{:stop_agent, …}` keyboard action. Pass 75 (V2): one row per agent sorted by attention (`Panel.Model.attention/2`) with an AI name (`spawn_agent`'s optional `title`, cleaned by `Domain.Tools.AgentTitle.clean/2`, stored in `nodes.title`; the slug shows only dim in the ^F overlay), a status line (`summary` from the `Daemon.Service.AgentStatus` Summarizer that `PersistedBackend` drives, off in test config `:summarize_agents`, cli.json `agent_summaries`, `/panel summaries on|off`) and one figure; a turn-limit stop (`stop_reason "turn_budget"`) is the client state `:turn_limit` and never a report; `$` only when `cost_usd` is a number; no lanes, legend, fills or ghost text in the panel. Workflow and consensus runs also draw their kind sections (`Shapes.before_agents/4`, `after_agents/4`) between the band and the found blocks (owner decision P-1).
- Watch flow control (pass 72 F): the persisted backend sends up to 8 deltas ahead of the
  client's credit (the connection allows 16 frames, 512 KiB), a changed run re-sends only the
  transcript items that changed, and a `watch_ready` names its own body's revision. Before,
  a busy swarm overflowed the 128-delta queue every few seconds and a resync mid-run was
  rejected ("watch_ready rejected: revision"), closing the session on "the daemon connection
  closed". `cli.log` now carries the app's own `Logger` lines (the handler sets its filters; a
  `:default` handler without them keeps only OTP reports): look for `watch queue overflow`,
  `the daemon asked for a fresh … snapshot (reason)`, `watch_ready rejected: <check>`,
  `event rejected: <check>`, `closing the daemon connection: <why>` and `data source lost`.
- Scrolling counts an item's rows with `ScrollMetrics.height/3`, which is `Turns.height/3`, the rows
  the painter draws. An item that draws nothing (a thinking item with no text, a worker's call
  under a folded lane) counts 0 rows in `Scroll` too (pass 73 F9): clamped to 1, the first wheel
  notch from the bottom of a tool-using turn moved nothing.
- Nothing is refused because work runs (pass 73 T3/T8, `PersistedBackend` `dispatch_send`):
  run-launching commands (`/swarm`, `/plan <task>`, `/consensus`, `/create-workflow`, workflows,
  goals) start beside the live runs; a plain message while this conversation's chat run is
  registered steers the newest one (`Engine.steer/4`); `/compact` during a turn, and a message
  during a compaction, wait on the conversation's queue and drain when it ends. The `Outcome`
  says where a send went (`disposition` started | steered | queued) and a refusal why
  (`reason: %Refusal{code, text}`; the text is shown as is); the transcript marks a steered
  message (`target_kind: :steer`) and draws `queued_texts` after the live turn. User-facing
  words never say "the daemon".
- Busy sessions stay up (pass 73 T11): an ack for a dropped watch is answered, request ids are
  recent windows (4,096 daemon, 256 client), watches have their own 16 slots and the 33rd request
  gets `capacity_exceeded`, `send_timeout` is 45 s, the client's read backlog applies
  backpressure. Every close is logged on both sides with a redacted reason
  (`SwarmCode daemon closed a client connection: <why>`, `the client closed its connection`,
  `SwarmCode daemon refused a command (<op>): <code>`).
- A transcript item carries at most 8 KB of a prompt or reply and 2 KB of a tool's output
  (`PersistedBackend` `@reply_bytes`, the projection's `substr`), with a `detail_ref` for the
  rest; the transcript says how much is left and Enter (or `o`) on the item opens it whole. A
  snapshot that would not fit its byte limit falls back to 2 KB items (pass 71).
- The plain launcher closes at stdin EOF, so hold stdin open to see a model reply.
- Settings (pass 74, `docs/research/2026-09-25-cli74-settings-outcome.md`): the catalogue is
  `SwarmCode.Settings.Registry` in core (198 entries: key, section, home layer
  `global|project|conversation|cli`, type, default, synonyms); a new setting is a registry entry
  plus its section's row, and `c74_acceptance_test.exs` (A3) fails until it is on its page once.
  The daemon side is `SwarmCode.Daemon.Service.Settings.*` (`Router`, one handler per area,
  `Values` with compare-and-set on every write, `Tasks` for slow work in the settings job pool,
  `Secrets.mask/1` → `%{"set", "hint"}`); the wire is `settings.query`/`settings.command` with
  `settings_update`/`settings_task` deltas on the shell watch, bounded by `Settings.WireBounds`
  (string keys only: a decoded secret field is `%{set:, hint:}` and `UI.Settings.Wire` turns it
  back into JSON). The client is `UI.Settings.*` (`Layer`, `Nav`, `Sections`, `Wire`, `Paste`,
  `DeepLink`), `UI/reducer/settings/*` and `UI/projector/settings.ex`; `Fake.Settings` +
  `Fake.SettingsIntegrations` serve the demos and most tests and must agree with the service
  (the search order compare-and-set is the whole list, readers too). Pasted keys travel once in
  the command's `secrets`, never in attributes, rows, undo, logs or exports (`c74_secret_canary_test`).
  `ncode config` (`Release.ConfigCommand`) uses the same service headless; while a session
  holds the data lease, database settings exit 3 and `cli.json` settings still work.
  `c74_client_e2e_test.exs` opens every section through the real socket, backend and handlers
  (`C74_E2E_OUT=<dir>` writes each page's rows and screen text).
  `cli.json` is `SwarmCode.Settings.CliFile` (64 KB bound, unknown keys and legacy values kept,
  0600 after every write, a symlink refused); its keys are the registry's `cli` entries
  (`terminal.*`, including `keys`, which `Keymap.Overrides` compiles over `Keymap.Bindings`).
  Settings work runs in a pool of 4 jobs per session (a 5th query `capacity_exceeded`, a 5th
  command `busy`) and at most 8 tasks (`Settings.Tasks`). The layer's key contexts are the
  seven Settings chapters of `docs/keybindings.md` (`mix swarm_code.keymap --check`);
  `docs/settings.md` is generated by `mix swarm_code.settings --write` (`c74_settings_docs_test`).
  Pass 75 (E, Strata): `Settings.Grid` owns the layout (`:wide` ≥160 rail 2/24 · page 30/82 ·
  note 116/118/40; `:rail` 120-159; `:strip` 90-119; `:small` 80-89); no `│` rules — regions are
  gutters; spines `╭ │ ╰` in `Settings.Strata.role/1` hues (session l1, project l2, env l4,
  flag l5, cli.json judge, global muted, default faint); the focus band is `{role, :on, :band}` →
  `chip_accent` background (reverse video in ansi16/mono); `:text_ghost`/`:border` are remapped
  to `:text_faint` in settings; the twin (`Glyphs.twin?/1`) draws `* | ! >`; editors keep the
  `%{value, lines, popover, context, footer}` map.

## CLI 0.2.0 (cli020) facts

The pass's binding contract is `docs/superpowers/plans/2026-10-07-cli-0.2.0/00_contract.md`, its
lane notes are in `notes/`, the outcome is `docs/research/2026-10-07-cli020-outcome.md`.

Provenance and domain (lane A):

- `SwarmCodeWeb.Format` maps to the frozen `SwarmCode.Domain.Format` (the pure `preview/2`,
  `clip_line/3`, `window/2`); repin it by hand when the desktop changes them.
- The CLI keeps its own Ultra (workflow + swarm tools, the CLI `@ultra` text): two recorded
  patches in `domain/tools.ex` and `domain/engine/prompts.ex`; keep them on every sync until the
  missions pass.
- Desktop pass 76 carries what used to be CLI patches (command safety, workflow admission and
  `Host` reads, the MCP queue, background-process reapers, the `start_swarm`/workflow approval
  inheritance, the in-flight note, `launched_by_run_id` on workflow-launched runs and their
  continuation, the owned LLM transport), so those patches are gone. What stays recorded:
  the `umask_prefix/0` hunk in `tools/run_command.ex` and `hooks.ex`, the `clientInfo` comment in
  `mcp/client.ex` and `lsp/client.ex`, the two Ultra patches, `repo.ex`, `storage.ex`,
  `tools/spawn_agent.ex` (`title`), `engine/run_server.ex` (`answer_question/5`,
  `pending_interactions/1`, the `start_agent` title) and four test patches.
- Approvals never expire (desktop pass 76): an approval waits until answered or the run stops, and
  an `ask_user` without an explicit timeout has no clock. `PendingInteractions` rows carry
  `deadline_at` only for an ask with its own explicit timer. `SwarmCode.Domain.LLM.Gate` (the
  per-provider stream limit and shared rate-limit cooldown) is a child of `Domain.Runtime` before
  `RunSupervisor`; without it every LLM call fails with "the LLM concurrency gate is not running".
  The guarded Repo's pool `timeout` (60 s) stays above its `busy_timeout` (15 s).
- The live runtime (`Daemon.Runtime.Run`, unsaved sessions) streams through the synced
  `SwarmCode.Domain.LLM` adapters (cli020 fix L, A5), chosen by the live kind in `Run`
  (`openai` → `OpenAI`, `anthropic` → `Anthropic`; no `:llm_providers` registry needed);
  `SwarmCode.Providers.Provider` stays its database-free configuration and becomes a synced
  provider row in `Run`. The frozen `lib/swarm_code/llm/**` copies are gone. Their CLI
  behaviours were recorded patches on `domain/llm/{http,anthropic,openai}.ex`; since desktop pass 76
  they are the desktop's own code and the patches are gone: the owned transport (the no-progress deadline and the hard cap are exact on a silent
  socket), `HTTP.with_call_clock/1` (one hard cap per provider call), the
  `:llm_max_response_bytes` ceiling (16 MiB) while reading, `HTTP.redact_key/2` (the request's
  key at any length, before the snippet is cut), no redirect URL or host in the logs, and a
  non-JSON SSE event fails the call (`notes/fix-L.md`). Saved sessions use the same patched
  adapters. Fix S2's retry words (`retrying 2/5 · HTTP 500`: the HTTP status when the retry came
  from one, else the reason word) are upstream since desktop pass 74 K4 (`HTTP.shown_reason/2`),
  so that patch is gone (cli021 K7). `domain/mcp/client.ex` and `domain/lsp/client.ex` carry one
  recorded patch each: `clientInfo` says the CLI's own version (the desktop says its own, 0.2.2
  at pass 74; at CLI 0.2.2 the two agree, so each patch is only its comment line until either
  moves). A version stamp changes both literals, `version_test.exs` and the daemon's
  `schema/refusal_test.exs` (the 0.3.0 stamp missed it; the 1.0.0 stamp changed all four), then re-runs
  `mix swarm_code.provenance.sync --ref <pin>` to re-record them.
- Test fixtures the mapped tests call from `SwarmCode.Fixtures` live in
  `apps/swarm_code_daemon/test/support/domain_fixtures.ex` (`assistant_identity/0`, `eventually/2`).
- The CLI domain has no `LLM.Fake`: engine tests use the loopback OpenAI-compatible server
  (`SwarmCode.Test.LoopbackHTTP`, `SwarmCode.Test.C020Backend`).

Headless and release (lane B):

- **Headless (`-p`).** The launcher owns the grammar and exports; the release re-validates.
  `-p TEXT` with a pipe or file on stdin sends the stdin after the prompt
  (`SWARM_STDIN_PIPED=1`, set only by the launcher); `-p -` reads the prompt from stdin.
  `--json`/`--output-format json` print one object even on failure (`state: not_started`);
  `--output-format stream-json` prints the `--plain --ndjson` records and ends with
  `{"type":"summary",…}`. Both objects carry a stable snake_case `reason` (pass 76): `null` when
  `exit_code` is 0, else why (`data_lease_held`, `desktop_open`, `no_provider`,
  `untrusted_approval`, `schema_incompatible`, `database_mode`, `run_failed`, `max_turns`,
  `paused_workflow`, … the README's reason tables list every word; `Release.Reasons.all/0`
  is the source and `entry/reasons_test.exs` pins the two together). A word is mapped from a
  `StartupError` code, a session failure's `:reason` atom, a run's state or a stop kind the
  one-shot names (`Reasons.for_failure/1`, `for_run/2`, `get/1`), never from a sentence, and
  never creates an atom; an unlisted code is `startup_failed` (`usage` for exit 2, `run_failed`
  for a run). Adding a word means a table row in `Reasons`, one in the README table and a test;
  renaming or repurposing one breaks scripts. The launcher's own usage errors print
  `"reason":"usage"` (`json_failure` in `rel/overlays/bin/ncode`). The five schema refusals
  share the code `:schema_incompatible`, so the mode refusal carries a typed
  `StartupError.cause` (`:database_mode`, a closed set that `Daemon.Platform.DirectoryProtocol`
  also validates: a new cause needs the protocol's allowed atoms, its exact field set and
  `StartupError.causes/0`), which `PersistedSession.startup_failure` puts on the failure as
  `:cause` and `Reasons.for_failure/1` reads; the sentence is never compared.
  `--max-turns`/`--max-budget-usd` stop the owned run and every run it launched (exit 1; the
  turn limit applies to each run's lead, the budget to their total cost); `--fail-on-denied` fails a done run that had denials. A limit that fired stays fired:
  a run first heard of after it (its update can arrive after the one that crossed the limit)
  is asked to stop too, once. Denials are said in one stderr
  line. `-p` follows the runs its runs launch (`parent_run_id`, transitively: a swarm or
  workflow a tool started), with no cap on how many, waits until each has ended, names each
  on stderr, lists them as `runs` in the JSON summary (`state` is the first run that did not
  finish; `error` is the sentence of the first run that did not finish, whatever launched
  runs finished before it) and exits 1 if any failed. A finished workflow's default
  continuation (`workflow_run` `continue`, `mission_start`: `RunServer.continue_assistant/2`
  starts a chat turn with `store_user: false`) is one of those runs: desktop pass 76 (synced
  code, no CLI patch in `engine.ex` or `run_server.ex` for it) stores the
  workflow as its `launched_by_run_id`. When the conversation asked for an automatic
  compaction (`compact_due`), `Engine.compact_then_turn` starts a compaction run and a chain
  task (`{:chain, conversation_id, compaction_run_id}` in the domain registry) that starts the
  turn when it ends: the same upstream code stores the workflow as the compaction run's
  `launched_by_run_id` (`start_compact` takes `launched_by_run_id:`) and as the chain's registry
  value (the eventual turn already carries it through `opts`). A turn that cannot start at all
  (no provider, the project gone) leaves no row after a `store_user: false` launch, with or
  without a compaction (`continue_assistant/2` drops the result and `end_chain/5` needs the
  stored user message), so `-p` cannot report that case. The workflow's row reads `done`
  before its process has started that turn (a trusted `user_prompt_submit` hook runs first, up
  to its timeout, before any row exists) or handed it to the chain, so `-p` does not conclude
  while a workflow it follows has a launch pending:
  `Daemon.Service.RunProcesses.pending?/1` (the run's server lives, or a chain task carries the
  run's id as its value), passed as `launch_pending?` and asked every `recheck_ms` (25 ms). It
  is a fact of the processes' own lifecycle, so there is **no time limit** on it: a server
  stops right after `continue_assistant/2` returns (`{:stop, :normal, finish_workflow(…)}`), a
  chain task ends when its turn's row is written (it waits at most 60 s for the compaction,
  `@auto_compact_wait_ms`), and a hook is cut at 60 s (`Hooks.run_supervised`). Running out of a
  budget was once taken for "launched nothing" (a 10 s cap that reported success); never
  reintroduce one that does. A signal still ends the wait with its own code, and a limit still
  stops a turn that appears. A `paused` run (a workflow parked by the provider being down or by hand; the
  CLI has no Watchdog) ends the wait with a stderr sentence that says why and how to continue
  (`ncode --resume <conversation id>`, then `/resume-run`) and exit 1.
  `--approval MODE` (`SWARM_HEADLESS_APPROVAL`) is a `PersistedBackend` start option passed to
  the runs it starts (plain prompts, prompts and slash commands drained from the queue, the
  dispatcher's chat/swarm launches and `retry_run`'s swarm; cli020 fix S1), and workflow launches
  (desktop pass 74 K3's `Workflows.launch/1` `approval_mode`, cli021 P2; the dispatcher refuses
  `auto`/`full` in an untrusted project before it writes the message, in the launcher's
  words); `/compact` has no tools, so no approval to carry.
- **Exit codes:** 0 done, 1 failed, 2 usage, 3 refused, 4 changed elsewhere (`ncode config`),
  129 SIGHUP, 143 SIGTERM (`Release.Signals`; SIGINT stays under `+Bd`). A SIGHUP with live runs no longer stops them: `Release.Detach` keeps the VM up, headless, until no run is progressing (every live run is waiting for a person or paused by hand, and no compaction chain is pending) and then closes the normal way, with the exit-summary skipped (the terminal is gone); `Signals.hold_deadline/1` holds the watchdog's close deadline for that wait and `release_deadline/1` restarts it, and a second signal still halts at once. SIGTERM and Ctrl-C stop the runs as before (attached to ncode serve, quitting, SIGTERM and SIGHUP stop no run and `Release.Detach` never waits; Ctrl-C on a live turn still stops that turn). Exit 3 covers a held
  lease, the open desktop, an untrusted `--approval`, no provider and every schema refusal; in
  `-p --json` the `reason` field says which, the exit code and the sentence stay as they are.
  A signal hands the session its normal close and waits for it up to `Signals.deadline_ms/0`
  (pass 76: `Daemon.Shutdown.budget_ms/0`, the sum of that shutdown's own phase deadlines plus a
  margin, and 20 s for the stops around it; it was a fixed 10 s, which cut the shutdown short with
  runs still `running`), then halts with the signal's code. A second signal halts at once, unless
  it comes less than a second after the first (a closing terminal reaches the process through the
  kernel and the shell both). `install/2` also removes OTP's SIGTERM answer (`init:stop/0` would
  stop every application and exit 0 under the close) and keeps its SIGQUIT and SIGUSR1 halts.
  `Shutdown.budget_ms/0` and `Signals.deadline_ms/0` move with the phase constants: do not
  restate a number for them.
- `--resume` takes an exact title or a 6+ character id prefix (`SessionSelection.resolve/2`);
  bare `--resume` opens the picker (`SWARM_RESUME_PICKER=1`, TUI only).
- The TUI exit summary (`PersistedSession.summary_text/1`) starts with `\r\e[2K` (it erases
  the launcher's `Starting ncode…`), then the last `exit_transcript` exchanges, then the block
  with `Spent`. Never in `-p`/`--plain`.
- `Details: <cli.log>` is printed only for a non-empty log and never for refusals the sentence
  itself fixes; logs are flushed before every `System.halt`.
- Stale `/tmp/scl-p-*`/`scl-h-*` folders are swept at start (`Release.SocketSweep`).

Service (lane C):

- The composer's `!cmd` runs in an owned task of the backend (`Daemon.Service.ShellEscape`, no
  approval: the user typed it) and is persisted as a `shell` message (the next turn reads it),
  sent as `DTO.ShellItem` entities, not transcript items. Clipboard images go through
  `Daemon.Service.ClipboardInbox` slots (`<config_dir>/cli-inbox`, 0700, 4 slots, 60 s); the path
  is always rebuilt from the token, never taken from the client. Rewind (`rewind.turns`,
  `rewind.apply`) lives in `Daemon.Service.Rewind` (`Conversations.supersede_from/2`, then the
  checkpoints); history search (`history.search`) and conversation search in
  `Daemon.Service.MessageSearch`, both project-filtered in SQL before the limit. Git facts
  (`git_branch`, `git_dirty`) come from one owned task at a time, 2 s bound; never read Git in
  a backend callback.

Keys and terminal (lane D):

- Option/Ctrl-←/→ and Alt-b/f move by word, Alt-d deletes one; Shift-Tab in the composer cycles
  Ask → Auto → Plan (`/approval`, `/plan`); `!cmd` runs a shell command (Ctrl-S sends it plain,
  Esc stops it); Ctrl-V attaches the clipboard's image (macOS, osascript/sips); Ctrl-L repaints
  every cell; Ctrl-R in the composer searches the project's prompt history (Switch run stays on
  Ctrl-R elsewhere); Esc Esc on an empty draft opens the rewind list; `r` in select mode retries a
  failed or stopped run; Enter/`o` on a tool row open its full output. Large pastes collapse to
  `[Pasted text #N · L lines]` and are expanded on send (`Draft.Pastes`). A `/search` with hits
  opens the palette on its `?` rows (`State.search_results`).
- Attention (D3): while the terminal reports focus lost, a new approval/question (in any
  conversation of the session; the words name another conversation: `ncode: <project> needs you
  (approval in <title>)`) or the end of a run this session started rings once per 2 s as BEL, OSC 9
  or an OS notification (`terminal.notify`), and the window title says `ncode · <project>` [`· working`, `· needs
  you`, `· done`] (`terminal.title`); the port saves and restores the terminal's own title.
- Copy (D4): `y` uses `/usr/bin/pbcopy` on macOS outside SSH, otherwise OSC 52 (tmux
  passthrough when `TMUX` is set); the notice says which.
- A failed screen update keeps the last good frame; only five failures in a row close the
  session (D12). New client-to-daemon ops go through `UI.Reducer.Remote`.
- A slow terminal slows the TUI, it never ends it (cli020 fix R): the port's frame writes
  (`FdWriter::patient`) wait for the terminal (a macOS pty holds about 1 KiB unread); only a
  gone terminal (EIO, POLLHUP/POLLERR) or termination ends them; restoration and the guard's
  mode writes (resume activation, `/mouse`, kitty push) stay bounded at 500 ms. The owner keeps
  shutdown, suspend, resume, redraw and mouse controls in a bounded outbox while the port is
  busy (one `:busy_retry` timer, the phase deadline bounds it, then `:terminal_timeout`), and
  answers every draw request within 400 ms (stale if the busy port could not take the frame;
  the next request draws the newest state). Regression: `scripts/dev/test_terminal_stall_pty.py`.
- Fix round U: the failure hint names the key that works where the focus is (`Ctrl-P → Retry
  failed run` in the composer, `r` in select mode); Alt-Left in an empty composer goes back
  (`:back`, else the run's conversation), with a draft it moves by word; the queue list has a
  cursor (Enter takes the prompt back into the composer through `queue.edit`, `d` drops it); list
  dialogs and pickers are as tall as their rows, and `N of M` counts selectable rows only.
- `State.panel_mode`'s struct default is `:full` (tests that build a state without
  preferences); the launch default is `:auto` through cli.json `panel` and `Init.Preferences`.

Projector, theme, settings (lane E):

- Palettes (E27): `terminal.palette` (cli.json `palette`) picks one of the desktop's eight
  themes; `Theme.palettes/0`, `Theme.palette_value/3` and `Paint.Options.palette`. The tables in
  `ui/theme.ex` are derived token by token from `~/dev/swarm-code/assets/css/themes.css` with faint
  and ghost raised to 4.5:1 / 3:1 on the surface and the card; change a palette only from that file
  and keep `cli020/e27_palettes_test.exs` (contrast per palette and mode) green. High contrast
  (`terminal.colors` = `high_contrast`, `Theme.put_high_contrast/1`) is a `:persistent_term` flag:
  tests that set it are `async: false`.
- Status line (E28): `terminal.status_items` (cli.json `status_items`) lists the items and their
  order; `projector/status.ex` reads it from `state.prefs`. New status facts join an item or the
  always-drawn tail (provider, rate limit, connection), never a free position.
- Markdown rows (E31): transcript Markdown goes through `Projector.MarkdownRows.rows/3`, keyed by
  `{sha256(text), inner, ambiguous, glyph tier, ascii?}`; anything new that changes
  `Markdown.rows/4`'s output must join the key. `Projector.project_reporting/1` returns the frame's
  computed rows beside the action table (the table stays `binary id => target`); the runtime owns
  the bounded cache. Measure with `scripts/dev/bench_markdown.exs` on
  `UI.Fixtures.long_conversation/3`; `cli020/e31_markdown_cache_test.exs` is the golden
  equivalence test (empty, warm, half-evicted).
- Settings registry counts (`c74_registry_test`): 198 entries, 158 scalar keys, 28 cli entries
  after cli020 E, the desktop pass 90 re-sync (`desktop.keys.voice`), `terminal.tool_calls` and the desktop's 17 later keys; a new entry updates the counts, its section's key list and `docs/settings.md`
  (`mix swarm_code.settings --write` from `apps/swarm_code_cli`).
- Lane-E test helpers: `test/support/cli020_e_helpers.ex` (`fixture/3`, `screen/1`,
  `put_workspace/2` which `Map.merge`s fields other lanes add, `cell_style/3`, `item/2`).

## CLI 0.2.1 (cli021) facts

The pass's brief is `docs/superpowers/plans/2026-10-08-cli-0.2.1/00_brief.md` (rules from the
0.2.0 contract), its lane notes are in `notes/{K,B,C,U}.md`, the outcome is the "CLI 0.2.1"
section of `docs/research/2026-10-07-cli020-outcome.md`.

- Domain (pass 76): synced to desktop `68bc97cd`, since review 1019 to `3c53871d` (see the
  lineage above and "Review 1019 (pass 77) facts"); the K7 notes below describe an earlier pin.
- Domain (K7): synced to desktop `a93d6d8e` (desktop pass 74 = desktop 0.2.2's engine, no
  migration). Every model without a configured `context_window` has a 1,000,000-token window
  (`Engine.Context.default_window/0`, `effective_window/2`), the trim budget stays 75 %
  (750,000), and a provider's "context too long" refusal retries trimmed to
  `Context.overflow_budget/3` and keeps that budget for the rest of the agent's run.
- The worker slot's commands are `/worker_effort` and `/worker_model`; `/swarm_effort` and
  `/swarm_model` are hidden aliases (`SwarmCode.Commands.aliases/0`: not listed, still parsed as
  the worker command). The wire's `swarm_effort(_levels)`/`swarm_model` fields and the project
  file's keys keep their names; the words say worker.
- `/<command> ` opens an argument dropdown (`UI.SlashArgs` lists the choices, `UI.SlashPalette`
  has the argument mode, drawn by the existing popup): Up/Down move, Tab completes, Enter
  completes and runs, Esc closes the list only. The composer draws a known command word in the
  accent (`SlashPalette.known?/1`), an unknown one muted. The effort picker's cursor is
  `selection["effort_picker"]` (cli021 B1: it drew from `state.focus`, so the arrows looked dead).
- Fetching models saves (C1): `provider.fetch_models` and `provider.fetch_all` replace the stored
  list by default (`attributes.apply`: `replace` | `add` | `none` = the old preview), in one
  transaction, and answer `words` (`12 models · 3 new · 2 removed`), `saved`, `stored`; a list over
  2,000 ids is added up to the ceiling, never replaced. The client `Fake` keeps the
  preview-then-apply default (`saved: false`) for the screen tests.
- Vitals (C2 → U1): a `vitals` delta on the shell watch (`DTO.Vitals`, `DTO.ModelSpeed`, also
  `ShellSnapshot.vitals`), at most 1/s and only while a shell watch exists, measured by
  `Daemon.Service.Vitals` (owned tasks: the conversation's models every 10 s, a bounded `ps`
  every 5 s); the client reads `state.read_model.vitals`. The daemon and the TUI share one VM, so
  `beam_bytes`/`os_rss_bytes` are the app and `children_rss_bytes` the renderer and tool commands.
  The side panel's top block is the vitals (`ui/projector/vitals.ex`): tok/s per model with a
  sparkline and RAM as a gauge. Below 120 columns or with the panel hidden, the busiest model's
  tok/s and RAM move to the strip or the status line (`vitals` status item, lowest rank). Theme
  roles only; nil vitals draw nothing; unsaved (live-launcher) sessions send none.
- Context window (C3 → U2/U3): the workspace's and the agent detail's `context_window` is the
  model's window (`Daemon.Service.ContextWindow.window/2` = `Context.effective_window/2`), not
  the 75 % budget; the status line reads `ctx used/window` (`8k/1M`) and `worker <model>`.
  Settings → Models & effort has a `context windows` group (one row per model the conversation
  uses; the window lives on the model's price row, so an unpriced model opens its price draft).
- `/profile [name]` applies a `.swarm_code/config.json` profile (the desktop's sentences);
  `/resume-run` skips runs already resumed or rewound away ("Nothing to resume.").

## CLI 0.2.2 (cli022) facts

The pass's brief is `docs/superpowers/plans/2026-10-08-cli-0.2.2/00_brief.md` (rules from the
0.2.0 contract), its lane notes are in `notes/{X,Y}.md`, the outcome is the "CLI 0.2.2" section
of `docs/research/2026-10-07-cli020-outcome.md`. No desktop change, no sync, no migration.

- Effort (F2/F4): the workspace (snapshot and metadata) sends `effort`/`swarm_effort` (the
  conversation's own, nil = follows a default) and `effort_effective`/`effort_source`,
  `swarm_effort_effective`/`swarm_effort_source` (`:conversation | :env | :default`), where the
  asked key comes from `SessionConfiguration.effective_effort/2` (the conversation's value, else the
  session's `NCODE_EFFORT` / `SWARM_EFFORT` for chat only, kept in memory by
  `SessionConfiguration.prepare/2` and applied by `overlay/1` so the engine runs at it, else
  Settings' default, else `medium`) and is then normalised against the overlaid model in force by
  `SessionConfiguration.sent_effort/2` (which also sends
  `effort_not_offered`/`swarm_effort_not_offered` when the asked key is not offered). The status
  line shows `EffortPicker.shown/2` (else the stored `effort`). The client reads them only through
  `Reducer.EffortPicker` (`effective/2`, `source/2`, `not_offered/2`, `shown/2`).
- Both effort pickers and the `/effort`/`/worker_effort` dropdowns always offer `default` first;
  `/effort default` (also `/worker_effort default`) parses to `:set_effort` with `effort: nil`
  and clears the stored value. `default` is the current row while nothing is stored; it names the
  level in effect (`Follow NCODE_EFFORT · medium`, `default · medium (NCODE_EFFORT)`).
- The argument dropdown opens with its cursor on the `current?` row (`SlashPalette.index/1`) and
  marks it with a muted `●` (`*` on ASCII or wide-ambiguous terminals) before the description;
  the other rows keep a blank slot. Enter on an untouched dropdown re-runs the current value.
- Scheduled tasks (F1, parity P4): a new task's effort is the choice `default` (submitted as nil
  by `FeatureForm.parse_value/2`; the task follows Settings' `default_scheduled_effort`), its
  label names that level from the workspace's `scheduled_effort_default`; the zone starts on the
  workspace's `local_zone` (`Next.local_zone/0`, read once per daemon) and, left blank, is
  filled by the daemon's changeset with the same function. `Library.schedule_form/2` applies
  this to new and daemon-supplied forms.
- Other conversations (pass 76): the read model is a normalized cache of what the watches
  loaded, not the shown conversation alone: a closed inspector keeps its coverage, so its run
  rows (another conversation's too) stay after a switch, and the workspace's runs are the
  newest 200 only. A quit stops every run of the session and a request can wait in any
  conversation, so run rows are never a count of what is live. The shell watch carries
  `DTO.Elsewhere` (`ShellSnapshot.elsewhere` and the `elsewhere` delta, `ReadModel.elsewhere`):
  `total` live runs of the whole session (the run registry, what `Shutdown` stops), `live`
  outside the shown conversation, and the newest 32 `waiting` approvals/questions there, each
  with its conversation's title and `since` (unix µs). `Daemon.Service.Elsewhere` reads the run
  registry and the waits table; `PersistedBackend` recomputes it 250 ms after a run status
  event of any conversation or a waits change, once more 2 s later and then every 2 s while
  any run lives (one owned timer, only while a client watches the shell). The reducer reads it
  purely: `Reducer.live_run_count/1` is `total` once a fact is held (the quit confirmation:
  `quit_live_runs`, and `quit_live_elsewhere` = `live` for the dialog's "N are in other
  conversations"); before any fact it counts the runs in view, as before. Exact session
  liveness comes from this fact, never from `read_model.runs`. `Reducer.Attention` rings (same
  2 s throttle, `terminal.notify`, focus rules) for a wait newer than `state.elsewhere_mark`,
  the newest `{since, run_id, id}` seen (one value, so a wait that leaves the newest 32 and
  comes back is not news; it resets when no wait is left; the first fact held is a baseline),
  naming at most two conversations and counting the rest ("approval in A and B", "approval in
  A, B +2 more"). `Shutdown.run/1`'s `stopped_runs` carry `conversation_id` and
  `conversation`, so the exit summary names where the runs of other conversations ran.
- Quit summary (F5): `Files changed` is the net change of the session (`net_changed/3` in
  `release/persisted_session.ex`): a path whose file equals the session's first checkpoint of it,
  or was absent before and is absent now, is left out (a rewind or a hand revert).
- Vitals (F6): one sparkline bar is one finished, measured model call. `Vitals.absorb/3` marks a
  sample by its whole value; `{:speed_call, cid, slot, value}` is accepted (one sample each) but
  nothing sends it until the desktop's `LLM.Speed` broadcasts it (notes/Y.md, open); until then
  two parallel calls of one slot can show as one bar. A lone sample draws at most half height.

## Review 1019 (pass 77) facts

The review's kept findings are in the desktop repo's `.claude/specs/77_review_1019/` (git-ignored);
lanes C1, C2 and C3 were merged into one branch and the domain re-synced to desktop `86f0d083`
(desktop pass 77, no migration), then to the final `3c53871d` by the fix round below.

- Pin: `provenance/sync-rules.json` pins `3c53871d`; the sha is in
  `Governance.Provenance`'s `@adaptation_pins` with a `SOURCE_AUTHORIZATION.md` addendum (a new
  pin needs both, or `verify` reports every entry as "not pinned to the audit baseline"). The
  recorded patches are the 14 of pass 76 and one on the synced `workflows/pass76_host_read_test.exs` (its source scan names the CLI's path).
- New synced files: `engine/notifier.ex` (+ `notifier/noop.ex`), `engine/queue_drain.ex`,
  `tools/load_skill.ex`, `tools/sandbox.ex`, and `priv/commands/init.md` through a new
  `priv/commands/` mapping (the built-in command tier, `Commands.builtin_dir/0` on
  `:swarm_code_daemon`'s priv). The desktop's DB-free pass-77 tests (`pass77_flush_batch`,
  `pass77_live_runs`, `pass77_commands_args`, `pass77_command_safety`, `pass77_load_skill`,
  `pass77_sandbox`) run from the test mapping.
- Notifications: the synced `RunServer` calls `Engine.Notifier`, not `SwarmCode.Desktop.*`;
  `config :swarm_code_daemon, :engine_notifier, SwarmCode.Domain.Notifications` routes a run's
  waits and ends to the `"notifications"` topic (the `desktop-notify` rewrite rule no longer
  matches RunServer). `UIState` drops a deleted conversation's state on
  `{:conversation_deleted, id}`.
- Queue: the CLI keeps `PersistedBackend`'s own drain (requeue through
  `Conversations.requeue_head/2`, waiting for a `{:chain, conv, _}` compaction owner) and does
  not set `:engine_queue_drain`, so `QueueDrain` is inert and its `{:queue_*}` events never
  fire; the backend ignores conversation events it does not route, `{:context_usage, …}`
  included (no context meter yet).
- Chained turns: every chat turn the backend starts passes
  `conversation_overlay: &SessionConfiguration.overlay/1`; the engine applies it to the
  conversation it reloads after an automatic compaction (`r1019_compact_overlay_test.exs`).
- `--add-dir`/`/add-dir` reach the engine as `extra_read_roots:` (session memory, at most 8);
  the read tools accept absolute paths under them (`r1019_add_dir_e2e_test.exs`). The frozen
  live-runtime tools (`lib/swarm_code/tools/*`, unsaved sessions) have neither extra roots nor
  the sandbox.
- Custom commands: the core parser (`apps/swarm_code_core/lib/swarm_code/commands.ex`, a frozen
  copy of the desktop's `chat.ex` parser) fills `$ARGUMENTS` and `$1`-`$9` in one pass with the
  desktop's `Commands.split_args/1` rules; keep it in step with `Domain.Commands.expand/2` and
  repin it after an edit.

### Review 1019 fix round (after the integration)

The reviewers' findings on the integration (RC-1 to RC-13) are fixed on the same branch.

- Re-sync to the desktop's final `3c53871d` (queue drain, sandbox, `load_skill`, read tools,
  MCP client); the mapping also carries the earlier safety and resource regressions
  (`tools/pass76_command_safety`, `tools/polish74_bo2_command_safety`,
  `engine/polish74_c_e1_tool_images`, `llm/pass76_transport`, `workflows/pass76_host_read`,
  `workflows/pass76_smoke_admission`, `workflows/pass76_watchdog`) and the desktop's
  `test/support/loopback_http.ex` (as `SwarmCode.Domain.Test.LoopbackHTTP`).
  `llm/pass76_cooldown_test.exs` needs Bypass (a desktop test dependency this repository does
  not carry), so it is not mapped: `llm/r1019_gate_cooldown_test.exs` is its equivalent on the
  loopback fixture.
- ACP (`Release.Acp`): the answer is the one-shot's own typed events (`OneShot`'s `sink` option:
  `{:text, id, chunk}`, `{:text_restart, id}`, `{:reasoning, id, chunk}`, `{:summary, map}`, all
  from the one process, so in order), not the presenter's records; the current turn's assistant
  items only, never the user's message or older history. Input is read with the IO protocol's
  `get_until` and `Acp.collect/3` (a line past 1 MiB is only counted, never held), one message at
  a time (the reader waits for the loop's credit), and every message passes `JsonLimits`. The real
  round trip is `r1019_acp_headless_test.exs`.
- Detach: a run paused by hand (`paused`, `waiting_user`) is not progressing, and a pending
  compaction chain is (`LiveRuns.any_chain?/0`).
- `/workflow resume` answers a `started` outcome naming the resumed run, so `-p` waits for it.
- Slash-launched chat turns (`/plan`, `/review`, `/goal`, custom commands, queued ones, `/btw`)
  get the same options as a prompt: `chat_opts/1` carries approval, the session overlay and the
  extra read roots, and the dispatcher's option check admits `:extra_read_roots`.
- Held queue prompts (`Service.QueueRecovery`): a stopping backend journals what it still holds
  (`<config dir>/queue-recovery/<conversation id>.json`, mode 0600, atomic replace) and tries to
  store it; the next backend start finishes the journal. At-least-once, and only for a graceful
  stop (not a killed VM). The once-only "ncode keeps it" warning is not reset by a failed
  put-back (`QueueState.keep_held/3`). The slash listing task is owned and bounded.
- Rewind: `state.rewind` is a map `request_id => origin`, so overlapping `rewind.turns` and
  `rewind.apply` requests each answer to their own composer.

## Desktop pass 78 re-sync facts

- Pin: pass 78 pinned `591f7072` (desktop `main` after the pass 78 merge, no migration; schema
  contract then still `desktop-4c7c577`), admitted in `@adaptation_pins` with a
  `SOURCE_AUTHORIZATION.md` addendum. `domain/outcomes.ex` is synced, compiled and unused. The
  sync's one conflict was `run_server.ex` (the CLI's `:pending_interactions` and
  `{:answer_question, …}` clauses and pass 78's `finish_totals` clause for a stopping run insert
  at the same place: keep both, then the plain `finish_totals`); a hand-resolved file is
  formatted before `--resolved`, since the sync records it verbatim.
- Checkpoint fixtures set `previous_content` on the struct: `Checkpoint.changeset/2` no longer
  casts it (pass 78 SAFE-2, cast/3 trimmed `""` to nil).
- A keyless provider on a loopback URL is a fallback (`Providers.fallback/0`, pass 78 PROD-01),
  so a test that expects `:not_configured` in a module's shared fixture database deletes the
  providers first (`Enum.each(Providers.list(), &Providers.delete/1)`).
- Stop (pass 78 ENG-01): `RunServer.stop/2` calls `{:stop, opts}` and answers before the
  terminal rows (`:stop_wait_ms`/`:stop_flush_join_ms`, defaults only); `Engine.stop_all`
  casts `{:stop, opts}` to every run at once (`stop_async/2`) and awaits their ends (3 s). A test
  that fakes a RunServer answers those messages, not the old `:stop` call. The quit's and
  Rewind's registry waits cover the rows written after the answer.
- Pause (pass 78 fix R3): `Workflows.control(id, :pause)` answers `{:error, :not_running}` while
  the run's RunServer is up without its Runner (the row says running from its insert; the
  Runner starts in the RunServer's boot continue). A test that pauses a workflow by hand asks
  again until the pause is taken (`headless_follow_test.exs`, `pause_workflow_when_running/1`).
- `edit_files` owners and the checkpoint run lock use `Domain.Engine.CleanupSupervisor` and
  `Domain.Registry` (`{:checkpoint_run, run_id}`), both already started by `Domain.Runtime`.
- Taken nothing from pass 78: the frozen `command_dispatcher.ex` (WEB-1/R23, MCP prompt queue),
  `domain/ui_state.ex` and the live-runtime tools (`tools/atomic_file.ex`, `tools/edit_file.ex`,
  `tools/path.ex`, `daemon/runtime/run.ex`); `provenance.drift` lists them as moved upstream,
  which is expected (its verdict line is what must say "none").
- Effort presets (pass 78 LLM-4): a provider record's presets carry `model_levels` (the trimmed,
  lowercased model id => the levels `Efforts.preset_levels/2` gives it, only where they differ;
  today the Gemini thinking_level preset's `xhigh` for the models `Efforts.gemini_xhigh_model?/1`
  names, so case variants of one id are one entry and the map stays inside the client decoder's
  256 entries), declared on the core `effort_preset` record kind so the client decoder keeps it;
  a model-scope pick on the efforts page takes them (the draft keeps the id as picked), and the
  picker's hint and the preset name of a scope's own rows (a draft, or a saved override of the
  model) follow the scope; inherited levels still match the provider-scope levels. The in-force
  rows of a model scope still show the provider-scope built-in levels (`builtin_levels`), so
  Neon/Hydrogen read without `xhigh` there: a known, accepted display drift. Since the re-pin to
  desktop `1be615c9` the engine's built-in levels for Opus 4.6 and Sonnet 4.6 have no `xhigh`
  (desktop pass 80 W3, `Efforts.adaptive_keys/1`), and the efforts page does not follow yet:
  those rows still show `xhigh` for the two models, and the Anthropic adaptive preset picked for
  one of them still saves `xhigh`. Not ported in that re-pin (it needs a preset field the client
  decoder does not have); open.

## Effort review 80 facts

- `/effort` and `/worker_effort` keep the model's own level key as a string (`SwarmCode.Commands.parse/2`,
  checked against `effort_key_format/0` and the overlaid model's `:efforts`/`:swarm_efforts` from
  `CommandDispatcher.parser_opts/2`, never `String.to_atom/1`). Usage hints in `Commands` and
  `SlashPalette` read `[default|<level>]` (and `SlashPalette.runs_bare?/1` lets `effort` and
  `worker_effort` run bare so Enter opens the picker); `SlashArgs` describes `off` as `No thinking`
  and `on` as `Thinking on`.
- `effort_effective` / `swarm_effort_effective` carry the level the request sends and
  `effort_not_offered` / `swarm_effort_not_offered` carry the asked key when the model in force lacks
  it (`SessionConfiguration.sent_effort/2` via `Efforts.normalise_key/3` on `overlay/1`). The client
  reads them only through `Reducer.EffortPicker` (`effective/2`, `source/2`, `not_offered/2`,
  `shown/2`): `Status.facts/4` shows `:chat` only (`shown(state, :chat)` with `workspace.effort`
  fallback, in `:warning` when `not_offered(state, :chat)` is set and `:text_muted` otherwise); when
  the conversation stores an unoffered effort, the picker (`Projector.Dialog`) and `/effort` /
  `/worker_effort` dropdown (`SlashArgs` + `SlashPalette`) open on and mark the sent row with
  `· <asked> not offered`, whereas when no effort is stored and the active default is unoffered they
  open on and mark `default` showing `shown/2` (`default · <sent> (<asked> not offered)` in the
  picker, `Follow NCODE_EFFORT · <sent> (<asked> not offered)` or
  `Follow the global default · <sent> (<asked> not offered)` in the dropdown); bare `/effort` and
  `/worker_effort` report the sent level and overlaid levels; and `Companion.View.build/3` (via
  private `header/3`) sets `header.effort` from `EffortPicker.effective/2` (else the slot's stored
  field) for the run's own slot only.
- `SessionConfiguration.follow_effort/3` moves a slot's stored effort to `Efforts.default_key/2` in
  the same write whenever a model change gives that slot a model lacking its stored effort:
  `/model`, `/worker_model` (`CommandDispatcher`), and the five Settings model rows (`Values`
  `:conversation_pair`); `/profile` keeps the stored effort (desktop parity). `session.judge_effort`
  and `session.implementer_effort` validate with `{:svc, :effort_of_model}`.
- `FeatureCatalog.schedule_effort_keys/1` feeds `workspace.scheduled_effort_levels` so
  `Library.new_form(:schedules, workspace)` offers the scheduled default model's levels, while
  `FeatureCatalog.schedule_field(:effort, task)` fills the scheduled edit form's effort choices from
  the task model's levels (checking missingness against all offered levels before slicing to 16,
  retaining an unoffered stored key with an unoffered hint, and letting `Projector.Dialog` render the
  focused field's `hint` in `{:feature_form, _, _}`).
- When any run of the conversation is live (`LiveRuns.conversation_ids/0`), setting
  `/effort <level|default>` or `/worker_effort <level|default>` (including hidden alias
  `/swarm_effort`) returns a notice `"Applies from the next turn."` or `"Applies from the next run."`
  (`PersistedBackend.settle_send/4`); bare `/effort` and `/worker_effort` return `:report` without
  that notice, and idle conversations carry no feedback.

## Desktop pass 86 re-sync facts

- Pin: `provenance/sync-rules.json` pins `f294ff0a` (desktop `main` after the pass 86 merge,
  no migration; schema contract still `desktop-1be615c`, 60 migrations), admitted in
  `@adaptation_pins` with a `SOURCE_AUTHORIZATION.md` addendum.
- Synced change: only `domain/llm/openai.ex` changed upstream since `1be615c9` (desktop pass 83
  task B6, commit `04c287d4`: a tool-call fragment streamed without `index` opens or continues
  its own slot instead of landing in slot 0); 15 patched files merged without conflict and 271
  were unchanged. Covered by the CLI-local test
  `apps/swarm_code_daemon/test/swarm_code/llm/pass83_openai_tool_index_test.exs`.
- Outside the sync: desktop `lib/swarm_code/quit.ex` also changed (pass 83 B5) but is excluded
  from the sync, and desktop passes 81, 82, 84, 85 and 86 changed only the web layer, tests and
  docs.

## Desktop pass 87 re-sync facts

- Pin: `provenance/sync-rules.json` pins `b2982d0f` (desktop `main` after the pass 87 merge,
  no migration; schema contract still `desktop-1be615c`, 60 migrations), admitted in
  `@adaptation_pins` with a `SOURCE_AUTHORIZATION.md` addendum. Five synced files changed
  upstream since `f294ff0a` (`domain/conversations.ex`, `domain/conversations/run.ex`,
  `domain/engine.ex`, `domain/engine/agent_server.ex`, `domain/engine/run_server.ex`); the 15
  files that carry a CLI patch merged without conflict.
- An Ultra turn's row and agent: a plain chat turn of a conversation with `ultra: true` is
  written with `runs.mode == "ultra"` (`run_mode/2` in `domain/engine.ex`; a judged consensus turn is not) and
  its root agent node is named "Orchestrator" (`Run.persona/3`). The panel prints the node's
  name (`Name.role_label/2`), so an Ultra turn reads "Orchestrator" where it read "Assistant".
  The CLI's Ultra is unchanged otherwise: the workflow tool set and prompt (`cli_ultra_test.exs`).
  No reader of `runs.mode` treats `"ultra"` differently from `"build"`.
- `Conversations.delete_turn/3` is synced and compiled and has no CLI caller: it permanently
  removes one finished run, every run it launched, their side-chat follow-ups and all their
  messages, nodes and checkpoints, refuses a live turn (`{:error, :running}`) and a compaction,
  and broadcasts `{:turns_deleted, conversation_id, %{runs: ids, messages: ids}}`, which nothing
  in the CLI reads.
- `{:context_usage, run_id, usage}` gains `window` and `breakdown` (estimated tokens by part),
  and `RunServer.resync_stream/2` also sends the questions still waiting as
  `{:question_pending, run_id, node_id, questions}`; nothing outside the domain reads either.
- Covered by the CLI-local test
  `apps/swarm_code_daemon/test/swarm_code/domain/pass87_synced_test.exs`.
- Outside the sync: the rest of desktop pass 87 changed only the web layer, styles, tests and
  docs.

## ncode 1.0.0 stamp facts

- Version: the umbrella and its three apps are 1.0.0 (`mix.exs` at the root and in
  `apps/swarm_code_core`, `apps/swarm_code_cli`, `apps/swarm_code_daemon`), pinned by
  `version_test.exs` and the daemon's `schema/refusal_test.exs`. The desktop app carries the
  same number.
- Pin: `provenance/sync-rules.json` pins `c057a514` (desktop 1.0.0 on `main`, no migration;
  schema contract still `desktop-1be615c`, 60 migrations), admitted in `@adaptation_pins` with
  a `SOURCE_AUTHORIZATION.md` addendum. Two synced files changed upstream since `b2982d0f`,
  `domain/mcp/client.ex` and `domain/lsp/client.ex`, and only in the `clientInfo` version. Both
  carry the CLI patch, so the sync stopped on two conflicts; each was resolved by keeping the
  patch's comment line with the new number, then the sync ran again with `--resolved`.
- Since the desktop and the CLI say the same version again, each of the two patches is only
  its comment line until either number moves.
- The first `mix test` after a version stamp can fail in `version_test.exs` and
  `refusal_test.exs` on beams compiled before the stamp; the same command passes once the apps
  have recompiled.

## ncode 1.1.0 (managed SSH update)

The three apps, umbrella and CLI `clientInfo` are 1.1.0. The desktop pin is `3759a698`
(no migration since `32451687`; both MCP/LSP versions now match the desktop, so their
patches retain only the CLI comments). The CLI's `domain/os_process.ex` patch tracks owner-exit
cleanup under `Engine.CleanupSupervisor` so an update cannot interrupt it. `managed-v1`
reports update readiness only for a matching installation. An `if_idle` request must recheck
under the sessions admission fence, then close through the normal serve shutdown path.
The first 1.0.0 Linux release has no such fence and must be stopped manually before upgrade.

## Pass 89a (ncode serve) facts

- **`ncode serve`** (`Release.Serve`, `Release.ServeControl`, `Release.Bridge`):
  - `--foreground` holds the lease and the guarded storage (`PersistedSession.with_serve_storage/4`, whose `before_close:` runs on every way out once the lease launcher has started; `foreground/1`'s own `after` ends the startup hold on earlier failures) and runs `SwarmCode.Daemon.Serve.Stack`: a GenServer owner of a `one_for_all` supervisor (max_restarts 0) of a Task.Supervisor, a DynamicSupervisor of `PersistedBackend`s, `Serve.Sessions` and `Daemon.Service` with `:admit`, on `<runtime>/daemon.sock`.
  - `daemon.json` (`Serve.Manifest`: 0600, atomic, at most 4 KiB, read through the opened handle's `fstat`) is written after the socket listens and removed by its owner only, while it is its own (same nonce); a start under the lease first clears a socket and manifest left by a hard exit. The exact keys `version body_version source_epoch nonce pid started_at` belong to this `body_version`: a manifest gains or loses a key only with a new body version. `body_version` is read first, so a manifest of another body version is `{:error, {:other_version, %{body_version, version, pid}}}` (`version` and `pid` may be nil) and names that serve only for a version message, never for attaching or stopping a process.
  - The close: first the sessions' shared closing flag (the `:atomics` cell in `Stack.start/1`'s info, set by `Serve`'s `fence/1`, a write and no process call, on every way into the close; gate C-4: README's cutoff is the start of the close, so it comes before `stop_accepting/1`, whose owner call can take the Service's whole stop), which every backend reads at each drain step and before it admits a launch, and a backend started later reads at its `init/1`: from then on no queued prompt starts (a turn that ends while the listener stops leaves its successor queued) and every run-launching request a backend admits (a `dispatch` send, `run.retry`, a `continue`, a launching feature command) is refused `busy` with "ncode serve is closing, so this was not sent and nothing started."; then `Stack.stop_accepting/1` (attempts to stop the Service and its connections and remove the manifest; either operation can time out; a manifest it could not remove stays pending and `Stack.stop/1` tries again), `Stack.quiesce/1` (it takes `Stack.start/1`'s info, the sessions table and its shared closing flag, never the stack's owner, so an owner that answered neither call in time still leaves the sessions closing before the runs stop (gate C GCS4); it sets that flag again (idempotent; a standalone quiesce sets it first), then `Sessions.quiesce/2` asks every backend to stop draining its queue, so a backend that was inside a callback has left it and a stopped turn starts no queued prompt), `PersistedSession.stop_live_runs/0` (`Daemon.Shutdown`, run once inside `PersistedSession.with_shutdown_once/1`), `Stack.stop/1`, then the storage. Each of the three Stack calls answers `:ok` or an error (a timeout); an error does not end the close and makes the exit code 1. The watchdog's window is `Serve.close_deadline_ms/0` = `Signals.deadline_ms/0` + `Stack.stop_budget_ms/0`; never restate either number. When every bound is reached the watchdog halts with the signal's code, which is its purpose. A clean close on SIGTERM exits 143 (129 on SIGHUP in a terminal). A storage whose recovery does not finish in time (`{:error, :recovery_timeout}`) is exit 1, `startup_failed`, with the action "Run ncode serve again; if this repeats, check serve.log."
  - The traps are installed once: `foreground/1` creates a startup hold (`Signals.startup_hold/0`) and installs them with `held: hold`, so a signal during the storage's opening (backup, migrations) notifies the owner but starts no deadline. `run_stack` ends the hold in place at its entry (`Signals.end_hold/2`; the traps stay installed), and `with_serve_storage/4`'s `before_close:` ends it on every other way out once the lease launcher has started (`foreground/1`'s own `after` ends it on earlier failures). Unless both its stdin and its stdout are terminals (nohup, cron, systemd, a redirected stdout), the serve traps SIGTERM only and SIGHUP is `:ignore` (`:os.set_signal/2`; `System.untrap_signal/2` alone leaves it at `:default`, which ends the VM). A stop during the opening (`RepoLauncher.await_ready/2`, `PersistedSession.storage_ready_ms/0` = 120 s, then the boot recovery, `recovery_timeout_ms/0` = 30 s) waits for it: `Serve.stop_window_ms/0` = `opening_bound_ms/0` + `close_deadline_ms/0` is what `TimeoutStopSec` and `serve stop`'s waits derive from (gate C, Q-13.3 option B). A SIGKILL of the VM and its directory broker together (power loss, OOM) between the backup's two final links leaves `<operation id>.sqlite3` without its manifest in `backups/`: every start that needs the migration is refused `backup_failed` until that file is moved away; hidden staging copies and source pins are never swept (`pass89a_serve_close_test.exs`, Q-13.3).
  - `Serve.state_dir/0` (`serve.log`, `serve.out`, `serve_install.json`) is canonical (`Paths.resolve(…, env: %{})`), like the database and the socket: the runtime folder ignores `XDG_*` on Linux and `TMPDIR` on macOS.
- **Lobby and sessions.**
  - The `daemon.json` nonce admits a lobby (capability `session` only). Each successful `session.open` (global scope) answers a **fresh nonce and source epoch** for the client's next connection. It starts one `PersistedBackend`, or reuses a client-less backend that shows the conversation, was opened with the same approval mode and whose extra read roots now (its `--add-dir` ones plus any `/add-dir` added) equal the open's resolved ones (`PersistedBackend.reusable?/4`), or hands the conversation over from a client-less holder that owns nothing a stop would end (`PersistedBackend.handoff?/3`: the holder is retired and the conversation opened again). The client reconnects with the nonce and epoch. The answered session, new or reused, is reserved for that client (`awaiting`, admission lane A2, owner decision Q3: the newest opener is refused) until its first hello: meanwhile another open of the conversation is `conversation_busy` and `skip_held` passes it over. A reservation whose client never comes ends at the grace, and its nonce then admits nobody (G5); a client admitted once keeps its nonce (it may reconnect) until the backend ends or a later open reuses that backend, whose own nonce then replaces it (F117, `Sessions` `attach/5`).
  - Home, the bare `--resume` picker and `ncode settings` without a conversation override send `session.open` with `skip_held: true` (`PersistedSession.skip_held?/3`): the serve opens the newest conversation of the project that no connected session holds (a client-less holder it can reattach counts as free), else a new one. An explicit selection (`--resume <id or title>`, `-c`, cli.json `startup_conversation: latest`, `NCODE_CONVERSATION=latest`) of a held conversation is still refused (`conversation_busy`, Q3).
  - Never share an epoch between clients: wire request ids derive from it (`daemon.ex` `wire_id/2`), and the `CommandLedger` would replay one client's outcomes to another.
  - `Connection` admits each hello through `config.admit` in its own process, within one handshake deadline, so `Sessions` monitors it. On the peer's EOF every connection (not only serve's) cancels its pending watch requests, releases its watches and drains the other requests in flight until they settle or time out.
  - Opens, handoffs, rollbacks and retirement stops run in one serialized lane. An open monitors its caller and has a deadline. A late open that created its conversation is rolled back; a backend that took over an existing conversation is kept without a client to drain its queue, and can be reused; after its grace it is retired only when `PersistedBackend.retirable?/2` says yes.
  - One conversation, one backend: `Serve.Claim` (`{:serve_conversation, id}` in `Domain.Registry`). An open whose holder has a connected client, is outside the sessions table or declines the handoff is refused `conversation_busy` (the CLI says exit 1, `session_unavailable`, never its own `conversation_busy` word); a session with its own `--approval` is refused a conversation with queued or journaled prompts. A switch inside a session into another backend's claim is refused with the outcome reason `busy`; it never stops another backend. When that holder is a session of the table with no client (`Sessions.idle_holder?/2`, a read of the table's ETS), a job of the backend asks the holder's facts (`PersistedBackend.resume_route/3`, in the job's task) and the words name what opens it (`PersistedBackend.resume_words/2`, inside the client's 500-byte refusal bound; admission lane A1): `:plain`, "Open it now: ncode --resume ID in this project. …", when the holder no longer holds it, a handoff is ready (`handoff?/3`'s test) or the holder shows the conversation, was opened with no `--approval` and has no extra read folders (`state.extra_read_roots` is `[]`: none given with `--add-dir` and none added since with `/add-dir`, `add_read_root/3`; a reuse, its work included); `{:folders, roots}`, "After pending work ends: ncode --resume ID, or now with its --add-dir folders (…), in this project. …" (the folders only while the words fit), when it shows it, was opened with no `--approval` and has extra read folders (`--add-dir` or `/add-dir`; an open given exactly those with `--add-dir` reuses it); `:wait` (it shows another conversation or has its own `--approval`) and `:unknown` (no answer), "After pending work ends: ncode --resume ID in this project. …". A `!cmd` belongs to the conversation it was typed in (B9): a switch away keeps that conversation's claim until the command ends, its output is saved there, and only that conversation shows or stops it. A `/delete` of the shown conversation (typed or queued) whose replacement another session holds lands on a new conversation of the project, else the newest one it can hold; when neither works the backend ends with `{:shutdown, :conversation_deleted}` after saying why (E29). A serve backend counts runs, lists waits and toasts them for its own project only (`Elsewhere.facts/2`, `Elsewhere.of_project/2`; B11); a standalone backend keeps the whole VM's. The same holds for a run's end (gate C-1): a serve backend toasts "Finished" from the typed `{:run_notice, …}` on `"ui"` (`RunServer.notify_end/6`, synced, unchanged) for its own project's runs only (a research's hidden conversation counts for its research's `project_id`), in the words of the engine's VM-wide notice read back from the run's row (`Elsewhere.finished_words/2`, one query), with the toast's `run_id` and `conversation_id`; the VM-wide `{:notification, :finished, text}` then only arms Home (which lists every project). A standalone backend toasts that notice, as before, and ignores `run_notice`. Backends call `SessionConfiguration.prepare_shared/2`, never `prepare/2`; a client effort that differs from the serve's is `effort_conflict`.
  - A session with no connected client gets `grace_ms` (default 30 s) from its open, a reattach or its last client leaving. After that, an owned task asks `PersistedBackend.retirable?/2`: yes queues its stop at once; no asks again every `idle_check_ms` (default 5 s). The following keep it: live runs or a compaction chain of the conversation it shows, a running `!cmd`, a settings job or task, and queue work (held prompts, or a stored queue still to drain). An idle paused or exhausted stored queue alone does not keep it (phase gate A); a pending queue-recovery journal does. A decided stop asks the backend again in its own callback (`PersistedBackend.fence_stop/3`): it either fences its drains and is stopped, or answers `:kept` and stays. `max_sessions` (`Sessions.default_max_sessions/0`, 32) bounds the backends; at the limit an open asks `retirable?/2` of the client-less, unreserved sessions oldest first and stops the first that says yes (capacity sweep), else it is `capacity_exceeded` (the CLI: exit 1, `session_unavailable`, "ncode serve is at capacity for opening sessions."). Neither a client leaving nor a retirement stops any run.
  - `run.pending` answers `RunProcesses.pending?/1` for an attached `-p`. `Attach.pending_checker/1` asks a fresh lobby per check and answers `true | false | :unavailable`; `:unavailable` ends the one-shot with `session_unavailable`, never as "launched nothing" (AGENTS "never reintroduce" rule on launch_pending).
- **Attach.**
  - `Release.Attach.detect/2` reads `daemon.json` from the canonical runtime folder (`Paths.resolve(…, env: %{})`, as `BootConfig.canonical/3`) and greets the serve (`Attach.live/2`: `{:ok | :busy, probe} | {:mismatch, probe | foreign_probe} | :none`; only a dial answering `:enoent` or `:econnrefused` proves that nobody listens).
    - A serve of this body version that greets with the manifest's epoch → attach. Detection, the lobby open's connection, each `run.pending` connection and the attached screen's bind allow `ServeClient.connect_timeout_ms/0` (5 s) apiece because each can start a fresh `ncode bridge`. Local service controls still use `Attach.live/2`'s 2 s greeting or their shorter remaining deadline. Standalone screen binding and partial-frame limits are unchanged.
    - A manifest of another body version whose socket accepts or cannot be checked → `serve_version_mismatch` (exit 3). It is never greeted, attached to or stopped through its pid, and its nil version or pid renders as `unknown`.
    - This body version with another epoch, or no greeting while the socket still accepts or cannot be ruled out → `session_unavailable` (exit 1, `Attach.unavailable/0`).
    - No manifest, one that cannot be read, or a manifest (of any body version) whose socket nobody accepts on → own storage, as before. A serve that is starting or stopping holds the lease without a manifest: the lease refusal names it (`PersistedSession.lease_holder/1` → `{:serve, pid}`): "ncode serve (process N) is using your conversations; it is starting or stopping." and "Wait a moment, then run ncode again." (exit 3, `data_lease_held`).
  - `config :swarm_code_cli, :serve_attach, false` in test; attach tests pass `enabled: true`.
  - The attached TUI runs `run_ui(…, {:attached, socket, opened})` (no backend, no storage, no run stop, no standalone exit summary). A normal close prints "Left ncode serve; its runs keep going there." and a `Resume:` line; a signal adds "ncode: closed by SIGTERM; ncode serve keeps its runs going." (or SIGHUP) and exits 143 or 129; a signal while the session opens prints "ncode: closed by SIGTERM while opening the session." (or SIGHUP) when the open failed, and the normal close words with the signal line when it succeeded (the `Resume:` line names the opened conversation); a lost connection prints "The connection to ncode serve closed." and a reconnect line. `Init.attached?` makes the quit ask only about unsent work.
  - An attached `--model` (a non-empty `SWARM_MODEL_OVERRIDE`) is refused (exit 2, `usage`): `SessionConfiguration` is VM-global. An attached `--plain` is refused (exit 2), also when the launcher picks it because stdin or stdout is not a terminal. Session options the protocol refuses (a `--resume` title over 120 characters, say) are `Attach.invalid_request/0` (exit 2, `usage`; it never echoes them). An attached `-p` stops nothing on a signal and leaves runs it did not start alone. Pass 89a headless lane: an attached `-p` with `--max-turns`/`--max-budget-usd` is refused before `session.open` (`Attach.limits_refusal/0`, exit 2, `usage`). A message that joined another session's turn (`foreign?`) is followed to its end, but when that turn waits for an approval or a question `OneShot.leave_waiting/2` ends `-p` with exit 1 `turn_waiting` and `ncode --resume ID`, never answering or stopping it. A `-p` data source (`Headless.source_options/1`, `Daemon` option `dispatch_queue: false`) sends every `dispatch` `send` with the optional `"queue" => false` (`ServiceRequest.optional_param_keys(:dispatch_send)`): `PersistedBackend.enqueue_or_refuse/3` refuses with `would_queue` what it would queue (a message during a compaction, `/compact` during a turn, the steer race), and a backend with its own `--approval` refuses to steer a turn it did not start (`foreign_turn?/2`, `started_runs`; also `run.steer`) with `approval_mismatch`, since the turn's mode lives only in its `RunServer`; both reach `-p` as `prompt_not_sent` with the service's words, and a `queued` outcome is `run_not_started`. A send (a prompt or a command that starts a chat turn, from `start_turn`, `send_command` or the queue's `pop_head`) that the engine chains onto an automatic compaction is linked by `PersistedBackend.note_chain/4`: the turn's user row is found by its place (the first user row after the compaction's own `compact` row that was stored before it had a run, `chained_message/2`), never by its text. The compaction's `RunSummary` then carries `chained: true` and the turn's `continues_run_id` (optional wire keys; `parent_run_id` stays nil because the composer and the keymap read nil as the live turn), so `OneShot.follow/2` follows the turn and waits while `RunProcesses.chained?/1` holds the chain's key; the turn then stands for the prompt (its answer, state, exit and `run_id`; the compaction's summary is not printed and a failed compaction is only said), and a chained compaction whose turn is never found ends `run_not_started`. An attached screen refuses the hand-off to the plain presenter ("The plain presenter cannot attach to ncode serve; use ncode -p."), and Settings Import/Export make a relative or `~` path absolute against the terminal's own folder and home, since the settings command runs in the serve's VM: `ImportExport.local_path/2` reads them from the owner's `launch_facts` (`cwd`, `home`, `PersistedSession.launch_facts/3`), never from the environment, refuses an empty export name, and the import page shows only the preview its own answer bound (`awaiting`, then `task_id`; `Responses.bind_page/3`): of a file asked again before the answers came, whose answers can arrive in either order (each request runs in its own process on the service), the preview the service kept: it runs one preview per file and a start stops the one running (`Tasks.start/2`), so the page keeps the wait's answers (`answered`) and binds one still running, else one not stopped, else the last, and when its bound preview ends while another of them still runs it follows that one (`Responses.follow_newer/2`; a user's own stop of the only preview keeps its ✗ line); a page opened afresh shows this terminal's newest preview that read its file (its task entry `done`), the one whose last delta arrived last, until a tick or tick all binds the page to the preview shown (with none shown nothing is ticked); a preview that failed, timed out or was stopped says so on the page and draws no table, also once the task view its end asked for (no rows) has arrived (`ImportExport.preview/2` draws only a `done` task).
  - Gate C integrated (headless): a `"queue" => false` send goes through `PersistedBackend.one_shot_send/3`, which records the ids an accepted image `/attach` of this `-p` newly staged (`one_shot_staged`) and consumes exactly those (`unstage_one_shot/1`) when any later send of the `-p` is not accepted, so a refused prompt or a failed second `--image` leaves nothing for a later prompt. A `-p` whose prompt never reaches the backend (refused by the client's `provider_refusal`, or killed after its `/attach`) sends nothing more: each connection that watches is monitored once (`track_client/2`, `clients`; a closing connection unwatches first, which drops its watches' own monitors), and the end of the last one (`client_left/1`; never an unwatch or an overflow, a source never connects again) and `terminate/2` (`unstage_on_stop/1`, after `keep_held_prompts/1`'s journal) unstage `one_shot_staged` too. Gate C-1: `one_shot_staged` holds `{conversation id, attachment id}` pairs, the conversation each image was staged in, and `unstage_one_shot/1` consumes them there (`consume_staged/3`): in the shown conversation only what no send took, in one the session left all of them, so a `-p` prompt that switches the session (`/new`, `/clear`, `/resume <id>`, a `/delete`) leaves nothing staged behind. `OneShot.send_prompt/1` refuses a prompt that is `/attach` (any case, its first word as `SwarmCode.Commands.parse/2` reads it, so `/ attach` with blanks after the `/` too; gate C-3) before anything is sent, its `--image` files included (exit 1, `prompt_not_sent`, "… give the image to the prompt with --image."): it would stage an image for a later message, which a `-p` never sends, and say success. Gate C-3: `PersistedBackend.command_name/1` and `add_read_root/3` read a command's name and argument the parser's way too (`command_parts/1`: the text trimmed, then what follows the `/` trimmed and split at its first blanks), so `/ compact` waits for a running turn like `/compact` (a `-p`'s is refused `would_queue`; it used to start a compaction beside the turn), the image of a `-p`'s `/ attach` is its own (`one_shot_staged`), and `/ add-dir <folder>` adds that folder. A message with images or refs during a compaction is refused like any other `-p` message (`without_chat/3`), and `dispatch_send` reads the chat runs once (`steer_or_queue/4` takes them; a turn that ended between two reads crashed `hd([])`). With `--approval`, `send_command` refuses (`resume_mismatch/3`, `approval_mismatch`) `/resume-run` (the frozen dispatcher resumes under the project's mode) and a `/workflow resume` of this conversation whose resumed mode (`Workflows.resume_override/2`, else the project's current mode when the stored override is nil, `resumed_mode/2`, which is what `Operation.current_mode/1` decides in) is not the session's. The queue's drain starts such an item anyway (whoever queued it asked for it), but `note_queued/4` neither notes its run in `started_runs` nor links its chain, so a message of this session is refused there (`foreign_turn?/2`) instead of steered into a turn of another mode. `note_chain/4` skips a typed `/compact` and keeps a link whose lookup raised as `message: :unknown`, asked again in `resolve_chain_links` (the compaction stays `chained`), instead of dropping it. `Headless.run_attached` takes a `{:shutdown_signal, sig}` already in the mailbox when `session.open` fails: "ncode: closed by SIGTERM while opening the session in ncode serve." (or SIGHUP), exit 143/129, reason `sigterm`/`sighup`.
  - `ncode acp` does not attach in 89a: while a serve that greets is detected, each prompt fails with exit 2 (`usage`) and "ncode acp cannot attach to ncode serve yet. Stop ncode serve (ncode serve stop) to use ncode acp." (`Acp.serve_refusal/0`, passed as `Headless.run/2`'s `serve_refusal:`).
- **`ncode bridge`** (`Release.Bridge`): `Bridge.run/1` has one coordinator (it and the caller monitor each other) that owns the socket, a reader (stdin → socket) and a writer (socket → stdout), both linked under the coordinator's `trap_exit`. One stdin frame is outstanding at a time; frames are 1 byte to 1 MiB in both directions, and each stdout write is acknowledged before the socket is read again. The serve is dialled only once the first stdin frame is complete: stdin that ends before its first byte exits 0 without dialling. Stdout carries the protocol stream byte for byte, nonces included (the one exception to the nonce rule); every diagnostic goes to stderr or `cli.log`. At stdin's end: a write shutdown, then up to 30 s (`drain_ms`) for the replies.
  - Exit 0 when the serve closes at a reply boundary with nothing read, held or unsent. Exit 1 on stdin or stdout that cannot be put in binary mode, a bad or cut frame, a frame with no bytes for `partial_ms` (2 s; the clock restarts at every read that returns bytes and pauses while stdout is written), a failed send or stdout write, the drain expiring, a crash, or a dial that fails without showing that the serve is absent. Exit 2 on arguments. Exit 3 when there is no serve to reach: no socket path, a path no serve can listen on, a runtime folder that is not private (not a 0700 directory of this uid: "ncode: ncode serve's folder on this machine is not private (a 0700 folder owned by you), so ncode bridge did not connect."), or a dial answering `:enoent` or `:econnrefused`.
  - The packaged `ncode bridge` (`Bridge.main/1`) traps SIGTERM and SIGHUP and halts inside the trap with 143 or 129 (`Signals.exit_code/1`); it never stops the serve.
- **Install, stop and update** (`ServeControl`):
  - Linux only (macOS refuses `install`); refused while a serve runs. A systemd user unit `ncode.service` (first line `Plan.unit_header/0`; never replaces or removes a unit without it; `TimeoutStopSec` = `div(Serve.stop_window_ms(), 1000) + 5`, `SuccessExitStatus=129 143`, `KillMode=mixed`), linger by the numeric uid, readiness awaited; a failure tries to put the previous unit and its enablement back (best effort). ExecStart is the absolute path of this ncode (never `%h`); `Restart=on-failure`, `RestartSec=5`, `RestartPreventExitStatus=2` and `StartLimitIntervalSec=600`/`StartLimitBurst=10` in `[Unit]` (exit 3 restarts: a lease can be held for a while; the numbers are the owner's to tune). The installer transaction (Gate C installer lane): install reads the unit's bytes, its enablement, linger (`loginctl show-user <uid> -p Linger`) and the record's bytes first and checks each change against them (a unit that was absent is published with `create`, `AtomicReplace` `replace: false`; the rollback writes or removes only the bytes it wrote; a crontab is replaced only while `crontab -l` still lists what was merged; the record is published with `create` when it was absent and written only while it has the bytes read, and another record there is left as it is and said, under systemd with the attempt taken back out); the previous unit is enabled again only once its file is back and the reload worked (round 3, B1: a rollback before `enable --now` never touched the earlier unit's enablement, so with its file back it stays enabled, a failed reload said, and with another file there it is disabled now; a disable that fails is said as still enabled); an install record that is a link, not a regular file, over 4 KiB or unreadable refuses the install before any change (B2: only the serve probe and the private state folder come first; no unit, linger, crontab or record is touched); linger is turned off only when it was `Linger=no`; under systemd the record is committed (a `{:post_publication, _}` record counts as written) before the earlier @reboot line is removed; switching from systemd to nohup, a record that says systemd is removed with ncode's unit (only while it has the bytes read), so `status` never names a removed unit after a signal or a failed nohup record; when ncode's unit cannot be removed or changed meanwhile (`remove_own_unit/1` `{:error, :remove | :changed, disabled}`), install stops there (exit 1), retires that record only when the unit was disabled, and its words say what the disable did, what became of the record and what `status` now says (round 3, B4). Forward steps are `step/1`s: a signal at a guarded callback's check (`control/2`) takes the attempt back out with `settling/1`'s callbacks (they never throw, hold `Signals.hold_deadline/1` while a signal waits) and the exit code is the signal's; the commit and every rollback run to their end. The control traps (`Serve.trap_control/1`) carry a section hold (`Signals.section_hold/0`, round 3, B3) that the commit and every rollback hold while they run (`section/2`, released in an `after`), so a first signal during a long step (`disable --now`) arms the watchdog with no deadline until the section ends. A background start is ready only when the greeted pid is the launch's `$!`; failure sentences go to stderr (`warn`). The background script (`ServeControl.background_script/0`, D23) starts the release beside the launcher (`bin/swarm_code_cli eval 'SwarmCodeCLI.Release.main(System.argv())' serve --foreground`, the command line `serve_kind/1` recognises), never the launcher again, so the detached serve runs with the environment its launcher already decided: the same names and values as a `serve --foreground` of that shell, and the `NCODE_EFFORT` the release reads equals its clients' (no `:effort_conflict`) (`pass89a_serve_env_test.exs`, through the real launcher and loader, both alias pairings for model and effort). Else `nohup` (under `setsid` when `command -v setsid` finds it) and an `@reboot` line put first in the crontab (`Plan.merge_cron/2`, checked by `Plan.installable_cron?/2`; `Plan.own_line?/1` is exactly the line it writes), so the crontab's `NAME=value` lines do not apply to it. A crontab that cannot be read or changed leaves the serve started but not restarted at boot, and install says so.
  - Only "no crontab for" counts as an empty crontab. Switching methods tries to remove only the other method's own unit or line (best effort).
  - `stop`: for a running serve, systemd is asked only when its `MainPID` is the serve's pid, else SIGTERM to that pid, then it waits for the pid to go (exit 0, and 0 when nothing runs). A serve of this body version that does not answer is stopped the same way only after a bounded, injectable identity check confirms the pid (a positive integer, a live process of this uid, an ncode `serve --foreground` of this installation, started no later than the manifest's `started_at`); else exit 1 with no signal and no unit stop: "ncode serve (pid P) does not answer, and ncode could not confirm that process is it." A serve of another body version is never signalled: exit 1, "ncode serve version V (pid P) speaks another protocol, so this ncode cannot stop it. Stop it with the ncode that started it." A nil version or pid of another serve renders as `unknown`, never as an empty string or `nil`.
  - Every system command goes through `ServeControl.Command.run/3` (`OSProcess.run/3`: bounded wait and bytes; the tree is killed through `ps` and `kill` when they are on the PATH).
  - What the probe calls stopped is settled before anything says "not running" (`ServeControl.settle/1`, pass 89a updates lane C14/C15/T14-F3/F8): the lease's owner record (`instance_owner.json` at the canonical data folder, read bounded and never through a link) naming a live `serve --foreground` of this uid is "starting or stopping" (signalled by `stop` only when it is this installation's and started no later than the record's `acquired_at`), ncode's own systemd unit `activating`/`active`/`deactivating`/`reloading` is "starting or stopping under systemd" (`stop` runs `systemctl --user stop` and needs `inactive`/`failed` after), a manifest of this body version whose pid is gone (ESRCH, or a process that started over a second after its `started_at`) beside a socket nobody accepts on is stale (`status` and `stop` name it; since round 3 no control moves or removes it: the next serve's start does, under the lease, `Stack.clear_stale/1`), and anything undecided (a socket that answers or cannot be ruled out, a manifest it cannot read or of another body version, a holder ps cannot identify, systemd not answering) is exit 1 with words and no signal. Nothing here takes the lease.
  - Updates lane round 2: a serve is a process whose arguments after erl's first `-extra` are exactly `--eval SwarmCodeCLI.Release.main(System.argv()) -- serve --foreground` (`ServeControl.serve_args?/1`, `release_entry/0`; `serve_command?/2` adds the `-root` before them), so a `-p` whose prompt ends like a serve is `:other`, never signalled (the entry test parks real VMs with an erl `-eval` before Elixir starts, so the entry never runs); `PersistedSession.lease_holder/1`'s words read the holder the same way (`ps -ww`). Every piece of evidence is weighed before one is acted on: a socket that answers or cannot be ruled out, or an unidentified holder, outweighs a busy unit; a serve holding the lease is signalled only when the manifest there is absent, names it, or is stale (another body version's: `{:foreign_holder, …}` words, exit 1; one it cannot read, or naming another live pid: exit 1). `unit_state/1` answers `{:unknown, why}` for a unit file it cannot read and for ncode's own unit with no `systemctl`; a readable unit the user wrote and no unit file stay idle. After `systemctl --user stop`, only systemctl's own `inactive`/`failed` (asked whatever the unit file says) followed by a fresh `settle/1` that is `:absent` (or a stale manifest, named) says stopped; anything else is said, never signalled.
  - Updates lane round 3: (B1) a serve writes `serve-storage-<os pid>.json` (`ServeLifecycle`, 0600, beside serve.log in `Serve.state_dir/1`) in `PersistedSession.with_serve_storage/4` before the launcher asks for the lease and removes it only when `close_owned_runtime/1` answered `:closed` (`with_launcher/3`'s `after_close`); `CrossAppLease` takes the lease before it publishes `instance_owner.json` and removes that record before it lets go, so the storage record is what covers those moments. `settle/1` weighs it with the owner record (`occupant/1`: undecided wins, then a serve): a live process of this uid that started no later than the record's mtime is a serve starting or stopping (signalled only when `serve_command?/2`), a gone or reused pid is nothing, a pid it cannot check or a folder it cannot read is undecided. A serve's start prunes the records of pids `kill -0` confirms gone. A record that cannot be written refuses the serve. (B2) `serve_kind/1`: only `--no-halt` (the release's `start`) or the release's `eval` whose first word is not `serve` is `:not_serve` (`:other`); a bare `serve` or another `serve` word is `{:maybe_serve, pid}` and anything else `{:lease, pid}`, both undecided (refused, never signalled); `PersistedSession.lease_holder/1` gives a bare `serve` the serve's words. The launcher normalises a bare `serve` with `uname -s`, and when that fails or names neither, with bash's `OSTYPE`. (B3) a busy unit never outweighs a manifest it cannot reconcile (`settle_rest/3` asks both; another version's, a live writer's or an unreadable manifest is undecided: no `systemctl stop`). (B4) a stop through systemd's MainPID confirms like a unit stop (`after_systemd_stop/4`: `inactive`/`failed`, then a fresh settle, each answer checked against the stop's one deadline). (B5) a stale manifest is never moved or removed by a control; `stop` exits 0 and says the next serve's start removes it. (B6) an owner record it cannot read is `{:owner_record, path}`, whose words send status and stop to `ncode doctor` (its foundation open replaces the record while it holds the lease and removes its own at its close; `CrossAppLease` replaces whatever record is there); `status` prints the action of anything undecided. `FoundationGate`'s test-only `lease_options` also take `owner_atomic_replace_opts` (to hold a serve between taking the lease and publishing its record).
  - Updates lane round 4: `@pids` stays `2..2_147_483_647` (R3-14.3: process 1 is never checked or signalled), but a Linux serve can be a container's process 1, so a storage record or owner record naming 1 is undecided (`{:init_storage, path}`, `{:init_lease, path}`): update refuses, status says unknown, stop exits 1 with no `kill -0`, `ps`, signal or `systemctl`, and the words never say to end process 1 (wait for it, or, when `ps -p 1` is not ncode, remove the storage record or run `ncode doctor`).
  - Updates lane round 5: a serve that greets as process 1 (a container's first process publishes its OS pid) is never asked about through systemd, checked or signalled either: `stop` exits 1 ("ncode serve answers as process 1, and ncode never signals process 1.", then to stop it where it runs) and `update` refuses with those words instead of sending it to `ncode serve stop`; the default `signal` and `liveness/2` refuse a pid outside `@pids`, and a serve's start never checks or prunes process 1's storage record (`ServeLifecycle`). The settle after a systemd stop runs inside the stop's one deadline: each check (`kill -0`, `ps`, `id`, the socket's dial, `systemctl show`) gets at most what is left (`checked/2` with `:until`), none starts once it has passed, and an expired check is undecided, never absence.
  - Updates lane round 7: ps prints whole seconds, so `ServeControl` reads the wall clock (`wall`, injectable; `now_ms` stays the budgets' monotonic clock) before and after each ps sample and places a start only inside that span (`sampled/2`): a pid is reused only when it started after the record (`acquired_at`, a storage record's mtime, a manifest's `started_at`) beyond doubt (`later?/2`), and a process is signalled only when it started no later than the record beyond doubt (`no_later?/2`; also R1's unanswering serve, so a start in the record's own second is refused). A late ps answer never clears an update. Every manifest read of `ServeControl` (the settle's and its default probes') takes the uid from a bounded `id -u` and calls `Manifest.read(path, uid: uid)`, never `read/1`, whose uid lookup has no limit; inside a stop's deadline a check that answers at or after it is not taken, and a unit it could not ask about skips the manifest read. Process 1 is never looked up for words either: a lease record naming 1 gives `PersistedSession.init_holder_words/0` (no `ps`, no Ctrl-C, kill or close advice; `lease_words/2` likewise), a greeted process 1's `status` asks systemd nothing, and a manifest naming 1 with nobody on its socket is undecided (`{:init_manifest, path}`) with the way out once the user has checked that no serve runs: start ncode serve once (its start removes the file under the lease) and stop it; beside a serve holding the lease it is `{:held_init, pid, path}`.
  - Updates lane round 8: `occupant/1` asks the storage records only when the holder was decided, and hands them what kill -0 and ps said of the holder's pid; a storage record naming the same pid whose answers disagree (alive then gone, gone then alive, another uid or command line, start spans that do not meet) is `{:changed, pid}`, never acted on. The owner record's read and the storage scan are checks of their own (`checked/2`; a late one is `:expired`). `serve_command?/2` reads the root whole between erlexec's `-root` and `-bindir` (each exactly once), so a root that is this one's plus a space and more is another installation. The readiness probe's uid, manifest read and greeting share one deadline on `now_ms` (`Attach.live/2`'s `timeout:` may be a function asked right before the greeting; nothing left greets nobody), and `ServeControl.probe/1` is the controls' default probe, which `Serve.foreground/1`'s second-start check uses. A greeted process 1 is never ready under systemd (no MainPID query), and a second foreground start beside one says to stop it where it runs (`ServeControl.stoppable_pid?/1`). A pid kill -0 cannot answer for (`{:lease, pid}`, `{:lifecycle, pid, marker}`, `{:alive, pid, manifest}`) has its record's own way out once the user has checked: `ncode doctor`, removing the storage record, or a serve's start.
  - Updates lane round 9: ps's start spans are open, so two that only touch are two processes (`same_process?/2` is strict both ways), and a sample whose wall clock went back while ps ran gives no span (`sampled/2`: undecided). A stop's and a start's systemctl lookups (`systemctl_by/2`) read the clock again once they found the binary: a stop's unit stop and MainPID query and a start's readiness queries (MainPID, ActiveState) get only what the lookup left of their deadline, and none starts once it is spent (the settle's own `systemctl show` already runs through `checked/2`). A storage record whose pid is a live process of this uid that ps shows is not a serve (`serve_kind/1` neither `:serve` nor `:maybe_serve`), and that did not start after the record beyond doubt, is `{:not_serve, pid, marker}` (it may be the record's own writer, a serve ps cannot place, as a child-VM serve in `pass89a_serve_close_test` is, or a process that took the number in the record's second or the next): still `{:transitional, pid, {:not_serve, marker}}` (update refuses with the transitional words), never signalled, below a serve in `weigh/2` (a confirmed serve beside it is still stopped), and `status` and `stop` add the storage record's removal as its way out. A folder at the owner record's path (`{:owner_record_folder, record}`) is said as one: `ncode doctor` cannot replace it (a file is never renamed over a folder), so the words say to rename it once the ncode app and every session and serve are closed. The first foreground start's line (`Serve.listening_words/2`) says to stop process 1 where it runs, like the second start's words.
  - Updates lane round 10: a greeting proves the socket's serve (its nonce and epoch), not the manifest's pid, so `stop` of a serve that greets (`stop_greeted/2`) first confirms that pid like R1's unanswering serve (`serve_identity?/2`: this uid, this installation's `serve --foreground`, started no later than `started_at`) and, for both, that the lease's owner record, when it names a process, names that pid (`owner_of/2`; only the number is compared, the other pid is never checked or signalled); otherwise exit 1 with words, no `systemctl` query or stop and no signal. Process 1 keeps its own refusal with nothing looked up. SIGTERM gets what is left of the stop's deadline at dispatch, at most 5 s (`signal` takes `pid, ms`; an injected one-argument signal is still accepted). `same_process?/2` also refuses an elapsed time that went down between the two samples. A `{:not_serve, marker}` storage record beside a manifest that does not agree is `{:not_serve_manifest, pid, marker, why}`: the record's way out, then what the manifest alone needs. A dial refused with `:eacces`/`:eperm` is `{:socket_denied, socket}` (check who owns the socket and its folder), not "in a moment". A client start refused by a lease no owner record names (`PersistedSession.lease_holder/1` `{:unplaced, serve?}`, `serve?` from `ServeLifecycle.markers/1` in `Serve.state_dir/1`) says to wait, then `ncode serve status`: the serve's words when a serve's storage record is there, else neutral; never Ctrl-C, and nothing is looked up.
  - Updates lane round 11: a stop (greeted or R1's unanswering) also refuses a pid whose one ps sample shows a start beyond doubt after the owner record's `acquired_at` when that record names it (`owner_of/2` gives `{:agrees, acquired}`, `serve_identity?/3`); a start in that second or the next is not refused for it. `ServeLifecycle` records are `serve-storage-<pid>-<16 hex>.json` (`start_path/2`, new per start; `enter/2` answers `{:ok, path}`, `leave/1` takes it; `markers/1` gives `{pid, written, path}` and still reads a name without a token, `path/2`); a prune removes only the exact names it listed, so a later start that took a gone pid's number keeps its record. `{:unreachable, _}`/`{:incompatible, _}` beside a socket whose dial is `:eacces`/`:eperm` (`denied?/2`, one more dial) get the access words in status and stop (a confirmed unanswering serve is still stopped) and the undecided refusal in update; process 1 there never gets kill words. `Stack`'s cleanup refuses another body version's manifest (`:foreign_manifest`) and a socket something accepts on or whose dial cannot tell (`:socket_in_use`), both left alone; `Serve` says them with exit 3, and refuses a foreground start before the storage opens on `{:incompatible, _}`. The `{:foreign, …}` words are a manual removal once `ps` lists no serve. Round 12: `lifecycle/2` carries what each storage record's checks saw of its pid on to the next record of that pid (two records of one pid, owner record or not), so an answer that disagrees with any earlier one is `{:changed, pid}`; `Stack`'s cleanup removes only a manifest `Manifest.read_file/2` verified (else `:manifest_unverified`, left alone; `Serve` says it with exit 3), never one it found absent, and removes a manifest or socket only through `Manifest.remove_same/2` (renamed aside, compared by inode, put back by link when it changed); the manifest is published with `replace: false`; `Stack.start/1`'s `seam:` option is a test hook (`:cleanup_read`, `:socket_dialed`, `:publish`). OTP 28 exits the caller with `:badarg` for a socket path longer than an address holds, so every default dial catches that exit; `ServeControl` takes `:badarg`/`:enametoolong`/`:enotdir` as `{:socket_path, socket, {:too_long, bytes} | {:not_folder, path}}` (still refused, with repair words). `PersistedSession.lease_holder/1` answers `{:maybe_serve, pid}` (wait words, never Ctrl-C) for a recorded holder whose lookup placed nothing (`:unknown`: failed, raised, timed out, not the release's line) when a storage record names that pid; a known non-serve, or no such record, keeps the session words.
  - Updates lane round 13: `Stack` publishes `daemon.json` in a wall-clock second at least two after its VM's own start second (`published_at/1`, `:erlang.system_info(:start_time)`; bounded wait, test-only `clock:` option), so `serve_identity?/3`'s strict `no_later?/2` (no allowance) holds for a genuine serve that greets. `Manifest.remove_same/3` never renames anything back over the path: a replacement goes back only as a hard link or, for a symbolic link, a new one with the same target (macOS link(2) follows a symbolic link, seen in `manifest_test`); a folder, or anything once something is at the path again, stays under its hidden `.daemon.json.….removing`/`.daemon.sock.….removing` name, answered as `{:replaced, aside}`; a moved entry it cannot remove is `{:aside, aside, reason}`. `Stack.start/1` answers `{reason, aside}` and logs the name (never contents), `Serve` says it (exit 3, or 1 for a leftover it could not remove), and the serve's own manifest left aside stays pending and is removed from that name at the next try. `busy_words/1` (install, start) never sends process 1 to `ncode serve stop`.
  - `ncode update` runs `Serve.update_check/1` in the release (`ServeControl.update_preflight/1`) before its question, again after the answer and right before the download; `--yes` never bypasses it. It continues only on exit 0 together with `Serve.update_clear_token/0` as the last stdout line (update_check traps SIGTERM/SIGHUP, so a signal is 143/129 with no line); 3 is a refusal, 129/143 stop the update, any other answer prints repair words (stop the serve, then the hosted installer) and downloads nothing. `update_preflight/1` clears only a settled absence; a running serve, one that does not answer, another body version, a starting or stopping one, a stale manifest (its words: start ncode serve once and stop it) and an undecided probe are refused with exit 3. The hosted installer run directly does not check, and nothing holds a serve back between the last check and the installer's end.
  - On macOS the launcher sends a bare `ncode serve` as `serve --foreground`, so its command line is what the identity checks read; a second foreground serve while one greets exits 3 ("ncode serve is already running (pid P).") before it opens any storage. On Linux a bare `ncode serve` (`ServeControl.start/1`) with one already running says so and exits 0.
  - Gate C integrated: `install` and `start` act on the probe's `:stopped` only through `clear_to/2` (`settle_seen/1`, the settle with whether the lease was held): `:absent` and a stale manifest clear both; `start` also clears an undecided manifest whose words send the user to start ncode serve once (`{:alive, …}`, `{:init_manifest, _}`) when the lease is free and `unit_state/1` answers `:idle` again; anything else (a serve starting or stopping, the unit between states, undecided) is refused before any write, linger, crontab, systemctl change or launch (exit 1, `unsettled/3`). The fake runner in `pass89a_serve_control_test.exs` answers the settle's first `systemctl show` with `inactive` unless a test scripts it.
  - `ncode serve install` (systemd unit, linger, crontab fallback) is tested only with injected fakes; it is not verified on a real Linux system until the VPS acceptance (pass 89e, on a VPS the owner names).
  - A start or install whose serve ends before it is ready fails at once instead of waiting out the 60 s (the background launch reports its pid, `$!`; a systemd start is read from the unit's `ActiveState` and `NRestarts`). This early-exit detection is not verified on Linux: the Linux CI's background start, status and stop step is its first check.
- **Builds.**
  - Releases ship `_build/terminal-port/release/swarm-terminal-port` (`check_terminal_port.sh` builds it).
  - `package_release.sh` reads Mix's `start_erl.data` (no final newline), stages in a private folder and publishes only after it has listed the archive and checked the sum.
  - It checks `start_erl.data`'s raw bytes before any `$(...)` (at most 128, only the value's own bytes and one final LF; a NUL is refused), resolves every folder with `CDPATH` cleared and a sentinel after `pwd -P` (as `build_release.sh`, the `check_terminal_port.sh` it runs and `scripts/install.sh` do for their checkout; `build_release.sh` enters the daemon folder by its absolute path and `install.sh` builds with `MIX_ENV=prod`, the release it installs, so the release chain builds, checks and installs this checkout's port and release), and refuses a release whose `bin/swarm-terminal-port` or `erts-<erts>/bin/beam.smp` is not built for the target the archive is named after (read from the file header; a universal Mach-O is refused) or that lacks the ERTS, `lib/` or `releases/<version>/start.boot` that `start_erl.data` names. The archive is normalised: folders and executables 0755, other files 0644, `releases/COOKIE` 0600, root as owner, and with bsdtar no extended attributes, ACLs or file flags.
  - `launcher_test`'s `tty/2` runs through `scripts/ci/pty_run.py` (BSD and util-linux `script` differ). Its one deadline also bounds the copy to stdout: a reader that stops draining a full pipe gives 124, not a hang.
  - The serve smoke's waits go through `scripts/ci/bounded.py`: the command gets its own process group, which gets TERM at the deadline and KILL once the command has ended or 10 s later, while the command is still unreaped (so the group cannot be another process's); nothing is signalled after it was reaped, and a command that ended in time is only reaped. On Linux, cleanup removes the scratch folder only after `scripts/ci/settle_scratch.py` has ended and awaited every process of the smoke (found through pidfds by the scratch HOME in its environment or by `daemon.json` and `instance_owner.json`); otherwise the folder stays and the smoke fails. Turn 2's three forwarding markers are counted before the version-mismatch check, and once the proxy has stopped cleanly no bridge the check opened may have forwarded both ways.
  - `.github/workflows/linux-release.yml` (on `v*` tags, a push to the exact branch `ci/linux-89a`, or by hand; ubuntu-22.04 x86_64 with the full suite, ubuntu-22.04-arm arm64; both run the port's PTY suite (debug and release builds), unpack the uploaded archive into an empty folder with `scripts/ci/unpack_release.sh` (its sidecar, members under `ncode-<version>/` only, the runtime `start_erl.data` names), check that its terminal port is the tested release build and runs, and run the serve smoke on that unpacked tree, which also drives a turn through `ncode bridge` via `scripts/ci/bridge_proxy.py`, checks that a packaged `ncode bridge` exits 143 on SIGTERM and 129 on SIGHUP, and checks that `ncode update --yes` exits 3 while the serve runs; the sums job's `scripts/ci/release_sums.py` takes each sidecar only as the one line naming its own archive with its digest) is written but **not pushed**, so Linux is **not verified**: pushing `ci/linux-89a` (only) needs the owner's OK.
  - The hosted installer (llmotions `code/install.sh`): the one on `main` installs only `darwin-arm64`. Task 18's change is written as a local commit on the llmotions branch `pass89a/installer` (`4d03884c`), **not pushed and not deployed**: `release_target` maps `darwin-arm64`, `linux-x86_64` (`x86_64`, `amd64`) and `linux-arm64` (`aarch64`, `arm64`) and refuses any other system in one sentence; Linux needs glibc 2.35 or later (`getconf GNU_LIBC_VERSION`; no glibc, as on musl and Alpine, is refused); it downloads `ncode-<version>-<target>.tar.gz`, the name `package_release.sh` writes; `SHA256_LINUX_X86_64` and `SHA256_LINUX_ARM64` are empty until they are stamped at publish, so it refuses Linux ("ncode: this installer has no checksum yet for <target>.", exit 1) before any download. It does not check for a running `ncode serve`. Its own tests stand in for `uname` and the glibc version (`NCODE_TEST_UNAME_S`, `NCODE_TEST_UNAME_M`, `NCODE_TEST_LIBC`); it has not run on a Linux system.
- **Not in 89a**: hosts, ssh, the mirror, `--host`, a launchd unit on macOS, DesktopWatch for serve sessions, `ncode serve uninstall`, and `ncode acp` attached to a serve with cancel (89e). 89e: an attached `-p` over `ncode bridge` keeps one lobby client open for the whole turn for `run.pending` instead of a fresh lobby per check; 89d: decide where mirror watches live. A vanished remote client is a later pass's work. Open questions are in `~/dev/swarm-code/.claude/specs/89_ssh_remote/plan-89a.md`.

## Desktop pass 90 re-sync facts

- Pin: `provenance/sync-rules.json` pins `befc3d93` (desktop `main` after the pass 90 voice-mode
  merge, no migration; schema contract still `desktop-1be615c`, 60 migrations), admitted in
  `@adaptation_pins` with a `SOURCE_AUTHORIZATION.md` addendum. Since `3759a698` four synced
  files changed upstream (`domain/engine.ex`, `domain/engine/run_server.ex`, `domain/settings.ex`,
  `domain/settings/setting.ex`) and one is new (`domain/engine/question_answers.ex`); the
  patched `run_server.ex` merged without conflict and the other 15 patched files only had their
  recorded patches re-pinned.
- `Engine.start_chat_turn/4` takes `system_addendum:`, a non-empty binary of at most 2,000 bytes
  (anything else is ignored) that ends that one turn's system prompt.
- `Engine.QuestionAnswers.submit/3` is the desktop's one path that answers an `ask_user` wait:
  it records the answers as a user message with an `answers` attachment, then delivers them; a
  wait that is no longer pending is `{:error, :gone}` and records nothing. The CLI keeps its own
  answer path (`question.answer` through `RunServer.answer_question/5`) and calls neither this
  module nor the addendum yet.
- The keybindings map takes the `voice` action (default `alt+space`), `space` and F1-F12 as key
  names and a bare F-key; before this re-sync a CLI keybindings change or a settings import that
  held the desktop's `voice` binding was refused ("unknown action: voice"). The registry's
  desktop keys (`Registry.Desktop`) gained `desktop.keys.voice` ("Key · Voice: talk"), which
  `c74_registry_parity_test` compares with the domain's defaults, and `docs/settings.md` has its
  row. The desktop's later window, view and navigation keys (17, `close_window` to `zoom_reset`)
  joined the same way: a new desktop key needs its row in `Registry.Desktop`, with the desktop's
  own label, and the capture's grammar when it uses a new character (`[ ] / \` came with them).
  The settings TUI's key capture (`UI.Settings.Editors.KeyCapture`, `:desktop` mode) follows the
  same grammar: a captured Space
  is `space`, F1-F12 are `f1`-`f12`, and an F-key needs no modifier; the no-break space a macOS
  terminal sends for ⌥Space is `alt+space`, a key that carries Super or Hyper (a kitty-protocol
  terminal reports ⌘ as Super) is refused, never saved without it, and Meta counts as Alt.
- Covered by the CLI-local test
  `apps/swarm_code_daemon/test/swarm_code/domain/pass90_synced_test.exs`.
- Outside the sync: the rest of desktop pass 90 is desktop-only (`lib/swarm_code/desktop/voice/**`,
  the web layer, assets) or tests and docs.

## Runs in frames facts

The spec is `docs/superpowers/specs/2026-12-22-runs-frames/`. CLI only: no desktop change, no sync, no
migration, `body_version` stays 1.

- **Entries.** `UI.MainView.entries/1` folds a conversation's runs into entries (`:assistant`,
  `{:run, id}`, `{:research, id}`): chat turns, judged turns and compactions are the one Assistant, a
  workflow and the turn that wrote it are one, goal turns fold. One entry is today's stream with
  today's keys; everything below needs two (`many?/1`). A research is an entry when it was started
  here, else only beside two others. `entry.run` is nil for a research: check before reading it.
- **The view** is `State.main_view` (`:stream | :runs | {:entry, key}`), read only through
  `MainView.of/1`, `selected/1`, `opened/1`, `current/1` and `side?/1`. `Reducer.MainView` owns every
  change of it. The view moves by itself only when a conversation opens with other live work, when a
  run the user started appears, and after a send (it follows the message).
- **`Support.run/1`** is the run of `current/1`, and nil for a research, so Stop, Pause and Retry never
  touch a run that is not selected. Drawing code that needs some run of the conversation uses
  `Panel.Model.in_chat/1`.
- **Keys** (`MainView.keys?/1`, `choosing?/1`): Up and Down choose with an empty draft, Enter opens,
  Esc goes back and never stops a run, Ctrl-C stops the run of `stop_target/1` only, Ctrl-G inside an
  opened run enters the side list (without a side panel: back to All runs), a burst of arrows scrolls.
  With one entry `main_view_keys_test.exs` checks that every key of the table answers as before.
- **Where a message goes**: `MainView.target/1` names it, and `Keymap.composer_send/2` is the one
  answer to Enter. A live swarm, a goal and a workflow being written get `run.steer`
  (`{:lead, run, agent}`); a running workflow and an ended swarm, workflow or goal are asked about
  (`{:about, run}`: a new assistant turn whose message has that `reply_to_run_id`); a chosen Assistant
  gets its own messages, never the turn that writes a workflow or works for a goal. `!cmd` and `/`
  commands go to the conversation. On the wire that is `dispatch`'s `target`: `main`, `assistant` or
  `reply` with the run's id (`Service.FollowUp`); a serve older than these refuses the last two. The
  name on the input line and the request must agree: `main_view_send_test.exs` has the property.
- **Run mode, logs, keys window.** Ctrl-Y sends the next mode's own slash command (`UI.RunMode`),
  Ctrl-O is `{:tool_calls, :next}`, Ctrl-/ opens the layer `{:keys, window}` (`UI.KeyWindow`,
  `Reducer.KeyWindow`, `Projector.KeyWindow`). A new key goes through Settings'
  `Editors.KeyCapture` and is saved as the `keys` preference; Ctrl-R gives a key back, and both keys
  of a swap, since neither goes back alone. A terminal without the enhanced keys
  sends Ctrl-/ as Ctrl-_, so both are bound.
- **Drawing.** `Projector.RunFrame` (`frame/2`, `bar/3`, `columns/4`), `FrameList` (only the visible
  frames are drawn), `AllRuns`, `AgentFrames`, `Panel.Entries`. A selected frame differs by its fill,
  its thick left edge and its words, not by colour alone (ASCII, `NO_COLOR`). A kind's mark must be
  one cell in the user's font too (`⧉` is drawn 1.2 cells wide in Menlo; the workflow's is `◫`).
  The kind hues are theme roles (`:run_assistant`, `:run_swarm`, `:run_ultra`, `:run_workflow`,
  `:run_goal`, `:run_research_frame`).
- **Motion.** `UI.Motion.light?/1` decides whether the light in a live bar moves (focus, no layer, two
  entries, no reduced motion); the runtime's clock then ticks every `step_ms/0` (250), else once a
  second. Reduced motion is on over SSH unless `cli.json` says otherwise.
- **Tool calls.** `terminal.tool_calls` (`minimal | medium | verbose`, `/logs`); verbose is what the
  transcript always drew. `Turns.tool_shown?/2`, `tool_groups` and `agent_rows/3` decide.
- **Wire** (all optional, left out when empty): `calls`, `calls_at` (tool calls per 5 seconds, base-36
  digits) on agents and runs, `said`, `request`, `all_failed`, `thought` on a transcript item,
  `staged_images`, and `researches` (shell snapshot and delta, `Service.Researches`). A client older
  than these refuses a body that carries them, so update the terminal with the serve. A snapshot over
  its byte limit gives up `said`, `calls` and the length of `request`, of ended work first
  (`@snapshot_steps`): a new key joins `frame_facts/2`, or a long conversation is refused.
- **What an agent writes now** (its `now` while a model call streams) is held in memory only:
  `PersistedBackend`'s `live_text` keeps the whole sentences of the newest `{:nodes_patch, …}` text
  (`PanelFacts.live_text/2`), at most 1,280 bytes for each of 512 calls, until the call or its run
  ends. The rows `AgentStatus` summarizes never carry it, so it costs no call and no write, and a
  chat turn's agents never show it: a conversation with only the assistant looks as before (a lone
  swarm does show it).
- **An opened run's rows** come from its own run watch beside the conversation's (at most 200
  records; the agent view loads the rest); `ReadModel.release/2` drops them when it closes.
- `scripts/dev/fake_swarm_model.py PORT_FILE [SLOW_SECONDS]` is a loopback OpenAI-compatible model
  whose answers start sub-agents, ask for approvals, stay live and fail, for trying this by hand in a
  scratch HOME.

## /sessions facts (ncode 1.2.0)

The spec is `docs/superpowers/specs/2026-12-23-sessions-view-design.md`. `body_version` stays 1; an
older `ncode serve` closes the connection on the new operations, so update the two together.

- **Archive** is `conversations.archived_at`, a column of both apps (desktop pass 91, migration
  `20261223120000`). `Conversations.set_archived/2` refuses a session with a running, paused or
  waiting run and one with queued messages, in one UPDATE. Only a new run (`insert_run_row/1`) and a
  resumed workflow clear it; opening, renaming and pinning do not.
- **A new query of "the project's sessions"** leaves archived ones out. `SessionSelection`'s `:latest`,
  `Serve.Sessions.conversation_page/2` and `Settings.Headless` share one rule: change them together,
  or `ncode` opens different sessions alone and attached (`archived_lists_test.exs`). `/search`,
  `/resume <words>`, Ctrl-R and an id still find them.
- **Wire** (capability `home`, global scope, the target in the params): `conversations.page` and
  `conversations.preview` are reads in replaced jobs (`Service.ConversationPages`);
  `conversations.act` is a ledgered command in a job of its own (`Service.ConversationActs`), one
  session after the other, each done or refused with a reason (`running queued held open gone
  failed`). A switch does not cut an act short (`keep`), its deadline does, and then the outcome is
  unknown and the page reads again. While a delete runs, `claim_switch/2` lets nothing open its
  sessions.
- **The cursor** holds the sort values and the id of the last row, so a page goes on after that row was
  archived, deleted or used.
- `Conversations.arrange/2`, `set_pinned/2` and `set_archived/2` write by id and leave `updated_at`
  alone: arranging the list is not activity. They broadcast `{:projects_changed}`, which also marks
  Home and the page stale in every backend.
- **Client**: `UI.Sessions` (state and layout), `Reducer.Sessions`, `Projector.Sessions`,
  `Keymap.SessionsBindings` (contexts `:sessions`, `:sessions_text`, `:sessions_confirm`). The page
  ranks after Settings and before Home wherever that order is written (`State.surface/1`,
  `Context.of/1`, `Keymap.editor_context/1`, `project_frame/1`, the wheel). Its rows never enter
  `state.conversations`, which feeds Ctrl-P, `/resume` and Home.
- **Letters on the page act, so they never act on the wrong thing**: a row being renamed stays in the
  list until its field closes (`keep_renamed/2`), a delete goes to the rows it asked about, and after
  Enter or `n` the page takes only movement and Esc until the service answered (`leaving?/1`).
- A typed and a queued `/delete` are refused like a delete on the page (`delete_blocked/3`).
- **The screen follows the service off a deleted session**: a `/delete` answers `navigate` /
  `conversations` with the id, or, when its next session was not free, the notice titled `Conversation`
  with another conversation's id and the words that say why (the wire refuses words in a `navigate`). A queued `/delete`
  answers no request: its toast is followed, the only one with a `conversation_id` and no `run_id`
  (`Reducer.deliver/2`).
- **A fork's copied messages have no run.** `PersistedProjection.records/5` reads them as a third part of
  its union (`copied: 1`: no run, not superseded, older than the conversation's first run) and the
  backend keeps them in `state.copied` as turns: a prompt and the answer right after it share the
  prompt's id as `run_id`, any later answer is a turn of its own. They are in no list of runs, so
  `ReadModel.runless?/2` is the question to ask before anything about an item's run: their detail is
  read with the conversation's scope, and they (`run_id == id`) make the Assistant's entry, with
  `run: nil`, before it has a turn of its own.
- **A watch the service refuses does not end the connection**: the transport drops it and tells its
  owner (a `Delivery` of kind `:error`; `-p` and `--plain` end on it). Where a queued `/delete` moved
  the session is told to the next shell watch (`moved`): the switch ends every watch there was.
- A title is one line of at most 120 characters and 480 bytes everywhere
  (`ServiceRequest.session_title?/1`).

## Pass 92 (reliability fixes) facts

- Pin: pass 92 pinned desktop `176afd23` (no migration, schema contract still
  `desktop-8f97fff`). Eight domain files changed: a missing model has the kind `model_missing`, the
  request never leaves the HTTP transport process, long command output keeps both ends, and
  `run_command` with `poll` waits up to `yield_ms`, so a test that polls a live process passes
  `yield_ms: 1_000`.
- **The newest page** of `PersistedProjection.records/5` (no cursor) is the missing question and
  answer of every run it shows, then the newest rows without a gap, as many as leave room for them:
  a run has both messages there or none of its rows. `before_cursor` is the first of the rows
  without a gap. A chat turn's answer row is written before its steps, so it is one of the run's
  oldest rows. A page read with a cursor has no gap and holds such a message again in its place, so
  a client joins pages by id and sorts by `created_sequence`.
- **The main view pages back**: the workspace's transcript carries its own cursor, beside the runs'.
  The terminal holds 512 rows a table, so it asks for about one older page. An older page never
  replaces a message that is still being written (`Pages.merge_page/3`): the watch's queue brings
  its words in order.
- **A snapshot is measured with its envelope** (`Frame.max_value_bytes/0`): a body that fits alone
  and not in its frame closed the connection. `@snapshot_steps` ends with previews of 512 and 128
  bytes that open through their details.
- **`ncode -p`** reads a finished turn's answer by its run id when the last page lacks it
  (`OneShot.read_answers/3`), prints each answer to its end before the next one and lists them by
  their created sequence. stream-json writes what the watch had not delivered yet before the
  summary (`complete_records/1`), since a run's end is heard on the shell's watch too. A done chat, goal or judged turn without a stored answer it could read is
  `answer_incomplete`; swarms, workflows and compactions owe none. With `--fail-on-denied` on a turn
  it joined, it reads that run's own pages back (at most 20) for an earlier denial.
- A rewind to a message a fork copied makes the service resync the conversation's watches
  (`read_again/1`): no run folds those rows, and the terminal may hold older ones than the page.
- A question may have no options (a workflow's `await_user`): the note opens in its text field, and
  `--plain` takes `answer ID@REV your words`. `PersistedBackend.workflow_gate/3` bounds the card, and
  the workflow gets the option it wrote, never the shortened one of the card.
- `Turns.next_step` names where the failed run's own model is changed (by its kind),
  `AllRuns.advice_rows` names the setting for agents and keeps the text match for rows without a
  kind, and Settings' `Values.state/5` flags a default model its provider's non-empty list lacks.

## Pass 93 (see what you approve, keep what you wrote) facts

- Pin: pass 93 pinned desktop `3ec50609` (no migration, schema contract still
  `desktop-8f97fff`). New synced files: `engine/approval_text.ex` and `engine/crash_report.ex`.
- **What an approval shows is true**: the whole call, or how much of it is left out.
  `Daemon.Service.ApprovalCall` (CLI-local) decides: the arguments whole as JSON (at most 4,096
  bytes), else the engine's card text with `total_bytes` and `arguments_detail_ref`, whose id is
  `<node>:arguments`. A preview that starts with `{` is the JSON. The total is an estimate, so the
  client takes that of the first page (`reducer/details.ex`).
- The whole call is read by the backend's detail job (`RunServer.approval_text/2`, which may wait for
  a busy run), never in the 250 ms `pending_interactions` call. Its cached text goes when the call
  is answered (`stale_revision` afterwards); over 4,000,000 bytes it is `capacity_exceeded`.
- A call's credentials are hidden in its arguments, before a text is made of them
  (`PendingInteractions.approval_text/2`, the recorded patch on `engine/operation.ex`): a cut then
  cannot leave a part of one, and the card and the whole call say the same. Never make the text
  first and hide after. `args`, `command` and `reason` of `RunServer.pending_interactions/1` still
  have them; `ApprovalCall.card/1` hides those by the same rule (`redact_args/1`). A step's title is
  made the same way (`PendingInteractions.title/2`, the patch on `engine/agent_server.ex`).
- Nothing a shell would run is hidden as if it were a password (`domain/engine/credentials.ex`, the
  one place that finds credentials in a text). Only two things are hidden: a value in one word with
  its name (`password=x`), and a value that can only be a key. `password: x` is shown on purpose:
  `sudo -p password: reboot` looks the same, and so does a line that goes to `xargs`. Do not hide
  more by what stands around a value: every such rule hid a command in the end.
  `credentials_test.exs` asks bash and zsh; after a change run it with
  `CREDENTIAL_TEXTS=600000 CREDENTIAL_SEED=<n>` and `--timeout 300000`, with some seeds.
- A step that waits has the card as its node's detail, which `settle_wait/1` replaces.
  `pending_interactions/1` answers `:busy` after 250 ms: what still waits then stays as shown, and
  what was not shown yet is asked for again (`waiting_timer`, one for all runs).
- What is hidden is a credential, never a name the user has to read (`task-1042-login`,
  `environment: production`). Under `env` and `headers` the names stay and the values go.
- An MCP call's card names every argument (`name: value`, an empty one as `""`): only ncode's own
  tools have the forms with `$`, a path and a diff.
- A new surface that quotes a request uses `ApprovalCard.call_text/2` or `Panel.Model.ask_rows/5`,
  which say what they leave out. Do not cut the text by hand.
- **Images and reports** staged for the next message go only with a run that a message started:
  `staged?` false (Retry, `/compact`, `/resume-run`) leaves them. The dispatcher refuses a launch
  that takes text only with `{:text_only, words}` (`text_only/2`) before it writes anything; a new
  launch of that kind needs the same check. `-p` takes and refuses by the images it staged itself.
- **Retry** (`PersistedBackend.retry_run/3`) never steers: it starts a turn of its own, compacts
  again after a failed compaction, and waits on the queue only for a compaction.
- `CommandLedger.complete/3` always answers `:ok`: a completed row whose `response_json` is NULL had
  an answer over 128 KiB, and a repeated request reads it as an unknown outcome. `profile.apply` is
  accepted with rejected rows when only part of a profile applied.
- **cli.log** has no text of a conversation. `route_logger!/1` adds the primary filter
  `:swarm_code_reports` (`report_filter/2` over `CrashReport.clean/1`) before the handler, which
  sees only finished text; it must never raise, since `:logger` removes a filter that does. It
  cannot look inside a string: a `Logger` line of our own about a caught failure or a dead process
  uses `CrashReport.format/3`, and the client's screen update names the error and the place only.
  Lines of a run's own processes read `TIME sc_run_id=… sc_agent_id=… sc_op_id=… [level] text`.
- **New files in the project** have the user's permissions: `AtomicFile.replace/4` with
  `new_mode: :user` and `AtomicFile.mkdir_p/1` (`SWARM_USER_UMASK`). Without it a new file is 0600,
  which is what ncode's own files need. A file that is there keeps its mode. `git` runs under the
  user's umask as well (`as_the_user/2`, the recorded patch on `domain/git.ex`), so the files of a
  merged branch are the user's too.

## Pass 94 (long work survives) facts

- Pin: pass 94 pinned desktop `20596629` (no migration, schema contract still
  `desktop-8f97fff`). New synced files: `engine/keep_awake.ex` and `engine/turn_digest.ex`.
- `Domain.Engine.KeepAwake` is a child of `Domain.Runtime` after `Questions`; `config
  :swarm_code_daemon, :keep_awake, false` (the test config) switches it off.
- **`Daemon.WorkflowWatchdog`** (CLI-local) runs the engine's `Workflows.Runner.Watchdog` and a task
  supervisor for the resumes. Only who owns the storage for a person starts it, after the boot
  recovery: ncode's own full screen and `ncode serve`. `-p`, `--plain`, `acp`, `config`, `settings`
  and an attached screen never do; a new entry point that owns the storage has to decide it.
- Nothing is resumed once a close has begun: a serve's resume reads the sessions' closing flag
  first, and `WorkflowWatchdog.stop/0` comes before anything counts or stops the live runs, ends the
  watchdog and then waits up to 5 s for the resumes under way. A resume holds
  `{:workflow_resume, run_id}` in the domain registry, which keeps a serve from being idle
  (`LiveRuns.registry_idle?/0`). What a user does while a resume is under way is settled by the
  engine: the run's process reads its row as it starts.
- Its resume and give-up functions answer `:told`, not `:ok`, so that the engine does not send its
  own toast, which names no run. The CLI's notice is `{:workflow_notice, %{run_id, conversation_id,
  level, text}}` on `"ui"`; a serve backend toasts its own project's only.
- `RunSummary.pause_kind` (`infrastructure`, `no_progress`, `manual`, `budget`, `missing_input`,
  `blocked`) is an optional wire key, sent for a paused workflow only, and `error` is then the reason
  on one line of at most 200 bytes. A client older than this refuses it: update the terminal with
  the serve. `/resume-run` takes up chat and swarm turns; a workflow needs `/workflow resume RUN_ID`,
  with `budget=N` when it ran out of agents.
- **Agent status lines** are asked for only while a watch gets the `agent_update` of that very run
  (`AgentStatus`, the rule `broadcast/2` delivers by) and the session draws them (`agent_lines`, a
  `PersistedBackend` option; `interactive` in `session.open`). A line is one request, never retried,
  on the session's own model; one that was not sent gives its place among the 120 back.
  `AgentStatus.bill/3` adds its usage to the run (`Engine.charge_run/3`).
- **A page that cannot be drawn closes itself.** `SessionRuntime.front/1` says what is in front, and
  a new page over the conversation needs a clause in `close_page/2` that really closes it and one in
  `page_words/2` that names it without a title or a text. `given_up` holds the pages closed since the
  last good screen; one that comes to the front again ends the session. A test of a failing
  projector waits for `given_up == []`, not for `scene_failures == 0`.
- `SessionConfiguration.release_default/1` ends one half (`:chat`, `:swarm`) of the first run's
  environment model once a default model is chosen in Settings, for every session; an explicit
  `--model` stays.
- User messages in a row go to an OpenAI-compatible model as one, joined by a blank line. A model
  fixture that decides by the last message reads its last part.

## Pass 95 (swarms you can undo and stop) facts

- Pin: pass 95 pinned desktop `cd7606fe` (no migration, schema contract still
  `desktop-8f97fff`). New synced file: `engine/isolation/merged.ex`. The engine's side (merged work in
  later copies, the marks of checkpoint rows, processes known by number and start, `Scheduled.busy/1`)
  is in the desktop's AGENTS.md.
- **Quit** ends the background processes of a run together (`Daemon.Shutdown`, `kill_all/1` once per
  run): one call per process waited for each in turn and missed what its wrapper left. Servers whose
  output goes to a file are listed now, so quitting, and the end of a `-p`, ends those too.
- **A stopped `!` command** (`Service.ShellEscape`) ends its own command and answers with the output up
  to then; the stored message ends with `[exit stopped by the user]`. Until that answer
  `state.shell.stopping?` holds, and whatever starts a turn, rewinds or starts the next `!` command goes
  through `join_stopped_shell/2` first (at most 4 s). A NUL in the output becomes U+FFFD: SQLite's
  `substr` ends at one.
- **A rewind** (`Service.Rewind`) stops every run at or after the message at once and restores files only
  when none of them can still write one: `RunProcesses.writing?/1` for a run with or without its
  server, `BackgroundProcs.await_reapers/1` for what a stop is still ending, all within one 10 s wait,
  else it is refused as busy and nothing is restored.
- **Files of a run** are counted by path, relative to an agent's own copy or to the project
  (`PersistedProjection.checkpoint_counts/2`), so a file that an agent wrote in its copy and that was
  merged is one file. The Changes list leaves out the note a merge keeps beside a file's own row.
- A `!` command the client knows of is in `read_model.shells` (`DTO.ShellItem`), never in
  `read_model.transcript`: only the projector puts the two together. `Composer.shell_running?/1` is
  the one answer to "does one run now" (Esc, the hints). `State.shown_notice/1` hides words that have
  faded, and `Reducer.update/2` drops them, so that the same words can be said again.

## Pass 96 (settings, MCP, files and search) facts

- Pin: `provenance/sync-rules.json` pins desktop `e88799d7` (no migration, schema contract still
  `desktop-8f97fff`). New synced file: `tools/pdf.ex`. The patch on `domain/storage.ex` is the
  database's path only; the engine's side (MCP client, search, PDFs, a failed clean-up) is in the
  desktop's AGENTS.md. The frozen tools of unsaved sessions (`lib/swarm_code/tools/*`) have none of it.
- **What an export hides** is one rule, `SwarmCode.Settings.SecretPattern` in core (`mask_args/1`,
  `mask_url/1`): the value of a name that ends like a credential, a value that by its shape can only be
  a key, and a password before `@`. File paths, `${VAR}`, `--max-tokens 4096` and commit hashes stay.
  A longer text (a shell command, JSON, a connection string) is never taken apart: it is hidden whole
  when it holds a secret, or whole behind the `NAME=` it begins with, and so is an argument over 16 KB.
  Do not go back to hiding a part of one: where a secret ends there depends on the quotes of several
  languages, and each wrong guess left half a key in the file. `--user admin:pass` and `-psecret` still
  reach the file: nothing marks them.
- **An import** finds the place of a hidden value (`<secret: set>`) by its text, its flag or its two
  neighbours. A new server with a hole arrives turned off, a project's server too, and an import never
  turns on a server that is off while a value is missing. A row that would lose a saved secret is
  refused whole. Ecto drops `""` in an `{:array, :string}` cast, so a flag whose value cannot be put
  back goes with it.
- **The wheel** (Rust port): mode 1007 is saved once (`CSI ? 1007 s`) before it is turned on and put
  back (`CSI ? 1007 r`) on every way out; the port never writes `?1007l`. Keypad keys come as kitty
  codes 57399 to 57427.
- **ACP**: links are text (`@path` in the session's folder, else name and address), no file is read;
  image, audio and embedded blocks are refused with -32602.
- `Release.read_prompt/4` asks a piped stdin for its first character alone, because `IO.read` answers
  only when it has all it asked for: after 3 s without one, `-p` says once on stderr that it waits.
