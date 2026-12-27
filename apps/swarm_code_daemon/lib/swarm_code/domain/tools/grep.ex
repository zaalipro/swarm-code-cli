defmodule SwarmCode.Domain.Tools.Grep do
  @moduledoc "Search file contents with a regular expression."
  @behaviour SwarmCode.Domain.Tools.Tool

  alias SwarmCode.Domain.Git
  alias SwarmCode.Domain.Tools.Path
  alias SwarmCode.Domain.Tools.Ripgrep

  @max_file_size 1_000_000

  # Spec 51 §7.2 (R20): OTP's default `match_limit` is 10 000 000 — `(a+)+$` on
  # 100 41-character lines pinned a scheduler for 13.1 s. At 100 000 the same
  # pattern gives up after 1.4 ms and the op says what is wrong.
  @match_limit 100_000
  @max_line 4_096

  @impl true
  def name, do: "grep"

  @impl true
  # Spec 54 §5 (54c H9): what it skips and where it stops.
  def description,
    do:
      "Search file contents with a regular expression (Elixir/PCRE syntax, case-sensitive) " <>
        "and return matching lines as \"path:line: text\". Searches the project tree under " <>
        "path, skipping binaries, links, files over 1 MB and the usual ignored directories; " <>
        "lines are cut at 4 096 characters and the result stops at max_results, so a broad pattern " <>
        "returns a truncated sample rather than everything. It reports where matches are, " <>
        "not the surrounding code — read_file the hits you care about."

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "pattern" => %{"type" => "string", "description" => "Regular expression"},
        "path" => %{
          "type" => "string",
          "description" => "Directory or file to search (default \".\")"
        },
        "glob" => %{"type" => "string", "description" => "File name glob, e.g. \"*.ex\""},
        "max_results" => %{"type" => "integer", "description" => "1-500 (default 100)"}
      },
      "required" => ["pattern"]
    }
  end

  @impl true
  def permission(_args), do: :read

  @impl true
  def title(args), do: "grep " <> SwarmCode.Domain.Tools.arg_text(args["pattern"] || "")

  @impl true
  def run(args, ctx, progress) do
    with {:ok, abs} <- Path.resolve_read(ctx, args["path"] || ".") do
      source = to_string(args["pattern"])
      max = clamp(args["max_results"] || 100, 1, 500)

      case Regex.compile(source, "") do
        {:error, {msg, _}} ->
          {:error, "invalid regex: #{msg}"}

        {:ok, re} ->
          wider = wider_pattern(source)
          compiled = {Regex.re_pattern(re), file_filter(wider)}
          files = file_candidates(abs, args["glob"], ctx, wider)
          scan(files, compiled, max, ctx.project_root, progress)
      end
    end
  end

  # spec 70 C3: true when rg is available and supports --pcre2.
  defp use_rg?, do: Ripgrep.available?() and Ripgrep.pcre2?()

  @ignored_globs ~w(_build* .git deps node_modules .elixir_ls .superpowers .DS_Store cover doc)

  # Which files are searched is decided by `Path.walk/3` alone, except when git gives no answer:
  # then only ripgrep knows what is ignored, and its files stand. Confinement runs there per
  # entry, before a file is ever stat-ed or read, and the ignored directories are pruned before
  # they are entered (spec 51 §7.1, E3). Links are not followed: their targets are inside the
  # project and found under their own names, and ripgrep does not list them either.
  #
  # spec 70 G1: when rg is available it names the files that can have a match, and the walk only
  # looks at those. rg cannot restrict matching to the first 4 KB of a line (spec 51 §7.2), so
  # the scanner handles every line-level contract: 4 KB window, match_limit backtracking
  # refusal, progress detail, and output formatting.
  defp file_candidates(abs, glob, ctx, wider) do
    # pass 77 C-FEAT-12: a walk inside an extra read-only root is confined to it.
    root = Path.read_root(ctx, abs)
    opts = [glob: glob, links: false]

    cond do
      File.regular?(abs) ->
        [abs]

      not File.dir?(abs) ->
        []

      wider != nil and use_rg?() and Path.direct?(root, abs) ->
        case rg_candidates(wider, abs, root, glob, SwarmCode.Domain.Tools.timeout(ctx)) do
          {:ok, paths} -> Path.walk(root, abs, [only: paths] ++ opts)
          :fallback -> Path.walk(root, abs, opts)
        end

      true ->
        Path.walk(root, abs, opts)
    end
  end

  # At least every file of the walk that can have a match. rg reads the ignore files, so it
  # passes over a file that is tracked although its name is ignored: git names those. And it
  # finds nothing in an ignored directory, where the walk goes when the search starts there:
  # that is searched again without the ignore files. git is asked while rg searches; the walk
  # needs its answer anyway.
  #
  # When git does not answer, the walk does not know what is ignored, and matches in there could
  # fill the result before those of the project. rg reads the ignore files itself, so what it
  # found is kept, without the tracked files whose names are ignored.
  defp rg_candidates(pattern, abs, root, glob, timeout) do
    checkout = Path.checkout(root, abs)
    hits = Task.async(fn -> rg_hits(pattern, abs, glob, timeout, []) end)
    tracked = Task.async(fn -> Git.tracked_ignored(checkout) end)
    all_ignored? = Path.all_ignored?(checkout, abs)
    hits = Task.await(hits, :infinity)
    tracked = Task.await(tracked, :infinity)

    hits =
      if all_ignored?, do: rg_hits(pattern, abs, glob, timeout, ["--no-ignore"]), else: hits

    case {hits, tracked} do
      {{:ok, paths}, {:ok, names}} ->
        {:ok, Enum.map(names, &Elixir.Path.join(checkout, Path.as_listed(&1))) ++ paths}

      {{:ok, paths}, {:error, :failed}} ->
        {:ok, paths}

      _incomplete ->
        :fallback
    end
  end

  # spec 74 BUGS-22: the pattern was a positional argument, so `-v`, `-e`,
  # `--json` or `--` made the *path* the pattern and rg read the port's stdin,
  # which never closes — the op hung until Stop; `--help` printed help and the
  # answer was a false "no matches". The pattern goes in `--regexp=`, the path
  # after `--`, rg's own messages never enter the file set, `--no-config`
  # keeps a `RIPGREP_CONFIG_PATH` (and its `--pre`) out, and the run is a
  # port with a deadline and a byte bound: a timeout, a bound hit or any
  # failure falls back to the Elixir scan, and the process tree is reaped.
  @rg_max_bytes 8_000_000

  # rg looks at the bytes, as the scanner does: no Unicode classes, no text encoding guessed from
  # a byte-order mark, and no opinion of its own on what is binary. `.ignore` files mean nothing
  # to git. The size limit is above the scanner's.
  @rg_args ["--no-config", "--pcre2", "--no-unicode", "--text", "--encoding=none"] ++
             ["--files-with-matches", "--null", "--no-follow", "--color=never"] ++
             ["--no-messages", "--max-filesize=1M", "--hidden", "--no-ignore-dot"]

  defp rg_hits(pattern, abs_path, glob, timeout, extra) do
    rg = Ripgrep.rg_path()
    skip = Enum.flat_map(@ignored_globs, &["--glob", "!#{&1}"])

    # Search `.` with `cd: abs_path` so `--glob` matches relative to `abs_path`
    # just like `Path.walk/3`; `skip` comes after the user's glob so ignored
    # directories stay excluded under ripgrep's last-match-wins precedence.
    args = @rg_args ++ extra ++ rg_glob_args(glob) ++ skip ++ ["--regexp=" <> pattern, "--", "."]

    # spec 74 ARCHITECTURE-19: the shared bounded runner. A cut at the byte
    # bound would silently drop matches, so it falls back like a timeout.
    case SwarmCode.Domain.OSProcess.run(rg, args,
           cd: abs_path,
           env: [{"HOME", System.user_home!()}],
           stderr_to_stdout: false,
           timeout: timeout,
           max_bytes: @rg_max_bytes
         ) do
      {:ok, code, output, false} when code in [0, 1] ->
        {:ok,
         output
         |> Path.as_listed()
         |> String.split(<<0>>, trim: true)
         |> Enum.map(&Elixir.Path.join(abs_path, &1))}

      _failed_timed_out_or_too_big ->
        :fallback
    end
  rescue
    _ -> :fallback
  end

  # A glob goes to rg only when it means the same there: `**` as a whole part of a path, else
  # plain characters, `*` and `{a,b}`. With any other rg would hide files from the walk, which
  # matches the glob itself in any case.
  @rg_glob_part ~r/\A(?:[\w.+-]|\*(?!\*)|\{[\w.+-]+(?:,[\w.+-]+)*\})+\z/

  defp rg_glob_args(glob) when is_binary(glob) do
    parts = String.split(glob, "/")
    same? = Enum.all?(parts, &(&1 == "**" or Regex.match?(@rg_glob_part, &1)))
    if same?, do: ["--glob=" <> glob], else: []
  end

  defp rg_glob_args(_glob), do: []

  # Spec 51 §7.1: 539 files of this repository are 191 000 lines, and one
  # `:re.run` per line is 140 ms of NIF overhead for a pattern that matches
  # nothing at all. The same pattern compiled with `m` — so `^` and `$` still
  # mean "line" — is run **once** over the whole file first, and only a file
  # that can match is split and walked line by line.
  #
  # The file is searched for `wider_pattern/1`, which matches in every file with a line that the
  # line-by-line pass matches; so it also serves rg.
  defp file_filter(nil), do: nil

  defp file_filter(wider) do
    case Regex.compile(wider, "m") do
      {:ok, re} -> Regex.re_pattern(re)
      {:error, _reason} -> nil
    end
  end

  # A line is matched on its first 4 KB with nothing before or after them, so what looks at its
  # surroundings can hold there and not in the file: `$` and `\b` at the cut, `\z` and `\A` at
  # every line. The wider pattern leaves these out. `^` stays: a line starts where it starts.
  #
  # There is no such simple pattern for a lookahead or lookbehind, nor for an atomic group or a
  # possessive repeat, which take more in the file than the line has and never give it back.
  # With these, with a `(*VERB)`, and with an option that changes how the pattern itself is
  # read, the answer is nil and every file is matched line by line, without rg. So it is for
  # whatever this does not know: that costs time, and the other mistake costs matches.
  @token ~r/\\.|\[\^?\]?(?:\[:\^?[a-z]+:\]|\\.|[^\]\\])*\]|./s
  @surroundings ["$", "\\b", "\\B", "\\A", "\\z", "\\Z", "\\G"]
  @not_line_safe ["\\Q", "\\c", "\\g", "\\X", "\\R", "[:>:]"]
  @not_line_safe_shape ~r/\(\*|\(\?(?![ims]*[:)])|[*+?}]\+|\[/

  defp wider_pattern(source) do
    tokens = @token |> Regex.scan(source) |> List.flatten()
    # An escaped character and a class count as one character, whatever is in them.
    shape = Enum.map_join(tokens, &if(byte_size(&1) > 1, do: "x", else: &1))

    if String.contains?(source, @not_line_safe) or Regex.match?(@not_line_safe_shape, shape),
      do: nil,
      else: Enum.map_join(tokens, &if(&1 in @surroundings, do: "(?:)", else: &1))
  end

  defp scan(files, pattern, max, root, progress) do
    total = length(files)

    result =
      files
      |> Enum.with_index(1)
      |> Enum.reduce_while({[], 0}, fn {file, i}, {acc, count} ->
        if rem(i, 25) == 0 do
          progress.(div(i * 100, max(total, 1)), "#{i}/#{total} files")
        end

        case scan_file(file, pattern, max, root, acc, count) do
          {:error, message} -> {:halt, {:error, message}}
          {acc, count} when count >= max -> {:halt, {acc, count}}
          {acc, count} -> {:cont, {acc, count}}
        end
      end)

    case result do
      {:error, message} ->
        {:error, message}

      {lines, _count} ->
        progress.(100, "#{total}/#{total} files")
        lines = Enum.reverse(lines)

        cond do
          lines == [] -> {:ok, "no matches"}
          length(lines) >= max -> {:ok, Enum.join(lines, "\n") <> "\n…[max_results reached]"}
          true -> {:ok, Enum.join(lines, "\n")}
        end
    end
  end

  defp scan_file(file, pattern, max, root, acc, count) do
    with {:ok, %{size: size}} when size <= @max_file_size <- File.stat(file, time: :posix),
         {:ok, content} <- read_text(file, size) do
      scan_content(content, file, pattern, max, root, acc, count)
    else
      _ -> {acc, count}
    end
  end

  defp scan_content(content, file, {pattern, filter}, max, root, acc, count) do
    # A file-level `:match_limit` deliberately falls through to the line pass:
    # that pass is what names the line in the error (spec 51 §7.2).
    if prefilter(filter, content) == :nomatch do
      {acc, count}
    else
      rel = Path.relative(root, file)

      content
      |> lines()
      |> Enum.with_index(1)
      |> Enum.reduce_while({acc, count}, fn {line, n}, {acc, count} ->
        cond do
          count >= max ->
            {:halt, {acc, count}}

          true ->
            case match_line(pattern, line) do
              :match ->
                text = "#{rel}:#{n}: #{String.slice(String.trim_trailing(line), 0, 300)}"
                {:cont, {[text | acc], count + 1}}

              :nomatch ->
                {:cont, {acc, count}}

              :match_limit ->
                {:halt, {:error, "the pattern backtracks too much on #{rel}:#{n} — simplify it"}}
            end
        end
      end)
    end
  end

  # What follows the last line ending is a line only when there is something.
  defp lines(""), do: []

  defp lines(content) do
    text =
      if String.ends_with?(content, "\n"),
        do: binary_part(content, 0, byte_size(content) - 1),
        else: content

    String.split(text, "\n")
  end

  defp prefilter(nil, _content), do: :match

  defp prefilter(pattern, content) do
    case :re.run(content, pattern, [
           {:capture, :none},
           {:match_limit, @match_limit},
           :report_errors
         ]) do
      :nomatch -> :nomatch
      _match_or_error -> :match
    end
  end

  # Spec 51 §7.1 (E3): the whole file used to be read before the binary sniff
  # looked at its first 8 000 bytes — 228 MB of reads per op on this repository.
  # The head comes first now and the rest is only read when the head is text.
  @sniff 8_192

  # `:raw` matters: without it every `open`/`read`/`close` is a message round
  # trip through the file server, which is 2 000 round trips for one grep of
  # this repository (spec 51 §7.1).
  defp read_text(file, size) do
    case :file.open(file, [:read, :binary, :raw]) do
      {:ok, fd} ->
        try do
          read_text(fd, size, :file.read(fd, @sniff))
        after
          :file.close(fd)
        end

      {:error, _reason} ->
        :error
    end
  end

  defp read_text(_fd, _size, :eof), do: {:ok, ""}
  defp read_text(_fd, _size, {:error, _reason}), do: :error

  defp read_text(fd, size, {:ok, head}) do
    count_read(byte_size(head))

    cond do
      binary?(head) ->
        :error

      byte_size(head) >= size ->
        {:ok, head}

      true ->
        case :file.read(fd, size - byte_size(head)) do
          {:ok, rest} ->
            count_read(byte_size(rest))
            {:ok, head <> rest}

          :eof ->
            {:ok, head}

          {:error, _reason} ->
            :error
        end
    end
  end

  # Spec 51 §7.1: the acceptance test needs the bytes one op actually read off
  # the disk. Production never sets the key and pays one `Process.get/1` per
  # file; a test puts a `:counters` reference there and reads it back.
  defp count_read(bytes) do
    case Process.get(:read_counter) do
      nil -> :ok
      counter -> :counters.add(counter, 1, bytes)
    end
  end

  defp match_line(pattern, line) do
    subject = binary_part(line, 0, min(byte_size(line), @max_line))

    case :re.run(subject, pattern, [
           {:capture, :none},
           {:match_limit, @match_limit},
           :report_errors
         ]) do
      :match -> :match
      :nomatch -> :nomatch
      {:error, _reason} -> :match_limit
    end
  end

  @doc false
  @spec binary?(binary()) :: boolean()
  def binary?(content) do
    head = binary_part(content, 0, min(byte_size(content), @sniff))
    :binary.match(head, <<0>>) != :nomatch
  end

  # spec 68 T19: delegate to the shared Tools.clamp/3.
  defp clamp(value, min_v, max_v), do: SwarmCode.Domain.Tools.clamp(value, min_v, max_v)
end
