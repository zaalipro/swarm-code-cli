defmodule SwarmCode.Domain.Tools.Polish63YieldTest do
  @moduledoc """
  spec 67 T25 (G25): a foreground command that is still running when the yield
  passes goes to the background instead of pinning the op to the timeout and
  then being killed, and the model can read the rest of its output with
  `poll:` and end it with `stop:`.
  """
  use ExUnit.Case, async: false

  alias SwarmCode.Domain.Fixtures
  alias SwarmCode.Domain.Tools
  alias SwarmCode.Domain.Tools.BackgroundProcs

  setup do
    dir = Fixtures.tmp_dir()
    run_id = "run-" <> Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)
    on_exit(fn -> BackgroundProcs.kill_all(run_id) end)
    {:ok, dir: dir, run_id: run_id, p: fn _, _ -> :ok end}
  end

  defp pid_from(out) do
    assert [pid] = Regex.run(~r/background process (\d+)/, out, capture: :all_but_first)
    String.to_integer(pid)
  end

  test "a foreground sleep 30 yields at 1 s and stays alive", %{
    dir: dir,
    run_id: run_id,
    p: p
  } do
    ctx = %{project_root: dir, run_id: run_id, settings: %{command_timeout_ms: 30_000}}
    started = System.monotonic_time(:millisecond)

    assert {:ok, out} =
             Tools.run(
               "run_command",
               %{"command" => "echo starting; sleep 30", "yield_ms" => 1_000},
               ctx,
               p
             )

    elapsed = System.monotonic_time(:millisecond) - started

    assert out =~ "exit code pending"
    assert out =~ "starting"
    assert out =~ "still running as background process"
    assert out =~ "poll:"
    assert out =~ "stop:"
    assert elapsed < 3_000, "took #{elapsed} ms — the yield did not fire"

    os_pid = pid_from(out)
    assert SwarmCode.Domain.OSProcess.alive?(os_pid)

    # It is in the registry, so the pane and Stop can both reach it.
    assert [entry] = BackgroundProcs.list(run_id)
    assert entry.os_pid == os_pid
    assert entry.command =~ "sleep 30"

    # And it is still alive a second later: the yield does not kill it.
    Process.sleep(1_000)
    assert SwarmCode.Domain.OSProcess.alive?(os_pid)
  end

  test "poll returns the output printed after the yield", %{dir: dir, run_id: run_id, p: p} do
    ctx = %{project_root: dir, run_id: run_id, settings: %{command_timeout_ms: 30_000}}

    assert {:ok, out} =
             Tools.run(
               "run_command",
               %{
                 "command" => "echo first; sleep 2; echo second; sleep 1; echo third",
                 "yield_ms" => 1_000
               },
               ctx,
               p
             )

    assert out =~ "exit code pending"
    assert out =~ "first"
    refute out =~ "second"
    refute out =~ "third"
    os_pid = pid_from(out)

    # Everything printed after the yield arrives through the polls, and the last
    # one carries the exit code the yield could not know.
    collected = poll_until_done(ctx, p, os_pid)

    assert collected =~ "second"
    assert collected =~ "third"
    assert collected =~ "exit code 0"
    refute collected =~ "first"
  end

  defp poll_until_done(ctx, p, os_pid, acc \\ "", tries \\ 80) do
    case Tools.run("run_command", %{"poll" => os_pid, "yield_ms" => 1_000}, ctx, p) do
      {:ok, text} ->
        acc = acc <> text

        cond do
          text =~ "has finished" -> acc
          tries <= 0 -> acc
          true -> Process.sleep(100) && poll_until_done(ctx, p, os_pid, acc, tries - 1)
        end

      {:error, reason} ->
        acc <> reason
    end
  end

  test "poll hands over what a still-running command prints, chunk by chunk", %{
    dir: dir,
    run_id: run_id,
    p: p
  } do
    ctx = %{project_root: dir, run_id: run_id, settings: %{command_timeout_ms: 30_000}}

    assert {:ok, out} =
             Tools.run(
               "run_command",
               %{
                 "command" => "echo before; sleep 2; echo after-the-yield; sleep 20",
                 "yield_ms" => 1_000
               },
               ctx,
               p
             )

    assert out =~ "before"
    refute out =~ "after-the-yield"
    os_pid = pid_from(out)

    assert Fixtures.eventually(fn ->
             case Tools.run("run_command", %{"poll" => os_pid, "yield_ms" => 1_000}, ctx, p) do
               {:ok, text} -> text =~ "after-the-yield" and text =~ "exit code pending"
               _other -> false
             end
           end)

    # A poll drains the ring: the same line is not handed over twice.
    assert {:ok, again} =
             Tools.run("run_command", %{"poll" => os_pid, "yield_ms" => 1_000}, ctx, p)

    refute again =~ "after-the-yield"
    assert again =~ "no new output"
  end

  test "one poll waits for the command to end and brings its exit code", %{
    dir: dir,
    run_id: run_id,
    p: p
  } do
    ctx = %{project_root: dir, run_id: run_id, settings: %{command_timeout_ms: 30_000}}
    command = "echo building; sleep 3; echo built; exit 3"

    assert {:ok, out} =
             Tools.run("run_command", %{"command" => command, "yield_ms" => 1_000}, ctx, p)

    os_pid = pid_from(out)
    started = System.monotonic_time(:millisecond)

    assert {:ok, polled} =
             Tools.run("run_command", %{"poll" => os_pid, "yield_ms" => 20_000}, ctx, p)

    assert polled =~ "exit code 3\nbuilt\n"
    assert System.monotonic_time(:millisecond) - started < 10_000
  end

  test "a poll of a command that goes on ends after yield_ms, or the command timeout", %{
    dir: dir,
    run_id: run_id,
    p: p
  } do
    ctx = %{project_root: dir, run_id: run_id, settings: %{command_timeout_ms: 30_000}}

    assert {:ok, out} =
             Tools.run("run_command", %{"command" => "sleep 60", "yield_ms" => 1_000}, ctx, p)

    os_pid = pid_from(out)

    poll = fn yield_ms, timeout ->
      ctx = %{ctx | settings: %{command_timeout_ms: timeout}}
      started = System.monotonic_time(:millisecond)

      assert {:ok, "exit code pending\n" <> _} =
               Tools.run("run_command", %{"poll" => os_pid, "yield_ms" => yield_ms}, ctx, p)

      System.monotonic_time(:millisecond) - started
    end

    assert poll.(1_000, 30_000) in 1_000..5_000
    assert poll.(600_000, 1_500) in 1_500..5_500
    assert SwarmCode.Domain.OSProcess.alive?(os_pid)
  end

  test "the model is told that a poll waits" do
    alias SwarmCode.Domain.Tools.RunCommand

    assert RunCommand.description() =~ "waits up to yield_ms for it to end"
    properties = RunCommand.parameters()["properties"]
    assert properties["poll"]["description"] =~ "Waits up to yield_ms for it to end"
    assert properties["yield_ms"]["description"] =~ "With poll"
  end

  test "a poll that hands over less than there is keeps the beginning and the end", %{
    dir: dir,
    run_id: run_id,
    p: p
  } do
    ctx = %{project_root: dir, run_id: run_id, settings: %{command_timeout_ms: 30_000}}
    text = Enum.map_join(1..6_000, &(String.pad_leading("#{&1}", 9, "0") <> "\n"))
    File.write!(Path.join(dir, "log.txt"), text)

    assert {:ok, out} =
             Tools.run(
               "run_command",
               %{"command" => "sleep 1.2; cat log.txt", "yield_ms" => 1_000},
               ctx,
               p
             )

    os_pid = pid_from(out)
    assert Fixtures.eventually(fn -> BackgroundProcs.list(run_id) == [] end)

    assert {:ok, "exit code 0\n" <> polled} =
             Tools.run("run_command", %{"poll" => os_pid, "max_output_chars" => 20_000}, ctx, p)

    assert [head, tail] =
             String.split(polled, "\n…[40000 bytes omitted from the middle (4000 lines)]\n")

    assert head == binary_part(text, 0, 10_000)
    assert String.starts_with?(tail, binary_part(text, 50_000, 10_000) <> "\n[ncode:")
  end

  test "stop kills it and a later poll reports it gone", %{dir: dir, run_id: run_id, p: p} do
    ctx = %{project_root: dir, run_id: run_id, settings: %{command_timeout_ms: 30_000}}

    assert {:ok, out} =
             Tools.run("run_command", %{"command" => "sleep 30", "yield_ms" => 1_000}, ctx, p)

    os_pid = pid_from(out)
    assert SwarmCode.Domain.OSProcess.alive?(os_pid)

    assert {:ok, stopped} = Tools.run("run_command", %{"stop" => os_pid}, ctx, p)
    assert stopped =~ "stopped background process #{os_pid}"

    assert Fixtures.eventually(fn -> not SwarmCode.Domain.OSProcess.alive?(os_pid) end)
    assert BackgroundProcs.list(run_id) == []

    assert {:error, message} = Tools.run("run_command", %{"poll" => os_pid}, ctx, p)
    assert message =~ "no background process #{os_pid}"
  end

  test "a command that finishes inside the yield is unaffected", %{
    dir: dir,
    run_id: run_id,
    p: p
  } do
    ctx = %{project_root: dir, run_id: run_id, settings: %{command_timeout_ms: 5_000}}

    assert {:ok, out} =
             Tools.run("run_command", %{"command" => "echo hi", "yield_ms" => 1_000}, ctx, p)

    assert out =~ "exit code 0"
    assert out =~ "hi"
    assert BackgroundProcs.list(run_id) == []
  end

  test "a poll of a pid this run never started is an error, not a crash", %{
    dir: dir,
    run_id: run_id,
    p: p
  } do
    ctx = %{project_root: dir, run_id: run_id, settings: %{}}

    assert {:error, message} = Tools.run("run_command", %{"poll" => 999_999}, ctx, p)
    assert message =~ "no background process 999999"

    assert {:error, message} = Tools.run("run_command", %{"stop" => 999_999}, ctx, p)
    assert message =~ "no background process 999999"
  end

  test "a call with neither a command nor a pid says so", %{dir: dir, p: p} do
    assert {:error, message} =
             Tools.run("run_command", %{}, %{project_root: dir, settings: %{}}, p)

    assert message =~ "needs a command"
  end

  test "a pure poll is a read, everything else is an execute" do
    alias SwarmCode.Domain.Tools.RunCommand

    assert RunCommand.permission(%{"poll" => 123}) == :read
    assert RunCommand.permission(%{"stop" => 123}) == :execute
    assert RunCommand.permission(%{"command" => "ls"}) == :execute
    assert RunCommand.title(%{"poll" => 123}) == "poll background process 123"
    assert RunCommand.title(%{"stop" => 123}) == "stop background process 123"
  end

  # ncode p4: a yield due after the command timeout never fires — the timeout
  # comes first. Two ways around it ran the command on in the background.
  describe "a timeout that comes before the yield (ncode p4)" do
    # A loop starved past both instants (CPU load) tested the yield first. The
    # progress callback stands in for the stall: it holds the loop on the first
    # line until the command writes its flag 1.5 s in, past the 200 ms timeout
    # and the 1 s yield.
    test "still kills a command whose loop was held past both", %{dir: dir, run_id: run_id} do
      flag = Path.join(dir, "late.flag")
      ctx = %{project_root: dir, run_id: run_id, settings: %{command_timeout_ms: 200}}

      p = fn _pct, detail ->
        if detail == "x", do: Fixtures.eventually(fn -> File.exists?(flag) end, 10_000)
        :ok
      end

      command = "echo x; sleep 1.5; touch #{flag}; sleep 30"

      assert {:error, message} =
               Tools.run("run_command", %{"command" => command, "yield_ms" => 1_000}, ctx, p)

      assert message =~ "command timed out after 200 ms"
      assert BackgroundProcs.list(run_id) == []
    end

    # Output that never lets the mailbox empty kept the timer path from running
    # at all: `yes` ran 30 s and was yielded.
    test "still kills a command that floods its output", %{dir: dir, run_id: run_id, p: p} do
      ctx = %{project_root: dir, run_id: run_id, settings: %{command_timeout_ms: 1_000}}
      started = System.monotonic_time(:millisecond)

      assert {:error, message} =
               Tools.run("run_command", %{"command" => "yes", "yield_ms" => 20_000}, ctx, p)

      assert message =~ "command timed out after 1000 ms"
      assert BackgroundProcs.list(run_id) == []
      assert System.monotonic_time(:millisecond) - started < 20_000
    end
  end
end
