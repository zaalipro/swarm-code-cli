defmodule SwarmCodeCLI.Test.ChildVM do
  @moduledoc """
  pass 89a (T8-F5, T8-F7): a child BEAM started through a port for the
  serve's real-VM tests, read with absolute deadlines and a bounded buffer.

  Every child carries a unique marker argument (`--ncode-test-child <hex>`).
  The cleanup `start/3` registers kills only a child whose exit status was
  not consumed (`exit_status/2` disarms it) and whose `ps` command line
  still holds that marker, so a reused PID is never killed. The disarm flag
  is an `:atomics` cell held by the cleanup's closure (no process owns it:
  the test process has ended when the cleanup runs).
  """
  import ExUnit.Assertions, only: [flunk: 1]

  @keep_bytes 64 * 1024
  @shown_bytes 2 * 1024
  @ps_ms 2_000
  @gone_ms 5_000

  @enforce_keys [:port, :os_pid, :marker, :armed]
  defstruct [:port, :os_pid, :marker, :armed]

  @type t :: %__MODULE__{
          port: port(),
          os_pid: pos_integer(),
          marker: String.t(),
          armed: :atomics.atomics_ref()
        }

  @doc "`-pa` arguments for every code path of this VM."
  @spec code_path() :: [String.t()]
  def code_path do
    :code.get_path()
    |> Enum.map(&List.to_string/1)
    |> Enum.reject(&(&1 == "."))
    |> Enum.map(&Path.expand/1)
    |> Enum.uniq()
    |> Enum.flat_map(&["-pa", &1])
  end

  @doc """
  Starts `executable` with `args` (the marker appended: the child's
  `System.argv/0` holds it) and `env`
  (`[{name, value}]` strings), stdout and stderr merged. Call it from a test
  process: it registers the cleanup with `ExUnit.Callbacks.on_exit/1`.
  """
  @spec start(Path.t(), [String.t()], [{String.t(), String.t()}]) :: t()
  def start(executable, args, env) do
    marker = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    armed = :atomics.new(1, [])
    :ok = :atomics.put(armed, 1, 1)

    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        env: for({k, v} <- env, do: {String.to_charlist(k), String.to_charlist(v)}),
        args: args ++ ["--ncode-test-child", marker]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    child = %__MODULE__{port: port, os_pid: os_pid, marker: marker, armed: armed}
    ExUnit.Callbacks.on_exit(fn -> cleanup(child) end)
    child
  end

  @doc """
  Reads until the output holds `pattern` (a string or a regex), within
  `deadline_ms` from now; returns the output read. Flunks at the deadline or
  when the child ends first.
  """
  @spec output_until(t(), String.t() | Regex.t(), non_neg_integer()) :: String.t()
  def output_until(%__MODULE__{} = child, pattern, deadline_ms) do
    deadline = now() + deadline_ms

    case until(child, pattern, deadline, "") do
      {:ok, seen} ->
        seen

      {:exit, status, seen} ->
        disarm(child)
        flunk("the VM ended (#{status}) before #{inspect(pattern)}: #{tail(seen)}")

      {:deadline, seen} ->
        flunk("no #{inspect(pattern)} from the VM: #{tail(seen)}")
    end
  end

  @doc """
  Reads until the child ends, within `deadline_ms` from now; returns
  `{status, output}` and disarms the cleanup. Flunks at the deadline.
  """
  @spec exit_status(t(), non_neg_integer()) :: {non_neg_integer(), String.t()}
  def exit_status(%__MODULE__{port: port} = child, deadline_ms) do
    deadline = now() + deadline_ms
    finish(child, port, deadline, "")
  end

  # T8-F7 round 2: the deadline is checked before every receive, so output
  # already queued (an `after 0` still takes it) never carries a read past
  # its deadline, to a late match or a late exit.
  defp until(%__MODULE__{port: port} = child, pattern, deadline, seen) do
    cond do
      String.match?(seen, pattern(pattern)) ->
        {:ok, seen}

      left(deadline) == 0 ->
        {:deadline, seen}

      true ->
        receive do
          {^port, {:data, data}} -> until(child, pattern, deadline, keep(seen, data))
          {^port, {:exit_status, status}} -> {:exit, status, seen}
        after
          left(deadline) -> {:deadline, seen}
        end
    end
  end

  defp finish(child, port, deadline, seen) do
    if left(deadline) == 0, do: flunk("the VM did not end: #{tail(seen)}")

    receive do
      {^port, {:data, data}} ->
        finish(child, port, deadline, keep(seen, data))

      {^port, {:exit_status, status}} ->
        disarm(child)
        {status, seen}
    after
      left(deadline) -> flunk("the VM did not end: #{tail(seen)}")
    end
  end

  defp pattern(%Regex{} = regex), do: regex
  defp pattern(text) when is_binary(text), do: ~r/#{Regex.escape(text)}/

  defp keep(seen, data) do
    all = seen <> data
    size = byte_size(all)
    if size > @keep_bytes, do: binary_part(all, size - @keep_bytes, @keep_bytes), else: all
  end

  defp tail(seen) do
    size = byte_size(seen)
    if size > @shown_bytes, do: binary_part(seen, size - @shown_bytes, @shown_bytes), else: seen
  end

  defp disarm(%__MODULE__{armed: armed}), do: :atomics.put(armed, 1, 0)

  defp now, do: System.monotonic_time(:millisecond)
  defp left(deadline), do: max(deadline - now(), 0)

  # Kills only an armed child whose command line still carries its marker,
  # then waits (bounded) until `ps` no longer reports it.
  defp cleanup(%__MODULE__{os_pid: os_pid, marker: marker, armed: armed}) do
    if :atomics.get(armed, 1) == 1 and marked?(os_pid, marker) do
      _ = System.cmd("/bin/kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
      await_gone(os_pid, now() + @gone_ms)
    end

    :ok
  end

  defp marked?(os_pid, marker) do
    case ps(["-o", "args=", "-p", Integer.to_string(os_pid)]) do
      {:ok, args} -> String.contains?(args, "--ncode-test-child " <> marker)
      :error -> false
    end
  end

  defp await_gone(os_pid, deadline) do
    with true <- left(deadline) > 0,
         {:ok, out} when out != "" <-
           ps(["-p", Integer.to_string(os_pid), "-o", "pid="], deadline) do
      receive do
      after
        min(50, left(deadline)) -> await_gone(os_pid, deadline)
      end
    else
      _ -> :ok
    end
  end

  # `ps` with a bound; `:error` when it is missing, fails or hangs.
  defp ps(args, deadline \\ now() + @ps_ms) do
    case System.find_executable("ps") do
      nil ->
        :error

      ps ->
        task = Task.async(fn -> System.cmd(ps, args, stderr_to_stdout: true) end)

        case Task.yield(task, min(@ps_ms, left(deadline))) || Task.shutdown(task, :brutal_kill) do
          {:ok, {out, 0}} -> {:ok, String.trim(out)}
          {:ok, {_out, _status}} -> {:ok, ""}
          _ -> :error
        end
    end
  end
end
