defmodule SwarmCode.Domain.GitChangedPathsTest do
  @moduledoc "Which files a patch or a merge changes, and what git says when it does not fit."
  use ExUnit.Case, async: true

  alias SwarmCode.Domain.Git

  setup do
    dir = Path.join([System.tmp_dir!(), "swarm_code_git", Ecto.UUID.generate()])
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    git!(dir, ["init", "-q", "-b", "main"])
    git!(dir, ["config", "user.email", "test@example.com"])
    git!(dir, ["config", "user.name", "Test"])
    {:ok, dir: dir}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir] ++ args, stderr_to_stdout: true)
    out
  end

  defp write!(dir, path, text) do
    abs = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(abs))
    File.write!(abs, text)
  end

  defp commit!(dir, message) do
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-q", "-m", message])
  end

  # The odd names and kinds a repository can hold, all changed on the branch `work`.
  defp odd!(dir) do
    write!(dir, "old name.txt", "1\n2\n3\n4\n5\n6\n")
    write!(dir, "same.bin", <<0, 1, 2, 3>>)
    write!(dir, "gone.txt", "x\n")
    write!(dir, "run.sh", "ls\n")
    write!(dir, "both.sh", "ls\n")
    write!(dir, "becomes a link", "text\n")
    File.ln_s!("run.sh", Path.join(dir, "link"))
    commit!(dir, "init")
    git!(dir, ["checkout", "-q", "-b", "work"])

    git!(dir, ["mv", "old name.txt", "new\tname \"é\".txt"])
    write!(dir, "new\tname \"é\".txt", "1\n2\n3\n4\n5\n6\n7\n")
    git!(dir, ["mv", "same.bin", "moved.bin"])
    File.rm!(Path.join(dir, "gone.txt"))
    File.chmod!(Path.join(dir, "run.sh"), 0o755)
    File.chmod!(Path.join(dir, "both.sh"), 0o755)
    write!(dir, "both.sh", "ls -a\n")
    File.rm!(Path.join(dir, "becomes a link"))
    File.ln_s!("run.sh", Path.join(dir, "becomes a link"))
    File.rm!(Path.join(dir, "link"))
    File.ln_s!("both.sh", Path.join(dir, "link"))
    write!(dir, "line\nbreak.txt", "  trailing  \n")
    write!(dir, "sub/empty.txt", "")
    commit!(dir, "work")
    git!(dir, ["checkout", "-q", "main"])
  end

  @odd %{
    "new\tname \"é\".txt" => [from: "old name.txt"],
    "old name.txt" => [:gone],
    "moved.bin" => [from: "same.bin"],
    "same.bin" => [:gone],
    "gone.txt" => [:gone],
    "run.sh" => [:mode],
    "both.sh" => [:mode],
    "becomes a link" => [:other],
    "link" => [:other],
    "line\nbreak.txt" => [],
    "sub/empty.txt" => []
  }

  defp by_path(changes) do
    Map.new(changes, fn change ->
      {change.path,
       for(
         {true, what} <- [
           {change.kind == :other, :other},
           {change.gone?, :gone},
           {change.mode?, :mode},
           {is_binary(change.from), {:from, change.from}}
         ],
         do: what
       )}
    end)
  end

  test "of a merge: the same as of the patch, whoever committed in between", %{dir: dir} do
    odd!(dir)
    base = String.trim(git!(dir, ["rev-parse", "HEAD"]))
    write!(dir, "mine.txt", "mine\n")
    commit!(dir, "mine")

    for base <- [nil, base] do
      assert {:ok, %{top: ^dir, changes: changes, cut?: false}} =
               Git.changed_paths(dir, {:merge, base, "work"})

      assert by_path(changes) == @odd
    end

    assert {:error, _reason} = Git.changed_paths(dir, {:merge, nil, "no-such-branch"})
    assert {:error, _reason} = Git.changed_paths(dir, {:merge, nil, "--output=x"})
  end

  test "of a merge: a file the project has renamed since has its new name", %{dir: dir} do
    write!(dir, "a.txt", "1\n2\n3\n4\n")
    write!(dir, "b.txt", "5\n6\n7\n8\n")
    commit!(dir, "init")
    git!(dir, ["checkout", "-q", "-b", "work"])
    write!(dir, "a.txt", "1\n2\n3\n4\n5\n")
    write!(dir, "b.txt", "5\n6\n7\n8\n9\n")
    commit!(dir, "work")
    git!(dir, ["checkout", "-q", "main"])
    git!(dir, ["mv", "a.txt", "moved.txt"])
    commit!(dir, "renamed")

    assert {:ok, %{changes: changes}} = Git.changed_paths(dir, {:merge, nil, "work"})
    assert by_path(changes) == %{"moved.txt" => [], "b.txt" => []}
  end

  test "of a patch: both names of a rename, deletions, links, modes and odd names", %{dir: dir} do
    odd!(dir)

    Git.with_branch_patch(dir, "main", "work", fn file ->
      assert {:ok, %{changes: changes, cut?: false}} = Git.changed_paths(dir, {:patch, file})
      assert by_path(changes) == @odd
      assert :ok = Git.apply_file(dir, file)
    end)

    assert git!(dir, ["diff", "--cached", "--name-only", "work"]) == ""
    assert {:ok, []} = File.ls(Path.join(dir, ".swarm_code/tmp"))
  end

  test "text that looks like the header of a patch names no file", %{dir: dir} do
    write!(dir, "a.txt", "1\n")
    commit!(dir, "init")
    git!(dir, ["checkout", "-q", "-b", "work"])

    write!(dir, "notes.diff", """
    diff --git a/x b/x
    new mode 100755
    rename from y
    """)

    commit!(dir, "work")

    Git.with_branch_patch(dir, "main", "work", fn file ->
      assert {:ok, %{changes: changes}} = Git.changed_paths(dir, {:patch, file})
      assert by_path(changes) == %{"notes.diff" => []}
    end)
  end

  test "a patch that does not fit names its files and changes nothing", %{dir: dir} do
    write!(dir, "two words.txt", "1\n")
    write!(dir, "other.txt", "1\n")
    commit!(dir, "init")
    git!(dir, ["checkout", "-q", "-b", "work"])
    write!(dir, "two words.txt", "2\n")
    write!(dir, "other.txt", "2\n")
    write!(dir, "new.txt", "2\n")
    commit!(dir, "work")
    git!(dir, ["checkout", "-q", "main"])
    write!(dir, "two words.txt", "mine\n")
    write!(dir, "new.txt", "mine\n")
    before = git!(dir, ["status", "--porcelain"])

    Git.with_branch_patch(dir, "main", "work", fn file ->
      assert {:error, {:conflicts, files}} = Git.apply_file(dir, file)
      assert Enum.sort(files) == ["new.txt", "two words.txt"]
      assert {:error, :conflicts} = Git.apply_patch(dir, File.read!(file))
    end)

    assert git!(dir, ["status", "--porcelain"]) == before
    assert File.read!(Path.join(dir, "other.txt")) == "1\n"
  end

  # Runs `fun` in a process that is killed when it holds more than `bytes`, binaries included.
  defp within(bytes, fun) do
    me = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:max_heap_size, %{
          size: div(bytes, :erlang.system_info(:wordsize)),
          kill: true,
          error_logger: false,
          include_shared_binaries: true
        })

        send(me, {:answer, self(), fun.()})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> assert reason == :normal
    after
      30_000 -> flunk("no answer")
    end

    assert_received {:answer, ^pid, answer}
    answer
  end

  test "a line as long as its file is not read into memory", %{dir: dir} do
    write!(dir, "old name.txt", "1\n2\n3\n4\n")
    commit!(dir, "init")

    change = fn ->
      write!(dir, "a long line.txt", String.duplicate("rename from x ", 2_000_000))
      git!(dir, ["mv", "old name.txt", "new name.txt"])
    end

    with_work(dir, change, fn file ->
      assert {:ok, %{changes: changes, cut?: false}} =
               within(8_000_000, fn -> Git.changed_paths(dir, {:patch, file}) end)

      assert by_path(changes) == %{
               "a long line.txt" => [],
               "new name.txt" => [from: "old name.txt"],
               "old name.txt" => [:gone]
             }
    end)
  end

  test "of a patch of more files than are read, the first ones are named", %{dir: dir} do
    file = Path.join(dir, "many.patch")
    name = &(String.duplicate("n", 230) <> "#{&1}")

    parts =
      for n <- 1..20_000 do
        name = name.(n)
        "diff --git a/#{name} b/#{name}\nnew file mode 100644\nindex 0000000..e69de29\n"
      end

    File.write!(file, parts)
    assert {:ok, %{changes: changes, cut?: true}} = Git.changed_paths(dir, {:patch, file})
    assert hd(changes).path == name.(1)
    assert length(changes) in 10_000..19_999
  end

  # What the branch `work` does to a fresh copy of the project, as a patch, while `main` is
  # checked out.
  defp with_work(dir, change, fun) do
    git!(dir, ["checkout", "-q", "-b", "work"])
    change.()
    commit!(dir, "work")
    git!(dir, ["checkout", "-q", "main"])
    Git.with_branch_patch(dir, "main", "work", fun)
  end

  test "a patch is there already only when every file is as the patch leaves it", %{dir: dir} do
    ten = String.duplicate("a\n", 10)
    write!(dir, "run.sh", "ls\n")
    write!(dir, "same lines.txt", ten)
    commit!(dir, "init")

    change = fn ->
      File.chmod!(Path.join(dir, "run.sh"), 0o755)
      write!(dir, "same lines.txt", ten <> "a\n")
    end

    # Taken back alone, git finds both changes in files that have neither of them.
    with_work(dir, change, fn file ->
      assert {_warning, 0} =
               System.cmd("git", ["-C", dir, "apply", "--reverse", "--check", file],
                 stderr_to_stdout: true
               )

      assert :ok = Git.apply_file(dir, file)
      assert File.read!(Path.join(dir, "same lines.txt")) == ten <> "a\n"
      assert Bitwise.band(File.stat!(Path.join(dir, "run.sh")).mode, 0o100) != 0
      assert {:error, :already_applied} = Git.apply_file(dir, file)
    end)
  end

  test "a patch with every kind of change is there already once it was applied", %{dir: dir} do
    odd!(dir)

    Git.with_branch_patch(dir, "main", "work", fn file ->
      assert :ok = Git.apply_file(dir, file)
      assert {:error, :already_applied} = Git.apply_file(dir, file)
    end)
  end

  test "a patch is there already when its files were changed again elsewhere", %{dir: dir} do
    lines = Enum.map_join(1..20, &"#{&1}\n")
    write!(dir, "a.txt", lines)
    commit!(dir, "init")
    theirs = String.replace(lines, "3\n4\n", "3\nfour\n")

    with_work(dir, fn -> write!(dir, "a.txt", theirs) end, fn file ->
      assert :ok = Git.apply_file(dir, file)
      write!(dir, "a.txt", theirs <> "21\n")
      git!(dir, ["add", "a.txt"])
      assert {:error, :already_applied} = Git.apply_file(dir, file)
      assert File.read!(Path.join(dir, "a.txt")) == theirs <> "21\n"
    end)
  end

  test "links, folders and files that take each other's place are merged", %{dir: dir} do
    write!(dir, "shared/x.txt", "shared\n")
    write!(dir, "folder/x.txt", "x\n")
    write!(dir, "a folder/x.txt", "x\n")
    write!(dir, "file", "a file\n")
    File.ln_s!("shared", Path.join(dir, "link"))
    commit!(dir, "init")

    change = fn ->
      for path <- ["link", "folder", "a folder", "file"], do: File.rm_rf!(Path.join(dir, path))
      write!(dir, "link/x.txt", "a folder now\n")
      File.ln_s!("file/x.txt", Path.join(dir, "folder"))
      write!(dir, "a folder", "a file now\n")
      write!(dir, "file/x.txt", "a folder now\n")
    end

    with_work(dir, change, fn file ->
      assert :ok = Git.apply_file(dir, file)
      assert git!(dir, ["diff", "--cached", "work"]) == ""
      assert git!(dir, ["diff"]) == ""
      assert File.read!(Path.join(dir, "shared/x.txt")) == "shared\n"
      assert {:error, :already_applied} = Git.apply_file(dir, file)
    end)
  end

  test "a patch is there already when it was put in by hand beside other edits", %{dir: dir} do
    lines = Enum.map_join(1..30, &"#{&1}\n")
    for path <- ["a.txt", "gone.txt", "old [name].txt"], do: write!(dir, path, lines)
    commit!(dir, "init")
    twenty_five = &String.replace(&1, "25\n", "from work\n")

    change = fn ->
      write!(dir, "a.txt", twenty_five.(lines))
      write!(dir, "b.txt", "new\n")
      File.rm!(Path.join(dir, "gone.txt"))
      git!(dir, ["mv", "old [name].txt", "new [name].txt"])
    end

    with_work(dir, change, fn file ->
      mine = String.replace(lines, "2\n3\n", "mine\n3\n", global: false)
      write!(dir, "a.txt", mine)
      write!(dir, "b.txt", "new\n")
      File.rm!(Path.join(dir, "gone.txt"))
      File.rename!(Path.join(dir, "old [name].txt"), Path.join(dir, "new [name].txt"))
      index = git!(dir, ["ls-files", "-s"])

      # One change is not there yet.
      assert {:error, reason} = Git.apply_file(dir, file)
      assert reason != :already_applied

      write!(dir, "a.txt", twenty_five.(mine))
      assert {:error, :already_applied} = Git.apply_file(dir, file)
      assert File.read!(Path.join(dir, "a.txt")) == twenty_five.(mine)
      assert git!(dir, ["ls-files", "-s"]) == index
    end)
  end

  test "lines that are equal to their neighbours are not there already", %{dir: dir} do
    row = "|  |  |\n"
    table = fn first, rows -> "| a | b |\n|--|--|\n" <> first <> String.duplicate(row, rows) end
    write!(dir, "table.md", table.("", 8))
    commit!(dir, "init")

    # Two empty rows more, and someone else has filled in the first one.
    with_work(dir, fn -> write!(dir, "table.md", table.("", 10)) end, fn file ->
      write!(dir, "table.md", table.("| x | 1 |\n", 7))
      git!(dir, ["add", "table.md"])
      assert :ok = Git.apply_file(dir, file)
      assert File.read!(Path.join(dir, "table.md")) == table.("| x | 1 |\n", 9)
    end)
  end

  test "a patch is there already when git has cleaned its blanks", %{dir: dir} do
    write!(dir, "a.txt", "1\n2\n3\n")
    commit!(dir, "init")
    git!(dir, ["config", "apply.whitespace", "fix"])

    with_work(dir, fn -> write!(dir, "a.txt", "1\n2\n3\nfour  \n") end, fn file ->
      assert :ok = Git.apply_file(dir, file)
      assert File.read!(Path.join(dir, "a.txt")) == "1\n2\n3\nfour\n"
      assert {:error, :already_applied} = Git.apply_file(dir, file)
    end)
  end

  test "a file that became a folder is there already when the folder has more", %{dir: dir} do
    lines = Enum.map_join(1..30, &"#{&1}\n")
    write!(dir, "a.txt", lines)
    write!(dir, "conf", "a file\n")
    commit!(dir, "init")
    theirs = String.replace(lines, "25\n", "from work\n")

    change = fn ->
      write!(dir, "a.txt", theirs)
      File.rm!(Path.join(dir, "conf"))
      write!(dir, "conf/x.txt", "a folder now\n")
    end

    with_work(dir, change, fn file ->
      assert :ok = Git.apply_file(dir, file)
      write!(dir, "a.txt", "mine\n" <> theirs)
      write!(dir, "conf/y.txt", "mine\n")
      git!(dir, ["add", "-A"])
      assert {:error, :already_applied} = Git.apply_file(dir, file)
    end)
  end

  test "a repository inside the project is not gone while its folder is there", %{dir: dir} do
    write!(dir, "lib/inner.txt", "inner\n")
    lib = Path.join(dir, "lib")
    git!(lib, ["init", "-q", "-b", "main"])
    git!(lib, ["config", "user.email", "test@example.com"])
    git!(lib, ["config", "user.name", "Test"])
    commit!(lib, "inner")
    git!(dir, ["-c", "advice.addEmbeddedRepo=false", "add", "lib"])
    git!(dir, ["commit", "-q", "-m", "init"])

    # In a copy its folder is empty. The work makes its files ordinary ones of the project: on disk
    # they are there, and only git's index says that they are not the project's yet.
    copy = dir <> "-copy"
    on_exit(fn -> File.rm_rf(copy) end)
    git!(dir, ["clone", "-q", dir, copy])
    git!(copy, ["rm", "-q", "--cached", "lib"])
    write!(copy, "lib/inner.txt", "inner\n")
    git!(copy, ["add", "lib/inner.txt"])
    patch = copy <> ".patch"
    on_exit(fn -> File.rm(patch) end)
    File.write!(patch, git!(copy, ["diff", "--binary", "--cached"]))

    assert {:error, reason} = Git.apply_file(dir, patch)
    assert reason != :already_applied
    assert git!(dir, ["status", "--porcelain"]) == ""
    assert File.read!(Path.join(lib, "inner.txt")) == "inner\n"
  end

  test "a changed and renamed file with another edit is refused, and stays", %{dir: dir} do
    lines = Enum.map_join(1..30, &"#{&1}\n")
    write!(dir, "old.txt", lines)
    commit!(dir, "init")
    theirs = String.replace(lines, "25\n", "from work\n")

    change = fn ->
      git!(dir, ["mv", "old.txt", "new.txt"])
      write!(dir, "new.txt", theirs)
    end

    with_work(dir, change, fn file ->
      assert :ok = Git.apply_file(dir, file)
      write!(dir, "new.txt", "mine\n" <> theirs)
      git!(dir, ["add", "-A"])
      before = git!(dir, ["ls-files", "-s"])

      # All of it is there, but git looks for the file under its old name and cannot say so.
      assert {:error, {:conflicts, ["old.txt"]}} = Git.apply_file(dir, file)
      assert git!(dir, ["ls-files", "-s"]) == before
      assert File.read!(Path.join(dir, "new.txt")) == "mine\n" <> theirs
    end)
  end

  test "a patch changes nothing where the staged file is not the one on disk", %{dir: dir} do
    lines = Enum.map_join(1..30, &"#{&1}\n")
    write!(dir, "a.txt", lines)
    write!(dir, "other.txt", "1\n")
    write!(dir, "app/own.txt", "1\n")
    commit!(dir, "init")

    change = fn ->
      write!(dir, "a.txt", String.replace(lines, "25\n", "from work\n"))
      write!(dir, "new.txt", "from work\n")
      write!(dir, "other.txt", "2\n")
    end

    with_work(dir, change, fn file ->
      refused = fn path ->
        before = {git!(dir, ["ls-files", "-s"]), git!(dir, ["status", "--porcelain"])}
        # The project is a folder of the repository, and the names are from the top.
        assert {:error, words} = Git.apply_file(Path.join(dir, "app"), file)

        assert words =~
                 "staged as they are on disk, and these are not: #{path}. Nothing was merged"

        assert words =~ "`git add -A -- <file>` in #{dir}, then merge again"
        refute words =~ "\n"

        assert {git!(dir, ["ls-files", "-s"]), git!(dir, ["status", "--porcelain"])} == before
        assert File.read!(Path.join(dir, "other.txt")) == "1\n"
        # What the words say to do.
        git!(dir, ["add", "-A", "--", path])
      end

      # Staged and then deleted: git would check it out first.
      write!(dir, "new.txt", "an earlier version\n")
      git!(dir, ["add", "new.txt"])
      File.rm!(Path.join(dir, "new.txt"))
      refused.("new.txt")
      refute File.exists?(Path.join(dir, "new.txt"))

      # An earlier version is staged, and the file is what the patch starts from.
      write!(dir, "a.txt", "an earlier version\n")
      git!(dir, ["add", "a.txt"])
      write!(dir, "a.txt", lines)
      refused.("a.txt")
      assert File.read!(Path.join(dir, "a.txt")) == lines

      # Written again with the same text it is the same file.
      write!(dir, "other.txt", "1\n")
      File.touch!(Path.join(dir, "other.txt"), {{2020, 1, 1}, {0, 0, 0}})
      assert :ok = Git.apply_file(dir, file)
      assert File.read!(Path.join(dir, "new.txt")) == "from work\n"
    end)
  end

  test "a file that git was told not to look at is merged", %{dir: dir} do
    write!(dir, "local.yml", "1\n")
    commit!(dir, "init")

    with_work(dir, fn -> write!(dir, "local.yml", "2\n") end, fn file ->
      git!(dir, ["update-index", "--skip-worktree", "local.yml"])
      assert :ok = Git.apply_file(dir, file)
      assert File.read!(Path.join(dir, "local.yml")) == "2\n"
      assert git!(dir, ["show", ":local.yml"]) == "2\n"
    end)
  end

  test "a patch that git would merge with conflicts changes nothing", %{dir: dir} do
    block = "a\nb\nc\ntarget\nd\ne\nf\n"
    write!(dir, "twice.txt", "start\n" <> block <> "split\n" <> block <> "end\n")
    commit!(dir, "init")
    first = &String.replace(File.read!(Path.join(dir, "twice.txt")), "target", &1, global: false)

    change = fn ->
      write!(dir, "twice.txt", first.("worker"))
      write!(dir, "also.txt", "new\n")
    end

    with_work(dir, change, fn file ->
      mine = first.("user")
      write!(dir, "twice.txt", mine)
      git!(dir, ["add", "twice.txt"])
      before = git!(dir, ["ls-files", "-s"])

      # The second block fits a plain dry run; the merge is about the first.
      git!(dir, ["apply", "--check", file])

      assert {:error, {:conflicts, ["twice.txt"]}} = Git.apply_file(dir, file)
      assert git!(dir, ["ls-files", "-s"]) == before
      assert File.read!(Path.join(dir, "twice.txt")) == mine
      refute File.exists?(Path.join(dir, "also.txt"))
      assert File.ls!(Path.join(dir, ".swarm_code/tmp")) == [Path.basename(file)]
    end)
  end

  test "a project inside its repository is given the whole patch", %{dir: dir} do
    write!(dir, "app/a.txt", "1\n")
    write!(dir, "beside.txt", "1\n")
    commit!(dir, "init")
    git!(dir, ["checkout", "-q", "-b", "work"])
    write!(dir, "app/a.txt", "2\n")
    write!(dir, "beside.txt", "2\n")
    commit!(dir, "work")
    git!(dir, ["checkout", "-q", "main"])
    app = Path.join(dir, "app")

    assert Git.top(dir) == dir
    assert Git.top(app) == dir

    Git.with_branch_patch(app, "main", "work", fn file ->
      assert {:ok, %{top: ^dir, changes: changes}} = Git.changed_paths(app, {:patch, file})
      assert changes |> Enum.map(& &1.path) |> Enum.sort() == ["app/a.txt", "beside.txt"]
      assert :ok = Git.apply_file(app, file)
    end)

    assert File.read!(Path.join(dir, "beside.txt")) == "2\n"

    # A link into the middle of the repository has no such spelling.
    link = dir <> "-link"
    File.ln_s!(app, link)
    on_exit(fn -> File.rm(link) end)
    assert Path.basename(Git.top(link)) == Path.basename(dir)
  end
end
