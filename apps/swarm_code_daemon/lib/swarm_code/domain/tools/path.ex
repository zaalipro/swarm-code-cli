defmodule SwarmCode.Domain.Tools.Path do
  @moduledoc "Path confinement helpers: the only place model-supplied paths become absolute."

  # Spec 51 §7.1: `cover` and `doc` are Mix's and ExDoc's outputs — the same
  # class as `_build`, and 7 MB of HTML in this checkout (Blockers → A 44).
  @ignored ~w(.git _build deps node_modules .elixir_ls .superpowers .DS_Store cover doc)

  # spec 66 T11: directories a tool may read but never write. `.git` because a
  # hook an agent installs runs on the user's next commit, outside every
  # approval; `.claude` because it configures the harness that is running the
  # agent.
  #
  # The spec's list had `.swarm_code` whole, which would have broken three
  # things SwarmCode itself asks an agent to do: `write_spec` puts its spec in
  # `.swarm_code/specs/` and the implementer ticks its boxes with `edit_file`
  # (spec 45 §6.2), and project skills and commands are files a user can ask the
  # agent to write. Only the file the memory tool owns is protected inside it.
  #
  # spec 74 BUGS-1: `.swarm_code/config.json` declares the project's hooks,
  # which `Hooks` runs before every tool call once the project is trusted — an
  # auto-allowed `write_file` of it was arbitrary code execution. Both lists are
  # compared downcased (see `protection/1`), so they are written downcased.
  @protected ~w(.git .claude)
  @protected_files %{
    ".swarm_code/memory.md" => :memory,
    ".swarm_code/config.json" => :config
  }

  @doc """
  `resolve/2` for a tool that is about to **write**: the same confinement, plus
  a refusal for `@protected` / `@protected_files` (spec 66 T11).

  Reads keep using `resolve/2` — `read_file .git/HEAD` is legitimate.

  spec 67 B6: the test used to run on the lexical relative path only, so
  `ln -s .git gitlink` inside the root let `write_file gitlink/hooks/pre-commit`
  install a hook — `resolve/2` accepts it because the real path is still inside
  the root. Both the lexical path **and** the real path are tested now, and
  either one being protected is a refusal.
  """
  @spec resolve_write(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def resolve_write(root, path) do
    with {:ok, abs} <- resolve(root, path) do
      case Enum.find_value([relative(root, abs), real_relative(root, abs)], &protection(&1)) do
        nil -> {:ok, abs}
        {:dir, first} -> {:error, protected_dir_message(first, path)}
        {:file, rel} -> {:error, protected_file_message(rel, path)}
      end
    end
  end

  # The same relative path with every symlink resolved, on both sides. `nil`
  # when the links cannot be resolved — the lexical test is then the only one,
  # exactly as before.
  defp real_relative(root, abs) do
    with {:ok, real_root} <- real_path(root),
         {:ok, real} <- real_path(abs) do
      relative(real_root, real)
    else
      _ -> nil
    end
  end

  defp protection(nil), do: nil

  # spec 74 BUGS-1: compared downcased. On the default case-insensitive APFS
  # volume `.GIT/config` *is* `.git/config` (and `.swarm_code/memory.md` is
  # MEMORY.md), so an exact compare let an auto-allowed edit set
  # `core.fsmonitor`. Downcasing only refuses more on a case-sensitive volume.
  defp protection(rel) do
    folded = String.downcase(rel)
    first = folded |> Elixir.Path.split() |> List.first()

    cond do
      first in @protected -> {:dir, first}
      Map.has_key?(@protected_files, folded) -> {:file, folded}
      true -> nil
    end
  end

  defp protected_dir_message(first, path),
    do:
      "#{first}/ is managed by ncode and git and cannot be written by a tool: " <>
        to_string(path || "")

  defp protected_file_message(folded, path) do
    case Map.fetch!(@protected_files, folded) do
      :memory ->
        ".swarm_code/MEMORY.md is the memory tool's own file — use the remember tool " <>
          "instead of writing it: " <> to_string(path || "")

      :config ->
        ".swarm_code/config.json holds the project's hooks and config, which are edited " <>
          "by the user (Settings or by hand), not by a tool: " <> to_string(path || "")
    end
  end

  @doc """
  pass 77 C-FEAT-12: `resolve/2` for a tool that only **reads**. The project root
  answers first; an absolute path outside it is tried against each of the run's
  extra read-only roots (`ctx[:extra_read_roots]`, set by the CLI's `--add-dir`
  through `Engine.start_chat_turn/4`). A relative path never reaches an extra
  root, and nothing but the exact roots widens: `../` escapes and other
  absolute paths keep the project-root error. Writing tools stay on
  `resolve_write/2`.
  """
  @spec resolve_read(map(), String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def resolve_read(ctx, path) do
    case resolve(ctx.project_root, path) do
      {:ok, _abs} = ok ->
        ok

      {:error, _message} = error ->
        if Elixir.Path.type(to_string(path || "")) == :absolute do
          Enum.find_value(List.wrap(ctx[:extra_read_roots]), error, &resolve_extra(&1, path))
        else
          error
        end
    end
  end

  # The roots are stored real-pathed (`Engine.read_roots/1`), so `/tmp/x` — which
  # is `/private/tmp/x` on macOS — is tried by its real path as well; `resolve/2`
  # then confines that against the root.
  defp resolve_extra(root, path) do
    case resolve(root, path) do
      {:ok, _abs} = ok ->
        ok

      {:error, _message} ->
        with {:ok, real} <- real_path(path),
             {:ok, _abs} = ok <- resolve(root, real) do
          ok
        else
          _ -> nil
        end
    end
  end

  @doc """
  The root a path from `resolve_read/2` lies in: the project root, or the extra
  read-only root that accepted it. Walks start from it; names shown to the model
  stay relative to the project root, so a path outside it prints in full.
  """
  @spec read_root(map(), String.t()) :: String.t()
  def read_root(ctx, abs) do
    project = Elixir.Path.expand(ctx.project_root)

    if inside?(project, abs) do
      project
    else
      ctx[:extra_read_roots]
      |> List.wrap()
      |> Enum.map(&Elixir.Path.expand/1)
      |> Enum.find(project, &inside?(&1, abs))
    end
  end

  def resolve(root, path) do
    path = to_string(path || "")
    root = Elixir.Path.expand(root)
    expanded = Elixir.Path.expand(path, root)

    # Spec 13 §11 A-11: the prefix test used to run on the expanded string
    # alone, so a symlink inside the repo (`ln -s / esc`) let every path tool
    # read and write anywhere. The second test resolves the symlinks of the
    # deepest existing ancestor; the path handed back is still the plain one,
    # so nothing downstream has to know about `/tmp` vs `/private/tmp`.
    #
    # Sakana task 1: a link cycle (`ln -s a a`) used to recurse forever. Real
    # path resolution now fails explicitly and a failure is an escape.
    with true <- inside?(root, expanded),
         {:ok, real_root} <- real_path(root),
         {:ok, real} <- real_path(expanded),
         true <- inside?(real_root, real) do
      {:ok, expanded}
    else
      _ -> {:error, "path is outside the project root: " <> path}
    end
  end

  @doc """
  `path` with every symlink of its deepest existing ancestor resolved. A path
  that does not exist yet keeps the not-yet-created tail (the parent decides
  where a `write_file` lands).

  Returns `{:error, :symlink_cycle}` when the links loop instead of recursing
  until the scheduler gives up.
  """
  @max_symlinks 64

  @spec real_path(String.t()) :: {:ok, String.t()} | {:error, :symlink_cycle}
  def real_path(path) do
    expanded = Elixir.Path.expand(path)

    case Elixir.Path.split(expanded) do
      ["/" | segments] -> resolve_segments("/", segments, 0)
      segments -> resolve_segments("/", segments, 0)
    end
  end

  @doc """
  True only when `path` is inside `root` both as a plain path and after every
  symlink is resolved. Any resolution failure (a cycle, an unreadable parent)
  is false — enumerators use this to skip a candidate.
  """
  @spec confined?(String.t(), String.t()) :: boolean()
  def confined?(root, path) do
    root = Elixir.Path.expand(root)

    case real_path(root) do
      {:ok, real_root} -> confined?(real_root, root, path)
      _error -> false
    end
  end

  @doc """
  `confined?/2` with the root's real path already resolved (spec 51 §7.1, E3).

  An enumerator resolves the root **once** and pays one `real_path/1` per
  candidate instead of two; `confined?/2` is that same call with the root
  resolved on the spot, for the callers that only ever look at one path.
  """
  @spec confined?(String.t(), String.t(), String.t()) :: boolean()
  def confined?(real_root, root, path),
    do: match?({:ok, _real}, real_confined(real_root, Elixir.Path.expand(root), path))

  # `{:ok, real}` when `path` is inside `root` as a plain path AND its real
  # path is inside `real_root`; `:error` for every failure. `root` is already
  # expanded.
  defp real_confined(real_root, root, path) do
    expanded = Elixir.Path.expand(path, root)

    with true <- inside?(root, expanded),
         {:ok, real} <- real_path(expanded),
         true <- inside?(real_root, real) do
      {:ok, real}
    else
      _ -> :error
    end
  end

  defp resolve_segments(resolved, [], _steps), do: {:ok, resolved}

  defp resolve_segments(resolved, [seg | rest], steps) when seg in ["", ".", "/"],
    do: resolve_segments(resolved, rest, steps)

  defp resolve_segments(resolved, [".." | rest], steps),
    do: resolve_segments(Elixir.Path.dirname(resolved), rest, steps)

  defp resolve_segments(resolved, [seg | rest], steps) do
    cand = join_segment(resolved, seg)

    case :file.read_link_all(String.to_charlist(cand)) do
      {:ok, target} ->
        if steps >= @max_symlinks do
          {:error, :symlink_cycle}
        else
          target = List.to_string(target)

          if Elixir.Path.type(target) == :absolute do
            case Elixir.Path.split(target) do
              ["/" | segs] -> resolve_segments("/", segs ++ rest, steps + 1)
              segs -> resolve_segments("/", segs ++ rest, steps + 1)
            end
          else
            segs = Elixir.Path.split(target)
            resolve_segments(resolved, segs ++ rest, steps + 1)
          end
        end

      {:error, _reason} ->
        resolve_segments(cand, rest, steps)
    end
  end

  defp join_segment("/", seg), do: "/" <> seg
  defp join_segment(dir, seg), do: dir <> "/" <> seg

  @doc "True when `path` sits inside `root` (both already real paths)."
  @spec inside?(String.t(), String.t()) :: boolean()
  def inside?(root, path), do: path == root or String.starts_with?(path, root <> "/")

  @doc """
  Inspects the final directory entry of `abs_path` without following a trailing
  symlink (`File.lstat/1`, pass 78 SAFE-3).

  Returns `{:error, :symlink}` when the entry itself is a symbolic link,
  `{:ok, :missing}` when it does not exist, `{:ok, type}` for any other existing
  entry, or `{:error, reason}` on stat failure.
  """
  @spec final_entry_type(String.t()) ::
          {:ok, :missing | atom()} | {:error, :symlink | File.posix()}
  def final_entry_type(abs_path) do
    case File.lstat(abs_path) do
      {:ok, %File.Stat{type: :symlink}} -> {:error, :symlink}
      {:ok, %File.Stat{type: type}} -> {:ok, type}
      {:error, :enoent} -> {:ok, :missing}
      {:error, reason} -> {:error, reason}
    end
  end

  def relative(root, abs) do
    root = Elixir.Path.expand(root)

    if abs == root do
      "."
    else
      Elixir.Path.relative_to(abs, root)
    end
  end

  @doc """
  True for a name no file tool ever descends into or reports.

  Spec 51 §7.1 (E3): the list held `_build`, but this project builds into
  `_build.noindex` — 13 770 of the 20 017 entries one `grep` used to walk. Every
  `_build*` directory is ignored now, whatever the suffix.
  """
  @spec ignored_dir?(String.t()) :: boolean()
  def ignored_dir?(name), do: name in @ignored or String.starts_with?(name, "_build")

  # ------------------------------------------------------------------ T27: .gitignore

  # The ignore set is read once per process and then re-read at most every 30 s.
  # Every tool op is its own Task, so in practice it is one `git ls-files` per
  # op; the clock is for the long-lived callers (the LiveView's change list),
  # which would otherwise never see a `.gitignore` the user just edited.
  @ignore_ttl_ms 30_000

  @doc """
  True when git ignores `path` under `root` (spec 67 T27 / G36).

  The fixed eight-name prune (`@ignored`) covers this project's own build
  directories and nothing else: in a Python, Rust or JS checkout `grep` walked
  `.venv/`, `target/` and `dist/` — thousands of vendored files, and the model
  reading a copy of a library instead of the source. The project's own
  `.gitignore` is the list that knows.

  One `SwarmCode.Domain.Git.ignored_paths/1` per root per op, memoised in the process
  dictionary; a directory it names prunes everything below it, so an ignored
  tree is never entered. A root that is not a git work tree ignores nothing.
  """
  @spec gitignored?(String.t(), String.t()) :: boolean()
  def gitignored?(root, path) do
    set = ignore_set(root)

    if map_size(set) == 0 do
      false
    else
      rel = relative(Elixir.Path.expand(root), Elixir.Path.expand(path))
      rel != "." and ignored_rel?(set, rel)
    end
  end

  defp ignored_rel?(set, rel) do
    rel
    |> Elixir.Path.split()
    |> Enum.reduce_while({"", false}, fn segment, {prefix, _} ->
      prefix = if prefix == "", do: segment, else: prefix <> "/" <> segment

      if Map.has_key?(set, prefix), do: {:halt, {prefix, true}}, else: {:cont, {prefix, false}}
    end)
    |> elem(1)
  end

  @doc "Forgets the memoised ignore set — for a test that has just written a `.gitignore`."
  @spec forget_ignores(String.t()) :: :ok
  def forget_ignores(root) do
    Process.delete({__MODULE__, :ignores, Elixir.Path.expand(root)})
    :ok
  end

  defp ignore_set(root) do
    root = Elixir.Path.expand(root)
    key = {__MODULE__, :ignores, root}
    now = System.monotonic_time(:millisecond)

    case Process.get(key) do
      {set, read_at} when now - read_at < @ignore_ttl_ms ->
        set

      _stale ->
        set = Map.new(SwarmCode.Domain.Git.ignored_paths(root), &{&1, true})
        Process.put(key, {set, now})
        set
    end
  end

  @doc """
  The children of `dir` a file tool may see: ignored names dropped first, every
  survivor confined against `real_root` with **one** `real_path/1` call, sorted
  case-insensitively. Each entry is `{name, :directory | :regular, abs, real}`.

  `real_root` is `real_path(root)`, resolved once by the caller (spec 51 §7.1).
  With `dot?` false the dot entries are dropped too (`Path.wildcard/2`'s
  `match_dot: false`).

  spec 67 T27 (G36): what the project's `.gitignore` ignores is dropped here
  too, so every file tool prunes `.venv/`, `target/` and `dist/` before it walks
  them. `ignored: true` keeps them — `find_files` offers it as an opt-in.
  """
  @spec entries(String.t(), String.t(), String.t(), boolean(), keyword()) :: [
          {String.t(), :directory | :regular, String.t(), String.t()}
        ]
  def entries(real_root, root, dir, dot? \\ true, opts \\ []) do
    case real_path(dir) do
      {:ok, real_dir} ->
        do_entries(
          real_root,
          Elixir.Path.expand(root),
          dir,
          real_dir,
          dot?,
          opts[:ignored] == true
        )

      _error ->
        []
    end
  end

  defp do_entries(real_root, root, dir, real_dir, dot?, ignored?) do
    if inside?(real_root, real_dir) do
      case File.ls(dir) do
        {:ok, names} -> names
        {:error, _reason} -> []
      end
      |> Enum.reject(&ignored_dir?/1)
      |> Enum.reject(&(not dot? and String.starts_with?(&1, ".")))
      |> reject_gitignored(root, dir, ignored?)
      |> Enum.sort_by(&String.downcase/1)
      |> Enum.flat_map(&child(real_root, root, dir, real_dir, &1))
    else
      []
    end
  end

  defp reject_gitignored(names, _root, _dir, true), do: names

  # One map lookup and one concatenation per entry, and the relative prefix of
  # the directory is built once — `gitignored?/2`'s two `Path.expand/1`s per
  # name cost more than the walk they were saving (`polish45a_tools_test:38`
  # measures `grep` over this repository against a 300 ms budget). The prefix
  # walk is not needed here: an ignored directory is rejected at its own parent,
  # so the walk never gets inside one to ask about its children.
  defp reject_gitignored(names, root, dir, _ignored?) do
    set = ignore_set(root)

    if map_size(set) == 0 do
      names
    else
      prefix =
        case relative(root, dir) do
          "." -> ""
          rel -> rel <> "/"
        end

      Enum.reject(names, &Map.has_key?(set, prefix <> &1))
    end
  end

  # One `lstat` per entry, and that is the whole cost. The parent's real path is
  # already resolved, so an entry that is not itself a link needs no walk back
  # up to `/` — that walk was ~12 `read_link_all` calls *per entry* and most of
  # what E3 measured (spec 51 §7.1). Only a symlink pays the full resolution,
  # and only a symlink can point out of the project.
  defp child(real_root, root, dir, real_dir, name) do
    full = Elixir.Path.join(dir, name)

    case File.lstat(full, time: :posix) do
      {:ok, %{type: type}} when type in [:directory, :regular] ->
        keep_unless_checkout(name, type, full, Elixir.Path.join(real_dir, name))

      {:ok, %{type: :symlink}} ->
        with {:ok, real} <- real_confined(real_root, root, full),
             {:ok, %{type: type}} when type in [:directory, :regular] <-
               File.stat(full, time: :posix) do
          keep_unless_checkout(name, type, full, real)
        else
          _ -> []
        end

      _other ->
        []
    end
  end

  # A directory that is itself a git checkout — a worktree under
  # `.claude/worktrees/`, a submodule, a vendored clone — is another project,
  # not part of this one: it is never entered (spec 51 §7.1, Blockers → A 44).
  # One `exists?` per directory entry; files pay nothing.
  defp keep_unless_checkout(name, :directory, full, real) do
    if File.exists?(Elixir.Path.join(full, ".git")),
      do: [],
      else: [{name, :directory, full, real}]
  end

  defp keep_unless_checkout(name, type, full, real), do: [{name, type, full, real}]

  @doc """
  Filters pre-enumerated candidate paths (such as ripgrep matches) with the same
  confinement, ignored-directory, nested-checkout and glob contracts as
  `walk/3`, without listing the whole tree or spawning `git ls-files`.
  """
  @spec filter_candidates(String.t(), String.t(), [String.t()], keyword()) :: [String.t()]
  def filter_candidates(root, start, paths, opts \\ []) do
    root = Elixir.Path.expand(root)
    start = Elixir.Path.expand(to_string(start || "."), root)
    glob = opts[:glob]
    matcher = if glob in [nil, ""], do: nil, else: compile_glob(to_string(glob))
    dot? = Keyword.get(opts, :dot, true)

    with {:ok, real_root} <- real_path(root),
         {:ok, real_start} <- real_confined(real_root, root, start),
         true <- File.dir?(start) do
      {kept, _cache} =
        Enum.reduce(paths, {[], %{}}, fn raw, {acc, cache} ->
          full = Elixir.Path.expand(raw, start)
          rel = relative(start, full)

          if rel == "." or not inside?(start, full) do
            {acc, cache}
          else
            segments = Elixir.Path.split(rel)
            name = List.last(segments)

            cond do
              not dot? and Enum.any?(segments, &String.starts_with?(&1, ".")) ->
                {acc, cache}

              Enum.any?(segments, &ignored_dir?/1) ->
                {acc, cache}

              not matches?(matcher, start, full, name) ->
                {acc, cache}

              true ->
                dir_segs = Enum.drop(segments, -1)

                case check_candidate_ancestors(
                       start,
                       real_start,
                       real_root,
                       root,
                       dir_segs,
                       cache
                     ) do
                  {{:ok, real_dir}, cache} ->
                    if confined_regular_child?(real_root, root, real_dir, full, name) do
                      {[full | acc], cache}
                    else
                      {acc, cache}
                    end

                  {:reject, cache} ->
                    {acc, cache}
                end
            end
          end
        end)

      kept |> Enum.uniq() |> Enum.sort()
    else
      _ -> []
    end
  end

  defp check_candidate_ancestors(_dir, real_dir, _real_root, _root, [], cache),
    do: {{:ok, real_dir}, cache}

  defp check_candidate_ancestors(dir, real_dir, real_root, root, [seg | rest], cache) do
    next_dir = Elixir.Path.join(dir, seg)

    case Map.get(cache, next_dir) do
      :reject ->
        {:reject, cache}

      {:ok, next_real} ->
        check_candidate_ancestors(next_dir, next_real, real_root, root, rest, cache)

      nil ->
        status = inspect_candidate_dir(real_root, root, real_dir, next_dir, seg)
        cache = Map.put(cache, next_dir, status)

        case status do
          {:ok, next_real} ->
            check_candidate_ancestors(next_dir, next_real, real_root, root, rest, cache)

          :reject ->
            {:reject, cache}
        end
    end
  end

  defp inspect_candidate_dir(real_root, root, real_parent, full, name) do
    case File.lstat(full, time: :posix) do
      {:ok, %{type: :directory}} ->
        if File.exists?(Elixir.Path.join(full, ".git")),
          do: :reject,
          else: {:ok, Elixir.Path.join(real_parent, name)}

      {:ok, %{type: :symlink}} ->
        with {:ok, real} <- real_confined(real_root, root, full),
             {:ok, %{type: :directory}} <- File.stat(full, time: :posix),
             false <- File.exists?(Elixir.Path.join(full, ".git")) do
          {:ok, real}
        else
          _ -> :reject
        end

      _other ->
        :reject
    end
  end

  defp confined_regular_child?(real_root, root, real_dir, full, name) do
    case File.lstat(full, time: :posix) do
      {:ok, %{type: :regular}} ->
        inside?(real_root, Elixir.Path.join(real_dir, name))

      {:ok, %{type: :symlink}} ->
        match?({:ok, _real}, real_confined(real_root, root, full)) and
          match?({:ok, %{type: :regular}}, File.stat(full, time: :posix))

      _other ->
        false
    end
  end

  @doc """
  Every regular file under `start` (itself inside `root`), sorted, with the
  build and vendor directories pruned **before** they are entered.

  Spec 51 §7.1 (E3): `Path.wildcard("**/*")` listed 20 017 entries of this
  repository and `confined?/2` re-resolved the root's symlinks for every one of
  them — 7.7 s before a single byte was read. The walk is iterative and
  depth-first, `real_path(root)` is resolved once, and a directory is entered
  once per *real* path (so a link cycle is entered once and a link to `/etc`
  never, because confinement is checked before entry).

  Options:

    * `:glob` — a shell glob. Without a `/` it is matched against the base name
      (`"*.ex"`), with one against the path relative to `start`
      (`"lib/**/*.ex"`). `*` and `?` stop at `/`, `**` does not, `{a,b}` and
      `[...]` behave as in `Path.wildcard/2`; everything else is literal.
    * `:dirs` — also return the directories that match (default `false`).
    * `:dot` — descend into and return dot entries (default `true`).
    * `:ignored` — also walk what `.gitignore` ignores (default `false`,
      spec 67 T27).
  """
  @spec walk(String.t(), String.t(), keyword()) :: [String.t()]
  def walk(root, start, opts \\ []) do
    root = Elixir.Path.expand(root)
    start = Elixir.Path.expand(to_string(start || "."), root)
    glob = opts[:glob]
    matcher = if glob in [nil, ""], do: nil, else: compile_glob(to_string(glob))

    with {:ok, real_root} <- real_path(root),
         {:ok, real_start} <- real_confined(real_root, root, start),
         true <- File.dir?(start) do
      cfg =
        {real_root, root, start, matcher, opts[:dirs] == true, Keyword.get(opts, :dot, true),
         opts[:ignored] == true}

      [{start, real_start}]
      |> do_walk(MapSet.new([real_start]), cfg, [])
      |> Enum.sort()
    else
      _ -> []
    end
  end

  defp do_walk([], _seen, _cfg, acc), do: acc

  defp do_walk([{dir, real_dir} | rest], seen, cfg, acc) do
    {real_root, root, start, matcher, dirs?, dot?, ignored?} = cfg

    {queue, seen, acc} =
      real_root
      |> do_entries(root, dir, real_dir, dot?, ignored?)
      |> Enum.reduce({rest, seen, acc}, fn {name, type, full, real}, {queue, seen, acc} ->
        keep? = matches?(matcher, start, full, name)

        case type do
          :regular ->
            {queue, seen, if(keep?, do: [full | acc], else: acc)}

          :directory ->
            acc = if dirs? and keep?, do: [full | acc], else: acc

            if MapSet.member?(seen, real),
              do: {queue, seen, acc},
              else: {[{full, real} | queue], MapSet.put(seen, real), acc}
        end
      end)

    do_walk(queue, seen, cfg, acc)
  end

  defp matches?(nil, _start, _full, _name), do: true
  defp matches?({:base, re}, _start, _full, name), do: Regex.match?(re, name)
  defp matches?({:path, re}, start, full, _name), do: Regex.match?(re, relative(start, full))

  # A glob is a pattern, not a regex: a stray bracket must stay a bracket rather
  # than raise, so a source that will not compile falls back to the literal.
  defp compile_glob(glob) do
    re =
      case Regex.compile("^" <> glob_source(glob) <> "$") do
        {:ok, re} -> re
        {:error, _reason} -> Regex.compile!("^" <> Regex.escape(glob) <> "$")
      end

    if String.contains?(glob, "/"), do: {:path, re}, else: {:base, re}
  end

  defp glob_source(""), do: ""
  defp glob_source("**/" <> rest), do: "(?:[^/]+/)*" <> glob_source(rest)
  defp glob_source("**" <> rest), do: ".*" <> glob_source(rest)
  defp glob_source("*" <> rest), do: "[^/]*" <> glob_source(rest)
  defp glob_source("?" <> rest), do: "[^/]" <> glob_source(rest)

  defp glob_source("{" <> rest) do
    case String.split(rest, "}", parts: 2) do
      [alternatives, tail] ->
        body = alternatives |> String.split(",") |> Enum.map_join("|", &Regex.escape/1)
        "(?:" <> body <> ")" <> glob_source(tail)

      _no_close ->
        Regex.escape("{") <> glob_source(rest)
    end
  end

  defp glob_source("[" <> rest) do
    case String.split(rest, "]", parts: 2) do
      [set, tail] when set != "" ->
        set =
          if String.starts_with?(set, "!"),
            do: "^" <> binary_part(set, 1, byte_size(set) - 1),
            else: set

        "[" <> set <> "]" <> glob_source(tail)

      _no_close ->
        Regex.escape("[") <> glob_source(rest)
    end
  end

  defp glob_source(<<c::utf8, rest::binary>>), do: Regex.escape(<<c::utf8>>) <> glob_source(rest)
end
