defmodule SwarmCode.Domain.Tools.FileOps do
  @moduledoc """
  spec 66 T12: renaming and deleting a file as confined, checkpointed `:write`
  tool calls (`move_file`, `delete_file`) instead of a `run_command` with `mv`
  or `rm`, which is a different permission class, is not confined to the project
  root, and leaves no rewind point behind.

  Both tools live in one module; each `Tools.Tool` implementation is a submodule.
  """

  alias SwarmCode.Domain.Checkpoints
  alias SwarmCode.Domain.Tools.Path

  @doc false
  # The shared guard: no write without a rewind point (spec 55 T16 / spec 60 T26).
  #
  # spec 74 BUGS-3: every path's snapshot must be restorable. A binary, non-UTF-8 or
  # over-2 MB file is refused before anything changes on disk — a rewind of its move deleted
  # both copies, and a rewind of its delete restored nothing, both without a word.
  #
  # pass 78 fix R9: the rows are reserved for `fun` (the last checks and the rename/unlink) and
  # the ones this call inserted go again when `fun` refuses or fails. A file that became a
  # symbolic link after its content was snapshotted was refused, correctly, but its row stayed:
  # a later rewind then wrote the old bytes through the link into another file.
  @spec with_checkpoints(map(), [String.t()], (-> :ok | {:error, String.t()})) ::
          :ok | {:error, String.t()}
  def with_checkpoints(ctx, paths, fun) do
    root = ctx.project_root

    case Checkpoints.with_edit_snapshots(ctx, paths, fun, require_restorable: true) do
      :ok ->
        :ok

      {:error, {:checkpoint, {:unrestorable, path}}} ->
        {:error,
         "#{Path.relative(root, path)} is binary or over 2 MB, so it cannot " <>
           "be rewound — use run_command mv/rm, which asks first"}

      {:error, {:checkpoint, reason}} ->
        {:error, Checkpoints.error_message(reason)}

      {:error, message, {:checkpoints_left, left}} ->
        {:error, message <> Checkpoints.left_note(root, left)}

      {:error, message} ->
        {:error, message}
    end
  end

  @doc false
  def resolve_pair(root, from, to) do
    with {:ok, from_abs} <- Path.resolve_write(root, from),
         {:ok, to_abs} <- Path.resolve_write(root, to) do
      {:ok, from_abs, to_abs}
    end
  end

  # pass 78 SAFE-3: checkpoints store file contents, not link identity, so a
  # final-component symlink is refused on both ends of move_file and on
  # delete_file before any snapshot is written — using lstat before File.exists?
  # or File.dir?, which follow symlinks.
  @doc false
  def validate_move_endpoints(from, from_rel, to, to_rel, overwrite?) do
    with {:ok, from_type} <- inspect_endpoint(from, from_rel, "mv"),
         {:ok, to_type} <- inspect_endpoint(to, to_rel, "mv") do
      cond do
        from_type == :missing ->
          {:error, "file not found: #{from_rel}"}

        from_type == :directory ->
          {:error,
           "move_file works on files; use run_command with mv for a directory: #{from_rel}"}

        from_type != :regular ->
          {:error, "move_file works on regular files: #{from_rel}"}

        to_type != :missing and not overwrite? ->
          {:error, "#{to_rel} already exists — pass overwrite=true to replace it"}

        to_type == :directory ->
          {:error, "#{to_rel} is a directory"}

        to_type not in [:missing, :regular] ->
          {:error, "#{to_rel} is not a regular file"}

        true ->
          :ok
      end
    end
  end

  @doc false
  def validate_delete_target(abs, rel) do
    with {:ok, type} <- inspect_endpoint(abs, rel, "rm") do
      case type do
        :regular ->
          :ok

        :directory ->
          {:error, "delete_file works on files; use run_command with rm -r for a directory"}

        :missing ->
          {:error, "file not found: #{rel}"}

        _other ->
          {:error, "delete_file works on regular files: #{rel}"}
      end
    end
  end

  defp inspect_endpoint(abs, rel, cmd) do
    case Path.final_entry_type(abs) do
      {:ok, type} ->
        {:ok, type}

      {:error, :symlink} ->
        {:error, "#{rel} is a symbolic link and cannot be rewound — use run_command with #{cmd}"}

      {:error, reason} ->
        {:error, "cannot access #{rel}: #{:file.format_error(reason)}"}
    end
  end

  defmodule MoveFile do
    @moduledoc "Rename or move a file inside the project root."
    @behaviour SwarmCode.Domain.Tools.Tool

    alias SwarmCode.Domain.Tools.FileOps
    alias SwarmCode.Domain.Tools.Path

    @impl true
    def name, do: "move_file"

    @impl true
    def description,
      do:
        "Rename or move a file inside the project root. Both paths are relative to the " <>
          "project root; the destination must not exist unless overwrite is true, and its " <>
          "parent directories are created. The file's previous location is snapshotted, so " <>
          "the move can be rewound; binary files, files over 2 MB, and symbolic links cannot " <>
          "be rewound and are refused. Use this instead of run_command with mv."

    @impl true
    def parameters do
      %{
        "type" => "object",
        "properties" => %{
          "from" => %{"type" => "string", "description" => "Existing path, relative to the root"},
          "to" => %{"type" => "string", "description" => "New path, relative to the root"},
          "overwrite" => %{"type" => "boolean", "description" => "Replace an existing target"}
        },
        "required" => ["from", "to"]
      }
    end

    @impl true
    def permission(_args), do: :write

    # spec 66 T20
    @impl true
    def parallel?, do: false

    @impl true
    def title(args),
      do:
        "move " <>
          SwarmCode.Domain.Tools.arg_text(args["from"] || "") <>
          " → " <> SwarmCode.Domain.Tools.arg_text(args["to"] || "")

    @impl true
    def run(args, ctx, progress) do
      root = ctx.project_root
      overwrite? = args["overwrite"] == true

      with {:ok, from, to} <- FileOps.resolve_pair(root, args["from"], args["to"]),
           from_rel = Path.relative(root, from),
           to_rel = Path.relative(root, to),
           :ok <- FileOps.validate_move_endpoints(from, from_rel, to, to_rel, overwrite?) do
        move(ctx, from, to, from_rel, to_rel, overwrite?, progress)
      end
    end

    defp move(ctx, from, to, from_rel, to_rel, overwrite?, progress) do
      root = ctx.project_root

      # The destination is checkpointed too, existing or not: a checkpoint of a
      # file that did not exist rewinds by deleting it again, which is exactly
      # what undoing a move needs.
      # spec 74 BUGS-3: both ends must be restorable — the source so the file
      # comes back, an existing destination so an overwrite does too.
      # pass 78 SAFE-3: recheck parent confinement before mkdir_p and recheck
      # both endpoints' confinement and lstat entry types right before rename.
      rename = fn ->
        with {:ok, _parent} <- Path.resolve_write(root, Elixir.Path.dirname(to)),
             :ok <- SwarmCode.Domain.AtomicFile.mkdir_p(Elixir.Path.dirname(to)),
             {:ok, ^from, ^to} <- FileOps.resolve_pair(root, from, to),
             :ok <- FileOps.validate_move_endpoints(from, from_rel, to, to_rel, overwrite?),
             :ok <- File.rename(from, to) do
          :ok
        else
          {:error, message} when is_binary(message) -> {:error, message}
          {:error, reason} -> {:error, "cannot move #{from_rel}: #{:file.format_error(reason)}"}
        end
      end

      with :ok <- FileOps.with_checkpoints(ctx, [from, to], rename) do
        progress.(100, to_rel)
        {:ok, "moved #{from_rel} → #{to_rel}"}
      end
    end
  end

  defmodule DeleteFile do
    @moduledoc "Delete a file inside the project root."
    @behaviour SwarmCode.Domain.Tools.Tool

    alias SwarmCode.Domain.Tools.FileOps
    alias SwarmCode.Domain.Tools.Path

    @impl true
    def name, do: "delete_file"

    @impl true
    def description,
      do:
        "Delete a file inside the project root. The path is relative to the project root and " <>
          "must be a file, not a directory. The content is snapshotted first, so the delete " <>
          "can be rewound; binary files, files over 2 MB, and symbolic links cannot be " <>
          "rewound and are refused. Use this instead of run_command with rm."

    @impl true
    def parameters do
      %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string", "description" => "Path relative to the project root"}
        },
        "required" => ["path"]
      }
    end

    @impl true
    def permission(_args), do: :write

    # spec 66 T20
    @impl true
    def parallel?, do: false

    @impl true
    def title(args), do: "delete " <> SwarmCode.Domain.Tools.arg_text(args["path"] || "")

    @impl true
    def run(args, ctx, progress) do
      root = ctx.project_root

      with {:ok, abs} <- Path.resolve_write(root, args["path"]),
           rel = Path.relative(root, abs),
           :ok <- FileOps.validate_delete_target(abs, rel) do
        delete(ctx, abs, rel, progress)
      end
    end

    defp delete(ctx, abs, rel, progress) do
      root = ctx.project_root

      size =
        case File.lstat(abs) do
          {:ok, %{size: size}} -> size
          _error -> 0
        end

      # pass 78 SAFE-3: recheck confinement and lstat entry type right before rm.
      unlink = fn ->
        with {:ok, ^abs} <- Path.resolve_write(root, abs),
             :ok <- FileOps.validate_delete_target(abs, rel),
             :ok <- File.rm(abs) do
          :ok
        else
          {:error, message} when is_binary(message) -> {:error, message}
          {:error, reason} -> {:error, "cannot delete #{rel}: #{:file.format_error(reason)}"}
        end
      end

      with :ok <- FileOps.with_checkpoints(ctx, [abs], unlink) do
        progress.(100, rel)
        {:ok, "deleted #{rel} (#{size} bytes)"}
      end
    end
  end
end
