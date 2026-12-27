defmodule SwarmCode.GitUserUmaskTest do
  # The terminal runs under `umask 077`, so that its own files are private. What git writes in the
  # user's project is the user's and gets the umask they started the terminal with.
  use ExUnit.Case, async: false

  alias SwarmCode.Domain.Git

  @variable "SWARM_USER_UMASK"

  setup do
    before = System.get_env(@variable)
    System.delete_env(@variable)
    root = Path.join(System.tmp_dir!(), "git umask 'q' #{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    on_exit(fn ->
      if before, do: System.put_env(@variable, before), else: System.delete_env(@variable)
      File.rm_rf!(root)
    end)

    for args <- [
          ["init", "-q"],
          ["config", "user.name", "Test"],
          ["config", "user.email", "test@example.com"]
        ],
        do: assert({:ok, _} = Git.run(root, args))

    File.write!(Path.join(root, "first.txt"), "one\n")
    assert {:ok, _} = Git.run(root, ["add", "-A"])
    assert {:ok, _} = Git.run(root, ["commit", "-q", "-m", "first"])
    {:ok, root: root}
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  # A patch that adds one file, beside the repository.
  defp patch!(root, name) do
    File.write!(Path.join(root, name), "new\n")
    assert {:ok, _} = Git.run(root, ["add", "--", name])
    file = Path.join(root, "a patch.diff")

    assert {:ok, _} =
             Git.run(root, ["diff", "--binary", "--cached", "--output=" <> file, "HEAD", "--"])

    assert {:ok, _} = Git.run(root, ["rm", "-q", "-f", "--cached", "--", name])
    File.rm!(Path.join(root, name))
    file
  end

  # The umask of the program that runs the tests cannot be changed, so the user's is a different
  # one here: the file has it only when git was started with it.
  test "a file that a patch creates has the user's permissions", %{root: root} do
    name = "it's \"new\" $HOME; x.txt"
    patch = patch!(root, name)
    System.put_env(@variable, "0027")

    assert :ok = Git.apply_file(root, patch, three_way: true)
    assert File.read!(Path.join(root, name)) == "new\n"
    assert mode(Path.join(root, name)) == 0o640
  end

  test "every argument arrives as it is, and git's answers are git's own", %{root: root} do
    odd = "a 'b' \"c\" $(touch made) `touch made` ; touch made"
    plain = Git.run(root, ["rev-parse", "--sq-quote", odd, "", "-n"])
    System.put_env(@variable, "0022")

    assert {:ok, _} = plain
    assert Git.run(root, ["rev-parse", "--sq-quote", odd, "", "-n"]) == plain
    refute File.exists?(Path.join(root, "made"))

    assert {:error, words} = Git.run(root, ["rev-parse", "--verify", "no-such-thing"])
    assert words =~ "fatal"
    refute words =~ "sh:"
  end

  test "git that runs too long is still ended", %{root: root} do
    System.put_env(@variable, "0022")
    script = Path.join(root, "slow git")
    File.write!(script, "#!/bin/sh\necho $$ > slow.pid\nexec sleep 30\n")
    File.chmod!(script, 0o755)

    assert {:error, words} = Git.run(root, ["status"], executable: script, timeout: 1_500)
    assert words =~ "timed out"
    pid = root |> Path.join("slow.pid") |> File.read!() |> String.trim()
    {_, status} = System.cmd("/bin/kill", ["-0", pid], stderr_to_stdout: true)
    assert status != 0
  end
end
