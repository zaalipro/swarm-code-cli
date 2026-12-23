# /sessions Implementation Plan

> **For agentic workers:** steps use checkbox (`- [ ]`) syntax. The spec is the authority; where this plan is silent, the spec decides.

**Goal:** One full page in the terminal that opens, renames, pins, archives, forks, exports and deletes any session, and an archive that both apps know.

**Architecture:** The desktop owns the data (one nullable column, a few domain functions, its sidebar); the CLI takes the domain files by provenance sync. Three new service operations act on any session by id, in jobs. The page is a pure state/reducer/projector layer like Home, ranked between Settings and Home.

**Tech Stack:** Elixir 1.18.4 / OTP 28, Ecto + SQLite, Phoenix LiveView 1.2 (desktop), the project's own TUI pipeline (CLI). No new dependency.

**Spec:** `docs/superpowers/specs/2026-12-23-sessions-view-design.md`

## Global Constraints

- One build or test at a time on the machine, both repositories: every mix command goes through the shared lock script.
- The CLI's `domain/**` is never edited by hand; frozen ledger files are edited, then `mix swarm_code.provenance.repin <path>`.
- `body_version` stays 1. No new capability: the operations are under `home`. The migration joins `forward_compatible`.
- Every tracked file has made-up data only: no real session, project or person, no home path.
- No filesystem, Git or long database work in a GenServer or LiveView callback.
- Titles: 1 to 120 characters and at most 480 bytes. Marks and `ids`: at most 100. Rows held per tab: at most 1,000.
- The user's word is "session"; the code's is `conversation`. No text says "the daemon".
- Colours only through theme roles. Glyphs have a rich, a measured and an ASCII form.
- Nothing runs against the real data folder. Real looks use a scratch home and the fake model.
- Merge, push, install and publishing wait for the owner.

## Review Focus

1. A run starts in the same moment a session is archived: the session must end up in the active list, never archived with live work.
2. A session deleted while a second terminal opens it: that terminal is refused, it does not crash.
3. A title of 120 wide characters (CJK, emoji): renames, lists, forks and exports without a refusal or a broken row.
4. The list changes under the hand (a run ends, another terminal archives): the selection stays on the same session.
5. A paste or a letter typed at the wrong moment (question open, rename just closed, page opened over Home): it never runs an action and never lands in a hidden draft.

---

### Task 1: The screen follows a session change by command

**Files:** Modify `apps/swarm_code_cli/lib/swarm_code_cli/ui/reducer.ex` (`settle_command/3`, near `show_feedback/4`). Test: `apps/swarm_code_cli/test/swarm_code_cli/ui/command_switch_test.exs`, and one through the real service.

**Interfaces:** Produces: an accepted outcome whose feedback is `navigate` to `:conversations` and which names an identifier calls `navigate_conversation(state, id)`.

- [ ] Failing test: a `/fork`, a `/delete` and a `/resume words` outcome (feedback `:navigate`/`:conversations`, identifiers `[id]`) make `state.destination == {:conversation, id}`, also with Home open and also when the draft key moved meanwhile.
- [ ] Without an identifier the feedback opens the picker, as a bare `/resume` does.
- [ ] Failing test through the persisted backend: after `/fork` the next message is accepted and lands in the fork.
- [ ] Implement; run both; commit.

### Task 2: Desktop, archive in the data layer

**Files:** desktop `priv/repo/migrations/20261223120000_conversation_archived_at.exs`, `lib/swarm_code/conversations/conversation.ex`, `conversations/run.ex`, `conversations.ex`, `workflows.ex`, `storage.ex`, `scheduled/sidebar.ex`, `test/swarm_code/wave3_indexes_test.exs` (61 to 62). Test: `test/swarm_code/pass91_archive_test.exs`.

**Interfaces:** Produces, all by id:
- `Conversations.arrange(id, changes) :: {:ok, Conversation.t()} | {:error, :not_found | Ecto.Changeset.t()}`
- `Conversations.set_pinned(id, boolean) :: {:ok, Conversation.t()} | {:error, :not_found}`
- `Conversations.set_archived(id, boolean) :: {:ok, Conversation.t()} | {:error, :running | :queued | :not_found}`
- `Conversations.archived(opts) :: {[Conversation.t()], more? :: boolean}` with `limit:` (50) and `before: {archived_at, id}`
- `Conversations.archived_count() :: non_neg_integer`
- `Storage.sessions/1` rows gain `archived?`; `Storage.plan/2` results gain `picked_ids`.

- [ ] Tests first: the lists of spec 6.3 to 6.7, each filter with an archived row, both refusals, `updated_at` untouched by rename, pin and archive, every way back (chat, swarm, goal, compact, workflow launch, resume, retry of failed steps), the announcement after the commit, a fork of a 120-character title, the clean-up by age and by hand.
- [ ] Implement, commit.

### Task 3: Desktop, the sidebar

**Files:** desktop `lib/swarm_code_web/components/frame.ex`, `components/chat_header.ex`, `event_names.ex`, `live/workspace_live.ex`. Test: `test/swarm_code_web/live/pass91_archive_test.exs`.

**Interfaces:** Consumes Task 2. Events `archive_conversation` and `unarchive_conversation` with `id`.

- [ ] Tests first: the menu items in the row and the header, both refusal flashes, the open session goes to `/`, the split closes, the Archived section (absent at 0, closed, loads 50, "Show more"), search hits marked "archived", the query count of `sidebar/2`.
- [ ] Implement; `CHANGELOG.md` "pass 91"; the 1.2.0 stamp; `mix precommit`; commit. The commit the CLI pins is this one.

### Task 4: CLI, the re-pin

**Files:** as in the last re-pin with a migration (`46b009d5`) and `scripts/dev/test_saved_session_pty.py`.

- [ ] Sync to the desktop commit; `Schema.Contract` for 62 migrations with the version in `forward_compatible`; manifest, fixtures, pinned counts; `SOURCE_AUTHORIZATION.md`, `AGENTS.md`; the CLI's 1.2.0 stamp.
- [ ] A 61-migration database is backed up and upgraded by the CLI itself (test).
- [ ] `provenance.verify`, `sync --check`, `drift --strict` against the desktop branch, schema tests; commit.

### Task 5: CLI, archived sessions stay out of the lists

**Files:** `daemon/service/session_selection.ex`, `daemon/serve/sessions.ex`, `service/settings/headless.ex`, `service/persisted_projection.ex`, `service/home_overview.ex`, `service/command_dispatcher.ex`, `service/persisted_backend.ex` (`claimable/4`), `service/settings/storage.ex`, core `settings/registry/records.ex`, client clean-up page and fake. Test: `daemon/service/archived_lists_test.exs` and the storage tests.

- [ ] One test per place in spec section 7, with the newest session archived; `:latest` standalone and attached agree; a clean-up plan with archived sessions.
- [ ] Implement, repin the dispatcher, commit.

### Task 6: CLI, the operations

**Files:** core `protocol/service_request.ex`, `commands.ex` (title limit); daemon new `service/conversation_pages.ex`, `service/conversation_acts.ex`, `service/conversation_export.ex`; `service/persisted_backend.ex`, `connection.ex`, `live_backend.ex`; client `ui/data_source/request.ex`, `daemon/codec.ex`, `dto/{conversations_page,conversation_row,conversation_preview,preview_message,refused_conversation,command_result}.ex`, `fake/**`, `effect_runner.ex`, `daemon.ex`, `fake.ex`. Tests beside each.

**Interfaces:** Produces for the page:
- Request kinds `{:conversations_page, tab, query, cursor, page_size, byte_limit}`, `{:conversation_preview, id, byte_limit}`, `{:conversations_act, action, ids, title}`; origins `{:sessions, :page}`, `{:sessions, :preview}`, `{:sessions, :act}`.
- Responses `:conversations_page` and `:conversation_preview`; `:outcome` with `result.kind == :conversations`, `done`, `refused`, `path`.

- [ ] Protocol, codec and DTO tests; then page, preview and act through a real backend: paging while rows change, each reason, 100 ids with mixed results, a job cut short, two backends on one serve, `/delete`'s new refusals.
- [ ] Implement, commit.

### Task 7: CLI, the page

**Files:** new `ui/sessions.ex` (state), `ui/reducer/sessions.ex`, `ui/projector/sessions.ex`, `ui/keymap/sessions_bindings.ex`; every place in the list of the client facts, section 1.5; `docs/keybindings.md`, `README.md`, `AGENTS.md`, the demo gallery. Tests: `ui/sessions/{reducer,keys,projector,tiers}_test.exs`.

**Interfaces:** Consumes Task 6. Actions `:open_sessions` and `{:sessions, verb}`; contexts `:sessions`, `:sessions_text`, `:sessions_confirm`.

- [ ] Reducer tests per key of spec section 3, then keys and contexts, then the drawing at 50x14, 80x24, 109, 110, 150 and 200 columns in all glyph tiers; the page over Home; the runtime's step-out.
- [ ] Implement, commit.

### Task 8: Proof

- [ ] Both full suites, static checks, PTY scripts.
- [ ] A scratch home with 300 made-up sessions in three projects: every key in a real terminal, `ncode -c` after archiving the newest, search times.
- [ ] The desktop in Ego Lite: archive, find by search, bring back.
- [ ] One independent review of both branches; fix what it finds; run the suites again.
