defmodule SwarmCode.Domain.Tools.Sandbox do
  @moduledoc """
  pass 77 C-FEAT-4: `"sandbox": "workspace-write"` in `.swarm_code/config.json` runs
  the commands the model starts under macOS Seatbelt (`/usr/bin/sandbox-exec`):
  writes only inside the project and the temp dirs, no network unless the
  approval mode is Full access.

  Opt-in and small on purpose. What it covers is `run_command` (the model's
  shell); project hooks and the app's own Git calls are not sandboxed this pass.
  A denied write reaches the model as `Operation not permitted` and a non-zero
  exit code. `sandbox-exec` execs the shell in place, so the shell keeps its pid
  and `SwarmCode.Domain.OSProcess.kill_tree/1` still owns the whole tree.

  RD-1: the policy file itself, `.swarm_code/config.json`, is read-only to the
  sandboxed shell (and so is replacing it through a parent directory); a command
  cannot rewrite it to switch the sandbox off or add an unsandboxed hook for the
  next command. A `git checkout` that updates a tracked config.json is refused
  in the sandbox for the same reason.

  The profile is fail-closed: a path that cannot be quoted in the profile
  language refuses the command rather than running it unsandboxed. A project
  that asks for the sandbox on a machine without `sandbox-exec` runs unsandboxed
  (logged once) — there is nothing to enforce it with.
  """

  require Logger

  @exec "/usr/bin/sandbox-exec"
  @available_key {__MODULE__, :available}
  @warned_key {__MODULE__, :warned}

  @type mode :: :off | :workspace_write

  @doc "The sandbox mode the project of `ctx` asks for."
  @spec mode(map()) :: mode()
  def mode(%{project_root: root}) when is_binary(root) do
    case SwarmCode.Domain.Hooks.project_config(root) do
      %{sandbox: "workspace-write"} -> :workspace_write
      _none -> :off
    end
  end

  def mode(_ctx), do: :off

  @doc "True where `sandbox-exec` exists (macOS); read once per VM."
  @spec available?() :: boolean()
  def available? do
    case :persistent_term.get(@available_key, :unknown) do
      :unknown ->
        found = match?({:unix, :darwin}, :os.type()) and File.exists?(@exec)
        :persistent_term.put(@available_key, found)
        found

      found ->
        found
    end
  end

  @doc """
  The command to spawn for `{shell, args}`: wrapped in `sandbox-exec` when the
  project asks for it, unchanged otherwise, `{:error, message}` when the profile
  cannot be written safely.
  """
  @spec wrap({String.t(), [String.t()]}, map()) ::
          {String.t(), [String.t()]} | {:error, String.t()}
  def wrap({shell, args}, ctx) do
    cond do
      mode(ctx) != :workspace_write ->
        {shell, args}

      not available?() ->
        warn_once()
        {shell, args}

      true ->
        roots = write_roots(ctx.project_root)
        tmp = tmp_dirs()
        protected = policy_files(ctx.project_root)
        protected_subtrees = protected_dirs(ctx.project_root)

        if Enum.all?(roots ++ tmp ++ protected ++ protected_subtrees, &quotable?/1) do
          {@exec,
           [
             "-p",
             profile(roots, tmp, network?(ctx), protected, protected_subtrees),
             shell | args
           ]}
        else
          {:error, "sandbox: the project path cannot be expressed in a sandbox profile"}
        end
    end
  end

  @doc """
  The Seatbelt profile (pure): everything allowed except writes, which are
  allowed under `roots` (a path or a list), `tmp_dirs` and a few device files;
  the network is denied unless `network?`.

  RD-1: `protected` lists the policy files `mode/1` rereads on every command
  (`.swarm_code/config.json`, which also carries the hooks). They sit inside the
  writable project, so a later rule (Seatbelt: the last match wins) takes them
  back: no write, link or removal of the file, and no removal or rename of any
  directory above it, so the file cannot be swapped by replacing a parent. A
  command can therefore not switch its own sandbox off for the next command.
  """
  @spec profile(String.t() | [String.t()], [String.t()], boolean(), [String.t()], [String.t()]) ::
          String.t()
  def profile(roots, tmp_dirs, network?, protected \\ [], protected_dirs \\ []) do
    subpaths =
      (List.wrap(roots) ++ tmp_dirs ++ ["/private/tmp", "/private/var/folders"])
      |> Enum.uniq()
      |> Enum.map_join(" ", &~s[(subpath "#{&1}")])

    [
      "(version 1)",
      "(allow default)",
      "(deny file-write*)",
      "(allow file-write* #{subpaths} " <>
        ~s[(literal "/dev/null") (literal "/dev/zero") (literal "/dev/dtracehelper") ] <>
        ~s[(regex #"^/dev/tty") (regex #"^/dev/fd/"))]
    ]
    |> Kernel.++(protect_rules(protected))
    |> Kernel.++(protect_dir_rules(protected_dirs))
    |> Kernel.++([if(network?, do: nil, else: "(deny network*)")])
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp protect_rules([]), do: []

  defp protect_rules(files) do
    literals = fn paths -> Enum.map_join(paths, " ", &~s[(literal "#{&1}")]) end
    parents = files |> Enum.map(&Path.dirname/1) |> Enum.uniq()
    dirs = files |> Enum.flat_map(&ancestors/1) |> Enum.uniq()

    [
      # the file: no write, removal, rename-over, or second name for its inode
      "(deny file-write* file-link #{literals.(files)})",
      # its own directory: not created, removed, renamed or re-moded
      "(deny file-write* #{literals.(parents)})",
      # every directory above: not renamed away, removed or made unreadable
      "(deny file-write-unlink file-write-mode file-write-owner #{literals.(dirs)})"
    ]
  end

  defp protect_dir_rules([]), do: []

  defp protect_dir_rules(dirs) do
    subpaths = Enum.map_join(dirs, " ", &~s[(subpath "#{&1}")])
    literals = fn paths -> Enum.map_join(paths, " ", &~s[(literal "#{&1}")]) end
    parents = dirs |> Enum.map(&Path.dirname/1) |> Enum.uniq()
    above = dirs |> Enum.flat_map(&ancestors/1) |> Enum.uniq()

    [
      "(deny file-write* file-link #{subpaths})",
      "(deny file-write* #{literals.(parents)})",
      "(deny file-write-unlink file-write-mode file-write-owner #{literals.(above)})"
    ]
  end

  # Every directory above `path`, the filesystem root excluded.
  defp ancestors(path) do
    path
    |> Path.dirname()
    |> Path.split()
    |> Enum.reduce([], fn
      "/", acc -> acc
      part, [] -> ["/" <> part]
      part, [last | _] = acc -> [Path.join(last, part) | acc]
    end)
  end

  # The policy files `mode/1` and unsandboxed git commands reread: the owning
  # project's config.json (plus its real path if symlinked) and `.git/config`.
  defp policy_files(root) do
    owner = owner_root(root)
    real_owner = real(owner)
    config = Path.join(real_owner, ".swarm_code/config.json")
    git_config = Path.join(real_owner, ".git/config")

    [config, real(config), git_config, real(git_config)]
    |> Enum.uniq()
  end

  # Subtrees inside the writable project that must never be written (`.git/hooks`
  # would run unsandboxed on the next git_commit / integrate_agent).
  defp protected_dirs(root) do
    real_owner = real(owner_root(root))
    hooks = Path.join(real_owner, ".git/hooks")
    Enum.uniq([hooks, real(hooks)])
  end

  defp owner_root(root) do
    case root |> Path.split() |> Enum.reverse() do
      [_name, "worktrees", ".swarm_code" | up] -> up |> Enum.reverse() |> Path.join()
      _plain -> root
    end
  end

  @doc "The network is open only in Full access (the mode this op was decided in)."
  @spec network?(map()) :: boolean()
  def network?(ctx) do
    mode = ctx[:live_mode] || ctx[:approval_override] || ctx[:approval_mode]
    mode == "full_access"
  end

  # The project, resolved; for an isolation directory the owning project too (a
  # commit in a worktree writes into the owner's `.git`).
  defp write_roots(root) do
    owner =
      case root |> Path.split() |> Enum.reverse() do
        [_name, "worktrees", ".swarm_code" | up] -> [up |> Enum.reverse() |> Path.join()]
        _plain -> []
      end

    for path <- [root | owner], do: real(path)
  end

  defp tmp_dirs, do: [real(System.tmp_dir!())]

  defp real(path) do
    case SwarmCode.Domain.Tools.Path.real_path(path) do
      {:ok, resolved} -> resolved
      {:error, _cycle} -> Path.expand(path)
    end
  end

  # A double quote or a backslash would end the profile's string early, and a
  # control character has no business in a path.
  defp quotable?(path), do: not String.match?(path, ~r/["\\\x00-\x1f]/)

  defp warn_once do
    if :persistent_term.get(@warned_key, false) == false do
      :persistent_term.put(@warned_key, true)

      Logger.warning(
        "sandbox: config.json asks for \"workspace-write\" but #{@exec} is not available; " <>
          "commands run unsandboxed"
      )
    end

    :ok
  end
end
