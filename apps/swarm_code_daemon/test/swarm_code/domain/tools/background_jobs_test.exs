defmodule SwarmCode.Domain.Tools.BackgroundJobsTest do
  @moduledoc """
  What a command leaves running is listed and can be stopped, whether or not it
  still writes to the command's output, and a process is only signalled while it
  is the one that was listed.
  """
  use ExUnit.Case, async: false

  alias SwarmCode.Domain.{Fixtures, OSProcess, Tools}
  alias SwarmCode.Domain.Tools.{BackgroundProcs, RunCommand}

  # Runs until the file `go` is there.
  @until_go "while [ ! -e go ]; do sleep 0.1; done"

  setup do
    dir = Fixtures.tmp_dir()
    run_id = "run-jobs-" <> Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)
    conv = "conv-jobs-" <> Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)

    # The shell of whoever runs the tests can refuse `set -m`.
    shell = System.get_env("SWARM_CODE_SHELL")
    System.put_env("SWARM_CODE_SHELL", "/bin/sh")

    # Every process a test starts writes its number into a file `*.pid`.
    on_exit(fn ->
      if shell,
        do: System.put_env("SWARM_CODE_SHELL", shell),
        else: System.delete_env("SWARM_CODE_SHELL")

      BackgroundProcs.kill_all(run_id)
      for file <- Path.wildcard(Path.join(dir, "*.pid")), do: OSProcess.kill_tree(read_pid(file))
    end)

    ctx = %{
      project_root: dir,
      run_id: run_id,
      conversation_id: conv,
      settings: %{command_timeout_ms: 30_000}
    }

    {:ok, dir: dir, run_id: run_id, conv: conv, ctx: ctx}
  end

  defp run!(args, ctx) do
    args = if is_binary(args), do: %{"command" => args}, else: args
    assert {:ok, out} = Tools.run("run_command", args, ctx, fn _, _ -> :ok end)
    out
  end

  defp read_pid(file) do
    case Integer.parse(File.read!(file)) do
      {pid, _rest} -> pid
      :error -> nil
    end
  end

  defp pid!(dir, name) do
    file = Path.join(dir, name)
    Fixtures.eventually(fn -> File.exists?(file) and read_pid(file) end)
  end

  defp go!(dir), do: touch!(dir, "go")
  defp touch!(dir, name), do: File.write!(Path.join(dir, name), "")
  defp listed(run_id), do: run_id |> BackgroundProcs.list() |> Enum.map(& &1.os_pid)
  defp gone?(os_pid), do: Fixtures.eventually(fn -> not OSProcess.alive?(os_pid) end, 5_000)

  # What watches the process goes away without a word.
  defp kill_janitor!(run_id, pid) do
    [{_key, _command, _at, {janitor, _start}, nil, _conv}] =
      :ets.lookup(BackgroundProcs, {run_id, pid})

    ref = Process.monitor(janitor)
    Process.exit(janitor, :kill)
    assert_receive {:DOWN, ^ref, :process, ^janitor, _reason}
  end

  defp yielded!(command, ctx) do
    out = run!(%{"command" => command, "yield_ms" => 1_000}, ctx)
    [shell] = Regex.run(~r/background process (\d+)/, out, capture: :all_but_first)
    String.to_integer(shell)
  end

  # Puts a `ps` and a `kill` before the real ones, for this VM. Both write down how they were
  # called. A file in the test's folder changes what `ps` does:
  #
  #   * `others` names a number that another process has by now, which started a year later and
  #     leads a group of its own;
  #   * with `leader` a later process has the number in `shell.pid` and leads the group;
  #   * with `hang` it never answers;
  #   * with `fail` it has no list of all processes, once, and with `slow` it answers late, once;
  #   * with `late` it answers once, after the process in `wrapper.pid` was let go and is over;
  #   * with `last` it looks once after the process in `job.pid` was let go and is over;
  #   * with `stall` it lets the command go, once, and does not answer;
  #   * with `broken` it fails when it is asked for single processes, once.
  #
  # `kill` makes `after_term` the file `others` once it has sent a TERM.
  defp tools(%{dir: dir}) do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    [ps, kill] = Enum.map(~w(ps kill), &System.find_executable/1)

    write_tool!(bin, "ps", """
    echo "$*" >> "#{dir}/ps.calls"
    if [ -e "#{dir}/hang" ]; then echo $$ > "#{dir}/hung.pid"; exec sleep 47; fi
    if [ "$1" = -A ] && rm "#{dir}/fail" 2>/dev/null; then exit 1; fi
    if [ "$1" = -o ] && rm "#{dir}/broken" 2>/dev/null; then echo "ps: no list"; exit 1; fi
    if rm "#{dir}/slow" 2>/dev/null; then sleep 1.3; fi

    if rm "#{dir}/stall" 2>/dev/null; then : > "#{dir}/go"; exec sleep 47; fi

    if rm "#{dir}/last" 2>/dev/null; then
      : > "#{dir}/go"
      while kill -0 "$(cat "#{dir}/job.pid")" 2>/dev/null; do sleep 0.02; done
    fi

    if [ -e "#{dir}/leader" ]; then
      "#{ps}" "$@"
      n=$(cat "#{dir}/shell.pid")
      echo "$n 1 $n S Sat Dec 26 08:44:37 2099"
      exit
    fi

    if rm "#{dir}/late" 2>/dev/null; then
      out=$("#{ps}" "$@")
      : > "#{dir}/go"
      while kill -0 "$(cat "#{dir}/wrapper.pid")" 2>/dev/null; do sleep 0.02; done
      printf '%s\\n' "$out"
      exit
    fi

    [ -e "#{dir}/others" ] || exec "#{ps}" "$@"
    "#{ps}" "$@" | awk -v others=" $(cat "#{dir}/others") " \\
      'NF > 4 && index(others, " " $1 " ") { $3 = $1; $NF += 1 } { print }'
    """)

    write_tool!(bin, "kill", """
    echo "$*" >> "#{dir}/kill.calls"
    "#{kill}" "$@"
    status=$?
    [ "$1" = -TERM ] && mv "#{dir}/after_term" "#{dir}/others" 2>/dev/null
    exit $status
    """)

    forget_calls(dir)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)
  end

  defp write_tool!(bin, name, script) do
    File.write!(Path.join(bin, name), "#!/bin/sh\n" <> script)
    File.chmod!(Path.join(bin, name), 0o755)
    # The first start of a new program takes the system longer.
    System.cmd(Path.join(bin, name), ["-l"], stderr_to_stdout: true)
  end

  defp calls(dir, name \\ "ps"),
    do: dir |> Path.join(name <> ".calls") |> File.read!() |> String.split("\n", trim: true)

  defp forget_calls(dir),
    do: for(name <- ~w(ps kill), do: File.write!(Path.join(dir, name <> ".calls"), ""))

  # A look at everything listed has just ended: the next one is 2 s away.
  defp await_look!(dir) do
    before = length(calls(dir))
    assert Fixtures.eventually(fn -> length(calls(dir)) > before end, 10_000)
    assert Fixtures.eventually(fn -> :sys.get_state(BackgroundProcs).look == :armed end, 10_000)
  end

  describe "a job whose output goes to a file" do
    test "is named in the answer, listed, and stopped with its run", c do
      out = run!("echo started; sleep 47 > dev.log 2>&1 & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")

      assert out =~ "exit code 0\nstarted\n"
      assert out =~ "left a background process running (pid #{pid})"
      assert out =~ "stop: #{pid} kills it"
      assert OSProcess.alive?(pid)

      run_id = c.run_id
      assert [%{os_pid: ^pid, command: command}] = BackgroundProcs.list(run_id)
      assert command =~ "sleep 47"
      assert [{^run_id, [%{os_pid: ^pid}]}] = BackgroundProcs.list_conversation(c.conv)
      assert pid in Enum.map(BackgroundProcs.list_all(), & &1.os_pid)

      assert BackgroundProcs.kill_all(run_id) == 1
      assert gone?(pid)
      assert listed(run_id) == []
    end

    test "is stopped by its number from the next turn of the conversation", c do
      run!("sleep 47 > dev.log 2>&1 & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")

      out = run!(%{"stop" => pid}, %{c.ctx | run_id: "the-next-turn"})
      assert out =~ "stopped background process #{pid}"
      assert gone?(pid)
      assert listed(c.run_id) == []
    end

    test "is polled: no output to hand over while it runs, no exit code once it is over", c do
      run!("sh -c '#{@until_go}' > dev.log 2>&1 & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")

      out = run!(%{"poll" => pid, "yield_ms" => 1_000}, c.ctx)
      assert out =~ "exit code pending\n"
      assert out =~ "what this process prints does not come to ncode"
      assert out =~ "stop: #{pid} kills it"

      go!(c.dir)
      out = run!(%{"poll" => pid, "yield_ms" => 20_000}, c.ctx)
      assert out =~ "exit code unknown\n"
      assert out =~ "has finished and is now forgotten"
      assert listed(c.run_id) == []

      assert {:error, message} =
               Tools.run("run_command", %{"poll" => pid}, c.ctx, fn _, _ -> :ok end)

      assert message =~ "no background process #{pid}"
    end

    test "leaves the list by itself when it ends", c do
      run!("sh -c '#{@until_go}' > dev.log 2>&1 & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")
      assert listed(c.run_id) == [pid]

      go!(c.dir)
      assert Fixtures.eventually(fn -> listed(c.run_id) == [] end, 10_000)
    end
  end

  describe "what else a command can leave" do
    test "a job the shell no longer lists", c do
      command = "nohup sleep 47 > dev.log 2>&1 & echo $! > job.pid; disown 2>/dev/null || true"
      out = run!(command, c.ctx)
      pid = pid!(c.dir, "job.pid")
      assert out =~ "(pid #{pid})"
      assert listed(c.run_id) == [pid]
    end

    test "a job a subshell started", c do
      out = run!("(sleep 47 > dev.log 2>&1 & echo $! > job.pid)", c.ctx)
      pid = pid!(c.dir, "job.pid")
      assert out =~ "(pid #{pid})"
      assert listed(c.run_id) == [pid]
    end

    test "the end of a pipeline whose first program is over", c do
      server = "sh -c 'echo $$ > job.pid; exec sleep 47'"
      out = run!("true | #{server} > dev.log 2>&1 & sleep 1", c.ctx)
      pid = pid!(c.dir, "job.pid")
      assert out =~ "(pid #{pid})"
      assert listed(c.run_id) == [pid]
    end

    test "a wrapper and its server are one entry; the server stays listed without it", c do
      File.write!(Path.join(c.dir, "wrapper.sh"), """
      sleep 47 &
      echo $! > server.pid
      #{@until_go}
      """)

      run!("sh wrapper.sh > dev.log 2>&1 & echo $! > wrapper.pid; sleep 0.5", c.ctx)
      wrapper = pid!(c.dir, "wrapper.pid")
      server = pid!(c.dir, "server.pid")
      assert listed(c.run_id) == [wrapper]

      go!(c.dir)
      assert Fixtures.eventually(fn -> listed(c.run_id) == [server] end, 10_000)
      assert OSProcess.alive?(server)

      assert BackgroundProcs.kill_all(c.run_id) == 1
      assert gone?(server)
    end

    test "nothing, when the job was over before the command", c do
      assert run!("sleep 0.1 > dev.log 2>&1 & wait; echo built", c.ctx) == "exit code 0\nbuilt\n"
      assert listed(c.run_id) == []
    end
  end

  describe "jobs that share the command's output" do
    test "end one by one", c do
      out =
        run!(
          "sh -c '#{@until_go}' & echo $! > helper.pid; sleep 47 & echo $! > watcher.pid",
          c.ctx
        )

      helper = pid!(c.dir, "helper.pid")
      watcher = pid!(c.dir, "watcher.pid")
      assert out =~ "left it running"
      assert Enum.sort(listed(c.run_id)) == Enum.sort([helper, watcher])

      go!(c.dir)
      assert Fixtures.eventually(fn -> listed(c.run_id) == [watcher] end, 10_000)

      assert run!(%{"poll" => helper}, c.ctx) =~ "exit code unknown\n"
      assert run!(%{"poll" => watcher, "yield_ms" => 1_000}, c.ctx) =~ "exit code pending\n"

      assert run!(%{"stop" => watcher}, c.ctx) =~ "stopped background process #{watcher}"
      assert gone?(watcher)
      assert listed(c.run_id) == []
    end

    test "stay listed when they close it and go on", c do
      File.write!(Path.join(c.dir, "server.sh"), """
      echo up
      #{@until_go}
      exec sleep 47 > /dev/null 2>&1
      """)

      run!("sh server.sh & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")

      [{_key, _command, _at, {janitor, _start}, nil, _conv}] =
        :ets.lookup(BackgroundProcs, {c.run_id, pid})

      assert port?(janitor)

      go!(c.dir)
      assert Fixtures.eventually(fn -> not port?(janitor) end, 10_000)

      out = run!(%{"poll" => pid, "yield_ms" => 1_000}, c.ctx)
      assert out =~ "exit code pending\n"
      assert out =~ "what this process prints does not come to ncode"
      assert listed(c.run_id) == [pid]

      assert BackgroundProcs.kill_all(c.run_id) == 1
      assert gone?(pid)
    end
  end

  test "a yielded command that ends leaves its job listed", c do
    command = "sleep 47 > dev.log 2>&1 & echo $! > job.pid; sleep 2; exit 7"
    out = run!(%{"command" => command, "yield_ms" => 1_000}, c.ctx)
    [shell] = Regex.run(~r/background process (\d+)/, out, capture: :all_but_first)
    shell = String.to_integer(shell)
    pid = pid!(c.dir, "job.pid")
    assert Fixtures.eventually(fn -> listed(c.run_id) == [pid] end, 10_000)

    out = run!(%{"poll" => shell}, c.ctx)
    assert out =~ "exit code 7\n"
    assert out =~ "left pid #{pid} running"

    assert run!(%{"stop" => shell}, c.ctx) =~ "stopped background process #{shell}"
    assert gone?(pid)
    assert listed(c.run_id) == []
  end

  test "a yielded command is stopped with what a subshell of it started", c do
    command = "(sleep 47 > dev.log 2>&1 & echo $! > job.pid); sleep 47"
    out = run!(%{"command" => command, "yield_ms" => 1_000}, c.ctx)
    [shell] = Regex.run(~r/background process (\d+)/, out, capture: :all_but_first)
    pid = pid!(c.dir, "job.pid")

    assert run!(%{"stop" => String.to_integer(shell)}, c.ctx) =~ "stopped background process"
    assert gone?(pid)
    assert listed(c.run_id) == []
  end

  test "a command that timed out names what is still running", c do
    command = "(sleep 47 > dev.log 2>&1 & echo $! > job.pid); sleep 47"
    ctx = %{c.ctx | settings: %{command_timeout_ms: 1_000}}

    assert {:error, message} =
             Tools.run("run_command", %{"command" => command}, ctx, fn _, _ -> :ok end)

    pid = pid!(c.dir, "job.pid")
    assert message =~ "command timed out after 1000 ms"
    assert message =~ "left a background process running (pid #{pid})"
    assert listed(c.run_id) == [pid]
  end

  describe "the shell" do
    # Without the files a login shell reads.
    defp with_shell(ctx, shell, fun) do
      System.put_env("SWARM_CODE_SHELL", shell)
      fun.(put_in(ctx.settings[:shell_login], false))
    end

    for name <- ~w(sh bash zsh dash ksh) do
      test "#{name} says what it left running, also under set -eu", c do
        if shell = System.find_executable(unquote(name)) do
          with_shell(c.ctx, shell, fn ctx ->
            assert run!("set -eu; echo hi", ctx) == "exit code 0\nhi\n"
            assert run!("set -eu; exit 3", ctx) == "exit code 3\n"

            out = run!("set -eu; sleep 47 > dev.log 2>&1 & echo $! > job.pid", ctx)
            pid = pid!(c.dir, "job.pid")
            assert out =~ "exit code 0\n"
            assert out =~ "(pid #{pid})"
            assert listed(c.run_id) == [pid]
          end)
        end
      end
    end

    test "with job control, where a job has a group of its own", c do
      out = run!("set -m; sleep 47 > dev.log 2>&1 & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")
      assert out =~ "(pid #{pid})"
      assert listed(c.run_id) == [pid]
    end

    test "in the sandbox", c do
      if SwarmCode.Domain.Tools.Sandbox.available?() do
        File.mkdir_p!(Path.join(c.dir, ".swarm_code"))
        config = Path.join(c.dir, ".swarm_code/config.json")
        File.write!(config, ~s({"sandbox": "workspace-write"}))
        assert SwarmCode.Domain.Tools.Sandbox.mode(c.ctx) == :workspace_write

        out = run!("sleep 47 > dev.log 2>&1 & echo $! > job.pid", c.ctx)
        pid = pid!(c.dir, "job.pid")
        assert out =~ "(pid #{pid})"
        assert BackgroundProcs.kill_all(c.run_id) == 1
        assert gone?(pid)
      end
    end
  end

  describe "a process number that is used again" do
    # The listed process started an hour before the one that has its number now.
    setup c do
      port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["47"]])
      {:os_pid, pid} = Port.info(port, :os_pid)
      on_exit(fn -> OSProcess.kill_tree(pid) end)
      {:ok, all} = OSProcess.processes()
      %{^pid => process} = OSProcess.group_roots(all, [pid])

      {:ok, [^pid]} =
        BackgroundProcs.adopt(nil, %{
          run_id: c.run_id,
          conversation_id: c.conv,
          command: "npm run dev",
          left: fn -> %{pid => %{process | start: process.start - 3_600}} end
        })

      {:ok, pid: pid}
    end

    test "is not signalled, and the answer says so", c do
      assert run!(%{"stop" => c.pid}, c.ctx) =~
               "background process #{c.pid} was not found running; nothing was stopped"

      assert OSProcess.alive?(c.pid)
      assert listed(c.run_id) == []
    end

    test "is not signalled when the run or the application stops", c do
      assert :ok = BackgroundProcs.kill_async(c.run_id, c.pid)
      assert :ok = BackgroundProcs.await_reapers(5_000)
      assert OSProcess.alive?(c.pid)
    end

    test "leaves the list", c do
      assert Fixtures.eventually(fn -> listed(c.run_id) == [] end, 10_000)
      assert {:ok, %{status: :unknown}} = BackgroundProcs.poll(c.run_id, c.pid)
      assert OSProcess.alive?(c.pid)
    end
  end

  describe "a number that another process has by now" do
    setup :tools

    test "as that of a command's shell: its children are not the command's", c do
      command = "echo $$ > shell.pid; sleep 47 > dev.log 2>&1 & echo $! > child.pid; sleep 47"
      shell = yielded!(command, c.ctx)
      child = pid!(c.dir, "child.pid")
      # The first thing that is done for a listed shell is to write down when it started.
      assert {:ok, %{status: nil}} = BackgroundProcs.poll(c.run_id, shell)

      File.write!(Path.join(c.dir, "others"), "#{shell}")

      assert run!(%{"stop" => shell}, c.ctx) =~
               "background process #{shell} was not found running; nothing was stopped"

      assert calls(c.dir, "kill") == []
      assert OSProcess.alive([shell, child]) == [shell, child]
      assert listed(c.run_id) == []
    end

    test "as that of a shell that is over: its group is not the command's", c do
      touch!(c.dir, "leader")
      command = "echo $$ > shell.pid; (sleep 47 > dev.log 2>&1 & echo $! > child.pid)"
      assert run!(command, c.ctx) == "exit code 0\n"
      assert listed(c.run_id) == []
      assert OSProcess.alive?(pid!(c.dir, "child.pid"))
    end

    test "as that of a shell that is over while something holds its output", c do
      touch!(c.dir, "leader")
      out = run!("echo $$ > shell.pid; (sleep 47 & echo $! > child.pid)", c.ctx)
      assert out =~ "left a background process running (pid unknown)"
      assert listed(c.run_id) == []
      assert OSProcess.alive?(pid!(c.dir, "child.pid"))
    end

    test "as that of the shell or of a job: only the older process is the command's", c do
      rc_file = Path.join(c.dir, "rc")
      File.write!(RunCommand.jobs_file(rc_file), "70\nshell 50 last 70\n")
      now = System.os_time(:second)
      process = &%{ppid: 1, pgid: &1, start: 9, at: now + &2}

      left = fn processes, opts ->
        opts = [processes: processes] ++ opts
        assert {:ok, left} = RunCommand.left_running("x &", rc_file, 50, opts)
        Map.keys(left)
      end

      # The shell on its way out, with a child; then its status is known.
      group = %{50 => process.(50, -60), 51 => process.(50, -60)}
      assert left.(group, start: 9) == [51]
      assert left.(group, start: 9, exited?: true) == []

      # Without its start, the shell is the one that ran when the jobs were written down.
      assert left.(group, held?: true) == [51]
      assert left.(%{50 => process.(50, 60), 51 => process.(50, 60)}, held?: true) == []

      assert left.(%{70 => process.(70, -60)}, exited?: true) == [70]
      assert left.(%{70 => process.(70, 60)}, exited?: true) == []
    end

    test "since the TERM: it gets no KILL", c do
      job = ~s(sh -c 'trap "" TERM; echo $$ > job.pid; exec sleep 47')
      run!(job <> " > dev.log 2>&1 &", c.ctx)
      pid = pid!(c.dir, "job.pid")
      File.write!(Path.join(c.dir, "after_term"), "#{pid}")

      assert run!(%{"stop" => pid}, c.ctx) =~ "stopped background process #{pid}"
      assert calls(c.dir, "kill") == ["-TERM #{pid}"]
      assert OSProcess.alive?(pid)
      assert listed(c.run_id) == []
    end
  end

  test "what a later process with the number of a job has left is not the job's", c do
    # It led a group of its own and is over by now; the job was seen in the group of its shell.
    File.write!(Path.join(c.dir, "later.sh"), """
    echo $$ > later
    sleep 47 > /dev/null 2>&1 &
    echo $! > server.pid
    """)

    options = [:exit_status, cd: c.dir, args: ["later.sh"]]
    port = Port.open({:spawn_executable, "/bin/sh"}, options)
    assert_receive {^port, {:exit_status, 0}}, 5_000
    later = pid!(c.dir, "later")
    server = pid!(c.dir, "server.pid")
    assert {:ok, %{^server => %{pgid: ^later}}} = OSProcess.processes([server])

    job = %{ppid: 1, pgid: -1, start: -3_600, at: 0, tree: []}

    {:ok, [^later]} =
      BackgroundProcs.adopt(nil, %{
        run_id: c.run_id,
        conversation_id: c.conv,
        command: "npm run dev",
        left: fn -> %{later => job} end
      })

    assert {:ok, %{status: :unknown}} = BackgroundProcs.poll(c.run_id, later)
    assert listed(c.run_id) == []
    assert OSProcess.alive?(server)
  end

  test "one that ignores the TERM is killed, with what it started", c do
    job = ~s(sh -c 'trap "" TERM; sleep 47 & echo $! > child.pid; echo $$ > job.pid; wait')
    run!(job <> " > dev.log 2>&1 &", c.ctx)
    pid = pid!(c.dir, "job.pid")
    child = pid!(c.dir, "child.pid")

    assert run!(%{"stop" => pid}, c.ctx) =~ "stopped background process #{pid}"
    assert OSProcess.alive([pid, child]) == []
    assert listed(c.run_id) == []
  end

  describe "what a process prints last" do
    setup :tools

    test "is in the answer that says that it is over", c do
      run!("sh -c '#{@until_go}; echo LAST' & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")
      await_look!(c.dir)

      touch!(c.dir, "last")
      assert {:ok, read} = BackgroundProcs.poll(c.run_id, pid)
      assert %{output: "LAST\n", status: :unknown, dropped: 0} = read
      assert listed(c.run_id) == []
    end
  end

  describe "a job that nothing watches any more" do
    setup :tools

    test "stays listed while it runs, and is stopped with what it started", c do
      job = ~s(sh -c 'sleep 47 & echo $! > child.pid; echo $$ > job.pid; wait')
      run!(job <> " > dev.log 2>&1 &", c.ctx)
      pid = pid!(c.dir, "job.pid")
      child = pid!(c.dir, "child.pid")

      kill_janitor!(c.run_id, pid)
      await_look!(c.dir)
      await_look!(c.dir)
      assert listed(c.run_id) == [pid]
      assert run!(%{"poll" => pid, "yield_ms" => 1_000}, c.ctx) =~ "exit code pending\n"

      assert run!(%{"stop" => pid}, c.ctx) =~ "stopped background process #{pid}"
      assert gone?(pid) and gone?(child)
      assert listed(c.run_id) == []
    end

    test "is stopped with its run, also when it is a command that goes on", c do
      shell = yielded!("sleep 47 & echo $! > child.pid; wait", c.ctx)
      # The first thing that is done for a listed shell is to write down when it started.
      assert {:ok, %{status: nil}} = BackgroundProcs.poll(c.run_id, shell)

      kill_janitor!(c.run_id, shell)
      assert BackgroundProcs.kill_all(c.run_id) == 1
      assert gone?(shell) and gone?(pid!(c.dir, "child.pid"))
      assert listed(c.run_id) == []
    end

    test "is stopped with what a subshell of it started", c do
      shell = yielded!("(sleep 47 > dev.log 2>&1 & echo $! > child.pid); sleep 47", c.ctx)
      assert {:ok, %{status: nil}} = BackgroundProcs.poll(c.run_id, shell)

      kill_janitor!(c.run_id, shell)
      assert BackgroundProcs.stop(c.run_id, shell) == :ok
      assert gone?(shell) and gone?(pid!(c.dir, "child.pid"))
      assert listed(c.run_id) == []
    end

    test "is stopped with what starts when it gets the TERM", c do
      File.write!(Path.join(c.dir, "wrapper.sh"), """
      trap 'sleep 47 & echo $! > child.pid; exit' TERM
      echo $$ > wrapper.pid
      while :; do sleep 0.1; done
      """)

      shell = yielded!("(sh wrapper.sh > dev.log 2>&1 &); sleep 47", c.ctx)
      wrapper = pid!(c.dir, "wrapper.pid")
      assert {:ok, %{status: nil}} = BackgroundProcs.poll(c.run_id, shell)

      kill_janitor!(c.run_id, shell)
      assert BackgroundProcs.stop(c.run_id, shell) == :ok
      assert OSProcess.alive([shell, wrapper, pid!(c.dir, "child.pid")]) == []
      assert listed(c.run_id) == []
    end

    test "stays listed and is stopped also when only the shell has named it", c do
      touch!(c.dir, "fail")
      run!("sleep 47 > dev.log 2>&1 & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")
      kill_janitor!(c.run_id, pid)
      await_look!(c.dir)
      await_look!(c.dir)
      assert listed(c.run_id) == [pid]

      assert BackgroundProcs.stop(c.run_id, pid) == :ok
      assert gone?(pid)
    end

    test "is not stopped when another process has the number that the shell has named", c do
      touch!(c.dir, "fail")
      run!("sleep 47 > dev.log 2>&1 & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")
      kill_janitor!(c.run_id, pid)

      File.write!(Path.join(c.dir, "others"), "#{pid}")
      assert BackgroundProcs.stop(c.run_id, pid) in [{:error, :none}, {:error, :unknown}]
      assert calls(c.dir, "kill") == []
      assert OSProcess.alive?(pid)
    end

    test "leaves the list when it ends", c do
      run!("sh -c '#{@until_go}' > dev.log 2>&1 & echo $! > job.pid", c.ctx)
      kill_janitor!(c.run_id, pid!(c.dir, "job.pid"))
      go!(c.dir)
      assert Fixtures.eventually(fn -> listed(c.run_id) == [] end, 10_000)
    end

    test "is not stopped once another process has its number", c do
      run!("sleep 47 > dev.log 2>&1 & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")
      kill_janitor!(c.run_id, pid)

      File.write!(Path.join(c.dir, "others"), "#{pid}")
      assert BackgroundProcs.stop(c.run_id, pid) in [{:error, :none}, {:error, :unknown}]
      assert calls(c.dir, "kill") == []
      assert OSProcess.alive?(pid)
      assert listed(c.run_id) == []
    end

    test "stays listed when `ps` does not answer a stop", c do
      Application.put_env(:swarm_code_daemon, :ps_timeout_ms, 1_000)
      on_exit(fn -> Application.delete_env(:swarm_code_daemon, :ps_timeout_ms) end)
      run!("sleep 47 > dev.log 2>&1 & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")
      kill_janitor!(c.run_id, pid)

      touch!(c.dir, "hang")
      assert BackgroundProcs.stop(c.run_id, pid) == {:error, :unchecked}
      assert listed(c.run_id) == [pid]
      File.rm!(Path.join(c.dir, "hang"))
      assert BackgroundProcs.stop(c.run_id, pid) == :ok
      assert gone?(pid)
    end
  end

  describe "a wrapper that is over before the next look" do
    setup :tools

    # Two jobs of one command; only the second has started a server. Both are over.
    defp two_wrappers!(c) do
      File.write!(Path.join(c.dir, "server.sh"), """
      sleep 47 &
      echo $! > server.pid
      #{@until_go}
      """)

      run!(
        "sh -c '#{@until_go}' > a.log 2>&1 & echo $! > a.pid; " <>
          "sh server.sh > b.log 2>&1 & echo $! > b.pid",
        c.ctx
      )

      [a, b, server] = Enum.map(~w(a.pid b.pid server.pid), &pid!(c.dir, &1))
      assert Enum.sort(listed(c.run_id)) == Enum.sort([a, b])

      await_look!(c.dir)
      go!(c.dir)
      assert gone?(a) and gone?(b)
      {a, b, server}
    end

    test "is not stopped with the server of another job", c do
      {a, _b, server} = two_wrappers!(c)

      assert run!(%{"stop" => a}, c.ctx) =~
               "background process #{a} was not found running; nothing was stopped"

      assert OSProcess.alive?(server)
      assert Fixtures.eventually(fn -> listed(c.run_id) == [server] end, 10_000)
    end

    test "is stopped with its own server", c do
      {_a, b, server} = two_wrappers!(c)

      assert run!(%{"stop" => b}, c.ctx) =~ "stopped background process #{b}"
      assert gone?(server)
      assert Fixtures.eventually(fn -> listed(c.run_id) == [] end, 10_000)
    end

    test "leaves nothing behind when the whole run stops", c do
      {_a, _b, server} = two_wrappers!(c)

      assert BackgroundProcs.kill_all_async(c.run_id) == 2
      assert BackgroundProcs.await_reapers(10_000) == :ok
      assert gone?(server)
      assert listed(c.run_id) == []
    end

    test "or while it is stopped, is stopped with its server", c do
      File.write!(Path.join(c.dir, "wrapper.sh"), """
      sleep 47 &
      echo $! > server.pid
      #{@until_go}
      """)

      run!("sh wrapper.sh > dev.log 2>&1 & echo $! > wrapper.pid", c.ctx)
      wrapper = pid!(c.dir, "wrapper.pid")
      server = pid!(c.dir, "server.pid")

      File.write!(Path.join(c.dir, "late"), "")
      assert run!(%{"stop" => wrapper}, c.ctx) =~ "stopped background process #{wrapper}"
      refute OSProcess.alive?(wrapper)
      assert gone?(server)
      assert listed(c.run_id) == []
    end
  end

  describe "a `ps` that does not answer" do
    setup :tools

    setup c do
      Application.put_env(:swarm_code_daemon, :ps_timeout_ms, 1_000)
      on_exit(fn -> Application.delete_env(:swarm_code_daemon, :ps_timeout_ms) end)
      {:ok, hang: Path.join(c.dir, "hang")}
    end

    test "is asked again: what ends still leaves the list", c do
      run!("sh -c '#{@until_go}' > dev.log 2>&1 & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")

      File.write!(c.hang, "")
      assert Fixtures.eventually(fn -> File.exists?(Path.join(c.dir, "hung.pid")) end, 10_000)
      go!(c.dir)
      File.rm!(c.hang)
      assert Fixtures.eventually(fn -> listed(c.run_id) == [] end, 10_000)
      refute OSProcess.alive?(pid)
    end

    test "when a command is over does not lose a job that the shell has named", c do
      for {to, file} <- [{"> dev.log 2>&1", "quiet.pid"}, {"", "job.pid"}] do
        touch!(c.dir, "fail")
        out = run!("sleep 47 #{to} & echo $! > #{file}", c.ctx)
        pid = pid!(c.dir, file)
        refute File.exists?(Path.join(c.dir, "fail"))
        assert out =~ "left a background process running (pid #{pid})"
        assert listed(c.run_id) == [pid]

        assert run!(%{"stop" => pid}, c.ctx) =~ "stopped background process #{pid}"
        assert gone?(pid)
        assert listed(c.run_id) == []
      end
    end

    # With `set -m` a job has a group of its own.
    for {control, words} <- [{"", ""}, {"set -m; ", ", with job control"}] do
      test "then: a job that is over by the next look is listed as what it left" <> words, c do
        File.write!(Path.join(c.dir, "wrapper.sh"), """
        sleep 47 &
        echo $! > server.pid
        #{@until_go}
        """)

        touch!(c.dir, "fail")
        command = "sh wrapper.sh > dev.log 2>&1 & echo $! > wrapper.pid; sleep 0.5"
        run!(unquote(control) <> command, c.ctx)
        wrapper = pid!(c.dir, "wrapper.pid")
        server = pid!(c.dir, "server.pid")
        assert listed(c.run_id) == [wrapper]

        go!(c.dir)
        assert Fixtures.eventually(fn -> listed(c.run_id) == [server] end, 10_000)
      end
    end

    test "then: another process that has the number of the job by now is not signalled", c do
      touch!(c.dir, "fail")
      run!("sleep 47 > dev.log 2>&1 & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")
      assert listed(c.run_id) == [pid]
      File.write!(Path.join(c.dir, "others"), "#{pid}")

      assert run!(%{"stop" => pid}, c.ctx) =~
               "background process #{pid} was not found running; nothing was stopped"

      assert calls(c.dir, "kill") == []
      assert OSProcess.alive?(pid)
      assert listed(c.run_id) == []
    end

    test "in time does not move the time limit of a command", c do
      touch!(c.dir, "slow")
      ctx = %{c.ctx | settings: %{command_timeout_ms: 1_250}}
      args = %{"command" => "sleep 1.8; echo DONE"}

      assert {:error, message} = Tools.run("run_command", args, ctx, fn _, _ -> :ok end)
      assert message =~ "command timed out after 1250 ms"
      refute File.exists?(Path.join(c.dir, "slow"))
    end

    test "in time does not hide that the command has ended in time", c do
      Application.put_env(:swarm_code_daemon, :ps_timeout_ms, 10_000)
      ctx = %{c.ctx | settings: %{command_timeout_ms: 2_000}}

      # The second one leaves no status file.
      for command <- ["#{@until_go}; echo DONE", "exec sh -c '#{@until_go}; echo DONE'"] do
        File.rm(Path.join(c.dir, "go"))
        touch!(c.dir, "stall")
        assert run!(command, ctx) == "exit code 0\nDONE\n"
        refute File.exists?(Path.join(c.dir, "stall"))
      end
    end

    test "at all does not say that a command is over", c do
      touch!(c.dir, "broken")
      command = "while [ -e broken ]; do sleep 0.02; done; sleep 0.5; echo DONE"
      assert run!(command, c.ctx) == "exit code 0\nDONE\n"
      refute File.exists?(Path.join(c.dir, "broken"))
    end

    test "leaves a process listed that was to be stopped, and it can be stopped later", c do
      run!("sleep 47 > dev.log 2>&1 & echo $! > job.pid", c.ctx)
      pid = pid!(c.dir, "job.pid")
      before = BackgroundProcs.list(c.run_id)
      assert [%{os_pid: ^pid}] = before

      File.write!(c.hang, "")

      assert {:error, message} =
               Tools.run("run_command", %{"stop" => pid}, c.ctx, fn _, _ -> :ok end)

      assert message =~ "could not make sure that background process #{pid} is stopped"
      assert message =~ "it stays listed"
      assert BackgroundProcs.list(c.run_id) == before
      refute Enum.any?(calls(c.dir, "kill"), &(&1 =~ "#{pid}"))

      File.rm!(c.hang)
      assert run!(%{"stop" => pid}, c.ctx) =~ "stopped background process #{pid}"
      assert gone?(pid)
      assert listed(c.run_id) == []
    end
  end

  describe "the process list" do
    setup :tools

    # How often the list may have been asked for in the time that `fun` takes: once every 2 s.
    defp assert_one_a_look(dir, fun) do
      await_look!(dir)
      forget_calls(dir)
      {us, _} = :timer.tc(fun)
      assert length(calls(dir)) <= div(us, 2_000_000) + 1
    end

    test "is not asked for by a command without background jobs", c do
      assert run!("echo hi && echo ho 2>&1", c.ctx) == "exit code 0\nhi\nho\n"
      assert run!("set -u; (echo in a subshell) | cat; exit 3", c.ctx) =~ "exit code 3\n"
      assert calls(c.dir) == []
    end

    test "is asked for once for all listed processes, and not while none is listed", c do
      run!("for i in 1 2 3; do sleep 47 > dev.log 2>&1 & echo $! > $i.pid; done", c.ctx)
      assert length(listed(c.run_id)) == 3
      # The one that found them.
      assert length(calls(c.dir)) == 1

      assert_one_a_look(c.dir, fn ->
        assert Fixtures.eventually(fn -> length(calls(c.dir)) >= 2 end, 10_000)
      end)

      assert length(listed(c.run_id)) == 3
      assert BackgroundProcs.kill_all(c.run_id) == 3
      after_kill = length(calls(c.dir))
      # Longer than the time between two looks.
      Process.sleep(2_500)
      assert length(calls(c.dir)) == after_kill
    end

    test "is asked for once when several commands' jobs end together", c do
      for i <- 1..3,
          do: run!("sh -c '#{@until_go}' > #{i}.log 2>&1 & echo $! > #{i}.pid", c.ctx)

      assert length(listed(c.run_id)) == 3

      assert_one_a_look(c.dir, fn ->
        go!(c.dir)
        assert Fixtures.eventually(fn -> listed(c.run_id) == [] end, 10_000)
      end)
    end
  end

  defp port?(pid) do
    {:links, links} = Process.info(pid, :links)
    Enum.any?(links, &is_port/1)
  end
end
