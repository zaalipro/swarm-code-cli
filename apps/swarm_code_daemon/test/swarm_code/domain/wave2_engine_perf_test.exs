defmodule SwarmCode.Domain.Wave2EnginePerfTest do
  @moduledoc """
  Wave 2 synced engine/domain performance golden and regression tests:
  - Tools.Grep + Tools.Path.filter_candidates/4 (rg glob forwarding, no git ls-files on rg hit)
  - Tools.ReadFile (streaming :raw chunk reader with exact metadata & boundary parity)
  - Engine.Context.fit/2 / compress/2 / cut_recent (single compress pass & byte-identical output)
  """
  use ExUnit.Case, async: false

  alias SwarmCode.Domain.Engine.Context
  alias SwarmCode.Domain.Fixtures
  alias SwarmCode.Domain.Tools
  alias SwarmCode.Domain.Tools.Path, as: ToolPath
  alias SwarmCode.Domain.Tools.Ripgrep

  describe "Tools.Grep + Tools.Path.filter_candidates/4" do
    setup do
      dir = Fixtures.tmp_dir()
      File.mkdir_p!(Path.join(dir, "lib/nested"))
      File.mkdir_p!(Path.join(dir, "_build.noindex/dev"))
      File.mkdir_p!(Path.join(dir, "deps/dep"))
      File.mkdir_p!(Path.join(dir, "vendor/clone/.git"))
      File.mkdir_p!(Path.join(dir, ".claude/worktrees/wt"))

      File.write!(Path.join(dir, ".claude/worktrees/wt/.git"), "gitdir: elsewhere\n")
      File.write!(Path.join(dir, "lib/a.ex"), "needle alpha\n")
      File.write!(Path.join(dir, "lib/a.exs"), "needle script\n")
      File.write!(Path.join(dir, "lib/b.txt"), "needle text\n")
      File.write!(Path.join(dir, "lib/nested/c.ex"), "needle nested\n")
      File.write!(Path.join(dir, "!bang.txt"), "needle bang\n")
      File.write!(Path.join(dir, "_build.noindex/dev/x.ex"), "needle ignored_build\n")
      File.write!(Path.join(dir, "deps/dep/y.ex"), "needle ignored_dep\n")
      File.write!(Path.join(dir, "vendor/clone/z.ex"), "needle nested_git_dir\n")
      File.write!(Path.join(dir, ".claude/worktrees/wt/w.ex"), "needle nested_git_file\n")

      outside = Fixtures.tmp_dir()
      File.write!(Path.join(outside, "secret.ex"), "needle outside_secret\n")
      File.ln_s!(outside, Path.join(dir, "escape_dir"))
      File.ln_s!(Path.join(outside, "secret.ex"), Path.join(dir, "escape_file.ex"))

      on_exit(fn ->
        Ripgrep.reset_cache()
        File.rm_rf(dir)
        File.rm_rf(outside)
      end)

      {:ok, dir: dir, ctx: %{project_root: dir}, p: fn _, _ -> :ok end}
    end

    defp run_with_rg_mode(mode, fun) do
      Ripgrep.reset_cache()

      if mode == :elixir do
        :persistent_term.put({Ripgrep, :rg_path}, nil)
        :persistent_term.put({Ripgrep, :pcre2}, false)
      end

      try do
        fun.()
      after
        Ripgrep.reset_cache()
      end
    end

    test "rg path matches Elixir Path.walk fallback across globs and subpaths", %{
      dir: dir,
      ctx: ctx,
      p: p
    } do
      if Ripgrep.available?() and Ripgrep.pcre2?() do
        cases = [
          %{"pattern" => "needle"},
          %{"pattern" => "needle", "glob" => "*.ex"},
          %{"pattern" => "needle", "glob" => "*.{ex,exs}"},
          %{"pattern" => "needle", "glob" => "lib/**/*.ex"},
          %{"pattern" => "needle", "glob" => "lib/*.ex"},
          %{"pattern" => "needle", "glob" => "lib/*"},
          %{"pattern" => "needle", "glob" => "!bang.txt"},
          %{"pattern" => "needle", "glob" => "/lib/*.ex"},
          %{"pattern" => "needle", "glob" => "[a-"},
          %{"pattern" => "needle", "path" => "lib", "glob" => "*.ex"},
          %{"pattern" => "needle", "path" => "lib", "glob" => "nested/*.ex"},
          %{"pattern" => "no_such_token_xyz", "glob" => "*.ex"}
        ]

        for args <- cases do
          rg_res = run_with_rg_mode(:rg, fn -> Tools.run("grep", args, ctx, p) end)
          ex_res = run_with_rg_mode(:elixir, fn -> Tools.run("grep", args, ctx, p) end)

          assert rg_res == ex_res,
                 "mismatch for args=#{inspect(args)}: rg=#{inspect(rg_res)} vs ex=#{inspect(ex_res)}"
        end

        # Verify excluded files never appeared in the unfiltered search
        assert {:ok, all_out} =
                 run_with_rg_mode(:rg, fn ->
                   Tools.run("grep", %{"pattern" => "needle"}, ctx, p)
                 end)

        refute all_out =~ "ignored_build"
        refute all_out =~ "ignored_dep"
        refute all_out =~ "nested_git_dir"
        refute all_out =~ "nested_git_file"
        refute all_out =~ "outside_secret"
        assert all_out =~ "lib/a.ex"
        assert all_out =~ "!bang.txt"

        # Verify rg path did not populate the git ls-files ignore-set cache
        Process.delete({ToolPath, :ignores, Path.expand(dir)})

        assert {:ok, _} =
                 run_with_rg_mode(:rg, fn ->
                   Tools.run("grep", %{"pattern" => "needle", "glob" => "*.ex"}, ctx, p)
                 end)

        assert Process.get({ToolPath, :ignores, Path.expand(dir)}) == nil
      end
    end

    test "rg path excludes .gitignore entries in a git repo without spawning git ls-files", %{
      dir: dir,
      ctx: ctx,
      p: p
    } do
      if Ripgrep.available?() and Ripgrep.pcre2?() do
        {_, 0} = System.cmd("git", ["init", "-q", dir], stderr_to_stdout: true)
        File.write!(Path.join(dir, ".gitignore"), "ignored_by_git/\n*.log\n")
        File.mkdir_p!(Path.join(dir, "ignored_by_git"))
        File.write!(Path.join(dir, "ignored_by_git/hit.ex"), "needle gitignored_dir\n")
        File.write!(Path.join(dir, "debug.log"), "needle gitignored_file\n")

        Process.delete({ToolPath, :ignores, Path.expand(dir)})

        rg_res =
          run_with_rg_mode(:rg, fn -> Tools.run("grep", %{"pattern" => "needle"}, ctx, p) end)

        assert Process.get({ToolPath, :ignores, Path.expand(dir)}) == nil

        ex_res =
          run_with_rg_mode(:elixir, fn -> Tools.run("grep", %{"pattern" => "needle"}, ctx, p) end)

        assert rg_res == ex_res
        assert {:ok, out} = rg_res
        refute out =~ "gitignored_dir"
        refute out =~ "gitignored_file"
      end
    end

    test "filter_candidates/4 enforces confinement, ignored dirs, nested checkouts, dot and glob",
         %{dir: dir} do
      candidates = [
        Path.join(dir, "lib/a.ex"),
        Path.join(dir, "lib/a.ex"),
        Path.join(dir, "lib/nested/c.ex"),
        Path.join(dir, "_build.noindex/dev/x.ex"),
        Path.join(dir, "deps/dep/y.ex"),
        Path.join(dir, "vendor/clone/z.ex"),
        Path.join(dir, ".claude/worktrees/wt/w.ex"),
        Path.join(dir, "escape_dir/secret.ex"),
        Path.join(dir, "escape_file.ex"),
        Path.join(dir, "lib/does_not_exist.ex"),
        "/etc/hosts"
      ]

      filtered = ToolPath.filter_candidates(dir, dir, candidates, glob: "*.ex")
      assert Enum.map(filtered, &ToolPath.relative(dir, &1)) == ["lib/a.ex", "lib/nested/c.ex"]

      File.write!(Path.join(dir, ".hidden.ex"), "h\n")
      hidden_list = [Path.join(dir, ".hidden.ex") | candidates]

      assert Enum.map(
               ToolPath.filter_candidates(dir, dir, hidden_list, glob: "*.ex", dot: false),
               &ToolPath.relative(dir, &1)
             ) == ["lib/a.ex", "lib/nested/c.ex"]

      assert Enum.map(
               ToolPath.filter_candidates(dir, dir, hidden_list, glob: "*.ex", dot: true),
               &ToolPath.relative(dir, &1)
             ) == [".hidden.ex", "lib/a.ex", "lib/nested/c.ex"]
    end
  end

  describe "Tools.ReadFile streaming parity" do
    setup do
      dir = Fixtures.tmp_dir()
      on_exit(fn -> File.rm_rf(dir) end)
      {:ok, dir: dir, ctx: %{project_root: dir}, p: fn _, _ -> :ok end}
    end

    # Oracle matching the original whole-file format/4 + page/3 + take_lines/1.
    defp oracle_read(rel, content, args) do
      max_chars = 40_000
      lines = String.split(content, "\n")

      lines =
        if String.ends_with?(content, "\n") and lines != [] do
          Enum.drop(lines, -1)
        else
          lines
        end

      total = length(lines)
      offset = max(args["offset"] || 1, 1)
      limit = (args["limit"] || 2000) |> max(1) |> min(5000)
      slice = Enum.slice(lines, offset - 1, limit)

      body =
        case slice do
          [] ->
            ""

          [first | _] ->
            taken =
              slice
              |> Enum.reduce_while({[], 0}, fn line, {acc, chars} ->
                chars = chars + String.length(line) + if(acc == [], do: 0, else: 1)

                if chars <= max_chars,
                  do: {:cont, {[line | acc], chars}},
                  else: {:halt, {acc, chars}}
              end)
              |> elem(0)
              |> Enum.reverse()

            case taken do
              [] ->
                chars = String.length(first)
                note = " (line #{offset} cut at #{max_chars} of #{chars} characters)"
                String.slice(first, 0, max_chars) <> oracle_suffix(offset, offset, total, note)

              _ ->
                last = offset + length(taken) - 1
                Enum.join(taken, "\n") <> oracle_suffix(offset, last, total, "")
            end
        end

      "#{rel} (#{total} lines)\n" <> body
    end

    defp oracle_suffix(_first, last, total, "") when last >= total, do: ""

    defp oracle_suffix(first, last, total, note) when last >= total,
      do: "\n…[showing lines #{first}-#{last} of #{total}#{note}]"

    defp oracle_suffix(first, last, total, note),
      do:
        "\n…[showing lines #{first}-#{last} of #{total}#{note}; call again with offset=#{last + 1}]"

    test "matches whole-file oracle across edge cases and line endings", %{
      dir: dir,
      ctx: ctx,
      p: p
    } do
      files = %{
        "empty.txt" => "",
        "one_nl.txt" => "\n",
        "single_no_nl.txt" => "hello",
        "single_nl.txt" => "hello\n",
        "crlf.txt" => "one\r\ntwo\r\nthree\r\n",
        "blanks.txt" => "a\n\n\nb",
        "exact_cap.txt" => String.duplicate("a", 40_000) <> "\nnext\n",
        "over_cap.txt" => String.duplicate("a", 40_001) <> "\nnext\n",
        "second_line_over.txt" => "short\n" <> String.duplicate("b", 40_000) <> "\nafter\n"
      }

      arg_sets = [
        %{},
        %{"offset" => 0, "limit" => 0},
        %{"offset" => -3, "limit" => 9_999},
        %{"offset" => 1, "limit" => 1},
        %{"offset" => 2, "limit" => 1},
        %{"offset" => 2, "limit" => 2},
        %{"offset" => 4, "limit" => 10},
        %{"offset" => 99, "limit" => 5}
      ]

      for {name, content} <- files do
        File.write!(Path.join(dir, name), content)

        for args <- arg_sets do
          full_args = Map.put(args, "path", name)
          expected = oracle_read(name, content, full_args)

          assert {:ok, ^expected} = Tools.run("read_file", full_args, ctx, p),
                 "mismatch for #{name} with #{inspect(args)}"
        end
      end
    end

    test "handles multi-byte UTF-8 straddling the 8 KB sniff and 64 KB chunk boundaries", %{
      dir: dir,
      ctx: ctx,
      p: p
    } do
      # "ქ" is 3 UTF-8 bytes; place it right across bytes 8_192 and 65_536.
      line1 = String.duplicate("a", 8_191) <> "ქ" <> String.duplicate("b", 10)
      line2 = String.duplicate("c", 65_536 - byte_size(line1) - 2) <> "✓" <> "end"
      content = line1 <> "\n" <> line2 <> "\nline3\n"
      File.write!(Path.join(dir, "utf8.txt"), content)

      for args <- [
            %{"path" => "utf8.txt", "offset" => 1, "limit" => 2},
            %{"path" => "utf8.txt", "offset" => 2, "limit" => 2},
            %{"path" => "utf8.txt", "offset" => 3, "limit" => 1}
          ] do
        expected = oracle_read("utf8.txt", content, args)
        assert {:ok, ^expected} = Tools.run("read_file", args, ctx, p)
      end
    end

    test "streams a multi-MB file and reports exact total_lines and progress", %{
      dir: dir,
      ctx: ctx
    } do
      # ~2.5 MB: 50_000 lines of 50 bytes each.
      content =
        Enum.map_join(1..50_000, "\n", fn i ->
          String.pad_trailing("line #{i} ", 49, ".")
        end) <> "\n"

      File.write!(Path.join(dir, "multi.txt"), content)

      {:ok, agent} = Agent.start_link(fn -> [] end)
      on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)
      progress = fn pct, detail -> Agent.update(agent, &[{pct, detail} | &1]) end

      for args <- [
            %{"path" => "multi.txt", "offset" => 1, "limit" => 20},
            %{"path" => "multi.txt", "offset" => 25_000, "limit" => 15},
            %{"path" => "multi.txt", "offset" => 49_995, "limit" => 10}
          ] do
        expected = oracle_read("multi.txt", content, args)
        assert {:ok, ^expected} = Tools.run("read_file", args, ctx, progress)
      end

      assert {100, "50000 lines"} = hd(Agent.get(agent, & &1))
    end
  end

  describe "Engine.Context.fit/2 equivalence" do
    # Reference implementation of the pre-optimization compress/2 + trim/2 + fit/2. Old results
    # are compressed down to the low-water mark (0.7 of the budget), recent ones cut to the budget.
    defp ref_fit(messages, budget) do
      compressed = ref_compress(messages, budget)
      {ref_trim(compressed, budget), compressed != messages}
    end

    defp ref_trim(messages, budget) do
      if Context.estimate_tokens(messages) > budget do
        compressed = ref_compress(messages, budget)

        if Context.estimate_tokens(compressed) > budget do
          Context.trim(compressed, budget)
        else
          compressed
        end
      else
        drop_orphans(messages)
      end
    end

    defp drop_orphans([%{role: "tool"} | rest]), do: drop_orphans(rest)
    defp drop_orphans(messages), do: messages

    defp ref_compress(messages, budget) do
      total = Context.estimate_tokens(messages)

      if total <= budget do
        messages
      else
        cutoff = max(length(messages) - 8, 0)
        low = trunc(budget * 0.7)

        {compressed, _} =
          messages
          |> Enum.with_index()
          |> Enum.map_reduce(total, fn {message, index}, t ->
            if t > low and index < cutoff do
              {message, t} = ref_reclaim_images(message, t)

              if t > low and ref_compressible?(message) do
                old_c = message[:content]

                new_c =
                  "[tool output omitted (#{String.length(old_c)} chars) — re-read the file if needed]"

                replaced = message |> Map.put(:content, new_c) |> Context.count()
                {replaced, t - div(byte_size(old_c) - byte_size(new_c), 4)}
              else
                {message, t}
              end
            else
              {message, t}
            end
          end)

        ref_cut_recent(compressed, budget, cutoff)
      end
    end

    defp ref_cut_recent(messages, budget, cutoff) do
      if Context.estimate_tokens(messages) <= budget do
        messages
      else
        messages
        |> Enum.with_index()
        |> Enum.filter(fn {m, i} -> i >= cutoff and ref_cuttable?(m) end)
        |> Enum.sort_by(fn {m, _i} -> -byte_size(m[:content]) end)
        |> Enum.reduce_while(messages, fn {_m, i}, acc ->
          if Context.estimate_tokens(acc) <= budget do
            {:halt, acc}
          else
            {:cont, List.update_at(acc, i, &ref_cut/1)}
          end
        end)
      end
    end

    defp ref_cuttable?(m) do
      m[:role] == "tool" and is_binary(m[:content]) and
        String.length(m[:content]) > 4_000 and
        not String.ends_with?(m[:content], "chars); re-read a range if needed]")
    end

    defp ref_cut(m) do
      c = m[:content]

      cut =
        String.slice(c, 0, 4_000) <>
          "…[tool output cut to fit the context (#{String.length(c)} chars); re-read a range if needed]"

      m |> Map.put(:content, cut) |> Context.count()
    end

    defp ref_compressible?(m) do
      m[:role] == "tool" and is_binary(m[:content]) and
        byte_size(m[:content]) > 200 and
        not String.starts_with?(m[:content], "[tool output omitted")
    end

    defp ref_reclaim_images(%{role: "tool", images: [_ | _] = images} = m, total) do
      marker = "[#{length(images)} image(s) omitted — take a new screenshot if needed]"

      content =
        if to_string(m[:content] || "") == "", do: marker, else: m[:content] <> "\n" <> marker

      old_t = Context.estimate_tokens([m])
      replaced = m |> Map.delete(:images) |> Map.put(:content, content) |> Context.count()
      {replaced, total - (old_t - replaced[:tokens])}
    end

    defp ref_reclaim_images(m, total), do: {m, total}

    test "fit/2 and compress/2 match the reference implementation across all branches" do
      tool = fn id, content, extra ->
        Map.merge(%{role: "tool", tool_call_id: id, name: "read_file", content: content}, extra)
        |> Context.count()
      end

      asst = fn ids, text ->
        calls = for id <- ids, do: %{id: id, name: "read_file", args: %{}}
        Context.count(%{role: "assistant", content: text, tool_calls: calls})
      end

      user = fn text -> Context.count(%{role: "user", content: text}) end

      # 1. Under budget with leading orphan tool result
      under = [tool.("o0", "orphan", %{}), user.("hi"), asst.([], "hello")]
      assert Context.fit(under, 10_000) == ref_fit(under, 10_000)
      assert {_, false} = Context.fit(under, 10_000)

      # 2. Old tool image reclamation + exact saving/rounding boundary (200 bytes old)
      # Note: 201 bytes triggers compressible?, placeholder is 61 bytes ("201" -> 61 chars):
      # div(201, 4) - div(61, 4) = 50 - 15 = 35, whereas div(201 - 61, 4) = div(140, 4) = 35;
      # 204 vs 61: div(204,4)-div(61,4)=51-15=36 vs div(143,4)=35.
      boundary_msgs =
        [
          user.("start"),
          asst.(["i1", "b1", "b2"], "calls"),
          tool.("i1", "caption", %{images: [%{mime: "image/png", tokens: 500}]}),
          tool.("b1", String.duplicate("a", 204), %{}),
          tool.("b2", String.duplicate("b", 204), %{})
        ] ++ for i <- 1..8, do: user.("recent #{i}")

      total_b = Context.estimate_tokens(boundary_msgs)

      for budget <- [
            total_b - 1,
            total_b - 35,
            total_b - 36,
            total_b - 500,
            total_b - 535,
            total_b - 570
          ] do
        assert Context.compress(boundary_msgs, budget) == ref_compress(boundary_msgs, budget),
               "compress mismatch at budget=#{budget}"

        assert Context.fit(boundary_msgs, budget) == ref_fit(boundary_msgs, budget),
               "fit mismatch at budget=#{budget}"
      end

      # 3. Recent large tool outputs including unicode and equal-byte-size ties
      recent_big =
        [user.("fetch"), asst.(["r1", "r2", "r3", "r4", "r5"], "on it")] ++
          [
            tool.("r1", String.duplicate("x", 12_000), %{}),
            tool.("r2", String.duplicate("y", 12_000), %{}),
            tool.("r3", String.duplicate("ქ", 4_500), %{}),
            tool.("r4", String.duplicate("z", 8_000), %{}),
            tool.("r5", String.duplicate("w", 300), %{}),
            user.("tail 1"),
            asst.([], "tail 2")
          ]

      for budget <- [15_000, 10_000, 6_000, 3_000, 1_000] do
        assert Context.compress(recent_big, budget) == ref_compress(recent_big, budget),
               "recent compress mismatch at budget=#{budget}"

        assert Context.fit(recent_big, budget) == ref_fit(recent_big, budget),
               "recent fit mismatch at budget=#{budget}"
      end

      # Second fit/2 on already-cut history (without dropping) reports rewritten=false
      {once, true} = Context.fit(recent_big, 6_000)
      assert {^once, false} = Context.fit(once, 6_000)

      # 4. Over budget with nothing compressible/cuttable -> drops without rewrite
      plain_big = for i <- 1..10, do: user.(String.duplicate("#{i}", 2_000))
      assert {dropped, false} = Context.fit(plain_big, 2_000)
      assert {^dropped, false} = ref_fit(plain_big, 2_000)

      # 5. Unstamped messages inside cut_recent
      unstamped = [
        %{role: "user", content: "go"},
        %{
          role: "assistant",
          content: "",
          tool_calls: [%{id: "u1", name: "read_file", args: %{}}]
        },
        %{
          role: "tool",
          tool_call_id: "u1",
          name: "read_file",
          content: String.duplicate("u", 20_000)
        },
        %{
          role: "tool",
          tool_call_id: "u2",
          name: "read_file",
          content: String.duplicate("v", 15_000)
        }
      ]

      assert Context.fit(unstamped, 3_000) == ref_fit(unstamped, 3_000)
    end
  end
end
