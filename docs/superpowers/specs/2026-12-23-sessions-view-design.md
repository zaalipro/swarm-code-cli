# /sessions: one page for every session

Status: proposal, 2026-12-23, waiting for the owner's approval. Nothing is built.
Written against CLI `208f1e1e` and desktop `d243360c` (which the CLI is synced to). Checked against the
code by two fresh readers; their 19 findings and 6 questions are worked in.

"Session" is the user's word; the code says `conversation`. All data in the pictures is made up.

## 1. What and why

Today `/rename`, `/fork`, `/export` and `/delete` act only on the session you are in, `/resume` only
picks one, and nothing puts an old session away without deleting it. The owner asked for `/sessions`
with "its own view where the user can rename, resume, archive or delete or export and do other
possible operations, also probably fork it".

**Goals**

1. One page that lists every session and shows what is in the selected one before you open it.
2. Every action works on any session, not only the open one, and on several at once where that makes
   sense.
3. Archive: a session leaves the lists of both apps and nothing in it is lost.

**Which sessions**: every one, the empty ones and those of scheduled tasks (marked `scheduled`) included.
Only the hidden sessions of a deep research stay out. Sessions without a project show `No project`.

**Not goals**: moving a session to another project, a shell command such as `ncode sessions`, a
`/archive` command, tags or folders, opening another project's session in this terminal.

**It would be a failure if** a key deleted or stopped something without asking, an archived session
were deleted by the automatic clean-up, the page moved you to another session without being told to,
or a letter typed into a text field ran an action.

## 2. What you see

118 columns:

```
 Sessions    This project 42    Archived 7    All projects 113              / search titles and your messages
 ────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
  Pinned                                                            │ Fix login bug
    Checkout rewrite                       ● working   3 runs   now │ shop · started 12 Dec, last used 2 h ago
                                                                    │ 5 runs · 48 messages · 212k tokens · $0.84
  Recent                                                            │
▌   Fix login bug                          open        5 runs   2 h │ You     12 Dec 14:02
  ✓ Nightly import fails on Sundays                     1 run   5 h │ The token expires after ten minutes, find out
  ✓ New session                                        0 runs   1 d │ why and fix it.
    Compare three queue libraries          ! waiting   2 runs   1 d │
    Fork: Fix login bug                                0 runs   3 d │ ncode   12 Dec 14:09
    Speed up the product list              unread      4 runs   6 d │ The refresh call used the old clock. I changed
                                                                    │ it and added a test.
                                                                    │
                                                                    │ You     2 h ago
                                                                    │ Now do the same for the admin login.
 ────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
 2 marked   Enter open · a archive · e export · d delete · Space mark · Esc clear marks
 ncode 1.2.0 · shop · Ask                                                         Archived “Old import notes”.
```

- **Under 110 columns** there is no preview; the list takes the whole width. Under 70 columns the runs
  column goes too, then the state words become their glyph.
- **All projects** has a project column after the title.
- **The selected row** has a fill and the thick left edge, so it is clear without colour.
- **State word**, one per row, the first that applies: `! waiting`, `● working`, `open` (this terminal
  shows it), `in use` (another connected terminal on the same `ncode serve` holds it), `unread`,
  `scheduled`.
- **The preview** ends with the newest messages, so the last thing said is always visible.
- **Empty lists** say what to do: "No archived sessions. Press a on a session to put it away.",
  "Nothing matches “…”. Esc clears the search."

## 3. Keys

| Key | Does |
|---|---|
| `↑` `↓` `PgUp` `PgDn` `Home` `End`, wheel | Move |
| `Tab` / `Shift-Tab` | Next / previous tab: This project, Archived, All projects |
| `/` | Search the titles and your messages of this tab; `↑` `↓` still move, Enter goes to the list |
| `Enter` | Open the session. One of another project: copy the command that opens it there |
| `r` | Rename in the row. Enter saves, Esc cancels |
| `a` | Archive; in the Archived tab, bring back |
| `f` | Fork: copy the messages into a new session and select it. You stay on the page |
| `e` | Export as Markdown to Downloads |
| `p` | Pin or unpin |
| `d` | Delete, after a question |
| `n` | New session, and open it |
| `y` | Copy the command that resumes it |
| `Space` | Mark or unmark, and move down |
| `A` | Mark every row of the tab that is loaded, at most 100, or clear the marks |
| `Esc` | One step back: the search, then the marks, then the page |
| `q` | Close the page |
| `F1` `?` / `Ctrl-/` | Help / the keys window |

- With marks, `a`, `e`, `p` and `d` act on the marked rows; `Enter`, `r`, `f` and `y` on the selected one.
- Letters are actions only while no text field is open.
- At most 100 rows can be marked; the notice says so at the limit.
- `Ctrl-C` clears the text field, else closes the page. `F2` opens Settings over the page, `Ctrl-P` the
  palette, `Ctrl-L` repaints. `Ctrl-N` closes the page and opens what waits in the shown session, as over
  Settings; with nothing waiting there it selects the first row marked `! waiting`.
- Opens with `/sessions` and with a Ctrl-P row, "Sessions: rename, archive, delete…". `/resume` stays
  the quick picker. From Home, Esc returns to Home.

## 4. What each action promises

- **Open.** As `/resume` does it. Your unsent draft in the session you leave is kept. A session another
  terminal holds is refused with the service's own sentence and the page stays.
- **Rename.** 1 to 120 characters, one line. Renaming and pinning do not make a session look newly used.
- **Archive.**
  - It leaves This project, All projects, Home, `/resume`, Ctrl-P and the desktop's lists, the one under
    its scheduled task included. `ncode -c` and every other "open the newest" skip it.
  - Searching finds it: `/search` and the desktop's search still list it, marked "archived".
  - It stays in the usage numbers, and `--resume ID` opens it.
  - **Starting work in it brings it back** (a message, a swarm, a workflow, a resumed run). Only opening
    or renaming it does not.
  - Refused while it has work that is running, paused or waiting for you, or has queued messages. The same
    in both apps. Another terminal showing it does not matter: nothing there is stopped.
  - The automatic clean-up ("delete sessions older than …") never deletes an archived session. Picking it
    by hand in Settings → Storage → Clean up still can. Pruning old agent details applies to it as to any
    other session.
  - The pin is remembered: a pinned session comes back pinned.
  - Archiving the session you are in is fine. You stay in it.
- **Fork.** Copies the messages, not the runs, as `/fork`. It works while the session is working. A fork
  of an archived session is not archived.
- **Export.** One Markdown file per session, as `/export` without a file name: Downloads, else the
  project folder. The notice gives the path. Attached to `ncode serve`, the file is on the serve's
  machine and the notice says "on the ncode serve machine".
- **Delete.**
  - The question names the session: `Delete “Fix login bug”?` / `5 runs, 48 messages and the saved
    versions of files are removed. This cannot be undone.` Cancel has the focus; `y` or Tab-Enter deletes.
    When agent branches are not merged it adds `2 agent branches that were never merged stay in the
    project, but ncode stops listing them.` The question opens at once; the delete button works when the
    numbers are there, or when reading them failed and the question says so. For several: `Delete 4
    sessions?` without numbers.
  - Refused for the same reasons as archive, and while a `!cmd` runs there or another ncode session holds
    it: "Another ncode session has it open or is still finishing work there."
  - Deleting the open session (`d` on its row, no marks) closes the page, and ncode opens your next one, as
    `/delete` is meant to. In a marked set the open session is left out, and the notice says so.
  - `/delete` typed in the chat gets the same refusals. Today it silently stops a running `!cmd` and drops
    queued messages.
- **Several at once.** Each row is done or refused on its own. The notice counts both: `Archived 3. 1 was
  skipped: it is working.` Refused rows stay marked.

## 5. Approaches considered

**The page**

| | For | Against |
|---|---|---|
| **A. Full page built from Home's parts (chosen)** | Room for the preview; single letters as actions; list, preview, search and refresh code exists | A new page touches about 20 places (section 7) |
| B. More keys in the `/resume` picker | Smallest change | Letters type into its search, so every action needs a Ctrl chord; no preview; no marks |
| C. Grow Settings → Storage → Clean up | It already lists and marks sessions | Hidden, measures the whole database, meant for freeing space |

**Archive** (the owner chose A on 2026-12-23)

| | For | Against |
|---|---|---|
| **A. A column in the shared database** | The same in both apps | Both apps must be updated together (section 8) |
| B. A file next to the CLI's settings | No migration | The desktop still lists archived sessions |

## 6. Desktop part (first)

Everything here is desktop code; the domain files reach the CLI through the provenance sync.

1. **Migration** `<14 digits above 20261222000000>_conversation_archived_at.exs`:
   `alter table(:conversations) do add :archived_at, :utc_datetime_usec end` and a partial index
   `conversations_archived_at_index ON conversations (archived_at) WHERE archived_at IS NOT NULL`. No row
   is changed.
2. **`Conversation`**: the field. It is not in the `cast` list; only the functions below write it.
3. **`Conversations`**, new, by id and never from a held struct:
   - `arrange(id, changes) :: {:ok, conv} | {:error, :not_found | changeset}` for `title`, `pinned_at` and
     `archived_at`: validates the title through the changeset, writes with `update_all`, leaves
     `updated_at` alone, then broadcasts `{:conversation_updated, fresh}` and `Projects.broadcast_list/0`.
     `rename/2` and `toggle_pin/1` use it, so they stop moving a session to the top in both apps.
   - `set_pinned(id, boolean)` and `set_archived(id, boolean)`, the latter `{:error, :running | :queued |
     :not_found}`: `:running` when a run of it is `running`, `paused` or `waiting_user`, `:queued` when its
     `queued` column is not empty. Both checks are part of the same UPDATE.
   - `archived(opts)`: newest archived first, keyset, at most 50; `archived_count/0`.
4. **Coming back.** Two places clear `archived_at` when it is set, and no other write does:
   `insert_run_row/1` (every new run row goes through it), in the same transaction, and
   `Workflows.do_resume/3` (shared by resume, `retry_failed/1` and the resume of parked runs), after the run
   was claimed as running. When a row changed, the caller sends `{:conversation_updated, fresh}` and
   `Projects.broadcast_list/0` after the commit; `insert_run_row/1` itself stays silent.
5. **Filters.** `is_nil(c.archived_at)` joins the `research_id` filter in `list_for_project`,
   `list_visible`, `latest_run_rows_visible`, `list_recent`, `latest_for_project`, `list_without_project`,
   `list_pinned`, `unresolved_interruptions`, and in both queries of `sidebar/2` (rows and totals), there
   with `or c.id == ^current`. The rows under a scheduled task (`Scheduled.Sidebar`) leave archived sessions
   out; the task's run counts and its page keep them. `title_matches`, `rows_by_ids` and `search` keep
   archived rows and carry the field. Usage, run lists and project deletion do not change.
6. **`fork/2`**: the title is cut to 120 characters; today a title over 114 makes the fork fail.
7. **Storage**: `sessions/1` gains `archived?`; `resolve_sessions/3` skips an archived session with the
   reason `:archived` unless its id was picked explicitly. The plan carries the picked ids, and
   `delete_sessions/2`, which checks again when it runs, reads `archived_at` afresh and skips an archived
   session that is not among them.
8. **Sidebar**:
   - Archive / Unarchive in the row's `⋯` menu and in the open session's header menu, of the shape of Pin.
     Refusals, as a flash: "Stop the running work first, then archive this session." and "Send or remove its
     queued messages first, then archive this session."
   - Archiving the open session goes to `/`, as deleting does; in the split it closes the split.
   - An **Archived** section at the end of the sidebar with its count: closed by default, absent when the
     count is 0, its 50 newest rows loaded when it is opened, then "Show more".
   - Archived search hits carry the word "archived".
   - `archived_at` joins `@sidebar_row_fields`, `@nav_fields` and the workspace's `@synced_fields`; the two
     events join `EventNames.frame/0`; the count is not a query inside `sidebar/2` (a test allows it four).
   - New styles, if any, go to `pass87.css`; `app.css` has no room.

## 7. CLI part

**First, a bug that is in ncode today.** After `/fork`, `/delete` and `/resume <words>` the service moves to
the other session and the screen does not follow: it keeps showing the old one, even a deleted one, and
every message is refused with "Not sent: it is not allowed right now" until you pick a session with
`/resume`. (Seen in a real terminal with `/fork` and `/delete`; `/resume <words>` answers the same way in the
code.) The client ignores the answer: `show_feedback/4` has no clause for `:navigate` to `:conversations`.
Fix: an accepted answer with that feedback and an identifier calls `navigate_conversation/2`, as opening a
session does. Tested from the chat and from Home, through the real service.

**Service.** Three operations under the existing `home` capability, in the global scope (the
conversation scope admits only the shown session). Wire names start with `conversations.`, because
`session.open` already means an `ncode serve` session.

| Operation | Kind | Parameters | Answer |
|---|---|---|---|
| `conversations.page` | read, job `:conversations_page`, replaces | `tab` `project\|archived\|all`, `query` nil or 1..200 bytes, `cursor` nil or text, `page_size` 1..200, `byte_limit` | `conversations_page`: `tab`, `counts` (project, archived, all), `items`, `next_cursor`, `current_id` |
| `conversations.preview` | read, job `:conversations_preview`, replaces | `conversation_id`, `byte_limit` | `conversation_preview`: id, title, project, dates, runs, messages, tokens, cost (nil when unknown), unmerged branches, the last 12 messages at 2,000 bytes each |
| `conversations.act` | durable command, job, never replaced | `action` `rename\|pin\|unpin\|archive\|unarchive\|fork\|export\|delete`, `ids` 1..100, `title` only for rename | outcome with result kind `:conversations`: `done`, `refused` `[{id, reason}]`, `path`; the fork's id in `identifiers` |

- **Row**: id, title, project_id, project, root_path, created_at, updated_at, archived_at, pinned,
  scheduled, runs, live, waiting, unread, current, held, last_prompt. `held` is a `Claim.holder` other than
  this backend for which `Sessions.idle_holder?/2` is false. Rows and counts are every conversation whose
  `research_id` is nil.
- **Too big an answer**: rows are dropped from the end until it fits, and `next_cursor` is the last row
  kept (as `fit_home/2` drops; `fit/3` refuses the whole answer).
- **Order**: Archived by `archived_at`, the others pinned first, then by `updated_at`, all newest first.
  The cursor holds the sort values and the id of the last row, not only an id, because an archived or
  deleted cursor row must not break the next page.
- **`act`**: `rename` and `fork` take one id. Rows are done one after the other, each safe to repeat.
  Reasons: `running`, `queued`, `held`, `open`, `gone`, `failed`. Its deadline is 30 s plus 5 s for each id,
  at most 600 s. A job cut short answers "outcome unknown", and the page asks for the list again.
  - `archive` relies on `set_archived/2` alone. What starts a moment later brings the session back.
  - `delete` checks the run states, `LiveRuns.chains`, the queue (stored, journaled, and held by this
    backend) and this backend's `!cmd`. What only the backend's own state knows is read before the job
    starts. On a serve the job then takes the claim itself (`Claim.take`), so no terminal can open the
    session meanwhile, and lets it go when the row is gone; `:busy` is `held`. The shown session is refused
    (`open`). `finish` calls `forget_deleted/2` for every deleted id.
  - `/delete` of the shown session goes through the same checks.
- **Refresh**: `act` arms `home_stale`, and so does `{:projects_changed}`, so a second terminal on the same
  serve follows. The page asks again when the revision moves, as Home does.
- **Export**: `export_target`, `export_name` and `unique` move from the dispatcher to
  `Service.ConversationExport`, used by both. (The dispatcher is a frozen file: repin.)
- **Archived is skipped** in: `SessionSelection` `:latest` and `Serve.Sessions.conversation_page/2` (the same
  rule in both, or attached and standalone would open different sessions), `Settings.Headless` latest,
  `PersistedProjection.conversations/3` and `conversation_search/3`, `HomeOverview.own_conversations/1`, and
  the replacement after `/delete` (dispatcher and `claimable/4`). `/search`, `/resume <words>` and prompt
  history keep them.
- **An older `ncode serve`** does not know the operations and closes the connection. This is the accepted
  rule: update the terminal and the serve together.
- **A title** is at most 120 characters and 480 bytes everywhere: the core parser of `/rename` (256 bytes
  today; frozen file, repin), the dispatcher (200 characters today, which the database then refuses),
  `act`, the new row and the text field.
- **Settings → Storage** rebuilds each session map by hand (`session_fields/1`, `sessions_from/1`, the
  `storage_session` record, the fake, `@plan_keys`): all carry `archived` and the picked ids, or the synced
  `resolve_sessions/3` fails on the missing key. The clean-up page shows `archived` and words the skip.

**Client.**

- `state.sessions`, a `%UI.Sessions{}`: tab, one row list per tab (at most 1,000; older ones by search),
  selected id, marks, mode (`:browse | {:search, buffer} | {:rename, id, buffer} | {:confirm, confirm}`),
  the requests in flight, the preview by id, the revision. Rows never go into `state.conversations`,
  which feeds Ctrl-P, `/resume` and Home.
- `UI.Reducer.Sessions`, `UI.Projector.Sessions`, `UI.Keymap.SessionsBindings`. The page ranks after Settings
  and before Home in every place that writes this order: `project_frame/1`, `State.surface/1`,
  `Context.of/1`, `Keymap.editor_context/1` (the page's own field, or none), the wheel (keymap and the
  reducer's Home clause) and `State.current_draft_key/1`. Otherwise a paste lands in Home's hidden draft.
- Reused: `Home.Canvas`, the wrapping and clipping of `Projector.Settings.Text`, `Settings.Buffer` for both
  text fields, the look of `Settings.Confirm`, `Home.CopyCommand`, `Orbits.bead`, `Status.project`, whose
  row shows the notices.
- Two key contexts, `:sessions` (letters act) and `:sessions_text` (letters type), and a third for the
  question, `:sessions_confirm`.
- The selection follows the id. After archive or delete it goes to the next row.
- One `conversations.page` request at a time; a next page or a refresh asked meanwhile waits. The next page
  is asked for ten rows before the end. A refresh reads from the top until it has covered the rows already
  loaded, then replaces the tab's list in one step.
- The preview is asked for 150 ms after the selection rests, one at a time, and at once when `d` needs its
  numbers, at every width.
- The page closes when the shown session changes, for whatever reason.
- A page that cannot be drawn closes instead of the app (`over_chat?`, `step_out`, `in_front`). Home gets
  the same protection, which it lacks today.
- The fake source, the demo gallery, `docs/keybindings.md` and the README learn the page. The plain
  presenter answers `/sessions` as it answers `/home`.

## 8. Order and release

1. Desktop: section 6, its tests, `mix precommit`, a changelog entry "pass 91" and the 1.2.0 stamp
   (`mix.exs`, the two `clientInfo` literals, their tests) before the commit the CLI pins. Merged to desktop
   `main`.
2. CLI: re-pin to that commit (sync, schema contract with 62 migrations, manifest, pinned counts), the
   CLI's own 1.2.0 stamp, then section 7. The migration joins `forward_compatible`, so the CLI may run it itself after its verified
   backup.
3. Both installed together, the CLI re-pin on `main` first (the desktop's lockstep check reads it).

- **An older CLI refuses the upgraded database** ("upgraded by a newer ncode app", exit 3) until it is
  updated. **An older desktop runs on** and shows archived sessions as normal ones.
- The first start of the new build on a database upgrades it. Until the owner says install, the new build
  runs only in a scratch home.
- **Version 1.2.0 for both.** That refusal prints only a version, and "1.1.0" already names two different
  databases.
- Merge, push, install and the public download are the owner's word each time.

## 9. How we know it works

- **Desktop**: archive and bring back keep `updated_at` and the pin; each filter of section 6; a run of
  every kind, a resumed workflow and "run its failed steps again" bring a session back, and open windows
  see it; archive loses the race against a starting run; both refusals;
  the clean-up skips archived; the sidebar's query count is unchanged; a fork of a 120-character title.
- **Service**: paging while rows are archived, deleted and touched; each refusal reason; a bulk of 100 with
  mixed results; a cut-short job; two backends on one serve, one opening a session while the other deletes
  it; the same `:latest` standalone and attached; a clean-up plan with archived sessions; no query inside
  the callback.
- **Client**: every key in every context; letters type in the search and the rename; a paste never reaches
  Home; Esc one step at a time; `/fork`, `/delete` and `/resume <words>` land on the new session and the
  next message is accepted; nothing leaks into `/resume`; 50×14 to 200×60 in all three glyph tiers;
  a 120-character title with wide characters; a drawing error closes the page only.
- **By hand**, in a scratch home with the fake model: 300 made-up sessions in three projects, every key,
  `ncode -c` after archiving the newest, and the desktop in Ego Lite: archive, find by search, bring back.
- Both full suites, the static checks and the PTY scripts.

## 10. My calls, for you to check

The owner decided the actions and that archive counts in both apps. These are mine:

1. Starting work brings an archived session back; opening it does not.
2. The automatic clean-up never deletes archived sessions.
3. Archive and delete refuse while work is running, paused or queued.
4. The Archived tab shows this project only; All projects leaves archived ones out.
5. Extras: pin, new session, copy command, marks. Scheduled tasks' sessions and empty ones are listed too.
6. Renaming and pinning no longer move a session to the top, in both apps.
7. Version 1.2.0 for both apps.

**Assumptions.** Verified in the code: neither app has archive today; what the four commands do and
refuse; which queries filter; what older versions do with a newer database. Guessed: searching all
messages of all projects is fast enough as a background job (never timed on a large database; the plan
starts with that measurement, and if it is slow All projects searches titles only).
