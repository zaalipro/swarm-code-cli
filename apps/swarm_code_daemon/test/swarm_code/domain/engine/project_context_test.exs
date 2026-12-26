defmodule SwarmCode.Domain.Engine.ProjectContextTest do
  use ExUnit.Case, async: false

  alias SwarmCode.Domain.Engine.{ProjectContext, Prompts}
  alias SwarmCode.Domain.Projects.Workspace

  setup do
    # CLI: the global MEMORY.md below is a private temporary one, never the real one.
    SwarmCode.Domain.TestGlobalDir.isolate!()
    dir = Path.join([System.tmp_dir!(), "swarm_code_pctx", Ecto.UUID.generate()])
    File.mkdir_p!(dir)
    global = Workspace.global_memory_file()
    File.rm(global)

    on_exit(fn ->
      File.rm_rf(dir)
      File.rm(global)
    end)

    %{
      project: %SwarmCode.Domain.Projects.Project{
        name: "p",
        root_path: dir,
        # spec 67 T31: an untrusted project has no instructions at all.
        trusted_at: DateTime.utc_now()
      },
      dir: dir
    }
  end

  test "reads AGENTS.md first", %{project: project, dir: dir} do
    File.write!(Path.join(dir, "CLAUDE.md"), "claude text")
    assert ProjectContext.instructions(project) == "claude text"

    File.write!(Path.join(dir, "AGENTS.md"), "agents text")
    assert ProjectContext.instructions(project) == "agents text"
  end

  # Pass 75 (the ncode rename): NCODE.md comes after AGENTS.md and before the
  # older SWARMCODE.md, which is still read; the editor still creates AGENTS.md.
  test "reads NCODE.md after AGENTS.md and before SWARMCODE.md", %{project: project, dir: dir} do
    assert ProjectContext.instruction_files() ==
             ~w(AGENTS.override.md AGENTS.md NCODE.md SWARMCODE.md CLAUDE.md)

    assert ProjectContext.instructions_path(project) == Path.join(dir, "AGENTS.md")

    File.write!(Path.join(dir, "CLAUDE.md"), "claude text")
    File.write!(Path.join(dir, "SWARMCODE.md"), "swarmcode text")
    assert ProjectContext.instructions(project) == "swarmcode text"
    assert ProjectContext.instructions_path(project) == Path.join(dir, "SWARMCODE.md")

    File.write!(Path.join(dir, "NCODE.md"), "ncode text")
    assert ProjectContext.instructions(project) == "ncode text"
    assert ProjectContext.instructions_path(project) == Path.join(dir, "NCODE.md")

    File.write!(Path.join(dir, "AGENTS.md"), "agents text")
    assert ProjectContext.instructions(project) == "agents text"
    assert ProjectContext.instructions_path(project) == Path.join(dir, "AGENTS.md")
  end

  test "instructions are head-capped", %{project: project, dir: dir} do
    File.write!(Path.join(dir, "AGENTS.md"), String.duplicate("a", 40_000) <> "TAIL")
    text = ProjectContext.instructions(project)

    assert String.length(text) ==
             ProjectContext.instructions_cap() + String.length("\n…[truncated]")

    refute text =~ "TAIL"
  end

  test "memory keeps the tail and merges both files", %{project: project, dir: dir} do
    File.mkdir_p!(Workspace.dir(dir))
    File.write!(Workspace.memory_file(dir), "- project fact")
    File.mkdir_p!(Workspace.global_dir())
    File.write!(Workspace.global_memory_file(), "- global fact")

    memory = ProjectContext.memory(project)
    assert memory =~ "Project memory:\n- project fact"
    assert memory =~ "Global memory:\n- global fact"

    File.write!(Workspace.memory_file(dir), "HEAD" <> String.duplicate("m", 20_000) <> "END")
    memory = ProjectContext.memory(project)
    assert memory =~ "END"
    refute memory =~ "HEAD"
  end

  test "build/2 and the prompt suffix", %{project: project, dir: dir} do
    File.write!(Path.join(dir, "AGENTS.md"), "use two spaces")
    File.mkdir_p!(Workspace.dir(dir))
    File.write!(Workspace.memory_file(dir), "- the db is sqlite")

    ctx = ProjectContext.build(project, %{goal: "ship it", mode: "build"})
    assert ctx.goal == "ship it"

    suffix =
      Prompts.suffix(Keyword.merge([goal: ctx.goal, mode: ctx.mode], ProjectContext.to_opts(ctx)))

    # spec 66 T15: the section header now says how the layered files relate.
    assert suffix =~ "Project instructions (AGENTS.md; deeper files win"
    assert suffix =~ "their directory):\nuse two spaces"
    assert suffix =~ "Memory (facts saved earlier"
    assert suffix =~ "- the db is sqlite"
    assert suffix =~ "ship it"
  end

  test "the skills are listed by name and purpose, without their text", ctx do
    skill = Path.join([ctx.dir, ".swarm_code", "skills", "ship-it"])
    File.mkdir_p!(skill)
    File.write!(Path.join(skill, "SKILL.md"), "# Ship it\n\nHow we release.\n\nThe steps.\n")
    File.mkdir_p!(Path.join([ctx.dir, ".swarm_code", "skills", "zero"]))
    File.write!(Path.join([ctx.dir, ".swarm_code", "skills", "zero", "SKILL.md"]), "# Zero\n")

    assert ProjectContext.build(ctx.project, nil).skills == "- ship-it: How we release.\n- zero"

    # Whoever published an untrusted project wrote these lines too.
    assert ProjectContext.build(%{ctx.project | trusted_at: nil}, nil).skills == nil
  end

  test "no files means no sections", %{project: project} do
    ctx = ProjectContext.build(project, nil)
    assert ctx.instructions == nil
    assert ctx.memory == nil
    assert ctx.skills == nil
    assert Prompts.suffix([tools: ["load_skill"]] ++ ProjectContext.to_opts(ctx)) == ""
  end

  # ------------------------------------- sakana task 3: project-owned symlinks

  describe "symlinked project files" do
    setup %{dir: dir} do
      outside = Path.join([System.tmp_dir!(), "swarm_code_pctx_out", Ecto.UUID.generate()])
      File.mkdir_p!(outside)
      on_exit(fn -> File.rm_rf(outside) end)
      %{outside: outside, dir: dir}
    end

    test "a symlinked AGENTS.md contributes no text and is not the editable path",
         %{project: project, dir: dir, outside: outside} do
      secret = Path.join(outside, "secret.md")
      File.write!(secret, "OUTSIDE SECRET")
      File.ln_s!(secret, Path.join(dir, "AGENTS.md"))

      refute ProjectContext.instructions(project) == "OUTSIDE SECRET"
      assert ProjectContext.instructions(project) == nil
      assert ProjectContext.instructions_path(project) == Path.join(dir, "AGENTS.md")
    end

    test "an in-project instruction file still wins over an unsafe one",
         %{project: project, dir: dir, outside: outside} do
      File.ln_s!(Path.join(outside, "secret.md"), Path.join(dir, "AGENTS.md"))
      File.write!(Path.join(outside, "secret.md"), "OUTSIDE SECRET")
      File.write!(Path.join(dir, "CLAUDE.md"), "claude text")

      assert ProjectContext.instructions(project) == "claude text"
      assert ProjectContext.instructions_path(project) == Path.join(dir, "CLAUDE.md")
    end

    test "a symlinked project MEMORY.md contributes nothing",
         %{project: project, dir: dir, outside: outside} do
      secret = Path.join(outside, "mem.md")
      File.write!(secret, "OUTSIDE MEMORY")
      memory = Workspace.memory_file(dir)
      File.mkdir_p!(Path.dirname(memory))
      File.ln_s!(secret, memory)

      refute to_string(ProjectContext.memory(project)) =~ "OUTSIDE MEMORY"
    end

    test "an ordinary project MEMORY.md is still read", %{project: project, dir: dir} do
      memory = Workspace.memory_file(dir)
      File.mkdir_p!(Path.dirname(memory))
      File.write!(memory, "remember this")

      assert ProjectContext.memory(project) =~ "remember this"
    end
  end
end
