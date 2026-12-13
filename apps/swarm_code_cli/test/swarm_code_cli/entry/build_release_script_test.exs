defmodule SwarmCodeCLI.Entry.BuildReleaseScriptTest do
  # cli020 fix round (integrator): the daemon's C and Objective-C helpers in
  # `priv/native` are shared by every MIX_ENV and rebuilt only when their source
  # changes, so the release copied helpers a dev or test build had compiled for
  # the host's macOS (minos 26.0 on a macOS 26 machine), although the script
  # exports MACOSX_DEPLOYMENT_TARGET=15.0 for the release. The script must
  # rebuild them under that target before `mix release` copies them.
  use ExUnit.Case, async: true

  @script Path.expand("../../../../../scripts/dev/build_release.sh", __DIR__)

  defp lines, do: @script |> File.read!() |> String.split("\n")

  defp index_of(pattern) do
    Enum.find_index(lines(), fn line ->
      not String.starts_with?(String.trim_leading(line), "#") and line =~ pattern
    end)
  end

  test "the native helpers are rebuilt for the deployment target before the release" do
    target = index_of(~r/^export MACOSX_DEPLOYMENT_TARGET=/)
    env = index_of(~r/^export MIX_ENV=/)
    rebuild = index_of(~r/mix compile\.schema_snapshot --force/)
    release = index_of(~r/mix release swarm_code_cli/)

    assert is_integer(target) and is_integer(env) and is_integer(release)
    assert is_integer(rebuild), "build_release.sh does not rebuild the native helpers"
    assert target < rebuild and env < rebuild and rebuild < release
  end

  # pass 89a: the packer and the port check script (run as programs, so their
  # shebang and mode count).
  @package Path.expand("../../../../../scripts/dev/package_release.sh", __DIR__)
  @check Path.expand("../../../../../scripts/dev/check_terminal_port.sh", __DIR__)
  # pass 89a: what the archive must hold for install.sh and the launcher.
  @members ~w(bin/ncode bin/swarm_code_cli bin/swarm-terminal-port bin/load_provider_env.sh
              releases/COOKIE releases/start_erl.data)

  # pass 89a: the release ships the optimised terminal port, built by the
  # port's own check script before build_release.sh copies it.
  test "the release copies the release build of the terminal port" do
    check_at = index_of(~r{^scripts/dev/check_terminal_port\.sh$})

    copy =
      ~s(cp -- "${root}/_build/terminal-port/release/swarm-terminal-port") <>
        ~s( "$overlay_root/bin/swarm-terminal-port")

    copy_at = index_of(~r/^#{Regex.escape(copy)}$/)
    assert is_integer(check_at) and is_integer(copy_at) and check_at < copy_at
    refute index_of(~r{_build/terminal-port/debug/swarm-terminal-port})

    build =
      ~s("$terminal_port_cargo" build --manifest-path native/terminal_port/Cargo.toml) <>
        " --release --locked"

    active = @check |> File.read!() |> String.split("\n") |> Enum.map(&String.trim/1)
    assert build in active, "check_terminal_port.sh does not build the release port"

    assert File.read!(@package) =~ "ncode-${version}-${target}"
  end

  # pass 89a: a fixture release with Mix's exact start_erl.data bytes (no final
  # newline, Mix.Release.make_start_erl/2) is packed, listed and summed for each
  # uname pair install.sh takes; every other pair and a third argument are
  # refused.
  test "package_release.sh packs a release for each target and refuses the rest" do
    base = tmp_base()
    rel = fixture_release(Path.join(base, "rel"))

    for {{system, machine} = uname, target} <- [
          {{"Darwin", "arm64"}, "darwin-arm64"},
          {{"Darwin", "aarch64"}, "darwin-arm64"},
          {{"Linux", "x86_64"}, "linux-x86_64"},
          {{"Linux", "amd64"}, "linux-x86_64"},
          {{"Linux", "aarch64"}, "linux-arm64"},
          {{"Linux", "arm64"}, "linux-arm64"}
        ] do
      out = Path.join(base, "out-#{system}-#{machine}")
      name = "ncode-1.0.0-#{target}.tar.gz"
      {output, code} = pack(base, uname, [rel, out])
      assert code == 0, output
      assert Enum.sort(File.ls!(out)) == [name, name <> ".sha256"]
      sum = :crypto.hash(:sha256, File.read!(Path.join(out, name))) |> Base.encode16(case: :lower)
      assert File.read!(Path.join(out, name <> ".sha256")) == "#{sum}  #{name}\n"
    end

    archive = Path.join(base, "out-Darwin-arm64/ncode-1.0.0-darwin-arm64.tar.gz")
    {listing, 0} = System.cmd("tar", ["-tzf", archive])
    names = String.split(listing, "\n", trim: true)
    assert Enum.all?(names, &String.starts_with?(&1, "ncode-1.0.0/"))

    for member <- @members do
      assert ("ncode-1.0.0/" <> member) in names
    end

    unpacked = Path.join(base, "unpacked")
    File.mkdir_p!(unpacked)
    {_, 0} = System.cmd("tar", ["-xzf", archive, "-C", unpacked])
    top = Path.join(unpacked, "ncode-1.0.0")
    port = Path.join(top, "bin/swarm-terminal-port")
    assert File.read!(port) == "#!/bin/sh\n# swarm-terminal-port\n"
    assert Bitwise.band(File.stat!(port).mode, 0o100) == 0o100
    assert Bitwise.band(File.stat!(Path.join(top, "bin/ncode")).mode, 0o100) == 0o100
    assert Bitwise.band(File.stat!(Path.join(top, "releases/COOKIE")).mode, 0o777) == 0o600

    for {system, machine} = uname <- [
          {"Darwin", "x86_64"},
          {"Linux", "riscv64"},
          {"FreeBSD", "amd64"}
        ] do
      out = Path.join(base, "refused")
      assert {output, 1} = pack(base, uname, [rel, out])
      assert output =~ "no release target for #{system} #{machine}"
      assert File.ls(out) in [{:ok, []}, {:error, :enoent}]
    end

    assert {output, 2} = pack(base, {"Darwin", "arm64"}, [rel, Path.join(base, "x"), "x"])
    assert output =~ "usage: package_release.sh"
  end

  # pass 89a: a malformed start_erl.data, a missing helper, a linked cookie or
  # launcher, an OUT_DIR inside the release (also through a link), a folder at an
  # output name and a failing tool all end with 1 and publish nothing.
  test "package_release.sh refuses and publishes nothing" do
    base = tmp_base()
    arm = {"Darwin", "arm64"}

    malformed = [
      "16.0.1 not-a-version",
      "16.0.1 1.0.0\njunk",
      "16.0.1 1.0.0 extra",
      "16.0.1 1.0.0-" <> String.duplicate("a", 120),
      "16.0.1 1.0.0" <> String.duplicate("\n", 117)
    ]

    for {data, n} <- Enum.with_index(malformed) do
      rel = fixture_release(Path.join(base, "data-#{n}"))
      File.write!(Path.join(rel, "releases/start_erl.data"), data)
      out = Path.join(base, "data-out-#{n}")
      assert {output, 1} = pack(base, arm, [rel, out])
      assert output =~ "does not hold '<erts> <version>'"
      assert File.ls(out) in [{:ok, []}, {:error, :enoent}]
    end

    rel = fixture_release(Path.join(base, "no-port"))
    File.rm!(Path.join(rel, "bin/swarm-terminal-port"))
    assert {output, 1} = pack(base, arm, [rel, Path.join(base, "no-port-out")])
    assert output =~ "bin/swarm-terminal-port is not an executable file"
    refute File.exists?(Path.join(base, "no-port-out"))

    rel = fixture_release(Path.join(base, "linked"))
    sentinel = Path.join(base, "sentinel")
    File.write!(sentinel, "sentinel")
    File.chmod!(sentinel, 0o644)
    File.rm!(Path.join(rel, "releases/COOKIE"))
    File.ln_s!(sentinel, Path.join(rel, "releases/COOKIE"))
    assert {output, 1} = pack(base, arm, [rel, Path.join(base, "linked-out")])
    assert output =~ "releases/COOKIE is not a readable regular file"
    assert File.read!(sentinel) == "sentinel"
    assert Bitwise.band(File.stat!(sentinel).mode, 0o777) == 0o644
    refute File.exists?(Path.join(base, "linked-out"))

    rel = fixture_release(Path.join(base, "linked-ncode"))
    launcher = Path.join(base, "launcher")
    File.write!(launcher, "#!/bin/sh\n")
    File.chmod!(launcher, 0o755)
    File.rm!(Path.join(rel, "bin/ncode"))
    File.ln_s!(launcher, Path.join(rel, "bin/ncode"))
    assert {output, 1} = pack(base, arm, [rel, Path.join(base, "linked-ncode-out")])
    assert output =~ "bin/ncode is not an executable file"
    refute File.exists?(Path.join(base, "linked-ncode-out"))

    rel = fixture_release(Path.join(base, "inside"))
    assert {output, 1} = pack(base, arm, [rel, Path.join(rel, "out")])
    assert output =~ "is inside the release"
    assert File.ls!(Path.join(rel, "out")) == []
    assert {output, 1} = pack(base, arm, [rel, rel])
    assert output =~ "is inside the release"
    alias_out = Path.join(base, "alias-out")
    File.ln_s!(Path.join(rel, "out"), alias_out)
    assert {output, 1} = pack(base, arm, [rel, alias_out])
    assert output =~ "is inside the release"
    assert File.ls!(Path.join(rel, "out")) == []
    assert {output, 0} = pack(base, arm, [rel, rel <> "-out"])
    assert output =~ "Packed "

    name = "ncode-1.0.0-darwin-arm64.tar.gz"
    rel = fixture_release(Path.join(base, "blocked"))
    blocked = Path.join(base, "blocked-out")
    File.mkdir_p!(Path.join(blocked, name <> ".sha256"))
    assert {output, 1} = pack(base, arm, [rel, blocked])
    assert output =~ "is not a regular file"
    assert File.ls!(Path.join(blocked, name <> ".sha256")) == []
    assert File.ls!(blocked) == [name <> ".sha256"]

    for {tool, words} <- [{"tar", "tar could not pack"}, {"sha256sum", "a step failed"}] do
      out = Path.join(base, "failing-#{tool}")
      stub = {tool, "#!/bin/sh\nexit 2\n"}
      assert {output, 1} = pack(base, arm, [rel, out], [stub])
      assert output =~ words
      assert File.ls!(out) == []
    end
  end

  defp tmp_base do
    base = Path.join(System.tmp_dir!(), "p89pkg-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(base) end)
    base
  end

  # pass 89a: a release tree as build_release.sh leaves it, with Mix's exact
  # start_erl.data bytes (no final newline, Mix.Release.make_start_erl/2).
  defp fixture_release(rel) do
    File.mkdir_p!(Path.join(rel, "bin"))
    File.mkdir_p!(Path.join(rel, "releases"))
    File.write!(Path.join(rel, "releases/start_erl.data"), "16.0.1 1.0.0")
    File.write!(Path.join(rel, "releases/COOKIE"), "cookie")
    File.chmod!(Path.join(rel, "releases/COOKIE"), 0o644)
    File.write!(Path.join(rel, "bin/load_provider_env.sh"), "# provider env\n")

    for name <- ["ncode", "swarm_code_cli", "swarm-terminal-port"] do
      File.write!(Path.join(rel, "bin/" <> name), "#!/bin/sh\n# #{name}\n")
      File.chmod!(Path.join(rel, "bin/" <> name), 0o755)
    end

    rel
  end

  # pass 89a: runs package_release.sh itself, with a uname first on the child's
  # PATH that answers `system` to -s and `machine` to -m, and any other stub
  # programs given as {name, script}.
  defp pack(base, {system, machine}, args, stubs \\ []) do
    dir = Path.join(base, "stub-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    uname = "#!/bin/sh\ncase \"$1\" in -s) echo #{system} ;; -m) echo #{machine} ;; esac\n"

    for {name, script} <- [{"uname", uname} | stubs] do
      File.write!(Path.join(dir, name), script)
      File.chmod!(Path.join(dir, name), 0o755)
    end

    path = dir <> ":" <> System.get_env("PATH", "")
    System.cmd(@package, args, env: [{"PATH", path}], stderr_to_stdout: true)
  end
end
