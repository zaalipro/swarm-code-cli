defmodule SwarmCode.Domain.Tools.IntegrateAgent do
  @moduledoc "Merges an isolated sub-agent's branch back into the working project."
  @behaviour SwarmCode.Domain.Tools.Tool

  alias SwarmCode.Domain.{Checkpoints, Conversations, Git}
  alias SwarmCode.Domain.Engine.{Isolation, RunServer}
  alias SwarmCode.Domain.Engine.Isolation.{Clone, Merged}
  alias SwarmCode.Domain.Projects.Workspace
  alias SwarmCode.Domain.Tools.Path, as: SafePath

  @impl true
  def name, do: "integrate_agent"

  @impl true
  def description,
    do:
      "Merge the git branch of a sub-agent that worked in an isolated worktree into the " <>
        "current project. Use the branch name reported when the sub-agent finished. The work " <>
        "is staged in the project, not committed, unless the answer says otherwise."

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "branch" => %{"type" => "string", "description" => "The sub-agent's branch name"}
      },
      "required" => ["branch"]
    }
  end

  @impl true
  def permission(_args), do: :write

  # spec 66 T20: a merge into the working tree runs alone.
  @impl true
  def parallel?, do: false

  @impl true
  def title(args), do: "integrate " <> SwarmCode.Domain.Tools.arg_text(args["branch"] || "")

  @impl true
  def run(args, ctx, progress) do
    branch = to_string(args["branch"])

    # Spec 51 §5.2: a nested sub runs with its own worktree as `project_root`;
    # the worktrees live under the project's root, so that is what the node is
    # validated (and cleaned) against. The merge itself stays where the caller
    # works. The branch may also belong to an earlier run of the conversation
    # (a resumed swarm integrating what the old attempt left).
    root = confinement_root(ctx)

    with {:ok, branch} <- Git.validate_revision(branch),
         %{} = node <-
           Conversations.unintegrated_run_branch(ctx.run_id, branch) ||
             Conversations.unintegrated_branch(ctx[:conversation_id], ctx[:project_id], branch),
         :ok <- validate_node(root, node) do
      progress.(nil, "merging " <> branch)

      # spec 72 D4: try delta-patch apply before falling back to merge.
      opts = [checkpoint: ctx, say: &progress.(nil, &1)]

      result =
        case try_delta_patch(root, ctx.project_root, node, opts) do
          :no_delta -> do_merge(ctx.project_root, root, node, opts)
          applied -> applied
        end

      with {:ok, message} <- result do
        cleanup(root, node)
        progress.(100, "merged")
        {:ok, message}
      end
    else
      {:error, message} -> {:error, message}
      nil -> {:error, "no unintegrated agent branch #{branch} belongs to this run"}
    end
  end

  defp confinement_root(ctx) do
    case ctx[:project_id] && SwarmCode.Domain.Projects.get(ctx.project_id) do
      %{root_path: root} when is_binary(root) and root != "" -> root
      _other -> ctx.project_root
    end
  end

  @doc """
  Checks that a node's worktree is one of ours before anything is removed.

  Spec 32 §4: cleanup used to look the branch up globally and remove whatever
  `workspace_path` it found. A worktree lives under `<project>/.swarm_code/
  worktrees/<something>` and nowhere else.
  """
  @spec validate_node(String.t(), map()) :: :ok | {:error, String.t()}
  def validate_node(root, %{workspace_path: path}) when is_binary(path) and path != "" do
    worktrees = Workspace.worktrees_dir(root)

    if path != worktrees and SafePath.confined?(worktrees, path),
      do: :ok,
      else: {:error, "that agent's worktree is not inside this project"}
  end

  # An agent that never got a worktree has nothing to remove, which is fine.
  def validate_node(_root, %{}), do: :ok

  @doc "Removes this node's worktree, deletes its branch and marks that node integrated."
  @spec cleanup(String.t(), map()) :: :ok | {:error, String.t()}
  def cleanup(root, %{branch: branch} = node) do
    with :ok <- validate_node(root, node) do
      # spec 72 D5 / R2 — spec 73 T72: the one cleanup path, shared with the
      # RunServer's run-end sweep (marker, clone export, removal, prune). The
      # branch is already integrated here, so a clone whose export fails is
      # still removed: nothing in it is the only copy any more.
      case Isolation.cleanup(root, node) do
        :ok -> :ok
        {:error, _reason} -> File.rm_rf(node.workspace_path)
      end

      if is_binary(branch) and branch != "", do: Git.branch_delete(root, branch)
      # spec 72 R2: the applied delta patch has nothing left to say.
      File.rm_rf(delta_dir(root, node))
      Conversations.mark_node_integrated(node.id)

      # The worker's run goes by its own copy of the row, and would report the folder that was
      # just removed as lost work when it ends. A cast: nobody waits, and a run that is over
      # hears nothing.
      if run_id = Map.get(node, :run_id),
        do: RunServer.update_node(run_id, node.id, %{integrated: true})

      :ok
    end
  end

  defp last_line(text) do
    text |> to_string() |> String.split("\n") |> Enum.reject(&(&1 == "")) |> List.last() ||
      "unknown error"
  end

  # spec 72 D4: try to apply the delta patch if available.
  defp try_delta_patch(root, project_root, %{branch: branch} = node, opts) do
    delta_path = Path.join(delta_dir(root, node), "delta.patch")

    with {:ok, %{type: :regular, size: size}} when size > 0 <- File.stat(delta_path) do
      case stage(root, project_root, node, delta_path, opts) do
        {:ok, words} ->
          {:ok, "merged #{branch} (delta patch): #{node_stat(project_root, node)}#{words}"}

        {:error, :already_applied} ->
          {:ok, "#{branch} already integrated (no-op)"}

        {:error, {:checkpoint, reason}} ->
          {:error, "could not merge #{branch}: " <> Checkpoints.error_message(reason)}

        {:error, _reason} ->
          # Fall through to the standard merge path.
          :no_delta
      end
    else
      _none -> :no_delta
    end
  end

  # Applies a worker's patch to `target` and, once it is there, keeps it for the workers the run
  # starts later: they start from the last commit, which does not have it.
  defp stage(root, target, node, file, opts) do
    undoable(root, target, node, {:patch, file}, opts, fn ->
      case Git.apply_file(target, file) do
        :ok ->
          {:ok, " — staged in the project, not committed" <> keep(root, target, node, file, opts)}

        # It can be there and not be committed as well.
        {:error, :already_applied} = there ->
          keep(root, target, node, file, opts)
          there

        {:error, _reason} = error ->
          error
      end
    end)
  end

  # Runs `merge`, which answers what to add to the sentence about it, with the files it changes
  # saved first, so that a rewind undoes it. What a rewind will not undo is said before the merge
  # and after it.
  defp undoable(root, target, node, change, opts, merge) do
    Merged.locked(target, fn ->
      changed = Git.changed_paths(target, change)
      ctx = opts[:checkpoint] || %{}

      with :ok <- in_folder(target, node, change, changed) do
        Checkpoints.with_merge_snapshots(ctx, root, target, node.branch, changed, fn lost ->
          note = Checkpoints.lost_note(lost)
          if note != "" and opts[:say], do: opts[:say].(note)

          with {:ok, words} <- merge.(),
               do: {:ok, if(note == "", do: words, else: words <> ". " <> note)}
        end)
      end
    end)
  end

  # Names in the sentence about files that are not in the project.
  @named 20

  # A project can be a folder of its repository, and a worker's copy is the whole repository. No
  # tool writes outside the folder that the user opened, so nothing is merged there either; the
  # branch stays, and the rest of it is not taken for all of the work. Who wants it all the same
  # is told how to merge it without us.
  defp in_folder(target, node, change, changed) do
    case {Git.prefix(target), changed} do
      {"", _changed} ->
        :ok

      {folder, {:ok, %{cut?: false, changes: changes}}} ->
        case for(%{path: path} <- changes, not String.starts_with?(path, folder), do: path) do
          [] ->
            :ok

          paths ->
            {names, more} = paths |> Enum.sort() |> Enum.split(@named)
            more = if more == [], do: "", else: " and #{length(more)} more"

            {:error,
             "it changes files outside the project folder: " <>
               Enum.map_join(names, ", ", &String.replace_invalid/1) <>
               more <> by_hand(target, node, change)}
        end

      _cut_or_unknown ->
        {:error,
         "its files could not all be listed, and some may be outside the project folder" <>
           by_hand(target, node, change)}
    end
  end

  # A command that merges the branch. Only one that starts from a commit of the project can be
  # merged as a commit, and only while nothing is staged.
  defp by_hand(target, node, change) do
    command =
      if match?({:merge, nil, _branch}, change) and not Git.staged?(target),
        do: "git merge --no-ff --no-edit #{node.branch}",
        else: "git diff --binary #{own_range(node)} | git apply --3way"

    ". Nothing was merged, and the branch stays as it is. To merge all of it by hand, run this " <>
      "in #{Git.top(target)}: #{command}"
  end

  defp keep(root, target, node, file, opts) do
    run_id = opts[:checkpoint][:run_id]

    # A run that is over starts no more workers.
    if is_binary(run_id) and GenServer.whereis(RunServer.via(run_id)) do
      case Merged.record(root, run_id, target, file, %{agent: node.name, branch: node.branch}) do
        :ok ->
          ""

        _not_kept ->
          "; sub-agents you start before it is committed do not have it, so tell them what " <>
            "they need to know"
      end
    else
      ""
    end
  end

  defp do_merge(project_root, root, %{branch: branch} = node, opts) do
    # spec 72 R2: a clone's branch is in the clone's own .git until it is
    # fetched over — without this the merge fallback never found it. spec 73
    # T73: a failed fetch is the answer, not a merge of whatever older copy
    # the project holds.
    export =
      case node do
        %{workspace_path: path} when is_binary(path) and path != "" ->
          if Clone.clone_dir?(path),
            do: Clone.export_branch(project_root, path, branch),
            else: :ok

        _other ->
          :ok
      end

    with {:export, :ok} <- {:export, export},
         {:ok, message} <- merge_branch(root, project_root, node, opts) do
      {:ok, message}
    else
      {:export, {:error, reason}} ->
        {:error, "could not fetch #{branch} from its clone: " <> last_line(reason)}

      {:error, {:conflicts, paths}} ->
        {:error, "conflicts in: #{Enum.join(paths, ", ")} — resolve manually"}

      {:error, reason} ->
        {:error, "could not merge #{branch}: " <> reason}
    end
  end

  @doc """
  Merges the branch of `node` into `target`, a folder of the project at `root`: the sentence that
  says what was done, or why nothing was.

  It is a merge commit when git can make one. Git makes none while anything is staged, and work
  that was merged as a patch is staged until the user commits it: the worker's own changes are
  then applied beside it, staged as well. And the branch of a worker that started from such work
  has it below its own, so only its own changes are taken, as a commit.

  Options: `checkpoint`, the context whose run and conversation a rewind of this merge belongs to
  (its run is also the one whose later workers have to start from the result); `say`, a function
  that is given, before anything changes, what a rewind will not undo; and `beside_staged: false`,
  which refuses a branch that starts from a commit of the project while something is staged, for
  a workflow, which counts on commits.
  """
  @spec merge_branch(String.t(), String.t(), map(), keyword()) ::
          {:ok, String.t()} | {:error, String.t() | {:conflicts, [String.t()]}}
  def merge_branch(root, target, node, opts \\ []),
    do: Merged.locked(target, fn -> do_merge_branch(root, target, node, opts) end)

  defp do_merge_branch(root, target, %{branch: branch} = node, opts) do
    stat = node_stat(target, node)
    base = base_sha(node)
    from_project? = base == nil or Git.in_history?(target, base)
    beside? = not from_project? or Keyword.get(opts, :beside_staged, true)

    result =
      cond do
        beside? and Git.staged?(target) ->
          stage_branch(root, target, node, opts)

        from_project? ->
          commit(root, target, node, nil, opts, fn -> Git.merge(target, branch) end)

        true ->
          commit(root, target, node, base, opts, fn -> Git.merge_own(target, base, branch) end)
      end

    case result do
      {:ok, words} -> {:ok, "merged #{branch}: #{stat}#{words}"}
      {:error, {:conflicts, paths}} -> {:error, {:conflicts, paths}}
      {:error, {:checkpoint, reason}} -> {:error, Checkpoints.error_message(reason)}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  defp commit(root, target, node, base, opts, merge) do
    undoable(root, target, node, {:merge, base, node.branch}, opts, fn ->
      with {:ok, _out} <- merge.(), do: {:ok, ""}
    end)
  end

  defp stage_branch(root, target, %{branch: branch} = node, opts) do
    with {:ok, base} <- start_of(target, node) do
      Git.with_branch_patch(target, base, branch, fn file ->
        case stage(root, target, node, file, opts) do
          {:error, :already_applied} -> {:ok, " — the project has all of it already"}
          other -> other
        end
      end)
    end
  end

  defp start_of(target, node) do
    case base_sha(node) do
      nil -> Git.merge_base(target, node.branch)
      base -> {:ok, base}
    end
  end

  defp base_sha(%{base_sha: base}) when is_binary(base) and base != "", do: base
  defp base_sha(_node), do: nil

  # What the worker itself changed: the numbers of its report, or git's.
  defp node_stat(_target, %{changes_stat: stat}) when is_binary(stat) and stat != "", do: stat

  defp node_stat(target, node) do
    case Git.diff_stat(target, base: own_range(node)) do
      {"", _files} -> "no changes"
      {stat, _files} -> stat
    end
  end

  defp own_range(node),
    do: if(base = base_sha(node), do: "#{base}..#{node.branch}", else: "HEAD...#{node.branch}")

  # Why git refused, in one line. The files in its way are the lines that start with a tab; the
  # last line of such an answer only says that it stopped.
  defp refusal(reason) do
    case for "\t" <> file <- String.split(reason, "\n"), do: String.trim(file) do
      [] -> last_line(reason)
      files -> "uncommitted changes are in the way: " <> Enum.join(files, ", ")
    end
  end

  # spec 72 F2: where RunServer persisted this node's delta patch — spec 73
  # T60: the layout comes from `SwarmCode.Domain.Engine.Isolation`, the writer's side.
  defp delta_dir(root, %{id: id}) when is_binary(id),
    do: Isolation.delta_dir(root, id)

  defp delta_dir(root, _node), do: Path.join([root, ".swarm_code", "isolation", "unknown"])
end
