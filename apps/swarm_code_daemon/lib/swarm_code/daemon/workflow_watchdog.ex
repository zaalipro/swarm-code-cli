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
  the live runs. A resume that has begun ends first (it has five seconds), with
  its run registered like any other, and none begins after it: what a quit then
  finds is all there is.
  """
  require Logger

  alias SwarmCode.Domain.{Conversations, Workflows}
  alias SwarmCode.Domain.Engine.{CrashReport, Events}
  alias SwarmCode.Domain.Workflows.Runner.Watchdog

  @runtime SwarmCode.Domain.Runtime

  @doc """
  Starts it; nothing happens when it is running already. `:closing` is the
  shared flag of a serve that closes, or asks whether it may
  (`Serve.Sessions`): while it is set no run is resumed. The other options are
  the watchdog's own.
  """
  @spec start(keyword()) :: :ok
  def start(opts \\ []) do
    {closing, opts} = Keyword.pop(opts, :closing)
    opts = Keyword.merge([resume_fun: &resume(&1, closing), give_up_fun: &give_up/2], opts)

    case Supervisor.start_child(@runtime, {Watchdog, opts}) do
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

  @doc "Stops it, or does nothing when it is not running. No resume begins after this returned."
  @spec stop() :: :ok
  def stop do
    with :ok <- Supervisor.terminate_child(@runtime, Watchdog),
         do: Supervisor.delete_child(@runtime, Watchdog)

    :ok
  catch
    :exit, _no_tree -> :ok
  end

  defp resume(wf, closing) do
    cond do
      closing != nil and :atomics.get(closing, 1) == 1 ->
        {:error, :not_paused}

      # A rewind, or an edited message, took the turn back: nobody sees the run
      # any more. Ended, or it would be asked about for ever.
      taken_back?(wf.run_id) ->
        Workflows.control(wf.run_id, :stop)
        {:error, :not_paused}

      true ->
        with :ok <- whole(fn -> Workflows.resume_parked_infrastructure(wf.run_id) end),
             do: tell(wf, "info", "Workflow #{wf.display_name} resumed")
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

  defp taken_back?(run_id),
    do: match?(%{superseded_at: %DateTime{}}, Conversations.get_run(run_id))

  # The watchdog's own notice, sent when it is answered `:ok`, names no run:
  # with several projects in one serve nobody could tell whose it is.
  defp tell(wf, level, text) do
    Events.ui_broadcast(
      {:workflow_notice,
       %{run_id: wf.run_id, conversation_id: wf.conversation_id, level: level, text: text}}
    )

    :told
  end

  # The watchdog's end ends its jobs. A resume takes the run first and starts
  # it then: cut in between, the run would say running with nothing behind it.
  defp whole(resume) do
    trapping? = Process.flag(:trap_exit, true)
    result = resume.()
    Process.flag(:trap_exit, trapping?)

    receive do
      {:EXIT, _from, reason} when reason != :normal -> exit(reason)
    after
      0 -> result
    end
  end
end
