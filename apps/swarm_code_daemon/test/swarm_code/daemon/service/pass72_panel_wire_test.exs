defmodule SwarmCode.Daemon.Service.Pass72PanelWireTest do
  @moduledoc """
  pass72 S: the persisted backend puts the side panel's facts on the wire,
  derived from seeded rows only (a swarm with a waiting lead, a working and a
  finished reviewer, a consensus run, two goal iterations and a workflow), and
  the CLI's DTOs decode them.
  """
  use ExUnit.Case, async: false
  alias SwarmCode.Daemon.Service.PanelFacts
  alias SwarmCode.Daemon.Service.PersistedBackend, as: Backend
  alias SwarmCode.Domain.{Cache, Conversations, Engine, Projects, Repo}
  alias SwarmCode.Domain.Checkpoints.Checkpoint
  alias SwarmCode.Protocol.{Scope, ServiceRequest}
  alias SwarmCodeCLI.UI.DataSource.DTO

  setup_all do
    path = Path.join(System.tmp_dir!(), "pass72-panel-#{System.unique_integer([:positive])}")
    root = Path.join(path, "project")
    File.mkdir_p!(root)
    System.cmd("git", ["init", "-q", root])
    prior = Application.get_env(:swarm_code_daemon, :domain_config_dir)
    Application.put_env(:swarm_code_daemon, :domain_config_dir, Path.join(path, "config"))

    on_exit(fn ->
      Cache.clear()

      if prior,
        do: Application.put_env(:swarm_code_daemon, :domain_config_dir, prior),
        else: Application.delete_env(:swarm_code_daemon, :domain_config_dir)

      File.rm_rf!(path)
    end)

    start_supervised!(
      {Repo,
       database: Path.join(path, "fixture.db"),
       domain_fixture: true,
       pool_size: 1,
       journal_mode: :wal,
       log: false}
    )

    Ecto.Migrator.run(
      Repo,
      Application.app_dir(:swarm_code_daemon, "priv/domain_repo/migrations"),
      :up,
      all: true,
      log: false
    )

    {:ok, project} = Projects.create(%{name: "Panel", root_path: root})
    %{project: project, root: root}
  end

  setup c do
    Cache.clear()
    {:ok, conv} = Conversations.create(c.project.id)
    fixture = fixture(c, conv)

    backend =
      start_supervised!(
        {Backend,
         [
           mode: :persisted,
           repo: Repo,
           project_root: c.root,
           project_id: c.project.id,
           conversation_id: conv.id,
           source_epoch: Ecto.UUID.generate()
         ]}
      )

    on_exit(fn -> Engine.stop_all(conv.id) end)

    Map.merge(fixture, %{
      backend: backend,
      scope: %Scope{kind: :conversation, id: conv.id, generation: 1}
    })
  end

  test "agents carry the P3 state, a plain sentence, the lane, the finding and files", c do
    assert {:ok, %{"value" => workspace}} = query(c.backend, c.scope, "workspace")
    assert {:ok, snapshot} = DTO.WorkspaceSnapshot.decode(workspace)
    agents = Map.new(snapshot.agents, &{&1.id, &1})

    lead = agents[c.lead.id]
    assert lead.panel_state == :waiting
    assert lead.now == "waiting on 2 agents"
    assert lead.lane_now == :idle

    web = agents[c.web.id]
    assert web.panel_state == :working
    assert web.now == "running mix test test/app_test.exs"
    assert web.lane_now == :tools
    assert length(web.lane) == 12
    assert web.lane_at == DateTime.to_unix(c.t0, :millisecond) + 35_000
    assert List.last(web.lane) == :tools
    assert :write in web.lane and :think in web.lane
    assert web.files_changed == 1
    assert web.elapsed_ms == nil
    assert web.tokens == 1_500

    data = agents[c.data.id]
    assert data.panel_state == :done
    assert data.finding == "Flushes can race the stop in lib/app/run_server.ex:88."
    assert data.now == data.finding
    assert data.finding_refs == ["lib/app/run_server.ex:88", "lib/app/flush.ex:12"]
    assert data.lane == []
    assert data.elapsed_ms == 40_000

    for agent <- snapshot.agents,
        text <- [agent.now, agent.finding || ""] ++ agent.finding_refs do
      refute text =~ "swarm/"
      refute text =~ "worktrees"
      refute text =~ c.run.id
    end
  end

  # pass72 F (P's request 1): a stopped swarm arrived as "4 of 4 reported".
  test "reported counts only agents that came back with a result", c do
    node!(%{
      run_id: c.run.id,
      parent_id: c.lead.id,
      kind: "agent",
      role: "sub",
      name: "cfg-review",
      status: "stopped",
      depth: 1,
      started_at: c.t0,
      finished_at: DateTime.add(c.t0, 9, :second)
    })

    # pass75: a turn-limit stop is persisted as done; it is no report.
    limited =
      node!(%{
        run_id: c.run.id,
        parent_id: c.lead.id,
        kind: "agent",
        role: "sub",
        name: "deps-review",
        status: "done",
        error_kind: "turn_budget",
        max_turns: 30,
        turn: 30,
        depth: 1,
        result:
          "Deps are all ok; two findings remain.\n\n_(Stopped after 30 turns; partial result above.)_",
        started_at: c.t0,
        finished_at: DateTime.add(c.t0, 60, :second)
      })

    Cache.clear()
    assert {:ok, %{"value" => workspace}} = query(c.backend, c.scope, "workspace")
    assert {:ok, snapshot} = DTO.WorkspaceSnapshot.decode(workspace)
    swarm = Enum.find(snapshot.runs, &(&1.id == c.run.id))
    assert {swarm.reported, swarm.total} == {1, 4}

    body = Enum.find(workspace["agents"], &(&1["id"] == limited.id))

    assert %{"stop_reason" => "turn_budget", "turn" => 30, "max_turns" => 30} = body
    assert body["last_words"] == "Deps are all ok; two findings remain."
    assert body["now"] == "no answer after 30 turns"
    assert body["finding"] == nil
  end

  test "turn and max_turns ride the wire and a turn tick re-sends", c do
    node = turn_node!(c)
    Cache.clear()
    full = full!(c.backend)
    assert %{"turn" => 3, "max_turns" => 30} = agent_body(full, c.run.id, node.id)

    assert {:ok, %{"value" => workspace}} = query(c.backend, c.scope, "workspace")
    assert {:ok, snapshot} = DTO.WorkspaceSnapshot.decode(workspace)
    agent = Enum.find(snapshot.agents, &(&1.id == node.id))
    assert {agent.turn, agent.max_turns} == {3, 30}

    # An agent without a budget sends neither.
    assert %{"turn" => nil, "max_turns" => nil} = agent_body(full, c.run.id, c.web.id)

    {:ok, _} = Conversations.update_node(node, %{turn: 4})
    before = :sys.get_state(c.backend)
    send(c.backend, {:nodes_patch, c.run.id, [{node.id, %{turn: 4}}]})
    ticked = settled!(c.backend)

    assert ticked.projections.partial == before.projections.partial + 1
    assert ticked.projections.full == before.projections.full
    assert agent_body(ticked, c.run.id, node.id)["turn"] == 4
  end

  test "partial and full reloads agree on turns", c do
    node = turn_node!(c)
    Cache.clear()
    full!(c.backend)

    {:ok, _} = Conversations.update_node(node, %{turn: 7})
    send(c.backend, {:nodes_patch, c.run.id, [{node.id, %{turn: 7}}]})
    partial = agent_body(settled!(c.backend), c.run.id, node.id)
    assert partial["turn"] == 7

    assert {:ok, %{"value" => workspace}} = query(c.backend, c.scope, "workspace")
    assert Enum.find(workspace["agents"], &(&1["id"] == node.id)) == partial
    assert agent_body(full!(c.backend), c.run.id, node.id) == partial
  end

  test "runs carry reported of total, consensus rounds, goal iterations and phases", c do
    assert {:ok, %{"value" => workspace}} = query(c.backend, c.scope, "workspace")
    assert {:ok, snapshot} = DTO.WorkspaceSnapshot.decode(workspace)
    runs = Map.new(snapshot.runs, &{&1.id, &1})

    swarm = runs[c.run.id]
    assert {swarm.reported, swarm.total} == {1, 2}
    assert swarm.needs_you == []
    assert swarm.round == nil and swarm.phases == []

    consensus = runs[c.consensus.id]
    assert {consensus.round, consensus.rounds} == {1, 3}
    assert consensus.verdict == "One file is out of scope."

    assert {runs[c.goal_1.id].goal_iteration, runs[c.goal_1.id].goal_iterations} == {1, 2}
    assert {runs[c.goal_2.id].goal_iteration, runs[c.goal_2.id].goal_status} == {2, "active"}

    workflow = runs[c.workflow.id]
    assert workflow.phase == "implement"

    assert [
             %DTO.Phase{name: "scan", state: :done},
             %DTO.Phase{name: "implement", state: :running, agent_count: 1, live: 1},
             %DTO.Phase{name: "report", state: :queued}
           ] = workflow.phases
  end

  test "an agent's detail: brief, grouped activity, raw operations, life lane and files", c do
    assert {:ok, %{"response_kind" => "agent_detail", "value" => value}} =
             agent_detail(c.backend, c.scope, c.run.id, c.web.id)

    assert {:ok, detail} = DTO.AgentDetail.decode(value)

    assert {detail.state, detail.name, detail.role, detail.panel_state} ==
             {:idle, "web-review", :sub, :working}

    assert detail.parent_name == "Lead"
    assert detail.brief == ""

    assert Enum.map(detail.activity, &{&1.kind, &1.title}) == [
             {:think, "thought"},
             {:read, "read 1 file"},
             {:edit, "edited lib/app.ex"},
             {:command, "ran mix compile"},
             # pass72 G7: the command is still running.
             {:command, "running mix test test/app_test.exs"}
           ]

    assert Enum.at(detail.activity, 3).quote == "Generated app"
    assert List.last(detail.activity).state == :running
    assert length(detail.operations) == 5
    assert detail.files_read == ["lib/app.ex"]
    assert detail.files_changed == ["lib/app.ex"]
    assert detail.life_started_at == DateTime.to_unix(c.t0, :millisecond)
    # pass72 G6: the command is still running, so the life runs to the clock.
    assert rem(detail.life_bucket_ms, 1_000) == 0 and length(detail.life) <= 120
    assert List.last(detail.life) == :tools
    assert detail.think_ms == 4_000
    assert {detail.tokens_in, detail.tokens_out} == {1_200, 300}

    for text <- [detail.now | detail.files_read ++ Enum.map(detail.operations, & &1.title)] do
      refute text =~ "worktrees"
    end
  end

  test "a finished reviewer's detail lists its numbered findings with severity and ref", c do
    assert {:ok, %{"value" => value}} = agent_detail(c.backend, c.scope, c.run.id, c.data.id)
    assert {:ok, detail} = DTO.AgentDetail.decode(value)

    assert [
             %DTO.Finding{n: 1, severity: :high, ref: "lib/app/run_server.ex:88"} = first,
             %DTO.Finding{n: 2, severity: :low, ref: "lib/app/flush.ex:12"}
           ] = detail.findings

    assert first.text =~ "a stop during a flush loses the last batch"
    assert detail.result =~ "## Findings"
    refute detail.result =~ "worktrees"
    assert detail.finished_at == DateTime.to_unix(c.t0, :millisecond) + 40_000
  end

  test "an agent of another run, or not an agent, is not allowed", c do
    assert {:error, %{"code" => "not_allowed"}} =
             agent_detail(c.backend, c.scope, c.consensus.id, c.web.id)

    assert {:error, %{"code" => "not_allowed"}} =
             agent_detail(c.backend, c.scope, c.run.id, Ecto.UUID.generate())
  end

  test "an agent's transcript item never carries the engine's isolation line", c do
    assert {:ok, %{"value" => workspace}} = query(c.backend, c.scope, "workspace")
    item = Enum.find(workspace["transcript"]["items"], &(&1["id"] == c.web.id))
    assert item
    refute item["text"] =~ "isolated in"
    refute item["text"] =~ "swarm/"
    assert item["detail_ref"] == nil
  end

  test "the facts are a function of the database: a second projection publishes the same bodies",
       c do
    assert {:ok, %{"value" => first}} = query(c.backend, c.scope, "workspace")
    assert {:ok, %{"value" => second}} = query(c.backend, c.scope, "workspace")
    assert first["agents"] == second["agents"]
    assert first["runs"] == second["runs"]
  end

  test "tool calls are counted per five seconds, for each agent and the run", c do
    # The run's fixture operations: the lead's two spawns at 0 s; the
    # reviewer's calls at 5, 10, 15 and 30 s and one llm op at 0 s.
    op!(c.run, c.web, "compact", "compacting", DateTime.add(c.t0, 40), c.t0, "done")
    op!(c.run, c.web, "llm", "thinking", DateTime.add(c.t0, 45), nil, "running")
    t0 = DateTime.to_unix(c.t0, :millisecond)

    {body, snapshot} = workspace!(c.backend, c.scope)
    agents = Map.new(snapshot.agents, &{&1.id, &1})
    run = Enum.find(snapshot.runs, &(&1.id == c.run.id))

    assert {agents[c.lead.id].calls, agents[c.lead.id].calls_at} == {"2", t0 + 5_000}
    assert {agents[c.web.id].calls, agents[c.web.id].calls_at} == {"111001", t0 + 35_000}
    assert {run.calls, run.calls_at} == {"2111001", t0 + 35_000}

    # No call, no key.
    data = Enum.find(body["agents"], &(&1["id"] == c.data.id))
    refute Map.has_key?(data, "calls") or Map.has_key?(data, "calls_at")
    assert agents[c.data.id].calls == ""
  end

  test "an ended agent and an ended run keep their calls", c do
    {run, [agent, _]} = ended_run!(c, ~w(done done))
    op!(run, agent, "grep", "grep a", c.t0, DateTime.add(c.t0, 1), "done")
    op!(run, agent, "read_file", "read a", DateTime.add(c.t0, 6), DateTime.add(c.t0, 7), "done")

    {_, snapshot} = workspace!(c.backend, c.scope)
    assert %{calls: "11"} = Enum.find(snapshot.agents, &(&1.id == agent.id))
    assert %{calls: "11"} = Enum.find(snapshot.runs, &(&1.id == run.id))
  end

  test "an ended run's calls are read once", c do
    {run, [agent, _]} = ended_run!(c, ~w(done done))
    op!(run, agent, "grep", "grep a", c.t0, DateTime.add(c.t0, 1), "done")

    handler = "pass-runs-calls-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:swarm_code, :domain, :repo, :query],
      &__MODULE__.handle_query/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    full!(c.backend)
    second = full!(c.backend)
    :telemetry.detach(handler)

    # The runs that work are followed from their operations.
    ids = List.flatten(call_queries([]))
    assert Enum.count(ids, &(&1 == run.id)) == 1
    refute c.run.id in ids
    assert second.runs[run.id].panel["calls"] == "1"
  end

  test "a run's calls are not read again however long it works", c do
    calls = fn seconds ->
      for s <- seconds,
          do: op!(c.run, c.web, "grep", "grep a", DateTime.add(c.t0, s), nil, "done")
    end

    same_as_counted = fn state ->
      for {body, agents} <- [
            {agent_body(state, c.run.id, c.web.id), [c.web.id]},
            {state.runs[c.run.id].panel, [c.lead.id, c.web.id]}
          ],
          do: assert(Map.take(body, ~w(calls calls_at)) == counted(c.run, agents))
    end

    # The service first sees it after two hours and 700 calls.
    calls.(Enum.map(1..700, &(60 + 10 * &1 + rem(&1, 7))))
    handler = "pass-runs-long-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:swarm_code, :domain, :repo, :query],
      &__MODULE__.handle_query/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    c.backend |> full!() |> same_as_counted.()
    reads = fn -> Enum.count(call_queries([]), &(c.run.id in &1)) end
    assert reads.() == 1

    # It goes on: a few calls between two reloads, then almost as many as are read.
    for seconds <- [[7_100, 7_101, 7_130], Enum.map(1..60, &(7_140 + 3 * &1)), []] do
      calls.(seconds)
      c.backend |> full!() |> same_as_counted.()
    end

    assert reads.() == 0

    # More calls than are read, and not one reload among them: its history is
    # read once more, or the calls between would be missing.
    calls.(Enum.map(1..90, &(7_400 + 3 * &1)))
    c.backend |> full!() |> same_as_counted.()
    c.backend |> full!() |> same_as_counted.()
    assert reads.() == 1
  end

  test "an agent says its newest finished answer, an ended one its finding", c do
    say = fn text, s, status ->
      node!(%{
        run_id: c.run.id,
        parent_id: c.web.id,
        kind: "op",
        op_type: "llm",
        status: status,
        result: text,
        started_at: DateTime.add(c.t0, s)
      })
    end

    say.("I read the workspace first.", 21, "done")
    say.("The timer is never stopped,\nI check the callers.", 22, "done")
    say.("Not finished", 40, "running")

    {_, snapshot} = workspace!(c.backend, c.scope)
    agents = Map.new(snapshot.agents, &{&1.id, &1})
    assert agents[c.web.id].said == "The timer is never stopped, I check the callers."
    assert agents[c.data.id].said == agents[c.data.id].finding
    assert agents[c.lead.id].said == nil
  end

  test "a model step that only called tools has its thinking as its text and says so", c do
    step = fn attrs ->
      node!(
        Map.merge(
          %{run_id: c.run.id, parent_id: c.web.id, kind: "op", op_type: "llm", status: "done"},
          attrs
        )
      )
    end

    # The engine stores an empty answer beside the thinking.
    thought = step.(%{result: "", detail: "I should look at the timer first."})
    said = step.(%{result: "The timer leaks.", detail: "I should say it."})

    {body, snapshot} = workspace!(c.backend, c.scope)
    items = Map.new(snapshot.transcript.items, &{&1.id, &1})
    assert %{thought: true, text: "I should look at the timer first."} = items[thought.id]
    assert %{thought: false, text: "The timer leaks."} = items[said.id]

    wire = Enum.find(body["transcript"]["items"], &(&1["id"] == said.id))
    refute Map.has_key?(wire, "thought")
  end

  test "the request arrives for a run with a label and is absent for a chat turn", c do
    {:ok, _} = Conversations.update_run_row(c.run, %{label: "Engine review"})

    {body, snapshot} = workspace!(c.backend, c.scope)
    swarm = Enum.find(snapshot.runs, &(&1.id == c.run.id))
    assert {swarm.title, swarm.request} == {"Engine review", "Review the engine"}

    chat = Enum.find(body["runs"], &(&1["id"] == c.goal_1.id))
    assert chat["title"] == "iteration one"
    refute Map.has_key?(chat, "request")
  end

  test "all_failed needs an ended run whose agents all failed", c do
    {failed, _} = ended_run!(c, ~w(failed failed))
    {mixed, _} = ended_run!(c, ~w(failed done))
    {live, _} = ended_run!(c, ~w(failed failed), "running")
    {alone, _} = ended_run!(c, [])

    {body, snapshot} = workspace!(c.backend, c.scope)
    runs = Map.new(snapshot.runs, &{&1.id, &1})
    assert %{all_failed: true, state: :done, error: nil} = runs[failed.id]

    for run <- [mixed, live, alone] do
      assert runs[run.id].all_failed == false
      refute Map.has_key?(Enum.find(body["runs"], &(&1["id"] == run.id)), "all_failed")
    end
  end

  test "all_failed is not concluded from the newest 200 agents of a larger run", c do
    {run, _} = ended_run!(c, ["done" | List.duplicate("failed", 200)])
    {after_it, _} = ended_run!(c, ~w(failed))

    {_, snapshot} = workspace!(c.backend, c.scope)
    runs = Map.new(snapshot.runs, &{&1.id, &1})
    assert runs[run.id].all_failed == false
    # Every agent of the newer run was read.
    assert runs[after_it.id].all_failed == true
  end

  test "a conversation of 200 long runs with 200 agents still opens", c do
    {_, snapshot} = large!(c, fn _ -> "running" end)
    assert {length(snapshot.runs), length(snapshot.agents)} == {200, 200}

    assert Enum.all?(
             snapshot.agents,
             &(byte_size(&1.calls) == 64 and byte_size(&1.said) in 190..200)
           )

    assert Enum.all?(snapshot.runs, &(byte_size(&1.request) == 512))
  end

  # A tool row whose output is longer than the 2 KB a snapshot shows of it.
  @long_row %{
    op_type: "run_command",
    title: "run: " <> String.duplicate("mix test apps/one/test/one_test.exs ", 5),
    result: String.duplicate("one test failed in the queue\n", 100)
  }

  test "when its rows are long too, the frames of ended runs give up what only they read", c do
    {body, snapshot} = large!(c, &if(&1 > 150, do: "running", else: "done"), @long_row)
    assert {length(snapshot.runs), length(snapshot.agents)} == {200, 200}
    {live, ended} = Enum.split_with(body["runs"], &(&1["finished_at"] == nil))
    assert {length(live), length(ended)} == {50, 150}
    assert Enum.all?(live, &(byte_size(&1["request"]) == 512 and is_binary(&1["calls"])))
    assert Enum.all?(ended, &(byte_size(&1["request"]) in 110..120))

    for body <- ended ++ Enum.filter(body["agents"], & &1["finished_at"]),
        do: refute(Enum.any?(~w(said calls calls_at), &is_map_key(body, &1)))

    for body <- body["agents"],
        body["finished_at"] == nil,
        do: assert(is_binary(body["said"]) and is_binary(body["calls"]))
  end

  test "when all of its long runs still work, it opens without what only the frames read", c do
    {body, snapshot} = large!(c, fn _ -> "running" end, @long_row)
    assert {length(snapshot.runs), length(snapshot.agents)} == {200, 200}

    for body <- body["runs"] ++ body["agents"],
        do: refute(Enum.any?(~w(request said calls calls_at), &is_map_key(body, &1)))

    # What the panel read before is all there.
    assert Enum.all?(snapshot.agents, &(&1.now != "" and &1.panel_state != nil))
  end

  # A conversation of 200 runs with one agent each, as its first watch opens it.
  defp large!(c, status, row \\ %{}) do
    {:ok, conv} = Conversations.create(c.project.id)

    ops =
      for i <- 1..200 do
        status = status.(i)
        ended = if status == "done", do: DateTime.add(c.t0, 320)

        {:ok, run} =
          Conversations.create_run(%{
            conversation_id: conv.id,
            kind: "swarm",
            label: "Review part #{i}",
            prompt: String.duplicate("Compare the queue libraries. ", 72),
            status: status,
            started_at: c.t0,
            finished_at: ended
          })

        agent =
          node!(%{
            run_id: run.id,
            kind: "agent",
            role: "lead",
            status: status,
            result: ended && String.duplicate("One of the libraries is not maintained. ", 20),
            started_at: c.t0,
            finished_at: ended
          })

        op = %{run_id: run.id, parent_id: agent.id, kind: "op", status: "done", started_at: c.t0}

        node!(
          Map.merge(op, %{
            op_type: "llm",
            result: String.duplicate("One of the libraries is not maintained. ", 20)
          })
        )

        op
      end

    # The newest 200 rows, the ones a snapshot shows, are all tool calls.
    for s <- [0, 315], op <- ops do
      grep = %{op_type: "grep", title: "grep a", started_at: DateTime.add(c.t0, s)}
      op |> Map.merge(grep) |> Map.merge(row) |> node!()
    end

    backend =
      start_supervised!(
        {Backend,
         mode: :persisted,
         repo: Repo,
         project_root: c.root,
         project_id: c.project.id,
         conversation_id: conv.id,
         source_epoch: Ecto.UUID.generate()},
        id: :large
      )

    Cache.clear()

    request = %ServiceRequest{
      operation: :watch,
      timeout_ms: 5000,
      params: %{
        "watch_ref" => "workspace",
        "slot" => "workspace",
        "page_size" => 200,
        "byte_limit" => 1_048_576
      }
    }

    scope = %Scope{kind: :conversation, id: conv.id, generation: 1}

    assert {:watch, 0, _, "workspace_snapshot", body} =
             GenServer.call(backend, {:service_watch, self(), "watch", scope, request}, 30_000)

    assert {:ok, snapshot} = DTO.WorkspaceSnapshot.decode(body)
    {body, snapshot}
  end

  @doc false
  def handle_query(_event, _measurements, meta, pid) do
    if String.contains?(meta[:query] || "", "strftime"),
      do: send(pid, {:calls_query, inspect(meta[:params], limit: :infinity)})
  end

  # The calls of these agents as the whole history has them.
  defp counted(run, agents) do
    for(
      n <- Conversations.list_nodes(run.id),
      n.parent_id in agents and n.kind == "op" and n.op_type not in ["llm", "compact"],
      do: div(DateTime.to_unix(n.started_at), 5)
    )
    |> Enum.frequencies()
    |> PanelFacts.calls()
  end

  # The parameters of every tool-call query that ran, oldest first.
  defp call_queries(acc) do
    receive do
      {:calls_query, params} -> call_queries([params | acc])
    after
      0 ->
        acc
        |> Enum.reverse()
        |> Enum.map(&Regex.scan(~r/[0-9a-f-]{36}/, &1))
        |> Enum.map(&List.flatten/1)
    end
  end

  defp workspace!(backend, scope) do
    Cache.clear()
    assert {:ok, %{"value" => body}} = query(backend, scope, "workspace")
    assert {:ok, snapshot} = DTO.WorkspaceSnapshot.decode(body)
    {body, snapshot}
  end

  # A run with a finished lead and one agent per status, oldest first.
  defp ended_run!(c, statuses, status \\ "done") do
    {:ok, run} =
      Conversations.create_run(%{
        conversation_id: c.run.conversation_id,
        kind: "swarm",
        prompt: "Compare the libraries",
        status: status,
        started_at: c.t0,
        finished_at: if(status == "done", do: DateTime.add(c.t0, 60))
      })

    lead = node!(%{run_id: run.id, kind: "agent", role: "lead", status: "done", started_at: c.t0})
    {:ok, run} = Conversations.update_run(run, %{root_node_id: lead.id})

    agents =
      for status <- statuses do
        node!(%{
          run_id: run.id,
          parent_id: lead.id,
          kind: "agent",
          role: "sub",
          status: status,
          depth: 1,
          started_at: c.t0,
          finished_at: DateTime.add(c.t0, 30)
        })
      end

    {run, agents}
  end

  defp turn_node!(c),
    do:
      node!(%{
        run_id: c.run.id,
        parent_id: c.lead.id,
        kind: "agent",
        role: "sub",
        name: "turn-review",
        status: "running",
        depth: 1,
        max_turns: 30,
        turn: 3,
        started_at: c.t0
      })

  defp agent_body(state, run_id, node_id),
    do: Enum.find(state.runs[run_id].agents, &(&1["id"] == node_id))

  # The armed refresh ran (it fires 20 ms after the first event).
  defp settled!(backend, tries \\ 200) do
    state = :sys.get_state(backend)

    cond do
      not state.refresh_pending ->
        state

      tries > 0 ->
        receive do
        after
          5 -> settled!(backend, tries - 1)
        end

      true ->
        flunk("the refresh never ran")
    end
  end

  # A refresh nobody armed is a full reload.
  defp full!(backend) do
    settled!(backend)
    send(backend, :refresh_projection)
    :sys.get_state(backend)
  end

  # ---------------------------------------------------------------- fixture

  defp fixture(c, conv) do
    t0 = ~U[2026-09-24 10:00:00.000000Z]
    at = fn s -> DateTime.add(t0, s, :second) end
    worktree = Path.join(c.root, ".swarm_code/worktrees/2404157a/web-review-bd868c6f")

    {:ok, run} =
      Conversations.create_run(%{
        conversation_id: conv.id,
        kind: "swarm",
        prompt: "Review the engine",
        status: "running",
        started_at: t0
      })

    lead =
      node!(%{
        run_id: run.id,
        kind: "agent",
        role: "lead",
        name: "Lead",
        status: "running",
        started_at: t0
      })

    {:ok, run} = Conversations.update_run(run, %{root_node_id: lead.id})

    web =
      node!(%{
        run_id: run.id,
        parent_id: lead.id,
        kind: "agent",
        role: "sub",
        name: "web-review",
        status: "running",
        depth: 1,
        tokens_in: 1_200,
        tokens_out: 300,
        detail: "isolated in swarm/2404157a/web-review-bd868c6f",
        workspace_path: worktree,
        started_at: t0
      })

    data =
      node!(%{
        run_id: run.id,
        parent_id: lead.id,
        kind: "agent",
        role: "sub",
        name: "data-review",
        status: "done",
        depth: 1,
        result:
          "## Summary\n\nFlushes can race the stop in `lib/app/run_server.ex:88`. " <>
            "The fix is in #{worktree}/lib/app/flush.ex:12.\n\n## Findings\n\n" <>
            "1. **High:** a stop during a flush loses the last batch (lib/app/run_server.ex:88).\n" <>
            "2. Minor: the flush timer is never cancelled. See lib/app/flush.ex:12.\n",
        started_at: t0,
        finished_at: at.(40)
      })

    for name <- ["web-review", "data-review"],
        do: op!(run, lead, "spawn_agent", "agent " <> name, t0, nil, "running")

    op!(run, web, "llm", "thinking", at.(0), at.(4), "done")
    op!(run, web, "read_file", "read #{worktree}/lib/app.ex", at.(5), at.(6), "done")
    write = op!(run, web, "edit_file", "edit lib/app.ex", at.(10), at.(14), "done")

    node!(%{
      run_id: run.id,
      parent_id: web.id,
      kind: "op",
      op_type: "run_command",
      title: "run: mix compile",
      status: "done",
      result: "Compiling 3 files\nGenerated app\n\n",
      started_at: at.(15),
      finished_at: at.(20)
    })

    op!(
      run,
      web,
      "run_command",
      "run: mix test test/app_test.exs (in #{worktree})",
      at.(30),
      nil,
      "running"
    )

    checkpoint!(run, write.id, Path.join(worktree, "lib/app.ex"))

    {:ok, consensus} =
      Conversations.create_run(%{
        conversation_id: conv.id,
        kind: "swarm",
        consensus: true,
        consensus_config: %{"rounds" => 3},
        prompt: "Plan it",
        status: "running",
        started_at: t0
      })

    node!(%{
      run_id: consensus.id,
      kind: "agent",
      role: "worker",
      name: "Judge · round 1",
      status: "done",
      result:
        Jason.encode!(%{
          "verdict" => "revise",
          "summary" => "One file is out of scope.",
          "checks" => []
        }),
      started_at: t0,
      finished_at: at.(9)
    })

    {:ok, goal} = Conversations.add_goal(conv.id, "Make the tests green")

    goal_run = fn prompt ->
      {:ok, r} =
        Conversations.create_run(%{
          conversation_id: conv.id,
          kind: "chat",
          goal_id: goal.id,
          prompt: prompt,
          status: "done",
          started_at: t0
        })

      Process.sleep(2)
      r
    end

    goal_1 = goal_run.("iteration one")
    goal_2 = goal_run.("iteration two")

    {:ok, workflow} =
      Conversations.create_run(%{
        conversation_id: conv.id,
        kind: "workflow",
        prompt: "ship",
        status: "running",
        started_at: t0
      })

    %SwarmCode.Domain.Workflows.Run{}
    |> SwarmCode.Domain.Workflows.Run.changeset(%{
      run_id: workflow.id,
      conversation_id: conv.id,
      display_name: "Ship",
      source: "meta = %{}",
      budget: 8,
      max_live: 2,
      phases: ~w(scan implement report),
      phase: "implement"
    })
    |> Repo.insert!()

    node!(%{
      run_id: workflow.id,
      kind: "agent",
      role: "worker",
      name: "implementer",
      status: "running",
      phase: "implement",
      started_at: t0
    })

    %{
      t0: t0,
      run: run,
      lead: lead,
      web: web,
      data: data,
      consensus: consensus,
      goal_1: goal_1,
      goal_2: goal_2,
      workflow: workflow
    }
  end

  defp node!(attrs) do
    {:ok, node} = Conversations.insert_node(attrs)
    node
  end

  defp op!(run, agent, type, title, started, finished, status),
    do:
      node!(%{
        run_id: run.id,
        parent_id: agent.id,
        kind: "op",
        op_type: type,
        title: title,
        status: status,
        started_at: started,
        finished_at: finished
      })

  defp checkpoint!(run, node_id, path) do
    # Desktop pass 78 SAFE-2: `previous_content` is set on the struct, not cast.
    %Checkpoint{
      conversation_id: run.conversation_id,
      run_id: run.id,
      node_id: node_id,
      previous_content: "before"
    }
    |> Checkpoint.changeset(%{
      path: path,
      restorable: true,
      inserted_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
    })
    |> Checkpoint.validate()
    |> Repo.insert!()
  end

  defp agent_detail(backend, scope, run_id, node_id),
    do:
      GenServer.call(
        backend,
        {:service_request, "detail-#{System.unique_integer([:positive])}", scope,
         %ServiceRequest{
           operation: :agent_detail,
           timeout_ms: 5000,
           params: %{"run_id" => run_id, "node_id" => node_id}
         }},
        30000
      )

  defp query(backend, scope, slot),
    do:
      GenServer.call(
        backend,
        {:service_request, "query-#{System.unique_integer([:positive])}", scope,
         %ServiceRequest{
           operation: :query,
           timeout_ms: 5000,
           params: %{
             "slot" => slot,
             "cursor" => nil,
             "direction" => "after",
             "page_size" => 200,
             "byte_limit" => 1_048_576
           }
         }},
        30000
      )
end
