defmodule SwarmCode.Daemon.Service.ShellEscapeTest do
  @moduledoc """
  cli020 C15 (competitors-9): `!cmd` runs in the project, one at a time per
  conversation, and becomes a shell message the next turn reads.
  """
  use ExUnit.Case, async: false
  import SwarmCode.Test.C020Backend
  alias SwarmCode.Daemon.Service.ShellEscape
  alias SwarmCode.Domain.{Conversations, Engine, OSProcess}

  setup_all do
    setup_world("shell")
  end

  setup c do
    {:ok, conv} = Conversations.create(c.project.id)
    %{conversation: conv, backend: start_backend(c, conv)}
  end

  defp run(c, text),
    do: command(c.backend, id("shell"), scope(c.conversation), :shell_run, %{"command" => text})

  defp stop(c), do: command(c.backend, id("stop"), scope(c.conversation), :shell_stop, %{})

  defp shell_messages(c),
    do:
      c.conversation.id
      |> Conversations.list_messages()
      |> Enum.filter(&String.starts_with?(&1.content, "$ "))

  defp shells(c), do: workspace(c.backend, scope(c.conversation))["shells"]

  defp stopped!(c) do
    assert {:ok, %{"value" => %{"status" => "accepted"}}} = stop(c)
    assert eventually(fn -> shell_messages(c) != [] end)
    assert [%{content: content}] = shell_messages(c)
    assert eventually(fn -> match?([%{"state" => "stopped"}], shells(c)) end)
    content
  end

  # A file a command writes its pids to, one a line; what still runs of them is
  # ended with the test.
  defp pid_file(c) do
    path = Path.join(c.path, "shell-#{System.unique_integer([:positive])}.pid")

    on_exit(fn ->
      with {:ok, text} <- File.read(path) do
        for pid <- text |> String.split() |> Enum.map(&String.to_integer/1),
            do: OSProcess.kill_tree(pid)
      end
    end)

    path
  end

  defp pids!(path, count) do
    read = fn ->
      case File.read(path) do
        {:ok, text} -> text |> String.split() |> Enum.map(&String.to_integer/1)
        _ -> []
      end
    end

    assert eventually(fn -> length(read.()) == count end)
    read.()
  end

  # Prints a line, writes its pid to `file` and does not end when it is asked to.
  defp stubborn(file),
    do: ~s[sh -c 'trap "" TERM; echo up; echo $$ > "$0"; exec sleep 30' #{file}]

  test "echo hi becomes a shell message and a shell item", c do
    assert {:ok, %{"value" => %{"status" => "accepted"}}} = run(c, "echo hi")
    assert eventually(fn -> shell_messages(c) != [] end)

    assert [%{content: "$ echo hi\nhi\n[exit 0]", run_id: nil, role: "shell"}] =
             shell_messages(c)

    assert eventually(fn -> match?([%{"state" => "done"}], shells(c)) end)
    [item] = shells(c)
    assert {item["command"], item["output"], item["exit_code"]} == {"echo hi", "hi", 0}
    assert {:ok, decoded} = SwarmCodeCLI.UI.DataSource.DTO.ShellItem.decode(item)
    assert SwarmCodeCLI.UI.DataSource.DTO.ShellItem.exit(decoded) == 0
  end

  test "a second command is refused while one runs; stop ends it and kills it", c do
    marker = Path.join(c.path, "shell-#{System.unique_integer([:positive])}.pid")
    assert {:ok, _} = run(c, "echo $$ > #{marker}; exec sleep 30")
    assert eventually(fn -> File.exists?(marker) and File.read!(marker) != "" end)
    pid = marker |> File.read!() |> String.trim() |> String.to_integer()
    assert OSProcess.alive?(pid)

    assert eventually(fn -> match?([%{"state" => "running"}], shells(c)) end)

    assert {:ok, %{"value" => %{"status" => "rejected", "reason" => %{"code" => "busy"} = r}}} =
             run(c, "echo again")

    assert r["text"] == "A shell command is still running · Esc stops it."

    assert "$ echo $$ > " <> rest = stopped!(c)
    assert String.ends_with?(rest, "exec sleep 30\n[exit stopped by the user]")
    refute OSProcess.alive?(pid)
  end

  test "a stopped command keeps what it printed, and nothing of it runs on", c do
    file = pid_file(c)
    command = "echo one; echo two; sleep 30 & echo $$ $! > #{file}; wait"
    assert {:ok, _} = run(c, command)
    pids = pids!(file, 2)
    assert OSProcess.alive(pids) == pids

    # Some shells add a line of their own about what was ended.
    content = stopped!(c)
    assert String.starts_with?(content, "$ #{command}\none\ntwo\n")
    assert String.ends_with?(content, "\n[exit stopped by the user]")
    assert OSProcess.alive(pids) == []
    assert [%{"output" => "one\ntwo" <> _, "exit_code" => nil}] = shells(c)
  end

  test "what a command prints while it ends is kept, and it is still a stopped one", c do
    file = pid_file(c)
    loop = "while :; do sleep 0.05; done"
    assert {:ok, _} = run(c, "trap 'echo bye; exit 0' TERM; echo $$ > #{file}; #{loop}")
    pids!(file, 1)
    assert String.ends_with?(stopped!(c), "\nbye\n[exit stopped by the user]")
  end

  # The shell ends at once; the program it waited for is killed half a second later.
  test "a command that ignores the request to end is killed", c do
    file = pid_file(c)
    command = stubborn(file) <> "; echo never"
    assert {:ok, _} = run(c, command)
    [pid] = pids!(file, 1)
    assert stopped!(c) == "$ #{command}\nup\n[exit stopped by the user]"
    refute OSProcess.alive?(pid)
  end

  test "the session goes on while a command is being stopped; stopping twice stops once", c do
    file = pid_file(c)
    command = "echo up; echo $$ > #{file}; exec sleep 30"
    assert {:ok, _} = run(c, command)
    [pid] = pids!(file, 1)
    %{task: %Task{pid: task}} = :sys.get_state(c.backend).shell

    # However long it takes to end.
    :erlang.suspend_process(task)
    for _ <- 1..2, do: assert({:ok, %{"value" => %{"status" => "accepted"}}} = stop(c))
    assert [%{"state" => "running"}] = shells(c)
    assert OSProcess.alive?(pid)
    :erlang.resume_process(task)

    assert eventually(fn -> shell_messages(c) != [] end)
    assert [%{content: content}] = shell_messages(c)
    assert content == "$ #{command}\nup\n[exit stopped by the user]"
    assert {:ok, %{"value" => %{"status" => "rejected"}}} = stop(c)
    assert {:ok, %{"value" => %{"status" => "accepted"}}} = run(c, "echo next")
    assert eventually(fn -> length(shell_messages(c)) == 2 end)
  end

  # The shell has ended, but its output is not read to the end yet.
  test "a command that had ended by itself keeps its own exit code", c do
    file = pid_file(c)
    assert {:ok, _} = run(c, "echo $$ > #{file}; sleep 30 & echo $! >> #{file}; echo hi; exit 3")
    [shell, background] = pids!(file, 2)
    assert eventually(fn -> not OSProcess.alive?(shell) end)
    stop(c)

    assert eventually(fn -> shell_messages(c) != [] end)
    assert [%{content: content}] = shell_messages(c)
    assert content =~ ~r/exit 3\nhi\n/
    assert content =~ "left a background process running (pid #{background})"
    assert String.ends_with?(content, "\n[exit 3]")
    assert OSProcess.alive?(background)
  end

  test "a process the command had let go of is left alone, and the message says so", c do
    file = pid_file(c)
    command = "(sleep 30 & echo $! > #{file}); echo hi; sleep 30"
    assert {:ok, _} = run(c, command)
    [pid] = pids!(file, 1)

    assert "$ " <> _ = content = stopped!(c)
    assert content =~ "\nhi\n"
    assert content =~ "left a background process running"
    assert OSProcess.alive?(pid)
  end

  test "a long output that is not text is kept within its bound", c do
    file = pid_file(c)
    long = ~S(head -c 400000 /dev/zero | tr '\0' 'a'; printf '\377\nlast\n')
    assert {:ok, _} = run(c, long <> "; echo $$ > #{file}; sleep 30")
    pids!(file, 1)

    content = stopped!(c)
    assert String.valid?(content)
    assert byte_size(content) < 165_000
    assert content =~ "bytes omitted from the middle"
    assert String.ends_with?(content, "\nlast\n[exit stopped by the user]")
  end

  test "a command that never stops printing is stopped with both ends of its output", c do
    file = pid_file(c)
    assert {:ok, _} = run(c, "echo first; echo $$ > #{file}; exec yes")
    [pid] = pids!(file, 1)
    content = stopped!(c)
    assert content =~ "exec yes\nfirst\ny\n"
    assert String.ends_with?(content, "y\n[exit stopped by the user]")
    assert byte_size(content) < 165_000
    refute OSProcess.alive?(pid)
  end

  test "a command stopped before its shell runs has printed nothing", c do
    file = pid_file(c)
    command = "echo $$ > #{file}; exec sleep 30"
    assert {:ok, _} = run(c, command)
    assert stopped!(c) == "$ #{command}\n[exit stopped by the user]"
    with {:ok, text} when text != "" <- File.read(file), do: refute(alive_line?(text))
  end

  defp alive_line?(text), do: text |> String.trim() |> String.to_integer() |> OSProcess.alive?()

  test "what a stopped command printed stays with its conversation after a switch", c do
    {:ok, other} = Conversations.create(c.project.id)
    file = pid_file(c)
    assert {:ok, _} = run(c, stubborn(file))
    pids!(file, 1)
    assert {:ok, %{"value" => %{"status" => "accepted"}}} = stop(c)

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             command(c.backend, id("open"), scope(c.conversation), :conversation_open, %{
               "conversation_id" => other.id
             })

    assert eventually(fn -> shell_messages(c) != [] end)
    assert [%{content: content}] = shell_messages(c)
    assert String.ends_with?(content, "\nup\n[exit stopped by the user]")
    assert shell_messages(%{conversation: other}) == []
  end

  # Does not end when it is asked to, and leaves a program that holds its output open:
  # the output is there only a second or two after the stop is answered.
  defp slow_to_stop!(c) do
    file = pid_file(c)
    left = "(sleep 30 & echo $! > #{file})"
    stubborn = ~s[sh -c 'trap "" TERM; echo up; echo $$ >> "$0"; exec sleep 30' #{file}]
    assert {:ok, _} = run(c, left <> "; " <> stubborn)
    pids!(file, 2)
    assert {:ok, %{"value" => %{"status" => "accepted"}}} = stop(c)
  end

  test "a command sent right after the stop starts once the stopped one has ended", c do
    slow_to_stop!(c)
    assert {:ok, %{"value" => %{"status" => "accepted"}}} = run(c, "echo next")
    assert eventually(fn -> length(shell_messages(c)) == 2 end)
    assert [%{content: stopped}, %{content: next}] = shell_messages(c)
    assert next == "$ echo next\nnext\n[exit 0]"
    assert stopped =~ "\nup\n"
    assert String.ends_with?(stopped, "[exit stopped by the user]")
  end

  test "so does one sent in another conversation, and each output stays in its own", c do
    {:ok, other} = Conversations.create(c.project.id)
    slow_to_stop!(c)

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             command(c.backend, id("open"), scope(c.conversation), :conversation_open, %{
               "conversation_id" => other.id
             })

    there = %{c | conversation: other}
    assert {:ok, %{"value" => %{"status" => "accepted"}}} = run(there, "echo next")
    assert eventually(fn -> shell_messages(there) != [] end)
    assert [%{content: "$ echo next\nnext\n[exit 0]"}] = shell_messages(there)
    assert [%{content: stopped}] = shell_messages(c)
    assert stopped =~ "\nup\n"
    assert String.ends_with?(stopped, "[exit stopped by the user]")
  end

  defp with_model(c) do
    provider!(c, c.conversation, fn _ -> {:text, "ok"} end)
    on_exit(fn -> Engine.stop_all(c.conversation.id) end)
  end

  defp say!(c, text) do
    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             send_text(c.backend, scope(c.conversation), text)
  end

  defp answered?(c),
    do:
      Engine.running_runs(c.conversation.id) == [] and
        match?(%{role: "assistant", content: "ok"}, List.last(messages(c)))

  defp messages(c), do: Conversations.list_messages(c.conversation.id)

  test "a message sent right after the stop comes after the command and its output", c do
    with_model(c)
    slow_to_stop!(c)
    say!(c, "why did it hang?")
    assert eventually(fn -> answered?(c) end)

    assert [%{role: "shell", content: shell}, %{role: "user"}, %{role: "assistant"}] = messages(c)
    assert shell =~ "\nup\n"
    assert String.ends_with?(shell, "[exit stopped by the user]")
  end

  test "a queued message that starts right after the stop comes after the command too", c do
    with_model(c)
    slow_to_stop!(c)
    {:ok, _} = Conversations.requeue_head(c.conversation.id, "why did it hang?")

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             command(c.backend, id("resume"), scope(c.conversation), :queue_resume, %{})

    assert eventually(fn -> answered?(c) end)
    assert ["shell", "user", "assistant"] = Enum.map(messages(c), & &1.role)
  end

  test "a rewind right after the stop takes the command away with its turn", c do
    with_model(c)
    say!(c, "first")
    assert eventually(fn -> answered?(c) end)
    [%{id: first} | _] = messages(c)
    slow_to_stop!(c)

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             command(c.backend, id("rewind"), scope(c.conversation), :rewind_apply, %{
               "message_id" => first,
               "scope" => "conversation"
             })

    assert eventually(fn -> shell_messages(c) != [] end)
    assert Enum.filter(messages(c), &is_nil(&1.superseded_at)) == []
    assert shells(c) == []
  end

  test "a command that printed a NUL byte keeps its row", c do
    file = pid_file(c)
    assert {:ok, _} = run(c, "printf 'a\\0b\\n'; echo $$ > #{file}; exec sleep 30")
    pids!(file, 1)
    assert stopped!(c) =~ "\na\uFFFDb\n[exit stopped by the user]"
    assert [%{"output" => "a\uFFFDb"}] = shells(c)

    # Also a long one, which is read from its two ends, that ended by itself.
    long = "head -c 9000 /dev/zero; echo end; exit 3"
    assert {:ok, %{"value" => %{"status" => "accepted"}}} = run(c, long)
    assert eventually(fn -> length(shell_messages(c)) == 2 end)
    assert eventually(fn -> Enum.any?(shells(c), &(&1["exit_code"] == 3)) end)
  end

  test "a session that closes right after the stop keeps the output too", c do
    file = pid_file(c)
    assert {:ok, _} = run(c, stubborn(file))
    [pid] = pids!(file, 1)
    assert {:ok, %{"value" => %{"status" => "accepted"}}} = stop(c)
    GenServer.stop(c.backend)

    assert [%{content: content}] = shell_messages(c)
    assert String.ends_with?(content, "\nup\n[exit stopped by the user]")
    refute OSProcess.alive?(pid)
  end

  test "stopping the backend kills a running command", c do
    marker = Path.join(c.path, "shell-#{System.unique_integer([:positive])}.pid")
    assert {:ok, _} = run(c, "echo $$ > #{marker}; exec sleep 30")
    assert eventually(fn -> File.exists?(marker) and File.read!(marker) != "" end)
    pid = marker |> File.read!() |> String.trim() |> String.to_integer()
    ref = Process.monitor(c.backend)
    GenServer.stop(c.backend)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert eventually(fn -> not OSProcess.alive?(pid) end)
  end

  test "the message format round-trips" do
    content = ShellEscape.content("ls -la", "a\nb", 2)
    assert content == "$ ls -la\na\nb\n[exit 2]"

    assert %{command: "ls -la", output: "a\nb", exit_code: 2, state: :done} =
             ShellEscape.parse(content)

    stopped = ShellEscape.content("sleep 9", "half", :stopped)
    assert stopped == "$ sleep 9\nhalf\n[exit stopped by the user]"
    assert %{state: :stopped, output: "half", exit_code: nil} = ShellEscape.parse(stopped)

    # Longer ones are read from their two ends.
    assert %{state: :stopped} = ShellEscape.parse(stopped, String.slice(stopped, -64, 64), 9_000)
    assert ShellEscape.parse("$ sleep 9\nup", "up\n[exit 0]", 9_000).exit_code == 0

    # Written before the message said who stopped it.
    assert %{state: :stopped, output: "half"} =
             ShellEscape.parse("$ sleep 9\nhalf\n[exit stopped]")

    assert ShellEscape.parse("Rewound 2 files") == nil
  end
end
