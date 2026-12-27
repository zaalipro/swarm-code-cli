defmodule SwarmCode.Domain.Checkpoints do
  @moduledoc """
  File snapshots taken right before an agent writes, so a turn can be rewound.

  One row per (run, file write): the content the file had before. `nil` means the
  file did not exist yet, so restoring deletes it again.
  """
  import Ecto.Query, warn: false

  require Logger

  alias SwarmCode.Domain.AtomicFile
  alias SwarmCode.Domain.Checkpoints.Checkpoint
  alias SwarmCode.Domain.Conversations
  alias SwarmCode.Domain.Conversations.{Conversation, Node, Run}
  alias SwarmCode.Domain.Engine.CrashReport
  alias SwarmCode.Domain.Git
  alias SwarmCode.Domain.Projects.{Project, Workspace}
  alias SwarmCode.Domain.Repo
  alias SwarmCode.Domain.Tools.Path, as: SafePath

  # Spec 32 §2: a checkpoint id arrives from the browser, and a rewind writes
  # files. Both the row and its target have to belong to the conversation the
  # user is looking at.
  @foreign "That checkpoint does not belong to this conversation."

  # Anything bigger is recorded but not restorable — we will not keep megabytes
  # of file content in SQLite.
  @max_bytes 2_000_000

  # spec 74 BUGS-3: why a path was left alone by a rewind.
  @unrestorable_reason "binary or over 2 MB"
  @only_copy "kept: the moved copy of a file whose snapshot is binary or over 2 MB"

  # What is kept of one merge, all in one place. A merge can bring in a whole vendored folder: the
  # rows are one insert a file, and a list of more files is one nobody reads. The text of a merge
  # is kept in the database for as long as the conversation, so it gets ten of the largest files
  # that are kept at all; a merge of source code is a hundredth of that.
  @merge_files 2_000
  @merge_bytes 10 * @max_bytes

  # What the row of a file says in the place of its text, and what a rewind says about it. A row
  # with none of these is binary or too large.
  @marks %{
    "[link]" => "a link or a submodule",
    "[limit]" => "more text than is kept of one merge",
    "[mode]" => "its permissions",
    "[moved]" => @only_copy,
    "[files]" => "more than #{@merge_files} files",
    "[no list]" => "git could not list its files"
  }

  # Why a file is left alone whose place a link has taken: its text would go where the link leads.
  @linked "a merge has put a link in its place"

  # Names in a sentence about files that are left as they are.
  @named 20

  # pass 78 SAFE-6: bounded per-run lock over `SwarmCode.Domain.Registry` so snapshot
  # lookup, insertion, and failed-write cleanup serialize within a run.
  @run_lock_timeout_ms 30_000
  @run_lock_poll_ms 5

  @doc """
  Records the current content of `abs_path` for the run in `ctx`. A no-op when
  the context belongs to no conversation (direct tool calls in tests). `run_id`
  is optional: a manual edit from the Changes tab has no run of its own.
  """
  # spec 60 T26: every failure is an error — the callers write nothing without a
  # rewind point. Only "no run and no conversation in `ctx`" is still `:ok`.
  #
  # spec 74 BUGS-3: with `require_restorable: true` a file that could not be
  # rewound (binary, not UTF-8, over 2 MB) is `{:error, :unrestorable}` and no
  # row is written — `move_file`/`delete_file` refuse it before anything
  # changes on disk, instead of leaving a rewind that deletes both copies. The
  # run's existing row for the path decides when there is one, and the check
  # runs with no conversation too (a direct tool call).
  @spec snapshot(map(), String.t(), keyword()) ::
          :ok | {:error, :unrestorable | :database_busy | :invalid_checkpoint | term()}
  def snapshot(ctx, abs_path, opts \\ []) do
    run_id = Map.get(ctx, :run_id)
    require? = Keyword.get(opts, :require_restorable, false)

    case with_run_lock(run_id, fn -> do_snapshot(ctx, run_id, abs_path, require?) end) do
      {:error, :lock_timeout} -> {:error, :database_busy}
      other -> other
    end
  rescue
    e -> {:error, e}
  end

  defp do_snapshot(ctx, run_id, abs_path, require?) do
    case Repo.retry(:checkpoint, fn -> conversation_id(ctx, run_id) end) do
      {:error, :database_busy} ->
        {:error, :database_busy}

      conversation_id when is_binary(conversation_id) ->
        # Spec 51 §1.4: only the oldest snapshot per (run, path) is ever restored
        # (`dedupe/1`, `restore_run/2`), so a second write of the same file in
        # the same run records nothing — 84 % of the checkpoint bytes in the
        # measured database were these duplicates. A manual edit from the
        # Changes tab (`run_id` nil) keeps one row per write.
        case Repo.retry(:checkpoint, fn -> existing_restorable(run_id, abs_path) end) do
          {:error, :database_busy} -> {:error, :database_busy}
          nil -> insert(conversation_id, ctx, abs_path, read(abs_path), require?)
          false when require? -> {:error, :unrestorable}
          _recorded -> :ok
        end

      _none ->
        if require? and not elem(read(abs_path), 1), do: {:error, :unrestorable}, else: :ok
    end
  end

  @doc """
  Reserves checkpoints for `abs_paths` in one short transaction under the run's
  lock, runs `fun`, and deletes any rows newly inserted by this call if
  publication fails or raises (pass 78 SAFE-6 / SAFE-5).

  `fun` returns:
  - `:ok` or `{:ok, value}` — keep every reserved checkpoint and return it
  - `{:error, reason}` — delete every newly inserted row and return `{:error, reason}`
  - `{:error, reason, %{keep_paths: paths}}` — keep newly inserted rows for
    `paths` (files that remained modified after a rollback conflict), delete the
    rest, and return `{:error, reason}`

  Pre-existing rows for `(run_id, path)` are reused and never deleted. When
  checkpoint reservation itself fails, `fun` is not called and
  `{:error, {:checkpoint, reason}}` is returned.

  pass 78 fix R9: `require_restorable: true` (`move_file`, `delete_file`) refuses a path whose
  snapshot could not be rewound, as `snapshot/3` does: nothing is reserved, `fun` is not called
  and the result is `{:error, {:checkpoint, {:unrestorable, path}}}`.
  """
  @spec with_edit_snapshots(map(), [String.t()], (-> term()), keyword()) :: term()
  def with_edit_snapshots(ctx, abs_paths, fun, opts \\ [])
      when is_map(ctx) and is_list(abs_paths) and is_function(fun, 0) do
    run_id = Map.get(ctx, :run_id)
    paths = Enum.uniq(abs_paths)
    require? = Keyword.get(opts, :require_restorable, false)

    case with_run_lock(run_id, fn ->
           case reserve_snapshots(ctx, paths, require?) do
             {:ok, inserted} -> run_with_reserved(run_id, inserted, fun)
             {:error, reason} -> {:error, {:checkpoint, reason}}
           end
         end) do
      {:error, :lock_timeout} -> {:error, {:checkpoint, :database_busy}}
      result -> result
    end
  end

  defp reserve_snapshots(_ctx, [], _require?), do: {:ok, []}

  defp reserve_snapshots(ctx, paths, require?) do
    run_id = Map.get(ctx, :run_id)

    case Repo.retry(:checkpoint, fn -> conversation_id(ctx, run_id) end) do
      {:error, :database_busy} ->
        {:error, :database_busy}

      conversation_id when is_binary(conversation_id) ->
        # Read file preimages before opening the SQLite transaction or retry loop.
        captured = Map.new(paths, &{&1, read(&1)})
        insert_batch(conversation_id, ctx, run_id, paths, captured, require?)

      _none ->
        # spec 74 BUGS-3: the check runs with no conversation too (a direct tool call).
        case require? && Enum.find(paths, &(not elem(read(&1), 1))) do
          path when is_binary(path) -> {:error, {:unrestorable, path}}
          _none -> {:ok, []}
        end
    end
  rescue
    e -> {:error, e}
  end

  defp insert_batch(conversation_id, ctx, run_id, paths, captured, require?) do
    case Repo.retry(:checkpoint, fn ->
           Repo.transaction(fn ->
             existing = existing_paths(run_id, paths)
             timestamp = now()

             paths
             |> Enum.reduce([], fn abs_path, acc ->
               case existing do
                 # The run's existing row for the path decides when there is one.
                 %{^abs_path => restorable?} ->
                   if require? and not restorable?,
                     do: Repo.rollback({:unrestorable, abs_path}),
                     else: acc

                 _not_recorded ->
                   {content, restorable?} = Map.fetch!(captured, abs_path)
                   if require? and not restorable?, do: Repo.rollback({:unrestorable, abs_path})

                   case build_changeset(
                          conversation_id,
                          ctx,
                          abs_path,
                          content,
                          restorable?,
                          timestamp
                        )
                        |> Repo.insert() do
                     {:ok, row} -> [%{id: row.id, path: abs_path} | acc]
                     {:error, %Ecto.Changeset{}} -> Repo.rollback(:invalid_checkpoint)
                   end
               end
             end)
             |> Enum.reverse()
           end)
         end) do
      {:error, :database_busy} -> {:error, :database_busy}
      {:ok, inserted} -> {:ok, inserted}
      {:error, :invalid_checkpoint} -> {:error, :invalid_checkpoint}
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_with_reserved(run_id, inserted, fun) do
    case fun.() do
      :ok ->
        :ok

      {:ok, _value} = ok ->
        ok

      {:error, reason, %{keep_paths: keep_paths}} ->
        run_id |> cleanup_snapshots(inserted, MapSet.new(keep_paths)) |> left({:error, reason})

      {:error, _reason} = error ->
        run_id |> cleanup_snapshots(inserted, MapSet.new()) |> left(error)

      other ->
        cleanup_snapshots(run_id, inserted, MapSet.new())
        other
    end
  catch
    kind, reason ->
      cleanup_snapshots(run_id, inserted, MapSet.new())
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp left(:ok, error), do: error
  defp left({:left, paths}, {:error, reason}), do: {:error, reason, {:checkpoints_left, paths}}

  @doc """
  pass 78 fix R10: what a tool result adds when the write failed and the checkpoints reserved
  for it could not be removed either (`{:error, reason, {:checkpoints_left, paths}}`).
  """
  @spec left_note(String.t(), [String.t()]) :: String.t()
  def left_note(root, paths) do
    files = Enum.map_join(paths, ", ", &SwarmCode.Domain.Tools.Path.relative(root, &1))

    "; the rewind point recorded for this write could not be removed (database busy), so " <>
      "rewinding this turn would put back the content these files have now: #{files}"
  end

  defp cleanup_snapshots(_run_id, [], _keep_paths), do: :ok

  defp cleanup_snapshots(run_id, inserted, keep_paths) do
    dropped = Enum.reject(inserted, &MapSet.member?(keep_paths, &1.path))
    ids = Enum.map(dropped, & &1.id)

    # pass 78 fix R10: a delete the database refused used to pass for a clean rollback. The
    # rows then stay in the run's rewind set although their files were not changed, so the
    # failure is named (run and paths), never dropped.
    outcome =
      try do
        if ids == [],
          do: :ok,
          else:
            Repo.retry(:checkpoint, fn ->
              Repo.delete_all(from(c in Checkpoint, where: c.id in ^ids))
            end)
      rescue
        error -> {:error, error}
      end

    case outcome do
      {:error, reason} ->
        Logger.error(
          "swarm_code: the checkpoints of a write that did not happen could not be removed " <>
            "(run #{run_id || "none"}, #{CrashReport.format(:exit, reason)}); " <>
            "a rewind of this run would restore: #{Enum.map_join(dropped, ", ", & &1.path)}"
        )

        {:left, Enum.map(dropped, & &1.path)}

      _deleted ->
        :ok
    end
  end

  @doc """
  Records the files a merge is about to change in the project at `root` and runs `fun`, which
  makes the change. `changed` is `Git.changed_paths/2`'s answer, `target` the folder that is
  merged into, `name` what is merged.

  `fun` is given what a rewind will not be able to undo, as `{path, reason}`, so that it is said
  before anything changes. When it answers an error (or raises) the rows are removed again.

  Unlike `with_edit_snapshots/4` it reads one file after another, and the run's lock is not held
  while `fun` runs: git can take longer than the #{div(@run_lock_timeout_ms, 1_000)} s that a
  parallel write of the same run waits for it. Such a write may count on a row of this merge, so
  only the rows of files that are as they were go again.

  Nothing is recorded without a conversation, and nothing for a merge into an agent's own copy of
  the project, which a rewind of the project has nothing to do with.
  """
  @spec with_merge_snapshots(
          map(),
          String.t(),
          String.t(),
          String.t(),
          {:ok, map()} | {:error, term()},
          ([{String.t(), String.t()}] -> result)
        ) :: result | {:error, {:checkpoint, term()}}
        when result: term()
  def with_merge_snapshots(ctx, root, target, name, changed, fun) do
    run_id = Map.get(ctx, :run_id)

    with false <- copy?(root, target),
         id when is_binary(id) <- Repo.retry(:checkpoint, fn -> conversation_id(ctx, run_id) end) do
      ctx = Map.put(ctx, :conversation_id, id)

      case with_run_lock(run_id, fn -> reserve_merge(ctx, root, name, changed) end) do
        {:ok, rows, lost} -> run_merge(run_id, rows, fn -> fun.(lost) end)
        {:error, :lock_timeout} -> {:error, {:checkpoint, :database_busy}}
        {:error, reason} -> {:error, {:checkpoint, reason}}
      end
    else
      {:error, :database_busy} -> {:error, {:checkpoint, :database_busy}}
      _nothing_to_record -> fun.([])
    end
  end

  # True for a folder or a file in an agent's own copy of the project.
  defp copy?(root, path),
    do: SafePath.inside?(Path.expand(Workspace.worktrees_dir(root)), Path.expand(path))

  defp run_merge(run_id, rows, fun) do
    case fun.() do
      {:error, _reason} = error ->
        drop_merge(run_id, rows)
        error

      done ->
        done
    end
  catch
    kind, reason ->
      drop_merge(run_id, rows)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # A row that has to stay is harmless: it holds what its file holds now, or held before a write
  # of the same run changed it. `cleanup_snapshots/3` logs the ones it could not remove.
  defp drop_merge(run_id, rows) do
    dropped =
      with_run_lock(run_id, fn ->
        changed = for row <- rows, changed_since?(row), into: MapSet.new(), do: row.path
        cleanup_snapshots(run_id, rows, changed)
      end)

    if dropped == {:error, :lock_timeout},
      do: Logger.error("swarm_code: #{length(rows)} rows of a merge that failed stay (run busy)")
  end

  # Nothing to compare is kept of a file that cannot be restored; its row only names it.
  defp changed_since?(%{restorable?: false}), do: false

  defp changed_since?(%{id: id, path: path}) do
    case get(id) do
      %{previous_content: nil} -> not (File.dir?(path) or gone?(path))
      %{previous_content: content} -> read(path) != {content, true}
      nil -> false
    end
  end

  # Nothing is at `path`, or there is a file where its folder was.
  defp gone?(path), do: File.lstat(path) in [{:error, :enoent}, {:error, :enotdir}]

  defp reserve_merge(ctx, root, name, {:ok, %{cut?: false, changes: changes, top: top}})
       when length(changes) <= @merge_files do
    {inside, outside} =
      changes
      |> Enum.map(&located(&1, root, top))
      # Deleted on both sides.
      |> Enum.reject(&(&1.gone? and &1.abs != nil and gone?(&1.abs)))
      |> Enum.split_with(&is_binary(&1.abs))

    outside = Enum.map(outside, &{&1.path, "outside the project folder"})

    with {:ok, acc} <- reserve_changes(ctx, name, inside),
         do: {:ok, acc.rows, Enum.reverse(acc.lost) ++ outside}
  end

  # The whole merge as one row where its files are not known or too many, so that a rewind names
  # it: there is no such file, and a row that is not restorable is never written anywhere. A link
  # still gets its own, for the files that the run changed before.
  defp reserve_merge(ctx, root, name, changed) do
    mark = if match?({:ok, _too_many}, changed), do: "[files]", else: "[no list]"
    path = Path.join(root, "merge of " <> name)

    links =
      with {:ok, %{changes: changes, top: top}} <- changed do
        for %{kind: :other} = change <- changes,
            %{abs: abs} = located <- [located(change, root, top)],
            is_binary(abs),
            do: located
      else
        _no_list -> []
      end

    with {:ok, acc} <- reserve_changes(ctx, name, Enum.take(links, @merge_files)) do
      case insert_merge_row(ctx, path, {mark, false}) do
        {:ok, row} -> {:ok, [row | acc.rows], [{"any of it", @marks[mark]}]}
        {:error, reason} -> not_reserved(ctx, name, acc.rows, reason)
      end
    end
  end

  # The old name of a renamed file comes before the new one, for which it decides. Links come
  # last: a row that is older than the one of a link was made without that link (`behind_link?/2`).
  defp reserve_changes(ctx, name, changes) do
    none = %{rows: [], lost: [], bytes: 0, kept: %{}}

    changes
    |> Enum.sort_by(&{&1.kind == :other, is_binary(&1.from)})
    |> Enum.reduce_while({:ok, none}, fn change, {:ok, acc} ->
      case reserve_change(ctx, change, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, not_reserved(ctx, name, acc.rows, reason)}
        {:error, reason, acc} -> {:halt, not_reserved(ctx, name, acc.rows, reason)}
      end
    end)
  end

  defp not_reserved(ctx, name, rows, reason) do
    Logger.warning("swarm_code: no rewind point for the merge of #{name}, so it was not made")
    cleanup_snapshots(ctx[:run_id], rows, MapSet.new())
    {:error, reason}
  end

  # Paths are the repository's, and the project can be a folder of it. A link is in the project
  # when its folder is, wherever it leads.
  defp located(change, root, top) do
    root = Path.expand(root)
    place = &(top |> Path.join(&1) |> Path.expand())
    abs = place.(change.path)

    inside? =
      SafePath.inside?(root, Path.dirname(abs)) and SafePath.confined?(root, Path.dirname(abs))

    Map.merge(change, %{
      abs: if(inside?, do: abs),
      from: if(change.from, do: place.(change.from)),
      path: if(inside?, do: SafePath.relative(root, abs), else: change.path)
    })
  end

  defp reserve_change(ctx, change, acc) do
    case Repo.retry(:checkpoint, fn -> existing_row(ctx[:run_id], change.abs) end) do
      {:error, :database_busy} = busy ->
        busy

      nil ->
        {content, restorable?} = snapshot = snapshot_of(change, acc)

        with {:ok, row} <- insert_merge_row(ctx, change.abs, snapshot) do
          size = if restorable?, do: byte_size(content || ""), else: 0
          acc = %{acc | rows: [row | acc.rows], bytes: acc.bytes + size}
          left = if restorable?, do: left_mark(change, content)
          reserve_left(ctx, change, snapshot, left, acc)
        end

      # The run's oldest row for the path decides, as for every other write. It does not know of
      # a link that is put there now.
      %{restorable: restorable?, mark: content} ->
        left = if restorable? or change.kind == :other, do: left_mark(change, content)
        reserve_left(ctx, change, {content, restorable?}, left, acc)
    end
  end

  # What a rewind will leave of a change is said before the merge, and a row for it says it again
  # when the turn is rewound: the row with the file's text cannot.
  defp reserve_left(ctx, change, {content, restorable?}, left, acc) do
    mark = if restorable?, do: left, else: content
    lost = if mark, do: [{change.path, mark_reason(mark)} | acc.lost], else: acc.lost
    acc = %{acc | kept: Map.put(acc.kept, change.abs, restorable?), lost: lost}

    case left && insert_merge_row(ctx, change.abs, {left, false}) do
      nil -> {:ok, acc}
      {:ok, row} -> {:ok, %{acc | rows: [row | acc.rows]}}
      {:error, reason} -> {:error, reason, acc}
    end
  end

  defp left_mark(%{kind: :other}, _content), do: "[link]"
  # New in this run: a rewind removes it.
  defp left_mark(_change, nil), do: nil

  defp left_mark(change, _content) do
    # A file that comes back is not executable, and one that stays keeps the mode it has.
    if change.mode? or (change.gone? and executable?(change.abs)), do: "[mode]"
  end

  defp executable?(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _other -> false
    end
  end

  defp snapshot_of(%{kind: :other}, _acc), do: {"[link]", false}

  defp snapshot_of(%{abs: path} = change, acc) do
    case File.lstat(path) do
      # A new file: a rewind removes it, unless it is all that is left of one that is not kept.
      {:error, reason} when reason in [:enoent, :enotdir] ->
        if Map.get(acc.kept, change.from, is_nil(change.from)),
          do: {nil, true},
          else: {"[moved]", false}

      {:ok, %{type: :directory}} ->
        {nil, true}

      {:ok, %{type: :regular, size: size}} when size > @max_bytes ->
        {"[too large]", false}

      {:ok, %{type: :regular}} ->
        case read(path) do
          {content, true}
          when is_binary(content) and acc.bytes + byte_size(content) > @merge_bytes ->
            {"[limit]", false}

          {content, true} ->
            {content, true}

          _binary_or_unreadable ->
            {"[unreadable]", false}
        end

      _link_or_other ->
        {"[link]", false}
    end
  end

  defp existing_row(run_id, abs_path) when is_binary(run_id) do
    Repo.one(
      from(c in Checkpoint,
        where: c.run_id == ^run_id and c.path == ^abs_path,
        order_by: [asc: c.inserted_at, asc: c.id],
        limit: 1,
        select: %{
          restorable: c.restorable,
          mark: fragment("substr(?, 1, 16)", c.previous_content)
        }
      )
    )
  end

  defp existing_row(_run_id, _abs_path), do: nil

  # A row that cannot be restored names no operation: a new file of the operation that has one
  # counts as the moved copy of it (`plan_restore/1`), and a merge has many files.
  defp insert_merge_row(ctx, path, {content, restorable?}) do
    ctx = if restorable?, do: ctx, else: Map.delete(ctx, :node_id)

    case Repo.retry(:checkpoint, fn ->
           ctx.conversation_id
           |> build_changeset(ctx, path, content, restorable?, now())
           |> Repo.insert()
         end) do
      {:ok, row} -> {:ok, %{id: row.id, path: path, restorable?: restorable?}}
      {:error, :database_busy} -> {:error, :database_busy}
      {:error, %Ecto.Changeset{}} -> {:error, :invalid_checkpoint}
    end
  end

  defp mark_reason(mark), do: Map.get(@marks, mark, @unrestorable_reason)

  @doc "What a merge says when a rewind cannot undo all of it; `\"\"` when it can."
  @spec lost_note([{String.t(), String.t()}]) :: String.t()
  def lost_note([]), do: ""

  def lost_note(lost) do
    "A rewind cannot undo all of it: " <>
      Enum.map_join(capped(lost), ", ", fn {path, reason} -> "#{path} (#{reason})" end)
  end

  # The first names, and one entry for the rest.
  defp capped(named) do
    case Enum.split(named, @named) do
      {first, []} -> first
      {first, rest} -> first ++ [{"#{length(rest)} more", "not listed"}]
    end
  end

  defp with_run_lock(run_id, fun) when is_binary(run_id) do
    if Process.whereis(SwarmCode.Domain.Registry) do
      key = {:checkpoint_run, run_id}
      deadline = System.monotonic_time(:millisecond) + @run_lock_timeout_ms
      acquire_run_lock(key, deadline, fun)
    else
      fun.()
    end
  end

  defp with_run_lock(_run_id, fun), do: fun.()

  defp acquire_run_lock(key, deadline, fun) do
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
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, :lock_timeout}
        else
          ref = Process.monitor(holder)

          receive do
            {:DOWN, ^ref, :process, ^holder, _reason} -> :ok
          after
            @run_lock_poll_ms -> Process.demonitor(ref, [:flush])
          end

          acquire_run_lock(key, deadline, fun)
        end
    end
  end

  @doc "A `snapshot/2` failure as the sentence a tool result or a flash shows (spec 60 T26)."
  @spec error_message(term()) :: String.t()
  def error_message(:database_busy), do: "could not record a checkpoint — retry"
  def error_message(reason) when is_binary(reason), do: reason

  def error_message(e) when is_exception(e),
    do: "could not record a checkpoint (#{Exception.message(e)}) — the file was not changed"

  def error_message(other),
    do: "could not record a checkpoint (#{inspect(other)}) — the file was not changed"

  @doc """
  Whether a checkpoint of any conversation holds old text of `abs_path`. A rewind puts it into
  the file that is there then, whose mode it takes, and no snapshot says which mode the old file
  had: one that was deleted and is written again must not become readable by others. Like
  `snapshot/3`, nothing is looked up for a direct call, which belongs to no run or conversation.
  """
  @spec holds_text?(map(), String.t()) :: boolean()
  def holds_text?(ctx, abs_path) do
    held =
      if Map.get(ctx, :conversation_id) || Map.get(ctx, :run_id) do
        Repo.retry(:checkpoint, fn ->
          Repo.exists?(
            from(c in Checkpoint,
              where: c.path == ^abs_path and c.restorable and not is_nil(c.previous_content)
            )
          )
        end)
      else
        false
      end

    # Not known counts as held.
    held != false
  end

  # The run's row for the path — its `restorable` flag — or nil when the run
  # has none (or there is no run: a manual edit keeps one row per write).
  defp existing_restorable(run_id, abs_path) when is_binary(run_id) do
    Repo.one(
      from(c in Checkpoint,
        where: c.run_id == ^run_id and c.path == ^abs_path,
        order_by: [asc: c.inserted_at, asc: c.id],
        select: c.restorable,
        limit: 1
      )
    )
  end

  defp existing_restorable(_run_id, _abs_path), do: nil

  # path => restorable of the rows the run already has (`existing_restorable/2`, in one query).
  defp existing_paths(run_id, paths) when is_binary(run_id) and paths != [] do
    from(c in Checkpoint,
      where: c.run_id == ^run_id and c.path in ^paths,
      order_by: [desc: c.inserted_at, desc: c.id],
      select: {c.path, c.restorable}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp existing_paths(_run_id, _paths), do: %{}

  defp insert(_conversation_id, _ctx, _abs_path, {_content, false}, true = _require?),
    do: {:error, :unrestorable}

  defp insert(conversation_id, ctx, abs_path, {content, restorable?}, _require?) do
    # spec 55 T16 (55a A17): a busy database refuses the write instead of
    # letting the file go without a rewind point.
    case SwarmCode.Domain.Repo.retry(:checkpoint, fn ->
           build_changeset(conversation_id, ctx, abs_path, content, restorable?, now())
           |> Repo.insert()
         end) do
      {:error, :database_busy} -> {:error, :database_busy}
      {:ok, _} -> :ok
      # spec 60 T26
      {:error, %Ecto.Changeset{}} -> {:error, :invalid_checkpoint}
    end
  end

  defp build_changeset(conversation_id, ctx, abs_path, content, restorable?, timestamp) do
    # spec 68 T3: ownership IDs set via put_change from trusted context.
    # pass 78 SAFE-2: previous_content is set via put_change so "", whitespace,
    # and nil ("did not exist") remain distinct without cast/3's empty trimming.
    %Checkpoint{}
    |> Checkpoint.changeset(%{
      path: abs_path,
      restorable: restorable?,
      inserted_at: timestamp
    })
    |> Ecto.Changeset.put_change(:previous_content, content)
    |> Ecto.Changeset.put_change(:conversation_id, conversation_id)
    |> Ecto.Changeset.put_change(:run_id, Map.get(ctx, :run_id))
    |> Ecto.Changeset.put_change(:node_id, Map.get(ctx, :node_id))
    |> Checkpoint.validate()
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)

  defp conversation_id(ctx, run_id) do
    case Map.get(ctx, :conversation_id) do
      id when is_binary(id) ->
        id

      _ when is_binary(run_id) ->
        Repo.one(from(r in Run, where: r.id == ^run_id, select: r.conversation_id))

      _ ->
        nil
    end
  end

  defp read(path) do
    case File.stat(path) do
      {:ok, %{size: size}} when size > @max_bytes ->
        {"[too large]", false}

      {:ok, _} ->
        case File.read(path) do
          {:ok, content} -> {content, String.valid?(content)}
          _ -> {"[unreadable]", false}
        end

      _ ->
        {nil, true}
    end
  end

  # Spec 51 §1.3: a listing is read for its paths, dates and `restorable`; the
  # content (up to @max_bytes a row) is loaded per row at restore time. The
  # `previous_content` column survives as a marker only — "" for "had content",
  # nil for "the file was new" — so the Changes tab's "new" badge keeps working
  # without a byte of the snapshot leaving the database.
  @listing [:id, :conversation_id, :run_id, :node_id, :path, :restorable, :inserted_at]

  # Without what agents wrote in their own copies of the project: their work is in the project
  # once it was merged, and the rows of the merge are those files. A rewind has nothing to do
  # with a copy, which is gone when its run is over.
  defp in_project(query),
    do:
      from([c, project: p] in with_project(query),
        where: fragment("coalesce(instr(?, ? || ?), 0) <> 1", c.path, p.root_path, ^copies())
      )

  defp in_copies(query),
    do:
      from([c, project: p] in with_project(query),
        where: fragment("instr(?, ? || ?) = 1", c.path, p.root_path, ^copies())
      )

  defp with_project(query) do
    from(c in query,
      left_join: v in Conversation,
      on: v.id == c.conversation_id,
      left_join: p in Project,
      as: :project,
      on: p.id == v.project_id
    )
  end

  defp copies, do: "/" <> Workspace.worktrees_dir("") <> "/"

  defp listing(query) do
    from(c in query,
      select: struct(c, ^@listing),
      select_merge: %{
        previous_content:
          fragment("CASE WHEN ? IS NULL THEN NULL ELSE '' END", c.previous_content)
      }
    )
  end

  @doc "Checkpoints of `run_id`, newest first — without their content (spec 51 §1.3)."
  def for_run(run_id) do
    from(c in Checkpoint, where: c.run_id == ^run_id, order_by: [desc: c.inserted_at])
    |> listing()
    |> Repo.all()
  end

  @doc "One checkpoint with its content, or nil."
  def get(id), do: Repo.get(Checkpoint, id)

  # ------------------------------------------------------------------ T32: what a run changed

  # 200 files and 2 MB of content: the Changes pane is a list to read, not an
  # archive, and a swarm run that rewrote a vendored directory must not pull
  # 60 MB of SQLite into a LiveView's assigns.
  @run_diff_files 200
  @run_diff_bytes 2_000_000
  # Above this many lines a file is counted by line frequency rather than by
  # `List.myers_difference/2`, which is O(ND) and not worth it for a minified
  # bundle or a lock file.
  @myers_lines 20_000

  @doc """
  What a run changed, from its own checkpoints (spec 67 T32 / G45).

  `[%{path, before, after, added, removed}]`, `before`/`after` nil when the file
  did not exist on that side. The Changes pane recomputes from live git, so
  after `git_commit` it shows nothing and an old run's diff was unrecoverable —
  while every before-content has been in this table the whole time. The after
  side is the next checkpoint of the same path in the conversation (what the
  file held when the *next* run first touched it) and, when there is none, what
  is on disk now.

  Capped at #{@run_diff_files} files and #{@run_diff_bytes} bytes of content,
  with a trailing `%{omitted: n}` marker when either bites. `[]` for a run with
  no checkpoints, so a caller can fall back to git.
  """
  @spec run_diff(String.t() | nil) :: [map()]
  def run_diff(run_id) when is_binary(run_id) do
    # spec 73 T68: the query is limited to the files that can be shown — every
    # row's content was loaded (500 files × up to 2 MB) to show 200. The
    # omitted marker comes from a count of distinct paths, so the output is
    # what it was.
    rows =
      from(c in Checkpoint,
        where: c.run_id == ^run_id,
        order_by: [asc: c.inserted_at, asc: c.id],
        limit: @run_diff_files,
        select: %{
          path: c.path,
          previous_content: c.previous_content,
          restorable: c.restorable,
          inserted_at: c.inserted_at,
          conversation_id: c.conversation_id
        }
      )
      |> in_project()
      |> Repo.all()
      # `snapshot/2` keeps only the oldest row per (run, path) already; this is
      # the belt for rows written before spec 51 §1.4.
      |> Enum.uniq_by(& &1.path)

    case rows do
      [] -> []
      rows -> build_run_diff(rows, distinct_paths(run_id, rows))
    end
  rescue
    Ecto.Query.CastError -> []
  end

  def run_diff(_run_id), do: []

  @doc """
  One path's `run_diff/1` entry (spec 74 EFFICIENCY-55): the oldest checkpoint
  of `path` in the run, diffed by the same rules — nil when the run never
  touched it. Showing one file of a finished run no longer builds the whole
  run's diff; a file past `run_diff/1`'s page now shows too.
  """
  @spec run_file_diff(String.t(), String.t()) :: map() | nil
  def run_file_diff(run_id, path) when is_binary(run_id) and is_binary(path) do
    from(c in Checkpoint,
      where: c.run_id == ^run_id and c.path == ^path,
      order_by: [asc: c.inserted_at, asc: c.id],
      limit: 1,
      select: %{
        path: c.path,
        previous_content: c.previous_content,
        restorable: c.restorable,
        inserted_at: c.inserted_at,
        conversation_id: c.conversation_id
      }
    )
    |> Repo.one()
    |> case do
      nil -> nil
      row -> diff_entry(row, next_contents([row]))
    end
  rescue
    Ecto.Query.CastError -> nil
  end

  def run_file_diff(_run_id, _path), do: nil

  # Only a page that may have been cut needs the count.
  defp distinct_paths(_run_id, rows) when length(rows) < @run_diff_files, do: length(rows)

  defp distinct_paths(run_id, _rows) do
    from(c in Checkpoint, where: c.run_id == ^run_id, select: count(c.path, :distinct))
    |> in_project()
    |> Repo.one()
  end

  defp build_run_diff(shown, total) do
    nexts = next_contents(shown)

    entries =
      shown
      |> Enum.reduce_while({[], 0}, fn row, {acc, bytes} ->
        entry = diff_entry(row, nexts)
        size = byte_size(entry.before || "") + byte_size(entry.after || "")

        if acc != [] and bytes + size > @run_diff_bytes,
          do: {:halt, {acc, bytes}},
          else: {:cont, {[entry | acc], bytes + size}}
      end)
      |> elem(0)
      |> Enum.reverse()

    case total - length(entries) do
      0 -> entries
      omitted -> entries ++ [%{omitted: omitted}]
    end
  end

  defp diff_entry(row, nexts) do
    before = content(row)
    after_ = after_content(row, nexts)
    {added, removed} = counts(before, after_)

    %{path: row.path, before: before, after: after_, added: added, removed: removed}
  end

  # A row recorded as unrestorable holds a marker ("[too large]"), never the
  # file: counting its lines would be a lie, so it reads as "no content".
  defp content(%{restorable: false}), do: nil
  defp content(%{previous_content: content}), do: content

  # The content the file had when the run was over: the next checkpoint of the
  # same path in this conversation recorded exactly that, and when there is none
  # the file on disk still holds it — a `git commit` in between changes neither.
  defp after_content(row, nexts) do
    case Map.fetch(nexts, row.path) do
      {:ok, content} -> content
      :error -> disk_content(row.path)
    end
  end

  defp disk_content(path) do
    case File.stat(path) do
      {:ok, %{size: size}} when size > @max_bytes ->
        nil

      {:ok, _stat} ->
        case File.read(path) do
          {:ok, content} -> if String.valid?(content), do: content
          _error -> nil
        end

      _missing ->
        nil
    end
  end

  # spec 73 T68: the later snapshots are listed by id, path and time first;
  # the content is fetched for exactly the one row per path that is the
  # "after" side — a conversation with 30 later turns on the same paths
  # loaded thirty contents per file to use one.
  defp next_contents([]), do: %{}

  defp next_contents([%{conversation_id: conversation_id} | _] = rows) do
    paths = Enum.map(rows, & &1.path)
    oldest = rows |> Enum.map(& &1.inserted_at) |> Enum.min(DateTime)

    later =
      from(c in Checkpoint,
        where:
          c.conversation_id == ^conversation_id and c.path in ^paths and
            c.inserted_at > ^oldest and c.restorable == true,
        order_by: [asc: c.inserted_at, asc: c.id],
        select: %{id: c.id, path: c.path, at: c.inserted_at}
      )
      |> Repo.all()
      |> Enum.group_by(& &1.path)

    chosen =
      for row <- rows,
          next =
            Enum.find(
              Map.get(later, row.path, []),
              &(DateTime.compare(&1.at, row.inserted_at) == :gt)
            ),
          do: {next.id, row.path}

    case chosen do
      [] ->
        %{}

      chosen ->
        ids = Enum.map(chosen, &elem(&1, 0))

        contents =
          from(c in Checkpoint, where: c.id in ^ids, select: {c.id, c.previous_content})
          |> Repo.all()
          |> Map.new()

        Map.new(chosen, fn {id, path} -> {path, Map.get(contents, id)} end)
    end
  end

  defp counts(before, after_) do
    b = lines(before)
    a = lines(after_)

    if length(b) + length(a) > @myers_lines, do: rough_counts(b, a), else: myers_counts(b, a)
  end

  defp lines(nil), do: []
  defp lines(""), do: []
  defp lines(text), do: String.split(text, "\n")

  defp myers_counts(b, a) do
    b
    |> List.myers_difference(a)
    |> Enum.reduce({0, 0}, fn
      {:ins, lines}, {added, removed} -> {added + length(lines), removed}
      {:del, lines}, {added, removed} -> {added, removed + length(lines)}
      {:eq, _lines}, acc -> acc
    end)
  end

  # Line frequencies: a line that is in the new file more often than in the old
  # one counts as added, and the other way round. It is what `diff` would say
  # for a file whose lines are mostly unique, and it is O(n).
  defp rough_counts(b, a) do
    before_freq = Enum.frequencies(b)
    after_freq = Enum.frequencies(a)

    added =
      Enum.reduce(after_freq, 0, fn {line, n}, sum ->
        sum + max(n - Map.get(before_freq, line, 0), 0)
      end)

    removed =
      Enum.reduce(before_freq, 0, fn {line, n}, sum ->
        sum + max(n - Map.get(after_freq, line, 0), 0)
      end)

    {added, removed}
  end

  @doc """
  The conversation's checkpoints grouped by run, newest turn first:
  `[%{run_id, turn, prompt, at, files: [checkpoint]}]`. Only the project's own files count: a
  turn whose agents wrote in their own copies alone changed nothing that a rewind could restore.
  """
  @spec for_conversation(String.t(), [map()] | nil) :: [map()]
  def for_conversation(conversation_id, runs \\ nil)

  def for_conversation(conversation_id, runs) do
    checkpoints =
      from(c in Checkpoint,
        where: c.conversation_id == ^conversation_id,
        order_by: [desc: c.inserted_at]
      )
      |> in_project()
      |> listing()
      |> Repo.all()

    # spec 74 EFFICIENCY-32: the runs the caller holds, and none read at all
    # when there is nothing to list.
    runs =
      cond do
        checkpoints == [] -> []
        is_list(runs) -> runs
        true -> Conversations.list_runs(conversation_id)
      end

    turns =
      runs
      |> Enum.sort_by(& &1.started_at, DateTime)
      |> Enum.with_index(1)
      |> Map.new(fn {r, i} -> {r.id, {i, r}} end)

    checkpoints
    |> Enum.group_by(& &1.run_id)
    |> Enum.map(fn {run_id, files} ->
      {turn, run} = Map.get(turns, run_id, {0, nil})

      %{
        run_id: run_id,
        turn: turn,
        prompt: run && run.prompt,
        at: List.last(files) && List.last(files).inserted_at,
        # spec 74 BUGS-38: the manual saves of the Changes tab (no run) keep the
        # newest row per path, so their Restore undoes the latest save; a
        # turn keeps its oldest, which takes the file back to the turn's start.
        files: if(is_nil(run_id), do: Enum.uniq_by(files, & &1.path), else: dedupe(files))
      }
    end)
    |> Enum.sort_by(& &1.turn, :desc)
  end

  # One row per path (the oldest snapshot of that path in the run is the one that
  # takes the file back to where the turn started).
  defp dedupe(files) do
    files
    |> Enum.reverse()
    |> Enum.uniq_by(& &1.path)
    |> Enum.reverse()
  end

  @doc """
  Restores one file to the content recorded in `checkpoint_id`.

  The checkpoint must belong to `conversation_id`, and its target must still be
  inside that conversation's project. What is staged of the file goes back with it
  (`with_index/3`).
  """
  #
  # spec 74 BUGS-3: a delete-on-restore row (the file did not exist) whose
  # operation also recorded an unrestorable row is the destination of a move
  # of a binary or oversized file — deleting it would delete the only copy, so
  # it is refused by name.
  @spec restore_one(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def restore_one(conversation_id, checkpoint_id) do
    with {:ok, root} <- project_root(conversation_id),
         {:ok, checkpoint} <- own(conversation_id, checkpoint_id),
         :ok <- not_in_copy(root, checkpoint),
         :ok <- not_behind_link(root, checkpoint),
         :ok <- not_only_copy(root, checkpoint) do
      {result, _staged} =
        with_index(root, [checkpoint], fn -> apply_checkpoint(root, checkpoint) end)

      result
    end
  end

  # Runs `restore`, which puts the files of `rows` back, and answers its result and how many of
  # them went back in git's index as well: those that were staged exactly as they were on disk.
  # A merge beside staged work leaves its files so, and git merges into them again only while
  # they are. Anything else that is staged is the user's, and is left alone. The files are what
  # counts: a git that fails here leaves the index as it is.
  defp with_index(root, rows, restore) do
    top = Git.top(root)

    names =
      for %{path: path} <- rows, SafePath.inside?(top, path), do: Path.relative_to(path, top)

    staged = Git.staged_as_on_disk(top, names)
    result = restore.()
    {result, if(Git.stage_from_disk(top, staged) == :ok, do: length(staged), else: 0)}
  end

  defp not_in_copy(root, %Checkpoint{path: path}) do
    if copy?(root, path),
      do:
        {:error,
         "that file is in an agent's own copy of the project, so there is nothing to restore " <>
           "in the project"},
      else: :ok
  end

  defp not_behind_link(root, checkpoint) do
    if checkpoint.conversation_id |> merged_links() |> behind_link?(checkpoint),
      do: {:error, "cannot restore #{relative(root, checkpoint.path)}: " <> @linked},
      else: :ok
  end

  # The links that merges have put into the project and that are there now, and when.
  defp merged_links(conversation_id) do
    from(c in Checkpoint,
      where: c.conversation_id == ^conversation_id,
      where: c.restorable == false and c.previous_content == "[link]",
      select: {c.path, c.inserted_at}
    )
    |> Repo.all()
    |> Enum.filter(fn {path, _at} -> match?({:ok, _target}, File.read_link(path)) end)
  end

  # Whether the file of a row is a link now, or in a folder that is one, and was not when the row
  # was made. A link that was there already is written through, as the run itself wrote.
  defp behind_link?(links, %{path: path, inserted_at: made}) do
    Enum.any?(links, fn {link, at} ->
      SafePath.inside?(link, path) and DateTime.compare(at, made) != :lt
    end)
  end

  defp not_only_copy(root, %Checkpoint{previous_content: nil, node_id: node_id} = checkpoint)
       when is_binary(node_id) do
    if Repo.exists?(
         from(c in Checkpoint, where: c.node_id == ^node_id and c.restorable == false)
       ),
       do:
         {:error,
          "#{relative(root, checkpoint.path)} is the moved copy of a file whose snapshot is " <>
            "binary or over 2 MB — restoring it would delete the only copy"},
       else: :ok
  end

  defp not_only_copy(_root, _checkpoint), do: :ok

  @doc "The conversation's own checkpoint, or the exact ownership error."
  @spec own(String.t(), String.t()) :: {:ok, Checkpoint.t()} | {:error, String.t()}
  def own(conversation_id, checkpoint_id) when is_binary(checkpoint_id) do
    case Repo.get_by(Checkpoint, id: checkpoint_id, conversation_id: conversation_id) do
      nil ->
        {:error, @foreign}

      %Checkpoint{restorable: false, previous_content: mark} when is_map_key(@marks, mark) ->
        {:error, "this cannot be restored: " <> @marks[mark]}

      %Checkpoint{restorable: false} ->
        {:error,
         "this file is binary or too large (over 2 MB), so its snapshot cannot be restored"}

      checkpoint ->
        {:ok, checkpoint}
    end
  rescue
    # A malformed id is a foreign id.
    Ecto.Query.CastError -> {:error, @foreign}
  end

  def own(_conversation_id, _checkpoint_id), do: {:error, @foreign}

  defp project_root(conversation_id) do
    with %{project_id: project_id} when is_binary(project_id) <-
           Conversations.get(conversation_id),
         %{root_path: root} when is_binary(root) <- SwarmCode.Domain.Projects.get(project_id) do
      {:ok, root}
    else
      _other -> {:error, @foreign}
    end
  end

  # Spec 51 §1.3: the listing carried no content; the row is read here, and one
  # deleted since the listing (a cleanup, another window) says so.
  defp apply_checkpoint(_root, nil), do: {:error, "the snapshot was deleted"}

  defp apply_checkpoint(root, %Checkpoint{previous_content: nil, path: path}) do
    case AtomicFile.remove(root, path) do
      :ok ->
        {:ok, path}

      {:error, reason} ->
        # The new file is gone when a folder is there: it had taken the folder's place, and an
        # earlier rewind has put the files of that back. So it is when its folder is a file.
        if reason == :enotdir or match?({:ok, %{type: :directory}}, File.lstat(path)),
          do: {:ok, path},
          else: {:error, restore_error(root, path, reason)}
    end
  end

  # A file that is still there keeps its mode. A deleted one comes back private: the snapshot
  # has no mode, and the file may have been one that nobody else could read.
  defp apply_checkpoint(root, %Checkpoint{previous_content: content, path: path}) do
    case AtomicFile.replace(root, path, content) do
      :ok -> {:ok, path}
      {:error, reason} -> {:error, restore_error(root, path, reason)}
    end
  end

  # A file that has since moved out of the project is not this conversation's to
  # write, whatever the row says.
  defp restore_error(_root, _path, :outside_root), do: @foreign

  defp restore_error(root, path, reason),
    do:
      "cannot restore #{SwarmCode.Domain.Tools.Path.relative(root, path)}: #{AtomicFile.format_error(reason)}"

  @doc """
  Takes the conversation back to just before `run_id`: restores that run's
  checkpoints and every later run's, newest first, and records what happened.
  """
  @spec restore_run(String.t(), String.t()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  def restore_run(conversation_id, run_id) do
    with {:ok, %{restored: n}} <- restore_run_report(conversation_id, run_id), do: {:ok, n}
  end

  @doc """
  `restore_run/2` with what could not be restored (spec 74 BUGS-3):
  `{:ok, %{restored: n, skipped: [{relative_path, reason}], message: text}}`,
  where `message` is the sentence the chat records ("Rewound 3 file(s) to
  before turn 2; could not restore data/big.json (binary or over 2 MB).").

  What agents wrote in their own copies of the project is left alone and said (`copies`), and so
  is a merge commit: a rewind changes files and what is staged of them, never git's history.
  """
  @spec restore_run_report(String.t(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def restore_run_report(conversation_id, run_id) do
    turns = for_conversation(conversation_id)

    case Enum.find(turns, &(&1.run_id == run_id)) do
      nil ->
        if copied_files(conversation_id, [run_id]) > 0,
          do:
            {:error,
             "that turn changed files only in its agents' own copies of the project, so there " <>
               "is nothing to restore"},
          else: {:error, "unknown turn"}

      %{turn: turn} ->
        turns = Enum.filter(turns, &(&1.turn >= turn))

        # By time and not by turn: two runs can work at the same time, and a branch can be merged
        # long after the turn whose agent wrote it.
        rows = turns |> Enum.flat_map(& &1.files) |> Enum.sort_by(& &1.inserted_at, DateTime)

        with {:ok, root} <- project_root(conversation_id) do
          {restored, skipped} = plan_restore(rows, merged_links(conversation_id))
          ids = for %{run_id: id} when is_binary(id) <- turns, do: id

          left = %{
            skipped: describe_skipped(root, skipped ++ other_permissions(ids, restored)),
            copies: copied_files(conversation_id, ids),
            commits: merge_commits(root, ids)
          }

          do_rewind(conversation_id, root, restored, turn, left)
        end
    end
  end

  # The files that get their text back and not the permissions they had.
  defp other_permissions(run_ids, restored) do
    texts =
      for %{previous_content: text, path: path} <- restored,
          text != nil,
          into: MapSet.new(),
          do: path

    from(c in Checkpoint,
      where: c.run_id in ^run_ids,
      where: c.restorable == false and c.previous_content == "[mode]",
      distinct: true,
      order_by: c.path,
      select: c.path
    )
    |> Repo.all()
    |> Enum.filter(&MapSet.member?(texts, &1))
    |> Enum.map(&{&1, @marks["[mode]"]})
  end

  defp copied_files(conversation_id, run_ids) do
    from(c in Checkpoint,
      where: c.conversation_id == ^conversation_id and c.run_id in ^run_ids,
      select: count(c.path, :distinct)
    )
    |> in_copies()
    |> Repo.one()
  rescue
    Ecto.Query.CastError -> 0
  end

  # The commits that merged the work of these runs' agents; nil when none of it was merged. The
  # name of an agent's branch has the run and the agent in it, so its commit is found by its
  # message.
  defp merge_commits(root, run_ids) do
    with [_ | _] = branches <- merged_branches(run_ids),
         %DateTime{} = since <-
           Repo.one(from(r in Run, where: r.id in ^run_ids, select: min(r.started_at))),
         {:ok, commits} <- Git.merges_of(root, branches, since) do
      commits
    else
      _none -> nil
    end
  end

  # What a rewind did to git, as a sentence: `staged` files went back in its index as well. After
  # a merge also what it did not do.
  defp git_words(root, commits, staged) do
    kept =
      case commits do
        none when none in [nil, []] -> []
        [commit] -> ["the merge commit #{commit} is still in its history"]
        many -> ["the merge commits #{Enum.join(many, ", ")} are still in its history"]
      end

    still =
      cond do
        commits == nil or not Git.staged?(root) -> []
        staged == 0 -> ["what was staged is still staged"]
        true -> ["some changes are still staged"]
      end

    {did, otherwise} =
      if staged == 0,
        do: {"", ""},
        else: {" Git's index was put back for #{staged} staged file(s) as well.", " otherwise"}

    case kept ++ still do
      [] -> did
      left -> "#{did} Git was not changed#{otherwise}: #{Enum.join(left, ", and ")}."
    end
  end

  # A resumed run merges what the agents of the run before it left: its own calls name those.
  defp merged_branches(run_ids) do
    nodes =
      Repo.all(
        from(n in Node,
          where: n.run_id in ^run_ids,
          where:
            (n.kind == "agent" and n.integrated and not is_nil(n.branch)) or
              (n.op_type == "integrate_agent" and n.status == "done"),
          order_by: [desc: n.started_at],
          limit: 500,
          select: {n.branch, n.input}
        )
      )

    for {branch, input} <- nodes,
        name = branch || called_branch(input),
        is_binary(name) and name != "",
        uniq: true,
        do: name
  end

  defp called_branch(input) do
    case Jason.decode(to_string(input)) do
      {:ok, %{"branch" => branch}} -> branch
      _other -> nil
    end
  end

  # A file touched in several turns must end up with the content it had before
  # the OLDEST of them, so the earliest snapshot per path wins — and it wins
  # **before** the restorable filter (spec 74 BUGS-3): filtering first let a
  # later row of the same path stand in for an unrestorable earliest one. A
  # path whose earliest row is unrestorable is skipped, and so is a
  # delete-on-restore row of the same operation (`node_id`): that is the
  # destination of a moved binary, and deleting it deleted the only copy.
  # So is a file that `links` have taken the place of (`behind_link?/2`).
  defp plan_restore(rows, links) do
    earliest = Enum.uniq_by(rows, & &1.path)

    unrestorable_nodes =
      for %{restorable: false, node_id: node_id} when is_binary(node_id) <- rows,
          into: MapSet.new(),
          do: node_id

    Enum.reduce(earliest, {[], []}, fn row, {restored, skipped} ->
      cond do
        not row.restorable ->
          {restored, [{row.path, {:row, row.id}} | skipped]}

        behind_link?(links, row) ->
          {restored, [{row.path, @linked} | skipped]}

        is_nil(row.previous_content) and MapSet.member?(unrestorable_nodes, row.node_id) ->
          {restored, [{row.path, @only_copy} | skipped]}

        true ->
          {[row | restored], skipped}
      end
    end)
    # New files go first: one can stand where a folder was, or in a folder where a file was.
    |> then(fn {restored, skipped} ->
      {new, changed} = restored |> Enum.reverse() |> Enum.split_with(&is_nil(&1.previous_content))
      {new ++ changed, Enum.reverse(skipped)}
    end)
  end

  defp describe_skipped(root, skipped) do
    for {path, reason} <- capped(skipped) do
      case reason do
        {:row, id} -> {relative(root, path), row_reason(id)}
        words -> {relative(root, path), words}
      end
    end
  end

  defp row_reason(id) do
    from(c in Checkpoint,
      where: c.id == ^id,
      select: fragment("substr(?, 1, 16)", c.previous_content)
    )
    |> Repo.one()
    |> mark_reason()
  end

  defp relative(root, path), do: SafePath.relative(root, path)

  # Spec 32 §2: every failure used to be swallowed and the count reported as if
  # it had worked. It stops at the first one and says how far it got; retrying
  # after the cause is fixed reapplies the prefix and writes the one message.
  # Public for the spec 51 §1.3 test (a row deleted between listing and restore).
  @doc false
  def rewind(conversation_id, root, checkpoints, turn) do
    left = %{skipped: [], copies: 0, commits: nil}

    with {:ok, %{restored: n}} <- do_rewind(conversation_id, root, checkpoints, turn, left),
         do: {:ok, n}
  end

  defp do_rewind(conversation_id, root, checkpoints, turn, left) do
    # Where a file goes back to and a folder is now.
    taken =
      for %{previous_content: text, path: path} <- checkpoints,
          text != nil,
          match?({:ok, %{type: :directory}}, File.lstat(path)),
          do: path

    restore = fn ->
      Enum.reduce_while(checkpoints, {:ok, 0}, fn checkpoint, {:ok, done} ->
        case apply_checkpoint(root, Repo.get(Checkpoint, checkpoint.id)) do
          {:ok, path} ->
            if is_nil(checkpoint.previous_content), do: make_room(taken, Path.dirname(path))
            {:cont, {:ok, done + 1}}

          {:error, reason} ->
            relative = relative(root, checkpoint.path)
            {:halt, {:error, "Could not restore #{relative}: #{reason} after #{done} file(s)."}}
        end
      end)
    end

    with {{:ok, n}, staged} <- with_index(root, checkpoints, restore) do
      message = rewind_message(n, turn, left) <> git_words(root, left.commits, staged)

      Conversations.create_message(%{
        conversation_id: conversation_id,
        role: "swarm",
        content: message
      })

      {:ok, %{restored: n, skipped: left.skipped, copies: left.copies, message: message}}
    else
      {error, _staged} -> error
    end
  end

  # A folder that stands where a file goes back to, once the new files in it are gone: `rmdir`
  # removes only an empty one. No other folder is removed. It can have been there before the
  # turn, which no snapshot says.
  defp make_room(taken, dir) do
    if Enum.any?(taken, &SafePath.inside?(&1, dir)) and File.rmdir(dir) == :ok,
      do: make_room(taken, Path.dirname(dir)),
      else: :ok
  end

  defp rewind_message(n, turn, left) do
    skipped =
      case left.skipped do
        [] ->
          ""

        files ->
          names = Enum.map_join(files, ", ", fn {rel, reason} -> "#{rel} (#{reason})" end)
          "; could not restore #{names}"
      end

    copies =
      if left.copies == 0,
        do: "",
        else: "; #{left.copies} file(s) in agents' own copies of the project were left alone"

    "Rewound #{n} file(s) to before turn #{turn}#{skipped}#{copies}."
  end
end
