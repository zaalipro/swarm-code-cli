defmodule SwarmCodeCLI.Release.PersistedSession do
  @moduledoc """
  The saved `ncode` session: guarded storage, session selection, provider
  resolution, the terminal UI, and an orderly close.

  Nothing here raises to the terminal (pass70 B3). Every failure becomes one
  human sentence plus what to do, printed on stderr after the terminal is
  restored, and an exit status: 1 failure, 2 usage, 3 startup refused. The
  details go to the private log (`log_path/0`), which also receives every
  Logger message while the session runs, never the tty. After a session ends a
  short summary is printed to the main screen (pass70 B9).
  """
  @compile {:no_warn_undefined,
            [
              SwarmCode.Daemon.FoundationGate.BootConfig,
              SwarmCode.Daemon.Platform.Paths,
              SwarmCode.Daemon.Schema.Refusal,
              SwarmCode.Daemon.RepoLauncher,
              SwarmCode.Daemon.Service.SessionConfiguration,
              SwarmCode.Daemon.Service.SessionSelection,
              SwarmCode.Daemon.StartupError,
              SwarmCode.Daemon.Boot,
              SwarmCode.Daemon.Shutdown,
              SwarmCode.Domain.Engine,
              SwarmCode.Daemon.WorkflowWatchdog,
              SwarmCode.Domain.Engine.CrashReport,
              SwarmCode.Domain.Repo,
              SwarmCode.Domain.Tools.Path,
              Ecto.UUID
            ]}
  require Logger
  alias SwarmCode.Daemon.{RepoLauncher, WorkflowWatchdog}
  alias SwarmCode.Daemon.FoundationGate.BootConfig
  alias SwarmCode.Daemon.Service.{PersistedBackend, SessionConfiguration, SessionSelection}
  alias SwarmCode.Domain.Engine.CrashReport
  alias SwarmCodeCLI.Companion
  alias SwarmCodeCLI.Release.{Attach, Detach, ServeClient, Signals, Words}
  alias SwarmCodeCLI.UI.{Capabilities, Init, SessionRuntime, Size}
  alias SwarmCodeCLI.UI.DataSource.Daemon
  alias SwarmCodeCLI.UI.Renderer.RatatuiPort.Owner

  alias SwarmCodeCLI.Release.TerminalPreferences

  # cli020 B12/B13: what the interactive TUI answers with the Providers page.
  @setup_reasons [:provider_required, :model_required, :endpoint_required]

  @exit_failure 1
  @exit_usage 2

  # cli020 §8.4: the Preferences fields E adds, passed into the launch map
  # unchanged (like `mouse?`) for D's `UI.Init`/`State`.
  @passthrough_preferences [
    :panel_mode,
    :notify,
    :title?,
    :paste_collapse_lines,
    :exit_transcript,
    :wheel_lines,
    :notice_seconds,
    :hint_letters,
    :reduced_motion,
    :palette,
    :status_items
  ]

  @log_bytes 2_097_152
  @log_files 3

  # pass 89a gate C (Q-13.3, option B): the bounds of the storage's opening,
  # the lease launcher's readiness (the verified backup and the migrations)
  # and the serve's boot recovery. `Serve.opening_bound_ms/0` adds them to a
  # stop's window, so systemd's TimeoutStopSec covers the opening too.
  @storage_ready_ms 120_000
  @recovery_timeout_ms 30_000

  @typedoc """
  A failure the user reads: exit status, one sentence, one action. `:code` is
  the `StartupError` code of a startup refusal (`:cause` its typed cause, when
  it has one) and `:reason` the atom of a session failure;
  `Release.Reasons.for_failure/1` turns them into the `reason` word of
  `-p --json`.
  """
  @type failure :: %{
          required(:status) => 1..3,
          required(:message) => String.t(),
          required(:action) => String.t(),
          optional(:code) => atom(),
          optional(:cause) => atom(),
          optional(:reason) => atom()
        }

  @doc "Runs the packaged TUI session. Returns the process exit status; never raises."
  @spec run() :: non_neg_integer()
  def run, do: main(nil, label: :release)

  # The packaged entry points a release may start, chosen by `SWARM_RELEASE_MODE`
  # from this fixed table (runtime input never names a module). `tui` is the
  # default whenever `SWARM_RELEASE_TUI=1`. Each entry returns the exit status.
  # The headless modes (`-p`, `--plain`) do not start the release: the
  # launcher evaluates `SwarmCodeCLI.Release.main/1`, which opens the session
  # through `with_saved_session/2`. The table lives here, under `release/`,
  # the one CLI directory allowed to look modules up at run time (the UI
  # architecture test).
  @entries %{"tui" => {__MODULE__, :run}}

  @doc "Runs the release entry named by `SWARM_RELEASE_MODE`; returns the exit status."
  @spec run_entry(String.t()) :: non_neg_integer()
  def run_entry(mode) when is_binary(mode) do
    with {module, function} <- Map.get(@entries, mode),
         true <- Code.ensure_loaded?(module) and function_exported?(module, function, 0) do
      apply(module, function, [])
    else
      _ ->
        IO.puts(
          :stderr,
          "ncode: this build has no #{inspect(mode)} mode. Run ncode --help."
        )

        @exit_usage
    end
  end

  @doc """
  Runs the TUI session for a development launcher (`scripts/dev/run_saved_session.sh`).
  Same behaviour as `run/0`, plus a first stderr line naming the conversation.
  """
  @spec run_dev() :: non_neg_integer()
  def run_dev, do: main(nil, label: :dev)

  # A trusted test runner passes this directly. No environment variable or
  # production command-line option can select an alternate database path.
  @spec run_for_test(keyword() | struct()) :: non_neg_integer()
  def run_for_test(boot_config) do
    if mix_test?(),
      do: main(boot_config, label: :dev),
      else: report(failure(@exit_usage, "Test boot configuration requires MIX_ENV=test.", ""))
  end

  @doc false
  # pass 89a gate C (B05, the TUI's own path): the TUI's storage and close
  # (`with_storage/4` around `tui/3`) for a test that has no terminal.
  # `ui_seams` go to `run_ui/5` (`:start_source`, `:screen`, `:sweep`; the
  # transport is `:own`, so the session's own backend and Service start), and
  # `:on_session` (session → any) runs first, inside the opened session.
  # Returns `with_storage/4`'s answer, the summary's `stopped` included.
  # Refused outside MIX_ENV=test.
  @spec tui_session_for_test(keyword() | struct(), Path.t(), keyword()) :: term()
  def tui_session_for_test(boot_config, root, ui_seams) when is_list(ui_seams) do
    if mix_test?() do
      {on_session, ui_seams} = Keyword.pop(ui_seams, :on_session, fn _session -> :ok end)

      guarded(fn ->
        route_logger!(log_path(boot_config))
        start_applications!()

        with_storage(
          boot_config,
          fn session ->
            _ = on_session.(session)
            tui(session, nil, ui_seams: ui_seams)
          end,
          root,
          conversation: :new,
          interactive: true
        )
      end)
    else
      {:error, failure(@exit_usage, "Test boot configuration requires MIX_ENV=test.", "")}
    end
  end

  @doc """
  Contract for headless entry points (owner E, `ncode -p` / `--plain`):
  boots guarded storage and the saved runtime exactly like the TUI (log file,
  lease, migrations, session selection, provider resolution, boot recovery),
  calls `fun.(session)` with `%{project: _, conversation: _, notice: _}`, then
  stops live runs and closes storage. `options`: `:project_root` (default
  `SWARM_PROJECT_ROOT` or cwd), `:conversation` (`:latest | :new | uuid`,
  default from `SWARM_CONVERSATION`), `:boot_config` (as
  `with_foundation/2`'s; default the canonical one). Returns
  `{:ok, fun_result}` or `{:error, failure}`; print a failure with
  `report/1`. Never raises. The live runs stop once (`Daemon.Shutdown`, its
  `session_end` hooks included): after `fun`, or by the storage's close
  when `fun` raised or the session never opened.
  """
  @spec with_saved_session(keyword(), (map() -> term())) :: {:ok, term()} | {:error, failure()}
  def with_saved_session(options \\ [], fun) when is_list(options) and is_function(fun, 1) do
    guarded(fn ->
      root = Keyword.get_lazy(options, :project_root, &project_root/0)
      selection = Keyword.get_lazy(options, :conversation, &selection_from_env/0)
      check_root!(root)
      route_logger!(log_path(nil))
      start_applications!()

      with_storage(
        Keyword.get(options, :boot_config),
        fn session ->
          result = fun.(session)
          # pass 89a gate C (B05): this stop is the session's one shutdown.
          :ok = mark_shutdown_taken()
          {:ok, result, %{stopped: stop_live_runs()}}
        end,
        root,
        conversation: selection
      )
    end)
    |> case do
      {:ok, {:ok, result, _summary}} -> {:ok, result}
      {:ok, {:error, failure}} -> {:error, failure}
      {:error, failure} -> {:error, failure}
    end
  end

  @doc """
  C-FEAT-13: sends the VM's logs to the private log file (and off the console)
  before a session opens (`path`, default cli.log; `ncode serve` passes
  serve.log), for an entry such as `ncode acp` whose stdout belongs to a
  protocol. `with_saved_session/2` does the same for every prompt.
  """
  @spec route_logs(Path.t()) :: :ok
  def route_logs(path \\ log_path(nil)), do: route_logger!(path)

  @doc """
  pass 89a gate C (Q-13.3): how long the storage's opening may wait for the
  lease launcher (the verified backup and the migrations), in ms.
  """
  @spec storage_ready_ms() :: pos_integer()
  def storage_ready_ms, do: @storage_ready_ms

  @doc """
  pass 89a gate C (Q-13.3): the serve's boot recovery bound (`:recovery_timeout_ms`
  of `with_serve_storage/4`'s options, by default), in ms.
  """
  @spec recovery_timeout_ms() :: pos_integer()
  def recovery_timeout_ms, do: @recovery_timeout_ms

  @doc """
  pass74 S1-14: the foundation-only boot of `ncode config` — the log file,
  the lease and the verified migrations (guarded storage); no session
  selection, no provider resolution, no boot recovery, no daemon socket.
  Returns `{:ok, fun.()}` or `{:error, failure}` (a startup refusal carries
  its `:code`). Never raises.
  """
  @spec with_foundation(keyword(), (-> term())) :: {:ok, term()} | {:error, failure()}
  def with_foundation(options \\ [], fun) when is_list(options) and is_function(fun, 0) do
    guarded(fn ->
      route_logger!(log_path(nil))
      start_applications!()
      version = Application.spec(:swarm_code_daemon, :vsn) |> to_string()

      boot =
        Keyword.get_lazy(options, :boot_config, fn ->
          BootConfig.canonical(platform(), System.user_home!(), version)
        end)

      with_launcher(boot, [], fn -> {:ok, fun.()} end)
    end)
    |> case do
      {:ok, {:ok, result}} -> {:ok, result}
      {:ok, {:error, failure}} -> {:error, failure}
      {:error, failure} -> {:error, failure}
    end
  end

  @doc """
  pass 89a: `ncode serve`'s storage. It runs these steps:

  1. the log file `log`;
  2. the applications;
  3. the serve's storage record beside `log` (`ServeLifecycle`; removed
     only once the storage's close was confirmed);
  4. the lease and the guarded storage (desktop check, verified migrations);
  5. the boot recovery;
  6. `fun.(launcher)`.

  Once the lease's launcher has started, every way out closes the owned
  runtime: first `opts[:before_close]` runs, then the live runs of every
  conversation stop through `Daemon.Shutdown`, unless `fun`'s close already
  marked and ran it (`with_shutdown_once/1`, `mark_shutdown_taken/0`), then
  the applications stop and the storage closes. A failure before the
  launcher has started (the log file, the applications, the launcher's own
  start) never reaches `opts[:before_close]`; `Serve.foreground/1`'s own
  `after` ends its startup hold there. Returns `{:ok, fun_result}` or
  `{:error, failure}`; never raises.
  """
  @spec with_serve_storage(term(), Path.t(), (pid() -> term()), keyword()) ::
          {:ok, term()} | {:error, failure()}
  def with_serve_storage(test_boot, log, fun, opts \\ [])
      when is_binary(log) and is_function(fun, 1) and is_list(opts) do
    guarded(fn ->
      route_logger!(log)
      start_applications!()
      version = Application.spec(:swarm_code_daemon, :vsn) |> to_string()
      boot = test_boot || BootConfig.canonical(platform(), System.user_home!(), version)

      # B42: the serve-only mark covers `with_launcher/3` as a whole, so its
      # `close_owned_runtime/1` sees what the serve's close did. pass 89a
      # updates lane round 3 (B1): the serve's storage record covers it too.
      with_storage_record(Path.dirname(log), fn after_close ->
        with_shutdown_once(fn ->
          with_launcher(
            boot,
            [before_close: Keyword.get(opts, :before_close), after_close: after_close],
            fn launcher ->
              # T8-F2: the recovery has ended (or its worker is dead) before the
              # serve publishes anything; past its bound the serve refuses.
              case recover_strictly(
                     Keyword.get(opts, :boot_run, &SwarmCode.Daemon.Boot.run/0),
                     Keyword.get(opts, :recovery_timeout_ms, @recovery_timeout_ms)
                   ) do
                :ok ->
                  {:ok, fun.(launcher)}

                {:error, :recovery_timeout} ->
                  {:error,
                   failure(
                     @exit_failure,
                     "ncode serve could not finish recovering its data in time.",
                     "Run ncode serve again; if this repeats, check serve.log.",
                     :startup_failed
                   )}
              end
            end
          )
        end)
      end)
    end)
    |> case do
      {:ok, {:ok, result}} -> {:ok, result}
      {:ok, {:error, failure}} -> {:error, failure}
      {:error, failure} -> {:error, failure}
    end
  end

  # pass 89a updates lane round 3 (B1): the serve's storage record
  # (`ServeLifecycle`) in `dir`, written before the launcher asks for the
  # lease and removed only once the storage's close was confirmed
  # (`after_close` hears `:closed` from `close_owned_runtime/1`); otherwise
  # it stays and names this VM's pid, which is gone once the serve halts.
  # The lease's owner record is published after the lease is taken and
  # removed before it is let go, so without this a serve holds the lease
  # unseen for a moment at each end. A record that cannot be written refuses
  # the serve before the lease (`ncode update` could not see it).
  defp with_storage_record(dir, fun) do
    key = {__MODULE__, :serve_storage_closed, make_ref()}

    case SwarmCodeCLI.Release.ServeLifecycle.enter(dir,
           liveness: &SwarmCodeCLI.Release.ServeControl.liveness/2
         ) do
      {:ok, own} ->
        try do
          fun.(fn closed -> Process.put(key, closed) end)
        after
          if Process.delete(key) == :closed,
            do: _ = SwarmCodeCLI.Release.ServeLifecycle.leave(own)
        end

      {:error, _reason} ->
        fail!(
          @exit_failure,
          "ncode serve could not record its start in #{dir}.",
          "Make that folder yours and writable (mode 700), then run ncode serve again."
        )
    end
  end

  @doc false
  # pass 89a (T8-F2): `ncode serve`'s boot recovery. `fun` runs in an
  # unlinked task of a supervisor this call owns (GB1a-T8-OOS-link), dead
  # whenever this returns: past `timeout` it is killed and the answer is
  # `{:error, :recovery_timeout}`. A raise or exit inside `fun` is caught in
  # the worker, logged, and the start goes on, as in `boot_runtime/0`. A
  # worker ended from outside (a linked exit, a kill) left the recovery in an
  # unknown state: logged with a fixed category, never its reason, and
  # answered with the same refusal as the timeout (GB1a-T8-OOS-link, round
  # 2). The caller never ends with it. (`ncode` itself keeps
  # `boot_runtime/0`.)
  @spec recover_strictly((-> term()), timeout()) :: :ok | {:error, :recovery_timeout}
  def recover_strictly(fun, timeout) when is_function(fun, 0) do
    worker = fn ->
      try do
        _ = fun.()
        :ok
      catch
        kind, reason -> {:failed, CrashReport.format(kind, reason, __STACKTRACE__)}
      end
    end

    case fun_with_deadline(worker, timeout) do
      {:ok, :ok} ->
        :ok

      {:ok, {:failed, text}} ->
        Logger.error("boot recovery failed: " <> text)
        :ok

      :exit ->
        Logger.error("boot recovery failed: its worker ended")
        {:error, :recovery_timeout}

      :timeout ->
        {:error, :recovery_timeout}
    end
  end

  @doc "Prints a failure (two lines and the log path) on stderr and returns its exit status."
  @spec report(failure(), Path.t()) :: non_neg_integer()
  def report(%{status: status, message: message, action: action} = failure, log \\ log_path(nil)) do
    # A sentence that names ncode itself is not prefixed twice (pass70 F14).
    message =
      case message do
        "ncode " <> rest -> rest
        message -> message
      end

    lines =
      ["ncode: " <> message] ++
        if(action != "", do: ["  " <> action], else: []) ++
        if(details?(failure, log), do: ["  Details: " <> log], else: [])

    say(:stderr, Enum.join(lines, "\n"))
    status
  end

  # cli020 B15 (onboarding-3): the log is named only when it holds something,
  # and never for a refusal its own sentence fixes.
  @self_explained [:provider_required, :endpoint_required, :model_required]

  defp details?(%{status: status} = failure, log) do
    status != @exit_usage and Map.get(failure, :reason) not in @self_explained and
      match?({:ok, %File.Stat{type: :regular, size: size}} when size > 0, File.stat(log))
  end

  @doc false
  # cli020 B15: the failure a session reason becomes (tests).
  @spec session_failure_for(atom()) :: failure()
  def session_failure_for(reason), do: Words.session_failure(reason, nil)

  @doc false
  # The words a schema refusal is said with, for the regression tests.
  defdelegate schema_words(error), to: Words

  @doc false
  # The failure a storage start refusal becomes (tests). `boot` names where
  # the lease owner record is read; never pass nil outside a sandbox.
  @spec startup_failure_for(term(), term()) :: failure()
  def startup_failure_for(error, boot), do: Words.startup_failure(error, boot)

  @doc """
  pass72 G17 (QA Q17): writes the closing words, but never waits more than
  `timeout` for the terminal. After a hang-up the terminal is gone ("Writer
  crashed (:eio)") and a write could block forever, so the VM never stopped.
  """
  @spec say(:stdio | :stderr | pid(), iodata(), non_neg_integer()) :: :ok | :timeout
  def say(device, text, timeout \\ 2_000) do
    {pid, ref} = spawn_monitor(fn -> IO.puts(device, text) end)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)
        :timeout
    end
  end

  @doc "The private log file: `~/Library/Logs/SwarmCode/cli.log` on macOS, XDG state on Linux."
  @spec log_path(term()) :: Path.t()
  def log_path(boot \\ nil) do
    case paths_for(boot) do
      {:ok, paths} -> Path.join(paths.state, "cli.log")
      _ -> Path.join([System.user_home!(), "Library", "Logs", "SwarmCode", "cli.log"])
    end
  end

  ## The TUI session

  defp main(test_boot, opts) do
    # cli020 B9: SIGTERM and SIGHUP close the session the normal way (the
    # terminal restored, the runs stopped, the private folder removed).
    if test_boot == nil, do: SwarmCodeCLI.Release.Signals.install(self())

    result =
      guarded(fn ->
        preflight!()
        root = project_root()
        check_root!(root)
        {selection, opening} = tui_selection()
        executable = terminal_port!()
        route_logger!(log_path(test_boot))
        start_applications!()
        opts = Keyword.put(opts, :opening, opening)

        # pass 89a: an `ncode serve` on this machine holds the data; attach to it.
        case Attach.detect(test_boot) do
          {:attach, probe} ->
            attached(probe, root, selection, executable, opts)

          {:error, failure} ->
            {:error, failure}

          :own ->
            with_storage(
              test_boot,
              fn session -> tui(session, executable, opts) end,
              root,
              conversation: selection,
              interactive: true
            )
        end
      end)

    status =
      case result do
        {:ok, {:ok, outcome, %{attached: true} = summary}} ->
          attached_close(outcome, summary.root, summary.conversation_id)

        {:ok, {:signal_before_open, signal}} ->
          clear_starting_line(test_boot)
          opening_signal_close(signal)

        {:ok, {:ok, outcome, summary}} ->
          # C-FEAT-3: after a hang-up that kept runs going the terminal is
          # gone, so there is nothing to print the summary on.
          unless summary[:detached], do: print_summary(summary)
          outcome_status(outcome, summary[:detached] == true)

        {:ok, {:error, failure}} ->
          clear_starting_line(test_boot)
          report(failure)

        {:error, failure} ->
          clear_starting_line(test_boot)
          report(failure)
      end

    # cli020 B15: the log is on disk before the VM stops.
    SwarmCodeCLI.Release.flush_logs()
    status
  end

  # cli020 B20: a failure before the full screen erases the launcher's
  # "Starting ncode…" too (the summary does it itself).
  defp clear_starting_line(nil) do
    if match?({:ok, _}, :io.columns(:standard_io)), do: IO.write("\r\e[2K")
  end

  defp clear_starting_line(_test_boot), do: :ok

  defp tui(session, executable, opts) do
    started_at = DateTime.utc_now()

    if opts[:label] == :dev,
      do: IO.puts(:stderr, "ncode (dev) — conversation #{session.conversation.id}")

    # `opts[:ui_seams]` is set only by `tui_session_for_test/3`.
    {outcome, current} =
      run_ui(session, executable, opts[:opening], :own, Keyword.get(opts, :ui_seams, []))

    detached? = detach(outcome)
    shown = %{session | conversation: %{session.conversation | id: current}}
    # Read the summary while storage and the runs are still up, then stop them
    # (pass 89a gate C, B05: once; the storage's close does not run it again).
    summary = query_worker(fn -> summary(shown, started_at) end)
    :ok = mark_shutdown_taken()
    stopped = stop_live_runs()

    {:ok, outcome,
     Map.merge(summary, %{stopped: stopped, notice: session[:notice], detached: detached?})}
  end

  # pass 89a: the full screen on a session of the `ncode serve` running on
  # this machine. Nothing here opens storage, and quitting stops nothing
  # there. The lobby client closes as soon as the session is open; the
  # serve keeps the session for its grace until the screen connects.
  defp attached(probe, root, selection, executable, opts) do
    env = System.get_env()

    attached_run(probe, root, selection, env, attach_open_opts(selection, opts[:opening], env), fn
      opened ->
        run_ui(
          Attach.session(opened),
          executable,
          opts[:opening],
          {:attached, probe.socket, opened}
        )
    end)
  end

  @doc false
  # pass 89a: opens the session (attach_session/4 closes the lobby on every
  # path), settles a signal that arrived during the open, then runs `ui` (the
  # full screen) on the opened map. `ui` returns `{outcome, conversation_id}`,
  # like run_ui.
  @spec attached_run(
          map(),
          Path.t(),
          :latest | :new | String.t(),
          map(),
          keyword(),
          (ServeClient.opened() -> {term(), String.t()})
        ) ::
          {:ok, term(), %{attached: true, root: Path.t(), conversation_id: String.t()}}
          | {:error, failure()}
          | {:signal_before_open, :sigterm | :sighup}
  def attached_run(probe, root, selection, env, open_opts \\ [], ui) do
    answer = attach_session(probe, root, selection, env, open_opts)

    receive do
      {:shutdown_signal, signal} when signal in [:sigterm, :sighup] ->
        case answer do
          {:ok, opened} ->
            {:ok, {:signal, signal}, attached_summary(opened, opened.conversation_id)}

          {:error, _failure} ->
            {:signal_before_open, signal}
        end
    after
      0 ->
        case answer do
          {:ok, opened} ->
            {outcome, current} = run_attached_ui(ui, opened)
            {:ok, outcome, attached_summary(opened, current)}

          {:error, failure} ->
            {:error, failure}
        end
    end
  end

  defp attached_summary(opened, conversation_id),
    do: %{attached: true, root: opened.project_root, conversation_id: conversation_id}

  # C9: a local start failure after the serve opened the session keeps the
  # opened conversation for the reconnect line. The reason is never formatted:
  # it can hold the opened map with its session nonce.
  defp run_attached_ui(ui, opened) do
    ui.(opened)
  catch
    :throw, {__MODULE__, failure} ->
      {{:failed, failure}, opened.conversation_id}

    kind, reason ->
      Logger.error(
        "the attached session stopped unexpectedly (#{kind}, #{crash_module(kind, reason, __STACKTRACE__)})\n" <>
          Exception.format_stacktrace(arities_only(__STACKTRACE__))
      )

      {{:failed, failure(@exit_failure, "ncode stopped unexpectedly.", "", :unexpected_error)},
       opened.conversation_id}
  end

  # T10-F5: what a crash of the attached screen may log. The exception's
  # message, `inspect(reason)` and every argument list stay out: they can carry
  # the opened map with its session nonce.
  # Gate B T10-F101: an Erlang error (`:function_clause`, `:badarg` …) is
  # named by the module Exception.normalize/3 gives it; only the module is
  # read, never the struct's fields.
  defp crash_module(:error, reason, stacktrace) do
    case Exception.normalize(:error, reason, stacktrace) do
      %{__struct__: module, __exception__: true} -> inspect(module)
      _ -> inspect(:error)
    end
  end

  defp crash_module(kind, _reason, _stacktrace), do: inspect(kind)

  defp arities_only(stacktrace) do
    Enum.map(stacktrace, fn
      {m, f, args, loc} when is_list(args) -> {m, f, length(args), loc}
      frame -> frame
    end)
  end

  @doc false
  # pass 89a: opens a session of the serve for a person at a terminal. The
  # lobby client is closed on every path. `skip_held: true` (GB4, B07) asks
  # the serve for the newest conversation nobody holds.
  @spec attach_session(map(), Path.t(), :latest | :new | String.t(), map(), keyword()) ::
          {:ok, ServeClient.opened()} | {:error, failure()}
  def attach_session(probe, root, selection, env, open_opts \\ []) do
    if Map.get(env, "SWARM_MODEL_OVERRIDE") in [nil, ""] do
      params =
        Attach.open_params(root, selection,
          skip_held: Keyword.get(open_opts, :skip_held, false),
          interactive: true,
          extra_read_roots: SwarmCodeCLI.Release.extra_read_roots(Map.get(env, "SWARM_ADD_DIRS")),
          effort: Attach.client_effort(env)
        )

      case ServeClient.connect(probe.socket, probe.nonce) do
        {:ok, client, hello} ->
          answer =
            try do
              # C12: the lobby that greets must be the one detection saw.
              if hello.source_epoch == probe.source_epoch,
                do: ServeClient.open_session(client, params),
                else: {:error, :unavailable}
            after
              ServeClient.close(client)
            end

          case answer do
            {:ok, opened} ->
              {:ok, opened}

            {:error, {:refused, reason, detail}} ->
              {:error, Attach.refusal(reason, detail, selection)}

            {:error, :invalid_request} ->
              {:error, Attach.invalid_request()}

            {:error, _} ->
              {:error, Attach.unavailable()}
          end

        {:error, _} ->
          {:error, Attach.unavailable()}
      end
    else
      {:error, Attach.model_refusal()}
    end
  end

  @doc false
  # pass 89a (C8): a signal arrived while the attach was opening, and the open
  # failed. No session exists, so nothing claims one.
  @spec opening_signal_close(:sigterm | :sighup) :: 129 | 143
  def opening_signal_close(signal) do
    name = if signal == :sigterm, do: "SIGTERM", else: "SIGHUP"
    say(:stderr, "ncode: closed by #{name} while opening the session.")
    Signals.exit_code(signal)
  end

  @doc false
  # pass 89a: what an attached full screen prints when it closes.
  @spec attached_summary_text(Path.t(), String.t()) :: String.t()
  def attached_summary_text(root, conversation_id) do
    "\r\e[2K" <>
      "Left ncode serve; its runs keep going there.\n" <>
      "Resume: " <> resume_command(root, conversation_id)
  end

  @doc false
  # pass 89a (C11): an attached session whose ncode serve went away.
  @spec serve_closed_failure() :: failure()
  def serve_closed_failure,
    do: failure(@exit_failure, "The connection to ncode serve closed.", "", :session_unavailable)

  @doc false
  # pass 89a: the closing words of an attached full screen. The runs keep
  # going only when the session ended the normal way or on a signal; after a
  # failure (the serve went away) the words say how to reconnect, never that
  # the runs go on. `log` is the one report/1 names (tests pass their own).
  @spec attached_close(
          :ok | {:signal, :sigterm | :sighup} | {:failed, failure()},
          Path.t(),
          String.t(),
          Path.t()
        ) :: non_neg_integer()
  def attached_close(outcome, root, conversation_id, log \\ log_path(nil))

  def attached_close(:ok, root, conversation_id, _log) do
    say(:stdio, attached_summary_text(root, conversation_id))
    0
  end

  def attached_close({:signal, signal}, root, conversation_id, _log) do
    say(:stdio, attached_summary_text(root, conversation_id))
    name = if signal == :sigterm, do: "SIGTERM", else: "SIGHUP"
    say(:stderr, "ncode: closed by #{name}; ncode serve keeps its runs going.")
    Signals.exit_code(signal)
  end

  # C11: ncode serve went away. Two lines: no log path, no rerun advice.
  def attached_close(
        {:failed, %{reason: :session_unavailable} = failure},
        root,
        conversation_id,
        _log
      ) do
    clear_starting_line(nil)

    say(
      :stderr,
      "ncode: " <>
        failure.message <>
        "\nncode: reconnect with " <> resume_command(root, conversation_id)
    )

    failure.status
  end

  # Any other failure: its sentence (and the log path when the log holds
  # something), never its rerun advice. The reconnect line names the
  # conversation, so it never suggests running the first command (--new) again.
  def attached_close({:failed, failure}, root, conversation_id, log) do
    clear_starting_line(nil)
    status = report(%{failure | action: ""}, log)
    say(:stderr, "ncode: reconnect with " <> resume_command(root, conversation_id))
    status
  end

  # C-FEAT-3: a hang-up with runs still progressing lets them finish headless
  # (or reach a question only a person can answer) before the normal close.
  # The signal watchdog's deadline is held for the wait. Ctrl-C and SIGTERM
  # close at once, as before.
  defp detach({:signal, :sighup}) do
    if Detach.progressing?() do
      Signals.hold_deadline()

      try do
        Detach.await()
        true
      after
        Signals.release_deadline()
      end
    else
      false
    end
  catch
    kind, reason ->
      Logger.error("detach failed: #{CrashReport.format(kind, reason)}")
      false
  end

  defp detach(_outcome), do: false

  # Starts storage, selects and configures the session, runs `fun`, and always
  # closes the owned runtime. `fun` returns `{:ok, outcome, summary}`.
  # pass 89a gate C (B05): like the serve's storage, inside
  # `with_shutdown_once/1`: `fun` marks the shutdown it runs itself (the
  # TUI's and `-p`'s stop after the session), and the close then skips its
  # own; a refusal, a session that never opened or a raise before that mark
  # keeps the close's `Daemon.Shutdown`. Either way it runs once, and so do
  # the `session_end` hooks.
  defp with_storage(test_boot, fun, root, options) do
    {interactive?, selection} = Keyword.pop(options, :interactive, false)

    version = Application.spec(:swarm_code_daemon, :vsn) |> to_string()
    boot = test_boot || BootConfig.canonical(platform(), System.user_home!(), version)

    with_shutdown_once(fn ->
      with_launcher(boot, [], fn ->
        with :ok <- boot_runtime(),
             {:ok, session} <- open_session(root, selection, interactive?) do
          fun.(session)
        end
      end)
    end)
  end

  # C-ARCH-14: the one storage-open sequence. Starts the guarded storage for
  # `boot` (`:pool_size`, default 4), waits for it to be ready, runs `fun`
  # (of no argument, or of the launcher), and always closes the owned
  # runtime, whatever `fun` does. pass 89a: `:before_close` (a function of no
  # argument) runs first on every way out: success, refusal, raise or exit.
  # `ncode serve` ends its signal hold there, so the close is bounded.
  # `{:error, failure}` when the storage does not come up (with the words of
  # `Release.Words`).
  defp with_launcher(boot, opts, fun)
       when is_list(opts) and (is_function(fun, 0) or is_function(fun, 1)) do
    {:ok, launcher} =
      RepoLauncher.start_link(boot_config: boot, pool_size: Keyword.get(opts, :pool_size, 4))

    Process.unlink(launcher)

    try do
      case await_storage(launcher, boot) do
        :ok -> if is_function(fun, 1), do: fun.(launcher), else: fun.()
        {:error, failure} -> {:error, failure}
      end
    after
      before_close(Keyword.get(opts, :before_close))
      closed = close_owned_runtime(launcher)
      # pass 89a updates lane round 3: whether the storage's close was
      # confirmed (`:closed` or `:unconfirmed`), for the serve's record.
      with after_close when is_function(after_close, 1) <- Keyword.get(opts, :after_close),
           do: after_close.(closed)
    end
  end

  # Anything but a function of no argument (nil by default) does nothing, so
  # the close below always runs.
  defp before_close(fun) when is_function(fun, 0) do
    _ = fun.()
    :ok
  catch
    kind, reason ->
      Logger.error("before closing the storage: #{CrashReport.format(kind, reason)}")
      :ok
  end

  defp before_close(_none), do: :ok

  defp await_storage(launcher, boot) do
    case RepoLauncher.await_ready(launcher, @storage_ready_ms) do
      {:ok, _repo} -> :ok
      {:error, reason} -> {:error, Words.startup_failure(reason, boot)}
    end
  end

  defp open_session(root, selection, interactive?) do
    # SQL callers are short-lived. Returning plain session structs does not
    # retain native statement resources in the launcher while the TUI runs.
    query_worker(fn ->
      case resolved_selection(root, selection) do
        {:ok, selection} -> open_resolved(root, selection, interactive?)
        {:error, failure} -> {:error, failure}
      end
    end)
  end

  defp resolved_selection(root, selection) when is_binary(selection) do
    case Ecto.UUID.cast(selection) do
      {:ok, ^selection} -> {:ok, selection}
      _ -> resolve_resume(root, selection)
    end
  end

  defp resolved_selection(_root, selection), do: {:ok, selection}

  @doc """
  cli020 B19 (competitors-12): the conversation of the project at `root`
  that `value` names: an exact title, else a unique id prefix of at least 6
  characters. Several matches are a usage error listing up to five.
  """
  @spec resolve_resume(Path.t(), String.t()) :: {:ok, String.t()} | {:error, failure()}
  def resolve_resume(root, value) do
    case SessionSelection.resolve(root, value) do
      {:ok, id} ->
        {:ok, id}

      {:error, :none} ->
        {:error, resume_failure(value, :none)}

      {:error, {:ambiguous, n, rows}} ->
        {:error, resume_failure(value, {:ambiguous, n, rows})}
    end
  end

  @doc false
  # pass 89a: the words of a `--resume` value that names no conversation, or
  # several; `ncode` attached to `ncode serve` says the same (`Release.Attach`).
  @spec resume_failure(
          String.t(),
          :none | {:ambiguous, pos_integer(), [{String.t(), String.t()}]}
        ) ::
          failure()
  def resume_failure(value, :none),
    do:
      failure(
        @exit_usage,
        "No conversation of this project matches #{value}.",
        "Give a title, or 6 or more characters of an id; ncode --resume alone opens the picker.",
        :conversation_not_found
      )

  def resume_failure(value, {:ambiguous, n, rows}) do
    lines = Enum.map(rows, fn {id, title} -> "#{id}  #{title}" end)

    failure(
      @exit_usage,
      "--resume #{value} matches #{n} conversations.",
      Enum.join(lines ++ ["Name more of the id, or run ncode --resume to pick."], "\n"),
      :conversation_ambiguous
    )
  end

  defp open_resolved(root, selection, interactive?) do
    case SessionSelection.open(root, selection) do
      {:ok, opened} ->
        case prepare(opened, interactive?) do
          {:ok, session} ->
            {:ok, session}

          {:error, reason} ->
            # cli020 B11: a failed start leaves no empty conversation (and
            # no project row this call created).
            SessionSelection.discard(opened)
            {:error, Words.session_failure(reason, selection)}
        end

      {:error, reason} ->
        {:error, Words.session_failure(reason, selection)}
    end
  end

  # pass74 S1-13 (D11): `ncode settings` opens without a usable provider —
  # that is how one is added; the dispatch refuses a send until then.
  # cli020 B12 (onboarding-2): the interactive TUI (the release's full screen
  # on a terminal; `main/2`'s preflight checked both) opens Providers instead of
  # exiting 3; `-p`, `--plain` and a non-tty keep exit 3.
  defp prepare(session, interactive?) do
    case SessionConfiguration.prepare(session, System.get_env()) do
      {:error, reason} when reason in @setup_reasons ->
        cond do
          reason == :provider_required and settings_only?() ->
            {:ok, session}

          interactive? ->
            {:ok,
             session
             |> Map.put(:open_settings, "providers")
             |> Map.put(:setup_notice, Words.setup_words(reason))}

          true ->
            {:error, reason}
        end

      other ->
        other
    end
  end

  @doc false
  # pass74 S1-13: the launcher's `ncode settings [QUERY]`.
  @spec settings_only?() :: boolean()
  def settings_only?, do: System.get_env("SWARM_SETTINGS_ONLY") == "1"

  @doc false
  @spec settings_open() :: String.t() | nil
  def settings_open do
    if settings_only?(), do: open_query(System.get_env("SWARM_SETTINGS_OPEN") || ""), else: nil
  end

  # The reducer refuses an Init whose query is over 200 bytes or holds a
  # control character; such a query (the launcher refuses it first) opens
  # the Overview instead.
  defp open_query(query) do
    query = String.trim(query)

    if byte_size(query) <= 200 and String.valid?(query) and
         query
         |> String.to_charlist()
         |> Enum.all?(&(&1 >= 0x20 and &1 != 0x7F and not (&1 >= 0x80 and &1 <= 0x9F))),
       do: query,
       else: ""
  end

  # B6: the desktop's boot recovery (interrupted runs, seeded providers, MCP
  # servers, research sweep, attachment prune) before the first snapshot. It
  # never stops the session; each step logs its own failure.
  defp boot_runtime do
    query_worker(fn -> SwarmCode.Daemon.Boot.run() end)
    :ok
  catch
    kind, reason ->
      Logger.error("boot recovery failed: #{CrashReport.format(kind, reason)}")
      :ok
  end

  @doc false
  # C-FEAT-12: the PersistedBackend child's options. `extra_read_roots` are the
  # launcher's `--add-dir` folders (read-only, this session only).
  @spec backend_options(map(), binary(), binary(), %{optional(binary()) => binary()}) :: keyword()
  def backend_options(session, conversation_id, source_epoch, env \\ System.get_env()) do
    [
      mode: :persisted,
      repo: SwarmCode.Domain.Repo,
      project_root: session.project.root_path,
      project_id: session.project.id,
      conversation_id: conversation_id,
      source_epoch: source_epoch,
      first_run_notice: session[:notice] || session[:setup_notice],
      extra_read_roots: SwarmCodeCLI.Release.extra_read_roots(Map.get(env, "SWARM_ADD_DIRS"))
    ]
  end

  @doc false
  # The full screen of a session, on this session's own backend (`:own`) or
  # on a session of `ncode serve` (`{:attached, socket, opened}`). Gate B
  # B10: `seams` is for tests only: `:start_source` (supervisor, options →
  # pid) and `:screen` (supervisor, setup, source → {owner, runtime}) replace
  # start_source!/2 and start_screen/6; `:sweep` (0-arity) replaces the
  # socket sweep, which a test must not point at the user's live sessions
  # in /tmp (GB3-F104).
  @spec run_ui(map(), term(), opening(), :own | {:attached, Path.t(), map()}, keyword()) ::
          {:ok | {:signal, :sigterm | :sighup} | {:failed, failure()}, String.t()}
  def run_ui(session, executable, opening, transport \\ :own, seams \\ []) do
    # cli020 B10: folders a hard exit left behind go first.
    _ = Keyword.get(seams, :sweep, &SwarmCodeCLI.Release.SocketSweep.sweep/0).()
    {dir, stat} = private_directory!()
    {:ok, supervisor} = Supervisor.start_link([], strategy: :one_for_all, max_restarts: 0)
    Process.unlink(supervisor)

    try do
      conversation_id = session.conversation.id

      # Gate B B10: both transports go through transport_setup/2, which
      # decides the Init's epoch and attached? and the source's options.
      setup =
        transport_setup(transport, fn ->
          source_epoch = Ecto.UUID.generate()
          nonce = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

          backend =
            child!(
              supervisor,
              PersistedBackend,
              backend_options(session, conversation_id, source_epoch)
            )

          path = Path.join(dir, "s")

          child!(supervisor, SwarmCode.Daemon.Service,
            socket_path: path,
            nonce: nonce,
            source_epoch: source_epoch,
            backend: backend
          )

          source_setup(path, nonce, source_epoch)
        end)

      source = Keyword.get(seams, :start_source, &start_source!/2).(supervisor, setup.options)

      # Gate B B10: the terminal side (the Init, the runtime, the owner);
      # tests put their own in through `seams[:screen]`.
      screen =
        Keyword.get(seams, :screen, fn sup, ui_setup, ui_source ->
          start_screen(sup, ui_setup, ui_source, session, executable, opening)
        end)

      {owner, runtime} = screen.(supervisor, setup, source)

      # The storage is open and recovered, and somebody is there to see it.
      if transport == :own and not settings_only?(), do: WorkflowWatchdog.start()

      owner_monitor = Process.monitor(owner)
      supervisor_monitor = Process.monitor(supervisor)

      outcome = await_ui(owner, owner_monitor, supervisor, supervisor_monitor)

      # First of all: the screen's parts take their time to end, and a process
      # without its terminal stays for the runs that go on (`detach/1`). One
      # that came back now would keep it, with nobody to know.
      if transport == :own, do: WorkflowWatchdog.stop()

      # pass71 F21: the summary describes the conversation on screen at the
      # end (after /new or /resume), not the one the session opened with.
      {outcome, current_conversation(runtime, conversation_id)}
    after
      if Process.alive?(supervisor), do: stop_quietly(supervisor)
      drain_session_conversation()
      drain_session_closed()

      case File.lstat(dir) do
        {:ok, current}
        when current.inode == stat.inode and
               current.major_device == stat.major_device and current.type == :directory ->
          File.rmdir(dir)

        _ ->
          :ok
      end
    end
  end

  # run_ui's terminal side: the launch facts, the Init (its epoch and
  # `attached?` from transport_setup/2), the session runtime and the terminal
  # owner.
  defp start_screen(supervisor, setup, source, session, executable, opening) do
    conversation_id = session.conversation.id

    # pass73 T1/T2/T9: cli.json (read here, before the session starts) and
    # the environment decide the theme, the wheel and the diffs; pass74
    # S1-13: the launch's terminal comes from one `launch/4` (§3.8.4).
    cli_path = SwarmCodeCLI.Release.preferences_path()
    preferences = SwarmCodeCLI.UI.Init.Preferences.read(cli_path)
    # pass 89a: attached, there is no database here; the serve sent its mode.
    mode = if setup.attached?, do: session[:settings_mode], else: settings_mode()
    launch = launch(System.get_env(), cli_path, preferences, mode)
    put_accent(launch.accent)

    caps = %Capabilities{
      size: %Size{columns: 80, rows: 24},
      stdin_tty?: true,
      stdout_tty?: true,
      color_mode: launch.color_mode,
      ascii?: launch.ascii?,
      # pass71 F4: the rich tier (thin rails, V1) where the terminal has it.
      glyph_tier: launch.glyph_tier,
      ambiguous_width: launch.ambiguous_width,
      reduced_motion?: launch.reduced_motion?
    }

    init = %Init{
      focus: "composer",
      size: caps.size,
      capabilities: caps,
      source_epoch: setup.init_epoch,
      destination: {:conversation, conversation_id},
      banner: :persisted_banner,
      now: System.system_time(:millisecond),
      keymap: launch.keymap,
      panel_mode: preferences.panel_mode,
      show_diffs: preferences.show_diffs,
      agent_summaries?: preferences.agent_summaries?,
      theme_mode: launch.theme,
      theme_env: launch.theme_env,
      mouse?: launch.mouse?
    }

    # pass74 S1-13: the settings layer's boot query, the cli values, the
    # launch facts and cli.json's `ask` (U1's `Init` fields; a build without
    # them ignores the keys). orbit: `home?` opens Home over the conversation
    # (the default; `ask` opens the resume picker instead, never both).
    init =
      struct(init,
        settings_open: settings_open() || session[:open_settings],
        prefs: launch.prefs,
        launch_facts:
          launch
          |> launch_facts(session.project.root_path, cli_path)
          # The serve has its own watchdog; `run_ui/5` starts this session's.
          |> Map.put(:workflows_resume?, setup.attached? or not settings_only?()),
        resume_picker?: opening == :picker,
        home?: opening == :home,
        attached?: setup.attached?
      )

    runtime =
      child!(supervisor, SessionRuntime,
        init: init,
        data_source: source,
        frame_ms: 33,
        close_ms: 3000,
        wall_clock: true,
        instruction_sink: self(),
        # pass72 P6: the panel's shape persists in cli.json beside the database.
        preferences_path: SwarmCodeCLI.Release.preferences_path()
      )

    if launch.companion?,
      do: start_companion(supervisor, runtime, Path.basename(session.project.root_path))

    owner =
      child!(supervisor, Owner,
        runtime: runtime,
        capabilities: caps,
        # pass73 T9: wheel reports are on unless `/mouse off` or
        # SWARM_MOUSE=0 said otherwise; with them on, Shift-drag (Option-drag
        # in Terminal.app and iTerm2) still selects text.
        flags: %{
          alternate?: true,
          focus?: true,
          paste?: true,
          mouse?: launch.mouse?
        },
        executable: executable,
        theme: launch.theme,
        # cli020 M2 (E27): the palette cli.json names (`terminal.palette`).
        palette: Map.get(preferences, :palette, :carbon)
      )

    {owner, runtime}
  end

  @doc false
  # Gate B B10: run_ui's receive loop. It waits for the terminal owner, the
  # session supervisor or a signal; a close the runtime named
  # (`{:session_closed, …}`) is read once the owner has stopped normally.
  @spec await_ui(pid(), reference(), pid(), reference()) ::
          :ok | {:signal, :sigterm | :sighup} | {:failed, failure()}
  def await_ui(owner, owner_monitor, supervisor, supervisor_monitor) do
    receive do
      {:DOWN, ^owner_monitor, :process, ^owner, :normal} ->
        # The runtime names a close nobody asked for (the daemon connection
        # went away, a frame could not be drawn); it is reported now that
        # the terminal is restored.
        receive do
          {:session_closed, :source_unavailable} ->
            {:failed, serve_closed_failure()}

          {:session_closed, words} when is_binary(words) ->
            {:failed,
             failure(
               @exit_failure,
               "The session closed because " <> words <> ".",
               "Run ncode again; your conversation is saved."
             )}
        after
          0 -> :ok
        end

      {:DOWN, ^owner_monitor, :process, ^owner, reason} ->
        # C-FEAT-3: the terminal port dies with the same hang-up that
        # sends SIGHUP; the signal may be a moment behind the port.
        if hangup_signal?() do
          Logger.info("closing on sighup (the terminal owner stopped first)")
          {:signal, :sighup}
        else
          Logger.error("terminal owner stopped: #{CrashReport.format(:exit, reason)}")

          {:failed,
           failure(
             @exit_failure,
             "The terminal stopped responding, so ncode closed.",
             "Run ncode again; your conversation is saved."
           )}
        end

      {:shutdown_signal, signal} when signal in [:sigterm, :sighup] ->
        Logger.info("closing on #{signal}")
        {:signal, signal}

      {:DOWN, ^supervisor_monitor, :process, ^supervisor, reason} ->
        Logger.error("session supervisor stopped: #{CrashReport.format(:exit, reason)}")

        {:failed,
         failure(
           @exit_failure,
           "The session stopped unexpectedly, so ncode closed.",
           "Run ncode again; your conversation is saved."
         )}
    end
  end

  @doc false
  # Gate B B10: the Init's epoch and `attached?` and the data source's
  # options, for both transports. `:own` runs `start_own` (it starts this
  # session's backend and service and returns source_setup/3); attached, the
  # opened session's own nonce and epoch, never the lobby's.
  @spec transport_setup(:own | {:attached, Path.t(), map()}, (-> map())) ::
          %{init_epoch: String.t(), options: keyword(), attached?: boolean()}
  def transport_setup(:own, start_own) when is_function(start_own, 0),
    do: Map.put(start_own.(), :attached?, false)

  def transport_setup({:attached, socket, opened}, _start_own),
    do: Map.put(attached_source(socket, opened), :attached?, true)

  @doc false
  # Gate B T10-OOS: the closes the runtime named and nobody read (a signal or
  # a crash ended the session first) are taken here, so none is left in the
  # launcher's mailbox.
  @spec drain_session_closed() :: :ok
  def drain_session_closed do
    receive do
      {:session_closed, _} -> drain_session_closed()
    after
      0 -> :ok
    end
  end

  @doc false
  # T10-F7: on the signal path nothing reads the conversation id the runtime
  # sent as it stopped; it is taken here so it is not left in the launcher's
  # mailbox.
  @spec drain_session_conversation() :: :ok
  def drain_session_conversation do
    receive do
      {:session_conversation, runtime, _id} when is_pid(runtime) -> :ok
    after
      0 -> :ok
    end
  end

  @hangup_grace_ms 200

  defp hangup_signal? do
    receive do
      {:shutdown_signal, :sighup} -> true
    after
      @hangup_grace_ms -> false
    end
  end

  @doc false
  # pass 89a (C4): the conversation the session ended on. In order: the id the
  # runtime sent as it stopped; the live runtime's own (a signal closed the
  # session); the one the session opened with.
  @spec current_conversation(pid(), String.t()) :: String.t()
  def current_conversation(runtime, fallback) do
    receive do
      {:session_conversation, ^runtime, id} when is_binary(id) -> id
    after
      0 ->
        case SessionRuntime.last_conversation(runtime) do
          id when is_binary(id) -> id
          _ -> fallback
        end
    end
  catch
    :exit, _ ->
      receive do
        {:session_conversation, ^runtime, id} when is_binary(id) -> id
      after
        0 -> fallback
      end
  end

  @doc false
  # pass 89a: what the screen connects with. `init_epoch` goes to the UI's
  # Init, `options` to start_source!/2, as they are.
  @spec source_setup(Path.t(), String.t(), String.t()) ::
          %{init_epoch: String.t(), options: keyword()}
  def source_setup(path, nonce, epoch) do
    %{
      init_epoch: epoch,
      options: [socket_path: path, nonce: nonce, source_epoch: epoch, timeout: 30_000]
    }
  end

  @doc false
  # pass 89a: attached, the serve's socket and the opened session's own nonce
  # and epoch.
  @spec attached_source(Path.t(), map()) :: %{init_epoch: String.t(), options: keyword()}
  def attached_source(socket, %{nonce: nonce, source_epoch: epoch}),
    do: source_setup(socket, nonce, epoch)

  @doc false
  # pass 89a (C10): starts the screen's data source. Its options carry the
  # session nonce, so a failure logs only the module and a fixed category,
  # never the reason, the child specification or the call's arguments.
  @spec start_source!(pid(), keyword()) :: pid()
  def start_source!(supervisor, options) do
    spec = Supervisor.child_spec({Daemon, options}, restart: :temporary, shutdown: 10_000)

    case Supervisor.start_child(supervisor, spec) do
      {:ok, pid} -> pid
      {:error, _reason} -> source_start_failed()
    end
  catch
    :exit, _reason -> source_start_failed()
  end

  defp source_start_failed do
    Logger.error("#{inspect(Daemon)} did not start (start_failed)")
    fail!(@exit_failure, "ncode could not start its session.", "Run it again.")
  end

  # The visual companion mirrors this session on a loopback port; the palette's
  # "Open visual companion" shows the URL. SWARM_COMPANION=0 (or cli.json's
  # `companion`, §3.8.4) leaves it out, and the URL is never printed here
  # because it carries the session token.
  defp start_companion(supervisor, runtime, project) do
    companion = child!(supervisor, Companion, runtime: runtime, project: project)
    SessionRuntime.attach_companion(runtime, Companion.sink(companion))
  end

  @doc """
  pass74 S1-13 (§3.8.4): the launch's terminal: U3's
  `TerminalPreferences.launch/4` (the environment, `CliFile.read_all/1`'s
  snapshot, the desktop's mode, no flags: the launcher turns them into
  `SWARM_CONVERSATION`). A failure of those rules falls back to today's rules
  in the same shape, with one logged error.
  """
  @spec launch(map(), Path.t() | nil, map(), term()) :: map()
  def launch(env, cli_path, preferences, desktop_mode) when is_map(env) do
    snapshot = SwarmCode.Settings.CliFile.read_all(cli_path)

    try do
      TerminalPreferences.launch(env, snapshot, desktop_mode, %{})
    rescue
      error ->
        Logger.error("terminal preferences failed: #{CrashReport.format(:error, error)}")
        today(env, snapshot, preferences, desktop_mode)
    end
  end

  defp today(env, snapshot, preferences, desktop_mode) do
    color_mode = color_mode(env)
    ascii? = ascii?(env)
    start = start_preferences(env, preferences, desktop_mode)

    start
    |> Map.take(@passthrough_preferences)
    |> Map.merge(%{
      theme: start.theme,
      theme_env: start.theme_env,
      mouse?: start.mouse?,
      keymap: Init.keymap_from_env(Map.get(env, "SWARM_KEYMAP")),
      color_mode: color_mode,
      ascii?: ascii?,
      glyph_tier: Capabilities.glyph_tier(color_mode, :narrow, ascii?, Map.get(env, "TERM")),
      ambiguous_width: :narrow,
      reduced_motion?: false,
      accent: nil,
      companion?: Map.get(env, "SWARM_COMPANION") != "0",
      startup_conversation: :dashboard,
      prefs: snapshot.values,
      env_overrides: %{},
      flag_overrides: %{},
      warnings: []
    })
  end

  @doc """
  pass74 S1-13: what the settings layer shows about this launch (§3.8.3).

  pass 89a (F42): `cwd` and `home` are the terminal's own folder and home,
  read here by the owner, so Settings → Import/Export resolve a relative or
  `~` path against them (`ImportExport.local_path/2`) while the reducer reads
  no environment; the launcher never changes folder before the VM starts.
  """
  @spec launch_facts(map(), Path.t(), Path.t() | nil) :: map()
  def launch_facts(launch, root, cli_path) do
    %{
      env_overrides: launch.env_overrides,
      flag_overrides: launch.flag_overrides,
      flags: %{},
      project_root: root,
      log_path: log_path(nil),
      cli_path: cli_path,
      cli_version: Application.spec(:swarm_code_cli, :vsn) |> to_string(),
      home: System.user_home(),
      cwd:
        case File.cwd() do
          {:ok, dir} -> dir
          {:error, _} -> nil
        end
    }
  end

  # The accent is process-wide for the launch: written once, before the port
  # owner starts (U3's `Theme.put_accent/1`).
  defp put_accent(accent) do
    SwarmCodeCLI.UI.Theme.put_accent(accent)
    :ok
  end

  @typedoc """
  What opens over the conversation a session starts on: `:picker` is the resume
  picker (`--resume` alone, or cli.json `ask`), `:home` is Home (the default),
  `nil` is neither (a flag, `SWARM_CONVERSATION`, or an explicit `latest`).
  """
  @type opening :: nil | :picker | :home

  @doc """
  pass74 S1-13 (§3.8.4): the conversation a TUI session opens and what opens
  over it. A flag or `SWARM_CONVERSATION` chooses (and opens nothing); else
  cli.json's `startup_conversation` (`dashboard`, the default, opens Home over
  the latest; `ask` the resume picker; `latest` neither). A settings-only
  session asks for the latest and opens nothing over it (it never asks for a
  new one). Attached to `ncode serve` without a conversation override, it
  sends `skip_held` (`attach_open_opts/3`), so the serve opens the newest
  conversation no session holds, or a new one when every one is held.
  """
  @spec tui_selection() :: {:latest | :new | String.t(), opening()}
  def tui_selection do
    cond do
      # cli020 B19: bare `ncode --resume` opens the latest with the picker over it.
      System.get_env("SWARM_RESUME_PICKER") == "1" and not settings_only?() ->
        {:latest, :picker}

      System.get_env("SWARM_CONVERSATION") in [nil, ""] and not settings_only?() ->
        startup_selection(SwarmCodeCLI.Release.preferences_path())

      true ->
        {selection_from_env(), nil}
    end
  end

  @doc false
  # GB4 (B07): the openings that name no conversation (Home, the bare
  # `--resume` picker and `ncode settings` without a conversation override)
  # open the newest one nobody holds; cli.json `latest`, `new`, an id, a title
  # and an explicit `SWARM_CONVERSATION=latest` keep Q3's refusal.
  @spec skip_held?(:latest | :new | String.t(), opening(), boolean()) :: boolean()
  def skip_held?(:latest, opening, _unnamed_settings?) when opening in [:home, :picker],
    do: true

  def skip_held?(:latest, nil, true), do: true
  def skip_held?(_selection, _opening, _unnamed_settings?), do: false

  @doc false
  # GB4 fix round 2 (F101): the session.open options of an attached TUI
  # launch. The settings-only exception holds only while the environment
  # names no conversation: `NCODE_CONVERSATION=latest` (the launcher's
  # `SWARM_CONVERSATION`) is an explicit choice and stays refused when held.
  @spec attach_open_opts(:latest | :new | String.t(), opening(), map()) :: keyword()
  def attach_open_opts(selection, opening, env) do
    unnamed_settings? =
      Map.get(env, "SWARM_SETTINGS_ONLY") == "1" and
        Map.get(env, "SWARM_CONVERSATION") in [nil, ""]

    [skip_held: skip_held?(selection, opening, unnamed_settings?)]
  end

  @doc false
  @spec startup_selection(Path.t() | nil) :: {:latest | :new, opening()}
  def startup_selection(cli_path) do
    case SwarmCode.Settings.CliFile.read_all(cli_path).values["startup_conversation"] do
      "new" -> {:new, nil}
      "ask" -> {:latest, :picker}
      # An explicit `latest` keeps today's behaviour: no Home.
      "latest" -> {:latest, nil}
      # `dashboard`, an absent key or a file that is missing or unreadable.
      _ -> {:latest, :home}
    end
  end

  ## Close

  # B6: the desktop's quit (pause workflows, stop runs, kill commands the runs
  # left running, flush, stop runs/research/MCP/LSP subtrees). Idempotent.
  # Returns the live runs it stopped (pass71 S4: `%{id, kind, title}` each).
  @doc false
  # pass 89a: also the close of `ncode serve` (`Release.Serve`), between
  # `Stack.stop_accepting/1` and `Stack.stop/1`. The serve, and (gate C,
  # B05) the TUI and `-p` after their session, mark the shutdown as taken
  # first (`mark_shutdown_taken/0`), so the storage's close does not call
  # this a second time.
  def stop_live_runs do
    if Process.whereis(SwarmCode.Domain.Registry) do
      stop_live_runs(
        fn -> SwarmCode.Daemon.Shutdown.run() end,
        SwarmCode.Daemon.Shutdown.budget_ms()
      )
    else
      []
    end
  end

  @doc false
  # pass 89a (T8-F3): the seam of `stop_live_runs/0`. The shutdown's worker
  # is unlinked (GB1a-T8-OOS-link) and dead whenever this returns; past
  # `timeout_ms` it is killed, and a worker that raised or exited, or an
  # answer without its runs, is `[]` too. The log names a fixed category,
  # never the reason.
  @spec stop_live_runs((-> map()), pos_integer()) :: list()
  def stop_live_runs(fun, timeout_ms) do
    case fun_with_deadline(fun, timeout_ms) do
      {:ok, %{stopped_runs: stopped}} when is_list(stopped) ->
        stopped

      {:ok, _other} ->
        Logger.error("stopping live runs failed: its answer named no runs")
        []

      :exit ->
        Logger.error("stopping live runs failed: its worker ended")
        []

      :timeout ->
        Logger.error("stopping live runs did not finish within #{timeout_ms} ms")
        []
    end
  end

  # pass 89a (B42): the key of `with_shutdown_once/1`'s mark in this
  # process's dictionary.
  @shutdown_once {__MODULE__, :shutdown_once}

  @doc false
  # pass 89a (B42): runs `fun` with a mark for this process (the serve's
  # storage, and since gate C, B05, the TUI's and `-p`'s). Inside it,
  # `mark_shutdown_taken/0` records that the caller's own stop owns
  # `Daemon.Shutdown`, and `close_owned_runtime/1` then skips its own call.
  # The previous mark comes back after, on every way out.
  @spec with_shutdown_once((-> result)) :: result when result: term()
  def with_shutdown_once(fun) when is_function(fun, 0) do
    previous = Process.put(@shutdown_once, :pending)

    try do
      fun.()
    after
      if previous == nil,
        do: Process.delete(@shutdown_once),
        else: Process.put(@shutdown_once, previous)
    end
  end

  @doc false
  # pass 89a (B42): called by the serve's close (and the TUI's and `-p`'s
  # stop, gate C B05) before it calls `stop_live_runs/0`, so the mark is set
  # even when that shutdown raises or times out (it is never run a second
  # time). Outside `with_shutdown_once/1` it does nothing.
  @spec mark_shutdown_taken() :: :ok
  def mark_shutdown_taken do
    if Process.get(@shutdown_once) == :pending, do: Process.put(@shutdown_once, :taken)
    :ok
  end

  @doc false
  # pass 89a (B42): whether the serve's close has taken the shutdown in this
  # scope. Always false outside `with_shutdown_once/1`.
  @spec shutdown_taken?() :: boolean()
  def shutdown_taken?, do: Process.get(@shutdown_once) == :taken

  # pass 89a (T8-F3, GB1a-T8-OOS-link): `fun` runs in an unlinked task of a
  # `Task.Supervisor` this call starts, linked to the caller, and stops on
  # every way out, so a worker that raises or exits never ends the caller,
  # and the worker is dead whenever this returns. `{:ok, value}`, `:exit`
  # (the worker ended without an answer) or `:timeout` (killed at `timeout`).
  @spec fun_with_deadline((-> term()), timeout()) :: {:ok, term()} | :exit | :timeout
  defp fun_with_deadline(fun, timeout) do
    {:ok, supervisor} = Task.Supervisor.start_link()

    try do
      task = Task.Supervisor.async_nolink(supervisor, fun)

      case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, value} -> {:ok, value}
        {:exit, _reason} -> :exit
        nil -> :timeout
      end
    after
      stop_worker_supervisor(supervisor)
    end
  end

  # Stops the call's own supervisor; a caller that traps exits keeps no
  # `{:EXIT, …}` of it.
  defp stop_worker_supervisor(supervisor) do
    :ok = Supervisor.stop(supervisor)

    receive do
      {:EXIT, ^supervisor, _reason} -> :ok
    after
      0 -> :ok
    end
  end

  defp close_owned_runtime(launcher) do
    if Process.whereis(SwarmCode.Domain.Registry) do
      # pass 89a (B42): the fallback. The serve's close (and since gate C,
      # B05, the TUI's and `-p`'s stop) already ran `Daemon.Shutdown` when it
      # marked it; otherwise (a socket failure, a Repo gone at start, a
      # storage refusal, a session that never opened, a raise before the
      # stop, `with_foundation/2`) it runs here, as before.
      unless shutdown_taken?(), do: _ = stop_live_runs()
      # This process owns the VM runtime. Stop agents, tasks, research and
      # caches before retiring the guarded storage pool.
      Application.stop(:swarm_code_daemon)
    end

    # pass 89a updates lane round 3: `:closed` only when the launcher said
    # its storage and lease closed; anything else is `:unconfirmed`.
    if Process.alive?(launcher) do
      case RepoLauncher.close(launcher) do
        :ok ->
          :closed

        {:error, :cleanup_unconfirmed} ->
          say(
            :stderr,
            "ncode closed its database with one native handle still pending; saved data is safe."
          )

          :unconfirmed

        other ->
          Logger.error("guarded storage close: #{inspect(other)}")
          :unconfirmed
      end
    else
      :unconfirmed
    end
  catch
    kind, reason ->
      Logger.error("closing storage failed: #{CrashReport.format(kind, reason)}")
      :unconfirmed
  end

  defp stop_quietly(supervisor) do
    Supervisor.stop(supervisor, :normal, 15_000)
  catch
    :exit, _ -> :ok
  end

  ## Summary (B9)

  @doc false
  # cli020 B21: `summary/3` for tests (`exchanges:` replaces cli.json's N).
  def exit_summary(session, started_at, opts \\ []), do: summary(session, started_at, opts)

  @doc """
  cli020 B21 (E26's `exit_transcript`, 0..20, default 3): how many of the
  last exchanges the exit summary prints, from cli.json's values.
  """
  @spec exit_transcript(map()) :: 0..20
  def exit_transcript(values) when is_map(values) do
    case Map.get(values, "exit_transcript") do
      n when is_integer(n) and n in 0..20 -> n
      _ -> 3
    end
  end

  @exchange_bytes 4_000
  @transcript_bytes 24 * 1024

  # Plain SQL: this app does not depend on Ecto at compile time.
  defp summary(session, started_at, opts \\ []) do
    id = session.conversation.id
    since = DateTime.to_iso8601(started_at)

    n =
      Keyword.get_lazy(opts, :exchanges, fn ->
        SwarmCodeCLI.Release.preferences_path()
        |> SwarmCode.Settings.CliFile.read_all()
        |> Map.get(:values, %{})
        |> exit_transcript()
      end)

    title = scalar("SELECT title FROM conversations WHERE id = ?1", [id])

    prompt =
      scalar(
        "SELECT content FROM messages WHERE conversation_id = ?1 AND role = 'user' " <>
          "ORDER BY position DESC LIMIT 1",
        [id]
      )

    files = net_changed(id, since, session.project.root_path)

    %{
      title: title,
      prompt: prompt,
      exchanges: exchanges(id, n),
      spent: spent(id, since, started_at),
      files: Enum.map(files, &Path.relative_to(&1, session.project.root_path)),
      root: session.project.root_path,
      conversation: id
    }
  rescue
    error ->
      Logger.error("exit summary: #{CrashReport.format(:error, error, __STACKTRACE__)}")

      %{
        title: nil,
        prompt: nil,
        files: [],
        root: session.project.root_path,
        conversation: session.conversation.id
      }
  end

  # cli022 F5: the session's net change. Every write leaves a checkpoint row
  # (the file before it), and a rewind restores the files but keeps the rows,
  # so listing the rows called a file `/rewind` put back "changed". The
  # session's first row per path holds the file as it was before the session
  # touched it: a path whose file now equals that (or that did not exist then
  # and does not now) is left out. A row that could not be kept (binary or over
  # 2 MB), a path outside the project, a symlink or an unreadable file stays
  # listed. At most 200 paths, each file read only when its size matches.
  @net_paths 200

  defp net_changed(id, since, root) do
    real_root =
      case SwarmCode.Domain.Tools.Path.real_path(root) do
        {:ok, real} -> real
        _ -> root
      end

    rows(
      "SELECT path, rowid, restorable, previous_content IS NULL, " <>
        "LENGTH(CAST(previous_content AS BLOB)) FROM (SELECT path, rowid, restorable, " <>
        "previous_content, ROW_NUMBER() OVER (PARTITION BY path ORDER BY inserted_at, rowid) " <>
        "AS n FROM checkpoints WHERE conversation_id = ?1 AND inserted_at >= ?2) WHERE n = 1 " <>
        "ORDER BY path LIMIT ?3",
      [id, since, @net_paths]
    )
    |> Enum.flat_map(fn
      [path, rowid, restorable, absent, bytes] when is_binary(path) ->
        if unchanged?(path, rowid, restorable, absent, bytes, [root, real_root]),
          do: [],
          else: [path]

      _row ->
        []
    end)
  end

  defp unchanged?(path, rowid, restorable, absent, bytes, roots) do
    inside? = Enum.any?(roots, &String.starts_with?(path, String.trim_trailing(&1, "/") <> "/"))

    cond do
      restorable in [0, false] or not inside? ->
        false

      absent in [1, true] ->
        File.lstat(path) == {:error, :enoent}

      true ->
        same_content?(path, rowid, bytes)
    end
  end

  defp same_content?(path, rowid, bytes) do
    with {:ok, %File.Stat{type: :regular, size: ^bytes}} <- File.lstat(path),
         {:ok, now} <- File.read(path),
         [[before]] when is_binary(before) <-
           rows("SELECT previous_content FROM checkpoints WHERE rowid = ?1", [rowid]) do
      now == before
    else
      _ -> false
    end
  end

  # cli020 B21 (decision 4d): the last `n` exchanges, newest rows first from
  # SQL, each clipped to 4,000 bytes and 24 KiB in all (the newest kept),
  # returned oldest first.
  defp exchanges(_id, 0), do: []

  defp exchanges(id, n) do
    rows(
      "SELECT role, content FROM messages WHERE conversation_id = ?1 AND superseded_at IS NULL " <>
        "AND role IN ('user','assistant','shell') AND content != '' " <>
        "ORDER BY position DESC LIMIT ?2",
      [id, 2 * n]
    )
    |> Enum.reduce_while({[], 0}, fn
      [role, content], {kept, bytes} when is_binary(content) ->
        text = clip(content, @exchange_bytes)
        bytes = bytes + byte_size(text)

        if bytes > @transcript_bytes,
          do: {:halt, {kept, bytes}},
          else: {:cont, {[{role, text} | kept], bytes}}

      _row, acc ->
        {:cont, acc}
    end)
    |> elem(0)
  end

  defp clip(text, max) when byte_size(text) <= max, do: text
  defp clip(text, max), do: valid_prefix(binary_part(text, 0, max)) <> "…"

  defp valid_prefix(bin) do
    if String.valid?(bin) or bin == "",
      do: bin,
      else: valid_prefix(binary_part(bin, 0, byte_size(bin) - 1))
  end

  # cli020 B21 (decision 4g): tokens, cost and time of the runs this session
  # started; nil when it started none.
  defp spent(id, since, started_at) do
    case rows(
           "SELECT COALESCE(SUM(tokens_in),0), COALESCE(SUM(tokens_out),0), SUM(cost_usd), " <>
             "COUNT(cost_usd), COUNT(*) FROM runs WHERE conversation_id = ?1 AND inserted_at >= ?2",
           [id, since]
         ) do
      [[tokens_in, tokens_out, cost, costed, count]] when is_integer(count) and count > 0 ->
        %{
          tokens: (tokens_in || 0) + (tokens_out || 0),
          cost: if(costed == count, do: cost),
          seconds: max(DateTime.diff(DateTime.utc_now(), started_at), 0)
        }

      _ ->
        nil
    end
  end

  @doc false
  def spent_line(%{tokens: tokens, cost: cost, seconds: seconds}) do
    [tokens_words(tokens), cost && cost_words(cost), duration(seconds)]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  defp tokens_words(n) when n < 1_000, do: "#{n} tokens"
  defp tokens_words(n) when n < 1_000_000, do: one_decimal(n / 1_000) <> "k tokens"
  defp tokens_words(n), do: one_decimal(n / 1_000_000) <> "M tokens"

  defp one_decimal(x), do: :erlang.float_to_binary(x * 1.0, decimals: 1)

  defp cost_words(cost) when is_number(cost) and cost < 0.01, do: "<$0.01"

  defp cost_words(cost) when is_number(cost),
    do: "$" <> :erlang.float_to_binary(cost * 1.0, decimals: 2)

  defp cost_words(_), do: nil

  defp duration(s) when s < 60, do: "#{s}s"
  defp duration(s) when s < 3_600, do: "#{div(s, 60)}m #{rem(s, 60)}s"

  defp duration(s),
    do:
      "#{div(s, 3_600)}h #{String.pad_leading(Integer.to_string(div(rem(s, 3_600), 60)), 2, "0")}m"

  # The exchanges as lines: `› ` for a prompt, `$ ` for a shell row (their
  # continuation lines indented two), a reply as is; a blank line before
  # every prompt but the first. Terminal controls never reach the scrollback.
  defp exchange_lines(exchanges) do
    exchanges
    |> Enum.with_index()
    |> Enum.flat_map(fn {{role, text}, index} ->
      lines = text |> scrub() |> String.split("\n")

      body =
        case role do
          "user" -> mark(lines, "› ")
          "shell" -> mark(lines, "$ ")
          _ -> lines
        end

      if index > 0 and role in ["user", "shell"], do: ["" | body], else: body
    end)
  end

  defp mark([first | rest], prefix), do: [prefix <> first | Enum.map(rest, &("  " <> &1))]

  defp scrub(text) do
    text
    |> String.replace(~r/\e\][^\a\e]*(?:\a|\e\\)?/u, "")
    |> String.replace(~r/\e\[[0-?]*[ -\/]*[@-~]/u, "")
    |> String.replace(~r/[\x00-\x08\x0B-\x1F\x7F\x{80}-\x{9F}]/u, "")
  end

  defp scalar(sql, params) do
    case rows(sql, params) do
      [[value] | _] when is_binary(value) -> value
      _ -> nil
    end
  end

  defp rows(sql, params) do
    case SwarmCode.Domain.Repo.query(sql, params) do
      {:ok, %{rows: rows}} when is_list(rows) -> rows
      _ -> []
    end
  end

  defp print_summary(summary), do: say(:stdio, summary_text(summary))

  @doc false
  # cli020 B20/B21: the exit summary as written. It starts by erasing the
  # launcher's "Starting ncode…" line, then the last exchanges, then the block.
  def summary_text(summary) do
    dim = fn text -> if(color?(), do: "\e[2m" <> text <> "\e[22m", else: text) end
    label = fn text -> dim.(String.pad_trailing(text, 14)) end

    title = one_line(summary[:title]) || "Untitled conversation"
    prompt = one_line(summary[:prompt])
    notice = one_line(summary[:notice])
    files = summary[:files] || []
    stopped = summary[:stopped] || []

    lines =
      [
        "",
        "  " <> bold(title),
        prompt && "  " <> label.("Last prompt") <> prompt,
        summary[:spent] && "  " <> label.("Spent") <> spent_line(summary[:spent]),
        files != [] && "  " <> label.("Files changed") <> files_line(files),
        stopped != [] &&
          "  " <> label.("Stopped") <> stopped_lines(stopped, summary[:conversation]),
        notice && "  " <> label.("Note") <> notice,
        "  " <> label.("Resume") <> resume_command(summary[:root], summary[:conversation]),
        ""
      ]
      |> Enum.filter(&is_binary/1)

    transcript =
      case exchange_lines(summary[:exchanges] || []) do
        [] -> ""
        lines -> Enum.join(lines, "\n") <> "\n"
      end

    "\r\e[2K" <> transcript <> Enum.join(lines, "\n")
  end

  # pass71 S4 (R1): every run the quit stopped, one per line under the count.
  # pass76: the quit stops the runs of every conversation, so the count says
  # how many ran in other conversations than `shown` and each of those lines
  # names its conversation.
  @doc false
  def stopped_lines(runs, shown \\ nil) do
    indent = "\n" <> String.duplicate(" ", 16) <> "· "

    Enum.join([
      plural(length(runs), "live run") <>
        elsewhere_count(Enum.count(runs, &elsewhere?(&1, shown)))
      | Enum.map(runs, fn run -> indent <> stopped_run(run, shown) end)
    ])
  end

  defp elsewhere_count(0), do: ""
  defp elsewhere_count(1), do: " (1 in another conversation)"
  defp elsewhere_count(count), do: " (#{count} in other conversations)"

  defp elsewhere?(run, shown),
    do: is_binary(shown) and is_binary(run[:conversation_id]) and run[:conversation_id] != shown

  defp stopped_run(run, shown) do
    title = one_line(run[:title]) || "Untitled run"

    kind =
      case run[:kind] do
        kind when kind in [nil, "", "chat"] -> ""
        kind -> " · " <> (one_line(kind) || "run")
      end

    where =
      if elsewhere?(run, shown),
        do: " · in " <> (one_line(run[:conversation]) || "another conversation"),
        else: ""

    title <> kind <> where
  end

  defp files_line(files) do
    shown = Enum.take(files, 3)
    rest = length(files) - length(shown)
    names = Enum.map(shown, &(one_line(&1) || "?"))
    "#{length(files)} · " <> Enum.join(names, ", ") <> if(rest > 0, do: ", +#{rest}", else: "")
  end

  @doc false
  def unknown_model_words(model) do
    case one_line(model) do
      nil -> "No provider offers the model given with --model."
      name -> "No provider offers the model " <> inspect(String.slice(name, 0, 120)) <> "."
    end
  end

  # pass71 F18 (review R20): the hint names this conversation; `--continue`
  # opened whichever was newest by then (a later `-p` one, another window's).
  @doc false
  def resume_command(root, conversation \\ nil) do
    here = System.get_env("PWD")

    flag =
      if is_binary(conversation) and conversation =~ ~r/\A[0-9a-fA-F-]{36}\z/,
        do: "--resume " <> conversation,
        else: "--continue"

    if root == nil or root == here,
      do: "ncode " <> flag,
      else: "ncode " <> shell_quote(root) <> " " <> flag
  end

  defp shell_quote(path) do
    if path =~ ~r/^[A-Za-z0-9_\/.~+-]+$/,
      do: path,
      else: "'" <> String.replace(path, "'", "'\\''") <> "'"
  end

  defp one_line(nil), do: nil

  defp one_line(text) when is_binary(text) do
    line =
      text
      |> String.split(["\r\n", "\n", "\r"], trim: true)
      |> List.first("")
      |> String.replace(~r/[\x00-\x1F\x7F-\x9F]/u, " ")
      |> String.trim()

    cond do
      line == "" -> nil
      String.length(line) > 72 -> String.slice(line, 0, 71) <> "…"
      true -> line
    end
  end

  defp plural(1, noun), do: "1 " <> noun
  defp plural(count, noun), do: "#{count} #{noun}s"

  defp bold(text), do: if(color?(), do: "\e[1m" <> text <> "\e[22m", else: text)

  defp color?,
    do: System.get_env("NO_COLOR") in [nil, ""] and :prim_tty.isatty(:stdout) == true

  defp outcome_status(:ok, _detached?), do: 0

  defp outcome_status({:signal, signal}, detached?) do
    say(:stderr, "ncode: " <> Signals.words(signal, detached?))
    Signals.exit_code(signal)
  end

  defp outcome_status({:failed, failure}, _detached?), do: report(failure)

  ## Failures

  # Runs `fun`, turning a thrown failure or any crash into `{:error, failure}`.
  defp guarded(fun) do
    {:ok, fun.()}
  catch
    :throw, {__MODULE__, failure} ->
      {:error, failure}

    kind, reason ->
      Logger.error(
        "ncode stopped unexpectedly: " <> CrashReport.format(kind, reason, __STACKTRACE__)
      )

      {:error,
       failure(
         @exit_failure,
         "ncode stopped unexpectedly.",
         "Run it again; your conversation is saved.",
         :unexpected_error
       )}
  end

  defp fail!(status, message, action), do: throw({__MODULE__, failure(status, message, action)})

  # `reason` is an atom written at the call site (see `Release.Reasons`).
  defp failure(status, message, action, reason \\ nil),
    do: Words.failure(status, message, action, reason)

  defp preflight! do
    unless System.argv() == [],
      do: fail!(@exit_usage, "unexpected arguments.", "Run ncode --help.")

    unless (release_tui?() or :init.get_argument(:noinput) != :error) and
             :prim_tty.isatty(:stdin) == true and
             :prim_tty.isatty(:stdout) == true and
             System.get_env("TERM") not in [nil, "", "dumb"],
           do: fail!(@exit_usage, "ncode needs an interactive terminal.", pipes_advice())
  end

  @doc false
  # pass 89a gate C (launcher advice, parked by Gate B): the preflight's way out.
  # `ncode --plain` is refused while ncode serve runs (`Attach.plain_refusal/0`,
  # exit 2) and this check runs before ncode knows whether one does, so it
  # names `-p` (which attaches) first and says when `--plain` works.
  @spec pipes_advice() :: String.t()
  def pipes_advice,
    do:
      ~s(In pipes and scripts use ncode -p "prompt"; ncode --plain works only while no ncode serve runs.)

  defp check_root!(root) do
    unless is_binary(root) and File.dir?(root),
      do: fail!(@exit_usage, "#{inspect(root)} is not a directory.", "Name a project directory.")
  end

  defp terminal_port! do
    executable =
      System.get_env("SWARM_TERMINAL_PORT") ||
        Path.expand("../../../../../_build/terminal-port/debug/swarm-terminal-port", __DIR__)

    if File.regular?(executable),
      do: executable,
      else:
        fail!(
          @exit_failure,
          "The ncode terminal helper is missing.",
          "Reinstall ncode (curl -fsSL https://code.llmotions.com/install.sh | sh), or build it in a checkout with scripts/dev/check_terminal_port.sh."
        )
  end

  defp start_applications! do
    for app <- [:req, :swarm_code_core, :swarm_code_cli, :swarm_code_daemon] do
      case Application.ensure_all_started(app) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.error("application #{app} did not start: #{inspect(reason)}")
          fail!(@exit_failure, "ncode could not start.", "Reinstall ncode.")
      end
    end

    Application.put_env(
      :swarm_code_daemon,
      :llm_providers,
      Application.get_env(:swarm_code_daemon, :llm_providers, %{})
      |> Map.merge(%{
        "openai_compatible" => SwarmCode.Domain.LLM.OpenAI,
        "anthropic" => SwarmCode.Domain.LLM.Anthropic
      })
    )
  end

  @doc false
  # pass74 S1-13/S1-14: a settings change while another session holds the
  # data. The owner record names its process, not its folder.
  @spec lease_words(term(), :settings | :config) :: String.t()
  def lease_words(boot, how) do
    case lease_record(boot) do
      # pass 89a updates lane round 7 (R3-14.3): see `lease_holder/1`.
      %{"pid" => 1} ->
        "Your conversations are in use by a process recorded as process 1, which ncode never checks; wait a moment and try again, or run ncode serve status."

      record ->
        session_words(lease_process(record), how)
    end
  end

  defp session_words(process, :settings),
    do:
      "A ncode session is open (#{process}); change settings there with /settings, or close it first."

  defp session_words(process, :config),
    do: "A ncode session is open (#{process}); change it there with /settings, or close it first."

  defp lease_process(%{"pid" => pid}), do: "process #{pid}"
  defp lease_process(_record), do: "another process"

  @doc false
  # pass 89a updates lane round 7: the words of a lease whose record names
  # process 1 (a serve that is a container's first process records itself
  # so). Process 1 is never looked up (R3-14.3), so they claim nothing about
  # it and never say to end or close it.
  @spec init_holder_words() :: {String.t(), String.t()}
  def init_holder_words,
    do:
      {"Your conversations are in use by a process recorded as process 1, which ncode never checks; it may be an ncode serve that is a container's first process.",
       "Wait a moment, then run ncode again; if it stays, run ncode serve status."}

  defp lease_record(boot) do
    with {:ok, paths} <- paths_for(boot),
         {:ok, %File.Stat{type: :regular, size: size}} when size <= 32_768 <-
           File.lstat(paths.owner_record),
         {:ok, body} <- File.read(paths.owner_record),
         {:ok, %{"pid" => pid} = record} when is_integer(pid) <- Jason.decode(body) do
      record
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc false
  # pass 89a updates lane round 10 (A4/D27/F41): the words of a lease whose
  # holder no owner record names (`lease_holder/1`'s `{:unplaced, serve?}`):
  # a holder has the lease without its record for a moment after it takes
  # it and before it lets go, and a record ncode cannot read names nobody.
  # A serve's storage record covers those moments (`ServeLifecycle`), so with
  # one there the words are a serve's. No process is named or looked up,
  # and the words never say Ctrl-C (which ends a foreground serve at once).
  @spec unplaced_holder_words(boolean()) :: {String.t(), String.t()}
  def unplaced_holder_words(true),
    do:
      {"ncode serve is using your conversations; it is starting or stopping.",
       "Wait a moment, then run ncode again; if it stays, run ncode serve status."}

  def unplaced_holder_words(false),
    do:
      {"Another ncode is already using your conversations.",
       "Wait a moment, then run ncode again; if it stays, run ncode serve status."}

  @doc false
  # pass 89a updates lane round 11 (A4/D27/F41): the words of a recorded
  # holder ncode could not place (its lookup failed, timed out or gave a line
  # that is not the release's) while a serve's storage record names that
  # same process: it may be a serve starting or stopping, so they say to
  # wait, never Ctrl-C (which ends a foreground serve at once).
  @spec unconfirmed_holder_words(pos_integer()) :: {String.t(), String.t()}
  def unconfirmed_holder_words(pid),
    do:
      {"Process #{pid}, which is using your conversations, may be an ncode serve that is starting or stopping; ncode could not check it.",
       "Wait a moment, then run ncode again; if it stays, run ncode serve status."}

  @doc false
  @spec lease_holder(term()) ::
          {:serve, pos_integer()}
          | {:maybe_serve, pos_integer()}
          | :init
          | {:unplaced, boolean()}
          | String.t()
  def lease_holder(boot) do
    case lease_record(boot) do
      # round 7: never `ps -p 1` (R3-14.3); `init_holder_words/0`.
      %{"pid" => 1} ->
        :init

      %{"pid" => pid} = record ->
        case pid in 2..2_147_483_647 and holder_kind(pid) do
          :serve ->
            {:serve, pid}

          # round 11: a lookup that placed nothing is not a session ncode
          # knows; a serve's storage record of that pid makes it a serve's
          :unknown ->
            if serve_storage_recorded?(boot, pid),
              do: {:maybe_serve, pid},
              else: session_holder(pid, record)

          _not_serve_or_out_of_range ->
            session_holder(pid, record)
        end

      # round 10: no record names the holder; only whether a serve's storage
      # record is there is read (never its pid).
      nil ->
        {:unplaced, serve_storage_recorded?(boot, :any)}
    end
  end

  # Whether a serve's storage record is in the state folder: any (`:any`),
  # or one that names `pid`.
  defp serve_storage_recorded?(boot, pid) do
    case home_of(boot) do
      home when is_binary(home) and home != "" ->
        case SwarmCodeCLI.Release.ServeLifecycle.markers(
               SwarmCodeCLI.Release.Serve.state_dir(home)
             ) do
          {:ok, found} ->
            Enum.any?(found, fn {named, _written, _path} -> pid in [:any, named] end)

          _unreadable ->
            false
        end

      _no_home ->
        false
    end
  rescue
    _ -> false
  end

  defp home_of(nil), do: System.user_home()
  defp home_of(%{home: home}), do: home
  defp home_of(boot) when is_list(boot), do: Keyword.get(boot, :home)
  defp home_of(_boot), do: nil

  # What the lease holder's process is: `:serve`, `:not_serve` (the
  # release's own arguments say it is another command) or `:unknown` (round
  # 11: a lookup that failed, raised, timed out, or gave a line that is not
  # the release's: nothing is known of it).
  defp holder_kind(pid) do
    # `-ww`: the whole command line, whatever the output width.
    lookup =
      Application.get_env(:swarm_code_cli, :lease_command, fn pid ->
        System.cmd("ps", ["-ww", "-p", Integer.to_string(pid), "-o", "command="],
          stderr_to_stdout: true
        )
      end)

    task =
      Task.async(fn ->
        try do
          # pass 89a updates lane: the release's own arguments, never the
          # end of a `-p` prompt (`ServeControl.serve_kind/1`); a bare
          # `serve` (a Mac serve an older launcher started) gets the serve's
          # words too: they only say to wait, never to press Ctrl-C.
          case lookup.(pid) do
            {command, 0} ->
              case SwarmCodeCLI.Release.ServeControl.serve_kind(String.trim(command)) do
                kind when kind in [:serve, :maybe_serve] -> :serve
                :not_serve -> :not_serve
                _unknown -> :unknown
              end

            _ ->
              :unknown
          end
        rescue
          _ -> :unknown
        catch
          _, _ -> :unknown
        end
      end)

    case Task.yield(task, 2_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, kind} -> kind
      _timed_out_or_ended -> :unknown
    end
  end

  defp session_holder(pid, record) do
    since =
      case DateTime.from_iso8601(to_string(record["acquired_at"])) do
        {:ok, at, _} -> ", since " <> local_clock(at)
        _ -> ""
      end

    "Another ncode (process #{pid}#{since}) is already using your conversations."
  rescue
    _ -> "Another ncode is already using your conversations."
  end

  defp local_clock(%DateTime{} = at) do
    {_date, {hour, minute, _}} =
      at
      |> DateTime.to_naive()
      |> NaiveDateTime.to_erl()
      |> :calendar.universal_time_to_local_time()

    :io_lib.format("~2..0B:~2..0B", [hour, minute]) |> IO.iodata_to_binary()
  end

  ## Logging

  # Every Logger message of this VM goes to a private, rotated file: the tty is
  # the TUI's (rel F4, F8). The directory is 0700 and the file 0600.
  #
  # A primary filter sees a crash before `Logger` turns it into text, and before
  # there is a file to write it to; a filter of the handler would only see the
  # finished text. `{:error, {:already_exist, _}}` is that of an earlier call.
  defp route_logger!(path) do
    _ =
      :logger.add_primary_filter(:swarm_code_reports, {&__MODULE__.report_filter/2, []})

    dir = Path.dirname(path)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700),
         :ok <- touch_private(path) do
      _ = :logger.remove_handler(:default)

      case :logger.add_handler(:default, :logger_std_h, log_handler(path)) do
        :ok -> :ok
        {:error, _} -> quiet_console()
      end
    else
      _ -> quiet_console()
    end
  end

  @doc false
  # A crash without the text the process held: prompts, answers, whole histories
  # (`CrashReport`). What cannot be read is left out, and nothing here raises:
  # `:logger` removes a filter that does.
  @spec report_filter(:logger.log_event(), term()) :: :logger.filter_return()
  def report_filter(%{msg: {:report, %{label: {:supervisor, :progress}}}}, _extra), do: :stop

  def report_filter(%{msg: {:report, %{label: _label} = report}} = event, _extra) do
    case CrashReport.clean(report) do
      # What would format the report expects the whole of it.
      %{unexpected_report: label} ->
        %{event | msg: {:string, "A report that could not be read: #{inspect(label)}"}}

      cleaned ->
        %{event | msg: {:report, cleaned}}
    end
  end

  # A process that is no server and no task: the runtime itself says that it
  # failed, as a format and its arguments, the last of them the reason with its
  # stack. The cleaner reads that as the reason of a server. Its other reports (a
  # heap that grew past its limit) hold sizes only.
  def report_filter(
        %{msg: {format, [pid | _] = args}, meta: %{error_logger: %{emulator: true}}} = event,
        _extra
      )
      when is_pid(pid) do
    with {process, [{_reason, stack} = failure]} when is_list(stack) <- Enum.split(args, -1) do
      case CrashReport.clean(%{label: {:gen_server, :terminate}, reason: failure}) do
        %{reason: reason} ->
          %{event | msg: {format, process ++ [reason]}}

        _unexpected ->
          %{event | msg: {:string, "A process failed, and its report could not be read."}}
      end
    else
      _sizes -> :ignore
    end
  end

  def report_filter(_event, _extra), do: :ignore

  # pass72 F: the filters are explicit. A handler added as `:default` without
  # them gets OTP's default-handler filters (`filter_default: :stop`, log only
  # the otp/sasl domains), which dropped every `Logger` call of the app (domain
  # `[:elixir]`) and left cli.log with nothing but OTP reports, so a session
  # that closed on "the daemon connection closed" never said why.
  #
  # A line of a run's own processes names the run, the agent and the operation
  # (`Engine.Telemetry` sets them), so one run can be followed in the file:
  # `12:00:00.000 sc_run_id=… sc_agent_id=… sc_op_id=… [warning] …`. Any other
  # line has none of them: `12:00:00.000 [warning] …`.
  @doc false
  def log_handler(path) do
    %{
      config: %{
        file: String.to_charlist(path),
        max_no_bytes: @log_bytes,
        max_no_files: @log_files
      },
      level: :info,
      filter_default: :log,
      filters: [remote_gl: {&:logger_filters.remote_gl/2, :stop}],
      formatter:
        Logger.default_formatter(
          colors: [enabled: false],
          metadata: [:sc_run_id, :sc_agent_id, :sc_op_id]
        )
    }
  end

  # Without a log file nothing may reach the terminal either.
  defp quiet_console do
    _ = :logger.remove_handler(:default)
    :ok
  end

  defp touch_private(path) do
    case File.open(path, [:append]) do
      {:ok, io} ->
        File.close(io)
        File.chmod(path, 0o600)

      error ->
        error
    end
  end

  ## Helpers

  defp paths_for(nil) do
    home = System.user_home!()

    SwarmCode.Daemon.Platform.Paths.resolve(
      platform: platform(),
      mode: :production,
      home: home,
      env:
        Map.take(
          System.get_env(),
          ~w(TMPDIR XDG_DATA_HOME XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_RUNTIME_DIR)
        )
    )
  rescue
    _ -> :error
  end

  defp paths_for(%{__struct__: _} = boot) do
    SwarmCode.Daemon.Platform.Paths.resolve(
      platform: boot.platform,
      mode: boot.mode,
      home: boot.home,
      env: boot.env
    )
  rescue
    _ -> :error
  end

  defp paths_for(boot) when is_list(boot) do
    SwarmCode.Daemon.Platform.Paths.resolve(Keyword.take(boot, [:platform, :mode, :home, :env]))
  rescue
    _ -> :error
  end

  defp paths_for(_), do: :error

  defp platform, do: if(match?({:unix, :darwin}, :os.type()), do: :macos, else: :linux)

  defp project_root, do: System.get_env("SWARM_PROJECT_ROOT") || File.cwd!()

  defp query_worker(fun), do: fun |> Task.async() |> Task.await(30_000)

  defp selection_from_env do
    case System.get_env("SWARM_CONVERSATION") do
      value when value in [nil, "", "latest"] ->
        :latest

      "new" ->
        :new

      # cli020 B19: an id, an id prefix or a title (`open_session/3` resolves it).
      value ->
        value
    end
  end

  @doc false
  def child!(supervisor, module, options) do
    try do
      Supervisor.start_child(
        supervisor,
        Supervisor.child_spec({module, options}, restart: :temporary, shutdown: 10_000)
      )
    rescue
      exception -> child_failed!(module, inspect(exception.__struct__))
    catch
      kind, _ -> child_failed!(module, Atom.to_string(kind))
    else
      {:ok, pid} -> pid
      # GB2-F101: the start answered an error; nothing exited.
      {:error, _} -> child_failed!(module, "start_failed")
    end
  end

  # Only a category word (an exception's module, `exit`, `throw` or
  # `start_failed`), never the reason: it can hold the options, nonce included.
  defp child_failed!(module, category) do
    Logger.error("#{inspect(module)} did not start (#{category})")
    fail!(@exit_failure, "ncode could not start its session.", "Run it again.")
  end

  defp private_directory! do
    dir =
      Path.join(
        "/tmp",
        "scl-p-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    case File.mkdir(dir) do
      :ok ->
        File.chmod!(dir, 0o700)
        {dir, File.lstat!(dir)}

      {:error, :eexist} ->
        private_directory!()

      _ ->
        fail!(
          @exit_failure,
          "ncode could not create its private socket folder.",
          "Check /tmp."
        )
    end
  end

  defp mix_test? do
    Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) and Mix.env() == :test
  end

  defp release_tui?, do: System.get_env("SWARM_RELEASE_TUI") == "1"

  @doc """
  Whether the session draws the ASCII twins of its glyphs (pass70 Q12):
  `SWARM_ASCII=1` asks for it, for a terminal or font without the box,
  block and symbol glyphs. Before, nothing in the release could reach that
  tier.
  """
  @spec ascii?(map()) :: boolean()
  def ascii?(env) when is_map(env), do: Map.get(env, "SWARM_ASCII") in ["1", "true", "yes"]

  @doc """
  pass73 T2/T9: the theme and the wheel a session starts with, from the
  environment, `cli.json` (`Init.Preferences.read/1`) and the desktop's
  settings mode. The theme is `SWARM_THEME` > cli.json (`/theme`) > the
  desktop's mode > dark; `theme_env` names the theme `SWARM_THEME` set (so
  `/theme` can say it wins at the next launch). Wheel reports are
  `SWARM_MOUSE=0|1` > cli.json (`/mouse`) > off (cli020 E26/D5).
  """
  @spec start_preferences(map(), map(), term()) :: %{
          theme: :dark | :light,
          theme_env: :dark | :light | nil,
          mouse?: boolean()
        }
  def start_preferences(env, preferences, settings_mode) when is_map(env) do
    theme_env =
      case env |> Map.get("SWARM_THEME", "") |> String.trim() |> String.downcase() do
        "dark" -> :dark
        "light" -> :light
        _ -> nil
      end

    fallback = Map.get(preferences, :theme) || settings_mode

    mouse? =
      case env |> Map.get("SWARM_MOUSE", "") |> String.trim() |> String.downcase() do
        value when value in ["1", "on", "true", "yes"] -> true
        value when value in ["0", "off", "false", "no"] -> false
        _ -> Map.get(preferences, :mouse?, false) == true
      end

    preferences
    |> Map.take(@passthrough_preferences)
    |> Map.merge(%{
      theme: theme_env || SwarmCodeCLI.UI.Theme.mode(nil, fallback),
      theme_env: theme_env,
      mouse?: mouse?
    })
  end

  # pass71 F4: the desktop's light/dark choice (`settings.mode`), read
  # without `Settings.get/0`, which inserts the row when it is missing.
  defp settings_mode do
    case SwarmCode.Domain.Repo.query(
           "SELECT mode FROM settings ORDER BY inserted_at LIMIT 1",
           []
         ) do
      {:ok, %{rows: [[mode]]}} -> mode
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  # D21: NO_COLOR counts when it is present and not empty (no-color.org).
  defp color_mode(env) do
    cond do
      Map.get(env, "NO_COLOR") not in [nil, ""] -> :monochrome
      Map.get(env, "COLORTERM") in ["truecolor", "24bit"] -> :truecolor
      String.contains?(Map.get(env, "TERM") || "", "256color") -> :ansi256
      true -> :ansi16
    end
  end
end
