defmodule SwarmCodeCLI.Release.ServeControl.Command do
  @moduledoc """
  pass 89a: runs one system command (`systemctl`, `loginctl`, `crontab`,
  `/bin/sh`, `/bin/kill`, `/usr/bin/id`) from the calling process, with
  stderr merged into stdout, through the daemon's guarded runner
  (`SwarmCode.Domain.OSProcess.run/3`). The output is bounded while reading
  (`limit`, an integer in 1..65_536, default 65_536 bytes), and so is the wait
  for it (`timeout_ms`, an integer in 1..4_294_967_295, default 30_000). Any
  other value of either is `{:error, :failed}` before anything starts.

  Past either bound the runner kills the command and its descendants through
  `OSProcess.kill_tree/1`, which uses `ps` and `kill` found on the PATH of
  the VM that runs it: without `ps` it finds no descendants (the command
  itself gets SIGTERM only), and without `kill` it signals nothing (OSProcess
  moduledoc). A caller that dies takes the tree with it on the same terms
  once the runner's guardian watches it. The runner opens the port before
  it spawns that guardian, so a caller killed between the two leaves the
  command running, untracked, with its pipes closed (pass 89a T13-F1: a
  defect of the synced runner, owed to a desktop pass and its os_process
  test, not patched here).

  `timeout_ms` bounds the wait for output; the tree cleanup (TERM, up to
  500 ms grace, KILL, and up to about 2 s of group sweep when the command
  leads its own process group) runs after it, so a call can return about
  2.5 s after `timeout_ms`, later under heavy load.

  The executable is an absolute path, never looked up through a shell.
  """
  @compile {:no_warn_undefined, [SwarmCode.Domain.OSProcess]}

  @default_limit 65_536
  @default_timeout_ms 30_000
  # Erlang's `receive ... after` takes at most 4_294_967_295 ms; a larger value
  # would raise inside the runner after the command has started.
  @max_timeout_ms 4_294_967_295

  @spec run(Path.t(), [String.t()], keyword()) ::
          {binary(), integer()} | {:error, :timeout | :too_much_output | :not_found | :failed}
  def run(executable, args, opts \\ []) do
    limit = Keyword.get(opts, :limit, @default_limit)
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    cond do
      not (is_binary(executable) and Path.type(executable) == :absolute and
               File.regular?(executable)) ->
        {:error, :not_found}

      not (is_integer(limit) and limit in 1..@default_limit and is_integer(timeout) and
               timeout in 1..@max_timeout_ms) ->
        {:error, :failed}

      true ->
        guarded(executable, args, timeout, limit)
    end
  end

  defp guarded(executable, args, timeout, limit) do
    case SwarmCode.Domain.OSProcess.run(executable, args,
           timeout: timeout,
           max_bytes: limit,
           on_cap: :kill,
           stderr_to_stdout: true
         ) do
      {:ok, _status, _output, true} -> {:error, :too_much_output}
      {:ok, status, output, false} when is_integer(status) -> {output, status}
      {:error, :timeout} -> {:error, :timeout}
      _other -> {:error, :failed}
    end
  end
end
