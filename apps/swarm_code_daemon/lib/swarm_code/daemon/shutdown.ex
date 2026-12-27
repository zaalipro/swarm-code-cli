defmodule SwarmCode.Daemon.Shutdown do
  @moduledoc """
  What quitting a saved session stops (pass70 B6): the desktop's
  `Quit.stop_everything/0` at 4c7c577a, and (cli020 A'4) first the
  `session_end` hooks of `Quit.now/0` at 7b8f379f.

  First of all nothing brings a paused workflow back any more
  (`Daemon.WorkflowWatchdog.stop/0`). Without a storage (it never opened, or it
  is gone) there are no hooks and no workflows to read, and one line says so.

  Pauses the running workflows (they resume from their journal), stops every
  run, kills every command a run left running (`run_command` with `yield_ms`,
  `cmd &`), waits for the runs' journals to flush, waits (bounded) for the
  run-end isolation cleanups under `Engine.CleanupSupervisor` (spec 74
  ARCHITECTURE-6: a halt used to cut one off mid-way — a clone half-removed, a
  branch not yet fetched into the project), then takes the subtrees that own
  OS processes down in order: runs, researches, MCP clients, LSP clients. The
  desktop's `Quit.now_async/0` (a LiveView must not block) has no CLI caller.
  Every step is bounded and logged; a subtree that will not stop within its
  deadline is left to the application stop that follows.
  """
  require Logger

  alias SwarmCode.Daemon.WorkflowWatchdog
  alias SwarmCode.Domain.{Conversations, Engine, Workflows}
  alias SwarmCode.Domain.Engine.CrashReport
  alias SwarmCode.Domain.Tools.BackgroundProcs

  @runtime SwarmCode.Domain.Runtime
  @teardown [
    SwarmCode.Domain.Engine.RunSupervisor,
    SwarmCode.Domain.Research.Supervisor,
    SwarmCode.Domain.MCP.Supervisor,
    SwarmCode.Domain.LSP.Supervisor
  ]
  @flush_ms 10_000
  @flush_step_ms 100
  @teardown_ms 5_000
  @cleanup_ms 15_000
  # cli020 A'4 (desktop pass 72 F9, `Quit.session_end_hooks/1`): the
  # `session_end` hooks get this long, all projects together.
  @session_end_ms 5_000
  # What a hook that ignored its cap gets before it is shut down.
  @session_end_grace_ms 1_000
  @session_end_projects 20
  # pass 77 X-1 (desktop pass 76 `Quit.session_end_hooks/1`): a hook past its
  # cap is inside its tree's TERM / grace / KILL sweep, which under load outlasts
  # the one-second grace; it gets this long to finish. Then the tasks still
  # running are stopped, and the hook guardians are joined under one deadline.
  @session_end_reap_ms 5_000
  @session_end_final_ms 4_000
  # pass76: ending the watchdog, pausing workflows, stopping the runs and
  # killing the survivors have no deadline of their own; a caller allows this
  # much beyond the phases.
  @unbounded_steps_ms 9_000

  @typedoc """
  `stopped_runs` (pass71 S4): the runs the quit stopped, in every
  conversation, oldest first, each `%{id, kind, title, conversation_id,
  conversation}` (`title` is the run's label, else its prompt; `conversation`
  is the title of the conversation it belongs to; any may be nil). `stopped`
  is their count.
  """
  @type stopped_run :: %{
          id: binary(),
          kind: binary() | nil,
          title: binary() | nil,
          conversation_id: binary() | nil,
          conversation: binary() | nil
        }
  @type result :: %{
          paused: non_neg_integer(),
          stopped: non_neg_integer(),
          stopped_runs: [stopped_run()],
          reaped: non_neg_integer()
        }

  @doc """
  Stops everything. `opts`: `:flush_ms` (journal wait, default 10 s),
  `:teardown` (`false` keeps the supervisors, for tests), `:teardown_ms`,
  `:cleanup_ms` (the isolation-cleanup wait, default 15 s), `:session_end_ms`
  (the cap of the `session_end` hooks, default 5 s). `:session_end_grace_ms`,
  `:session_end_reap_ms` and `:session_end_final_ms` shorten the hooks' later
  phases for a test; `max_ms/0` always counts the defaults.
  """
  @spec run(keyword()) :: result()
  def run(opts \\ []) do
    step(:end_watchdog, &WorkflowWatchdog.stop/0, :ok)

    paused =
      if Process.whereis(SwarmCode.Domain.Repo) do
        step(:session_end_hooks, fn -> session_end_hooks(opts) end, :ok)
        step(:pause_workflows, &pause_workflows/0, 0)
      else
        Logger.info("shutdown: the storage is not open, so it has no workflow to pause")
        0
      end

    stopped_runs = step(:stop_runs, &stop_runs/0, [])
    reaped = step(:reap_background_commands, &reap_survivors/0, 0)
    step(:wait_for_flush, fn -> wait_for_flush(Keyword.get(opts, :flush_ms, @flush_ms)) end, :ok)

    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :cleanup_ms, @cleanup_ms)
    step(:await_reapers, fn -> await_reapers(deadline) end, :ok)
    step(:wait_for_cleanups, fn -> wait_for_cleanups(remaining(deadline)) end, :ok)

    if Keyword.get(opts, :teardown, true),
      do: teardown(Keyword.get(opts, :teardown_ms, @teardown_ms))

    %{
      paused: paused,
      stopped: length(stopped_runs),
      stopped_runs: stopped_runs,
      reaped: reaped
    }
  end

  @doc """
  pass76: the longest `run/1` takes with its default deadlines (60 s): the
  `session_end` hooks, their grace, the reap wait and the guardians' final
  deadline (pass 77 X-1), the journal flush, the reaper and cleanup wait they
  share, and one teardown wait per subtree. Whoever waits for a quit derives
  its patience from this, never from a number of its own.
  """
  @spec max_ms() :: pos_integer()
  def max_ms do
    @session_end_ms + @session_end_grace_ms + @session_end_reap_ms + @session_end_final_ms +
      @flush_ms + @cleanup_ms + length(@teardown) * @teardown_ms
  end

  @doc """
  pass76: how long a caller waits for `run/1` before it gives up on it (69 s):
  `max_ms/0` plus a margin for the steps that have no deadline of their own.
  """
  @spec budget_ms() :: pos_integer()
  def budget_ms, do: max_ms() + @unbounded_steps_ms

  # cli020 A'4 (competitors-10): the desktop's `Quit.session_end_hooks/1`, run
  # before the runs stop (contract A'4); pass 77 X-1 brings the tail of its
  # pass-76 version. Each trusted project this session opened runs its
  # `session_end` hooks once, concurrently under `Hooks.TaskSupervisor`; each
  # hook's timeout is capped at `cap_ms` (its tree is reaped there). Whatever
  # has not answered `cap_ms + 1 s` later gets `@session_end_reap_ms` more to
  # finish reaping. Then the tasks still running are stopped first, under the
  # lock a hook opens and guards its port with (no later hook of a sequential
  # list can start, none is cut between its port and its guardian), and every
  # hook guardian that exists afterwards is joined under one deadline; the trees
  # of those still running are KILLed by their recorded OS pids. No `ps` runs
  # after the cap. A quit never fails on a hook.
  defp session_end_hooks(opts) do
    cap_ms = Keyword.get(opts, :session_end_ms, @session_end_ms)
    grace_ms = Keyword.get(opts, :session_end_grace_ms, @session_end_grace_ms)
    reap_ms = Keyword.get(opts, :session_end_reap_ms, @session_end_reap_ms)
    final_ms = Keyword.get(opts, :session_end_final_ms, @session_end_final_ms)
    supervisor = SwarmCode.Domain.Hooks.TaskSupervisor

    if Process.whereis(supervisor) do
      tasks =
        for root <- session_roots() do
          Task.Supervisor.async_nolink(supervisor, fn ->
            SwarmCode.Domain.Hooks.run(
              :session_end,
              %{reason: "quit", timeout_cap_ms: cap_ms},
              root
            )
          end)
        end

      left =
        tasks
        |> Task.yield_many(cap_ms + grace_ms)
        |> unanswered()
        |> Task.yield_many(reap_ms)
        |> unanswered()

      guards =
        SwarmCode.Domain.OSProcess.exclusive_spawn(20, fn ->
          Enum.each(left, &Task.shutdown(&1, :brutal_kill))
          SwarmCode.Domain.OSProcess.tracked_guards()
        end)

      join_guardians(guards, final_ms)
    end

    :ok
  rescue
    error ->
      Logger.warning("quit: session_end hooks failed: #{CrashReport.format(:error, error)}")
      :ok
  catch
    kind, reason ->
      Logger.warning("quit: session_end hooks failed: #{CrashReport.format(kind, reason)}")
      :ok
  end

  defp unanswered(results),
    do: Enum.flat_map(results, fn {task, answer} -> if answer, do: [], else: [task] end)

  # Waits for every guardian in `guards` (`[{pid, os_pid}]`) to finish reaping
  # its tree, for at most `final_ms` in all; the trees of those
  # still running then are KILLed by pid.
  defp join_guardians([], _final_ms), do: :ok

  defp join_guardians(guards, final_ms) do
    pending = Map.new(guards, fn {pid, os_pid} -> {Process.monitor(pid), os_pid} end)
    timer = Process.send_after(self(), :session_end_join_deadline, final_ms)
    left = await_guardians(pending)
    Process.cancel_timer(timer)

    receive do
      :session_end_join_deadline -> :ok
    after
      0 -> :ok
    end

    SwarmCode.Domain.OSProcess.kill_now(Map.values(left))
  end

  defp await_guardians(pending) when map_size(pending) == 0, do: pending

  defp await_guardians(pending) do
    receive do
      {:DOWN, ref, :process, _pid, _reason} -> await_guardians(Map.delete(pending, ref))
      :session_end_join_deadline -> pending
    end
  end

  # The projects this session touched: opened (`Projects.touch/1`, the saved
  # session's `SessionSelection`) since the VM started, trusted, not scratch.
  defp session_roots do
    import Ecto.Query, only: [from: 2]

    {up_ms, _since_last} = :erlang.statistics(:wall_clock)
    since = DateTime.add(DateTime.utc_now(), -up_ms, :millisecond)

    SwarmCode.Domain.Repo.all(
      from(p in SwarmCode.Domain.Projects.Project,
        where:
          p.last_opened_at >= ^since and not is_nil(p.trusted_at) and p.scratch == false and
            not is_nil(p.root_path),
        order_by: [desc: p.last_opened_at],
        limit: @session_end_projects,
        select: p.root_path
      )
    )
  end

  # The workflows a quit pauses: an active row with a live runner.
  defp pause_workflows do
    active =
      Workflows.list_runs(:active)
      |> Enum.filter(&(&1.run.status in ["running", "waiting_user"]))
      |> Enum.map(& &1.wf)
      |> Enum.filter(&(Workflows.Runner.whereis(&1.run_id) != nil))

    Enum.each(active, &Workflows.control(&1.run_id, :pause, []))
    length(active)
  end

  # The runs are described before they stop, while their rows say running.
  defp stop_runs do
    running = Engine.running_run_ids() |> Enum.map(&describe_run/1) |> Enum.sort_by(& &1.at)
    Engine.stop_all()
    Enum.map(running, &Map.delete(&1, :at))
  end

  defp describe_run(id) do
    case Conversations.get_run(id) do
      %{} = run ->
        %{
          id: id,
          kind: run.kind,
          title: text(run.label) || text(run.prompt),
          conversation_id: run.conversation_id,
          conversation: conversation_title(run.conversation_id),
          at: run.inserted_at && DateTime.to_unix(run.inserted_at, :microsecond)
        }

      nil ->
        unknown_run(id)
    end
  rescue
    _ -> unknown_run(id)
  end

  defp unknown_run(id),
    do: %{id: id, kind: nil, title: nil, conversation_id: nil, conversation: nil, at: nil}

  defp conversation_title(id) when is_binary(id) do
    case Conversations.get(id) do
      %{title: title} -> text(title)
      _ -> nil
    end
  end

  defp conversation_title(_), do: nil

  defp text(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp text(_), do: nil

  # Spec 67 G30: a command that yielded or was left running with `&` belongs to
  # a run that may be long over; nothing else would ever stop it.
  defp reap_survivors do
    survivors = BackgroundProcs.list_all()

    # By run, not one by one: a server whose wrapper has ended since the last look at the
    # processes is listed only once its run is asked for all it left.
    survivors |> Enum.uniq_by(& &1.run_id) |> Enum.each(&BackgroundProcs.kill_all(&1.run_id))

    length(survivors)
  end

  # Kills admitted asynchronously (`kill_async/2`) have no visible row but are
  # still running; the quit joins them inside the cleanup budget.
  defp await_reapers(deadline) do
    case BackgroundProcs.await_reapers(remaining(deadline)) do
      :ok ->
        :ok

      {:error, :timeout} ->
        Logger.warning("background reapers did not finish before shutdown deadline")
    end
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp wait_for_flush(left) when left <= 0, do: :ok

  defp wait_for_flush(left) do
    if Engine.running_run_ids() == [] do
      :ok
    else
      receive do
      after
        @flush_step_ms -> wait_for_flush(left - @flush_step_ms)
      end
    end
  end

  # Every cleanup child is monitored and waited for until one deadline; the
  # ones still running are logged and left to the stop that follows.
  defp wait_for_cleanups(timeout_ms) do
    children =
      try do
        Task.Supervisor.children(SwarmCode.Domain.Engine.CleanupSupervisor)
      catch
        :exit, _no_supervisor -> []
      end

    refs = Map.new(children, &{Process.monitor(&1), &1})
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    case await_cleanups(refs, deadline) do
      [] ->
        :ok

      left ->
        Logger.warning(
          "shutdown: #{length(left)} isolation cleanup(s) still running at the deadline"
        )
    end
  end

  defp await_cleanups(refs, _deadline) when map_size(refs) == 0, do: []

  defp await_cleanups(refs, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:DOWN, ref, :process, _pid, _reason} when is_map_key(refs, ref) ->
        await_cleanups(Map.delete(refs, ref), deadline)
    after
      left ->
        Enum.each(Map.keys(refs), &Process.demonitor(&1, [:flush]))
        Map.values(refs)
    end
  end

  defp teardown(deadline) do
    if Process.whereis(@runtime) do
      for child <- @teardown do
        task =
          Task.Supervisor.async_nolink(SwarmCode.Domain.TaskSupervisor, fn ->
            Supervisor.terminate_child(@runtime, child)
          end)

        case Task.yield(task, deadline) || Task.shutdown(task, :brutal_kill) do
          {:ok, _} -> :ok
          _ -> Logger.warning("shutdown: #{inspect(child)} did not stop in #{deadline} ms")
        end
      end
    end

    :ok
  catch
    kind, reason -> Logger.warning("shutdown teardown: #{CrashReport.format(kind, reason)}")
  end

  defp step(name, fun, fallback) do
    fun.()
  rescue
    error ->
      Logger.warning("shutdown step #{name} failed: #{CrashReport.format(:error, error)}")
      fallback
  catch
    kind, reason ->
      Logger.warning("shutdown step #{name} failed: #{CrashReport.format(kind, reason)}")
      fallback
  end
end
