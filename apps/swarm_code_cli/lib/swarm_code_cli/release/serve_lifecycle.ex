defmodule SwarmCodeCLI.Release.ServeLifecycle do
  @moduledoc """
  pass 89a updates lane: a serve's storage lifetime, seen without the lease.

  The data lease's owner record is published after the lease is taken and
  removed before it is released (`CrossAppLease`), so for a moment at each
  end a serve holds the lease with no record of it. A serve therefore writes
  `serve-storage-<os pid>-<start token>.json` in its state folder (beside
  serve.log, mode 0600, atomic replace) before it asks for the lease and
  removes it only after its storage closed
  (`PersistedSession.with_serve_storage/4`); a close that could not be
  confirmed leaves it, and it names a process that is gone once that VM has
  halted.

  One file per start: two serves starting at once never replace or remove
  each other's. What a file says is its name (the pid) and its own mtime
  (when it was written); `ServeControl` checks that pid (`kill -0`, `ps`)
  and never takes the lease. A serve's start removes the files of processes
  that are confirmed gone, each by the exact name it listed; process 1's is
  never checked or removed. The start token (round 11) is new for every
  start, so a later start that took the number of a process that is gone
  never publishes under a name an earlier start is about to remove. A name
  without a token (`path/2`) is read the same way.
  """
  @compile {:no_warn_undefined, [SwarmCode.Daemon.Files.AtomicReplace]}

  @name ~r/\Aserve-storage-([1-9][0-9]{0,9})(?:-[0-9a-f]{16})?\.json\z/
  # A start removes at most this many files of processes that are gone.
  @prune 64
  # The pids a start may check: without 1 (init, or a container's first
  # process), as `ServeControl` reads them.
  @checkable 2..2_147_483_647

  @doc "The name of a record of `pid` in `dir` without a start token (read like any record)."
  @spec path(Path.t(), pos_integer()) :: Path.t()
  def path(dir, pid), do: Path.join(dir, "serve-storage-#{pid}.json")

  @doc "A new record name for a start of `pid` in `dir`, with a start token of its own."
  @spec start_path(Path.t(), pos_integer()) :: Path.t()
  def start_path(dir, pid) do
    token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    Path.join(dir, "serve-storage-#{pid}-#{token}.json")
  end

  @doc """
  Writes this start's file in `dir` (the folder must exist), then removes
  the files of other processes that `liveness` (`fn pid, timeout_ms ->
  :alive | :gone | :unknown end`) confirms gone. `{:ok, path}` (the file to
  give `leave/1`) or `{:error, reason}`.
  """
  @spec enter(Path.t(), keyword()) :: {:ok, Path.t()} | {:error, term()}
  def enter(dir, opts \\ []) do
    pid = os_pid()
    own = start_path(dir, pid)
    body = Jason.encode!(%{"pid" => pid})

    case SwarmCode.Daemon.Files.AtomicReplace.write(own, body, mode: 0o600) do
      :ok ->
        prune(dir, pid, Keyword.get(opts, :liveness))
        {:ok, own}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, error}
  end

  @doc "Removes this start's file (`enter/2`'s path)."
  @spec leave(Path.t()) :: :ok | {:error, term()}
  def leave(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The files in `dir`: `{:ok, [{pid, written, path}]}`, where `written` is
  the file's mtime in unix seconds, or nil when the entry is not a regular
  file; `{:ok, []}` when the folder is not there; `:error` when it cannot be
  read.
  """
  @spec markers(Path.t() | nil) ::
          {:ok, [{pos_integer(), integer() | nil, Path.t()}]} | :error
  def markers(dir) when is_binary(dir) and dir != "" do
    case File.ls(dir) do
      {:ok, names} ->
        found =
          for name <- Enum.sort(names),
              [_, digits] <- [Regex.run(@name, name)],
              path <- [Path.join(dir, name)],
              do: {String.to_integer(digits), written(path), path}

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

  # Never this VM's own files, and never process 1 or a pid past the range
  # (R3-14.3, `ServeControl`'s range; pass 89a updates lane round 5): a
  # serve that is a container's first process names 1, which from anywhere
  # else is another process, so its file is never checked or removed here.
  # Round 11: each file is removed by the name it was listed under, which
  # only the start that wrote it ever publishes.
  defp prune(dir, own, liveness) when is_function(liveness, 2) do
    case markers(dir) do
      {:ok, found} ->
        found
        |> Enum.filter(fn {pid, _written, _path} -> pid != own and pid in @checkable end)
        |> Enum.take(@prune)
        |> Enum.each(fn {pid, _written, path} ->
          if liveness.(pid, 2_000) == :gone, do: File.rm(path)
        end)

      :error ->
        :ok
    end
  end

  defp prune(_dir, _own, _liveness), do: :ok

  defp os_pid, do: String.to_integer(System.pid())
end
