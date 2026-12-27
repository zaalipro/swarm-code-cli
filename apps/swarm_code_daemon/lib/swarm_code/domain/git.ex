defmodule SwarmCode.Domain.Git do
  @moduledoc """
  Thin, safe wrapper around the `git` CLI.

  Every call runs with the release environment scrubbed (`RunCommand.clean_env/0`),
  a 60 s timeout and output capped at 200 000 characters. Nothing here raises.
  """

  require Logger

  alias SwarmCode.Domain.Tools.RunCommand

  @timeout 60_000
  @cap 200_000
  @collect_bytes 1_000_000

  # spec 74 BUGS-8: every git call runs with these overrides, so neither the
  # user's nor the repository's own config decides what SwarmCode's git does:
  # a repo-local `core.fsmonitor` ran on every conversation open (status,
  # numstat), and `diff.noprefix`/`diff.mnemonicPrefix`/`diff.relative`
  # produced patches `git apply` refuses. `core.quotePath=false` keeps
  # non-ASCII paths readable (BUGS-72 moves the parsers to `-z`).
  @hardening [
    "-c",
    "core.fsmonitor=false",
    "-c",
    "color.ui=false",
    "-c",
    "diff.noprefix=false",
    "-c",
    "diff.mnemonicPrefix=false",
    "-c",
    "diff.relative=false",
    "-c",
    "core.quotePath=false"
  ]

  # spec 74 BUGS-8: `diff.external` and textconv drivers cannot be switched off
  # by `-c`, only by these options — which every subcommand that prints a diff
  # takes. Inserted after the subcommand, so no caller can forget them
  # (`Isolation.Delta`'s committed diff included).
  @diff_commands ~w(diff log show)
  @diff_hardening ["--no-ext-diff", "--no-textconv"]

  @spec validate_revision(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def validate_revision(revision) when is_binary(revision) do
    if revision != "" and not String.starts_with?(revision, "-") and
         Regex.match?(~r/^[A-Za-z0-9._\/^~@{}-]+$/, revision) do
      {:ok, revision}
    else
      {:error, "invalid git revision: " <> revision}
    end
  end

  @doc "True when `root` is inside a git work tree."
  @spec repo?(String.t() | nil) :: boolean()
  def repo?(nil), do: false

  def repo?(root) do
    case run(root, ["rev-parse", "--is-inside-work-tree"]) do
      {:ok, out} -> String.trim(out) == "true"
      _ -> false
    end
  end

  @doc """
  Runs `git args` in `root`. Returns `{:ok, output}` on exit code 0.

  `:timeout` (default 60 s), `:env` (`[{name, value}]`, added to the scrubbed
  environment) and `:executable` (default `"git"`, used by tests that need a
  shim) are the only options.

  spec 74 BUGS-8: every call carries the `@hardening` config overrides, a
  diff-printing subcommand gets `--no-ext-diff --no-textconv`, and
  `hooks: false` adds `core.hooksPath=/dev/null`.
  """
  @spec run(String.t(), [String.t()], keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def run(root, args, opts \\ []) do
    timeout = opts[:timeout] || @timeout

    # spec 72 R4: a caller that reads a whole patch (`Isolation.Delta`,
    # `Isolation.Baseline`) raises the bound; the default stays the 200 000
    # character cap every other caller has always had.
    caps =
      case opts[:max_bytes] do
        n when is_integer(n) and n > 0 -> {n, n}
        _default -> {@collect_bytes, @cap}
      end

    # spec 74 BUGS-13: `raw: true` (patches) returns the bytes as git wrote
    # them — no UTF-8 repair, and only the byte bound, never a character cut.
    caps = if opts[:raw] == true, do: {elem(caps, 0), :bytes}, else: caps

    if not is_binary(root) or not File.dir?(root) do
      {:error, "not a directory: #{inspect(root)}"}
    else
      config = if opts[:hooks] == false, do: ["-c", "core.hooksPath=/dev/null"], else: []
      env = RunCommand.clean_env() ++ (opts[:env] || [])
      do_run(root, config ++ harden(args), timeout, opts[:executable] || "git", caps, env)
    end
  end

  defp harden([sub | rest]) when sub in @diff_commands,
    do: @hardening ++ [sub | @diff_hardening] ++ rest

  defp harden(args), do: @hardening ++ args

  @truncation_trailer "\n…[truncated]"

  @doc "True when `out` was cut by the output cap of `run/3`."
  @spec truncated?(term()) :: boolean()
  def truncated?(out) when is_binary(out), do: String.ends_with?(out, @truncation_trailer)
  def truncated?(_out), do: false

  # Sakana task 17: this used to run `System.cmd/3` inside a Task and kill only
  # the Task on timeout — the git process (and whatever it had spawned) kept
  # running, sometimes holding the index lock. A Port gives us the OS pid, so the
  # whole tree is reaped. The env, cwd, exit/output contract and cap are the same.
  # spec 74 ARCHITECTURE-19: a thin wrapper over the shared bounded runner,
  # `OSProcess.run/3`; `on_cap: :drain` keeps git's contract (the bytes past
  # the bound are dropped while it runs to its exit code).
  defp do_run(root, args, timeout, git, {max_bytes, max_chars}, env) do
    executable = System.find_executable(git)

    if is_nil(executable) do
      {:error, "git failed: command not found: #{git}"}
    else
      {executable, args} = as_the_user(executable, args)

      case SwarmCode.Domain.OSProcess.run(executable, args,
             cd: root,
             env: env,
             timeout: timeout,
             max_bytes: max_bytes,
             on_cap: :drain
           ) do
        {:ok, 0, out, cut?} -> {:ok, finish(out, max_chars, cut?)}
        {:ok, _code, out, cut?} -> {:error, finish(out, max_chars, cut?)}
        {:error, :timeout} -> {:error, "git timed out after #{timeout} ms"}
        {:error, reason} -> {:error, "git failed: #{inspect(reason)}"}
      end
    end
  rescue
    e -> {:error, "git failed: " <> Exception.message(e)}
  end

  # The terminal's own files are private (`umask 077`), but what git writes in the user's project
  # is the user's: a file that a merge creates there gets the permissions their own git gives it.
  # Every argument stays one of its own and never becomes a part of the script.
  defp as_the_user(git, args) do
    case RunCommand.umask_prefix() do
      "" -> {git, args}
      umask -> {"/bin/sh", ["-c", umask <> ~s(exec "$@"), "sh", git | args]}
    end
  end

  # spec 74 BUGS-13: the output used to lose up to 3 trailing bytes whenever
  # it was not valid UTF-8 *anywhere* — a Latin-1 line in the middle of a diff
  # cost the patch its last bytes, and `git apply` called it corrupt. Only a
  # cut can split a character, so only a cut output is repaired, and only its
  # incomplete trailing sequence is dropped. A raw read is never touched.
  defp finish(out, :bytes, cut?), do: if(cut?, do: out <> @truncation_trailer, else: out)
  defp finish(out, max_chars, true), do: out |> drop_partial_tail() |> cap(max_chars, true)
  defp finish(out, max_chars, false), do: cap(out, max_chars, false)

  # The last 1–3 bytes when they are the start of a UTF-8 sequence whose
  # continuation bytes were cut off.
  defp drop_partial_tail(out) do
    size = byte_size(out)

    Enum.find_value(1..min(3, size)//1, out, fn back ->
      <<byte>> = binary_part(out, size - back, 1)

      cond do
        # A continuation byte: keep looking for the lead.
        Bitwise.band(byte, 0xC0) == 0x80 -> nil
        # A lead byte that needs more continuations than it got.
        lead_length(byte) > back -> binary_part(out, 0, size - back)
        true -> out
      end
    end)
  end

  defp lead_length(byte) when Bitwise.band(byte, 0xE0) == 0xC0, do: 2
  defp lead_length(byte) when Bitwise.band(byte, 0xF0) == 0xE0, do: 3
  defp lead_length(byte) when Bitwise.band(byte, 0xF8) == 0xF0, do: 4
  defp lead_length(_byte), do: 1

  # spec 73 T74: `byte_size(out) <= max_chars` is the fast path — a text of
  # that many bytes has at most that many characters, so the grapheme walk
  # over every git output (up to 1 MB per call) only runs when it can matter.
  defp cap(out, max_chars, cut?) do
    out = to_string(out)

    cond do
      byte_size(out) <= max_chars -> if cut?, do: out <> @truncation_trailer, else: out
      String.length(out) > max_chars -> String.slice(out, 0, max_chars) <> @truncation_trailer
      cut? -> out <> @truncation_trailer
      true -> out
    end
  end

  @doc """
  What git ignores under `root`, relative to it, whole directories collapsed
  (spec 67 T27 / G36).

  `ls-files --others --ignored --exclude-standard --directory` rather than the
  spec's `check-ignore --stdin`: an Erlang port cannot half-close a child's
  stdin, so `--stdin` would need a shell wrapper, and this is **one** call for a
  whole walk instead of one per directory — `deps/` and `_build.noindex/` come
  back as two entries the walk can prune before it enters them (18 ms and 87
  bytes in this repository). A path that is *tracked* is never reported, which
  is what a file tool wants: a checked-in file is part of the project whatever
  `.gitignore` says about its name.

  `[]` for a directory that is not a git work tree at all, without a process.
  """
  @spec ignored_paths(String.t()) :: [String.t()]
  def ignored_paths(root) do
    args = [
      "ls-files",
      "-z",
      "--others",
      "--ignored",
      "--exclude-standard",
      "--directory",
      "--no-empty-directory"
    ]

    case in_repo?(root) && run(root, args, timeout: 10_000) do
      {:ok, out} ->
        out
        |> String.split(<<0>>, trim: true)
        # Whatever else is in a name, also a space around it, is part of the name.
        |> Enum.map(&String.trim_trailing(&1, "/"))
        # A listing long enough to hit `cap/1` ends with the marker after the
        # last NUL; a partial ignore set is still better than none.
        |> Enum.reject(&(&1 == "" or String.contains?(&1, "…[truncated]")))

      _none ->
        []
    end
  end

  @doc """
  The tracked files under `root` whose names git would ignore, relative to it. They are part of
  the project (`ignored_paths/1` leaves them out), but a program that reads the ignore files and
  not the index, like ripgrep, passes them over. Reads the index only. There are none outside a
  work tree. `{:error, :cut}` when there are more than are read, `{:error, :failed}` when git gave
  no answer.
  """
  @spec tracked_ignored(String.t()) :: {:ok, [String.t()]} | {:error, :cut | :failed}
  def tracked_ignored(root) do
    args = ["ls-files", "-z", "--cached", "--ignored", "--exclude-standard"]

    if in_repo?(root) do
      case run(root, args, timeout: 10_000, max_bytes: 8_000_000, raw: true) do
        {:ok, out} ->
          if truncated?(out),
            do: {:error, :cut},
            else: {:ok, String.split(out, <<0>>, trim: true)}

        {:error, _reason} ->
          {:error, :failed}
      end
    else
      {:ok, []}
    end
  end

  # git looks for its repository from the real folder upwards.
  defp in_repo?(root) do
    case SwarmCode.Domain.Tools.Path.real_path(root) do
      {:ok, real} -> dot_git?(real)
      _error -> false
    end
  end

  defp dot_git?(dir) do
    parent = Path.dirname(dir)
    File.exists?(Path.join(dir, ".git")) or (parent != dir and dot_git?(parent))
  end

  @spec head(String.t()) :: String.t() | nil
  def head(root) do
    case run(root, ["rev-parse", "HEAD"]) do
      {:ok, sha} -> String.trim(sha)
      _ -> nil
    end
  end

  @spec current_branch(String.t()) :: String.t() | nil
  def current_branch(root) do
    case run(root, ["rev-parse", "--abbrev-ref", "HEAD"]) do
      {:ok, name} -> String.trim(name)
      _ -> nil
    end
  end

  @doc "The repository's default branch (origin/HEAD, else main/master, else nil)."
  @spec default_branch(String.t()) :: String.t() | nil
  def default_branch(root) do
    case run(root, ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"]) do
      {:ok, ref} ->
        ref |> String.trim() |> String.replace_prefix("origin/", "")

      _ ->
        Enum.find(["main", "master"], fn b ->
          match?({:ok, _}, run(root, ["rev-parse", "--verify", "--quiet", b]))
        end)
    end
  end

  @doc """
  Porcelain v1 status as structs:
  `%{path, x, y, staged?, untracked?}` (x = index status, y = work tree status).

  spec 74 BUGS-72: only the project's files, with paths relative to `root` —
  a project rooted in a repository's subdirectory listed the whole repository
  with repo-root paths (`sub/lib/a.txt`), which then named nothing when joined
  to the root. NUL-separated (`-z`), so a name with a quote, a newline or
  non-ASCII (`café.md` came back as `"caf\\303\\251.md"`) is the real name;
  a rename or copy is its new path (the source is the record after it).
  """
  @spec status(String.t()) :: [map()]
  def status(root) do
    case run(root, ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--", "."]) do
      {:ok, out} -> out |> records() |> parse_status(prefix(root), [])
      _ -> []
    end
  end

  # NUL-terminated records; a record the output cap cut is dropped whole.
  defp records(out) do
    fields = String.split(out, <<0>>)
    fields = if truncated?(out), do: Enum.drop(fields, -1), else: fields
    Enum.reject(fields, &(&1 == ""))
  end

  defp parse_status(
         [<<x::binary-size(1), y::binary-size(1), " ", path::binary>> | rest],
         prefix,
         acc
       ) do
    # spec 60 T25: only a rename or copy carries a source, the next record.
    rest = if x in ["R", "C"] or y in ["R", "C"], do: Enum.drop(rest, 1), else: rest

    entry = %{
      # spec 74 BUGS-13: a display field — a non-UTF-8 name is shown, not raised on.
      path: path |> relative(prefix) |> String.replace_invalid(),
      x: x,
      y: y,
      staged?: x not in [" ", "?"],
      untracked?: x == "?" and y == "?"
    }

    parse_status(rest, prefix, [entry | acc])
  end

  defp parse_status([_other | rest], prefix, acc), do: parse_status(rest, prefix, acc)
  defp parse_status([], _prefix, acc), do: Enum.reverse(acc)

  defp relative(path, ""), do: path
  defp relative(path, prefix), do: String.replace_prefix(path, prefix, "")

  @doc """
  Where `root` sits in its repository: `"sub/"`, or `""` at the top.
  """
  # spec 74 BUGS-72: from `rev-parse --show-prefix`, cached per root under the
  # `:project` tag (dropped with every project change). Only an answer is
  # cached: a folder that becomes a repository later is asked again.
  @spec prefix(String.t()) :: String.t()
  def prefix(root) do
    key = {:project, {:git_prefix, Path.expand(root)}}

    case SwarmCode.Domain.Cache.get(key) do
      prefix when is_binary(prefix) ->
        prefix

      nil ->
        case run(root, ["rev-parse", "--show-prefix"]) do
          {:ok, out} ->
            prefix = String.trim_trailing(out, "\n")
            SwarmCode.Domain.Cache.put(key, prefix)
            prefix

          {:error, _not_a_repo} ->
            ""
        end
    end
  end

  @doc """
  A unified diff. Options: `:paths` (list), `:staged` (boolean), `:base` (a rev to
  diff against). Untracked files are included via `--no-index` fallbacks are not
  attempted; use `:paths` for those.

  spec 74 BUGS-72: `--relative` — only the project's files, with paths relative
  to `root` in the headers, as `:paths` (cwd-relative pathspecs) name them.
  """
  @spec diff(String.t(), keyword()) :: String.t()
  def diff(root, opts \\ []) do
    args =
      ["diff", "--no-color", "--relative"] ++
        if(opts[:staged], do: ["--cached"], else: []) ++
        if(opts[:base], do: [opts[:base]], else: []) ++
        case opts[:paths] do
          nil -> []
          [] -> []
          paths -> ["--"] ++ List.wrap(paths)
        end

    # spec 74 BUGS-13: the Changes view renders this text — a Latin-1 line
    # becomes U+FFFD here instead of crashing the template.
    case run(root, args) do
      {:ok, out} -> String.replace_invalid(out)
      {:error, out} -> String.replace_invalid(out)
    end
  end

  @doc """
  `{summary, files}` where summary looks like `"3 files changed, +40 −2"` and
  files is `[%{path, added, removed}]`. `opts` accepts `:base`.

  spec 74 BUGS-72: `--relative -z` — the project's files only, relative to
  `root`, by their real names; a rename is its new path.
  """
  @spec diff_stat(String.t(), keyword()) :: {String.t(), [map()]}
  def diff_stat(root, opts \\ []) do
    args =
      ["diff", "--numstat", "-z", "--relative"] ++
        if(opts[:staged], do: ["--cached"], else: []) ++
        if(opts[:base], do: [opts[:base]], else: []) ++
        case opts[:paths] do
          nil -> []
          [] -> []
          paths -> ["--"] ++ List.wrap(paths)
        end

    out =
      case run(root, args) do
        {:ok, out} -> out
        {:error, _} -> ""
      end

    files = out |> records() |> parse_numstat([])

    added = files |> Enum.map(& &1.added) |> Enum.sum()
    removed = files |> Enum.map(& &1.removed) |> Enum.sum()
    n = length(files)

    summary =
      if n == 0,
        do: "",
        else: "#{n} file#{if n == 1, do: "", else: "s"} changed, +#{added} −#{removed}"

    {summary, files}
  end

  # `added\tremoved\tpath`, or for a rename `added\tremoved\t` followed by
  # the old and the new path as records of their own.
  defp parse_numstat([record | rest], acc) do
    case String.split(record, "\t", parts: 3) do
      [a, r, ""] ->
        case rest do
          [_old, new | rest] -> parse_numstat(rest, [numstat(a, r, new) | acc])
          _cut -> Enum.reverse(acc)
        end

      [a, r, path] ->
        parse_numstat(rest, [numstat(a, r, path) | acc])

      _other ->
        parse_numstat(rest, acc)
    end
  end

  defp parse_numstat([], acc), do: Enum.reverse(acc)

  defp numstat(a, r, path),
    do: %{path: String.replace_invalid(path), added: int(a), removed: int(r)}

  defp int(s) do
    case Integer.parse(s) do
      {n, _} -> n
      :error -> 0
    end
  end

  @doc "Commits `paths` (or everything when `:all`) with `message`."
  @spec commit(String.t(), String.t(), [String.t()] | :all, keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  #
  # spec 74 BUGS-8: in a project the user has not trusted, git's own hooks do
  # not run either — a repo-configured `core.hooksPath` (husky's `.husky/`)
  # is committed code. `trusted?:` answers the question; without it the
  # project is looked up by root (`Hooks.trusted_root?/1`, cached).
  def commit(root, message, paths \\ :all, opts \\ [])

  # spec 74 BUGS-72: `-- .` — in a project rooted in a repository's
  # subdirectory, `add -A` staged and committed the whole repository.
  def commit(root, message, :all, opts) do
    with {:ok, _} <- run(root, ["add", "-A", "--", "."]) do
      run(root, ["commit", "-m", message, "--", "."], hooks_opts(root, opts))
    end
  end

  # The UI's "commit what is staged".
  def commit(root, message, [], opts),
    do: run(root, ["commit", "-m", message], hooks_opts(root, opts))

  # spec 60 T24: `--only` commits exactly these paths and leaves whatever else
  # is staged in the index; a path that could read as an option is refused.
  #
  # spec 74 BUGS-72: nor one outside the project — `../other/x` was a valid
  # pathspec into the rest of the repository.
  def commit(root, message, list, opts) when is_list(list) do
    if Enum.any?(
         list,
         &(not is_binary(&1) or &1 == "" or String.starts_with?(&1, "-") or
             String.starts_with?(&1, ":") or outside?(root, &1))
       ) do
      {:error, "invalid path"}
    else
      with {:ok, _} <- run(root, ["add", "--"] ++ list) do
        run(root, ["commit", "--only", "-m", message, "--"] ++ list, hooks_opts(root, opts))
      end
    end
  end

  defp outside?(root, path) do
    root = Path.expand(root)
    full = Path.expand(path, root)
    full != root and not String.starts_with?(full, root <> "/")
  end

  defp hooks_opts(root, opts) do
    trusted? =
      case Keyword.fetch(opts, :trusted?) do
        {:ok, value} -> value == true
        :error -> trusted_root?(root)
      end

    if trusted?, do: [], else: [hooks: false]
  end

  # No project row (or no database, e.g. a test without a sandbox) is "not
  # trusted": the hooks are skipped, which is the safe side.
  defp trusted_root?(root) do
    SwarmCode.Domain.Hooks.trusted_root?(root)
  rescue
    _error -> false
  catch
    :exit, _reason -> false
  end

  @spec log(String.t(), pos_integer()) :: {:ok, String.t()} | {:error, String.t()}
  def log(root, n \\ 20) do
    with {:ok, out} <- run(root, ["log", "--oneline", "--decorate", "-n", to_string(n)]),
         do: {:ok, String.replace_invalid(out)}
  end

  @spec worktree_add(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def worktree_add(root, path, branch) do
    File.mkdir_p(Path.dirname(path))
    run(root, ["worktree", "add", "-b", branch, path, "HEAD"])
  end

  @spec worktree_remove(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def worktree_remove(root, path), do: run(root, ["worktree", "remove", "--force", path])

  @spec worktree_prune(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def worktree_prune(root), do: run(root, ["worktree", "prune"])

  @doc """
  Spec 51 §5.3: how many commits `branch` carries over `base` — `{:ok, 0}` is a
  branch nothing ever landed on. `{:error, _}` reads as "unknown, keep".
  """
  @spec commits_ahead(String.t(), String.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  def commits_ahead(root, base, branch) do
    with {:ok, base} <- validate_revision(base),
         {:ok, branch} <- validate_revision(branch),
         {:ok, out} <- run(root, ["rev-list", "--count", "#{base}..#{branch}"]) do
      case Integer.parse(String.trim(out)) do
        {n, ""} when n >= 0 -> {:ok, n}
        _other -> {:error, "unexpected rev-list output: " <> String.slice(out, 0, 80)}
      end
    end
  end

  @spec branch_delete(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def branch_delete(root, branch) do
    with {:ok, branch} <- validate_revision(branch) do
      run(root, ["branch", "-D", "--", branch])
    end
  end

  @doc """
  Merges `branch` into the current branch of `root` (`--no-ff --no-edit`). On a
  conflict the merge is aborted and `{:error, {:conflicts, paths}}` is returned.
  """
  @spec merge(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, String.t() | {:conflicts, [String.t()]}}
  def merge(root, branch, opts \\ []) do
    with {:ok, branch} <- validate_revision(branch) do
      do_merge(root, branch, hooks_opts(root, opts))
    end
  end

  defp do_merge(root, branch, run_opts) do
    case run(root, ["merge", "--no-ff", "--no-edit", "--", branch], run_opts) do
      {:ok, out} ->
        {:ok, out}

      {:error, out} ->
        conflicts = conflicted(root)
        run(root, ["merge", "--abort"], run_opts)

        if conflicts == [], do: {:error, out}, else: {:error, {:conflicts, conflicts}}
    end
  end

  @doc """
  The commits of the current branch since `since` that merged one of `branches`, newest first and
  short, by the message git and `merge_own/4` give them.
  """
  @spec merges_of(String.t(), [String.t()], DateTime.t()) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def merges_of(root, branches, since) do
    # The quote ends the name: a branch whose name starts like another one's is not that one.
    named = Enum.map(branches, &"--grep=Merge branch '#{&1}'")

    args = [
      "log",
      "--format=%h",
      "--fixed-strings",
      "-n",
      "20",
      "--since=#{DateTime.to_unix(since)}"
    ]

    with {:ok, out} <- run(root, args ++ named ++ ["HEAD", "--"], timeout: 10_000),
         do: {:ok, String.split(out, "\n", trim: true)}
  end

  @doc """
  Brings what `branch` did since `base` into the current branch of `root`, as one commit. For a
  branch that has commits below its own work which are not the project's: `merge/3` would bring
  them along. A conflict leaves everything as it was, like `merge/3`.
  """
  @spec merge_own(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, String.t() | {:conflicts, [String.t()]}}
  def merge_own(root, base, branch, opts \\ []) do
    run_opts = hooks_opts(root, opts)

    with {:ok, base} <- validate_revision(base),
         {:ok, branch} <- validate_revision(branch),
         message = "Merge branch '#{branch}'",
         tree = branch <> "^{tree}",
         {:ok, commit} <- run(root, ["commit-tree", "-p", base, "-m", message, tree]) do
      pick(root, String.trim(commit), run_opts)
    end
  end

  # `--keep-redundant-commits`: work the project already has is an empty commit, as a merge
  # would be, and no error.
  defp pick(root, commit, run_opts) do
    case run(root, ["cherry-pick", "--keep-redundant-commits", commit], run_opts) do
      {:ok, out} ->
        {:ok, out}

      {:error, out} ->
        conflicts = conflicted(root)

        # Only what was started here is taken back: git refuses a second one beside the user's.
        case run(root, ["rev-parse", "--quiet", "--verify", "CHERRY_PICK_HEAD"]) do
          {:ok, sha} ->
            if String.trim(sha) == commit, do: run(root, ["cherry-pick", "--abort"], run_opts)

          _none ->
            :ok
        end

        if conflicts == [], do: {:error, out}, else: {:error, {:conflicts, conflicts}}
    end
  end

  @doc "True when something is staged: git then makes no merge commit, whatever the files are."
  @spec staged?(String.t()) :: boolean()
  def staged?(root), do: match?({:ok, <<_, _::binary>>}, run(root, ["diff", "--cached", "--raw"]))

  @doc """
  Whether `rev` is a commit of the current branch's history. True as well when git does not
  know it: only a clear no is one.
  """
  @spec in_history?(String.t(), String.t()) :: boolean()
  def in_history?(root, rev) do
    # Exit 1 without a word is the no; an unknown commit is a message.
    with {:ok, rev} <- validate_revision(rev),
         do: run(root, ["merge-base", "--is-ancestor", rev, "HEAD"]) != {:error, ""},
         else: (_invalid -> true)
  end

  # spec 74 BUGS-72: real names (`-z`), not quoted ones.
  defp conflicted(root, opts \\ []) do
    case run(root, ["diff", "--name-only", "-z", "--diff-filter=U"], opts) do
      {:ok, out} -> out |> records() |> Enum.map(&String.replace_invalid/1)
      _ -> []
    end
  end

  # spec 72 D2: staged diff (cached changes).
  @spec diff_staged(String.t(), keyword()) :: {:ok, binary()} | {:error, String.t()}
  def diff_staged(root, opts \\ []) do
    args = ["diff", "--cached", "--binary"]
    run(root, args, Keyword.put(opts, :raw, true))
  end

  # spec 72 D2: unstaged diff (working-tree changes not in the index).
  @spec diff_unstaged(String.t(), keyword()) :: {:ok, binary()} | {:error, String.t()}
  def diff_unstaged(root, opts \\ []) do
    args = ["diff", "--binary"]
    run(root, args, Keyword.put(opts, :raw, true))
  end

  # spec 72 D3: list untracked files (not ignored).
  @spec ls_untracked(String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  #
  # spec 74 BUGS-72: `-z`, so a name with a quote or a newline is the real name.
  def ls_untracked(root) do
    case run(root, ["ls-files", "-z", "--others", "--exclude-standard"]) do
      {:ok, out} -> {:ok, records(out)}
      error -> error
    end
  end

  # spec 72 D4: apply a unified diff patch, optionally with --3way.
  @spec apply_patch(String.t(), binary(), keyword()) ::
          :ok | {:error, :conflicts | :already_applied | String.t()}
  def apply_patch(root, patch, opts \\ []) do
    tmp_path = tmp_patch(root)

    try do
      File.write!(tmp_path, patch)

      case apply_file(root, tmp_path, opts) do
        {:error, {:conflicts, _paths}} -> {:error, :conflicts}
        other -> other
      end
    after
      File.rm(tmp_path)
    end
  end

  @doc """
  Applies the patch in `file` (an absolute path) to the repository of `root` and, unless
  `three_way: false`, to its index as well. A patch that does not apply changes nothing and is
  `{:error, {:conflicts, paths}}` when git names the files. One of a file that is not staged as
  it is on disk changes nothing either, and the error names it.

  Run from the top of the repository: below it git leaves out every file of the patch that is
  not below as well, and calls a patch of such files alone applied.
  """
  @spec apply_file(String.t(), String.t(), keyword()) ::
          :ok | {:error, {:conflicts, [String.t()]} | :already_applied | String.t()}
  def apply_file(root, file, opts \\ []) do
    three_way? = Keyword.get(opts, :three_way, true)
    root = top(root)
    parts = patch_parts(root, file)

    if there_already?(root, file, parts, three_way?) do
      {:error, :already_applied}
    else
      # spec 72 R3: `--3way` is not atomic — on a hunk it cannot merge it
      # writes conflict markers into the working tree and leaves the paths
      # unmerged in the index (exit 1). A plain dry run says whether the patch
      # fits the files. It can find the place of a hunk elsewhere than the
      # merge does, so the merge is tried on a copy of the index as well.
      flags = if three_way?, do: ["--3way"], else: []

      with {:ok, _} <- run(root, ["apply", "--check", "--", file]),
           {:ok, _} <- if(three_way?, do: try_merge(root, file, parts), else: {:ok, :not_tried}),
           :ok <- if(three_way?, do: all_staged(root, parts), else: :ok),
           {:ok, _} <- run(root, ["apply"] ++ flags ++ ["--", file], timeout: 60_000) do
        :ok
      else
        {:refused, words} -> {:error, words}
        {:error, {:conflicts, _paths}} = error -> error
        {:error, message} -> {:error, apply_error(root, file, message)}
      end
    end
  end

  # That the patch can be taken back in a dry run is not enough: git also finds the same text
  # elsewhere in the file, and only warns about permissions that differ. So every file has to be
  # as the patch leaves it, or merging the patch into it must change nothing any more. Taking the
  # patch back and merging it again proves nothing: of equal lines, it takes back ones that the
  # patch never brought.
  defp there_already?(root, file, {:ok, parts, false} = patch, three_way?) do
    with {:ok, _} <- run(root, ["apply", "--reverse", "--check", "--", file]) do
      # A file that becomes a link is two parts, and the last one counts.
      files = Map.new(parts)
      left = as_left(root, files)

      length(left) == map_size(files) or
        (three_way? and try_merge(root, file, patch, left) == {:ok, :unchanged})
    else
      _no -> false
    end
  end

  defp there_already?(_root, _file, _cut_or_unreadable, _three_way?), do: false

  # What `git apply --3way` would do to the files as they are on disk, tried on a copy of the
  # index: neither the index nor a file is touched. The copy is brought to what is on disk first:
  # git checks a file out that is in the index and missing on disk, whatever index it was given.
  # Files that are `done` are left out: git does not delete or rename one that is gone already.
  defp try_merge(root, file, patch, done \\ [])

  defp try_merge(_root, _file, {:error, _reason} = unreadable, _done), do: unreadable

  defp try_merge(_root, _file, {:ok, _parts, true}, _done),
    do: {:refused, "it changes too many files to be merged beside staged work; commit that first"}

  defp try_merge(root, file, {:ok, parts, false}, done) do
    with {:ok, index} <- run(root, ["rev-parse", "--git-path", "index"]) do
      index = Path.expand(String.trim_trailing(index, "\n"), root)
      copy = "#{index}.swarm-code-#{System.unique_integer([:positive])}"
      opts = [env: [{"GIT_INDEX_FILE", copy}], timeout: 60_000]
      # These are patterns.
      done = Enum.map(done, &("--exclude=" <> Regex.replace(~r/[*?\[\\]/, &1, "\\\\\\0")))

      try do
        case File.cp(index, copy) do
          # There is no index before anything was added.
          copied when copied in [:ok, {:error, :enoent}] ->
            with :ok <- stage_from_disk(root, patch_paths(parts), opts),
                 do: merge_copy(root, done ++ ["--", file], opts)

          {:error, reason} ->
            {:error, "could not copy git's index: #{:file.format_error(reason)}"}
        end
      after
        File.rm(copy)
        File.rm(copy <> ".lock")
      end
    end
  end

  defp merge_copy(root, args, opts) do
    before = run(root, ["write-tree"], opts)

    case run(root, ["apply", "--cached", "--3way"] ++ args, opts) do
      {:ok, _out} ->
        same? = match?({:ok, _tree}, before) and run(root, ["write-tree"], opts) == before
        {:ok, if(same?, do: :unchanged, else: :changed)}

      {:error, message} ->
        case conflicted(root, opts) do
          [] -> {:error, message}
          paths -> {:error, {:conflicts, paths}}
        end
    end
  end

  # Both names of a renamed file.
  defp patch_paths(parts) do
    for {name, part} <- parts,
        path <- [name, part[:rename]],
        is_binary(path),
        uniq: true,
        do: path
  end

  # git merges a patch only into a file that is staged as it is on disk, and puts one that is
  # staged and missing on disk back there before anything else.
  defp all_staged(root, {:ok, parts, false}) do
    with {:ok, unstaged} <- differing(root, []) do
      unstaged = MapSet.new(unstaged)

      case Enum.filter(patch_paths(parts), &(&1 in unstaged)) do
        [] ->
          :ok

        paths ->
          {names, more} = Enum.split(paths, 20)

          {:refused,
           "git merges only into files that are staged as they are on disk, and these are not: " <>
             Enum.map_join(names, ", ", &String.replace_invalid/1) <>
             if(more == [], do: "", else: " and #{length(more)} more") <>
             ". Nothing was merged; stage them with `git add -A -- <file>` in #{root}, then " <>
             "merge again"}
      end
    end
  end

  # The names of the files that have the content and the permissions the patch gives them, or are
  # gone. The content goes by the ids in the patch. A file that was only renamed has none: its
  # new name counts as soon as the old one is gone.
  defp as_left(root, files) do
    left =
      for {name, part} <- files,
          same_kind?(Path.join(root, name), part),
          do: {name, part[:id]}

    {known, others} = Enum.split_with(left, &elem(&1, 1))
    same_content(root, known) ++ Enum.map(others, &elem(&1, 0))
  end

  defp same_kind?(path, part) do
    case File.lstat(path) do
      {:ok, %{type: :symlink}} -> !part[:gone] and part[:to] == "120000"
      {:ok, %{type: :regular, mode: mode}} -> !part[:gone] and part[:to] in [nil, git_mode(mode)]
      # A folder can have taken the place of a file that is gone. A repository in the project is one.
      {:ok, %{type: :directory}} -> part[:gone] == true and part[:to] != "160000"
      _nothing_or_other -> part[:gone] == true
    end
  end

  defp git_mode(mode), do: if(Bitwise.band(mode, 0o100) == 0, do: "100644", else: "100755")

  defp same_content(root, files) do
    {links, texts} =
      files
      |> Enum.map(fn {name, id} -> {name, id, File.read_link(Path.join(root, name))} end)
      |> Enum.split_with(&match?({_name, _id, {:ok, _target}}, &1))

    links =
      for {name, id, {:ok, target}} <- links,
          blob = "blob #{byte_size(target)}\0" <> target,
          :sha |> :crypto.hash(blob) |> Base.encode16(case: :lower) |> String.starts_with?(id),
          do: name

    links ++ (texts |> Enum.chunk_every(200) |> Enum.flat_map(&same_texts(root, &1)))
  end

  # git hashes a file as it would store it.
  defp same_texts(root, files) do
    with {:ok, out} <- run(root, ["hash-object", "--"] ++ Enum.map(files, &elem(&1, 0))),
         ids = String.split(out, "\n", trim: true),
         true <- length(ids) == length(files) do
      for {{name, id, _no_link}, hash} <- Enum.zip(files, ids),
          String.starts_with?(hash, id),
          do: name
    else
      _not_all -> []
    end
  end

  # git names a file it could not change as " <path>:", whatever language it speaks.
  defp apply_error(root, file, message) do
    named =
      case changed_paths(root, {:patch, file}) do
        {:ok, %{changes: changes}} ->
          for %{path: path} <- changes, String.contains?(message, " " <> path <> ":"), do: path

        {:error, _unreadable} ->
          []
      end

    cond do
      named != [] -> {:conflicts, Enum.map(named, &String.replace_invalid/1)}
      message =~ ~r/conflict|does not apply|patch failed/ -> {:conflicts, []}
      true -> message
    end
  end

  # A file of its own for a patch on its way in or out, in ncode's own folder of the tree.
  defp tmp_patch(root) do
    dir = Path.join(root, ".swarm_code/tmp")
    File.mkdir_p!(dir)
    Path.join(dir, "delta_#{System.unique_integer([:positive])}.patch")
  end

  @doc """
  Runs `fun` with a file that holds what `branch` changed since `base`, as a patch. The file is
  written by git itself, so its size costs no memory, and is gone afterwards.
  """
  @spec with_branch_patch(String.t(), String.t(), String.t(), (String.t() -> result)) ::
          result | {:error, String.t()}
        when result: term()
  def with_branch_patch(root, base, branch, fun) do
    file = tmp_patch(root)

    try do
      with {:ok, base} <- validate_revision(base),
           {:ok, branch} <- validate_revision(branch),
           {:ok, _} <- run(root, ["diff", "--binary", "--output=" <> file, base, branch, "--"]) do
        fun.(file)
      end
    after
      File.rm(file)
    end
  end

  @typedoc """
  One path a patch or a merge changes, relative to `top`. `from` is the old name of a renamed
  file (which is a change of its own), `kind` is `:other` for what is not a plain file on one
  side: a link, a submodule. `gone?` is true when nothing is left at the path, `mode?` when the
  permissions of a file that stays where it is change.
  """
  @type change :: %{
          path: String.t(),
          from: String.t() | nil,
          kind: :file | :other,
          gone?: boolean(),
          mode?: boolean()
        }

  # Names only: far more than any merge that is still worth listing.
  @list_bytes 4_000_000

  @doc """
  What a patch file, or merging `branch` into HEAD, changes. `base` is the commit the branch
  starts from, nil for the last one it shares with HEAD.

  `top` is the folder of the repository that holds `root`: a project can be a folder inside its
  repository, and git names every path from the top. `cut?` is true when the list was longer
  than what is read, so it is not the whole list.
  """
  @spec changed_paths(String.t(), {:patch, String.t()} | {:merge, String.t() | nil, String.t()}) ::
          {:ok, %{top: String.t(), changes: [change()], cut?: boolean()}} | {:error, String.t()}
  def changed_paths(root, {:patch, file}) do
    top = top(root)

    with {:ok, parts, cut?} <- patch_parts(top, file) do
      {:ok,
       %{
         top: top,
         changes: parts |> Enum.flat_map(&patch_change/1) |> merge_changes(),
         cut?: cut?
       }}
    end
  end

  def changed_paths(root, {:merge, base, branch}) do
    with {:ok, branch} <- validate_revision(branch),
         {:ok, base} <- merge_start(root, base, branch),
         {:ok, theirs, cut?} <- raw_diff(root, [], base, branch),
         {:ok, ours, ours_cut?} <- raw_diff(root, ["--diff-filter=R"], base, "HEAD") do
      # A file the branch edits and the project has renamed since is edited under its new name.
      renamed = for %{path: new, from: old} when is_binary(old) <- ours, into: %{}, do: {old, new}

      changes =
        for %{path: path} = change <- theirs do
          if new = !change.gone? && renamed[path], do: %{change | path: new}, else: change
        end

      {:ok, %{top: top(root), changes: merge_changes(changes), cut?: cut? or ours_cut?}}
    end
  end

  defp merge_start(root, nil, branch), do: merge_base(root, branch)
  defp merge_start(_root, base, _branch), do: validate_revision(base)

  @doc "The last commit `branch` shares with HEAD."
  @spec merge_base(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def merge_base(root, branch) do
    with {:ok, branch} <- validate_revision(branch),
         {:ok, sha} <- run(root, ["merge-base", "HEAD", branch]),
         do: {:ok, String.trim(sha)}
  end

  @doc """
  The top folder of the repository `root` is in, spelled like `root` where that is possible (a
  link can lead into the middle of a repository).
  """
  @spec top(String.t()) :: String.t()
  def top(root) do
    prefix = prefix(root)
    expanded = Path.expand(root)

    if prefix == "" or String.ends_with?(expanded <> "/", "/" <> prefix) do
      prefix |> Path.split() |> Enum.reduce(expanded, fn _segment, dir -> Path.dirname(dir) end)
    else
      case run(root, ["rev-parse", "--show-toplevel"]) do
        {:ok, top} -> String.trim_trailing(top, "\n")
        {:error, _reason} -> expanded
      end
    end
  end

  # The names, from the top of the repository, of the files that `git diff` finds different.
  defp differing(top, args) do
    args = ~w(diff --name-only -z --no-renames --ignore-submodules=all) ++ args

    with {:ok, out} <- run(top, args, raw: true, max_bytes: @list_bytes) do
      if truncated?(out),
        do: {:error, "too many files are changed to compare them all"},
        else: {:ok, records(out)}
    end
  end

  @doc """
  Which of `paths`, named from the top of the repository, are staged with exactly what is on disk:
  a file that is staged as gone is gone. None when git cannot say.
  """
  @spec staged_as_on_disk(String.t(), [String.t()]) :: [String.t()]
  def staged_as_on_disk(_top, []), do: []

  def staged_as_on_disk(top, paths) do
    with {:ok, staged} <- differing(top, ["--cached", "--diff-filter=d"]),
         {:ok, gone} <- differing(top, ["--cached", "--diff-filter=D"]),
         {:ok, unstaged} <- differing(top, []) do
      # One that git no longer has and that is still there is no difference to `git diff`. A
      # folder in its place is not that file.
      still? = &match?({:ok, %{type: type}} when type != :directory, File.lstat(&1))
      gone = Enum.reject(gone, &still?.(Path.join(top, &1)))
      same = MapSet.difference(MapSet.new(staged ++ gone), MapSet.new(unstaged))
      Enum.filter(paths, &(&1 in same))
    else
      {:error, _reason} -> []
    end
  end

  @doc """
  Stages `paths`, named from the top of the repository, as they are on disk: one that is not there
  goes from the index, and one that git ignores is staged all the same.
  """
  @spec stage_from_disk(String.t(), [String.t()], keyword()) :: :ok | {:error, String.t()}
  def stage_from_disk(top, paths, opts \\ []) do
    kinds =
      for path <- paths,
          {:ok, %{type: kind}} <- [File.lstat(Path.join(top, path))],
          do: {path, kind}

    folders = for {path, :directory} <- kinds, do: path
    links = for {path, :symlink} <- kinds, do: path <> "/"

    # git refuses both a folder and what is behind a link. It takes out of the index what stands
    # in the way of a file in that folder or of that link. A file that it was told not to look at
    # (`skip-worktree`) would go from the index, although it is there.
    stage = ~w(update-index --add --remove --replace --ignore-skip-worktree-entries --)

    (paths -- folders)
    |> Enum.reject(&String.starts_with?(&1, links))
    |> Enum.chunk_every(200)
    |> Enum.reduce_while(:ok, fn some, :ok ->
      case run(top, stage ++ some, opts) do
        {:ok, _} -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @no_mode "000000"

  defp change(fields),
    do:
      Map.merge(%{path: "", from: nil, kind: :file, gone?: false, mode?: false}, Map.new(fields))

  defp raw_diff(root, flags, from, to) do
    args = ["diff", "--raw", "-z", "-M", "--no-abbrev"] ++ flags ++ [from, to, "--"]

    with {:ok, out} <- run(root, args, raw: true, max_bytes: @list_bytes),
         do: {:ok, out |> records() |> raw_changes([]), truncated?(out)}
  end

  # `:<old mode> <new mode> <old id> <new id> <status>`, then the path, or both of a rename.
  defp raw_changes([":" <> header, path | rest], acc) do
    case String.split(header, " ") do
      [old, new, _old_id, _new_id, <<status, _similarity::binary>>] ->
        change = raw_change(old, new)

        case {status, rest} do
          {?R, [to | rest]} ->
            raw_changes(rest, [
              %{change | path: to, from: path, mode?: false},
              %{change | path: path, gone?: true, mode?: false} | acc
            ])

          _one_path ->
            raw_changes(rest, [%{change | path: path} | acc])
        end

      _other ->
        raw_changes(rest, acc)
    end
  end

  defp raw_changes(_end_or_cut, acc), do: Enum.reverse(acc)

  defp raw_change(old, new) do
    plain? = plain_mode?(old) and plain_mode?(new)

    change(
      kind: if(plain?, do: :file, else: :other),
      gone?: new == @no_mode,
      mode?: plain? and old != new and @no_mode not in [old, new]
    )
  end

  defp plain_mode?(mode), do: mode == @no_mode or String.starts_with?(mode, "100")

  # One entry a path: a file that becomes a link is two parts of a patch.
  defp merge_changes(changes) do
    changes
    |> Enum.group_by(& &1.path)
    |> then(fn grouped ->
      for path <- changes |> Enum.map(& &1.path) |> Enum.uniq() do
        entries = grouped[path]

        change(
          path: path,
          from: Enum.find_value(entries, & &1.from),
          kind: if(Enum.any?(entries, &(&1.kind == :other)), do: :other, else: :file),
          gone?: Enum.all?(entries, & &1.gone?),
          mode?: Enum.any?(entries, & &1.mode?)
        )
      end
    end)
  end

  defp patch_change({name, header}) do
    kind = if header[:other], do: :other, else: :file

    new =
      change(
        path: name,
        from: header[:rename],
        kind: kind,
        gone?: header[:gone] == true,
        mode?: header[:mode] == true and !header[:rename]
      )

    if header[:rename],
      do: [new, change(path: header[:rename], kind: kind, gone?: true)],
      else: [new]
  end

  # The parts of a patch: the name of a file and what the header says of it. A third element
  # that is true says that there are more; these have names only.
  defp patch_parts(top, file) do
    # `nowarn`: a remark about whitespace would stand between the names.
    args = ["apply", "--numstat", "-z", "--whitespace=nowarn", "--", file]

    with {:ok, out} <- run(top, args, raw: true, max_bytes: @list_bytes) do
      names = out |> records() |> Enum.map(&(&1 |> String.split("\t", parts: 3) |> List.last()))

      if truncated?(out),
        do: {:ok, Enum.map(names, &{&1, %{}}), true},
        else: with_headers(names, file)
    end
  end

  defp with_headers(names, file) do
    with {:ok, headers} <- patch_headers(file) do
      if length(names) == length(headers),
        do: {:ok, Enum.zip(names, headers), false},
        else: {:error, "git and the patch do not agree about the files it changes"}
    end
  end

  # As much of a line as is looked at: the longest name there is, as git writes one it quotes.
  @line_bytes 20_000

  # What the header lines of each part of a patch say, in the order of `--numstat`. The lines of
  # a text or a binary part never start like one: they start with a sign or have no spaces. One
  # of those can be as long as its file, so the patch is read in chunks and no line is put
  # together past its start.
  defp patch_headers(file) do
    {last, parts} =
      file
      |> File.stream!(65_536)
      |> Enum.reduce({"", []}, fn chunk, {start, parts} ->
        [rest | lines] = :binary.split(chunk, "\n", [:global])
        Enum.reduce(lines, {start_of(start, rest), parts}, &{start_of("", &1), header_line(&2)})
      end)

    {:ok, Enum.reverse(header_line({last, parts}))}
  rescue
    error in File.Error -> {:error, Exception.message(error)}
  end

  defp start_of(start, rest),
    do: start <> binary_part(rest, 0, min(byte_size(rest), @line_bytes - byte_size(start)))

  defp header_line({"diff --git " <> _names, parts}), do: [%{} | parts]
  defp header_line({_before_the_first, []}), do: []
  defp header_line({line, [part | parts]}), do: [patch_header(line, part) | parts]

  defp patch_header("rename from " <> name, part), do: Map.put(part, :rename, unquote_name(name))

  defp patch_header("new mode " <> mode, part),
    do: mode |> file_mode(part) |> Map.put(:mode, true)

  defp patch_header("new file mode " <> mode, part), do: file_mode(mode, part)

  defp patch_header("deleted file mode " <> mode, part),
    do: mode |> file_mode(part) |> Map.put(:gone, true)

  defp patch_header("index " <> ids, part) do
    [ids | mode] = String.split(ids)
    part = if mode == [], do: part, else: file_mode(hd(mode), part)

    case String.split(ids, "..") do
      [_old, new] when not is_map_key(part, :gone) -> Map.put(part, :id, :binary.copy(new))
      _gone -> part
    end
  end

  defp patch_header(_line, part), do: part

  # `to` is the mode of the file that the patch leaves.
  defp file_mode(mode, part) do
    part = Map.put(part, :to, mode |> String.trim() |> :binary.copy())
    if plain_mode?(mode), do: part, else: Map.put(part, :other, true)
  end

  # git writes a name with a quote, a backslash or a control character as a C string. Copied, as
  # all that is kept of a header: a part of a chunk would keep the chunk.
  defp unquote_name("\"" <> quoted), do: quoted |> String.replace_suffix("\"", "") |> unescape([])
  defp unquote_name(name), do: :binary.copy(name)

  @escapes %{?a => 7, ?b => 8, ?t => 9, ?n => 10, ?v => 11, ?f => 12, ?r => 13}

  defp unescape(<<"\\", a, b, c, rest::binary>>, acc) when a in ?0..?3 and b in ?0..?7,
    do: unescape(rest, [acc, (a - ?0) * 64 + (b - ?0) * 8 + (c - ?0)])

  defp unescape(<<"\\", char, rest::binary>>, acc),
    do: unescape(rest, [acc, Map.get(@escapes, char, char)])

  defp unescape(<<char, rest::binary>>, acc), do: unescape(rest, [acc, char])
  defp unescape(<<>>, acc), do: IO.iodata_to_binary(acc)

  @doc """
  Adds `line` to the repository's `info/exclude` when it is not there yet.

  spec 73 T13: the file is resolved through `git rev-parse --git-path`, which
  answers the common dir's `info/exclude` for a linked worktree — the old
  `<root>/.git/info/exclude` guess wrote nothing when `.git` was a file, so a
  project rooted in a worktree never excluded `.swarm_code/` or the ownership
  marker (spec 72 R5) and every worker committed the marker.
  """
  @spec exclude!(String.t(), String.t()) :: :ok
  def exclude!(root, line) do
    case run(root, ["rev-parse", "--git-path", "info/exclude"]) do
      {:ok, out} -> add_exclude_line(Path.expand(String.trim(out), root), line)
      {:error, _not_a_repo} -> :ok
    end
  rescue
    _ -> :ok
  end

  defp add_exclude_line(file, line) do
    File.mkdir_p(Path.dirname(file))

    current =
      case File.read(file) do
        {:ok, text} -> text
        _ -> ""
      end

    unless line in String.split(current, "\n") do
      prefix = if current == "" or String.ends_with?(current, "\n"), do: "", else: "\n"
      File.write(file, current <> prefix <> line <> "\n")
    end

    :ok
  end
end
