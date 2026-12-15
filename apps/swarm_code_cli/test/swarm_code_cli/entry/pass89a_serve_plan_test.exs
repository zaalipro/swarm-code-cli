defmodule SwarmCodeCLI.Release.Pass89aServePlanTest do
  use ExUnit.Case, async: true
  alias SwarmCodeCLI.Release.ServeControl.{Command, Plan}

  test "paths that can go into a unit and a crontab as they are" do
    assert Plan.valid_path?("/home/me/.local/share/ncode/bin/ncode")
    refute Plan.valid_path?("relative/ncode")
    refute Plan.valid_path?("/home/my dir/ncode")
    refute Plan.valid_path?("/home/me/50%/ncode")
    refute Plan.valid_path?("/home/me/\"x\"/ncode")
    refute Plan.valid_path?(nil)
  end

  # T13-F4: the %h prefix this test pinned (`Plan.exec_path/2`) is gone:
  # systemd's %h is the user manager's home, not the HOME `ncode serve
  # install` ran with, so the unit names the installed ncode by its absolute
  # path (the install test pins what ServeControl writes).
  test "the unit runs serve in the foreground, restarts on failure, and takes 143 as a stop" do
    header = "# Written by ncode serve install; ncode replaces it."
    assert Plan.marker() == "# ncode serve"
    assert Plan.unit_header() == header

    unit = Plan.unit_text("/home/me/.local/share/ncode/bin/ncode", 75)
    assert String.starts_with?(unit, header <> "\n")
    assert Plan.own_unit?(unit)
    assert Plan.own_unit?(header <> "\n[Unit]\n")
    refute Plan.own_unit?("[Unit]\nDescription=mine\n")
    refute Plan.own_unit?("[Unit]\n" <> header <> "\n")
    refute Plan.own_unit?(header <> " (edited)\n[Unit]\n")
    refute Plan.own_unit?(nil)
    assert unit =~ "ExecStart=/home/me/.local/share/ncode/bin/ncode serve --foreground\n"
    refute unit =~ "%h"
    assert unit =~ "Restart=on-failure\n"
    assert unit =~ "RestartSec=5\n"
    assert unit =~ "KillMode=mixed\n"
    assert unit =~ "KillSignal=SIGTERM\n"
    assert unit =~ "TimeoutStopSec=75\n"
    assert unit =~ "SuccessExitStatus=129 143\n"
    assert unit =~ "WantedBy=default.target\n"
  end

  # C18 and the restart-loop sweep (T13-F3): exit 3 is also a lease another
  # ncode holds for a while, so only exit 2 (usage) prevents a restart, and
  # a start limit in [Unit] (where systemd reads it) ends a failure that
  # repeats. The numbers are the owner's to tune; systemd's handling of
  # them is not run here (Linux acceptance).
  test "the unit restarts a lease refusal, never a usage error, and stops a failure that repeats" do
    unit = Plan.unit_text("/opt/ncode/bin/ncode", 75)

    sections =
      unit
      |> String.split("\n")
      |> Enum.reduce({nil, %{}}, fn
        "[" <> _ = header, {_section, acc} -> {header, acc}
        line, {section, acc} -> {section, Map.update(acc, section, [line], &(&1 ++ [line]))}
      end)
      |> elem(1)

    assert "StartLimitIntervalSec=600" in sections["[Unit]"]
    assert "StartLimitBurst=10" in sections["[Unit]"]
    refute Enum.any?(sections["[Service]"], &String.starts_with?(&1, "StartLimit"))
    assert "RestartPreventExitStatus=2" in sections["[Service]"]
    refute unit =~ ~r/RestartPreventExitStatus=.*\b3\b/
    assert "Restart=on-failure" in sections["[Service]"]
    assert "RestartSec=5" in sections["[Service]"]

    # A refusal that ends at once (about RestartSec apart) and a start that
    # fails at its 30 s recovery deadline (about 35 s apart) both reach the
    # burst inside the interval, so neither restarts for ever.
    [interval] = for "StartLimitIntervalSec=" <> s <- sections["[Unit]"], do: String.to_integer(s)
    [burst] = for "StartLimitBurst=" <> s <- sections["[Unit]"], do: String.to_integer(s)
    for spacing_s <- [5, 35], do: assert(burst * spacing_s < interval)
  end

  test "the crontab keeps every line of the user's and replaces only its own" do
    line = Plan.cron_line("/opt/ncode/bin/ncode", "/home/me/.local/state/swarm-code/serve.out")

    assert line ==
             "@reboot /opt/ncode/bin/ncode serve --foreground >>/home/me/.local/state/swarm-code/serve.out 2>&1 # ncode serve"

    old = Plan.cron_line("/old/ncode", "/old/serve.out")
    mine = "@reboot /old/ncode serve --foreground # ncode serve"
    current = "MAILTO=me\r\n\n0 * * * * backup  \n" <> old <> "\n" <> mine <> "\n"

    assert Plan.own_line?(old)
    refute Plan.own_line?(mine)

    assert Plan.merge_cron(current, line) ==
             line <> "\n" <> "MAILTO=me\r\n\n0 * * * * backup  \n" <> mine <> "\n"

    assert Plan.remove_cron(current) == "MAILTO=me\r\n\n0 * * * * backup  \n" <> mine <> "\n"
    assert Plan.merge_cron("", line) == line <> "\n"
    assert Plan.merge_cron("0 * * * * x", line) == line <> "\n" <> "0 * * * * x\n"
    assert Plan.remove_cron(old <> "\n") == ""

    # cron applies a NAME=value line only to the entries below it (Q-13.1, A).
    env = "PATH=/opt/jobs\nHOME=/tmp/other\nSHELL=/bin/csh\n0 * * * * job\n"
    assert Plan.merge_cron(env, line) == line <> "\n" <> env
  end

  test "a line whose path valid_path? refuses is the user's, kept byte for byte" do
    line = Plan.cron_line("/opt/ncode/bin/ncode", "/home/me/.local/state/swarm-code/serve.out")
    max_path = "/" <> String.duplicate("a", 1_023)
    long = max_path <> "a"
    assert byte_size(max_path) == 1_024
    assert Plan.valid_path?(max_path)
    refute Plan.valid_path?(long)

    for ours <- [
          Plan.cron_line(max_path, "/out"),
          Plan.cron_line("/bin", max_path),
          Plan.cron_line(max_path, max_path)
        ] do
      assert Plan.own_line?(ours)
      assert Plan.remove_cron(ours <> "\n") == ""
    end

    for foreign <- [Plan.cron_line(long, "/out"), Plan.cron_line("/bin", long)] do
      refute Plan.own_line?(foreign)
      assert Plan.remove_cron(foreign <> "\n") == foreign <> "\n"
      assert Plan.merge_cron(foreign, line) == line <> "\n" <> foreign <> "\n"
    end
  end

  test "a crontab is installed only when cron runs the line and the next listing reads it" do
    command_bytes = fn line -> byte_size(line) - byte_size("@reboot ") end
    pad = 998 - command_bytes.(Plan.cron_line("/b", "/out"))
    at_limit = Plan.cron_line("/b" <> String.duplicate("b", pad), "/out")
    over = Plan.cron_line("/b" <> String.duplicate("b", pad + 1), "/out")
    assert command_bytes.(at_limit) == 998
    assert Plan.installable_cron?(at_limit, Plan.merge_cron("", at_limit))
    refute Plan.installable_cron?(over, Plan.merge_cron("", over))

    line = Plan.cron_line("/opt/ncode/bin/ncode", "/home/me/.local/state/swarm-code/serve.out")
    filler = fn n -> String.duplicate("#", n) <> "\n" end
    room = 65_536 - byte_size(line) - 2
    full = Plan.merge_cron(filler.(room), line)
    assert byte_size(full) == 65_536
    assert Plan.installable_cron?(line, full)
    refute Plan.installable_cron?(line, Plan.merge_cron(filler.(room + 1), line))

    refute Plan.installable_cron?("@reboot /x serve --foreground # ncode serve", "")
    refute Plan.installable_cron?(line, nil)
  end

  test "only 'no crontab' counts as an empty crontab" do
    assert Plan.crontab_listing({"0 * * * * x\n", 0}) == {:ok, "0 * * * * x\n"}
    assert Plan.crontab_listing({"no crontab for me\n", 1}) == {:ok, ""}
    assert Plan.crontab_listing({"no crontab for me", 1}) == {:ok, ""}
    assert Plan.crontab_listing({"crontab: permission denied\n", 1}) == {:error, :unreadable}
    assert Plan.crontab_listing({:error, :timeout}) == {:error, :unreadable}

    for unreadable <- [
          {"0 * * * * x\nno crontab for me\n", 1},
          {"no crontab for me\ncrontab: error\n", 1},
          {"no crontab for \n", 1},
          {"no crontab for me\n", 2},
          {"No crontab for me\n", 1}
        ] do
      assert Plan.crontab_listing(unreadable) == {:error, :unreadable}
    end
  end

  @tag timeout: 15_000
  test "the runner collects output and status, and bounds both time and bytes" do
    assert {"hi\n", 0} = Command.run("/bin/sh", ["-c", "echo hi"])
    assert {"oops\n", 3} = Command.run("/bin/sh", ["-c", "echo oops >&2; exit 3"])

    assert {:error, :timeout} =
             Command.run("/bin/sh", ["-c", "exec /bin/sleep 60"], timeout_ms: 200)

    assert {"1234", 0} = Command.run("/bin/sh", ["-c", "printf 1234"], limit: 4)
    assert {:error, :too_much_output} = Command.run("/bin/sh", ["-c", "printf 12345"], limit: 4)

    assert {out, 0} = Command.run("/bin/sh", ["-c", "head -c 65536 /dev/zero"])
    assert byte_size(out) == 65_536

    assert {:error, :too_much_output} =
             Command.run("/bin/sh", ["-c", "head -c 65537 /dev/zero"])

    assert {:error, :not_found} = Command.run("/nonexistent/tool", [])
    assert {:error, :not_found} = Command.run("sh", ["-c", "echo hi"])
    assert {:error, :not_found} = Command.run("/bin", [])

    plain = Path.join(dir!(), "not-executable")
    File.write!(plain, "#!/bin/sh\necho hi\n")
    File.chmod!(plain, 0o600)
    assert {:error, :failed} = Command.run(plain, [])
  end

  test "invalid options are refused before anything starts" do
    file = Path.join(dir!(), "started")
    script = "echo yes > #{file}"

    for opts <- [
          [timeout_ms: :infinity],
          [timeout_ms: 0],
          [timeout_ms: 1.5],
          [timeout_ms: 4_294_967_296],
          [limit: :all],
          [limit: 0],
          [limit: 65_537]
        ] do
      assert {:error, :failed} = Command.run("/bin/sh", ["-c", script], opts)
    end

    refute File.exists?(file)

    assert {"", 0} =
             Command.run("/bin/sh", ["-c", script], timeout_ms: 4_294_967_295, limit: 65_536)

    assert File.exists?(file)
  end

  defp dir! do
    # Random, not VM-local (task 1's ruling F10): a folder a killed run left
    # behind must not collide with the next run's.
    {:ok, _} = Application.ensure_all_started(:crypto)
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    dir = Path.join("/tmp", "p89r-#{:os.getpid()}-#{suffix}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  # `echo $! > file` creates the file empty first, then writes "<pid>\n".
  defp complete_pid?(pid_file) do
    case File.read(pid_file) do
      {:ok, text} -> text =~ ~r/\A[1-9][0-9]*\n\z/
      {:error, _reason} -> false
    end
  end

  defp pid!(pid_file) do
    {pid, ""} = pid_file |> File.read!() |> String.trim() |> Integer.parse()
    assert pid > 1
    pid
  end

  # `kill -0` also succeeds for a zombie nobody has reaped yet, so the state
  # letter decides (the same check as r1019_session_end_reap_test.exs).
  defp running?(os_pid) do
    case System.cmd("/bin/ps", ["-o", "stat=", "-p", Integer.to_string(os_pid)],
           stderr_to_stdout: true
         ) do
      {out, 0} -> not String.starts_with?(String.trim(out), "Z")
      _gone -> false
    end
  end

  # A process other than the test monitors `caller`: the runner's guardian.
  defp watched?(caller) do
    case Process.info(caller, :monitored_by) do
      {:monitored_by, by} -> Enum.any?(by, &(is_pid(&1) and &1 != self()))
      nil -> false
    end
  end

  defp eventually(fun, n \\ 100) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> receive(after: (50 -> eventually(fun, n - 1)))
    end
  end

  @tag timeout: 15_000
  test "an output cap kills the command's descendants too" do
    file = Path.join(dir!(), "child.pid")
    script = "/bin/sleep 60 & echo $! > #{file}; printf 12345; wait"

    assert {:error, :too_much_output} =
             Command.run("/bin/sh", ["-c", script], limit: 4, timeout_ms: 5_000)

    assert complete_pid?(file)
    assert eventually(fn -> not running?(pid!(file)) end)
  end

  @tag timeout: 15_000
  test "a timeout kills the command's descendants too" do
    file = Path.join(dir!(), "child.pid")
    script = "/bin/sleep 60 & echo $! > #{file}; wait"
    assert {:error, :timeout} = Command.run("/bin/sh", ["-c", script], timeout_ms: 2_000)
    assert complete_pid?(file)
    assert eventually(fn -> not running?(pid!(file)) end)
  end

  test "a caller that ends takes the command tree with it" do
    file = Path.join(dir!(), "child.pid")
    script = "/bin/sleep 60 & echo $! > #{file}; wait"

    caller =
      start_supervised!(
        {Task, fn -> Command.run("/bin/sh", ["-c", script], timeout_ms: 60_000) end}
      )

    ref = Process.monitor(caller)
    assert eventually(fn -> complete_pid?(file) end)
    assert running?(pid!(file))
    # residuals r2: the runner opens the port before it spawns the guardian
    # that watches the caller (T13-F1, a parked defect of the synced runner,
    # command.ex's moduledoc), so a written pid file does not mean the caller
    # is watched (under the full CLI set at seed 12345 the tree twice ran on
    # after the kill). This test's case is a watched caller, so it waits for
    # the guardian's monitor (the test's own is the other one).
    assert eventually(fn -> watched?(caller) end)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}, 5_000
    assert eventually(fn -> not running?(pid!(file)) end)
  end
end
