defmodule SwarmCodeCLI.Release.Pass89aServeControlTest do
  @moduledoc """
  pass 89a: `ServeControl` with every system command stubbed. These are
  command-construction tests: they pin which commands run, in which order,
  with which arguments and options, and what is said. They do not show that
  systemd, `loginctl enable-linger <uid>`, cron or a reboot behave as
  assumed; those are Linux acceptance items for a disposable host the owner
  authorises, not results of this file or of the serve smoke (Task 17).
  The suite does not run as root (one test needs a folder root could write).
  """
  use ExUnit.Case, async: true
  alias SwarmCodeCLI.Release.{Serve, ServeControl, ServeLifecycle, Signals}
  alias SwarmCodeCLI.Release.ServeControl.Plan
  alias SwarmCodeCLI.Test.FakeServe

  setup do
    {:ok, _} = Application.ensure_all_started(:crypto)
    # Random and short: not VM-local (a folder a killed run left behind never
    # meets the next run) and not under TMPDIR (every path stays valid for
    # Plan.valid_path?/1).
    base =
      Path.join("/tmp", "p89c-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower))

    # Created exclusively (mkdir!, not mkdir_p!: an existing folder raises
    # before any cleanup is registered, so only a base this setup made is
    # ever removed) and private before anything goes in it.
    File.mkdir!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    File.chmod!(base, 0o700)
    home = Path.join(base, "home")
    state = Path.join(base, "state")
    File.mkdir!(home)
    File.mkdir!(state)
    File.chmod!(state, 0o700)

    %{
      home: home,
      state: state,
      bin: Path.join(home, ".local/share/ncode/bin/ncode"),
      unit: Path.join(home, ".config/systemd/user/ncode.service")
    }
  end

  # Answers in turn, then keeps answering the last one.
  defp sequence(values) do
    agent = start_supervised!(Supervisor.child_spec({Agent, fn -> values end}, id: make_ref()))

    fn ->
      Agent.get_and_update(agent, fn
        [last] -> {last, [last]}
        [next | rest] -> {next, rest}
      end)
    end
  end

  # `run` stubs answer by {basename, args}; anything not listed succeeds with
  # no output, except the background launch, which reports pid 7 as `echo
  # "$!"` does (the pid the default probe greets with: T14-F5, a launch is
  # ready only when the serve that answers is its own), and linger, which
  # was off before (`loginctl show-user <uid> -p Linger`). Every call is
  # reported, then again with its options.
  #
  # pass 89a gate C (integrated): install and start settle what the probe
  # called stopped before they change anything, which, with ncode's own unit
  # there, asks systemd for its state before any other systemctl command.
  # Unless the answers say otherwise, that first question is answered
  # "inactive" (no serve runs under it); every later one as before.
  defp runner(test, answers) do
    first = :atomics.new(1, [])

    fn exe, args, opts ->
      key = {Path.basename(exe), args}
      send(test, {:run, elem(key, 0), args})
      send(test, {:run_opts, elem(key, 0), args, opts})
      first? = elem(key, 0) == "systemctl" and :atomics.compare_exchange(first, 1, 0, 1) == :ok

      case Enum.find(answers, fn {match, _answer} -> match.(key) end) do
        {_match, answer} when is_function(answer, 0) -> answer.()
        {_match, answer} -> answer
        nil when first? -> settle_answer(key)
        nil -> default_answer(key)
      end
    end
  end

  defp settle_answer(
         {"systemctl",
          ["--user", "show", "-p", "ActiveState", "-p", "NRestarts", "ncode.service"]}
       ),
       do: {"ActiveState=inactive\nNRestarts=0\n", 0}

  defp settle_answer(key), do: default_answer(key)

  defp default_answer({"sh", _args}), do: {"7\n", 0}
  defp default_answer({"loginctl", ["show-user", _uid, "-p", "Linger"]}), do: {"Linger=no\n", 0}
  defp default_answer(_key), do: {"", 0}

  defp linger_was(answer),
    do: {&match?({"loginctl", ["show-user", _, "-p", "Linger"]}, &1), answer}

  # The {:run, base, args} messages so far, in the order they were sent.
  defp runs do
    receive do
      {:run, base, args} -> [{base, args} | runs()]
    after
      0 -> []
    end
  end

  defp main_pid(value),
    do:
      {&match?(
         {"systemctl", ["--user", "show", "-p", "MainPID", "--value", "ncode.service"]},
         &1
       ), {value <> "\n", 0}}

  defp unit_state(active, restarts),
    do:
      {&match?(
         {"systemctl",
          ["--user", "show", "-p", "ActiveState", "-p", "NRestarts", "ncode.service"]},
         &1
       ), {"ActiveState=#{active}\nNRestarts=#{restarts}\n", 0}}

  # A `write` stub that puts each write into the same ordered trace as the
  # commands.
  defp traced_write(test) do
    fn path, text, mode ->
      send(test, {:run, "write", [Path.basename(path)]})
      File.write!(path, text)
      File.chmod!(path, mode)
      :ok
    end
  end

  defp after_enable(trace),
    do:
      Enum.drop_while(
        trace,
        &(&1 != {"systemctl", ["--user", "enable", "--now", "ncode.service"]})
      )

  defp enabled_answer(text, status),
    do:
      {&match?({"systemctl", ["--user", "is-enabled", "ncode.service"]}, &1),
       {text <> "\n", status}}

  defp enable_now_fails,
    do: {&match?({"systemctl", ["--user", "enable", "--now", _]}, &1), {"Failed\n", 1}}

  defp linger_refused,
    do: {&match?({"loginctl", _}, &1), {"Could not enable linger: Access denied\n", 1}}

  # A crontab install that reports the table it was given. List a
  # {"crontab", ["-l"]} answer before it: this one matches any one argument.
  defp crontab_capture(test) do
    {&match?({"crontab", [_file]}, &1),
     fn ->
       receive do
         {:run, "crontab", [file]} when file != "-l" -> send(test, {:cron, File.read!(file)})
       after
         0 -> :ok
       end

       {"", 0}
     end}
  end

  defp deps(c, extra) do
    test = self()
    clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))
    liveness = sequence([:alive, :gone])

    Keyword.merge(
      [
        platform: :linux,
        home: c.home,
        bin: c.bin,
        state_dir: c.state,
        find: &("/usr/bin/" <> &1),
        run: runner(test, []),
        uid: fn -> {:ok, 1000} end,
        probe: sequence([:stopped, {:running, %{pid: 7}}]),
        liveness: fn pid, _timeout_ms ->
          send(test, {:liveness, pid})
          liveness.()
        end,
        identify: fn _pid -> :error end,
        root: "/opt/ncode",
        paths: fn ->
          {:ok,
           %{
             socket: Path.join(c.state, "daemon.sock"),
             manifest: Path.join(c.state, "daemon.json")
           }}
        end,
        dial: fn _socket -> {:error, :enoent} end,
        signal: fn pid ->
          send(test, {:signal, pid})
          {"", 0}
        end,
        now_ms: fn -> Agent.get(clock, & &1) end,
        wait: fn ms ->
          send(test, {:wait, ms})
          Agent.update(clock, &(&1 + ms))
        end,
        say: &send(test, {:say, &1}),
        warn: &send(test, {:warn, &1})
      ],
      extra
    )
  end

  # What ps shows for this installation's (`root: "/opt/ncode"`) serve.
  @greeted_line "/opt/ncode/erts-16.3.1/bin/beam.smp -- -root /opt/ncode -bindir /opt/ncode/erts-16.3.1/bin " <>
                  "-progname erl -- -noshell -extra --eval SwarmCodeCLI.Release.main(System.argv()) -- serve --foreground"

  # updates lane round 10: a serve that greets as `pid` is stopped only once
  # ps confirms that pid is this installation's serve, started no later than
  # its manifest says. These options make that so: the greeting carries the
  # manifest's start (an hour ago), and ps answers for `pid` with this
  # installation's serve, started two hours ago (any other pid: no answer).
  defp greeted(pid), do: [probe: fn -> {:running, greeting(pid)} end, identify: confirms(pid)]

  defp greeting(pid), do: %{pid: pid, started_at: iso_ago(3_600)}

  defp confirms(pid) do
    fn
      ^pid -> {:ok, %{uid: 1000, elapsed_s: 7_200, command: @greeted_line}}
      _other -> :error
    end
  end

  # Every line said, stdout's (`say`) and stderr's (`warn`), in order.
  defp said do
    receive do
      {:say, line} -> [line | said()]
      {:warn, line} -> [line | said()]
    after
      0 -> []
    end
  end

  # T14-F10/A5: {stdout's lines, stderr's lines}, each in order.
  defp streams(acc \\ {[], []}) do
    {out, err} = acc

    receive do
      {:say, line} -> streams({[line | out], err})
      {:warn, line} -> streams({out, [line | err]})
    after
      0 -> {Enum.reverse(out), Enum.reverse(err)}
    end
  end

  defp liveness_seen do
    receive do
      {:liveness, pid} -> [pid | liveness_seen()]
    after
      0 -> []
    end
  end

  defp record(c),
    do: c.state |> Path.join("serve_install.json") |> File.read!() |> Jason.decode!()

  defp staging(c), do: c.state |> File.ls!() |> Enum.filter(&String.starts_with?(&1, ".crontab."))

  defp own_unit!(c) do
    File.mkdir_p!(Path.dirname(c.unit))
    text = Plan.unit_text("/old/ncode", 60)
    File.write!(c.unit, text)
    text
  end

  # -- install -------------------------------------------------------------------

  test "install with systemd and linger writes our unit, enables it and waits for the serve", c do
    assert ServeControl.install(deps(c, run: runner(self(), [main_pid("7")]))) == 0
    assert_received {:run, "systemctl", ["--user", "show-environment"]}
    assert_received {:run, "loginctl", ["enable-linger", "1000"]}
    assert_received {:run, "systemctl", ["--user", "daemon-reload"]}
    assert_received {:run, "systemctl", ["--user", "enable", "--now", "ncode.service"]}
    refute_received {:run, "systemctl", ["--user", "is-enabled", _]}
    unit = File.read!(c.unit)
    assert Plan.own_unit?(unit)
    # T13-F4: the absolute path of this ncode, never systemd's %h (the
    # manager's home, not the HOME install ran with).
    assert unit =~ "ExecStart=#{c.bin} serve --foreground\n"
    refute unit =~ "%h"
    assert unit =~ "SuccessExitStatus=129 143"
    # pass 89a gate C (Q-13.3, option B): the unit's stop timeout covers the
    # storage's opening (a signal is held while it lasts) and then the close,
    # so systemd's SIGKILL never cuts a serve that is still inside its bounds.
    stop_s = div(Serve.stop_window_ms(), 1_000) + 5
    assert unit =~ "TimeoutStopSec=#{stop_s}\n"
    assert stop_s * 1_000 > Serve.opening_bound_ms() + Serve.close_deadline_ms()
    assert record(c)["method"] == "systemd"
    assert record(c)["cron"] == false
    assert Bitwise.band(File.stat!(Path.join(c.state, "serve_install.json")).mode, 0o777) == 0o600
    assert Enum.join(said(), "\n") =~ "systemd user service"
  end

  test "a unit the user wrote is never replaced", c do
    File.mkdir_p!(Path.dirname(c.unit))
    File.write!(c.unit, "[Unit]\nDescription=mine\n")
    assert ServeControl.install(deps(c, [])) == 1
    assert File.read!(c.unit) == "[Unit]\nDescription=mine\n"
    assert Enum.join(said(), "\n") =~ "was not written by ncode"
  end

  # pass 89a gate C (integrated): a unit file ncode cannot read as its own
  # is also one whose serve it cannot rule out, so install refuses it while
  # it settles what the probe called stopped, before anything runs, with the
  # settle's words (they end in moving that file away too); before, it got as
  # far as the unit check ("was not written by ncode").
  test "a link, or a unit too large to be ours, is never replaced", c do
    words =
      "ncode: ncode could not read #{c.unit}, so it could not tell whether systemd runs ncode serve."

    File.mkdir_p!(Path.dirname(c.unit))
    File.ln_s!(Path.join(c.home, "nowhere"), c.unit)
    assert ServeControl.install(deps(c, [])) == 1
    assert {:ok, %File.Stat{type: :symlink}} = File.lstat(c.unit)
    assert [^words, "  " <> action] = said()
    assert action =~ "move that file away"

    File.rm!(c.unit)
    big = Plan.unit_text("/old/ncode", 60) <> String.duplicate("#\n", 40_000)
    File.write!(c.unit, big)
    assert ServeControl.install(deps(c, [])) == 1
    assert File.read!(c.unit) == big
    assert [^words, "  " <> _action] = said()
    refute_received {:run, _, _}
  end

  test "a failed enable puts the previous unit and its enablement back, exit 1", c do
    previous = own_unit!(c)
    run = runner(self(), [enabled_answer("enabled", 0), enable_now_fails()])
    assert ServeControl.install(deps(c, run: run, write: traced_write(self()))) == 1
    assert File.read!(c.unit) == previous
    trace = runs()
    assert {"systemctl", ["--user", "is-enabled", "ncode.service"]} in trace
    refute Enum.any?(trace, &match?({"sh", _}, &1))

    # disable --now, then the previous file, then the reload, then enable
    # again, then linger off (it was off before this attempt)
    assert after_enable(trace) == [
             {"systemctl", ["--user", "enable", "--now", "ncode.service"]},
             {"systemctl", ["--user", "disable", "--now", "ncode.service"]},
             {"write", ["ncode.service"]},
             {"systemctl", ["--user", "daemon-reload"]},
             {"systemctl", ["--user", "enable", "ncode.service"]},
             {"loginctl", ["disable-linger", "1000"]}
           ]

    refute File.exists?(Path.join(c.state, "serve_install.json"))
    text = Enum.join(said(), "\n")
    assert text =~ "systemctl --user enable --now ncode.service failed"
    assert text =~ "the previous unit is back"

    # previously disabled: taken back out, and not enabled again
    run = runner(self(), [enabled_answer("disabled", 1), enable_now_fails()])
    assert ServeControl.install(deps(c, run: run, write: traced_write(self()))) == 1
    assert File.read!(c.unit) == previous

    assert after_enable(runs()) == [
             {"systemctl", ["--user", "enable", "--now", "ncode.service"]},
             {"systemctl", ["--user", "disable", "--now", "ncode.service"]},
             {"write", ["ncode.service"]},
             {"systemctl", ["--user", "daemon-reload"]},
             {"loginctl", ["disable-linger", "1000"]}
           ]

    assert Enum.join(said(), "\n") =~ "the previous unit is back"
  end

  test "a failed enable with no previous unit leaves neither unit nor enablement", c do
    assert ServeControl.install(deps(c, run: runner(self(), [enable_now_fails()]))) == 1
    refute File.exists?(c.unit)
    trace = runs()
    refute Enum.any?(trace, &match?({"systemctl", ["--user", "is-enabled", _]}, &1))

    # disable --now, then (the file removed) the reload, then linger off;
    # never enable
    assert after_enable(trace) == [
             {"systemctl", ["--user", "enable", "--now", "ncode.service"]},
             {"systemctl", ["--user", "disable", "--now", "ncode.service"]},
             {"systemctl", ["--user", "daemon-reload"]},
             {"loginctl", ["disable-linger", "1000"]}
           ]

    assert Enum.join(said(), "\n") =~ "nothing of it is left"
  end

  test "an enablement it cannot read changes nothing, and a failed restore is said", c do
    previous = own_unit!(c)

    # "masked", and "enabled" with a status that disagrees: refused before
    # linger, the write or any systemctl change
    for answer <- [enabled_answer("masked", 1), enabled_answer("enabled", 1)] do
      assert ServeControl.install(deps(c, run: runner(self(), [answer]))) == 1
      assert File.read!(c.unit) == previous
      refute_received {:run, "loginctl", _}
      refute_received {:run, "systemctl", ["--user", "daemon-reload"]}
      refute_received {:run, "systemctl", ["--user", "enable", "--now", _]}
      assert Enum.join(said(), "\n") =~ "could not tell whether"
    end

    run =
      runner(self(), [
        enabled_answer("enabled", 0),
        enable_now_fails(),
        {&match?({"systemctl", ["--user", "enable", "ncode.service"]}, &1), {"Failed\n", 1}}
      ])

    assert ServeControl.install(deps(c, run: run)) == 1
    assert Enum.join(said(), "\n") =~ "putting the previous unit back failed too"
  end

  test "a serve that never gets ready under systemd: unit back out, log lines shown, exit 1", c do
    log = Path.join(c.state, "serve.log")
    File.write!(log, "an older run\n")

    # this launch writes its refusal to serve.log
    enable =
      {&match?({"systemctl", ["--user", "enable", "--now", _]}, &1),
       fn ->
         File.write!(log, "boot\nrefused: the desktop is open\n", [:append])
         {"", 0}
       end}

    probe = sequence([:stopped, :stopped])
    assert ServeControl.install(deps(c, probe: probe, run: runner(self(), [enable]))) == 1
    refute File.exists?(c.unit)
    assert_received {:run, "systemctl", ["--user", "disable", "--now", "ncode.service"]}
    text = Enum.join(said(), "\n")
    assert text =~ "refused: the desktop is open"
    refute text =~ "an older run"
    assert text =~ "did not become ready"
    assert text =~ "The last lines of its log are above"
  end

  test "a serve systemd had to restart, or whose unit failed with no restart, fails the install at once",
       c do
    for state <- [unit_state("activating", "1"), unit_state("failed", "0")] do
      probe = sequence([:stopped, :stopped])
      assert ServeControl.install(deps(c, probe: probe, run: runner(self(), [state]))) == 1
      refute_received {:wait, _}
      refute File.exists?(c.unit)
      assert_received {:run, "systemctl", ["--user", "disable", "--now", "ncode.service"]}
      assert Enum.join(said(), "\n") =~ "stopped before it was ready under systemd"
    end
  end

  test "under systemd, ready means systemd's MainPID is the pid that answered", c do
    probe = sequence([:stopped, {:running, %{pid: 8}}])
    assert ServeControl.install(deps(c, probe: probe, run: runner(self(), [main_pid("7")]))) == 1
    refute_received {:signal, _}
    assert_received {:run, "systemctl", ["--user", "disable", "--now", "ncode.service"]}
    refute File.exists?(c.unit)
    assert Enum.join(said(), "\n") =~ "did not become ready under systemd"
  end

  test "readiness is asked again until the serve answers", c do
    probe = sequence([:stopped, :stopped, {:running, %{pid: 7}}])
    assert ServeControl.install(deps(c, probe: probe, run: runner(self(), [main_pid("7")]))) == 0
    assert_received {:wait, 250}
    refute_received {:wait, _}
  end

  test "an install record that cannot be written takes the systemd service back out", c do
    write = fn path, text, mode ->
      if Path.basename(path) == "serve_install.json" do
        {:error, :eacces}
      else
        File.write!(path, text)
        File.chmod!(path, mode)
        :ok
      end
    end

    # No record before: it is published with `create` (round 2), so both
    # fail it.
    assert ServeControl.install(
             deps(c, write: write, create: write, run: runner(self(), [main_pid("7")]))
           ) == 1

    assert_received {:run, "systemctl", ["--user", "disable", "--now", "ncode.service"]}
    refute File.exists?(c.unit)
    refute File.exists?(Path.join(c.state, "serve_install.json"))
    assert Enum.join(said(), "\n") =~ "so the systemd service was taken back out."

    # the undo fails too: never claimed, and the unit to check is named
    run =
      runner(self(), [
        main_pid("7"),
        {&match?({"systemctl", ["--user", "disable", "--now", _]}, &1), {"Failed\n", 1}}
      ])

    assert ServeControl.install(deps(c, write: write, create: write, run: run)) == 1
    text = Enum.join(said(), "\n")
    refute text =~ "was taken back out"
    assert text =~ "taking the systemd service back out could not be confirmed"

    assert text =~
             "Check ~/.config/systemd/user/ncode.service and systemctl --user status ncode.service."
  end

  test "linger refused falls back to nohup and an @reboot line, keeping the user's crontab", c do
    run =
      runner(self(), [
        linger_refused(),
        {&match?({"crontab", ["-l"]}, &1), {"0 * * * * backup", 0}},
        crontab_capture(self())
      ])

    assert ServeControl.install(deps(c, run: run)) == 0
    assert_received {:cron, table}
    assert String.starts_with?(table, "@reboot #{c.bin} serve --foreground >>")
    assert String.ends_with?(table, " 2>&1 # ncode serve\n0 * * * * backup\n")
    assert table =~ "# ncode serve\n"
    assert_received {:run, "sh", ["-c", script, bin, _out]}
    assert script =~ "setsid"
    assert bin == c.bin
    refute File.exists?(c.unit)
    assert record(c)["method"] == "nohup"
    assert record(c)["cron"] == true
    assert staging(c) == []
    assert Enum.join(said(), "\n") =~ "linger"
    listed = runner(self(), [{&match?({"crontab", ["-l"]}, &1), {table, 0}}])
    assert ServeControl.persistence(7, deps(c, run: listed)) == "cron"
    assert ServeControl.persistence(7, deps(c, [])) == "session"
  end

  test "an unreadable crontab is left alone and said so", c do
    run =
      runner(self(), [
        {&match?({"systemctl", _}, &1), {"Failed to connect to bus\n", 1}},
        {&match?({"crontab", ["-l"]}, &1), {"crontab: permission denied\n", 1}},
        {&match?({"crontab", [_file]}, &1), fn -> flunk("the crontab must not be written") end}
      ])

    assert ServeControl.install(deps(c, run: run)) == 0
    assert Enum.join(said(), "\n") =~ "will not start again after a reboot"
  end

  test "a systemd install removes an earlier @reboot line of ours", c do
    ours = Plan.cron_line(c.bin, Path.join(c.state, "serve.out"))

    run =
      runner(self(), [
        main_pid("7"),
        {&match?({"crontab", ["-l"]}, &1), {"MAILTO=me\n" <> ours <> "\n", 0}},
        crontab_capture(self())
      ])

    assert ServeControl.install(deps(c, run: run)) == 0
    assert_received {:cron, "MAILTO=me\n"}
  end

  test "an @reboot line of ours that cannot be removed fails a systemd install and says so", c do
    ours = Plan.cron_line(c.bin, Path.join(c.state, "serve.out"))

    run =
      runner(self(), [
        main_pid("7"),
        {&match?({"crontab", ["-l"]}, &1), {ours <> "\n", 0}},
        {&match?({"crontab", [_file]}, &1), {"crontab: cannot write\n", 1}}
      ])

    assert ServeControl.install(deps(c, run: run)) == 1
    assert File.exists?(c.unit)
    assert record(c)["method"] == "systemd"
    assert record(c)["cron"] == true
    assert staging(c) == []

    # T14-F9/F40: the exact line ncode wrote, never a suffix to delete by
    assert {[], err} = streams()

    assert err == [
             "ncode: ncode serve runs as a systemd user service, but its earlier @reboot line could not be removed from your crontab.",
             "  With crontab -e, remove only this line: #{ours}"
           ]

    refute Enum.join(err, "\n") =~ "ending in"
  end

  test "a crontab it cannot list fails a systemd install even with no earlier record", c do
    refute File.exists?(Path.join(c.state, "serve_install.json"))

    run =
      runner(self(), [
        main_pid("7"),
        {&match?({"crontab", ["-l"]}, &1), {"crontab: permission denied\n", 1}},
        {&match?({"crontab", [_file]}, &1), fn -> flunk("the crontab must not be written") end}
      ])

    assert ServeControl.install(deps(c, run: run)) == 1
    assert File.exists?(c.unit)
    refute_received {:run, "systemctl", ["--user", "disable", "--now", _]}
    assert record(c)["method"] == "systemd"
    assert record(c)["cron"] == true

    # T14-F9/F40: an unreadable listing is never said to hold a line, and the
    # advice names only the exact line ncode writes
    ours = Plan.cron_line(c.bin, Path.join(c.state, "serve.out"))
    assert {[], err} = streams()

    assert err == [
             "ncode: ncode serve runs as a systemd user service, but ncode could not read your crontab, so it could not check it for an earlier @reboot line of ncode serve.",
             "  If crontab -l shows it, remove only this line with crontab -e: #{ours}"
           ]

    refute Enum.join(err, "\n") =~ "ending in"
  end

  test "a staging path that already exists is never overwritten or removed", c do
    taken = Path.join(c.state, ".crontab.taken")
    File.write!(taken, "someone else's file\n")

    run =
      runner(self(), [
        linger_refused(),
        {&match?({"crontab", ["-l"]}, &1), {"", 0}},
        {&match?({"crontab", [_file]}, &1), fn -> flunk("the crontab must not be written") end}
      ])

    assert ServeControl.install(deps(c, run: run, crontab_name: fn -> ".crontab.taken" end)) == 0
    assert File.read!(taken) == "someone else's file\n"
    assert record(c)["cron"] == false
    assert Enum.join(said(), "\n") =~ "will not start again after a reboot"
  end

  test "a nohup install disables and removes our unit, never the user's", c do
    own_unit!(c)

    assert ServeControl.install(
             deps(c, run: runner(self(), [enabled_answer("enabled", 0), linger_refused()]))
           ) == 0

    assert_received {:run, "systemctl", ["--user", "disable", "--now", "ncode.service"]}
    refute File.exists?(c.unit)
    assert record(c)["method"] == "nohup"

    # A failing disable --now still removes the file: the file is what starts it at boot.
    own_unit!(c)

    run =
      runner(self(), [
        enabled_answer("enabled", 0),
        linger_refused(),
        {&match?({"systemctl", ["--user", "disable", "--now", _]}, &1), {"Failed\n", 1}}
      ])

    assert ServeControl.install(deps(c, run: run)) == 0
    refute File.exists?(c.unit)

    File.write!(c.unit, "[Unit]\nDescription=mine\n")

    no_systemd = fn
      "systemctl" -> nil
      name -> "/usr/bin/" <> name
    end

    assert ServeControl.install(deps(c, find: no_systemd)) == 0
    assert File.read!(c.unit) == "[Unit]\nDescription=mine\n"
  end

  test "a unit of ours that cannot be removed stops a nohup install before the crontab", c do
    own_unit!(c)
    dir = Path.dirname(c.unit)
    File.chmod!(dir, 0o500)
    on_exit(fn -> File.chmod(dir, 0o700) end)

    assert ServeControl.install(
             deps(c, run: runner(self(), [enabled_answer("enabled", 0), linger_refused()]))
           ) == 1

    assert File.exists?(c.unit)
    refute_received {:run, "crontab", _}
    refute_received {:run, "sh", _}

    # Round 3 (B4): the words say the unit was disabled first and what
    # status shows (the full sentences are pinned by the round 3 test).
    assert {[], [message, action]} = streams()

    assert message =~
             "~/.config/systemd/user/ncode.service could not be removed; ncode disabled it first"

    assert action == "  Remove that file, then run ncode serve install again."

    File.chmod!(dir, 0o700)
  end

  test "a crontab that would pass 64 KiB is not written", c do
    # One 65,500-byte comment line (Q-13.2): the listing fits the 64 KiB read,
    # the table with our line does not, so Plan.installable_cron?/2 refuses it.
    big = "#" <> String.duplicate("x", 65_498) <> "\n"

    run =
      runner(self(), [
        linger_refused(),
        {&match?({"crontab", ["-l"]}, &1), {big, 0}},
        {&match?({"crontab", [_file]}, &1), fn -> flunk("the crontab must not be written") end}
      ])

    assert ServeControl.install(deps(c, run: run)) == 0
    assert record(c)["cron"] == false
    assert Enum.join(said(), "\n") =~ "will not start again after a reboot"
  end

  test "a nohup install whose serve does not start keeps its boot path and says so, exit 1", c do
    run = runner(self(), [linger_refused(), {&match?({"crontab", ["-l"]}, &1), {"", 0}}])

    assert ServeControl.install(
             deps(c,
               run: run,
               probe: sequence([:stopped, :stopped]),
               liveness: fn 7, _ms -> :alive end
             )
           ) == 1

    assert record(c)["method"] == "nohup"
    assert record(c)["cron"] == true
    text = Enum.join(said(), "\n")
    assert text =~ "did not start within 60 s"
    assert text =~ "is installed (nohup, @reboot in your crontab) but did not start now"
    refute text =~ "runs in the background (nohup)"
  end

  test "install refuses a Mac, an odd path, and a serve that runs, does not answer or cannot be checked",
       c do
    assert ServeControl.install(deps(c, platform: :macos)) == 1
    assert ServeControl.install(deps(c, bin: "/home/my dir/ncode")) == 1
    assert ServeControl.install(deps(c, probe: fn -> {:running, %{pid: 9}} end)) == 1
    assert ServeControl.install(deps(c, probe: fn -> {:unreachable, %{pid: 9}} end)) == 1

    assert ServeControl.install(
             deps(c, probe: fn -> {:incompatible, %{pid: nil, version: nil}} end)
           ) ==
             1

    assert ServeControl.install(deps(c, probe: fn -> :unknown end)) == 1
    refute_received {:run, _, _}
    text = Enum.join(said(), "\n")
    assert text =~ "ncode serve version unknown (pid unknown) speaks another protocol"
    assert text =~ "ncode serve could not locate its runtime folder; check HOME."
  end

  # updates lane round 13 (R3-14.3): `ncode serve stop` never ends process 1
  # (a serve that is a container's first process publishes it), so install
  # and start never send such a serve there: they say to stop it where it
  # runs, with no signal and no systemctl call. Any other pid keeps its
  # `ncode serve stop` words.
  @tag :r13
  test "install and start never send a serve of process 1 to ncode serve stop", c do
    elsewhere =
      "stop it where it runs (if it is a container's first process, stop that container), then try again."

    cases = [
      {&ServeControl.install/1, {:running, %{pid: 1}},
       "ncode: ncode serve is already running (pid 1); " <> elsewhere},
      {&ServeControl.install/1, {:unreachable, %{pid: 1}},
       "ncode: ncode serve (pid 1) does not answer; " <> elsewhere},
      {&ServeControl.start/1, {:unreachable, %{pid: 1}},
       "ncode: ncode serve (pid 1) does not answer; " <> elsewhere},
      {&ServeControl.install/1, {:running, %{pid: 9}},
       "ncode: ncode serve is already running (pid 9); stop it with ncode serve stop first."},
      {&ServeControl.install/1, {:unreachable, %{pid: 9}},
       "ncode: ncode serve (pid 9) does not answer; run ncode serve stop, then try again."},
      {&ServeControl.start/1, {:unreachable, %{pid: 9}},
       "ncode: ncode serve (pid 9) does not answer; run ncode serve stop, then try again."}
    ]

    for {command, probe, words} <- cases do
      assert command.(deps(c, platform: :linux, probe: fn -> probe end)) == 1
      assert said() == [words]
      if match?({_, %{pid: 1}}, probe), do: refute(words =~ "ncode serve stop")
      assert runs() == []
      refute_received {:signal, _}
      refute_received {:liveness, _}
    end
  end

  test "a serve of another protocol keeps each known field, says unknown for each missing one, and is never sent to ncode serve stop",
       c do
    cases = [
      {%{pid: nil, version: "0.9.0"}, "version 0.9.0", "pid unknown"},
      {%{pid: 8, version: nil}, "version unknown", "pid 8"},
      {%{pid: nil, version: nil}, "version unknown", "pid unknown"}
    ]

    for {probe, version, pid} <- cases do
      other = fn -> {:incompatible, probe} end

      assert ServeControl.status(deps(c, probe: other)) == 1

      assert Enum.join(said(), "\n") =~
               "ncode serve: #{version} runs, with another protocol (#{pid})"

      for command <- [&ServeControl.start/1, &ServeControl.install/1] do
        assert command.(deps(c, probe: other)) == 1
        text = Enum.join(said(), "\n")
        assert text =~ "ncode serve #{version} (#{pid}) speaks another protocol"
        refute text =~ "ncode serve stop"
      end
    end

    refute_received {:run, "sh", _}
    refute_received {:signal, _}
  end

  # -- the installer transaction (pass 89a Gate C installer lane) ------------------

  # A `write` or `create` stub that puts each call into the run trace as
  # {tag, [file name]} and answers by `script.(name, nth)`: `:publish` writes
  # the file (`create` only where nothing is), `{:publish, answer}` writes it
  # and answers `answer`, anything else is the answer and writes nothing.
  defp scripted(test, tag, script) do
    counter = start_supervised!(Supervisor.child_spec({Agent, fn -> %{} end}, id: make_ref()))

    fn path, text, mode ->
      name = Path.basename(path)

      nth =
        Agent.get_and_update(counter, fn seen ->
          n = Map.get(seen, name, 0) + 1
          {n, Map.put(seen, name, n)}
        end)

      send(test, {:run, tag, [name]})

      case script.(name, nth) do
        :publish ->
          File.write!(path, text, if(tag == "create", do: [:exclusive], else: []))
          File.chmod!(path, mode)
          :ok

        {:publish, answer} ->
          File.write!(path, text)
          File.chmod!(path, mode)
          answer

        answer ->
          answer
      end
    end
  end

  # A probe that answers :stopped first (install's own check), then runs
  # `then` and answers what it answers.
  defp probe_then(then) do
    calls = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

    fn ->
      case Agent.get_and_update(calls, &{&1, &1 + 1}) do
        0 -> :stopped
        _later -> then.()
      end
    end
  end

  defp record_bytes(c), do: File.read!(Path.join(c.state, "serve_install.json"))
  defp crontab_calls(trace), do: Enum.filter(trace, &match?({"crontab", _}, &1))

  test "T14-F1: a unit the user replaced while install waited is never written over or removed",
       c do
    mine = "[Unit]\nDescription=mine\n"

    replace =
      {&match?({"systemctl", ["--user", "enable", "--now", _]}, &1),
       fn ->
         File.write!(c.unit, mine)
         {"Failed\n", 1}
       end}

    # An earlier unit of ours, enabled: its bytes never go over mine, and it
    # is not enabled again, since its file is not back.
    own_unit!(c)
    run = runner(self(), [enabled_answer("enabled", 0), replace])
    assert ServeControl.install(deps(c, run: run, write: traced_write(self()))) == 1
    assert File.read!(c.unit) == mine
    trace = after_enable(runs())
    refute {"write", ["ncode.service"]} in trace
    refute {"systemctl", ["--user", "enable", "ncode.service"]} in trace
    assert {"systemctl", ["--user", "disable", "--now", "ncode.service"]} in trace
    {[], err} = streams()
    text = Enum.join(err, "\n")
    assert text =~ "putting the previous unit back failed too"
    assert text =~ "~/.config/systemd/user/ncode.service changed meanwhile and was left as it is"
    assert text =~ "the previous unit was left disabled"

    # No earlier unit: mine is never removed.
    File.rm!(c.unit)
    assert ServeControl.install(deps(c, run: runner(self(), [replace]))) == 1
    assert File.read!(c.unit) == mine
    assert Enum.join(said(), "\n") =~ "changed meanwhile and was left as it is"
  end

  test "T14-F1: a unit that changed between install's read and its write is never written, and linger goes back",
       c do
    mine = "[Unit]\nDescription=mine\n"

    # Linger is the last step before the write: the file changes there.
    linger_then_mine =
      {&match?({"loginctl", ["enable-linger", _]}, &1),
       fn ->
         File.mkdir_p!(Path.dirname(c.unit))
         File.write!(c.unit, mine)
         {"", 0}
       end}

    for earlier <- [:none, :own] do
      answers =
        if earlier == :own do
          own_unit!(c)
          [enabled_answer("enabled", 0), linger_then_mine]
        else
          _ = File.rm(c.unit)
          [linger_then_mine]
        end

      assert ServeControl.install(deps(c, run: runner(self(), answers))) == 1
      assert File.read!(c.unit) == mine
      trace = runs()
      refute {"systemctl", ["--user", "daemon-reload"]} in trace
      refute Enum.any?(trace, &match?({"systemctl", ["--user", "enable" | _]}, &1))
      assert {"loginctl", ["disable-linger", "1000"]} in trace
      refute File.exists?(Path.join(c.state, "serve_install.json"))

      assert streams() ==
               {[],
                [
                  "ncode: ~/.config/systemd/user/ncode.service changed while ncode serve install ran, so it was left as it is and ncode serve is not installed.",
                  "  Check that file, then run ncode serve install again."
                ]}
    end

    # Absent when read, there when published: `create` answers it exists,
    # and the file stays.
    File.rm!(c.unit)

    create = fn path, _text, _mode ->
      File.write!(path, mine)
      {:error, {:pre_publication, :eexist}}
    end

    assert ServeControl.install(deps(c, create: create)) == 1
    assert File.read!(c.unit) == mine
    assert Enum.join(said(), "\n") =~ "changed while ncode serve install ran"

    # The default `create` publishes only where nothing is.
    File.write!(Path.join(c.state, "taken"), "mine\n")
    d = ServeControl.deps(home: c.home)
    assert {:error, _} = d.create.(Path.join(c.state, "taken"), "ours\n", 0o644)
    assert File.read!(Path.join(c.state, "taken")) == "mine\n"
    assert d.create.(Path.join(c.state, "free"), "ours\n", 0o644) == :ok
    assert File.read!(Path.join(c.state, "free")) == "ours\n"
  end

  test "T14-F2: the earlier unit is enabled again only once its file is back and the reload worked",
       c do
    previous = own_unit!(c)

    # The rollback's write fails: the failed new unit is never enabled.
    write =
      scripted(self(), "write", fn
        "ncode.service", 2 -> {:error, {:pre_publication, :eio}}
        _name, _nth -> :publish
      end)

    run = runner(self(), [enabled_answer("enabled", 0), enable_now_fails()])
    assert ServeControl.install(deps(c, run: run, write: write)) == 1
    refute File.read!(c.unit) == previous
    trace = after_enable(runs())
    assert {"write", ["ncode.service"]} in trace
    refute {"systemctl", ["--user", "enable", "ncode.service"]} in trace
    {[], err} = streams()
    text = Enum.join(err, "\n")
    assert text =~ "putting the previous unit back failed too"
    assert text =~ "the previous unit file could not be written back"
    assert text =~ "the previous unit was left disabled"

    # The rollback's reload fails: not enabled again either.
    File.write!(c.unit, previous)
    reload = sequence([{"", 0}, {"Failed\n", 1}])

    run =
      runner(self(), [
        enabled_answer("enabled", 0),
        enable_now_fails(),
        {&match?({"systemctl", ["--user", "daemon-reload"]}, &1), reload}
      ])

    assert ServeControl.install(deps(c, run: run, write: traced_write(self()))) == 1
    assert File.read!(c.unit) == previous
    refute {"systemctl", ["--user", "enable", "ncode.service"]} in after_enable(runs())
    text = Enum.join(said(), "\n")
    assert text =~ "systemctl --user daemon-reload failed"
    assert text =~ "the previous unit was left disabled"
  end

  test "linger is turned off again only when this attempt turned it on, and linger left on is said",
       c do
    show = {"loginctl", ["show-user", "1000", "-p", "Linger"]}
    enable_linger = {"loginctl", ["enable-linger", "1000"]}

    cases = [
      {{"Linger=yes\n", 0}, false, "; nothing of it is left."},
      {{"Failed to get user: User ID 1000 is not logged in or lingering\n", 1}, false,
       "; its unit is gone; linger stays on for your user (ncode could not tell whether it was on before; loginctl disable-linger 1000 turns it off)."},
      {{"Linger=no\n", 0}, true, "; nothing of it is left."}
    ]

    for {answer, turned_off?, words} <- cases do
      run = runner(self(), [linger_was(answer), enable_now_fails()])
      assert ServeControl.install(deps(c, run: run)) == 1
      trace = runs()
      # read before linger is turned on
      assert Enum.find_index(trace, &(&1 == show)) <
               Enum.find_index(trace, &(&1 == enable_linger))

      assert {"loginctl", ["disable-linger", "1000"]} in trace == turned_off?
      assert Enum.join(said(), "\n") =~ words
      refute File.exists?(c.unit)
    end

    # Off before, and turning it off again fails: said, with the command.
    run =
      runner(self(), [
        enable_now_fails(),
        {&match?({"loginctl", ["disable-linger", _]}, &1), {"Access denied\n", 1}}
      ])

    assert ServeControl.install(deps(c, run: run)) == 1

    assert Enum.join(said(), "\n") =~
             "; its unit is gone; linger stays on for your user (loginctl disable-linger 1000 turns it off)."
  end

  test "T14-F4/F12: a record whose publication happened is written; one that was not is put back as it was",
       c do
    path = Path.join(c.state, "serve_install.json")

    # Only its fsync failed: written, installed, exit 0. (An absent record is
    # published with `create`, round 2; a present one with `write`: both are
    # this script, counted together.)
    write =
      scripted(self(), "write", fn
        "serve_install.json", _nth -> {:publish, {:error, {:post_publication, :eio}}}
        _name, _nth -> :publish
      end)

    assert ServeControl.install(
             deps(c, run: runner(self(), [main_pid("7")]), write: write, create: write)
           ) == 0

    assert record(c)["method"] == "systemd"
    assert File.exists?(c.unit)
    refute_received {:run, "systemctl", ["--user", "disable", "--now", _]}
    File.rm!(c.unit)

    # Published, then a failure: the earlier record's bytes are back, and the
    # unit is taken back out.
    earlier = ~s({"method":"nohup","cron":true,"linger":false})
    File.write!(path, earlier)

    published_then_failed = fn ->
      scripted(self(), "write", fn
        "serve_install.json", 1 -> {:publish, {:error, :eio}}
        _name, _nth -> :publish
      end)
    end

    install = fn write ->
      ServeControl.install(
        deps(c, run: runner(self(), [main_pid("7")]), write: write, create: write)
      )
    end

    assert install.(published_then_failed.()) == 1
    assert record_bytes(c) == earlier
    refute File.exists?(c.unit)
    assert Enum.join(said(), "\n") =~ "so the systemd service was taken back out."

    # No earlier record: the one this attempt published is removed.
    File.rm!(path)
    assert install.(published_then_failed.()) == 1
    refute File.exists?(path)
    assert Enum.join(said(), "\n") =~ "so the systemd service was taken back out."

    # The earlier record cannot be put back: said, with the file to check.
    File.write!(path, earlier)

    write =
      scripted(self(), "write", fn
        "serve_install.json", 1 -> {:publish, {:error, :eio}}
        "serve_install.json", _nth -> {:error, {:pre_publication, :eio}}
        _name, _nth -> :publish
      end)

    assert install.(write) == 1
    refute record_bytes(c) == earlier
    refute File.exists?(c.unit)

    assert streams() ==
             {[],
              [
                "ncode: ncode serve could not write its install record in #{c.state}; the systemd service was taken back out, but the record there could not be put back as it was.",
                "  Check #{path}; ncode serve status shows what it says now."
              ]}
  end

  test "D22/F39: a switch from cron whose record cannot be written keeps the @reboot line and the earlier record",
       c do
    path = Path.join(c.state, "serve_install.json")
    earlier = ~s({"method":"nohup","cron":true,"linger":false})
    File.write!(path, earlier)
    ours = Plan.cron_line(c.bin, Path.join(c.state, "serve.out"))
    listing = {&match?({"crontab", ["-l"]}, &1), {"MAILTO=me\n" <> ours <> "\n", 0}}

    write =
      scripted(self(), "write", fn
        "serve_install.json", _nth -> {:error, {:pre_publication, :enospc}}
        _name, _nth -> :publish
      end)

    run = runner(self(), [main_pid("7"), listing, crontab_capture(self())])
    assert ServeControl.install(deps(c, run: run, write: write)) == 1
    assert crontab_calls(runs()) == []
    refute_received {:cron, _}
    assert record_bytes(c) == earlier
    refute File.exists?(c.unit)
    assert Enum.join(said(), "\n") =~ "so the systemd service was taken back out."

    running = fn -> {:running, %{pid: 7, started_at: "t", version: "v", socket: "s"}} end
    assert ServeControl.status(deps(c, probe: running)) == 0
    assert "Installed: nohup, and @reboot in your crontab" in said()

    # The record written, the line goes after it.
    installed = {&match?({"crontab", [file]} when file != "-l", &1), {"", 0}}
    run = runner(self(), [main_pid("7"), listing, installed])
    assert ServeControl.install(deps(c, run: run, write: traced_write(self()))) == 0
    trace = runs()
    record_at = Enum.find_index(trace, &(&1 == {"write", ["serve_install.json"]}))
    cron_at = Enum.find_index(trace, &match?({"crontab", [file]} when file != "-l", &1))
    assert is_integer(record_at) and is_integer(cron_at) and record_at < cron_at
    assert record(c)["method"] == "systemd"
    assert record(c)["cron"] == false
  end

  test "a crontab that changed after it was listed is never replaced", c do
    ours = Plan.cron_line(c.bin, Path.join(c.state, "serve.out"))

    # Switching to systemd: the line stays, and the words name it exactly.
    listings = sequence([{ours <> "\n", 0}, {ours <> "\n0 1 * * * mine\n", 0}])

    run =
      runner(self(), [
        main_pid("7"),
        {&match?({"crontab", ["-l"]}, &1), listings},
        {&match?({"crontab", [file]} when file != "-l", &1),
         fn -> flunk("the crontab must not be written") end}
      ])

    assert ServeControl.install(deps(c, run: run)) == 1
    assert record(c)["method"] == "systemd"
    assert record(c)["cron"] == true
    assert staging(c) == []

    assert streams() ==
             {[],
              [
                "ncode: ncode serve runs as a systemd user service, but your crontab changed while ncode serve install ran, so its earlier @reboot line was left there.",
                "  With crontab -e, remove only this line: #{ours}"
              ]}

    # The nohup fallback (over the unit installed above, enabled): no
    # @reboot line, and said.
    listings = sequence([{"0 * * * * backup\n", 0}, {"0 * * * * backup\n1 * * * * new\n", 0}])

    run =
      runner(self(), [
        enabled_answer("enabled", 0),
        linger_refused(),
        {&match?({"crontab", ["-l"]}, &1), listings},
        {&match?({"crontab", [file]} when file != "-l", &1),
         fn -> flunk("the crontab must not be written") end}
      ])

    assert ServeControl.install(deps(c, run: run)) == 0
    assert record(c)["method"] == "nohup"
    assert record(c)["cron"] == false
    refute File.exists?(c.unit)
    assert staging(c) == []
    assert Enum.join(said(), "\n") =~ "will not start again after a reboot"
  end

  # T15-F1/F5, C17, D24: a signal is taken only between forward steps; before
  # the record it takes the attempt back out; the commit and every rollback
  # run to their end; the exit code is the signal's.
  test "D24/T15-F1: a signal after the unit was written takes it back out before anything starts",
       c do
    previous = own_unit!(c)

    write =
      scripted(self(), "write", fn
        "ncode.service", 1 ->
          send(self(), {:shutdown_signal, :sigterm})
          :publish

        _name, _nth ->
          :publish
      end)

    run = runner(self(), [enabled_answer("enabled", 0)])
    assert ServeControl.install(deps(c, run: run, write: write)) == 143
    assert File.read!(c.unit) == previous
    trace = runs()
    refute Enum.any?(trace, &match?({"systemctl", ["--user", "enable", "--now", _]}, &1))

    # the unit back, the manager's view, linger; the earlier enablement was
    # never changed before `enable --now`, so it is kept as it was: neither
    # disabled nor enabled again (round 3, B1)
    assert Enum.drop_while(trace, &(&1 != {"write", ["ncode.service"]})) == [
             {"write", ["ncode.service"]},
             {"write", ["ncode.service"]},
             {"systemctl", ["--user", "daemon-reload"]},
             {"loginctl", ["disable-linger", "1000"]}
           ]

    refute File.exists?(Path.join(c.state, "serve_install.json"))

    assert streams() ==
             {[],
              [
                "ncode: SIGTERM stopped ncode serve install before it finished, so ncode serve is not installed; the previous unit is back.",
                "  Run ncode serve install again to install it."
              ]}

    # No earlier unit: the one it published is removed again.
    File.rm!(c.unit)

    create =
      scripted(self(), "create", fn _name, _nth ->
        send(self(), {:shutdown_signal, :sigterm})
        :publish
      end)

    assert ServeControl.install(deps(c, create: create)) == 143
    refute File.exists?(c.unit)
    refute Enum.any?(runs(), &match?({"systemctl", ["--user", "enable" | _]}, &1))
  end

  test "C17: SIGHUP while install waits for the serve takes the unit back out and leaves cron and the record",
       c do
    previous = own_unit!(c)
    path = Path.join(c.state, "serve_install.json")
    earlier = ~s({"method":"nohup","cron":true,"linger":false})
    File.write!(path, earlier)
    ours = Plan.cron_line(c.bin, Path.join(c.state, "serve.out"))

    probe =
      probe_then(fn ->
        send(self(), {:shutdown_signal, :sighup})
        {:running, %{pid: 7}}
      end)

    run =
      runner(self(), [
        enabled_answer("enabled", 0),
        main_pid("7"),
        {&match?({"crontab", ["-l"]}, &1), {ours <> "\n", 0}}
      ])

    assert ServeControl.install(deps(c, run: run, probe: probe, write: traced_write(self()))) ==
             129

    assert File.read!(c.unit) == previous
    assert record_bytes(c) == earlier
    trace = runs()
    assert crontab_calls(trace) == []

    assert after_enable(trace) == [
             {"systemctl", ["--user", "enable", "--now", "ncode.service"]},
             {"systemctl", ["--user", "disable", "--now", "ncode.service"]},
             {"write", ["ncode.service"]},
             {"systemctl", ["--user", "daemon-reload"]},
             {"systemctl", ["--user", "enable", "ncode.service"]},
             {"loginctl", ["disable-linger", "1000"]}
           ]

    assert hd(elem(streams(), 1)) ==
             "ncode: SIGHUP stopped ncode serve install before it finished, so ncode serve is not installed; the previous unit is back."
  end

  test "a signal at the commit's boundary takes the attempt back out; one during the commit lets it finish",
       c do
    ours = Plan.cron_line(c.bin, Path.join(c.state, "serve.out"))
    listing = {&match?({"crontab", ["-l"]}, &1), {ours <> "\n", 0}}

    # Ready, and a signal came with the last answer: back out, no record, no
    # crontab change.
    ready_then_signal =
      {&match?({"systemctl", ["--user", "show", "-p", "MainPID", "--value", _]}, &1),
       fn ->
         send(self(), {:shutdown_signal, :sigterm})
         {"7\n", 0}
       end}

    assert ServeControl.install(deps(c, run: runner(self(), [ready_then_signal, listing]))) ==
             143

    refute File.exists?(c.unit)
    refute File.exists?(Path.join(c.state, "serve_install.json"))
    trace = runs()
    assert crontab_calls(trace) == []
    assert {"systemctl", ["--user", "disable", "--now", "ncode.service"]} in trace
    assert hd(elem(streams(), 1)) =~ "SIGTERM stopped ncode serve install before it finished"

    # A signal while the record is written: the record, then the earlier
    # line, then the signal's code; nothing is taken back out.
    write =
      scripted(self(), "write", fn
        "serve_install.json", 1 ->
          send(self(), {:shutdown_signal, :sigterm})
          :publish

        _name, _nth ->
          :publish
      end)

    # No record before: published with `create` (round 2), this same script.
    run = runner(self(), [main_pid("7"), listing, crontab_capture(self())])
    assert ServeControl.install(deps(c, run: run, write: write, create: write)) == 143
    assert_received {:cron, ""}
    assert record(c)["method"] == "systemd"
    assert File.exists?(c.unit)
    refute {"systemctl", ["--user", "disable", "--now", "ncode.service"]} in runs()
    assert {[installed], []} = streams()
    assert installed =~ "is installed as a systemd user service"
  end

  test "a signal during a rollback lets the rollback finish, then is the exit code", c do
    previous = own_unit!(c)

    disable_then_signal =
      {&match?({"systemctl", ["--user", "disable", "--now", _]}, &1),
       fn ->
         send(self(), {:shutdown_signal, :sigterm})
         {"", 0}
       end}

    run = runner(self(), [enabled_answer("enabled", 0), enable_now_fails(), disable_then_signal])
    assert ServeControl.install(deps(c, run: run, write: traced_write(self()))) == 143
    assert File.read!(c.unit) == previous

    assert after_enable(runs()) == [
             {"systemctl", ["--user", "enable", "--now", "ncode.service"]},
             {"systemctl", ["--user", "disable", "--now", "ncode.service"]},
             {"write", ["ncode.service"]},
             {"systemctl", ["--user", "daemon-reload"]},
             {"systemctl", ["--user", "enable", "ncode.service"]},
             {"loginctl", ["disable-linger", "1000"]}
           ]

    assert Enum.join(said(), "\n") =~ "the previous unit is back"
  end

  test "C17: the nohup fallback stops before a change, after ncode's unit is removed, or finishes once its line is in",
       c do
    # A signal with the linger refusal: nothing changed, nothing changes.
    refused_then_signal =
      {&match?({"loginctl", ["enable-linger", _]}, &1),
       fn ->
         send(self(), {:shutdown_signal, :sigterm})
         {"Access denied\n", 1}
       end}

    assert ServeControl.install(deps(c, run: runner(self(), [refused_then_signal]))) == 143
    trace = runs()
    assert crontab_calls(trace) == []
    refute Enum.any?(trace, &match?({"sh", _}, &1))
    refute File.exists?(Path.join(c.state, "serve_install.json"))

    assert streams() ==
             {[],
              [
                "ncode: SIGTERM stopped ncode serve install before it changed anything.",
                "  Run ncode serve install again to install it."
              ]}

    # A signal while ncode's own unit is removed: the removal ends, nothing
    # else happens, and the words say what was removed.
    own_unit!(c)

    disable_then_signal =
      {&match?({"systemctl", ["--user", "disable", "--now", _]}, &1),
       fn ->
         send(self(), {:shutdown_signal, :sigterm})
         {"", 0}
       end}

    run = runner(self(), [enabled_answer("enabled", 0), linger_refused(), disable_then_signal])
    assert ServeControl.install(deps(c, run: run)) == 143
    refute File.exists?(c.unit)
    trace = runs()
    assert {"systemctl", ["--user", "daemon-reload"]} in trace
    assert crontab_calls(trace) == []

    assert hd(elem(streams(), 1)) ==
             "ncode: SIGTERM stopped ncode serve install after it removed ncode's ~/.config/systemd/user/ncode.service; nothing else changed, and ncode serve is not installed."

    # A signal once the @reboot line is in: the install is finished (its
    # record), the serve is not launched, and the words say so.
    line_then_signal =
      {&match?({"crontab", [file]} when file != "-l", &1),
       fn ->
         send(self(), {:shutdown_signal, :sigterm})
         {"", 0}
       end}

    run =
      runner(self(), [
        linger_refused(),
        {&match?({"crontab", ["-l"]}, &1), {"", 0}},
        line_then_signal
      ])

    assert ServeControl.install(deps(c, run: run)) == 143
    refute Enum.any?(runs(), &match?({"sh", _}, &1))
    assert record(c)["method"] == "nohup"
    assert record(c)["cron"] == true

    assert streams() ==
             {[],
              [
                "ncode: SIGTERM stopped ncode serve install before the serve was known to run; ncode serve is installed (nohup, @reboot in your crontab).",
                "  ncode serve status shows whether it runs; ncode serve start starts it."
              ]}
  end

  # Installer lane, round 2: switching from systemd to nohup, a record that
  # says systemd goes with ncode's unit (only while it still has the bytes
  # install read), so `status` never names a service that is gone after a
  # signal or a record that could not be written.
  defp systemd_record!(c) do
    path = Path.join(c.state, "serve_install.json")
    earlier = ~s({"method":"systemd","cron":false,"linger":true})
    File.write!(path, earlier)
    File.chmod!(path, 0o600)
    {path, earlier}
  end

  defp installed_line(c) do
    running = fn -> {:running, %{pid: 7, started_at: "t", version: "v", socket: "s"}} end
    assert ServeControl.status(deps(c, probe: running)) == 0
    Enum.find(said(), &String.starts_with?(&1, "Installed: "))
  end

  defp disable_then(effect),
    do:
      {&match?({"systemctl", ["--user", "disable", "--now", _]}, &1),
       fn ->
         effect.()
         {"", 0}
       end}

  test "round 2: a signal after the switch to nohup removed the unit also leaves no systemd record",
       c do
    {path, earlier} = systemd_record!(c)
    own_unit!(c)
    signal = fn -> send(self(), {:shutdown_signal, :sigterm}) end
    run = runner(self(), [enabled_answer("enabled", 0), linger_refused(), disable_then(signal)])
    assert ServeControl.install(deps(c, run: run)) == 143
    refute File.exists?(c.unit)
    refute File.exists?(path)
    assert crontab_calls(runs()) == []

    assert streams() ==
             {[],
              [
                "ncode: SIGTERM stopped ncode serve install after it removed ncode's ~/.config/systemd/user/ncode.service and the install record that described it; nothing else changed, and ncode serve is not installed.",
                "  Run ncode serve install again to install it."
              ]}

    assert installed_line(c) == "Installed: not installed as a service (ncode serve install)"

    # Another record there by then: left as it is, and said.
    File.write!(path, earlier)
    own_unit!(c)
    theirs = ~s({"method":"nohup","cron":false,"linger":false})

    change_then_signal = fn ->
      File.write!(path, theirs)
      signal.()
    end

    run =
      runner(self(), [
        enabled_answer("enabled", 0),
        linger_refused(),
        disable_then(change_then_signal)
      ])

    assert ServeControl.install(deps(c, run: run)) == 143
    refute File.exists?(c.unit)
    assert record_bytes(c) == theirs

    assert streams() ==
             {[],
              [
                "ncode: SIGTERM stopped ncode serve install after it removed ncode's ~/.config/systemd/user/ncode.service; ncode serve is not installed, and its install record #{path}, which changed while ncode serve install ran, was left as it is.",
                "  Check that file (ncode serve status shows what it says), then run ncode serve install again."
              ]}

    # The record cannot be removed (its folder is read-only here): said,
    # with the file to remove.
    File.write!(path, earlier)
    own_unit!(c)
    run = runner(self(), [enabled_answer("enabled", 0), linger_refused(), disable_then(signal)])
    File.chmod!(c.state, 0o500)

    code =
      try do
        ServeControl.install(deps(c, run: run, mkdir: fn _dir -> :ok end))
      after
        File.chmod!(c.state, 0o700)
      end

    assert code == 143
    refute File.exists?(c.unit)
    assert record_bytes(c) == earlier

    assert streams() ==
             {[],
              [
                "ncode: SIGTERM stopped ncode serve install after it removed ncode's ~/.config/systemd/user/ncode.service; ncode serve is not installed, but its install record #{path} still describes that unit (it could not be removed).",
                "  Remove that file, then run ncode serve install again."
              ]}
  end

  # Round 2 (the reviewer's observation 1): a signal met at a check before
  # any change under systemd stops install with the words the nohup path
  # has, not a bare exit code.
  test "round 2: a signal before linger or the unit changed says that nothing changed", c do
    for {answering, next} <- [
          {{"systemctl", ["--user", "show-environment"]},
           {"loginctl", ["show-user", "1000", "-p", "Linger"]}},
          {{"loginctl", ["show-user", "1000", "-p", "Linger"]},
           {"loginctl", ["enable-linger", "1000"]}}
        ] do
      signal_with_answer =
        {&(&1 == answering),
         fn ->
           send(self(), {:shutdown_signal, :sighup})
           {if(elem(answering, 0) == "loginctl", do: "Linger=no\n", else: ""), 0}
         end}

      assert ServeControl.install(deps(c, run: runner(self(), [signal_with_answer]))) == 129
      trace = runs()
      assert answering in trace
      refute next in trace
      refute File.exists?(c.unit)
      refute File.exists?(Path.join(c.state, "serve_install.json"))

      assert streams() ==
               {[],
                [
                  "ncode: SIGHUP stopped ncode serve install before it changed anything.",
                  "  Run ncode serve install again to install it."
                ]}
    end
  end

  test "round 2: a nohup record that cannot be written after the switch leaves no systemd record",
       c do
    {path, earlier} = systemd_record!(c)
    own_unit!(c)

    # The record is gone with the unit, so the nohup record is published
    # with `create`; that fails, and nothing of it is left.
    create =
      scripted(self(), "create", fn
        "serve_install.json", _nth -> {:error, {:pre_publication, :enospc}}
        _name, _nth -> :publish
      end)

    # One runner for each install: a runner answers its first systemctl
    # question (the settle's) "inactive" only once.
    run = fn ->
      runner(self(), [
        enabled_answer("enabled", 0),
        linger_refused(),
        {&match?({"crontab", ["-l"]}, &1), {"", 0}}
      ])
    end

    assert ServeControl.install(deps(c, run: run.(), create: create)) == 1
    refute File.exists?(c.unit)
    refute File.exists?(path)
    trace = runs()
    assert {"create", ["serve_install.json"]} in trace
    refute {"write", ["serve_install.json"]} in trace

    assert streams() ==
             {["ncode serve is running (pid 7)."],
              [
                "ncode: ncode serve could not write its install record in #{c.state}; ncode serve status will not say how it was installed."
              ]}

    assert installed_line(c) == "Installed: not installed as a service (ncode serve install)"

    # The systemd record could not be removed either: it is the one put
    # back, and the words say to remove it.
    File.write!(path, earlier)
    own_unit!(c)

    write =
      scripted(self(), "write", fn
        "serve_install.json", _nth -> {:error, {:pre_publication, :eacces}}
        _name, _nth -> :publish
      end)

    File.chmod!(c.state, 0o500)

    code =
      try do
        ServeControl.install(deps(c, run: run.(), write: write, mkdir: fn _dir -> :ok end))
      after
        File.chmod!(c.state, 0o700)
      end

    assert code == 1
    assert record_bytes(c) == earlier

    assert streams() ==
             {["ncode serve is running (pid 7)."],
              [
                "ncode: ncode serve could not write its install record in #{c.state}; ncode serve status will not say how it was installed.",
                "  #{path} still says ncode serve is a systemd user service, whose unit this install removed; remove that file, then run ncode serve install again."
              ]}
  end

  # The plan's row (1) for the record: an absent record is published with
  # `create`, a present one written only while it has the bytes install
  # read; another record there now is never written over.
  test "round 2: the install record is published with create when absent and written only over what install read",
       c do
    path = Path.join(c.state, "serve_install.json")
    publish = fn tag -> scripted(self(), tag, fn _name, _nth -> :publish end) end

    io = fn -> [write: publish.("write"), create: publish.("create")] end
    run = runner(self(), [main_pid("7")])
    assert ServeControl.install(deps(c, [run: run] ++ io.())) == 0
    trace = runs()
    assert {"create", ["serve_install.json"]} in trace
    refute {"write", ["serve_install.json"]} in trace
    assert record(c)["method"] == "systemd"
    _ = streams()

    # Present when read: written over those bytes.
    run = runner(self(), [enabled_answer("enabled", 0), main_pid("7")])
    assert ServeControl.install(deps(c, [run: run] ++ io.())) == 0
    trace = runs()
    assert {"write", ["serve_install.json"]} in trace
    refute {"create", ["serve_install.json"]} in trace
    _ = streams()

    # Absent when read, there when the commit comes, or present and changed:
    # left as it is, the service taken back out, the crontab not touched.
    theirs = ~s({"method":"nohup","cron":true,"linger":false})

    for earlier <- [nil, ~s({"method":"nohup","cron":false,"linger":false})] do
      File.rm(path)
      if earlier, do: File.write!(path, earlier)
      File.rm(c.unit)

      ready_then_theirs =
        {&match?({"systemctl", ["--user", "show", "-p", "MainPID", "--value", _]}, &1),
         fn ->
           File.write!(path, theirs)
           {"7\n", 0}
         end}

      run =
        runner(self(), [
          ready_then_theirs,
          {&match?({"crontab", _}, &1), fn -> flunk("the crontab must not be touched") end}
        ])

      assert ServeControl.install(deps(c, [run: run] ++ io.())) == 1
      assert record_bytes(c) == theirs
      refute File.exists?(c.unit)
      trace = runs()
      refute {"write", ["serve_install.json"]} in trace
      refute {"create", ["serve_install.json"]} in trace
      assert {"systemctl", ["--user", "disable", "--now", "ncode.service"]} in trace

      assert streams() ==
               {[],
                [
                  "ncode: ncode serve's install record #{path} changed while ncode serve install ran, so it was left as it is and the systemd service was taken back out.",
                  "  Check that file, then run ncode serve install again."
                ]}
    end

    # `create` loses to another record published first: that one is
    # someone else's, never removed, and said the same way.
    File.rm!(path)

    create =
      scripted(self(), "create", fn
        "serve_install.json", _nth ->
          File.write!(path, theirs)
          {:error, {:pre_publication, :eexist}}

        _name, _nth ->
          :publish
      end)

    assert ServeControl.install(deps(c, run: runner(self(), [main_pid("7")]), create: create)) ==
             1

    assert record_bytes(c) == theirs
    refute File.exists?(c.unit)

    assert hd(elem(streams(), 1)) =~
             "install record #{path} changed while ncode serve install ran"

    # The nohup fallback: the same refusal, with the record named.
    File.write!(path, ~s({"method":"nohup","cron":false,"linger":false}))

    listing_then_theirs =
      {&match?({"crontab", ["-l"]}, &1),
       fn ->
         File.write!(path, theirs)
         {"", 0}
       end}

    run = runner(self(), [linger_refused(), listing_then_theirs])
    assert ServeControl.install(deps(c, run: run)) == 1
    assert record_bytes(c) == theirs

    assert streams() ==
             {["ncode serve is running (pid 7)."],
              [
                "ncode: ncode serve could not write its install record in #{c.state} (#{path} changed while ncode serve install ran, so it was left as it is); ncode serve status will not say how it was installed.",
                "  Check #{path} (ncode serve status shows what it says), then run ncode serve install again."
              ]}

    # The record that says a crontab line of ours may be left is written only
    # over the record just written.
    File.rm!(path)

    unreadable_then_theirs =
      {&match?({"crontab", ["-l"]}, &1),
       fn ->
         File.write!(path, theirs)
         {"crontab: permission denied\n", 1}
       end}

    run = runner(self(), [main_pid("7"), unreadable_then_theirs])
    assert ServeControl.install(deps(c, run: run)) == 1
    assert record_bytes(c) == theirs
    assert hd(elem(streams(), 1)) =~ "could not read your crontab"
  end

  # Installer lane, round 3 (B1): before `enable --now` nothing disabled the
  # earlier unit, so the rollback never says it was left disabled unless it
  # disabled it: with its file back it stays enabled as it was; with another
  # file there it is disabled now (T14-F2), and a disable that fails is said.
  defp reload_fails,
    do: {&match?({"systemctl", ["--user", "daemon-reload"]}, &1), {"Failed\n", 1}}

  defp from_unit_write(trace), do: Enum.drop_while(trace, &(&1 != {"write", ["ncode.service"]}))

  defp enablement_changes(trace),
    do:
      Enum.filter(
        trace,
        &match?({"systemctl", ["--user", verb | _]} when verb in ["enable", "disable"], &1)
      )

  @check_unit "Check ~/.config/systemd/user/ncode.service and systemctl --user status ncode.service; journalctl --user -u ncode.service shows what the serve printed."

  test "round 3 (B1): before enable --now, an earlier enabled unit is disabled only when its file is not back, and the words say what was done",
       c do
    previous = own_unit!(c)

    # The reload fails forward and again in the rollback: the file is back
    # and the unit still enabled, never called disabled.
    run = runner(self(), [enabled_answer("enabled", 0), reload_fails()])
    assert ServeControl.install(deps(c, run: run, write: traced_write(self()))) == 1
    assert File.read!(c.unit) == previous
    trace = runs()
    assert enablement_changes(trace) == []

    assert from_unit_write(trace) == [
             {"write", ["ncode.service"]},
             {"systemctl", ["--user", "daemon-reload"]},
             {"write", ["ncode.service"]},
             {"systemctl", ["--user", "daemon-reload"]},
             {"loginctl", ["disable-linger", "1000"]}
           ]

    assert streams() ==
             {[],
              [
                "ncode: systemctl --user daemon-reload failed, so ncode serve is not installed; putting the previous unit back failed too (systemctl --user daemon-reload failed; the previous unit file is back and still enabled, and systemd reads that file again at its next daemon-reload or at boot).",
                "  " <> @check_unit
              ]}

    # The forward reload fails, the rollback's works: all of it is back, and
    # the enablement was never touched.
    reload = sequence([{"Failed\n", 1}, {"", 0}])

    run =
      runner(self(), [
        enabled_answer("enabled", 0),
        {&match?({"systemctl", ["--user", "daemon-reload"]}, &1), reload}
      ])

    assert ServeControl.install(deps(c, run: run, write: traced_write(self()))) == 1
    assert File.read!(c.unit) == previous
    assert enablement_changes(runs()) == []
    assert {[], [message, _action]} = streams()

    assert message ==
             "ncode: systemctl --user daemon-reload failed, so ncode serve is not installed; the previous unit is back."

    # A signal after the write, and the previous file cannot be written
    # back: the new unit stays, so it is disabled, and said.
    signal_then_failed_restore =
      scripted(self(), "write", fn
        "ncode.service", 1 ->
          send(self(), {:shutdown_signal, :sigterm})
          :publish

        "ncode.service", 2 ->
          {:error, {:pre_publication, :eio}}

        _name, _nth ->
          :publish
      end)

    run = runner(self(), [enabled_answer("enabled", 0)])

    assert ServeControl.install(deps(c, run: run, write: signal_then_failed_restore)) == 143

    refute File.read!(c.unit) == previous
    trace = runs()

    assert from_unit_write(trace) == [
             {"write", ["ncode.service"]},
             {"write", ["ncode.service"]},
             {"systemctl", ["--user", "daemon-reload"]},
             {"systemctl", ["--user", "disable", "ncode.service"]},
             {"loginctl", ["disable-linger", "1000"]}
           ]

    assert streams() ==
             {[],
              [
                "ncode: SIGTERM stopped ncode serve install before it finished, so ncode serve is not installed; putting the previous unit back failed too (the previous unit file could not be written back; the previous unit was left disabled, since its file or the reload was not back).",
                "  " <> @check_unit
              ]}

    # The same with a disable that fails: still enabled, and said so.
    File.write!(c.unit, previous)

    run =
      runner(self(), [
        enabled_answer("enabled", 0),
        {&match?({"systemctl", ["--user", "disable", "ncode.service"]}, &1), {"Failed\n", 1}}
      ])

    signal_then_failed_restore =
      scripted(self(), "write", fn
        "ncode.service", 1 ->
          send(self(), {:shutdown_signal, :sighup})
          :publish

        "ncode.service", 2 ->
          {:error, {:pre_publication, :eio}}

        _name, _nth ->
          :publish
      end)

    assert ServeControl.install(deps(c, run: run, write: signal_then_failed_restore)) == 129
    assert {"systemctl", ["--user", "disable", "ncode.service"]} in runs()

    assert streams() ==
             {[],
              [
                "ncode: SIGHUP stopped ncode serve install before it finished, so ncode serve is not installed; putting the previous unit back failed too (the previous unit file could not be written back; systemctl --user disable ncode.service failed, so it is still enabled and what that file holds starts at boot).",
                "  " <> @check_unit
              ]}

    # The forward reload fails after the file was changed meanwhile: that
    # file is left as it is, and disabled.
    mine = "[Unit]\nDescription=mine\n"
    File.write!(c.unit, previous)

    mine_then_fail =
      {&match?({"systemctl", ["--user", "daemon-reload"]}, &1),
       fn ->
         File.write!(c.unit, mine)
         {"Failed\n", 1}
       end}

    run = runner(self(), [enabled_answer("enabled", 0), mine_then_fail])
    assert ServeControl.install(deps(c, run: run)) == 1
    assert File.read!(c.unit) == mine
    assert enablement_changes(runs()) == [{"systemctl", ["--user", "disable", "ncode.service"]}]
    {[], [message, _action]} = streams()

    assert message =~
             "~/.config/systemd/user/ncode.service changed meanwhile and was left as it is"

    assert message =~ "the previous unit was left disabled"

    # After `enable --now`, a `disable --now` that failed is said, and the
    # unit is never called disabled.
    File.write!(c.unit, previous)

    run =
      runner(self(), [
        enabled_answer("enabled", 0),
        enable_now_fails(),
        {&match?({"systemctl", ["--user", "disable", "--now", _]}, &1), {"Failed\n", 1}}
      ])

    failed_restore =
      scripted(self(), "write", fn
        "ncode.service", 2 -> {:error, {:pre_publication, :eio}}
        _name, _nth -> :publish
      end)

    assert ServeControl.install(deps(c, run: run, write: failed_restore)) == 1
    refute {"systemctl", ["--user", "enable", "ncode.service"]} in runs()

    assert streams() ==
             {[],
              [
                "ncode: systemctl --user enable --now ncode.service failed, so ncode serve is not installed; putting the previous unit back failed too (systemctl --user disable --now ncode.service failed; the previous unit file could not be written back).",
                "  " <> @check_unit
              ]}
  end

  # Installer lane, round 3 (B2): a record install cannot read as a file is
  # one it can neither check nor put back, so install refuses before any
  # change, naming the file and what is wrong with it, under systemd and
  # without it.
  test "round 3 (B2): an install record that is a link, too large, unreadable or not a file refuses install before any change",
       c do
    path = Path.join(c.state, "serve_install.json")
    target = Path.join(c.home, "elsewhere.json")
    File.write!(target, ~s({"method":"nohup","cron":false,"linger":false}))
    valid = ~s({"method":"systemd","cron":false,"linger":true})

    cases = [
      {fn -> File.ln_s!(target, path) end, "is a link"},
      {fn -> File.write!(path, valid <> String.duplicate(" ", 4_097)) end,
       "is larger than 4 KiB"},
      {fn ->
         File.write!(path, valid)
         File.chmod!(path, 0o000)
       end, "cannot be read (permission denied)"},
      {fn -> File.mkdir!(path) end, "is not a regular file"}
    ]

    no_systemd = fn
      "systemctl" -> nil
      name -> "/usr/bin/" <> name
    end

    for {make, why} <- cases, find <- [&("/usr/bin/" <> &1), no_systemd] do
      make.()
      before = File.lstat!(path)
      assert ServeControl.install(deps(c, find: find)) == 1
      assert runs() == []
      refute File.exists?(c.unit)
      after_ = File.lstat!(path)
      assert {after_.type, after_.inode, after_.size} == {before.type, before.inode, before.size}

      assert streams() ==
               {[],
                [
                  "ncode: ncode serve install changed nothing: its install record #{path} #{why}, so ncode can neither check it nor put it back.",
                  "  Move that file away (install writes a new one), then run ncode serve install again."
                ]}

      if File.dir?(path) and not match?({:ok, %{type: :symlink}}, File.lstat(path)),
        do: File.rmdir!(path),
        else: File.rm!(path)
    end

    assert File.read!(target) == ~s({"method":"nohup","cron":false,"linger":false})
  end

  # Installer lane, round 3 (B3): the rollback's first step (`disable --now`
  # can take longer than `Signals.deadline_ms/0`) holds the control traps'
  # section hold, so a first signal that comes during it arms the watchdog
  # with no deadline, and the deadline starts once the rollback is done; a
  # step that raises still ends the hold and keeps the signal. The trap's own
  # call (`Signals.deliver/3` with the hold), a deadline already due and an
  # injected halt; the real traps are `pass89a_serve_entry_test.exs`'s.
  @b3_watchdog :p89a_control_b3_watchdog

  @tag :capture_log
  test "round 3 (B3): a first signal during a rollback's long step starts no deadline until the rollback is done",
       c do
    test = self()
    on_exit(fn -> if pid = Process.whereis(@b3_watchdog), do: Process.exit(pid, :kill) end)

    for scenario <- [:enable_failed, :record_failed, :raised] do
      previous = own_unit!(c)
      hold = Signals.section_hold()
      refute Process.whereis(@b3_watchdog)

      long_disable =
        {&match?({"systemctl", ["--user", "disable", "--now", _]}, &1),
         fn ->
           :ok =
             Signals.deliver(test, :sighup,
               name: @b3_watchdog,
               held: hold,
               deadline_ms: 0,
               halt: fn code, why -> send(test, {:halted, code, why}) end
             )

           watchdog = Process.whereis(@b3_watchdog)
           send(test, {:watchdog, watchdog, Process.monitor(watchdog)})
           # The step outlasts the deadline: an unheld watchdog halts at once.
           refute_receive {:halted, _, _}, 200
           if scenario == :raised, do: raise("the step failed")
           {"", 0}
         end}

      {answers, extra} =
        case scenario do
          enable_failed_or_raised when enable_failed_or_raised in [:enable_failed, :raised] ->
            {[enabled_answer("enabled", 0), enable_now_fails(), long_disable], []}

          :record_failed ->
            record_fails = fn path, text, mode ->
              if Path.basename(path) == "serve_install.json" do
                {:error, :eacces}
              else
                traced_write(test).(path, text, mode)
              end
            end

            {[enabled_answer("enabled", 0), main_pid("7"), long_disable],
             [write: record_fails, create: record_fails]}
        end

      opts =
        Keyword.merge(
          [
            run: runner(test, answers),
            write: traced_write(test),
            signal_hold: hold,
            watchdog: @b3_watchdog
          ],
          extra
        )

      if scenario == :raised do
        assert_raise RuntimeError, "the step failed", fn ->
          ServeControl.install(deps(c, opts))
        end

        # The first signal is kept for the exit code.
        assert_received {:shutdown_signal, :sighup}
      else
        assert ServeControl.install(deps(c, opts)) == 129
        refute_received {:shutdown_signal, _}
        assert File.read!(c.unit) == previous

        assert Enum.drop_while(
                 runs(),
                 &(&1 != {"systemctl", ["--user", "disable", "--now", "ncode.service"]})
               ) == [
                 {"systemctl", ["--user", "disable", "--now", "ncode.service"]},
                 {"write", ["ncode.service"]},
                 {"systemctl", ["--user", "daemon-reload"]},
                 {"systemctl", ["--user", "enable", "ncode.service"]},
                 {"loginctl", ["disable-linger", "1000"]}
               ]

        {[], [message | _]} = streams()

        assert message ==
                 if(scenario == :enable_failed,
                   do:
                     "ncode: systemctl --user enable --now ncode.service failed, so ncode serve is not installed; the previous unit is back.",
                   else:
                     "ncode: ncode serve could not write its install record in #{c.state}, so the systemd service was taken back out."
                 )
      end

      # The hold is over and the deadline started only once the rollback
      # ended (or raised); the watchdog is gone before the next scenario.
      assert :atomics.get(hold, 1) == 0
      assert_received {:watchdog, watchdog, ref}
      assert_receive {:halted, 129, :deadline}, 1_000
      assert_receive {:DOWN, ^ref, :process, ^watchdog, :normal}, 1_000
      _ = runs()
      _ = streams()
    end
  end

  # Installer lane, round 3 (B4): switching to nohup, ncode's unit that is
  # left there (it could not be removed, or it changed meanwhile) is said
  # with what the disable did; a record that said systemd goes once the unit
  # was disabled, and the words say what `status` shows.
  test "round 3 (B4): a unit left there on the switch to nohup says what the disable did and what status shows",
       c do
    dir = Path.dirname(c.unit)
    on_exit(fn -> File.chmod(dir, 0o700) end)
    path = Path.join(c.state, "serve_install.json")
    not_installed = "Installed: not installed as a service (ncode serve install)"
    systemd = "Installed: systemd user service ncode.service (linger on)"

    # Disabled, not removed: the record that named it goes.
    systemd_record!(c)
    own_unit!(c)
    File.chmod!(dir, 0o500)
    run = runner(self(), [enabled_answer("enabled", 0), linger_refused()])
    assert ServeControl.install(deps(c, run: run)) == 1
    File.chmod!(dir, 0o700)
    assert File.exists?(c.unit)
    refute File.exists?(path)
    trace = runs()
    assert crontab_calls(trace) == []
    refute Enum.any?(trace, &match?({"sh", _}, &1))

    assert streams() ==
             {[],
              [
                "ncode: ~/.config/systemd/user/ncode.service could not be removed; ncode disabled it first (systemctl --user disable --now), so it no longer starts at boot, and the install record that named it was removed. Install stopped there; ncode serve status says: #{not_installed}.",
                "  Remove that file, then run ncode serve install again."
              ]}

    assert installed_line(c) == not_installed

    # Not disabled: the record stays, and the words say so.
    {_path, earlier} = systemd_record!(c)
    File.chmod!(dir, 0o500)

    run =
      runner(self(), [
        enabled_answer("enabled", 0),
        linger_refused(),
        {&match?({"systemctl", ["--user", "disable", "--now", _]}, &1), {"Failed\n", 1}}
      ])

    assert ServeControl.install(deps(c, run: run)) == 1
    File.chmod!(dir, 0o700)
    assert record_bytes(c) == earlier

    assert streams() ==
             {[],
              [
                "ncode: ~/.config/systemd/user/ncode.service could not be removed; systemctl --user disable --now ncode.service failed, so it may still start at boot. Install stopped there; ncode serve status says: #{systemd}.",
                "  Remove that file, then run ncode serve install again."
              ]}

    # Changed while it was disabled: left as it is, and the record goes.
    mine = "[Unit]\nDescription=mine\n"
    own_unit!(c)

    run =
      runner(self(), [
        enabled_answer("enabled", 0),
        linger_refused(),
        disable_then(fn -> File.write!(c.unit, mine) end)
      ])

    assert ServeControl.install(deps(c, run: run)) == 1
    assert File.read!(c.unit) == mine
    refute File.exists?(path)

    assert streams() ==
             {[],
              [
                "ncode: ~/.config/systemd/user/ncode.service changed while ncode serve install ran, so it was left as it is; ncode disabled it first (systemctl --user disable --now), so it no longer starts at boot, and the install record that named it was removed. Install stopped there; ncode serve status says: #{not_installed}.",
                "  Check that file, then run ncode serve install again."
              ]}

    # Disabled, and neither the unit nor the record could be removed: both
    # are named.
    {_path, earlier} = systemd_record!(c)
    own_unit!(c)
    File.chmod!(dir, 0o500)
    File.chmod!(c.state, 0o500)
    run = runner(self(), [enabled_answer("enabled", 0), linger_refused()])

    code =
      try do
        ServeControl.install(deps(c, run: run, mkdir: fn _dir -> :ok end))
      after
        File.chmod!(c.state, 0o700)
        File.chmod!(dir, 0o700)
      end

    assert code == 1
    assert record_bytes(c) == earlier

    assert streams() ==
             {[],
              [
                "ncode: ~/.config/systemd/user/ncode.service could not be removed; ncode disabled it first (systemctl --user disable --now), so it no longer starts at boot; its install record #{path}, which names that unit, could not be removed. Install stopped there; ncode serve status says: #{systemd}.",
                "  Remove that file and #{path}, then run ncode serve install again."
              ]}

    # A signal once ncode's unit is removed, over an earlier nohup record:
    # that record and its @reboot line stay, and the words say what status
    # shows instead of "not installed".
    nohup = ~s({"method":"nohup","cron":true,"linger":false})
    File.write!(path, nohup)
    own_unit!(c)
    signal = fn -> send(self(), {:shutdown_signal, :sigterm}) end
    run = runner(self(), [enabled_answer("enabled", 0), linger_refused(), disable_then(signal)])
    assert ServeControl.install(deps(c, run: run)) == 143
    refute File.exists?(c.unit)
    assert record_bytes(c) == nohup
    assert crontab_calls(runs()) == []

    assert streams() ==
             {[],
              [
                "ncode: SIGTERM stopped ncode serve install after it removed ncode's ~/.config/systemd/user/ncode.service; nothing else changed, so ncode serve status still says: Installed: nohup, and @reboot in your crontab.",
                "  Run ncode serve install again to install it."
              ]}
  end

  test "T14-F5: a background start is ready only when the serve that answers is its own", c do
    launch = runner(self(), [{&match?({"sh", _}, &1), {"4242\n", 0}}])
    other = {:running, %{pid: 7}}
    ended = sequence([:alive, :gone])

    assert ServeControl.start(
             deps(c,
               run: launch,
               probe: sequence([:stopped, other]),
               liveness: fn 4242, _ms -> ended.() end
             )
           ) == 1

    {out, err} = streams()
    assert out == []

    assert hd(err) ==
             "ncode: ncode serve stopped before it was ready. Another ncode serve (pid 7) answers; it is not the one this command started (pid 4242)."

    # The launch still runs and another serve answers until the deadline.
    assert ServeControl.start(
             deps(c,
               run: launch,
               probe: sequence([:stopped, other]),
               liveness: fn 4242, _ms -> :alive end
             )
           ) == 1

    assert hd(elem(streams(), 1)) ==
             "ncode: ncode serve did not start within 60 s. Another ncode serve (pid 7) answers; it is not the one this command started (pid 4242)."

    # A nohup install whose launch is not the serve that answers is not
    # said to run.
    run =
      runner(self(), [
        linger_refused(),
        {&match?({"crontab", ["-l"]}, &1), {"", 0}},
        {&match?({"sh", _}, &1), {"4242\n", 0}}
      ])

    assert ServeControl.install(
             deps(c,
               run: run,
               probe: sequence([:stopped, other]),
               liveness: fn 4242, _ -> :gone end
             )
           ) == 1

    text = Enum.join(said(), "\n")
    assert text =~ "Another ncode serve (pid 7) answers"
    assert text =~ "is installed (nohup, @reboot in your crontab) but did not start now"
    refute text =~ "runs in the background"
  end

  test "T14-F6/F11: a log replaced or shortened during the launch is read from its start", c do
    log = Path.join(c.state, "serve.log")

    for change <- [:rotate, :truncate] do
      File.write!(log, String.duplicate("an older line\n", 50))

      launch =
        {&match?({"sh", _}, &1),
         fn ->
           if change == :rotate, do: File.rename!(log, log <> ".0")
           File.write!(log, "refused: short\n")
           {"4242\n", 0}
         end}

      assert ServeControl.start(
               deps(c,
                 run: runner(self(), [launch]),
                 probe: fn -> :stopped end,
                 liveness: fn 4242, _ms -> :gone end
               )
             ) == 1

      {[], err} = streams()
      assert "refused: short" in err
      refute Enum.join(err, "\n") =~ "an older line"
      assert List.last(err) =~ "The lines above are the end of what it wrote"
      _ = File.rm(log <> ".0")
    end
  end

  test "T14-F10/A5: failures and a failed start's lines go to stderr; status, logs and success to stdout",
       c do
    # a failed stop
    assert ServeControl.stop(
             deps(c, probe: fn -> {:incompatible, %{pid: 8, version: "0.9.0"}} end)
           ) ==
             1

    assert {[], [_message, _action]} = streams()

    # a log that cannot be read, then one that can
    log = Path.join(c.state, "serve.log")
    File.mkdir!(log)
    assert ServeControl.logs(5, deps(c, [])) == 1
    assert streams() == {[], ["ncode: ncode serve could not read its log #{log}."]}
    File.rmdir!(log)
    File.write!(log, "one\ntwo\n")
    assert ServeControl.logs(5, deps(c, [])) == 0
    assert streams() == {["one", "two"], []}

    # a status that succeeds
    running = fn -> {:running, %{pid: 7, started_at: "t", version: "v", socket: "s"}} end
    assert ServeControl.status(deps(c, probe: running)) == 0
    assert {[_running, _socket, _under, _installed, _logs], []} = streams()

    # a start that succeeds, and one whose serve stopped: its lines and its
    # sentence on stderr
    assert ServeControl.start(deps(c, [])) == 0
    assert streams() == {["ncode serve is running (pid 7)."], []}

    launch =
      {&match?({"sh", _}, &1),
       fn ->
         File.write!(log, "refused: the ncode app is open\n", [:append])
         {"4242\n", 0}
       end}

    assert ServeControl.start(
             deps(c,
               run: runner(self(), [launch]),
               probe: fn -> :stopped end,
               liveness: fn 4242, _ms -> :gone end
             )
           ) == 1

    assert {[],
            [
              "refused: the ncode app is open",
              "ncode: ncode serve stopped before it was ready." | _
            ]} =
             streams()
  end

  # -- start -----------------------------------------------------------------------

  test "start uses our unit when the record says systemd, else nohup; a running serve is left alone",
       c do
    assert ServeControl.start(deps(c, probe: fn -> {:running, %{pid: 9}} end)) == 0
    refute_received {:run, _, _}
    assert Enum.join(said(), "\n") =~ "already running (pid 9)"

    assert ServeControl.start(deps(c, [])) == 0
    assert_received {:run, "sh", ["-c", _, _, _]}

    # a systemd record with no unit file of ours starts in the background
    File.write!(Path.join(c.state, "serve_install.json"), ~s({"method":"systemd"}))
    assert ServeControl.start(deps(c, [])) == 0
    assert_received {:run, "sh", ["-c", _, _, _]}
    refute_received {:run, "systemctl", ["--user", "start", _]}

    File.mkdir_p!(Path.dirname(c.unit))
    File.write!(c.unit, Plan.unit_text(c.bin, 60))
    assert ServeControl.start(deps(c, run: runner(self(), [loaded_unit(c), main_pid("7")]))) == 0
    assert_received {:run, "systemctl", ["--user", "start", "ncode.service"]}
    refute_received {:run, "sh", _}
  end

  defp loaded_unit(c, reload \\ "no", drop_ins \\ "") do
    {&match?({"systemctl", ["--user", "show", "--all", "-p", "FragmentPath" | _]}, &1),
     {"FragmentPath=#{c.unit}\nNeedDaemonReload=#{reload}\nDropInPaths=#{drop_ins}\n", 0}}
  end

  test "a matching file does not authorize a different or stale loaded unit", c do
    File.write!(
      Path.join(c.state, "serve_install.json"),
      Jason.encode!(%{method: "systemd", bin: c.bin})
    )

    File.mkdir_p!(Path.dirname(c.unit))
    File.write!(c.unit, Plan.unit_text(c.bin, 60))

    for unit <- [
          loaded_unit(c, "yes"),
          loaded_unit(c, "no", "/override"),
          loaded_unit(%{c | unit: "/other"})
        ] do
      assert ServeControl.start(deps(c, run: runner(self(), [unit, main_pid("7")]))) == 1
      refute_received {:run, "systemctl", ["--user", "start", _]}
      refute_received {:run, "sh", _}
    end
  end

  test "start refuses another installation's systemd record or command before launching", c do
    File.mkdir_p!(Path.dirname(c.unit))
    other = c.home <> "/alternate/bin/ncode"
    ours = Plan.unit_text(c.bin, 60)

    for {bin, text} <- [
          {other, ours},
          {c.bin, Plan.unit_text(other, 60)},
          {c.bin, ours <> "[Service]\nExecStart=\nExecStart=#{other} serve --foreground\n"}
        ] do
      File.write!(
        Path.join(c.state, "serve_install.json"),
        Jason.encode!(%{method: "systemd", bin: bin})
      )

      File.write!(c.unit, text)

      assert ServeControl.start(deps(c, run: runner(self(), [loaded_unit(c), main_pid("7")]))) ==
               1

      refute_received {:run, "systemctl", ["--user", "start", _]}
      refute_received {:run, "sh", _}
      assert Enum.join(said(), " ") =~ "installation"
    end
  end

  test "only a confirmed background child exit issues an update rollback receipt", c do
    for {state, expected} <- [
          {:alive, []},
          {:unknown, []},
          {:gone, [~s(ncode-v1:{"launch":"exited"})]}
        ] do
      opts =
        deps(c, exit_receipt: true, probe: fn -> :stopped end, liveness: fn 7, _ms -> state end)

      assert ServeControl.start(opts) == 1
      assert {^expected, _warnings} = streams()
    end
  end

  test "a systemctl start that fails at once points to the journal and claims no lines", c do
    File.write!(Path.join(c.state, "serve_install.json"), ~s({"method":"systemd"}))
    File.mkdir_p!(Path.dirname(c.unit))
    File.write!(c.unit, Plan.unit_text(c.bin, 60))
    refute File.exists?(Path.join(c.state, "serve.log"))

    run =
      runner(self(), [
        loaded_unit(c),
        {&match?({"systemctl", ["--user", "start", _]}, &1), {"Job failed\n", 1}}
      ])

    assert ServeControl.start(deps(c, run: run)) == 1
    refute_received {:wait, _}
    text = Enum.join(said(), "\n")
    assert text =~ "systemctl --user start ncode.service failed."

    assert text =~
             "See journalctl --user -u ncode.service and #{Path.join(c.state, "serve.log")}."

    refute text =~ "are above"
  end

  test "a background start that fails to spawn, or reports no pid, is exit 1", c do
    run = runner(self(), [{&match?({"sh", _}, &1), {"sh: cannot fork\n", 2}}])
    assert ServeControl.start(deps(c, run: run)) == 1
    assert Enum.join(said(), "\n") =~ "could not be started in the background"

    run = runner(self(), [{&match?({"sh", _}, &1), {"", 0}}])
    assert ServeControl.start(deps(c, run: run, probe: fn -> :stopped end)) == 1
    refute_received {:wait, _}
    assert Enum.join(said(), "\n") =~ "did not report its pid"
  end

  test "a failed start shows this launch's serve.log lines first, never older ones or serve.out's",
       c do
    log = Path.join(c.state, "serve.log")
    out = Path.join(c.state, "serve.out")
    File.write!(log, "an older log line\n")

    run =
      runner(self(), [
        {&match?({"sh", _}, &1),
         fn ->
           File.write!(log, "startup refused: the ncode app is open\n", [:append])
           File.write!(out, "unrelated output\n", [:append])
           {"4242\n", 0}
         end}
      ])

    assert ServeControl.start(
             deps(c, run: run, probe: fn -> :stopped end, liveness: fn 4242, _ms -> :gone end)
           ) == 1

    text = Enum.join(said(), "\n")
    assert text =~ "startup refused: the ncode app is open"
    refute text =~ "an older log line"
    refute text =~ "unrelated output"
    assert text =~ "ncode serve stopped before it was ready."
  end

  test "a background serve that stops before it is ready fails at once with what it printed", c do
    out = Path.join(c.state, "serve.out")
    File.write!(out, "an older line\n")

    run =
      runner(self(), [
        {&match?({"sh", _}, &1),
         fn ->
           File.write!(
             out,
             "ncode: The ncode app is open, and only one of them can use your conversations at a time.\n",
             [:append]
           )

           {"4242\n", 0}
         end}
      ])

    assert ServeControl.start(
             deps(c, run: run, probe: fn -> :stopped end, liveness: fn 4242, _ms -> :gone end)
           ) == 1

    refute_received {:wait, _}
    text = Enum.join(said(), "\n")
    assert text =~ "The ncode app is open"
    refute text =~ "an older line"
    assert text =~ "ncode serve stopped before it was ready."
    assert text =~ "The lines above are the end of what it wrote"
  end

  # One fake clock for now_ms, wait and the probes; the preflight probe is
  # immediate and each readiness probe takes `cost.(budget)` ms.
  defp clocked(c, cost, answer, extra) do
    test = self()
    clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

    ready_probe = fn budget ->
      send(test, {:budget, budget})
      Agent.update(clock, &(&1 + cost.(budget)))
      answer.()
    end

    opts =
      deps(
        c,
        [
          probe: fn -> :stopped end,
          ready_probe: ready_probe,
          liveness: fn _pid, _ms -> :alive end,
          now_ms: fn -> Agent.get(clock, & &1) end,
          wait: fn ms ->
            send(test, {:wait, ms})
            Agent.update(clock, &(&1 + ms))
          end
        ] ++ extra
      )

    {opts, clock}
  end

  defp budgets do
    receive do
      {:budget, ms} -> [ms | budgets()]
    after
      0 -> []
    end
  end

  test "a serve that never gets ready ends at its deadline even when each probe is slow", c do
    # background start: 3,000 ms probes that ignore their budget
    {opts, clock} = clocked(c, fn _ -> 3_000 end, fn -> :stopped end, [])
    assert ServeControl.start(opts) == 1
    assert Agent.get(clock, & &1) < 63_250
    assert Enum.all?(budgets(), &(&1 > 0))
    text = Enum.join(said(), "\n")
    assert text =~ "did not start within 60 s"
    assert text =~ "See #{Path.join(c.state, "serve.out")}"
    refute text =~ "lines above"

    # systemd install, probes that keep to their budget: rolled back at
    # exactly 60 s, the last probe got less than a full greeting, and no
    # probe or sleep started at the deadline
    {opts, clock} = clocked(c, &min(&1, 3_000), fn -> :stopped end, [])
    assert ServeControl.install(opts) == 1
    assert Agent.get(clock, & &1) == 60_000
    seen = budgets()
    assert Enum.all?(seen, &(&1 > 0))
    assert List.last(seen) < 2_000
    assert_received {:run, "systemctl", ["--user", "disable", "--now", "ncode.service"]}
    assert Enum.join(said(), "\n") =~ "did not become ready under systemd within 60 s"
  end

  test "readiness that comes back after the deadline is not taken", c do
    running = fn -> {:running, %{pid: 7}} end

    # background: one probe that ends past the deadline
    {opts, _clock} = clocked(c, fn _ -> 61_000 end, running, [])
    assert ServeControl.start(opts) == 1
    assert Enum.join(said(), "\n") =~ "did not start within 60 s"

    # systemd install: rolled back, never reported installed
    {opts, _clock} = clocked(c, fn _ -> 61_000 end, running, run: runner(self(), [main_pid("7")]))
    assert ServeControl.install(opts) == 1
    assert_received {:run, "systemctl", ["--user", "disable", "--now", "ncode.service"]}
    text = Enum.join(said(), "\n")
    refute text =~ "is installed as a systemd user service"
    assert text =~ "did not become ready under systemd within 60 s"
  end

  # -- status ----------------------------------------------------------------------

  test "status says how it was installed and who runs the serve now", c do
    File.write!(
      Path.join(c.state, "serve_install.json"),
      ~s({"method":"nohup","cron":true,"linger":false})
    )

    running = %{pid: 7, version: "1.0.0", started_at: "2026-12-11T10:00:00Z", socket: "/s"}
    run = runner(self(), [{&match?({"systemctl", ["--user", "show" | _]}, &1), {"0\n", 0}}])
    assert ServeControl.status(deps(c, probe: fn -> {:running, running} end, run: run)) == 0
    text = Enum.join(said(), "\n")
    assert text =~ "ncode serve: running (pid 7, since 2026-12-11T10:00:00Z, version 1.0.0)"
    assert text =~ "Installed: nohup, and @reboot in your crontab"
    assert text =~ "Running under: a process outside systemd (pid 7)"
    assert ServeControl.status(deps(c, probe: fn -> :stopped end)) == 1
    assert Enum.join(said(), "\n") =~ "ncode serve: not running"

    assert ServeControl.status(
             deps(c, probe: fn -> {:incompatible, %{pid: nil, version: nil}} end)
           ) ==
             1

    assert Enum.join(said(), "\n") =~
             "ncode serve: version unknown runs, with another protocol (pid unknown)"

    assert ServeControl.status(deps(c, probe: fn -> :unknown end)) == 1
    assert Enum.join(said(), "\n") =~ "ncode serve: unknown"
  end

  test "status names systemd only when its MainPID is the serve's, and says when systemd does not answer",
       c do
    running = %{pid: 7, version: "1.0.0", started_at: "2026-12-11T10:00:00Z", socket: "/s"}
    serve = fn -> {:running, running} end
    File.write!(Path.join(c.state, "serve_install.json"), ~s({"method":"systemd"}))

    assert ServeControl.status(deps(c, probe: serve, run: runner(self(), [main_pid("7")]))) == 0
    text = Enum.join(said(), "\n")
    assert text =~ "Running under: systemd (ncode.service)"
    assert text =~ "Installed: systemd user service ncode.service (linger on)"

    failing =
      {&match?({"systemctl", ["--user", "show" | _]}, &1), {"Failed to connect to bus\n", 1}}

    assert ServeControl.status(deps(c, probe: serve, run: runner(self(), [failing]))) == 0
    assert Enum.join(said(), "\n") =~ "Running under: unknown (systemd did not answer)"

    assert_received {:run, "systemctl", ["--user", "show" | _]}
    assert_received {:run, "systemctl", ["--user", "show" | _]}
    assert ServeControl.status(deps(c, probe: serve, platform: :macos)) == 0
    refute_received {:run, "systemctl", _}
    assert Enum.join(said(), "\n") =~ "Running under: a terminal or another process (pid 7)"

    # a nohup record, while systemd's MainPID is the serve
    File.write!(
      Path.join(c.state, "serve_install.json"),
      ~s({"method":"nohup","cron":false,"linger":false})
    )

    assert ServeControl.status(deps(c, probe: serve, run: runner(self(), [main_pid("7")]))) == 0
    text = Enum.join(said(), "\n")
    assert text =~ "Running under: systemd (ncode.service)"
    assert text =~ "Installed: nohup (it does not start again after a reboot)"

    # a systemd record, while systemd's MainPID is another pid
    File.write!(Path.join(c.state, "serve_install.json"), ~s({"method":"systemd"}))
    assert ServeControl.status(deps(c, probe: serve, run: runner(self(), [main_pid("8")]))) == 0
    text = Enum.join(said(), "\n")
    assert text =~ "Running under: a process outside systemd (pid 7)"
    assert text =~ "Installed: systemd user service ncode.service (linger on)"
  end

  # -- stop ------------------------------------------------------------------------

  test "stop signals a serve systemd does not run, and waits for its pid to go", c do
    run = runner(self(), [main_pid("0")])
    assert ServeControl.stop(deps(c, greeted(7) ++ [run: run])) == 0
    assert_received {:signal, 7}
    refute_received {:run, "systemctl", ["--user", "stop", _]}
    assert_received {:liveness, 7}
    assert_received {:liveness, 7}
    assert_received {:wait, 250}
    refute_received {:wait, _}
    assert Enum.join(said(), "\n") =~ "ncode serve stopped."
  end

  test "stop uses systemd only when its MainPID is the serve's pid, whatever the record says",
       c do
    stop_timeout = Serve.stop_window_ms() + 10_000
    serve = fn -> {:running, greeting(7)} end

    File.write!(Path.join(c.state, "serve_install.json"), ~s({"method":"systemd"}))
    # after the pid went, systemd's own answer (updates lane round 3, B4)
    run = runner(self(), [main_pid("7"), unit_state("inactive", 0)])
    assert ServeControl.stop(deps(c, probe: serve, identify: confirms(7), run: run)) == 0
    assert_received {:run, "systemctl", ["--user", "stop", "ncode.service"]}
    assert_received {:run_opts, "systemctl", ["--user", "stop", "ncode.service"], opts}
    assert opts[:timeout_ms] == stop_timeout
    refute_received {:signal, _}
    assert_received {:liveness, 7}
    assert_received {:liveness, 7}
    assert_received {:wait, 250}
    refute_received {:wait, _}

    # a systemd record, but systemd runs another pid: the serve's pid gets SIGTERM
    run = runner(self(), [main_pid("8")])
    assert ServeControl.stop(deps(c, probe: serve, identify: confirms(7), run: run)) == 0
    assert_received {:signal, 7}
    refute_received {:run, "systemctl", ["--user", "stop", _]}

    # a nohup record, and no record, while systemd's MainPID is the serve:
    # systemctl stops it, with the same timeout, and nothing is signalled
    File.write!(
      Path.join(c.state, "serve_install.json"),
      ~s({"method":"nohup","cron":false,"linger":false})
    )

    for remove_record? <- [false, true] do
      if remove_record?, do: File.rm!(Path.join(c.state, "serve_install.json"))
      run = runner(self(), [main_pid("7"), unit_state("failed", 1)])
      assert ServeControl.stop(deps(c, probe: serve, identify: confirms(7), run: run)) == 0
      assert_received {:run, "systemctl", ["--user", "stop", "ncode.service"]}
      assert_received {:run_opts, "systemctl", ["--user", "stop", "ncode.service"], opts}
      assert opts[:timeout_ms] == stop_timeout
      refute_received {:signal, _}
    end

    assert ServeControl.stop(deps(c, probe: fn -> :stopped end)) == 0
    assert Enum.join(said(), "\n") =~ "not running"
  end

  # updates lane round 3 (B4): a serve systemd ran and stopped is a stop only
  # when, after its pid went, systemd itself says inactive or failed and a
  # fresh settle finds nothing, all before the stop's one deadline.
  test "a serve stopped through systemd is stopped only on systemd's answer and a settled absence, in time",
       c do
    serve = fn -> {:running, greeting(7)} end
    test = self()

    active = fn answers ->
      next = sequence(answers)

      {&match?(
         {"systemctl",
          ["--user", "show", "-p", "ActiveState", "-p", "NRestarts", "ncode.service"]},
         &1
       ),
       fn ->
         case next.() do
           :fails -> {"Failed to connect to bus\n", 1}
           state -> {"ActiveState=#{state}\nNRestarts=0\n", 0}
         end
       end}
    end

    unconfirmed = fn d ->
      assert ServeControl.stop(d) == 1
      text = Enum.join(said(), "\n")
      refute text =~ "ncode serve stopped."
      text
    end

    # systemd starting it again, or not answering, once the pid went
    for answers <- [["activating"], [:fails]] do
      text =
        unconfirmed.(
          deps(c,
            probe: serve,
            identify: confirms(7),
            run: runner(test, [main_pid("7"), active.(answers)])
          )
        )

      assert text =~
               "ncode: systemd ended ncode serve (pid 7), but ncode could not confirm that ncode.service stopped."
    end

    # systemd says inactive, but a replacement answers on the socket
    text =
      unconfirmed.(
        deps(c,
          probe: serve,
          identify: confirms(7),
          run: runner(test, [main_pid("7"), active.(["inactive"])]),
          dial: fn _ -> :ok end
        )
      )

    assert text =~ "something answers on"

    # the final settle answers after the stop's deadline
    clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

    late = fn _socket ->
      Agent.update(clock, &(&1 + Serve.stop_window_ms() + 60_000))
      {:error, :enoent}
    end

    text =
      unconfirmed.(
        deps(c,
          probe: serve,
          identify: confirms(7),
          run: runner(test, [main_pid("7"), active.(["inactive"])]),
          now_ms: fn -> Agent.get(clock, & &1) end,
          dial: late
        )
      )

    assert text =~ "could not confirm that ncode.service stopped"

    refute_received {:signal, _}

    # in time, inactive, nothing left: stopped
    assert ServeControl.stop(
             deps(c,
               probe: serve,
               identify: confirms(7),
               run: runner(test, [main_pid("7"), active.(["inactive"])])
             )
           ) == 0

    assert said() == ["ncode serve stopped."]
  end

  test "a stop whose signal fails, whose pid never goes, or whose end cannot be checked is exit 1",
       c do
    running = fn -> {:running, greeting(7)} end
    failing = fn _pid -> {"kill: permission denied\n", 1} end
    assert ServeControl.stop(deps(c, probe: running, identify: confirms(7), signal: failing)) == 1
    assert Enum.join(said(), "\n") =~ "could not be asked to stop"

    assert ServeControl.stop(
             deps(c, probe: running, identify: confirms(7), liveness: fn _, _ -> :alive end)
           ) == 1

    assert Enum.join(said(), "\n") =~ "still stopping"

    # after a successful systemctl stop too: unknown is retried, then exit 1
    for run <- [runner(self(), []), runner(self(), [main_pid("7")])] do
      assert ServeControl.stop(
               deps(c,
                 probe: running,
                 identify: confirms(7),
                 run: run,
                 liveness: fn _, _ -> :unknown end
               )
             ) ==
               1

      text = Enum.join(said(), "\n")
      assert text =~ "ncode serve could not verify that process 7 stopped."
      refute text =~ "ncode serve stopped."
    end
  end

  test "a stop's wait is bounded by attempts and by its deadline, and a late :gone is no stop",
       c do
    running = fn -> {:running, greeting(7)} end
    test = self()

    # a frozen clock: the first check plus div(budget, 250) more, then exit 1
    frozen = [
      probe: running,
      identify: confirms(7),
      now_ms: fn -> 0 end,
      wait: fn _ms -> :ok end,
      liveness: fn pid, _ms ->
        send(test, {:liveness, pid})
        :alive
      end
    ]

    assert ServeControl.stop(deps(c, frozen)) == 1
    assert length(liveness_seen()) == div(Serve.stop_window_ms() + 10_000, 250) + 1
    assert Enum.join(said(), "\n") =~ "still stopping"

    # the deadline passes during a check that then says :gone
    clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

    late = [
      probe: running,
      identify: confirms(7),
      now_ms: fn -> Agent.get(clock, & &1) end,
      liveness: fn _pid, _ms ->
        Agent.update(clock, &(&1 + Serve.stop_window_ms() + 20_000))
        :gone
      end
    ]

    assert ServeControl.stop(deps(c, late)) == 1
    text = Enum.join(said(), "\n")
    refute text =~ "ncode serve stopped."
    assert text =~ "ncode serve could not verify that process 7 stopped."

    # the deadline passes during a sleep: no check starts after it. pass 89a
    # gate C (Q-13.3 option B): the stop's window grew past 250 s, so the
    # sleep no longer stretches by a fixed factor (250 ms × 1,000) but
    # passes the whole budget (`stop_window_ms/0` + 10 s) at once.
    Agent.update(clock, fn _ -> 0 end)

    sleepy = [
      probe: running,
      identify: confirms(7),
      now_ms: fn -> Agent.get(clock, & &1) end,
      wait: fn ms -> Agent.update(clock, &(&1 + ms + Serve.stop_window_ms() + 10_000)) end,
      liveness: fn pid, _ms ->
        send(test, {:liveness, pid})
        :alive
      end
    ]

    assert ServeControl.stop(deps(c, sleepy)) == 1
    assert_received {:liveness, 7}
    refute_received {:liveness, 7}
    assert Enum.join(said(), "\n") =~ "still stopping"
  end

  test "stop never signals a serve of another protocol", c do
    assert ServeControl.stop(
             deps(c, probe: fn -> {:incompatible, %{pid: 8, version: "0.9.0"}} end)
           ) == 1

    assert said() == [
             "ncode: ncode serve version 0.9.0 (pid 8) speaks another protocol, so this ncode cannot stop it. Stop it with the ncode that started it.",
             "  Or end process 8 yourself after checking it is ncode serve: ps -p 8 -o command="
           ]

    assert ServeControl.stop(deps(c, probe: fn -> {:incompatible, %{pid: nil, version: nil}} end)) ==
             1

    assert said() == [
             "ncode: ncode serve version unknown (pid unknown) speaks another protocol, so this ncode cannot stop it.",
             "  Stop it with the ncode that started it."
           ]

    refute_received {:signal, _}
    refute_received {:run, "systemctl", _}
  end

  test "stop ends a serve that does not answer only when ps confirms it is this installation's serve",
       c do
    started_unix = System.os_time(:second) - 3_600
    started_at = started_unix |> DateTime.from_unix!() |> DateTime.to_iso8601()

    serve = %{
      pid: 9,
      version: "1.0.0",
      started_at: started_at,
      socket: "/s",
      nonce: "nonce-canary-5e1f9b",
      source_epoch: "e",
      body_version: 1
    }

    command =
      "/opt/ncode/erts-16.3.1/bin/beam.smp -- -root /opt/ncode -bindir /opt/ncode/erts-16.3.1/bin " <>
        "-progname erl -- -noshell -extra --eval SwarmCodeCLI.Release.main(System.argv()) -- serve --foreground"

    seen = fn uid, elapsed, cmd ->
      fn 9 -> {:ok, %{uid: uid, elapsed_s: elapsed, command: cmd}} end
    end

    assert ServeControl.stop(
             deps(c,
               probe: fn -> {:unreachable, serve} end,
               identify: seen.(1000, 3_660, command)
             )
           ) == 0

    assert_received {:signal, 9}
    assert Enum.join(said(), "\n") =~ "ncode serve stopped."

    any = fn _pid -> {:ok, %{uid: 1000, elapsed_s: 3_660, command: command}} end
    bare = String.replace_suffix(command, " --foreground", "")

    refused = [
      {%{serve | pid: nil}, seen.(1000, 3_660, command)},
      {%{serve | pid: 1}, any},
      {%{serve | pid: 2_147_483_648}, any},
      {serve, seen.(0, 3_660, command)},
      {serve, seen.(1000, 3_660, "/usr/bin/python3 -m http.server")},
      {serve, seen.(1000, 3_660, String.replace(command, "/opt/ncode", "/srv/other"))},
      # this installation's bare `serve` (a Mac foreground serve): not R1's
      # `serve --foreground`
      {serve, seen.(1000, 3_660, bare)},
      # started one second after the manifest's started_at, and much later
      {serve, seen.(1000, 3_599, command)},
      {serve, seen.(1000, 5, command)},
      {serve, fn _pid -> :error end}
    ]

    for {probe, identify} <- refused do
      assert ServeControl.stop(
               deps(c, probe: fn -> {:unreachable, probe} end, identify: identify)
             ) == 1
    end

    refute_received {:signal, _}
    refute_received {:run, "systemctl", ["--user", "stop", _]}
    text = Enum.join(said(), "\n")

    assert text =~
             "ncode serve (pid 9) does not answer, and ncode could not confirm that process is it."

    assert text =~
             "Check it with ps -p 9 -o command=; if it is ncode serve, end it with kill 9, then start ncode serve again."

    assert ServeControl.status(deps(c, probe: fn -> {:unreachable, serve} end)) == 1
    status = Enum.join(said(), "\n")
    assert status =~ "ncode serve: not answering (pid 9)"
    refute status =~ "holds its socket"
    refute text =~ "nonce-canary-5e1f9b"
    refute status =~ "nonce-canary-5e1f9b"
  end

  test "kill -0, ps and the command line are read strictly" do
    assert ServeControl.liveness_of({"", 0}) == :alive
    assert ServeControl.liveness_of({"kill: (7) - No such process\n", 1}) == :gone
    assert ServeControl.liveness_of({"kill: 7: No such process\n", 1}) == :gone
    # a permission failure or an unexplained non-zero answer proves nothing
    assert ServeControl.liveness_of({"kill: 7: Operation not permitted\n", 1}) == :unknown
    assert ServeControl.liveness_of({"", 2}) == :unknown
    assert ServeControl.liveness_of({:error, :not_found}) == :unknown
    assert ServeControl.liveness_of({:error, :timeout}) == :unknown

    assert ServeControl.parse_ps("  502 06:21:50 /bin/zsh -l\n") ==
             {:ok, %{uid: 502, elapsed_s: 22_910, command: "/bin/zsh -l"}}

    assert ServeControl.parse_ps(" 1000 1-02:03:04 /opt/ncode/erts/bin/beam.smp -- serve\n") ==
             {:ok,
              %{uid: 1000, elapsed_s: 93_784, command: "/opt/ncode/erts/bin/beam.smp -- serve"}}

    assert ServeControl.parse_ps("") == :error
    assert ServeControl.parse_ps("ps: process id too large: 999999\n") == :error

    # The release's eval (`elixir … --eval ENTRY -- ARGS`) as the VM shows it.
    vm =
      "/opt/ncode/erts-16.3.1/bin/beam.smp -- -root /opt/ncode -bindir x -- -extra --eval " <>
        ServeControl.release_entry()

    line = vm <> " -- serve"

    assert ServeControl.serve_command?(line <> " --foreground", "/opt/ncode")
    assert ServeControl.serve_args?(line <> " --foreground")
    # r3-contracts R1: `serve --foreground` only, never a bare `serve`
    refute ServeControl.serve_command?(line, "/opt/ncode")
    refute ServeControl.serve_command?(line <> " install", "/opt/ncode")

    refute ServeControl.serve_command?(
             String.replace(line, "-root /opt/ncode ", "-root /opt/ncode2 ") <> " --foreground",
             "/opt/ncode"
           )

    refute ServeControl.serve_command?(line <> " --foreground", "")

    # pass 89a updates lane: the arguments start at the release's own
    # boundary. A -p whose prompt ends like a serve, even one that repeats
    # the boundary, or another entry, is not a serve.
    for other <- [
          vm <> " -- -p fix it -- serve --foreground",
          vm <> " -- -p x -extra --eval #{ServeControl.release_entry()} -- serve --foreground",
          vm <> " -- -p x -- -root /opt/ncode -- -extra --eval y -- serve --foreground",
          String.replace(line, ServeControl.release_entry(), "X") <> " --foreground",
          "/opt/ncode/erts-16.3.1/bin/beam.smp -- -root /opt/ncode -- serve --foreground"
        ] do
      refute ServeControl.serve_command?(other, "/opt/ncode"), other
      refute ServeControl.serve_args?(other), other
    end

    # updates lane round 3 (B2): what the arguments say a process is
    for {command, kind} <- [
          {line <> " --foreground", :serve},
          {line, :maybe_serve},
          {line <> " status", :maybe_serve},
          {line <> " --foreground x", :maybe_serve},
          {vm <> " -- -p fix it -- serve --foreground", :not_serve},
          {vm <> " -- -p x -extra --eval #{ServeControl.release_entry()} -- serve --foreground",
           :not_serve},
          {vm <> " -- config doctor", :not_serve},
          {"/opt/ncode/erts-16.3.1/bin/beam.smp -- -root /opt/ncode -- -noshell -extra --no-halt",
           :not_serve},
          {vm <> " --", :unknown},
          {String.replace(line, ServeControl.release_entry(), "X") <> " --foreground", :unknown},
          {"/opt/ncode/erts-16.3.1/bin/beam.smp -- -root /opt/ncode -- serve --foreground",
           :unknown},
          {"/opt/ncode/erts-16.3.1/bin/beam.smp -- -extra --no-halt -x", :unknown},
          {nil, :unknown}
        ] do
      assert ServeControl.serve_kind(command) == kind, inspect(command)
    end
  end

  # -- logs, HOME, the record, update ---------------------------------------------

  test "logs prints the last lines of serve.log, blank lines kept", c do
    lines = Enum.map(1..300, &"line #{&1}")
    File.write!(Path.join(c.state, "serve.log"), Enum.join(lines, "\n") <> "\n\nlast\n")
    assert ServeControl.logs(3, deps(c, [])) == 0
    assert said() == ["line 300", "", "last"]
    File.write!(Path.join(c.state, "serve.log"), "")
    assert ServeControl.logs(3, deps(c, [])) == 0
    assert said() == []
    File.rm!(Path.join(c.state, "serve.log"))
    assert ServeControl.logs(3, deps(c, [])) == 0
    assert Enum.join(said(), "\n") =~ "No serve log yet"
  end

  test "logs never starts on a partial line, and a log it cannot read is exit 1", c do
    log = Path.join(c.state, "serve.log")
    File.write!(log, String.duplicate("y", 5_000_000) <> "\nlast\n")
    assert ServeControl.logs(3, deps(c, [])) == 0
    assert said() == ["last"]

    File.rm!(log)
    File.mkdir!(log)
    assert ServeControl.logs(3, deps(c, [])) == 1
    assert Enum.join(said(), "\n") =~ "ncode serve could not read its log #{log}."

    # a regular file it may not open: the open error, not the type check
    File.rmdir!(log)
    File.write!(log, "secret\n")
    File.chmod!(log, 0o000)
    on_exit(fn -> File.chmod(log, 0o600) end)
    assert ServeControl.logs(3, deps(c, [])) == 1
    assert said() == ["ncode: ncode serve could not read its log #{log}."]
    File.chmod!(log, 0o600)
  end

  test "without HOME every command says so and runs nothing", c do
    d = deps(c, home: nil)

    for command <- [
          &ServeControl.install/1,
          &ServeControl.start/1,
          &ServeControl.status/1,
          &ServeControl.stop/1
        ] do
      assert command.(d) == 1
    end

    assert ServeControl.logs(3, d) == 1
    refute_received {:run, _, _}
    lines = said()
    assert length(lines) == 5
    assert Enum.all?(lines, &(&1 == "ncode: ncode serve needs HOME to find its files."))

    assert ServeControl.deps(home: c.home).state_dir == Serve.state_dir(c.home)
  end

  test "a runtime folder that cannot be resolved is a sentence, never not running", c do
    # a usable home, no probe override: the default probe uses the injected paths
    d = c |> deps(paths: fn -> :error end) |> Keyword.delete(:probe)

    for command <- [&ServeControl.stop/1, &ServeControl.start/1, &ServeControl.install/1] do
      assert command.(d) == 1
      text = Enum.join(said(), "\n")
      assert text =~ "ncode: ncode serve could not locate its runtime folder; check HOME."
      refute text =~ "not running"
      refute text =~ "ncode serve stopped."
    end

    refute_received {:run, _, _}
    refute_received {:signal, _}

    assert ServeControl.update_preflight(d) ==
             {:refuse,
              %{
                status: 3,
                message: "ncode could not tell whether ncode serve is running.",
                action: "Run ncode serve status, stop it if it runs, then run ncode update again."
              }}
  end

  test "an install record it cannot read is never taken as not installed", c do
    path = Path.join(c.state, "serve_install.json")

    for bytes <- [
          ~s({"method":"systemd","x":{"y":1}}),
          ~s({"method":"nohup","bin":"#{String.duplicate("a", 5_000)}"}),
          ~s({"method":"cron"}),
          ~s({"method":"nohup","method":"systemd"}),
          "not json",
          # a present key must have its type: an explicit null is invalid
          ~s({"method":"nohup","cron":null}),
          ~s({"method":"systemd","linger":null}),
          ~s({"method":"nohup","bin":null}),
          ~s({"method":"systemd","installed_at":null})
        ] do
      File.write!(path, bytes)
      assert ServeControl.start(deps(c, [])) == 1
      refute_received {:run, "sh", _}
      refute_received {:run, "systemctl", ["--user", "start", _]}
      assert Enum.join(said(), "\n") =~ "could not read its install record"

      assert ServeControl.status(deps(c, probe: fn -> :stopped end)) == 1
      assert Enum.join(said(), "\n") =~ "Installed: unknown (its install record"
    end
  end

  test "update preflight clears only a confirmed absence", c do
    stopped = fn -> :stopped end
    assert ServeControl.update_preflight(deps(c, probe: stopped)) == :clear

    assert ServeControl.update_preflight(
             deps(c, probe: stopped, dial: fn _ -> {:error, :econnrefused} end)
           ) == :clear

    assert ServeControl.update_preflight(deps(c, probe: fn -> {:running, %{pid: 7}} end)) ==
             {:refuse,
              %{
                status: 3,
                message: "ncode serve is running (pid 7).",
                action: "Run ncode serve stop, then ncode update, then start ncode serve again."
              }}

    assert ServeControl.update_preflight(deps(c, probe: fn -> {:unreachable, %{pid: 9}} end)) ==
             {:refuse,
              %{
                status: 3,
                message: "ncode serve (pid 9) does not answer.",
                action: "Run ncode serve stop, then ncode update."
              }}

    assert ServeControl.update_preflight(
             deps(c, probe: fn -> {:incompatible, %{pid: nil, version: nil}} end)
           ) ==
             {:refuse,
              %{
                status: 3,
                message: "ncode serve version unknown (pid unknown) is running.",
                action: "Stop it with the ncode that started it, then run ncode update."
              }}

    indeterminate =
      {:refuse,
       %{
         status: 3,
         message: "ncode could not tell whether ncode serve is running.",
         action: "Run ncode serve status, stop it if it runs, then run ncode update again."
       }}

    for extra <- [
          [probe: fn -> :unknown end],
          [probe: stopped, dial: fn _ -> :ok end],
          [probe: stopped, dial: fn _ -> {:error, :timeout} end],
          [probe: stopped, paths: fn -> :error end]
        ] do
      assert ServeControl.update_preflight(deps(c, extra)) == indeterminate
    end

    # Q19: "no manifest and no listening socket". A stale manifest, or one
    # that cannot be read, beside a socket nobody listens on is not that.
    manifest = Path.join(c.state, "daemon.json")
    refused = fn _ -> {:error, :econnrefused} end
    File.write!(manifest, ~s({"pid": 7}))
    assert ServeControl.update_preflight(deps(c, probe: stopped, dial: refused)) == indeterminate

    File.chmod!(manifest, 0o000)
    on_exit(fn -> File.chmod(manifest, 0o600) end)
    assert ServeControl.update_preflight(deps(c, probe: stopped, dial: refused)) == indeterminate
    File.chmod!(manifest, 0o600)

    refute_received {:run, _, _}
  end

  # -- what "stopped" hides (pass 89a C14, C15, T14-F3/F8) ------------------------

  @serve_line "/opt/ncode/erts-16.3.1/bin/beam.smp -- -root /opt/ncode -bindir /opt/ncode/erts-16.3.1/bin " <>
                "-progname erl -- -noshell -extra --eval SwarmCodeCLI.Release.main(System.argv()) -- serve --foreground"

  # The full-screen release (`bin/swarm_code_cli start`: `elixir --no-halt`).
  @tui_line "/opt/ncode/erts-16.3.1/bin/beam.smp -- -root /opt/ncode -bindir /opt/ncode/erts-16.3.1/bin " <>
              "-progname erl -- -noshell -extra --no-halt"

  defp iso_ago(seconds),
    do: (System.os_time(:second) - seconds) |> DateTime.from_unix!() |> DateTime.to_iso8601()

  # A file where the manifest goes; what it says comes from `read_manifest`.
  defp manifest!(c) do
    path = Path.join(c.state, "daemon.json")
    File.write!(path, ~s({"stand-in": true}))
    File.chmod!(path, 0o600)
    path
  end

  # updates lane round 3 (B5): a stale manifest is never moved or removed by a
  # control (a serve publishing at that moment would lose its own); the
  # serve's own start removes it under the lease (`Stack.clear_stale/1`), and
  # every word says so.
  @stale_action "Start ncode serve once (it removes that file when it starts) and stop it with ncode serve stop, then run ncode update again."

  # round 8 (C14/D26): a record whose pid is not a serve (a process of another
  # user may have its number, so kill -0 cannot answer) is never settled by
  # trying again; each record's words give its own way out once the user has
  # checked: a serve's start removes a manifest under the lease, ncode doctor
  # replaces an owner record while the lease is free, and a storage record is
  # removed by hand (a start prunes only the records of processes that are gone).
  defp manifest_way_out(pid),
    do:
      "Check it with ps -p #{pid} -o command=; if it is ncode serve, end it with kill #{pid}, then try again; if it is not, and ps -A -o pid=,command= lists no ncode serve, start ncode serve once (it removes that file when it starts) and stop it with ncode serve stop, then try again."

  defp storage_way_out(pid, marker),
    do:
      "Check it with ps -p #{pid} -o command=; if it is ncode serve, wait for it or end it with kill #{pid}, then try again; if it is not, and ps -A -o pid=,command= lists no ncode serve, remove #{marker}, then try again."

  defp lease_way_out(pid),
    do:
      "Check it with ps -p #{pid} -o command=; if it is ncode serve, wait for it or end it with kill #{pid}; if it is not ncode, run ncode doctor: when nothing is using your conversations it replaces the record that names process #{pid} and removes it when it is done (when something is, it says a session is open), then try again."

  test "C14: a stale manifest is named by status, refused by update, left by stop with the way out; once a serve's start cleared it, update clears",
       c do
    manifest = manifest!(c)
    at = iso_ago(3_600)
    read = fn _path -> {:ok, %{pid: 9, started_at: at}} end

    d =
      deps(c,
        probe: fn -> :stopped end,
        dial: fn _ -> {:error, :econnrefused} end,
        read_manifest: read,
        liveness: fn 9, _ -> :gone end
      )

    assert ServeControl.status(d) == 1

    assert hd(said()) ==
             "ncode serve: not running (it left #{manifest} behind; starting ncode serve once removes it)"

    assert File.exists?(manifest)
    assert ServeControl.installable?(d)

    assert ServeControl.update_preflight(d) ==
             {:refuse,
              %{
                status: 3,
                message: "ncode serve is not running, but it left #{manifest} behind.",
                action: @stale_action
              }}

    assert ServeControl.stop(d) == 0

    assert said() == [
             "ncode serve is not running; it left #{manifest} behind.",
             "  ncode update refuses while it is there. " <> @stale_action
           ]

    assert File.read!(manifest) == ~s({"stand-in": true})
    assert File.ls!(c.state) == ["daemon.json"]
    refute_received {:signal, _}

    # what a serve's start does under the lease (`Stack.clear_stale/1`)
    File.rm!(manifest)
    assert ServeControl.update_preflight(d) == :clear
  end

  test "C14: a pid a later process took is stale; a live writer, or a pid it cannot check, is undecided",
       c do
    manifest = manifest!(c)

    at = iso_ago(3_600)

    base = [
      probe: fn -> :stopped end,
      dial: fn _ -> {:error, :econnrefused} end,
      read_manifest: fn _ -> {:ok, %{pid: 9, started_at: at}} end
    ]

    seen = fn elapsed ->
      fn 9 -> {:ok, %{uid: 1000, elapsed_s: elapsed, command: "/bin/zsh"}} end
    end

    for {state, identify} <- [
          # started before the manifest says: its writer
          {:alive, seen.(3_660)},
          {:alive, fn 9 -> :error end},
          {:unknown, seen.(5)}
        ] do
      d = deps(c, base ++ [liveness: fn 9, _ -> state end, identify: identify])
      assert ServeControl.stop(d) == 1

      # round 8 (C14/D26): retrying cannot settle a pid that is not a serve,
      # so the words also give the way out once the user has checked
      assert said() == [
               "ncode: process 9, named in #{manifest}, may still run, and nothing answers on its socket.",
               "  " <> manifest_way_out(9)
             ]

      assert File.exists?(manifest)

      assert {:refuse,
              %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d)
    end

    refute_received {:signal, _}

    # started an hour after the manifest: the pid was reused, so it is stale
    # (named, and left for a serve's start)
    assert ServeControl.stop(
             deps(c, base ++ [liveness: fn 9, _ -> :alive end, identify: seen.(5)])
           ) ==
             0

    assert hd(said()) == "ncode serve is not running; it left #{manifest} behind."
    assert File.exists?(manifest)
    refute_received {:signal, _}
  end

  test "C14: another version's manifest, one it cannot read, one replaced while checked, or a serve that took the lease meanwhile stays",
       c do
    manifest = manifest!(c)
    base = [probe: fn -> :stopped end, dial: fn _ -> {:error, :enoent} end]

    for {read, words} <- [
          {fn _ -> {:error, {:other_version, %{body_version: 2, version: "0.9.0", pid: 9}}} end,
           "#{manifest} names ncode serve version 0.9.0, and nothing answers on its socket."},
          {fn _ -> {:error, :unsafe} end,
           "ncode could not read #{manifest}, and nothing answers on its socket."},
          {fn _ -> {:error, :invalid} end,
           "ncode could not read #{manifest}, and nothing answers on its socket."}
        ] do
      assert ServeControl.stop(deps(c, base ++ [read_manifest: read])) == 1
      assert hd(said()) == "ncode: " <> words
      assert ServeControl.status(deps(c, base ++ [read_manifest: read])) == 1
      assert hd(said()) == "ncode serve: unknown (" <> String.trim_trailing(words, ".") <> ")"
      assert File.read!(manifest) == ~s({"stand-in": true})
    end

    # a serve that started since cleared it and wrote its own (atomic replace)
    # right after stop read the stale one: stop touches no file, so the
    # serve's own stays
    replace = fn path ->
      File.write!(path <> ".new", ~s({"its": "own"}))
      File.rename!(path <> ".new", path)
      {:ok, %{pid: 9, started_at: iso_ago(3_600)}}
    end

    gone = fn 9, _ -> :gone end
    assert ServeControl.stop(deps(c, base ++ [read_manifest: replace, liveness: gone])) == 0
    assert hd(said()) == "ncode serve is not running; it left #{manifest} behind."
    assert File.read!(manifest) == ~s({"its": "own"})
    assert File.ls!(c.state) == ["daemon.json"]
    refute_received {:signal, _}
  end

  test "C15: a serve that holds the lease with no manifest is starting or stopping; only a confirmed one is signalled",
       c do
    lease = fn -> {:ok, %{pid: 77, acquired_at: iso_ago(60)}} end

    seen = fn uid, elapsed, cmd ->
      fn 77 -> {:ok, %{uid: uid, elapsed_s: elapsed, command: cmd}} end
    end

    base = [probe: fn -> :stopped end, lease: lease]
    alive = fn 77, _ -> :alive end
    linked = seen.(1000, 120, @serve_line)

    transitional =
      {:refuse,
       %{
         status: 3,
         message: "ncode serve (pid 77) is starting or stopping.",
         action: "Run ncode serve stop, then ncode update."
       }}

    assert ServeControl.update_preflight(deps(c, base ++ [liveness: alive, identify: linked])) ==
             transitional

    assert ServeControl.status(deps(c, base ++ [liveness: alive, identify: linked])) == 1
    assert hd(said()) == "ncode serve: starting or stopping (pid 77)"

    # this installation's, started before it took the lease: SIGTERM, then its end
    ends = sequence([:alive, :gone])

    assert ServeControl.stop(
             deps(c, base ++ [liveness: fn 77, _ -> ends.() end, identify: linked])
           ) ==
             0

    assert_received {:signal, 77}
    assert said() == ["ncode serve stopped."]

    # a serve it cannot link to the lease: refused by update, never signalled
    for identify <- [
          seen.(1000, 5, @serve_line),
          seen.(1000, 120, String.replace(@serve_line, "/opt/ncode", "/srv/other"))
        ] do
      d = deps(c, base ++ [liveness: alive, identify: identify])
      assert ServeControl.update_preflight(d) == transitional
      assert ServeControl.stop(d) == 1

      assert said() == [
               "ncode: ncode serve (pid 77) is starting or stopping, and ncode could not confirm that process is it.",
               "  Check it with ps -p 77 -o command=; if it is ncode serve, end it with kill 77, or wait and run ncode serve stop again."
             ]
    end

    refute_received {:signal, _}

    # what ncode knows is not a serve (the full-screen release, `start`: its
    # arguments after `-extra` are `--no-halt`), a holder that is gone,
    # another uid's process, a -p of this installation whose prompt ends like
    # a serve's arguments: nothing of a serve
    headless =
      String.replace_suffix(@serve_line, " -- serve --foreground", " -- -p fix it") <>
        " -- serve --foreground"

    for {liveness, identify} <- [
          {alive, seen.(1000, 120, @tui_line)},
          {fn 77, _ -> :gone end, linked},
          {alive, seen.(0, 120, @serve_line)},
          {alive, seen.(1000, 120, headless)}
        ] do
      d = deps(c, base ++ [liveness: liveness, identify: identify])
      assert ServeControl.update_preflight(d) == :clear
      assert ServeControl.stop(d) == 0
      assert said() == ["ncode serve is not running."]
    end

    # a holder it cannot tell: undecided, never signalled
    for {extra, words} <- [
          {[liveness: fn 77, _ -> :unknown end, identify: linked],
           "ncode: ncode could not tell what process 77, which is using your conversations, is."},
          {[liveness: alive, identify: fn 77 -> :error end],
           "ncode: ncode could not tell what process 77, which is using your conversations, is."},
          {[lease: fn -> :error end, owner_record: "/x/instance_owner.json"],
           "ncode: ncode could not read /x/instance_owner.json, which names the process using your conversations."}
        ] do
      d = deps(c, base ++ extra)

      assert {:refuse, %{message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d)

      assert ServeControl.stop(d) == 1
      assert hd(said()) == words
    end

    refute_received {:signal, _}
  end

  test "C15: the lease's owner record is read where the serve keeps it, bounded, never through a link",
       c do
    # The canonical Linux data folder (`deps` says platform :linux), XDG ignored.
    data = Path.join([c.home, ".local", "share", "swarm-code"])
    record = Path.join(data, "instance_owner.json")
    File.mkdir_p!(data)
    # no `lease:` stand-in: the default reader
    d = fn extra -> deps(c, [probe: fn -> :stopped end] ++ extra) end
    serve = fn 77 -> {:ok, %{uid: 1000, elapsed_s: 120, command: @serve_line}} end

    File.write!(record, Jason.encode!(%{"pid" => 77, "acquired_at" => iso_ago(60), "x" => "y"}))

    assert {:refuse, %{message: "ncode serve (pid 77) is starting or stopping."}} =
             ServeControl.update_preflight(d.(liveness: fn 77, _ -> :alive end, identify: serve))

    for bytes <- ["not json", ~s({"pid": "77"}), ~s({"acquired_at": "x"})] do
      File.write!(record, bytes)

      assert {:refuse, %{message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d.([]))
    end

    File.rm!(record)
    File.ln_s!("/etc/hosts", record)

    assert {:refuse, %{message: "ncode could not tell whether ncode serve is running."}} =
             ServeControl.update_preflight(d.([]))

    File.rm!(record)
    assert ServeControl.update_preflight(d.([])) == :clear
  end

  test "C15: systemd starting, restarting or stopping ncode's own unit: update refuses, stop asks systemd",
       c do
    own_unit!(c)
    base = [probe: fn -> :stopped end]

    for state <- ["activating", "deactivating", "active", "reloading"] do
      d = deps(c, base ++ [run: runner(self(), [unit_state(state, 1)])])

      assert ServeControl.update_preflight(d) ==
               {:refuse,
                %{
                  status: 3,
                  message: "ncode serve is starting or stopping under systemd (#{state}).",
                  action: "Run ncode serve stop, then ncode update."
                }}

      assert ServeControl.status(d) == 1
      assert hd(said()) == "ncode serve: starting or stopping under systemd (#{state})"
    end

    after_stop = fn states ->
      next = sequence(states)

      {&match?(
         {"systemctl",
          ["--user", "show", "-p", "ActiveState", "-p", "NRestarts", "ncode.service"]},
         &1
       ), fn -> {"ActiveState=#{next.()}\nNRestarts=1\n", 0} end}
    end

    _ = runs()

    assert ServeControl.stop(
             deps(c, base ++ [run: runner(self(), [after_stop.(["activating", "inactive"])])])
           ) == 0

    assert said() == ["ncode serve stopped."]
    assert {"systemctl", ["--user", "stop", "ncode.service"]} in runs()

    assert ServeControl.stop(
             deps(c, base ++ [run: runner(self(), [after_stop.(["activating"])])])
           ) == 1

    assert hd(said()) ==
             "ncode: ncode serve was starting or stopping under systemd (activating), and ncode could not confirm it stopped."

    refute_received {:signal, _}

    # systemd that does not answer: undecided; inactive or failed: clear
    failing =
      {&match?({"systemctl", ["--user", "show", "-p", "ActiveState" | _]}, &1),
       {"Failed to connect to bus\n", 1}}

    d = deps(c, base ++ [run: runner(self(), [failing])])

    assert {:refuse, %{message: "ncode could not tell whether ncode serve is running."}} =
             ServeControl.update_preflight(d)

    assert ServeControl.stop(d) == 1
    assert hd(said()) == "ncode: systemd did not say whether ncode.service is running."

    for state <- ["inactive", "failed"] do
      assert ServeControl.update_preflight(
               deps(c, base ++ [run: runner(self(), [unit_state(state, 0)])])
             ) ==
               :clear
    end

    # no unit of ncode's own, or macOS: systemd is never asked
    _ = runs()
    assert ServeControl.update_preflight(deps(c, base ++ [platform: :macos])) == :clear
    File.rm!(c.unit)
    assert ServeControl.update_preflight(deps(c, base)) == :clear
    refute_received {:run, "systemctl", _}
  end

  # pass 89a gate C (integrated): `install` and `start` acted on the raw
  # probe's "stopped", which a serve that holds the lease or has its storage
  # open (no manifest yet), a unit systemd is starting, or a manifest ncode
  # cannot read also gives. Install then enabled the unit again (a no-op on an
  # active one), waited, and its rollback ran `disable --now`, which stopped
  # the live serve and its clients' runs; start launched a second serve. They
  # now settle it first, and only a confirmed absence goes on.
  test "gate C: install and start change nothing while a serve may be starting or stopping, or cannot be told",
       c do
    written = System.os_time(:second) - 30
    alive = fn 77, _ -> :alive end
    serve = fn 77 -> {:ok, %{uid: 1000, elapsed_s: 120, command: @serve_line}} end
    show = ["--user", "show", "-p", "ActiveState", "-p", "NRestarts", "ncode.service"]

    cases = [
      # (a) a live serve's owner record (it holds the lease, no manifest yet)
      {:lease,
       [
         lease: fn -> {:ok, %{pid: 77, acquired_at: iso_ago(60)}} end,
         liveness: alive,
         identify: serve
       ], "ncode: ncode serve (pid 77) is starting or stopping."},
      # (a) its storage record alone (the moments the lease has no owner record)
      {:storage,
       [
         lifecycle: fn -> {:ok, [{77, written, ServeLifecycle.path(c.state, 77)}]} end,
         liveness: alive,
         identify: serve
       ], "ncode: ncode serve (pid 77) is starting or stopping."},
      # (b) systemd is starting ncode's own unit
      {:unit, [run: runner(self(), [unit_state("activating", 0)])],
       "ncode: ncode serve is starting or stopping under systemd (activating)."},
      # (c) a manifest whose read fails: the bounded `id -u` gave no uid, so
      # the controls' own probe (no stand-in) reads nothing and says stopped
      # (`:identity_unavailable`)
      {:manifest, [uid: fn -> :error end],
       "ncode: ncode could not read #{Path.join(c.state, "daemon.json")}, "}
    ]

    for {kind, extra, first} <- cases, control <- [:install, :start] do
      if kind == :unit, do: own_unit!(c)
      if kind == :manifest, do: manifest!(c)
      before = File.ls!(c.state)
      unit_before = File.read(c.unit)

      d =
        if kind == :manifest,
          do: Keyword.delete(deps(c, extra), :probe),
          else: deps(c, [probe: fn -> :stopped end] ++ extra)

      if kind == :manifest, do: assert(ServeControl.probe(d) == :stopped)
      code = apply(ServeControl, control, [d])

      # Nothing changed: no write, linger, crontab, systemctl change or launch;
      # only systemd's own answer about the unit was asked for (b).
      expected = if kind == :unit, do: [{"systemctl", show}], else: []
      assert {control, kind, runs()} == {control, kind, expected}
      assert code == 1
      {out, err} = streams()
      assert out == []
      assert [line, "  " <> _action] = err
      assert String.starts_with?(line, first), "#{control} #{kind}: #{inspect(err)}"

      refute_received {:signal, _}
      assert File.ls!(c.state) == before
      assert File.read(c.unit) == unit_before
      refute File.exists?(Path.join(c.state, "serve_install.json"))
      File.rm(c.unit)
      File.rm(Path.join(c.state, "daemon.json"))
    end
  end

  test "gate C: install and start go on when nothing runs, and start also over a stale manifest",
       c do
    manifest = manifest!(c)
    stale = [read_manifest: fn _path -> {:ok, %{pid: 9, started_at: iso_ago(3_600)}} end]

    gone = [
      liveness: fn
        9, _ms -> :gone
        _pid, _ms -> :alive
      end
    ]

    # a stale manifest: the serve's own start removes it, under the lease
    assert ServeControl.start(
             deps(c, stale ++ gone ++ [probe: sequence([:stopped, {:running, %{pid: 7}}])])
           ) == 0

    assert_received {:run, "sh", _launch}
    assert File.exists?(manifest)
    _ = said()
    _ = runs()

    assert ServeControl.install(deps(c, stale ++ gone ++ [run: runner(self(), [main_pid("7")])])) ==
             0

    assert_received {:run, "systemctl", ["--user", "enable", "--now", "ncode.service"]}
  end

  # The words of a manifest naming process 1, or a pid that may still run,
  # send the user to start ncode serve once (its own start removes it under
  # the lease): start goes on there while nobody holds the lease, records its
  # storage or answers, and the unit is idle; install does not.
  test "gate C: start goes on over a leftover manifest its words send to it; install and a held serve do not",
       c do
    manifest = manifest!(c)
    show = ["--user", "show", "-p", "ActiveState", "-p", "NRestarts", "ncode.service"]

    init = [read_manifest: fn _path -> {:ok, %{pid: 1}} end]

    alive = [
      read_manifest: fn _path -> {:ok, %{pid: 9, started_at: iso_ago(3_600)}} end,
      liveness: fn 9, _ms -> :alive end,
      identify: fn 9 -> :error end
    ]

    for extra <- [init, alive] do
      launched = [probe: sequence([:stopped, {:running, %{pid: 7}}])]
      assert ServeControl.start(deps(c, extra ++ launched)) == 0
      assert_received {:run, "sh", _launch}
      assert File.exists?(manifest)
      _ = said()
      _ = runs()

      # install refuses with the manifest's own words, before any change
      assert ServeControl.install(deps(c, extra ++ [probe: fn -> :stopped end])) == 1
      refute_received {:run, _, _}
      refute File.exists?(c.unit)
      _ = said()

      # systemd is starting ncode's unit: start refuses too, saying so
      own_unit!(c)
      busy = [probe: fn -> :stopped end, run: runner(self(), [unit_state("activating", 0)])]
      assert ServeControl.start(deps(c, extra ++ busy)) == 1

      assert said() == [
               "ncode: ncode serve is starting or stopping under systemd (activating).",
               "  Wait a moment, then run ncode serve status."
             ]

      # asked twice: once before the manifest, once more for start
      assert runs() == [{"systemctl", show}, {"systemctl", show}]
      File.rm!(c.unit)
    end

    # a serve holding the lease beside a manifest naming a pid that may run:
    # refused, nothing launched
    held =
      alive ++
        [
          probe: fn -> :stopped end,
          lease: fn -> {:ok, %{pid: 77, acquired_at: iso_ago(60)}} end,
          liveness: fn
            77, _ms -> :alive
            9, _ms -> :alive
          end,
          identify: fn
            77 -> {:ok, %{uid: 1000, elapsed_s: 120, command: @serve_line}}
            9 -> :error
          end
        ]

    assert ServeControl.start(deps(c, held)) == 1
    assert hd(said()) =~ "ncode: process 9, named in #{manifest}, may still run"
    refute_received {:run, _, _}
    refute_received {:signal, _}
  end

  test "T14-F3/F8: no manifest, or one it cannot read, beside a socket that answers or cannot be ruled out is never 'not running'",
       c do
    manifest = Path.join(c.state, "daemon.json")
    socket = Path.join(c.state, "daemon.sock")
    on_exit(fn -> File.chmod(manifest, 0o600) end)

    for dial <- [fn _ -> :ok end, fn _ -> {:error, :timeout} end, fn _ -> {:error, :eacces} end],
        unreadable? <- [false, true] do
      if unreadable? do
        File.write!(manifest, "x")
        File.chmod!(manifest, 0o000)
      else
        _ = File.rm(manifest)
      end

      d = deps(c, probe: fn -> :stopped end, dial: dial)
      assert ServeControl.stop(d) == 1
      [first | _] = said()
      refute first =~ "not running"
      assert first =~ socket
      assert ServeControl.status(d) == 1
      assert hd(said()) =~ "ncode serve: unknown ("

      assert {:refuse,
              %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d)
    end

    refute_received {:signal, _}
    refute_received {:run, _, _}
  end

  # Round 12 (C14/D26): a socket path no serve can listen on, with no owner
  # record, storage record or manifest, through the controls' real dial
  # (`dial:` removed from the stubs). A path longer than a socket address
  # holds (OTP 28 exits the caller with :badarg) and a file where the runtime
  # folder must be (:enotdir) are still refused, never "not running", but
  # with words that say what changes them, never "again in a moment"; a
  # dial that timed out keeps those. Once the path is repaired (the file
  # renamed, or a socket path of a usable length), the same checks clear.
  test "round 12: a socket path no serve can use is refused with what repairs it; repaired, it clears",
       c do
    real_dial = fn extra ->
      c |> deps([probe: fn -> :stopped end] ++ extra) |> Keyword.delete(:dial)
    end

    at = fn socket ->
      [
        paths: fn ->
          {:ok, %{socket: socket, manifest: Path.join(Path.dirname(socket), "daemon.json")}}
        end
      ]
    end

    long = Path.join([c.state, String.duplicate("s", 120), "daemon.sock"])
    bytes = byte_size(long)
    file = Path.join(c.state, "runtime")
    File.write!(file, "not a folder")
    under_file = Path.join(file, "daemon.sock")

    for {socket, message, action} <- [
          {long,
           "#{long} is #{bytes} bytes long, more than a socket path can hold (103), so no ncode serve can listen there.",
           "ncode serve keeps its socket under your home folder, so it cannot run with this one: it needs a home folder whose path is at least #{bytes - 103} bytes shorter. Waiting does not change this."},
          {under_file, "#{file} is not a folder, so no ncode serve can listen on #{under_file}.",
           "Check it with ls -ld #{file}; if nothing uses it, rename it (for example to #{file}.moved) so ncode can make its folder there, then try again."}
        ] do
      d = real_dial.(at.(socket))

      assert ServeControl.status(d) == 1

      assert Enum.take(said(), 2) == [
               "ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")",
               "  " <> action
             ]

      assert ServeControl.stop(d) == 1
      assert said() == ["ncode: " <> message, "  " <> action]

      assert {:refuse,
              %{
                status: 3,
                message: "ncode could not tell whether ncode serve is running.",
                action: "Run ncode serve status, stop it if it runs, then run ncode update again."
              }} = ServeControl.update_preflight(d)
    end

    # a dial that timed out may change by waiting, and says so
    d =
      deps(
        c,
        at.(under_file) ++ [probe: fn -> :stopped end, dial: fn _ -> {:error, :timeout} end]
      )

    assert ServeControl.status(d) == 1

    assert Enum.take(said(), 2) == [
             "ncode serve: unknown (ncode could not tell whether something answers on #{under_file})",
             "  Run ncode serve status again in a moment."
           ]

    # repaired: the file renamed as the words say, and a socket path of a
    # usable length (its folder not made yet): nothing answers, so clear
    File.rename!(file, file <> ".moved")
    short = Path.join([c.state, "run", "daemon.sock"])

    for socket <- [under_file, short] do
      d = real_dial.(at.(socket))
      assert ServeControl.update_preflight(d) == :clear
      assert ServeControl.status(d) == 1
      assert hd(said()) == "ncode serve: not running"
      assert ServeControl.stop(d) == 0
      assert said() == ["ncode serve is not running."]
    end

    refute_received {:signal, _}
    refute_received {:run, _, _}
  end

  # -- updates lane round 2: evidence that disagrees is never a stop -------------

  test "a manifest beside a live serve holding the lease must agree before it is signalled", c do
    manifest = manifest!(c)
    at = iso_ago(3_600)

    held = fn read, liveness ->
      deps(c,
        probe: fn -> :stopped end,
        read_manifest: read,
        lease: fn -> {:ok, %{pid: 77, acquired_at: iso_ago(60)}} end,
        liveness: liveness,
        identify: fn
          77 -> {:ok, %{uid: 1000, elapsed_s: 120, command: @serve_line}}
          # the manifest's own pid: ps cannot tell when it started
          _other -> :error
        end
      )
    end

    alive = fn _pid, _ -> :alive end

    # Another body version's serve (R1): exit 1, never signalled, the manifest
    # kept, and the words send the user to the ncode that started it.
    foreign = fn _ ->
      {:error, {:other_version, %{body_version: 2, version: "0.9.0", pid: 77}}}
    end

    d = held.(foreign, alive)
    assert ServeControl.stop(d) == 1

    assert said() == [
             "ncode: #{manifest} names ncode serve version 0.9.0, and process 77, a serve using your conversations, does not answer on its socket.",
             "  Stop it with the ncode that started it (version 0.9.0), or end process 77 yourself after checking it is ncode serve: ps -p 77 -o command="
           ]

    assert ServeControl.status(d) == 1

    assert hd(said()) ==
             "ncode serve: unknown (#{manifest} names ncode serve version 0.9.0, and process 77, a serve using your conversations, does not answer on its socket)"

    assert {:refuse,
            %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
             ServeControl.update_preflight(d)

    # this version, naming another pid that may still run; or one it cannot read
    for {read, words} <- [
          {fn _ -> {:ok, %{pid: 9, started_at: at}} end,
           "ncode: process 9, named in #{manifest}, may still run, and nothing answers on its socket."},
          {fn _ -> {:error, :invalid} end,
           "ncode: ncode serve (pid 77) is starting or stopping, and ncode could not read #{manifest}."}
        ] do
      d = held.(read, alive)
      assert ServeControl.stop(d) == 1
      assert hd(said()) == words
      assert {:refuse, %{status: 3}} = ServeControl.update_preflight(d)
    end

    refute_received {:signal, _}
    refute_received {:run, "systemctl", ["--user", "stop", _]}
    assert File.read!(manifest) == ~s({"stand-in": true})

    # one that agrees: it names the holder, or its writer is gone (what the
    # starting serve clears); only then is the holder signalled
    for read <- [
          fn _ -> {:ok, %{pid: 77, started_at: at}} end,
          fn _ -> {:ok, %{pid: 9, started_at: at}} end
        ] do
      ends = sequence([:alive, :gone])

      liveness = fn
        77, _ -> ends.()
        9, _ -> :gone
      end

      assert ServeControl.stop(held.(read, liveness)) == 0
      assert_received {:signal, 77}
      assert said() == ["ncode serve stopped."]
    end
  end

  test "ncode's own unit that cannot be asked about is never 'not running'; no unit at all is",
       c do
    stopped = fn -> :stopped end

    no_systemctl = fn
      "systemctl" -> nil
      other -> "/usr/bin/" <> other
    end

    undecided = "ncode could not tell whether ncode serve is running."

    # no systemctl to ask
    own_unit!(c)
    d = deps(c, probe: stopped, find: no_systemctl)
    assert {:refuse, %{status: 3, message: ^undecided}} = ServeControl.update_preflight(d)
    assert ServeControl.stop(d) == 1

    assert said() == [
             "ncode: ncode could not find systemctl to ask whether ncode.service is running.",
             "  If ncode.service does not run here, remove #{c.unit}, then try again."
           ]

    assert ServeControl.status(d) == 1

    assert hd(said()) ==
             "ncode serve: unknown (ncode could not find systemctl to ask whether ncode.service is running)"

    # a unit file it cannot read: through a link, or one it may not open
    own = File.read!(c.unit)
    elsewhere = Path.join(c.home, "ncode.service.real")
    File.write!(elsewhere, own)
    File.rm!(c.unit)
    File.ln_s!(elsewhere, c.unit)
    on_exit(fn -> File.chmod(c.unit, 0o600) end)

    for unreadable <- [:link, :mode] do
      if unreadable == :mode do
        File.rm!(c.unit)
        File.write!(c.unit, own)
        File.chmod!(c.unit, 0o000)
      end

      d = deps(c, probe: stopped)
      assert {:refuse, %{status: 3, message: ^undecided}} = ServeControl.update_preflight(d)
      assert ServeControl.stop(d) == 1

      assert said() == [
               "ncode: ncode could not read #{c.unit}, so it could not tell whether systemd runs ncode serve.",
               "  Check it with systemctl --user status ncode.service; if no serve runs under it, move that file away, then try again."
             ]
    end

    File.chmod!(c.unit, 0o600)
    refute_received {:run, "systemctl", _}
    refute_received {:signal, _}

    # a unit the user wrote is not ncode's own; no unit at all, with or
    # without systemctl, is no unit
    File.write!(c.unit, "[Unit]\nDescription=mine\n")
    assert ServeControl.update_preflight(deps(c, probe: stopped)) == :clear
    File.rm!(c.unit)
    assert ServeControl.update_preflight(deps(c, probe: stopped)) == :clear
    assert ServeControl.update_preflight(deps(c, probe: stopped, find: no_systemctl)) == :clear
    refute_received {:run, "systemctl", _}
  end

  test "a unit stop is confirmed only by systemd's own inactive or failed, even when its file goes",
       c do
    own_unit!(c)
    test = self()

    # `systemctl --user stop` also removes the unit file (a reinstall, a hand
    # edit); systemd still says what it is doing
    answering = fn states ->
      next = sequence(states)

      [
        {&match?({"systemctl", ["--user", "stop", "ncode.service"]}, &1),
         fn ->
           File.rm!(c.unit)
           send(test, :unit_removed)
           {"", 0}
         end},
        {&match?({"systemctl", ["--user", "show", "-p", "ActiveState" | _]}, &1),
         fn ->
           case next.() do
             :fails -> {"Failed to connect to bus\n", 1}
             state -> {"ActiveState=#{state}\nNRestarts=1\n", 0}
           end
         end}
      ]
    end

    for states <- [["activating"], ["activating", :fails], ["activating", "deactivating"]] do
      own_unit!(c)
      d = deps(c, probe: fn -> :stopped end, run: runner(test, answering.(states)))
      assert ServeControl.stop(d) == 1
      assert_received :unit_removed

      assert hd(said()) ==
               "ncode: ncode serve was starting or stopping under systemd (activating), and ncode could not confirm it stopped."
    end

    # its own answer, after the file went: a stop
    own_unit!(c)

    assert ServeControl.stop(
             deps(c,
               probe: fn -> :stopped end,
               run: runner(test, answering.(["activating", "inactive"]))
             )
           ) == 0

    assert said() == ["ncode serve stopped."]
    refute_received {:signal, _}
  end

  test "a busy unit beside a socket that answers or cannot be ruled out, or a holder it cannot tell, is never a stop",
       c do
    own_unit!(c)
    test = self()

    unit = fn ->
      next = sequence(["activating", "inactive"])

      {&match?({"systemctl", ["--user", "show", "-p", "ActiveState" | _]}, &1),
       fn -> {"ActiveState=#{next.()}\nNRestarts=1\n", 0} end}
    end

    unknown_holder = [
      lease: fn -> {:ok, %{pid: 78, acquired_at: iso_ago(60)}} end,
      liveness: fn 78, _ -> :unknown end
    ]

    # conflicting before systemd is asked to stop: it never is
    for extra <- [
          [dial: fn _ -> :ok end],
          [dial: fn _ -> {:error, :timeout} end],
          unknown_holder
        ] do
      _ = runs()
      d = deps(c, [probe: fn -> :stopped end, run: runner(test, [unit.()])] ++ extra)
      assert ServeControl.stop(d) == 1
      refute Enum.any?(said(), &(&1 =~ "stopped."))
      refute {"systemctl", ["--user", "stop", "ncode.service"]} in runs()
      assert {:refuse, %{status: 3}} = ServeControl.update_preflight(d)
    end

    # what appears while systemd stops the unit is checked again before
    # anything says stopped
    for extra <- [
          [dial: sequence([{:error, :enoent}, :ok])],
          [dial: sequence([{:error, :enoent}, {:error, :timeout}])],
          [
            lease: sequence([:none, {:ok, %{pid: 78, acquired_at: iso_ago(60)}}]),
            liveness: fn 78, _ -> :unknown end
          ]
        ] do
      _ = runs()

      extra =
        Enum.map(extra, fn
          {:dial, next} when is_function(next, 0) -> {:dial, fn _ -> next.() end}
          other -> other
        end)

      d = deps(c, [probe: fn -> :stopped end, run: runner(test, [unit.()])] ++ extra)
      assert ServeControl.stop(d) == 1
      assert {"systemctl", ["--user", "stop", "ncode.service"]} in runs()
      refute Enum.any?(said(), &(&1 =~ "stopped."))
    end

    refute_received {:signal, _}
  end

  # -- updates lane round 3 --------------------------------------------------------

  # B5: a control never moves or removes a manifest. One a serve publishes
  # while stop handles a stale one stays at its name, also when stop is
  # interrupted right after (a killed stop could never put a moved one back).
  test "B5: stop never moves or removes a manifest, so one published meanwhile stays at its name, even with stop interrupted",
       c do
    manifest = manifest!(c)
    at = iso_ago(3_600)
    test = self()

    publish = fn ->
      File.write!(manifest <> ".new", ~s({"its": "own"}))
      File.chmod!(manifest <> ".new", 0o600)
      File.rename!(manifest <> ".new", manifest)
    end

    base = [
      probe: fn -> :stopped end,
      dial: fn _ -> {:error, :econnrefused} end,
      liveness: fn 9, _ -> :gone end,
      # a control that moved the file aside would call this; the serve
      # publishes just before it and the control is ended just after
      move: fn from, to ->
        send(test, :moved)
        publish.()
        _ = File.rename(from, to)
        throw({:shutdown_signal, :sigterm})
      end
    ]

    # published right after stop read the stale one
    read = fn _ ->
      publish.()
      {:ok, %{pid: 9, started_at: at}}
    end

    for extra <- [
          [read_manifest: fn _ -> {:ok, %{pid: 9, started_at: at}} end],
          [read_manifest: read]
        ] do
      File.write!(manifest, ~s({"stand-in": true}))
      assert ServeControl.stop(deps(c, base ++ extra)) == 0
      assert hd(said()) == "ncode serve is not running; it left #{manifest} behind."
      assert File.exists?(manifest)
      assert File.ls!(c.state) == ["daemon.json"]
    end

    assert File.read!(manifest) == ~s({"its": "own"})
    refute_received :moved
    refute_received {:signal, _}
  end

  test "a signal that came while stop checked a stale manifest is its exit code, and the file stays",
       c do
    manifest = manifest!(c)
    at = iso_ago(3_600)
    test = self()

    dial = fn _socket ->
      send(test, {:shutdown_signal, :sigterm})
      {:error, :econnrefused}
    end

    d =
      deps(c,
        probe: fn -> :stopped end,
        dial: dial,
        read_manifest: fn _ -> {:ok, %{pid: 9, started_at: at}} end,
        liveness: fn 9, _ -> :gone end
      )

    assert ServeControl.stop(d) == 143
    assert File.read!(manifest) == ~s({"stand-in": true})
    assert File.ls!(c.state) == ["daemon.json"]
  end

  # B1: the lease is held without an owner record for a moment at each end
  # of a serve's storage (`CrossAppLease` takes it before it publishes the
  # record and removes the record before it lets go). The serve's own
  # storage record (`ServeLifecycle`, written before it asks for the lease,
  # removed after its storage closed) covers it. The real storage at both
  # moments: pass89a_serve_close_test.
  test "B1: a serve's storage record is a serve starting or stopping; signalled only when it is this installation's serve",
       c do
    written = System.os_time(:second) - 30

    seen = fn elapsed, cmd ->
      fn 77 -> {:ok, %{uid: 1000, elapsed_s: elapsed, command: cmd}} end
    end

    base = [
      probe: fn -> :stopped end,
      lifecycle: fn -> {:ok, [{77, written, ServeLifecycle.path(c.state, 77)}]} end
    ]

    alive = fn 77, _ -> :alive end

    transitional =
      {:refuse,
       %{
         status: 3,
         message: "ncode serve (pid 77) is starting or stopping.",
         action: "Run ncode serve stop, then ncode update."
       }}

    # this installation's `serve --foreground`, started before it wrote it
    d = deps(c, base ++ [liveness: alive, identify: seen.(120, @serve_line)])
    assert ServeControl.update_preflight(d) == transitional
    assert ServeControl.status(d) == 1
    assert hd(said()) == "ncode serve: starting or stopping (pid 77)"

    ends = sequence([:alive, :alive, :gone])
    d = deps(c, base ++ [liveness: fn 77, _ -> ends.() end, identify: seen.(120, @serve_line)])
    assert ServeControl.stop(d) == 0
    assert_received {:signal, 77}
    assert said() == ["ncode serve stopped."]

    # a bare `serve` (a Mac serve started without --foreground) or another
    # installation's: the record says it is a serve, so it is refused, and
    # never signalled
    for cmd <- [
          String.replace_suffix(@serve_line, " --foreground", ""),
          String.replace(@serve_line, "/opt/ncode", "/srv/other")
        ] do
      d = deps(c, base ++ [liveness: alive, identify: seen.(120, cmd)])
      assert ServeControl.update_preflight(d) == transitional
      assert ServeControl.stop(d) == 1

      assert said() == [
               "ncode: ncode serve (pid 77) is starting or stopping, and ncode could not confirm that process is it.",
               "  Check it with ps -p 77 -o command=; if it is ncode serve, end it with kill 77, or wait and run ncode serve stop again."
             ]
    end

    # updates lane round 9 (C14/D26): a process ps shows is not a serve is
    # still a serve starting or stopping (it may be the record's own writer,
    # started some way ps cannot place), refused and never signalled, but
    # waiting may never end it, so the action is the record's own way out
    # (it was "or wait and run ncode serve stop again"; the round 9 test
    # pins the start window, status and the removal)
    marker = ServeLifecycle.path(c.state, 77)

    d =
      deps(c, base ++ [liveness: alive, identify: seen.(120, "/usr/bin/python3 -m http.server")])

    assert ServeControl.update_preflight(d) == transitional
    assert ServeControl.stop(d) == 1

    assert said() == [
             "ncode: ncode serve (pid 77) is starting or stopping, and ncode could not confirm that process is it.",
             "  " <> storage_way_out(77, marker)
           ]

    refute_received {:signal, _}

    # its pid is gone, or now belongs to a process that started after the
    # record was written: no serve
    for extra <- [
          [liveness: fn 77, _ -> :gone end],
          [liveness: alive, identify: seen.(5, @serve_line)]
        ] do
      d = deps(c, base ++ extra)
      assert ServeControl.update_preflight(d) == :clear
      assert ServeControl.stop(d) == 0
      assert said() == ["ncode serve is not running."]
    end

    # a pid it cannot check, or a folder it cannot read: undecided (round 8:
    # with the record's own way out once the user has checked)
    for {extra, words} <- [
          {[liveness: fn 77, _ -> :unknown end],
           [
             "ncode: ncode could not tell whether process 77, which said an ncode serve was starting, still runs.",
             "  " <> storage_way_out(77, ServeLifecycle.path(c.state, 77))
           ]},
          {[liveness: alive, identify: fn 77 -> :error end],
           [
             "ncode: ncode could not tell whether process 77, which said an ncode serve was starting, still runs.",
             "  " <> storage_way_out(77, ServeLifecycle.path(c.state, 77))
           ]},
          {[lifecycle: fn -> :error end],
           [
             "ncode: ncode could not read #{c.state}, where ncode serve records that it is starting.",
             "  Make that folder yours and readable (mode 700), then try again."
           ]}
        ] do
      d = deps(c, Keyword.merge(base, extra))

      assert {:refuse,
              %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d)

      assert ServeControl.stop(d) == 1
      assert said() == words
    end

    refute_received {:signal, _}
  end

  test "B1: a serve's storage record is its own file, private, listed by pid and time, pruned only when its process is gone",
       c do
    dir = Path.join(c.state, "lifecycle")
    assert ServeLifecycle.markers(dir) == {:ok, []}
    File.mkdir!(dir)
    own = String.to_integer(System.pid())
    {gone, 0} = System.cmd("sh", ["-c", "echo $$"])
    gone = String.to_integer(String.trim(gone))
    File.write!(ServeLifecycle.path(dir, gone), "{}")
    File.write!(ServeLifecycle.path(dir, 77), "{}")
    # not a regular file: listed without a time, never removed by a start
    File.ln_s!("/etc/hosts", ServeLifecycle.path(dir, 78))
    File.write!(Path.join(dir, "serve-storage-x.json"), "{}")
    File.write!(Path.join(dir, "serve.log"), "")

    liveness = fn
      ^gone, _ -> :gone
      _pid, _ -> :alive
    end

    assert {:ok, own_path} = ServeLifecycle.enter(dir, liveness: liveness)
    # round 11: its own name carries a start token of its own
    assert Path.basename(own_path) =~ ~r/\Aserve-storage-#{own}-[0-9a-f]{16}\.json\z/
    assert File.lstat!(own_path).mode |> Bitwise.band(0o777) == 0o600
    assert {:ok, listed} = ServeLifecycle.markers(dir)
    assert listed |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.sort([own, 77, 78])
    assert {78, nil, ServeLifecycle.path(dir, 78)} in listed
    assert {_own, written, ^own_path} = List.keyfind(listed, own, 0)
    assert abs(written - System.os_time(:second)) <= 2

    assert ServeLifecycle.leave(own_path) == :ok
    assert ServeLifecycle.leave(own_path) == :ok
    assert {:ok, after_leave} = ServeLifecycle.markers(dir)
    assert after_leave |> Enum.map(&elem(&1, 0)) |> Enum.sort() == [77, 78]

    # a folder it cannot read is no list
    File.chmod!(dir, 0o000)
    on_exit(fn -> File.chmod(dir, 0o700) end)
    assert ServeLifecycle.markers(dir) == :error
    File.chmod!(dir, 0o700)
    assert ServeLifecycle.markers(nil) == :error
  end

  # B2: a lease holder is a non-serve only when ncode knows its arguments
  # (the full-screen release's `--no-halt`, or the release's `eval` with a
  # first word that is not `serve`). A bare `serve` (a Mac serve the
  # launcher could not normalise), another `serve` word, or arguments ncode
  # cannot place are undecided: refused, never signalled.
  test "B2: a holder that may be a serve, or whose arguments ncode cannot place, is never 'not running'",
       c do
    lease = fn -> {:ok, %{pid: 77, acquired_at: iso_ago(60)}} end

    base = [probe: fn -> :stopped end, lease: lease, liveness: fn 77, _ -> :alive end]
    seen = fn cmd -> fn 77 -> {:ok, %{uid: 1000, elapsed_s: 120, command: cmd}} end end
    bare = String.replace_suffix(@serve_line, " --foreground", "")

    maybe = [
      "ncode: process 77, which is using your conversations, may be an ncode serve that ncode cannot confirm.",
      "  Check it with ps -p 77 -o command=; if it is ncode serve, end it with kill 77, then try again."
    ]

    # round 8 (C14/D26): with the owner record's own way out once the user
    # has checked it is not ncode
    unplaced = [
      "ncode: ncode could not tell what process 77, which is using your conversations, is.",
      "  " <> lease_way_out(77)
    ]

    for {cmd, words} <- [
          {bare, maybe},
          {String.replace_suffix(@serve_line, " --foreground", " status"), maybe},
          {"/usr/bin/python3 -m http.server", unplaced},
          {"/opt/ncode/erts-16.3.1/bin/beam.smp -- -root /opt/ncode -- tui", unplaced}
        ] do
      d = deps(c, base ++ [identify: seen.(cmd)])

      assert {:refuse,
              %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d)

      assert ServeControl.stop(d) == 1
      assert said() == words
      assert ServeControl.status(d) == 1
      refute hd(said()) =~ "not running"
    end

    refute_received {:signal, _}

    # what ncode knows is not a serve: the full-screen release, a -p
    for cmd <- [@tui_line, String.replace_suffix(@serve_line, "serve --foreground", "-p hello")] do
      d = deps(c, base ++ [identify: seen.(cmd)])
      assert ServeControl.update_preflight(d) == :clear
    end
  end

  # B3: with nobody on the socket and no lease holder, a unit systemd is
  # starting or running never outweighs a manifest ncode cannot reconcile:
  # another version's, one naming a process that may still run, or one it
  # cannot read. Nothing is stopped, signalled or removed.
  test "B3: a busy unit beside a manifest ncode cannot reconcile is undecided: no unit stop, no signal",
       c do
    own_unit!(c)
    manifest = manifest!(c)
    at = iso_ago(3_600)
    test = self()

    for state <- ["active", "activating"],
        extra <- [
          [
            read_manifest: fn _ ->
              {:error, {:other_version, %{body_version: 2, version: "0.9.0", pid: 9}}}
            end
          ],
          [
            read_manifest: fn _ -> {:ok, %{pid: 9, started_at: at}} end,
            liveness: fn 9, _ -> :alive end,
            identify: fn 9 -> :error end
          ],
          [
            read_manifest: fn _ -> {:ok, %{pid: 9, started_at: at}} end,
            liveness: fn 9, _ -> :unknown end
          ],
          [read_manifest: fn _ -> {:error, :invalid} end]
        ] do
      _ = runs()

      d =
        deps(
          c,
          [
            probe: fn -> :stopped end,
            dial: fn _ -> {:error, :econnrefused} end,
            run: runner(test, [unit_state(state, 0)])
          ] ++ extra
        )

      assert ServeControl.stop(d) == 1
      text = Enum.join(said(), "\n")
      refute text =~ "stopped."
      refute text =~ "systemd ("
      refute {"systemctl", ["--user", "stop", "ncode.service"]} in runs()

      assert {:refuse,
              %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d)

      assert File.read!(manifest) == ~s({"stand-in": true})
    end

    refute_received {:signal, _}
  end

  # B6: an owner record it cannot read is never a loop of "run status again":
  # status and stop name it and send the user to `ncode doctor`, whose
  # storage open takes the record over (and removes its own at its close)
  # only when nothing holds the lease; the real lease: pass89a_serve_close_test.
  test "B6: an owner record it cannot read names ncode doctor in status and stop; once it is gone, update clears",
       c do
    data = Path.join([c.home, ".local", "share", "swarm-code"])
    record = Path.join(data, "instance_owner.json")
    File.mkdir_p!(data)
    File.write!(record, "not json")
    d = deps(c, probe: fn -> :stopped end)

    message =
      "ncode could not read #{record}, which names the process using your conversations."

    action =
      "Run ncode doctor: when nothing is using your conversations it replaces that record and removes it when it is done (when something is, it says a session is open), then try again."

    assert ServeControl.status(d) == 1

    assert Enum.take(said(), 2) == [
             "ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")",
             "  " <> action
           ]

    assert ServeControl.stop(d) == 1
    assert said() == ["ncode: " <> message, "  " <> action]

    assert {:refuse,
            %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
             ServeControl.update_preflight(d)

    assert File.read!(record) == "not json"
    File.rm!(record)
    assert ServeControl.update_preflight(d) == :clear
    refute_received {:signal, _}
  end

  # updates lane round 4: process 1 stays outside `@pids` (R3-14.3: never
  # checked, never signalled), yet a Linux serve can be process 1 (a
  # container's first process), so its storage record and the lease's owner
  # record can name 1. Either is undecided, with or without a unit systemd is
  # starting or running: never "not running", nothing run, signalled or
  # stopped through systemd, and no word ends process 1. The real marker and
  # lease readers on scratch files; ps would place 1 as this installation's
  # serve, were it ever asked.
  test "PID 1: a storage record or owner record naming process 1 is never 'not running', and nothing checks, signals or stops it",
       c do
    test = self()
    unit_text = own_unit!(c)
    marker = ServeLifecycle.path(c.state, 1)
    data = Path.join([c.home, ".local", "share", "swarm-code"])
    record = Path.join(data, "instance_owner.json")
    File.mkdir_p!(data)

    put = fn
      :marker, pid ->
        File.write!(ServeLifecycle.path(c.state, pid), Jason.encode!(%{"pid" => pid}))

      :lease, pid ->
        File.write!(record, Jason.encode!(%{"pid" => pid, "acquired_at" => iso_ago(60)}))
        File.chmod!(record, 0o600)
    end

    reset = fn ->
      for name <- File.ls!(c.state), String.starts_with?(name, "serve-storage-") do
        File.rm!(Path.join(c.state, name))
      end

      _ = File.rm(record)
    end

    deps_for = fn unit ->
      deps(c,
        probe: fn -> :stopped end,
        dial: fn _socket -> {:error, :econnrefused} end,
        run: runner(test, [unit_state(unit, 0)]),
        liveness: fn pid, _timeout_ms ->
          send(test, {:liveness, pid})
          if pid == 1, do: :alive, else: :gone
        end,
        identify: fn pid ->
          send(test, {:identify, pid})
          {:ok, %{uid: 1000, elapsed_s: 3_600, command: @serve_line}}
        end
      )
    end

    # never "end it with kill 1": a serve that is process 1 finishes starting
    # or stopping (once it answers, stop says to stop it where it runs)
    storage_words =
      {"#{marker} says process 1 is an ncode serve that is starting or stopping, which ncode cannot confirm.",
       "Check it with ps -p 1 -o command=; if it is ncode serve, wait for it to finish starting or stopping; if it is not and no container sharing this folder runs ncode serve, remove #{marker}, then try again."}

    # B6's way out when it is not ncode: `ncode doctor` replaces the record
    # only while the lease is free (`CrossAppLease` takes it before writing)
    lease_words =
      {"#{record} says process 1 is using your conversations, which ncode cannot confirm.",
       "Check it with ps -p 1 -o command=; if it is ncode, wait for it to end or to finish starting; if it is not, run ncode doctor: when nothing is using your conversations it replaces that record and removes it when it is done (when something is, it says a session is open), then try again."}

    for {files, {message, action}} <- [
          {[:marker], storage_words},
          {[:lease], lease_words},
          {[:marker, :lease], lease_words}
        ],
        unit <- ["inactive", "active", "activating"] do
      reset.()
      Enum.each(files, &put.(&1, 1))
      _ = runs()
      d = deps_for.(unit)

      assert {:refuse,
              %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d)

      assert ServeControl.status(d) == 1

      assert Enum.take(said(), 2) == [
               "ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")",
               "  " <> action
             ]

      assert ServeControl.stop(d) == 1
      assert said() == ["ncode: " <> message, "  " <> action]
      refute action =~ "kill"
      # no kill -0, ps, signal or systemctl: nothing was run at all
      assert runs() == []
      assert File.exists?(marker) == :marker in files
      assert File.exists?(record) == :lease in files
      assert File.read!(c.unit) == unit_text
    end

    refute_received {:signal, _}
    refute_received {:identify, _}
    assert liveness_seen() == []

    # the control: nothing there, or a marker and an owner record of a
    # process that is gone, is a confirmed absence
    for files <- [[], [:marker, :lease]] do
      reset.()
      Enum.each(files, &put.(&1, 77))
      d = deps_for.("inactive")
      assert ServeControl.update_preflight(d) == :clear
      assert ServeControl.status(d) == 1
      assert hd(said()) == "ncode serve: not running"
      assert ServeControl.stop(d) == 0
      assert said() == ["ncode serve is not running."]
    end

    assert 77 in liveness_seen()
    refute_received {:signal, _}
  end

  # updates lane round 5: the greeted path too. A serve's manifest names its
  # OS pid, so a serve that is a container's first process greets as process
  # 1; stop still never asks systemd about it, checks or signals it, with or
  # without systemctl and whatever systemd's MainPID says (R3-14.3), and
  # update's words do not send it to a stop that cannot end it.
  test "PID 1: a serve that greets as process 1 is never signalled, checked or stopped through systemd",
       c do
    test = self()
    own_unit!(c)
    File.write!(Path.join(c.state, "serve_install.json"), ~s({"method":"systemd"}))
    serve = fn -> {:running, %{pid: 1}} end

    message = "ncode serve answers as process 1, and ncode never signals process 1."

    action =
      "Stop it where it runs: if it is a container's first process, stop that container; ncode serve stop cannot end it."

    for find <- [&("/usr/bin/" <> &1), fn _ -> nil end] do
      _ = runs()

      d =
        deps(c,
          probe: serve,
          find: find,
          run: runner(test, [main_pid("1"), unit_state("active", 0)]),
          # round 10: nor is ps or the owner record asked about it
          identify: fn pid ->
            send(test, {:identify, pid})
            :error
          end,
          lease: fn ->
            send(test, :lease_read)
            :none
          end
        )

      assert ServeControl.stop(d) == 1
      assert said() == ["ncode: " <> message, "  " <> action]
      # no systemctl show or stop, no kill -0 and no signal
      assert runs() == []
      refute_received {:identify, _}
      refute_received :lease_read
    end

    assert {:refuse, %{status: 3, message: "ncode serve is running (pid 1).", action: words}} =
             ServeControl.update_preflight(deps(c, probe: serve))

    assert words ==
             "Stop it where it runs (if it is a container's first process, stop that container), then run ncode update."

    refute_received {:signal, _}
    assert liveness_seen() == []

    # the controls: a greeted serve of another pid is still stopped, and the
    # defaults never check or signal a pid outside the range (kill -0 0 would
    # answer for this process group; 2,147,483,648 is past every pid)
    assert ServeControl.stop(deps(c, greeted(7) ++ [run: runner(test, [main_pid("0")])])) == 0

    assert_received {:signal, 7}
    assert ServeControl.liveness(0, 1_000) == :unknown

    # round 10: the default signal takes what is left of the stop's deadline
    # (`signal/2`); process 1, a pid past the range or nothing left is never sent
    default = ServeControl.deps(Keyword.delete(deps(c, run: runner(test, [])), :signal)).signal

    for {pid, ms} <- [{2_147_483_648, 1_000}, {1, 1_000}, {7, 0}],
        do: assert(default.(pid, ms) == {:error, :refused})

    refute_received {:run, "kill", _}
  end

  # updates lane round 5: a serve's start prunes the storage records of
  # processes that are gone, but never checks process 1 (a serve that is a
  # container's first process; from anywhere else 1 is another process) or
  # a pid past the range, and never removes their records.
  test "PID 1: a start's prune never checks process 1 or a pid past the range, and keeps their records",
       c do
    test = self()
    dir = Path.join(c.state, "prune")
    File.mkdir!(dir)
    own = String.to_integer(System.pid())

    for pid <- [1, 77, 9_999_999_999],
        do: File.write!(ServeLifecycle.path(dir, pid), Jason.encode!(%{"pid" => pid}))

    liveness = fn pid, _timeout_ms ->
      send(test, {:liveness, pid})
      :gone
    end

    assert {:ok, own_path} = ServeLifecycle.enter(dir, liveness: liveness)
    assert liveness_seen() == [77]
    assert {:ok, listed} = ServeLifecycle.markers(dir)
    assert listed |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.sort([1, own, 9_999_999_999])
    assert ServeLifecycle.leave(own_path) == :ok
  end

  # updates lane round 5 (task-14-addendum R3-14.9, CQ-14.1): the settle
  # after a systemd stop is inside the stop's one deadline. Each check
  # (kill -0, ps, id, the dial, systemctl show) gets at most what is left,
  # and none starts once it has passed: a dial that spends the last of it is
  # followed by no systemctl, kill -0 or ps, and the stop is not confirmed.
  test "the settle after a systemd stop asks nothing once the stop's deadline passed, and each check gets only what is left",
       c do
    test = self()
    own_unit!(c)
    budget = Serve.stop_window_ms() + 10_000
    manifest = Path.join(c.state, "daemon.json")
    File.write!(manifest, "{}")
    serve = fn -> {:running, greeting(7)} end
    read = fn ^manifest -> {:ok, %{pid: 88, started_at: iso_ago(60)}} end

    show =
      {"systemctl", ["--user", "show", "-p", "ActiveState", "-p", "NRestarts", "ncode.service"]}

    # kill -0 for the serve (alive, then gone) and for the others, in the trace
    liveness = fn others ->
      seven = sequence([:alive, :gone])

      fn
        7, ms ->
          send(test, {:run, "kill-0", [7, ms]})
          seven.()

        pid, ms ->
          send(test, {:run, "kill-0", [pid, ms]})
          Map.fetch!(others, pid)
      end
    end

    # the dial spends the last of the deadline (callbacks without a budget,
    # as the older tests inject them): nothing is asked after it
    clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

    late = fn _socket ->
      send(test, {:run, "dial", []})
      Agent.update(clock, fn _ -> budget end)
      {:error, :enoent}
    end

    d =
      deps(c,
        probe: serve,
        identify: confirms(7),
        now_ms: fn -> Agent.get(clock, & &1) end,
        run: runner(test, [main_pid("7"), unit_state("inactive", 0)]),
        read_manifest: read,
        liveness: liveness.(%{88 => :gone}),
        dial: late
      )

    assert ServeControl.stop(d) == 1
    assert Enum.join(said(), "\n") =~ "could not confirm that ncode.service stopped"
    trace = runs()
    assert List.last(trace) == {"dial", []}
    assert Enum.count(trace, &(&1 == show)) == 1
    refute Enum.any?(trace, &match?({"kill-0", [88, _]}, &1))
    refute_received {:signal, _}
    _ = drain_opts()

    # systemd answers with 1,200 ms left: every check of the settle that
    # follows (the lease's holder, a storage record, the manifest's writer,
    # the dial and systemctl) gets 1,200 ms, not 5,000
    clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

    near =
      {&(&1 == show),
       fn ->
         Agent.update(clock, fn _ -> budget - 1_200 end)
         {"ActiveState=inactive\nNRestarts=0\n", 0}
       end}

    d =
      deps(c,
        probe: serve,
        now_ms: fn -> Agent.get(clock, & &1) end,
        run: runner(test, [main_pid("7"), near]),
        # round 7: the defaults' shape, read with the uid a bounded id -u gave
        read_manifest: fn ^manifest, uid ->
          send(test, {:run, "read", [uid]})
          {:ok, %{pid: 88, started_at: iso_ago(60)}}
        end,
        # round 10: the owner record names the greeted serve before the stop
        # (it is confirmed), then 77, a holder that came after systemd ended it
        lease:
          sequence([
            {:ok, %{pid: 7, acquired_at: iso_ago(3_600)}},
            {:ok, %{pid: 77, acquired_at: iso_ago(60)}}
          ]),
        lifecycle: fn ->
          {:ok, [{78, System.os_time(:second) - 30, ServeLifecycle.path(c.state, 78)}]}
        end,
        liveness: liveness.(%{77 => :alive, 78 => :gone, 88 => :gone}),
        identify: fn
          7, _ms ->
            confirms(7).(7)

          pid, ms ->
            send(test, {:run, "ps", [pid, ms]})
            {:ok, %{uid: 1000, elapsed_s: 10, command: "/bin/zsh -l"}}
        end,
        uid: fn ms ->
          send(test, {:run, "id", [ms]})
          {:ok, 1000}
        end,
        dial: fn _socket, ms ->
          send(test, {:run, "dial", [ms]})
          {:error, :enoent}
        end
      )

    assert ServeControl.stop(d) == 0
    assert hd(said()) == "ncode serve stopped; it left #{manifest} behind."
    [^show | settle] = Enum.drop_while(runs(), &(&1 != show))

    assert Enum.sort(settle) ==
             Enum.sort([
               {"kill-0", [77, 1_200]},
               {"id", [1_200]},
               {"ps", [77, 1_200]},
               {"kill-0", [78, 1_200]},
               {"dial", [1_200]},
               show,
               {"id", [1_200]},
               {"read", [1000]},
               {"kill-0", [88, 1_200]}
             ])

    shows =
      for {:run_opts, "systemctl", ["--user", "show", "-p", "ActiveState" | _], opts} <-
            drain_opts(),
          do: opts[:timeout_ms]

    assert shows == [5_000, 1_200]
  end

  # -- updates lane round 7 -------------------------------------------------------

  defp iso_at(unix), do: unix |> DateTime.from_unix!() |> DateTime.to_iso8601()

  # For one control call: a wall clock that reads `before` until ps answers
  # for `pid`, and `before + delay` after (an answer that came back `delay`
  # seconds after ps sampled `elapsed`).
  defp sample_at(before, pid, delay, elapsed, command) do
    wall = start_supervised!(Supervisor.child_spec({Agent, fn -> before end}, id: make_ref()))

    [
      wall: fn -> Agent.get(wall, & &1) end,
      identify: fn ^pid ->
        Agent.update(wall, &(&1 + delay))
        {:ok, %{uid: 1000, elapsed_s: elapsed, command: command}}
      end
    ]
  end

  # ps prints whole seconds at a moment between two readings of the wall
  # clock, so a start is placed only inside that span: a late answer never
  # makes a live serve's record look reused (which would clear an update and
  # call it not running), and a start that is not before the record beyond
  # doubt is never signalled. One second past the boundary on each side.
  test "round 7: a late ps answer never hides a live serve's storage record, and a start not before it beyond doubt is never signalled",
       c do
    now = System.os_time(:second)

    refuse =
      {:refuse,
       %{
         status: 3,
         message: "ncode serve (pid 77) is starting or stopping.",
         action: "Run ncode serve stop, then ncode update."
       }}

    unconfirmed = [
      "ncode: ncode serve (pid 77) is starting or stopping, and ncode could not confirm that process is it.",
      "  Check it with ps -p 77 -o command=; if it is ncode serve, end it with kill 77, or wait and run ncode serve stop again."
    ]

    base = fn written ->
      [
        probe: fn -> :stopped end,
        liveness: fn 77, _ -> :alive end,
        lifecycle: fn -> {:ok, [{77, written, ServeLifecycle.path(c.state, 77)}]} end
      ]
    end

    # {record written, wall before ps, its answer's delay, elapsed}:
    # sampled at 0 s in the record's own second and answered 2 s later (the
    # storage record the only evidence); a start estimate one second after
    # the record; and one in the record's own second
    for {written, before, delay, elapsed} <- [
          {now - 2, now - 2, 2, 0},
          {now - 6, now, 0, 5},
          {now - 5, now, 0, 5}
        ] do
      sample = fn -> sample_at(before, 77, delay, elapsed, @serve_line) end
      assert ServeControl.update_preflight(deps(c, base.(written) ++ sample.())) == refuse
      assert ServeControl.status(deps(c, base.(written) ++ sample.())) == 1
      assert hd(said()) == "ncode serve: starting or stopping (pid 77)"
      assert ServeControl.stop(deps(c, base.(written) ++ sample.())) == 1
      assert said() == unconfirmed
    end

    refute_received {:signal, _}

    # the other side of each boundary: a start one second before the record
    # (even answered late) is this serve, and is signalled
    ends = sequence([:alive, :gone])

    d =
      deps(
        c,
        Keyword.put(
          base.(now - 30) ++ sample_at(now - 1, 77, 1, 31, @serve_line),
          :liveness,
          fn 77, _ -> ends.() end
        )
      )

    assert ServeControl.stop(d) == 0
    assert_received {:signal, 77}
    assert said() == ["ncode serve stopped."]

    # a start two seconds after the record beyond doubt (sampled at once, or
    # answered late) is a reused pid: no serve
    for {written, before, delay} <- [{now - 2, now, 0}, {now - 4, now - 2, 2}] do
      sample = sample_at(before, 77, delay, 0, @serve_line)
      assert ServeControl.update_preflight(deps(c, base.(written) ++ sample)) == :clear
    end
  end

  test "round 7: the lease holder, a manifest's writer and an unanswering serve are placed by the same span",
       c do
    now = System.os_time(:second)
    alive = fn _pid, _ -> :alive end
    lease = fn at -> [lease: fn -> {:ok, %{pid: 77, acquired_at: iso_at(at)}} end] end
    python = "/usr/bin/python3 -m http.server"

    # a holder ps cannot place, sampled at 0 s in the lease's second and
    # answered 2 s later, is undecided (never "gone"); sampled at once two
    # seconds after, it is a reused pid
    late = lease.(now - 2) ++ sample_at(now - 2, 77, 2, 0, python)

    assert {:refuse,
            %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
             ServeControl.update_preflight(
               deps(c, [probe: fn -> :stopped end, liveness: alive] ++ late)
             )

    reused = lease.(now - 2) ++ sample_at(now, 77, 0, 0, python)

    assert ServeControl.update_preflight(
             deps(c, [probe: fn -> :stopped end, liveness: alive] ++ reused)
           ) == :clear

    # a serve holding the lease that started in the lease's own second is
    # never signalled; one second before it, it is
    same = lease.(now - 5) ++ sample_at(now, 77, 0, 5, @serve_line)
    assert ServeControl.stop(deps(c, [probe: fn -> :stopped end, liveness: alive] ++ same)) == 1

    assert hd(said()) ==
             "ncode: ncode serve (pid 77) is starting or stopping, and ncode could not confirm that process is it."

    refute_received {:signal, _}
    ends = sequence([:alive, :gone])
    before = lease.(now - 5) ++ sample_at(now, 77, 0, 6, @serve_line)

    assert ServeControl.stop(
             deps(c, [probe: fn -> :stopped end, liveness: fn 77, _ -> ends.() end] ++ before)
           ) == 0

    assert_received {:signal, 77}
    _ = said()

    # a manifest's writer sampled at 0 s in its started_at second and
    # answered 2 s later may still run: never "not running"
    manifest = manifest!(c)

    written = fn at ->
      [
        probe: fn -> :stopped end,
        dial: fn _ -> {:error, :econnrefused} end,
        read_manifest: fn _ -> {:ok, %{pid: 9, started_at: iso_at(at)}} end,
        liveness: alive
      ]
    end

    assert ServeControl.stop(deps(c, written.(now - 2) ++ sample_at(now - 2, 9, 2, 0, python))) ==
             1

    assert said() == [
             "ncode: process 9, named in #{manifest}, may still run, and nothing answers on its socket.",
             "  " <> manifest_way_out(9)
           ]

    assert ServeControl.stop(deps(c, written.(now - 2) ++ sample_at(now, 9, 0, 0, python))) == 0
    assert hd(said()) == "ncode serve is not running; it left #{manifest} behind."
    File.rm!(manifest)

    # R1's unanswering serve: a start in the manifest's own second is not
    # "no later" beyond doubt, sampled at once or answered 2 s late (the
    # span then ends in that second too); one second before is, even when
    # answered late
    serve = fn at -> {:unreachable, %{pid: 9, started_at: iso_at(at)}} end

    for sample <- [sample_at(now, 9, 0, 5, @serve_line), sample_at(now - 2, 9, 2, 5, @serve_line)] do
      assert ServeControl.stop(deps(c, [probe: fn -> serve.(now - 5) end] ++ sample)) == 1

      assert hd(said()) ==
               "ncode: ncode serve (pid 9) does not answer, and ncode could not confirm that process is it."
    end

    refute_received {:signal, _}

    for sample <- [sample_at(now, 9, 0, 6, @serve_line), sample_at(now - 2, 9, 2, 6, @serve_line)] do
      assert ServeControl.stop(deps(c, [probe: fn -> serve.(now - 5) end] ++ sample)) == 0
      assert_received {:signal, 9}
      _ = said()
    end
  end

  # updates lane round 13 (review item 1): a serve publishes its manifest in
  # a second at least two after its VM's start second (`Stack`'s publication
  # floor, pinned in stack_test), and its OS process starts no later than
  # its VM. So ps, whether it truncates the elapsed time (procps: the start
  # placed up to a second late) or subtracts whole seconds (macOS), shows a
  # start before `started_at` beyond doubt, and a serve that greets is
  # stopped; no allowance is added (CQ-14.2). A start in the manifest's own
  # second, or the next under truncation, is still refused.
  @tag :r13
  test "round 13: a greeted serve published two seconds after its start second is stopped",
       c do
    now = System.os_time(:second)
    start_second = now - 5

    stop = fn started_at, elapsed ->
      ServeControl.stop(
        deps(
          c,
          [
            probe: fn -> {:running, %{pid: 7, started_at: iso_at(started_at)}} end,
            lease: fn -> {:ok, %{pid: 7, acquired_at: iso_at(start_second)}} end
          ] ++ sample_at(now, 7, 0, elapsed, @greeted_line)
        )
      )
    end

    # elapsed 5: ps placed the start in its own second; 4: one second late
    for elapsed <- [5, 4] do
      assert stop.(start_second + 2, elapsed) == 0
      assert_received {:signal, 7}
      assert said() == ["ncode serve stopped."]
    end

    # the same second (either way), or the next under truncation: refused
    for {started_at, elapsed} <- [{start_second, 5}, {start_second, 4}, {start_second + 1, 4}] do
      assert stop.(started_at, elapsed) == 1
      refute_received {:signal, _}

      assert said() == [
               "ncode: ncode serve answers as process 7, but ncode could not confirm that process 7 on this machine is it.",
               "  Check it with ps -p 7 -o command=; if it is ncode serve, end it with kill 7, then try again; if it is not, stop the serve where it runs."
             ]
    end
  end

  # R3-14.9 through the defaults' shape: the manifest is read with the uid a
  # bounded `id -u` gave (never `Manifest.read/1`, whose own uid lookup has
  # no limit), and nothing of the settle after a systemd stop (the uid, the
  # read, kill -0, ps, the dial, systemctl show) starts once the stop's
  # deadline passed, or is taken when it answered after it.
  test "round 7: the settle after a systemd stop asks no uid and reads no manifest once the deadline passed",
       c do
    test = self()
    own_unit!(c)
    budget = Serve.stop_window_ms() + 10_000
    manifest = Path.join(c.state, "daemon.json")
    File.write!(manifest, "{}")

    show =
      {"systemctl", ["--user", "show", "-p", "ActiveState", "-p", "NRestarts", "ncode.service"]}

    # round 10: the owner record names the greeted serve 7 when the stop
    # confirms it, then 77, a serve that holds the lease after systemd ended 7
    held = fn ->
      [
        lease:
          sequence([
            {:ok, %{pid: 7, acquired_at: iso_ago(3_600)}},
            {:ok, %{pid: 77, acquired_at: iso_ago(60)}}
          ])
      ]
    end

    # One stop whose clock jumps to the deadline at `late_at`: the dial, the
    # settle's systemctl show, the nth id, ps for 77, or the read. Returns
    # its exit code, the trace after systemd's first answer, and its words.
    run = fn late_at, extra ->
      clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))
      shows = sequence([:first, :again])
      # round 10: the first id is the greeted serve's check, before the stop
      ids = sequence([{:id, 0}, {:id, 1}, {:id, 2}])
      seven = sequence([:alive, :gone])
      spend = fn step -> if step == late_at, do: Agent.update(clock, fn _ -> budget end) end

      defaults = [
        probe: fn -> {:running, greeting(7)} end,
        now_ms: fn -> Agent.get(clock, & &1) end,
        run:
          runner(test, [
            main_pid("7"),
            {&(&1 == show),
             fn ->
               if shows.() == :again, do: spend.(:unit)
               {"ActiveState=inactive\nNRestarts=0\n", 0}
             end}
          ]),
        liveness: fn
          7, ms ->
            send(test, {:run, "kill-0", [7, ms]})
            seven.()

          pid, ms ->
            send(test, {:run, "kill-0", [pid, ms]})
            if pid == 77, do: :alive, else: :gone
        end,
        uid: fn ms ->
          send(test, {:run, "id", [ms]})
          spend.(ids.())
          {:ok, 1000}
        end,
        identify: fn
          # round 10: the greeted serve, confirmed before the stop (not traced)
          7, _ms ->
            confirms(7).(7)

          77, ms ->
            send(test, {:run, "ps", [77, ms]})
            spend.(:ps)
            {:ok, %{uid: 1000, elapsed_s: 120, command: @serve_line}}
        end,
        read_manifest: fn ^manifest, uid ->
          send(test, {:run, "read", [uid]})
          spend.(:read)
          {:ok, %{pid: 88, started_at: iso_ago(60)}}
        end,
        dial: fn _socket, ms ->
          send(test, {:run, "dial", [ms]})
          spend.(:dial)
          {:error, :enoent}
        end,
        # round 8: the storage records' scan is in the trace too
        lifecycle: fn ->
          send(test, {:run, "lifecycle", []})
          spend.(:lifecycle)
          {:ok, []}
        end
      ]

      code = ServeControl.stop(deps(c, Keyword.merge(defaults, extra)))
      [^show | settle] = Enum.drop_while(runs(), &(&1 != show))
      {code, settle, Enum.join(said(), "\n")}
    end

    # an injected one-argument reader (the older tests') is never asked late
    # either
    one = fn _path ->
      send(test, {:run, "read", [:no_uid]})
      {:ok, %{pid: 88, started_at: iso_ago(60)}}
    end

    for {late_at, extra, last} <- [
          {:dial, [read_manifest: one], {"dial", [5_000]}},
          {:ps, held.() ++ [read_manifest: one], {"ps", [77, 5_000]}},
          {:dial, [], {"dial", [5_000]}},
          {:unit, [], show},
          {{:id, 1}, [], {"id", [5_000]}},
          {:read, [], {"read", [1000]}},
          {:ps, held.(), {"ps", [77, 5_000]}},
          {{:id, 2}, held.(), {"id", [5_000]}},
          {:read, held.(), {"read", [1000]}},
          # round 8: a scan that came back after the deadline is not taken,
          # alone or after a serve holding the lease
          {:lifecycle, [], {"lifecycle", []}},
          {:lifecycle, held.(), {"lifecycle", []}}
        ] do
      {code, settle, words} = run.(late_at, extra)
      assert code == 1
      assert words =~ "could not confirm that ncode.service stopped"
      # the step that spent the deadline is the last one asked, and an
      # answer it gave after the deadline was not taken (no kill -0 for the
      # manifest's writer)
      assert List.last(settle) == last
      refute Enum.any?(settle, &match?({"kill-0", [88, _]}, &1))

      unless late_at == :read,
        do: refute(Enum.any?(settle, &match?({"read", _}, &1)))
    end

    # with time left, the uid a bounded id -u gave reaches the read (alone,
    # and beside a serve holding the lease)
    assert {0, settle, words} = run.(:never, [])
    assert words =~ "ncode serve stopped; it left #{manifest} behind."

    # round 8: the scan is now traced; it follows the lease's holder
    assert settle == [
             {"lifecycle", []},
             {"dial", [5_000]},
             show,
             {"id", [5_000]},
             {"read", [1000]},
             {"kill-0", [88, 5_000]}
           ]

    assert {1, settle, _words} = run.(:never, held.())

    assert settle == [
             {"kill-0", [77, 5_000]},
             {"id", [5_000]},
             {"ps", [77, 5_000]},
             {"lifecycle", []},
             {"id", [5_000]},
             {"read", [1000]},
             {"kill-0", [88, 5_000]}
           ]

    refute_received {:signal, _}
  end

  # R3-14.3: a status of a serve that greets as process 1 asks systemd
  # nothing about process 1 (with or without systemctl); a serve of another
  # pid still gets systemd's MainPID.
  test "round 7: status of a serve that greets as process 1 runs no command", c do
    test = self()
    own_unit!(c)
    File.write!(Path.join(c.state, "serve_install.json"), ~s({"method":"systemd"}))

    greets = fn pid ->
      fn ->
        {:running,
         %{pid: pid, started_at: "2026-12-14T00:00:00Z", version: "1.0.0", socket: "/s"}}
      end
    end

    for find <- [&("/usr/bin/" <> &1), fn _ -> nil end] do
      _ = runs()

      d =
        deps(c,
          probe: greets.(1),
          find: find,
          run: runner(test, [main_pid("1"), unit_state("active", 0)])
        )

      assert ServeControl.status(d) == 0

      assert "Running under: unknown (ncode serve answers as process 1, and ncode does not ask systemd about process 1)" in said()

      assert runs() == []
    end

    assert liveness_seen() == []

    d = deps(c, probe: greets.(7), run: runner(test, [main_pid("7")]))
    assert ServeControl.status(d) == 0
    assert "Running under: systemd (ncode.service)" in said()

    assert runs() == [
             {"systemctl", ["--user", "show", "-p", "MainPID", "--value", "ncode.service"]}
           ]
  end

  # R3-14.9 through the defaults: ServeControl's own probes (status, stop,
  # update, start, and the readiness waits) read the manifest with the uid a
  # bounded id -u gave (at most 5 s, and inside a readiness wait at most 1 s
  # or what is left), never through Manifest.read/1's own lookup; no uid
  # reads nothing.
  test "round 7: the default probes read the manifest with a bounded uid lookup", c do
    test = self()
    manifest = Path.join(c.state, "daemon.json")
    File.write!(manifest, "{}")

    d = fn uid ->
      deps(c,
        uid: fn ms ->
          send(test, {:run, "id", [ms]})
          uid
        end,
        read_manifest: fn ^manifest, uid ->
          send(test, {:run, "read", [uid]})
          {:error, :absent}
        end
      )
      |> Keyword.delete(:probe)
      |> ServeControl.deps()
    end

    assert d.({:ok, 1000}).probe.() == :stopped
    assert runs() == [{"id", [5_000]}, {"read", [1000]}]

    assert d.({:ok, 1000}).ready_probe.(1_500) == :stopped
    assert [{"id", [ms]}, {"read", [1000]}] = runs()
    assert ms in 1..1_000

    assert d.({:ok, 1000}).ready_probe.(400) == :stopped
    assert [{"id", [ms]}, {"read", [1000]}] = runs()
    assert ms in 1..400

    assert d.(:error).probe.() == :stopped
    assert runs() == [{"id", [5_000]}]

    # round 8: `probe/0` (a foreground serve's second-start check,
    # `Serve.foreground/1`) is `probe/1` with no overrides: the same default,
    # so the same bounded uid lookup, never `Manifest.read/1`
    given = fn uid ->
      deps(c,
        uid: fn ms ->
          send(test, {:run, "id", [ms]})
          uid
        end,
        read_manifest: fn ^manifest, uid ->
          send(test, {:run, "read", [uid]})
          {:error, :absent}
        end
      )
      |> Keyword.delete(:probe)
    end

    assert ServeControl.probe(given.({:ok, 1000})) == :stopped
    assert runs() == [{"id", [5_000]}, {"read", [1000]}]
    assert ServeControl.probe(given.(:error)) == :stopped
    assert runs() == [{"id", [5_000]}]
  end

  defp manifest_json(pid) do
    Jason.encode!(%{
      "body_version" => SwarmCode.Protocol.ServiceHandshake.hello()["body_version"],
      "nonce" => Base.url_encode64(:binary.copy(<<7>>, 32), padding: false),
      "pid" => pid,
      "source_epoch" => "0b0e4c1e-6d1f-4b5e-9c1a-2f6f1d7e8a90",
      "started_at" => "2026-01-01T00:00:00Z",
      "version" => "1.0.0"
    })
  end

  # C14/D26 and R3-14.3: a manifest of this version naming process 1 with
  # nobody on its socket and nothing else there is never resolved by
  # checking process 1, and the words give the way out once the user has
  # checked nothing runs: the guarded start (it takes the lease, then
  # removes the file) and stop. Read by the default reader with the uid a
  # bounded id -u gave, ownership checks included.
  test "round 7: a manifest naming process 1, alone, is refused without a check, with a way out that works",
       c do
    test = self()
    manifest = Path.join(c.state, "daemon.json")
    File.write!(manifest, manifest_json(1))
    File.chmod!(manifest, 0o600)
    own = File.stat!(c.state).uid

    message =
      "#{manifest} names process 1 as its ncode serve, and nothing answers on its socket; ncode never checks process 1."

    action =
      "If you have checked that no ncode serve runs, here or in a container that shares this folder, start ncode serve once (it removes that file when it starts) and stop it with ncode serve stop, then try again."

    d =
      deps(c,
        probe: fn -> :stopped end,
        dial: fn _ -> {:error, :enoent} end,
        uid: fn -> {:ok, own} end,
        identify: fn pid ->
          send(test, {:identify, pid})
          :error
        end
      )

    assert {:refuse,
            %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
             ServeControl.update_preflight(d)

    assert ServeControl.status(d) == 1

    assert Enum.take(said(), 2) == [
             "ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")",
             "  " <> action
           ]

    assert ServeControl.stop(d) == 1
    assert said() == ["ncode: " <> message, "  " <> action]
    refute action =~ "kill"
    assert liveness_seen() == []
    refute_received {:identify, _}
    refute_received {:signal, _}
    assert runs() == []
    assert File.read!(manifest) == manifest_json(1)

    # the default reader checks ownership with the uid it was given: this
    # uid reads it, another uid's view of the same file is not this manifest
    assert {:ok, %{pid: 1}} = ServeControl.deps([]).read_manifest.(manifest, own)
    assert ServeControl.deps([]).read_manifest.(manifest, own + 1) == {:error, :unsafe}

    # what the guarded start does under the lease (`Stack.clear_stale/1`):
    # then update clears
    File.rm!(manifest)
    assert ServeControl.update_preflight(d) == :clear

    # a serve holding the lease beside a manifest naming process 1: refused,
    # and the words never say to end process 1
    File.write!(manifest, manifest_json(1))
    File.chmod!(manifest, 0o600)

    held =
      deps(c,
        probe: fn -> :stopped end,
        uid: fn -> {:ok, own} end,
        lease: fn -> {:ok, %{pid: 77, acquired_at: iso_ago(60)}} end,
        liveness: fn 77, _ -> :alive end,
        identify: fn 77 -> {:ok, %{uid: own, elapsed_s: 120, command: @serve_line}} end
      )

    assert ServeControl.stop(held) == 1

    assert said() == [
             "ncode: ncode serve (pid 77) is starting or stopping, and #{manifest} names process 1, which ncode never checks.",
             "  Wait and run ncode serve stop again; if it stays, check it with ps -p 77 -o command= and, if it is ncode serve, end it with kill 77."
           ]

    refute_received {:signal, _}
  end

  # -- updates lane round 8 -------------------------------------------------------

  # One pid that both the lease's owner record and a storage record name is
  # asked about twice in one settle. Answers that disagree (alive, then gone;
  # gone, then alive; ps showing another command line, another uid, or a
  # start too far from the first to be one process) mean the pid changed
  # while it was checked: refused, never signalled, never stopped through
  # systemd (whose MainPID here says 77). The same answers twice are this
  # installation's serve, and it is signalled.
  test "round 8: a pid whose answers change between its owner record and its storage record is never acted on",
       c do
    test = self()
    own_unit!(c)
    now = System.os_time(:second)

    base = [
      probe: fn -> :stopped end,
      wall: fn -> now end,
      lease: fn -> {:ok, %{pid: 77, acquired_at: iso_at(now - 20)}} end,
      lifecycle: fn -> {:ok, [{77, now - 30, ServeLifecycle.path(c.state, 77)}]} end,
      run: runner(test, [main_pid("77"), unit_state("inactive", 0)])
    ]

    serve = {:ok, %{uid: 1000, elapsed_s: 120, command: @serve_line}}

    message =
      "process 77 changed while ncode checked it: it ended, or another process took its number."

    for {kill0, samples} <- [
          # alive for the owner record, then gone for the storage record
          {[:alive, :gone], [serve]},
          # gone for the owner record, then alive as this installation's serve
          {[:gone, :alive], [serve]},
          # this installation's serve, then a shell that started after both records
          {[:alive, :alive], [serve, {:ok, %{uid: 1000, elapsed_s: 0, command: "/bin/zsh -l"}}]},
          # the same command line, then started after both records
          {[:alive, :alive], [serve, {:ok, %{uid: 1000, elapsed_s: 0, command: @serve_line}}]},
          # this installation's serve, then another uid's process
          {[:alive, :alive], [serve, {:ok, %{uid: 0, elapsed_s: 120, command: @serve_line}}]}
        ] do
      d = fn ->
        alive = sequence(kill0)
        ps = sequence(samples)
        deps(c, base ++ [liveness: fn 77, _ -> alive.() end, identify: fn 77 -> ps.() end])
      end

      assert {:refuse,
              %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d.())

      assert ServeControl.status(d.()) == 1

      assert Enum.take(said(), 2) == [
               "ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")",
               "  Try again in a moment."
             ]

      assert ServeControl.stop(d.()) == 1
      assert said() == ["ncode: " <> message, "  Try again in a moment."]
    end

    refute_received {:signal, _}
    refute Enum.any?(runs(), &match?({"systemctl", ["--user", "stop", _]}, &1))

    # the control: the same answers for both records (and systemd not
    # running it): signalled, then its end is seen
    alive = sequence([:alive, :alive, :gone])

    d =
      deps(
        c,
        Keyword.merge(base,
          run: runner(test, [main_pid("0")]),
          liveness: fn 77, _ -> alive.() end,
          identify: fn 77 -> serve end
        )
      )

    assert ServeControl.stop(d) == 0
    assert_received {:signal, 77}
    assert said() == ["ncode serve stopped."]
  end

  # Round 12 (C14/D26): with no owner record (either ownerless moment of the
  # lease) one pid can still be asked about twice, through two storage
  # records of its own (one per start, each with its own token). A later
  # record's answers that disagree with an earlier one's (alive, then gone;
  # gone, then alive; this installation's serve, then a shell, another uid,
  # or a start that moved) mean the pid changed while it was checked: the
  # earlier record's "linked serve" is never acted on, so nothing is
  # signalled and nothing is stopped through systemd (whose MainPID here says
  # 77). The same answers for both records are this installation's serve,
  # and it is signalled.
  test "round 12: two storage records of one pid whose answers disagree are never acted on, owner record or not",
       c do
    test = self()
    own_unit!(c)
    now = System.os_time(:second)

    records = [
      {77, now - 30, ServeLifecycle.start_path(c.state, 77)},
      {77, now - 25, ServeLifecycle.start_path(c.state, 77)}
    ]

    base = [
      probe: fn -> :stopped end,
      wall: fn -> now end,
      lease: fn -> :none end,
      lifecycle: fn -> {:ok, records} end,
      run: runner(test, [main_pid("77"), unit_state("inactive", 0)])
    ]

    serve = {:ok, %{uid: 1000, elapsed_s: 120, command: @serve_line}}

    message =
      "process 77 changed while ncode checked it: it ended, or another process took its number."

    for {kill0, samples} <- [
          # this installation's serve for the first record, then gone
          {[:alive, :gone], [serve]},
          # gone for the first record, then this installation's serve
          {[:gone, :alive], [serve]},
          # this installation's serve, then a shell that started after both records
          {[:alive, :alive], [serve, {:ok, %{uid: 1000, elapsed_s: 0, command: "/bin/zsh -l"}}]},
          # the same command line, then a start after both records
          {[:alive, :alive], [serve, {:ok, %{uid: 1000, elapsed_s: 0, command: @serve_line}}]},
          # this installation's serve, then another uid's process
          {[:alive, :alive], [serve, {:ok, %{uid: 0, elapsed_s: 120, command: @serve_line}}]}
        ] do
      d = fn ->
        alive = sequence(kill0)
        ps = sequence(samples)
        deps(c, base ++ [liveness: fn 77, _ -> alive.() end, identify: fn 77 -> ps.() end])
      end

      assert {:refuse,
              %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d.())

      assert ServeControl.status(d.()) == 1

      assert Enum.take(said(), 2) == [
               "ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")",
               "  Try again in a moment."
             ]

      assert ServeControl.stop(d.()) == 1
      assert said() == ["ncode: " <> message, "  Try again in a moment."]
    end

    refute_received {:signal, _}
    refute Enum.any?(runs(), &match?({"systemctl", ["--user", "stop", _]}, &1))

    # the control: the same answers for both records (and systemd not
    # running it): signalled, then its end is seen
    alive = sequence([:alive, :alive, :gone])

    d =
      deps(
        c,
        Keyword.merge(base,
          run: runner(test, [main_pid("0")]),
          liveness: fn 77, _ -> alive.() end,
          identify: fn 77 -> serve end
        )
      )

    assert ServeControl.stop(d) == 0
    assert_received {:signal, 77}
    assert said() == ["ncode serve stopped."]
  end

  # R3-14.3: this installation is its whole release root, read at the VM's
  # own argument boundary (`-root ROOT -bindir`, exactly once): a second tree
  # whose name is this one's plus a space and more, or a line that repeats
  # the boundary, is never it, so neither the owner record, a storage record
  # nor an unanswering serve's manifest has it signalled.
  test "round 8: an installation whose root is this one's plus a space and more is never this one",
       c do
    now = System.os_time(:second)
    spaced = String.replace(@serve_line, "/opt/ncode", "/opt/ncode x")
    repeated = String.replace(@serve_line, "-root /opt/ncode ", "-root /opt/ncode -bindir /y ")

    assert ServeControl.serve_command?(@serve_line, "/opt/ncode")
    # a root with a space is its own installation's
    assert ServeControl.serve_command?(spaced, "/opt/ncode x")

    for line <- [spaced, repeated] do
      assert ServeControl.serve_kind(line) == :serve
      refute ServeControl.serve_command?(line, "/opt/ncode"), line
    end

    refute ServeControl.serve_command?(repeated, "/opt/ncode -bindir /y")

    paths = fn line ->
      seen = fn _pid -> {:ok, %{uid: 1000, elapsed_s: 120, command: line}} end

      [
        {[
           probe: fn -> :stopped end,
           lease: fn -> {:ok, %{pid: 77, acquired_at: iso_at(now - 20)}} end,
           identify: seen
         ],
         "ncode serve (pid 77) is starting or stopping, and ncode could not confirm that process is it.",
         77},
        {[
           probe: fn -> :stopped end,
           lifecycle: fn -> {:ok, [{77, now - 30, ServeLifecycle.path(c.state, 77)}]} end,
           identify: seen
         ],
         "ncode serve (pid 77) is starting or stopping, and ncode could not confirm that process is it.",
         77},
        {[
           probe: fn -> {:unreachable, %{pid: 9, started_at: iso_at(now - 20)}} end,
           identify: seen
         ],
         "ncode serve (pid 9) does not answer, and ncode could not confirm that process is it.",
         9}
      ]
    end

    for line <- [spaced, repeated], {extra, words, _pid} <- paths.(line) do
      assert ServeControl.stop(deps(c, extra)) == 1
      assert hd(said()) == "ncode: " <> words
    end

    refute_received {:signal, _}

    # the controls: this root exactly, on each path, is signalled
    for {extra, _words, pid} <- paths.(@serve_line) do
      assert ServeControl.stop(deps(c, extra)) == 0
      assert_received {:signal, ^pid}
      assert said() == ["ncode serve stopped."]
    end
  end

  defp connections(listener) do
    case :gen_tcp.accept(listener, 0) do
      {:ok, conn} ->
        :gen_tcp.close(conn)
        connections(listener) + 1

      {:error, :timeout} ->
        0
    end
  end

  # R3-14.9: a readiness probe's one deadline covers the uid, the manifest's
  # read and the greeting. No read once the uid came back at or after it; a
  # read that came back after it is not taken, so nobody is greeted; and the
  # greeting gets only what the read left (10 ms here), not the probe's
  # budget. A serve that never greets (a listener that never answers) then
  # costs that much, plus the dial that finds it there.
  test "round 8: a readiness probe's uid, manifest read and greeting share its one deadline", c do
    test = self()
    socket = Path.join(c.state, "r8.sock")
    manifest = Path.join(c.state, "daemon.json")
    File.write!(manifest, "{}")

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, socket}}, active: false, packet: :raw])

    fields = %{
      version: "1.0.0",
      body_version: SwarmCode.Protocol.ServiceHandshake.hello()["body_version"],
      nonce: Base.url_encode64(:binary.copy(<<7>>, 32), padding: false),
      source_epoch: "0b0e4c1e-6d1f-4b5e-9c1a-2f6f1d7e8a90",
      pid: 9,
      started_at: "2026-01-01T00:00:00Z"
    }

    probe = fn budget, uid_ms, read_ms ->
      clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

      d =
        deps(c,
          now_ms: fn -> Agent.get(clock, & &1) end,
          paths: fn -> {:ok, %{socket: socket, manifest: manifest}} end,
          uid: fn ms ->
            send(test, {:run, "id", [ms]})
            Agent.update(clock, &(&1 + uid_ms))
            {:ok, 1000}
          end,
          read_manifest: fn ^manifest, 1000 ->
            send(test, {:run, "read", []})
            Agent.update(clock, &(&1 + read_ms))
            {:ok, fields}
          end
        )
        |> Keyword.delete(:probe)
        |> ServeControl.deps()

      started = System.monotonic_time(:millisecond)
      answer = d.ready_probe.(budget)
      took = System.monotonic_time(:millisecond) - started
      {answer, runs(), connections(listener), took}
    end

    # the uid came back at the deadline: nothing read, nobody greeted
    assert {:stopped, [{"id", [400]}], 0, _took} = probe.(400, 400, 0)
    # the read came back at the deadline: not taken, nobody greeted
    assert {:stopped, [{"id", [400]}, {"read", []}], 0, _took} = probe.(400, 100, 300)

    # 10 ms left after the read: the greeting gets those, never 2 s (it may
    # not even reach the socket in that time; the dial that follows does)
    assert {{:unreachable, %{pid: 9}}, [{"id", [1_000]}, {"read", []}], dialled, took} =
             probe.(2_000, 0, 1_990)

    assert dialled in 1..2
    assert took < 1_500
    :gen_tcp.close(listener)
  end

  # C14/D26: a record whose pid kill -0 cannot answer for (another user's
  # process may have its number: EPERM) is never taken as gone, and trying
  # again cannot change that. Each record's words give its own way out once
  # the user has checked: ncode doctor for the owner record, removing a
  # storage record, a serve's start for a manifest. Alone, each says its
  # own; together, the owner record first, then the storage record, then the
  # manifest, and once each was dealt with an update clears. The control
  # never signals, and never removes or rewrites any of them.
  test "round 8: a record whose pid cannot be checked has its own way out, alone and together",
       c do
    test = self()
    manifest = Path.join(c.state, "daemon.json")
    marker = ServeLifecycle.path(c.state, 78)
    data = Path.join([c.home, ".local", "share", "swarm-code"])
    record = Path.join(data, "instance_owner.json")
    File.mkdir_p!(data)
    lease_json = Jason.encode!(%{"pid" => 77, "acquired_at" => iso_ago(60)})

    put = fn
      :lease ->
        File.write!(record, lease_json)
        File.chmod!(record, 0o600)

      :marker ->
        File.write!(marker, ~s({"pid":78}))

      :manifest ->
        File.write!(manifest, ~s({"stand-in": true}))
        File.chmod!(manifest, 0o600)
    end

    file = %{lease: record, marker: marker, manifest: manifest}

    words = %{
      lease:
        {"ncode could not tell what process 77, which is using your conversations, is.",
         lease_way_out(77)},
      marker:
        {"ncode could not tell whether process 78, which said an ncode serve was starting, still runs.",
         storage_way_out(78, marker)},
      manifest:
        {"process 9, named in #{manifest}, may still run, and nothing answers on its socket.",
         manifest_way_out(9)}
    }

    d =
      deps(c,
        probe: fn -> :stopped end,
        dial: fn _ -> {:error, :econnrefused} end,
        read_manifest: fn _ -> {:ok, %{pid: 9, started_at: iso_ago(3_600)}} end,
        liveness: fn pid, _ ->
          send(test, {:liveness, pid})
          :unknown
        end,
        identify: fn pid ->
          send(test, {:identify, pid})
          :error
        end
      )

    refused = fn first ->
      {message, action} = Map.fetch!(words, first)

      assert {:refuse,
              %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d)

      assert ServeControl.status(d) == 1

      assert Enum.take(said(), 2) == [
               "ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")",
               "  " <> action
             ]

      assert ServeControl.stop(d) == 1
      assert said() == ["ncode: " <> message, "  " <> action]
    end

    # alone
    for kind <- [:lease, :marker, :manifest] do
      put.(kind)
      refused.(kind)
      File.rm!(Map.fetch!(file, kind))
    end

    # together, each dealt with as its words say: ncode doctor replaces the
    # owner record while the lease is free and removes it at its close; the
    # user removes the storage record; a serve's start removes the manifest
    Enum.each([:lease, :marker, :manifest], put)

    for kind <- [:lease, :marker, :manifest] do
      refused.(kind)
      assert File.exists?(Map.fetch!(file, kind))
      File.rm!(Map.fetch!(file, kind))
    end

    assert ServeControl.update_preflight(d) == :clear
    refute_received {:signal, _}
    refute_received {:identify, _}
    assert Enum.uniq(liveness_seen()) |> Enum.sort() == [9, 77, 78]
  end

  # R3-14.3: systemd is not asked about process 1 while a start waits for
  # its serve either. A serve that greets as process 1 is never ready under
  # systemd (no MainPID query, so no "running"); one of another pid still is.
  test "round 8: a start under systemd never asks systemd about a serve that greets as process 1",
       c do
    test = self()
    File.write!(Path.join(c.state, "serve_install.json"), ~s({"method":"systemd"}))
    File.mkdir_p!(Path.dirname(c.unit))
    File.write!(c.unit, Plan.unit_text(c.bin, 60))
    main = {"systemctl", ["--user", "show", "-p", "MainPID", "--value", "ncode.service"]}

    d =
      deps(c,
        probe: sequence([:stopped, {:running, %{pid: 1}}]),
        run: runner(test, [loaded_unit(c), main_pid("1")])
      )

    assert ServeControl.start(d) == 1
    trace = runs()
    assert {"systemctl", ["--user", "start", "ncode.service"]} in trace
    refute main in trace
    text = Enum.join(said(), "\n")
    assert text =~ "ncode serve did not start under systemd within 60 s."
    refute text =~ "is running"

    # the control: a serve of another pid is ready once systemd names it
    d =
      deps(c,
        probe: sequence([:stopped, {:running, %{pid: 7}}]),
        run: runner(test, [loaded_unit(c), main_pid("7")])
      )

    assert ServeControl.start(d) == 0
    assert main in runs()
    assert said() == ["ncode serve is running (pid 7)."]
  end

  # -- updates lane round 9 -------------------------------------------------------

  # ps places a start in an open span (after `earliest - 1`, before
  # `latest + 1`), so two spans that only touch, one ending at the second the
  # other begins, share no start: two processes, even with the same uid and
  # command line. A wall clock that went back while ps ran gives no span at
  # all. Neither is signalled or stopped through systemd (whose MainPID here
  # says 77); spans that overlap are one process, and it is signalled.
  test "round 9: start spans that only touch, or a clock that went back, are never one process",
       c do
    test = self()
    own_unit!(c)
    now = System.os_time(:second)
    sample = fn elapsed -> {:ok, %{uid: 1000, elapsed_s: elapsed, command: @serve_line}} end

    base = [
      probe: fn -> :stopped end,
      lease: fn -> {:ok, %{pid: 77, acquired_at: iso_at(now - 1)}} end,
      lifecycle: fn -> {:ok, [{77, now - 1, ServeLifecycle.path(c.state, 77)}]} end,
      run: runner(test, [main_pid("77"), unit_state("inactive", 0)])
    ]

    changed =
      {"process 77 changed while ncode checked it: it ended, or another process took its number.",
       "Try again in a moment."}

    unplaced =
      {"ncode could not tell what process 77, which is using your conversations, is.",
       lease_way_out(77)}

    for {walls, samples, records, {message, action}} <- [
          # the owner record's sample: started in (now - 3, now - 1), this
          # installation's serve, before the record; the storage record's:
          # in (now - 1, now + 1)
          {[now], [sample.(2), sample.(0)], [{77, now - 1, ServeLifecycle.path(c.state, 77)}],
           changed},
          # the same two spans the other way round
          {[now], [sample.(0), sample.(2)], [{77, now - 1, ServeLifecycle.path(c.state, 77)}],
           changed},
          # the wall clock read 5 s earlier after ps than before it (alone,
          # that sample would place it before the record)
          {[now, now - 5], [sample.(2)], [], unplaced}
        ] do
      d = fn ->
        wall = sequence(walls)
        ps = sequence(samples)

        deps(
          c,
          Keyword.merge(base,
            wall: wall,
            lifecycle: fn -> {:ok, records} end,
            liveness: fn 77, _ -> :alive end,
            identify: fn 77 -> ps.() end
          )
        )
      end

      assert {:refuse,
              %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d.())

      assert ServeControl.status(d.()) == 1

      assert Enum.take(said(), 2) == [
               "ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")",
               "  " <> action
             ]

      assert ServeControl.stop(d.()) == 1
      assert said() == ["ncode: " <> message, "  " <> action]
    end

    refute_received {:signal, _}
    refute Enum.any?(runs(), &match?({"systemctl", ["--user", "stop", _]}, &1))

    # round 10: an elapsed time that went down between the two samples (1 s,
    # then 0 s, the wall clock at `now` for both, both records at `now`). The
    # spans (now - 2, now) and (now - 1, now + 1) overlap, and the first one
    # alone links the owner record's serve, but a process never gets younger:
    # it changed. Nothing is signalled, and systemd (whose MainPID says 77)
    # is not asked to stop it.
    regressing = fn ->
      ps = sequence([sample.(1), sample.(0)])

      deps(
        c,
        Keyword.merge(base,
          wall: fn -> now end,
          lease: fn -> {:ok, %{pid: 77, acquired_at: iso_at(now)}} end,
          lifecycle: fn -> {:ok, [{77, now, ServeLifecycle.path(c.state, 77)}]} end,
          liveness: fn 77, _ -> :alive end,
          identify: fn 77 -> ps.() end
        )
      )
    end

    {message, action} = changed

    assert {:refuse,
            %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
             ServeControl.update_preflight(regressing.())

    assert ServeControl.status(regressing.()) == 1

    assert Enum.take(said(), 2) == [
             "ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")",
             "  " <> action
           ]

    assert ServeControl.stop(regressing.()) == 1
    assert said() == ["ncode: " <> message, "  " <> action]
    refute_received {:signal, _}
    refute Enum.any?(runs(), &match?({"systemctl", ["--user", "stop", _]}, &1))

    # the controls: one process, this installation's serve (and systemd not
    # running it), whose second sample is as old (spans (now - 3, now - 1)
    # twice, the wall clock still) or a second older with the wall clock a
    # second later: signalled, then its end is seen
    for {walls, samples} <- [
          {[now], [sample.(2), sample.(2)]},
          {[now, now, now + 1], [sample.(2), sample.(3)]}
        ] do
      alive = sequence([:alive, :alive, :gone])
      ps = sequence(samples)

      d =
        deps(
          c,
          Keyword.merge(base,
            wall: sequence(walls),
            run: runner(test, [main_pid("0")]),
            liveness: fn 77, _ -> alive.() end,
            identify: fn 77 -> ps.() end
          )
        )

      assert ServeControl.stop(d) == 0
      assert_received {:signal, 77}
      assert said() == ["ncode serve stopped."]
    end
  end

  # R3-14.9: finding systemctl is a step of its own. What it spent is gone
  # before the command after it starts: a lookup that spent the stop's whole
  # deadline starts nothing (no MainPID query, no unit stop, no signal), and
  # one that spent part of it leaves the next command only the rest. A
  # start's readiness asks MainPID and the unit's state inside what the
  # lookup left of its wait too.
  test "round 9: a systemctl lookup that spends a deadline starts nothing after it, and one that spends part leaves the rest",
       c do
    test = self()
    own_unit!(c)
    budget = Serve.stop_window_ms() + 10_000

    show =
      {"systemctl", ["--user", "show", "-p", "ActiveState", "-p", "NRestarts", "ncode.service"]}

    main = {"systemctl", ["--user", "show", "-p", "MainPID", "--value", "ncode.service"]}
    stop = {"systemctl", ["--user", "stop", "ncode.service"]}

    # A clock of the controls' own (`now_ms`) and a `find` that moves it by
    # `spends`, one per systemctl lookup in turn, then by nothing.
    timed = fn spends ->
      clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))
      spend = sequence(spends ++ [0])

      [
        now_ms: fn -> Agent.get(clock, & &1) end,
        find: fn
          "systemctl" ->
            Agent.update(clock, &(&1 + spend.()))
            "/usr/bin/systemctl"

          name ->
            "/usr/bin/" <> name
        end
      ]
    end

    timeouts = fn found, call ->
      for {:run_opts, "systemctl", args, opts} <- found,
          {"systemctl", args} == call,
          do: opts[:timeout_ms]
    end

    # systemd starting the unit, nothing else there: the settle's own lookup
    # spends nothing, the unit stop's lookup spends the whole deadline
    states = fn answers ->
      state = sequence(answers)
      {&(&1 == show), fn -> {"ActiveState=#{state.()}\nNRestarts=0\n", 0} end}
    end

    d =
      deps(
        c,
        [probe: fn -> :stopped end, run: runner(test, [states.(["activating"])])] ++
          timed.([0, budget])
      )

    assert ServeControl.stop(d) == 1
    assert Enum.join(said(), "\n") =~ "could not confirm it stopped"
    refute stop in runs()
    _ = drain_opts()

    # ... and part of it: the unit stop gets the 1,500 ms left, then systemd
    # says inactive and the settle finds nothing
    d =
      deps(
        c,
        [probe: fn -> :stopped end, run: runner(test, [states.(["activating", "inactive"])])] ++
          timed.([0, budget - 1_500])
      )

    assert ServeControl.stop(d) == 0
    assert said() == ["ncode serve stopped."]
    assert stop in runs()
    assert timeouts.(drain_opts(), stop) == [1_500]

    # a serve that answers: the stop's lookup spends the whole deadline, so
    # MainPID is never asked, nothing is stopped and nothing is signalled
    d =
      deps(
        c,
        greeted(7) ++ [run: runner(test, [main_pid("7")])] ++ timed.([budget])
      )

    assert ServeControl.stop(d) == 1
    assert said() == ["ncode: ncode serve (pid 7) could not be asked to stop."]
    trace = runs()
    refute main in trace
    refute stop in trace
    refute_received {:signal, _}
    _ = drain_opts()

    # ... and part of it: MainPID and the unit stop each get the 1,200 ms left
    d =
      deps(
        c,
        greeted(7) ++
          [
            run: runner(test, [main_pid("7"), unit_state("inactive", 0)]),
            liveness: fn _pid, _ms -> :gone end
          ] ++ timed.([budget - 1_200])
      )

    assert ServeControl.stop(d) == 0
    assert said() == ["ncode serve stopped."]
    found = drain_opts()
    assert timeouts.(found, main) == [1_200]
    assert timeouts.(found, stop) == [1_200]
    _ = runs()

    # a start under systemd: once `systemctl --user start` has run, the
    # readiness's lookup spends the whole wait, so MainPID (for a serve that
    # answers) and the unit's state (for one that does not) are never asked
    File.write!(Path.join(c.state, "serve_install.json"), ~s({"method":"systemd"}))
    File.write!(c.unit, Plan.unit_text(c.bin, 60))
    start_ms = 60_000

    for answer <- [{:running, %{pid: 7}}, :stopped] do
      d =
        deps(
          c,
          [
            probe: sequence([:stopped, answer]),
            run: runner(test, [loaded_unit(c), main_pid("7"), states.(["failed"])])
          ] ++ timed.([0, 0, start_ms])
        )

      assert ServeControl.start(d) == 1
      assert Enum.join(said(), "\n") =~ "ncode serve did not start under systemd within 60 s."
      trace = runs()
      assert {"systemctl", ["--user", "start", "ncode.service"]} in trace

      after_start =
        Enum.drop_while(trace, &(&1 != {"systemctl", ["--user", "start", "ncode.service"]}))

      refute main in after_start
      refute show in after_start
      _ = drain_opts()
    end

    # ... and part of it: MainPID gets the 1,200 ms left, and the serve is ready
    # (gate C: the settle before the start asks systemd about the unit first,
    # with its own lookup, which spends nothing here)
    d =
      deps(
        c,
        [
          probe: sequence([:stopped, {:running, %{pid: 7}}]),
          run: runner(test, [loaded_unit(c), main_pid("7"), states.(["inactive"])])
        ] ++
          timed.([0, 0, start_ms - 1_200])
      )

    assert ServeControl.start(d) == 0
    assert said() == ["ncode serve is running (pid 7)."]
    _ = runs()
    assert timeouts.(drain_opts(), main) == [1_200]

    # ... and for one that does not answer, the unit's state gets the 1,200
    # ms left: systemd says it failed, so it is said stopped before ready
    d =
      deps(
        c,
        [
          probe: sequence([:stopped, :stopped]),
          run: runner(test, [loaded_unit(c), states.(["failed"])])
        ] ++
          timed.([0, 0, start_ms - 1_200])
      )

    assert ServeControl.start(d) == 1
    assert Enum.join(said(), "\n") =~ "ncode serve stopped before it was ready under systemd."
    _ = runs()
    # the settle's check (its own 5 s), then the readiness's (what was left)
    assert timeouts.(drain_opts(), show) == [5_000, 1_200]
  end

  # -- updates lane round 10 ------------------------------------------------------

  # R3-14.9: SIGTERM is the stop's other path, and it gets what is left too,
  # never a fresh 5 s. The systemctl lookup spends all but 1,200 ms: with
  # MainPID 0, another pid, or no systemctl at all, the signal gets the
  # 1,200 ms; a MainPID query that spends 1,000 of them leaves it 200; one
  # that spends the rest sends nothing. With nothing spent it gets 5,000.
  # The default signal hands that limit to `kill` (and keeps it at 5,000).
  test "round 10: SIGTERM gets only what the systemctl lookup and MainPID left of the stop's deadline",
       c do
    test = self()
    budget = Serve.stop_window_ms() + 10_000
    main = {"systemctl", ["--user", "show", "-p", "MainPID", "--value", "ncode.service"]}

    stop = fn lookup, found?, query, answer ->
      clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

      main_answer =
        {&(&1 == main),
         fn ->
           Agent.update(clock, &(&1 + query))
           {answer <> "\n", 0}
         end}

      d =
        deps(
          c,
          greeted(7) ++
            [
              now_ms: fn -> Agent.get(clock, & &1) end,
              find: fn
                "systemctl" ->
                  Agent.update(clock, &(&1 + lookup))
                  if found?, do: "/usr/bin/systemctl"

                name ->
                  "/usr/bin/" <> name
              end,
              run: runner(test, [main_answer]),
              liveness: fn _pid, _ms -> :gone end,
              signal: fn pid, ms ->
                send(test, {:signal, pid, ms})
                {"", 0}
              end
            ]
        )

      code = ServeControl.stop(d)
      {code, main in runs(), said()}
    end

    for {lookup, found?, query, answer, asked?, signal_ms} <- [
          {budget - 1_200, true, 0, "0", true, 1_200},
          {budget - 1_200, true, 0, "8", true, 1_200},
          {budget - 1_200, false, 0, "0", false, 1_200},
          {budget - 1_200, true, 1_000, "0", true, 200},
          # nothing spent: at most 5,000 ms of it
          {0, true, 0, "0", true, 5_000}
        ] do
      assert {0, ^asked?, ["ncode serve stopped."]} = stop.(lookup, found?, query, answer)
      assert_received {:signal, 7, ^signal_ms}
      refute_received {:signal, _, _}
    end

    # MainPID spends the rest: nothing is sent
    assert {1, true, ["ncode: ncode serve (pid 7) could not be asked to stop."]} =
             stop.(budget - 1_200, true, 1_200, "0")

    refute_received {:signal, _, _}
    _ = drain_opts()

    # the default signal: `kill -TERM` with at most what it was given, at
    # most 5,000 ms
    default = ServeControl.deps(Keyword.delete(deps(c, run: runner(test, [])), :signal)).signal

    for {ms, limit} <- [{1_200, 1_200}, {200, 200}, {budget, 5_000}] do
      assert default.(7, ms) == {"", 0}
      assert_received {:run_opts, "kill", ["-TERM", "7"], opts}
      assert opts[:timeout_ms] == limit
    end
  end

  # A greeting proves that a serve of this protocol answers with the
  # manifest's nonce and epoch, not that the manifest's pid is that serve on
  # this machine. A loopback serve greets with the real nonce and epoch
  # under a manifest whose pid was changed to 4242 (systemd's MainPID says
  # 4242 too): ps shows 4242 is not this installation's serve, ps has no
  # such process here (a serve in another pid namespace), or the owner
  # record names another process. Nothing is signalled, and systemd is never
  # asked about or told to stop it. Process 1 keeps its own refusal, with
  # neither ps nor the owner record asked. The controls: the same greeting,
  # confirmed and named by the owner record, is stopped with SIGTERM, or
  # through systemd when its MainPID is the serve.
  test "round 10: a greeted pid is stopped only once this machine confirms it is the serve",
       c do
    test = self()
    own_unit!(c)
    serve = FakeServe.start(fn _request -> :silent end, events: test)
    manifest = Path.join(c.state, "daemon.json")
    File.write!(manifest, "{}")
    main = {"systemctl", ["--user", "show", "-p", "MainPID", "--value", "ncode.service"]}
    stop_unit = {"systemctl", ["--user", "stop", "ncode.service"]}
    not_serve = fn _pid -> {:ok, %{uid: 1000, elapsed_s: 7_200, command: "/bin/zsh -l"}} end

    stop = fn pid, extra ->
      fields = %{
        version: "1.0.0",
        body_version: SwarmCode.Protocol.ServiceHandshake.hello()["body_version"],
        nonce: serve.nonce,
        source_epoch: serve.source_epoch,
        pid: pid,
        started_at: iso_ago(3_600)
      }

      code =
        c
        |> deps(
          Keyword.merge(
            [
              paths: fn -> {:ok, %{socket: serve.socket, manifest: manifest}} end,
              read_manifest: fn ^manifest, 1000 -> {:ok, fields} end,
              run: runner(test, [main_pid(Integer.to_string(pid)), unit_state("inactive", 0)]),
              identify: fn p ->
                send(test, {:identify, p})
                confirms(pid).(p)
              end,
              lease: fn -> {:ok, %{pid: pid, acquired_at: iso_ago(3_600)}} end
            ],
            extra
          )
        )
        |> Keyword.delete(:probe)
        |> ServeControl.stop()

      # it went through the real greeting, with the manifest's nonce
      assert_receive {:fake_serve, :hello}, 5_000
      {code, said(), runs()}
    end

    refused = fn pid, extra, {message, action} ->
      assert {1, words, trace} = stop.(pid, extra)
      assert words == ["ncode: " <> message, "  " <> action]
      refute main in trace
      refute stop_unit in trace
      refute_received {:signal, _}
    end

    unconfirmed =
      {"ncode serve answers as process 4242, but ncode could not confirm that process 4242 on this machine is it.",
       "Check it with ps -p 4242 -o command=; if it is ncode serve, end it with kill 4242, then try again; if it is not, stop the serve where it runs."}

    # ps: not this installation's serve, or no such process here
    refused.(4242, [identify: not_serve], unconfirmed)
    refused.(4242, [identify: fn _ -> :error end], unconfirmed)

    # the owner record names another process (only its number is compared)
    record = Path.join([c.home, ".local", "share", "swarm-code", "instance_owner.json"])

    refused.(
      4242,
      [lease: fn -> {:ok, %{pid: 5151, acquired_at: iso_ago(3_600)}} end],
      {"ncode serve answers as process 4242, but #{record} names process 5151 as the process using your conversations.",
       "Check both with ps -p 4242 -o command= and ps -p 5151 -o command=; stop the one that is ncode serve where it runs, then try again."}
    )

    _ = flush_identify()

    # R3-14.3: process 1, unchecked
    refused.(
      1,
      [
        lease: fn ->
          send(test, :lease_read)
          {:ok, %{pid: 1}}
        end
      ],
      {"ncode serve answers as process 1, and ncode never signals process 1.",
       "Stop it where it runs: if it is a container's first process, stop that container; ncode serve stop cannot end it."}
    )

    refute_received :lease_read
    assert flush_identify() == []

    # the controls: SIGTERM (systemd runs another pid), and systemd's stop
    # (its MainPID is the serve), then systemd's own answer and a settle
    assert {0, ["ncode serve stopped."], trace} =
             stop.(4242, run: runner(test, [main_pid("0")]))

    assert main in trace
    refute stop_unit in trace
    assert_received {:signal, 4242}
    assert 4242 in flush_identify()

    # the owner record names the serve until systemd has ended it; the
    # settle then finds its manifest's writer gone (a stale manifest, said)
    lease = sequence([{:ok, %{pid: 4242, acquired_at: iso_ago(3_600)}}, :none])

    assert {0, [stopped | _], trace} = stop.(4242, lease: lease)
    assert stopped == "ncode serve stopped; it left #{manifest} behind."
    assert stop_unit in trace
    refute_received {:signal, _}
    assert 4242 in flush_identify()

    # a serve that does not answer (R1): the same owner record check before
    # its confirmed pid is ever stopped
    unreachable = fn lease ->
      deps(c,
        probe: fn -> {:unreachable, greeting(4242)} end,
        identify: confirms(4242),
        run: runner(test, [main_pid("4242"), unit_state("inactive", 0)]),
        read_manifest: fn ^manifest, 1000 -> {:error, :absent} end,
        lease: lease
      )
    end

    assert ServeControl.stop(
             unreachable.(fn -> {:ok, %{pid: 5151, acquired_at: iso_ago(60)}} end)
           ) == 1

    assert said() == [
             "ncode: ncode serve (pid 4242) does not answer, but #{record} names process 5151 as the process using your conversations.",
             "  Check both with ps -p 4242 -o command= and ps -p 5151 -o command=; stop the one that is ncode serve where it runs, then try again."
           ]

    trace = runs()
    refute main in trace
    refute stop_unit in trace
    refute_received {:signal, _}

    assert ServeControl.stop(
             unreachable.(sequence([{:ok, %{pid: 4242, acquired_at: iso_ago(3_600)}}, :none]))
           ) == 0

    assert stop_unit in runs()
  end

  defp flush_identify do
    receive do
      {:identify, pid} -> [pid | flush_identify()]
    after
      0 -> []
    end
  end

  # C14/D26: a storage record names a pid that a process of this uid took in
  # the record's own second or the next, so ps cannot show it started after
  # the record, and ps shows it is not a serve. It is still a serve starting
  # or stopping (it could be the record's own writer, which ps cannot
  # place), refused and never signalled, and since waiting never changes its
  # start, status and stop give the record's way out once the user has
  # checked: remove that record. A start two seconds after the record is
  # beyond doubt another process (no record in the way). A serve of this
  # installation beside such a record is still stopped, and the record's
  # process never is.
  test "round 9: a storage record whose pid a process that is not a serve took has its own way out",
       c do
    now = System.os_time(:second)
    written = now - 30
    marker = ServeLifecycle.path(c.state, 77)
    File.write!(marker, ~s({"pid":77}))
    File.touch!(marker, written)

    message =
      "ncode serve (pid 77) is starting or stopping, and ncode could not confirm that process is it."

    action = storage_way_out(77, marker)

    transitional =
      {:refuse,
       %{
         status: 3,
         message: "ncode serve (pid 77) is starting or stopping.",
         action: "Run ncode serve stop, then ncode update."
       }}

    for command <- [
          "/bin/zsh -l",
          @tui_line,
          String.replace_suffix(@serve_line, "serve --foreground", "-p hello")
        ],
        # started in the record's second, or in the next one
        elapsed <- [30, 29] do
      d =
        deps(c,
          probe: fn -> :stopped end,
          wall: fn -> now end,
          liveness: fn 77, _ -> :alive end,
          identify: fn 77 -> {:ok, %{uid: 1000, elapsed_s: elapsed, command: command}} end
        )

      assert ServeControl.update_preflight(d) == transitional
      assert ServeControl.status(d) == 1

      assert Enum.take(said(), 2) == [
               "ncode serve: starting or stopping (pid 77)",
               "  " <> action
             ]

      assert ServeControl.stop(d) == 1
      assert said() == ["ncode: " <> message, "  " <> action]
      assert File.exists?(marker)
    end

    # two seconds after the record: another process beyond doubt
    d =
      deps(c,
        probe: fn -> :stopped end,
        wall: fn -> now end,
        liveness: fn 77, _ -> :alive end,
        identify: fn 77 -> {:ok, %{uid: 1000, elapsed_s: 28, command: "/bin/zsh -l"}} end
      )

    assert ServeControl.update_preflight(d) == :clear

    # beside this installation's serve starting (its own record, 78): 78 is
    # stopped, 77 never
    File.write!(ServeLifecycle.path(c.state, 78), ~s({"pid":78}))
    File.touch!(ServeLifecycle.path(c.state, 78), written)
    ends = sequence([:alive, :gone])

    d =
      deps(c,
        probe: fn -> :stopped end,
        wall: fn -> now end,
        liveness: fn
          77, _ -> :alive
          78, _ -> ends.()
        end,
        identify: fn
          77 -> {:ok, %{uid: 1000, elapsed_s: 30, command: "/bin/zsh -l"}}
          78 -> {:ok, %{uid: 1000, elapsed_s: 120, command: @serve_line}}
        end
      )

    assert ServeControl.stop(d) == 0
    assert said() == ["ncode serve stopped."]
    assert_received {:signal, 78}
    File.rm!(ServeLifecycle.path(c.state, 78))

    # once the user has checked and removed the record, an update goes on
    d =
      deps(c,
        probe: fn -> :stopped end,
        wall: fn -> now end,
        liveness: fn 77, _ -> :alive end,
        identify: fn 77 -> {:ok, %{uid: 1000, elapsed_s: 30, command: "/bin/zsh -l"}} end
      )

    File.rm!(marker)
    assert ServeControl.update_preflight(d) == :clear
    refute_received {:signal, 77}
  end

  # C14/D26: a folder where the lease's owner record goes is one no owner
  # can replace (a file is never renamed over a folder; the daemon's
  # cross_app_lease_test shows the next owner then fails), so ncode doctor
  # would fail as well. Its words say what it is and how to clear it once
  # nothing of ncode runs; an unreadable file keeps the doctor's words (B6).
  test "round 9: a folder where the owner record goes is said as one, without sending the user to ncode doctor",
       c do
    data = Path.join([c.home, ".local", "share", "swarm-code"])
    record = Path.join(data, "instance_owner.json")
    File.mkdir_p!(record)
    d = deps(c, probe: fn -> :stopped end)

    message =
      "#{record}, where ncode records the process using your conversations, is a folder, which ncode doctor cannot replace."

    action =
      "Once the ncode app and every ncode session and serve are closed, rename that folder (for example to instance_owner.json.moved), then try again."

    assert ServeControl.status(d) == 1

    assert Enum.take(said(), 2) == [
             "ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")",
             "  " <> action
           ]

    assert ServeControl.stop(d) == 1
    assert said() == ["ncode: " <> message, "  " <> action]

    assert {:refuse,
            %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
             ServeControl.update_preflight(d)

    assert File.dir?(record)
    File.rename!(record, record <> ".moved")
    assert ServeControl.update_preflight(d) == :clear
    refute_received {:signal, _}
  end

  # C14/D26 round 10: a storage record whose pid a process that is not a
  # serve took (a shell started in the record's own second) beside a
  # manifest that does not agree with it (one it cannot read, one of another
  # protocol, one naming process 1, one naming a process that may still
  # run), with nobody on the socket. The record's way out (remove it once
  # checked) is still said, and then what the manifest needs; once the user
  # has removed the record, the manifest's own words; once the manifest is
  # dealt with, an update clears. No control signals or removes anything.
  test "round 10: a storage record of a process that is not a serve keeps its way out beside a manifest that does not agree",
       c do
    now = System.os_time(:second)
    marker = ServeLifecycle.path(c.state, 77)
    manifest = Path.join(c.state, "daemon.json")

    first =
      "ncode serve (pid 77) is starting or stopping, and ncode could not confirm that process is it; "

    for {read, liveness_88, {message, action}} <- [
          {{:error, :malformed}, :unknown,
           {"ncode could not read #{manifest}, and nothing answers on its socket.",
            "Check it with ls -l #{manifest}; if ps -A -o pid=,command= lists no ncode serve, remove #{manifest} (ncode serve never removes a manifest it cannot read), then try again."}},
          {{:error, {:other_version, %{body_version: 9, version: "0.9.0", pid: 88}}}, :unknown,
           {"#{manifest} names ncode serve version 0.9.0, and nothing answers on its socket.",
            "Stop that serve with the ncode that started it; if none runs, and ps -A -o pid=,command= lists no ncode serve, remove #{manifest} (ncode serve never removes another version's), then try again."}},
          {{:ok, %{pid: 1, started_at: iso_ago(60)}}, :unknown,
           {"#{manifest} names process 1 as its ncode serve, and nothing answers on its socket; ncode never checks process 1.",
            "If you have checked that no ncode serve runs, here or in a container that shares this folder, start ncode serve once (it removes that file when it starts) and stop it with ncode serve stop, then try again."}},
          {{:ok, %{pid: 88, started_at: iso_ago(60)}}, :unknown,
           {"process 88, named in #{manifest}, may still run, and nothing answers on its socket.",
            manifest_way_out(88)}}
        ] do
      File.write!(marker, ~s({"pid":77}))
      File.touch!(marker, now - 30)
      File.write!(manifest, "x")

      d =
        deps(c,
          probe: fn -> :stopped end,
          wall: fn -> now end,
          dial: fn _ -> {:error, :econnrefused} end,
          read_manifest: fn ^manifest -> read end,
          liveness: fn
            77, _ -> :alive
            88, _ -> liveness_88
          end,
          identify: fn 77 -> {:ok, %{uid: 1000, elapsed_s: 30, command: "/bin/zsh -l"}} end
        )

      words = fn ->
        refused = ServeControl.update_preflight(d)
        assert ServeControl.status(d) == 1
        [status, status_action | _] = said()
        assert ServeControl.stop(d) == 1
        {refused, status, status_action, said()}
      end

      # both: the record's way out, then the manifest's
      both = first <> message
      then = storage_way_out(77, marker) <> " Then: " <> action

      assert {{:refuse,
               %{status: 3, message: "ncode could not tell whether ncode serve is running."}},
              status, status_action, stopped} = words.()

      assert status == "ncode serve: unknown (" <> String.trim_trailing(both, ".") <> ")"
      assert status_action == "  " <> then
      assert stopped == ["ncode: " <> both, "  " <> then]
      assert File.exists?(marker) and File.exists?(manifest)

      # the user checked and removed the record: the manifest's own words
      File.rm!(marker)

      assert {{:refuse, %{status: 3}}, status, status_action, stopped} = words.()
      assert status == "ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")"
      assert status_action == "  " <> action
      assert stopped == ["ncode: " <> message, "  " <> action]
      assert File.exists?(manifest)

      # ... and dealt with the manifest (here: as a serve's start would, or,
      # for another protocol's, which no start removes, by hand)
      File.rm!(manifest)
      assert ServeControl.update_preflight(d) == :clear
    end

    refute_received {:signal, _}
  end

  # C14/D26 round 10: a socket this user is not allowed to connect to is not
  # "try again in a moment": it does not change by waiting. The words say
  # how to check who owns it and its folder; nothing is removed or
  # signalled, and once the user has fixed the access an update clears. A
  # timeout keeps "in a moment".
  test "round 10: a socket ncode may not connect to says how to check its owner, and clears once fixed",
       c do
    socket = Path.join(c.state, "daemon.sock")
    dir = Path.dirname(socket)
    answer = start_supervised!(Supervisor.child_spec({Agent, fn -> :eacces end}, id: make_ref()))

    d =
      deps(c,
        probe: fn -> :stopped end,
        dial: fn ^socket -> {:error, Agent.get(answer, & &1)} end
      )

    message =
      "ncode was not allowed to connect to #{socket}, so it could not tell whether a serve answers there."

    action =
      "Check who owns it and its folder with ls -ld #{dir} #{socket}: ncode serve keeps both yours (the folder mode 700). " <>
        "If another user's ncode serve uses them, stop it where it runs; if both are yours, give yourself access (chmod 700 #{dir}; chmod 600 #{socket}), then try again."

    for reason <- [:eacces, :eperm] do
      Agent.update(answer, fn _ -> reason end)

      assert {:refuse,
              %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d)

      assert ServeControl.status(d) == 1

      assert Enum.take(said(), 2) == [
               "ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")",
               "  " <> action
             ]

      assert ServeControl.stop(d) == 1
      assert said() == ["ncode: " <> message, "  " <> action]
    end

    # a timeout still says to look again in a moment
    Agent.update(answer, fn _ -> :timeout end)
    assert ServeControl.stop(d) == 1

    assert said() == [
             "ncode: ncode could not tell whether something answers on #{socket}.",
             "  Run ncode serve status again in a moment."
           ]

    # the user gave themselves access: nobody is there
    Agent.update(answer, fn _ -> :econnrefused end)
    assert ServeControl.update_preflight(d) == :clear
    assert ServeControl.stop(d) == 0
    assert said() == ["ncode serve is not running."]
    refute_received {:signal, _}
  end

  # -- updates lane round 11 ------------------------------------------------------

  # Round 11 (high): one ps sample of the pid a stop would end must agree with
  # the lease's owner record as well as with the manifest. Here the record
  # says process 4242 took the lease at second `base + 100`, the manifest
  # says its serve started at `base + 200`, and ps (read at `base + 300`)
  # shows a process 4242 of this installation that started at `base + 150`:
  # no earlier than the manifest says, but beyond doubt after the record's
  # holder took the lease, so it is not that holder (a reused number, or
  # another serve). Neither the greeted nor the unanswering stop ends it, and
  # systemd is never asked. The control: a record taken at `base + 160`
  # (the process was already running) is consistent, and it is stopped.
  @tag :r11
  test "round 11: a pid that started after the owner record's holder took the lease is never stopped",
       c do
    test = self()
    base = System.os_time(:second) - 1_000
    main = {"systemctl", ["--user", "show", "-p", "MainPID", "--value", "ncode.service"]}
    stop_unit = {"systemctl", ["--user", "stop", "ncode.service"]}

    serve = %{
      pid: 4242,
      started_at: iso_at(base + 200),
      socket: Path.join(c.state, "daemon.sock")
    }

    stop = fn state, acquired, systemd ->
      ServeControl.stop(
        deps(c,
          probe: fn -> {state, serve} end,
          wall: fn -> base + 300 end,
          identify: fn 4242 -> {:ok, %{uid: 1000, elapsed_s: 150, command: @greeted_line}} end,
          lease: fn -> {:ok, %{pid: 4242, acquired_at: iso_at(acquired)}} end,
          run: runner(test, [main_pid(systemd), unit_state("inactive", 0)])
        )
      )
    end

    for {state, words} <- [
          {:running,
           [
             "ncode: ncode serve answers as process 4242, but ncode could not confirm that process 4242 on this machine is it.",
             "  Check it with ps -p 4242 -o command=; if it is ncode serve, end it with kill 4242, then try again; if it is not, stop the serve where it runs."
           ]},
          {:unreachable,
           [
             "ncode: ncode serve (pid 4242) does not answer, and ncode could not confirm that process is it.",
             "  Check it with ps -p 4242 -o command=; if it is ncode serve, end it with kill 4242, then start ncode serve again."
           ]}
        ] do
      assert stop.(state, base + 100, "4242") == 1
      assert said() == words
      trace = runs()
      refute main in trace
      refute stop_unit in trace
      refute_received {:signal, _}

      # the control: the record was taken after that process started
      assert stop.(state, base + 160, "0") == 0
      assert said() == ["ncode serve stopped."]
      assert_received {:signal, 4242}
      refute stop_unit in runs()
    end
  end

  # Round 11 (high): a start prunes a record only by the exact name it
  # listed. A competing start that took the number of a process that is gone
  # publishes its own record between this start's kill -0 and its removal;
  # that record survives, and it still keeps ncode update from going on.
  @tag :r11
  test "round 11: a start's prune never removes the record a later start published for the same pid",
       c do
    dir = Path.join(c.state, "race")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    {gone, 0} = System.cmd("sh", ["-c", "echo $$"])
    gone = String.to_integer(String.trim(gone))
    old = ServeLifecycle.path(dir, gone)
    File.write!(old, Jason.encode!(%{"pid" => gone}))
    File.touch!(old, System.os_time(:second) - 600)
    # what a competing start publishes: a name with a start token of its own
    # (the round 10 code removed a record published under the same name)
    replacement = ServeLifecycle.start_path(dir, gone)

    liveness = fn
      ^gone, _ms ->
        # the answer for the old record arrives after the competitor published
        File.write!(replacement, Jason.encode!(%{"pid" => gone}))
        File.chmod!(replacement, 0o600)
        :gone

      _pid, _ms ->
        :alive
    end

    assert {:ok, own} = ServeLifecycle.enter(dir, liveness: liveness)
    refute File.exists?(old)
    assert File.exists?(replacement)
    assert ServeLifecycle.leave(own) == :ok

    # the competing serve (this installation's, started 5 s ago) still runs
    d =
      deps(c,
        probe: fn -> :stopped end,
        state_dir: dir,
        liveness: fn ^gone, _ -> :alive end,
        identify: fn ^gone -> {:ok, %{uid: 1000, elapsed_s: 5, command: @serve_line}} end
      )

    assert ServeControl.update_preflight(d) ==
             {:refuse,
              %{
                status: 3,
                message: "ncode serve (pid #{gone}) is starting or stopping.",
                action: "Run ncode serve stop, then ncode update."
              }}

    assert File.exists?(replacement)
  end

  # Round 11 (C14/D26): a socket this user may not connect to beside a
  # manifest ncode can read (this protocol's, whose pid is gone, or another
  # protocol's), through the controls' own default probe and dial on a real
  # socket in a folder this user may not search. The words say how to check
  # who owns it; nothing is removed or signalled, and the update refuses.
  # Once the user has given themselves access, nobody answers there: this
  # protocol's manifest is a stale one (the serve's start removes it), and
  # another protocol's gets its own guarded way out (round 11: a start never
  # removes it, so the words no longer send the user to one).
  @tag :r11
  test "round 11: a readable manifest beside a socket ncode may not connect to gets the access words, and clears once fixed",
       c do
    locked = Path.join(c.state, "locked")
    File.mkdir!(locked)
    socket = Path.join(locked, "daemon.sock")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, socket}}])
    :gen_tcp.close(listener)
    on_exit(fn -> File.chmod(locked, 0o700) end)
    manifest = Path.join(c.state, "daemon.json")
    body = SwarmCode.Protocol.ServiceHandshake.hello()["body_version"]

    current =
      {:ok,
       %{
         version: "1.0.0",
         body_version: body,
         nonce: Base.url_encode64(:binary.copy(<<7>>, 32), padding: false),
         source_epoch: "0b0e4c1e-6d1f-4b5e-9c1a-2f6f1d7e8a90",
         pid: 4242,
         started_at: iso_ago(3_600)
       }}

    foreign = {:error, {:other_version, %{body_version: body + 1, version: "9.0.0", pid: 5151}}}

    d = fn read ->
      c
      |> deps(
        paths: fn -> {:ok, %{socket: socket, manifest: manifest}} end,
        read_manifest: fn ^manifest, 1000 -> read end,
        liveness: fn _pid, _ms -> :gone end,
        identify: fn _pid -> :error end
      )
      |> Keyword.delete(:probe)
      |> Keyword.delete(:dial)
    end

    tail =
      "check who owns #{socket} and its folder with ls -ld #{locked} #{socket}: ncode serve keeps both yours (the folder mode 700). " <>
        "If another user's ncode serve uses them, stop it where it runs; if both are yours, give yourself access (chmod 700 #{locked}; chmod 600 #{socket}), then try again."

    for {read, {message, action}, fixed} <- [
          {current,
           {"ncode was not allowed to connect to #{socket}, so it could not tell whether ncode serve (pid 4242) answers there.",
            "Check it with ps -p 4242 -o command=; if it is ncode serve, end it with kill 4242, then start ncode serve again; if it is not, " <>
              tail},
           {"ncode serve: not running (it left #{manifest} behind; starting ncode serve once removes it)",
            nil}},
          {foreign,
           {"ncode was not allowed to connect to #{socket}, so it could not tell whether ncode serve version 9.0.0 (pid 5151), which speaks another protocol, answers there.",
            "If it runs, stop it with the ncode that started it (this ncode cannot stop it); if it does not, " <>
              tail},
           {"ncode serve: unknown (#{manifest} names ncode serve version 9.0.0, and nothing answers on its socket)",
            "  Stop that serve with the ncode that started it; if none runs, and ps -A -o pid=,command= lists no ncode serve, remove #{manifest} (ncode serve never removes another version's), then try again."}}
        ] do
      File.write!(manifest, "x")
      File.chmod!(locked, 0o000)

      assert ServeControl.status(d.(read)) == 1

      assert Enum.take(said(), 2) == [
               "ncode serve: unknown (" <> String.trim_trailing(message, ".") <> ")",
               "  " <> action
             ]

      assert ServeControl.stop(d.(read)) == 1
      assert said() == ["ncode: " <> message, "  " <> action]

      assert {:refuse,
              %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
               ServeControl.update_preflight(d.(read))

      assert File.exists?(manifest)
      refute_received {:signal, _}

      # access given back (the socket was left in place): nobody answers there
      File.chmod!(locked, 0o700)
      assert File.exists?(socket)
      assert ServeControl.status(d.(read)) == 1
      {status, status_action} = fixed

      case status_action do
        nil -> assert hd(said()) == status
        _action -> assert Enum.take(said(), 2) == [status, status_action]
      end

      assert {:refuse, %{status: 3}} = ServeControl.update_preflight(d.(read))
      assert File.exists?(manifest)
      refute_received {:signal, _}
    end
  end

  # Round 11 (R3-14.3): a manifest naming process 1 whose socket does not
  # greet, or another protocol's naming process 1, never gets words that say
  # to end process 1; nothing is asked about it or signalled.
  @tag :r11
  test "round 11: an unanswering or other-protocol serve recorded as process 1 is never sent to kill",
       c do
    test = self()

    for probe <- [
          {:unreachable, %{pid: 1, started_at: iso_ago(60), socket: "/s"}},
          {:incompatible, %{pid: 1, version: "9.0.0", socket: "/s"}}
        ] do
      d =
        deps(c,
          probe: fn -> probe end,
          dial: fn _ -> {:error, :econnrefused} end,
          identify: fn pid ->
            send(test, {:identify, pid})
            :error
          end
        )

      assert ServeControl.stop(d) == 1
      words = Enum.join(said(), "\n")
      refute words =~ ~r/kill 1\b|end process 1\b/
      assert {:refuse, %{status: 3, action: action}} = ServeControl.update_preflight(d)
      refute action =~ ~r/kill 1\b|end process 1\b/
    end

    refute_received {:identify, 1}
    refute_received {:signal, _}
  end

  defp drain_opts do
    receive do
      {:run_opts, _base, _args, _opts} = found -> [found | drain_opts()]
    after
      0 -> []
    end
  end
end
