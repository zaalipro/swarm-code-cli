defmodule SwarmCode.Daemon.WorkflowWatchdog do
  @moduledoc """
  Brings workflow runs that paused because their provider did not answer back
  to life, as the desktop does (`Domain.Workflows.Runner.Watchdog`).

  Only who owns the storage for a person has it, once the boot recovery is
  done: `ncode` in its own full screen and `ncode serve`. `ncode -p`,
  `--plain`, `ncode acp` and `ncode config` never start it, and an attached
  screen leaves it to its serve. It is the last child of the domain's tree, so
  it is also the first to stop with it.

  `stop/0` comes first when its owner closes, before anything counts or stops
  the live runs. No resume begins after it, and those that have begun end first,
  their runs registered like any other: what a quit then finds is all there is.
  They have five seconds together. One that takes longer is cut off, and the next
  start finds its run interrupted, like every workflow a quit ends.

  While a resume is under way it holds `{:workflow_resume, run_id}` in the domain's
  registry, so a run is never resumed twice at once, and a serve with a resume
  that has no process for its run yet is not idle (`LiveRuns.registry_idle?/0`).
  """
  use Supervisor
  require Logger

  alias SwarmCode.Domain.{Conversations, Workflows}
  alias SwarmCode.Domain.Engine.{CrashReport, Events, RunServer}
  alias SwarmCode.Domain.Workflows.Runner.Watchdog

  @runtime SwarmCode.Domain.Runtime
  @registry SwarmCode.Domain.Registry
  @resumes __MODULE__.Resumes
  @finish_ms 5_000
  @wait_ms 30_000

  @doc """
  Starts it; nothing happens when it is running already. `:closing` is the
  shared flag of a serve that closes, or asks whether it may
  (`Serve.Sessions`): while it is set no run is resumed. `:finish_ms` is what
  `stop/0` leaves the resumes that have begun, `:wait_ms` how long the watchdog
  waits for the answer of one. The other options are the watchdog's own.
  """
  @spec start(keyword()) :: :ok
  def start(opts \\ []) do
    case Supervisor.start_child(@runtime, {__MODULE__, opts}) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> not_started(reason)
    end
  catch
    :exit, reason -> not_started(reason)
  end

  defp not_started(reason) do
    Logger.warning("paused workflows will not resume: #{CrashReport.format(:exit, reason)}")
    :ok
  end

  @doc "Stops it, or does nothing when it is not running. No resume goes on after this returned."
  @spec stop() :: :ok
  def stop do
    with :ok <- Supervisor.terminate_child(@runtime, __MODULE__),
         do: Supervisor.delete_child(@runtime, __MODULE__)

    :ok
  catch
    :exit, _no_tree -> :ok
  end

  @doc false
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  # The watchdog ends first, so that nothing begins another resume, then all of
  # them at once.
  @impl true
  def init(opts) do
    {closing, opts} = Keyword.pop(opts, :closing)
    {finish_ms, opts} = Keyword.pop(opts, :finish_ms, @finish_ms)
    {wait_ms, opts} = Keyword.pop(opts, :wait_ms, @wait_ms)
    resume = &resume(&1, closing, finish_ms, wait_ms)
    opts = Keyword.merge([resume_fun: resume, give_up_fun: &give_up/2], opts)

    Supervisor.init([{Task.Supervisor, name: @resumes}, {Watchdog, opts}], strategy: :one_for_one)
  end

  # In a task of its own, which goes on when the watchdog ends its jobs. A resume
  # takes the run first and starts it then: cut in between, the run would say
  # running with nothing behind it. One that takes longer than the watchdog waits
  # for it goes on too, and is one of the tries that have a limit.
  defp resume(wf, closing, finish_ms, wait_ms) do
    whole = fn ->
      Process.flag(:trap_exit, true)
      resume_parked(wf, closing)
    end

    task = Task.Supervisor.async_nolink(@resumes, whole, shutdown: finish_ms)

    case Task.yield(task, wait_ms) do
      {:ok, result} -> result
      {:exit, reason} -> exit(reason)
      nil -> :told
    end
  end

  # The resume itself takes only a run that is still parked, so one the user has
  # stopped, resumed or deleted since the list was made is left as it is.
  defp resume_parked(wf, closing) do
    with {:ok, _owner} <- Registry.register(@registry, {:workflow_resume, wf.run_id}, nil),
         false <- closing?(closing),
         false <- taken_back?(wf.run_id),
         :ok <- Workflows.resume_parked_infrastructure(wf.run_id),
         false <- called_off?(wf.run_id) do
      tell(wf, "info", "Workflow #{wf.display_name} resumed")
    else
      {:error, {:already_registered, _other}} -> {:error, :not_paused}
      {:error, _reason} = error -> error
      true -> {:error, :not_paused}
    end
  end

  defp closing?(nil), do: false
  defp closing?(flag), do: :atomics.get(flag, 1) == 1

  # A rewind, or an edited message, took the turn back: nobody sees its run any
  # more. It is ended, or it would be asked about for ever.
  defp taken_back?(run_id) do
    taken_back? = match?(%{superseded_at: %DateTime{}}, Conversations.get_run(run_id))
    if taken_back?, do: Workflows.control(run_id, :stop)
    taken_back?
  end

  # Who stopped the run or rewound its turn while it was taken and had no process
  # yet found nothing to end. The process is looked up before the row is read, and
  # no other one is ended: a run that the user has taken up again since has a later
  # one, and its row says so.
  defp called_off?(run_id) do
    server = GenServer.whereis(RunServer.via(run_id))

    case Conversations.get_run(run_id) do
      %{superseded_at: nil, status: status} when status != "stopped" ->
        false

      _called_off ->
        if server, do: stop_server(server)
        true
    end
  end

  defp stop_server(server) do
    ref = Process.monitor(server)
    GenServer.cast(server, {:stop, []})

    receive do
      {:DOWN, ^ref, :process, ^server, _reason} -> :ok
    after
      @finish_ms -> Process.demonitor(ref, [:flush])
    end
  end

  defp give_up(wf, resumes) do
    with :ok <- Workflows.give_up_parked(wf, resumes) do
      tell(
        wf,
        "warning",
        "Workflow #{wf.display_name} stays paused: #{resumes} resumes got it no further"
      )
    end
  end

  # The watchdog's own notice, sent when it is answered `:ok`, names no run:
  # with several projects in one serve nobody could tell whose it is.
  defp tell(wf, level, text) do
    Events.ui_broadcast(
      {:workflow_notice,
       %{run_id: wf.run_id, conversation_id: wf.conversation_id, level: level, text: text}}
    )

    :told
  end
end
