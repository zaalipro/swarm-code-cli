# Source authorization

**Authorization date:** 2026-09-01

The owner instructed that SwarmCode CLI be built and published as an
open-source project and authorized adaptation from the pinned SwarmCode
repository for that purpose.

The authorization covers SwarmCode source, tests, specifications, migrations,
and fixtures at upstream commit
`dbb8804b3d7293178e571fa7afdf6bd47d06a51c`. Each extracted file still requires
an entry in `provenance/extracted-files.json` that records its upstream path,
commit, classification, and SHA-256 digest.

- Copyright holder: ZaaliPro
- Chosen SPDX license: MIT
- Public source copying and modification: authorized
- Copyright terms: recorded
- License terms: recorded
- NOTICE terms: recorded


## Current runtime adaptation

On 2026-09-06 the owner explicitly requested filling the live CLI coding-harness
gaps after reviewing the desktop/runtime comparison. Local adaptation now also
uses the inspected desktop commit
`fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` for providers, tools and runtime code.
The recorded copyright, MIT license and NOTICE terms remain in place. This work
does not publish or modify the desktop repository.

Version 2 of the extraction ledger records `upstream_sha256` for the source bytes
at the named commit and `sha256` for the adapted destination bytes. The verifier
retains version 1 legacy records and admits only the two explicitly pinned commits.
Upstream source digests are checked during extraction against the read-only Git
object; offline verification checks recorded fields and destination integrity.


## Addendum: desktop commit 6dd8d82e

**Authorization date:** 2026-09-28

The owner authorized publication, as part of this open-source project, of the
code derived from desktop commit
`6dd8d82ef29f9a6608b942259e1801846bb87ed9`, alongside the commits named above
(`dbb8804b3d7293178e571fa7afdf6bd47d06a51c` and
`fb1b4ff82354ac8ff2e82d4f6516121fd55ff212`). The provenance sync pins this
commit (`provenance/sync-rules.json`), and 247 of the 286 entries in
`provenance/extracted-files.json` record it as their upstream commit; the other
39 record `fb1b4ff82354ac8ff2e82d4f6516121fd55ff212`. Every entry is a version 2
record. The recorded copyright, MIT license and NOTICE terms remain in place.
The project is published as ncode from version 0.1.0; its internal names are
unchanged. This addendum does not publish or modify the desktop repository.

Three other 40-character hexadecimal strings that a scan of `provenance/` finds,
`d50d0cd8541d97e2033c1642b145db6309e13799`,
`a3e9e9dacc3abe4cbccd4e63e04fb70aa46feb52` and
`94712847e18af370dd0df74862cc9584fb30571c`, are not commits. Each is the first
40 characters of a 64-character SHA-256 file digest of the upstream
`chunks.ex`, `sse.ex` or `result.ex`, which the ledger records three times: as
the `upstream_sha256` of the file's two copies and as the `sha256` of the copy
that is unchanged.

The verifier (`apps/swarm_code_core/lib/swarm_code/governance/provenance.ex`)
admits version 1 records only at `dbb8804b3d7293178e571fa7afdf6bd47d06a51c` and
version 2 records at four adaptation pins: the three commits named above and
`ccb19732c7225a6bc88556f8f743bab7bda41a5b`. That list supersedes the sentence
above that the verifier admits "only the two explicitly pinned commits".
`ccb19732c7225a6bc88556f8f743bab7bda41a5b` is a desktop commit dated 2026-09-13
and an ancestor of `6dd8d82ef29f9a6608b942259e1801846bb87ed9`; no entry in
`provenance/extracted-files.json` cites it. It is used only for the schema
manifest `apps/swarm_code_daemon/priv/schema/desktop-ccb1973.json` and its
contract entry, and the 53 migration files that manifest records are
byte-identical at `6dd8d82ef29f9a6608b942259e1801846bb87ed9`, so the manifest
describes code this addendum covers.

## Addendum: desktop commit ccb19732 (owner authorization, 2026-09-29)

**Authorization date:** 2026-09-29

The owner authorized the use, as part of this open-source project, of desktop
commit `ccb19732c7225a6bc88556f8f743bab7bda41a5b` exactly as the addendum above
describes it: as the source of the schema manifest
`apps/swarm_code_daemon/priv/schema/desktop-ccb1973.json` and its contract
entry, and as one of the four adaptation pins the verifier admits for version 2
records. No entry in `provenance/extracted-files.json` cites it, and the sync
pin stays `6dd8d82ef29f9a6608b942259e1801846bb87ed9`. The recorded copyright,
MIT license and NOTICE terms remain in place. This addendum does not publish or
modify the desktop repository.

## Addendum: desktop commit 4c7c577a (CLI 0.2.0, 2026-10-07)

**Date:** 2026-10-07

The CLI 0.2.0 pass (`docs/superpowers/plans/2026-10-07-cli-0.2.0/00_contract.md`,
owner decisions 1 and 5, lane A) re-derives the extracted domain from desktop
commit `4c7c577aa909274b009dc1bf0f216e5179acddc9` (desktop 0.2.0 `68512b59`
plus one commit that changes three test files), the same project and owner as
the commits named above. The provenance sync pins this commit
(`provenance/sync-rules.json`), and 262 of the 301 entries in
`provenance/extracted-files.json` record it as their upstream commit; the
other 39 record `fb1b4ff82354ac8ff2e82d4f6516121fd55ff212`. One of the 262 is
new and outside every sync mapping: `domain/format.ex`, the pure text helpers
of the desktop's `lib/swarm_code_web/components/format.ex`, which the synced
`Conversations.Run` calls. The verifier admits version 2 records at five
adaptation pins: the four named above and this commit. The schema manifest
`apps/swarm_code_daemon/priv/schema/desktop-4c7c577.json` describes the 58
migration files at this commit. The recorded copyright, MIT license and NOTICE
terms remain in place. This addendum does not publish or modify the desktop
repository.

## Addendum: desktop commit 7b8f379f (CLI 0.2.0 A', 2026-10-07)

**Date:** 2026-10-07

The CLI 0.2.0 pass (`docs/superpowers/plans/2026-10-07-cli-0.2.0/00_contract.md`,
lane A', task A'1) re-derives the extracted domain from desktop commit
`7b8f379f5ed5976a191c08708af824d10b919633`: desktop `main` with pass 72 (lane F:
read-only asks, `supersede_from`, the `shell` message role, permission rules,
hook events, the plan tool, the CLI lockstep guard) merged, the same project and
owner as the commits named above. It adds no migration, so the schema contract
stays `desktop-4c7c577` (58 migrations). The provenance sync pins this commit
(`provenance/sync-rules.json`), and 263 of the 303 entries in
`provenance/extracted-files.json` record it as their upstream commit; 39 record
`fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` and one, the frozen
`domain/format.ex` (unchanged upstream since), records
`4c7c577aa909274b009dc1bf0f216e5179acddc9`. The verifier admits version 2
records at six adaptation pins: the five named above and this commit. The
recorded copyright, MIT license and NOTICE terms remain in place. This addendum
does not publish or modify the desktop repository.

## Addendum: desktop commit a93d6d8e (CLI 0.2.1 K7, 2026-10-08)

**Date:** 2026-10-08

The CLI 0.2.1 pass (`docs/superpowers/plans/2026-10-08-cli-0.2.1/00_brief.md`,
lane K, task K7) re-derives the extracted domain from desktop commit
`a93d6d8ee74358749e157e91dea46ad8c0d66722`: desktop `main` with pass 74 (lane K:
the 1,000,000-token default context window and the overflow retry that trims
under what was sent, the workflow approval override, the retry status words,
version 0.2.2) merged, the same project and owner as the commits named above.
It adds no migration, so the schema contract stays `desktop-4c7c577`
(58 migrations). The provenance sync pins this commit
(`provenance/sync-rules.json`), and 263 of the 287 entries in
`provenance/extracted-files.json` record it as their upstream commit; 23 record
`fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` and one, the frozen
`domain/format.ex`, records `4c7c577aa909274b009dc1bf0f216e5179acddc9`. The
verifier admits version 2 records at seven adaptation pins: the six named above
and this commit. The recorded copyright, MIT license and NOTICE terms remain in
place. This addendum does not publish or modify the desktop repository.

## Addendum: desktop commit 04baeb1c (pass 76 reliability, 2026-10-19)

**Date:** 2026-10-19

The pass 76 reliability mission re-derives the extracted domain from desktop commit
`04baeb1c87cf8c9682ecafb8290e831c664f9f05`: the final commit of the desktop branch
`pass76-reliability` (approvals and questions that never expire, the owned and bounded LLM
transport with the per-provider concurrency gate and rate-limit patience, the hardened command
safety, workflow admission and MCP queue ports, the memory-bounded transcript paging, the
database-writer retry, and the workflow `launched_by_run_id` continuation), the same project and
owner as the commits named above. It adds no migration, so the schema contract stays
`desktop-4c7c577` (58 migrations). The provenance sync pins this commit
(`provenance/sync-rules.json`), and 264 of the 288 entries in
`provenance/extracted-files.json` record it as their upstream commit; 23 record
`fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` and one, the frozen `domain/format.ex`, records
`4c7c577aa909274b009dc1bf0f216e5179acddc9`. The verifier admits version 2 records at eight
adaptation pins: the seven named above and this commit. The recorded copyright, MIT license and
NOTICE terms remain in place. This addendum does not publish or modify the desktop repository.

## Addendum: desktop commit 2552de92 (pass 76 reliability, final, 2026-10-19)

**Date:** 2026-10-19

The pass 76 reliability mission re-pins the extracted domain to desktop commit
`2552de92c4136a7dd88bb707902d2814bc26e263`, the final commit of the desktop branch
`pass76-reliability`, the same project and owner as the commits named above. It follows
`04baeb1c87cf8c9682ecafb8290e831c664f9f05` with the hook-tree reap fixes (a quit reaps every
`session_end` hook tree and joins that reap at the final fallback); the only synced-file change is
test-side, and `lib/swarm_code/quit.ex` is desktop-only. It adds no migration, so the schema
contract stays `desktop-4c7c577` (58 migrations). The provenance sync pins this commit
(`provenance/sync-rules.json`), and 264 of the 288 entries in `provenance/extracted-files.json`
record it as their upstream commit; 23 record `fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` and one,
the frozen `domain/format.ex`, records `4c7c577aa909274b009dc1bf0f216e5179acddc9`. The verifier
admits version 2 records at nine adaptation pins: the eight named above and this commit. The
recorded copyright, MIT license and NOTICE terms remain in place. This addendum does not publish
or modify the desktop repository.

## Addendum: desktop commit 68bc97cd (pass 76 reliability, hook ownership, 2026-10-19)

**Date:** 2026-10-19

The pass 76 reliability mission re-pins the extracted domain to desktop commit
`68bc97cd37ff3f2c5fed18f8c5e36ad46d24a9ab`, the final commit of the desktop branch
`pass76-reliability`, the same project and owner as the commits named above. It follows
`2552de92c4136a7dd88bb707902d2814bc26e263` with the hook-ownership fix (a hook's port is opened
and its guardian registered under one lock, and a quit joins the tracked guardians under one
deadline); the synced changes are `os_process.ex` and `hooks.ex`, and `lib/swarm_code/quit.ex` and
`application.ex` are desktop-only. It adds no migration, so the schema contract stays
`desktop-4c7c577` (58 migrations). The provenance sync pins this commit
(`provenance/sync-rules.json`), and 264 of the 288 entries in `provenance/extracted-files.json`
record it as their upstream commit; 23 record `fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` and one,
the frozen `domain/format.ex`, records `4c7c577aa909274b009dc1bf0f216e5179acddc9`. The verifier
admits version 2 records at ten adaptation pins: the nine named above and this commit. The
recorded copyright, MIT license and NOTICE terms remain in place. This addendum does not publish
or modify the desktop repository.

## Addendum: desktop commit 86f0d083 (pass 77, review 1019, 2026-10-21)

**Date:** 2026-10-21

The review-1019 integration re-pins the extracted domain to desktop commit
`86f0d083c99d7fcb70e831bf7f93770c67ec492b`, the desktop pass 77 integration commit (branch
`r1019/Dint`), the same project and owner as the commits named above. It follows
`68bc97cd37ff3f2c5fed18f8c5e36ad46d24a9ab` with the pass 77 engine, tools and data-layer changes
(command safety, the sandbox, `load_skill`, image reads, extra read roots, the engine notifier
port, the queue drain, MCP prompts, positional command arguments and the built-in `/init`
command). It adds no migration, so the schema contract stays `desktop-4c7c577` (58 migrations).
The provenance sync pins this commit (`provenance/sync-rules.json`), and 276 of the 300 entries in
`provenance/extracted-files.json` record it as their upstream commit; 23 record
`fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` and one, the frozen `domain/format.ex`, records
`4c7c577aa909274b009dc1bf0f216e5179acddc9`. The verifier admits version 2 records at eleven
adaptation pins: the ten named above and this commit. The recorded copyright, MIT license and
NOTICE terms remain in place. This addendum does not publish or modify the desktop repository.

## Addendum: desktop commit 3c53871d (pass 77 final, review 1019, 2026-10-21)

**Date:** 2026-10-21

The review-1019 fix round re-pins the extracted domain to desktop commit
`3c53871d2447441c86c3803a9df965d7c0dc2e09`, the final commit of the desktop pass 77 branch, the
same project and owner as the commits named above. It follows
`86f0d083c99d7fcb70e831bf7f93770c67ec492b` with the desktop reviewers' fixes to the engine,
the queue drain, the sandbox, `load_skill`, the read tools and the MCP client. It adds no migration,
so the schema contract stays `desktop-4c7c577` (58 migrations). The provenance sync pins this
commit (`provenance/sync-rules.json`), and 276 of the 300 entries in
`provenance/extracted-files.json` record it as their upstream commit; 23 record
`fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` and one, the frozen `domain/format.ex`, records
`4c7c577aa909274b009dc1bf0f216e5179acddc9`. The verifier admits version 2 records at twelve
adaptation pins: the eleven named above and this commit. The recorded copyright, MIT license and
NOTICE terms remain in place. This addendum does not publish or modify the desktop repository.

## Addendum: desktop commit 344acc2d (ncode 0.3.0, 2026-10-22)

**Date:** 2026-10-22

The ncode 0.3.0 release re-pins the extracted domain to desktop commit
`344acc2dbc75acc59592c83ea22fcc922b34b8a5`, desktop `main` after the 0.3.0 version change, the
same project and owner as the commits named above. It follows
`3c53871d2447441c86c3803a9df965d7c0dc2e09` with the 0.3.0 version in the MCP and LSP
`clientInfo` (the CLI keeps its recorded patch there) and one test that waits for the command
library. It adds no migration, so the schema contract stays `desktop-4c7c577` (58 migrations).
The provenance sync pins this commit (`provenance/sync-rules.json`), and 284 of the 308 entries in
`provenance/extracted-files.json` record it as their upstream commit; 23 record
`fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` and one, the frozen `domain/format.ex`, records
`4c7c577aa909274b009dc1bf0f216e5179acddc9`. The verifier admits version 2 records at thirteen
adaptation pins: the twelve named above and this commit. The recorded copyright, MIT license and
NOTICE terms remain in place. This addendum does not publish or modify the desktop repository.

## Addendum: desktop commit 591f7072 (desktop pass 78, 2026-11-24)

**Date:** 2026-11-24

The re-sync after desktop pass 78 ("trust the run") re-pins the extracted domain to desktop
commit `591f7072209bb41b10f718560c3df80aa662a05a`, desktop `main` after the pass 78 merge, the
same project and owner as the commits named above. It follows
`344acc2dbc75acc59592c83ea22fcc922b34b8a5` with the pass 78 engine, checkpoint, edit-tool,
provider and `web_fetch` changes and one new module (`outcomes.ex`). It adds no migration, so the
schema contract stays `desktop-4c7c577` (58 migrations). The provenance sync pins this commit
(`provenance/sync-rules.json`), and 285 of the 309 entries in `provenance/extracted-files.json`
record it as their upstream commit; 23 record `fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` and one,
the frozen `domain/format.ex`, records `4c7c577aa909274b009dc1bf0f216e5179acddc9`. The verifier
admits version 2 records at fourteen adaptation pins: the thirteen named above and this commit.
The recorded copyright, MIT license and NOTICE terms remain in place. This addendum does not
publish or modify the desktop repository.

## Addendum: desktop commit 1be615c9 (desktop passes 79 and 80, 2026-11-25)

**Date:** 2026-11-25

The re-pin after desktop passes 79 ("approval override survives a workflow resume") and 80
("the effort level shown is the level sent") re-pins the extracted domain to desktop commit
`1be615c94b26b011b80fb1702c39799226eaf4c8`, desktop `main` after the pass 80 merge, the same
project and owner as the commits named above. It follows
`591f7072209bb41b10f718560c3df80aa662a05a` with the pass 79 workflow-resume and pass 80 effort
changes and two new migrations (`20261124143329_workflow_run_approval_override.exs` and
`20261125051910_node_effort.exs`), so the schema contract becomes `desktop-1be615c` (60
migrations). The provenance sync pins this commit (`provenance/sync-rules.json`), and 287 of
the 311 entries in `provenance/extracted-files.json` record it as their upstream commit; 23
record `fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` and one, the frozen `domain/format.ex`,
records `4c7c577aa909274b009dc1bf0f216e5179acddc9`. The verifier admits version 2 records at
fifteen adaptation pins: the fourteen named above and this commit. The recorded copyright, MIT
license and NOTICE terms remain in place. This addendum does not publish or modify the desktop
repository.

## Addendum: desktop commit f294ff0a (desktop pass 86 / pass 83 B6, 2026-12-06)

**Date:** 2026-12-06

The re-sync after desktop pass 86 re-pins the extracted domain to desktop commit
`f294ff0a189c054fd747d25609e0ff956bd5f865`, desktop `main` after the pass 86 merge, the same
project and owner as the commits named above. It follows
`1be615c94b26b011b80fb1702c39799226eaf4c8` with one synced-file change, `lib/swarm_code/llm/openai.ex`
(desktop pass 83 task B6, commit `04c287d4`: a tool-call fragment without `index` opens or
continues its own slot instead of landing in slot 0); `lib/swarm_code/quit.ex` also changed in
pass 83 B5 and is excluded from the sync, and desktop passes 81, 82, 84, 85 and 86 changed only
the web layer, tests and docs. It adds no migration, so the schema contract stays
`desktop-1be615c` (60 migrations). The provenance sync pins this commit
(`provenance/sync-rules.json`), and 287 of the 311 entries in `provenance/extracted-files.json`
record it as their upstream commit; 23 record `fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` and one,
the frozen `domain/format.ex`, records `4c7c577aa909274b009dc1bf0f216e5179acddc9`. The verifier
admits version 2 records at sixteen adaptation pins: the fifteen named above and this commit. The
recorded copyright, MIT license and NOTICE terms remain in place. This addendum does not publish
or modify the desktop repository.

## Addendum: desktop commit b2982d0f (desktop pass 87, 2026-12-07)

**Date:** 2026-12-07

The re-sync after desktop pass 87 re-pins the extracted domain to desktop commit
`b2982d0fcc8bff219cb7c8856fdda42c384139af`, desktop `main` after the pass 87 merge, the same
project and owner as the commits named above. It follows
`f294ff0a189c054fd747d25609e0ff956bd5f865` with five synced-file changes:
`lib/swarm_code/conversations.ex` (`delete_turn/3`), `lib/swarm_code/conversations/run.ex` and
`lib/swarm_code/engine.ex` (an Ultra turn's run mode and agent name),
`lib/swarm_code/engine/agent_server.ex` (the context usage event's window and breakdown) and
`lib/swarm_code/engine/run_server.ex` (waiting questions replayed to a late subscriber); the
rest of desktop pass 87 changed only the web layer, styles, tests and docs. It adds no
migration, so the schema contract stays `desktop-1be615c` (60 migrations). The provenance sync
pins this commit (`provenance/sync-rules.json`), and 287 of the 311 entries in
`provenance/extracted-files.json` record it as their upstream commit; 23 record
`fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` and one, the frozen `domain/format.ex`, records
`4c7c577aa909274b009dc1bf0f216e5179acddc9`. The verifier admits version 2 records at seventeen
adaptation pins: the sixteen named above and this commit. The recorded copyright, MIT license
and NOTICE terms remain in place. This addendum does not publish or modify the desktop
repository.

## Addendum: desktop commit c057a514 (ncode 1.0.0, 2026-12-07)

**Date:** 2026-12-07

The ncode 1.0.0 release re-pins the extracted domain to desktop commit
`c057a51427667fda9efee92e4ee44fed24000549`, desktop `main` after the 1.0.0 version change, the
same project and owner as the commits named above. It follows
`b2982d0fcc8bff219cb7c8856fdda42c384139af` with two synced-file changes,
`lib/swarm_code/mcp/client.ex` and `lib/swarm_code/lsp/client.ex`, both only the 1.0.0 version
in the MCP and LSP `clientInfo`; the rest of the desktop change is the version in `mix.exs`,
tests and docs. It adds no migration, so the schema contract stays `desktop-1be615c` (60
migrations). The provenance sync pins this commit (`provenance/sync-rules.json`), and 287 of
the 311 entries in `provenance/extracted-files.json` record it as their upstream commit; 23
record `fb1b4ff82354ac8ff2e82d4f6516121fd55ff212` and one, the frozen `domain/format.ex`,
records `4c7c577aa909274b009dc1bf0f216e5179acddc9`. The verifier admits version 2 records at
eighteen adaptation pins: the seventeen named above and this commit. The recorded copyright,
MIT license and NOTICE terms remain in place. This addendum does not publish or modify the
desktop repository.

## Addendum: desktop commit 32451687 (Linux isolation, 2026-12-18)

The extracted domain now follows `324516872380a26670acd4ef3caef38e13dc44b3`, from the same
project and owner. This brings the shared managed-profile changes, isolated clone and process
cleanup fixes, and the database-free clone regression tests into the pinned source. There is
no migration; the schema contract remains `desktop-1be615c` (60 migrations). The recorded
copyright, MIT license and NOTICE terms remain in place.

## Addendum: desktop commit 32305e19 (Linux catalog, 2026-12-18)

CLI 1.1.0 pins `32305e194c4b0d23fb541a03f60912ecab260822` from the same project and owner.
Only desktop setup, configuration, documentation and tests changed since `32451687`.
All 288 mapped upstream file hashes and all 60 migrations are unchanged. The CLI records
its own MCP/LSP version and supervised process cleanup as patches. The recorded copyright,
MIT license and NOTICE terms remain in place.

## Addendum: desktop commit 3759a698 (SSH update safeguards, 2026-12-19)

CLI 1.1.0 pins `3759a698d247195624c3f101c647aad43b207969` from the same project and owner.
The only mapped upstream changes since `32305e19` are the MCP and LSP client versions,
which already matched in the CLI. All 288 derived files and 60 migrations are unchanged.
The recorded copyright, MIT license and NOTICE terms remain in place.

## Addendum: desktop commit befc3d93 (desktop pass 90, 2026-12-20)

The CLI pins `befc3d9352e5ac9a7d6698828f1bf33962d2e10e`, desktop `main` after the pass 90
(voice mode) merge, from the same project and owner. The mapped upstream changes since
`3759a698` are four synced files (`lib/swarm_code/engine.ex`,
`lib/swarm_code/engine/run_server.ex`, `lib/swarm_code/settings.ex`,
`lib/swarm_code/settings/setting.ex`) and one new file, `lib/swarm_code/engine/question_answers.ex`,
so 289 files are derived; the 60 migrations are unchanged. The recorded copyright, MIT license
and NOTICE terms remain in place.

## Addendum: desktop commit c365d484 (hardening waves 1-2, 2026-12-21)

The CLI pins `c365d48411c69fb9cfa9015f59017024932da20d`, desktop `main` after the Wave 1–2
security, runtime lifecycle, web, and voice mode hardening commit, from the same project and
owner. Shared domain security and lifecycle fixes (Workflows.Smoke, Tools.Path, CommandSafety,
Engine.Rules, Sandbox, RunServer, MCP/LSP clients, Workflows, Cron, Research, Tools, Scheduled,
Setting) are synced into `SwarmCode.Domain.*`; the 60 migrations are unchanged. The recorded
copyright, MIT license and NOTICE terms remain in place.

## Addendum: desktop commit 488189e4 (full_access policy, 2026-12-21)

The CLI pins `488189e437687733826ee9cd0bcbd27a7d1331ca`, desktop `main` after allowing
`:dangerous` commands without approval under `full_access` mode (while preserving explicit
`.swarm_code/config.json` `deny`/`ask` rules), from the same project and owner. The mapped
upstream changes since `c365d484` are `lib/swarm_code/engine/policy.ex`,
`lib/swarm_code/engine/operation.ex`, and `test/swarm_code/engine/policy_test.exs`; the 60
migrations are unchanged. The recorded copyright, MIT license and NOTICE terms remain in place.

## Addendum: desktop commit 8f97fff2 (pass 91, archived sessions, 2026-12-23)

The CLI pins `8f97fff2e21023be95251d8df7b05d680474dac0`, the desktop's pass 91 (archived
sessions, version 1.2.0), from the same project and owner. It adds one migration,
`20261223120000_conversation_archived_at.exs` (a nullable `conversations.archived_at` and its
partial index), so there are 62. The mapped upstream changes since `d243360c` are
`lib/swarm_code/conversations.ex`, `conversations/conversation.ex`, `conversations/run.ex`,
`scheduled.ex`, `storage.ex`, `workflows.ex`, and the version in `mcp/client.ex` and
`lsp/client.ex`. The recorded copyright, MIT license and NOTICE terms remain in place.

## Addendum: desktop commit 176afd23 (pass 92, reliability fixes, 2026-12-24)

The CLI pins `176afd235d9f6ff30ad1d3949e157052bfd1b814`, the desktop's pass 92, from the same
project and owner. The mapped upstream changes since `8f97fff2` are
`lib/swarm_code/engine/agent_server.ex`, `llm/anthropic.ex`, `llm/error.ex`, `llm/http.ex`,
`llm/openai.ex`, `providers.ex`, `tools/background_procs.ex` and `tools/run_command.ex`, and the
tests `llm/pass76_transport_test.exs`,
`tools/polish62_output_budget_test.exs` and `tools/polish63_yield_test.exs` (the last two newly
mapped). The 62 migrations are unchanged. The recorded copyright, MIT license and NOTICE terms
remain in place.

## Addendum: desktop commit 3ec50609 (approval texts, crash reports and new files' modes, 2026-12-25)

The CLI pins `3ec50609440d061e998368104965be221748357b`, from the same project and owner. The
mapped upstream changes since `176afd23` are `lib/swarm_code/atomic_file.ex`, `checkpoints.ex`,
`conversations/node.ex`, `engine.ex`, `engine/agent_server.ex`, `engine/operation.ex`,
`engine/question_answers.ex`, `engine/queue_drain.ex`, `engine/run_server.ex`, `mcp/server.ex`,
`memory.ex`, `projects/workspace.ex`, `research.ex`, `research/html_render.ex`,
`research/program.ex`, `research/server.ex`, `scheduled.ex`, `scheduler.ex`, `storage.ex`,
`tools/file_ops.ex`, `tools/tool.ex`, `tools/write_file.ex`, `workflows.ex`, `workflows/api.ex`,
`workflows/runner.ex` and `workflows/runner/watchdog.ex`, the new `engine/approval_text.ex` and `engine/crash_report.ex`, and their
tests `engine/approval_text_test.exs` and `engine/crash_report_test.exs` (newly mapped). The 62
migrations are unchanged. The recorded copyright, MIT license and NOTICE terms remain in place.

## Addendum: desktop commit 20596629 (what an agent remembers, waits for the network and parked workflows, 2026-12-26)

The CLI pins `205966299f0a94b325f315cc71fbd72134889909`, from the same project and owner. The
mapped upstream changes since `3ec50609` are `lib/swarm_code/conversations.ex`,
`conversations/writes.ex`, `engine.ex`, `engine/agent_server.ex`, `engine/context.ex`,
`engine/project_context.ex`, `engine/prompts.ex`, `engine/run_server.ex`, `llm.ex`, `llm/gate.ex`,
`llm/http.ex`, `llm/openai.ex`, `research.ex`, `research/html_render.ex`, `research/program.ex`,
`research/research.ex`, `research/server.ex`, `research/supervisor.ex`, `skills.ex`,
`tools/load_skill.ex`, `workflows.ex`, `workflows/runner.ex` and `workflows/runner/watchdog.ex`, the
new `engine/keep_awake.ex` and `engine/turn_digest.ex`, the tests `engine/context_test.exs`,
`engine/project_context_test.exs`, `engine/prompts_test.exs`, `skills_test.exs` and
`workflows/pass76_watchdog_test.exs`, and the newly mapped `wave2_engine_perf_test.exs` and
`test/support/local_name.ex`. The 62 migrations are unchanged. The recorded copyright, MIT license
and NOTICE terms remain in place.

## Addendum: desktop commit cd7606fe (merged work, rewinds and background processes, 2026-12-27)

The CLI pins `cd7606fe10e11c5f34ed948c4734997cd288ee6f`, from the same project and owner. The
mapped upstream changes since `20596629` are `lib/swarm_code/checkpoints.ex`,
`engine/isolation.ex`, `engine/isolation/ownership.ex`, `engine/prompts.ex`,
`engine/run_server.ex`, `engine/workflow_prompts.ex`, `git.ex`, `hooks.ex`, `os_process.ex`,
`scheduled.ex`, `scheduled/run.ex`, `scheduled/sidebar.ex`, `scheduler.ex`,
`tools/background_procs.ex`, `tools/integrate_agent.ex`, `tools/run_command.ex`, `workflows.ex` and
`workflows/api.ex`, the new `engine/isolation/merged.ex`, and the newly mapped tests
`git_changed_paths_test.exs`, `os_process_kill_tree_test.exs` and `tools/background_jobs_test.exs`.
The 62 migrations are unchanged. The recorded copyright, MIT license and NOTICE terms remain in
place.

## Addendum: desktop commit e88799d7 (settings, MCP, files and search, 2026-12-27)

The CLI pins `e88799d737c83effdfb8fa6e469c0281a5c8623e`, from the same project and owner. The
mapped upstream changes since `cd7606fe` are `lib/swarm_code/git.ex`, `lsp/client.ex`, `mcp.ex`,
`mcp/client.ex`, `research.ex`, `storage.ex`, `tools/edit_file.ex`, `tools/grep.ex`,
`tools/path.ex`, `tools/read_file.ex` and `tools/web_fetch.ex`, the test
`wave2_engine_perf_test.exs`, the new `tools/pdf.ex`, and the newly mapped tests `tools/grep_test.exs`, `tools/path_test.exs`, `tools/pdf_test.exs` and
`tools/polish74_o2_read_file_test.exs`. The 62 migrations are unchanged. The recorded copyright,
MIT license and NOTICE terms remain in place.
