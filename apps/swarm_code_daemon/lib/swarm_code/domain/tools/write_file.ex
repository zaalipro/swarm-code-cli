defmodule SwarmCode.Domain.Tools.WriteFile do
  @moduledoc "Create or overwrite a file."
  @behaviour SwarmCode.Domain.Tools.Tool

  alias SwarmCode.Domain.AtomicFile
  alias SwarmCode.Domain.Tools.Path

  @impl true
  def name, do: "write_file"

  @impl true
  def description,
    do:
      "Create or overwrite a file with the given content (creates parent directories). " <>
        "The previous content is snapshotted so the turn can be rewound; snapshots of files " <>
        "over 2 MB or not UTF-8 cannot be rewound."

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{"type" => "string", "description" => "Path relative to the project root"},
        "content" => %{"type" => "string", "description" => "Full file content"}
      },
      "required" => ["path", "content"]
    }
  end

  @impl true
  def permission(_args), do: :write

  # spec 66 T20: two writes in one model response are run one after the other.
  @impl true
  def parallel?, do: false

  @impl true
  def title(args), do: "write " <> SwarmCode.Domain.Tools.arg_text(args["path"] || "")

  @impl true
  def run(args, ctx, progress) do
    content = args["content"]

    if not is_binary(content) do
      {:error, "write_file requires a string content argument"}
    else
      # spec 66 T11: `.git/`, `.swarm_code/` and `.claude/` are read-only to tools.
      with {:ok, abs} <- Path.resolve_write(ctx.project_root, args["path"]) do
        rel = Path.relative(ctx.project_root, abs)
        progress.(50, "writing")

        # spec 55 T16 (55a A17): no checkpoint, no write — and failed writes release
        # their reserved snapshot so a later rewind cannot delete a future file.
        case SwarmCode.Domain.Checkpoints.with_edit_snapshots(ctx, [abs], fn ->
               # Spec 32 §1: temp beside the target, then rename. A write that fails
               # halfway used to leave the file truncated.
               case AtomicFile.replace(ctx.project_root, abs, content, mode(ctx, abs)) do
                 :ok ->
                   progress.(100, "#{byte_size(content)} bytes")
                   {:ok, "wrote #{byte_size(content)} bytes to #{rel}"}

                 {:error, reason} ->
                   {:error, "cannot write #{rel}: #{AtomicFile.format_error(reason)}"}
               end
             end) do
          {:ok, message} ->
            {:ok, message}

          {:error, {:checkpoint, reason}} ->
            {:error, SwarmCode.Domain.Checkpoints.error_message(reason)}

          {:error, message} ->
            {:error, message}
        end
      end
    end
  end

  # A new file of the user's project gets the user's normal permissions. One that was deleted
  # before comes back private, since a rewind writes its old text into it.
  defp mode(ctx, abs) do
    if not File.exists?(abs) and SwarmCode.Domain.Checkpoints.holds_text?(ctx, abs),
      do: [],
      else: [new_mode: :user]
  end
end
