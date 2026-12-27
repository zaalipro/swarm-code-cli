defmodule SwarmCode.Domain.Tools.GrepTest do
  # not async: a test switches ripgrep off for the whole VM
  use ExUnit.Case, async: false

  alias SwarmCode.Domain.Fixtures
  alias SwarmCode.Domain.Tools
  alias SwarmCode.Domain.Tools.Ripgrep

  setup do
    dir = Fixtures.tmp_dir()
    File.mkdir_p!(Path.join(dir, "lib"))
    File.mkdir_p!(Path.join(dir, "_build"))
    File.write!(Path.join([dir, "lib", "a.ex"]), "defmodule A do\n  def x, do: 1\nend\n")
    File.write!(Path.join([dir, "lib", "b.txt"]), "def x here\ndef x again\n")
    File.write!(Path.join([dir, "_build", "c.ex"]), "def x, do: 2\n")
    File.write!(Path.join(dir, "bin.dat"), <<0, 1, 2, "def x">>)

    {:ok, dir: dir, ctx: %{project_root: dir}, p: fn _, _ -> :ok end}
  end

  test "finds matches and skips ignored dirs and binaries", %{ctx: ctx, p: p} do
    assert {:ok, "lib/a.ex:2:   def x, do: 1"} =
             Tools.run("grep", %{"pattern" => "def x, do: 1"}, ctx, p)
  end

  test "glob restricts files", %{ctx: ctx, p: p} do
    assert {:ok, out} = Tools.run("grep", %{"pattern" => "def x", "glob" => "*.txt"}, ctx, p)
    assert out =~ "lib/b.txt:1"
    refute out =~ "lib/a.ex"
  end

  test "no matches", %{ctx: ctx, p: p} do
    assert {:ok, "no matches"} = Tools.run("grep", %{"pattern" => "zzzz"}, ctx, p)
  end

  test "invalid regex", %{ctx: ctx, p: p} do
    assert {:error, "invalid regex: " <> _} = Tools.run("grep", %{"pattern" => "("}, ctx, p)
  end

  test "max_results caps the output", %{ctx: ctx, p: p} do
    assert {:ok, out} = Tools.run("grep", %{"pattern" => "def x", "max_results" => 1}, ctx, p)
    assert String.ends_with?(out, "\n…[max_results reached]")
  end

  test "progress ends with the file count", %{ctx: ctx} do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    p = fn pct, detail -> Agent.update(agent, &[{pct, detail} | &1]) end

    assert {:ok, _} = Tools.run("grep", %{"pattern" => "def x"}, ctx, p)
    calls = Agent.get(agent, & &1)
    assert {100, detail} = hd(calls)
    assert detail =~ ~r|^\d+/\d+ files$|
  end

  # Sakana task 2: the starting directory passed confinement, but the wildcard
  # then walked a symlink out of the project.
  test "a symlinked directory outside the root is not searched", %{dir: dir, ctx: ctx, p: p} do
    outside = Fixtures.tmp_dir()
    File.write!(Path.join(outside, "secret.txt"), "def x SUPERSECRET\n")
    File.ln_s!(outside, Path.join(dir, "escape"))

    assert {:ok, out} = Tools.run("grep", %{"pattern" => "def x"}, ctx, p)
    refute out =~ "SUPERSECRET"
    refute out =~ "secret.txt"
    assert out =~ "lib/b.txt"
  end

  test "a symlinked file outside the root is not read", %{dir: dir, ctx: ctx, p: p} do
    outside = Fixtures.tmp_dir()
    File.write!(Path.join(outside, "secret.txt"), "def x SUPERSECRET\n")
    File.ln_s!(Path.join(outside, "secret.txt"), Path.join(dir, "leak.txt"))

    assert {:ok, out} = Tools.run("grep", %{"pattern" => "def x"}, ctx, p)
    refute out =~ "SUPERSECRET"
    assert out =~ "lib/b.txt"
  end

  test "a symlink cycle does not wedge the search", %{dir: dir, ctx: ctx, p: p} do
    File.ln_s!("loop", Path.join(dir, "loop"))

    task = Task.async(fn -> Tools.run("grep", %{"pattern" => "def x"}, ctx, p) end)
    assert {:ok, out} = Task.await(task, 5_000)
    assert out =~ "lib/b.txt"
  end

  describe "pass45 (spec 51 §7.1)" do
    test "every _build* directory is skipped, not only _build", %{dir: dir, ctx: ctx, p: p} do
      File.mkdir_p!(Path.join(dir, "_build.noindex/lib"))
      File.write!(Path.join(dir, "_build.noindex/lib/gen.ex"), "def x, do: 3\n")

      assert {:ok, out} = Tools.run("grep", %{"pattern" => "def x"}, ctx, p)
      refute out =~ "_build"
      assert out =~ "lib/b.txt"
    end

    test "a binary whose NUL is in the first 8 KB is never read past its head", %{
      dir: dir,
      ctx: ctx,
      p: p
    } do
      File.write!(Path.join(dir, "big.bin"), <<0>> <> String.duplicate("def x here\n", 50_000))

      counter = :counters.new(1, [:write_concurrency])
      Process.put(:read_counter, counter)
      assert {:ok, out} = Tools.run("grep", %{"pattern" => "def x here"}, ctx, p)
      read = :counters.get(counter, 1)
      Process.delete(:read_counter)

      refute out =~ "big.bin"
      assert out =~ "lib/b.txt"
      # 8 KB of `big.bin` plus the two small text files, not its 550 KB.
      assert read < 20_000
    end

    test "a glob with a directory part matches the path under the search root", %{
      dir: dir,
      ctx: ctx,
      p: p
    } do
      File.mkdir_p!(Path.join(dir, "lib/nested"))
      File.write!(Path.join([dir, "lib", "nested", "c.ex"]), "def x deep\n")

      assert {:ok, out} =
               Tools.run("grep", %{"pattern" => "def x", "glob" => "lib/**/*.ex"}, ctx, p)

      assert out =~ "lib/a.ex"
      assert out =~ "lib/nested/c.ex"
      refute out =~ "b.txt"
    end
  end

  describe "pass45 (spec 51 §7.2)" do
    test "a pattern that backtracks is refused, not run to the end", %{dir: dir, ctx: ctx, p: p} do
      File.write!(Path.join(dir, "bt.txt"), String.duplicate("a", 40) <> "b\n")

      result = Tools.run("grep", %{"pattern" => "(a+)+$"}, ctx, p)

      assert {:error, "the pattern backtracks too much on bt.txt:1 — simplify it"} = result
    end

    # spec 74 ARCHITECTURE-24: wall-clock budget, run with `mix test --only perf`.
    @tag :perf
    test "perf: the backtracking pattern is refused within 1 s", %{dir: dir, ctx: ctx, p: p} do
      File.write!(Path.join(dir, "bt.txt"), String.duplicate("a", 40) <> "b\n")
      {micros, result} = :timer.tc(fn -> Tools.run("grep", %{"pattern" => "(a+)+$"}, ctx, p) end)
      assert {:error, _} = result
      assert micros < 1_000_000
    end

    test "a line longer than 4 KB is matched on its first 4 KB", %{dir: dir, ctx: ctx, p: p} do
      File.write!(Path.join(dir, "long.txt"), String.duplicate("x", 5_000) <> "needle\n")

      assert {:ok, "no matches"} = Tools.run("grep", %{"pattern" => "needle"}, ctx, p)
      assert {:ok, out} = Tools.run("grep", %{"pattern" => "^x+"}, ctx, p)
      assert out =~ "long.txt:1"
    end
  end

  # The answer of a search with ripgrep (when there is one) and without it, which must be one.
  defp both_ways(args, ctx) do
    p = fn _, _ -> :ok end
    on_exit(&Ripgrep.reset_cache/0)

    Ripgrep.reset_cache()
    with_rg = Tools.run("grep", args, ctx, p)
    :persistent_term.put({Ripgrep, :rg_path}, nil)
    :persistent_term.put({Ripgrep, :pcre2}, false)
    without = Tools.run("grep", args, ctx, p)

    assert with_rg == without,
           "#{inspect(args)}\nrg:  #{inspect(with_rg)}\nnot: #{inspect(without)}"

    without
  end

  defp lines_found({:ok, "no matches"}), do: []

  defp lines_found({:ok, out}),
    do: out |> String.split("\n") |> Enum.map(&hd(String.split(&1, ": ")))

  describe "a line matches the same whatever stands around it" do
    test "a pattern that looks at what follows sees the end of the line", %{dir: dir, ctx: ctx} do
      File.write!(Path.join(dir, "todo.txt"), "TODO\nnext\n")
      # the 4 KB a line is matched on end right after the word
      File.write!(Path.join(dir, "cut.txt"), String.duplicate("x", 4_092) <> "TODO and on\n")

      for pattern <- ["TODO(?!\\s)", "TODO$", "TODO\\z", "TODO\\Z", "TODO\\b", "(TODO$|nothing)"] do
        for args <- [%{}, %{"path" => "todo.txt"}] do
          assert "todo.txt:1" in lines_found(both_ways(Map.put(args, "pattern", pattern), ctx))
        end

        for args <- [%{}, %{"path" => "cut.txt"}] do
          assert "cut.txt:1" in lines_found(both_ways(Map.put(args, "pattern", pattern), ctx))
        end
      end
    end

    # Each file has one kind of text, so that no other line lets a missed file through.
    @texts %{
      "a_word.txt" => "TODO\nnext\n",
      "b_last.txt" => "first\nTODO",
      "c_blank.txt" => "one\n\n  \ntwo\n",
      "d_crlf.txt" => "TODO\r\nnext\r\n",
      "e_cut.txt" => String.duplicate("x", 4_092) <> "TODOS\n",
      "f_long.txt" => String.duplicate("a ", 2_100) <> "TODO\n",
      "g_repeat.txt" => "aaa\nab\n",
      "h_signs.txt" => "a$b [x] a\\b (TODO$)\n",
      "i_utf8.txt" => "café “TODO”\n",
      "j_latin1.txt" => "caf\xE9 TODO\n",
      "k_mark.txt" => "\uFEFFTODO\nnext\n",
      "l_late_nul.txt" => String.duplicate("filler\n", 1_500) <> "TODO \0\nnext\n",
      "m_empty.txt" => ""
    }

    @patterns [
      "TODO",
      "todo",
      "(?i)todo",
      "^TODO",
      "TODO$",
      "^TODO$",
      "^$",
      "^\\s*$",
      "x*",
      "\\ATODO",
      "\\Anext\\z",
      "TODO\\Z",
      "\\bTODO\\b",
      "\\BODO",
      "\\Gnext",
      "TODO|next$",
      "(TODO|nope)$",
      "TODO.",
      "TODO.?$",
      "TODO[^S]*$",
      "TODO\\s*$",
      "TODO\\r$",
      "(?s)TODO.",
      "(?m)^next$",
      "(?m:next$)",
      "TODO(?=S)",
      "TODO(?=\\s)",
      "TODO(?!\\s)",
      "TODO(?!S)",
      "TODO(?!.)",
      "(?<!\\n)next",
      "(?<=\\n)next",
      "(?<=O)$",
      "(?<!x)TODO",
      "(?<w>TODO)$",
      "(?>a+)b",
      "(?>\\s*)$",
      "[^b]++$",
      "\\s*+\\z",
      "a{2}+$",
      "a+?$",
      "(a)\\1$",
      "(?:^|\\s)TODO(?:\\s|$)",
      "a\\$b",
      "a[$]b",
      "[]$]b",
      "[\\]$]b",
      "[[:alpha:]$]b",
      "[[:<:]]TODO[[:>:]]",
      "\\Q$\\Eb",
      "[\\Q]$\\E]b",
      "\\QTODO$",
      "a\\\\b",
      "\\x54ODO",
      "TODO\\K$",
      "\\R",
      "\\X\\z",
      "TODO\\N",
      "TODO\\n",
      "TODO\nnext",
      "(?x) TODO $ # the end",
      "(?-i)TODO",
      "(?i:todo)$",
      "(*UCP)TODO$",
      "caf\\W",
      "caf..?$",
      "café",
      "caf\\xE9",
      "“TODO”$",
      "\\xEF\\xBB\\xBFTODO$",
      "^.TODO",
      "\\0",
      "^.{4097}"
    ]

    test "every kind of pattern finds the lines it matches, and no others" do
      dir = Fixtures.tmp_dir()
      for {name, text} <- @texts, do: File.write!(Path.join(dir, name), text)

      for pattern <- @patterns do
        {:ok, re} = Regex.compile(pattern, "")

        expected =
          for {name, text} <- Enum.sort(@texts),
              {line, n} <-
                text
                |> String.replace_suffix("\n", "")
                |> String.split("\n")
                |> Enum.with_index(1),
              text != "",
              Regex.match?(re, binary_part(line, 0, min(byte_size(line), 4_096))),
              do: "#{name}:#{n}"

        args = %{"pattern" => pattern, "max_results" => 500}
        found = both_ways(args, %{project_root: dir})
        assert {pattern, numbers(found)} == {pattern, Enum.take(expected, 500)}

        for name <- ~w(b_last.txt e_cut.txt l_late_nul.txt) do
          one = both_ways(Map.put(args, "path", name), %{project_root: dir})
          expected = Enum.filter(expected, &String.starts_with?(&1, name))
          assert {pattern, name, numbers(one)} == {pattern, name, Enum.take(expected, 500)}
        end
      end
    end

    defp numbers({:ok, "no matches"}), do: []

    defp numbers({:ok, out}),
      do: ~r/^(\w+\.txt:\d+): /m |> Regex.scan(out, capture: :all_but_first) |> List.flatten()
  end

  describe "which files are searched" do
    setup do
      dir = Fixtures.tmp_dir()

      write = fn name, text ->
        path = Path.join(dir, name)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, text)
      end

      write.(".gitignore", "dist/\n*.log\n.venv/\n/target\n")
      write.("lib/a.ex", "needle\n")
      write.(".hidden/b.txt", "needle\n")
      write.(".swarm_code/notes.md", "needle\n")
      write.("_build/c.txt", "needle\n")
      write.("lib/node_modules/d.js", "needle\n")
      write.("debug.log", "needle\n")
      write.("dist/e.js", "needle\n")
      write.("target/f.rs", "needle\n")
      write.(".venv/.gitignore", "*\n")
      write.(".venv/lib/g.py", "needle\n")
      # tracked, whatever the ignore file says about their names
      write.("dist/kept.js", "needle\n")
      write.("lib/kept.log", "needle\n")
      # ripgrep's own ignore file means nothing to git
      write.(".ignore", "h.txt\n")
      write.("lib/h.txt", "needle\n")
      write.("lib/mark.txt", "\uFEFFneedle\n")
      write.("lib/early_nul.bin", "\0needle\n")
      write.("lib/late_nul.txt", String.duplicate("filler\n", 1_500) <> "\0\nneedle\n")
      write.("lib/million.txt", "needle\n" <> String.duplicate("x", 1_000_000 - 7))
      write.("lib/over.txt", "needle\n" <> String.duplicate("x", 1_000_000 - 6))
      write.("lib/cafe\u0301.txt", "needle\n")
      # another checkout, with ignore files of its own
      write.("vendor/clone/.gitignore", "*.tmp\n")
      write.("vendor/clone/i.txt", "needle\n")
      write.("vendor/clone/j.tmp", "needle\n")
      write.("vendor/clone/k.log", "needle\n")

      File.ln_s!("a.ex", Path.join(dir, "lib/link.ex"))
      File.ln_s!("lib", Path.join(dir, "linked"))

      git = fn args, cd ->
        {_out, 0} = System.cmd("git", args, cd: cd, stderr_to_stdout: true)
      end

      git.(["init", "-q"], dir)
      git.(["add", "--force", "dist/kept.js", "lib/kept.log", "lib/a.ex"], dir)
      git.(["init", "-q"], Path.join(dir, "vendor/clone"))

      {:ok, dir: dir, ctx: %{project_root: dir}}
    end

    defp files({:ok, "no matches"}), do: []

    defp files({:ok, out}),
      do: ~r/^(.+?):\d+: /m |> Regex.scan(out, capture: :all_but_first) |> List.flatten()

    test "the same ones with ripgrep and without it", %{ctx: ctx} do
      composed = String.normalize("lib/cafe\u0301.txt", :nfc)
      search = &files(both_ways(Map.put(&1, "pattern", "needle"), ctx))

      found = Enum.map(search.(%{}), &String.normalize(&1, :nfc))

      assert found == [
               ".hidden/b.txt",
               ".swarm_code/notes.md",
               "dist/kept.js",
               "lib/a.ex",
               composed,
               "lib/h.txt",
               "lib/kept.log",
               "lib/late_nul.txt",
               "lib/mark.txt",
               "lib/million.txt"
             ]

      assert search.(%{"glob" => "*.log"}) == ["lib/kept.log"]
      assert search.(%{"glob" => "*.{js,ex}"}) == ["dist/kept.js", "lib/a.ex"]
      assert search.(%{"glob" => "lib/*.ex"}) == ["lib/a.ex"]
      assert search.(%{"glob" => "**/a.ex"}) == ["lib/a.ex"]
      assert search.(%{"glob" => "/lib/a.ex"}) == []
      assert search.(%{"glob" => "?.ex"}) == ["lib/a.ex"]
      assert search.(%{"glob" => "lib/**.ex"}) == ["lib/a.ex"]
      assert search.(%{"glob" => "[ab].*"}) == [".hidden/b.txt", "lib/a.ex"]
      assert search.(%{"glob" => "{,a.ex}"}) == ["lib/a.ex"]
      assert search.(%{"glob" => "*.nothing"}) == []
    end

    test "also when the search starts in a directory that is left out otherwise", %{ctx: ctx} do
      search = &files(both_ways(%{"pattern" => "needle", "path" => &1}, ctx))

      # `git` ignores all of these, and names no single file in them
      assert search.(".venv") == [".venv/lib/g.py"]
      assert search.("target") == ["target/f.rs"]
      assert search.("_build") == ["_build/c.txt"]
      assert search.("lib/node_modules") == ["lib/node_modules/d.js"]
      # only what is tracked in here is not ignored
      assert search.("dist") == ["dist/kept.js"]
      # the other checkout's own rules
      assert search.("vendor/clone") == ["vendor/clone/i.txt", "vendor/clone/k.log"]
      # a link the search starts at is followed, and a file it is given is read
      assert ["linked/a.ex" | _] = search.("linked")
      assert search.("lib/link.ex") == ["lib/link.ex"]
      assert search.("debug.log") == ["debug.log"]
    end

    test "in a project that a repository around it ignores", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "target/project/src"))
      File.write!(Path.join(dir, "target/project/src/a.txt"), "needle\n")
      ctx = %{project_root: Path.join(dir, "target/project")}

      assert files(both_ways(%{"pattern" => "needle"}, ctx)) == ["src/a.txt"]
    end

    # A repository of its own with these files. The tracked ones are added whatever is ignored.
    defp repository(files, tracked) do
      dir = Fixtures.tmp_dir()
      git!(dir, ["init", "-q"])
      # file names the way they are, as a repository made on another system has them
      git!(dir, ["config", "core.precomposeunicode", "false"])
      for {name, text} <- files, do: File.write!(Path.join(dir, name), text)
      if tracked != [], do: git!(dir, ["add", "--force", "--" | tracked])
      dir
    end

    defp git!(dir, args) do
      {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
      out
    end

    test "with every character of their names" do
      dir =
        repository(
          %{
            ".gitignore" => "?normal.txt\nnormal.txt?\n",
            "normal.txt" => "needle\n",
            " normal.txt" => "needle\n",
            "normal.txt\n" => "needle\n"
          },
          []
        )

      assert both_ways(%{"pattern" => "needle"}, %{project_root: dir}) ==
               {:ok, "normal.txt:1: needle"}
    end

    test "and a glob ends where the name ends" do
      dir = repository(%{"x.txt" => "needle\n", "x.txt\n" => "needle\n"}, [])

      for glob <- ["*.txt", "**/*.txt", "?.txt", "[x].txt"] do
        assert both_ways(%{"pattern" => "needle", "glob" => glob}, %{project_root: dir}) ==
                 {:ok, "x.txt:1: needle"}
      end
    end

    test "once, however git and ripgrep write their accents" do
      dir =
        repository(
          %{
            ".gitignore" => "*.log\n*.tmp\n",
            "a\u0301.log" => "needle\n",
            "o\u0301.tmp" => "needle\n"
          },
          ["a\u0301.log"]
        )

      assert git!(dir, ["ls-files", "-z"]) == "a\u0301.log\0"

      for args <- [%{}, %{"glob" => "*.log"}, %{"glob" => "*.{log,tmp}"}] do
        found = both_ways(Map.put(args, "pattern", "needle"), %{project_root: dir})
        assert found |> files() |> Enum.map(&String.normalize(&1, :nfd)) == ["a\u0301.log"]
      end
    end

    test "without the ignored ones also when git cannot read the repository" do
      texts = %{".gitignore" => "a.log\n", "a.log" => "needle\n", "b.txt" => "needle\n"}
      dir = repository(texts, [])
      File.write!(Path.join(dir, ".git/index"), "damaged")
      assert {_out, 128} = System.cmd("git", ["ls-files"], cd: dir, stderr_to_stdout: true)

      Ripgrep.reset_cache()
      on_exit(&Ripgrep.reset_cache/0)

      # Only ripgrep still knows what is ignored then.
      if Ripgrep.available?() and Ripgrep.pcre2?() do
        args = %{"pattern" => "needle", "max_results" => 1}
        found = Tools.run("grep", args, %{project_root: dir}, fn _, _ -> :ok end)
        assert files(found) == ["b.txt"]
      end
    end

    test "also when there are more tracked ones than are read" do
      dir = repository(%{".gitignore" => "*.log\n", "z.log" => "needle\n"}, ["z.log"])
      long = String.duplicate("d", 200)

      # Names in the index are enough, and they are listed before the file that is there.
      File.write!(
        Path.join(dir, ".git/names"),
        for n <- 1..11_000 do
          name = String.pad_leading("#{n}", 200, "0")

          "100644 e69de29bb2d1d6434b8b29ae775ad8c2e48c5391\t#{long}/#{long}/#{long}/#{name}.log\n"
        end
      )

      {_out, 0} =
        System.cmd("sh", ["-c", "exec git update-index --index-info <.git/names"], cd: dir)

      assert files(both_ways(%{"pattern" => "needle"}, %{project_root: dir})) == ["z.log"]
    end

    test "in a project that is a link into a repository", %{dir: dir} do
      link = Path.join(Fixtures.tmp_dir(), "project")
      File.ln_s!(Path.join(dir, "lib"), link)

      assert files(both_ways(%{"pattern" => "needle"}, %{project_root: link})) ==
               files(both_ways(%{"pattern" => "needle"}, %{project_root: Path.join(dir, "lib")}))
    end
  end
end
