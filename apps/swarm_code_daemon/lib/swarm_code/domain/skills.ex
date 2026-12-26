defmodule SwarmCode.Domain.Skills do
  @moduledoc """
  Skills: a folder with a `SKILL.md` and whatever assets it needs, injected into
  one agent's system prompt (spec 25 §1).

  Discovery, scope precedence and the builtin cache are the same shape as
  `SwarmCode.Domain.Workflows` on purpose — project shadows user shadows builtin — so
  there is one set of rules to learn for both.
  """

  alias SwarmCode.Domain.Projects
  alias SwarmCode.Domain.Projects.Workspace
  alias SwarmCode.Domain.Skills.Skill

  # A skill is prompt text, and prompt text is the scarcest thing an agent has.
  @asset_cap 24_000
  @prompt_cap 80_000

  # What `index/1` gives: this many skills, their whole names and one line of each. A name of
  # more than 64 bytes takes the rest from its line.
  @index_max 20
  @index_name_bytes 64
  @index_line_bytes 160
  @index_head_bytes 8_192

  @doc "Every skill visible in `project`, shadowed names removed."
  @spec list(map() | nil) :: [Skill.t()]
  def list(project \\ nil) do
    (builtins() ++
       scope_list(user_dir(), "user", nil) ++
       scope_list(project_dir(project), "project", project_root(project)))
    |> Enum.reverse()
    |> Enum.uniq_by(& &1.name)
    |> Enum.sort_by(& &1.name)
  end

  @doc "The skill `name` resolves to in `project`, or nil."
  @spec get(map() | nil, String.t()) :: Skill.t() | nil
  def get(project \\ nil, name) do
    name = to_string(name)

    # spec 60 T23: only the named skill is read, project → user → builtin (the
    # precedence `list/1` gives), and the name cannot leave the skills dir
    # (RD-2: `.` and `..` match the character class and are refused too).
    if loadable?(name) do
      Enum.find_value(
        [{project_dir(project), "project", project_root(project)}, {user_dir(), "user", nil}],
        fn {dir, scope, root} ->
          is_binary(dir) and read(Path.join(dir, name), scope, root)
        end
      ) || Enum.find(builtins(), &(&1.name == name))
    else
      nil
    end
  end

  defp loadable?(name), do: name =~ ~r/\A[A-Za-z0-9._-]+\z/ and name not in [".", ".."]

  @doc """
  What an agent is told about the skills there are: `{name, description}` of the
  project's, then of the user's, each by name, and whether there are more than the
  #{@index_max} given. The built-in ones are not in it. Only the head of each
  `SKILL.md` is read.

  Every name loads the skill that is described (`get/2`): a user's skill that a
  project's hides is left out, also when the project is not trusted and its own
  skills are therefore not named.
  """
  @spec index(map() | nil) :: {[{String.t(), String.t()}], boolean()}
  def index(project \\ nil) do
    dir = project_dir(project)
    root = project_root(project)
    own = if Projects.trusted?(project), do: heads(dir, root), else: []

    users =
      user_dir()
      |> heads(nil)
      |> Stream.reject(fn {name, _line} -> is_binary(dir) and head(dir, name, root) != nil end)

    found = own |> Stream.concat(users) |> Enum.take(@index_max + 1)
    {Enum.take(found, @index_max), length(found) > @index_max}
  end

  @doc "The built-in skills, parsed once and cached in `:persistent_term`."
  @spec builtins() :: [Skill.t()]
  def builtins do
    case :persistent_term.get({__MODULE__, :builtins}, nil) do
      nil ->
        parsed = scope_list(builtin_dir(), "builtin", nil)
        :persistent_term.put({__MODULE__, :builtins}, parsed)
        parsed

      parsed ->
        parsed
    end
  end

  @doc false
  def reset_builtins, do: :persistent_term.erase({__MODULE__, :builtins})

  def builtin_dir, do: Path.join(:code.priv_dir(:swarm_code_daemon), "skills")

  def user_dir, do: Path.join(Workspace.global_dir(), "skills")

  def project_dir(nil), do: nil
  def project_dir(%{root_path: root}), do: Path.join([root, ".swarm_code", "skills"])
  def project_dir(root) when is_binary(root), do: Path.join([root, ".swarm_code", "skills"])

  defp project_root(%{root_path: root}) when is_binary(root), do: root
  defp project_root(root) when is_binary(root), do: root
  defp project_root(_none), do: nil

  @doc """
  The skill as one block of prompt text: `SKILL.md` first, then every asset
  under its own heading. Capped, because a skill competes with the actual task.
  """
  @spec prompt(Skill.t() | nil) :: String.t()
  def prompt(nil), do: ""

  def prompt(%Skill{} = skill) do
    assets =
      Enum.map_join(skill.assets, "\n\n", fn asset ->
        "----- #{skill.name}/#{asset.name} -----\n#{asset.body}"
      end)

    ["# Skill: #{skill.name}", skill.body, assets]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
    |> cap(@prompt_cap)
  end

  @spec asset_cap() :: pos_integer()
  def asset_cap, do: @asset_cap

  @spec prompt_cap() :: pos_integer()
  def prompt_cap, do: @prompt_cap

  # ------------------------------------------------------------------ private

  # RD-2: a project skill is the project's own file, so its folder, its
  # SKILL.md and every asset must be inside the project root both as a plain
  # path and after symlinks are resolved (`Tools.Path.confined?/2`); a link to a
  # file elsewhere is not read. `root` is nil for the user and builtin scopes:
  # those folders are configured by the user or shipped, not by the project.
  defp scope_list(nil, _scope, _root), do: []

  defp scope_list(dir, scope, root) do
    case File.ls(dir) do
      {:ok, entries} ->
        entries
        |> Enum.sort()
        |> Enum.map(&Path.join(dir, &1))
        |> Enum.filter(&(File.dir?(&1) and confined?(root, &1)))
        |> Enum.map(&read(&1, scope, root))
        |> Enum.reject(&is_nil/1)

      _other ->
        []
    end
  end

  defp confined?(nil, _path), do: true
  defp confined?(root, path), do: SwarmCode.Domain.Tools.Path.confined?(root, path)

  defp read(dir, scope, root) do
    skill_md = Path.join(dir, "SKILL.md")

    case (confined?(root, dir) and confined?(root, skill_md)) && read_capped(skill_md, @asset_cap) do
      {:ok, text} ->
        %Skill{
          name: Path.basename(dir),
          scope: scope,
          path: dir,
          description: description(text),
          body: cap(String.trim(text), @asset_cap),
          assets: assets(dir, root)
        }

      _other ->
        nil
    end
  end

  defp heads(nil, _root), do: []

  defp heads(dir, root) do
    case File.ls(dir) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&loadable?/1)
        |> Enum.sort()
        |> Stream.map(&head(dir, &1, root))
        |> Stream.reject(&is_nil/1)

      _other ->
        []
    end
  end

  defp head(dir, name, root) do
    skill_md = Path.join([dir, name, "SKILL.md"])

    with true <- confined?(root, Path.join(dir, name)) and confined?(root, skill_md),
         true <- File.regular?(skill_md),
         {:ok, data} when is_binary(data) or data == :eof <-
           File.open(skill_md, [:read, :binary], &IO.binread(&1, @index_head_bytes)) do
      text = if is_binary(data), do: data, else: ""
      bytes = @index_line_bytes - max(byte_size(name) - @index_name_bytes, 0)
      {name, text |> description(byte_size(text) == @index_head_bytes) |> cut(bytes)}
    else
      _unreadable -> nil
    end
  end

  # One line: the `description:` of a front matter block, else the first line of the
  # text that is not the `# title`. `part?` says that `text` is only the start of the file.
  defp description(text, part? \\ false) do
    {front, body} = text |> String.split(~r/\r?\n/) |> front_matter(part?)

    line =
      case front_description(front) do
        "" ->
          Enum.find(body, "", fn line ->
            line = String.trim(line)
            line not in ["", "---"] and not String.starts_with?(line, "#")
          end)

        line ->
          line
      end

    line
    |> String.replace_invalid("")
    |> String.replace(~r/\p{Cf}+/u, "")
    |> String.replace(~r/[\s\p{Cc}\p{Zl}\p{Zp}]+/u, " ")
    |> String.trim()
    |> String.slice(0, 160)
  end

  # A block without its end is one when the rest of the file was not read and it starts with a key.
  defp front_matter(["---" <> rest | lines] = all, part?) do
    with "" <- String.trim(rest),
         {front, ended} <- Enum.split_while(lines, &(String.trim_trailing(&1) != "---")),
         true <- ended != [] or (part? and List.first(front, "") =~ ~r/\A[\w-]+:/) do
      {front, Enum.drop(ended, 1)}
    else
      _no_block -> {[], all}
    end
  end

  defp front_matter(lines, _part?), do: {[], lines}

  # The value can go on in indented lines, after `|` or `>` or by itself.
  defp front_description(front) do
    case Enum.drop_while(front, &(not String.starts_with?(&1, "description:"))) do
      ["description:" <> value | rest] ->
        value = if value =~ ~r/\A\s*[|>][-+]?\s*\z/, do: "", else: value

        [value | Enum.take_while(rest, &(&1 =~ ~r/\A\s+\S/))]
        |> Enum.map_join(" ", &String.trim/1)
        |> String.trim()
        |> String.replace(~r/\A(["'])(.*)\1\z/s, "\\2")

      [] ->
        ""
    end
  end

  defp cut(line, bytes) when byte_size(line) <= bytes, do: line
  defp cut(_line, bytes) when bytes < 3, do: ""

  defp cut(line, bytes),
    do: (line |> binary_part(0, bytes - 3) |> String.replace_invalid("")) <> "…"

  defp assets(dir, root) do
    case File.ls(dir) do
      {:ok, entries} ->
        for name <- Enum.sort(entries),
            name != "SKILL.md",
            path = Path.join(dir, name),
            File.regular?(path),
            confined?(root, path),
            {:ok, body} <- [read_capped(path, @asset_cap)],
            do: %{name: name, body: cap(body, @asset_cap)}

      _other ->
        []
    end
  end

  # spec 60 T23: at most `4 × limit + 4` bytes of a file — `cap/2` counts
  # characters, and a character is at most four bytes, so nothing under the cap
  # changes and a huge asset is never read whole.
  defp read_capped(path, limit) do
    max = 4 * limit + 4

    with {:ok, %File.Stat{size: size}} <- File.stat(path) do
      if size <= max do
        File.read(path)
      else
        case File.open(path, [:read, :binary], &IO.binread(&1, max)) do
          {:ok, data} when is_binary(data) -> {:ok, data}
          {:ok, _} -> {:error, :eio}
          err -> err
        end
      end
    end
  end

  defp cap(text, limit) do
    if String.length(text) > limit,
      do: String.slice(text, 0, limit) <> "\n…[truncated]",
      else: text
  end
end
