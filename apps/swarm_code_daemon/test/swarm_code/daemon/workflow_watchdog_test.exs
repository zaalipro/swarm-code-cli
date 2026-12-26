defmodule SwarmCode.Daemon.WorkflowWatchdogTest do
  @moduledoc """
  Workflows that paused because their provider did not answer come back by
  themselves while the storage's owner has the watchdog: with their own
  approval mode, told to the sessions, and never once a close has begun.
  """
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias SwarmCode.Daemon.Service.{AgentStatus, LiveRuns, Rewind}
  alias SwarmCode.Daemon.WorkflowWatchdog
  alias SwarmCode.Domain.{Conversations, Engine, Providers, Repo, Settings, Workflows}
  alias SwarmCode.Domain.Engine.{Events, RunServer, RunSupervisor}
  alias SwarmCode.Domain.Workflows.Run, as: WorkflowRun
  alias SwarmCode.Domain.Workflows.Runner.Watchdog
  alias SwarmCode.Protocol.{Scope, ServiceRequest}
  alias SwarmCode.Test.C020Backend, as: Fixture
  alias SwarmCode.Test.LoopbackHTTP, as: HTTP

  @source ~S"""
  meta = %{name: "ship", description: "Fixture"}
  agent("Do the work", capability: :read)
  complete("shipped")
  """

  setup c do
    world = Fixture.setup_world("workflow-watchdog", pool_size: c[:pool_size] || 1)
    {:ok, shown} = Conversations.create(world.project.id)
    {:ok, other} = Conversations.create(world.project.id)

    on_exit(fn ->
      Application.delete_env(:swarm_code_daemon, :workflow_run_starter)
      WorkflowWatchdog.stop()
    end)

    %{world: world, shown: shown, other: other}
  end

  defp parked!(conversation, fields \\ %{}) do
    {:ok, run} =
      Conversations.create_run(%{
        conversation_id: conversation.id,
        kind: "workflow",
        prompt: "ship",
        status: "paused",
        started_at: DateTime.utc_now()
      })

    %WorkflowRun{}
    |> WorkflowRun.changeset(
      Map.merge(
        %{
          run_id: run.id,
          conversation_id: conversation.id,
          display_name: "Ship",
          source: @source,
          scope: "adhoc",
          budget: 8,
          max_live: 2,
          pause_kind: "infrastructure",
          pause_message: "The model provider could not be reached."
        },
        fields
      )
    )
    |> WorkflowRun.put_approval_override("read_only")
    |> Repo.insert!()

    run.id
  end

  # Every resume of the test asks this instead of starting a run.
  defp starter(fun), do: Application.put_env(:swarm_code_daemon, :workflow_run_starter, fun)

  defp start_counting(test) do
    starter(fn payload ->
      send(test, {:started, payload.run.id})
      {:ok, test}
    end)
  end

  # Every resume stops where its run is taken and has no process yet, until it is
  # told to go on; then the run starts as it always does.
  defp start_held(test) do
    starter(fn payload ->
      send(test, {:starting, payload.run.id, self()})
      receive(do: (:go_on -> :ok))
      RunSupervisor.start_run(payload)
    end)
  end

  # A parked run the message of `conversation` launched, on a model that never answers.
  defp launched!(c) do
    {conversation, _provider, _server} = Fixture.provider!(c.world, c.other, fn _ -> :hang end)
    on_exit(fn -> Engine.stop_all(conversation.id) end)
    run_id = parked!(conversation)

    {:ok, message} =
      Conversations.create_message(%{
        conversation_id: conversation.id,
        role: "user",
        content: "/ship",
        run_id: run_id
      })

    {conversation, message, run_id}
  end

  defp start!(opts \\ []) do
    defaults = [interval: 3_600_000, stagger: 0, probe_fun: &answers/1]
    :ok = WorkflowWatchdog.start(Keyword.merge(defaults, opts))
    Process.whereis(Watchdog)
  end

  defp answers(_model), do: :ok

  # One whole round: the list, the probes and the resumes that follow from it.
  defp round!(watchdog) do
    send(watchdog, :tick)
    assert Fixture.eventually(fn -> :sys.get_state(watchdog).jobs == %{} end)
  end

  defp pause(run_id) do
    wf = Workflows.get_run(run_id)
    {Conversations.run_status(run_id), wf.pause_kind}
  end

  defp watch_shell!(backend) do
    scope = %Scope{kind: :global, id: nil, generation: 0}
    assert {:watch, 0, _, "shell_snapshot", _body} = watch!(backend, scope, "shell")
    send(backend, {:service_ready, self(), "shell"})
  end

  defp watch!(backend, scope, slot) do
    request = %ServiceRequest{
      operation: :watch,
      timeout_ms: 1000,
      params: %{
        "watch_ref" => slot,
        "slot" => slot,
        "page_size" => 20,
        "byte_limit" => 262_144
      }
    }

    GenServer.call(backend, {:service_watch, self(), "watch-" <> slot, scope, request})
  end

  # From now on the first process that reads a run, and that `reader?` takes, has
  # its answer and stops there until it is told to go on.
  defp hold_reader(test, reader?) do
    :telemetry.attach(
      "held-reader",
      [:swarm_code, :domain, :repo, :query],
      fn _event, _measures, meta, _config ->
        if meta.query =~ ~s(FROM "runs") and reader?.(self()) do
          :telemetry.detach("held-reader")
          send(test, {:has_read, self()})
          receive(do: (:go_on -> :ok))
        end
      end,
      nil
    )
  end

  defp run_server(run_id), do: GenServer.whereis(RunServer.via(run_id))

  defp delta!(kind) do
    assert_receive {:service_delta, backend, "shell", delta}, 5_000
    send(backend, {:service_credit, self(), "shell", delta["sequence"]})
    if delta["kind"] == kind, do: delta["body"], else: delta!(kind)
  end

  test "it is a part of the domain's tree from its start to its stop, both may be asked twice" do
    assert Process.whereis(Watchdog) == nil
    assert :ok = WorkflowWatchdog.start()
    pid = Process.whereis(Watchdog)
    assert is_pid(pid)
    assert :ok = WorkflowWatchdog.start()
    assert Process.whereis(Watchdog) == pid

    assert [{WorkflowWatchdog, sup, :supervisor, _}] = in_the_tree()

    assert {Watchdog, ^pid, :worker, _} =
             List.keyfind(Supervisor.which_children(sup), Watchdog, 0)

    assert :ok = WorkflowWatchdog.stop()
    assert Process.whereis(Watchdog) == nil
    assert in_the_tree() == []
    assert :ok = WorkflowWatchdog.stop()
  end

  defp in_the_tree do
    SwarmCode.Domain.Runtime
    |> Supervisor.which_children()
    |> Enum.filter(&(elem(&1, 0) == WorkflowWatchdog))
  end

  test "a parked run of another conversation comes back in its own mode, is counted and is told",
       c do
    # The probe is answered; the run's agent then waits for the model.
    {other, _provider, _server} =
      Fixture.provider!(c.world, c.other, fn
        1 -> {:text, "pong"}
        _ -> :hang
      end)

    run_id = parked!(other)
    on_exit(fn -> Engine.stop_all(other.id) end)
    backend = Fixture.start_backend(c.world, c.shown)
    watch_shell!(backend)

    :ok = WorkflowWatchdog.start(interval: 20)

    toast = delta!("toast")
    assert toast["text"] == "Workflow Ship resumed"
    assert {toast["run_id"], toast["conversation_id"]} == {run_id, other.id}

    assert %{"total" => 1, "live" => 1} = delta!("elsewhere")
    assert %{approval_override: "read_only"} = RunServer.get_state(run_id)
    assert {"running", nil} = pause(run_id)
    refute_receive {:service_delta, _, "shell", %{"kind" => "toast"}}, 200
  end

  test "a run that got no further in five resumes is left to the user, and that is told", c do
    run_id = parked!(c.other)
    start_counting(self())
    watch_shell!(Fixture.start_backend(c.world, c.shown))
    watchdog = start!()

    for _ <- 1..5, do: send(watchdog, {:tried, run_id, 0, DateTime.utc_now()})
    round!(watchdog)

    toast = delta!("toast")
    assert toast["level"] == "warning"
    assert toast["text"] == "Workflow Ship stays paused: 5 resumes got it no further"
    assert {toast["run_id"], toast["conversation_id"]} == {run_id, c.other.id}
    assert {"paused", "no_progress"} = pause(run_id)
    refute_receive {:service_delta, _, "shell", %{"kind" => "toast"}}, 200
    refute_received {:started, _}
  end

  # The totals of a resumed run are counted again from its agents, and a status
  # line is no agent's.
  test "what a run was charged beside its agents is still there when it comes back", c do
    sleep = Application.get_env(:swarm_code_daemon, :llm_retry_sleep)
    Application.put_env(:swarm_code_daemon, :llm_retry_sleep, fn _ms -> :ok end)

    on_exit(fn ->
      if sleep,
        do: Application.put_env(:swarm_code_daemon, :llm_retry_sleep, sleep),
        else: Application.delete_env(:swarm_code_daemon, :llm_retry_sleep)
    end)

    # The first agent gets its answer, then the provider is away until `back`.
    back = :atomics.new(1, [])

    server =
      HTTP.start(fn socket, _request, index ->
        if index == 1 or :atomics.get(back, 1) == 1,
          do: HTTP.stream(socket, [answer(), usage(100, 10)]),
          else: HTTP.respond(socket, 503, "")
      end)

    on_exit(fn -> HTTP.stop(server) end)
    prices = %{"fixture" => %{"input" => 1000.0, "output" => 1000.0}}
    {:ok, _} = Settings.update(%{pricing: prices})

    {:ok, provider} =
      Providers.create(%{
        name: "charged",
        kind: "openai_compatible",
        base_url: server.url <> "/v1",
        models: ["fixture"],
        default_model: "fixture"
      })

    {:ok, conversation} =
      Conversations.update(c.other, %{chat_provider_id: provider.id, chat_model: "fixture"})

    on_exit(fn -> Engine.stop_all(conversation.id) end)

    source = """
    meta = %{name: "ship", description: "Fixture"}
    agent("Do the work", capability: :read)
    agent("Check the work", capability: :read)
    complete("shipped")
    """

    {:ok, wf} =
      Workflows.launch(%{
        conversation: conversation,
        project: c.world.project,
        source: source,
        args: %{}
      })

    totals = fn ->
      run = Conversations.get_run(wf.run_id)
      {run.status, run.tokens_in, run.tokens_out, Float.round(run.cost_usd, 6)}
    end

    assert Fixture.eventually(fn -> pause(wf.run_id) == {"paused", "infrastructure"} end)
    assert Fixture.eventually(fn -> Engine.running_run_ids() == [] end)
    assert totals.() == {"paused", 100, 10, 0.11}

    :ok = AgentStatus.bill(wf.run_id, "fixture", %{input: 1_500, output: 40})
    assert totals.() == {"paused", 1_600, 50, 1.65}

    :atomics.put(back, 1, 1)
    round!(start!())
    assert Fixture.eventually(fn -> Conversations.run_status(wf.run_id) == "done" end)
    assert Fixture.eventually(fn -> Engine.running_run_ids() == [] end)

    assert %{tokens_in: 200, tokens_out: 20} = Conversations.run_totals(wf.run_id)
    assert totals.() == {"done", 1_700, 60, 1.76}
  end

  defp answer do
    delta = %{"content" => "done"}
    HTTP.sse(%{"choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => "stop"}]})
  end

  defp usage(input, output) do
    HTTP.sse(%{
      "choices" => [],
      "usage" => %{"prompt_tokens" => input, "completion_tokens" => output}
    })
  end

  test "a run the user stopped or deleted stays gone, and a paused one is not archived", c do
    [stopped, deleted, kept] = for _ <- 1..3, do: parked!(c.other)
    assert :ok = Workflows.control(stopped, :stop)
    assert {:ok, _} = Conversations.delete_turn(c.other.id, deleted)
    assert {:error, _busy} = Conversations.set_archived(c.other.id, true)

    start_counting(self())
    round!(start!())
    assert_received {:started, ^kept}
    refute_received {:started, _}
    assert Conversations.run_status(stopped) == "stopped"
  end

  test "a run of a turn that was taken back ends instead of coming back", c do
    run_id = parked!(c.other)

    Repo.get!(Conversations.Run, run_id)
    |> Ecto.Changeset.change(superseded_at: DateTime.utc_now())
    |> Repo.update!()

    start_counting(self())
    Events.ui_subscribe()
    round!(start!())

    assert Conversations.run_status(run_id) == "stopped"
    refute_received {:started, _}
    refute_received {:workflow_notice, _}
  end

  test "a stop or a rewind wins over a resume whose run has no process yet", c do
    start_held(self())
    Events.ui_subscribe()

    for take_back <- [
          fn _conversation, _message, id -> assert :ok = Workflows.control(id, :stop) end,
          fn conversation, message, _id ->
            assert {:ok, %{superseded: true}} = Rewind.run(conversation, message.id, :both)
          end
        ] do
      {conversation, message, run_id} = launched!(c)
      watchdog = start!()
      send(watchdog, :tick)
      assert_receive {:starting, ^run_id, resume}, 5_000

      take_back.(conversation, message, run_id)
      send(resume, :go_on)
      assert Fixture.eventually(fn -> :sys.get_state(watchdog).jobs == %{} end)

      assert Engine.running_runs(conversation.id) == []
      assert Conversations.run_status(run_id) == "stopped"
      refute_receive {:http_request, _, _}, 300
      refute_received {:workflow_notice, _}
      WorkflowWatchdog.stop()
    end
  end

  # The user called the run off and took it up again by hand while the watchdog
  # still looked at it: what it read before says nothing about the new process.
  @tag pool_size: 2
  test "a run the user stopped and resumed by hand is left alone before its resume", c do
    test = self()
    {_conversation, _message, run_id} = launched!(c)

    on_exit(fn -> :telemetry.detach("held-reader") end)

    stopped_meanwhile = fn _model ->
      :ok = Workflows.control(run_id, :stop)
      hold_reader(test, fn _reader -> true end)
    end

    watchdog = start!(probe_fun: stopped_meanwhile)
    send(watchdog, :tick)
    assert_receive {:has_read, resume}, 5_000

    assert :ok = Workflows.control(run_id, :resume)
    by_hand = run_server(run_id)
    assert is_pid(by_hand)
    send(resume, :go_on)
    assert Fixture.eventually(fn -> :sys.get_state(watchdog).jobs == %{} end)

    assert run_server(run_id) == by_hand
    assert {"running", nil} = pause(run_id)
  end

  @tag pool_size: 2
  test "a run the user stopped and resumed by hand is left alone after its resume", c do
    start_held(self())
    {_conversation, _message, run_id} = launched!(c)
    watchdog = start!()
    send(watchdog, :tick)
    assert_receive {:starting, ^run_id, resume}, 5_000
    assert :ok = Workflows.control(run_id, :stop)

    # It has started the run and has read that it was called off.
    on_exit(fn -> :telemetry.detach("held-reader") end)
    hold_reader(self(), &(&1 == resume and is_pid(run_server(run_id))))
    send(resume, :go_on)
    assert_receive {:has_read, ^resume}, 5_000
    resumed = run_server(run_id)

    Application.delete_env(:swarm_code_daemon, :workflow_run_starter)
    assert :ok = Workflows.control(run_id, :stop)
    assert Fixture.eventually(fn -> run_server(run_id) == nil end)
    Repo.update_all(WorkflowRun, set: [agents_admitted: 0])
    assert :ok = Workflows.control(run_id, :resume)
    by_hand = run_server(run_id)
    assert is_pid(by_hand) and by_hand != resumed
    send(resume, :go_on)
    assert Fixture.eventually(fn -> :sys.get_state(watchdog).jobs == %{} end)

    assert run_server(run_id) == by_hand
    assert {"running", nil} = pause(run_id)
  end

  @tag pool_size: 2
  test "a run that comes back while its turn is rewound is stopped with it", c do
    start_held(self())
    Events.ui_subscribe()
    {conversation, message, run_id} = launched!(c)
    test = self()
    send(start!(), :tick)
    assert_receive {:starting, ^run_id, resume}, 5_000

    # The rewind found no run to stop and has marked the turn, which nobody can
    # read before it commits: now the run starts, and is told of.
    :telemetry.attach(
      "rewound-while-resumed",
      [:swarm_code, :domain, :repo, :query],
      fn _event, _measures, meta, _config ->
        if self() == test and meta.query =~ ~s(UPDATE "runs") and meta.query =~ "superseded_at" do
          :telemetry.detach("rewound-while-resumed")
          send(resume, :go_on)
          assert_receive {:workflow_notice, %{run_id: ^run_id, level: "info"}}, 5_000
          send(test, :came_back)
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("rewound-while-resumed") end)

    assert {:ok, %{superseded: true}} = Rewind.run(conversation, message.id, :both)
    assert_received :came_back
    assert Engine.running_runs(conversation.id) == []
    assert Conversations.run_status(run_id) == "stopped"
  end

  test "while the owner is closing a parked run stays parked for the next start", c do
    run_id = parked!(c.other)
    start_counting(self())
    closing = :atomics.new(1, [])
    :atomics.put(closing, 1, 1)
    watchdog = start!(closing: closing)

    round!(watchdog)
    assert {"paused", "infrastructure"} = pause(run_id)
    refute_received {:started, _}

    # An update that found work gives the flag back, and the serve goes on.
    :atomics.put(closing, 1, 0)
    round!(watchdog)
    assert_received {:started, ^run_id}
  end

  test "its stop waits for a resume that has begun, and none begins after it", c do
    test = self()
    ids = [parked!(c.other), parked!(c.other)]

    starter(fn payload ->
      send(test, {:starting, payload.run.id, self()})
      receive(do: (:go_on -> :ok))
      {:ok, test}
    end)

    send(start!(), :tick)
    assert_receive {:starting, first, job}, 5_000
    stop = Task.async(fn -> WorkflowWatchdog.stop() end)
    assert Task.yield(stop, 200) == nil
    # Taken by the resume, and nothing else would ever start it again.
    assert Conversations.run_status(first) == "running"

    send(job, :go_on)
    assert Task.await(stop) == :ok
    assert [second] = ids -- [first]
    assert {"running", nil} = pause(first)
    assert {"paused", "infrastructure"} = pause(second)
    refute_receive {:starting, _, _}, 100
  end

  test "its stop waits for the resumes of all models together, and their runs are there", c do
    start_held(self())

    ids =
      for conversation <- [c.shown, c.other] do
        {conversation, _, _} = Fixture.provider!(c.world, conversation, fn _ -> :hang end)
        on_exit(fn -> Engine.stop_all(conversation.id) end)
        parked!(conversation)
      end

    send(start!(), :tick)
    held = for _ <- ids, do: assert_receive({:starting, _, _}, 5_000)
    stop = Task.async(fn -> WorkflowWatchdog.stop() end)
    assert Task.yield(stop, 200) == nil

    for {:starting, _run_id, resume} <- held, do: send(resume, :go_on)
    assert Task.await(stop) == :ok
    assert Enum.sort(Engine.running_run_ids()) == Enum.sort(ids)
  end

  test "a resume that takes long is a try, keeps an update away and ends by itself", c do
    start_held(self())
    Events.ui_subscribe()
    {_conversation, _message, run_id} = launched!(c)
    assert LiveRuns.registry_idle?()
    watchdog = start!(wait_ms: 50)
    round!(watchdog)
    assert_receive {:starting, ^run_id, resume}, 5_000
    assert %{^run_id => %{count: 1}} = :sys.get_state(watchdog).resumed

    # The run has no process yet, and none is started a second time.
    assert Engine.running_run_ids() == []
    refute LiveRuns.registry_idle?()
    round!(watchdog)
    refute_received {:starting, _, _}

    send(resume, :go_on)
    assert_receive {:workflow_notice, %{run_id: ^run_id, level: "info"}}, 5_000
    assert Engine.running_run_ids() == [run_id]
    assert {"running", nil} = pause(run_id)
  end

  test "a resume whose round ran out of time keeps an update away until it has ended", c do
    start_held(self())
    {_conversation, _message, run_id} = launched!(c)
    watchdog = start!()
    send(watchdog, :tick)
    assert_receive {:starting, ^run_id, resume}, 5_000
    [ref] = Map.keys(:sys.get_state(watchdog).jobs)
    send(watchdog, {:job_timeout, ref})
    assert :sys.get_state(watchdog).jobs == %{}
    refute LiveRuns.registry_idle?()

    :ok = Workflows.control(run_id, :stop)
    send(resume, :go_on)
    assert Fixture.eventually(&LiveRuns.registry_idle?/0)
    assert Conversations.run_status(run_id) == "stopped"
  end

  # There is no process to charge yet: the row takes it, and the process goes on
  # from the row.
  test "a status line paid for while its run comes back is in the run's totals", c do
    start_held(self())
    prices = %{"fixture" => %{"input" => 1000.0, "output" => 1000.0}}
    {:ok, _} = Settings.update(%{pricing: prices})
    {conversation, _message, run_id} = launched!(c)

    {:ok, worker} =
      Conversations.insert_node(%{
        run_id: run_id,
        kind: "agent",
        role: "worker",
        name: "build-verify",
        title: "Build check",
        status: "running",
        depth: 1,
        started_at: DateTime.utc_now()
      })

    send(start!(), :tick)
    assert_receive {:starting, ^run_id, resume}, 5_000

    test = self()
    Application.put_env(:swarm_code_daemon, :summarize_agents, true)
    on_exit(fn -> Application.put_env(:swarm_code_daemon, :summarize_agents, false) end)

    # Only the agent that was there before costs something.
    summarize = fn
      %{title: "Build check"}, _model, _seen? ->
        send(test, :asked)
        {:ok, "reading the repo", %{input: 1_500, output: 40}}

      _notes, _model, _seen? ->
        {:error, :no_line}
    end

    backend = Fixture.start_backend(c.world, conversation, work: %{summarize: summarize})
    scope = %Scope{kind: :conversation, id: conversation.id, generation: 1}
    assert :watch = elem(watch!(backend, scope, "workspace"), 0)
    assert_receive :asked, 5_000

    line = fn -> AgentStatus.summary(:sys.get_state(backend).agent_status, worker.id) end
    assert Fixture.eventually(fn -> match?({"reading the repo", _}, line.()) end)
    assert Fixture.eventually(fn -> Conversations.get_run(run_id).tokens_in == 1_500 end)

    send(resume, :go_on)
    assert Fixture.eventually(fn -> is_pid(run_server(run_id)) end)
    :ok = AgentStatus.bill(run_id, "fixture", %{input: 11, output: 1})

    totals = fn ->
      run = Conversations.get_run(run_id)
      {run.tokens_in, run.tokens_out, run.cost_usd && Float.round(run.cost_usd, 6)}
    end

    Fixture.eventually(fn -> totals.() == {1_511, 41, 1.552} end, 100)
    assert totals.() == {1_511, 41, 1.552}
  end

  # Stopped between the update that takes the run and the start of its process.
  @tag pool_size: 2
  test "a stop that lands as soon as a resume has taken the run wins", c do
    test = self()
    {conversation, _message, run_id} = launched!(c)
    on_exit(fn -> :telemetry.detach("taken") end)

    :telemetry.attach(
      "taken",
      [:swarm_code, :domain, :repo, :query],
      fn _event, _measures, meta, _config ->
        if self() != test and meta.query =~ ~s(UPDATE "runs") and
             Conversations.run_status(run_id) == "running" do
          :telemetry.detach("taken")
          send(test, {:taken, self()})
          receive(do: (:go_on -> :ok))
        end
      end,
      nil
    )

    watchdog = start!()
    send(watchdog, :tick)
    assert_receive {:taken, resume}, 5_000
    assert :ok = Workflows.control(run_id, :stop)
    assert Conversations.run_status(run_id) == "stopped"
    send(resume, :go_on)
    assert Fixture.eventually(fn -> :sys.get_state(watchdog).jobs == %{} end)

    refute_receive {:http_request, _, _}, 300
    assert Engine.running_runs(conversation.id) == []
    assert Conversations.run_status(run_id) == "stopped"
  end

  test "a resume that takes too long is cut off by the stop and starts nothing later", c do
    start_held(self())

    ids =
      for conversation <- [c.shown, c.other] do
        {conversation, _, _} = Fixture.provider!(c.world, conversation, fn _ -> :hang end)
        on_exit(fn -> Engine.stop_all(conversation.id) end)
        parked!(conversation)
      end

    send(start!(finish_ms: 50), :tick)
    held = for _ <- ids, do: assert_receive({:starting, _, _}, 5_000)
    assert WorkflowWatchdog.stop() == :ok

    for {:starting, _run_id, resume} <- held, do: send(resume, :go_on)
    refute_receive {:http_request, _, _}, 300
    assert Engine.running_run_ids() == []

    # What the next start does first; the user can go on with them.
    assert Conversations.mark_interrupted() == {:ok, 2}
    for id <- ids, do: assert({"interrupted", "restart"} = pause(id))
  end
end
