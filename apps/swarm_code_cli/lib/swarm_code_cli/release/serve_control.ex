# apps/swarm_code_cli/lib/swarm_code_cli/release/serve_control.ex
defmodule SwarmCodeCLI.Release.ServeControl do
  @moduledoc """
  pass 89a: `ncode serve install | start | status | stop | logs`, `ncode
  serve` on Linux (which starts the serve in the background), and
  `update_preflight/1`, which `ncode update` asks first.

  Install, on Linux, prefers a systemd user service. It writes
  `~/.config/systemd/user/ncode.service` only when nothing is there or the
  file there is a unit it wrote itself (`Plan.own_unit?/1`, read as a regular
  file of at most 64 KiB, never through a link), turns on linger for this
  uid, runs `systemctl --user enable --now` and waits until the serve answers
  and systemd's `MainPID` is the pid that answered. A failed write, reload or
  enable, a unit that failed or that systemd had to restart, or one not
  ready within 60 s takes
  the attempt back out (`disable --now` once it was enabled) and puts the
  previous unit and its enablement back; the sentence says whether that
  worked. Without systemd, a user manager or linger, the serve runs under
  `setsid nohup` and an `@reboot` line in the user's crontab starts it again.
  Only "no crontab for" counts as an empty crontab; any other answer leaves
  the crontab untouched, a table past 64 KiB or a line cron cannot run
  (`Plan.installable_cron?/2`) is never written, our line goes first, and
  only lines `Plan.own_line?/1` recognises are removed. Switching methods removes
  the other method's unit or line, and a removal that fails is said.
  `serve_install.json` (0600, at most 4 KiB, validated) is written once the
  chosen method is in place; `status` says it and who runs the serve now.

  A background start reads its launch pid (`echo "$!"`; `setsid` forks only
  when it is a process-group leader, which a background job of `sh -c` is
  not), so a serve that ends before it is ready fails at once and shows what
  this launch wrote (serve.log first, else serve.out). A launch that reports
  no pid fails. Every wait has one absolute deadline, checked before each
  probe, query and sleep and after each answer: nothing starts at it, an
  answer that comes back at or after it is not taken, and each readiness
  probe gets only the time that is left (its greeting and its dial).

  `stop` asks systemd only when systemd's `MainPID` is the serve's pid, else
  it sends SIGTERM to that pid: one a live hello proved, or, for a serve that
  does not answer, one `ps` confirmed (this uid, this installation's `serve
  --foreground` command line, started no later than its manifest says). A
  serve of another protocol is never signalled. Only a confirmed absence of
  the pid ("No such process"), within `Serve.close_deadline_ms/0` + 10 s, is
  a stop.

  Every system command goes through `Command.run/3`, bounded in time and
  bytes; every dependency is injectable for the tests. On macOS install is
  refused: `ncode serve` there stays in the foreground. Every failure is
  exit 1 with a sentence; `update_preflight/1` refuses with status 3.
  """
  @compile {:no_warn_undefined, [SwarmCode.Daemon.Files.AtomicReplace]}
  alias SwarmCode.Protocol.JsonLimits
  alias SwarmCodeCLI.Release.{Attach, Serve, Signals, Words}
  alias SwarmCodeCLI.Release.ServeControl.{Command, Plan}

  @unit "ncode.service"
  @record "serve_install.json"
  @start_ms 60_000
  @poll_ms 250
  @log_lines 20
  # Twice serve.log's 2 MiB rotation.
  @window 4_194_304
  @unit_bytes 65_536
  @record_bytes 4_096
  # Command.run/3's default output limit: a table written can be listed again.
  @crontab_bytes 65_536
  # The pid range the manifest accepts, without 1 (init is never the serve).
  @pids 2..2_147_483_647
  # One check of a wait (a MainPID or unit-state query, kill -0): at most
  # this long, and never past the wait's deadline.
  @check_ms 5_000
  @background ~S"""
  if command -v setsid >/dev/null 2>&1; then
    setsid nohup "$0" serve --foreground >>"$1" 2>&1 </dev/null &
  else
    nohup "$0" serve --foreground >>"$1" 2>&1 </dev/null &
  fi
  echo "$!"
  """

  @doc false
  @spec deps(keyword()) :: map()
  def deps(overrides) do
    given = Map.new(overrides)
    # Only when not given, and never the bang form: no HOME is a sentence.
    home = Map.get_lazy(given, :home, &System.user_home/0)

    d =
      %{
        platform: if(match?({:unix, :darwin}, :os.type()), do: :macos, else: :linux),
        home: home,
        bin: System.get_env("SWARM_NCODE_BIN"),
        find: &System.find_executable/1,
        run: &Command.run/3,
        uid: &uid/0,
        liveness: &liveness/2,
        identify: &identify/1,
        root: List.to_string(:code.root_dir()),
        paths: &Attach.paths/0,
        dial: &bare_connect/1,
        signal: fn pid ->
          Command.run("/bin/kill", ["-TERM", Integer.to_string(pid)], timeout_ms: 5_000)
        end,
        write: fn path, text, mode ->
          SwarmCode.Daemon.Files.AtomicReplace.write(path, text, mode: mode)
        end,
        stage: fn path, text ->
          SwarmCode.Daemon.Files.AtomicReplace.write(path, text, mode: 0o600, replace: false)
        end,
        crontab_name: fn ->
          ".crontab." <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
        end,
        mkdir: &private_dir/1,
        now_ms: fn -> System.monotonic_time(:millisecond) end,
        wait: fn ms ->
          receive do
            {:shutdown_signal, signal} -> throw({:shutdown_signal, signal})
          after
            ms -> :ok
          end
        end,
        say: &IO.puts/1
      }
      |> Map.merge(given)
      |> Map.put_new_lazy(:state_dir, fn ->
        if usable_home?(home), do: Serve.state_dir(home)
      end)

    # The default probes resolve the runtime folder through `d.paths`, so an
    # injected resolver is the one every probe uses. An injected `probe`
    # without a `ready_probe` also answers the readiness waits.
    d
    |> Map.put_new_lazy(:probe, fn -> fn -> probe_with(d.paths, []) end end)
    |> Map.put_new_lazy(:ready_probe, fn ->
      case given do
        %{probe: probe} -> fn _budget_ms -> probe.() end
        _defaults -> fn budget_ms -> probe_with(d.paths, within_budget(budget_ms)) end
      end
    end)
  end

  @doc """
  The serve on this machine, from `Attach.live/2`: `{:running, probe}` (it
  greeted), `{:unreachable, probe}` (a manifest of this protocol body
  version whose serve did not greet), `{:incompatible, probe}` (another body
  version; its version and pid may be nil), `:stopped`, or `:unknown` when
  the runtime folder cannot be resolved.
  """
  @spec probe() ::
          {:running, Attach.probe()}
          | {:unreachable, Attach.probe()}
          | {:incompatible, Attach.probe() | Attach.foreign_probe()}
          | :stopped
          | :unknown
  def probe, do: probe_with(&Attach.paths/0, [])

  defp probe_with(paths, opts) do
    case paths.() do
      {:ok, found} ->
        case Attach.live(found, opts) do
          {:ok, probe} -> {:running, probe}
          {:busy, probe} -> {:unreachable, probe}
          {:mismatch, probe} -> {:incompatible, probe}
          :none -> :stopped
        end

      _no_paths ->
        :unknown
    end
  end

  # A readiness probe inside what is left of its wait: `live/2`'s greeting
  # gets its usual 2 s or what is left, whichever is less, and its fallback
  # dial its usual 1 s or what the greeting left (task-7-addendum R3-7.3:
  # `timeout:` and `dial:`; no T7 change). `probe/0` keeps T7's defaults.
  defp within_budget(budget_ms) do
    deadline = System.monotonic_time(:millisecond) + budget_ms

    dial = fn socket ->
      case deadline - System.monotonic_time(:millisecond) do
        left when left > 0 ->
          try do
            :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], min(left, 1_000))
          rescue
            ArgumentError -> {:error, :badarg}
          end

        _spent ->
          {:error, :timeout}
      end
    end

    [timeout: min(budget_ms, 2_000), dial: dial]
  end

  # -- update preflight ----------------------------------------------------------

  @doc """
  r3-contracts §1 Q19: whether `ncode update` may go on. `:clear` only on a
  confirmed absence: the probe says stopped, there is no manifest (`lstat`
  answers `:enoent`) and a dial of the socket finds nobody there
  (`{:error, :enoent}` or `{:error, :econnrefused}`). Every other answer,
  a stale or unreadable manifest included, is `{:refuse, failure}` with
  status 3. Runs no command. `failure` is the `Words.failure/4` map (CQ-14.5).
  """
  @spec update_preflight(keyword()) :: :clear | {:refuse, map()}
  def update_preflight(overrides \\ []) do
    d = deps(overrides)

    case d.probe.() do
      :stopped ->
        if confirmed_absent?(d), do: :clear, else: {:refuse, update_refusal(:indeterminate)}

      {:running, probe} ->
        {:refuse, update_refusal({:running, probe})}

      {:unreachable, probe} ->
        {:refuse, update_refusal({:unreachable, probe})}

      {:incompatible, probe} ->
        {:refuse, update_refusal({:incompatible, probe})}

      _unknown ->
        {:refuse, update_refusal(:indeterminate)}
    end
  end

  # `Attach.live/2` answers `:none` for a manifest it cannot read and for a
  # stale one beside a socket nobody accepts on, so both are checked here:
  # Q19's "no manifest and no listening socket".
  defp confirmed_absent?(d) do
    with {:ok, %{socket: socket, manifest: manifest}} <- d.paths.(),
         {:error, :enoent} <- File.lstat(manifest),
         {:error, reason} when reason in [:enoent, :econnrefused] <- d.dial.(socket) do
      true
    else
      _ -> false
    end
  end

  defp update_refusal({:running, probe}),
    do:
      Words.failure(
        3,
        "ncode serve is running (pid #{shown(Map.get(probe, :pid))}).",
        "Run ncode serve stop, then ncode update, then start ncode serve again."
      )

  defp update_refusal({:unreachable, probe}),
    do:
      Words.failure(
        3,
        "ncode serve (pid #{shown(Map.get(probe, :pid))}) does not answer.",
        "Run ncode serve stop, then ncode update."
      )

  defp update_refusal({:incompatible, probe}),
    do:
      Words.failure(
        3,
        "ncode serve version #{shown(Map.get(probe, :version))} (pid #{shown(Map.get(probe, :pid))}) is running.",
        "Stop it with the ncode that started it, then run ncode update."
      )

  defp update_refusal(:indeterminate),
    do:
      Words.failure(
        3,
        "ncode could not tell whether ncode serve is running.",
        "Run ncode serve status, stop it if it runs, then run ncode update again."
      )

  # Only mutating controls need cancellation between bounded operations.
  # Guard the callbacks here so their helpers cannot miss a signal check.
  defp control(overrides, execute) do
    try do
      code =
        with {:ok, d} <- located(overrides) do
          execute.(%{
            d
            | run: fn path, args, opts ->
                check_signal()
                d.run.(path, args, opts)
              end,
              write: fn path, text, mode ->
                check_signal()
                d.write.(path, text, mode)
              end,
              stage: fn path, text ->
                check_signal()
                d.stage.(path, text)
              end,
              signal: fn pid ->
                check_signal()
                d.signal.(pid)
              end
          })
        end

      check_signal()
      code
    catch
      :throw, {:shutdown_signal, signal} -> Signals.exit_code(signal)
    end
  end

  # pass 89a: a signal that came while a control ran unwinds it (R3-15.15).
  defp check_signal do
    receive do
      {:shutdown_signal, signal} -> throw({:shutdown_signal, signal})
    after
      0 -> :ok
    end
  end

  # -- install -------------------------------------------------------------------

  @spec install(keyword()) :: 0 | 1 | 129 | 143
  def install(overrides \\ []) do
    control(overrides, fn d ->
      with :ok <- linux(d),
           :ok <- installable(d),
           :stopped <- d.probe.(),
           {:dir, :ok} <- {:dir, d.mkdir.(d.state_dir)} do
        case systemd(d) do
          {:installed, undo} -> finish_systemd(d, undo)
          {:fallback, why} -> fallback(d, why)
          {:refused, sentence} -> fail(d, sentence)
          {:failed, message, action} -> fail(d, message, action)
        end
      else
        {:refused, sentence} -> fail(d, sentence)
        {:dir, _} -> fail(d, "ncode serve could not create its private folder #{d.state_dir}.")
        other -> fail(d, busy_words(other))
      end
    end)
  end

  defp linux(%{platform: :linux}), do: :ok

  defp linux(_d),
    do:
      {:refused,
       "ncode serve install sets up Linux hosts; on a Mac run ncode serve in a terminal (it stays in the foreground)."}

  defp installable(d) do
    if Plan.valid_path?(d.bin),
      do: :ok,
      else:
        {:refused,
         "ncode serve install needs an installed ncode whose path has no spaces, quotes or %; reinstall it with the installer."}
  end

  defp systemd(d) do
    systemctl = d.find.("systemctl")
    loginctl = d.find.("loginctl")
    unit = unit_path(d)

    cond do
      is_nil(systemctl) or is_nil(loginctl) ->
        {:fallback, "this system has no systemd"}

      not match?({_, 0}, d.run.(systemctl, ["--user", "show-environment"], [])) ->
        {:fallback, "there is no systemd user manager here"}

      true ->
        case previous_unit(unit) do
          {:unowned, _text} ->
            {:refused,
             "~/.config/systemd/user/#{@unit} was not written by ncode; move it away, then run ncode serve install again."}

          previous ->
            # The enablement is read before linger, so a query that fails
            # has changed nothing at all.
            with {:ok, was_enabled?} <- enablement(d, systemctl, previous) do
              case d.uid.() do
                {:ok, uid} ->
                  if match?(
                       {_, 0},
                       d.run.(loginctl, ["enable-linger", Integer.to_string(uid)], [])
                     ),
                     do: write_unit(d, {systemctl, unit, previous, was_enabled?}),
                     else:
                       {:fallback,
                        "linger was refused (ask an admin: loginctl enable-linger #{uid})"}

                :error ->
                  {:fallback, "the user id is unknown, so linger could not be turned on"}
              end
            end
        end
    end
  end

  # Only the two documented answers are taken (systemctl(1), is-enabled
  # table): "enabled" with status 0, "disabled" with a status above 0. Any
  # other text, a text whose status disagrees, or a command error refuses
  # before anything is written.
  defp enablement(_d, _systemctl, :none), do: {:ok, false}

  defp enablement(d, systemctl, {:own, _text}) do
    case d.run.(systemctl, ["--user", "is-enabled", @unit], []) do
      {output, status} when is_binary(output) and is_integer(status) ->
        case {String.trim(output), status} do
          {"enabled", 0} -> {:ok, true}
          {"disabled", status} when status > 0 -> {:ok, false}
          _other -> enablement_unknown()
        end

      _error ->
        enablement_unknown()
    end
  end

  defp enablement_unknown,
    do:
      {:failed,
       "ncode serve install could not tell whether ~/.config/systemd/user/#{@unit} is enabled, so it changed nothing.",
       "Check it with systemctl --user status #{@unit}, then run ncode serve install again."}

  defp write_unit(d, {systemctl, unit, _previous, _was_enabled?} = undo) do
    text = Plan.unit_text(Plan.exec_path(d.bin, d.home), stop_seconds())
    # Only what this launch writes to serve.log is shown on a failure.
    log_mark = size_of(log_path(d))

    with {:write, :ok} <- {:write, write_unit_file(d, unit, text)},
         {:reload, {_, 0}} <- {:reload, d.run.(systemctl, ["--user", "daemon-reload"], [])},
         {:enable, {_, 0}} <-
           {:enable, d.run.(systemctl, ["--user", "enable", "--now", @unit], [])} do
      case await_ready(d, :systemd) do
        {:ready, _running} ->
          {:installed, undo}

        {how, _last} ->
          printed? = say_log_tail(d, log_path(d), log_mark)

          what =
            if how == :exited,
              do: "ncode serve stopped before it was ready under systemd",
              else:
                "ncode serve did not become ready under systemd within #{div(@start_ms, 1_000)} s"

          not_installed(d, undo, :enabled, what, printed?)
      end
    else
      {:write, _} ->
        not_installed(
          d,
          undo,
          :written,
          "ncode serve could not write ~/.config/systemd/user/#{@unit}",
          false
        )

      {:reload, _} ->
        not_installed(d, undo, :written, "systemctl --user daemon-reload failed", false)

      {:enable, _} ->
        not_installed(d, undo, :enabled, "systemctl --user enable --now #{@unit} failed", false)
    end
  end

  defp write_unit_file(d, unit, text) do
    with :ok <- File.mkdir_p(Path.dirname(unit)), do: d.write.(unit, text, 0o644)
  end

  defp not_installed(d, undo, stage, what, printed?) do
    {_systemctl, _unit, previous, _was_enabled?} = undo
    restored? = undo_unit(d, undo, stage)

    {back, action} =
      cond do
        not restored? ->
          {"; putting the previous unit back failed too",
           "Check ~/.config/systemd/user/#{@unit} and systemctl --user status #{@unit}; journalctl --user -u #{@unit} shows what the serve printed."}

        printed? ->
          {back_words(previous),
           "The last lines of its log are above; journalctl --user -u #{@unit} shows the rest."}

        true ->
          {back_words(previous), "See journalctl --user -u #{@unit} and #{log_path(d)}."}
      end

    {:failed, what <> ", so ncode serve is not installed" <> back <> ".", action}
  end

  defp back_words(:none), do: "; nothing of it is left"
  defp back_words({:own, _text}), do: "; the previous unit is back"

  # Puts back what this attempt changed, in reverse: its enablement (only once
  # `enable --now` ran), the file (the previous text, or none), the manager's
  # view, and the previous enablement. True only when every step worked.
  defp undo_unit(d, {systemctl, unit, previous, was_enabled?}, stage) do
    disabled? =
      stage != :enabled or
        match?(
          {_, 0},
          d.run.(systemctl, ["--user", "disable", "--now", @unit],
            timeout_ms: stop_timeout_ms() + 5_000
          )
        )

    file? =
      case previous do
        {:own, text} -> d.write.(unit, text, 0o644) == :ok
        :none -> remove_if_own(unit)
      end

    reloaded? = match?({_, 0}, d.run.(systemctl, ["--user", "daemon-reload"], []))

    enabled? =
      not was_enabled? or match?({_, 0}, d.run.(systemctl, ["--user", "enable", @unit], []))

    disabled? and file? and reloaded? and enabled?
  end

  defp remove_if_own(unit) do
    case previous_unit(unit) do
      :none -> true
      {:own, _text} -> File.rm(unit) == :ok
      {:unowned, _text} -> false
    end
  end

  defp finish_systemd(d, undo) do
    cron = remove_own_cron(d)
    fields = %{"method" => "systemd", "cron" => match?({:error, _}, cron), "linger" => true}

    case write_record(d, fields) do
      :ok ->
        case cron do
          {:error, _reason} ->
            fail(
              d,
              "ncode serve runs as a systemd user service, but its earlier @reboot line could not be removed from your crontab; remove the line ending in # ncode serve with crontab -e."
            )

          _unchanged_or_changed ->
            d.say.(
              "ncode serve is installed as a systemd user service (~/.config/systemd/user/#{@unit}) and running; it starts again at boot."
            )

            0
        end

      _error ->
        if undo_unit(d, undo, :enabled) do
          fail(
            d,
            "ncode serve could not write its install record in #{d.state_dir}, so the systemd service was taken back out."
          )
        else
          fail(
            d,
            "ncode serve could not write its install record in #{d.state_dir}, and taking the systemd service back out could not be confirmed.",
            "Check ~/.config/systemd/user/#{@unit} and systemctl --user status #{@unit}."
          )
        end
    end
  end

  defp fallback(d, why) do
    case remove_own_unit(d) do
      {:error, :remove} ->
        fail(
          d,
          "~/.config/systemd/user/#{@unit} could not be removed; remove it, then run ncode serve install again."
        )

      _unchanged_or_changed ->
        out = Path.join(d.state_dir, "serve.out")
        cron? = cron(d, out)
        started = start_background(d)
        fields = %{"method" => "nohup", "cron" => cron?, "linger" => false}

        case {write_record(d, fields), started} do
          {:ok, 0} ->
            d.say.(nohup_words(cron?, why))
            0

          {:ok, _failed} ->
            boot = if cron?, do: "nohup, @reboot in your crontab", else: "nohup"
            fail(d, "ncode serve is installed (#{boot}) but did not start now; see #{out}.")

          {_error, _started} ->
            fail(
              d,
              "ncode serve could not write its install record in #{d.state_dir}; ncode serve status will not say how it was installed."
            )
        end
    end
  end

  defp nohup_words(true, why),
    do:
      "ncode serve runs in the background (nohup) and starts again at reboot (@reboot in your crontab), because #{why}."

  defp nohup_words(false, why),
    do:
      "ncode serve runs in the background (nohup), because #{why}. Your crontab could not be read or changed, so ncode serve will not start again after a reboot."

  defp cron(d, out) do
    crontab = d.find.("crontab")

    with true <- is_binary(crontab) and Plan.valid_path?(out),
         {:ok, current} <- Plan.crontab_listing(d.run.(crontab, ["-l"], limit: @crontab_bytes)),
         line = Plan.cron_line(d.bin, out),
         table = Plan.merge_cron(current, line),
         true <- Plan.installable_cron?(line, table) do
      install_crontab(d, crontab, table)
    else
      _ -> false
    end
  end

  # Switching to systemd: an @reboot line of ours would start a second serve.
  # A listing that cannot be read cannot show that no line of ours is there,
  # so it is an error whatever the previous record says.
  defp remove_own_cron(d) do
    case d.find.("crontab") do
      nil ->
        :unchanged

      crontab ->
        case Plan.crontab_listing(d.run.(crontab, ["-l"], limit: @crontab_bytes)) do
          {:ok, current} ->
            case Plan.remove_cron(current) do
              ^current -> :unchanged
              kept -> if install_crontab(d, crontab, kept), do: :changed, else: {:error, :write}
            end

          {:error, :unreadable} ->
            {:error, :unreadable}
        end
    end
  end

  # Switching to nohup: a unit of ours would start a second serve at boot.
  # Removing the file is what counts; disable and reload may fail (no user
  # manager) without making the removal fail.
  defp remove_own_unit(d) do
    unit = unit_path(d)

    case previous_unit(unit) do
      {:own, _text} ->
        systemctl = d.find.("systemctl")

        if is_binary(systemctl) do
          _ =
            d.run.(systemctl, ["--user", "disable", "--now", @unit],
              timeout_ms: stop_timeout_ms() + 5_000
            )
        end

        case File.rm(unit) do
          result when result in [:ok, {:error, :enoent}] ->
            if is_binary(systemctl) do
              _ = d.run.(systemctl, ["--user", "daemon-reload"], [])
            end

            :changed

          {:error, _reason} ->
            {:error, :remove}
        end

      _absent_or_not_ours ->
        :unchanged
    end
  end

  # The staging file is published without replacing anything (`replace:
  # false`, mode 0600), so a path that already exists is never overwritten
  # or removed; only a file this attempt published is removed, also when the
  # failure came after its publication.
  defp install_crontab(d, crontab, table) do
    file = Path.join(d.state_dir, d.crontab_name.())

    case d.stage.(file, table) do
      :ok ->
        try do
          match?({_, 0}, d.run.(crontab, [file], []))
        after
          File.rm(file)
        end

      {:error, {:post_publication, _reason}} ->
        File.rm(file)
        false

      _not_published ->
        false
    end
  end

  # -- start ---------------------------------------------------------------------

  @spec start(keyword()) :: 0 | 1 | 129 | 143
  def start(overrides \\ []) do
    control(overrides, fn d ->
      case d.probe.() do
        {:running, running} ->
          d.say.("ncode serve is already running (pid #{running.pid}).")
          0

        :stopped ->
          start_stopped(d)

        other ->
          fail(d, busy_words(other))
      end
    end)
  end

  defp start_stopped(d) do
    systemctl = d.find.("systemctl")

    case read_record(d) do
      :invalid ->
        fail(
          d,
          "ncode serve could not read its install record #{record_path(d)}; run ncode serve install again."
        )

      {:ok, %{"method" => "systemd"}} when is_binary(systemctl) ->
        if match?({:own, _text}, previous_unit(unit_path(d))),
          do: start_unit(d, systemctl),
          else: start_background(d)

      _nohup_or_absent ->
        start_background(d)
    end
  end

  defp start_unit(d, systemctl) do
    log_mark = size_of(log_path(d))

    case d.run.(systemctl, ["--user", "start", @unit], []) do
      {_, 0} ->
        case await_ready(d, :systemd) do
          {:ready, running} ->
            d.say.("ncode serve is running (pid #{running.pid}).")
            0

          {how, _last} ->
            printed? = say_log_tail(d, log_path(d), log_mark)

            what =
              if how == :exited,
                do: "ncode serve stopped before it was ready under systemd.",
                else: "ncode serve did not start under systemd within #{div(@start_ms, 1_000)} s."

            action =
              if printed?,
                do:
                  "The last lines of its log are above; journalctl --user -u #{@unit} shows the rest.",
                else: "See journalctl --user -u #{@unit} and #{log_path(d)}."

            fail(d, what, action)
        end

      _failed ->
        # The unit did not start, so serve.log may hold nothing of it; the
        # journal holds systemd's reason.
        fail(
          d,
          "systemctl --user start #{@unit} failed.",
          "See journalctl --user -u #{@unit} and #{log_path(d)}."
        )
    end
  end

  defp start_background(d) do
    out = Path.join(d.state_dir, "serve.out")

    cond do
      not (is_binary(d.bin) and Path.type(d.bin) == :absolute) ->
        fail(
          d,
          "ncode serve could not find the installed ncode; run it as ncode serve --foreground."
        )

      d.mkdir.(d.state_dir) != :ok ->
        fail(d, "ncode serve could not create its private folder #{d.state_dir}.")

      true ->
        marks = {size_of(log_path(d)), size_of(out)}

        case d.run.("/bin/sh", ["-c", @background, d.bin, out], []) do
          {printed, 0} ->
            # Without the launch's own pid an early exit could not be seen, so
            # a launch that did not report one is a failed launch.
            case launch_pid(printed) do
              nil ->
                fail(
                  d,
                  "ncode serve was started in the background but did not report its pid; see #{out}."
                )

              pid ->
                await_background(d, pid, out, marks)
            end

          _failed ->
            fail(d, "ncode serve could not be started in the background; see #{out}.")
        end
    end
  end

  defp launch_pid(printed) do
    case Integer.parse(String.trim(printed)) do
      {pid, ""} when pid > 0 -> pid
      _other -> nil
    end
  end

  defp size_of(path) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} -> size
      {:error, _reason} -> 0
    end
  end

  defp await_background(d, pid, out, {log_mark, out_mark}) do
    case await_ready(d, {:background, pid}) do
      {:ready, running} ->
        d.say.("ncode serve is running (pid #{running.pid}).")
        0

      {how, _last} ->
        # This launch's lines only: serve.log first (T8 R3-8.9 logs the
        # refusal there), else what this launch wrote to serve.out.
        printed? = say_log_tail(d, log_path(d), log_mark) or say_log_tail(d, out, out_mark)

        what =
          if how == :exited,
            do: "ncode serve stopped before it was ready.",
            else: "ncode serve did not start within #{div(@start_ms, 1_000)} s."

        action =
          if printed?,
            do:
              "The lines above are the end of what it wrote; #{out} and #{log_path(d)} have the rest.",
            else: "See #{out} and #{log_path(d)}."

        fail(d, what, action)
    end
  end

  # One absolute deadline, checked before every probe, query and sleep, and
  # again after each answer: nothing starts at or after it, and an answer
  # that comes back at or after it is not taken. Each probe gets only the
  # time that is left (`ready_probe`), each query at most @check_ms of it.
  # Ready: a probe says running and, under systemd, systemd's MainPID is the
  # pid that answered. A launch known to have ended (a background pid gone;
  # a unit that failed, went inactive or was restarted) is probed once more,
  # then the wait ends. The first probe plus at most
  # div(@start_ms, @poll_ms) more, even if the clock does not move.
  defp await_ready(d, launch) do
    poll_ready(d, launch, d.now_ms.() + @start_ms, div(@start_ms, @poll_ms), nil)
  end

  defp poll_ready(d, launch, deadline, retries, last) do
    case left(d, deadline) do
      0 ->
        {:not_ready, last}

      budget ->
        state = d.ready_probe.(budget)
        ready = ready?(d, launch, state, deadline)
        ended = not ready and not running?(state) and ended?(d, launch, deadline)
        rest = left(d, deadline)

        cond do
          rest == 0 ->
            {:not_ready, state}

          ready ->
            {:ready, elem(state, 1)}

          ended ->
            once_more(d, launch, deadline, state)

          retries == 0 ->
            {:not_ready, state}

          true ->
            d.wait.(min(@poll_ms, rest))
            poll_ready(d, launch, deadline, retries - 1, state)
        end
    end
  end

  defp once_more(d, launch, deadline, last) do
    case left(d, deadline) do
      0 ->
        {:exited, last}

      budget ->
        again = d.ready_probe.(budget)
        ready = ready?(d, launch, again, deadline)
        if ready and left(d, deadline) > 0, do: {:ready, elem(again, 1)}, else: {:exited, again}
    end
  end

  defp left(d, deadline), do: max(deadline - d.now_ms.(), 0)

  defp running?({:running, _running}), do: true
  defp running?(_other), do: false

  defp ready?(d, :systemd, {:running, running}, deadline) do
    case left(d, deadline) do
      0 -> false
      ms -> systemd_main_pid(d, min(ms, @check_ms)) == {:ok, running.pid}
    end
  end

  defp ready?(_d, {:background, _pid}, {:running, _running}, _deadline), do: true
  defp ready?(_d, _launch, _other, _deadline), do: false

  defp ended?(d, launch, deadline) do
    case left(d, deadline) do
      0 -> false
      ms -> launch_ended?(d, launch, min(ms, @check_ms))
    end
  end

  # NRestarts alone misses a start that failed for good with no restart, so
  # the unit's ActiveState is read too: "failed" or "inactive" has ended.
  defp launch_ended?(d, :systemd, ms) do
    with systemctl when is_binary(systemctl) <- d.find.("systemctl"),
         {output, 0} <-
           d.run.(
             systemctl,
             ["--user", "show", "-p", "ActiveState", "-p", "NRestarts", @unit],
             timeout_ms: ms
           ) do
      props =
        for line <- String.split(output, "\n"),
            [key, value] <- [String.split(line, "=", parts: 2)],
            into: %{},
            do: {key, String.trim(value)}

      props["ActiveState"] in ["failed", "inactive"] or
        match?({restarts, ""} when restarts > 0, Integer.parse(props["NRestarts"] || ""))
    else
      _ -> false
    end
  end

  defp launch_ended?(d, {:background, pid}, ms), do: d.liveness.(pid, ms) == :gone

  # -- status, stop, logs ----------------------------------------------------------

  @spec status(keyword()) :: 0 | 1
  def status(overrides \\ []) do
    with {:ok, d} <- located(overrides) do
      code =
        case d.probe.() do
          {:running, running} ->
            d.say.(
              "ncode serve: running (pid #{running.pid}, since #{running.started_at}, version #{running.version})"
            )

            d.say.("Socket: #{running.socket}")
            d.say.("Running under: " <> owner(d, running.pid))
            0

          {:unreachable, probe} ->
            d.say.("ncode serve: not answering (pid #{shown(Map.get(probe, :pid))})")
            1

          {:incompatible, probe} ->
            d.say.(
              "ncode serve: version #{shown(Map.get(probe, :version))} runs, with another protocol (pid #{shown(Map.get(probe, :pid))})"
            )

            1

          :stopped ->
            d.say.("ncode serve: not running")
            1

          :unknown ->
            d.say.(
              "ncode serve: unknown (ncode could not resolve its runtime folder; check HOME)"
            )

            1
        end

      d.say.("Installed: " <> installed(read_record(d), d))
      d.say.("Logs: " <> log_path(d))
      code
    end
  end

  defp installed({:ok, %{"method" => "systemd"}}, _d),
    do: "systemd user service #{@unit} (linger on)"

  defp installed({:ok, %{"method" => "nohup", "cron" => true}}, _d),
    do: "nohup, and @reboot in your crontab"

  defp installed({:ok, %{"method" => "nohup"}}, _d),
    do: "nohup (it does not start again after a reboot)"

  defp installed(:invalid, d),
    do: "unknown (its install record #{record_path(d)} could not be read)"

  defp installed(:absent, %{platform: :macos}),
    do: "a terminal (ncode serve on a Mac stays in the foreground)"

  defp installed(:absent, _d), do: "not installed as a service (ncode serve install)"

  defp owner(%{platform: :macos}, pid), do: "a terminal or another process (pid #{pid})"

  defp owner(d, pid) do
    case systemd_main_pid(d) do
      {:ok, ^pid} -> "systemd (#{@unit})"
      :error -> "unknown (systemd did not answer)"
      _none_or_another -> "a process outside systemd (pid #{pid})"
    end
  end

  defp systemd_main_pid(d, timeout_ms \\ @check_ms) do
    case d.find.("systemctl") do
      nil ->
        :none

      systemctl ->
        case d.run.(systemctl, ["--user", "show", "-p", "MainPID", "--value", @unit],
               timeout_ms: timeout_ms
             ) do
          {output, 0} ->
            case Integer.parse(String.trim(output)) do
              {0, ""} -> :none
              {pid, ""} when pid > 0 -> {:ok, pid}
              _other -> :error
            end

          _failed ->
            :error
        end
    end
  end

  @spec stop(keyword()) :: 0 | 1 | 129 | 143
  def stop(overrides \\ []) do
    control(overrides, fn d ->
      case d.probe.() do
        :stopped ->
          d.say.("ncode serve is not running.")
          0

        {:running, running} ->
          stop_pid(d, running.pid)

        {:unreachable, probe} ->
          stop_unreachable(d, probe)

        {:incompatible, probe} ->
          cannot_stop_incompatible(d, probe)

        :unknown ->
          fail(d, busy_words(:unknown))
      end
    end)
  end

  # systemd stops the pid only when it is systemd's own main process;
  # otherwise the pid gets SIGTERM. One deadline, taken before either, covers
  # the MainPID query, `systemctl --user stop` (whose own timeout is the
  # whole budget, so systemd's TimeoutStopSec ends first) and the wait.
  defp stop_pid(d, pid) do
    budget = stop_wait_ms()
    deadline = d.now_ms.() + budget
    systemctl = d.find.("systemctl")

    via_systemd? =
      is_binary(systemctl) and
        systemd_main_pid(d, min(left(d, deadline), @check_ms)) == {:ok, pid}

    result =
      cond do
        left(d, deadline) == 0 ->
          {:error, :timeout}

        via_systemd? ->
          d.run.(systemctl, ["--user", "stop", @unit], timeout_ms: left(d, deadline))

        true ->
          d.signal.(pid)
      end

    case result do
      {_, 0} -> await_gone(d, pid, deadline, div(budget, @poll_ms), nil)
      _failed -> fail(d, "ncode serve (pid #{pid}) could not be asked to stop.")
    end
  end

  # Checked before every check and after each answer: no check starts at or
  # after the deadline, and a :gone that comes back after it is not taken.
  # The first check plus at most div(budget, @poll_ms) more, even if the
  # clock does not move. Only :gone is a stop.
  defp await_gone(d, pid, deadline, retries, last) do
    case left(d, deadline) do
      0 ->
        unconfirmed(d, pid, last)

      ms ->
        state = d.liveness.(pid, min(ms, @check_ms))
        rest = left(d, deadline)

        cond do
          rest == 0 ->
            unconfirmed(d, pid, state)

          state == :gone ->
            d.say.("ncode serve stopped.")
            0

          retries == 0 ->
            unconfirmed(d, pid, state)

          true ->
            d.wait.(min(@poll_ms, rest))
            await_gone(d, pid, deadline, retries - 1, state)
        end
    end
  end

  defp unconfirmed(d, pid, :alive),
    do: fail(d, "ncode serve (pid #{pid}) is still stopping; see ncode serve logs.")

  defp unconfirmed(d, pid, _unknown_or_gone_late),
    do:
      fail(
        d,
        "ncode serve could not verify that process #{pid} stopped.",
        "See ncode serve status."
      )

  # r3-contracts R1: a serve of another protocol is never signalled. The two
  # printed lines are R1's message and action word for word; with no pid the
  # action is R1's "Stop it with the ncode that started it." only, so the
  # message keeps its first sentence and nothing is printed twice.
  defp cannot_stop_incompatible(d, probe) do
    pid = Map.get(probe, :pid)

    first =
      "ncode serve version #{shown(Map.get(probe, :version))} (pid #{shown(pid)}) speaks another protocol, so this ncode cannot stop it."

    if is_integer(pid) do
      fail(
        d,
        first <> " Stop it with the ncode that started it.",
        "Or end process #{pid} yourself after checking it is ncode serve: ps -p #{pid} -o command="
      )
    else
      fail(d, first, "Stop it with the ncode that started it.")
    end
  end

  # r3-contracts R1: a serve of this version that does not answer is stopped
  # only once ps confirms the manifest's pid is it.
  defp stop_unreachable(d, probe) do
    if serve_identity?(d, probe) do
      stop_pid(d, probe.pid)
    else
      pid = shown(Map.get(probe, :pid))

      fail(
        d,
        "ncode serve (pid #{pid}) does not answer, and ncode could not confirm that process is it.",
        "Check it with ps -p #{pid} -o command=; if it is ncode serve, end it with kill #{pid}, then start ncode serve again."
      )
    end
  end

  # All of (r3-contracts R1): a pid in 2..2_147_483_647; a process of this
  # uid; its command line is this installation's `serve --foreground`; it
  # started no later than the manifest's started_at (a reused pid starts
  # later). No allowance: a start time that cannot be shown to be no later
  # is refused, which only ever sends the user to the manual words.
  defp serve_identity?(d, %{pid: pid, started_at: started_at})
       when is_integer(pid) and pid in @pids and is_binary(started_at) do
    with {:ok, uid} <- d.uid.(),
         {:ok, %{uid: ^uid, elapsed_s: elapsed, command: command}} <- d.identify.(pid),
         true <- serve_command?(command, d.root),
         {:ok, started, _offset} <- DateTime.from_iso8601(started_at) do
      System.os_time(:second) - elapsed <= DateTime.to_unix(started)
    else
      _ -> false
    end
  end

  defp serve_identity?(_d, _probe), do: false

  @doc false
  # This installation's serve: the beam's `-root` is this release's root and
  # its arguments end with `serve --foreground` (r3-contracts R1).
  @spec serve_command?(term(), term()) :: boolean()
  def serve_command?(command, root) when is_binary(command) and is_binary(root) and root != "" do
    String.contains?(command, " -root " <> root <> " ") and
      String.ends_with?(command, " -- serve --foreground")
  end

  def serve_command?(_command, _root), do: false

  defp identify(pid) do
    case Command.run(
           "/bin/ps",
           ["-ww", "-o", "uid=", "-o", "etime=", "-o", "command=", "-p", Integer.to_string(pid)],
           timeout_ms: 5_000
         ) do
      {output, 0} -> parse_ps(output)
      _not_there -> :error
    end
  end

  @doc false
  # One line of `ps -o uid= -o etime= -o command=` (macOS and procps): the
  # uid, the elapsed time `[[dd-]hh:]mm:ss`, then the command line.
  @spec parse_ps(term()) ::
          {:ok, %{uid: non_neg_integer(), elapsed_s: non_neg_integer(), command: String.t()}}
          | :error
  def parse_ps(output) when is_binary(output) do
    with [uid_text, etime, command] <- output |> String.trim() |> String.split(~r/\s+/, parts: 3),
         {uid, ""} when uid >= 0 <- Integer.parse(uid_text),
         [days, hours, minutes, seconds] <-
           Regex.run(~r/\A(?:(\d{1,7})-)?(?:(\d{1,2}):)?(\d{1,2}):(\d{2})\z/, etime,
             capture: :all_but_first
           ) do
      elapsed =
        number(days) * 86_400 + number(hours) * 3_600 + number(minutes) * 60 + number(seconds)

      {:ok, %{uid: uid, elapsed_s: elapsed, command: command}}
    else
      _ -> :error
    end
  end

  def parse_ps(_output), do: :error

  defp number(""), do: 0
  defp number(digits), do: String.to_integer(digits)

  # The C locale keeps kill's message in English, so "No such process" can be
  # read; a translated or other message is :unknown, never :gone.
  defp liveness(pid, timeout_ms),
    do:
      liveness_of(
        Command.run("/usr/bin/env", ["LC_ALL=C", "/bin/kill", "-0", Integer.to_string(pid)],
          timeout_ms: timeout_ms
        )
      )

  @doc false
  # `kill -0`'s answer: 0 is a live process; a non-zero status whose message
  # says "No such process" (ESRCH) is a confirmed absence. Anything else, a
  # permission failure (EPERM), another non-zero answer, a command error or a
  # timeout, proves nothing and is :unknown.
  @spec liveness_of(term()) :: :alive | :gone | :unknown
  def liveness_of({_output, 0}), do: :alive

  def liveness_of({output, status})
      when is_binary(output) and is_integer(status) and status != 0 do
    if String.contains?(output, "No such process"), do: :gone, else: :unknown
  end

  def liveness_of(_other), do: :unknown

  @spec logs(1..5_000, keyword()) :: 0 | 1
  def logs(lines, overrides \\ []) when is_integer(lines) and lines in 1..5_000 do
    with {:ok, d} <- located(overrides) do
      path = log_path(d)

      case tail(path, lines, 0) do
        {:ok, rows} ->
          Enum.each(rows, d.say)
          0

        :absent ->
          d.say.("No serve log yet (#{path}).")
          0

        :error ->
          fail(d, "ncode serve could not read its log #{path}.")
      end
    end
  end

  defp say_log_tail(d, path, floor) do
    case tail(path, @log_lines, floor) do
      {:ok, [_ | _] = rows} ->
        Enum.each(rows, d.say)
        true

      _nothing ->
        false
    end
  end

  # The last `lines` lines of at most the file's last 4 MiB, never before
  # byte `floor`, read from the handle that was opened (its own fstat), blank
  # lines kept. A window that starts inside the file drops its first,
  # partial line. Every row is valid UTF-8 (invalid bytes become U+FFFD), so
  # a unicode device never refuses it (X1).
  defp tail(path, lines, floor) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> read_tail(path, lines, floor)
      {:error, :enoent} -> :absent
      _link_or_other -> :error
    end
  end

  defp read_tail(path, lines, floor) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, io} ->
        try do
          with {:ok, info} <- :file.read_file_info(io, time: :posix),
               %File.Stat{type: :regular, size: size} <- File.Stat.from_record(info) do
            from = max(size - @window, floor)

            if from >= size do
              {:ok, []}
            else
              case :file.pread(io, from, size - from) do
                {:ok, bytes} ->
                  {:ok,
                   bytes
                   |> whole_lines(from > floor)
                   |> last_lines(lines)
                   |> Enum.map(&String.replace_invalid/1)}

                _eof_or_error ->
                  :error
              end
            end
          else
            _ -> :error
          end
        after
          :file.close(io)
        end

      {:error, :enoent} ->
        :absent

      {:error, _reason} ->
        :error
    end
  end

  defp whole_lines(bytes, false), do: bytes

  defp whole_lines(bytes, true) do
    case :binary.split(bytes, "\n") do
      [_partial, rest] -> rest
      [_no_newline] -> ""
    end
  end

  defp last_lines("", _lines), do: []

  defp last_lines(bytes, lines) do
    rows = String.split(bytes, "\n")
    rows = if List.last(rows) == "", do: Enum.drop(rows, -1), else: rows
    Enum.take(rows, -lines)
  end

  # -- bounded reads -----------------------------------------------------------------

  defp previous_unit(unit) do
    case read_bounded(unit, @unit_bytes) do
      :absent -> :none
      {:ok, text} -> if Plan.own_unit?(text), do: {:own, text}, else: {:unowned, text}
      :unsafe -> {:unowned, nil}
    end
  end

  # A regular file (never a link) of at most `limit` bytes, read from the
  # handle opened after the same file was checked. `:absent` only when
  # nothing is there.
  defp read_bounded(path, limit) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular} = before} -> read_opened(path, before, limit)
      {:error, :enoent} -> :absent
      _link_or_other -> :unsafe
    end
  end

  defp read_opened(path, before, limit) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, io} ->
        try do
          with {:ok, info} <- :file.read_file_info(io, time: :posix),
               %File.Stat{type: :regular} = opened <- File.Stat.from_record(info),
               true <-
                 opened.inode == before.inode and opened.major_device == before.major_device and
                   opened.minor_device == before.minor_device,
               # The opened file's own size first; the limit + 1 read below
               # still catches a file that grew after this stat.
               true <- opened.size <= limit,
               {:ok, bytes} when byte_size(bytes) <= limit <- :file.read(io, limit + 1) do
            {:ok, bytes}
          else
            :eof -> {:ok, ""}
            _ -> :unsafe
          end
        after
          :file.close(io)
        end

      {:error, :enoent} ->
        :absent

      {:error, _reason} ->
        :unsafe
    end
  end

  defp read_record(d) do
    case read_bounded(record_path(d), @record_bytes) do
      :absent ->
        :absent

      {:ok, bytes} ->
        case JsonLimits.decode(bytes, max_bytes: @record_bytes, max_depth: 1, max_entries: 32) do
          {:ok, %{} = record} -> if valid_record?(record), do: {:ok, record}, else: :invalid
          _not_a_record -> :invalid
        end

      :unsafe ->
        :invalid
    end
  end

  # An absent key is allowed; a present one must have its type, so an
  # explicit JSON null is invalid.
  defp valid_record?(record) do
    record["method"] in ["systemd", "nohup"] and
      Enum.all?(["cron", "linger"], fn key ->
        not Map.has_key?(record, key) or is_boolean(record[key])
      end) and
      Enum.all?(["bin", "installed_at"], fn key ->
        not Map.has_key?(record, key) or is_binary(record[key])
      end)
  end

  defp write_record(d, fields) do
    record =
      Map.merge(fields, %{
        "bin" => d.bin,
        "installed_at" =>
          DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      })

    d.write.(record_path(d), Jason.encode!(record), 0o600)
  end

  # -- helpers ---------------------------------------------------------------------

  defp busy_words({:running, running}),
    do:
      "ncode serve is already running (pid #{running.pid}); stop it with ncode serve stop first."

  defp busy_words({:unreachable, probe}),
    do:
      "ncode serve (pid #{shown(Map.get(probe, :pid))}) does not answer; run ncode serve stop, then try again."

  defp busy_words({:incompatible, probe}),
    do:
      "ncode serve version #{shown(Map.get(probe, :version))} (pid #{shown(Map.get(probe, :pid))}) speaks another protocol; stop it with the ncode that started it, then try again."

  defp busy_words(:unknown),
    do: "ncode serve could not locate its runtime folder; check HOME."

  # r3-contracts §4: a nil pid or version of another serve is "unknown".
  defp shown(nil), do: "unknown"
  defp shown(value), do: to_string(value)

  # The default dial (task-7-addendum R3-7.3's bare_connect/1): a bare
  # connect, closed at once.
  defp bare_connect(socket) do
    case :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], 1_000) do
      {:ok, connection} ->
        :gen_tcp.close(connection)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    ArgumentError -> {:error, :badarg}
  end

  defp located(overrides) do
    d = deps(overrides)

    if usable_home?(d.home) and is_binary(d.state_dir) and d.state_dir != "",
      do: {:ok, d},
      else: fail(d, "ncode serve needs HOME to find its files.")
  end

  defp usable_home?(home), do: is_binary(home) and home != ""

  defp log_path(d), do: Path.join(d.state_dir, "serve.log")
  defp record_path(d), do: Path.join(d.state_dir, @record)
  defp unit_path(d), do: Path.join([d.home, ".config", "systemd", "user", @unit])

  defp stop_seconds, do: div(Serve.close_deadline_ms(), 1_000) + 5
  defp stop_timeout_ms, do: Serve.close_deadline_ms() + 5_000
  # A stop's whole budget: systemctl stop's own timeout, which outlasts
  # TimeoutStopSec by 5 s, so a confirmed exit can still be checked.
  defp stop_wait_ms, do: stop_timeout_ms() + 5_000

  defp fail(d, sentence) do
    d.say.("ncode: " <> sentence)
    1
  end

  defp fail(d, message, action) do
    d.say.("ncode: " <> message)
    d.say.("  " <> action)
    1
  end

  defp private_dir(dir) do
    with :ok <- File.mkdir_p(dir), :ok <- File.chmod(dir, 0o700), do: :ok
  end

  defp uid do
    case Command.run("/usr/bin/id", ["-u"], timeout_ms: 5_000) do
      {out, 0} ->
        case Integer.parse(String.trim(out)) do
          {uid, ""} when uid >= 0 -> {:ok, uid}
          _ -> :error
        end

      _ ->
        :error
    end
  end
end
