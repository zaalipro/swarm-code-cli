defmodule SwarmCode.Domain.Engine.KeepAwake do
  @moduledoc """
  Keeps the Mac from going to sleep by itself while a run makes progress.

  From the first such run to the end of the last it holds one `caffeinate -i -w <pid of this
  application>`. A run that only waits for the user, one that was paused and one that is parked
  do not count: the Mac may sleep then. Closing the lid puts it to sleep in any case.

  Nothing is polled. An event about a run or a wait arms one timer, and `progress/1` is asked in
  a task once it has run down: by then the rows, the processes and the waits agree. The end of a
  run's process counts as such an event: one that is killed says nothing itself. While one agent
  of a run waits for the user, no such event says whether the others still work, so the steps of
  the run's conversation are listened to as long as that lasts.

  It does not start on another system, without `caffeinate`, or with `keep_awake: false` in the
  application's configuration.
  """
  use GenServer

  import Ecto.Query

  require Logger

  alias SwarmCode.Domain.{Conversations, Engine, OSProcess, Repo, Workflows}
  alias SwarmCode.Domain.Conversations.Node
  alias SwarmCode.Domain.Engine.{CrashReport, Events, Questions}

  @path "/usr/bin/caffeinate"
  @settle_ms 3_000
  @retry_ms 30_000

  @doc """
  With its own small supervisor: after a crash it is started again, and one that goes on crashing
  ends there, with nothing else of the application.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    child = %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
    limits = [strategy: :one_for_one, max_restarts: 3, max_seconds: 60]

    %{
      id: __MODULE__,
      type: :supervisor,
      restart: :temporary,
      start: {Supervisor, :start_link, [[child], limits]}
    }
  end

  @doc """
  Starts it, or answers `:ignore` where there is nothing to do. The options are for tests: `:path`
  of the command, `:progress`, `:settle_ms`, `:retry_ms`, `:os`, `:enabled` and `:name`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    enabled? =
      Keyword.get_lazy(opts, :enabled, fn ->
        Application.get_env(:swarm_code_daemon, :keep_awake, true)
      end)

    path = Keyword.get(opts, :path, @path)

    if enabled? and Keyword.get(opts, :os, :os.type()) == {:unix, :darwin} and File.regular?(path) do
      name = Keyword.get(opts, :name, __MODULE__)
      GenServer.start_link(__MODULE__, {path, opts}, if(name, do: [name: name], else: []))
    else
      :ignore
    end
  end

  @doc """
  Whether one of these runs makes progress now, and the conversations whose steps decide that:
  those of the runs in which something waits for the user, unless another run makes progress in
  any case.
  """
  @spec progress([%{run_id: String.t(), conversation_id: String.t()}]) ::
          {boolean(), [String.t()]}
  def progress(runs \\ Engine.live_runs()) do
    live = Map.new(runs, &{&1.run_id, &1.conversation_id})
    waits = Enum.group_by(Questions.list(), & &1.run_id, & &1.node_id)

    # A run that was paused by hand keeps its process; its row says so.
    running = if live == %{}, do: [], else: live |> Map.keys() |> Workflows.running_ids()

    if Enum.all?(running, &is_map_key(waits, &1)),
      do: {works?(running, waits), running |> Enum.map(&live[&1]) |> Enum.uniq()},
      else: {true, []}
  end

  # Whether one of these runs does something beside waiting for the user: a step that is live,
  # has no live step under it, and waits neither for the user nor for another agent.
  defp works?([], _waits), do: false

  defp works?(run_ids, waits) do
    live =
      Repo.all(
        from(n in Node,
          where: n.run_id in ^run_ids and n.status not in ["done", "failed", "stopped"],
          select: map(n, [:run_id, :id, :parent_id, :op_type, :status])
        )
      )

    parents = MapSet.new(live, & &1.parent_id)

    Enum.any?(live, fn node ->
      node.status in ["running", "retrying"] and node.op_type != "wait_for_message" and
        node.id not in parents and node.id not in waits[node.run_id]
    end)
  end

  @impl true
  def init({path, opts}) do
    Conversations.subscribe_run_lifecycle()
    Events.ui_subscribe()

    state = %{
      path: path,
      progress: Keyword.get(opts, :progress, &progress/1),
      settle_ms: Keyword.get(opts, :settle_ms, @settle_ms),
      retry_ms: Keyword.get(opts, :retry_ms, @retry_ms),
      timer: nil,
      check: nil,
      again?: false,
      # The runs' processes, each with its monitor.
      runs: %{},
      # The conversations listened to, the command that runs, and whether it rests after it ended
      # by itself.
      heard: MapSet.new(),
      held: nil,
      resting?: false
    }

    {:ok, arm(state, state.settle_ms)}
  end

  @impl true
  def handle_info({:run_lifecycle, _conversation_id, _status}, state), do: {:noreply, ask(state)}

  def handle_info({event}, state) when event in [:waiting_changed, :workflow_runs_changed],
    do: {:noreply, ask(state)}

  # While it is held only the end of a step can end that, else a new step can begin it.
  def handle_info({:nodes_upsert, _run_id, nodes}, state) do
    news? = state.held == nil or Enum.any?(nodes, &Node.finished?/1)
    {:noreply, if(news?, do: ask(state), else: state)}
  end

  def handle_info(:check, %{progress: progress} = state) do
    # With the processes it was asked about, so what is held is held for runs that are watched.
    task =
      Task.Supervisor.async_nolink(SwarmCode.Domain.TaskSupervisor, fn ->
        runs = Engine.live_runs()
        {progress.(runs), Enum.map(runs, & &1.pid)}
      end)

    {:noreply, %{state | timer: nil, check: task.ref}}
  end

  def handle_info({ref, {{progress?, conversations}, pids}}, %{check: ref} = state)
      when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    # The end of one that is gone by now is told at once, and the question is asked again.
    state =
      %{state | check: nil}
      |> watch(pids)
      |> hear(MapSet.new(conversations))
      |> hold(progress?)

    {:noreply, if(state.again?, do: arm(state, state.settle_ms), else: state)}
  end

  # The question failed (its task has said why). What is held stays until there is an answer.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{check: ref} = state)
      when is_reference(ref),
      do: {:noreply, arm(%{state | check: nil}, state.retry_ms)}

  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{runs: runs} = state)
      when is_map_key(runs, pid),
      do: {:noreply, ask(%{state | runs: Map.delete(runs, pid)})}

  # Something else ended it. Nothing starts it again before it has rested, or a command that ends
  # at once would be started for every event.
  def handle_info({port, {:exit_status, status}}, %{held: %{port: port} = held} = state) do
    OSProcess.release_guard(held.guard)
    Logger.warning("keep awake: #{state.path} ended by itself (#{status})")
    {:noreply, rest(%{state | held: nil})}
  end

  def handle_info(:rested, state), do: {:noreply, ask(%{state | resting?: false})}

  def handle_info(_other, state), do: {:noreply, state}

  # A conversation's events carry what its agents write.
  @impl true
  def format_status(status), do: CrashReport.format_status(status, [])

  # An event while the timer runs or the answer is on its way asks once more afterwards: what it
  # tells of may not be written yet.
  defp ask(%{timer: nil, check: nil} = state), do: arm(state, state.settle_ms)
  defp ask(state), do: %{state | again?: true}

  defp arm(state, ms),
    do: %{state | timer: Process.send_after(self(), :check, ms), again?: false}

  defp watch(state, pids) do
    {runs, gone} = Map.split(state.runs, pids)
    for {_pid, monitor} <- gone, do: Process.demonitor(monitor, [:flush])
    %{state | runs: Map.new(pids, &{&1, runs[&1] || Process.monitor(&1)})}
  end

  defp rest(state) do
    Process.send_after(self(), :rested, state.retry_ms)
    %{state | resting?: true}
  end

  defp hear(state, conversations) do
    Enum.each(MapSet.difference(conversations, state.heard), &Events.subscribe/1)
    Enum.each(MapSet.difference(state.heard, conversations), &Events.unsubscribe/1)
    %{state | heard: conversations}
  end

  defp hold(%{held: nil, resting?: false} = state, true) do
    port =
      Port.open(
        {:spawn_executable, state.path},
        # What it says must not reach the terminal that a screen is drawn on.
        [:binary, :exit_status, :stderr_to_stdout, args: ["-i", "-w", System.pid()]]
      )

    # The guard ends the command should this process be killed, `-w` should the application be.
    %{state | held: %{port: port, guard: OSProcess.guard_port(port)}}
  rescue
    error ->
      Logger.warning("keep awake: " <> CrashReport.format(:error, error))
      rest(state)
  end

  defp hold(%{held: %{} = held} = state, false) do
    held.port |> OSProcess.port_pid() |> OSProcess.kill_tree()
    OSProcess.release_guard(held.guard)
    close(held.port)
    %{state | held: nil}
  end

  defp hold(state, _progress?), do: state

  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> true
  end
end
