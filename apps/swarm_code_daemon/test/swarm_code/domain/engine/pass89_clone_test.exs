defmodule SwarmCode.Domain.Engine.Pass89CloneTest do
  use ExUnit.Case, async: false

  alias SwarmCode.Domain.Engine.Isolation.{Clone, Ownership}
  alias SwarmCode.Domain.{Fixtures, Git}

  @moduletag :capture_log

  setup do
    dir = Fixtures.tmp_dir()
    on_exit(fn -> File.rm_rf(dir) end)
    root = Path.join(dir, "project")
    File.mkdir!(root)
    {:ok, _} = Git.run(root, ["init", "-q", "-b", "main"])
    File.write!(Path.join(root, "tracked"), "original")
    {:ok, _} = Git.run(root, ["add", "tracked"])

    {:ok, _} =
      Git.run(
        root,
        [
          "-c",
          "user.name=T",
          "-c",
          "user.email=t@example.org",
          "-c",
          "commit.gpgsign=false",
          "commit",
          "-qm",
          "base"
        ],
        hooks: false
      )

    File.write!(Path.join(root, "tracked"), "modified")
    File.write!(Path.join(root, "untracked"), "new")
    %{dir: dir, root: root, target: Path.join(dir, "copy"), head: Git.head(root)}
  end

  test "a copied core.worktree cannot redirect a worker's reset or clean", c do
    {:ok, _} = Git.run(c.root, ["config", "core.worktree", c.root])
    result = Clone.create(c.root, c.target, branch: "swarm/redirect")
    assert File.read!(Path.join(c.root, "tracked")) == "modified"
    assert File.read!(Path.join(c.root, "untracked")) == "new"
    assert Git.head(c.root) == c.head
    assert Git.current_branch(c.root) == "main"
    assert {:error, _} = result
    refute File.exists?(c.target)
  end

  test "a symlink to another checkout's metadata is not cloned", c do
    alias_root = Path.join(c.dir, "alias")
    File.mkdir!(alias_root)
    File.ln_s!(Path.join(c.root, ".git"), Path.join(alias_root, ".git"))
    refute Clone.main_checkout?(alias_root)
    assert {:error, _} = Clone.create(alias_root, c.target, branch: "swarm/linked")
    assert Git.current_branch(c.root) == "main"
    refute File.exists?(c.target)
  end

  test "a pre-existing target cannot redirect a copy through its .git link", c do
    File.mkdir!(c.target)
    metadata = Path.join(c.dir, "metadata")
    File.mkdir!(metadata)
    File.ln_s!(metadata, Path.join(c.target, ".git"))
    File.write!(Path.join(metadata, "index.lock"), "held")
    assert {:error, _} = Clone.create(c.root, c.target, branch: "swarm/occupied")
    assert File.ls!(metadata) == ["index.lock"]
    assert File.read_link!(Path.join(c.target, ".git")) == metadata
  end

  test "a broken probe folder cannot abort Auto isolation", c do
    base = Path.join(c.root, ".swarm_code")
    File.mkdir!(base)
    File.write!(Path.join(base, "tmp"), "keep")
    on_exit(fn -> Clone.forget_probe(c.root) end)
    refute Clone.supported?(c.root)
    assert File.read!(Path.join(base, "tmp")) == "keep"
  end

  test "a redirected Git index cannot be reset by the copy", c do
    index = Path.join([c.root, ".git", "index"])
    {:ok, _} = Git.run(c.root, ["add", "tracked"])
    before = File.read!(index)
    previous = System.get_env("GIT_INDEX_FILE")
    System.put_env("GIT_INDEX_FILE", index)

    try do
      result = Clone.create(c.root, c.target, branch: "swarm/index")
      assert File.read!(index) == before
      assert {:error, _} = result
      refute File.exists?(c.target)
    after
      if previous,
        do: System.put_env("GIT_INDEX_FILE", previous),
        else: System.delete_env("GIT_INDEX_FILE")
    end
  end

  test "a sweep never commits the parent's work through a partial .git directory", c do
    SwarmCode.Domain.Projects.Workspace.ensure!(c.root)
    trees = SwarmCode.Domain.Projects.Workspace.worktrees_dir(c.root)
    partial = Path.join(trees, "partial")
    File.mkdir_p!(Path.join(partial, ".git"))
    File.write!(Path.join(partial, "unsaved"), "keep")
    result = Ownership.cleanup_stale(trees, c.root)
    assert Git.head(c.root) == c.head
    assert Git.current_branch(c.root) == "main"
    assert {:ok, 0} = result
    assert File.read!(Path.join(partial, "unsaved")) == "keep"
  end

  test "Auto never attempts a Linux recursive copy, even when cp would return success", c do
    if :os.type() == {:unix, :linux} do
      stub_cp(c.dir, "exit 0")
      on_exit(fn -> Clone.forget_probe(c.root) end)
      refute Clone.supported?(c.root)
    end

    assert {:error, :unsupported_os} = Clone.copy_arguments(:linux, :probe, ["src", "dst"])

    assert {:ok, ["--reflink=auto", "-R", "--", "a", "b", "dest/"]} =
             Clone.copy_arguments(:linux, :tree, ["a", "b", "dest/"])

    assert {:ok, ["-c", "-R", "--", "a", "b", "dest/"]} =
             Clone.copy_arguments(:darwin, :tree, ["a", "b", "dest/"])

    assert {:ok, ["-c", "--", "src", "dst"]} =
             Clone.copy_arguments(:darwin, :probe, ["src", "dst"])
  end

  test "cancelling the owner of a blocked copy reclaims only its partial clone", c do
    stub_cp(c.dir, """
    for dest do :; done
    printf partial > "$dest/partial"
    read -r wait_for_owner
    """)

    File.mkdir!(c.target)
    :ok = Ownership.write(c.target, "pending")

    task =
      start_supervised!({Task, fn -> Clone.create(c.root, c.target, branch: "swarm/cancel") end})

    monitor = Process.monitor(task)
    assert Fixtures.eventually(fn -> File.exists?(Path.join(c.target, "partial")) end)
    Process.exit(task, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^task, :killed}, 5000
    assert Fixtures.eventually(fn -> not File.exists?(c.target) end, 5000)
    assert File.read!(Path.join(c.root, "tracked")) == "modified"
  end

  defp stub_cp(dir, body) do
    path = System.fetch_env!("PATH")
    script = Path.join(dir, "cp")
    File.write!(script, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(script, 0o700)
    on_exit(fn -> System.put_env("PATH", path) end)
    System.put_env("PATH", dir <> ":" <> path)
  end
end
