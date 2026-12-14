defmodule SwarmCodeCLI.Release.ServeLifecycle do
  @moduledoc """
  pass 89a updates lane: a serve's storage lifetime, seen without the lease.

  The data lease's owner record is published after the lease is taken and
  removed before it is released (`CrossAppLease`), so for a moment at each
  end a serve holds the lease with no record of it. A serve therefore writes
  `serve-storage-<os pid>.json` in its state folder (beside serve.log, mode
  0600, atomic replace) before it asks for the lease and removes it only
  after its storage closed (`PersistedSession.with_serve_storage/4`); a close
  that could not be confirmed leaves it, and it names a process that is gone
  once that VM has halted.

  One file per process: two serves starting at once never replace or remove
  each other's. What a file says is its name (the pid) and its own mtime
  (when it was written); `ServeControl` checks that pid (`kill -0`, `ps`)
  and never takes the lease. A serve's start removes the files of processes
  that are confirmed gone; process 1's is never checked or removed.
  """
  @compile {:no_warn_undefined, [SwarmCode.Daemon.Files.AtomicReplace]}

  @name ~r/\Aserve-storage-([1-9][0-9]{0,9})\.json\z/
  # A start removes at most this many files of processes that are gone.
  @prune 64
  # The pids a start may check: without 1 (init, or a container's first
  # process), as `ServeControl` reads them.
  @checkable 2..2_147_483_647

  @doc "This process's file in `dir`."
  @spec path(Path.t(), pos_integer()) :: Path.t()
  def path(dir, pid), do: Path.join(dir, "serve-storage-#{pid}.json")

  @doc """
  Writes this VM's file in `dir` (the folder must exist), then removes the
  files of other processes that `liveness` (`fn pid, timeout_ms -> :alive |
  :gone | :unknown end`) confirms gone. `:ok` or `{:error, reason}`.
  """
  @spec enter(Path.t(), keyword()) :: :ok | {:error, term()}
  def enter(dir, opts \\ []) do
    pid = os_pid()
    body = Jason.encode!(%{"pid" => pid})

    case SwarmCode.Daemon.Files.AtomicReplace.write(path(dir, pid), body, mode: 0o600) do
      :ok ->
        prune(dir, pid, Keyword.get(opts, :liveness))
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, error}
  end

  @doc "Removes this VM's file in `dir`."
  @spec leave(Path.t()) :: :ok | {:error, term()}
  def leave(dir) do
    case File.rm(path(dir, os_pid())) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The files in `dir`: `{:ok, [{pid, written}]}`, where `written` is the
  file's mtime in unix seconds, or nil when the entry is not a regular file;
  `{:ok, []}` when the folder is not there; `:error` when it cannot be read.
  """
  @spec markers(Path.t() | nil) :: {:ok, [{pos_integer(), integer() | nil}]} | :error
  def markers(dir) when is_binary(dir) and dir != "" do
    case File.ls(dir) do
      {:ok, names} ->
        found =
          for name <- Enum.sort(names),
              [_, digits] <- [Regex.run(@name, name)],
              do: {String.to_integer(digits), written(Path.join(dir, name))}

        {:ok, found}

      {:error, :enoent} ->
        {:ok, []}

      {:error, _reason} ->
        :error
    end
  end

  def markers(_dir), do: :error

  defp written(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular, mtime: mtime}} -> mtime
      _other -> nil
    end
  end

  # Never this VM's own file, and never process 1 or a pid past the range
  # (R3-14.3, `ServeControl`'s range; pass 89a updates lane round 5): a
  # serve that is a container's first process names 1, which from anywhere
  # else is another process, so its file is never checked or removed here.
  defp prune(dir, own, liveness) when is_function(liveness, 2) do
    case markers(dir) do
      {:ok, found} ->
        found
        |> Enum.filter(fn {pid, _written} -> pid != own and pid in @checkable end)
        |> Enum.take(@prune)
        |> Enum.each(fn {pid, _written} ->
          if liveness.(pid, 2_000) == :gone, do: File.rm(path(dir, pid))
        end)

      :error ->
        :ok
    end
  end

  defp prune(_dir, _own, _liveness), do: :ok

  defp os_pid, do: String.to_integer(System.pid())
end
