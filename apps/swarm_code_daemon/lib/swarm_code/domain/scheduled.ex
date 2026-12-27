defmodule SwarmCode.Domain.Scheduled do
  @moduledoc """
  Scheduled tasks: CRUD, the calendar queries and the one place that actually
  starts a conversation for a task (`run_task/2`, also used by the scheduler).
  """

  # `update/2` here is the context function, not the query macro.
  import Ecto.Query, except: [update: 2, update: 3]
  require Logger

  alias SwarmCode.Domain.Conversations
  alias SwarmCode.Domain.Conversations.Conversation
  alias SwarmCode.Domain.Engine
  alias SwarmCode.Domain.Engine.{CrashReport, Questions}
  alias SwarmCode.Domain.Providers
  alias SwarmCode.Domain.Repo
  alias SwarmCode.Domain.Scheduled.{Run, Task}
  alias SwarmCode.Domain.Scheduler.Next

  @topic "scheduled"

  def topic, do: @topic

  def subscribe, do: SwarmCode.Domain.PubSub.subscribe(SwarmCode.Domain.PubSub, @topic)

  def broadcast(event \\ :scheduled_changed),
    do: SwarmCode.Domain.PubSub.broadcast(SwarmCode.Domain.PubSub, @topic, event)

  ## queries

  @spec list() :: [Task.t()]
  def list do
    Task
    |> order_by([t], asc: is_nil(t.next_run_at), asc: t.next_run_at, asc: t.name)
    |> preload(:project)
    |> Repo.all()
  end

  def get(id) do
    case Repo.get(Task, id) do
      nil -> nil
      task -> Repo.preload(task, :project)
    end
  end

  def get!(id), do: Task |> Repo.get!(id) |> Repo.preload(:project)

  @doc "Enabled tasks whose next run is in the future, soonest first."
  @spec upcoming(pos_integer()) :: [Task.t()]
  def upcoming(limit \\ 8) do
    now = DateTime.utc_now()

    Task
    |> where([t], t.enabled == true and not is_nil(t.next_run_at) and t.next_run_at >= ^now)
    |> order_by([t], asc: t.next_run_at)
    |> limit(^limit)
    |> preload(:project)
    |> Repo.all()
  end

  @doc "Tasks whose `next_run_at` has passed (and are still enabled)."
  @spec due(DateTime.t()) :: [Task.t()]
  def due(now \\ DateTime.utc_now()) do
    Task
    |> where([t], t.enabled == true and not is_nil(t.next_run_at) and t.next_run_at <= ^now)
    |> order_by([t], asc: t.next_run_at)
    |> preload(:project)
    |> Repo.all()
  end

  @doc "Every scheduled run whose `scheduled_for` falls inside the given month."
  @spec runs_for_month(integer(), integer()) :: [Run.t()]
  def runs_for_month(year, month) do
    first = Date.new!(year, month, 1)
    last = Date.add(first, Date.days_in_month(first))
    from_dt = DateTime.new!(first, ~T[00:00:00], "Etc/UTC")
    to_dt = DateTime.new!(last, ~T[00:00:00], "Etc/UTC")

    Run
    |> where([r], r.scheduled_for >= ^from_dt and r.scheduled_for < ^to_dt)
    |> order_by([r], desc: r.scheduled_for)
    |> Repo.all()
  end

  @doc """
  Every scheduled run that has not settled yet — including the paused and
  waiting ones, so reconciliation can still move them to a terminal state.
  """
  @spec unsettled_runs() :: [Run.t()]
  def unsettled_runs do
    Run
    |> where([r], r.status in ^["running", "paused", "waiting_user"] and not is_nil(r.run_id))
    |> Repo.all()
  end

  @spec runs_for_task(String.t(), pos_integer()) :: [Run.t()]
  def runs_for_task(task_id, limit \\ 5) do
    Run
    |> where([r], r.task_id == ^task_id)
    |> order_by([r], desc: r.scheduled_for)
    |> limit(^limit)
    |> Repo.all()
  end

  # spec 56 T2: the sidebar's task nodes — the newest six runs of every task
  # in one window-ranked select, and the run count in one grouped select.
  @doc """
  The newest `limit` runs of every task in `task_ids`, newest first (spec 56 T2).

  When the newest is a time that was left out for a run that goes on, the occurrence of that run
  (`going/1`) is one of them, in the place of the oldest if it would not have one, and shows what
  goes on instead of how its own run ended.
  """
  @spec recent_runs_by_task([binary()], pos_integer()) :: %{binary() => [map()]}
  def recent_runs_by_task([], _limit), do: %{}

  def recent_runs_by_task(task_ids, limit) when is_list(task_ids) do
    # spec 74 EFFICIENCY-18: one index seek per task on the unique
    # `(task_id, scheduled_for)` — a `UNION ALL` of per-task `LIMIT` branches,
    # each wrapped so SQLite accepts its ORDER BY — instead of ranking every
    # occurrence ever with `row_number()`. The branch list is evaluated once
    # (a correlated subquery was re-run per outer row); the outer ORDER BY is
    # what orders the result, since UNION ALL order is unspecified.
    # SQLite caps a compound SELECT at 500 terms: 200 tasks of two terms per statement.
    task_ids
    |> Enum.uniq()
    |> Enum.chunk_every(200)
    |> Enum.flat_map(fn ids ->
      ids |> Enum.flat_map(&[newest_run(&1), newest_runs(&1, limit)]) |> run_rows()
    end)
    |> Enum.group_by(& &1.task_id)
    |> with_going_runs()
    |> Map.new(fn {id, rows} -> {id, rows |> newest_with_last_run(limit) |> bare()} end)
  end

  @doc """
  What the chat sidebar draws under its tasks, from one read (and a few more for a task whose
  newest time was left out, see `going/1`): `{shown, newest}`, both as `recent_runs_by_task/2`
  (pass 91).

  `shown` is the newest `limit` runs of each task whose session is not archived. `newest` is
  each task's newest run whatever became of its session, for `statuses/2`: archiving a session
  does not change how its task did, nor does a time that was left out for a run that goes on.
  """
  @spec sidebar_runs([binary()], pos_integer()) ::
          {%{binary() => [map()]}, %{binary() => [map()]}}
  def sidebar_runs([], _limit), do: {%{}, %{}}

  def sidebar_runs(task_ids, limit) when is_list(task_ids) do
    by_task =
      task_ids
      |> Enum.uniq()
      # Two terms per task of the 500 a compound SELECT may have.
      |> Enum.chunk_every(200)
      |> Enum.flat_map(fn ids ->
        ids |> Enum.flat_map(&[newest_run(&1), listed_runs(&1, limit)]) |> run_rows()
      end)
      |> Enum.group_by(& &1.task_id)
      |> with_going_runs()

    shown =
      Map.new(by_task, fn {id, rows} ->
        {id, rows |> Enum.reject(& &1.archived?) |> newest_with_last_run(limit) |> bare()}
      end)

    newest =
      Map.new(by_task, fn {id, rows} -> {id, rows |> last_run() |> List.wrap() |> bare()} end)

    {shown, newest}
  end

  defp bare(rows), do: Enum.map(rows, &Map.drop(&1, [:id, :task_id, :archived?]))

  @going ~w(running paused waiting_user)

  # A time is left out for a run that goes on, which need not be the last one: a newer one, started
  # by hand, may be over. Only the tasks whose newest time was left out are asked for theirs.
  defp with_going_runs(by_task) do
    going = going(by_task)

    if going == %{} do
      by_task
    else
      [from(r in Run, where: r.id in ^Map.keys(going), select: %{id: r.id})]
      |> run_rows()
      |> Enum.group_by(& &1.task_id)
      |> Map.merge(by_task, fn _id, going, rows ->
        (rows ++ going)
        |> Enum.uniq_by(& &1.id)
        |> Enum.sort_by(& &1.scheduled_for, {:desc, DateTime})
      end)
      |> Map.new(fn {id, rows} -> {id, Enum.map(rows, &as_it_goes(&1, going))} end)
    end
  end

  @doc """
  The occurrences that `busy/1` counts, of the tasks whose newest time was left out: occurrence id
  to the run that goes on (its own, one that run started, or the one that continues it) and its
  status. `by_task` holds the rows of each task, the newest first.
  """
  @spec going(%{binary() => [map()]}) :: %{binary() => %{run_id: binary(), status: String.t()}}
  def going(by_task) do
    # Of several runs of one occurrence the last counts: "waiting_user", else "running".
    for {task_id, [newest | _]} <- by_task,
        busy_skip?(newest),
        run <- task_id |> going_runs() |> Enum.sort_by(& &1.status),
        into: %{},
        do: {run.occurrence_id, Map.take(run, [:run_id, :status])}
  end

  @doc "The row of an occurrence with the run that goes on (`going/1`) if its own run is over."
  @spec as_it_goes(map(), %{binary() => map()}) :: map()
  def as_it_goes(%{status: status} = row, _going) when status in @going, do: row
  def as_it_goes(row, going), do: Map.merge(row, Map.get(going, row.id, %{}))

  # Of rows that are the newest of a task, newest first, and older ones that go on.
  defp newest_with_last_run(rows, limit) do
    newest = Enum.take(rows, limit)
    last = last_run(rows)
    if last == nil or last in newest, do: newest, else: Enum.take(rows, limit - 1) ++ [last]
  end

  # The run that says how the task does: its newest one, or while times are left out the one that
  # goes on. A time that was left out for a run is none.
  defp last_run([%{status: newest} | _] = rows) do
    going = if newest in Run.busy_skips(), do: Enum.find(rows, &(&1.status in @going))
    going || Enum.find(rows, &(not busy_skip?(&1)))
  end

  defp last_run([]), do: nil

  defp busy_skip?(%{status: status}), do: status in Run.busy_skips()

  # The newest `limit` runs of one task, and those of them whose session is in the lists (an
  # occurrence that has no session yet counts as one).
  defp newest_runs(task_id, limit) do
    from(r in Run,
      where: r.task_id == ^task_id,
      order_by: [desc: r.scheduled_for],
      limit: ^limit,
      select: %{id: r.id}
    )
  end

  # Passes over the times that were left out for a run that goes on.
  defp newest_run(task_id),
    do: from(r in newest_runs(task_id, 1), where: r.status not in ^Run.busy_skips())

  defp listed_runs(task_id, limit) do
    from(r in newest_runs(task_id, limit),
      left_join: c in Conversation,
      on: c.id == r.conversation_id,
      where: is_nil(c.archived_at)
    )
  end

  defp run_rows(branches) do
    newest =
      branches
      |> Enum.map(fn branch -> from(x in subquery(branch), select: x.id) end)
      |> Enum.reduce(fn branch, acc -> union_all(acc, ^branch) end)

    from(r in Run,
      where: r.id in subquery(newest),
      left_join: c in Conversation,
      on: c.id == r.conversation_id,
      order_by: [asc: r.task_id, desc: r.scheduled_for],
      select: %{
        id: r.id,
        task_id: r.task_id,
        run_id: r.run_id,
        conversation_id: r.conversation_id,
        title: c.title,
        archived?: not is_nil(c.archived_at),
        status: r.status,
        scheduled_for: r.scheduled_for,
        started_at: r.started_at
      }
    )
    |> Repo.all()
  end

  @doc "How many runs every task in `task_ids` has ever had (spec 56 T2)."
  @spec run_counts([binary()]) :: %{binary() => non_neg_integer()}
  def run_counts([]), do: %{}

  def run_counts(task_ids) when is_list(task_ids) do
    Run
    |> where([r], r.task_id in ^task_ids)
    |> group_by([r], r.task_id)
    |> select([r], {r.task_id, count(r.id)})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  The sidebar status of every task (spec 08 §22): `:paused` when it is
  disabled, `:running` while its newest run is going, `:failed` when that run
  failed, `:next` otherwise. A time that was left out for a run that goes on is
  not a run; that run counts then, also when a newer one is over.
  """
  @spec statuses([Task.t()]) :: %{binary() => :paused | :running | :failed | :next}
  def statuses(tasks) when is_list(tasks) do
    # spec 74 EFFICIENCY-18: the newest occurrence per task (one seek each),
    # not every occurrence ever.
    statuses(tasks, recent_runs_by_task(Enum.map(tasks, & &1.id), 1))
  end

  def statuses(_tasks), do: %{}

  @doc """
  `statuses/1` from runs the caller already holds (spec 74 EFFICIENCY-18):
  `recent` is `recent_runs_by_task/2`'s map, newest first, so a task's status
  is read from the head of its list with no query.
  """
  @spec statuses([Task.t()], %{binary() => [map()]}) ::
          %{binary() => :paused | :running | :failed | :next}
  def statuses(tasks, recent) when is_list(tasks) and is_map(recent) do
    Map.new(tasks, fn task ->
      latest = last_run(Map.get(recent, task.id, []))[:status]

      status =
        cond do
          not task.enabled -> :paused
          latest in @going -> :running
          latest == "failed" -> :failed
          true -> :next
        end

      {task.id, status}
    end)
  end

  @doc "The dates inside `first..last` on which `task` fires (max 62)."
  defdelegate occurrences(task, first, last), to: Next

  ## writes

  def change(%Task{} = task, attrs \\ %{}), do: Task.changeset(task, attrs)

  def create(attrs) do
    %Task{}
    |> Task.changeset(attrs)
    |> put_next_run()
    |> Repo.insert()
    |> announce()
  end

  def update(%Task{} = task, attrs) do
    task
    |> Task.changeset(attrs)
    |> put_next_run()
    |> Repo.update()
    |> announce()
  end

  def delete(%Task{} = task), do: task |> Repo.delete() |> announce()

  @doc "Flips `enabled` and recomputes (or clears) the next run."
  def toggle(%Task{} = task), do: update(task, %{enabled: not task.enabled})

  defp put_next_run(changeset) do
    if changeset.valid? do
      task = Ecto.Changeset.apply_changes(changeset)
      Ecto.Changeset.put_change(changeset, :next_run_at, Next.next_run(task, DateTime.utc_now()))
    else
      changeset
    end
  end

  defp announce({:ok, _} = result) do
    broadcast()
    result
  end

  defp announce(other), do: other

  ## running

  @doc """
  What the runs of the task do that are not over: one waits for the user, one works, or all of
  them are paused. nil when none is left.

  A run of the task is the run of one of its occurrences, with everything that run started and
  the run that continues it after a Resume. What the user asks in the session of an earlier
  occurrence is not one.
  """
  @spec busy(Task.t()) :: :waiting | :running | :paused | nil
  def busy(%Task{id: task_id}) do
    going = task_id |> going_runs() |> Enum.map(& &1.status)

    cond do
      "waiting_user" in going -> :waiting
      "running" in going or launching?(task_id) -> :running
      going != [] -> :paused
      true -> nil
    end
  end

  defp going_runs(task_id) do
    runs = unfinished_runs(task_id)
    asking = MapSet.new(Questions.list(), & &1.run_id)

    for run <- runs, occurrence_id = occurrence_id(run, task_id) do
      status =
        cond do
          run.id in asking -> "waiting_user"
          run.status in ["waiting_user", "paused"] -> run.status
          true -> "running"
        end

      %{occurrence_id: occurrence_id, run_id: run.id, status: status}
    end
  end

  # The unfinished runs in the sessions of the task's occurrences. One that reads "running", has no
  # process and is not being resumed was cut off, and a paused one whose turn was edited waits for
  # nobody. A workflow starts the turn that goes on with it before its process ends, so if that
  # turn is not among the runs, the workflow was worked on before they were read.
  defp unfinished_runs(task_id) do
    before = worked_on()

    runs =
      Repo.all(
        from(r in Conversations.Run,
          join: s in Run,
          on: s.conversation_id == r.conversation_id,
          where: s.task_id == ^task_id,
          where:
            r.status == "running" or
              (r.status in ["paused", "waiting_user"] and is_nil(r.superseded_at)) or
              (r.kind == "workflow" and r.status == "done" and r.id in ^before),
          distinct: true,
          select: map(r, [:id, :status, :launched_by_run_id, :resumed_from_run_id])
        )
      )

    worked_on = before ++ worked_on()
    Enum.filter(runs, &(&1.status != "running" or &1.id in worked_on))
  end

  # In this order: a run that is resumed has its process before it is no longer taken up.
  defp worked_on, do: SwarmCode.Domain.Workflows.runs_taken_up() ++ Engine.running_run_ids()

  # The occurrence whose run it is, or whose run started it or is continued by it.
  defp occurrence_id(%{id: id} = run, task_id) do
    own = from(s in Run, where: s.task_id == ^task_id and s.run_id == ^id, limit: 1, select: s.id)

    with nil <- Repo.one(own),
         %{} = earlier <-
           Conversations.get_run(run.launched_by_run_id || run.resumed_from_run_id),
         do: occurrence_id(earlier, task_id)
  end

  # An occurrence that is being started has no run yet.
  defp launching?(task_id),
    do: Repo.exists?(from(s in Run, where: s.task_id == ^task_id and s.status == "claimed"))

  @doc """
  Starts the task right now, off-schedule. The stored schedule is untouched
  apart from `last_run_at`.
  """
  @spec run_now(Task.t()) :: {:ok, Run.t()} | {:error, term()}
  def run_now(%Task{} = task) do
    task
    |> next_manual_occurrence(DateTime.utc_now() |> DateTime.truncate(:second))
    |> run_manual(task)
  end

  # Manual launches still use the second-precision occurrence key required by
  # the scheduler. If several clicks land in the same second, move forward to
  # the next unclaimed second. Never borrow the task's scheduled slot: a timer
  # racing this call must remain free to claim its exact occurrence.
  defp run_manual(scheduled_for, task) do
    case claim(task, scheduled_for) do
      {:error, :already_claimed} ->
        task
        |> next_manual_occurrence(DateTime.add(scheduled_for, 1, :second))
        |> run_manual(task)

      {:ok, claimed} ->
        launch_claimed(task, scheduled_for, [reschedule: false], claimed)
    end
  end

  defp next_manual_occurrence(%Task{} = task, candidate) do
    scheduled_slot =
      case Repo.get(Task, task.id) do
        %Task{next_run_at: next_run_at} -> next_run_at
        nil -> task.next_run_at
      end

    if same_second?(candidate, scheduled_slot) do
      next_manual_occurrence(task, DateTime.add(candidate, 1, :second))
    else
      candidate
    end
  end

  # spec 60 T39: public for the Scheduler's queued `{:fire, id, scheduled_for}`.
  @doc false
  # pass54: a task whose `next_run_at` is nil (disabled, one-shot already run)
  # matched nothing — but the nil was the FIRST argument and crashed the
  # Scheduler on every boot-queued fire.
  def same_second?(nil, _scheduled_slot), do: false
  def same_second?(_candidate, nil), do: false

  def same_second?(candidate, scheduled_slot) do
    DateTime.compare(
      DateTime.truncate(candidate, :second),
      DateTime.truncate(scheduled_slot, :second)
    ) == :eq
  end

  @doc """
  Fires `task` for the occurrence `scheduled_for`: opens a conversation, starts
  the chat turn or the swarm, records a `scheduled_run` and (unless
  `reschedule: false`) moves `next_run_at` on.
  """
  @spec run_task(Task.t(), DateTime.t(), keyword()) :: {:ok, Run.t()} | {:error, term()}
  def run_task(%Task{} = task, scheduled_for, opts \\ []) do
    case claim(task, scheduled_for) do
      {:error, :already_claimed} = error ->
        # spec 60 T39: the occurrence was launched and settled but its `bump/3`
        # was lost to a busy database, so the task still points at it. Move the
        # schedule on now — `claim/2` never launches it twice.
        rebump_settled(task, scheduled_for, opts)
        error

      {:ok, claimed} ->
        launch_claimed(task, scheduled_for, opts, claimed)
    end
  end

  # Spec 33 §1: a claimed occurrence must reach a terminal status whatever the
  # launch does. It used to be a flat `with`, so a *raise* anywhere inside it
  # skipped both the settlement and the `bump`: the row stayed `claimed`,
  # `next_run_at` never moved, and every later tick re-claimed the same second
  # and got `:already_claimed`. That task never fired again.
  defp launch_claimed(task, scheduled_for, opts, claimed) do
    case safely(fn -> launch(task, scheduled_for, claimed) end) do
      {:ok, conversation, scheduled_run} ->
        # spec 60 T39: a busy bump must not raise past a settled launch; the next
        # tick's `run_task/3` re-bumps when it meets the settled occurrence.
        case bump(task, scheduled_for, opts) do
          {:ok, _} ->
            :ok

          other ->
            Logger.warning(
              "swarm_code scheduled #{task.id}: could not move the schedule: #{said(other)}"
            )
        end

        announce_start(task, conversation)
        broadcast()
        {:ok, scheduled_run}

      {:error, reason} ->
        # Whatever the launch managed to start belongs to nobody now.
        stop_staged_runs(claimed)

        case record_failure(claimed, reason) do
          {:ok, _} ->
            :ok

          other ->
            Logger.warning(
              "swarm_code scheduled #{task.id}: could not record failure: #{said(other)}"
            )
        end

        bump(task, scheduled_for, opts)
        broadcast()
        {:error, reason}
    end
  end

  defp launch(task, scheduled_for, claimed) do
    with {:ok, conversation} <- open_conversation(task, scheduled_for),
         :ok <- launch_step(:conversation),
         {:ok, _staged} <- stage(claimed, conversation),
         {:ok, run_id} <- start(task, conversation),
         :ok <- launch_step(:engine),
         {:ok, scheduled_run} <- settle(claimed, {:ok, run_id}) do
      {:ok, conversation, scheduled_run}
    end
  end

  # A test-only fault injector, the same shape as `:engine_run_starter`. In
  # production it is one `Application.get_env/2` per phase and nothing else.
  defp launch_step(stage) do
    case Application.get_env(:swarm_code_daemon, :scheduled_launch_step) do
      fun when is_function(fun, 1) -> fun.(stage)
      _none -> :ok
    end
  end

  # The conversation is written onto the claim *before* the engine starts, so a
  # failure — or a restart — can still find the work it has to stop.
  defp stage(%Run{} = claimed, conversation) do
    claimed |> Run.changeset(%{conversation_id: conversation.id}) |> Repo.update()
  end

  defp stop_staged_runs(%Run{} = claimed) do
    case Repo.get(Run, claimed.id) do
      %Run{conversation_id: conversation_id} when is_binary(conversation_id) ->
        Engine.stop_all(conversation_id)

      _other ->
        :ok
    end

    :ok
  end

  # A notification that blows up must not turn a running occurrence into a
  # failed one.
  defp announce_start(task, conversation) do
    safely(fn ->
      SwarmCode.Domain.Notifications.notify("Scheduled task started: #{task.name}")

      # Never navigate the user away — the UI shows a toast instead (spec 08 §8).
      broadcast(
        {:scheduled_started,
         %{task_id: task.id, name: task.name, conversation_id: conversation.id}}
      )

      :ok
    end)

    :ok
  end

  # Every way a launch can end badly, as one value.
  defp safely(fun) do
    case fun.() do
      {:error, reason} -> {:error, reason}
      other -> other
    end
  rescue
    error -> {:error, said(error)}
  catch
    :throw, value -> {:error, {:throw, value}}
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc """
  What a log says of a launch that failed: a sentence as it is, any other reason without the
  task's prompt and arguments, which the reason of a start that failed holds.
  """
  @spec said(term()) :: String.t()
  def said(sentence) when is_binary(sentence), do: SwarmCode.Domain.LLM.HTTP.redact(sentence)

  def said(%{__exception__: true} = error),
    do: SwarmCode.Domain.LLM.HTTP.redact(CrashReport.format(:error, error))

  def said(reason), do: SwarmCode.Domain.LLM.HTTP.redact(CrashReport.format(:exit, reason))

  @doc """
  Settles occurrences left `claimed` by a runtime that went away mid-launch.

  Idempotent: the status change is conditional, so a second pass changes no row,
  stops no run, logs nothing and moves no schedule.
  """
  @spec reconcile_claimed() :: {:ok, non_neg_integer()}
  # spec 60 T38: arity 0 is the boot sweep (Bootstrap) — a dead runtime abandoned everything.
  def reconcile_claimed(), do: reconcile_claimed(DateTime.utc_now(), 0)

  @doc """
  The tick form: a claim younger than `min_age_s` belongs to a launch that is
  still settling (a manual `run_now/1` in the LiveView process) and is left alone.
  """
  @spec reconcile_claimed(DateTime.t(), non_neg_integer()) :: {:ok, non_neg_integer()}
  def reconcile_claimed(now, min_age_s \\ 90) do
    cutoff = DateTime.add(now, -min_age_s, :second)

    stale =
      Run
      |> where([r], r.status == "claimed" and r.inserted_at < ^cutoff)
      |> order_by([r], asc: r.scheduled_for, asc: r.id)
      |> Repo.all()

    settled = Enum.count(stale, &settle_interrupted(&1, now))
    if settled > 0, do: broadcast()
    {:ok, settled}
  end

  defp settle_interrupted(%Run{} = row, now) do
    # Stop first: the row is the only record of what was started.
    stop_staged_runs(row)

    {changed, _} =
      Run
      |> where([r], r.id == ^row.id and r.status == "claimed")
      |> Repo.update_all(set: [status: "failed", updated_at: DateTime.utc_now()])

    if changed == 1 do
      Logger.warning("scheduled occurrence #{row.id}: interrupted before launch settlement")

      advance_interrupted(row, now)
      true
    else
      false
    end
  end

  # Only when the task is still pointing at this occurrence: a manual run, or a
  # schedule the user has since changed, keeps its own slot.
  defp advance_interrupted(%Run{} = row, now) do
    case Repo.get(Task, row.task_id) do
      %Task{next_run_at: next_run_at} = task ->
        if same_second?(next_run_at, row.scheduled_for), do: bump(task, now, [])

      nil ->
        :ok
    end

    :ok
  end

  @doc "Atomically claims one occurrence before any launch side effect."
  @spec claim(Task.t(), DateTime.t()) :: {:ok, Run.t()} | {:error, :already_claimed}
  def claim(%Task{} = task, scheduled_for) do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    attrs = %{
      id: id,
      task_id: task.id,
      scheduled_for: DateTime.truncate(scheduled_for, :second),
      status: "claimed",
      inserted_at: now,
      updated_at: now
    }

    case Repo.insert_all(Run, [attrs],
           on_conflict: :nothing,
           conflict_target: [:task_id, :scheduled_for]
         ) do
      {1, _} -> {:ok, Repo.get!(Run, id)}
      {0, _} -> {:error, :already_claimed}
    end
  end

  @doc "Settles a previously claimed occurrence after launch succeeds or fails."
  @spec settle(Run.t(), {:ok, String.t()} | {:error, term()}) :: {:ok, Run.t()}
  def settle(%Run{} = claimed, {:ok, run_id}) do
    engine_run = Conversations.get_run(run_id)

    claimed
    |> Run.changeset(%{
      run_id: run_id,
      conversation_id: engine_run && engine_run.conversation_id,
      started_at: DateTime.utc_now(),
      status: "running"
    })
    |> Repo.update()
  end

  def settle(%Run{} = claimed, {:error, reason}) do
    Logger.warning("scheduled occurrence failed: #{said(reason)}")
    claimed |> Run.changeset(%{status: "failed"}) |> Repo.update()
  end

  @doc """
  Marks the occurrence as skipped and moves the schedule on. `reason` is `busy/1`'s answer when
  an earlier run is why.
  """
  @spec skip(Task.t(), DateTime.t(), :waiting | :running | :paused | nil) :: :ok
  def skip(%Task{} = task, scheduled_for, reason \\ nil) do
    case claim(task, scheduled_for) do
      {:ok, claimed} ->
        status = if reason, do: "skipped_#{reason}", else: "skipped"

        case claimed |> Run.changeset(%{status: status}) |> Repo.update() do
          {:ok, _skipped} ->
            :ok

          other ->
            Logger.warning(
              "swarm_code scheduled #{task.id}: could not mark the occurrence skipped: " <>
                said(other)
            )
        end

        bump(task, scheduled_for, [])
        broadcast()

      {:error, :already_claimed} ->
        # spec 74 BUGS-26: the same repair `run_task/3` makes — a skipped or
        # settled occurrence whose bump was lost must not pin the schedule.
        rebump_settled(task, scheduled_for, [])
    end

    :ok
  end

  # spec 60 T39 / spec 74 BUGS-26: `scheduled_for` was claimed and settled
  # (launched, failed or skipped) but the task still points at it.
  defp rebump_settled(task, scheduled_for, opts) do
    case Repo.get_by(Run,
           task_id: task.id,
           scheduled_for: DateTime.truncate(scheduled_for, :second)
         ) do
      %Run{status: status} when status != "claimed" ->
        if same_second?(task.next_run_at, scheduled_for) do
          bump(task, scheduled_for, opts)
          broadcast()
        end

        :ok

      _ ->
        :ok
    end
  end

  @doc "Copies a finished engine run's outcome onto its scheduled run, if any."
  @spec finish(String.t(), String.t()) :: :ok
  def finish(run_id, status) when is_binary(run_id) do
    status = if status in ["done", "failed"], do: status, else: "failed"
    set_status(run_id, status)
  end

  @doc """
  Mirrors a non-terminal engine status onto the scheduled run (sakana task 8).
  No `finished_at` is written — the run has not finished.
  """
  @spec set_status(String.t(), String.t()) :: :ok
  def set_status(run_id, status) when is_binary(run_id) do
    status = if status in Run.statuses(), do: status, else: "failed"

    Run
    |> where([r], r.run_id == ^run_id)
    |> Repo.update_all(set: [status: status, updated_at: DateTime.utc_now()])

    broadcast()
    :ok
  end

  defp bump(task, scheduled_for, opts) do
    now = DateTime.utc_now()
    reschedule? = Keyword.get(opts, :reschedule, true)

    # spec 60 T39: reload fresh task inside retry so concurrent edits, disables,
    # or deletes are never overwritten with a stale struct.
    Repo.retry(:scheduled_bump, fn ->
      case Repo.get(Task, task.id) do
        nil ->
          {:ok, nil}

        fresh ->
          next =
            cond do
              not reschedule? ->
                fresh.next_run_at

              not fresh.enabled ->
                nil

              true ->
                from =
                  if DateTime.compare(scheduled_for, now) == :gt, do: scheduled_for, else: now

                Next.next_run(fresh, from)
            end

          fresh
          |> Ecto.Changeset.change(%{
            last_run_at: DateTime.truncate(now, :second),
            next_run_at: next
          })
          |> Repo.update()
      end
    end)
  end

  defp record_failure(%Run{} = claimed, reason), do: settle(claimed, {:error, reason})

  defp open_conversation(task, scheduled_for) do
    with {:ok, conversation} <- Conversations.create(task.project_id) do
      attrs =
        %{
          title: title(task, scheduled_for),
          mode: task.mode || "build",
          scheduled_task_id: task.id
        }
        |> Map.merge(model_attrs(task))

      Conversations.update(conversation, attrs)
    end
  end

  @doc """
  The model a task runs with (spec 08 §7): its own, else the scheduled default
  of the settings, else nothing — in which case the conversation falls back to
  the chat default like any other conversation.
  """
  def model_attrs(task, settings \\ nil) do
    settings = settings || SwarmCode.Domain.Settings.get()

    {provider_id, model, effort} =
      cond do
        task.provider_id && task.model ->
          {task.provider_id, task.model, task.effort || settings.default_scheduled_effort}

        settings.default_scheduled_provider_id && settings.default_scheduled_model ->
          {settings.default_scheduled_provider_id, settings.default_scheduled_model,
           task.effort || settings.default_scheduled_effort}

        true ->
          {nil, nil, task.effort || settings.default_scheduled_effort}
      end

    %{}
    |> put_unless_nil(:chat_provider_id, provider_id)
    |> put_unless_nil(:chat_model, model)
    |> put_unless_nil(:swarm_provider_id, provider_id)
    |> put_unless_nil(:swarm_model, model)
    |> put_unless_nil(:effort, effort)
    |> put_unless_nil(:swarm_effort, effort)
  end

  defp put_unless_nil(map, _key, nil), do: map
  defp put_unless_nil(map, key, value), do: Map.put(map, key, value)

  @doc """
  pass 80 (K6, U2): per task, `%{asked:, sent:, levels:}`: the level an occurrence asks for (the
  task's, the scheduled default, then the default of the task's kind), the key it goes out as on
  the task's model, and that model's `{key, label, hint}` list. The kind defaults are read once.
  """
  @spec effort_views([Task.t()], map()) :: %{optional(term()) => map()}
  def effort_views(tasks, settings) do
    blank = %Conversation{}
    scheduled = pair(settings.default_scheduled_provider_id, settings.default_scheduled_model)

    kind_model = %{
      "chat" => ok_model(Providers.effective_model(blank, :chat)),
      "swarm" => ok_model(Providers.effective_model(blank, :swarm)),
      "workflow" => SwarmCode.Domain.Workflows.resolve_model([], settings, blank)
    }

    Map.new(tasks, fn task ->
      model =
        pair(task.provider_id, task.model) || scheduled || kind_model[task.kind] ||
          kind_model["chat"]

      {provider, name} = if model, do: {model.provider, model.model}, else: {nil, nil}
      asked = effort_for(task, settings)

      {task.id,
       %{
         asked: asked,
         sent: SwarmCode.Domain.LLM.Efforts.normalise_key(asked, provider, name),
         levels: SwarmCode.Domain.Settings.efforts(provider, name)
       }}
    end)
  end

  @doc "pass 80 K6: the level an occurrence of `task` asks for."
  def effort_for(task, settings) do
    task.effort || settings.default_scheduled_effort ||
      case task.kind do
        "swarm" -> settings.default_swarm_effort
        "workflow" -> settings.default_workflow_effort
        _chat -> settings.default_effort
      end || "medium"
  end

  defp pair(pid, model) when is_binary(pid) and is_binary(model) do
    case Providers.get_cached(pid) do
      nil -> nil
      provider -> %{provider: provider, model: model}
    end
  end

  defp pair(_pid, _model), do: nil

  defp ok_model({:ok, model}), do: model
  defp ok_model(_none), do: nil

  defp title(task, scheduled_for) do
    stamp =
      case DateTime.shift_zone(scheduled_for, task.timezone || "Etc/UTC") do
        {:ok, local} -> Calendar.strftime(local, "%b %-d %H:%M")
        _ -> Calendar.strftime(scheduled_for, "%b %-d %H:%M")
      end

    String.slice("#{task.name} · #{stamp}", 0, 120)
  end

  defp start(%Task{kind: "swarm"} = task, conversation),
    do: Engine.start_swarm(conversation, task.prompt)

  defp start(%Task{kind: "workflow"} = task, conversation) do
    project = SwarmCode.Domain.Projects.get!(conversation.project_id)

    case SwarmCode.Domain.Workflows.get(project, task.workflow_name) do
      nil ->
        {:error, "workflow #{task.workflow_name} not found"}

      definition ->
        attrs = %{
          conversation: conversation,
          project: project,
          definition: definition,
          args: task.workflow_args || %{},
          created_by: "scheduled"
        }

        case SwarmCode.Domain.Workflows.launch(attrs) do
          {:ok, wf} -> {:ok, wf.run_id}
          {:error, {:missing_args, keys}} -> {:error, "missing args: " <> Enum.join(keys, ", ")}
          {:error, reason} -> {:error, said(reason)}
        end
    end
  end

  defp start(task, conversation), do: Engine.start_chat_turn(conversation, task.prompt)
end
