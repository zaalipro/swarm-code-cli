defmodule SwarmCodeCLI.Release.Serve do
  @moduledoc """
  pass 89a: `ncode serve`. In the foreground it holds the data folder's lease,
  opens the guarded storage and serves `<runtime>/daemon.sock` for any number
  of clients (`SwarmCode.Daemon.Serve.Stack`), until SIGTERM, or SIGHUP when
  both its stdin and its stdout are terminals (`hangup_signals/2`).

  A client leaving stops nothing; the runs belong to the domain's run
  supervisor. Closing stops accepting (manifest and socket gone), then stops
  every run through `Daemon.Shutdown` (once: the storage's close does not run
  it again), then the serve's tree, then the storage, within
  `close_deadline_ms/0`. The signal traps are installed once, with a startup
  hold. A signal while the storage opens (a backup or a migration) starts no
  close deadline. The hold ends in place once the storage is open, or on any
  other way out of opening it. The serve also closes when its stack, its
  lease launcher or its Repo ends. Ctrl-C (SIGINT, untrappable under `+Bd`)
  ends the VM at once; use `ncode serve stop`.

  The projects' `session_end` hooks belong to that one `Daemon.Shutdown`:
  they run when the serve closes, never when a client leaves, once for the
  trusted projects opened since the serve's VM started, at most the 20
  opened most recently (`@session_end_projects`, the same cap as a
  session's close), each hook cut at 5 s and all of them ended within
  about 15 s (`Daemon.Shutdown`'s hook phases). A serve that ran for days and
  opened more projects runs no `session_end` hook for the older ones
  (pass 89a B12: kept as it is, an owner decision).

  From the close's start, before it stops accepting, every session stops
  draining its queue and refuses a launch: the close first sets the
  sessions' shared closing flag (what the stack's start answered, never its
  owner; gate C-4), then `Stack.quiesce/1` waits for every session before
  the runs stop, so neither a turn that ends while the listener stops nor
  a stopped turn starts a queued prompt. The socket
  path is asked of the launcher right before the stack starts, and only a
  live launcher answers it; storage lost after that answer, while the stack's
  start clears a stale manifest and socket at that path, is a race 89a does
  not close.
  """
  @compile {:no_warn_undefined,
            [
              SwarmCode.Daemon.Serve.Stack,
              SwarmCode.Daemon.RepoLauncher,
              SwarmCode.Daemon.WorkflowWatchdog,
              SwarmCode.Daemon.Platform.Paths
            ]}
  require Logger
  alias SwarmCode.Daemon.{RepoLauncher, WorkflowWatchdog}
  alias SwarmCode.Daemon.Serve.Stack
  alias SwarmCodeCLI.Release.{PersistedSession, ServeControl, Signals, Words}

  @doc """
  `ncode serve …` (the launcher checked the words). Halts the VM with the exit
  code. A control (anything but a serve in the foreground) traps SIGTERM and
  SIGHUP (`trap_control/1`), so OTP's `init:stop/0` (exit 0) never answers
  them: the control unwinds at a signal check and the signal is its exit
  code; `Signals`' watchdog bounds the wait, except while install's commit or
  a rollback runs (they hold it). A foreground serve installs its own traps
  (`foreground/1`).
  """
  def main(args, opts \\ []) do
    # cli020 B2: UTF-8 on stdout and stderr whatever the locale says.
    SwarmCodeCLI.Release.configure_io()
    control = if control?(args), do: trap_control(), else: []
    code = args |> run(control) |> signalled()
    flush(opts)
    # pass 89a T15-F3: the flush can wait up to 2 s, and a signal that came
    # meanwhile is the exit code too, never the code from before it.
    System.halt(signalled(code))
  end

  # `flush:` (child-VM tests only) stands in for `Release.flush_logs/0`, to
  # hold the VM inside the flush while a signal is sent.
  defp flush(opts), do: Keyword.get(opts, :flush, &SwarmCodeCLI.Release.flush_logs/0).()

  @doc """
  pass 89a installer lane (round 3, T15-F1/F5): traps SIGTERM and SIGHUP for
  this process with a section hold (`Signals.section_hold/0`) and returns the
  options that hand it to `ServeControl.install/1`, whose commit and every
  rollback hold it while they run: a signal during one of their steps (a
  `disable --now` can outlast `Signals.deadline_ms/0`) starts no deadline
  until they are done. `opts` go to `Signals.install/2` (child-VM tests).
  """
  @spec trap_control(keyword()) :: keyword()
  def trap_control(opts \\ []) do
    hold = Signals.section_hold()
    Signals.install(self(), Keyword.put(opts, :held, hold))
    [signal_hold: hold]
  end

  @doc """
  Runs `ncode serve …` and returns the exit code. `control` is
  `trap_control/1`'s answer (install takes it).
  """
  @spec run([String.t()], keyword()) :: non_neg_integer()
  def run(args, control \\ [])

  def run([], _control) do
    if linux?() do
      receipt? = System.get_env("NCODE_UPDATE_LAUNCH") == "1"
      System.delete_env("NCODE_UPDATE_LAUNCH")
      ServeControl.start(exit_receipt: receipt?)
    else
      foreground()
    end
  end

  def run(["--foreground"], _control), do: foreground()
  def run(["install"], control), do: ServeControl.install(control)
  def run(["status"], _control), do: ServeControl.status()
  def run(["stop"], _control), do: ServeControl.stop()
  def run(["logs"], _control), do: ServeControl.logs(200)

  def run(["logs", "--lines", lines], _control) do
    if lines =~ ~r/\A[0-9]{1,4}\z/ and String.to_integer(lines) in 1..5_000,
      do: ServeControl.logs(String.to_integer(lines)),
      else: usage("--lines needs a number from 1 to 5000.")
  end

  def run(_args, _control),
    do: usage("serve takes --foreground, install, status, stop or logs [--lines N].")

  @doc false
  # A signal that came while a control ran is its exit code (143 or 129).
  @spec signalled(non_neg_integer()) :: non_neg_integer()
  def signalled(code) do
    receive do
      {:shutdown_signal, signal} -> Signals.exit_code(signal)
    after
      0 -> code
    end
  end

  # The one line `update_check/1` prints on stdout, and only when no serve is
  # detected; `rel/overlays/bin/ncode` goes on only on exit 0 with this line.
  @clear_token "ncode update check: no ncode serve runs"

  @doc false
  @spec update_clear_token() :: String.t()
  def update_clear_token, do: @clear_token

  @doc """
  pass 89a (r3-contracts §1, Q19): `ncode update` runs this before its question,
  again after the answer, and before any download (`bin/swarm_code_cli eval`;
  not a subcommand). When no serve is detected it prints `update_clear_token/0`
  on stdout and halts with 0; otherwise it says why on stderr and halts with
  the refusal's status (3).

  The clearance is positive (T15-F2/F6): SIGTERM and SIGHUP are trapped, so
  OTP's `init:stop/0` (exit 0, no line) never answers them, and a signal that
  came during the check or the log flush is its exit code (143 or 129) with no
  line. `opts` (child-VM tests only): `preflight:` as in `update_check_code/1`,
  `flush:` in place of `Release.flush_logs/0`.
  """
  def update_check(opts \\ []) do
    SwarmCodeCLI.Release.configure_io()
    Signals.install(self())
    code = opts |> Keyword.take([:preflight]) |> update_check_code() |> signalled()
    flush(opts)
    code = signalled(code)
    if code == 0, do: IO.puts(@clear_token)
    System.halt(code)
  end

  @doc """
  The status `update_check/0` halts with. `opts`: `preflight:` (tests), a
  function answering like `ServeControl.update_preflight/1`: `:clear` or
  `{:refuse, failure}` (a `Words.failure/4` map), whose message and action are
  said as one line.
  """
  @spec update_check_code(keyword()) :: non_neg_integer()
  def update_check_code(opts \\ []) do
    preflight = Keyword.get(opts, :preflight, fn -> ServeControl.update_preflight([]) end)

    case preflight.() do
      :clear ->
        0

      {:refuse, %{status: status, message: message} = failure} ->
        words = Enum.reject([message, Map.get(failure, :action)], &(&1 in [nil, ""]))
        IO.puts(:stderr, Enum.join(words, " "))
        status
    end
  end

  @doc false
  # Whether `main/2` traps SIGTERM and SIGHUP for a control (T15-F7): every
  # command but a serve in the foreground (`--foreground`, and a bare
  # `serve` off Linux, which the launcher sends as `--foreground` on macOS).
  @spec control?([String.t()]) :: boolean()
  def control?(["--foreground"]), do: false
  def control?([]), do: linux?()
  def control?(_args), do: true

  defp linux?, do: match?({:unix, :linux}, :os.type())

  defp usage(sentence) do
    IO.puts(:stderr, "ncode: " <> sentence <> " Run 'ncode --help'.")
    2
  end

  @doc """
  The serve's state folder (its log): resolved like the database and the
  socket (`BootConfig.canonical/3`, `env: %{}`), so a serve started by systemd
  or cron and the shell reading its log agree whatever `XDG_*` each has.
  """
  @spec state_dir(Path.t()) :: Path.t()
  def state_dir(home \\ System.user_home!()) do
    case SwarmCode.Daemon.Platform.Paths.resolve(
           platform: platform(),
           mode: :production,
           home: home,
           env: %{}
         ) do
      {:ok, paths} -> paths.state
      _ -> fallback_state(home)
    end
  rescue
    _ -> fallback_state(home)
  end

  @doc "`serve.log` in `state_dir/0`."
  @spec log_path() :: Path.t()
  def log_path, do: Path.join(state_dir(), "serve.log")

  @doc """
  How long a signal's close of a serve may take: a session's close window
  (`Signals.deadline_ms/0`) plus the serve tree's own stop budget.
  """
  @spec close_deadline_ms() :: pos_integer()
  def close_deadline_ms, do: Signals.deadline_ms() + Stack.stop_budget_ms()

  @doc """
  pass 89a gate C (Q-13.3, option B): the longest a serve keeps its close
  deadline held while it opens its storage: the lease launcher's readiness
  (`PersistedSession.storage_ready_ms/0`, the verified backup and the
  migrations) plus the boot recovery (`PersistedSession.recovery_timeout_ms/0`).
  """
  @spec opening_bound_ms() :: pos_integer()
  def opening_bound_ms,
    do: PersistedSession.storage_ready_ms() + PersistedSession.recovery_timeout_ms()

  @doc """
  pass 89a gate C (Q-13.3, option B): the longest a stop can take, whenever it
  is asked for: a signal during the opening waits for it (`opening_bound_ms/0`)
  and then gets the whole `close_deadline_ms/0`. systemd's `TimeoutStopSec`
  and `ncode serve stop`'s wait derive from it, so systemd's SIGKILL does not
  end a serve that is still inside its own bounds.
  """
  @spec stop_window_ms() :: pos_integer()
  def stop_window_ms, do: opening_bound_ms() + close_deadline_ms()

  # Set once `Stack.start/1` answered `{:ok, …}` in this process (T8-F9).
  @started {__MODULE__, :stack_started}
  @update_watchdog {__MODULE__, :update_watchdog}

  @doc "Runs a serve in the foreground; returns its exit code."
  @spec foreground(keyword()) :: non_neg_integer()
  def foreground(opts \\ []) do
    hold = startup_hold(opts)
    opts = Keyword.put(opts, :installation, ServeControl.installation())
    # Idempotent: `Signals.end_hold/2` on an ended hold changes nothing, and
    # with `signals: false` there is no hold and nothing is touched.
    hold_done = fn -> end_hold(hold) end

    # pass 89a C19: asked under the traps (a signal meanwhile is queued, and
    # `main/2` makes it the exit code).
    case running_serve(opts) do
      nil ->
        open_and_serve(opts, hold_done)

      {:incompatible, probe} ->
        hold_done.()
        another_protocol(probe)

      pid ->
        hold_done.()
        already_running(pid)
    end
  end

  # pass 89a C19: a serve that already runs here answers its greeting; a
  # second one would otherwise reach the lease and be told the first is
  # "starting or stopping", which waiting never changes. Only the production
  # boot looks (a test boot or a stand-in storage never probes this machine's
  # runtime folder); `probe:` (tests) stands in for `ServeControl.probe/0`,
  # the controls' own default probe, whose manifest read takes the uid of a
  # bounded `id -u` (updates lane round 8, R3-14.9), never an unbounded one
  # while the signal traps hold.
  defp running_serve(opts) do
    probe =
      Keyword.get_lazy(opts, :probe, fn ->
        if is_nil(Keyword.get(opts, :boot)) and not Keyword.has_key?(opts, :storage),
          do: &ServeControl.probe/0,
          else: fn -> :stopped end
      end)

    case probe.() do
      {:running, %{pid: pid}} -> pid
      # round 11 (C14/D26): the lease excludes only a holder of the same data
      {:incompatible, probe} -> {:incompatible, probe}
      _not_running -> nil
    end
  end

  # pass 89a updates lane round 11 (C14/D26): another protocol's manifest
  # whose socket answers, or cannot be ruled out. Exit 3, nothing opened;
  # the version and pid only reach the words (r3-contracts R1).
  defp another_protocol(probe) do
    _ =
      PersistedSession.say(
        :stderr,
        "ncode: ncode serve version #{shown(Map.get(probe, :version))} (pid #{shown(Map.get(probe, :pid))}) speaks another protocol, and something may answer on its socket."
      )

    _ =
      PersistedSession.say(
        :stderr,
        "  Stop it with the ncode that started it, then start ncode serve again with this version; if none runs, see ncode serve status."
      )

    3
  end

  # r3-contracts §4: a nil pid or version of another serve is "unknown".
  defp shown(nil), do: "unknown"
  defp shown(value), do: to_string(value)

  # Exit 3 (startup refused): systemd starts it again only within the unit's
  # start limit (`Plan.unit_text/2`). A serve that greets as process 1 (a container's
  # first process) is never ended by `ncode serve stop` (R3-14.3), so the
  # words say to stop it where it runs (updates lane round 8).
  defp already_running(pid) do
    _ = PersistedSession.say(:stderr, "ncode: ncode serve is already running (pid #{pid}).")

    action =
      if ServeControl.stoppable_pid?(pid),
        do: "stop it with ncode serve stop before you start another.",
        else: elsewhere(pid) <> " before you start another."

    _ = PersistedSession.say(:stderr, "  ncode and ncode -p attach to it; " <> action)
    3
  end

  @doc false
  # The first start's line, with the pid its manifest publishes (updates
  # lane round 9, R3-14.3): `ncode serve stop` never ends process 1 (a serve
  # that is a container's first process), so then it says to stop it where
  # it runs, as a second start beside it does.
  @spec listening_words(String.t(), integer()) :: String.t()
  def listening_words(socket, pid) do
    "ncode serve: listening on #{socket}; " <>
      if ServeControl.stoppable_pid?(pid),
        do: "ncode serve stop ends it.",
        else: elsewhere(pid) <> "."
  end

  defp elsewhere(pid),
    do:
      "ncode serve stop cannot end process #{pid}: stop it where it runs (if it is a container's first process, stop that container)"

  defp open_and_serve(opts, hold_done) do
    # `after_hold:` (child-VM tests only, R3-8.12): runs at the storage
    # cleanup's entry, after the hold ended, to stall that cleanup.
    after_hold = Keyword.get(opts, :after_hold, fn -> :ok end)

    storage =
      Keyword.get(opts, :storage, fn boot, log, fun ->
        PersistedSession.with_serve_storage(
          boot,
          log,
          fun,
          [
            before_close: fn ->
              hold_done.()
              after_hold.()
            end
          ] ++ Keyword.take(opts, [:boot_run, :recovery_timeout_ms])
        )
      end)

    # B45: the hold also ends when the storage call throws, exits or raises
    # before any `before_close` ran (a fake storage, or a raise in
    # `with_serve_storage/4` outside `with_launcher/3`).
    _ = Process.delete(@started)

    result =
      try do
        storage.(Keyword.get(opts, :boot), log_path(), &run_stack(&1, hold_done, opts))
      after
        hold_done.()
        Signals.cancel_update(Process.delete(@update_watchdog))
      end

    # T8-F9: whether the stack had started comes from this process's own
    # control flow (`start_and_serve/3`), never from the failure's words.
    started? = Process.delete(@started) == true

    case result do
      {:ok, code} -> code
      {:error, failure} -> refused(failure, started?)
    end
  end

  # B44: one hold, shared by the traps and this process; the traps are
  # installed once and `Signals.end_hold/2` ends the hold in place (the
  # watchdog `Signals` registers by default; no other name).
  # `signals: false` (tests) installs nothing, holds nothing and never
  # touches the watchdog. `close_deadline_ms:` (child-VM tests only) replaces
  # `close_deadline_ms/0` as the traps' deadline. `install_signals:` (tests
  # only, GB1a-B19) replaces `Signals.install/2`, to record its options.
  defp startup_hold(opts) do
    if Keyword.get(opts, :signals, true) do
      hold = Signals.startup_hold()
      install = Keyword.get(opts, :install_signals, &Signals.install/2)

      install.(self(),
        signals:
          hangup_signals(:prim_tty.isatty(:stdin) == true, :prim_tty.isatty(:stdout) == true),
        held: hold,
        deadline_ms: Keyword.get_lazy(opts, :close_deadline_ms, &close_deadline_ms/0)
      )

      hold
    end
  end

  defp end_hold(nil), do: :ok
  defp end_hold(hold), do: Signals.end_hold(hold)

  # C05: the refusal also goes to serve.log, flushed: a serve started in the
  # background has its stderr in serve.out or the journal. The sentence and
  # its action are fixed words with no secret in them.
  defp refused(failure, started?) do
    words = String.trim("#{failure.message} #{failure.action}")

    if started?,
      do: Logger.error("ncode serve stopped: " <> words),
      else: Logger.error("ncode serve could not start: " <> words)

    _ = SwarmCodeCLI.Release.flush_logs()
    PersistedSession.report(failure, log_path())
  end

  @doc false
  # GB1a-B01: SIGHUP ends a serve only when both its stdin and its stdout are
  # terminals (the terminal closed). nohup (which redirects stdout and leaves
  # stdin on the terminal), cron, systemd or a redirected stdout leave SIGHUP
  # ignored (`Signals.install/2`), so it never ends such a serve.
  @spec hangup_signals(boolean(), boolean()) :: [:sigterm | :sighup]
  def hangup_signals(true, true), do: [:sigterm, :sighup]
  def hangup_signals(_stdin_tty?, _stdout_tty?), do: [:sigterm]

  defp run_stack(launcher, hold_done, opts) do
    # B45/B58: the storage is open. From here every way out runs under the
    # close deadline, and the traps stay installed (B44).
    hold_done.()

    case watch_storage(launcher, opts) do
      {:ok, watched} ->
        try do
          start_and_serve(launcher, watched, opts)
        after
          Enum.each(Map.keys(watched), &Process.demonitor(&1, [:flush]))
        end

      :storage_gone ->
        Logger.error(
          "ncode serve: its storage stopped before the serve started; the serve closes"
        )

        1
    end
  end

  defp start_and_serve(launcher, watched, opts) do
    version = Application.spec(:swarm_code_daemon, :vsn) |> to_string()
    api = stack_api(opts)

    # T8-F4: the socket is asked right before the stack's start; a launcher
    # that is no longer live (its storage closed, its lease released) answers
    # `:not_ready`, and the stack never starts.
    with {:ok, socket} <- socket_path(launcher, opts),
         {:ok, stack, info} <- start_stack(api, socket, version, opts) do
      Process.put(@started, true)
      serve({stack, closer(info)}, socket, watched, opts)
    else
      {:error, :not_ready} ->
        Logger.error(
          "ncode serve: its storage stopped before the serve started; the serve closes"
        )

        1

      # round 11 (C14/D26): the stack's cleanup left them as they were; exit 3
      # (systemd starts it again only within the unit's start limit)
      {:taken, reason, socket} ->
        {message, action} = taken_words(reason, socket)
        Logger.error("ncode serve could not start: " <> message <> " " <> action)
        _ = PersistedSession.say(:stderr, "ncode: " <> message)
        _ = PersistedSession.say(:stderr, "  " <> action)
        3

      # round 13: what the cleanup moved aside and left there, named; exit 3
      # for a replacement it could not put back, 1 for a leftover it could
      # not remove (a start after it finds neither)
      {:aside, reason, socket, aside} ->
        {code, message, action} = aside_words(reason, socket, aside)
        Logger.error("ncode serve could not start: " <> message <> " " <> action)
        _ = PersistedSession.say(:stderr, "ncode: " <> message)
        _ = PersistedSession.say(:stderr, "  " <> action)
        code

      {:error, reason} ->
        Logger.error("ncode serve could not start: #{inspect(reason)}")

        _ =
          PersistedSession.say(
            :stderr,
            "ncode: ncode serve could not open its socket (#{inspect(reason)}); see #{log_path()}."
          )

        1
    end
  end

  defp start_stack(api, socket, version, opts) do
    case api.start.(
           [
             socket_path: socket,
             version: version,
             setup_words: &Words.setup_words/1,
             update_owner:
               if(ServeControl.stoppable_pid?(String.to_integer(System.pid())), do: self()),
             installation: Keyword.fetch!(opts, :installation)
           ] ++
             Keyword.get(opts, :stack, [])
         ) do
      {:error, reason} when reason in [:foreign_manifest, :socket_in_use, :manifest_unverified] ->
        {:taken, reason, socket}

      {:error, {reason, aside}}
      when reason in [:socket_in_use, :manifest_unverified, :serve_unavailable] and
             is_binary(aside) ->
        {:aside, reason, socket, aside}

      started_or_failed ->
        started_or_failed
    end
  end

  # Round 13: an entry the stack's cleanup moved to a hidden name in the
  # runtime folder (`Manifest.remove_same/3`) and left there: a replacement
  # that appeared while this serve started and could not be put back
  # without replacing what is at the path now, or a leftover of an earlier
  # serve that could not be removed there. Only its name is said.
  defp aside_words(:serve_unavailable, _socket, aside),
    do:
      {1,
       "ncode serve could not remove what an earlier serve left; it was moved to #{aside} and left there.",
       "Once ps -A -o pid=,command= lists no ncode serve, remove #{aside}, then start ncode serve again."}

  # Round 14: the replacement's way out never moves it over what is at the
  # path now (its put-back fails when something is there again, for a
  # folder, or when it cannot be linked): that entry stays as it is, and the
  # aside goes back only where nothing is.
  defp aside_words(reason, socket, aside) do
    path =
      if reason == :socket_in_use,
        do: socket,
        else: Path.join(Path.dirname(socket), "daemon.json")

    {3,
     "#{path} was replaced while this serve started, and what replaced it could not be put back, so it was moved to #{aside} and left there.",
     "Check what it is with ls -la #{aside}; leave whatever is at #{path} now as it is; once you know, move it back to #{path} only if nothing is there, or remove it, then start ncode serve again."}
  end

  # Round 11 (C14/D26): what the stack's cleanup refused to remove. Another
  # protocol's manifest is removed by hand once no serve runs (no serve
  # ever removes it); a socket something answers on is for status to name.
  defp taken_words(:foreign_manifest, socket) do
    manifest = Path.join(Path.dirname(socket), "daemon.json")

    {"#{manifest} names an ncode serve of another protocol, which this ncode never removes.",
     "Stop that serve with the ncode that started it; if none runs, and ps -A -o pid=,command= lists no ncode serve, remove #{manifest}, then start ncode serve again."}
  end

  defp taken_words(:socket_in_use, socket),
    do:
      {"something answers on #{socket}, or ncode could not tell whether it does, so this serve does not take it over.",
       "Run ncode serve status, which says what it found; once nothing uses #{socket}, start ncode serve again."}

  # Round 12 (C14/D26): a manifest the stack's cleanup could not verify as a
  # leftover of its own protocol (another owner or mode, not a regular file,
  # no manifest inside, or one that appeared while this serve started): no
  # serve removes it, so the way out, once checked, is by hand.
  defp taken_words(:manifest_unverified, socket) do
    manifest = Path.join(Path.dirname(socket), "daemon.json")

    {"#{manifest} is not a manifest this ncode serve can confirm it left, so it is left as it was.",
     "Check it with ls -l #{manifest}; if ps -A -o pid=,command= lists no ncode serve, remove #{manifest}, then start ncode serve again."}
  end

  # B49: the stack is owned from its start. Its monitor comes first. A
  # callback that fails still gets the ordered close, and then fails as it
  # did (`guarded/1` reports it). An exception in `else` is not caught by
  # this `catch`, so the close runs once.
  defp serve({stack, closer} = started, socket, watched, opts) do
    stack_ref = Process.monitor(stack)

    try do
      Keyword.get(opts, :on_stack, fn _stack -> :ok end).(stack)

      # It reads the sessions' closing flag: an update that found the serve idle
      # sets it before this process hears of it.
      WorkflowWatchdog.start(closing: closer.closing)

      _ = PersistedSession.say(:stderr, listening_words(socket, String.to_integer(System.pid())))

      Logger.info("ncode serve started (pid #{System.pid()})")

      case await_close(stack, stack_ref, watched, closer.closing) do
        :update ->
          if Keyword.get(opts, :signals, true) do
            deadline = Keyword.get_lazy(opts, :close_deadline_ms, &close_deadline_ms/0)
            Process.put(@update_watchdog, Signals.watch_update(deadline))
          end

          Logger.info("ncode serve: closing for an idle update")
          0

        code ->
          code
      end
    catch
      kind, reason ->
        stacktrace = __STACKTRACE__
        _ = close_after_failure(started, opts)
        :erlang.raise(kind, reason, stacktrace)
    else
      code -> close(started, code, opts)
    after
      Process.demonitor(stack_ref, [:flush])
    end
  end

  # Gate C (GCS4): what the close's fence and quiesce take of the stack's
  # start (the sessions table and its closing flag), so neither waits on the
  # owner; never the nonce.
  defp closer(info) when is_map(info), do: Map.take(info, [:sessions, :closing])

  defp await_close(stack, stack_ref, watched, closing) do
    receive do
      # The local reference belongs to this stack alone, never to a wire
      # request. A successful update is a normal exit, not a signal or crash.
      {:serve_update, ^closing} when is_reference(closing) ->
        if :atomics.get(closing, 1) == 1,
          do: :update,
          else: await_close(stack, stack_ref, watched, closing)

      {:shutdown_signal, signal} when signal in [:sigterm, :sighup] ->
        Logger.info("ncode serve: closing on #{signal}")
        Signals.exit_code(signal)

      {:DOWN, ^stack_ref, :process, ^stack, _reason} ->
        Logger.error("ncode serve: a part of the serve stopped; the serve closes")
        1

      {:DOWN, ref, :process, _pid, _reason} when is_map_key(watched, ref) ->
        Logger.error("ncode serve: its storage stopped; the serve closes")
        1
    end
  end

  # Open question 15: nobody new attaches, the runs stop, then the tree.
  # B48 (its controller direction): a timeout of `stop_accepting/1` or
  # `stop/1` does not end the close; it makes the code 1. `Stack.stop/1` runs
  # once, also when stopping the runs raised, and is never retried. The runs
  # stop once: `stop_the_runs/1` marks the shutdown as taken before it calls
  # `stop_live_runs/0`, and the storage's close then skips its fallback.
  # T8-F1: between the two, every session stops draining its queue, so a
  # turn the runs' stop ends starts no queued prompt after the shutdown took
  # its snapshot of the live runs. Gate C (GCS4): the quiesce takes the
  # start's `closer/1`, never the owner, so an owner that answered neither
  # in time (both bounds spent) still leaves every session closing, and
  # refusing launches, before the runs stop. Gate C-4: the sessions are
  # closing from the close's start (`fence/1`, before `stop_accepting/1`),
  # on every way into it. No paused workflow is resumed from then on either:
  # each resume asks that flag first, and one that has begun ends before
  # `WorkflowWatchdog.stop/0` returns, so the runs' stop finds its run.
  defp close({stack, closer}, code, opts) do
    :ok = fence(closer)
    :ok = WorkflowWatchdog.stop()
    api = stack_api(opts)
    accepting = api.stop_accepting.(stack)
    quiesced = api.quiesce.(closer)
    runs = stop_the_runs(opts)
    stopped = api.stop.(stack)

    if accepting != :ok,
      do: Logger.error("ncode serve: it did not stop accepting within its bound")

    if quiesced != :ok,
      do:
        Logger.error(
          "ncode serve: its sessions did not stop taking queued prompts within its bound"
        )

    if stopped != :ok,
      do:
        Logger.error("ncode serve: its sessions did not stop within #{Stack.stop_budget_ms()} ms")

    case runs do
      {:raised, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
      :ok -> if accepting == :ok and quiesced == :ok and stopped == :ok, do: code, else: 1
    end
  end

  # Gate C-4 (GCS4, README: from the start of a SIGTERM close no queued
  # prompt starts and a send that reaches a session is refused): the close's
  # first step sets the sessions' shared closing flag, the `:atomics` cell of
  # the stack's start (`Stack.quiesce/1` sets it again). `stop_accepting/1`
  # can take the Service's whole stop, or its bound when the owner does not
  # answer; meanwhile every backend reads the flag before it drains its
  # queue (a turn that ends then leaves its successor queued) and before it
  # admits a launch (one from a connection not yet closed is refused
  # `busy`). A write, not a call: nothing can hold it up.
  defp fence(%{closing: closing}), do: :atomics.put(closing, 1, 1)

  # `stack_api:` (tests only) replaces any of the stack's calls, to record
  # their order or stand in for them.
  defp stack_api(opts) do
    Map.merge(
      %{
        start: &Stack.start/1,
        stop_accepting: &Stack.stop_accepting/1,
        quiesce: &Stack.quiesce/1,
        stop: &Stack.stop/1
      },
      Map.new(Keyword.get(opts, :stack_api, []))
    )
  end

  # B42: the mark comes before the call, so the storage's close skips its
  # fallback even when this shutdown raises or times out.
  defp stop_the_runs(opts) do
    :ok = PersistedSession.mark_shutdown_taken()
    _ = Keyword.get(opts, :stop_runs, &PersistedSession.stop_live_runs/0).()
    :ok
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end

  defp close_after_failure(started, opts) do
    close(started, 1, opts)
  catch
    kind, reason ->
      Logger.error(
        "ncode serve: its close after a failure failed: #{Exception.format(kind, reason)}"
      )

      1
  end

  # B43: the lease's launcher and the Repo, looked up and monitored before
  # the socket. `RepoLauncher.fail/2` stops the Repo and keeps the launcher
  # alive, so both are watched. A Repo already gone is the storage gone
  # (exit 1). `storage_pids:` (tests) replaces the lookup; `[]` watches
  # nothing.
  defp watch_storage(launcher, opts) do
    case Keyword.fetch(opts, :storage_pids) do
      {:ok, pids} ->
        {:ok, monitor_all(pids)}

      :error ->
        case Process.whereis(SwarmCode.Domain.Repo) do
          repo when is_pid(repo) -> {:ok, monitor_all([launcher, repo])}
          nil -> :storage_gone
        end
    end
  end

  defp monitor_all(pids),
    do: for(pid <- pids, is_pid(pid), into: %{}, do: {Process.monitor(pid), pid})

  defp socket_path(launcher, opts) do
    case Keyword.fetch(opts, :socket_path) do
      {:ok, path} -> {:ok, path}
      :error -> RepoLauncher.socket_path(launcher)
    end
  catch
    # A launcher already gone is the storage gone.
    :exit, _gone -> {:error, :not_ready}
  end

  defp platform, do: if(match?({:unix, :darwin}, :os.type()), do: :macos, else: :linux)

  defp fallback_state(home) do
    if platform() == :macos,
      do: Path.join([home, "Library", "Logs", "SwarmCode"]),
      else: Path.join([home, ".local", "state", "swarm-code"])
  end
end
