# ncode 0.2.2 whole-app review

| Metadata | Value |
|---|---|
| Baseline | `fb758e7e`, ncode 0.2.2 |
| Date | 2026-10-11 |
| Status | Review only; no implementation, release certification, or approval of recommendations |
| Change scope | This report only; no application, desktop, credential, or canonical-database changes |

## Executive summary

The current contributor baseline is green: **4,901 application tests plus 10 properties**, the precommit gates, the offline native terminal build with 73 Rust tests, the synthetic plain demo, and two PTY suites passed. This demonstrates substantial regression coverage, not that all current behavior is correct. No release build/install, real saved/live session, external provider, or browser QA was performed.

The highest-priority findings concern quoted shell-option classification, workflow protocol-dispatch side effects, dynamic atom-producing decoder options, child-run approval inheritance, MCP queued-call ownership, frozen plain-session request deadlines, and unsafe human config output. Several were reproduced at pure-function, admission, reducer, or in-memory callback boundaries. Others are source-traced; neither destructive workflow execution nor atom exhaustion was attempted.

Important P2 work remains in crash recovery, secret compare-and-set, queue ownership after conversation switching, shutdown/reaping, paste integrity, contextual Unicode width, terminal backpressure, event wiring, and companion delivery. The report distinguishes these defects from intentional limits, unsupported features, and unconfirmed risks. It does not promote every historical concern to a security vulnerability.

Preserve the useful architecture: three umbrella ownership domains, pure reducer/projector, server-side approval policy, bounded wire data, fail-closed schema admission, provenance controls, and the project-owned Rust renderer. Improve ownership and contracts at their boundaries rather than rewriting the app. Larger recommendations below require separate decisions and measurements.

The separate planning document, `.specs/01_app_hardening_spec.md`, is intended to select a future prioritized remediation subset. It is concurrent work, was not read or edited for this report, and does not make the report's entire roadmap an approved deliverable.

## Scope and evidence

### Authority and method

Current `AGENTS.md`, current release decisions, and implementation/tests take precedence over the original design in `docs/superpowers/specs/2026-09-01-swarm-code-cli-design.md`. The master spec-writing guidance was read as requested; this artifact is a review, not an implementation spec. Historical `README.md` and `REVIEW.md` are useful leads, not proof of current defects.

In particular, do not restore obsolete assumptions about daemon survival after quitting, ExRatatui, CLI scheduler ownership, four-OS artifact commitments, or a previously proposed broker merely because they appeared in early design material. The current CLI shuts down its owned work, uses its own Rust terminal port, and leaves scheduling execution to the desktop.

This report consolidates the orchestrator's supplied source-of-record review and validation outcomes. Citation paths and relevant source were checked while writing; already completed test runs and reproductions were not repeated. The review covers the whole application at subsystem and boundary level, **not exhaustive line-by-line analysis or real-provider E2E**.

### Evidence and priority definitions

- **Reproduced:** a reported focused probe exercised the stated behavior. Its scope is named: classification, AST admission, callback, reducer, or width operation. This does not imply a packaged application exploit or real user-session reproduction.
- **Source-traced:** current source establishes the control/data-flow defect; the complete runtime scenario was not exercised. A supporting SQLite authorizer probe is identified separately from guarded-Repo coverage.
- **Qualified:** conditional exposure, deliberate product behavior needing a decision, a known historical outcome not re-run, or an unresolved proof gap. Do not count it as an end-to-end reproduced vulnerability.
- **P1:** urgent safety boundary or major supported-path failure; **P2:** material correctness, availability, boundedness, or usability issue; **P3:** narrower error-contract/observability issue or deliberate limit worth revisiting. Priority is not a CVSS score. **Unrated** means investigation, not a mandatory bug-fix task.

### Coverage matrix

| Area | Reviewed evidence | Exercised in this review effort | Not established |
|---|---|---|---|
| Core protocol, commands, settings/provenance | Targeted source and gate results | Core tests, properties where reported, provenance/schema/Unicode gates | Exhaustive malformed-stream or formal protocol assurance |
| Domain tools, policy, workflows | Command classifier, workflow AST/evaluator, approval propagation | Safe classifier and admission probes | Destructive evaluator payload execution; complete workflow sandbox |
| MCP, lifecycle, queues | Queue admission/dispatch, cancellation, shutdown, selected-conversation state | In-memory MCP callback probes and existing suites | Real third-party MCP side effects or full lifecycle stress |
| Storage and startup | Native binding, schema/backup gates, directory ownership, CAS | Fixture-based suites and SQLite authorizer probe | Canonical DB, power loss, desktop/CLI concurrent operation |
| Plain/headless/settings | Deadlines, config print and mutation paths, overlays | Focused plain deadline check, existing CLI tests, synthetic plain demo | Packaged real-provider `-p`/`--plain` certification |
| TUI composition and rendering | Paste state, width, owner deadlines, native input framing | Reducer/width/owner callback probes, native/demo PTY suites | Long real-terminal stall, custom split-paste PTY, all terminal emulators |
| IPC projections | Rate-limit topics, totals, live details, command cache/capabilities | Existing application suites; source tracing | Every producer-to-real-socket consumer path |
| Companion | Hub/SSE flow, shutdown, focus, JSON/DOM contracts, trust model | Existing tests only | Browser QA, cross-project disclosure, demonstrated CSRF |
| Release/install/developer tools | Installer, provenance application, private-file writes | Entry tests and contributor/native gates | Release build, install, upgrade/rollback or OS artifact certification |
| Deep engine/research/scheduler/native C | Selected paths and broader suite results | Relevant existing tests within full gate | Complete deep audit or external integration certification |

Inventory: 21 core, 159 daemon, and 330 CLI test files; approximately 10k, 104.7k, and 122.6k application-library lines respectively. These are scale indicators, not coverage percentages. No user data or canonical database was exercised; credentials and the desktop repository were not modified. Provenance checks read the desktop source as the approved reference.

## Validation results

Only the orchestrator's completed outcomes below count. A separate validation worker timed out before reporting; no success is inferred from it. The worktree was clean before documentation work.

| Validation | Result |
|---|---|
| `env -u MIX_QUIET SWARM_CODE_UPSTREAM=~/dev/swarm-code mise exec -- mix precommit` from umbrella root | Exit 0 |
| Core suite | 217 tests, 10.0s |
| Daemon suite | 1,486 tests, 1,134.2s |
| CLI suite | 3,198 tests plus 10 properties, 278.7s |
| Total | **4,901 tests plus 10 properties, passed** |
| Other precommit gates | Format; warnings-as-errors compile; unused dependency check; provenance verify, sync and drift; 12 schema checks; Unicode checks passed |
| `CARGO_NET_OFFLINE=true scripts/dev/check_terminal_port.sh` | Exit 0; formatting/tests/license checks, 73 Rust tests, 58 crates, 108 licenses |
| Synthetic plain demo | Exit 0 |
| Native terminal PTY suite | 24 cases passed, 33.681s |
| Terminal demo PTY suite | 11 cases passed, 46.078s |
| Release build/install; real saved/live sessions; external APIs; browser QA | **Not run** |

The orchestrator retained the precommit evidence log outside this report.

Environment: mise 2026.4.16, Elixir 1.18.4, OTP 28.4.2, Rust 1.97.1, Python 3.14.5; macOS/Darwin host with 16 GiB RAM and 8 threads. Initial load was 10.83. The serial gate took approximately 24 minutes; there is no reliable before/after resource delta, production baseline, or measured speedup.

## Prioritized findings

Stable IDs are grouped by subsystem; severity takes precedence over listing order. Proposed regression checks below are **future checks**, not claims that new tests were implemented or run.

<a id="sec-01"></a>
### SEC-01 — P1 — Quoted options bypass safe-command classification

- **Evidence class:** Reproduced classification/admission; shell consequences are source/command-semantics traced.
- **Evidence:** `apps/swarm_code_daemon/lib/swarm_code/domain/tools/command_safety.ex:450-463` passes quote-preserving arguments into safe checks; option checks at `apps/swarm_code_daemon/lib/swarm_code/domain/tools/command_safety.ex:703-744` inspect their literal prefixes.
- **Trigger:** `rg "--pre=sh" x payload.sh` and `sort "-o" output.txt input.txt` classify as `:safe`; auto policy admits safe commands, then the shell strips the quotes.
- **Impact:** An executable preprocessor or output-file write can bypass the intended safe-reader policy. Separately, `cat </tmp/outside` versus a spaced redirection exposes confinement parsing inconsistency; that read example is not itself code execution.
- **Remediation:** Use conservative shell-aware normalization into argv plus redirection/expansion metadata, and fail closed on unsupported syntax. Never invoke a shell or evaluator merely to parse a command. Check effective options and operands, not their quoted spelling.
- **Regression check:** Cover quoted/concatenated options, output operands, both redirection spellings, unsupported substitutions, and positive safe readers; assert both classification and auto-policy decisions.

<a id="sec-02"></a>
### SEC-02 — P1 — Workflow protocol dispatch escapes the pure-call allow-list

- **Evidence class:** Reproduced AST admission; destructive payload **not executed**.
- **Evidence:** Whole-module allowance and forms in `apps/swarm_code_daemon/lib/swarm_code/domain/workflows/smoke.ex:79-91` and `apps/swarm_code_daemon/lib/swarm_code/domain/workflows/smoke.ex:324-438`; evaluation in `apps/swarm_code_daemon/lib/swarm_code/domain/workflows/runner.ex:124-135`; smoke tool permission `:read` in `apps/swarm_code_daemon/lib/swarm_code/domain/tools/workflow_tools.ex:191-203`.
- **Trigger:** Validation admits `Enum.into(["audit"], %File.Stream{path: "/tmp/audit-unused-path", node: :nonode@nohost})`. Arbitrary struct construction plus whole `Enum` allowance reaches a side-effecting `Collectable` implementation.
- **Impact:** The evaluator runs in-process; implicit Elixir protocol dispatch can write without the tool approval boundary. This is not a service-wire bypass: the problematic protocol is language-level dispatch. A read-only smoke check is therefore not demonstrably pure.
- **Remediation:** Restrict executable call/arity and struct shapes, including forged struct maps and indirect protocol operations; retain only justified pure DSL constructs. Keep OS/process isolation as a separately designed strategic containment layer, not a claim that one AST patch makes a complete sandbox.
- **Regression check:** Assert rejection at admission without executing the file-write example; add benign DSL positives and safe fixture-only evaluator tests after the boundary is specified.

<a id="sec-03"></a>
### SEC-03 — P1 — Variable JSON decoder options bypass atom guard

- **Evidence class:** Reproduced admission only; no atom-table exhaustion attempted.
- **Evidence:** `apps/swarm_code_daemon/lib/swarm_code/domain/workflows/smoke.ex:324-340` checks only literal keyword arguments for disallowed key modes.
- **Trigger:** `opts = [keys: :atoms]` followed by `Jason.decode!(input, opts)` passes validation despite the literal equivalent being rejected.
- **Impact:** Model-controlled JSON can create permanent VM atoms and eventually exhaust the shared atom table. A process heap bound does not bound the VM-wide atom table.
- **Remediation:** Expose a fixed safe decode wrapper or conservatively permit only statically verified safe options. Do not rely on scanning direct literal call arguments alone.
- **Regression check:** Reject variable and constructed atom-producing options before evaluation; retain one-argument/string-key decoding and the existing policy for other explicitly forbidden modes.

<a id="sec-04"></a>
### SEC-04 — P1 — Child swarm/workflow launches lose approval override

- **Evidence class:** Source-traced; no live privilege-widening session run.
- **Evidence:** Context carries `approval_override` at `apps/swarm_code_daemon/lib/swarm_code/domain/engine/agent_server.ex:1077-1094`, but child options omit it at `apps/swarm_code_daemon/lib/swarm_code/domain/tools/start_swarm.ex:96-109` and `apps/swarm_code_daemon/lib/swarm_code/domain/tools/workflow_tools.ex:358-394`.
- **Trigger:** A parent with a read-only session override launches a child in a full-access project. Downstream start APIs support `approval_mode`, but these call sites do not supply it.
- **Impact:** The child falls back to project full access instead of the restrictive parent override; approving a launch must not implicitly widen its descendants' permissions.
- **Remediation:** Carry the effective parent override through both launch paths using existing engine/workflow options. Preserve trust validation and ordinary nil/default behavior; audit other descendant/retry edges against the same rule.
- **Regression check:** In a fixture full-access project, launch read-only parent swarms/workflows and assert child tool operations still request approval; cover auto, nil, and nested launches.

<a id="sec-05"></a>
### SEC-05 — P1 — Queued MCP calls can outlive caller or deadline

- **Evidence class:** Reproduced in-memory callback/queue behavior; no real remote side effect executed.
- **Evidence:** Unmonitored enqueue at `apps/swarm_code_daemon/lib/swarm_code/domain/mcp/client.ex:473-482` and `apps/swarm_code_daemon/lib/swarm_code/domain/mcp/client.ex:519-529`; monitoring begins on dispatch at lines 495-563; drain paths are lines 836-845 and 1191-1201 in that file.
- **Trigger:** A call waits through handshake or HTTP session establishment, and its caller stops or its call timeout expires before dispatch.
- **Impact:** The queued tuple remains and can initiate work after the owner has stopped waiting. Installing a monitor after transport starts does not undo a remote side effect.
- **Remediation:** Monitor at queue admission, retain one absolute deadline across all waits/retries, discard expired/dead entries before dispatch, and settle monitor/timer ownership exactly once.
- **Regression check:** Use loopback transports for caller death, timeout with caller still alive, handshake completion, establishment failure, reconnect, and normal drain; assert stale requests never reach the server.

<a id="cli-01"></a>
### CLI-01 — P1 — Plain-session request deadlines use frozen startup time

- **Evidence class:** Reproduced request-admission failure, not a standalone OneShot claim.
- **Evidence:** `now` is read at `apps/swarm_code_cli/lib/swarm_code_cli/plain/session.ex:25-27` and retained in state; completion/command/detail deadlines use it at `apps/swarm_code_cli/lib/swarm_code_cli/plain/session.ex:467-575`; live expiry is enforced by `apps/swarm_code_cli/lib/swarm_code_cli/ui/data_source/daemon/codec.ex:440-448`.
- **Trigger:** More than 30 seconds after session initialization, a new request is still assigned `startup_now + 30_000` rather than current time plus a timeout. Resync uses the same stale basis.
- **Impact:** Fresh commands, detail queries, or completion reconciliation can be rejected as already expired in an otherwise healthy long-lived plain session. The EOF maximum is not the root cause. Do not generalize to OneShot paths that do not share this `Plain.Session`.
- **Remediation:** Obtain a fresh clock value at every request construction, in the same clock domain as the adapter; make the clock injectable for tests. Keep request, output, and EOF policies distinct.
- **Regression check:** Advance an injected clock past 30 seconds, then send, query details, resync, and reconcile completion through the real adapter; each new request must have a future deadline.

<a id="cli-02"></a>
### CLI-02 — P1 — Config preview reaches raw terminal-control sinks

- **Evidence class:** Source-traced sink; terminal side effects not executed.
- **Evidence:** Imported values reach preview rows at `apps/swarm_code_daemon/lib/swarm_code/daemon/service/settings/transfer.ex:411-460`; `apps/swarm_code_cli/lib/swarm_code_cli/release/config_command.ex:1261-1269` prints them through unsanitized `show/1`/tables at lines 1480-1505.
- **Trigger:** A settings document contains ESC/OSC/BEL bytes in a value or key shown in human preview, including a value ultimately marked invalid.
- **Impact:** Merely previewing a document can emit terminal instructions or misleading output before any accepted settings write. This does not establish arbitrary shell execution.
- **Remediation:** Apply terminal-safe rendering at every human config output boundary, including diagnostics and tables. Preserve stored values and JSON's own escaping; do not conflate raw data with display strings.
- **Regression check:** Capture human stdout/stderr for canary controls in valid/invalid fields and assert no raw controls survive; independently parse JSON output and verify unchanged semantic values.

<a id="cli-03"></a>
### CLI-03 — P2 — Headless MCP secret writes always compare the wrong value

- **Evidence class:** Source-traced.
- **Evidence:** `apps/swarm_code_cli/lib/swarm_code_cli/release/config_command.ex:858-882` builds `expected.key` from `fields.api_key`; `apps/swarm_code_daemon/lib/swarm_code/daemon/service/settings/mcp.ex:231-240` compares the selected env/header entry's mask.
- **Trigger:** `ncode config secret --stdin` targets an MCP env/header secret. MCP records have no provider-style `api_key`, so the expected value is nil, not the selected entry's `{set, hint}` mask.
- **Impact:** Both existing and unset MCP slots conflict instead of being written; the mask of an unset entry is still a map, not nil. This finding concerns the headless secret command, not all config imports.
- **Remediation:** Read the correct bounded MCP record/detail and selected map/name mask when building the expected value; retain one-time secret transport. Keep the stronger CAS revision change in STORE-06 distinct.
- **Regression check:** Set unset/existing env and header secrets through the headless command, then race a stale write; verify successful current writes and genuine conflicts without logging secret bytes.

<a id="cli-04"></a>
### CLI-04 — P2 — Provider model record edits compare a list summary's missing field

- **Evidence class:** Source-traced.
- **Evidence:** List-backed record lookup and expected-field construction are at `apps/swarm_code_cli/lib/swarm_code_cli/release/config_command.ex:659-746`; `apps/swarm_code_daemon/lib/swarm_code/daemon/service/settings/providers.ex:120-133` omits models from summaries, while lines 271-300 compare the real list.
- **Trigger:** A headless provider `record set` changes `.models` without an explicit expectation. The summary yields nil, while provider CAS sees `[]` or a populated model list.
- **Impact:** A valid edit is rejected as a conflict, and field reads based on the same summary are incomplete. This is not a blanket defect in provider fetching or transfer import.
- **Remediation:** Fetch the authoritative editable record before deriving expectations; keep compact lists separate from full record shapes and preserve compare-and-set.
- **Regression check:** Exercise get/set with empty and populated lists, current/stale expectations, and a concurrent update through the real settings service.

<a id="cli-05"></a>
### CLI-05 — P3 — Invalid record expectation exits as internal failure

- **Evidence class:** Source-traced.
- **Evidence:** `apps/swarm_code_cli/lib/swarm_code_cli/release/config_command.ex:731-737` calls `elem/2`; `parse_field/3` returns integer usage code 2 on error at lines 1121-1129, and the top rescue returns failure 1 at lines 109-115.
- **Trigger:** An invalid `record set --expect` value makes `elem(2, 1)` raise rather than propagate the usage result.
- **Impact:** Bad input receives a generic internal-failure message and exit 1 instead of the validation/usage contract; no successful mutation is established.
- **Remediation:** Explicitly match the expectation parse result before constructing or submitting a write.
- **Regression check:** Invalid scalar/list/enum expectations return exit 2 and preserve fixture records; valid expectations still detect conflicts with exit 4.

<a id="cli-06"></a>
### CLI-06 — P2 — Credential-bearing URLs remain ordinary export fields

- **Evidence class:** Qualified conditional exposure, source-traced data path.
- **Evidence:** URL export fields are preserved in `apps/swarm_code_daemon/lib/swarm_code/daemon/service/settings/transfer.ex:252-284`; provider URL validation at `apps/swarm_code_daemon/lib/swarm_code/domain/providers/provider.ex:51-55` only requires an HTTP(S) prefix.
- **Trigger:** A user configures HTTP userinfo credentials in a provider URL, then exports settings. The normal `api_key` redaction does not redact credentials embedded in the URL.
- **Impact:** An export believed to be secrets-free can contain those credentials. URLs are intentionally exported today; no real credential disclosure was observed, and not every URL is secret.
- **Remediation:** Choose an explicit reject-userinfo or redact/migrate policy for credential-bearing URLs; review provider/search/MCP consistency. Treat a coordinated secret broker as separate architectural work, not an unapproved schema migration.
- **Regression check:** Use synthetic userinfo URLs and ordinary URLs in export/import fixtures; assert the chosen policy in human/JSON output without breaking ordinary endpoint round trips.

<a id="cli-07"></a>
### CLI-07 — P2 — Effort source display and compaction overlay disagree

- **Evidence class:** Qualified known outcome/source report, not re-reproduced here.
- **Evidence:** `docs/research/2026-10-07-cli020-outcome.md:557-564` records both the missing settings env layer and the automatic-compaction reload issue.
- **Trigger:** A session follows `NCODE_EFFORT=high` while the settings row reports medium/global; an automatically chained turn after compaction reloads the conversation without the in-memory override.
- **Impact:** The settings explanation can contradict the effective turn, and later work can run without the selected environment effort. The outcome also notes the analogous model-override loss; this report does not claim a fresh provider reproduction.
- **Remediation:** Represent the env layer consistently in settings and reapply session overlays at engine reload/continuation boundaries, not merely at initial launch.
- **Regression check:** Test NCODE/SWARM precedence, conversation override/default, compaction and subsequent turns with loopback adapters; compare displayed source and actual call options.

<a id="store-01"></a>
### STORE-01 — P2 — Guarded SQLite authorizer conflicts with VACUUM

- **Evidence class:** Source-traced plus SQLite authorizer probe; guarded Repo reproduction still required.
- **Evidence:** Storage issues VACUUM at `apps/swarm_code_daemon/lib/swarm_code/domain/storage.ex:1127-1137`; SQLite internally executes ATTACH at `vendor/exqlite/c_src/sqlite3.c:161658-161677`; `vendor/exqlite/c_src/swarm_binding_vfs.c:371-373` denies ATTACH/DETACH.
- **Trigger:** The reclaim-space action runs VACUUM through a connection using the guarded binding's authorizer.
- **Impact:** The advertised operation conflicts with an intentional confinement rule and can fail. The supporting probe is not a full application-level VACUUM test or evidence of existing-data corruption.
- **Remediation:** First add a guarded-Repo fixture test; implement a narrowly owned maintenance strategy or an explicit supported-operation refusal. Do not broadly permit ATTACH to make VACUUM work.
- **Regression check:** Run reclaim-space through the actual guarded connection and independently assert arbitrary ATTACH/DETACH remains denied and database contents remain intact.

<a id="store-02"></a>
### STORE-02 — P2 — Interrupted first creation leaves an inadmissible database

- **Evidence class:** Source-traced crash window; no canonical DB or actual power-loss test.
- **Evidence:** `vendor/exqlite/c_src/swarm_binding_nif.c:146-159` creates the canonical filename before initialization; `apps/swarm_code_daemon/lib/swarm_code/daemon/repo_launcher.ex:99-151` launches/migrates later; admission is in `apps/swarm_code_daemon/lib/swarm_code/daemon/schema/gate.ex:37-123`.
- **Trigger:** A first-run crash happens after exclusive file creation but before complete schema initialization.
- **Impact:** A zero-byte or partially initialized file can survive and be refused on restart. This is an onboarding availability/recovery gap, not proven loss of an existing database.
- **Remediation:** Design durable owner-bound first-create recovery or staged publication that respects native binding constraints. Never infer ownership from emptiness alone or delete an arbitrary empty canonical file.
- **Regression check:** Kill a fixture first-create at each boundary; assert recoverable owned state or precise refusal, with unrelated empty, partial, and existing databases left untouched.

<a id="store-03"></a>
### STORE-03 — P2 — A half-published backup pair has no owner-bound recovery

- **Evidence class:** Source-traced crash window; ambiguous-artifact refusal is intentional.
- **Evidence:** Sequential publication in `apps/swarm_code_daemon/lib/swarm_code/daemon/backup/gate.ex:2002-2040`, pair classification at lines 317-328, stable ID at `apps/swarm_code_daemon/lib/swarm_code/daemon/foundation_gate.ex:871-895`; preservation is pinned by `apps/swarm_code_daemon/test/swarm_code/daemon/backup/gate_test.exs:1373-1389`.
- **Trigger:** Power loss separates publication of the final database and final manifest; the next startup retries the same operation ID.
- **Impact:** The half-pair remains ambiguous and the same startup can be refused repeatedly. Preserving ambiguous artifacts is correct; missing recovery is the issue.
- **Remediation:** Add durable ownership/commit evidence and a narrowly authorized recovery protocol that preserves unproven artifacts. Do not weaken no-clobber refusal or automatically delete either half.
- **Regression check:** Fault-inject before/after each publication and directory sync; prove owned recovery, immutable committed pairs, and preservation of unrelated ambiguous artifacts.

<a id="store-04"></a>
### STORE-04 — P2 — Crash can leave the persistent directory at mode 0500

- **Evidence class:** Source-traced.
- **Evidence:** `apps/swarm_code_daemon/lib/swarm_code/daemon/platform/directory_broker.ex:1150-1155` applies 0500; the restore to 0700 is later at lines 693-712; `apps/swarm_code_daemon/lib/swarm_code/daemon/platform/private_directory.ex:69-71` refuses a nonmatching mode.
- **Trigger:** The broker or VM dies between the protective chmod and its restoration while opening a source.
- **Impact:** Next startup can refuse the root that this application itself changed. Mode 0500 is more restrictive, not evidence of a public-directory exposure; this is availability and crash-recovery debt.
- **Remediation:** Avoid temporary mode transitions on the persistent root; use a design preserving the security invariant throughout. If recovery is necessary, require established ownership rather than a broad permission repair.
- **Regression check:** Interrupt each transition against private fixture directories and assert the next launch remains safe and recoverable without modifying unrelated paths.

<a id="store-05"></a>
### STORE-05 — P2 — Backup retry identity collides after source/version changes

- **Evidence class:** Source-traced.
- **Evidence:** ID fields in `apps/swarm_code_daemon/lib/swarm_code/daemon/foundation_gate.ex:871-884`; inode/path fingerprint in `apps/swarm_code_daemon/lib/swarm_code/daemon/platform/database_fingerprint.ex:86-109`; strict version/source equality in `apps/swarm_code_daemon/lib/swarm_code/daemon/backup/gate.ex:773-779`.
- **Trigger:** A backup succeeds, migration does not finish, and the same inode/schema is retried after source content or application version changes. Those changes can keep the operation ID while invalidating manifest equality.
- **Impact:** A safe old backup becomes an obstacle to a new valid attempt; retries fail closed rather than overwrite it.
- **Remediation:** Separate an operation attempt/content-generation identity from reusable file identity, include the verified content/version factors needed for idempotency, and preserve prior backups.
- **Regression check:** Exact retries remain idempotent; changed content/version gets an appropriate distinct operation; no old backup is overwritten or silently trusted for different source bytes.

<a id="store-06"></a>
### STORE-06 — P2 — Display-only secret masks are used as CAS revisions

- **Evidence class:** Source-traced.
- **Evidence:** Mask/hint rules at `apps/swarm_code_daemon/lib/swarm_code/daemon/service/settings/secrets.ex:24-71`; tested provider-key commit compares masks at `apps/swarm_code_daemon/lib/swarm_code/daemon/service/settings/providers.ex:457-467`.
- **Trigger:** A secret changes to another with the same visible suffix; accepted short secrets have no hint at all. A stale expected mask still compares equal.
- **Impact:** A stale secret write can overwrite a newer value despite advertised compare-and-set. No secret disclosure or real-key mutation was attempted.
- **Remediation:** Use an opaque non-secret revision distinct from display hints, checked in the same write transaction. Keep secret bytes private and account for asynchronous test-before-store and MCP/search consistency.
- **Regression check:** Race different keys with equal suffixes and keys with nil hints; exactly the current revision may commit, and stale writes must conflict without returning secret bytes.

<a id="life-01"></a>
### LIFE-01 — P2 — Switching conversations strands accepted queue work

- **Evidence class:** Source-traced.
- **Evidence:** `apps/swarm_code_daemon/lib/swarm_code/daemon/service/persisted_backend.ex:1952-1957` clears queue monitors/subscriptions; lines 519-522 ignore non-current drains; lines 1748-1762 drain only the selected conversation.
- **Trigger:** A has queued work waiting on a run/compaction; the session switches to B before A's completion.
- **Impact:** Accepted prompts in A can stop progressing until that conversation is revisited or otherwise acquires a driver. Presentation selection has become a lifecycle owner.
- **Remediation:** Retain per-conversation queue ownership/monitors independent of the selected view, while keeping current-scope query restrictions and exactly-once queue pop semantics.
- **Regression check:** Queue in A, switch to B, complete A through loopback, and prove A drains once without reopening; cover pause, retry, and shutdown.

<a id="life-02"></a>
### LIFE-02 — P2 — Asynchronous background reaping can race VM shutdown

- **Evidence class:** Source-traced; no surviving real child was demonstrated.
- **Evidence:** `apps/swarm_code_daemon/lib/swarm_code/domain/tools/background_procs.ex:207-222` deletes the row before TERM/KILL work; stop calls it at `apps/swarm_code_daemon/lib/swarm_code/domain/engine/run_server.ex:4416-4422`; shutdown then enumerates survivors at `apps/swarm_code_daemon/lib/swarm_code/daemon/shutdown.ex:66-75`.
- **Trigger:** A TERM-ignoring child is being asynchronously killed when run stop is immediately followed by quit.
- **Impact:** The child is absent from the registry before its reaper finishes; shutdown can miss it and end the VM before escalation to KILL.
- **Remediation:** Track reapers until completion and join them during shutdown, with explicit bounded escalation and cleanup ownership. Hiding a row from the UI must not discard process ownership.
- **Regression check:** Use disposable TERM-ignoring process trees and immediate stop/quit; assert every owned PID is gone before successful shutdown returns.

<a id="life-03"></a>
### LIFE-03 — P2 — Persisted shutdown enters stop-live-runs twice

- **Evidence class:** Source-traced; no measured quit-time penalty.
- **Evidence:** Initial calls at `apps/swarm_code_cli/lib/swarm_code_cli/release/persisted_session.ex:141-149` and lines 317-322; `close_owned_runtime/1` calls again at lines 814-820, via the shutdown helper at lines 797-809.
- **Trigger:** A normal saved-session result or TUI quit stops work, then storage/runtime cleanup repeats the shutdown path while the registry still exists.
- **Impact:** Hooks and waits can be repeated even when run stop is individually idempotent. Do not claim a quantified quit slowdown or duplicate external hook execution from source alone.
- **Remediation:** Share one owned shutdown result across summary and teardown; keep abnormal-startup cleanup safe and idempotent.
- **Regression check:** Count shutdown phases/hooks in fixture lifecycle tests and verify exactly one completed phase on normal quit, failure, and signal paths.

<a id="tui-01"></a>
### TUI-01 — P2 — Paste undo restores the placeholder without the payload

- **Evidence class:** Reproduced reducer path; external-editor analogue is source-traced.
- **Evidence:** `apps/swarm_code_cli/lib/swarm_code_cli/ui/reducer.ex:3107-3122` removes the payload; external editor clears it at lines 1119-1131. `apps/swarm_code_cli/test/swarm_code_cli/ui/draft_paste_test.exs:58-66` uses select-all and bypasses the failing no-selection deletion branch.
- **Trigger:** Delete a whole collapsed placeholder by adjacent Backspace/Delete, then undo; or undo an external-editor replacement after its paste map was cleared.
- **Impact:** The marker reappears but sending no longer expands the original text, silently changing the user's prompt.
- **Remediation:** Make payload lifetime follow bounded undo/redo history or make draft undo restore text plus payload ownership together; do not merely retain all pastes forever.
- **Regression check:** Use actual boundary deletion without selection, both directions, redo, external edit, and send; compare the submitted payload byte-for-byte.

<a id="tui-02"></a>
### TUI-02 — P2 — The 65th collapsed paste raises invalid draft

- **Evidence class:** Reproduced reducer failure.
- **Evidence:** Draft permits at most 64 pastes at `apps/swarm_code_cli/lib/swarm_code_cli/ui/draft.ex:86-92`; insertion at `apps/swarm_code_cli/lib/swarm_code_cli/ui/reducer.ex:3096-3101` does not guard that capacity.
- **Trigger:** Add a 65th qualifying paste; editing/removing marker text can also leave payload entries consuming capacity.
- **Impact:** Ordinary input raises instead of producing a bounded, understandable refusal; long composition sessions can reach the cap with fewer visible markers.
- **Remediation:** Handle capacity before creating invalid state, preserve the current draft on refusal, and reclaim only payloads unreachable from current text and undo/redo history.
- **Regression check:** Exercise 64/65 entries, text deletion, undo retention, repeated replacement, and send; assert no exception or loss of existing content.

<a id="tui-03"></a>
### TUI-03 — P2 — Paste expansion is recursive over inserted text and incomplete for duplicates

- **Evidence class:** Reproduced.
- **Evidence:** `apps/swarm_code_cli/lib/swarm_code_cli/ui/draft/pastes.ex:43-48` sequentially replaces each marker with `global: false`.
- **Trigger:** An inserted payload contains text matching a later marker, or the original draft contains the same marker more than once.
- **Impact:** A later replacement rewrites literal payload contents, while only one occurrence of a duplicate marker expands. The sent prompt can differ from the original composition.
- **Remediation:** Expand only tokens found in the original draft in one pass, treating inserted payloads as opaque; structural markers can eliminate textual ambiguity. Specify duplicate behavior consistently.
- **Regression check:** Test literal marker strings inside payloads, duplicated original tokens, adjacent tokens, and varying insertion order; payload bytes must never be recursively interpreted.

<a id="tui-04"></a>
### TUI-04 — P2 — Contextual Unicode width conflicts with additive slicing

- **Evidence class:** Reproduced under both ambiguous-width policies.
- **Evidence:** Additive prefix width at `apps/swarm_code_cli/lib/swarm_code_cli/ui/width.ex:118-125` conflicts with contextual lam/alef handling at lines 241-245; tab-column accumulation has the same assumption at `apps/swarm_code_cli/lib/swarm_code_cli/ui/safe_text.ex:1681-1684`.
- **Trigger:** `cells("لا")` is 1, but `take_cells("لا", 2)` reports width 2 and wrapping at 1 splits the sequence.
- **Impact:** Measurement, clipping, wrapping, and tab placement disagree with this project's own width contract. The example spans multiple graphemes; preserving each grapheme alone is insufficient.
- **Remediation:** Carry the context needed by the width automaton through slicing/wrapping/tab calculations. Avoid fixing this with quadratic whole-prefix remeasurement.
- **Regression check:** Assert returned widths equal full measurement under both policies for contextual sequences, combining text, emoji and tabs; add bounded-complexity checks on long input.

<a id="tui-05"></a>
### TUI-05 — P2 — A live slow terminal still hits an owner hard timeout

- **Evidence class:** Source-traced plus reproduced owner callback termination; no minute-long real PTY run.
- **Evidence:** `apps/swarm_code_cli/lib/swarm_code_cli/ui/renderer/ratatui_port/owner.ex:31-33` defines 400 ms soft and 60,000 ms hard draw timers; lines 261-269 transition from stale reply to terminal timeout.
- **Trigger:** A live terminal remains backpressured beyond the hard timer armed after the soft draw deadline.
- **Impact:** The Elixir owner can terminate a native port that is intentionally waiting patiently. This contradicts the current slow-terminal contract; a native 1.5-second stall check cannot validate the owner deadline.
- **Remediation:** Distinguish live backpressure from actual port/terminal failure and preserve bounded stale replies/control ownership without a draw-silence kill policy that contradicts the contract.
- **Regression check:** Use injected time for owner deadlines and a draining PTY harness for prolonged stalls beyond the hard threshold, resume, EOF/EIO, and shutdown; do not stop draining by accidentally sleeping the harness.

<a id="tui-06"></a>
### TUI-06 — P2 — Alternate-scroll burst recognition can eat bytes inside a paste

- **Evidence class:** Source-traced; custom PTY reproduction was blocked by tool approval.
- **Evidence:** `native/terminal_port/src/session.rs:508-533` recognizes an entire tty read as repeated arrows before feeding `InputParser`; paste-state handling is at `native/terminal_port/src/input.rs:341-380`.
- **Trigger:** A bracketed paste is split across tty reads and a read inside the active paste consists solely of repeated Up/Down escape sequences, with mouse reporting off.
- **Impact:** The pre-parser converts the read to a scroll event and clears its bytes, losing paste content that the paste parser should own. This is not a proven terminal-control injection.
- **Remediation:** Make burst recognition aware of parser framing/paste state, or move the optimization to a layer that can distinguish raw pasted bytes from navigation.
- **Regression check:** Fragment paste start/body/end so repeated-arrow reads occur inside the paste and outside it; assert exact pasted bytes and unchanged normal alternate-scroll behavior.

<a id="tui-r01"></a>
### TUI-R01 — Unrated — Terminal restoration timing needs direct measurement

- **Evidence class:** Qualified investigation, not a confirmed restoration bug.
- **Evidence:** Owner kill grace is 500 ms at `apps/swarm_code_cli/lib/swarm_code_cli/ui/renderer/ratatui_port/owner.ex:33`; native guard escalation is one second at `native/terminal_port/src/guard.rs:120-121`; mode/title writes also have bounded restoration budgets.
- **Trigger:** Shutdown, suspend/resume, or emergency restoration overlaps delayed terminal writes and competing deadlines.
- **Impact:** A timing mismatch is plausible, but exact termios state and surviving guard behavior were not verified. Do not convert this into a mandatory fix or claim the terminal is left raw.
- **Remediation:** Investigate ownership and deadline ordering first; change behavior only if a controlled test demonstrates a violation.
- **Regression check:** Capture termios before/after and the kitty/mouse/title restore bytes under delayed writes, termination, suspend and resume; distinguish cosmetic title failure from input-mode restoration.

<a id="ipc-01"></a>
### IPC-01 — P2 — Real rate-limit events do not reach the existing handler

- **Evidence class:** Source-traced producer/subscription mismatch.
- **Evidence:** Dedicated-topic emission at `apps/swarm_code_daemon/lib/swarm_code/domain/llm/http.ex:638-645`; subscriptions at `apps/swarm_code_daemon/lib/swarm_code/daemon/service/persisted_backend.ex:118-125`; the existing rate-limit handler is at lines 605-607.
- **Trigger:** The LLM adapter broadcasts a changed rate-limit snapshot on its dedicated topic, but this backend does not subscribe to that topic.
- **Impact:** The status projection remains stale despite a handler being present. A test manually injecting the event on a UI topic does not exercise the real producer path.
- **Remediation:** Subscribe/unsubscribe through the actual rate-limit event contract and test that producer-to-consumer chain, keeping shell-watch filtering and redaction intact.
- **Regression check:** A loopback adapter response with rate-limit headers must update the real socket shell watch without direct event injection into the backend.

<a id="ipc-02"></a>
### IPC-02 — P3 — Standalone usage totals can stay stale until another refresh

- **Evidence class:** Source-traced, narrowly scoped.
- **Evidence:** `apps/swarm_code_daemon/lib/swarm_code/domain/conversations/writes.ex:53-65` emits `run_totals`; `apps/swarm_code_daemon/lib/swarm_code/daemon/service/persisted_backend.ex:668-728` handles node patches/run updates but omits this event; late label usage calls the standalone writer at `apps/swarm_code_daemon/lib/swarm_code/domain/engine.ex:1067-1080`.
- **Trigger:** Usage is added after the RunServer is no longer running, without a subsequent node patch or other refresh.
- **Impact:** Displayed totals can lag. Ordinary node patches **do refresh totals**; this is not broad streaming accounting loss and the database write is not missing.
- **Remediation:** Handle standalone totals through the bounded partial-refresh path and retain ordering/revision semantics.
- **Regression check:** Separately test live node-patch totals and late standalone label usage; both must reach the display without an unrelated event.

<a id="ipc-03"></a>
### IPC-03 — P2 — Live tool detail references are emitted but unresolvable

- **Evidence class:** Source-traced confirmed producer/resolver inconsistency; no real live-provider session run.
- **Evidence:** Tools feed nodes at `apps/swarm_code_daemon/lib/swarm_code/daemon/service/live_backend.ex:974-986`, nodes create refs at lines 1056-1072, and the resolver at lines 1166-1213 searches prompts/replies/reasoning/steers but not `run.tools`.
- **Trigger:** Tool output exceeds the live transcript preview and the user opens its detail reference.
- **Impact:** The UI promises more output but receives an error instead; this is a live-backend parity defect, not loss of the retained tool bytes.
- **Remediation:** Resolve tool references from the same scoped text representation used to generate the preview, preserving byte bounds, UTF-8 windows and run membership.
- **Regression check:** Open first/middle/final windows of a long synthetic live tool result through the real detail API, plus foreign-run and invalid-offset cases.

<a id="ipc-04"></a>
### IPC-04 — P3 — Live backend has a lifetime 4,096-command ceiling

- **Evidence class:** Qualified product decision; source-traced and intentionally tested.
- **Evidence:** `apps/swarm_code_daemon/lib/swarm_code/daemon/service/live_backend.ex:82-120` rejects new command IDs once its lifetime cache reaches 4,096; `apps/swarm_code_daemon/test/swarm_code/daemon/service/live_backend_test.exs:257-267` pins rejection while reads still work.
- **Trigger:** A long-lived unsaved backend reaches 4,096 distinct commands, then receives a new stop or approval command.
- **Impact:** New commands, including controls, are refused with `capacity_exceeded`; queries still work and matching cached IDs remain replayable. This is not an unbounded memory leak or a blanket request limit.
- **Remediation:** Consider a bounded recent-command/idempotency window instead of lifetime exhaustion, with explicit replay guarantees and reserved control availability. Changing the deliberately pinned contract needs a decision.
- **Regression check:** Exceed the former ceiling with unique commands, verify bounded retention, duplicate/conflicting-ID behavior, and that new stop/approval operations remain available under the chosen policy.

<a id="ipc-05"></a>
### IPC-05 — P2 — Live backend silently maps unsupported decisions to deny

- **Evidence class:** Qualified capability mismatch, not a broken advertised five-option UI.
- **Evidence:** `apps/swarm_code_daemon/lib/swarm_code/daemon/service/live_backend.ex:468-474` maps only `approve` to allow and everything else to deny.
- **Trigger:** A wire-valid decision outside the live UI's advertised approve/deny pair reaches this backend.
- **Impact:** The decision's meaning is silently changed. The supported UI offers only two decisions, so ordinary five-choice persisted approval behavior must not be described as missing everywhere.
- **Remediation:** Explicitly reject unsupported live capabilities, or separately approve implementation of all five semantics. Do not silently collapse approve-run/always-prefix/deny-stop into ordinary deny.
- **Regression check:** Submit all wire-valid decisions directly and via advertised UI capabilities; assert either exact semantics or an explicit rejection with no unintended resolution.

<a id="comp-01"></a>
### COMP-01 — P2 — Slow SSE clients can accumulate full-view mailboxes

- **Evidence class:** Source-traced; no browser/load reproduction.
- **Evidence:** Hub sends each changed full JSON view without acknowledgment at `apps/swarm_code_cli/lib/swarm_code_cli/companion/hub.ex:178-196`; SSE request handlers synchronously send chunks at `apps/swarm_code_cli/lib/swarm_code_cli/companion/server.ex:275-325`.
- **Trigger:** A subscribed browser stops reading while state keeps changing and its handler is blocked in socket output.
- **Impact:** Pending full views can accumulate in that subscriber process; global view coalescing does not bound a slow subscriber's mailbox. Shared VM memory pressure can affect the TUI, without proving the Hub itself blocks on `send/2`.
- **Remediation:** Add bounded latest-only subscriber delivery/credit, send deadlines and reliable disconnect cleanup; keep one slow browser from retaining every intermediate view.
- **Regression check:** Hold one local client unread while another drains; assert bounded queue/memory and eventual removal of the slow/disconnected subscription.

<a id="comp-02"></a>
### COMP-02 — P2 — Companion stop facade can finish before listener cleanup

- **Evidence class:** Source-traced shutdown deadline mismatch.
- **Evidence:** `apps/swarm_code_cli/lib/swarm_code_cli/companion.ex:97-102` allows 5 seconds for `GenServer.stop`; `apps/swarm_code_cli/lib/swarm_code_cli/companion/server.ex:75-105` can first wait 5 seconds for httpd and then poll port release for roughly another second, plus connection waits.
- **Trigger:** httpd shutdown approaches the inner timeout and listener cleanup continues after the outer stop budget expires.
- **Impact:** The facade can return without confirmed listener release. Duplicate requests or an exploitable orphan server were not reproduced; the supported finding is uncoordinated cleanup ownership/deadlines.
- **Remediation:** Use a shared absolute cleanup budget and return/retain an explicit cleanup-pending owner when it cannot be confirmed.
- **Regression check:** Delay httpd termination and listener release independently; verify reported completion means the owned listener is closed, or cleanup remains explicitly tracked.

<a id="comp-03"></a>
### COMP-03 — P2 investigation priority — Focus scope validation is not yet proven end-to-end

- **Evidence class:** Qualified; no cross-project disclosure established.
- **Evidence:** `apps/swarm_code_cli/lib/swarm_code_cli/companion/hub.ex:58-86` accepts syntactically valid run/conversation IDs, while agent/item focus checks the current read model.
- **Trigger:** A holder of the companion bearer URL submits a valid but non-current run/conversation ID to focus.
- **Impact:** The local action boundary is looser than adjacent entity checks, but later reducer/backend scope checks may reject it. Calling this a confirmed cross-project leak would exceed the evidence.
- **Remediation:** Trace the complete navigation/request/backend path first, then enforce the intended project capability boundary where necessary without forbidding valid same-project navigation.
- **Regression check:** Fixture two projects, current/non-current same-project conversations, foreign IDs and stale IDs; assert authorized navigation and explicit foreign-scope refusal.

<a id="comp-04"></a>
### COMP-04 — P2 — Companion change JSON and DOM consumers disagree

- **Evidence class:** Source-traced shape/DOM mismatches, alongside intentional feature gaps.
- **Evidence:** `apps/swarm_code_cli/lib/swarm_code_cli/companion/view.ex:387-412` emits `blast` as a list of path/agent maps; `apps/swarm_code_cli/priv/companion/index.html:646-647` expects a string. Diff markup at lines 252-255 lacks elements used at lines 684-695.
- **Trigger:** Multiple agents modify one path, or a page receives a nonempty diff payload. The existing page does not consume the real blast shape, and diff rendering refers to missing `diffHunk`/`diffPre` nodes.
- **Impact:** Blast-radius information is hidden/misrendered; a supplied nonempty diff can hit missing DOM. Current production diff reachability is limited. Hardcoded empty artifacts, `/act` returning 501, and timeline/restore stubs are separate intentional gaps, not a mandate to finish a second application.
- **Remediation:** Align supported JSON shapes with their DOM consumers; explicitly hide or label unsupported controls. Do not expand the companion's feature scope without a product decision.
- **Regression check:** Browser-render actual `View` output for overlapping changes, empty changes, and a fixture diff; assert visible blast data, no null-node errors, and honest unsupported-action states.

<a id="perf-01"></a>
### PERF-01 — P2 — Workflow host reads a whole file before limiting output

- **Evidence class:** Source-traced concrete allocation issue; no large-file benchmark claimed.
- **Evidence:** `apps/swarm_code_daemon/lib/swarm_code/domain/workflows/host.ex:196-201` uses `File.read/1` and only then `String.slice/3` with the 200,000-character cap.
- **Trigger:** A workflow host read targets a very large file inside the allowed project root.
- **Impact:** Returned output is capped but input allocation is not; large binaries and IO can pressure the VM before truncation. Path confinement does not impose a resource bound.
- **Remediation:** Read a bounded prefix/stream with a defined byte and character contract; preserve safe path checks and do not split UTF-8 silently.
- **Regression check:** Small, boundary, multibyte, invalid-text and far-over-limit fixture files must have correct output and measured bounded allocation/read work.

## Architecture and efficiency roadmap

These are **recommendations, not approved deliverables**. They identify seams and measurements; they do not authorize a rewrite, new technology, unilateral schema migration, or changes to the desktop repository.

### A1. Conversation work must outlive selection, not the owning session

Use per-conversation coordination for accepted queues and completion monitoring; keep the selected workspace as presentation state. LIFE-01 is a concrete reason for this seam. Preserve the current quit-stops-owned-work decision rather than reviving the old always-surviving daemon design. Approval, MCP, and shutdown owners should retain explicit child ownership across asynchronous boundaries.

### A2. Decompose by invariant, not by line count

`PersistedBackend` is approximately 5,911 lines, `RunServer` 5,239, and the reducer 3,898. Extract lifecycle coordination, projection, command admission, and bounded state transitions only where contracts/tests make the move safe. Keep renderer details out of core/reducer and policy out of clients. Carry provenance patches or frozen-file repins through any later implementation; a mechanical split alone is not an improvement.

### A3. Test real shapes and semantic event contracts

Preserve pure Fake-based tests but add actual producer → socket/service → DTO → consumer tests for rate limits, standalone totals, detail refs, secret masks/revisions and live capabilities. Companion tests should render real `View` data, not only handwritten browser fixtures. Introduce semantic event contracts incrementally; no compulsory EventHub replacement is justified by these findings.

### A4. Treat evaluator containment and secret storage as coordinated strategic work

SEC-02/03 need immediate narrow admission fixes, but in-process evaluation is not a complete sandbox. A future isolated evaluator needs explicit host capabilities, cancellation and resource bounds. A secret broker similarly requires a shared desktop/CLI schema and migration decision; meanwhile fix display CAS and URL policy without moving or exposing real credentials. Neither strategic project is approved by this report.

### A5. Reduce repeated synchronous projection and watch work

`apps/swarm_code_daemon/lib/swarm_code/daemon/service/persisted_backend.ex:3754-3759` calls `pending_interaction/3` per interaction; lines 3941-3950 synchronously fetch the same run's pending details each time. Fetch once per run/projection instead. Lines 4511-4627 re-encode per watch and scan/convert pending queues, giving an ordinary cost proportional to watches × deltas × queued items, with additional nested scans in some coalescing cases.

Benchmark correct output at **1, 4 and 16 watches**, short/long queues and stream-reset interleavings. Consider one encoded size per delta and indexed coalescing only after profiling; preserve ordering, revision, byte limits, credit and overflow resync. Record reductions, allocations, mailbox high-water marks and wall time; do not invent a latency SLA.

### A6. Make companion projection demand-driven and prefix-bounded

`apps/swarm_code_cli/lib/swarm_code_cli/ui/session_runtime.ex:635-645` and lines 717-721 push state whenever a companion PID exists; `apps/swarm_code_cli/lib/swarm_code_cli/companion/hub.ex:152-196` builds even with zero subscribers. `apps/swarm_code_cli/lib/swarm_code_cli/companion/view.ex:295-339` materializes up to 200 items before its 4,000-character output cap; `apps/swarm_code_cli/lib/swarm_code_cli/ui/read_model.ex:96-105` and lines 443-449 materialize text and reasoning first.

The reviewed bounds permit roughly 26 MiB of intermediate text/reasoning before output clipping; this is a source-derived allocation scenario, not measured RSS. Add lazy demand and bounded chunk-prefix extraction, preserving a fresh initial browser view. Couple it to COMP-01's per-subscriber limits instead of increasing queues.

### A7. Separate schema incompatibility from startup resource timeouts

`apps/swarm_code_daemon/lib/swarm_code/daemon/platform/source_snapshot.ex:418-425` defaults both snapshot and callback budgets to 3 seconds. `apps/swarm_code_daemon/lib/swarm_code/daemon/schema/probe.ex:115-136` invokes that path; its normal options at lines 154-157 leave the defaults, line 194 collapses generic failures into incompatibility, and lines 326-334 include integrity/foreign-key work.

Large healthy fixture databases or slow disks can therefore be refused for time/resource reasons while being described as schema-incompatible. Measure representative fixture sizes and IO, keep bounded cancellation/cleanup, expose a distinct retryable timeout reason, and avoid merely deleting safety limits. No canonical DB benchmark was performed.

### A8. Bound recursive scans and measure cleanup GC

`apps/swarm_code_daemon/lib/swarm_code/domain/storage.ex:238-273` recursively counts research directories without a traversal budget; symlinks are already skipped, so the old symlink walk claim is not current. Consider bounded/background/cached statistics with honest incomplete status. `apps/swarm_code_daemon/lib/swarm_code/daemon/repo_launcher.ex:269-289` can trigger cleanup GC, and lines 370-375 collect every VM process. Measure this exceptional path before replacing it; explicit native-handle ownership is preferable to assuming global GC is always cheap.

### A9. Improve private-file durability without overstating rename atomicity

`apps/swarm_code_core/lib/swarm_code/settings/cli_file.ex:300-324` and `apps/swarm_code_daemon/lib/swarm_code/daemon/service/settings/transfer.ex:832-862` use private temporary files and rename; file syncing does not itself sync the containing directory entry. Define platform-appropriate parent-directory durability and test failures while preserving mode 0600, conflict detection and symlink refusal. This is a power-loss durability gap, not evidence that successful ordinary writes disappear.

### A10. Make local installation a recoverable version switch

`scripts/install.sh:20-28` builds first but then deletes the installed tree before copying the new release. Recommend versioned destinations, verification before switching, an atomic same-filesystem pointer/rename where supported, and retention of the previous version for rollback. Installation was not run; do not claim packaged upgrade safety from a green contributor gate.

### A11. Make provenance developer operations recoverable

`apps/swarm_code_core/lib/swarm_code/governance/provenance_sync.ex:321-371` writes destinations, patches, ledger and pin incrementally; `apps/swarm_code_core/lib/swarm_code/governance/provenance_sync/git.ex:100-107` uses an unbounded `System.cmd` Git call. Use explicit checkpoints/staging and bounded subprocess ownership with actionable retry diagnostics. Do not promise multi-file filesystem atomicity; this is recoverable developer-workflow debt, not an observed canonical-data incident.

### A12. Document the companion bearer trust model

`apps/swarm_code_cli/lib/swarm_code_cli/companion/server.ex:27` generates a 32-byte random token; lines 146-170 validate it and lines 223-232 build headers. The URL is a bearer capability, not a same-UID authentication scheme. There is no explicit expiry/referrer/origin policy in these paths; this alone is not demonstrated CSRF, token theft or a cross-UID bypass. Consider referrer controls, lifecycle expiry and narrow request checks according to the actual local threat model, while preserving intentional bearer access.

### A13. Prioritize honest, consistent user-facing behavior

Fix content-loss and mode/source confusion before adding more panels: paste undo/expansion, current effort after compaction, actionable conflict versus usage errors, complete live tool details, queue progress after navigation, and unsupported companion controls. Keep current theme, keymap and generated-doc contracts. Performance changes should first report baseline wall time, reductions, allocation/RSS and output equivalence; no quantified speedup is promised.

## Historical findings reconciled and rejected claims

The supplied reconciliation establishes the following limits on older reviews; these are not automatically new findings:

| Earlier claim or concern | Current disposition |
|---|---|
| SQLite still lacks the intended immediate transaction/15-second busy policy | Current immediate-transaction/15-second policy exists; do not repeat the stale configuration claim. This is not a guarantee that every failure occurs at exactly 15 seconds. |
| Storage task failures are not broadcast | Fixed in current behavior; do not carry as an open bug. |
| Successful backups are downgraded by later result handling | The historical downgrade is fixed; STORE-03/05 concern different recovery/identity windows. |
| Missing `mark_seen`, persisted approval choices, MCP boot or switcher | These exist; persisted approvals support all five decisions. IPC-05 is specifically the live-backend capability edge. |
| CLI must run the scheduler | Desktop-owned scheduling is intentional. Reviewing/editing schedules does not transfer execution ownership. |
| Raw paste controls prove terminal injection | Current rendering safely gates them. TUI-01/02/03/06 concern content/ownership/framing; do not strip paste ingress as a blanket fix. |
| Cross-app lease asymmetry proves SQLite corruption | Coordination remains asymmetric, but concurrent WAL use is not automatic corruption and advisory `flock` is not mandatory exclusion. No corruption was demonstrated. |
| Missing peer UID proves cross-user socket access | Private 0700 directory, 0600 socket and nonce matter; no cross-UID bypass was demonstrated. Same-UID checks do not defeat a same-UID actor. |
| Terminal run update preceding final text loses OneShot output | Transient event order alone is insufficient: settling snapshot/detail reconciliation exists. CLI-01 is a different frozen-clock defect. |
| Suffix `"ha"` proves streaming dedupe corruption | Ambiguity was shown in injected state, but real producer reachability remains unproven. Do not call it data corruption; it is unrelated to secret-mask CAS. |
| Sequence gaps must always resync instead of close | Invalid ordered-stream sequence gaps intentionally close; actual overflow resync is handled. Do not conflate the paths. |
| Unicode provenance/14 vectors prove full behavioral equivalence | Hash/self-copy checks and 14 vectors leave assurance gaps. TUI-04 is an actual measured inconsistency, not just a request for more tests. |
| README/REVIEW accurately describe all current behavior | Historical prose is not authoritative: README's mouse default conflicts with mouse-off, settings counts 170/171 conflict with current 180, exit-code lists are incomplete, and AGENTS retains an older 171 passage alongside its current count. Reconcile documentation, not working features. |
| Initial design mandates old daemon, renderer, scheduler, OS artifact and broker choices | Current release decisions supersede those aspirations. Do not classify deliberate changes as implementation failures. |

Additional recorded open items at `docs/research/2026-10-07-cli020-outcome.md:553-567`: per-call vitals sampling still awaits the desktop `LLM.Speed` producer, so parallel calls can share a bar; the demo Fake drops low-revision workspace metadata; one effort-default label has cosmetic spacing. These are known limitations, not freshly reproduced release regressions. The old unused-variable warning note does not override the current passing warnings-as-errors gate.

Deeper engine, workflow replay/execution, research, scheduling boundaries, and native C resource/descriptor assurance remain incomplete review coverage. A large passing suite and provenance checks do not certify these systems against every interleaving, syscall failure or external server behavior.

## Suggested implementation ordering

1. **Pin boundary regressions, then address P1s:** SEC-01/02/03 admission and policy, SEC-04 inheritance, SEC-05 ownership, CLI-01 clock refresh, CLI-02 safe human output. Keep admission-only dangerous examples unevaluated.
2. **Repair prompt and control integrity:** TUI-01/02/03 together with bounded history, TUI-04 contextual width, LIFE-01 queue ownership, LIFE-02 reaper joins, LIFE-03 single-owner shutdown, and TUI-05/06 terminal contracts. Investigate TUI-R01 separately before assigning a fix.
3. **Design storage recovery before implementing it:** STORE-01 guarded maintenance test; STORE-02/03/04/05 owner-bound recovery and idempotency; STORE-06 opaque CAS. Preserve unknown files and backups, and coordinate any desktop/schema implications explicitly.
4. **Align headless/settings behavior:** CLI-03/04/05, CLI-07; decide CLI-06's URL policy. Use actual service records and loopback calls, not only Fake schemas.
5. **Close projection and companion contract gaps:** IPC-01/02/03, explicit IPC-05 capability handling, COMP-01/02/04; trace COMP-03 before alleging a leak. IPC-04 is a deliberate-limit redesign requiring a decision.
6. **Measure and extract architecture incrementally:** benchmark 1/4/16 watches, companion subscriber states, bounded file reads, schema fixture sizes, recursive scans and shutdown. Use results to choose A1-A13 work; no blanket rewrite or arbitrary performance SLA.
7. **Run a separate release/integration pass:** packaged build/install/rollback in disposable locations, fixture saved/live sessions, browser QA, terminal matrix, signals and cleanup. External provider or real-data certification would require a separately authorized scope.

The future prioritized implementation subset belongs in `.specs/01_app_hardening_spec.md`. This report supplies findings and boundaries, not approval to execute every roadmap item. Later code work must keep the contributor/native gates green and obey provenance and shared-database constraints.

## Limitations

- No exhaustive line-by-line audit, formal sandbox proof, real-provider E2E, production benchmark, or release certification is claimed.
- No canonical database, real credentials, user-data session or desktop mutation was used. Fixture/loopback results must not be described as user-data validation.
- The orchestrator's completed gate outcomes are authoritative; the timed-out validation worker contributes no success evidence.
- Reproduced findings identify their actual boundary. SEC-02/03 stop at admission; SEC-05 and TUI-05 include in-memory callback evidence, not remote side effects or long real-terminal stalls.
- Source-traced crash windows were not subjected to actual power loss. Recovery proposals need fault injection and ownership design before implementation; they never justify deleting arbitrary databases or backup halves.
- The custom split-paste PTY attempt was blocked by tool approval. Exact terminal restoration/termios behavior and cross-project companion disclosure remain unproven; TUI-R01 and COMP-03 are investigation items.
- Existing loopback suites do not certify all provider/MCP authentication, redirects, TLS, streaming, retries, cancellations or resource behavior. Native/demo PTY success does not cover every terminal/OS/font combination.
- Companion browser behavior, packaged install/upgrade, deep engine/workflow/research/scheduler semantics and native C failure paths need additional focused assurance.
- Performance recommendations are source-based hypotheses unless explicitly labeled otherwise. There is no reliable post-validation resource delta or invented percentage improvement.
- Only documentation was written. Recommendations are neither implemented nor approved, and the separate remediation spec was not inspected or changed.
