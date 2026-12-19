defmodule SwarmCodeCLI.Release.Signals do
  @moduledoc """
  cli020 B9 (bugs-5): SIGTERM and SIGHUP close a session the normal way.

  Before, both killed the VM at once: no `Daemon.Shutdown`, live runs left
  `running` in the database, the private socket folder left in /tmp and the
  terminal not restored. `install/1` traps both (`System.trap_signal/3`); the
  handler sends `{:shutdown_signal, sig}` to the session owner, which runs
  its close path (stop the live runs, stop the applications, remove the
  private folder) and exits `exit_code/1` (143 for SIGTERM, 129 for SIGHUP,
  the shell's 128 + signal number).

  pass76: the close gets `deadline_ms/0` to finish: the owned shutdown's own
  budget (`Daemon.Shutdown.budget_ms/0`, which its phase deadlines add up to)
  plus room for the stops around it. It used to get 10 s, so closing a
  terminal could end the VM with runs still `running` and worktree cleanups
  half done. When the deadline passes the VM halts with the first signal's
  code. A second signal halts it at once with its own code. A signal that
  arrives less than `@repeat_ms` after the first is the same event, not a
  second signal: a closing terminal can reach the process through both the
  kernel and the shell, and halting on that pair would cut the very close
  this module exists for.

  OTP answers SIGTERM with `init:stop/0` after the traps have run, which
  stops every application, the session owner among them, and exits with 0
  while the close is still going. `install/1` takes that answer away and
  keeps OTP's other two, halting on SIGQUIT and SIGUSR1.

  pass 77 C-FEAT-3: a SIGHUP with live runs keeps them going until they finish
  (`SwarmCodeCLI.Release.Detach`). The deadline is held for that wait
  (`hold_deadline/1`) and starts afresh when the wait ends (`release_deadline/1`),
  so the close that follows still gets its whole budget. A second signal still
  halts the VM at once.

  SIGINT cannot be trapped (`os:set_signal(sigint, handle)` raises `badarg`
  on OTP 28) and stays under `+Bd` (`rel/env.sh.eex`, unchanged).
  """

  # The daemon app is not a compile-time dependency of this one.
  @compile {:no_warn_undefined, [SwarmCode.Daemon.Shutdown]}
  require Logger

  @signals %{sigterm: :ncode_term, sighup: :ncode_hup}
  # Around the owned shutdown the close restores the terminal (the session
  # supervisor's stop) and stops the applications and the storage. That is
  # quick when it works, and a hang there gains nothing from a longer wait.
  @close_slack_ms 20_000
  @repeat_ms 1_000
  @log_flush_ms 500
  @watchdog __MODULE__.Watchdog

  @doc """
  How long a signal's close may take before the VM is halted: the owned
  shutdown's budget plus the slack for the stops around it.
  """
  @spec deadline_ms() :: pos_integer()
  def deadline_ms, do: SwarmCode.Daemon.Shutdown.budget_ms() + @close_slack_ms

  @doc """
  Traps SIGTERM and SIGHUP for `owner`; safe to call again (the newest owner
  wins). `opts[:signals]` names the signals to trap (default both): pass 89a's
  `ncode serve` traps SIGHUP only when both its stdin and its stdout are
  terminals (`Serve.hangup_signals/2`); otherwise it traps SIGTERM only and
  SIGHUP is ignored. The other `opts` go to `deliver/3`.
  """
  @spec install(pid(), keyword()) :: :ok
  def install(owner \\ self(), opts \\ []) when is_pid(owner) and is_list(opts) do
    {wanted, opts} = Keyword.pop(opts, :signals, Map.keys(@signals))

    trapped =
      for {signal, id} <- @signals,
          signal in wanted,
          trap(signal, id, fn -> safely(fn -> deliver(owner, signal, opts) end) end),
          do: signal

    # pass 89a: a signal not wanted any more loses an earlier install's trap.
    # `System.untrap_signal/2` leaves it at `:default` (SIGHUP's ends the VM),
    # so SIGHUP is set to `:ignore`, the answer a serve needs unless both its
    # stdin and its stdout are terminals.
    for {signal, id} <- @signals, signal not in wanted do
      _ = System.untrap_signal(signal, id)
      if signal == :sighup, do: :os.set_signal(:sighup, :ignore)
    end

    if :sigterm in trapped, do: replace_default_handler()
    :ok
  catch
    kind, reason ->
      Logger.error("signal traps failed: #{Exception.format(kind, reason)}")
      :ok
  end

  @doc "Tells `owner` that `signal` arrived (the handler's message)."
  @spec notify(pid(), :sigterm | :sighup) :: :ok
  def notify(owner, signal) when signal in [:sigterm, :sighup] do
    send(owner, {:shutdown_signal, signal})
    :ok
  end

  @doc """
  What the trap does when `signal` arrives. The first signal tells `owner` and
  starts the watchdog that ends the VM at the deadline; a later one goes to
  the watchdog. Nothing here waits: the signal server runs every trap in turn.

  Options (tests): `:deadline_ms`, `:repeat_ms`, `:name` (the watchdog's),
  `:held` (`true`, or a hold from `startup_hold/0` or `section_hold/0`: while
  it holds, the watchdog starts with no deadline until `release_deadline/1`
  or `end_hold/2`) and `:halt`, a function of the exit code and
  `:deadline | :again`.
  """
  @spec deliver(pid(), :sigterm | :sighup, keyword()) :: :ok
  def deliver(owner, signal, opts \\ []) when is_pid(owner) and signal in [:sigterm, :sighup] do
    name = Keyword.get(opts, :name, @watchdog)

    case Process.whereis(name) do
      nil ->
        notify(owner, signal)
        arm(name, signal, opts)

      watchdog ->
        send(watchdog, {:again, signal, System.monotonic_time(:millisecond)})
        :ok
    end
  end

  @doc false
  @spec watch_update(pos_integer()) :: pid()
  def watch_update(deadline_ms) when is_integer(deadline_ms) and deadline_ms > 0 do
    owner = self()
    due = System.monotonic_time(:millisecond) + deadline_ms

    spawn(fn ->
      ref = Process.monitor(owner)

      receive do
        :cancel -> :ok
        {:DOWN, ^ref, :process, ^owner, _} -> :ok
      after
        wait_ms(due) -> halt(1, :deadline)
      end
    end)
  end

  @doc false
  @spec cancel_update(pid() | nil) :: :ok
  def cancel_update(nil), do: :ok

  def cancel_update(pid) when is_pid(pid) do
    send(pid, :cancel)
    :ok
  end

  @doc "The exit code for a signal: 128 + its number."
  @spec exit_code(:sigterm | :sighup) :: 129 | 143
  def exit_code(:sigterm), do: 143
  def exit_code(:sighup), do: 129

  @doc """
  Holds the close deadline: the watchdog does not end the VM at it while a
  detached session finishes its runs. A no-op when no signal has arrived.
  """
  @spec hold_deadline(atom()) :: :ok
  def hold_deadline(name \\ @watchdog), do: nudge(name, {:hold})

  @doc "Starts a fresh close deadline after `hold_deadline/1`."
  @spec release_deadline(atom()) :: :ok
  def release_deadline(name \\ @watchdog), do: nudge(name, {:release})

  @doc """
  pass 89a: a startup hold for `install/2`'s `held:` option. While it holds,
  a first signal tells the owner but arms the watchdog with no deadline.
  `end_hold/2` ends it in place: the traps stay installed.
  """
  @spec startup_hold() :: :atomics.atomics_ref()
  def startup_hold do
    hold = :atomics.new(1, signed: false)
    :ok = :atomics.put(hold, 1, 1)
    hold
  end

  @doc """
  pass 89a installer lane (round 3): a hold for `install/2`'s `held:` option
  that starts released; `begin_hold/1` holds it while a section that must
  run to its end runs, `end_hold/2` ends it.
  """
  @spec section_hold() :: :atomics.atomics_ref()
  def section_hold, do: :atomics.new(1, signed: false)

  @doc "pass 89a installer lane (round 3): holds a `section_hold/0` until `end_hold/2`."
  @spec begin_hold(:atomics.atomics_ref()) :: :ok
  def begin_hold(hold) when is_reference(hold), do: :atomics.put(hold, 1, 1)

  @doc """
  pass 89a: ends a startup or section hold. A first signal from now on gets
  its deadline at once. A watchdog that a held signal already started gets a
  fresh deadline now, once: a second call changes nothing. The hold is published
  before the watchdog is looked up, and `arm/3` checks it again after it
  registers, so a signal racing this call is never left without a deadline.
  """
  @spec end_hold(:atomics.atomics_ref(), atom()) :: :ok
  def end_hold(hold, name \\ @watchdog) when is_reference(hold) do
    :ok = :atomics.put(hold, 1, 0)
    nudge(name, {:release_held})
  end

  defp nudge(name, message) do
    case Process.whereis(name) do
      nil -> :ok
      watchdog -> send(watchdog, message) && :ok
    end
  end

  @doc "The words a session says when a signal closes it."
  @spec words(:sigterm | :sighup, boolean()) :: String.t()
  def words(signal, detached? \\ false)
  def words(:sigterm, _detached?), do: "stopped by SIGTERM; the live runs were stopped."

  def words(:sighup, true), do: "the terminal closed; the live runs finished first."

  def words(:sighup, false),
    do: "stopped by SIGHUP (the terminal closed); the live runs were stopped."

  # A trap that raises is removed by the signal server, and the signal after
  # it would find the VM's own answer again.
  defp safely(fun) do
    fun.()
    :ok
  catch
    kind, reason ->
      Logger.error("signal handler failed: #{Exception.format(kind, reason)}")
      :ok
  end

  defp trap(signal, id, fun) do
    _ = System.untrap_signal(signal, id)

    case System.trap_signal(signal, id, fun) do
      {:ok, _} ->
        true

      {:error, reason} ->
        Logger.error("could not trap #{signal}: #{inspect(reason)}")
        false
    end
  end

  defp replace_default_handler do
    case :gen_event.delete_handler(:erl_signal_server, :erl_signal_handler, []) do
      {:error, :module_not_found} ->
        :ok

      _removed ->
        trap(:sigquit, :ncode_quit, fn -> :erlang.halt() end)
        trap(:sigusr1, :ncode_usr1, fn -> :erlang.halt(~c"Received SIGUSR1") end)
        :ok
    end
  end

  # The watchdog outlives the session owner on purpose: it is what ends the
  # VM when the owner cannot. Its registered name is also what marks the first
  # signal as taken.
  defp arm(name, signal, opts) do
    halt = Keyword.get(opts, :halt, &halt/2)
    deadline = Keyword.get_lazy(opts, :deadline_ms, &deadline_ms/0)
    repeat = Keyword.get(opts, :repeat_ms, @repeat_ms)
    first_at = System.monotonic_time(:millisecond)
    held_at_arm = held?(opts)
    due = if held_at_arm, do: :infinity, else: first_at + deadline

    watchdog = spawn(fn -> watch(signal, first_at, due, deadline, repeat, halt) end)
    true = Process.register(watchdog, name)

    # pass 89a: `end_hold/2` may have run between `held?/1` above and the
    # register (its release found no watchdog); the watchdog then releases
    # itself, so the deadline still starts.
    if held_at_arm and not held?(opts), do: send(watchdog, {:release_held})
    :ok
  end

  # pass 89a: `held:` is `true`, or a hold from `startup_hold/0` while its
  # value is 1.
  defp held?(opts) do
    case Keyword.get(opts, :held, false) do
      true -> true
      hold when is_reference(hold) -> :atomics.get(hold, 1) == 1
      _ -> false
    end
  end

  defp watch(signal, first_at, due, deadline, repeat, halt) do
    receive do
      {:again, _signal, at} when at - first_at < repeat ->
        watch(signal, first_at, due, deadline, repeat, halt)

      {:again, again, _at} ->
        halt.(exit_code(again), :again)

      {:hold} ->
        watch(signal, first_at, :infinity, deadline, repeat, halt)

      {:release} ->
        due = System.monotonic_time(:millisecond) + deadline
        watch(signal, first_at, due, deadline, repeat, halt)

      {:release_held} when due == :infinity ->
        due = System.monotonic_time(:millisecond) + deadline
        watch(signal, first_at, due, deadline, repeat, halt)

      {:release_held} ->
        watch(signal, first_at, due, deadline, repeat, halt)
    after
      wait_ms(due) ->
        Logger.warning("closing on #{signal} took longer than #{due - first_at} ms")
        halt.(exit_code(signal), :deadline)
    end
  end

  defp wait_ms(:infinity), do: :infinity
  defp wait_ms(due), do: max(due - System.monotonic_time(:millisecond), 0)

  # Neither way out waits for the VM's ports to drain: the other end of one
  # may be the terminal that is gone.
  defp halt(code, :again), do: :erlang.halt(code, flush: false)

  defp halt(code, :deadline) do
    SwarmCodeCLI.Release.flush_logs(@log_flush_ms)
    :erlang.halt(code, flush: false)
  end
end
