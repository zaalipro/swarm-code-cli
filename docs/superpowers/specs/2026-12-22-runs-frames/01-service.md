# Stage 1: facts from the service

Paths: `svc/` = `apps/swarm_code_daemon/lib/swarm_code/daemon/service/`,
`ui/` = `apps/swarm_code_cli/lib/swarm_code_cli/ui/`. All files here are CLI-local.

## 1.1 New fields

| DTO | Field | Schema type | Default | Sent when |
| --- | --- | --- | --- | --- |
| AgentSummary | `calls` | `{:text, 64}` | `""` | the agent made a tool call |
| AgentSummary | `calls_at` | `{:optional, :count}` | nil | with `calls` |
| AgentSummary | `said` | `{:optional, {:text, 200}}` | nil | the agent said something |
| RunSummary | `calls`, `calls_at` | as above | | the run made a tool call |
| RunSummary | `request` | `{:optional, {:text, 512}}` | nil | the run has a label, so `title` is not the prompt |
| RunSummary | `all_failed` | `:boolean` | `false` | only when true, and only for an ended run (1.5) |

For each field, all of these must change or the DTO is rejected (facts/daemon_facts.md, a and i):

1. the encoder in `svc/`;
2. `wire_defaults`, `fields` and `defaults` in `ui/data_source/dto/agent_summary.ex` or `run_summary.ex`;
3. the module's list in `@optional_wire_keys` of `ui/data_source/daemon/codec.ex`;
4. `ui/data_source/fake/script.ex` (stage 1.8).

Keep `body_version` 1. Never send a key with an empty value: leave it out. `LiveBackend` sends none
of the new keys.

## 1.2 `calls`: tool calls per 5 seconds

Format: base-36 digits, one per 5-second slot, oldest first, at most 64 characters (320 s), each
clamped at 35 (`z`), leading zeros removed. The last character is the slot that **ends** at
`calls_at` (unix milliseconds, a multiple of 5,000). Example: `"302"` with `calls_at` 1000005000
means 3 calls in the slot starting at 999990000, none in the next, 2 in the last.

A tool call is a node with `kind == "op"` and `op_type` not `"llm"` and not `"compact"`. It counts
once, in the slot of its `started_at`. `spawn_agent`, `wait_for_message` and `ask_user` count.

Query, in `svc/persisted_projection.ex` beside `panel_ops/2`:

```elixir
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

No migration: `nodes_run_id_index` serves it.

Encoder, in `svc/panel_facts.ex` (pure; `slots` is `%{slot => count}`):

```elixir
@call_slots 64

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

The fact depends on the database only, never on the clock (pinned by `pass72_panel_wire_test.exs:301`).
The client rolls it forward (1.7).

## 1.3 Where it is read, and the cache

`svc/persisted_backend.ex`, `panel_inputs/2`: add the key
`calls: %{run_id => %{finished_at, held, run: calls, agents: %{agent_id => calls}}}`, where each `calls`
is the **encoded** map of `PanelFacts.calls/1` and `held` (a live run's only) the last 64 slots of each
agent. Never keep the rows: an hour of eight agents is thousands of them, and only the last 64 slots are
ever sent.

- A run with a `finished_at` whose entry in the previous `state.inputs.panel.calls` has the same
  `finished_at`: reuse that entry. `state.inputs` may be nil.
- A live run is followed: `PanelFacts.follow_calls/4` adds the operations `panel_ops/2` just read (the
  newest 64 of each agent) to what was held. It answers nil when more started since than were read, or
  when nothing is held of a run that is older than they reach.
- Read all other runs with **one** `PersistedProjection.tool_calls(conversation, ids)`, group the rows
  by run and agent, and encode them there. So a live run's history is read once, not on every reload.
  The run's own `calls` are its agents' slots summed.
- The `{:partial, cached, _}` branches keep `cached`; they need no edit.

`panel_run/6` only merges these maps into the agents' bodies and the run's facts.

Why the cache: this code runs inside the backend process on every full reload, many times a second
while a swarm works.

## 1.4 `said`: the last thing an agent said

In `PersistedProjection.panel_ops/2` join the node again by its id in the outer query (`n`) and select
there, so that only the results of the operations that are kept are read:

```elixir
said: fragment("case when ? = 'llm' and ? = 'done' then substr(coalesce(?, ''), 1, 400) end",
        o.op_type, o.status, n.result)
```

In `PanelFacts.agent/3`: `"said"` = the newest non-empty `said` of the agent's ops, made one line
(newlines and runs of blanks become one blank), passed through `scrub/2`, clipped to 200 bytes on a
character boundary. When the agent has no ops here (its run has ended): the existing `finding`, else
`last_words`, else leave the key out.

## 1.5 `request` and `all_failed`

- `title` stays as it is: `label || prompt`, at most 256 bytes. For swarms the label is a short name
  written by a model, so the client needs the prompt too.
- Backend run map: `request: clip(row.prompt, 512)` (the row already has `prompt`) when `row.label` is
  a non-empty string, else nil. `summary/2` sends `"request"` only when it is a non-empty string. For
  a chat turn the title already is the prompt; sending it twice would eat the snapshot's 1 MiB.
  Clients always read `run.request || run.title`.
- `all_failed` must not be guessed from a part of the agents: the projection reads only the newest 200
  agents of the conversation. Add `inserted_at: n.inserted_at` to `agents_query/1`, and in
  `build_projection/5` compute per run: `complete?` is true when fewer than 200 agents were read, or
  when the run's own `inserted_at` is later than that of the last (oldest) agent read. Pass it to
  `panel_run`.
- In `panel_run/6`: `others = Enum.reject(nodes, &(&1.id == row.root_node_id))`. Put
  `"all_failed" => true` only when `complete?`, `row.status in ["done", "failed", "stopped",
  "interrupted"]`, `others != []` and every one has `status == "failed"`.
- Do **not** change the run's `state` or `error`: they drive retry, exit codes and the schema.

## 1.6 Failed phases

`svc/panel_facts.ex`, `phases/3`: change only the `"state"` line.

```elixir
"state" => i |> phase_state(index, run_status) |> agents_state(mine),

defp agents_state("done", [_ | _] = mine),
  do: if(Enum.all?(mine, &(&1.status == "failed")), do: "failed", else: "done")

defp agents_state(state, _mine), do: state
```

`Phase` already allows `:failed`. A phase that is still running keeps `running`: it may start more
agents. Apply `agents_state/2` only when the run is `complete?` (1.5).

Also fix `ui/projector/panel/shapes.ex:325`: add `defp phase_state(:paused), do: :paused` (today it
falls through to `:queued`), and check that the phase row draws the `paused` glyph.

## 1.7 Client helper

`ui/data_source/lane.ex`, new pure function:

```elixir
@spec calls_window(map(), integer(), pos_integer(), pos_integer()) :: [non_neg_integer() | nil]
def calls_window(item, now_ms, cells, slots_per_cell)
```

1. Decode `item.calls` to a list of integers (base 36). A character that `Integer.parse(c, 36)` refuses
   counts as 0: the DTO accepts any text, and the projector must not crash.
2. One column is `column_ms = slots_per_cell * 5_000`. The right edge is the end of the column that
   holds now: `edge = (div(now_ms, column_ms) + 1) * column_ms`. Aligning to whole columns keeps a
   column's height steady until it moves one place left.
3. Append `max(div(edge - item.calls_at, 5_000), 0)` zeros at the right, pad with zeros at the left,
   take the last `cells * slots_per_cell`, sum groups of `slots_per_cell`.
4. A cell that lies wholly before `started_at` or wholly after `finished_at` is nil (drawn blank).
   `started_at` nil: all nil.
5. `calls == ""`: zeros inside the item's life, nil outside.

Used as `(32, 2)` in the main area (10 s per column), `(16, 4)` for an agent row and for narrow main
frames (20 s), `(8, 8)` in the side panel (40 s). All of them cover the same 320 s.

## 1.8 Fake data

`ui/data_source/fake/script.ex` (the hive agents, about lines 1304-1399): give two agents and their
run `calls`, `calls_at: @clock_ms`, one agent `said`, and the run `request`. Leave the new keys out
of `test/support/hive_wire.ex`, so the "older service" tests keep proving the defaults.

## 1.9 Tests

- `svc` unit (`pass72_panel_facts_test.exs`): `calls/1` with one slot, a gap, 40 calls in a slot
  (`z`), more than 64 slots; an all-failed phase, a mixed phase, a running phase with failed agents.
- `svc` wire (`pass72_panel_wire_test.exs`): `llm` and `compact` are not counted; two calls in one
  slot give 2; an ended agent and an ended run keep `calls`; the run's text is the sum of its
  agents'; `request` arrives for a swarm and is absent for a chat turn; `all_failed` arrives, and is
  absent when one agent worked, while the run still works, and with 201 agents of which only the oldest
  one finished.
- Size: a conversation with 200 runs of 2 KB prompts and 200 agents with `said` and `calls` still opens.
- Golden (`pass71_projection_test.exs:115`): partial and full reload give the same bodies.
- Cache: two reloads read an ended run's calls once (count queries with telemetry).
- DTO (`c75_agent_summary_dto_test.exs` is the pattern): absent keys give the defaults, 65
  characters are refused.
- `calls_window/4`: rolls forward with the clock, blank before the start and after the end, sums groups.
