defmodule SwarmCode.Domain.OSProcessKillTreeTest do
  @moduledoc """
  ncode p4: `OSProcess.kill_tree/1` walks one `ps` snapshot, signals it, and
  re-walks only what survived the TERM. A process forked after the snapshot to
  a parent the TERM then killed is a descendant of no survivor: it was
  orphaned and ran on. A 10-deep chain still being built at a 5 ms timeout
  left its last nine levels running that way, and under CPU load the window
  between the snapshot and the TERM is seconds.

  The fake `ps` below makes that window deterministic: it takes the snapshot,
  then holds it until the command has forked.
  """
  # The fake `ps` goes first on PATH, which the whole VM shares.
  use ExUnit.Case, async: false

  alias SwarmCode.Domain.Fixtures
  alias SwarmCode.Domain.OSProcess

  setup do
    dir = Fixtures.tmp_dir()
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    old_path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> old_path)
    on_exit(fn -> System.put_env("PATH", old_path) end)
    {:ok, dir: dir, bin: bin}
  end

  # The first `ps -Ao …` (kill_tree's snapshot) is taken, then held until the
  # command says it has forked; every other call is the real `ps`.
  defp fake_ps!(bin, dir) do
    path = Path.join(bin, "ps")

    File.write!(path, """
    #!/bin/sh
    if [ "$1" = "-Ao" ] && rm "#{dir}/hold" 2>/dev/null; then
      out=$(/bin/ps "$@")
      : > "#{dir}/snapped"
      i=0
      until [ -e "#{dir}/forked" ] || [ $i -ge 500 ]; do sleep 0.02; i=$((i+1)); done
      printf '%s\\n' "$out"
      exit 0
    fi
    exec /bin/ps "$@"
    """)

    File.chmod!(path, 0o755)
    File.write!(Path.join(dir, "hold"), "")
  end

  test "a child forked between the snapshot and the TERM is killed too", %{dir: dir, bin: bin} do
    fake_ps!(bin, dir)
    marker = Path.join(dir, "marker")
    gate = Path.join(dir, "gate")
    child_pid = Path.join(dir, "child.pid")

    # The shell forks its gated child only once the snapshot is taken, then
    # blocks on its stdin until the TERM kills it and orphans the child.
    script =
      "until [ -e #{dir}/snapped ]; do sleep 0.02; done; " <>
        "sh -c 'until [ -e #{gate} ]; do sleep 0.1; done; touch #{marker}' & " <>
        "echo $! > #{child_pid}; : > #{dir}/forked; read x"

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: ["-c", script]])

    {:os_pid, os_pid} = Port.info(port, :os_pid)

    assert OSProcess.kill_tree(os_pid) == :ok

    # The gate opens after the kill: a survivor touches the marker and exits
    # (or is still alive below), a killed child cannot.
    File.write!(gate, "")
    child = child_pid |> File.read!() |> String.trim() |> String.to_integer()
    assert Fixtures.eventually(fn -> OSProcess.alive([child]) == [] end, 2_000)
    refute File.exists?(marker)
  end

  # ncode p4 review: a group member the walk does not reach — its parent had
  # exited before the kill — is left as it was, and so is what it forks while
  # the kill runs. The sweep took each such child for one born to the kill: a
  # looping job lost one to each of the 16 rounds.
  test "a job whose parent had exited keeps what it forks during the kill",
       %{dir: dir, bin: bin} do
    fake_ps!(bin, dir)
    log = Path.join(dir, "status.log")
    job_pid = Path.join(dir, "job.pid")

    # The job outlives the subshell that started it: its parent is launchd, its
    # group the port shell's. Each round it waits on two children and logs how
    # they ended (137 for a KILL). Two rounds after the snapshot it lets the
    # held `ps` go, so the children alive at the sweep were forked after it.
    loop =
      "echo $$ > #{job_pid}; n=0; while :; do sleep 0.1 & a=$!; sleep 0.1 & b=$!; " <>
        "wait $a; echo $? >> #{log}; wait $b; echo $? >> #{log}; " <>
        "[ -e #{dir}/snapped ] && n=$((n+1)); [ $n -ge 2 ] && : > #{dir}/forked; done"

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        args: ["-c", "( sh -c '#{loop}' & ); read x"]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    assert Fixtures.eventually(fn -> File.read!(job_pid) =~ ~r/^\d+\n$/ end)
    job = job_pid |> File.read!() |> String.trim() |> String.to_integer()
    on_exit(fn -> OSProcess.kill_tree(job) end)
    assert Fixtures.eventually(fn -> ppid(job) == "1" end)

    assert OSProcess.kill_tree(os_pid) == :ok
    assert OSProcess.alive?(job)

    # Two more rounds: every child alive during the sweep has ended and been logged.
    logged = length(statuses(log))
    assert Fixtures.eventually(fn -> length(statuses(log)) >= logged + 4 end, 10_000)

    # Nothing signalled them: the walk does not reach them, so a TERM is no better.
    assert Enum.uniq(statuses(log)) == ["0"]
  end

  # ncode p4 final review: each sweep round is a `ps` and a `kill`, which take
  # seconds under load, and the callers that stop an LSP, MCP server or hook
  # wait for the whole sweep. A group that showed a new member in every
  # snapshot held them for all 16 rounds. The fake `ps` here takes 0.3 s and
  # lists one new (made-up) member per snapshot; the fake `kill` only records,
  # so no pid is signalled.
  test "the sweep starts no round past its deadline", %{dir: dir, bin: bin} do
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: ["-c", "read x"]])

    {:os_pid, root} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("/bin/kill", ["-KILL", Integer.to_string(root)]) end)
    counter = Path.join(dir, "counter")
    kills = Path.join(dir, "kill.log")

    write_exe!(bin, "ps", """
    #!/bin/sh
    [ "$1" = "-Ao" ] || exit 1
    /bin/sleep 0.3
    n=$(( $(cat #{counter} 2>/dev/null || echo 0) + 1 ))
    echo $n > #{counter}
    echo '#{root} 1 #{root}'
    if [ $n -gt 1 ]; then echo "$((2000000 + n)) 1 #{root}"; fi
    exit 0
    """)

    write_exe!(bin, "kill", "#!/bin/sh\nprintf '%s\\n' \"$*\" >> #{kills}\n")

    assert OSProcess.kill_tree(root) == :ok

    rounds =
      kills
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.count(&String.starts_with?(&1, "-KILL"))

    # The first round always runs; at 0.3 s a round, the 2 s deadline stops
    # the sweep well before the cap.
    assert rounds >= 1
    assert rounds < 16
  end

  test "a `ps` that never answers is given up and ended", %{dir: dir, bin: bin} do
    Application.put_env(:swarm_code_daemon, :ps_timeout_ms, 1_000)
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :ps_timeout_ms) end)
    hung = Path.join(dir, "hung.pid")
    write_exe!(bin, "ps", "#!/bin/sh\n[ $1 = new ] || { echo $$ > #{hung}; exec sleep 20; }\n")
    # The first start of a new program takes the system longer.
    assert {"", 0} = System.cmd(Path.join(bin, "ps"), ["new"])

    {us, answer} = :timer.tc(fn -> OSProcess.processes() end)
    assert answer == :error
    # Ending it asks no second `ps`, which would hang as well.
    assert us < 5_000_000

    File.rm!(Path.join(bin, "ps"))
    pid = hung |> File.read!() |> String.trim() |> String.to_integer()
    assert Fixtures.eventually(fn -> not OSProcess.alive?(pid) end)
  end

  test "a number that no process can have does not hide the others" do
    own = String.to_integer(System.pid())
    assert OSProcess.alive([99_999_999, own, 99_999_998]) == [own]
    refute OSProcess.alive?(99_999_999)
  end

  test "a `ps` that never answers does not hold a kill, nor say that a process is over",
       %{bin: bin} do
    Application.put_env(:swarm_code_daemon, :ps_timeout_ms, 300)
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :ps_timeout_ms) end)
    script = "trap '' TERM; echo ready; while :; do sleep 0.1; done"

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: ["-c", script]])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("/bin/kill", ["-KILL", "#{os_pid}"], stderr_to_stdout: true) end)
    assert_receive {^port, {:data, "ready\n"}}, 5_000

    write_exe!(bin, "ps", "#!/bin/sh\n[ $1 = new ] || exec sleep 10\n")
    # The first start of a new program takes the system longer.
    assert {"", 0} = System.cmd(Path.join(bin, "ps"), ["new"])

    {us, _} =
      :timer.tc(fn ->
        assert OSProcess.alive?(os_pid)
        assert OSProcess.kill_tree(os_pid) == :ok
      end)

    assert us < 9_000_000
    assert_receive {^port, {:exit_status, 137}}, 5_000
  end

  defp write_exe!(bin, name, body) do
    path = Path.join(bin, name)
    File.write!(path, body)
    File.chmod!(path, 0o755)
  end

  defp statuses(log) do
    case File.read(log) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, _reason} -> []
    end
  end

  defp ppid(pid) do
    {out, _status} = System.cmd("/bin/ps", ["-o", "ppid=", "-p", Integer.to_string(pid)])
    String.trim(out)
  end
end
