# Stage 7: the moving light, then Research

`ui/` = `apps/swarm_code_cli/lib/swarm_code_cli/ui/`,
`svc/` = `apps/swarm_code_daemon/lib/swarm_code/daemon/service/`.

## 8.1 The light

New pure module `ui/motion.ex`:

```elixir
# true when: reduced_motion? is false, terminal_focus == :gained, no settings, Home, overlay or
# layer covers the shell, MainView.many?(ui), and an entry is :working
def light?(ui)

def step_ms, do: 250
def tick(ui), do: if(light?(ui), do: div(ui.now, step_ms()), else: 0)
```

`ui/session_runtime.ex`:

- `clock/1`: `Motion.step_ms/0` when `Motion.light?(state.ui)`, else `@clock_ms` (1,000). One constant for
  both, or the light would jump two cells when the step is changed.
- In the `{:clock, id}` handler push to the companion only when `div(now, 1000)` changed. `commit/2`
  sends the whole UI state to it, and it is on by default.
- `schedule/1` starts no frame while one is in flight, so a slow terminal simply gets fewer steps.

`release/terminal_preferences.ex:88`: without a value in cli.json, `reduced_motion?` is true when
`SSH_CONNECTION` is set. An explicit `false` turns the motion on over SSH. Add `Over SSH the default is
on.` to the setting's description and regenerate `docs/settings.md`.

**Measure first** (stage 8 has the numbers to reach). If a frame of All runs costs more than 12 ms,
or the TUI more than 6 % of one core with three live runs, set `step_ms/0` to 500. If it still
costs more, leave the light still: the half-bright piece already says "working".

### Tests

- interval 250 ms only when `light?/1` holds; 1,000 after focus is lost, with reduced motion, in
  Settings, with one entry (`pass70_qa_clock_test` stays green);
- the companion gets at most one push a second from the clock;
- two frames a tick apart, inside the same second, differ only in bar cells.

## 8.2 Research as a frame

A deep research runs in a hidden conversation, and no column says where it was started. So it is a
fact of the **project**, shown with the runs of the conversation on screen.

### Service

New CLI-local `svc/researches.ex`:

- `facts(project_id, since)`: two reads, both with `project: true` (without it every row brings its
  sources and summary): `Research.list(project_id: id, project: true, status: ~w(queued running))` and
  `Research.list(project_id: id, project: true, status: ~w(done failed stopped), limit: 20)`, of which only
  those with a `finished_at` after `since` (this backend's start). Sort by `inserted_at`, newest first
  (`list/1` puts pinned ones first), take 5; with `Research.steps_for/1` and `Research.progress/3`.
- Per item: `id` as a **string** (`Integer.to_string/1`: wire ids and `Intent.valid_id?/1` need one),
  `title` (200 bytes), `state` (`queued running reporting done failed stopped`),
  `round`, `rounds`, `planned`, `reported`, `started_at`, `finished_at`. Never `percent`: it is
  partly a clock.

Wire: a shell delta `researches` and an optional `researches` on `ShellSnapshot`, wired exactly like
`elsewhere`: `ui/data_source/delta.ex` (five places), `dto/shell_snapshot.ex`,
`daemon/codec.ex` (130 and 464), `ui/read_model.ex` (28, 340, 408), `fake.ex:569`, new
`dto/research_fact.ex` and `dto/researches.ex`. In the service: `"researches" => ~w(shell)` in `@routes`
of `persisted_backend.ex` (7192; a kind that is not in the table never reaches the shell), the key in
the shell snapshot's body beside `"elsewhere"`, and the kind in the four lists of
`r1019_delta_routes_test.exs`.

Backend: read it in an owned, monitored task (never in the callback) when the shell watch opens, on
`{:research_runs_changed}`, and every 2 s while one is live and a client watches the shell. That event
already has a clause (`persisted_backend.ex:1740`): extend it, a second one below never runs. Send only
when it changed. One timer, cancelled with the last shell watch, as `elsewhere_timer`.

### Client

A research belongs to the project, so one started from another chat must not change the keys of a
conversation with only the assistant. `MainView.entries/1` appends `{:research, id}` entries, after the
runs of the same group in the order of 3.2, for:

- a research **you started from this conversation in this session**, always. New state field
  `own_researches: %{research_id => conversation_id}`, set when the service accepts
  `{:feature_command, :research, :start, nil, _}` while `destination` is a conversation. The id is the
  last one of the outcome's `identifiers` (`feature_request.ex:70`: run id, then id);
- every other one only when the conversation has two or more entries without it.

A research that was live in this session stays in the list after it ends. It never opens All runs by
itself (3.3). After a restart ncode no longer knows where one was started, so the second rule applies.

`time_dependent?/1` (`ui/session_runtime.ex:724`) must also be true while `read_model.researches` holds
one that is queued, running or reporting, or its light and its time stand still when no run is live.

Frame: chip `⌕ Research`, head the question, parts one per planned agent of this round (first
`reported` ended, the rest live), count `round 2 of 3`, no columns, now row
`5 of 9 agents reported`. Before the first plan: one live part, `planning`. Reporting: all ended,
`writing report`. Done: `report ready`.

Enter: `{:open_layer, {:library, :research}}`. A message with a research selected goes to the
assistant.

### Tests

- facts from fixture rows: running, reporting, finished before and after `since`, another project;
- one read per 2 s at most, none without a shell watch, the timer is gone after unwatch;
- an older service without the key still opens a session;
- the frame at 122 and 46 cells;
- only the assistant and a live research of another chat: one entry, and every key gives today's
  action; the same research started here: two entries, the chat stays on screen, the panel lists both;
- the clock keeps running while only a research is live.
