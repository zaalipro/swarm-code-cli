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

  Installer transaction (pass 89a, Gate C installer lane: T14-F1/F2/F4/F12,
  T15-F1/F5, C17, D22/F39, D24, the linger sweep): before it changes
  anything, install reads what is there (the unit's bytes, its enablement,
  linger from `loginctl show-user <uid> -p Linger`, the install record's
  bytes; a record it cannot read as a file, a link, not a regular file,
  past 4 KiB or unreadable, refuses the install before any change, saying
  which). Each change is checked against that just before it is made: a
  unit that was absent is published without replacing anything, a unit
  that was ours is replaced only while it still has the bytes read, the
  rollback puts the previous unit back only over the bytes this attempt
  wrote (and removes a new unit only while it is still those bytes), a
  crontab is replaced only while `crontab -l` still lists what was merged,
  and the install record is published without replacing anything when it
  was absent, else written only while it still has the bytes read (another
  record there now is left as it is and said; under systemd the attempt
  is then taken back out).
  A rollback after `enable --now` (which it undoes with `disable --now`)
  enables the previous unit again only once its file is back and
  `daemon-reload` worked, else leaves it disabled; before it, an earlier
  enabled unit whose file is back stays enabled as it was, and one whose
  file is not back is disabled (`systemctl --user disable`). The words say
  which, and a disable that failed. Linger is turned off only when this
  attempt turned it on. Under systemd the record is committed before the earlier
  @reboot line is removed, so a record that cannot be written leaves the
  previous boot method and record as they were; a record whose publication
  happened (only its fsync failed) counts as written. Switching from
  systemd to nohup, the record that said systemd goes with ncode's unit
  (only while it still has the bytes read) once that unit is removed, or
  disabled where it could not be removed, so a cancellation or a failed
  record after the unit is gone never leaves `status` naming a service that
  is not there; a unit left there is said with what the disable did and what
  `status` shows. A signal (SIGTERM,
  SIGHUP) is taken only between forward steps: before the record it takes
  the attempt back out, the commit (record, then the earlier line) and
  every rollback run to their end, and the exit code is the signal's. The
  control traps (`Serve.trap_control/1`) carry a section hold that the
  commit and each rollback hold while they run (`Signals.begin_hold/1`), so
  a first signal during one of their steps (a `disable --now` alone can
  outlast `Signals.deadline_ms/0`) starts no deadline, one met at a step's
  start holds an earlier one (`Signals.hold_deadline/1`), and the deadline
  starts afresh when they end (`Signals.end_hold/2`). A background start is ready
  only when the pid that answers is the one it launched. None of this is
  run on Linux here: systemd, logind and cron behaviour are injected fakes
  (CQ-14.3), not verified until a Linux run the owner authorises.

  A background start runs the release beside the launcher
  (`bin/swarm_code_cli eval … serve --foreground`), not the launcher again:
  the environment this VM got from its launcher is the serve's (D23). It
  reads its launch pid (`echo "$!"`; `setsid` forks only
  when it is a process-group leader, which a background job of `sh -c` is
  not), so a serve that ends before it is ready fails at once and shows what
  this launch wrote (serve.log first, else serve.out). A launch that reports
  no pid fails. Every wait has one absolute deadline, checked before each
  probe, query and sleep and after each answer: nothing starts at it, an
  answer that comes back at or after it is not taken, and each readiness
  probe gets only the time that is left (its greeting and its dial).

  `stop` asks systemd only when systemd's `MainPID` is the serve's pid, else
  it sends SIGTERM to that pid, with only what is left of the stop's one
  deadline (at most 5 s). Either way only a pid `ps` confirmed (this uid,
  this installation's `serve --foreground` command line, started no later
  than its manifest says): a live hello proves the socket's serve, not the
  manifest's pid (updates lane round 10), so a serve that greets is
  confirmed too, and the lease's owner record, when it names a process,
  must name that pid. A serve of another protocol is never signalled, and
  process 1 is never asked about, checked or signalled, even when it
  greets. Only a confirmed
  absence of the pid ("No such process"), within
  `Serve.stop_window_ms/0` + 10 s, is a stop. What the probe calls stopped is settled first (`settle/1`): a serve
  holding the data lease or recording its storage (`ServeLifecycle`)
  without a manifest (or with one that agrees), systemd between states, a
  stale manifest (named, never moved or removed by a control: the serve's
  own start removes it under the lease) or something undecided (exit 1, no
  signal). A serve is recognised by its release arguments (`serve_kind/1`),
  never by the end of a `-p` prompt; a holder ncode cannot place is
  undecided. A stop through systemd (a unit between states, or the serve as
  its MainPID once its pid went) is a stop only on systemd's own answer and
  once the rest is settled again, within the stop's one deadline (each
  check of that settle gets at most what is left, and none starts after it).

  Every system command goes through `Command.run/3`, bounded in time and
  bytes; every dependency is injectable for the tests. On macOS install is
  refused: `ncode serve` there stays in the foreground. Every failure is
  exit 1 with a sentence on stderr (the `warn` dependency, T14-F10/A5), with
  the lines of a failed start's log; status, logs and what succeeded go to
  stdout (`say`). `update_preflight/1` refuses with status 3.
  """
  @compile {:no_warn_undefined,
            [
              SwarmCode.Daemon.Files.AtomicReplace,
              SwarmCode.Daemon.Platform.Paths,
              SwarmCode.Daemon.Serve.Manifest,
              SwarmCode.Daemon.Service
            ]}
  alias SwarmCode.Protocol.JsonLimits
  alias SwarmCodeCLI.Release.{Attach, Serve, ServeLifecycle, Signals, Words}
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
  # The lease's owner record (`CrossAppLease`; `PersistedSession` reads it with the same bound).
  @lease_bytes 32_768
  # Command.run/3's default output limit: a table written can be listed again.
  @crontab_bytes 65_536
  # The pid range the manifest accepts, without 1 (init is never the serve).
  @pids 2..2_147_483_647
  # One check of a wait (a MainPID or unit-state query, kill -0): at most
  # this long, and never past the wait's deadline.
  @check_ms 5_000
  # The way out of a stale manifest (updates lane round 3, B5): a control
  # never moves or removes one; the serve's own start does, under the lease
  # (`Stack.clear_stale/1`).
  @stale_action "Start ncode serve once (it removes that file when it starts) and stop it with ncode serve stop, then run ncode update again."
  # Round 8 (C14/D26): the user's own check that no serve uses the folder,
  # before a record's way out that does not depend on its pid.
  @no_serve_listed "ps -A -o pid=,command= lists no ncode serve"
  # D23 (installer lane, round 2): the launcher (`$0`, this ncode's
  # `bin/ncode`) already ran once for this VM: it loaded the provider file
  # (shell exports over the file, NCODE_X over SWARM_X) and set the serve's
  # environment, which this VM and the shell below inherit as they are. So
  # the background serve starts the release beside it (`bin/swarm_code_cli`,
  # with the arguments the launcher's own `exec` gives a `serve --foreground`,
  # which `serve_kind/1` recognises), never the launcher again: a second
  # launch would load the file again and copy each NCODE_X over SWARM_X
  # again, so a name the file gave the first launch could beat one the shell
  # exported, and the NCODE_EFFORT the release reads itself could differ
  # from the one the shell's clients send (`:effort_conflict`). What the
  # script prints must stay the launch pid alone.
  @background ~S"""
  if command -v setsid >/dev/null 2>&1; then
    setsid nohup "${0%/*}/swarm_code_cli" eval 'SwarmCodeCLI.Release.main(System.argv())' serve --foreground >>"$1" 2>&1 </dev/null &
  else
    nohup "${0%/*}/swarm_code_cli" eval 'SwarmCodeCLI.Release.main(System.argv())' serve --foreground >>"$1" 2>&1 </dev/null &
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
        # `uid/1`, `identify/2` and `bare_connect/2` take a check's limit
        # (`checked/2`); tests may inject them without one (`uid_of/2`).
        uid: &uid/1,
        liveness: &liveness/2,
        identify: &identify/2,
        root: List.to_string(:code.root_dir()),
        paths: &Attach.paths/0,
        dial: &bare_connect/2,
        write: fn path, text, mode ->
          SwarmCode.Daemon.Files.AtomicReplace.write(path, text, mode: mode)
        end,
        # Publishes only where nothing is (a hard link, `replace: false`):
        # a unit that was absent when install looked is never written over.
        create: fn path, text, mode ->
          SwarmCode.Daemon.Files.AtomicReplace.write(path, text, mode: mode, replace: false)
        end,
        stage: fn path, text ->
          SwarmCode.Daemon.Files.AtomicReplace.write(path, text, mode: 0o600, replace: false)
        end,
        crontab_name: fn ->
          ".crontab." <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
        end,
        mkdir: &private_dir/1,
        now_ms: fn -> System.monotonic_time(:millisecond) end,
        # The wall clock in seconds, read before and after each ps sample
        # (`sampled/2`); `now_ms` stays the budgets' monotonic clock.
        wall: fn -> System.os_time(:second) end,
        wait: fn ms ->
          receive do
            {:shutdown_signal, signal} -> throw({:shutdown_signal, signal})
          after
            ms -> :ok
          end
        end,
        # stdout: status, logs and what succeeded; stderr: every failure
        # sentence and its action (T14-F10/A5), as serve.ex's usage does.
        say: &IO.puts/1,
        warn: &IO.puts(:stderr, &1),
        # Installer lane round 3 (B3): the control traps' section hold
        # (`Serve.trap_control/1`), held while install's commit or a
        # rollback runs, and the watchdog's name (nil: `Signals`' own).
        signal_hold: nil,
        watchdog: nil
      }
      |> Map.merge(given)
      |> Map.put_new_lazy(:state_dir, fn ->
        if usable_home?(home), do: Serve.state_dir(home)
      end)
      # Given this uid (from a bounded `id -u`, `manifest_of/2`), never
      # `Manifest.read/1`, whose own uid lookup has no time limit.
      |> Map.put_new(:read_manifest, fn path, uid ->
        SwarmCode.Daemon.Serve.Manifest.read(path, uid: uid)
      end)

    # The data lease's owner record, where the serve's own boot keeps it
    # (`BootConfig.canonical/3`: production paths, `env: %{}`), and the
    # serve's storage records in its state folder (`ServeLifecycle`).
    d = Map.put_new_lazy(d, :owner_record, fn -> owner_record(d.platform, home) end)
    d = Map.put_new_lazy(d, :lease, fn -> fn -> read_lease(d.owner_record) end end)
    d = Map.put_new_lazy(d, :lifecycle, fn -> fn -> ServeLifecycle.markers(d.state_dir) end end)
    d = Map.put_new_lazy(d, :signal, fn -> signal_with(d.run) end)

    # The default probes resolve the runtime folder through `d.paths`, so an
    # injected resolver is the one every probe uses. An injected `probe`
    # without a `ready_probe` also answers the readiness waits.
    d
    |> Map.put_new_lazy(:probe, fn ->
      fn -> probe_with(d.paths, read_manifest: probe_reader(d, fn -> @check_ms end)) end
    end)
    |> Map.put_new_lazy(:ready_probe, fn ->
      case given do
        %{probe: probe} -> fn _budget_ms -> probe.() end
        _defaults -> fn budget_ms -> probe_with(d.paths, within_budget(d, budget_ms)) end
      end
    end)
  end

  # `Attach.live/2`'s manifest read for these default probes (round 7): with
  # the uid from a bounded `id -u` (`uid_of/2`, at most `limit.()`), as in
  # the settle (`manifest_of/2`), never `Manifest.read/1`'s own unbounded
  # lookup. No uid reads no manifest (the probe then says stopped, and the
  # settle that follows finds the file it could not read: undecided).
  # `limit.()` is what is left: nothing is read once the uid came back with
  # none left, and a read that came back with none left is not taken
  # (round 8, R3-14.9); with the probe's own limit (`@check_ms`) there is
  # always some.
  defp probe_reader(d, limit) do
    fn manifest ->
      case limit.() do
        ms when ms > 0 ->
          answer = read_within(d, manifest, ms, limit)
          if limit.() > 0, do: answer, else: {:error, :expired}

        _spent ->
          {:error, :expired}
      end
    end
  end

  defp read_within(%{read_manifest: read} = d, manifest, ms, limit) when is_function(read, 2) do
    case uid_of(d, ms) do
      {:ok, uid} -> if limit.() > 0, do: read.(manifest, uid), else: {:error, :expired}
      _no_uid -> {:error, :identity_unavailable}
    end
  end

  defp read_within(%{read_manifest: read}, manifest, _ms, _limit), do: read.(manifest)

  @doc """
  The serve on this machine, from `Attach.live/2`: `{:running, probe}` (it
  greeted), `{:unreachable, probe}` (a manifest of this protocol body
  version whose serve did not greet), `{:incompatible, probe}` (another body
  version; its version and pid may be nil), `:stopped`, or `:unknown` when
  the runtime folder cannot be resolved.

  With no overrides (a foreground serve's second-start check,
  `Serve.foreground/1`) it is the controls' own default probe (`deps/1`):
  the manifest is read with the uid a bounded `id -u` gave, never
  `Manifest.read/1`'s own lookup, which has no time limit (updates lane
  round 8, R3-14.9). `overrides` (tests) are `deps/1`'s.
  """
  @spec probe(keyword()) ::
          {:running, Attach.probe()}
          | {:unreachable, Attach.probe()}
          | {:incompatible, Attach.probe() | Attach.foreign_probe()}
          | :stopped
          | :unknown
  def probe(overrides \\ []), do: deps(overrides).probe.()

  @doc false
  # The socket is shared by every copy for this account. Capture the physical
  # installation at boot: the same pathname can later hold a different tree.
  def installation(root \\ :code.root_dir()) do
    with {:ok, %{type: :directory} = runtime} <- File.stat(root),
         path when is_list(path) <- :code.which(__MODULE__),
         {:ok, %{type: :regular} = beam} <- File.stat(path) do
      ids = for s <- [runtime, beam], do: {s.major_device, s.minor_device, s.inode}
      :crypto.hash(:sha256, :erlang.term_to_binary(ids)) |> Base.encode16(case: :lower)
    else
      _ -> nil
    end
  end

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

  # A readiness probe inside what is left of its wait, one deadline on the
  # controls' clock (`now_ms`) for all of it: its manifest read's uid lookup
  # at most 1 s or what is left, and no read, or no read taken, once nothing
  # is (`probe_reader/2`); `live/2`'s greeting its usual 2 s or what the read
  # left, asked right before it (round 8: `timeout:` as a function, so the
  # read's time is never granted again to the greeting); its fallback dial
  # its usual 1 s or what the greeting left (task-7-addendum R3-7.3).
  defp within_budget(d, budget_ms) do
    deadline = d.now_ms.() + budget_ms
    left = fn -> deadline - d.now_ms.() end

    # Attach closes the handle this dial answers (`connect_local/2`).
    dial = fn socket ->
      case left.() do
        left when left > 0 -> connect_local(socket, min(left, 1_000))
        _spent -> {:error, :timeout}
      end
    end

    [
      timeout: fn -> max(min(left.(), 2_000), 0) end,
      dial: dial,
      read_manifest: probe_reader(d, fn -> min(left.(), 1_000) end)
    ]
  end

  # -- update preflight ----------------------------------------------------------

  @doc """
  r3-contracts §1 Q19: whether `ncode update` may go on. `:clear` only on a
  confirmed absence (`settle/1`): the probe says stopped, there is no
  manifest (`lstat` answers `:enoent`), a dial of the socket finds nobody
  there (`{:error, :enoent}` or `{:error, :econnrefused}`), no live serve
  holds the data lease or records its storage (pass 89a C15: it holds the
  lease before it publishes its manifest and after it withdraws it; its
  storage record also covers the moments the lease has no owner record), no
  holder ncode cannot place, and, on Linux with ncode's own unit, systemctl
  answers that it is not starting or stopping one (a unit file it cannot
  read, or no systemctl to ask, is not absence). Every other answer is
  `{:refuse, failure}` with status 3: a stale manifest says that a serve's
  start removes it (C14, B5). Runs only bounded commands (`kill -0`, `ps`,
  one `systemctl show`) and never takes the lease. `failure` is the
  `Words.failure/4` map (CQ-14.5).
  """
  @spec update_preflight(keyword()) :: :clear | {:refuse, map()}
  def update_preflight(overrides \\ []) do
    d = deps(overrides)

    case d.probe.() do
      :stopped ->
        case settle(d) do
          :absent -> :clear
          other -> {:refuse, update_refusal(other)}
        end

      {:running, probe} ->
        {:refuse, update_refusal({:running, probe})}

      # round 11 (C14/D26): a socket this user may not connect to is
      # undecided whatever the manifest says (status gives its way out)
      {state, probe} when state in [:unreachable, :incompatible] ->
        if denied?(d, probe),
          do: {:refuse, update_refusal({:indeterminate, {:socket_denied, probe.socket}})},
          else: {:refuse, update_refusal({state, probe})}

      _unknown ->
        {:refuse, update_refusal({:indeterminate, :paths})}
    end
  end

  # -- what "stopped" hides (pass 89a C14, C15, T14-F3, T14-F8) --------------------

  # `Attach.live/2` answers `:none` for no manifest, for one it cannot read
  # and for a stale one beside a socket nobody accepts on; and a serve holds
  # the data lease while it opens its storage (backup, migrations, boot
  # recovery) before it publishes its manifest, and during its close after
  # it withdrew it. What the probe called stopped is one of:
  #
  #   * `:absent`: no manifest, nobody on the socket, no live serve holding
  #     the lease or recording its storage, and no ncode unit that systemd
  #     is starting or stopping;
  #   * `{:transitional, pid, linked?}`: a live serve of this uid holds the
  #     lease (its owner record) or has its storage open (its storage record,
  #     `ServeLifecycle`, which also covers the moments the lease has no
  #     owner record), and any manifest there agrees (`held/4`); `linked?`
  #     when it is this installation's `serve --foreground` and started no
  #     later than that record (only then is it ever signalled), or
  #     `{:not_serve, marker}` for a storage record whose process ps shows
  #     is not a serve (round 9: never signalled; its words add the record's
  #     way out);
  #   * `{:unit, state}`: systemd is starting, restarting or stopping
  #     ncode's own unit (Linux), with nobody on the socket, no holder it
  #     cannot tell and no manifest it cannot reconcile;
  #   * `{:stale, manifest}`: a manifest of this protocol whose serve is gone
  #     (its pid ended, or now belongs to a process that started after the
  #     manifest's `started_at`), with nobody on the socket and no serve
  #     holding the lease; a control never moves or removes it (updates lane
  #     round 3, B5): the serve's own start does, under the lease;
  #   * `{:indeterminate, why}`: anything else.
  #
  # Every piece of evidence is weighed before one of them is acted on: a
  # socket that answers or cannot be ruled out, a holder it cannot tell, or
  # a manifest it cannot reconcile outweighs a unit systemd is starting.
  #
  # Never takes the lease: a probe holding it would make a starting serve
  # fail with exit 3 (`data_lease_held`), a failed start that systemd only
  # retries until the unit's start limit (`Plan.unit_text/2`).
  defp settle(d), do: d |> settle_seen() |> elem(1)

  # `settle/1` with where its answer came from: `:held` when a process holds
  # the lease or records its storage (or that could not be told), `:free`
  # when no such process was found and the rest decided it.
  defp settle_seen(d) do
    case d.paths.() do
      {:ok, %{socket: socket, manifest: manifest}} ->
        case occupant(d) do
          {:serve, pid, linked?} -> {:held, held(d, manifest, pid, linked?)}
          # round 9: never linked, so never signalled; its words add the record's way out
          {:not_serve, pid, marker} -> {:held, held(d, manifest, pid, {:not_serve, marker})}
          {:undecided, why} -> {:held, {:indeterminate, why}}
          _none_or_other -> {:free, settle_rest(d, socket, manifest)}
        end

      _no_paths ->
        {:held, {:indeterminate, :paths}}
    end
  end

  # pass 89a gate C (integrated): install and start act on what the probe
  # called stopped only once it is settled. Install goes on only when no serve
  # runs (`:absent`, or a stale manifest, which the serve's own start removes
  # under the lease): a serve that is starting or stopping, a unit systemd is
  # between states, or anything undecided would have its unit enabled again,
  # waited for and, on a timeout, disabled with `disable --now`, which stops
  # it and its clients' runs. Start goes on in those two cases too, and for a
  # manifest whose words send the user to start ncode serve once (one naming
  # process 1, or a pid that may still run, with nobody holding the lease or
  # recording its storage, nobody on the socket and the unit idle): the
  # serve's own start, under the lease, removes it. Everything else is
  # refused before any write, linger, crontab, systemctl change or launch.
  defp clear_to(d, command) do
    case settle_seen(d) do
      {_seen, :absent} ->
        :clear

      {_seen, {:stale, _manifest}} ->
        :clear

      {:free, {:indeterminate, {kind, _, _} = why}} when command == :start and kind == :alive ->
        unit_idle(d, why)

      {:free, {:indeterminate, {:init_manifest, _} = why}} when command == :start ->
        unit_idle(d, why)

      {_seen, settled} ->
        {:unsettled, settled}
    end
  end

  # The unit's state was asked before the manifest's, and an undecided
  # manifest outweighs it (`settle_rest/3`): asked again here.
  defp unit_idle(d, why) do
    case unit_state(d) do
      :idle -> :clear
      {:busy, state} -> {:unsettled, {:unit, state}}
      {:unknown, _unit} -> {:unsettled, {:indeterminate, why}}
    end
  end

  # What install and start say of what `clear_to/2` would not clear; nothing
  # has changed when they say it.
  defp unsettled(d, {:transitional, pid, {:not_serve, marker}}, _command),
    do: fail(d, "ncode serve (pid #{pid}) is starting or stopping.", storage_way_out(pid, marker))

  defp unsettled(d, {:transitional, pid, _linked?}, command),
    do: fail(d, "ncode serve (pid #{pid}) is starting or stopping.", unsettled_action(command))

  defp unsettled(d, {:unit, state}, command),
    do:
      fail(
        d,
        "ncode serve is starting or stopping under systemd (#{state}).",
        unsettled_action(command)
      )

  defp unsettled(d, {:indeterminate, why}, _command) do
    {message, action} = indeterminate_words(why)
    fail(d, message, action)
  end

  defp unsettled_action(:install),
    do:
      "Wait a moment and run ncode serve status; stop the serve with ncode serve stop, then run ncode serve install again."

  defp unsettled_action(:start), do: "Wait a moment, then run ncode serve status."

  # One check of a settle (kill -0, ps, id, the socket's dial, systemctl
  # show, the manifest's read): at most @check_ms, and inside a stop's
  # deadline (`:until`, which `after_systemd_stop/4` sets) at most what is
  # left of it. Once that has passed nothing starts, and an answer that came
  # back at or after it is not taken (round 7): the check answers
  # `:expired`, which every caller takes as undecided, never as absence
  # (pass 89a updates lane round 5, task-14-addendum R3-14.9).
  defp checked(d, ask) do
    case check_ms(d) do
      0 ->
        :expired

      ms ->
        answer = ask.(ms)
        if check_ms(d) == 0, do: :expired, else: answer
    end
  end

  defp check_ms(%{until: until} = d) when is_integer(until), do: min(left(d, until), @check_ms)
  defp check_ms(_d), do: @check_ms

  # A check's limit reaches the defaults (`uid/1`, `identify/2`,
  # `bare_connect/2`); a callback injected without one is asked as it is.
  defp uid_of(%{uid: uid}, ms) when is_function(uid, 1), do: uid.(ms)
  defp uid_of(%{uid: uid}, _ms), do: uid.()

  defp identity_of(%{identify: identify}, pid, ms) when is_function(identify, 2),
    do: identify.(pid, ms)

  defp identity_of(%{identify: identify}, pid, _ms), do: identify.(pid)

  defp dial_of(%{dial: dial}, socket, ms) when is_function(dial, 2), do: dial.(socket, ms)
  defp dial_of(%{dial: dial}, socket, _ms), do: dial.(socket)

  # One ps sample of `pid` with the wall clock read just before and just
  # after it (round 7). ps prints whole seconds (procps truncates the
  # elapsed time, macOS subtracts whole seconds) at a moment between the two
  # readings, so the process started after `earliest - 1` and before
  # `latest + 1`; a late answer widens that span and never moves it. A wall
  # clock that went back while ps ran gives no span (round 9): undecided.
  defp sampled(d, pid) do
    before = d.wall.()

    case checked(d, &identity_of(d, pid, &1)) do
      {:ok, %{elapsed_s: elapsed} = seen} ->
        case d.wall.() do
          later when is_integer(later) and is_integer(before) and later >= before ->
            {:ok, Map.merge(seen, %{earliest: before - elapsed, latest: later - elapsed})}

          _went_back ->
            :error
        end

      other ->
        other
    end
  end

  # Started after the record (written in second `at`) beyond doubt: a pid
  # some later process took.
  defp later?(%{earliest: earliest}, at), do: earliest > at + 1
  # Started no later than the record beyond doubt: only then is it signalled.
  defp no_later?(%{latest: latest}, at), do: latest < at

  # The manifest, read with this process's uid from a bounded `id -u`
  # (never from a file; `Manifest.read/2` still checks the folder's and the
  # file's owner against it), as a check of its own: nothing is read once a
  # stop's deadline passed and an answer after it is not taken (R3-14.9).
  defp manifest_of(%{read_manifest: read} = d, manifest) when is_function(read, 2) do
    case checked(d, &uid_of(d, &1)) do
      {:ok, uid} -> checked(d, fn _ms -> read.(manifest, uid) end)
      expired_or_error -> expired_or_error
    end
  end

  defp manifest_of(%{read_manifest: read} = d, manifest),
    do: checked(d, fn _ms -> read.(manifest) end)

  defp settle_rest(d, socket, manifest) do
    case listener(checked(d, &dial_of(d, socket, &1))) do
      :listening ->
        {:indeterminate, {:listening, socket}}

      :unknown ->
        {:indeterminate, {:socket_unknown, socket}}

      # round 10 (C14/D26): a refusal that waiting never changes
      :denied ->
        {:indeterminate, {:socket_denied, socket}}

      # round 12 (C14/D26): a path no serve can listen on, which waiting
      # never changes either; its words say what to repair
      {:path, reason} ->
        {:indeterminate, {:socket_path, socket, path_problem(socket, reason)}}

      :absent ->
        # B3: the manifest is reconciled before a busy unit is ever acted on;
        # a unit it could not ask about is undecided whatever the manifest
        # says, so the manifest is not read then (round 7).
        case unit_state(d) do
          {:unknown, why} ->
            {:indeterminate, why}

          unit ->
            case {unit, manifest_state(d, manifest)} do
              {_unit, {:indeterminate, _why} = undecided} -> undecided
              {{:busy, state}, _absent_or_stale} -> {:unit, state}
              {:idle, settled} -> settled
            end
        end
    end
  end

  # pass 89a updates lane: a serve holds the lease without a manifest of its
  # own while it starts or stops (it publishes after its listener and
  # withdraws before closing it). A manifest that is there must agree before
  # the holder is ever signalled: one of another body version is that
  # version's serve (R1: never signalled), one of this version naming
  # another pid that may still run contradicts the lease, and one it cannot
  # read proves nothing. One naming the holder, or whose writer is gone (what
  # a starting serve clears), agrees.
  #
  # Round 10 (C14/D26): a storage record whose process is not a serve is
  # never signalled, so a manifest that does not agree with it changes no
  # stop; it only must not hide the record's way out. Its words then give
  # that way out and then what the manifest alone would need
  # (`{:not_serve_manifest, pid, marker, why}`, `why` being the key
  # `manifest_state/2` would answer once the record was removed).
  defp held(d, manifest, pid, {:not_serve, marker} = linked?) do
    case held_manifest(d, manifest, pid, linked?) do
      {:indeterminate, why} ->
        {:indeterminate, {:not_serve_manifest, pid, marker, alone(why)}}

      transitional ->
        transitional
    end
  end

  defp held(d, manifest, pid, linked?), do: held_manifest(d, manifest, pid, linked?)

  defp alone({:held_init, _pid, manifest}), do: {:init_manifest, manifest}
  defp alone({:foreign_holder, manifest, version, _pid}), do: {:foreign, manifest, version}
  defp alone({:held_manifest, _pid, manifest}), do: {:manifest, manifest}
  defp alone(why), do: why

  defp held_manifest(d, manifest, pid, linked?) do
    case File.lstat(manifest) do
      {:error, :enoent} ->
        {:transitional, pid, linked?}

      {:ok, %File.Stat{}} ->
        case manifest_of(d, manifest) do
          {:error, :absent} ->
            {:transitional, pid, linked?}

          {:ok, %{pid: ^pid}} ->
            {:transitional, pid, linked?}

          # round 7: process 1 is never checked, and never named to be ended.
          {:ok, %{pid: 1}} ->
            {:indeterminate, {:held_init, pid, manifest}}

          {:ok, %{pid: other} = found} ->
            if writer_gone?(d, other, Map.get(found, :started_at)),
              do: {:transitional, pid, linked?},
              else: {:indeterminate, {:alive, other, manifest}}

          {:error, {:other_version, other}} ->
            {:indeterminate, {:foreign_holder, manifest, Map.get(other, :version), pid}}

          _unreadable ->
            {:indeterminate, {:held_manifest, pid, manifest}}
        end

      _cannot_tell ->
        {:indeterminate, {:held_manifest, pid, manifest}}
    end
  end

  # B31: only a definite answer is absence; a timeout or a local error is not.
  # Round 12 (C14/D26): a path the system cannot address (`:badarg` from the
  # dial, `:enametoolong`) or one with a file where a folder must be
  # (`:enotdir`) is `{:path, reason}`: still undecided, never absence, but
  # permanent, so its words say what to repair instead of "again".
  defp listener({:error, reason}) when reason in [:enoent, :econnrefused], do: :absent
  defp listener({:error, reason}) when reason in [:eacces, :eperm], do: :denied

  defp listener({:error, reason}) when reason in [:badarg, :enametoolong, :enotdir],
    do: {:path, reason}

  defp listener(:ok), do: :listening

  defp listener({:ok, handle}) do
    _ = :gen_tcp.close(handle)
    :listening
  end

  defp listener(_other), do: :unknown

  # Round 12: what makes the socket path unusable, for its words. A file (or
  # anything but a folder) on the way to it is the first ancestor that is
  # not a folder (followed through links, as the dial follows them; nil when
  # it changed meanwhile); anything else the dial refused is its length.
  defp path_problem(socket, :enotdir) do
    blocker =
      socket
      |> Path.dirname()
      |> Path.split()
      |> Enum.scan(&Path.join(&2, &1))
      |> Enum.find(fn path ->
        match?({:ok, %File.Stat{type: type}} when type != :directory, File.stat(path))
      end)

    {:not_folder, blocker}
  end

  defp path_problem(socket, _too_long), do: {:too_long, byte_size(socket)}

  defp manifest_state(d, manifest) do
    case File.lstat(manifest) do
      {:error, :enoent} ->
        :absent

      {:ok, %File.Stat{}} ->
        case manifest_of(d, manifest) do
          # round 7 (C14/D26, R3-14.3): a manifest naming process 1 (a serve
          # that was a container's first process) is never resolved by
          # checking process 1; its words give the guarded way out.
          {:ok, %{pid: 1}} ->
            {:indeterminate, {:init_manifest, manifest}}

          {:ok, %{pid: pid} = found} ->
            if writer_gone?(d, pid, Map.get(found, :started_at)),
              do: {:stale, manifest},
              else: {:indeterminate, {:alive, pid, manifest}}

          {:error, :absent} ->
            :absent

          {:error, {:other_version, other}} ->
            {:indeterminate, {:foreign, manifest, Map.get(other, :version)}}

          _unreadable ->
            {:indeterminate, {:manifest, manifest}}
        end

      _cannot_tell ->
        {:indeterminate, {:manifest, manifest}}
    end
  end

  # The process that wrote a manifest is gone when its pid answers "No such
  # process", or when the pid now belongs to a process that started after the
  # manifest's `started_at` beyond doubt (`later?/2`; a serve writes its
  # manifest after it started). Anything undecided is not.
  defp writer_gone?(d, pid, started_at) when is_integer(pid) and pid in @pids do
    case checked(d, &d.liveness.(pid, &1)) do
      :gone -> true
      :alive -> started_later?(d, pid, started_at)
      _unknown -> false
    end
  end

  defp writer_gone?(_d, _pid, _started_at), do: false

  defp started_later?(d, pid, at) do
    with unix when is_integer(unix) <- unix_time(at),
         {:ok, seen} <- sampled(d, pid) do
      later?(seen, unix)
    else
      _ -> false
    end
  end

  defp unix_time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} -> DateTime.to_unix(time)
      _ -> nil
    end
  end

  defp unix_time(_at), do: nil

  # Who is using the data, weighed together: the lease's owner record
  # (`holder/1`) and the serves' storage records (`lifecycle/2`). Anything
  # undecided wins (it is never acted on), then a serve. `:none`, `:other`
  # (a live session that is not a serve), `{:serve, pid, linked?}` or
  # `{:undecided, why}` (a key of `indeterminate_words/1`).
  #
  # Round 8: an undecided holder is the answer, so nothing more is asked
  # (no scan once a late check made it undecided, R3-14.9). What kill -0 and
  # ps said of the holder's pid goes on to the storage records: when one of
  # them names the same pid and its answers disagree (alive then gone, gone
  # then alive, another uid or command line, or a start that cannot be the
  # same process's), that pid changed while it was checked, and the earlier
  # answer is never acted on (`{:changed, pid}`).
  defp occupant(d) do
    case holder(d) do
      {{:undecided, _why} = undecided, _seen} ->
        undecided

      {held, seen} ->
        case {held, lifecycle(d, seen)} do
          {_holder, {:undecided, _why} = undecided} -> undecided
          {{:serve, _pid, _linked?} = serve, _storage} -> serve
          {_holder, {:serve, _pid, _linked?} = serve} -> serve
          {_holder, {:not_serve, _pid, _marker} = not_serve} -> not_serve
          {holder, :none} -> holder
        end
    end
  end

  # Two answers for one pid within one settle describe one process only when
  # both say it lives with the same uid and command line and start spans that
  # share a moment (`sampled/2`: each start lies after `earliest - 1` and
  # before `latest + 1`, both open, so spans that only touch share none:
  # round 9), or both say it is gone (`same_as_all?/2` asks it of every
  # earlier answer; none: the pid was not asked before).
  # Round 10: `now` was sampled after `before`, and a process never gets
  # younger, so an elapsed time that went down (a clock that moved, or
  # another process) is never one process.
  defp same_process?(:gone, now), do: now == :gone
  defp same_process?({:alive, _before}, :gone), do: false

  defp same_process?({:alive, before}, {:alive, now}),
    do:
      before.uid == now.uid and before.command == now.command and
        now.elapsed_s >= before.elapsed_s and
        before.earliest <= before.latest and now.earliest <= now.latest and
        now.earliest < before.latest + 2 and before.earliest < now.latest + 2

  # Who holds the data lease, from its owner record (`read_lease/1`): `:none`
  # (no record, or its process is gone or is not the one that took it),
  # `{:serve, pid, linked?}`, `:other` (a live session ncode knows is not a
  # serve: the full-screen release, `-p`, `config`) or `{:undecided, why}`:
  # a record it cannot read, a pid it cannot check, a bare `serve` or another
  # `serve` word (`{:maybe_serve, pid}`: a Mac serve an older or
  # unnormalised launcher started), or arguments ncode cannot place (updates
  # lane round 3, B2). A serve is a process of this uid whose release
  # arguments are `serve --foreground` (`serve_kind/1`: read from the
  # release's own boundary, never the end of a `-p` prompt); `linked?` adds
  # this installation (`serve_command?/2`) and a start no later than the
  # record's `acquired_at` beyond doubt (`no_later?/2`). A pid that started
  # after it beyond doubt (`later?/2`) is reused. Each answer comes with what
  # kill -0 and ps said of the pid (`%{pid => :gone | {:alive, sample}}`,
  # for `occupant/1`). The record is read as a check of its own (round 8:
  # nothing is read once a stop's deadline passed, and a late read is not
  # taken).
  defp holder(d) do
    case checked(d, fn _ms -> d.lease.() end) do
      :none ->
        {:none, %{}}

      # updates lane round 4: process 1 is never checked or signalled
      # (`@pids`, R3-14.3), yet a Linux serve can be a container's process 1;
      # undecided, with words that never send anyone to end it.
      {:ok, %{pid: 1}} ->
        {{:undecided, {:init_lease, d.owner_record}}, %{}}

      {:ok, %{pid: pid, acquired_at: at}} when is_integer(pid) and pid in @pids ->
        holder(d, pid, at)

      :expired ->
        {{:undecided, :expired}, %{}}

      # round 9 (C14/D26): no owner can publish its record over a folder.
      :folder ->
        {{:undecided, {:owner_record_folder, d.owner_record}}, %{}}

      _unreadable ->
        {{:undecided, {:owner_record, d.owner_record}}, %{}}
    end
  end

  defp holder(d, pid, at) do
    case checked(d, &d.liveness.(pid, &1)) do
      :gone -> {:none, %{pid => :gone}}
      :alive -> identify_holder(d, pid, at)
      _unknown -> {{:undecided, {:lease, pid}}, %{}}
    end
  end

  defp identify_holder(d, pid, at) do
    with {:ok, uid} <- checked(d, &uid_of(d, &1)),
         {:ok, %{uid: owner, command: command} = seen} <- sampled(d, pid) do
      acquired = unix_time(at)
      kind = serve_kind(command)

      held =
        cond do
          # Another uid's process cannot hold a lease in this uid's private folder.
          owner != uid ->
            :none

          kind == :serve ->
            {:serve, pid,
             serve_command?(command, d.root) and is_integer(acquired) and
               no_later?(seen, acquired)}

          kind == :maybe_serve ->
            {:undecided, {:maybe_serve, pid}}

          is_integer(acquired) and later?(seen, acquired) ->
            :none

          kind == :not_serve ->
            :other

          true ->
            {:undecided, {:lease, pid}}
        end

      {held, %{pid => {:alive, seen}}}
    else
      _ -> {{:undecided, {:lease, pid}}, %{}}
    end
  end

  # The serves whose storage is open, opening or closing (`ServeLifecycle`):
  # each record names its writer's pid and was written (its mtime) after
  # that process started and before it asked for the lease. `:none` (no
  # record, or each one's process is gone, belongs to another uid or started
  # after the record was written beyond doubt), `{:serve, pid, linked?}`
  # (a process of this uid whose arguments say `serve`; `linked?` only
  # for this installation's `serve --foreground` that started no later than
  # the record beyond doubt), `{:not_serve, pid, marker}` (round 9: one ps
  # shows is not a serve, `identify_storage/4`) or
  # `{:undecided, why}` (a pid it cannot check, a record that is not a
  # regular file, a folder it cannot read, or a pid whose answers disagree
  # with what `holder/1` saw of it, `seen`). The scan is a check of its own
  # (round 8, R3-14.9).
  #
  # Round 12 (C14/D26): a pid can name more than one record (one per start,
  # `ServeLifecycle`), and with no owner record `holder/1` saw nothing of it.
  # What each record's checks saw of its pid goes on to the next record of
  # that pid, so a later answer that disagrees with any earlier one (alive,
  # then gone; this installation's serve, then a shell) is `{:changed, pid}`
  # and outweighs what the earlier record said.
  defp lifecycle(d, seen) do
    case checked(d, fn _ms -> d.lifecycle.() end) do
      {:ok, records} ->
        records
        |> Enum.map_reduce(Map.new(seen, fn {pid, answer} -> {pid, [answer]} end), fn
          {pid, written, marker}, saw ->
            {found, answer} = storage_record(d, pid, written, marker, Map.get(saw, pid, []))
            {found, if(answer, do: Map.update(saw, pid, [answer], &[answer | &1]), else: saw)}
        end)
        |> elem(0)
        |> Enum.reduce(:none, &weigh/2)

      :expired ->
        {:undecided, :expired}

      _unreadable ->
        {:undecided, {:lifecycle_dir, d.state_dir}}
    end
  end

  # Round 9: a record whose process ps shows is not a serve (`{:not_serve,
  # pid, marker}`) is refused, below any serve: a confirmed serve beside it
  # is still the one `stop` ends.
  defp weigh({:undecided, _why} = undecided, _acc), do: undecided
  defp weigh(_found, {:undecided, _why} = undecided), do: undecided
  defp weigh({:serve, _pid, true} = linked, _acc), do: linked
  defp weigh(_found, {:serve, _pid, true} = linked), do: linked
  defp weigh({:serve, _pid, false} = serve, _acc), do: serve
  defp weigh(_found, {:serve, _pid, false} = serve), do: serve
  defp weigh({:not_serve, _pid, _marker} = not_serve, _acc), do: not_serve
  defp weigh(:none, acc), do: acc

  # updates lane round 4: a record naming process 1 (a Linux serve that is a
  # container's first process) is never checked, so never taken as gone.
  #
  # Each answer comes with what kill -0 and ps said of the pid (`:gone`,
  # `{:alive, sample}`, or nil when nothing was seen), checked against every
  # earlier answer for that pid (`before`, newest first; round 12).
  defp storage_record(_d, 1, _written, marker, _before),
    do: {{:undecided, {:init_storage, marker}}, nil}

  defp storage_record(d, pid, written, marker, before) when is_integer(pid) and pid in @pids do
    case checked(d, &d.liveness.(pid, &1)) do
      :gone ->
        if same_as_all?(before, :gone),
          do: {:none, :gone},
          else: {{:undecided, {:changed, pid}}, :gone}

      :alive ->
        if :gone in before,
          do: {{:undecided, {:changed, pid}}, nil},
          else: identify_storage(d, pid, written, marker, before)

      _unknown ->
        {{:undecided, {:lifecycle, pid, marker}}, nil}
    end
  end

  defp storage_record(_d, _pid, _written, _marker, _before), do: {:none, nil}

  defp same_as_all?(before, now), do: Enum.all?(before, &same_process?(&1, now))

  # Round 9 (C14/D26): a live process of this uid that ps shows is not a
  # serve, and that cannot be shown to have started after the record, is
  # `{:not_serve, pid, marker}`. It may be the record's own writer (a serve
  # ps cannot place: one started some other way), or a process that took
  # the number in the record's own second or the next (or beside a record
  # whose time is off), which waiting never changes. Either way it stays a
  # serve starting or stopping that is never signalled (`{:transitional,
  # pid, {:not_serve, marker}}`), and its words add the record's way out.
  defp identify_storage(d, pid, written, marker, before) do
    with true <- is_integer(written),
         {:ok, uid} <- checked(d, &uid_of(d, &1)),
         {:ok, %{uid: owner, command: command} = seen} <- sampled(d, pid) do
      found =
        cond do
          not same_as_all?(before, {:alive, seen}) ->
            {:undecided, {:changed, pid}}

          owner != uid ->
            :none

          later?(seen, written) ->
            :none

          serve_kind(command) in [:serve, :maybe_serve] ->
            {:serve, pid, serve_command?(command, d.root) and no_later?(seen, written)}

          true ->
            {:not_serve, pid, marker}
        end

      {found, {:alive, seen}}
    else
      _ -> {{:undecided, {:lifecycle, pid, marker}}, nil}
    end
  end

  # systemd's view of ncode's own unit (Linux): `:idle` (no unit file, a unit
  # the user wrote, or systemd's own `inactive` or `failed`), `{:busy, state}`
  # (active, activating, which includes its auto-restart wait, deactivating
  # or reloading) or `{:unknown, why}`. Being unable to look is never
  # absence (pass 89a updates lane): a unit file it cannot read, ncode's
  # own unit with no systemctl to ask, or systemd not answering is unknown.
  defp unit_state(%{platform: :linux} = d) do
    case previous_unit(unit_path(d)) do
      :none ->
        :idle

      {:unowned, text} when is_binary(text) ->
        :idle

      {:unowned, nil} ->
        {:unknown, {:unit_file, unit_path(d)}}

      {:own, _text} ->
        case d.find.("systemctl") do
          systemctl when is_binary(systemctl) ->
            case checked(d, &active_state(d, systemctl, &1)) do
              {:ok, state} when state in ["inactive", "failed"] ->
                :idle

              {:ok, state} when state in ["active", "activating", "deactivating", "reloading"] ->
                {:busy, state}

              _other ->
                {:unknown, :unit}
            end

          _none ->
            {:unknown, {:no_systemctl, unit_path(d)}}
        end
    end
  end

  defp unit_state(_d), do: :idle

  # systemd's own word for ncode's unit, whatever its file says now.
  defp active_state(d, systemctl, timeout_ms) do
    case d.run.(
           systemctl,
           ["--user", "show", "-p", "ActiveState", "-p", "NRestarts", @unit],
           timeout_ms: timeout_ms
         ) do
      {output, 0} ->
        case unit_props(output)["ActiveState"] do
          state when is_binary(state) and state != "" -> {:ok, state}
          _none -> :error
        end

      _failed ->
        :error
    end
  end

  defp unit_props(output) when is_binary(output) do
    for line <- String.split(output, "\n"),
        [key, value] <- [String.split(line, "=", parts: 2)],
        into: %{},
        do: {key, String.trim(value)}
  end

  defp unit_props(_output), do: %{}

  # The lease's owner record's path (`CrossAppLease`), where the serve's own
  # boot keeps it; nil without a usable home.
  defp owner_record(platform, home) do
    with true <- usable_home?(home),
         {:ok, paths} <-
           SwarmCode.Daemon.Platform.Paths.resolve(
             platform: platform,
             mode: :production,
             home: home,
             env: %{}
           ) do
      paths.owner_record
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # The lease's owner record, read like the other records here: a regular
  # file (never a link) of at most 32 KiB holding a JSON object with an
  # integer `pid`. `:none` only when nothing is there.
  # A folder in its place is `:folder` (round 9): no owner can publish
  # over it, so `ncode doctor` cannot replace it either.
  defp read_lease(path) when is_binary(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        :folder

      _other ->
        case read_bounded(path, @lease_bytes) do
          :absent -> :none
          {:ok, bytes} -> lease_fields(bytes)
          :unsafe -> :error
        end
    end
  rescue
    _ -> :error
  end

  defp read_lease(_path), do: :error

  defp lease_fields(bytes) do
    case JsonLimits.decode(bytes, max_bytes: @lease_bytes, max_depth: 1, max_entries: 64) do
      {:ok, %{"pid" => pid} = record} when is_integer(pid) ->
        at = record["acquired_at"]
        {:ok, %{pid: pid, acquired_at: if(is_binary(at), do: at)}}

      _ ->
        :error
    end
  end

  # One sentence and one action for what could not be decided; never a
  # signal (r3-contracts R1).
  defp indeterminate_words(:paths),
    do: {"ncode serve could not locate its runtime folder.", "Check HOME, then try again."}

  defp indeterminate_words({:listening, socket}),
    do:
      {"something answers on #{socket}, but ncode could not read its manifest.",
       "If ps -A -o pid=,command= lists an ncode serve --foreground, end that process with kill, then try again."}

  defp indeterminate_words({:socket_unknown, socket}),
    do:
      {"ncode could not tell whether something answers on #{socket}.",
       "Run ncode serve status again in a moment."}

  # Round 12 (C14/D26): a socket path no serve can listen on. Waiting never
  # changes it, so the words say what does. The path comes from the home
  # folder (`Attach.paths/0`, as the serve's own boot resolves it).
  defp indeterminate_words({:socket_path, socket, {:too_long, bytes}}) do
    max = SwarmCode.Daemon.Service.socket_path_max_bytes()

    if bytes > max,
      do:
        {"#{socket} is #{bytes} bytes long, more than a socket path can hold (#{max}), so no ncode serve can listen there.",
         "ncode serve keeps its socket under your home folder, so it cannot run with this one: it needs a home folder whose path is at least #{bytes - max} bytes shorter. Waiting does not change this."},
      else:
        {"the system refused #{socket} as a socket path, so no ncode serve can listen there.",
         "Check that path with ls -ld #{Path.dirname(socket)}; ncode serve needs it to be a folder of yours (mode 700). Waiting does not change this."}
  end

  defp indeterminate_words({:socket_path, socket, {:not_folder, nil}}),
    do:
      {"a part of the path to #{socket} is not a folder, so no ncode serve can listen there.",
       "Check each part of that path with ls -ld and rename the one that is a file (for example by adding .moved to its name), then try again."}

  defp indeterminate_words({:socket_path, socket, {:not_folder, blocker}}),
    do:
      {"#{blocker} is not a folder, so no ncode serve can listen on #{socket}.",
       "Check it with ls -ld #{blocker}; if nothing uses it, rename it (for example to #{blocker}.moved) so ncode can make its folder there, then try again."}

  # B6: a record nothing rewrites by itself; `ncode doctor` opens the
  # storage, so it takes the record over only when the lease is free, and
  # removes its own at its close (`CrossAppLease`).
  defp indeterminate_words({:owner_record, record}),
    do:
      {"ncode could not read #{record || "the record"}, which names the process using your conversations.",
       "Run ncode doctor: when nothing is using your conversations it replaces that record and removes it when it is done (when something is, it says a session is open), then try again."}

  # B2: a lease holder whose arguments say `serve` but not `--foreground`.
  defp indeterminate_words({:maybe_serve, pid}),
    do:
      {"process #{pid}, which is using your conversations, may be an ncode serve that ncode cannot confirm.",
       "Check it with ps -p #{pid} -o command=; if it is ncode serve, end it with kill #{pid}, then try again."}

  # B1: a serve's storage record whose process ncode cannot check. Round 8
  # (C14/D26): kill -0 cannot answer for a pid another user's process took,
  # and trying again cannot change that; a start prunes only the records of
  # processes that are gone, so once the user has checked, the record is
  # removed by hand (as process 1's is).
  defp indeterminate_words({:lifecycle, pid, marker}),
    do:
      {"ncode could not tell whether process #{pid}, which said an ncode serve was starting, still runs.",
       storage_way_out(pid, marker)}

  # Round 9 (C14/D26): a folder where the owner record goes. No owner can
  # publish its record over it (`CrossAppLease` refuses to start), so
  # `ncode doctor` cannot replace it; once nothing of ncode runs, nothing
  # can be using it, and renaming it keeps whatever it holds.
  defp indeterminate_words({:owner_record_folder, record}),
    do:
      {"#{record}, where ncode records the process using your conversations, is a folder, which ncode doctor cannot replace.",
       "Once the ncode app and every ncode session and serve are closed, rename that folder (for example to instance_owner.json.moved), then try again."}

  # Round 8: one pid named by both the owner record and a storage record
  # answered differently for each (it ended, or its number was taken, while
  # it was checked); the next look sees one process.
  defp indeterminate_words({:changed, pid}),
    do:
      {"process #{pid} changed while ncode checked it: it ended, or another process took its number.",
       "Try again in a moment."}

  # Round 8: a check that came back after a stop's deadline (R3-14.9).
  defp indeterminate_words(:expired),
    do:
      {"ncode ran out of time while it checked whether ncode serve runs.",
       "Run ncode serve status again in a moment."}

  # updates lane round 4: process 1 is never checked or ended, so these
  # words never say to end it: a serve that is process 1 finishes starting
  # or stopping (once it answers, ncode serve stop says to stop it where it
  # runs; round 5).
  defp indeterminate_words({:init_storage, marker}),
    do:
      {"#{marker} says process 1 is an ncode serve that is starting or stopping, which ncode cannot confirm.",
       "Check it with ps -p 1 -o command=; if it is ncode serve, wait for it to finish starting or stopping; if it is not and no container sharing this folder runs ncode serve, remove #{marker}, then try again."}

  defp indeterminate_words({:init_lease, record}),
    do:
      {"#{record || "the record"} says process 1 is using your conversations, which ncode cannot confirm.",
       "Check it with ps -p 1 -o command=; if it is ncode, wait for it to end or to finish starting; if it is not, run ncode doctor: when nothing is using your conversations it replaces that record and removes it when it is done (when something is, it says a session is open), then try again."}

  defp indeterminate_words({:lifecycle_dir, dir}),
    do:
      {"ncode could not read #{dir || "its state folder"}, where ncode serve records that it is starting.",
       "Make that folder yours and readable (mode 700), then try again."}

  # Round 8 (C14/D26): B6's way out once the user has checked it is not
  # ncode: `ncode doctor` takes the lease only while it is free and then
  # replaces the record, whatever pid it named (`CrossAppLease`).
  defp indeterminate_words({:lease, pid}),
    do:
      {"ncode could not tell what process #{pid}, which is using your conversations, is.",
       "Check it with ps -p #{pid} -o command=; if it is ncode serve, wait for it or end it with kill #{pid}; " <>
         "if it is not ncode, run ncode doctor: when nothing is using your conversations it replaces the record that names process #{pid} and removes it when it is done (when something is, it says a session is open), then try again."}

  defp indeterminate_words(:unit),
    do:
      {"systemd did not say whether #{@unit} is running.",
       "See systemctl --user status #{@unit}."}

  # Round 8 (C14/D26): when that pid is not a serve (another user's process
  # may have its number, which kill -0 cannot answer for), trying again
  # cannot settle it; the serve's own start removes the file under the lease.
  defp indeterminate_words({:alive, pid, manifest}),
    do:
      {"process #{pid}, named in #{manifest}, may still run, and nothing answers on its socket.",
       "Check it with ps -p #{pid} -o command=; if it is ncode serve, end it with kill #{pid}, then try again; " <>
         "if it is not, and #{@no_serve_listed}, start ncode serve once (it removes that file when it starts) and stop it with ncode serve stop, then try again."}

  # round 7 (C14/D26, R3-14.3): process 1 is never checked, so retrying
  # cannot settle this; once the user has checked that no serve runs, the
  # serve's own start (under the lease) removes the file.
  defp indeterminate_words({:init_manifest, manifest}),
    do:
      {"#{manifest} names process 1 as its ncode serve, and nothing answers on its socket; ncode never checks process 1.",
       "If you have checked that no ncode serve runs, here or in a container that shares this folder, start ncode serve once (it removes that file when it starts) and stop it with ncode serve stop, then try again."}

  defp indeterminate_words({:held_init, pid, manifest}),
    do:
      {"ncode serve (pid #{pid}) is starting or stopping, and #{manifest} names process 1, which ncode never checks.",
       "Wait and run ncode serve stop again; if it stays, check it with ps -p #{pid} -o command= and, if it is ncode serve, end it with kill #{pid}."}

  # Round 11 (C14/D26): a serve's start never removes another protocol's
  # manifest (`Stack`'s cleanup refuses it), so the way out, once the user
  # has checked that no serve runs, is to remove it by hand.
  defp indeterminate_words({:foreign, manifest, version}),
    do:
      {"#{manifest} names ncode serve version #{shown(version)}, and nothing answers on its socket.",
       "Stop that serve with the ncode that started it; if none runs, and #{@no_serve_listed}, remove #{manifest} (ncode serve never removes another version's), then try again."}

  # Round 12 (C14/D26): a serve's start leaves a manifest it cannot verify
  # as it was (`Stack`'s `:manifest_unverified`), so the way out, once the
  # user has checked that no serve runs, is to remove it by hand.
  defp indeterminate_words({:manifest, manifest}),
    do:
      {"ncode could not read #{manifest}, and nothing answers on its socket.",
       "Check it with ls -l #{manifest}; if #{@no_serve_listed}, remove #{manifest} (ncode serve never removes a manifest it cannot read), then try again."}

  # pass 89a updates lane: a manifest that does not agree with the serve
  # holding the lease, and a unit it could not ask about.
  defp indeterminate_words({:foreign_holder, manifest, version, pid}),
    do:
      {"#{manifest} names ncode serve version #{shown(version)}, and process #{pid}, a serve using your conversations, does not answer on its socket.",
       "Stop it with the ncode that started it (version #{shown(version)}), or end process #{pid} yourself after checking it is ncode serve: ps -p #{pid} -o command="}

  defp indeterminate_words({:held_manifest, pid, manifest}),
    do:
      {"ncode serve (pid #{pid}) is starting or stopping, and ncode could not read #{manifest}.",
       "Wait and run ncode serve stop again; if it stays, check it with ps -p #{pid} -o command= and, if it is ncode serve, end it with kill #{pid}."}

  defp indeterminate_words({:no_systemctl, unit}),
    do:
      {"ncode could not find systemctl to ask whether #{@unit} is running.",
       "If #{@unit} does not run here, remove #{unit}, then try again."}

  defp indeterminate_words({:unit_file, unit}),
    do:
      {"ncode could not read #{unit}, so it could not tell whether systemd runs ncode serve.",
       "Check it with systemctl --user status #{@unit}; if no serve runs under it, move that file away, then try again."}

  # Round 10 (C14/D26): a storage record whose process is not a serve, beside
  # a manifest that does not agree with it: the record's way out first (it
  # never changes by waiting), then what the manifest alone needs.
  defp indeterminate_words({:not_serve_manifest, pid, marker, why}) do
    {message, action} = indeterminate_words(why)

    {String.trim_trailing(unconfirmed_transitional(pid), ".") <> "; " <> message,
     storage_way_out(pid, marker) <> " Then: " <> action}
  end

  # Round 10 (C14/D26): a connect the system refused (the socket or its
  # folder belongs to someone else, or its mode keeps this user out) does
  # not change by waiting; nothing is removed or signalled.
  defp indeterminate_words({:socket_denied, socket}),
    do:
      {"ncode was not allowed to connect to #{socket}, so it could not tell whether a serve answers there.",
       "Check who owns it and its folder with ls -ld #{Path.dirname(socket)} #{socket}: ncode serve keeps both yours (the folder mode 700). " <>
         "If another user's ncode serve uses them, stop it where it runs; if both are yours, give yourself access (chmod 700 #{Path.dirname(socket)}; chmod 600 #{socket}), then try again."}

  # A storage record's way out once the user has checked (round 8 and 9).
  defp storage_way_out(pid, marker),
    do:
      "Check it with ps -p #{pid} -o command=; if it is ncode serve, wait for it or end it with kill #{pid}, then try again; " <>
        "if it is not, and #{@no_serve_listed}, remove #{marker}, then try again."

  # updates lane round 5: a serve that greets as process 1 is never stopped
  # from here (`stop_pid/2`), so these words do not send it to that stop.
  defp update_refusal({:running, %{pid: 1}}),
    do:
      Words.failure(
        3,
        "ncode serve is running (pid 1).",
        "Stop it where it runs (if it is a container's first process, stop that container), then run ncode update."
      )

  defp update_refusal({:running, probe}),
    do:
      Words.failure(
        3,
        "ncode serve is running (pid #{shown(Map.get(probe, :pid))}).",
        "Run ncode serve stop, then ncode update, then start ncode serve again."
      )

  # round 11 (R3-14.3): `ncode serve stop` never ends process 1.
  defp update_refusal({:unreachable, %{pid: 1}}),
    do:
      Words.failure(
        3,
        "ncode serve (pid 1) does not answer.",
        "Stop it where it runs (if it is a container's first process, stop that container), then run ncode update."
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

  # pass 89a C15: the lease held without a manifest, or systemd between states.
  defp update_refusal({:transitional, pid, _linked?}),
    do:
      Words.failure(
        3,
        "ncode serve (pid #{pid}) is starting or stopping.",
        "Run ncode serve stop, then ncode update."
      )

  defp update_refusal({:unit, state}),
    do:
      Words.failure(
        3,
        "ncode serve is starting or stopping under systemd (#{state}).",
        "Run ncode serve stop, then ncode update."
      )

  # pass 89a C14, updates lane round 3 (B5): what the serve's own start
  # removes, under the lease.
  defp update_refusal({:stale, manifest}),
    do:
      Words.failure(
        3,
        "ncode serve is not running, but it left #{manifest} behind.",
        @stale_action
      )

  defp update_refusal({:indeterminate, _why}),
    do:
      Words.failure(
        3,
        "ncode could not tell whether ncode serve is running.",
        "Run ncode serve status, stop it if it runs, then run ncode update again."
      )

  # Only mutating controls need cancellation between bounded operations.
  # Guard the callbacks here so their helpers cannot miss a signal check.
  # `raw` keeps the unguarded callbacks for what must run to its end once
  # begun: install's commit and every rollback (`settling/1`, T15-F1/F5).
  defp control(overrides, execute) do
    try do
      code =
        with {:ok, d} <- located(overrides) do
          execute.(
            %{
              d
              | run: fn path, args, opts ->
                  check_signal()
                  d.run.(path, args, opts)
                end,
                write: fn path, text, mode ->
                  check_signal()
                  d.write.(path, text, mode)
                end,
                create: fn path, text, mode ->
                  check_signal()
                  d.create.(path, text, mode)
                end,
                stage: fn path, text ->
                  check_signal()
                  d.stage.(path, text)
                end,
                signal: fn pid, ms ->
                  check_signal()
                  signal_of(d, pid, ms)
                end
            }
            |> Map.put(:raw, d)
          )
        end

      check_signal()
      code
    catch
      :throw, {:shutdown_signal, signal} -> Signals.exit_code(signal)
    end
  end

  # The default SIGTERM (R3-14.3: never process 1, never a pid past the
  # range). Round 10 (R3-14.9): `ms` is what is left of the stop's deadline
  # when it is sent, so `kill` gets at most that (and at most @check_ms),
  # never a fresh 5 s; with nothing left nothing is sent.
  defp signal_with(run) do
    fn
      pid, ms when is_integer(pid) and pid in @pids and is_integer(ms) and ms > 0 ->
        run.("/bin/kill", ["-TERM", Integer.to_string(pid)], timeout_ms: min(ms, @check_ms))

      _pid, _ms ->
        {:error, :refused}
    end
  end

  # A signal injected without a limit (the older tests') is asked as it is.
  defp signal_of(%{signal: signal}, pid, ms) when is_function(signal, 2), do: signal.(pid, ms)
  defp signal_of(%{signal: signal}, pid, _ms), do: signal.(pid)

  # pass 89a: a signal that came while a control ran unwinds it (R3-15.15).
  defp check_signal do
    receive do
      {:shutdown_signal, signal} -> throw({:shutdown_signal, signal})
    after
      0 -> :ok
    end
  end

  # pass 89a installer lane (T15-F1/F5, C17, D24): one forward step of
  # install. What it answers, or `{:signal, signal}` when a guarded callback
  # met a signal at its check (before its own command or write ran).
  defp step(fun) do
    fun.()
  catch
    :throw, {:shutdown_signal, signal} -> {:signal, signal}
  end

  # A signal that came since the last check, taken: the boundary before a
  # commit, where nothing is under way.
  defp pending_signal do
    receive do
      {:shutdown_signal, signal} -> {:signal, signal}
    after
      0 -> :none
    end
  end

  # A commit or a rollback: `fun` gets `settling/1`'s callbacks, and
  # `settled/1` ends the section however `fun` ends, so its hold never
  # outlives it and a signal that came meanwhile stays the exit code.
  defp section(d, fun) do
    r = settling(d)

    try do
      fun.(r)
    after
      settled(d)
    end
  end

  # The callbacks a section runs with: they never throw. A signal that comes
  # meanwhile stays in the mailbox and holds the watchdog's deadline, since
  # one step (`disable --now`) alone can outlast `Signals.deadline_ms/0`. The
  # control traps' hold (`d.signal_hold`, round 3, B3) is held from here to
  # `settled/1`, so a first signal during a step arms the watchdog with no
  # deadline; one met at a step's start holds an earlier watchdog.
  defp settling(%{raw: raw}) do
    if is_reference(raw.signal_hold), do: Signals.begin_hold(raw.signal_hold)

    %{
      raw
      | run: fn path, args, opts ->
          hold_signal(raw)
          raw.run.(path, args, opts)
        end,
        write: fn path, text, mode ->
          hold_signal(raw)
          raw.write.(path, text, mode)
        end,
        create: fn path, text, mode ->
          hold_signal(raw)
          raw.create.(path, text, mode)
        end,
        stage: fn path, text ->
          hold_signal(raw)
          raw.stage.(path, text)
        end
    }
    |> Map.put(:raw, raw)
  end

  defp hold_signal(d) do
    receive do
      {:shutdown_signal, _signal} = message ->
        hold_deadline(d)
        send(self(), message)
        :ok
    after
      0 -> :ok
    end
  end

  defp settled(d) do
    receive do
      {:shutdown_signal, _signal} = message ->
        release_deadline(d)
        send(self(), message)
        :ok
    after
      0 -> :ok
    end

    if is_reference(d.signal_hold), do: end_hold(d)
    :ok
  end

  # `Signals`' watchdog by the name the deps give (nil: its own).
  defp hold_deadline(%{watchdog: nil}), do: Signals.hold_deadline()
  defp hold_deadline(%{watchdog: name}), do: Signals.hold_deadline(name)
  defp release_deadline(%{watchdog: nil}), do: Signals.release_deadline()
  defp release_deadline(%{watchdog: name}), do: Signals.release_deadline(name)
  defp end_hold(%{signal_hold: hold, watchdog: nil}), do: Signals.end_hold(hold)
  defp end_hold(%{signal_hold: hold, watchdog: name}), do: Signals.end_hold(hold, name)

  # -- install -------------------------------------------------------------------

  @spec install(keyword()) :: 0 | 1 | 129 | 143
  def install(overrides \\ []) do
    control(overrides, fn d ->
      with :ok <- linux(d),
           :ok <- installable(d),
           :stopped <- d.probe.(),
           :clear <- clear_to(d, :install),
           {:dir, :ok} <- {:dir, d.mkdir.(d.state_dir)} do
        # The record as it was: what a record this attempt cannot write
        # leaves, or is put back to (T14-F4/F12).
        case read_bounded(record_path(d), @record_bytes) do
          # Round 3 (B2): a record install cannot read as a file (a link,
          # not a regular file, past 4 KiB, unreadable) is one it could
          # neither check nor put back, so nothing is changed and the words
          # say what is wrong with it.
          :unsafe ->
            fail(
              d,
              "ncode serve install changed nothing: its install record #{record_path(d)} " <>
                unsafe_why(record_path(d), @record_bytes) <>
                ", so ncode can neither check it nor put it back.",
              "Move that file away (install writes a new one), then run ncode serve install again."
            )

          prior ->
            # A signal met at a check of `systemd/1` before linger or the
            # unit (`show-environment`, `is-enabled`, `show-user`,
            # `enable-linger`) comes before any change; from linger on
            # `write_unit/2` takes its own steps.
            case step(fn -> systemd(d) end) do
              {:installed, tx} -> finish_systemd(d, tx, prior)
              {:fallback, why} -> fallback(d, why, prior)
              {:refused, sentence} -> fail(d, sentence)
              {:failed, message, action} -> fail(d, message, action)
              {:cancelled, signal, message, action} -> cancelled(d, signal, message, action)
              {:signal, signal} -> nohup_stopped(d, signal, :unchanged, :none)
            end
        end
      else
        {:refused, sentence} -> fail(d, sentence)
        {:unsettled, settled} -> unsettled(d, settled, :install)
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

  # What install reads before it changes anything (the transaction `tx`):
  # the unit there (`:none` or `{:own, bytes}`; another's is refused), its
  # enablement, the uid, linger as it was, and the unit text it will write
  # (ExecStart is the absolute path of this ncode, T13-F4: systemd's `%h` is
  # the manager's home, not the HOME install ran with).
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
              case uid_of(d, @check_ms) do
                {:ok, uid} ->
                  tx = %{
                    systemctl: systemctl,
                    loginctl: loginctl,
                    unit: unit,
                    previous: previous,
                    was_enabled?: was_enabled?,
                    uid: uid,
                    linger: linger_before(d, loginctl, uid),
                    text: Plan.unit_text(d.bin, stop_seconds())
                  }

                  if match?(
                       {_, 0},
                       d.run.(loginctl, ["enable-linger", Integer.to_string(uid)], [])
                     ),
                     do: write_unit(d, tx),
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

  # Linger as it was before this attempt (the linger sweep): `loginctl
  # show-user <uid> -p Linger` answers KEY=VALUE. `:on` and `:off` only for
  # "Linger=yes" and "Linger=no" with status 0; anything else (a user logind
  # does not know, a failed command) is `:unknown`. A rollback turns linger
  # off only when it was `:off`; `:unknown` is never turned off, and the
  # words say linger stays on. (The answer's form is systemd's documented
  # show-* output, not run here.)
  defp linger_before(d, loginctl, uid) do
    case d.run.(loginctl, ["show-user", Integer.to_string(uid), "-p", "Linger"], []) do
      {output, 0} when is_binary(output) ->
        case String.trim(output) do
          "Linger=yes" -> :on
          "Linger=no" -> :off
          _other -> :unknown
        end

      _failed ->
        :unknown
    end
  end

  # The forward steps under systemd, each a `step/1`: a signal met at a
  # step's check takes the attempt back out from what had happened by then
  # (`cancel/4`: `:linger` before the unit was written, `:written` before
  # `enable --now` ran, `:enabled` after).
  defp write_unit(d, tx) do
    # Only what this launch writes to serve.log is shown on a failure.
    log_mark = log_mark(log_path(d))

    with {:write, :ok} <- {:write, step(fn -> put_unit(d, tx) end)},
         {:reload, {_, 0}} <-
           {:reload, step(fn -> d.run.(tx.systemctl, ["--user", "daemon-reload"], []) end)},
         {:enable, {_, 0}} <-
           {:enable,
            step(fn -> d.run.(tx.systemctl, ["--user", "enable", "--now", @unit], []) end)} do
      case step(fn -> await_ready(d, :systemd) end) do
        {:ready, _running} ->
          {:installed, tx}

        {:signal, signal} ->
          cancel(d, tx, :enabled, signal)

        {how, _last} ->
          printed? = say_log_tail(d, log_path(d), log_mark)

          what =
            if how == :exited,
              do: "ncode serve stopped before it was ready under systemd",
              else:
                "ncode serve did not become ready under systemd within #{div(@start_ms, 1_000)} s"

          not_installed(d, tx, :enabled, what, printed?)
      end
    else
      {:write, {:signal, signal}} ->
        cancel(d, tx, :linger, signal)

      {:write, :changed} ->
        unit_changed(d, tx)

      {:write, _} ->
        not_installed(
          d,
          tx,
          :written,
          "ncode serve could not write ~/.config/systemd/user/#{@unit}",
          false
        )

      {_reload_or_enable, {:signal, signal}} ->
        cancel(d, tx, :written, signal)

      {:reload, _} ->
        not_installed(d, tx, :written, "systemctl --user daemon-reload failed", false)

      {:enable, _} ->
        not_installed(d, tx, :enabled, "systemctl --user enable --now #{@unit} failed", false)
    end
  end

  # T14-F1: the unit is published only over what install read. With nothing
  # there, without replacing anything (`create`); with a unit of ours, only
  # while it still has the bytes read. Anything else there now is
  # `:changed`, and nothing is written.
  defp put_unit(d, %{unit: unit, previous: previous, text: text}) do
    with :ok <- File.mkdir_p(Path.dirname(unit)) do
      case {previous, read_bounded(unit, @unit_bytes)} do
        {:none, :absent} ->
          case d.create.(unit, text, 0o644) do
            :ok ->
              :ok

            error ->
              if read_bounded(unit, @unit_bytes) in [:absent, {:ok, text}],
                do: error,
                else: :changed
          end

        {{:own, old}, {:ok, old}} ->
          d.write.(unit, text, 0o644)

        _changed ->
          :changed
      end
    end
  end

  # The unit changed between install's read and its write: nothing was
  # written, and linger is put back as it was.
  defp unit_changed(d, tx) do
    problems = section(d, &undo_linger(&1, tx))

    {:failed,
     "~/.config/systemd/user/#{@unit} changed while ncode serve install ran, so it was left as it is and ncode serve is not installed" <>
       linger_words(problems, tx.uid) <> ".",
     "Check that file, then run ncode serve install again."}
  end

  defp not_installed(d, tx, stage, what, printed?) do
    problems = section(d, &undo_systemd(&1, tx, stage))
    {back, action} = rollback_words(d, tx, problems, printed?)
    {:failed, what <> ", so ncode serve is not installed" <> back <> ".", action}
  end

  # A signal before the commit (T15-F1/F5, C17, D24): the attempt is taken
  # back out with the deadline held, and the exit code is the signal's.
  defp cancel(d, tx, stage, signal) do
    hold_deadline(d)

    problems =
      try do
        section(d, &undo_systemd(&1, tx, stage))
      after
        release_deadline(d)
      end

    {back, action} = rollback_words(d, tx, problems, :cancelled)

    {:cancelled, signal,
     "#{signal_name(signal)} stopped ncode serve install before it finished, so ncode serve is not installed" <>
       back <> ".", action}
  end

  defp cancelled(d, signal, message, action) do
    d.warn.("ncode: " <> message)
    d.warn.("  " <> action)
    Signals.exit_code(signal)
  end

  defp signal_name(:sigterm), do: "SIGTERM"
  defp signal_name(:sighup), do: "SIGHUP"

  # Puts back what this attempt changed, in reverse (T14-F1/F2): its
  # enablement (only once `enable --now` ran), the file (over this attempt's
  # bytes only), the manager's view, the previous enablement
  # (`enablement_back/5`) and linger (only when this attempt turned it on).
  # The list of what could not be put back; empty when all of it is.
  defp undo_systemd(r, tx, :linger), do: undo_linger(r, tx)

  defp undo_systemd(r, %{systemctl: systemctl} = tx, stage) do
    # Only `enable --now` changed the unit's enablement: before it
    # (`:written`) the earlier unit is enabled or disabled as it was.
    stopped =
      cond do
        stage != :enabled ->
          :untouched

        match?(
          {_, 0},
          r.run.(systemctl, ["--user", "disable", "--now", @unit],
            timeout_ms: stop_timeout_ms() + 5_000
          )
        ) ->
          :disabled

        true ->
          :not_disabled
      end

    file = restore_unit(r, tx)
    reloaded? = match?({_, 0}, r.run.(systemctl, ["--user", "daemon-reload"], []))
    enabled = enablement_back(r, tx, stopped, file, reloaded?)

    Enum.reject(
      [
        if(stopped == :not_disabled, do: :not_disabled),
        if(file != :ok, do: {:unit_file, file}),
        if(not reloaded?, do: :not_reloaded),
        if(enabled != :ok, do: enabled)
      ],
      &is_nil/1
    ) ++ undo_linger(r, tx)
  end

  # The earlier unit's enablement after the rollback (T14-F2; round 3, B1:
  # the words say what was done). Disabled by this attempt, it is enabled
  # again only once its file is back and the reload worked, else left
  # disabled. Never disabled (`:written`), it stays enabled with its file
  # back; with another file there it is disabled now, so that file never
  # starts at boot.
  defp enablement_back(_r, %{was_enabled?: false}, _stopped, _file, _reloaded?), do: :ok

  defp enablement_back(r, tx, stopped, :ok, true) when stopped in [:disabled, :not_disabled] do
    if match?({_, 0}, r.run.(tx.systemctl, ["--user", "enable", @unit], [])),
      do: :ok,
      else: :enable_failed
  end

  defp enablement_back(_r, _tx, :disabled, _file, _reloaded?), do: :left_disabled
  defp enablement_back(_r, _tx, :not_disabled, _file, _reloaded?), do: :ok
  defp enablement_back(_r, _tx, :untouched, :ok, true), do: :ok
  defp enablement_back(_r, _tx, :untouched, :ok, false), do: :enabled_unreloaded

  defp enablement_back(r, tx, :untouched, _file, _reloaded?) do
    if match?({_, 0}, r.run.(tx.systemctl, ["--user", "disable", @unit], [])),
      do: :left_disabled,
      else: :still_enabled
  end

  # The unit file as it was, put back only over the bytes this attempt
  # wrote: `:ok` when it is back (or was never changed), `:changed` when
  # something else is there now (left as it is), `:failed` when writing or
  # removing failed.
  defp restore_unit(r, %{unit: unit, previous: previous, text: text}) do
    case {previous, read_bounded(unit, @unit_bytes)} do
      {{:own, old}, {:ok, old}} ->
        :ok

      {{:own, old}, {:ok, ^text}} ->
        if r.write.(unit, old, 0o644) == :ok, do: :ok, else: :failed

      {:none, :absent} ->
        :ok

      {:none, {:ok, ^text}} ->
        if File.rm(unit) in [:ok, {:error, :enoent}], do: :ok, else: :failed

      _something_else ->
        :changed
    end
  end

  defp undo_linger(r, %{linger: :off, loginctl: loginctl, uid: uid}) do
    if match?({_, 0}, r.run.(loginctl, ["disable-linger", Integer.to_string(uid)], [])),
      do: [],
      else: [{:linger, :failed}]
  end

  defp undo_linger(_r, %{linger: :on}), do: []
  defp undo_linger(_r, %{linger: :unknown}), do: [{:linger, :unknown}]

  # What a rollback says: `back` follows "so ncode serve is not installed",
  # `action` is the next line.
  defp rollback_words(d, tx, problems, printed?) do
    {linger, unit} = Enum.split_with(problems, &match?({:linger, _}, &1))
    tail = linger_words(linger, tx.uid)

    cond do
      unit != [] ->
        {"; putting the previous unit back failed too (" <>
           Enum.map_join(unit, "; ", &problem_words(&1, tx.previous)) <> ")" <> tail,
         "Check ~/.config/systemd/user/#{@unit} and systemctl --user status #{@unit}; journalctl --user -u #{@unit} shows what the serve printed."}

      printed? == :cancelled ->
        {back_words(tx.previous, linger) <> tail, "Run ncode serve install again to install it."}

      printed? ->
        {back_words(tx.previous, linger) <> tail,
         "The last lines of its log are above; journalctl --user -u #{@unit} shows the rest."}

      true ->
        {back_words(tx.previous, linger) <> tail,
         "See journalctl --user -u #{@unit} and #{log_path(d)}."}
    end
  end

  defp back_words(:none, []), do: "; nothing of it is left"
  defp back_words(:none, _linger), do: "; its unit is gone"
  defp back_words({:own, _text}, _linger), do: "; the previous unit is back"

  defp problem_words(:not_disabled, _previous),
    do: "systemctl --user disable --now #{@unit} failed"

  defp problem_words({:unit_file, :changed}, _previous),
    do: "~/.config/systemd/user/#{@unit} changed meanwhile and was left as it is"

  defp problem_words({:unit_file, :failed}, :none),
    do: "the unit this attempt wrote could not be removed"

  defp problem_words({:unit_file, :failed}, _own),
    do: "the previous unit file could not be written back"

  defp problem_words(:not_reloaded, _previous), do: "systemctl --user daemon-reload failed"

  defp problem_words(:left_disabled, _previous),
    do: "the previous unit was left disabled, since its file or the reload was not back"

  defp problem_words(:enable_failed, _previous), do: "systemctl --user enable #{@unit} failed"

  defp problem_words(:enabled_unreloaded, _previous),
    do:
      "the previous unit file is back and still enabled, and systemd reads that file again at its next daemon-reload or at boot"

  defp problem_words(:still_enabled, _previous),
    do:
      "systemctl --user disable #{@unit} failed, so it is still enabled and what that file holds starts at boot"

  defp linger_words([], _uid), do: ""

  defp linger_words([{:linger, :failed}], uid),
    do: "; linger stays on for your user (loginctl disable-linger #{uid} turns it off)"

  defp linger_words([{:linger, :unknown}], uid),
    do:
      "; linger stays on for your user (ncode could not tell whether it was on before; loginctl disable-linger #{uid} turns it off)"

  # The commit (D22/F39): the record first, then the earlier @reboot line,
  # so a record that cannot be written leaves the previous boot method and
  # record as they were. A signal at the boundary before it takes the
  # attempt back out; once begun, the commit runs to its end (`settling/1`).
  defp finish_systemd(d, tx, prior) do
    case pending_signal() do
      {:signal, signal} ->
        {:cancelled, signal, message, action} = cancel(d, tx, :enabled, signal)
        cancelled(d, signal, message, action)

      :none ->
        section(d, &commit_systemd(d, &1, tx, prior))
    end
  end

  defp commit_systemd(d, r, tx, prior) do
    fields = %{"method" => "systemd", "cron" => false, "linger" => true}

    case commit_record(r, fields, prior) do
      {:ok, written} ->
        case remove_own_cron(r) do
          {:error, why} ->
            # A line of ours may still be there; the words say which, and
            # the record says so, over the bytes just written only.
            _ = commit_record(r, %{fields | "cron" => true}, {:ok, written})
            cron_left(d, why)

          _unchanged_or_changed ->
            d.say.(
              "ncode serve is installed as a systemd user service (~/.config/systemd/user/#{@unit}) and running; it starts again at boot."
            )

            0
        end

      {:error, record} ->
        record_failed(d, tx, undo_systemd(r, tx, :enabled), record)
    end
  end

  defp record_failed(d, tx, problems, record) do
    {linger, unit} = Enum.split_with(problems, &match?({:linger, _}, &1))
    tail = linger_words(linger, tx.uid)
    lead = "ncode serve could not write its install record in #{d.state_dir}"

    cond do
      unit != [] ->
        fail(
          d,
          lead <>
            ", and taking the systemd service back out could not be confirmed (" <>
            Enum.map_join(unit, "; ", &problem_words(&1, tx.previous)) <> ")" <> tail <> ".",
          "Check ~/.config/systemd/user/#{@unit} and systemctl --user status #{@unit}."
        )

      record == :not_kept ->
        fail(
          d,
          lead <>
            "; the systemd service was taken back out, but the record there could not be put back as it was" <>
            tail <> ".",
          "Check #{record_path(d)}; ncode serve status shows what it says now."
        )

      record == :changed ->
        fail(
          d,
          "ncode serve's install record #{record_path(d)} changed while ncode serve install ran, so it was left as it is and the systemd service was taken back out" <>
            tail <> ".",
          "Check that file, then run ncode serve install again."
        )

      true ->
        fail(d, lead <> ", so the systemd service was taken back out" <> tail <> ".")
    end
  end

  # T14-F9/F40: an unreadable crontab is never said to hold a line, and the
  # advice names only the exact line ncode writes (never a suffix).
  defp cron_left(d, :unreadable) do
    fail(
      d,
      "ncode serve runs as a systemd user service, but ncode could not read your crontab, so it could not check it for an earlier @reboot line of ncode serve.",
      "If crontab -l shows it, remove only this line with crontab -e: #{Plan.cron_line(d.bin, serve_out(d))}"
    )
  end

  defp cron_left(d, {:changed, lines}) do
    fail(
      d,
      "ncode serve runs as a systemd user service, but your crontab changed while ncode serve install ran, so its earlier @reboot line was left there.",
      "With crontab -e, remove only " <> lines_words(lines)
    )
  end

  defp cron_left(d, {:write, lines}) do
    fail(
      d,
      "ncode serve runs as a systemd user service, but its earlier @reboot line could not be removed from your crontab.",
      "With crontab -e, remove only " <> lines_words(lines)
    )
  end

  defp lines_words([line]), do: "this line: " <> line
  defp lines_words(lines), do: "these lines: " <> Enum.join(lines, "; ")

  # T14-F4/F12 and the plan's row (1): the record is written only over what
  # install read. With nothing there it is published without replacing
  # anything (`create`); with a record there, only while it still has the
  # bytes read. Anything else there now is `{:error, :changed}`: nothing is
  # written, and that record stays as it is. A record whose publication
  # happened (only its fsync failed) is written: `{:ok, bytes}`. Any other
  # failure puts back what was there, over this attempt's bytes only:
  # `{:error, :kept}` when the record is as it was, `{:error, :changed}`
  # when another one is there now, `{:error, :not_kept}` otherwise.
  defp commit_record(r, fields, prior) do
    bytes = record_json(r, fields)
    path = record_path(r)

    published =
      case {prior, read_bounded(path, @record_bytes)} do
        {:absent, :absent} -> r.create.(path, bytes, 0o600)
        {{:ok, old}, {:ok, old}} -> r.write.(path, bytes, 0o600)
        _changed -> :changed
      end

    case published do
      :ok -> {:ok, bytes}
      {:error, {:post_publication, _reason}} -> {:ok, bytes}
      :changed -> {:error, :changed}
      _not_published -> {:error, put_back_record(r, path, bytes, prior)}
    end
  end

  # Nothing of a failed write but this attempt's own bytes is ever removed
  # or written over: a record that is neither what install read nor those
  # bytes (another `create` won, or the file was changed or removed) is
  # someone else's, `:changed`.
  defp put_back_record(r, path, bytes, prior) do
    case {prior, read_bounded(path, @record_bytes)} do
      {same, same} when same != :unsafe ->
        :kept

      {:absent, {:ok, ^bytes}} ->
        if File.rm(path) in [:ok, {:error, :enoent}], do: :kept, else: :not_kept

      {{:ok, old}, {:ok, ^bytes}} ->
        if r.write.(path, old, 0o600) == :ok, do: :kept, else: :not_kept

      {_prior, :unsafe} ->
        :not_kept

      _another ->
        :changed
    end
  end

  # The nohup fallback. Nothing has changed yet (a linger refused changed
  # nothing), so a signal here stops install as it is. Removing ncode's unit
  # runs to its end once begun, and so does retiring a record that said
  # systemd (installer lane, round 2: it would describe the unit that is
  # gone, and `status` would say a systemd service is installed); a signal
  # after it, or before the crontab is changed, stops there and says what
  # was done; once the @reboot line is in place the install is finished (the
  # record written) and the signal stops only the wait for the serve.
  defp fallback(d, why, prior) do
    case pending_signal() do
      {:signal, signal} ->
        nohup_stopped(d, signal, :unchanged, :none)

      :none ->
        # Round 3 (B4): the record goes once ncode's unit no longer starts
        # at boot: removed, or disabled where its file could not be removed
        # (or changed meanwhile).
        {removed, retired} =
          section(d, fn r ->
            case remove_own_unit(r) do
              :changed -> {:changed, retire_record(r, prior)}
              {:error, _what, :disabled} = left -> {left, retire_record(r, prior)}
              unchanged_or_maybe_enabled -> {unchanged_or_maybe_enabled, :none}
            end
          end)

        prior = if retired == :retired, do: :absent, else: prior
        nohup(d, why, prior, removed, retired)
    end
  end

  # Once ncode's unit is removed (or, left there, disabled), a record that says systemd is removed too,
  # only while it still has the bytes install read: `:retired`; `:none` when
  # the record says no such thing (or there is none); `:changed` when it is
  # no longer what install read (left as it is); `:failed` when it could not
  # be removed.
  defp retire_record(r, {:ok, bytes} = prior) do
    path = record_path(r)

    case decode_record(bytes) do
      {:ok, %{"method" => "systemd"}} ->
        case read_bounded(path, @record_bytes) do
          ^prior -> if File.rm(path) in [:ok, {:error, :enoent}], do: :retired, else: :failed
          _changed -> :changed
        end

      _not_systemd ->
        :none
    end
  end

  defp retire_record(_r, _absent_or_unsafe), do: :none

  # Round 3 (B4): ncode's unit is still there (it could not be removed, or
  # it changed meanwhile and is left as it is). The words say whether it was
  # disabled first, what became of the record, and what `status` says now.
  defp nohup(d, _why, _prior, {:error, what, disabled}, retired) do
    failed? = retired == :failed

    {lead, action} =
      case what do
        :remove ->
          {"~/.config/systemd/user/#{@unit} could not be removed",
           "Remove that file#{if failed?, do: " and #{record_path(d)}"}, then run ncode serve install again."}

        :changed ->
          {"~/.config/systemd/user/#{@unit} changed while ncode serve install ran, so it was left as it is",
           "Check that file#{if failed?, do: ", remove #{record_path(d)}"}, then run ncode serve install again."}
      end

    fail(
      d,
      lead <>
        unit_disabled_words(disabled) <>
        retired_words(retired, d) <>
        ". Install stopped there; ncode serve status says: Installed: " <>
        installed(read_record(d), d) <> ".",
      action
    )
  end

  defp nohup(d, why, prior, removed, retired) do
    with :none <- pending_signal(),
         cron? when is_boolean(cron?) <- step(fn -> cron(d, serve_out(d)) end) do
      started = step(fn -> start_background(d) end)
      fields = %{"method" => "nohup", "cron" => cron?, "linger" => false}
      record = section(d, &commit_record(&1, fields, prior))
      nohup_words(d, why, cron?, started, record, retired)
    else
      {:signal, signal} -> nohup_stopped(d, signal, removed, retired)
    end
  end

  defp nohup_words(d, why, cron?, started, record, retired) do
    boot = if cron?, do: "nohup, @reboot in your crontab", else: "nohup"

    case {record, started} do
      {{:ok, _written}, {:signal, signal}} ->
        cancelled(
          d,
          signal,
          "#{signal_name(signal)} stopped ncode serve install before the serve was known to run; ncode serve is installed (#{boot}).",
          "ncode serve status shows whether it runs; ncode serve start starts it."
        )

      {{:ok, _written}, 0} ->
        d.say.(nohup_sentence(cron?, why))
        0

      {{:ok, _written}, _failed} ->
        fail(
          d,
          "ncode serve is installed (#{boot}) but did not start now; see #{serve_out(d)}."
        )

      {{:error, kept}, {:signal, signal}} ->
        cancelled(
          d,
          signal,
          "#{signal_name(signal)} stopped ncode serve install before the serve was known to run, and its install record in #{d.state_dir} could not be written" <>
            record_kept_words(kept, d) <> ".",
          record_left_action(kept, retired, d) ||
            "ncode serve status will not say how it was installed; run ncode serve install again."
        )

      {{:error, kept}, _started} ->
        message =
          "ncode serve could not write its install record in #{d.state_dir}" <>
            record_kept_words(kept, d) <>
            "; ncode serve status will not say how it was installed."

        case record_left_action(kept, retired, d) do
          nil -> fail(d, message)
          action -> fail(d, message, action)
        end
    end
  end

  defp record_kept_words(:changed, d),
    do: " (#{record_path(d)} changed while ncode serve install ran, so it was left as it is)"

  defp record_kept_words(_kept_or_not, _d), do: ""

  # What to do about the record that stays when this attempt could not write
  # its own: nil when nothing needs saying.
  defp record_left_action(:changed, _retired, d),
    do:
      "Check #{record_path(d)} (ncode serve status shows what it says), then run ncode serve install again."

  defp record_left_action(_kept, :failed, d),
    do:
      "#{record_path(d)} still says ncode serve is a systemd user service, whose unit this install removed; remove that file, then run ncode serve install again."

  defp record_left_action(_kept, _retired, _d), do: nil

  defp nohup_stopped(d, signal, :changed, :retired) do
    cancelled(
      d,
      signal,
      "#{signal_name(signal)} stopped ncode serve install after it removed ncode's ~/.config/systemd/user/#{@unit} and the install record that described it; nothing else changed, and ncode serve is not installed.",
      "Run ncode serve install again to install it."
    )
  end

  defp nohup_stopped(d, signal, :changed, :failed) do
    cancelled(
      d,
      signal,
      "#{signal_name(signal)} stopped ncode serve install after it removed ncode's ~/.config/systemd/user/#{@unit}; ncode serve is not installed, but its install record #{record_path(d)} still describes that unit (it could not be removed).",
      "Remove that file, then run ncode serve install again."
    )
  end

  defp nohup_stopped(d, signal, :changed, :changed) do
    cancelled(
      d,
      signal,
      "#{signal_name(signal)} stopped ncode serve install after it removed ncode's ~/.config/systemd/user/#{@unit}; ncode serve is not installed, and its install record #{record_path(d)}, which changed while ncode serve install ran, was left as it is.",
      "Check that file (ncode serve status shows what it says), then run ncode serve install again."
    )
  end

  # Round 3 (B4): with no record, ncode serve is not installed; a record
  # that did not say systemd (an earlier nohup install and its @reboot
  # line) stays as it was, and the words say what `status` shows of it.
  defp nohup_stopped(d, signal, :changed, :none) do
    message =
      case read_record(d) do
        :absent ->
          "nothing else changed, and ncode serve is not installed."

        record ->
          "nothing else changed, so ncode serve status still says: Installed: " <>
            installed(record, d) <> "."
      end

    cancelled(
      d,
      signal,
      "#{signal_name(signal)} stopped ncode serve install after it removed ncode's ~/.config/systemd/user/#{@unit}; " <>
        message,
      "Run ncode serve install again to install it."
    )
  end

  defp nohup_stopped(d, signal, _unchanged, _retired) do
    cancelled(
      d,
      signal,
      "#{signal_name(signal)} stopped ncode serve install before it changed anything.",
      "Run ncode serve install again to install it."
    )
  end

  defp unit_disabled_words(:disabled),
    do:
      "; ncode disabled it first (systemctl --user disable --now), so it no longer starts at boot"

  defp unit_disabled_words(:not_disabled),
    do: "; systemctl --user disable --now #{@unit} failed, so it may still start at boot"

  # No systemctl here: no systemd user manager starts it.
  defp unit_disabled_words(:not_asked), do: ""

  defp retired_words(:retired, _d), do: ", and the install record that named it was removed"

  defp retired_words(:changed, d),
    do:
      "; its install record #{record_path(d)} changed while ncode serve install ran and was left as it is"

  defp retired_words(:failed, d),
    do: "; its install record #{record_path(d)}, which names that unit, could not be removed"

  defp retired_words(:none, _d), do: ""

  defp nohup_sentence(true, why),
    do:
      "ncode serve runs in the background (nohup) and starts again at reboot (@reboot in your crontab), because #{why}."

  defp nohup_sentence(false, why),
    do:
      "ncode serve runs in the background (nohup), because #{why}. Your crontab could not be read or changed, so ncode serve will not start again after a reboot."

  defp cron(d, out) do
    crontab = d.find.("crontab")

    with true <- is_binary(crontab) and Plan.valid_path?(out),
         {:ok, current} <- Plan.crontab_listing(d.run.(crontab, ["-l"], limit: @crontab_bytes)),
         line = Plan.cron_line(d.bin, out),
         table = Plan.merge_cron(current, line),
         true <- Plan.installable_cron?(line, table) do
      install_crontab(d, crontab, current, table) == :ok
    else
      _ -> false
    end
  end

  # Switching to systemd: an @reboot line of ours would start a second serve.
  # A listing that cannot be read cannot show that no line of ours is there,
  # so it is an error whatever the previous record says; the other errors
  # name the lines of ours that are still there.
  defp remove_own_cron(d) do
    case d.find.("crontab") do
      nil ->
        :unchanged

      crontab ->
        case Plan.crontab_listing(d.run.(crontab, ["-l"], limit: @crontab_bytes)) do
          {:ok, current} ->
            case Plan.remove_cron(current) do
              ^current ->
                :unchanged

              kept ->
                case install_crontab(d, crontab, current, kept) do
                  :ok -> :changed
                  :changed -> {:error, {:changed, own_lines(current)}}
                  :failed -> {:error, {:write, own_lines(current)}}
                end
            end

          {:error, :unreadable} ->
            {:error, :unreadable}
        end
    end
  end

  # The lines `Plan.remove_cron/1` takes out of `current`.
  defp own_lines(current) do
    for line <- String.split(current, "\n"), Plan.own_line?(line), do: line
  end

  # Switching to nohup: a unit of ours would start a second serve at boot.
  # Removing the file is what counts; disable and reload may fail (no user
  # manager) without making the removal fail. The file is removed only while
  # it is still the unit of ours read before the disable (T14-F1). A unit
  # left there is `{:error, :remove | :changed, disabled}`, where `disabled`
  # says what the disable did (round 3, B4): `:disabled`, `:not_disabled`, or
  # `:not_asked` with no systemctl.
  defp remove_own_unit(d) do
    unit = unit_path(d)

    case previous_unit(unit) do
      {:own, text} ->
        systemctl = d.find.("systemctl")

        disabled =
          cond do
            not is_binary(systemctl) ->
              :not_asked

            match?(
              {_, 0},
              d.run.(systemctl, ["--user", "disable", "--now", @unit],
                timeout_ms: stop_timeout_ms() + 5_000
              )
            ) ->
              :disabled

            true ->
              :not_disabled
          end

        case read_bounded(unit, @unit_bytes) do
          {:ok, ^text} ->
            if File.rm(unit) in [:ok, {:error, :enoent}] do
              reload_after_removal(d, systemctl)
            else
              {:error, :remove, disabled}
            end

          :absent ->
            reload_after_removal(d, systemctl)

          _changed ->
            {:error, :changed, disabled}
        end

      _absent_or_not_ours ->
        :unchanged
    end
  end

  defp reload_after_removal(d, systemctl) do
    if is_binary(systemctl), do: _ = d.run.(systemctl, ["--user", "daemon-reload"], [])
    :changed
  end

  # The staging file is published without replacing anything (`replace:
  # false`, mode 0600), so a path that already exists is never overwritten
  # or removed; only a file this attempt published is removed, also when the
  # failure came after its publication. The crontab is replaced only while
  # `crontab -l` still lists `current`, what the table was built from, so a
  # line added meanwhile is never lost (`:changed`).
  defp install_crontab(d, crontab, current, table) do
    file = Path.join(d.state_dir, d.crontab_name.())

    case d.stage.(file, table) do
      :ok ->
        try do
          case Plan.crontab_listing(d.run.(crontab, ["-l"], limit: @crontab_bytes)) do
            {:ok, ^current} ->
              if match?({_, 0}, d.run.(crontab, [file], [])), do: :ok, else: :failed

            _changed_or_unreadable ->
              :changed
          end
        after
          File.rm(file)
        end

      {:error, {:post_publication, _reason}} ->
        File.rm(file)
        :failed

      _not_published ->
        :failed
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
          case clear_to(d, :start) do
            :clear -> start_stopped(d)
            {:unsettled, settled} -> unsettled(d, settled, :start)
          end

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

      {:ok, %{"method" => "systemd", "bin" => bin}} when bin != d.bin ->
        foreign_unit(d)

      {:ok, %{"method" => "systemd"}} when is_binary(systemctl) ->
        case previous_unit(unit_path(d)) do
          {:own, text} ->
            if launch_unit?(d, systemctl, text),
              do: start_unit(d, systemctl),
              else: foreign_unit(d)

          _ ->
            start_background(d)
        end

      _nohup_or_absent ->
        start_background(d)
    end
  end

  defp foreign_unit(d) do
    fail(
      d,
      "ncode serve could not match the systemd service to this installation. Check its unit and install record."
    )
  end

  # Older records may omit bin, and the generated stop budget varies by release.
  # A file with our header can still launch another installation or have overrides.
  defp launch_unit?(d, systemctl, text) do
    path = unit_path(d)

    args = [
      "--user",
      "show",
      "--all",
      "-p",
      "FragmentPath",
      "-p",
      "DropInPaths",
      "-p",
      "NeedDaemonReload",
      @unit
    ]

    with true <- Plan.valid_path?(d.bin),
         [seconds] <-
           Regex.run(~r/^TimeoutStopSec=([0-9]{1,9})$/m, text, capture: :all_but_first),
         true <- text == Plan.unit_text(d.bin, String.to_integer(seconds)),
         {output, 0} <- d.run.(systemctl, args, timeout_ms: @check_ms),
         %{"FragmentPath" => ^path, "DropInPaths" => "", "NeedDaemonReload" => "no"} <-
           unit_props(output) do
      previous_unit(path) == {:own, text}
    else
      _ -> false
    end
  end

  defp start_unit(d, systemctl) do
    log_mark = log_mark(log_path(d))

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
    out = serve_out(d)

    cond do
      not (is_binary(d.bin) and Path.type(d.bin) == :absolute) ->
        fail(
          d,
          "ncode serve could not find the installed ncode; run it as ncode serve --foreground."
        )

      d.mkdir.(d.state_dir) != :ok ->
        fail(d, "ncode serve could not create its private folder #{d.state_dir}.")

      true ->
        marks = {log_mark(log_path(d)), log_mark(out)}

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

  # T14-F6/F11: where this launch's lines start in a log: the file's identity
  # (device and inode) and size before the launch, or nil when there was no
  # regular file. A file replaced since (serve.log rotates at 2 MiB) or now
  # shorter than its mark is read from its start (`floor_of/2`).
  defp log_mark(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular} = stat} ->
        {stat.major_device, stat.minor_device, stat.inode, stat.size}

      _absent_or_other ->
        nil
    end
  end

  defp await_background(d, pid, out, {log_mark, out_mark}) do
    case await_ready(d, {:background, pid}) do
      {:ready, running} ->
        d.say.("ncode serve is running (pid #{running.pid}).")
        0

      {how, last} ->
        # This launch's lines only: serve.log first (T8 R3-8.9 logs the
        # refusal there), else what this launch wrote to serve.out.
        printed? = say_log_tail(d, log_path(d), log_mark) or say_log_tail(d, out, out_mark)

        # T14-F5: a serve that answers with another pid is not this launch,
        # and is named as the other one it is.
        other =
          case last do
            {:running, %{pid: answered}} when answered != pid ->
              " Another ncode serve (pid #{shown(answered)}) answers; it is not the one this command started (pid #{pid})."

            _none ->
              ""
          end

        what =
          if how == :exited,
            do: "ncode serve stopped before it was ready." <> other,
            else: "ncode serve did not start within #{div(@start_ms, 1_000)} s." <> other

        action =
          if printed?,
            do:
              "The lines above are the end of what it wrote; #{out} and #{log_path(d)} have the rest.",
            else: "See #{out} and #{log_path(d)}."

        # A timeout can precede the storage marker. Only :gone for this launch's
        # own background pid permits the updater to consider a second exchange.
        if how == :exited and Map.get(d, :exit_receipt, false) do
          d.say.(~s(ncode-v1:{"launch":"exited"}))
        end

        fail(d, what, action)
    end
  end

  # One absolute deadline, checked before every probe, query and sleep, and
  # again after each answer: nothing starts at or after it, and an answer
  # that comes back at or after it is not taken. Each probe gets only the
  # time that is left (`ready_probe`), each query at most @check_ms of it.
  # Ready: a probe says running and, under systemd, systemd's MainPID is the
  # pid that answered; in the background, the pid that answered is the
  # launch's own (T14-F5: a serve another start began is never this one's).
  # A launch known to have ended (a background pid gone, also while another
  # serve answers; a unit that failed, went inactive or was restarted) is
  # probed once more, then the wait ends. The first probe plus at most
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
        ended = not ready and may_end?(launch, state) and ended?(d, launch, deadline)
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

  # Whether the launch's end is asked after this probe: under systemd while
  # no serve answers; in the background also while another serve answers.
  defp may_end?({:background, _pid}, _state), do: true
  defp may_end?(:systemd, {:running, _running}), do: false
  defp may_end?(:systemd, _state), do: true

  # R3-14.3, round 8: systemd is never asked about process 1 (or a pid past
  # the range), so a serve that greets as one is never ready under systemd.
  defp ready?(_d, :systemd, {:running, %{pid: pid}}, _deadline)
       when not (is_integer(pid) and pid in @pids),
       do: false

  # Round 9 (R3-14.9): MainPID is asked only within what finding systemctl
  # left of the wait (`systemctl_by/2`).
  defp ready?(d, :systemd, {:running, running}, deadline) do
    case systemctl_by(d, deadline) do
      {:ok, systemctl, ms} -> main_pid_of(d, systemctl, min(ms, @check_ms)) == {:ok, running.pid}
      :none -> false
    end
  end

  defp ready?(_d, {:background, pid}, {:running, %{pid: pid}}, _deadline), do: true
  defp ready?(_d, _launch, _other, _deadline), do: false

  # Round 9: each launch's check gets at most @check_ms of what is left once
  # anything it had to find first was found; none starts once it is spent.
  defp ended?(d, launch, deadline), do: launch_ended?(d, launch, deadline)

  # NRestarts alone misses a start that failed for good with no restart, so
  # the unit's ActiveState is read too: "failed" or "inactive" has ended.
  defp launch_ended?(d, :systemd, deadline) do
    with {:ok, systemctl, ms} <- systemctl_by(d, deadline),
         {output, 0} <-
           d.run.(
             systemctl,
             ["--user", "show", "-p", "ActiveState", "-p", "NRestarts", @unit],
             timeout_ms: min(ms, @check_ms)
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

  defp launch_ended?(d, {:background, pid}, deadline) do
    case left(d, deadline) do
      0 -> false
      ms -> d.liveness.(pid, min(ms, @check_ms)) == :gone
    end
  end

  # Round 9 (R3-14.9): systemctl, found within `deadline`, and what is left
  # of it once it was found (the lookup's own time is gone): `{:ok,
  # systemctl, ms}` with `ms > 0`, or `:none` when there is no systemctl or
  # nothing is left, before or after the lookup. Nothing it answers starts
  # a command once the deadline has passed.
  defp systemctl_by(d, deadline) do
    with ms when ms > 0 <- left(d, deadline),
         systemctl when is_binary(systemctl) <- d.find.("systemctl"),
         ms when ms > 0 <- left(d, deadline) do
      {:ok, systemctl, ms}
    else
      _none_or_spent -> :none
    end
  end

  # -- status, stop, logs ----------------------------------------------------------

  def installable?(overrides \\ []) do
    d = deps(overrides)
    d.probe.() == :stopped and clear_to(d, :install) == :clear
  end

  def persistence(pid, overrides \\ []) do
    d = deps(overrides)

    case read_record(d) do
      {:ok, %{"method" => "systemd", "linger" => true}} ->
        if systemd_main_pid(d) == {:ok, pid}, do: "systemd", else: "session"

      {:ok, %{"method" => "nohup", "cron" => true, "bin" => bin}} when bin == d.bin ->
        with crontab when is_binary(crontab) <- d.find.("crontab"),
             {:ok, table} <- Plan.crontab_listing(d.run.(crontab, ["-l"], limit: @crontab_bytes)),
             true <- Plan.cron_line(bin, serve_out(d)) in own_lines(table) do
          "cron"
        else
          _ -> "session"
        end

      _ ->
        "session"
    end
  end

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

          {:unreachable, probe} = found ->
            if denied?(d, probe),
              do: say_denied(d, found),
              else: d.say.("ncode serve: not answering (pid #{shown(Map.get(probe, :pid))})")

            1

          {:incompatible, probe} = found ->
            if denied?(d, probe),
              do: say_denied(d, found),
              else:
                d.say.(
                  "ncode serve: version #{shown(Map.get(probe, :version))} runs, with another protocol (pid #{shown(Map.get(probe, :pid))})"
                )

            1

          :stopped ->
            settled = settle(d)
            d.say.("ncode serve: " <> settled_status(settled))
            # B6: what to do about what it could not decide, here too; round
            # 9: and about a storage record whose process is not a serve.
            case settled do
              {:indeterminate, why} ->
                {_message, action} = indeterminate_words(why)
                d.say.("  " <> action)

              {:transitional, pid, {:not_serve, marker}} ->
                d.say.("  " <> storage_way_out(pid, marker))

              _settled ->
                :ok
            end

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

  # Round 11 (C14/D26): what status says of a manifest it could read beside
  # a socket this user may not connect to.
  defp say_denied(d, found) do
    {message, action} = probe_denied_words(found)
    d.say.("ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")")
    d.say.("  " <> action)
  end

  # pass 89a C14, C15, T14-F3/F8: what "stopped" turned out to be. Status
  # changes nothing: a stale manifest is named with what removes it (B5).
  defp settled_status(:absent), do: "not running"

  defp settled_status({:stale, manifest}),
    do: "not running (it left #{manifest} behind; starting ncode serve once removes it)"

  defp settled_status({:transitional, pid, _linked?}), do: "starting or stopping (pid #{pid})"

  defp settled_status({:unit, state}), do: "starting or stopping under systemd (#{state})"

  defp settled_status({:indeterminate, why}) do
    {message, _action} = indeterminate_words(why)
    "unknown (" <> String.trim_trailing(message, ".") <> ")"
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

  # R3-14.3, round 7: systemd is never asked about process 1.
  defp owner(_d, pid) when not (is_integer(pid) and pid in @pids),
    do:
      "unknown (ncode serve answers as process #{shown(pid)}, and ncode does not ask systemd about process #{shown(pid)})"

  defp owner(d, pid) do
    case systemd_main_pid(d) do
      {:ok, ^pid} -> "systemd (#{@unit})"
      :error -> "unknown (systemd did not answer)"
      _none_or_another -> "a process outside systemd (pid #{pid})"
    end
  end

  # `status` (no deadline): at most @check_ms.
  defp systemd_main_pid(d) do
    case d.find.("systemctl") do
      nil -> :none
      systemctl -> main_pid_of(d, systemctl, @check_ms)
    end
  end

  defp main_pid_of(d, systemctl, timeout_ms) do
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

  @spec stop(keyword()) :: 0 | 1 | 129 | 143
  def stop(overrides \\ []) do
    control(overrides, fn d ->
      case d.probe.() do
        :stopped ->
          stop_settled(d, settle(d))

        {:running, running} ->
          stop_greeted(d, running)

        {:unreachable, probe} ->
          stop_unreachable(d, probe)

        {:incompatible, probe} ->
          cannot_stop_incompatible(d, probe)

        :unknown ->
          fail(d, busy_words(:unknown))
      end
    end)
  end

  # pass 89a: only a confirmed absence is "not running" (T14-F3/F8); a serve
  # starting or stopping holds the lease or its storage record without a
  # manifest, or systemd is between states (C15); a stale manifest is named
  # with what removes it, never moved or removed here (C14, updates lane
  # round 3, B5). Nothing undecided is ever signalled (r3-contracts R1).
  defp stop_settled(d, :absent) do
    d.say.("ncode serve is not running.")
    0
  end

  defp stop_settled(d, {:stale, manifest}) do
    left_behind(d, "ncode serve is not running", manifest)
    0
  end

  defp stop_settled(d, {:transitional, pid, true}), do: stop_pid(d, pid)

  defp stop_settled(d, {:transitional, pid, false}),
    do:
      fail(
        d,
        unconfirmed_transitional(pid),
        "Check it with ps -p #{pid} -o command=; if it is ncode serve, end it with kill #{pid}, or wait and run ncode serve stop again."
      )

  # Round 9 (C14/D26): a storage record whose process ps shows is not a
  # serve: waiting may never change it, so the words give the record's way
  # out once the user has checked.
  defp stop_settled(d, {:transitional, pid, {:not_serve, marker}}),
    do: fail(d, unconfirmed_transitional(pid), storage_way_out(pid, marker))

  defp stop_settled(d, {:unit, state}), do: stop_unit(d, state)

  defp stop_settled(d, {:indeterminate, why}) do
    {message, action} = indeterminate_words(why)
    fail(d, message, action)
  end

  defp unconfirmed_transitional(pid),
    do:
      "ncode serve (pid #{pid}) is starting or stopping, and ncode could not confirm that process is it."

  # A stale manifest: the serve is not running; ncode update still refuses
  # while the file is there, and the serve's own start removes it.
  defp left_behind(d, sentence, manifest) do
    d.say.("#{sentence}; it left #{manifest} behind.")
    d.say.("  ncode update refuses while it is there. " <> @stale_action)
  end

  # systemd is starting (its auto-restart wait included), reloading or
  # stopping ncode's own unit with no serve to signal yet: `systemctl --user
  # stop` ends the job (and a pending restart). What it did is confirmed by
  # `after_systemd_stop/4`. Round 9 (R3-14.9): the stop gets only what
  # finding systemctl left of the deadline, and does not start once that is
  # spent (`systemctl_by/2`).
  defp stop_unit(d, state) do
    deadline = d.now_ms.() + stop_wait_ms()

    case systemctl_by(d, deadline) do
      {:ok, systemctl, ms} ->
        case d.run.(systemctl, ["--user", "stop", @unit], timeout_ms: ms) do
          {_, 0} ->
            after_systemd_stop(d, systemctl, deadline, {:unit, state})

          _failed ->
            fail(
              d,
              "systemctl --user stop #{@unit} failed.",
              "See journalctl --user -u #{@unit} and #{log_path(d)}."
            )
        end

      :none ->
        systemd_unconfirmed(d, {:unit, state})
    end
  end

  # After `systemctl --user stop` (of a unit between states, or of the serve
  # that was systemd's MainPID once its pid went; updates lane round 3, B4):
  # only systemd's own answer "inactive" or "failed", asked of systemctl
  # whatever the unit file says by then, and then a fresh `settle/1` that
  # finds nothing else, all within the stop's one deadline (checked after
  # each answer: one that comes back at or after it is not taken), is a
  # stop. The settle runs inside that deadline too (round 5, R3-14.9): each
  # of its checks gets at most what is left, and none starts once it has
  # passed (`checked/2`). Nothing is signalled from here: a serve that
  # appeared is said.
  defp after_systemd_stop(d, systemctl, deadline, origin) do
    with ms when ms > 0 <- left(d, deadline),
         {:ok, after_stop} when after_stop in ["inactive", "failed"] <-
           active_state(d, systemctl, min(ms, @check_ms)),
         true <- left(d, deadline) > 0,
         settled = settle(Map.put(d, :until, deadline)),
         true <- left(d, deadline) > 0 do
      after_unit_stop(d, settled, origin)
    else
      _unconfirmed -> systemd_unconfirmed(d, origin)
    end
  end

  defp after_unit_stop(d, :absent, _origin) do
    d.say.("ncode serve stopped.")
    0
  end

  defp after_unit_stop(d, {:stale, manifest}, _origin) do
    left_behind(d, "ncode serve stopped", manifest)
    0
  end

  defp after_unit_stop(d, {:indeterminate, why}, _origin) do
    {message, action} = indeterminate_words(why)
    fail(d, message, action)
  end

  defp after_unit_stop(d, {:transitional, pid, _linked?}, _origin),
    do:
      fail(
        d,
        "systemd stopped #{@unit}, but ncode serve (pid #{pid}) is still starting or stopping.",
        "Run ncode serve stop again in a moment."
      )

  defp after_unit_stop(d, {:unit, _again}, origin), do: systemd_unconfirmed(d, origin)

  defp systemd_unconfirmed(d, {:unit, state}),
    do:
      fail(
        d,
        "ncode serve was starting or stopping under systemd (#{state}), and ncode could not confirm it stopped.",
        "See systemctl --user status #{@unit}."
      )

  defp systemd_unconfirmed(d, {:pid, pid}),
    do:
      fail(
        d,
        "systemd ended ncode serve (pid #{pid}), but ncode could not confirm that #{@unit} stopped.",
        "See systemctl --user status #{@unit}."
      )

  # systemd stops the pid only when it is systemd's own main process;
  # otherwise the pid gets SIGTERM. One deadline, taken before either, covers
  # the MainPID query, `systemctl --user stop` (whose own timeout is the
  # whole budget, so systemd's TimeoutStopSec ends first), the wait and,
  # through systemd, its confirmation (`after_systemd_stop/4`). Round 9
  # (R3-14.9): systemctl is found once, and the MainPID query gets only what
  # that lookup left; a lookup that spent it all asks nothing and stops
  # nothing.
  defp stop_pid(d, pid) when is_integer(pid) and pid in @pids do
    budget = stop_wait_ms()
    deadline = d.now_ms.() + budget

    {systemctl, via_systemd?} =
      case systemctl_by(d, deadline) do
        {:ok, systemctl, ms} ->
          {systemctl, main_pid_of(d, systemctl, min(ms, @check_ms)) == {:ok, pid}}

        :none ->
          {nil, false}
      end

    # Round 10 (R3-14.9): what is left is read once, right before the stop
    # or the signal is sent, and is all either gets (the signal at most
    # @check_ms of it); with nothing left neither is sent.
    result =
      case left(d, deadline) do
        0 -> {:error, :timeout}
        ms when via_systemd? -> d.run.(systemctl, ["--user", "stop", @unit], timeout_ms: ms)
        ms -> d.signal.(pid, min(ms, @check_ms))
      end

    case result do
      {_, 0} ->
        case await_gone(d, pid, deadline, div(budget, @poll_ms), nil) do
          :gone when via_systemd? ->
            after_systemd_stop(d, systemctl, deadline, {:pid, pid})

          :gone ->
            d.say.("ncode serve stopped.")
            0

          {:unconfirmed, last} ->
            unconfirmed(d, pid, last)
        end

      _failed ->
        fail(d, "ncode serve (pid #{pid}) could not be asked to stop.")
    end
  end

  # R3-14.3, updates lane round 5: process 1 (or a pid past the range) is
  # never asked about through systemd, checked or signalled, even when it
  # greeted: a Linux serve that is a container's first process publishes
  # pid 1, which from anywhere else is another process.
  defp stop_pid(d, pid),
    do:
      fail(
        d,
        "ncode serve answers as process #{shown(pid)}, and ncode never signals process #{shown(pid)}.",
        "Stop it where it runs: if it is a container's first process, stop that container; ncode serve stop cannot end it."
      )

  @doc false
  # Whether `ncode serve stop` may ever signal `pid` (R3-14.3): never process
  # 1 or a pid past the range. `Serve`'s second-start words read it.
  @spec stoppable_pid?(term()) :: boolean()
  def stoppable_pid?(pid), do: is_integer(pid) and pid in @pids

  # Checked before every check and after each answer: no check starts at or
  # after the deadline, and a :gone that comes back after it is not taken.
  # The first check plus at most div(budget, @poll_ms) more, even if the
  # clock does not move. Only :gone is a stop.
  defp await_gone(d, pid, deadline, retries, last) do
    case left(d, deadline) do
      0 ->
        {:unconfirmed, last}

      ms ->
        state = d.liveness.(pid, min(ms, @check_ms))
        rest = left(d, deadline)

        cond do
          rest == 0 ->
            {:unconfirmed, state}

          state == :gone ->
            :gone

          retries == 0 ->
            {:unconfirmed, state}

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
  # message keeps its first sentence and nothing is printed twice. Round 11:
  # process 1 (or a pid past the range) gets that form too (R3-14.3: never
  # words that end it), and a socket this user may not connect to gets the
  # words that check its owner (nothing is signalled either way).
  defp cannot_stop_incompatible(d, probe) do
    pid = Map.get(probe, :pid)

    first =
      "ncode serve version #{shown(Map.get(probe, :version))} (pid #{shown(pid)}) speaks another protocol, so this ncode cannot stop it."

    cond do
      denied?(d, probe) ->
        {message, action} = probe_denied_words({:incompatible, probe})
        fail(d, message, action)

      stoppable_pid?(pid) ->
        fail(
          d,
          first <> " Stop it with the ncode that started it.",
          "Or end process #{pid} yourself after checking it is ncode serve: ps -p #{pid} -o command="
        )

      true ->
        fail(d, first, "Stop it with the ncode that started it.")
    end
  end

  # Round 10: a greeting proves that a serve of this protocol answers on the
  # socket with the manifest's epoch, not that the manifest's pid is that
  # serve on this machine (a manifest whose pid was changed, or a runtime
  # folder shared with a serve in another pid namespace). Before systemd is
  # asked to stop it or the pid gets SIGTERM, ps must confirm that pid is
  # this installation's serve that started no later than the manifest says
  # (`serve_identity?/2`, R1's check), and the lease's owner record, when it
  # names a process, must name that pid. Anything else changes nothing.
  # Process 1 and a pid past the range keep their own refusal (`stop_pid/2`,
  # R3-14.3): nothing about them is looked up. Round 13: a serve publishes
  # its manifest in a second at least two after its VM's start second
  # (`Stack`'s publication floor), so a genuine serve's start is before
  # `started_at` beyond doubt and this check, with no allowance, passes.
  defp stop_greeted(d, %{pid: pid} = running) when is_integer(pid) and pid in @pids do
    case owner_of(d, pid) do
      {:agrees, acquired} ->
        if serve_identity?(d, running, acquired),
          do: stop_pid(d, pid),
          else:
            fail(
              d,
              "ncode serve answers as process #{pid}, but ncode could not confirm that process #{pid} on this machine is it.",
              "Check it with ps -p #{pid} -o command=; if it is ncode serve, end it with kill #{pid}, then try again; if it is not, stop the serve where it runs."
            )

      {:names, other} ->
        names_another(d, "ncode serve answers as process #{pid}", pid, other)
    end
  end

  defp stop_greeted(d, running), do: stop_pid(d, Map.get(running, :pid))

  # What the lease's owner record says of the pid a stop would end:
  # `{:agrees, acquired}` (it names that pid, `acquired` being when its
  # holder took the lease in unix seconds, or nil when the record does not
  # say; or it names nobody: no record, one it cannot read, a late read) or
  # `{:names, other}`, another process. Only the number is compared: `other`
  # is never checked or signalled.
  defp owner_of(d, pid) do
    case checked(d, fn _ms -> d.lease.() end) do
      {:ok, %{pid: ^pid} = record} -> {:agrees, unix_time(Map.get(record, :acquired_at))}
      {:ok, %{pid: other}} when is_integer(other) -> {:names, other}
      _none_or_unreadable -> {:agrees, nil}
    end
  end

  defp names_another(d, what, pid, other),
    do:
      fail(
        d,
        "#{what}, but #{d.owner_record || "the owner record"} names process #{other} as the process using your conversations.",
        "Check both with ps -p #{pid} -o command= and ps -p #{other} -o command=; stop the one that is ncode serve where it runs, then try again."
      )

  # r3-contracts R1: a serve of this version that does not answer is stopped
  # only once ps confirms the manifest's pid is it. Round 10: and, as for a
  # serve that answers, only when the lease's owner record, if it names a
  # process, names that pid.
  defp stop_unreachable(d, probe) do
    pid = Map.get(probe, :pid)

    case if(stoppable_pid?(pid), do: owner_of(d, pid), else: {:agrees, nil}) do
      {:names, other} ->
        names_another(d, "ncode serve (pid #{pid}) does not answer", pid, other)

      {:agrees, acquired} ->
        cond do
          serve_identity?(d, probe, acquired) ->
            stop_pid(d, pid)

          # round 11 (C14/D26): a refusal that waiting never changes
          denied?(d, probe) ->
            {message, action} = probe_denied_words({:unreachable, probe})
            fail(d, message, action)

          # round 11 (R3-14.3): never words that end process 1
          not stoppable_pid?(pid) ->
            fail(
              d,
              "ncode serve (pid #{shown(pid)}) does not answer, and ncode never checks or signals process #{shown(pid)}.",
              "Stop it where it runs (if it is a container's first process, stop that container), then start ncode serve again."
            )

          true ->
            fail(
              d,
              "ncode serve (pid #{pid}) does not answer, and ncode could not confirm that process is it.",
              "Check it with ps -p #{pid} -o command=; if it is ncode serve, end it with kill #{pid}, then start ncode serve again."
            )
        end
    end
  end

  # All of (r3-contracts R1): a pid in 2..2_147_483_647; a process of this
  # uid; its command line is this installation's `serve --foreground`; it
  # started no later than the manifest's started_at (a reused pid starts
  # later). No allowance: a start time that cannot be shown to be no later
  # (`no_later?/2` on the span ps allows, round 7) is refused, which only
  # ever sends the user to the manual words. Round 11: the same ps sample
  # must not show a start after the lease's owner record says its holder
  # (this pid) took the lease (`acquired`, unix seconds, when the record
  # says): beyond doubt later (`later?/2`), that process cannot be the
  # holder, whatever the manifest says. A start in the record's own second
  # or the next is not refused for that (a serve takes the lease soon after
  # it starts).
  defp serve_identity?(d, %{pid: pid, started_at: started_at}, acquired)
       when is_integer(pid) and pid in @pids and is_binary(started_at) do
    with {:ok, uid} <- uid_of(d, @check_ms),
         {:ok, %{uid: ^uid, command: command} = seen} <- sampled(d, pid),
         true <- serve_command?(command, d.root),
         {:ok, started, _offset} <- DateTime.from_iso8601(started_at) do
      no_later?(seen, DateTime.to_unix(started)) and
        not (is_integer(acquired) and later?(seen, acquired))
    else
      _ -> false
    end
  end

  defp serve_identity?(_d, _probe, _acquired), do: false

  # Round 11 (C14/D26): the probe's words for a manifest it could read whose
  # socket did not greet (`{:unreachable, probe}`) or that names another
  # protocol (`{:incompatible, probe}`): when this user may not connect to
  # that socket at all (EACCES, EPERM), waiting or the manifest's own words
  # never change it. One dial of the socket, a check of its own.
  defp denied?(d, probe) do
    case Map.get(probe, :socket) do
      socket when is_binary(socket) -> listener(checked(d, &dial_of(d, socket, &1))) == :denied
      _none -> false
    end
  end

  defp probe_denied_words({:unreachable, probe}) do
    pid = Map.get(probe, :pid)
    socket = probe.socket

    action =
      if stoppable_pid?(pid),
        do:
          "Check it with ps -p #{pid} -o command=; if it is ncode serve, end it with kill #{pid}, then start ncode serve again; if it is not, " <>
            denied_tail(socket),
        else:
          "If it is a container's first process, stop that container; otherwise " <>
            denied_tail(socket)

    {"ncode was not allowed to connect to #{socket}, so it could not tell whether ncode serve (pid #{shown(pid)}) answers there.",
     action}
  end

  defp probe_denied_words({:incompatible, probe}) do
    socket = probe.socket

    {"ncode was not allowed to connect to #{socket}, so it could not tell whether ncode serve version #{shown(Map.get(probe, :version))} (pid #{shown(Map.get(probe, :pid))}), which speaks another protocol, answers there.",
     "If it runs, stop it with the ncode that started it (this ncode cannot stop it); if it does not, " <>
       denied_tail(socket)}
  end

  defp denied_tail(socket) do
    dir = Path.dirname(socket)

    "check who owns #{socket} and its folder with ls -ld #{dir} #{socket}: ncode serve keeps both yours (the folder mode 700). " <>
      "If another user's ncode serve uses them, stop it where it runs; if both are yours, give yourself access (chmod 700 #{dir}; chmod 600 #{socket}), then try again."
  end

  # The expression `rel/overlays/bin/ncode` hands the release's `eval` for
  # every command it runs in a VM of its own (serve, bridge, -p, --plain).
  @release_entry "SwarmCodeCLI.Release.main(System.argv())"

  @doc false
  @spec release_entry() :: String.t()
  def release_entry, do: @release_entry

  @doc false
  # The background launch's script (D23's two-launch test runs it).
  @spec background_script() :: String.t()
  def background_script, do: @background

  @doc false
  # Whether a beam command line (`ps -o command=`) is the release's `serve
  # --foreground`. The release's `eval` starts `elixir --eval ENTRY -- ARGS`,
  # which erl sees as `… -extra --eval ENTRY -- ARGS`; ps joins every
  # argument with a space, so a `-p` prompt's own words cannot be told from
  # arguments after it. The arguments are therefore read from the first
  # `-extra` on (nothing before it comes from the command's arguments): they
  # must be exactly the release's entry and `serve --foreground`. A prompt
  # that ends like a serve, or repeats the boundary, comes after the real
  # one and is never this (pass 89a updates lane).
  @spec serve_args?(term()) :: boolean()
  def serve_args?(command) when is_binary(command), do: vm_args(command) != nil
  def serve_args?(_command), do: false

  defp vm_args(command) do
    case :binary.split(command, " -extra ") do
      [vm, "--eval " <> @release_entry <> " -- serve --foreground"] -> vm
      _not_serve -> nil
    end
  end

  @doc false
  # What a beam command line's release arguments (from erl's first `-extra`
  # on, as `serve_args?/1` reads them) say about a process (updates lane
  # round 3, B2): `:serve` (`serve --foreground`); `:maybe_serve` (the
  # release's `serve` with no other word, or with another one: a Mac serve
  # an older or unnormalised launcher started runs bare `serve` in the
  # foreground); `:not_serve` (the release's `eval` whose first word is not
  # `serve`: `-p`, `--plain`, `config`, `acp`, `bridge`; or its `start`,
  # the full-screen view, `--no-halt`); `:unknown` for anything else.
  @spec serve_kind(term()) :: :serve | :maybe_serve | :not_serve | :unknown
  def serve_kind(command) when is_binary(command) do
    case :binary.split(command, " -extra ") do
      [_vm, "--eval " <> @release_entry <> " -- " <> args] -> release_kind(args)
      [_vm, "--no-halt"] -> :not_serve
      _other -> :unknown
    end
  end

  def serve_kind(_command), do: :unknown

  defp release_kind("serve --foreground"), do: :serve
  defp release_kind("serve"), do: :maybe_serve
  defp release_kind("serve " <> _words), do: :maybe_serve
  defp release_kind(""), do: :unknown
  defp release_kind(_args), do: :not_serve

  @doc false
  # This installation's serve: its release arguments are `serve --foreground`
  # (`serve_args?/1`) and the beam's `-root`, before them, is this release's
  # root (r3-contracts R1). erlexec passes `-root ROOT -bindir BINDIR`, and
  # ps joins them with spaces, so a root is read whole between those two
  # flags (updates lane round 8): another tree named like this one plus a
  # space and more is not this one. A line with either flag more than once
  # could be read more than one way, and is never this installation's.
  @spec serve_command?(term(), term()) :: boolean()
  def serve_command?(command, root) when is_binary(command) and is_binary(root) and root != "" do
    with vm when is_binary(vm) <- vm_args(command),
         [_beam, rest] <- :binary.split(vm, " -root ", [:global]),
         [^root, _bindir] <- :binary.split(rest, " -bindir ", [:global]) do
      true
    else
      _ -> false
    end
  end

  def serve_command?(_command, _root), do: false

  defp identify(pid, timeout_ms) do
    case Command.run(
           "/bin/ps",
           ["-ww", "-o", "uid=", "-o", "etime=", "-o", "command=", "-p", Integer.to_string(pid)],
           timeout_ms: timeout_ms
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

  @doc false
  # `kill -0 pid`, bounded (`ServeLifecycle` prunes with it too). The C locale
  # keeps kill's message in English, so "No such process" can be read; a
  # translated or other message is :unknown, never :gone.
  # Process 1 and a pid past the range are never checked (R3-14.3): :unknown.
  @spec liveness(term(), non_neg_integer()) :: :alive | :gone | :unknown
  def liveness(pid, timeout_ms) when is_integer(pid) and pid in @pids,
    do:
      liveness_of(
        Command.run("/usr/bin/env", ["LC_ALL=C", "/bin/kill", "-0", Integer.to_string(pid)],
          timeout_ms: timeout_ms
        )
      )

  def liveness(_pid, _timeout_ms), do: :unknown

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

      case tail(path, lines, nil) do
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

  # A failed start's lines of its log: part of the failure, so on stderr
  # with its sentence (T14-F10/A5).
  defp say_log_tail(d, path, mark) do
    case tail(path, @log_lines, mark) do
      {:ok, [_ | _] = rows} ->
        Enum.each(rows, d.warn)
        true

      _nothing ->
        false
    end
  end

  # The last `lines` lines of at most the file's last 4 MiB, never before
  # this launch's mark (`log_mark/1`; nil: the whole window), read from the
  # handle that was opened (its own fstat), blank lines kept. A window that
  # starts inside the file drops its first, partial line. Every row is valid
  # UTF-8 (invalid bytes become U+FFFD), so a unicode device never refuses
  # it (X1).
  defp tail(path, lines, mark) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> read_tail(path, lines, mark)
      {:error, :enoent} -> :absent
      _link_or_other -> :error
    end
  end

  defp read_tail(path, lines, mark) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, io} ->
        try do
          with {:ok, info} <- :file.read_file_info(io, time: :posix),
               %File.Stat{type: :regular, size: size} = opened <- File.Stat.from_record(info) do
            floor = floor_of(mark, opened)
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

  # The byte this launch's lines start at in the file that was opened: its
  # mark's size while it is the same file (device and inode) and no shorter;
  # 0 for a file replaced or shortened since (rotation, truncation) and with
  # no mark.
  defp floor_of(
         {major, minor, inode, marked},
         %File.Stat{major_device: major, minor_device: minor, inode: inode, size: size}
       )
       when size >= marked,
       do: marked

  defp floor_of(_mark, _opened), do: 0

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

  # What `read_bounded/2` found wrong with a file it answered `:unsafe` for,
  # looked at again for the words only (round 3, B2).
  defp unsafe_why(path, limit) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} ->
        "is a link"

      {:ok, %File.Stat{type: :regular, size: size}} when size > limit ->
        "is larger than #{div(limit, 1_024)} KiB"

      {:ok, %File.Stat{type: :regular}} ->
        case :file.open(path, [:read, :raw]) do
          {:ok, io} ->
            :file.close(io)
            "changed while ncode read it"

          {:error, reason} ->
            "cannot be read (#{:file.format_error(reason)})"
        end

      {:ok, %File.Stat{}} ->
        "is not a regular file"

      {:error, reason} ->
        "cannot be read (#{:file.format_error(reason)})"
    end
  end

  defp read_record(d) do
    case read_bounded(record_path(d), @record_bytes) do
      :absent ->
        :absent

      {:ok, bytes} ->
        decode_record(bytes)

      :unsafe ->
        :invalid
    end
  end

  defp decode_record(bytes) do
    case JsonLimits.decode(bytes, max_bytes: @record_bytes, max_depth: 1, max_entries: 32) do
      {:ok, %{} = record} -> if valid_record?(record), do: {:ok, record}, else: :invalid
      _not_a_record -> :invalid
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

  defp record_json(d, fields) do
    fields
    |> Map.merge(%{
      "bin" => d.bin,
      "installed_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    })
    |> Jason.encode!()
  end

  # -- helpers ---------------------------------------------------------------------

  # Round 13 (R3-14.3): `ncode serve stop` never ends process 1 (or a pid
  # past the range), so install's and start's words do not send it there.
  defp busy_words({state, probe}) when state in [:running, :unreachable] do
    pid = Map.get(probe, :pid)

    cond do
      stoppable_pid?(pid) and state == :running ->
        "ncode serve is already running (pid #{pid}); stop it with ncode serve stop first."

      stoppable_pid?(pid) ->
        "ncode serve (pid #{pid}) does not answer; run ncode serve stop, then try again."

      state == :running ->
        "ncode serve is already running (pid #{shown(pid)}); stop it where it runs (if it is a container's first process, stop that container), then try again."

      true ->
        "ncode serve (pid #{shown(pid)}) does not answer; stop it where it runs (if it is a container's first process, stop that container), then try again."
    end
  end

  defp busy_words({:incompatible, probe}),
    do:
      "ncode serve version #{shown(Map.get(probe, :version))} (pid #{shown(Map.get(probe, :pid))}) speaks another protocol; stop it with the ncode that started it, then try again."

  defp busy_words(:unknown),
    do: "ncode serve could not locate its runtime folder; check HOME."

  # r3-contracts §4: a nil pid or version of another serve is "unknown".
  defp shown(nil), do: "unknown"
  defp shown(value), do: to_string(value)

  # The default dial (task-7-addendum R3-7.3's bare_connect/1): a bare
  # connect, closed at once, within 1 s or the check's limit if less. Round
  # 12 (C14/D26): a path longer than a socket address holds is `:badarg`,
  # which OTP 28 raises as an exit of the caller (not an ArgumentError), so
  # both are caught; `listener/1` takes it as a path no serve can use.
  defp bare_connect(socket, timeout_ms) do
    case connect_local(socket, min(timeout_ms, 1_000)) do
      {:ok, connection} ->
        :gen_tcp.close(connection)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # T14-F13: the one bounded Unix-socket connect of this module, `{:ok,
  # handle}` (the caller closes it) or `{:error, reason}`; never raises.
  defp connect_local(socket, timeout_ms) do
    :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], timeout_ms)
  rescue
    ArgumentError -> {:error, :badarg}
  catch
    :exit, :badarg -> {:error, :badarg}
  end

  defp located(overrides) do
    d = deps(overrides)

    if usable_home?(d.home) and is_binary(d.state_dir) and d.state_dir != "",
      do: {:ok, d},
      else: fail(d, "ncode serve needs HOME to find its files.")
  end

  defp usable_home?(home), do: is_binary(home) and home != ""

  defp log_path(d), do: Path.join(d.state_dir, "serve.log")
  defp serve_out(d), do: Path.join(d.state_dir, "serve.out")
  defp record_path(d), do: Path.join(d.state_dir, @record)
  defp unit_path(d), do: Path.join([d.home, ".config", "systemd", "user", @unit])

  # pass 89a gate C (Q-13.3, option B): from `Serve.stop_window_ms/0` (the
  # storage's opening, during which a signal is held, plus the close), so a
  # stop asked for while a serve opens its storage is not ended by SIGKILL.
  defp stop_seconds, do: div(Serve.stop_window_ms(), 1_000) + 5
  defp stop_timeout_ms, do: Serve.stop_window_ms() + 5_000
  # A stop's whole budget: systemctl stop's own timeout, which outlasts
  # TimeoutStopSec by 5 s, so a confirmed exit can still be checked.
  defp stop_wait_ms, do: stop_timeout_ms() + 5_000

  # On stderr (`warn`), as every other release entry's failures (T14-F10/A5).
  defp fail(d, sentence) do
    d.warn.("ncode: " <> sentence)
    1
  end

  defp fail(d, message, action) do
    d.warn.("ncode: " <> message)
    d.warn.("  " <> action)
    1
  end

  defp private_dir(dir) do
    with :ok <- File.mkdir_p(dir), :ok <- File.chmod(dir, 0o700), do: :ok
  end

  defp uid(timeout_ms) do
    case Command.run("/usr/bin/id", ["-u"], timeout_ms: timeout_ms) do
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
