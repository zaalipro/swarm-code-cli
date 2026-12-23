# Code survey: daemon_facts (read-only, at commit 46b009d5)

`ui/` = apps/swarm_code_cli/lib/swarm_code_cli/ui/, `svc/` = apps/swarm_code_daemon/lib/swarm_code/daemon/service/. Notes, not decisions: where this differs from the numbered files, those win.

## a) DTO fields, limits, encode/decode places, how an optional field is added
RunSummary: id, conversation_id :id; parent_run_id, continues_run_id optional id; kind enum chat/goal/swarm/workflow/research/consensus/ultra; title :text (service cuts to 256 bytes); state (12 values); revision, seen_revision, created_sequence; allowed_actions; progress (always nil); tokens_in/out, agents_total, agents_running, needs, changes, reported, total :count; cost_usd; model, provider_name 200; started_at, finished_at, retry_at; consensus, chained boolean; error 200; stop_reason, error_kind, stop_label 64; needs_you list; phases list; phase 120; goal_iteration(s), goal_status 32; round, rounds; verdict 400; retry_detail 200; plan list max 30.

AgentSummary: name, title, step, model, provider_name, changes_stat, error 200; role; progress; tokens; parent_id, depth; panel_state; now 80; lane, lane_at, lane_now; finding 160; finding_refs; files_changed; elapsed_ms; turn, max_turns; summary 80; summary_rev; last_words 160; times, state, stop facts, revision.

Phase: name 120, state done/running/waiting/paused/failed/queued, agent_count, live, done. PlanItem: text 200, status pending/in_progress/done. AgentDetail: dto/agent_detail.ex:19-60. A plain {:list, t} holds at most 200.

Encoders in persisted_backend.ex: summary/2 (7072) + panel_run/6 (6996) + chain_facts/1 (7106); agent_summary/4 (5507) + PanelFacts.agent/3. LiveBackend has its own copies.

New optional field, all needed: (1) encoder; (2) DTO wire_defaults, fields AND defaults (validate/1 checks map_size); (3) @optional_wire_keys in codec.ex (each key must be in wire_defaults, Keyword.fetch!); (4) relations?/1 only for cross-field rules; (5) fake/script.ex; (6) tests. `chained` did 1-4 and is sent only when set; `summary` is always sent, nil allowed.
refs: ui/data_source/dto/run_summary.ex:3-161, ui/data_source/dto/agent_summary.ex:3-156, ui/data_source/dto/phase.ex:7-16, ui/data_source/dto/plan_item.ex:6-8, ui/data_source/dto/schema.ex:20-30, ui/data_source/dto/schema.ex:267-295, ui/data_source/daemon/codec.ex:30-267, ui/data_source/daemon/codec.ex:899-931, svc/persisted_backend.ex:5507-5548, svc/persisted_backend.ex:6996-7112

## b) Snapshot and delta path, rate, coalescing, limits, above 32 agents, cost of 64 integers
Snapshot: snapshot/5 (7419) sends runs, `Enum.flat_map(runs, & &1.agents) |> Enum.take(limit)`, transcript, changes, verdicts. The client asks page_size 200, byte_limit 1,048,576; a body over the limit is retried with 2,048-byte items, then capacity_exceeded.

Deltas: RunServer flushes every 100 ms (@flush_ms). Any run/node event arms one refresh after 20 ms (arm_refresh). publish_changes/2 sends, per changed run, run_update + activity_upsert, and agent_update only for agents whose body differs.

Coalescing: a queued delta with the same kind and entity_id is replaced. Queue: 128 deltas or 1 MiB; one delta over 131,072 bytes overflows and forces a resync. 8 deltas ride ahead of the ack; a delta over 32,768 bytes goes alone. Connection: 16 frames / 524,288 bytes in flight.

32 agents: no such cap found in the service, DTOs or read model. Real caps: agents/2 reads the newest 200 agent nodes of ALL projected runs together; the client table holds 512, else snapshot_required.

64 values per agent (calculated): JSON digit array about 138 bytes and 65 JSON entries; base-36 string at most 75 bytes and 1 entry; `calls_at` adds 25 bytes. For 200 agents: about 33 KB and 13,000 of the 65,536 allowed entries, against about 20 KB and 400 entries. Cheapest: one base-36 string, one char per slot, clamped at `z` (35), leading zeros trimmed, right-aligned to `calls_at`, both keys absent when empty.
refs: svc/persisted_backend.ex:7412-7528, svc/persisted_backend.ex:6745-6815, svc/persisted_backend.ex:7267-7390, svc/persisted_backend.ex:4657-4662, svc/connection.ex:150-160, svc/persisted_projection.ex:283-291, ui/reducer/watch.ex:13-20, ui/read_model.ex:193-195, apps/swarm_code_core/lib/swarm_code/protocol/json_limits.ex:13-20, apps/swarm_code_daemon/lib/swarm_code/domain/engine/run_server.ex:31

## c) How AgentSummary.lane is computed; the change to add calls
PanelFacts.agent/3 calls lane(ops, lane_at, @cells, @cell_ms): 12 cells of 5,000 ms. anchor/1 rounds the newest op event up to a 5 s boundary (lane_at). A cell is the kind that overlaps it longest: think = llm, compact; write = @writes; idle = spawn_agent, wait_for_message; wait_you; tools = the rest. The lane is [] when the state is done/failed/stopped/queued or no op has a time. Clients roll it forward with DataSource.Lane.window/3.

Ops come from the database: PersistedProjection.panel_ops/2, live runs only, newest 64 ops per agent (llm included) plus open ones, limit 4,000. The backend keeps them in state.inputs.panel.ops until the next reload. So panel_ops cannot serve `calls`: ended runs are not read and 64 ops can be less than 320 s.

Use a new grouped query (plan step 1). It searches nodes_run_id_index (run_id=?) with a temp b-tree for GROUP BY; I checked this plan and strftime on ISO text with `Z` in an in-memory SQLite. 5,000 op rows with 4 KB results took about 7 ms there; the real database was not measured. It runs inside the backend process on each full reload, so cache ended runs.

Count by started_at: each call counts once and never moves (the mockup's strip() counts start times too). A tool call is kind "op" with op_type not llm and not compact; spawn_agent, wait_for_message and ask_user count. For the run, sum all agents' slots: 5 s epoch slots align, and lead and assistant ops are included.
refs: svc/panel_facts.ex:16-35, svc/panel_facts.ex:48-82, svc/panel_facts.ex:443-520, svc/persisted_projection.ex:354-407, svc/persisted_backend.ex:6206-6227, svc/persisted_backend.ex:6973-6993, ui/data_source/lane.ex:14-40, apps/swarm_code_daemon/priv/domain_repo/migrations/20260820000001_create_swarm_code_schema.exs:136, apps/swarm_code_daemon/lib/swarm_code/domain/engine/agent_server.ex:756, apps/swarm_code_daemon/lib/swarm_code/domain/engine/agent_server.ex:969

## d) What is on the wire today, and the smallest honest additions
- Request text: partly. title = label || prompt, 256 bytes; swarm and goal runs have a 2-4 word label, so title is not the request. Add `request`, 512 bytes, from row.prompt (already selected).
- Started/ended: yes, runs and agents.
- Plan steps and states: yes, run.plan (lead or root agent's newest update_plan). Current step = first :in_progress item; no field needed.
- turn/max_turns: yes, only when max_turns > 0.
- Last message said: no. finding only after done, last_words only for a turn-limit stop, summary is AI text. Finished llm items carry the spoken text, but only inside the newest 200 records. Add `said` (200 bytes).
- Paths written: yes, Change rows (agent_id, path), newest 200 of the conversation; agent.detail files_changed gives one agent's list.
- Changed files: files_changed counts checkpoints; changes_stat is "" for an isolated agent that changed nothing, nil when not isolated, running, failed or stopped.
- "[No file changes.]": report_with_note/5 in run_server.ex, reached only for agents with a branch and workspace_path that ended ok or turn_budget; `structured?` agents get changes_stat without the note. panel_facts without_engine_notes/1 strips it for `finding`; the client's Turns.worker_report/2 strips it and draws "no file changes". Transcript text keeps it.
- Agent error: yes, 200 (agent_error 400 in detail).
- Run error: yes, 200, but only the root's error, or the first failed agent's when the run failed or was interrupted.
- Tool now: yes, `step` = newest open op's title (200 bytes, has the argument); `now` is an 80-byte sentence.
refs: svc/persisted_backend.ex:6249, svc/persisted_backend.ex:7081, apps/swarm_code_daemon/lib/swarm_code/domain/engine.ex:1074, svc/persisted_projection.ex:600-638, svc/persisted_backend.ex:5512-5545, svc/persisted_backend.ex:5598-5610, apps/swarm_code_daemon/lib/swarm_code/domain/engine/operation.ex:493-503, apps/swarm_code_daemon/lib/swarm_code/domain/engine/run_server.ex:4461-4467, apps/swarm_code_daemon/lib/swarm_code/domain/engine/run_server.ex:4533-4570, apps/swarm_code_daemon/lib/swarm_code/domain/engine/run_server.ex:4641-4657, svc/panel_facts.ex:602-617, ui/projector/workspace/turns.ex:1558-1587, ui/data_source/dto/change.ex:15-32

## e) phase_state code, the change for failed phases and all-failed runs, readers
Code today:
```
defp phase_state(_i, nil, "done"), do: "done"
defp phase_state(_i, nil, _), do: "queued"
defp phase_state(i, index, "done") when i <= index, do: "done"
defp phase_state(i, index, _) when i < index, do: "done"
defp phase_state(i, i, "waiting_user"), do: "waiting"
defp phase_state(i, i, "paused"), do: "paused"
defp phase_state(i, i, status) when status in ["failed", "interrupted", "stopped"], do: "failed"
defp phase_state(i, i, _), do: "running"
defp phase_state(_, _, _), do: "queued"
```
It never looks at the agents. Change only the "state" line of phases/3:
```
"state" => i |> phase_state(index, run_status) |> agents_state(mine),

defp agents_state("done", [_ | _] = mine),
  do: if(Enum.all?(mine, &(&1.status == "failed")), do: "failed", else: "done")
defp agents_state(state, _mine), do: state
```
Only "done" is overridden, so a running phase may still start more agents. Phase already allows :failed, so no DTO change.

Run: keep `state` as it is. It drives allowed_actions (`retry` only when failed or stopped), the schema's :retry relation and, not checked line by line, the one-shot's exit. Add `all_failed: :boolean`, sent only when true: every projected agent except row.root_node_id is "failed" and there is at least one. Let the client use it for kind :workflow; a swarm's lead can finish the work itself. The shared error is on each agent's `error`; run.error stays nil while the run is done.

Readers of phase state today: only projector/panel/shapes.ex: pipeline/2, live_phase/3, phases_foot/2, through its own phase_state/1, where :paused falls through to :queued.
refs: svc/panel_facts.ex:872-905, svc/persisted_backend.ex:7032, svc/persisted_backend.ex:7962-7965, ui/data_source/dto/schema.ex:104-125, ui/projector/panel/shapes.ex:260-329, ui/projector/panel/shapes.ex:592-610

## f) Deep research: process, what it records, whether it can be a frame
SwarmCode.Domain.Research.Server boots a research, creates a hidden conversation (Conversations.create_for_research/2), writes a run of kind "research" there and calls Engine.start_run; Research.Program runs the rounds.

Persisted: `researches` row: step (current round), steps_total, fanout, status, conversation_id (the hidden one), project_id, run_id, sources (written only at the end). `research_steps` row per round: tasks (planned), notes (one per worker that reported), status. PubSub topic "research": {:research_step, step}, {:research_updated, row}; status changes also send {:research_runs_changed} on "ui". The backend handles only the last one: a reload of its own conversation plus home_stale. It does not subscribe to "research".

So a research CANNOT appear as a run of the conversation it was started from. The runs query filters on the shown conversation, and no column records the starting conversation; the CLI start (feature command research/start) binds only project_id. /deep_research only attaches a finished one.

The frame's fact already exists: Research.progress(row, steps) returns %{round, rounds, planned, reported, percent, phase, alive}. Honest words are "round 2 of 3, 5 of 9 agents reported": reported and planned are notes and tasks, not sources. A live source count is not stored; it would have to be summed from notes["sources"].

Smallest way: a separate project-level fact, not a RunSummary: Research.list(project_id: id, status: "running") + steps_for/1 + progress/3 in an owned task. Linking it to the starting conversation could only be session memory. I would leave research out of the first version.
refs: apps/swarm_code_daemon/lib/swarm_code/domain/research/server.ex:86-196, apps/swarm_code_daemon/lib/swarm_code/domain/research/server.ex:456-464, apps/swarm_code_daemon/lib/swarm_code/domain/research/program.ex:89-148, apps/swarm_code_daemon/lib/swarm_code/domain/research/research.ex:18-57, apps/swarm_code_daemon/lib/swarm_code/domain/research/events.ex:28-39, apps/swarm_code_daemon/lib/swarm_code/domain/research.ex:182-229, svc/feature_request.ex:155-158, svc/persisted_backend.ex:1740-1742, svc/persisted_backend.ex:936-957

## g) Which files are synced, frozen or CLI-local
Read from provenance/sync-rules.json (pin d243360c, newer than AGENTS.md says) and extracted-files.json (314 entries).

Mapped (synced, do not edit): everything under apps/swarm_code_daemon/lib/swarm_code/domain/** that has a ledger entry (conversations/node.ex, run.ex, engine/run_server.ex, engine/operation.ex, research/**, workflows/**), and priv/domain_repo/migrations.

Frozen copies (editing needs `mix swarm_code.provenance.repin <path>`): daemon/service/command_dispatcher.ex, daemon/runtime/run.ex, swarm_code_core/lib/swarm_code/commands.ex, commands/files.ex, providers/provider.ex, and tools/{atomic_file,edit_file,grep,list_dir,path,read_file,run_command,tool,write_file}.ex.

CLI-local (no ledger entry, safe): daemon/service/panel_facts.ex, persisted_projection.ex, persisted_backend.ex, agent_status.ex, agent_detail.ex, live_backend.ex, elsewhere.ex, connection.ex, all other daemon/service files except command_dispatcher.ex, daemon/serve/*, and every file under apps/swarm_code_cli/lib (DTOs, codec, read_model, fake, projector). In swarm_code_core/lib only commands.ex is in the ledger.

All additions in this area fit in: persisted_projection.ex, panel_facts.ex, persisted_backend.ex, dto/run_summary.ex, dto/agent_summary.ex, daemon/codec.ex, fake/script.ex. No domain change and no migration.

The /logs command is different: slash commands are listed in core commands.ex, a frozen file, so adding one there needs a repin. Whether a client-only command can avoid that file: not checked.
refs: provenance/sync-rules.json:1, provenance/extracted-files.json:1, apps/swarm_code_core/lib/swarm_code/commands.ex:35

## h) Author run and workflow run: relation and grouping
/create-workflow starts a chat turn: Engine.start_chat_turn(conv, "/create-workflow " <> prompt, …, command: :create_workflow). Its row is kind "chat", prompt is that text, no label, so on the wire kind :chat and title "/create-workflow <request>" (256 bytes). Its root agent is named "Workflow author" (Run.persona, prompt prefix rule).

The workflow_run tool passes launched_by_run_id: ctx[:run_id], so the workflow run arrives with parent_run_id == author run id. Its title is "/<name or adhoc> <args>", not the user's request.

If it ends done with auto_continue (tool argument `continue`, default true) and no chat run is live, a third run starts: kind :chat, parent_run_id = workflow id, title "[workflow <name> finished]\n…", no user message stored.

So the client can group today without a new field:
- author run = kind :chat and String.starts_with?(title, "/create-workflow") (the engine's own rule);
- workflow entry = author + every :workflow run whose parent_run_id is that author; the request is the author's title without the prefix;
- an author without a workflow run yet = the entry "being written";
- a workflow with parent_run_id nil is its own entry (started by the user);
- a workflow whose parent is an ordinary chat run is its own entry, the chat stays in Assistant;
- the continuation chat belongs to Assistant.

start_swarm links swarms the same way (launched_by_run_id). Compaction runs arrive as kind :chat and also belong to Assistant. Nothing sends kind :ultra: presentation_kind/1 returns goal, consensus, chat or the row's kind.
refs: svc/command_dispatcher.ex:406-419, apps/swarm_code_daemon/lib/swarm_code/domain/conversations/run.ex:164-167, apps/swarm_code_daemon/lib/swarm_code/domain/tools/workflow_tools.ex:361-371, apps/swarm_code_daemon/lib/swarm_code/domain/workflows.ex:785, apps/swarm_code_daemon/lib/swarm_code/domain/workflows.ex:875-895, apps/swarm_code_daemon/lib/swarm_code/domain/engine/run_server.ex:6157-6177, svc/persisted_backend.ex:6019-6022, apps/swarm_code_daemon/lib/swarm_code/domain/tools/start_swarm.ex:127

## i) ncode serve and the protocol/body version
Same facts: Serve.Sessions runs the same PersistedBackend, and attached clients decode with the same Codec and DTOs. The unsaved LiveBackend is separate: one chat agent, lane [], no op timings; it can omit the new keys.

Body version is 1, fixed in ServiceHandshake (hello/0 and both checks). Attach.live/2 compares only the manifest's body_version; the app version is used for words only. There is no per-field negotiation.

Decoding is closed: Schema.decode needs map_size(map) == length(schema) after defaults are filled, and Codec.exact_wire_shape? needs the same keys. So:
- new client, old serve: works only if the key is in wire_defaults and in @optional_wire_keys;
- old client, new serve: one unknown key makes the whole workspace snapshot or delta invalid ("watch_ready rejected"), and by the codec's own comment a rejected snapshot closes the session.

Earlier additions (`turn`, `summary`, `chained`) kept body_version 1; `chained` is sent only when set, which limits but does not remove the second case. An old client meets a new serve only when the two installs differ. AGENTS.md says `ncode update` refuses while a serve runs; I did not re-read that code. Raising the body version makes every mixed pair refuse with serve_version_mismatch; the literal is in service_handshake.ex lines 89, 97, 107 and 136, and test support expects 1.

Recommendation: keep body_version 1, follow the optional-key rule, omit empty values. A delta's `revision` must equal its body's revision, so never derive a separate one.
refs: apps/swarm_code_daemon/lib/swarm_code/daemon/serve/sessions.ex:9, apps/swarm_code_core/lib/swarm_code/protocol/service_handshake.ex:89-136, apps/swarm_code_cli/lib/swarm_code_cli/release/attach.ex:116-153, ui/data_source/dto/schema.ex:278-295, ui/data_source/daemon/codec.ex:351-375, ui/data_source/daemon/codec.ex:899-931, svc/live_backend.ex:850-901

# TRAPS
- ui/data_source/daemon/codec.ex:919-931: a key in @optional_wire_keys that is missing from the DTO's wire_defaults raises (Keyword.fetch!). A key in wire_defaults but not in @optional_wire_keys decodes and is then rejected by exact_wire_shape?.
- ui/data_source/dto/schema.ex:21-27: validate/1 checks map_size(struct) == length(@schema) + 1, so a field missing from either `fields` or `defaults` makes every struct of that DTO invalid, the fake's too.
- svc/persisted_projection.ex:283-291: agents/2 takes the newest 200 agent nodes over all projected runs. In a long conversation older runs lose agents, and agents_total, total, reported and phase agent_count are computed from what is left, so an old run's frame can show too few.
- svc/persisted_backend.ex:6028: the transcript is the newest 200 records of the whole conversation. A busy swarm pushes the assistant's older messages out of the workspace snapshot, so the assistant frame's 'last messages' can be missing. A run-scoped watch or query (inspector slot) returns that run's own newest 200.
- svc/persisted_backend.ex:6980-6983: panel ops are read for live runs only. After a run ends, now/finding come from the agent row; anything taken from ops (calls, said) needs its own read for ended runs.
- svc/persisted_projection.ex:360: @panel_ops_per_agent 64 includes llm ops, so counting calls from panel ops undercounts a fast agent within 320 s.
- svc/persisted_backend.ex:1635: projections run inside the backend GenServer. Every nodes_upsert (each op start or finish) is a full reload, so an uncached aggregate over 200 runs would block it many times per second.
- svc/persisted_backend.ex:6045-6047: a new agents_query column that changes during a streaming tick must join @agent_tick_keys, or every tick becomes a full reload.
- svc/persisted_backend.ex:6249: run.title is `label || prompt`. For swarm and goal runs the label is AI text of 2-4 words and can change after start; do not present it as the user's request.
- apps/swarm_code_daemon/lib/swarm_code/domain/engine/run_server.ex:4461-4467: only isolated agents that end ok get changes_stat. Yellow 'ended without writing a file' is honest for changes_stat == ""; nil with files_changed == 0 is unknown, because files_changed counts checkpoints and not files written by run_command.
- apps/swarm_code_daemon/lib/swarm_code/domain/conversations.ex:3467-3471: changes_stat "" normally survives because the flush uses update_all (3357-3359). The rare re-insert path goes through Node.changeset cast, where Ecto's default turns "" into nil (Ecto's default is from knowledge, not checked in deps).
- Yellow for every agent that wrote no file would also mark reviewers and scouts that were never asked to write. Nothing on the wire says whether an agent was supposed to write.
- svc/persisted_backend.ex:5601-5610: run_error/2 looks for the root among agent nodes. A workflow's root node has kind "workflow" (run_server.ex:1103), so a workflow that failed for its own reason without a failed agent has error nil.
- svc/panel_facts.ex:897-900: in a run with status done, phases up to the current one are 'done' even with agent_count 0, and all are 'done' when the current phase is unknown. Use agent_count 0 to draw 'no agents'.
- ui/projector/panel/shapes.ex:325-329: the client's phase_state/1 has no clause for :paused; a paused phase draws as queued.
- ui/read_model.ex:193-198: agent and run tables stop at 512 entries (then snapshot_required), and an update with a lower revision than the held row is dropped. An equal revision is accepted, so a calls-only change with an unchanged row revision still applies.
- svc/persisted_backend.ex:6757: run_update carries the whole summary on every change of any record of the run, so each new run field is re-sent on every tick; keep run fields short.
- svc/panel_facts.ex:43-46: facts must depend on the database only, never the clock. Anchor calls_at at the last call and let the client roll it forward. pass72_panel_wire_test.exs:301 pins this.
- Assumptions. Verified by reading code: everything with a path above. Not checked: whether workflow agents always have parent_id set (so compute all_failed as 'every agent except root_node_id', not from `total`); query cost on a real database file; whether a client-only slash command can skip core commands.ex; one-shot exit rules line by line.

# TESTS
- apps/swarm_code_daemon/test/swarm_code/daemon/service/pass72_panel_facts_test.exs:510-535: pins PanelFacts.phases/3 (scan and plan done, implement running, waiting). Stays green with the change; add an all-failed phase, a mixed phase and unit tests for the calls encoder.
- apps/swarm_code_daemon/test/swarm_code/daemon/service/pass72_panel_wire_test.exs:80-116 (agent facts through DTO decode), 189 (partial and full reloads agree on turns), 204-229 (run facts, phases), 301-307 (facts depend only on the database). Add calls, request and all_failed here.
- apps/swarm_code_daemon/test/swarm_code/daemon/service/pass71_projection_test.exs:115-140: golden, a streaming tick must reach the state a full reload reaches; the cached calls map must be equal on both paths.
- apps/swarm_code_daemon/test/swarm_code/daemon/service/wire_contract_test.exs:83, 112, 273, 310: run and agent summary bodies, agent_update per moved agent, agents in the snapshot.
- apps/swarm_code_daemon/test/swarm_code/daemon/service/c75_panel_facts_test.exs:54-145: turn-limit and finding rules; affected only if finding or said rules change.
- apps/swarm_code_daemon/test/swarm_code/daemon/hardening/events_test.exs: reads projection counters; check it if the reload path changes.
- apps/swarm_code_cli/test/swarm_code_cli/ui/data_source/pass72_panel_wire_test.exs:23-110 (full wire bodies), 172-201 (older body decodes, byte bounds), 446-467 (fake parity with the daemon's facts).
- apps/swarm_code_cli/test/swarm_code_cli/ui/data_source/dto_hive_contract_test.exs:86-217: AgentSummary and RunSummary decode, defaults when keys are omitted, bounds.
- apps/swarm_code_cli/test/swarm_code_cli/ui/data_source/daemon_codec_hive_test.exs:75-124: snapshot across real JSON, and an older daemon that omits every new key.
- apps/swarm_code_cli/test/swarm_code_cli/ui/data_source/c75_agent_summary_dto_test.exs:7-40: the pattern to copy for new optional agent keys (absent, present, over the limit).
- apps/swarm_code_cli/test/swarm_code_cli/ui/data_source/pass89a_headless_wire_test.exs:75-94: the pattern to copy for run keys sent only when set.
- apps/swarm_code_cli/test/support/hive_wire.ex: shared wire maps for agent_summary and run_summary; extend it or leave the new keys absent.
- apps/swarm_code_daemon/test/swarm_code/daemon/service/live_backend_test.exs: LiveBackend bodies; unchanged when that backend omits the new keys.

# PLAN
- 1. Read tool calls per 5 s slot from the database | svc/persisted_projection.ex
  Add beside panel_ops/2:
```
def tool_calls(_conversation, []), do: []

def tool_calls(conversation, ids) do
  Repo.all(
    from(n in Node,
      join: r in Run,
      on: r.id == n.run_id,
      where:
        r.conversation_id == ^conversation and n.run_id in ^ids and n.kind == "op" and
          n.op_type not in ["llm", "compact"] and not is_nil(n.started_at),
      group_by: [n.run_id, n.parent_id, fragment("CAST(strftime('%s', ?) AS INTEGER) / 5", n.started_at)],
      select: %{
        run_id: n.run_id,
        agent_id: n.parent_id,
        slot: fragment("CAST(strftime('%s', ?) AS INTEGER) / 5", n.started_at),
        count: count(n.id)
      }
    )
  )
end
```
No migration: nodes_run_id_index serves it.
- 2. Encode the slots (pure) | svc/panel_facts.ex
  Add `@call_slots 64` and
```
def calls(slots) when map_size(slots) == 0, do: %{}

def calls(slots) do
  last = slots |> Map.keys() |> Enum.max()

  text =
    Enum.map_join((last - @call_slots + 1)..last, "", fn s ->
      slots |> Map.get(s, 0) |> min(35) |> Integer.to_string(36) |> String.downcase()
    end)

  %{"calls" => String.trim_leading(text, "0"), "calls_at" => (last + 1) * @cell_ms}
end
```
`slots` is %{slot => count}. `calls` is oldest first, at most 64 chars, right-aligned: its last char is the 5 s slot that ends at calls_at (unix ms). Both keys are absent when there were no calls.
- 3. Put calls on agents and runs, with a cache for ended runs | svc/persisted_backend.ex
  In panel_inputs/2 add key `calls: %{run_id => {finished_at, rows}}`. For a row with a non-nil finished_at whose entry in the previous state.inputs.panel.calls has the same finished_at, reuse that entry (state.inputs may be nil). Read every other run with one PersistedProjection.tool_calls(conv, ids). The {:partial, cached, _} branches at 6208-6223 keep `cached`, so they need no edit: a tick adds no op. In panel_run/6 group the run's rows by agent_id, Map.merge each agent body with PanelFacts.calls(slots of that agent), and merge PanelFacts.calls(all slots of the run summed) into `facts`.
- 4. Request text and all-failed flag on the run; failed phases | svc/persisted_backend.ex, svc/panel_facts.ex
  Backend run map: `request: clip(row.prompt, 512)`. summary/2: `"request" => Map.get(run, :request)`. In panel_run/6: `others = Enum.reject(ns, &(&1.id == row.root_node_id))` and put "all_failed" => true in facts only when others != [] and all have status "failed". Do not change `state` or `error`. In panel_facts.ex phases/3 use agents_state/2 from answer e.
- 5. Optional: the agent's last message | svc/persisted_projection.ex, svc/panel_facts.ex
  In panel_ops/2 select `said: fragment("case when ? = 'llm' and ? = 'done' then substr(coalesce(?, ''), 1, 400) end", n.op_type, n.status, n.result)` in both the ranked and the outer select. In PanelFacts.agent/3 send "said" = the newest non-empty `said` of ops, one line, scrub/2, clip 200; for a done agent without ops use the existing finding. Skip this step if the client may read the llm transcript items of a run-scoped watch instead.
- 6. DTOs and codec | ui/data_source/dto/agent_summary.ex, ui/data_source/dto/run_summary.ex, ui/data_source/daemon/codec.ex
  Both DTOs: calls: {:text, 64} default "", calls_at: {:optional, :count} default nil. RunSummary also: request: {:optional, {:text, 512}} default nil, all_failed: :boolean default false. AgentSummary, if step 5 is done: said: {:optional, {:text, 200}} default nil. Add each to wire_defaults, fields and defaults, and to the module's list in @optional_wire_keys. Keep body_version 1.
- 7. Client helper that turns calls into columns | ui/data_source/lane.ex
  Add a pure function calls_window(item, now_ms, cells, slots_per_cell) that returns a list of counts or nil, oldest first. Decode the base-36 chars; shift = max(div(now_ms - calls_at, 5_000), 0) zero slots are appended at the right; pad left with zeros; take cells * slots_per_cell; sum in groups. A cell wholly before started_at or after finished_at is nil (blank). The mockup uses 32 cells of 10 s (2 slots) in the main area and 8 cells of 40 s (8 slots) in the side panel.
- 8. Fake data and tests | ui/data_source/fake/script.ex, apps/swarm_code_cli/test/swarm_code_cli/ui/data_source/pass72_panel_wire_test.exs, apps/swarm_code_daemon/test/swarm_code/daemon/service/pass72_panel_wire_test.exs, apps/swarm_code_daemon/test/swarm_code/daemon/service/pass72_panel_facts_test.exs
  Give the hive agents (script.ex 1304-1399) and their run calls, calls_at: @clock_ms and request. Tests: absent keys decode to defaults; 65 chars are rejected; llm and compact ops are not counted; two calls in one slot give 2; 40 give z; an ended agent and an ended run keep calls; partial and full reload agree; an all-failed phase reads failed while run.state stays :done.
- 9. Client-side rules that need no wire change | ui/projector/panel/shapes.ex
  Entry grouping as in answer h (title prefix "/create-workflow", parent_run_id). Current plan step = first :in_progress item of run.plan. Tool running now = agent.step while panel_state is :working. Yellow piece = ended agent with changes_stat == "". Files written = read_model.changes with that agent_id. Shared error = the one distinct agent.error of the run's failed agents. Research: leave out of the first version.