defmodule SwarmCode.Daemon.Service.C75AgentStatusTest do
  @moduledoc """
  pass75 (tasks 111-113): the Summarizer. `AgentStatus` decides when an agent
  gets an AI status line (change gating, debounce, the per-run cap, the
  final call of a stopped agent), which result wins and whether an answer is
  honest; `PersistedBackend` starts one owned task per call, holds the line
  on the agent's wire body and reads the user's cli.json switch inside the
  task. A line is written only for a terminal that is there and draws it, on
  the session's model, and its tokens join the run's totals. No model is
  called: the backend's `work.summarize` is a fake, or the model a loopback one.
  """
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  @moduletag capture_log: true

  alias SwarmCode.Daemon.Service.AgentStatus
  alias SwarmCode.Daemon.Service.PersistedBackend, as: Backend
  alias SwarmCode.Daemon.Service.SessionConfiguration
  alias SwarmCode.Domain.{Cache, Conversations, Engine, Projects, Providers, Repo, Settings}
  alias SwarmCode.Domain.LLM.Gate
  alias SwarmCode.Protocol.{Scope, ServiceRequest}
  alias SwarmCode.Test.LoopbackHTTP, as: HTTP

  @agent %{id: "a", role: "worker", key: 1, stopped?: false}
  @run %{id: "r", status: "running", kind: "swarm"}
  @t0 ~U[2026-09-24 10:00:00.000000Z]
  @line {:ok, "reading the repo", %{input: 0, output: 0}}

  setup_all do
    path = Path.join(System.tmp_dir!(), "c75-status-#{System.unique_integer([:positive])}")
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

    {:ok, project} = Projects.create(%{name: "Status", root_path: root})
    %{project: project, root: root}
  end

  # cli.json lives in the test's own directory; the Summarizer is on here.
  setup c do
    prior_dir = Application.get_env(:swarm_code_daemon, :domain_config_dir)
    prior_on = Application.get_env(:swarm_code_daemon, :summarize_agents)
    Application.put_env(:swarm_code_daemon, :domain_config_dir, c.tmp_dir)
    Application.put_env(:swarm_code_daemon, :summarize_agents, true)
    # A row that says running and has no server is here a run whose server is gone.
    Application.put_env(:swarm_code_daemon, :run_start_wait_ms, 0)

    on_exit(fn ->
      Application.delete_env(:swarm_code_daemon, :run_start_wait_ms)

      if prior_dir,
        do: Application.put_env(:swarm_code_daemon, :domain_config_dir, prior_dir),
        else: Application.delete_env(:swarm_code_daemon, :domain_config_dir)

      if prior_on == nil,
        do: Application.delete_env(:swarm_code_daemon, :summarize_agents),
        else: Application.put_env(:swarm_code_daemon, :summarize_agents, prior_on)
    end)

    :ok
  end

  # ------------------------------------------------------------- decide/4

  describe "decide/4" do
    test "a first call, the same facts, a change inside and after the debounce" do
      assert {:call, s, 1} = AgentStatus.decide(%AgentStatus{}, @agent, @run, 100_000)
      assert {:skip, _} = AgentStatus.decide(s, @agent, @run, 110_000)
      assert {:wait, _, 35_000} = AgentStatus.decide(s, %{@agent | key: 2}, @run, 110_000)
      assert {:call, _, 2} = AgentStatus.decide(s, %{@agent | key: 2}, @run, 145_000)
    end

    test "leads, a plain chat's assistant, ended runs, a spent run and a pending call skip" do
      s = %AgentStatus{}
      assert {:skip, ^s} = AgentStatus.decide(s, %{@agent | role: "lead"}, @run, 0)

      assert {:skip, ^s} =
               AgentStatus.decide(s, %{@agent | role: "assistant"}, %{@run | kind: "chat"}, 0)

      assert {:skip, ^s} = AgentStatus.decide(s, @agent, %{@run | status: "done"}, 0)

      spent = %AgentStatus{calls: %{"r" => 120}}
      assert {:skip, ^spent} = AgentStatus.decide(spent, @agent, @run, 0)

      pending = AgentStatus.started(s, "a", 1, make_ref(), self())
      assert {:skip, ^pending} = AgentStatus.decide(pending, @agent, @run, 0)
    end

    test "a consensus run's assistant is summarised" do
      assert {:call, _, 1} =
               AgentStatus.decide(
                 %AgentStatus{},
                 %{@agent | role: "assistant"},
                 %{@run | kind: "consensus"},
                 0
               )
    end

    test "120 calls of one run stop the next" do
      s =
        Enum.reduce(1..120, %AgentStatus{}, fn i, acc ->
          assert {:call, acc, 1} = AgentStatus.decide(acc, %{@agent | id: "a#{i}"}, @run, 0)
          acc
        end)

      assert s.calls["r"] == 120
      assert {:skip, _} = AgentStatus.decide(s, %{@agent | id: "a121"}, @run, 0)
    end

    test "a call that never went out gives back its place among the 120" do
      ref = make_ref()
      s = %AgentStatus{calls: %{"r" => 119, "other" => 5}, call_runs: ["r", "other"]}
      {:call, s, 1} = AgentStatus.decide(s, @agent, @run, 0)
      s = AgentStatus.started(s, "a", 1, ref, self())
      assert {:skip, _} = AgentStatus.decide(s, %{@agent | id: "b"}, @run, 0)

      s = AgentStatus.withdraw(s, ref, "a", "r")
      assert s.calls == %{"r" => 119, "other" => 5}
      assert {:call, s, 2} = AgentStatus.decide(s, @agent, @run, 0)
      assert s.calls["r"] == 120

      # The count of a run that is not among the newest any more is gone.
      assert AgentStatus.withdraw(s, make_ref(), "a", "old").calls == s.calls
    end

    test "a stopped agent gets one final call, loses its held line and is frozen" do
      ref = make_ref()
      {:call, s, 1} = AgentStatus.decide(%AgentStatus{}, @agent, @run, 0)
      s = AgentStatus.started(s, "a", 1, ref, self())
      {:changed, s} = AgentStatus.settle(s, ref, "a", 1, {:ok, "reading the repo"})
      assert AgentStatus.summary(s, "a") == {"reading the repo", 1}

      stopped = %{@agent | key: 2, stopped?: true}
      assert {:call, s, 2} = AgentStatus.decide(s, stopped, @run, 50_000)
      assert AgentStatus.summary(s, "a") == {nil, nil}
      assert MapSet.member?(s.frozen, "a")
      assert {:skip, _} = AgentStatus.decide(s, %{stopped | key: 3}, @run, 200_000)
    end

    test "the call counts keep at most 64 runs" do
      s =
        Enum.reduce(1..65, %AgentStatus{}, fn i, acc ->
          {:call, acc, 1} =
            AgentStatus.decide(acc, %{@agent | id: "a#{i}"}, %{@run | id: "r#{i}"}, 0)

          acc
        end)

      assert map_size(s.calls) == 64
      assert length(s.call_runs) == 64
      refute Map.has_key?(s.calls, "r1")
      assert hd(s.call_runs) == "r65"
    end
  end

  # ------------------------------------------------------------ fact_key/3

  describe "fact_key/3" do
    setup do
      node = %{status: "running"}
      op = op("o1", "read_file", "done", @t0, DateTime.add(@t0, 2, :second))
      %{node: node, ops: [op], at: DateTime.to_unix(DateTime.add(@t0, 5, :second), :millisecond)}
    end

    test "the same facts give the same key; a newly finished op changes it", c do
      key = AgentStatus.fact_key(c.node, c.ops, c.at)
      assert AgentStatus.fact_key(c.node, c.ops, c.at) == key

      newer = op("o2", "edit_file", "done", @t0, DateTime.add(@t0, 3, :second))
      refute AgentStatus.fact_key(c.node, [newer | c.ops], c.at) == key
    end

    test "tokens and the turn are not part of it", c do
      key = AgentStatus.fact_key(c.node, c.ops, c.at)
      assert AgentStatus.fact_key(Map.put(c.node, :tokens_in, 999), c.ops, c.at) == key
      assert AgentStatus.fact_key(Map.put(c.node, :turn, 7), c.ops, c.at) == key
    end

    test "crossing into quiet changes it", c do
      assert AgentStatus.fact_key(c.node, c.ops, c.at + 59_000) !=
               AgentStatus.fact_key(c.node, c.ops, c.at + 61_000)
    end
  end

  # -------------------------------------------------------------- accept/2

  test "accept/2 keeps a short honest line and rejects the rest" do
    notes = AgentStatus.notes(%{title: "Build check", name: "b", prompt_head: "check it"}, [])
    assert AgentStatus.accept("Reading the repo.", notes) == {:ok, "reading the repo"}
    assert AgentStatus.accept("checking lib/foo.ex for imports", notes) == :reject
    assert AgentStatus.accept("one two three four five six seven eight", notes) == :reject
    assert AgentStatus.accept("", notes) == :reject
  end

  # ------------------------------------------------------ settle / summary

  describe "settle/5 and summary/2" do
    setup do
      ref = make_ref()
      s = AgentStatus.started(%AgentStatus{}, "a", 1, ref, self())
      %{s: s, ref: ref}
    end

    test "a new line changes the body; an older one does not", c do
      assert {:changed, s} = AgentStatus.settle(c.s, c.ref, "a", 1, {:ok, "reading the repo"})
      assert AgentStatus.summary(s, "a") == {"reading the repo", 1}
      assert s.pending == %{} and s.refs == %{}

      newer = make_ref()
      s = AgentStatus.started(s, "a", 2, newer, self())
      assert {:changed, s} = AgentStatus.settle(s, newer, "a", 2, {:ok, "checking the tests"})

      older = make_ref()
      s = AgentStatus.started(s, "a", 1, older, self())
      assert {:unchanged, s} = AgentStatus.settle(s, older, "a", 1, {:ok, "late line"})
      assert AgentStatus.summary(s, "a") == {"checking the tests", 2}
    end

    test "a rejected or failed call changes nothing", c do
      assert {:unchanged, s} = AgentStatus.settle(c.s, c.ref, "a", 1, :reject)
      assert AgentStatus.summary(s, "a") == {nil, nil}
      assert s.pending == %{}

      s = AgentStatus.started(s, "a", 2, c.ref, self())
      assert {:unchanged, s} = AgentStatus.settle(s, c.ref, "a", 2, {:error, :boom})
      assert MapSet.member?(s.logged, "a")
      assert AgentStatus.summary(s, "a") == {nil, nil}
    end

    test "the held line stays after a newer decision", c do
      {:changed, s} = AgentStatus.settle(c.s, c.ref, "a", 1, {:ok, "reading the repo"})
      {:call, s, _seq} = AgentStatus.decide(s, %{@agent | key: 9}, @run, 0)
      assert AgentStatus.summary(s, "a") == {"reading the repo", 1}
    end

    test "retain/3 drops an unlisted agent's line and keeps the call counts", c do
      {:changed, s} = AgentStatus.settle(c.s, c.ref, "a", 1, {:ok, "reading the repo"})
      {:call, s, _} = AgentStatus.decide(s, %{@agent | id: "b"}, @run, 0)
      s = AgentStatus.retain(s, ["b"], :no_supervisor_needed)
      assert AgentStatus.summary(s, "a") == {nil, nil}
      assert s.calls == %{"r" => 1}
      assert Map.keys(s.keys) == ["b"]
    end

    # cli75 W review (W-6): retain/3 ends the unlisted agent's call only, and a
    # cancelled call's late answer is not a line.
    test "retain/3 ends only an unlisted agent's call in flight" do
      sup = start_supervised!(Task.Supervisor)
      [a, b] = for _ <- 1..2, do: Task.Supervisor.async_nolink(sup, &hold/0)
      ma = Process.monitor(a.pid)
      mb = Process.monitor(b.pid)

      s =
        %AgentStatus{}
        |> AgentStatus.started("a", 1, a.ref, a.pid)
        |> AgentStatus.started("b", 1, b.ref, b.pid)
        |> AgentStatus.retain(["a"], sup)

      assert_receive {:DOWN, ^mb, :process, _, _}
      refute_receive {:DOWN, ^ma, :process, _, _}, 100
      assert s.pending == %{"a" => {1, a.ref, a.pid}}
      assert s.refs == %{a.ref => "a"}
    end

    test "a cancelled call's late answer changes nothing" do
      sup = start_supervised!(Task.Supervisor)
      task = Task.Supervisor.async_nolink(sup, &hold/0)
      s = AgentStatus.started(%AgentStatus{}, "a", 1, task.ref, task.pid)
      s = AgentStatus.cancel(s, ["a"], sup)
      assert s.pending == %{} and s.refs == %{}

      assert {:unchanged, s} = AgentStatus.settle(s, task.ref, "a", 1, {:ok, "late line"})
      assert AgentStatus.summary(s, "a") == {nil, nil}
      assert s.refs == %{}
    end
  end

  # ------------------------------------------------------ notes / request

  test "notes/2 bounds the task, the events and the result" do
    ops =
      for i <- 1..12,
          do:
            op(
              "o#{String.pad_leading("#{i}", 2, "0")}",
              "read_file",
              "done",
              DateTime.add(@t0, i, :second),
              DateTime.add(@t0, i, :second)
            )

    node = %{
      title: "",
      name: "build-verify",
      prompt_head: String.duplicate("t", 500),
      result_head: String.duplicate("r", 900)
    }

    notes = AgentStatus.notes(node, ops)
    assert notes.title == "build-verify"
    assert String.length(notes.task) == 300
    assert length(notes.events) == 9
    assert hd(notes.events) == "read o05"
    assert List.last(notes.events) == "result: " <> String.duplicate("r", 400)
  end

  test "notes/2 leaves out the text of a call that waits for approval" do
    waits = op("o1", "mcp__docker__create", "awaiting_approval", @t0, nil)
    runs = op("o2", "read_file", "running", @t0, nil)

    ops =
      for {op, detail} <- [{waits, "docker: create\nenv.KEY: abc123"}, {runs, "12 lines"}],
          do: Map.put(op, :detail, detail)

    notes = AgentStatus.notes(%{title: "T", name: "t", prompt_head: "task"}, ops)
    assert [waiting, running] = notes.events
    refute waiting =~ "abc123"
    assert running =~ " — 12 lines"
  end

  test "request/2 is small, cold, bounded and low effort on Anthropic only" do
    notes = AgentStatus.notes(%{title: "T", name: "t", prompt_head: "task"}, [])

    for {kind, effort} <- [{"anthropic", "low"}, {"openai", nil}] do
      request = AgentStatus.request(notes, %{provider: %{kind: kind}, model: "m"})
      assert request.max_tokens == 2048
      assert request.temperature == 0.0
      assert request.deadline_ms == 10_000
      assert request.effort == effort
    end
  end

  # ------------------------------------------------------------ the backend

  describe "the backend" do
    setup c do
      Cache.clear()
      {:ok, conv} = Conversations.create(c.project.id)

      {:ok, provider} =
        Providers.create(%{
          name: "c75-summary-#{conv.id}",
          kind: "openai_compatible",
          base_url: "http://127.0.0.1:9/v1",
          models: ["fixture"],
          default_model: "fixture"
        })

      {:ok, _} =
        Conversations.update(conv, %{chat_provider_id: provider.id, chat_model: "fixture"})

      {:ok, run} =
        Conversations.create_run(%{
          conversation_id: conv.id,
          kind: "swarm",
          prompt: "Review the engine",
          status: "running",
          started_at: DateTime.add(DateTime.utc_now(), -60, :second)
        })

      lead =
        node!(%{
          run_id: run.id,
          kind: "agent",
          role: "lead",
          name: "Lead",
          status: "running",
          started_at: DateTime.add(DateTime.utc_now(), -60, :second)
        })

      {:ok, run} = Conversations.update_run(run, %{root_node_id: lead.id})

      sub =
        node!(%{
          run_id: run.id,
          parent_id: lead.id,
          kind: "agent",
          role: "worker",
          name: "build-verify",
          title: "Build check",
          prompt: "Check that the build passes",
          status: "running",
          depth: 1,
          max_turns: 30,
          turn: 3,
          started_at: DateTime.add(DateTime.utc_now(), -50, :second)
        })

      node!(%{
        run_id: run.id,
        parent_id: sub.id,
        kind: "op",
        op_type: "read_file",
        title: "read the repo",
        status: "done",
        started_at: DateTime.add(DateTime.utc_now(), -12, :second),
        finished_at: DateTime.add(DateTime.utc_now(), -10, :second)
      })

      on_exit(fn -> Engine.stop_all(conv.id) end)

      %{
        conv: conv,
        run: run,
        lead: lead,
        sub: sub,
        scope: %Scope{kind: :conversation, id: conv.id, generation: 1}
      }
    end

    test "a call's line reaches the agent's body once; a token tick starts no call", c do
      backend = backend!(c, @line)
      full!(backend)
      assert_receive {:notes, %{title: "Build check", events: ["read the repo"]}}, 5_000

      until!(backend, &(AgentStatus.summary(&1.agent_status, c.sub.id) != {nil, nil}))
      state = full!(backend)

      agents = agents(backend, c.scope)
      assert agents[c.sub.id]["summary"] == "reading the repo"
      assert agents[c.sub.id]["summary_rev"] == 1
      assert agents[c.lead.id]["summary"] == nil
      assert Map.has_key?(state.agent_status.timers, c.sub.id)

      Conversations.update_node_fields(c.sub.id, tokens_in: 999)
      full!(backend)
      refute_receive {:notes, _}, 200
    end

    test "a failed call leaves no line and the backend answers", c do
      backend = backend!(c, {:error, :boom})
      full!(backend)
      assert_receive {:notes, _}, 5_000

      until!(backend, &(&1.agent_status.pending == %{}))
      full!(backend)
      assert agents(backend, c.scope)[c.sub.id]["summary"] == nil
      assert %{agent_status: %AgentStatus{}} = :sys.get_state(backend)
    end

    test "cli.json's agent_summaries false keeps the model silent", c do
      File.write!(Path.join(c.tmp_dir, "cli.json"), ~s({"agent_summaries": false}))
      backend = backend!(c, @line)
      full!(backend)
      until!(backend, &(&1.agent_status.pending == %{}))
      refute_receive {:notes, _}, 200

      full!(backend)
      assert agents(backend, c.scope)[c.sub.id]["summary"] == nil
    end

    # Runs in frames: the panel says what an agent writes now; the Summarizer
    # does not read it, so it is asked no more often and about nothing else.
    test "the text of an open model call starts no call and is in no notes", c do
      call =
        node!(%{
          run_id: c.run.id,
          parent_id: c.sub.id,
          kind: "op",
          op_type: "llm",
          title: "thinking",
          status: "running",
          started_at: DateTime.add(DateTime.utc_now(), -2, :second)
        })

      backend = backend!(c, @line)
      full!(backend)
      assert_receive {:notes, notes}, 5_000
      until!(backend, &(&1.agent_status.pending == %{}))
      asked = full!(backend).agent_status

      for text <- ["The build passes. The", "The build passes. The docs do not. No"] do
        send(backend, {:nodes_patch, c.run.id, [{call.id, %{detail: text}}]})
        until!(backend, &(not &1.refresh_pending))
      end

      assert agents(backend, c.scope)[c.sub.id]["now"] == "The docs do not."

      assert Map.take(full!(backend).agent_status, [:keys, :seq, :calls]) ==
               Map.take(asked, [:keys, :seq, :calls])

      refute_receive {:notes, _}, 200

      # Asked anew it reads what it read before.
      :sys.replace_state(backend, &%{&1 | agent_status: %AgentStatus{}})
      full!(backend)
      assert_receive {:notes, ^notes}, 5_000
    end

    # cli75 W review (W-1, W-6): a query's page is not the service's
    # projection, so it ends no call of an agent outside the page.
    test "a page query keeps the call in flight of an agent outside the page", c do
      backend =
        backend_with!(c, fn _notes, _model, _seen? ->
          receive do
            :go -> {:ok, "reading the repo", %{input: 0, output: 0}}
          end
        end)

      full!(backend)
      state = until!(backend, &Map.has_key?(&1.agent_status.pending, c.sub.id))
      {1, _ref, pid} = state.agent_status.pending[c.sub.id]
      monitor = Process.monitor(pid)

      {:ok, _later} =
        Conversations.create_run(%{
          conversation_id: c.conv.id,
          kind: "chat",
          prompt: "A later turn",
          status: "done",
          started_at: DateTime.utc_now()
        })

      assert {:ok, %{"value" => page}} = query(backend, c.scope, "workspace", 1)
      refute Enum.any?(page["agents"], &(&1["id"] == c.sub.id))

      refute_receive {:DOWN, ^monitor, :process, _, _}, 200
      assert {1, _ref, ^pid} = :sys.get_state(backend).agent_status.pending[c.sub.id]

      send(pid, :go)

      until!(
        backend,
        &(AgentStatus.summary(&1.agent_status, c.sub.id) == {"reading the repo", 1})
      )
    end

    # cli75 W review (W-2): only the agent's current timer runs the decision;
    # a replaced or cancelled one that still delivers is ignored.
    test "a stale status timer leaves the armed one in place", c do
      backend = backend!(c, @line)
      full!(backend)
      assert_receive {:notes, _}, 5_000

      state =
        until!(backend, fn s ->
          s.agent_status.pending == %{} and Map.has_key?(s.agent_status.timers, c.sub.id)
        end)

      armed = state.agent_status.timers[c.sub.id]
      send(backend, {:timeout, make_ref(), {:agent_status_due, c.sub.id}})
      assert :sys.get_state(backend).agent_status.timers[c.sub.id] == armed
    end

    # cli75 W review (W-3): a lead is never summarised, so it gets no quiet
    # timer however fresh its last operation is.
    test "a lead with a fresh operation gets no quiet timer", c do
      node!(%{
        run_id: c.run.id,
        parent_id: c.lead.id,
        kind: "op",
        op_type: "read_file",
        title: "plan the review",
        status: "done",
        started_at: DateTime.add(DateTime.utc_now(), -6, :second),
        finished_at: DateTime.add(DateTime.utc_now(), -5, :second)
      })

      backend = backend!(c, @line)
      full!(backend)
      assert_receive {:notes, _}, 5_000
      state = until!(backend, &(&1.agent_status.pending == %{}))
      state = if state.refresh_pending, do: full!(backend), else: state

      assert Map.has_key?(state.agent_status.timers, c.sub.id)
      refute Map.has_key?(state.agent_status.timers, c.lead.id)
    end

    test "nobody there: no call; a terminal that comes starts the lines, also again", c do
      test = self()

      backend =
        unwatched!(c,
          work: %{
            summarize: fn notes, _model, _seen? ->
              send(test, {:notes, notes})
              @line
            end
          }
        )

      state = full!(backend)
      assert state.agent_status.calls == %{}
      assert state.agent_status.timers == %{}
      refute_receive {:notes, _}, 200

      client = client!(backend, c.scope)
      assert_receive {:notes, _}, 5_000

      until!(backend, &(AgentStatus.summary(&1.agent_status, c.sub.id) != {nil, nil}))
      leave!(backend, client)
      news!(c, backend)
      full!(backend)

      # A timer armed while the terminal was there starts nothing either.
      armed = :sys.get_state(backend).agent_status.timers[c.sub.id]
      send(backend, {:timeout, armed, {:agent_status_due, c.sub.id}})
      assert :sys.get_state(backend).agent_status.calls == %{c.run.id => 1}
      refute_receive {:notes, _}, 200

      # The line it had is still there, and the next one comes by itself.
      assert agents(backend, c.scope)[c.sub.id]["summary"] == "reading the repo"
      client!(backend, c.scope)
      assert_receive {:notes, %{events: ["read the repo", "read the tests"]}}, 5_000
    end

    test "a client that draws no lines pays for none; the next that does gets them", c do
      test = self()

      backend =
        unwatched!(c,
          agent_lines: false,
          work: %{
            summarize: fn notes, _model, _seen? ->
              send(test, {:notes, notes})
              @line
            end
          }
        )

      client = client!(backend, c.scope)
      full!(backend)
      refute_receive {:notes, _}, 200

      # `ncode serve` gives the same service to a full screen.
      leave!(backend, client)
      Backend.agent_lines(backend, true)
      client!(backend, c.scope)
      assert_receive {:notes, _}, 5_000
    end

    test "a line is asked of the session's model, and its tokens join the run's", c do
      session_model!(c)
      {:ok, _} = Conversations.update_run(c.run, %{tokens_in: 100, tokens_out: 10, cost_usd: 0.5})

      backend = unwatched!(c, [])
      client!(backend, c.scope)
      assert_receive {:http_request, 1, %{body: body}}, 5_000
      assert Jason.decode!(body)["model"] == "session-model"

      until!(backend, &(AgentStatus.summary(&1.agent_status, c.sub.id) != {nil, nil}))

      # The panel's figures follow, and the totals alone ask for no new line.
      until!(backend, &(&1.runs[c.run.id].tokens_in == 2_100))
      run = Conversations.get_run(c.run.id)
      assert {run.tokens_in, run.tokens_out} == {2_100, 510}
      assert_in_delta run.cost_usd, 0.504, 1.0e-9
      refute_receive {:http_request, _, _}, 200
    end

    test "a line that is thrown away was paid for all the same", c do
      backend =
        backend!(c, {:ok, "reading the files of 14 folders", %{input: 30, output: 7}})

      assert_receive {:notes, _}, 5_000
      until!(backend, &(&1.runs[c.run.id].tokens_in == 30 and &1.agent_status.pending == %{}))
      assert agents(backend, c.scope)[c.sub.id]["summary"] == nil
      run = Conversations.get_run(c.run.id)
      assert {run.tokens_in, run.tokens_out} == {30, 7}
    end

    # A connection drops its watches first when its terminal closes, and ends
    # only after the requests still in flight were answered.
    test "a connection without a watch pays for no line until it watches again", c do
      test = self()

      backend =
        unwatched!(c,
          work: %{
            summarize: fn notes, _model, _seen? ->
              send(test, {:notes, notes})
              @line
            end
          }
        )

      client = client!(backend, c.scope)
      assert_receive {:notes, _}, 5_000
      until!(backend, &(AgentStatus.summary(&1.agent_status, c.sub.id) != {nil, nil}))

      send(client, :unwatch)
      until!(backend, &(&1.watches == %{}))
      news!(c, backend)
      state = full!(backend)
      assert Map.has_key?(state.clients, client)
      refute_receive {:notes, _}, 200

      send(client, :watch)
      assert_receive {:notes, %{events: ["read the repo", "read the tests"]}}, 5_000
    end

    test "a call that had to wait goes out only if a terminal is still there", c do
      provider = session_model!(c)
      prior = Application.get_env(:swarm_code_daemon, :llm_max_concurrent_per_provider)
      Application.put_env(:swarm_code_daemon, :llm_max_concurrent_per_provider, 1)

      on_exit(fn ->
        if prior,
          do: Application.put_env(:swarm_code_daemon, :llm_max_concurrent_per_provider, prior),
          else: Application.delete_env(:swarm_code_daemon, :llm_max_concurrent_per_provider)
      end)

      {:ok, slot} = Gate.acquire(provider.id)
      waiting? = fn _state -> match?(%{waiting: 1}, Gate.stats()[provider.id]) end

      backend = unwatched!(c, [])
      client = client!(backend, c.scope)
      until!(backend, waiting?)

      # One terminal goes and another comes: the call keeps its place.
      leave!(backend, client)
      client = client!(backend, c.scope)
      full!(backend)
      assert waiting?.(nil)

      # Whoever watches another run only does not see the line either.
      leave!(backend, client)
      client!(backend, other_run!(c), "inspector")
      Gate.release(slot)
      until!(backend, &(&1.agent_status.pending == %{}))
      refute_receive {:http_request, _, _}, 200

      # The same facts get their line from the next terminal, at once; only the
      # call that went out counts among those of the run.
      client!(backend, c.scope)
      assert_receive {:http_request, 1, _}, 5_000
      assert :sys.get_state(backend).agent_status.calls == %{c.run.id => 1}

      until!(
        backend,
        &match?({"reading the repo", _}, AgentStatus.summary(&1.agent_status, c.sub.id))
      )
    end

    # Between two attempts of a call its last watch can go; the agent's next step
    # asks for a line anyway.
    test "a line is asked for once: a call that failed is not repeated", c do
      session_model!(c, fn socket, _request, _index -> HTTP.respond(socket, 500, "") end)
      prior = Application.get_env(:swarm_code_daemon, :llm_retry_sleep)
      Application.put_env(:swarm_code_daemon, :llm_retry_sleep, fn _ms -> :ok end)

      on_exit(fn ->
        if prior,
          do: Application.put_env(:swarm_code_daemon, :llm_retry_sleep, prior),
          else: Application.delete_env(:swarm_code_daemon, :llm_retry_sleep)
      end)

      backend = unwatched!(c, [])
      client!(backend, c.scope)
      assert_receive {:http_request, 1, _}, 5_000
      until!(backend, &(&1.agent_status.pending == %{}))
      refute_receive {:http_request, _, _}, 200

      news!(c, backend)
      full!(backend)
      assert_receive {:http_request, 2, _}, 5_000
    end

    # A server that refuses a field of the request is asked again without it.
    for {kind, field, refusal} <- [
          {"openai_compatible", "temperature", "Unsupported value: 'temperature'"},
          {"anthropic", "thinking", "thinking: Extra inputs are not permitted"}
        ] do
      @tag kind: kind, field: field, refusal: refusal
      test "#{kind}: a refused call is not repeated when its last terminal has gone", c do
        test = self()
        session_model!(c, &refuse_when_told(test, &1, &2, &3, c.refusal), c.kind)
        backend = unwatched!(c, [])
        client = client!(backend, c.scope)
        assert_receive {:http_request, 1, %{body: body}}, 5_000
        assert Map.has_key?(Jason.decode!(body), c.field)

        leave!(backend, client)
        assert_receive {:refusing, server}, 5_000
        send(server, :refuse)
        until!(backend, &(&1.agent_status.pending == %{}))
        refute_receive {:http_request, _, _}, 200

        # What the server refused is known by now.
        client!(backend, c.scope)
        assert_receive {:http_request, 2, %{body: body}}, 5_000
        refute Map.has_key?(Jason.decode!(body), c.field)
      end
    end

    test "a refused call is repeated for a terminal that is still there", c do
      test = self()
      refusal = "Unsupported value: 'temperature'"
      session_model!(c, &refuse_when_told(test, &1, &2, &3, refusal))
      backend = unwatched!(c, [])
      client!(backend, c.scope)
      assert_receive {:refusing, server}, 5_000
      send(server, :refuse)
      assert_receive {:http_request, 2, _}, 5_000

      until!(
        backend,
        &match?({"reading the repo", _}, AgentStatus.summary(&1.agent_status, c.sub.id))
      )

      assert :sys.get_state(backend).agent_status.calls == %{c.run.id => 1}
    end

    test "who opens one run pays for the lines of that run's agents only", c do
      test = self()

      backend =
        unwatched!(c,
          work: %{
            summarize: fn notes, _model, _seen? ->
              send(test, {:notes, notes})
              @line
            end
          }
        )

      client!(backend, other_run!(c), "inspector")
      state = full!(backend)
      assert state.agent_status.calls == %{}
      assert state.agent_status.timers == %{}
      refute_receive {:notes, _}, 200

      client!(backend, %Scope{kind: :run, id: c.run.id, generation: 1}, "inspector")
      assert_receive {:notes, %{title: "Build check"}}, 5_000
    end

    test "tokens without a price leave the cost of an ended run as it was", c do
      {:ok, _} = Settings.update(%{pricing: %{"priced" => %{"input" => 1.0, "output" => 4.0}}})
      Engine.Events.subscribe(c.conv.id)
      run = fn -> Conversations.get_run(c.run.id) end

      assert :ok = AgentStatus.bill(c.run.id, "unpriced", %{input: 30, output: 7})
      assert %{tokens_in: 30, tokens_out: 7, cost_usd: nil} = run.()
      # The panel's figures follow.
      assert_receive {:run_totals, id, %{tokens_in: 30, tokens_out: 7, cost_usd: nil}}
      assert id == c.run.id

      assert :ok = AgentStatus.bill(c.run.id, "priced", %{input: 2_000, output: 500})
      assert :ok = AgentStatus.bill(c.run.id, "unpriced", %{input: 1, output: 1})
      assert %{tokens_in: 2_031, tokens_out: 508, cost_usd: cost} = run.()
      assert_in_delta cost, 0.004, 1.0e-9

      # A run that is gone, as a deleted conversation's is.
      assert :ok = AgentStatus.bill(Ecto.UUID.generate(), "unpriced", %{input: 1, output: 1})
    end
  end

  # ---------------------------------------------------------------- helpers

  # A session started with `--model`, on a loopback model that answers one line;
  # the conversation itself still names another one.
  defp session_model!(c, answer \\ &answer_line/3, kind \\ "openai_compatible") do
    prior = Application.get_env(:swarm_code_daemon, :llm_providers)

    Application.put_env(:swarm_code_daemon, :llm_providers, %{
      "openai_compatible" => SwarmCode.Domain.LLM.OpenAI,
      "anthropic" => SwarmCode.Domain.LLM.Anthropic
    })

    server = HTTP.start(answer)

    on_exit(fn ->
      HTTP.stop(server)
      SessionConfiguration.clear_override()
      Application.delete_env(:swarm_code_daemon, :session_model_override)

      if prior,
        do: Application.put_env(:swarm_code_daemon, :llm_providers, prior),
        else: Application.delete_env(:swarm_code_daemon, :llm_providers)
    end)

    {:ok, asked} =
      Providers.create(%{
        name: "c75-session-#{c.conv.id}",
        kind: kind,
        base_url: server.url <> "/v1",
        models: ["session-model"],
        default_model: "session-model"
      })

    Application.put_env(:swarm_code_daemon, :session_model_override, %{
      provider_id: asked.id,
      model: "session-model",
      source: :flag
    })

    {:ok, _} =
      Settings.update(%{pricing: %{"session-model" => %{"input" => 1.0, "output" => 4.0}}})

    asked
  end

  # The first call is refused as soon as the test says so.
  defp refuse_when_told(test, socket, _request, 1, refusal) do
    send(test, {:refusing, self()})
    receive(do: (:refuse -> :ok))
    HTTP.respond(socket, 400, Jason.encode!(%{"error" => %{"message" => refusal}}))
  end

  defp refuse_when_told(_test, socket, request, index, _refusal),
    do: answer_line(socket, request, index)

  defp answer_line(socket, _request, _index) do
    HTTP.stream(socket, [
      HTTP.sse(%{
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{"content" => "reading the repo"},
            "finish_reason" => "stop"
          }
        ]
      }),
      HTTP.sse(%{
        "choices" => [],
        "usage" => %{"prompt_tokens" => 2_000, "completion_tokens" => 500}
      })
    ])
  end

  defp hold do
    receive do
      :never -> :ok
    end
  end

  defp op(id, type, status, started, finished),
    do: %{
      id: id,
      op_type: type,
      status: status,
      title: "read " <> id,
      detail: nil,
      started_at: started,
      finished_at: finished,
      inserted_at: started
    }

  defp node!(attrs) do
    {:ok, node} = Conversations.insert_node(attrs)
    node
  end

  defp backend!(c, answer) do
    test_pid = self()

    backend_with!(c, fn notes, _model, _seen? ->
      send(test_pid, {:notes, notes})
      answer
    end)
  end

  # With a terminal that watches it.
  defp backend_with!(c, summarize) do
    backend = unwatched!(c, work: %{summarize: summarize})
    client!(backend, c.scope)
    backend
  end

  defp unwatched!(c, extra) do
    start_supervised!(
      {Backend,
       [
         mode: :persisted,
         repo: Repo,
         project_root: c.root,
         project_id: c.project.id,
         conversation_id: c.conv.id,
         source_epoch: Ecto.UUID.generate()
       ] ++ extra}
    )
  end

  # Another run of the conversation, as the scope of who has it open.
  defp other_run!(c) do
    {:ok, run} =
      Conversations.create_run(%{
        conversation_id: c.conv.id,
        kind: "swarm",
        prompt: "Review the docs",
        status: "running",
        started_at: DateTime.utc_now()
      })

    %Scope{kind: :run, id: run.id, generation: 1}
  end

  # A terminal's connection: it watches the conversation, or the run it opened,
  # until it leaves, and can be told to drop its watch and to watch again.
  defp client!(backend, scope, slot \\ "workspace") do
    test = self()
    ref = make_ref()

    watch = %ServiceRequest{
      operation: :watch,
      timeout_ms: 5_000,
      params: %{
        "watch_ref" => "ws",
        "slot" => slot,
        "page_size" => 50,
        "byte_limit" => 262_144
      }
    }

    client =
      start_supervised!(
        {Task,
         fn ->
           send(test, {ref, watch!(backend, scope, watch)})
           connected(backend, scope, watch)
         end},
        id: {:client, ref}
      )

    assert_receive {^ref, :watch}, 30_000
    client
  end

  defp watch!(backend, scope, watch) do
    elem(GenServer.call(backend, {:service_watch, self(), "w-ws", scope, watch}, 30_000), 0)
  end

  defp connected(backend, scope, watch) do
    receive do
      :leave ->
        :ok

      :unwatch ->
        send(backend, {:service_unwatch, self(), "ws"})
        connected(backend, scope, watch)

      :watch ->
        :watch = watch!(backend, scope, watch)
        connected(backend, scope, watch)
    end
  end

  defp leave!(backend, client) do
    monitor = Process.monitor(client)
    send(client, :leave)
    assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
    until!(backend, &(&1.clients == %{} and &1.watches == %{}))
  end

  # The agent finished another call, long enough after its last line.
  defp news!(c, backend) do
    node!(%{
      run_id: c.run.id,
      parent_id: c.sub.id,
      kind: "op",
      op_type: "read_file",
      title: "read the tests",
      status: "done",
      started_at: DateTime.add(DateTime.utc_now(), -2, :second),
      finished_at: DateTime.add(DateTime.utc_now(), -1, :second)
    })

    :sys.replace_state(backend, fn state ->
      %{state | agent_status: %{state.agent_status | last_call_ms: %{}}}
    end)
  end

  # The armed refresh ran, then a full reload.
  defp full!(backend) do
    until!(backend, &(not &1.refresh_pending))
    send(backend, :refresh_projection)
    :sys.get_state(backend)
  end

  defp until!(backend, check, tries \\ 400) do
    state = :sys.get_state(backend)

    cond do
      check.(state) ->
        state

      tries > 0 ->
        receive do
        after
          5 -> until!(backend, check, tries - 1)
        end

      true ->
        flunk("the backend never reached the expected state")
    end
  end

  defp agents(backend, scope) do
    assert {:ok, %{"value" => workspace}} = query(backend, scope, "workspace")
    Map.new(workspace["agents"], &{&1["id"], &1})
  end

  defp query(backend, scope, slot, page_size \\ 200),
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
             "page_size" => page_size,
             "byte_limit" => 1_048_576
           }
         }},
        30000
      )
end
