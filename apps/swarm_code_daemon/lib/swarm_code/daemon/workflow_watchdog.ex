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
  """
  use Supervisor
  require Logger

  alias SwarmCode.Domain.{Conversations, Workflows}
  alias SwarmCode.Domain.Engine.{CrashReport, Events}
  alias SwarmCode.Domain.Workflows.Runner.Watchdog

  @runtime SwarmCode.Domain.Runtime
  @resumes __MODULE__.Resumes
  @finish_ms 5_000

  @doc """
  Starts it; nothing happens when it is running already. `:closing` is the
  shared flag of a serve that closes, or asks whether it may
  (`Serve.Sessions`): while it is set no run is resumed. `:finish_ms` is what
  `stop/0` leaves the resumes that have begun. The other options are the
  watchdog's own.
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
    resume = &resume(&1, closing, finish_ms)
    opts = Keyword.merge([resume_fun: resume, give_up_fun: &give_up/2], opts)

    Supervisor.init([{Task.Supervisor, name: @resumes}, {Watchdog, opts}], strategy: :one_for_one)
  end

  # In a task of its own, which goes on when the watchdog ends its jobs. A resume
  # takes the run first and starts it then: cut in between, the run would say
  # running with nothing behind it.
  defp resume(wf, closing, finish_ms) do
    whole = fn ->
      Process.flag(:trap_exit, true)
      resume_parked(wf, closing)
    end

    @resumes |> Task.Supervisor.async_nolink(whole, shutdown: finish_ms) |> Task.await(:infinity)
  end

  # Whether the run is wanted is asked again once it has a process. Who stopped it
  # or rewound its turn while it was taken and not yet started found nothing to end.
  defp resume_parked(wf, closing) do
    with false <- closing != nil and :atomics.get(closing, 1) == 1,
         true <- wanted?(wf.run_id),
         :ok <- Workflows.resume_parked_infrastructure(wf.run_id),
         true <- wanted?(wf.run_id) do
      tell(wf, "info", "Workflow #{wf.display_name} resumed")
    else
      {:error, _reason} = error -> error
      _closing_or_unwanted -> {:error, :not_paused}
    end
  end

  # A run the user stopped, or one of a turn that a rewind took back, which nobody
  # sees any more. It is ended, or it would be asked about for ever.
  defp wanted?(run_id) do
    case Conversations.get_run(run_id) do
      %{superseded_at: nil, status: status} when status != "stopped" ->
        true

      _unwanted ->
        Workflows.control(run_id, :stop)
        false
    end
  end

  defp give_up(wf, resumes) do
    with :ok <- Workflows.give_up_parked(wf.run_id, resumes) do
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
