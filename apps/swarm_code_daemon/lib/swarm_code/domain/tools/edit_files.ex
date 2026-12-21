defmodule SwarmCode.Domain.Tools.EditFiles do
  @moduledoc """
  Apply exact-match edits across several files in one all-or-nothing call.
  # spec 70 C5
  """
  @behaviour SwarmCode.Domain.Tools.Tool

  require Logger

  alias SwarmCode.Domain.AtomicFile
  alias SwarmCode.Domain.Tools.{EditFile, Grep, Path}

  @max_size 5_000_000

  @impl true
  def name, do: "edit_files"

  @impl true
  def description,
    do:
      "Edit several files in one atomic call. Each entry names a file and " <>
        "its edits (old_string/new_string or an edits array, same format " <>
        "as edit_file). All files are checked and edited in memory first; " <>
        "if any edit in any file fails, nothing is written. Use this for " <>
        "cross-file renames and coordinated changes. Snapshots of files over " <>
        "2 MB or not UTF-8 cannot be rewound."

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "files" => %{
          "type" => "array",
          "description" => "One entry per file to edit.",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "path" => %{
                "type" => "string",
                "description" => "Path relative to the project root"
              },
              "old_string" => %{"type" => "string"},
              "new_string" => %{"type" => "string"},
              "replace_all" => %{"type" => "boolean"},
              "edits" => %{
                "type" => "array",
                "items" => %{
                  "type" => "object",
                  "properties" => %{
                    "old_string" => %{"type" => "string"},
                    "new_string" => %{"type" => "string"},
                    "replace_all" => %{"type" => "boolean"}
                  },
                  "required" => ["old_string", "new_string"]
                }
              }
            },
            "required" => ["path"]
          }
        }
      },
      "required" => ["files"]
    }
  end

  @impl true
  def permission(_args), do: :write

  # spec 70 C5: two edits of multiple files must not run concurrently.
  @impl true
  def parallel?, do: false

  @impl true
  def title(args) do
    count = if is_list(args["files"]), do: length(args["files"]), else: 0
    "edit #{count} file#{if count == 1, do: "", else: "s"}"
  end

  @impl true
  def run(args, ctx, progress), do: run(args, ctx, progress, [])

  @doc false
  def run(args, ctx, progress, opts) when is_list(opts) do
    files = args["files"]

    cond do
      not is_list(files) or files == [] ->
        {:error, "edit_files needs a non-empty files array"}

      true ->
        do_run(files, ctx, progress, opts)
    end
  end

  # spec 70 C5: validate, read, edit in memory, then write all.
  # pass 78 SAFE-6: finish all matching, duplicate-target, and size checks
  # before reserving checkpoints so rejected edits never enroll untouched files.
  # pass 78 SAFE-5: stage every replacement and rollback copy before checkpointing
  # or replacing any destination, run publication/rollback under a supervised
  # cleanup owner, stop on the first failure, roll back the committed prefix,
  # and report any rollback conflict by path.
  defp do_run(file_entries, ctx, progress, opts) do
    root = ctx.project_root

    # Phase 1: validate and edit all files in memory (no temps, no checkpoints).
    result =
      file_entries
      |> Enum.with_index(1)
      |> Enum.reduce_while({:ok, []}, fn {entry, i}, {:ok, acc} ->
        case prepare_file(entry, i, length(file_entries), root) do
          {:ok, prepared} -> {:cont, {:ok, [prepared | acc]}}
          {:error, msg} -> {:halt, {:error, msg}}
        end
      end)

    case result do
      {:error, msg} ->
        {:error, msg}

      {:ok, prepared} ->
        prepared = Enum.reverse(prepared)

        # Phase 2: deduplicate by lexical path, real path, and {dev, inode}
        # (catches symlink aliases, hardlinks, and case-folded names), then
        # verify every edited content fits under the 5 MB ceiling.
        case duplicate_target(prepared) do
          nil ->
            check_sizes_and_write(prepared, ctx, progress, opts)

          duplicate_msg ->
            {:error, duplicate_msg}
        end
    end
  end

  defp check_sizes_and_write(prepared, ctx, progress, opts) do
    case Enum.find(prepared, fn p -> byte_size(p.new_content) > @max_size end) do
      %{rel: rel, new_content: content} ->
        {:error,
         "edit would grow #{rel} past 5 MB (#{byte_size(content)} bytes) — " <>
           "use run_command with sed or perl"}

      nil ->
        # Phase 3: stage, checkpoint, publish, and roll back inside an unlinked
        # owner under CleanupSupervisor so caller death finishes rollback and
        # temp/checkpoint cleanup cleanly.
        case run_supervised_batch(prepared, ctx, opts) do
          {:ok, summary} ->
            progress.(100, "#{length(prepared)} file(s)")
            {:ok, summary}

          {:error, msg} ->
            {:error, msg}
        end
    end
  end

  defp duplicate_target(prepared) do
    prepared
    |> Enum.reduce_while({%{}, %{}, %{}}, fn item, {abs_map, real_map, id_map} ->
      prior =
        Map.get(abs_map, item.abs) ||
          Map.get(real_map, item.real_target) ||
          Map.get(id_map, item.orig_identity)

      case prior do
        nil ->
          {:cont,
           {Map.put(abs_map, item.abs, item.rel), Map.put(real_map, item.real_target, item.rel),
            Map.put(id_map, item.orig_identity, item.rel)}}

        same when same == item.rel ->
          {:halt, "#{same} appears twice in files — put both edits in one entry's edits array"}

        other ->
          {:halt,
           "#{other} and #{item.rel} resolve to the same file — put both edits in one entry's edits array"}
      end
    end)
    |> case do
      msg when is_binary(msg) -> msg
      _maps -> nil
    end
  end

  defp prepare_file(entry, index, total, root) do
    with {:ok, edits} <- parse_edits(entry, index, total),
         {:ok, abs} <- Path.resolve_write(root, entry["path"]) do
      rel = Path.relative(root, abs)

      case AtomicFile.target(root, abs) do
        {:error, reason} ->
          {:error,
           file_error(index, total, "cannot read #{rel}: #{AtomicFile.format_error(reason)}")}

        {:ok, real_target} ->
          stat_and_prepare(entry["path"], abs, rel, real_target, edits, index, total)
      end
    end
  end

  defp stat_and_prepare(input_path, abs, rel, real_target, edits, index, total) do
    case File.stat(real_target) do
      {:error, :enoent} ->
        {:error, file_error(index, total, "file not found: #{rel}")}

      {:error, reason} ->
        {:error, file_error(index, total, "cannot read #{rel}: #{reason}")}

      {:ok, %{size: size}} when size > @max_size ->
        {:error,
         file_error(
           index,
           total,
           "file too large to edit: #{rel} (#{size} bytes)"
         )}

      {:ok, %File.Stat{major_device: dev, inode: ino, mode: mode}} ->
        meta = %{
          input_path: input_path,
          abs: abs,
          rel: rel,
          real_target: real_target,
          orig_identity: {dev, ino},
          orig_mode: Bitwise.band(mode, 0o7777)
        }

        read_and_prepare(meta, edits, index, total)
    end
  end

  defp read_and_prepare(meta, edits, index, total) do
    case File.read(meta.real_target) do
      {:error, :enoent} ->
        {:error, file_error(index, total, "file not found: #{meta.rel}")}

      {:error, reason} ->
        {:error, file_error(index, total, "cannot read #{meta.rel}: #{reason}")}

      {:ok, content} ->
        if Grep.binary?(content) do
          {:error, file_error(index, total, "cannot edit a binary file: #{meta.rel}")}
        else
          apply_in_memory(meta, content, edits, index, total)
        end
    end
  end

  defp apply_in_memory(meta, content, edits, index, total) do
    case EditFile.apply_edits(content, edits, meta.rel) do
      {:ok, new_content, applied} ->
        count = Enum.sum(Enum.map(applied, & &1.count))

        {:ok,
         Map.merge(meta, %{
           original_content: content,
           new_content: new_content,
           count: count
         })}

      {:error, msg} ->
        {:error, file_error(index, total, msg)}
    end
  end

  @doc false
  # pass 78 fix R11 / R12: `edit_file` publishes through the batch's owner as a batch of one.
  # It reserved its checkpoint and renamed in the operation task: a Stop that killed the task
  # between the two left a rewind point for a file that was never changed (R11), and an edit
  # that had waited for the run's checkpoint lock published a replacement built from bytes
  # somebody had saved over in the meantime (R12). Here the owner outlives the caller, and the
  # file is compared with what the edit was computed from, under the lock, right before the
  # rename. `item` is what `prepare_file/4` builds; `{:error, message}` when nothing was written.
  @spec publish_single(map(), map(), keyword()) :: :ok | {:error, String.t()}
  def publish_single(item, ctx, opts \\ []) when is_map(item) and is_list(opts) do
    case run_supervised_batch([item], ctx, opts) do
      {:ok, _summary} -> :ok
      {:error, message} -> {:error, message}
    end
  end

  defp run_supervised_batch(prepared, ctx, opts) do
    if Process.whereis(SwarmCode.Domain.Engine.CleanupSupervisor) do
      caller = self()
      ref = make_ref()

      case Task.Supervisor.start_child(SwarmCode.Domain.Engine.CleanupSupervisor, fn ->
             run_owner(caller, ref, prepared, ctx, opts)
           end) do
        {:ok, owner_pid} ->
          owner_ref = Process.monitor(owner_pid)

          receive do
            {^ref, result} ->
              Process.demonitor(owner_ref, [:flush])
              result

            {:DOWN, ^owner_ref, :process, ^owner_pid, reason} ->
              {:error, "batch edit aborted unexpectedly: #{inspect(reason)}"}
          end

        {:error, reason} ->
          {:error, "cannot start batch edit worker: #{inspect(reason)}"}
      end
    else
      execute_batch(prepared, ctx, nil, nil, opts)
    end
  end

  defp run_owner(caller, ref, prepared, ctx, opts) do
    caller_mon = Process.monitor(caller)

    result =
      try do
        execute_batch(prepared, ctx, caller_mon, caller, opts)
      after
        Process.demonitor(caller_mon, [:flush])
      end

    send(caller, {ref, result})
    :ok
  end

  defp execute_batch(prepared, ctx, caller_mon, caller, opts) do
    root = ctx.project_root

    case stage_batch(prepared, root, caller_mon, caller) do
      {:error, :cancelled} ->
        {:error, "batch edit cancelled"}

      {:error, msg} ->
        {:error, msg}

      {:ok, staged_items} ->
        try do
          if caller_cancelled?(caller_mon, caller) do
            {:error, "batch edit cancelled"}
          else
            paths = Enum.map(staged_items, & &1.abs)

            opts = Keyword.put(opts, :run_id, Map.get(ctx, :run_id))

            case SwarmCode.Domain.Checkpoints.with_edit_snapshots(ctx, paths, fn ->
                   publish_batch(staged_items, root, caller_mon, caller, opts)
                 end) do
              {:ok, summary} ->
                {:ok, summary}

              {:error, {:checkpoint, reason}} ->
                {:error, SwarmCode.Domain.Checkpoints.error_message(reason)}

              {:error, :cancelled} ->
                {:error, "batch edit cancelled"}

              {:error, :cancelled, {:checkpoints_left, _paths}} ->
                {:error, "batch edit cancelled"}

              # pass 78 fix R10
              {:error, msg, {:checkpoints_left, left}} ->
                {:error, msg <> SwarmCode.Domain.Checkpoints.left_note(root, left)}

              {:error, msg} ->
                {:error, msg}
            end
          end
        after
          cleanup_staged_items(staged_items)
        end
    end
  end

  defp stage_batch(prepared, root, caller_mon, caller) do
    prepared
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      if caller_cancelled?(caller_mon, caller) do
        cleanup_staged_items(acc)
        {:halt, {:error, :cancelled}}
      else
        # pass 78 fix R13: the copies staged so far go when staging this one raises, too.
        staged =
          try do
            stage_one(item, root)
          catch
            kind, reason ->
              cleanup_staged_items(acc)
              :erlang.raise(kind, reason, __STACKTRACE__)
          end

        case staged do
          {:ok, staged_item} ->
            {:cont, {:ok, [staged_item | acc]}}

          {:error, msg} ->
            cleanup_staged_items(acc)
            {:halt, {:error, msg}}
        end
      end
    end)
    |> case do
      {:ok, staged} -> {:ok, Enum.reverse(staged)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stage_one(item, root) do
    with :ok <- revalidate_before_publish(item, root) do
      case AtomicFile.stage(root, item.abs, item.new_content,
             mode: item.orig_mode,
             mkdir_p: false
           ) do
        {:ok, replacement} ->
          stage_rollback(item, root, replacement)

        {:error, reason} ->
          {:error, "cannot write #{item.rel}: #{AtomicFile.format_error(reason)}"}
      end
    end
  end

  defp stage_rollback(item, _root, replacement) when replacement.target != item.real_target do
    AtomicFile.cleanup_staged(replacement)
    {:error, "#{item.rel} changed before write"}
  end

  # pass 78 fix R15: the rollback copy is the original file itself under a second name, so a
  # rollback puts back the same inode (a file with other hard links keeps them, and its mode and
  # attributes are its own). Where the filesystem has no hard links it is a copy of the bytes.
  defp stage_rollback(item, root, replacement) do
    orig_identity = item.orig_identity
    real_target = item.real_target

    staged =
      case AtomicFile.stage_link(root, item.abs) do
        {:ok, %{identity: ^orig_identity, target: ^real_target} = link} ->
          {:ok, link}

        # Another file took the name between the check and the link.
        {:ok, link} ->
          AtomicFile.cleanup_staged(link)
          :changed

        {:error, _no_hard_links} ->
          AtomicFile.stage(root, item.abs, item.original_content,
            mode: item.orig_mode,
            mkdir_p: false
          )
      end

    case staged do
      {:ok, %{target: ^real_target} = rollback} ->
        {:ok, Map.merge(item, %{replacement: replacement, rollback: rollback})}

      {:ok, rollback} ->
        AtomicFile.cleanup_staged([replacement, rollback])
        {:error, "#{item.rel} changed before write"}

      :changed ->
        AtomicFile.cleanup_staged(replacement)
        {:error, "#{item.rel} changed before write"}

      {:error, reason} ->
        AtomicFile.cleanup_staged(replacement)
        {:error, "cannot write #{item.rel}: #{AtomicFile.format_error(reason)}"}
    end
  end

  defp publish_batch(staged_items, root, caller_mon, caller, opts) do
    rename = Keyword.get(opts, :rename, &File.rename/2)

    staged_items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, committed} ->
      if caller_cancelled?(caller_mon, caller) do
        {:halt, {:cancelled, committed}}
      else
        case publish_one(item, root, rename) do
          :ok -> {:cont, {:ok, [item | committed]}}
          {:error, primary_error} -> {:halt, {:failed, primary_error, committed}}
        end
      end
    end)
    |> case do
      {:ok, committed} ->
        # pass 78 fix R14: a caller that went away during the last rename (or the only one) is
        # seen here: the loop looked only before each rename, so a batch stopped inside its
        # last one was reported as done to nobody.
        if caller_cancelled?(caller_mon, caller),
          do: rollback_and_result(:cancelled, committed, root, opts),
          else: {:ok, format_summary(staged_items)}

      {:cancelled, committed} ->
        rollback_and_result(:cancelled, committed, root, opts)

      {:failed, primary_error, committed} ->
        rollback_and_result(primary_error, committed, root, opts)
    end
  end

  defp publish_one(item, root, rename) do
    with :ok <- revalidate_before_publish(item, root),
         :ok <- AtomicFile.publish(item.replacement, rename: rename) do
      :ok
    else
      {:error, msg} when is_binary(msg) ->
        {:error, msg}

      {:error, reason} ->
        {:error, "cannot write #{item.rel}: #{AtomicFile.format_error(reason)}"}
    end
  end

  defp revalidate_before_publish(item, root) do
    abs = item.abs
    real_target = item.real_target
    {dev, ino} = item.orig_identity
    orig_mode = item.orig_mode
    orig_bytes = item.original_content

    with {:ok, ^abs} <- Path.resolve_write(root, item.input_path),
         {:ok, ^real_target} <- AtomicFile.target(root, abs),
         {:ok, %File.Stat{type: :regular, major_device: ^dev, inode: ^ino, mode: mode}} <-
           File.stat(real_target),
         true <- Bitwise.band(mode, 0o7777) == orig_mode,
         {:ok, ^orig_bytes} <- File.read(real_target) do
      :ok
    else
      _ -> {:error, "#{item.rel} changed before write"}
    end
  end

  defp rollback_and_result(:cancelled, [], _root, _opts), do: {:error, :cancelled}
  defp rollback_and_result(primary_error, [], _root, _opts), do: {:error, primary_error}

  defp rollback_and_result(failure, committed, root, opts) do
    rollback_rename = Keyword.get(opts, :rollback_rename, &File.rename/2)

    {restored_rev, conflicts_rev} =
      Enum.reduce(committed, {[], []}, fn item, {restored, conflicts} ->
        case restore_committed(item, root, rollback_rename) do
          :ok -> {[item.rel | restored], conflicts}
          {:error, why} -> {restored, [{item.abs, item.rel, why} | conflicts]}
        end
      end)

    restored = Enum.reverse(restored_rev)
    conflicts = Enum.reverse(conflicts_rev)

    case {failure, conflicts} do
      {:cancelled, []} ->
        {:error, :cancelled}

      {:cancelled, conflicts} ->
        # pass 78 fix R16: nobody is left to read this batch's result (its caller is gone), so
        # the files that could not be put back are named here. Their checkpoints are kept: the
        # run's changes still list them and a rewind restores them.
        Logger.warning(
          "swarm_code: a stopped edit of run #{opts[:run_id] || "none"} could not put back " <>
            Enum.map_join(conflicts, ", ", fn {_abs, rel, why} -> "#{rel} (#{why})" end) <>
            " — left as edited, with the checkpoints kept"
        )

        {:error, :cancelled, %{keep_paths: Enum.map(conflicts, &elem(&1, 0))}}

      {primary_error, []} ->
        {:error, "#{primary_error} (rolled back #{Enum.join(restored, ", ")})"}

      {primary_error, conflicts} ->
        conflict_text =
          Enum.map_join(conflicts, ", ", fn {_abs, rel, why} -> "#{rel} (#{why})" end)

        rolled_part =
          if restored != [],
            do: "; rolled back #{Enum.join(restored, ", ")}",
            else: ""

        message =
          "#{primary_error}#{rolled_part}; rollback conflict — left modified on disk: #{conflict_text}"

        {:error, message, %{keep_paths: Enum.map(conflicts, &elem(&1, 0))}}
    end
  end

  defp restore_committed(item, root, rollback_rename) do
    abs = item.abs
    real_target = item.real_target
    {dev, ino} = item.replacement.identity
    expected_mode = item.orig_mode
    expected_bytes = item.new_content

    with {:ok, ^abs} <- Path.resolve_write(root, item.input_path),
         {:ok, ^real_target} <- AtomicFile.target(root, abs),
         {:ok, %File.Stat{type: :regular, major_device: ^dev, inode: ^ino, mode: mode}} <-
           File.stat(real_target),
         true <- Bitwise.band(mode, 0o7777) == expected_mode,
         {:ok, ^expected_bytes} <- File.read(real_target) do
      case AtomicFile.publish(item.rollback, rename: rollback_rename) do
        :ok -> :ok
        {:error, reason} -> {:error, AtomicFile.format_error(reason)}
      end
    else
      _ -> {:error, "file changed after replacement"}
    end
  end

  defp cleanup_staged_items(items) do
    Enum.each(items, fn item ->
      AtomicFile.cleanup_staged([item[:replacement], item[:rollback]])
    end)

    :ok
  end

  defp caller_cancelled?(nil, _caller), do: false

  defp caller_cancelled?(caller_mon, caller) do
    receive do
      {:DOWN, ^caller_mon, :process, ^caller, _reason} -> true
    after
      0 -> false
    end
  end

  defp format_summary(prepared) do
    total_replacements = Enum.sum(Enum.map(prepared, & &1.count))
    count = length(prepared)

    summary =
      prepared
      |> Enum.map(fn p -> "#{p.rel} (#{p.count})" end)
      |> Enum.join(", ")

    "edited #{count} file#{if count == 1, do: "", else: "s"}" <>
      " (#{total_replacements} replacement(s)): #{summary}"
  end

  # Prefix errors with file index when there are multiple files.
  defp file_error(_, 1, msg), do: msg
  defp file_error(i, n, msg), do: "file #{i} of #{n}: #{msg}"

  # Parse edits from a file entry, same logic as EditFile.edits/1.
  defp parse_edits(entry, index, total) do
    list = entry["edits"]
    single? = is_binary(entry["old_string"]) or is_binary(entry["new_string"])

    cond do
      is_list(list) and list != [] and single? ->
        {:error, file_error(index, total, "pass either old_string/new_string or edits, not both")}

      is_list(list) and list != [] ->
        case Enum.find_index(list, &(not edit?(&1))) do
          nil ->
            {:ok, Enum.map(list, &normalise_edit/1)}

          i ->
            {:error, file_error(index, total, "edit #{i + 1}: needs old_string and new_string")}
        end

      single? and is_binary(entry["old_string"]) and is_binary(entry["new_string"]) ->
        {:ok, [normalise_edit(entry)]}

      true ->
        {:error,
         file_error(
           index,
           total,
           "each file entry needs old_string and new_string, or a non-empty edits array"
         )}
    end
  end

  defp edit?(edit),
    do: is_map(edit) and is_binary(edit["old_string"]) and is_binary(edit["new_string"])

  defp normalise_edit(edit),
    do: %{
      old: edit["old_string"],
      new: edit["new_string"],
      replace_all: edit["replace_all"] == true
    }
end
