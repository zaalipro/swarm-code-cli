defmodule SwarmCode.Daemon.Service.ConversationExport do
  @moduledoc """
  Where a conversation's Markdown file goes, for `/export` and the /sessions page.

  Without a path: `~/Downloads` (or the `:export_dir` setting) when there is one, else
  the project's folder, as `<title>_<date>.md`. A named file is inside the project. A
  file that exists is never written over: the new one takes the next free number.
  """
  alias SwarmCode.Domain.{AtomicFile, Tools}
  alias SwarmCode.Domain.Conversations.{Conversation, Export}

  @doc "Writes the whole conversation (its project loaded) and answers the file's path."
  @spec write(Conversation.t(), String.t() | nil) :: {:ok, String.t()} | {:error, term()}
  def write(conversation, path \\ nil) do
    with {:ok, root, file} <- target(conversation, path) do
      text = Export.to_markdown(conversation.id)

      with {:ok, file} <- reserve(file) do
        case AtomicFile.replace(root, file, text) do
          :ok ->
            {:ok, file}

          error ->
            File.rm(file)
            error
        end
      end
    end
  end

  # Two exports at once would find the same name free: the file is made here, empty,
  # by the one that gets the name.
  defp reserve(path) do
    file = free(path)

    case File.open(file, [:write, :exclusive], fn _file -> :ok end) do
      {:ok, :ok} -> {:ok, file}
      {:error, :eexist} -> reserve(path)
      error -> error
    end
  end

  defp target(conversation, nil) do
    downloads =
      Application.get_env(:swarm_code_daemon, :export_dir) ||
        if home = System.user_home(), do: Path.join(home, "Downloads")

    root =
      if downloads && File.dir?(downloads), do: downloads, else: conversation.project.root_path

    # Writing would make the folder of a removed project again.
    if File.dir?(root),
      do: {:ok, root, Path.join(root, file_name(conversation))},
      else: {:error, :enoent}
  end

  defp target(conversation, path) do
    root = conversation.project.root_path
    expanded = Path.expand(path, root)

    expanded =
      if File.dir?(expanded), do: Path.join(expanded, file_name(conversation)), else: expanded

    if Tools.Path.confined?(root, Path.dirname(expanded)) and
         Path.extname(expanded) in [".md", ".markdown", ".txt"] do
      with :ok <- File.mkdir_p(Path.dirname(expanded)), do: {:ok, root, expanded}
    else
      {:error, :invalid_argument}
    end
  end

  defp file_name(conversation) do
    slug =
      (conversation.title || "untitled")
      |> String.downcase()
      |> String.replace(~r/[^\w]+/u, "-")
      |> String.trim("-")
      |> String.slice(0, 60)

    "#{if slug == "", do: "conversation", else: slug}_#{Date.to_iso8601(Date.utc_today())}.md"
  end

  defp free(path) do
    numbered =
      Stream.map(Stream.iterate(2, &(&1 + 1)), fn n ->
        "#{Path.rootname(path)}-#{n}#{Path.extname(path)}"
      end)

    [path] |> Stream.concat(numbered) |> Enum.find(&match?({:error, _}, File.lstat(&1)))
  end
end
