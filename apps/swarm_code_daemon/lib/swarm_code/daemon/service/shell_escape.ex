defmodule SwarmCode.Daemon.Service.ShellEscape do
  @moduledoc """
  cli020 C15 (competitors-9, decision 4c): the composer's `!cmd`.

  The command the user typed runs through the synced
  `SwarmCode.Domain.Tools.RunCommand.run/3` (scrubbed environment, the user's
  umask, kill-tree timeout; the settings' command timeout, 120 s by default). No
  approval and no Policy: the user typed it. `yield_ms` is the same 120 s, so a
  slow command is not handed to the background book after the tool's default 10 s.

  The backend owns one task per command (`start/3`), and that task owns the
  worker that runs it. So the task can end the command's process tree while the
  worker goes on reading: `interrupt/1` is a message to it, and what the command
  had printed comes back in the task's ordinary answer. `stop/2` ends the task,
  and the command with it, for a caller that wants no answer.

  When the task answers, the backend persists the shell message `content/3`
  builds: `"$ " <> command <> "\\n" <> output <> "\\n[exit " <> code <> "]"`.
  `parse/1` reads one back for the transcript.
  """
  alias SwarmCode.Domain.OSProcess
  alias SwarmCode.Domain.Tools.RunCommand

  @yield_ms 120_000

  # How long the worker has to hand over the output once the command is gone. It
  # needs a moment only when something else holds the command's output open.
  @collect_ms 3_000
  # Within what the task's supervisor gives it to end.
  @worker_stop_ms 4_000
  @port_close_ms 300

  @type exit :: integer() | String.t() | :stopped

  @doc """
  Starts `command` in a task of `supervisor`; the task answers `{output, exit}`:
  an integer, `"pending"` (still running in the background), `"error"` (it could
  not run, or timed out; the output says why) or `:stopped` (`interrupt/1`).
  """
  @spec start(GenServer.server(), map(), String.t()) :: Task.t()
  def start(supervisor, ctx, command) do
    Task.Supervisor.async_nolink(supervisor, fn ->
      Process.flag(:trap_exit, true)
      attendant = self()
      attend(Task.async(fn -> run(command, ctx, attendant) end), nil, :infinity)
    end)
  end

  @doc """
  Ends the command with its process tree. The task answers soon after with what
  was printed until then, and `:stopped`, or the command's own exit when it had
  already ended by itself. A second call changes nothing.
  """
  @spec interrupt(Task.t()) :: :ok
  def interrupt(%Task{pid: pid}) do
    send(pid, :interrupt)
    :ok
  end

  # RunCommand reports for the first time right after it has started the shell,
  # whose port is then the only one linked to the worker (later there is a `ps`
  # now and then).
  defp run(command, ctx, attendant) do
    args = %{"command" => command, "yield_ms" => @yield_ms}

    RunCommand.run(args, ctx, fn _pct, _detail ->
      with nil <- Process.get(:shell_port),
           {:links, links} <- Process.info(self(), :links),
           port when is_port(port) <- Enum.find(links, &is_port/1) do
        Process.put(:shell_port, port)
        send(attendant, {:shell_port, self(), port})
      end

      :ok
    end)
  end

  # `patience` is a number once the user asked for the stop: how long the shell may
  # still take to start before the command is given up without one.
  defp attend(worker, port, patience) when is_port(port) and is_integer(patience),
    do: end_command(worker, port)

  defp attend(%Task{pid: pid, ref: ref} = worker, port, patience) do
    receive do
      {:shell_port, ^pid, port} ->
        attend(worker, port, patience)

      :interrupt ->
        attend(worker, port, @collect_ms)

      {^ref, answer} ->
        Process.demonitor(ref, [:flush])
        settled(answer)

      {:DOWN, ^ref, :process, ^pid, _reason} ->
        {"", "error"}

      # `stop/2`, or the supervisor ends: the worker kills the process tree.
      {:EXIT, from, reason} when is_pid(from) and from != pid ->
        Task.shutdown(worker, @worker_stop_ms)
        exit(reason)
    after
      patience ->
        give_up(worker)
    end
  end

  # A shell that is gone already has ended by itself: nothing is killed, and the
  # worker, which still reads what is left, answers its own exit.
  defp end_command(worker, port) do
    os_pid = OSProcess.port_pid(port)
    running? = is_integer(os_pid) and OSProcess.alive?(os_pid)
    if running?, do: OSProcess.kill_tree(os_pid)

    case Task.yield(worker, @collect_ms) do
      {:ok, {:ok, text}} when running? ->
        {output, _code} = split(text)
        {output |> without_note(port) |> String.trim_trailing("\n"), :stopped}

      {:ok, answer} ->
        settled(answer)

      _none ->
        give_up(worker)
    end
  end

  defp give_up(worker) do
    Task.shutdown(worker, @worker_stop_ms)
    {"", :stopped}
  end

  # The worker stops reading when the shell is gone or its time is up, and adds a
  # line about what still runs. By now that is perhaps gone too (a program that
  # took longer to end than its shell): then its output, the port, has closed.
  defp without_note(output, port) do
    if closed?(port, System.monotonic_time(:millisecond) + @port_close_ms),
      do:
        String.replace(
          output,
          ~r/\n\[ncode: (?:the command exited but left a|still running as) background process [^\n]*\]\z/,
          ""
        ),
      else: output
  end

  defp closed?(port, until) do
    cond do
      Port.info(port) == nil ->
        true

      System.monotonic_time(:millisecond) >= until ->
        false

      true ->
        receive do
        after
          10 -> closed?(port, until)
        end
    end
  end

  defp settled({:ok, text}), do: split(text)
  defp settled({:error, text}), do: {to_string(text), "error"}

  # RunCommand's answer starts with `exit code N` (or `exit code pending` /
  # `exit code unknown (...)`), then the output.
  defp split(text) do
    {head, body} =
      case String.split(text, "\n", parts: 2) do
        [head, body] -> {head, body}
        [head] -> {head, ""}
      end

    exit =
      case Regex.run(~r/\Aexit code (\d+)\z/, head) do
        [_, code] -> String.to_integer(code)
        _ -> if head == "exit code pending", do: "pending", else: "error"
      end

    {String.trim_trailing(body, "\n"), exit}
  end

  @doc "Ends the command's task, and with it the command's process tree. Nothing is answered."
  @spec stop(GenServer.server(), Task.t()) :: :ok
  def stop(supervisor, %Task{pid: pid, ref: ref}) do
    Process.demonitor(ref, [:flush])
    _ = Task.Supervisor.terminate_child(supervisor, pid)
    :ok
  end

  @doc """
  The persisted message: `$ <command>`, the output, `[exit <code>]`. The next
  turn's model reads it, so it says who stopped a stopped one. A NUL byte of the
  output is replaced: SQLite's `substr`, which reads the message back for the
  transcript, ends at the first one, so the exit was never found.
  """
  @spec content(String.t(), String.t(), exit()) :: String.t()
  def content(command, output, exit) do
    code = if exit == :stopped, do: "stopped by the user", else: to_string(exit)
    output = if output == "", do: "", else: String.replace(output, <<0>>, "\uFFFD") <> "\n"
    "$ " <> command <> "\n" <> output <> "[exit " <> code <> "]"
  end

  @doc """
  A persisted shell message read back: `%{command, output, state, exit_code}`
  (`state` `:done`, `:stopped` or `:failed`), or nil when `content` is not one.
  """
  @spec parse(String.t()) :: map() | nil
  def parse("$ " <> rest) do
    case Regex.run(
           ~r/\A(.*)\n?\[exit ([0-9]+|stopped|error|pending)(?: by the user)?\]\z/s,
           rest
         ) do
      [_, body, code] ->
        {command, output} =
          case String.split(body, "\n", parts: 2) do
            [command, output] -> {command, String.trim_trailing(output, "\n")}
            [command] -> {command, ""}
          end

        {state, exit_code} =
          case code do
            "stopped" -> {:stopped, nil}
            "error" -> {:failed, nil}
            "pending" -> {:done, nil}
            n -> {:done, String.to_integer(n)}
          end

        %{command: command, output: output, state: state, exit_code: exit_code}

      _ ->
        nil
    end
  end

  def parse(_content), do: nil

  @doc """
  `parse/1` of a message read as its first 8 KB (`head`), last 64 bytes
  (`tail`) and size: a long output keeps its exit from the tail.
  """
  @spec parse(String.t(), String.t(), non_neg_integer()) :: map() | nil
  def parse(head, _tail, bytes) when bytes <= 8192, do: parse(head)

  def parse("$ " <> rest, tail, _bytes) do
    [command | output] = String.split(rest, "\n", parts: 2)

    {state, exit_code} =
      case Regex.run(~r/\[exit ([0-9]+|stopped|error|pending)(?: by the user)?\]\z/, tail) do
        [_, "stopped"] -> {:stopped, nil}
        [_, "error"] -> {:failed, nil}
        [_, "pending"] -> {:done, nil}
        [_, n] -> {:done, String.to_integer(n)}
        _ -> {:failed, nil}
      end

    %{command: command, output: Enum.join(output), state: state, exit_code: exit_code}
  end

  def parse(_head, _tail, _bytes), do: nil
end
