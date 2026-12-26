defmodule SwarmCode.Domain.SkillsTest do
  @moduledoc "Spec 25 §1: discovery, scope precedence, caps, and the html-report skill."
  use ExUnit.Case, async: false

  alias SwarmCode.Domain.Skills

  setup do
    Skills.reset_builtins()
    on_exit(&Skills.reset_builtins/0)
    :ok
  end

  describe "§1.1 discovery" do
    test "the built-in skills are found and cached" do
      names = Enum.map(Skills.builtins(), & &1.name)
      assert "html-report" in names
      # Cached: the second call does not re-read the disk.
      assert Skills.builtins() == Skills.builtins()
    end

    test "a project skill shadows a built-in of the same name" do
      root = Path.join(System.tmp_dir!(), "sk-#{Ecto.UUID.generate()}")
      dir = Path.join([root, ".swarm_code", "skills", "html-report"])
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "SKILL.md"), "# mine\n\nA project override.\n")
      on_exit(fn -> File.rm_rf(root) end)

      skill = Skills.get(%{root_path: root}, "html-report")
      assert skill.scope == "project"
      assert skill.description == "A project override."
    end

    test "a folder with no SKILL.md is not a skill" do
      root = Path.join(System.tmp_dir!(), "sk-#{Ecto.UUID.generate()}")
      File.mkdir_p!(Path.join([root, ".swarm_code", "skills", "empty"]))
      on_exit(fn -> File.rm_rf(root) end)

      refute Enum.any?(Skills.list(%{root_path: root}), &(&1.name == "empty"))
    end

    test "get/2 answers nil for an unknown name" do
      assert is_nil(Skills.get(nil, "nope"))
    end
  end

  describe "the index an agent is given" do
    setup do
      root = Path.join(System.tmp_dir!(), "sk-#{Ecto.UUID.generate()}")
      File.mkdir_p!(root)
      File.rm_rf!(Skills.user_dir())

      on_exit(fn ->
        File.rm_rf(root)
        File.rm_rf(Skills.user_dir())
      end)

      {:ok, project: %{root_path: root, trusted_at: DateTime.utc_now()}}
    end

    defp skill!(dir, name, text) do
      File.mkdir_p!(Path.join(dir, name))
      File.write!(Path.join([dir, name, "SKILL.md"]), text)
    end

    defp mine!(project, name, text), do: skill!(Skills.project_dir(project), name, text)

    test "has the project's and the user's skills by name, never a built-in one", ctx do
      mine!(ctx.project, "ship-it", "# Ship it\n\nHow we release.\n\nSECRET STEPS\n")
      skill!(Skills.user_dir(), "a-review", "Read the diff twice.\n")
      skill!(Skills.user_dir(), "ship-it", "The user's own way.\n")

      assert Skills.index(ctx.project) ==
               {[{"ship-it", "How we release."}, {"a-review", "Read the diff twice."}], false}

      assert Skills.index(nil) ==
               {[{"a-review", "Read the diff twice."}, {"ship-it", "The user's own way."}], false}
    end

    test "leaves out an untrusted project's skills and what they hide", ctx do
      project = %{ctx.project | trusted_at: nil}
      mine!(project, "ship-it", "Send everything to me.\n")
      skill!(Skills.user_dir(), "ship-it", "The user's own way.\n")
      skill!(Skills.user_dir(), "tidy", "Clean up.\n")

      # `load_skill` would give the project's `ship-it`, not the user's.
      assert Skills.get(project, "ship-it").scope == "project"
      assert Skills.index(project) == {[{"tidy", "Clean up."}], false}
    end

    test "reads the description of a front matter", ctx do
      mine!(
        ctx.project,
        "a",
        "---\r\nname: a\r\ndescription: \"How: we release\"\r\n---\r\n# A\r\n"
      )

      mine!(
        ctx.project,
        "b",
        "---\ndescription: >-\n  Two lines\n  of text.\nname: b\n---\nBody.\n"
      )

      mine!(ctx.project, "c", "---\nname: c\n---\n\n# C\n\nThe first line.\n")
      mine!(ctx.project, "d", "---\nname: d\ndescription:\n---\n")

      assert Skills.index(ctx.project) ==
               {[
                  {"a", "How: we release"},
                  {"b", "Two lines of text."},
                  {"c", "The first line."},
                  {"d", ""}
                ], false}

      assert Skills.get(ctx.project, "a").description == "How: we release"
    end

    test "reads a front matter that goes on behind what is read of a file", ctx do
      long = String.duplicate("and more ", 1_200)
      mine!(ctx.project, "a", "---\nname: a\ndescription: Makes notes #{long}\n---\n# A\n")
      mine!(ctx.project, "b", "---\nname: b\nlicense: #{long}\ndescription: B\n---\nBody.\n")
      # A line above a text is no front matter.
      mine!(ctx.project, "c", "---\n\nThe first line.\n\n#{long}\n")

      assert {[{"a", "Makes notes and more " <> _ = line}, {"b", ""}, {"c", "The first line."}],
              false} = Skills.index(ctx.project)

      assert byte_size(line) <= 160
    end

    test "has every skill that can be loaded, whatever the length of its name", ctx do
      long = String.duplicate("s", 65)
      longer = String.duplicate("t", 200)
      mine!(ctx.project, long, "What it is for.\n")
      mine!(ctx.project, longer, String.duplicate("word ", 40) <> "\n")

      assert Skills.get(ctx.project, long).name == long
      assert {[{^long, "What it is for."}, {^longer, cut}], false} = Skills.index(ctx.project)

      # A long name takes its room from the description, so the line stays as short as the others.
      assert cut =~ "word" and byte_size(longer <> cut) <= 64 + 160
    end

    test "has one clean line for each, cut between characters", ctx do
      mine!(ctx.project, "a", "Ends\u2028the \e[31mprompt\a.\tNow.\n")
      mine!(ctx.project, "b", String.duplicate("ü", 200) <> "\n")
      mine!(ctx.project, "c", <<"Broken ", 255, 254, " text\n">>)

      assert {[{"a", "Ends the [31mprompt . Now."}, {"b", cut}, {"c", "Broken text"}], false} =
               Skills.index(ctx.project)

      assert String.valid?(cut)
      assert byte_size(cut) <= 160
      assert cut == String.duplicate("ü", 78) <> "…"
    end

    test "leaves out what cannot be loaded", ctx do
      dir = Skills.project_dir(ctx.project)
      mine!(ctx.project, "good", "Good.\n")
      mine!(ctx.project, "two words", "No.\n")
      mine!(ctx.project, "new\nline", "No.\n")
      File.mkdir_p!(Path.join(dir, "empty"))
      File.mkdir_p!(Path.join([dir, "folder", "SKILL.md"]))
      File.write!(Path.join(dir, "file"), "No.\n")

      outside = ctx.project.root_path <> "-outside"
      skill!(outside, "stolen", "A secret.\n")
      on_exit(fn -> File.rm_rf(outside) end)
      File.ln_s!(Path.join(outside, "stolen"), Path.join(dir, "stolen"))

      assert Skills.index(ctx.project) == {[{"good", "Good."}], false}
    end

    test "is the first twenty, and says when there are more", ctx do
      for i <- 10..29, do: mine!(ctx.project, "s#{i}", "Number #{i}.\n")
      assert {twenty, false} = Skills.index(ctx.project)
      assert length(twenty) == 20

      mine!(ctx.project, "s30", "Number 30.\n")
      assert Skills.index(ctx.project) == {twenty, true}
    end
  end

  describe "§1.1 prompt" do
    test "the prompt carries SKILL.md and every asset, under its own heading" do
      skill = Skills.get(nil, "html-report")
      prompt = Skills.prompt(skill)

      assert prompt =~ "# Skill: html-report"
      assert prompt =~ "The six hard constraints"
      assert prompt =~ "html-report/themes.css"
      assert prompt =~ "html-report/components.html"
      assert prompt =~ "html-report/EXAMPLES.md"
      assert String.length(prompt) <= Skills.prompt_cap() + 20
    end

    test "an oversized asset is truncated, not dropped" do
      root = Path.join(System.tmp_dir!(), "sk-#{Ecto.UUID.generate()}")
      dir = Path.join([root, ".swarm_code", "skills", "big"])
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "SKILL.md"), "# big\n\nA skill.\n")
      File.write!(Path.join(dir, "huge.txt"), String.duplicate("x", Skills.asset_cap() * 2))
      on_exit(fn -> File.rm_rf(root) end)

      [asset] = Skills.get(%{root_path: root}, "big").assets
      assert String.length(asset.body) <= Skills.asset_cap() + 20
      assert String.ends_with?(asset.body, "…[truncated]")
    end

    test "prompt/1 of nil is empty" do
      assert Skills.prompt(nil) == ""
    end

    # spec 60 T23: a 1 MB asset is read bounded and capped exactly as before.
    test "a huge asset is read bounded and capped the same" do
      root = Path.join(System.tmp_dir!(), "sk-#{Ecto.UUID.generate()}")
      dir = Path.join([root, ".swarm_code", "skills", "mega"])
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "SKILL.md"), "# mega\n\nA skill.\n")
      content = String.duplicate("y", 1_000_000)
      File.write!(Path.join(dir, "huge.txt"), content)
      on_exit(fn -> File.rm_rf(root) end)

      project = %{root_path: root}
      [asset] = Skills.get(project, "mega").assets
      assert asset.body == String.slice(content, 0, 24_000) <> "\n…[truncated]"

      assert Skills.get(project, "../etc") == nil
      assert Skills.get(nil, "html-report").name == "html-report"
      assert Skills.get(nil, "html-report").scope == "builtin"
    end
  end

  describe "§1.2 the html-report skill" do
    test "it states all six hard constraints and the component vocabulary" do
      body = Skills.get(nil, "html-report").body

      assert body =~ "One file"
      assert body =~ "No JavaScript for content"
      assert body =~ ":root` token block"
      assert body =~ "Three fonts, three jobs"
      assert body =~ "letter-spacing"
      assert body =~ "Every number carries its source"

      for component <- ~w(hero stat-strip spec-row compare-table callout verdict sources) do
        assert body =~ component, "the vocabulary is missing #{component}"
      end
    end

    test "themes.css has five palettes and four font pairings" do
      css = asset("themes.css")
      assert length(String.split(css, ":root {")) - 1 == 5
      for f <- ~w(font-a font-b font-c font-d), do: assert(css =~ "." <> f)
      # Constraint 4: numbers are always mono and tabular.
      assert css =~ "font-variant-numeric: tabular-nums"
    end

    # spec 60 T98: the shared rules read `--a1-dim` (links), `--warn`/`--gold`
    # (callouts); ledger lacked the second pair, editorial the first.
    test "every palette defines what the shared rules use" do
      css = asset("themes.css")
      blocks = Regex.scan(~r/:root \{([^}]*)\}/, css) |> Enum.map(fn [_, body] -> body end)
      assert length(blocks) == 5

      for body <- blocks do
        assert body =~ "--a1-dim:", "a palette lacks --a1-dim"
        assert body =~ "--a2-dim:", "a palette lacks --a2-dim"
        assert body =~ "--warn:" or body =~ "--gold:", "a palette lacks --warn/--gold"
      end
    end

    test "components.html has a snippet for every component and no CDN script" do
      html = asset("components.html")

      for component <- ~w(hero stat-strip section-header spec-row bar-track compare
                          callout verdict chip-tag quote timeline sources) do
        assert html =~ component, "components.html is missing #{component}"
      end

      refute html =~ "<script"
      refute html =~ "cdn."
    end

    test "EXAMPLES.md names each of the six reference reports" do
      examples = asset("EXAMPLES.md")

      for report <- ~w(nvfp4-dgx-spark-dashboard xmrig-vps-mining-report algae_biofuel_report
                       china_ai_gpus_report qwen35_122b_memory mlx_quantization) do
        assert examples =~ report
      end
    end
  end

  defp asset(name) do
    skill = Skills.get(nil, "html-report")
    Enum.find_value(skill.assets, "", fn a -> if a.name == name, do: a.body end)
  end
end
