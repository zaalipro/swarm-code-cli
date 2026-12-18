defmodule SwarmCode.Domain.Engine.Isolation.Clone do
  # spec 72 D1
  @moduledoc """
  Copies the project, including ignored dependencies, using APFS clonefile on
  macOS or GNU cp's reflinks on Linux. Explicit clones allow a regular copy
  when necessary; automatic selection remains conservative on Linux.
  """

  @behaviour SwarmCode.Domain.Engine.Isolation.Backend

  alias SwarmCode.Domain.Engine.Isolation.Ownership
  alias SwarmCode.Domain.Git

  # spec 72 R1: the target lives under `<root>/.swarm_code/worktrees/`, so
  # `cp -R <root>/. <target>/` walked into the half-made clone and copied it
  # into itself until the path length ran out ("File name too long", exit 1)
  # — every isolated sub-agent failed to start under `auto` on APFS. Top-level
  # entries are copied one by one instead, and `.swarm_code` without the
  # subtrees that hold siblings' clones, delta patches and scratch files.
  @skip_swarm_code ~w(worktrees isolation tmp)

  # spec 74 ARCHITECTURE-19: `cp` had no deadline at all; a copy-on-write
  # clone of even a large tree takes seconds, a plain copy minutes.
  @copy_timeout_ms 600_000

  @doc false
  def copy_arguments(os, operation, paths)
      when operation in [:tree, :probe] and is_list(paths) do
    flags =
      case {os, operation} do
        {:darwin, :tree} -> ["-c", "-R"]
        {:darwin, :probe} -> ["-c"]
        {:linux, :tree} -> ["--reflink=auto", "-R"]
        _ -> nil
      end

    if flags, do: {:ok, flags ++ ["--"] ++ paths}, else: {:error, :unsupported_os}
  end

  @impl true
  def create(project_root, target_path, opts) do
    # spec 73 T72 (F3): a clone always gets its branch — `start_isolation`
    # passes `work.branch`, and `finish_clone/2` no longer has a nil clause.
    branch = Keyword.fetch!(opts, :branch)

    # spec 73 T11: a linked worktree's `.git` is a file (`gitdir: …/worktrees/x`)
    # that the copy carried along verbatim, so `checkout -b` below moved the
    # user's own HEAD and the worker's `git add -A` rewrote the shared index.
    if main_checkout?(project_root) do
      do_create(project_root, target_path, branch)
    else
      {:error, "project's .git is a linked worktree; clone needs a main checkout"}
    end
  end

  @doc """
  True when `root` holds its own `.git` directory — a main checkout, which is
  the only kind of repository a clone may copy (spec 73 T11). A linked
  worktree carries a `.git` *file* and settles to the worktree backend.
  """
  @spec main_checkout?(String.t()) :: boolean()
  def main_checkout?(root) do
    case File.lstat(Path.join(root, ".git")) do
      {:ok, %{type: :directory}} -> true
      _ -> false
    end
  end

  defp do_create(project_root, target_path, branch) do
    # RunServer may have created the directory already to mark it as owned.
    marker = Ownership.marker_file()

    with :ok <- File.mkdir_p(target_path),
         {:ok, %{type: :directory} = stat} <- File.lstat(target_path),
         {:ok, entries} when entries == [] or entries == [marker] <- File.ls(target_path) do
      cleanup = fn -> discard_partial(target_path, stat) end
      materialize(project_root, target_path, branch, cleanup)
    else
      _ -> {:error, "clone failed: destination is unavailable or already occupied"}
    end
  end

  defp materialize(project_root, target_path, branch, cleanup) do
    entries = File.ls!(project_root) -- [".swarm_code", Ownership.marker_file()]

    result =
      with :ok <- copy_entries(project_root, target_path, entries, cleanup),
           :ok <- copy_swarm_code(project_root, target_path, cleanup),
           true <- main_checkout?(target_path),
           :ok <- verify_worktree(target_path) do
        File.rm(Path.join([target_path, ".git", "index.lock"]))
        finish_clone(target_path, branch)
      else
        false -> {:error, "clone failed: missing private Git directory"}
        error -> error
      end

    if match?({:error, _}, result), do: cleanup.()
    result
  rescue
    error ->
      cleanup.()
      {:error, "clone failed: #{Exception.message(error)}"}
  end

  defp discard_partial(path, expected) do
    with {:ok, %{type: :directory} = actual} <- File.lstat(path),
         true <-
           actual.inode == expected.inode and actual.major_device == expected.major_device and
             actual.minor_device == expected.minor_device do
      File.rm_rf(path)
    end
  end

  defp copy_entries(_src_dir, _dst_dir, [], _cleanup), do: :ok

  defp copy_entries(src_dir, dst_dir, entries, cleanup) do
    sources = Enum.map(entries, &Path.join(src_dir, &1))

    # spec 74 ARCHITECTURE-19: the shared bounded runner — a deadline, and
    # at most 64 KB of cp's messages kept (`:drain` reads past the bound
    # rather than killing a copy that only complains a lot).
    case copy_arguments(elem(:os.type(), 1), :tree, sources ++ [dst_dir <> "/"]) do
      {:ok, args} ->
        copy_entries_with_args(args, cleanup)

      {:error, reason} ->
        {:error, "clone failed: #{reason}"}
    end
  end

  defp copy_entries_with_args(args, cleanup) do
    case SwarmCode.Domain.OSProcess.run("cp", args,
           on_owner_exit: cleanup,
           timeout: @copy_timeout_ms,
           max_bytes: 64 * 1024,
           on_cap: :drain
         ) do
      {:ok, 0, _out, _cut?} -> :ok
      {:ok, _code, out, _cut?} -> {:error, "clone failed: #{String.slice(out, 0, 500)}"}
      {:error, :timeout} -> {:error, "clone failed: cp timed out"}
      {:error, reason} -> {:error, "clone failed: #{inspect(reason)}"}
    end
  end

  defp copy_swarm_code(project_root, target_path, cleanup) do
    src = Path.join(project_root, ".swarm_code")

    if File.dir?(src) do
      dst = Path.join(target_path, ".swarm_code")
      File.mkdir_p!(dst)
      copy_entries(src, dst, File.ls!(src) -- @skip_swarm_code, cleanup)
    else
      :ok
    end
  end

  defp finish_clone(target_path, branch) when is_binary(branch) and branch != "" do
    with {:ok, _} <- Git.run(target_path, ["checkout", "-b", branch], hooks: false),
         :ok <- drop_uncommitted(target_path) do
      base_sha = Git.head(target_path) || ""
      {:ok, %{root: target_path, branch: branch, base_sha: base_sha}}
    else
      {:error, reason} -> {:error, "could not create branch: #{reason}"}
    end
  end

  # A copied core.worktree, a redirected index, or a partial .git can point Git back at the parent.
  @doc false
  def verify_worktree(path) do
    with {:ok, %{type: :directory}} <- File.lstat(path),
         {:ok, root} <- SwarmCode.Domain.Tools.Path.real_path(path),
         {:ok, %{type: type}} when type in [:directory, :regular] <-
           File.lstat(Path.join(root, ".git")),
         {args, expected} = git_paths(root, type),
         {:ok, ^expected} <- Git.run(path, ["rev-parse" | args], raw: true) do
      :ok
    else
      _ -> {:error, "Git worktree does not belong to the isolation directory"}
    end
  end

  defp git_paths(root, :regular), do: {["--show-toplevel"], root <> "\n"}

  defp git_paths(root, :directory) do
    git = Path.join(root, ".git")

    args =
      ~w(--path-format=absolute --show-toplevel --absolute-git-dir --git-common-dir --git-path index)

    {args, "#{root}\n#{git}\n#{git}\n#{git}/index\n"}
  end

  # spec 74 BUGS-59 (decision D1: reset to HEAD): the copy carries the user's
  # uncommitted work — modified and untracked files — and the agent's
  # `add -A` + commit put it on the agent's branch, so its diff stat, its delta
  # and its integration all carried the user's WIP. The clone starts at HEAD,
  # like a worktree does. `clean` never takes `-x`: ignored files (deps,
  # _build, node_modules — why a clone is used) stay, and so do `.swarm_code/`
  # and the ownership marker, named with `-e` so they survive even where
  # `Workspace.ensure!/1` has not put them in `.git/info/exclude` yet. A
  # repository with no commit yet has no HEAD to reset to; its copy stays as
  # it is.
  defp drop_uncommitted(target_path) do
    if Git.head(target_path) do
      keep = ["-e", "/.swarm_code/", "-e", "/" <> Ownership.marker_file()]

      with {:ok, _} <- Git.run(target_path, ["reset", "-q", "--hard", "HEAD"]),
           {:ok, _} <- Git.run(target_path, ["clean", "-q", "-f", "-d"] ++ keep) do
        :ok
      end
    else
      :ok
    end
  end

  # spec 73 T72 (F3): removal is `SwarmCode.Domain.Engine.Isolation.cleanup/3`'s —
  # the marker, the branch export and the prune go with it; a bare `rm_rf`
  # wrapper here was the third cleanup path.

  @doc """
  Fetches the clone's `branch` into `parent_root` under the same name, so the
  agent's commits survive the clone's removal and the project's merge path
  sees the branch exactly as it sees a worktree's. # spec 72 R2
  """
  @spec export_branch(String.t(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def export_branch(parent_root, clone_path, branch) when is_binary(branch) and branch != "" do
    case Git.run(parent_root, [
           "fetch",
           "--quiet",
           "--no-tags",
           "--",
           clone_path,
           branch <> ":" <> branch
         ]) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "True when `path` is a clone (its own `.git` directory) rather than a worktree (a `.git` file)."
  @spec clone_dir?(String.t()) :: boolean()
  def clone_dir?(path), do: File.dir?(Path.join(path, ".git"))

  @doc """
  Returns true when the volume at `path` passes the platform's clone probe.

  spec 73 T70: the probe file is written on the project's own volume — under
  `<root>/.swarm_code/tmp` when the workspace exists, else in the root — and
  the answer is cached in `:persistent_term` per expanded root. It used to
  probe the system tmp dir and cache one answer for every project, so a
  project on an exFAT, NTFS or SMB volume passed and every sub-agent start
  byte-copied `deps/`, `_build/` and `node_modules/`.
  """
  @spec supported?(String.t()) :: boolean()
  def supported?(path) do
    root = Path.expand(path)
    key = {__MODULE__, :clone_supported, root}

    case :persistent_term.get(key, :unprobed) do
      :unprobed ->
        result = probe_clone(root)
        :persistent_term.put(key, result)
        result

      cached ->
        cached
    end
  end

  @doc false
  def forget_probe(path),
    do: :persistent_term.erase({__MODULE__, :clone_supported, Path.expand(path)})

  defp probe_clone(root) do
    with {:ok, flags} <- copy_arguments(elem(:os.type(), 1), :probe, []) do
      name =
        ".swarm_code_clone_probe_" <>
          Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

      dir = Path.join(probe_dir(root), name)
      File.mkdir!(dir)

      try do
        src = Path.join(dir, "source")
        dst = Path.join(dir, "copy")
        File.write!(src, "probe", [:exclusive])

        match?(
          {:ok, 0, _, _},
          SwarmCode.Domain.OSProcess.run("cp", flags ++ [src, dst],
            timeout: 10_000,
            max_bytes: 4_096
          )
        )
      after
        File.rm_rf(dir)
      end
    else
      _ -> false
    end
  rescue
    File.Error -> false
  end

  defp probe_dir(root) do
    workspace = SwarmCode.Domain.Projects.Workspace.dir(root)

    if File.dir?(workspace) do
      tmp = Path.join(workspace, "tmp")
      File.mkdir_p!(tmp)
      tmp
    else
      root
    end
  end
end
