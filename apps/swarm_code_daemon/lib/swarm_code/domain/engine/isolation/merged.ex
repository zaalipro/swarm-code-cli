defmodule SwarmCode.Domain.Engine.Isolation.Merged do
  @moduledoc """
  The work of a run's agents that was merged and is not in a commit yet.

  `integrate_agent` applies a worker's patch to the project and stages it; it commits nothing for
  the user. A worker that starts later starts from the last commit, so it would not have that
  work. Each such patch is kept here, in order, for as long as the run lives:

      <project>/.swarm_code/isolation/merged/<run id>/<folder it was merged into>/<n>/

  and `replay/4` puts them into the copy of a new worker, as one commit below its own work. The
  folder a patch was merged into is part of the place because an agent can merge the work of its
  own helpers into its own copy: only its later helpers start from that.

  What the user has not committed is not in a copy, and neither is what an earlier run merged:
  its folder went when it ended. Everything here is a patch git wrote; nothing is held in memory.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias SwarmCode.Domain.Engine.{CrashReport, Isolation}
  alias SwarmCode.Domain.Git

  # What one run may keep on disk. One patch is 10 MB at most as a worker leaves it, a run has 24
  # workers, and most patches are a few kilobytes.
  @max_bytes 50_000_000

  # Names shown of one agent's files, and names kept of a patch that is not kept itself, to see
  # whether the user has committed them.
  @shown 10
  @names 2_000

  # The runs that may still start a worker.
  @live ~w(running paused waiting_user)

  @type missing :: %{agent: String.t() | nil, files: [String.t()], count: non_neg_integer()}

  @doc "Where `run_id` keeps what was merged."
  @spec dir(String.t(), String.t()) :: String.t()
  def dir(project_root, run_id), do: Path.join(root_dir(project_root), run_id)

  defp root_dir(project_root),
    do: Path.join([project_root, ".swarm_code", "isolation", "merged"])

  defp target_dir(project_root, run_id, target) do
    key = :sha256 |> :crypto.hash(Path.expand(target)) |> Base.encode16(case: :lower)
    Path.join(dir(project_root, run_id), binary_part(key, 0, 16))
  end

  @doc """
  Keeps the patch in `file`, which has just been applied to `target`, for the run's later workers.

  `:too_large` when the run keeps #{div(@max_bytes, 1_000_000)} MB already: then only the names
  of its files are kept, so that a later worker is told what it lacks.
  """
  @spec record(String.t(), String.t(), String.t(), String.t(), map(), keyword()) ::
          :ok | :too_large | {:error, term()}
  def record(project_root, run_id, target, file, %{agent: agent, branch: branch}, opts \\ []) do
    max = Keyword.get(opts, :max_bytes, @max_bytes)

    with {:ok, %{size: size}} <- File.stat(file),
         {:ok, folder} <- new_entry(target_dir(project_root, run_id, target)) do
      kept? = used(dir(project_root, run_id)) + size <= max

      entry =
        %{agent: agent, branch: branch, kept: kept?}
        |> Map.merge(if kept?, do: %{}, else: names(target, file))

      with :ok <- if(kept?, do: File.cp(file, Path.join(folder, "patch")), else: :ok),
           :ok <- write_entry(folder, entry) do
        if kept?, do: :ok, else: :too_large
      end
    end
  end

  # A folder per patch, made exclusively: two merges into one folder at the same time get two.
  defp new_entry(parent) do
    with :ok <- File.mkdir_p(parent), do: new_entry(parent, length(list(parent)) + 1)
  end

  defp new_entry(parent, n) do
    folder = Path.join(parent, n |> Integer.to_string() |> String.pad_leading(6, "0"))

    case File.mkdir(folder) do
      :ok -> {:ok, folder}
      {:error, :eexist} -> new_entry(parent, n + 1)
      {:error, reason} -> {:error, reason}
    end
  end

  # Written last and in one step: a worker that starts meanwhile sees the whole patch or none.
  defp write_entry(folder, entry) do
    path = Path.join(folder, "entry.json")

    with :ok <- File.write(path <> ".tmp", Jason.encode!(entry)),
         do: File.rename(path <> ".tmp", path)
  end

  defp used(run_dir) do
    for target <- list(run_dir), entry <- list(target), reduce: 0 do
      sum ->
        case File.stat(Path.join(entry, "patch")) do
          {:ok, %{size: size}} -> sum + size
          {:error, _none} -> sum
        end
    end
  end

  defp list(folder) do
    case File.ls(folder) do
      {:ok, names} -> names |> Enum.sort() |> Enum.map(&Path.join(folder, &1))
      {:error, _gone} -> []
    end
  end

  # A name that is no text cannot be kept; it counts all the same.
  defp names(target, file) do
    case Git.changed_paths(target, {:patch, file}) do
      {:ok, %{changes: changes}} ->
        paths = Enum.map(changes, & &1.path)
        kept = paths |> Enum.filter(&String.valid?/1) |> Enum.take(@names)
        %{files: kept, count: length(paths)}

      {:error, _reason} ->
        %{files: [], count: 0}
    end
  end

  defp missing(entry, paths, count) do
    files = paths |> Enum.take(@shown) |> Enum.map(&String.replace_invalid/1)
    %{agent: entry["agent"], files: files, count: count}
  end

  @doc """
  Runs `fun` while no other process that comes through here changes `target` or reads what is
  in it: git replaces a file in two steps, and between them it is not there.
  """
  @spec locked(String.t(), (-> result)) :: result when result: term()
  def locked(target, fun) do
    key = {:merged_work, Path.expand(target)}

    case Registry.register(SwarmCode.Domain.Registry, key, nil) do
      {:ok, _owner} ->
        try do
          fun.()
        after
          Registry.unregister(SwarmCode.Domain.Registry, key)
        end

      {:error, {:already_registered, holder}} when holder == self() ->
        fun.()

      {:error, {:already_registered, holder}} ->
        # Every git command has a deadline, so its holder ends, by itself or not.
        ref = Process.monitor(holder)

        receive do
          {:DOWN, ^ref, :process, ^holder, _reason} -> :ok
        after
          20 -> Process.demonitor(ref, [:flush])
        end

        locked(target, fun)
    end
  end

  @doc """
  Puts what the run has merged into `target` so far into `copy`, the new copy of a worker that
  starts from there, and commits it (`Isolation.base_message/0`). Answers what could not be put
  there; the worker starts anyway and is told (`missing_note/1`).

  A file that is the same in the project and in the copy stays as it is: the user has committed
  it, or has thrown it away.
  """
  @spec replay(String.t(), String.t(), String.t(), String.t()) :: [missing()]
  def replay(project_root, run_id, target, copy) do
    # A merge that is running is waited for, so that the worker has it.
    locked(target, fn ->
      # A repository without a commit has nothing to start from: its copy is all of the project.
      if head = Git.head(copy) do
        catch_up(target, copy, head)

        case entries(target_dir(project_root, run_id, target)) do
          [] -> []
          entries -> replay_entries(entries, target, copy, Git.head(copy))
        end
      else
        []
      end
    end)
  end

  # A merge can have made a commit after the copy was made.
  defp catch_up(target, copy, head) do
    with now when is_binary(now) and now != head <- Git.head(target),
         # A copy can be a repository of its own, without that commit.
         {:ok, _} <- Git.run(copy, ["fetch", "-q", "--no-tags", "--", Git.top(target), "HEAD"]),
         {:ok, _} <- Git.run(copy, ["reset", "-q", "--hard", now]) do
      :ok
    else
      {:error, reason} ->
        Logger.warning("swarm_code could not bring a worker's copy to the last commit: #{reason}")

      _at_the_last_commit ->
        :ok
    end
  end

  defp entries(folder) do
    for path <- list(folder),
        {:ok, text} <- [File.read(Path.join(path, "entry.json"))],
        {:ok, %{} = entry} <- [Jason.decode(text)],
        do: {path, entry}
  end

  defp replay_entries(entries, target, copy, head) do
    settled = settled(entries, Git.top(target), copy)
    missing = put_all(entries, settled, target, copy)

    with {:error, reason} <- Isolation.commit_dirty(copy, Isolation.base_message()),
         false <- all_committed?(copy) do
      Logger.warning("swarm_code could not commit the merged work in a worker's copy: #{reason}")
      nothing_of(entries, copy, head)
    else
      _committed -> missing
    end
  rescue
    error ->
      Logger.warning(
        "swarm_code could not put the merged work into a worker's copy: " <>
          CrashReport.format(:error, error, __STACKTRACE__)
      )

      nothing_of(entries, copy, head)
  end

  # What is not committed in a submodule never is by a commit here, and no patch changes it.
  defp all_committed?(copy),
    do: Git.run(copy, ["status", "--porcelain", "--ignore-submodules=dirty"]) == {:ok, ""}

  # The files of the patches that are in the project as they were committed.
  defp settled(entries, top, copy) do
    for {path, %{"kept" => true}} <- entries,
        {:ok, %{changes: changes}} <- [
          Git.changed_paths(copy, {:patch, Path.join(path, "patch")})
        ],
        %{path: name} <- changes,
        same?(Path.join(top, name), Path.join(copy, name)),
        uniq: true,
        do: name
  end

  # A patch puts all of its files into the copy, also those that the user has thrown away.
  defp put_back(settled, top, copy) do
    restore = ~w(--literal-pathspecs restore --source=HEAD --staged --worktree --)

    settled
    |> Enum.reject(&same?(Path.join(top, &1), Path.join(copy, &1)))
    |> Enum.chunk_every(200)
    |> Enum.each(fn names -> {:ok, _} = Git.run(copy, restore ++ names) end)
  end

  # A patch that is not needed is left out, but a later one can build on it all the same: work
  # that was changed back. So where something is missing, all of them in a row may do better.
  defp put_all(entries, settled, target, copy) do
    case put_each(entries, settled, target, copy, :needed) do
      [] ->
        []

      missing ->
        reset(copy)
        again = put_each(entries, settled, target, copy, :all)

        if length(again) < length(missing) do
          again
        else
          reset(copy)
          put_each(entries, settled, target, copy, :needed)
        end
    end
  end

  # What a patch lacked can have come with a later one, so it is looked at again at the end.
  defp put_each(entries, settled, target, copy, which) do
    top = Git.top(target)
    lacks = Enum.flat_map(entries, &put(&1, top, copy, which))
    put_back(settled, top, copy)

    for {entry, names, unknown} <- lacks,
        left = differing(names, top, copy),
        names == [] or left != [] or unknown > 0,
        do: missing(entry, left, length(left) + unknown)
  end

  # The copy goes back to the commit it was at, so that none of this passes for the worker's own
  # work.
  defp nothing_of(entries, copy, head) do
    reset(copy, head)

    for {path, entry} <- entries do
      names = if entry["kept"], do: names(copy, Path.join(path, "patch")), else: stored(entry)
      missing(entry, names.files, names.count)
    end
  end

  defp reset(copy, to \\ "HEAD"), do: {:ok, _} = Git.run(copy, ["reset", "-q", "--hard", to])

  defp stored(entry), do: %{files: entry["files"] || [], count: entry["count"] || 0}

  # What was not put into the copy, for `put_each/5`: the names, and how many files there are that
  # have none. Of a patch that was not kept only names are known, the first ones of a long list.
  # The others count as missing: nobody can say that they are not.
  defp put({_path, %{"kept" => false} = entry}, _top, _copy, _which) do
    %{files: files, count: count} = stored(entry)
    [{entry, files, count - length(files)}]
  end

  defp put({path, entry}, top, copy, which) do
    file = Path.join(path, "patch")

    with {:ok, %{changes: changes, cut?: cut?}} <- Git.changed_paths(copy, {:patch, file}),
         lacking = changes |> Enum.map(& &1.path) |> differing(top, copy),
         needed? = cut? or lacking != [],
         true <- needed? or which == :all,
         {:error, reason} when reason != :already_applied <- Git.apply_file(copy, file),
         true <- needed? do
      [{entry, if(cut?, do: [], else: lacking), 0}]
    else
      {:error, reason} when is_binary(reason) ->
        Logger.warning("swarm_code could not read a merged patch: #{reason}")
        [{entry, [], 0}]

      _there_already ->
        []
    end
  end

  defp differing(names, top, copy),
    do: Enum.reject(names, &same?(Path.join(top, &1), Path.join(copy, &1)))

  defp same?(a, b) do
    case {File.lstat(a), File.lstat(b)} do
      {{:error, _}, {:error, _}} ->
        true

      {{:ok, %{type: :regular, size: size} = x}, {:ok, %{type: :regular, size: size} = y}} ->
        executable?(x) == executable?(y) and same_bytes?(a, b)

      {{:ok, %{type: :symlink}}, {:ok, %{type: :symlink}}} ->
        File.read_link(a) == File.read_link(b)

      {{:ok, %{type: type}}, {:ok, %{type: type}}} ->
        type == :directory

      _different ->
        false
    end
  end

  defp executable?(%{mode: mode}), do: Bitwise.band(mode, 0o100) != 0

  defp same_bytes?(a, b) do
    a
    |> File.stream!(65_536)
    |> Stream.zip(File.stream!(b, 65_536))
    |> Enum.all?(fn {x, y} -> x == y end)
  end

  @doc "What a worker reads in its first message about work its copy lacks; `\"\"` for none."
  @spec missing_note([missing()]) :: String.t()
  def missing_note([]), do: ""

  def missing_note(missing) do
    "\n\nAbout your copy of the project: it starts from the last commit and the work merged " <>
      "earlier in this run, but this could not be put into it: " <>
      Enum.map_join(missing, "; ", &describe/1) <>
      ". Those files may be missing or older here than in the project. Do not write them again; " <>
      "say in your report what you could not do without them."
  end

  defp describe(%{agent: agent, files: files, count: count}) do
    from = if agent, do: ~s(from agent "#{agent}"), else: "from an agent"

    case files do
      [] when count > 0 ->
        "#{count} #{if count == 1, do: "file", else: "files"} (#{from})"

      [] ->
        "files (#{from})"

      _named when count > length(files) ->
        named(files) <> " and #{count - length(files)} more (#{from})"

      _named ->
        named(files) <> " (#{from})"
    end
  end

  defp named(files), do: Enum.join(files, ", ")

  @doc "Removes what `run_id` kept; nothing starts from it any more."
  @spec forget(String.t(), String.t()) :: :ok
  def forget(project_root, run_id) do
    File.rm_rf(dir(project_root, run_id))
    # Goes only when it is empty.
    File.rmdir(root_dir(project_root))
    :ok
  end

  @doc "Removes what runs that are over have left behind (a crash); answers how many."
  @spec sweep(String.t()) :: non_neg_integer()
  def sweep(project_root) do
    ids =
      for path <- list(root_dir(project_root)),
          {:ok, id} <- [Ecto.UUID.cast(Path.basename(path))],
          do: id

    live = live(ids)
    over = Enum.reject(ids, &(&1 in live))
    Enum.each(over, &forget(project_root, &1))
    length(over)
  end

  defp live([]), do: []

  defp live(ids) do
    SwarmCode.Domain.Repo.all(
      from(r in SwarmCode.Domain.Conversations.Run,
        where: r.id in ^ids and r.status in @live,
        select: r.id
      )
    )
  end
end
