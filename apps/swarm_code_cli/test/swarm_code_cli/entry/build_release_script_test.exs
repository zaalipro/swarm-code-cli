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
  @pty Path.expand("../../../../../scripts/dev/test_terminal_port_pty.py", __DIR__)
  @install Path.expand("../../../../../scripts/install.sh", __DIR__)
  # pass 89a: what the archive must hold for install.sh and the launcher, and
  # what the fixture's start_erl.data ("16.0.1 1.0.0") names for the runtime.
  @members ~w(bin/ncode bin/swarm_code_cli bin/swarm-terminal-port bin/load_provider_env.sh
              releases/COOKIE releases/start_erl.data erts-16.0.1/bin/beam.smp
              releases/1.0.0/start.boot)
  # pass 89a: the first 20 bytes of a native executable as the packer reads
  # them: a thin Mach-O arm64, an ELF64 little-endian x86-64 or aarch64
  # executable, and a universal Mach-O (refused).
  @headers %{
    "darwin-arm64" => <<0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0, 0, 1, 0::96>>,
    "linux-x86_64" => <<0x7F, "ELF", 2, 1, 1, 0::72, 2, 0, 0x3E, 0>>,
    "linux-arm64" => <<0x7F, "ELF", 2, 1, 1, 0::72, 2, 0, 0xB7, 0>>,
    "universal" => <<0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 2, 0::96>>
  }

  # pass 89a: the release ships the optimised terminal port, built by the
  # port's own check script before build_release.sh copies it, and the port's
  # PTY suite runs every test against that build too.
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

    pty = @pty |> File.read!() |> String.split("\n")
    assert "RELEASE_EXE = ROOT / '_build/terminal-port/release/swarm-terminal-port'" in pty
    assert "class TerminalPortReleasePTY(TerminalPortPTY):" in pty
    assert "    exe = RELEASE_EXE" in pty
  end

  # pass 89a: a fixture release with Mix's exact start_erl.data bytes (no final
  # newline, Mix.Release.make_start_erl/2) is packed, listed and summed for each
  # uname pair install.sh takes; its native executables and the archive name
  # agree; every other pair and a third argument are refused.
  test "package_release.sh packs a release for each target and refuses the rest" do
    base = tmp_base()

    for {{system, machine} = uname, target} <- [
          {{"Darwin", "arm64"}, "darwin-arm64"},
          {{"Darwin", "aarch64"}, "darwin-arm64"},
          {{"Linux", "x86_64"}, "linux-x86_64"},
          {{"Linux", "amd64"}, "linux-x86_64"},
          {{"Linux", "aarch64"}, "linux-arm64"},
          {{"Linux", "arm64"}, "linux-arm64"}
        ] do
      rel = fixture_release(Path.join(base, "rel-#{system}-#{machine}"), target)
      out = Path.join(base, "out-#{system}-#{machine}")
      name = "ncode-1.0.0-#{target}.tar.gz"
      {output, code} = pack(base, uname, [rel, out])
      assert code == 0, output
      assert Enum.sort(File.ls!(out)) == [name, name <> ".sha256"]
      archive = Path.join(out, name)
      line = "#{sha256(archive)}  #{name}\n"
      assert File.read!(archive <> ".sha256") == line
      assert output =~ line

      native = ~w(ncode-1.0.0/bin/swarm-terminal-port ncode-1.0.0/erts-16.0.1/bin/beam.smp)
      files = Enum.map(native, &String.to_charlist/1)
      {:ok, entries} = :erl_tar.extract(archive, [:compressed, :memory, files: files])
      assert Enum.sort(Enum.map(entries, &to_string(elem(&1, 0)))) == Enum.sort(native)

      for {_, bytes} <- entries do
        assert binary_part(bytes, 0, 20) == @headers[target]
      end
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
    assert File.read!(port) == @headers["darwin-arm64"] <> "# swarm-terminal-port\n"
    assert Bitwise.band(File.stat!(port).mode, 0o100) == 0o100
    assert Bitwise.band(File.stat!(Path.join(top, "bin/ncode")).mode, 0o100) == 0o100
    assert Bitwise.band(File.stat!(Path.join(top, "releases/COOKIE")).mode, 0o777) == 0o600

    for {system, machine} = uname <- [
          {"Darwin", "x86_64"},
          {"Linux", "riscv64"},
          {"FreeBSD", "amd64"}
        ] do
      out = Path.join(base, "refused")
      rel = Path.join(base, "rel-Darwin-arm64")
      assert {output, 1} = pack(base, uname, [rel, out])
      assert output =~ "no release target for #{system} #{machine}"
      assert File.ls(out) in [{:ok, []}, {:error, :enoent}]
    end

    rel = Path.join(base, "rel-Darwin-arm64")
    assert {output, 2} = pack(base, {"Darwin", "arm64"}, [rel, Path.join(base, "x"), "x"])
    assert output =~ "usage: package_release.sh"
  end

  # pass 89a (T16-F5): the archive does not carry the packing account, its
  # umask or extended attributes: root owns every entry, the folders and
  # executables are 0755, the other files 0644 and the cookie 0600.
  test "package_release.sh normalises the archive's owners and modes" do
    base = tmp_base()
    rel = fixture_release(Path.join(base, "rel"))
    xattr = System.find_executable("xattr")

    if match?({:unix, :darwin}, :os.type()) and xattr do
      {_, 0} = System.cmd(xattr, ["-w", "com.example.p89a", "x", Path.join(rel, "bin/ncode")])
    end

    out = Path.join(base, "out")
    {output, 0} = pack(base, {"Darwin", "arm64"}, [rel, out])
    assert output =~ "Packed "
    archive = Path.join(out, "ncode-1.0.0-darwin-arm64.tar.gz")
    {:ok, table} = :erl_tar.table(archive, [:compressed, :verbose])
    by_name = Map.new(table, fn entry -> {to_string(elem(entry, 0)), entry} end)

    executables =
      ~w(bin/ncode bin/swarm_code_cli bin/swarm-terminal-port erts-16.0.1/bin/beam.smp)

    assert map_size(by_name) >= 15

    for {name, entry} <- by_name do
      {_, type, _, _, mode, uid, gid} = entry
      member = String.replace_prefix(name, "ncode-1.0.0/", "")
      assert {uid, gid} == {0, 0}, name

      expected =
        cond do
          type == :directory or member in executables -> 0o755
          member == "releases/COOKIE" -> 0o600
          true -> 0o644
        end

      assert {name, Bitwise.band(mode, 0o7777)} == {name, expected}
    end

    assert Map.has_key?(by_name, "ncode-1.0.0/lib/ncode-1.0.0/ebin/ncode.beam")
    refute :zlib.gunzip(File.read!(archive)) =~ "xattr"
  end

  # pass 89a: a malformed start_erl.data, a missing helper, a linked cookie or
  # launcher, an OUT_DIR inside the release (also through a link), a folder at an
  # output name and a failing tool all end with 1 and publish nothing.
  test "package_release.sh refuses and publishes nothing" do
    base = tmp_base()
    arm = {"Darwin", "arm64"}
    v128 = "16.0.1 1.0.0-" <> String.duplicate("a", 115)
    128 = byte_size(v128)

    malformed = [
      "16.0.1 not-a-version",
      "16.0.1 1.0.0\njunk",
      "16.0.1 1.0.0 extra",
      "16.0.1 1.0.0-" <> String.duplicate("a", 120),
      "16.0.1 1.0.0" <> String.duplicate("\n", 117),
      # T16-F1: $(...) drops NUL bytes; the raw bytes are checked first.
      "16.0.1 1.0.0" <> :binary.copy(<<0>>, 117),
      "16.0.1 1.0.0" <> :binary.copy(<<0>>, 116),
      "16.0.1" <> <<0>> <> " 1.0.0",
      "16.0.1 1.0.0" <> <<0>>,
      "16.0.1 1.0.0\n\n",
      "16.0.1 1.0.0\r\n",
      v128 <> "a",
      v128 <> "\n"
    ]

    for {data, n} <- Enum.with_index(malformed) do
      rel = fixture_release(Path.join(base, "data-#{n}"))
      File.write!(Path.join(rel, "releases/start_erl.data"), data)
      out = Path.join(base, "data-out-#{n}")
      assert {output, 1} = pack(base, arm, [rel, out])
      assert output =~ "does not hold '<erts> <version>'", inspect(data)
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

    # T16-F4: a tar that cannot list the archive it made is a refusal too. A
    # failure after the stage was made removes it, and a pair an earlier run
    # published stays as it was.
    real_tar = System.find_executable("tar")
    list_fails = "#!/bin/sh\ncase \"$1\" in -tzf) exit 2 ;; esac\nexec #{real_tar} \"$@\"\n"

    for {tool, script, words} <- [
          {"tar", "#!/bin/sh\nexit 2\n", "tar could not pack"},
          {"tar", list_fails, "tar could not list #{name}"},
          {"sha256sum", "#!/bin/sh\nexit 2\n", "a step failed"}
        ],
        prior? <- [false, true] do
      out = Path.join(base, "failing-#{System.unique_integer([:positive])}")
      File.mkdir_p!(out)
      if prior?, do: put_prior(out, name)
      assert {output, 1} = pack(base, arm, [rel, out], [{tool, script}])
      assert output =~ words

      if prior? do
        assert_prior(out, name)
      else
        assert File.ls!(out) == []
      end
    end
  end

  # pass 89a (D28): an archive is named after the machine that packs it, so
  # the release's own executables must be built for that machine, and the
  # runtime start_erl.data names must be in it.
  test "package_release.sh refuses a release for another target or without its runtime" do
    base = tmp_base()
    arm = {"Darwin", "arm64"}

    for {label, uname, target, change, words} <- [
          {"linux-on-mac", arm, "linux-x86_64", nil,
           "bin/swarm-terminal-port is not a darwin-arm64 executable"},
          {"mac-on-linux", {"Linux", "aarch64"}, "darwin-arm64", nil,
           "bin/swarm-terminal-port is not a linux-arm64 executable"},
          {"x86-on-arm", {"Linux", "aarch64"}, "linux-x86_64", nil,
           "bin/swarm-terminal-port is not a linux-arm64 executable"},
          {"universal", arm, "universal", nil,
           "bin/swarm-terminal-port is not a darwin-arm64 executable"},
          {"mixed", arm, "darwin-arm64",
           {:write, "erts-16.0.1/bin/beam.smp", @headers["linux-arm64"]},
           "erts-16.0.1/bin/beam.smp is not a darwin-arm64 executable"},
          {"no-beam", arm, "darwin-arm64", {:rm, "erts-16.0.1/bin/beam.smp"},
           "erts-16.0.1/bin/beam.smp is not an executable file"},
          {"no-lib", arm, "darwin-arm64", {:rm, "lib"}, "/lib is not a folder"},
          {"no-boot", arm, "darwin-arm64", {:rm, "releases/1.0.0/start.boot"},
           "releases/1.0.0/start.boot is not a readable regular file"},
          {"other-erts", arm, "darwin-arm64", {:write, "releases/start_erl.data", "16.0.2 1.0.0"},
           "erts-16.0.2 is not a folder"}
        ] do
      rel = fixture_release(Path.join(base, label), target)

      case change do
        {:write, path, bytes} -> File.write!(Path.join(rel, path), bytes)
        {:rm, path} -> File.rm_rf!(Path.join(rel, path))
        nil -> :ok
      end

      out = Path.join(base, label <> "-out")
      assert {output, 1} = pack(base, uname, [rel, out])
      assert output =~ words, label
      refute File.exists?(out)
    end
  end

  # pass 89a: at most 128 bytes and one final LF are taken: Mix's own bytes,
  # one LF after them, and a value of exactly 128 bytes all pack.
  test "package_release.sh accepts a start_erl.data of up to 128 bytes and one final LF" do
    base = tmp_base()
    v128 = "16.0.1 1.0.0-" <> String.duplicate("a", 115)
    v127 = "16.0.1 1.0.0-" <> String.duplicate("a", 114)

    cases = [
      {"16.0.1 1.0.0\n", "1.0.0"},
      {v128, "1.0.0-" <> String.duplicate("a", 115)},
      {v127 <> "\n", "1.0.0-" <> String.duplicate("a", 114)}
    ]

    for {{data, version}, n} <- Enum.with_index(cases) do
      assert byte_size(data) in [13, 128]
      rel = fixture_release(Path.join(base, "rel-#{n}"), "darwin-arm64", version)
      File.write!(Path.join(rel, "releases/start_erl.data"), data)
      out = Path.join(base, "out-#{n}")
      name = "ncode-#{version}-darwin-arm64.tar.gz"
      {output, code} = pack(base, {"Darwin", "arm64"}, [rel, out])
      assert code == 0, output
      assert Enum.sort(File.ls!(out)) == [name, name <> ".sha256"]
      line = "#{sha256(Path.join(out, name))}  #{name}\n"
      assert File.read!(Path.join(out, name <> ".sha256")) == line
    end
  end

  # pass 89a (T16-F2): the checkout, RELEASE_DIR and OUT_DIR are the folders
  # asked for: a relative call under CDPATH=. still finds the default release
  # and folder, and a name that ends in a newline is never its sibling.
  test "package_release.sh resolves its folders exactly" do
    base = tmp_base()
    arm = {"Darwin", "arm64"}
    name = "ncode-1.0.0-darwin-arm64.tar.gz"

    repo = checkout(Path.join(base, "repo"))
    {output, code} = relative_pack(base, repo, [{"CDPATH", "."}])
    assert code == 0, output
    package = Path.join(repo, "_build/package")
    assert Enum.sort(File.ls!(package)) == [name, name <> ".sha256"]

    File.mkdir_p!(Path.join(base, "nl/repo"))
    repo_nl = checkout(Path.join(base, "nl/repo\n"))
    {output, code} = relative_pack(base, repo_nl, [{"CDPATH", nil}])
    assert code == 0, output
    assert Enum.sort(File.ls!(Path.join(repo_nl, "_build/package"))) == [name, name <> ".sha256"]
    assert File.ls!(Path.join(base, "nl/repo")) == []

    rel = fixture_release(Path.join(base, "rel"))
    plain = Path.join(base, "out")
    File.mkdir_p!(plain)
    put_prior(plain, name)
    out_nl = Path.join(base, "out\n")
    File.mkdir_p!(out_nl)
    {output, code} = pack(base, arm, [rel, out_nl])
    assert code == 0, output
    assert Enum.sort(File.ls!(out_nl)) == [name, name <> ".sha256"]
    assert_prior(plain, name)

    fixture_release(Path.join(base, "src"), "darwin-arm64", "9.9.9")
    src_nl = fixture_release(Path.join(base, "src\n"))
    out = Path.join(base, "src-out")
    {output, code} = pack(base, arm, [src_nl, out])
    assert code == 0, output
    assert Enum.sort(File.ls!(out)) == [name, name <> ".sha256"]
  end

  # pass 89a (T16-F2): build_release.sh finds its checkout the same way. A
  # relative call under CDPATH=. and a checkout whose name ends in a newline
  # both reach the checkout's own port check: a stub here, which records where
  # it ran and stops the build before anything is built.
  test "build_release.sh resolves its checkout exactly" do
    base = tmp_base()
    File.mkdir_p!(Path.join(base, "nl/repo/scripts/dev"))
    {physical, 0} = System.cmd("/bin/pwd", ["-P"], cd: base)
    physical = String.trim_trailing(physical, "\n")

    for {repo, cdpath} <- [{"repo", "."}, {"nl/repo\n", nil}] do
      dev = Path.join([base, repo, "scripts/dev"])
      File.mkdir_p!(dev)
      File.cp!(@script, Path.join(dev, "build_release.sh"))
      File.chmod!(Path.join(dev, "build_release.sh"), 0o755)

      executable(
        Path.join(dev, "check_terminal_port.sh"),
        "#!/bin/sh\npwd -P >\"$P89A_MARK\"\nexit 1\n"
      )

      mark = Path.join(base, "mark")
      File.rm_rf!(mark)

      {output, code} =
        System.cmd("/bin/bash", ["-c", "scripts/dev/build_release.sh"],
          cd: Path.join(base, repo),
          env: [{"CDPATH", cdpath}, {"NCODE_ALLOW_DRIFT", "1"}, {"P89A_MARK", mark}],
          stderr_to_stdout: true
        )

      assert code == 1, output
      assert File.read(mark) == {:ok, physical <> "/" <> repo <> "\n"}, output
    end
  end

  test "the terminal build isolates CI Cargo proxies but keeps its target in the checkout" do
    base = tmp_base()
    repo = Path.join(base, "checkout")
    dev = Path.join(repo, "scripts/dev")
    File.mkdir_p!(dev)
    File.cp!(@check, Path.join(dev, "check_terminal_port.sh"))
    File.write!(Path.join(repo, ".tool-versions"), "rust 1.101.0\n")
    {physical, 0} = System.cmd("/bin/pwd", ["-P"], cd: repo)
    root = String.trim_trailing(physical, "\n")
    runner = Path.join(base, "runner temp")

    stubs = [
      {"mise", "#!/bin/sh\ncommand -v cargo\n"},
      {"cargo",
       ~S"""
       #!/bin/sh
       printf '%s\n%s\n' "$CARGO_HOME" "$CARGO_TARGET_DIR"
       exit 42
       """}
    ]

    path = stub_env(base, {"Linux", "x86_64"}, stubs)

    for {ci, home} <- [{"true", runner}, {nil, root <> "/_build"}] do
      assert {out, 42} =
               System.cmd("/bin/bash", ["scripts/dev/check_terminal_port.sh"],
                 cd: repo,
                 env: path ++ [{"GITHUB_ACTIONS", ci}, {"RUNNER_TEMP", runner}],
                 stderr_to_stdout: true
               )

      assert String.split(out, "\n", trim: true) == [
               Path.join(home, "ratatui-port-cargo"),
               Path.join(root, "_build/terminal-port")
             ]
    end
  end

  # pass 89a (T16-F2, packaging r2): the port check finds its checkout the same
  # way, so the release chain builds and checks the port of the checkout it
  # copies from. Copies of the real check and build scripts run in a scratch
  # checkout, the check alone and called by build_release.sh, under CDPATH=.
  # and in a checkout whose name ends in a newline beside a sibling. A `mise`
  # first on PATH records where it ran and stops the check before any cargo.
  test "check_terminal_port.sh resolves its checkout exactly, alone and in the release build" do
    base = tmp_base()
    File.mkdir_p!(Path.join(base, "nl/repo"))
    {physical, 0} = System.cmd("/bin/pwd", ["-P"], cd: base)
    physical = String.trim_trailing(physical, "\n")
    mark = Path.join(base, "mark")
    mise = {"mise", "#!/bin/sh\npwd -P >\"$P89A_MARK\"\nexit 1\n"}
    path = stub_env(base, {"Darwin", "arm64"}, [mise])

    for {repo, cdpath} <- [{"repo", "."}, {"nl/repo\n", nil}],
        command <- ["scripts/dev/check_terminal_port.sh", "scripts/dev/build_release.sh"] do
      dev = Path.join([base, repo, "scripts/dev"])
      File.mkdir_p!(dev)

      for {name, source} <- [{"check_terminal_port.sh", @check}, {"build_release.sh", @script}] do
        File.cp!(source, Path.join(dev, name))
        File.chmod!(Path.join(dev, name), 0o755)
      end

      File.rm_rf!(mark)

      {output, code} =
        System.cmd("/bin/bash", ["-c", command],
          cd: Path.join(base, repo),
          env: path ++ [{"CDPATH", cdpath}, {"NCODE_ALLOW_DRIFT", "1"}, {"P89A_MARK", mark}],
          stderr_to_stdout: true
        )

      assert code == 1, "#{command} in #{inspect(repo)}: #{output}"

      assert File.read(mark) == {:ok, physical <> "/" <> repo <> "\n"},
             "#{command} in #{inspect(repo)}: #{output}"

      assert File.ls!(Path.join(base, "nl/repo")) == []
    end
  end

  # pass 89a (T16-F2, packaging r2): install.sh builds and installs the release
  # of its own checkout. A relative call under CDPATH=. and a checkout whose
  # name ends in a newline, beside a sibling with a release of its own, both
  # run the checkout's build_release.sh (a stub that records the path it was
  # called by) and install the checkout's release into a scratch prefix.
  test "install.sh builds and installs the release of its own checkout" do
    base = tmp_base()
    mark = Path.join(base, "mark")

    for repo <- ["nl/repo", "repo", "nl/repo\n"] do
      scripts = Path.join([base, repo, "scripts"])
      File.mkdir_p!(Path.join(scripts, "dev"))
      File.cp!(@install, Path.join(scripts, "install.sh"))
      File.chmod!(Path.join(scripts, "install.sh"), 0o755)

      executable(
        Path.join(scripts, "dev/build_release.sh"),
        "#!/bin/sh\nprintf '%s' \"$0\" >\"$P89A_MARK\"\n"
      )

      rel = Path.join([base, repo, "_build/prod/rel/swarm_code_cli"])
      File.mkdir_p!(Path.join(rel, "bin"))
      File.mkdir_p!(Path.join(rel, "releases"))
      executable(Path.join(rel, "bin/ncode"), "#!/bin/sh\n# #{inspect(repo)}\n")
      File.write!(Path.join(rel, "releases/COOKIE"), "cookie")
    end

    {physical, 0} = System.cmd("/bin/pwd", ["-P"], cd: base)
    physical = String.trim_trailing(physical, "\n")

    for {{repo, cdpath}, n} <- Enum.with_index([{"repo", "."}, {"nl/repo\n", nil}]) do
      prefix = Path.join(base, "prefix-#{n}")
      File.rm_rf!(mark)

      {output, code} =
        System.cmd("/bin/bash", ["-c", "scripts/install.sh"],
          cd: Path.join(base, repo),
          env: [
            {"CDPATH", cdpath},
            {"NCODE_PREFIX", prefix},
            {"SWARMCODE_PREFIX", nil},
            {"HOME", Path.join(base, "home")},
            {"P89A_MARK", mark}
          ],
          stderr_to_stdout: true
        )

      assert code == 0, "#{inspect(repo)}: #{output}"
      build = physical <> "/" <> repo <> "/scripts/dev/build_release.sh"
      assert File.read(mark) == {:ok, build}, "#{inspect(repo)}: #{output}"
      share = Path.join(prefix, "share/ncode")
      assert File.read!(Path.join(share, "bin/ncode")) == "#!/bin/sh\n# #{inspect(repo)}\n"
      assert Bitwise.band(File.stat!(Path.join(share, "releases/COOKIE")).mode, 0o777) == 0o600
      assert File.read!(Path.join(prefix, "bin/ncode")) =~ ~s(exec "#{share}/bin/ncode" "$@")
    end
  end

  # pass 89a (T16-F2, packaging r3): build_release.sh rebuilds the native
  # helpers in its own checkout's daemon folder, never in the one an exported
  # CDPATH names. A copy runs in a scratch checkout (a port check stub that
  # passes, the port and provider loader it copies) with CDPATH naming a
  # sibling root that has an apps/swarm_code_daemon of its own. A `mise` first
  # on PATH records where it ran, leaves a file there and stops the build
  # before `mix release`; the overlay copies are removed on the way out.
  test "build_release.sh rebuilds the native helpers of its own checkout" do
    base = tmp_base()
    sibling = Path.join(base, "other")
    File.mkdir_p!(Path.join(sibling, "apps/swarm_code_daemon"))
    {physical, 0} = System.cmd("/bin/pwd", ["-P"], cd: base)
    physical = String.trim_trailing(physical, "\n")
    mark = Path.join(base, "mark")
    mise = {"mise", "#!/bin/sh\npwd -P >\"$P89A_MARK\"\n: >p89a-ran\nexit 1\n"}
    path = stub_env(base, {"Darwin", "arm64"}, [mise])

    for repo <- ["repo", "nl/repo\n"] do
      root = Path.join(base, repo)
      dev = Path.join(root, "scripts/dev")
      port = Path.join(root, "_build/terminal-port/release")
      File.mkdir_p!(dev)
      File.mkdir_p!(port)
      File.mkdir_p!(Path.join(root, "apps/swarm_code_daemon"))
      File.cp!(@script, Path.join(dev, "build_release.sh"))
      File.chmod!(Path.join(dev, "build_release.sh"), 0o755)
      executable(Path.join(dev, "check_terminal_port.sh"), "#!/bin/sh\nexit 0\n")
      File.write!(Path.join(dev, "load_provider_env.sh"), "# provider env\n")
      executable(Path.join(port, "swarm-terminal-port"), "port")
      File.rm_rf!(mark)

      {output, code} =
        System.cmd("/bin/bash", ["-c", "scripts/dev/build_release.sh"],
          cd: root,
          env: path ++ [{"CDPATH", sibling}, {"NCODE_ALLOW_DRIFT", "1"}, {"P89A_MARK", mark}],
          stderr_to_stdout: true
        )

      assert code == 1, "#{inspect(repo)}: #{output}"
      daemon = physical <> "/" <> repo <> "/apps/swarm_code_daemon"
      assert File.read(mark) == {:ok, daemon <> "\n"}, "#{inspect(repo)}: #{output}"
      assert File.ls!(Path.join(root, "apps/swarm_code_daemon")) == ["p89a-ran"]
      assert File.ls!(Path.join(sibling, "apps/swarm_code_daemon")) == []
      assert File.ls!(Path.join(root, "rel/overlays/bin")) == []
    end
  end

  # pass 89a (packaging r3): install.sh installs `_build/prod`, so it builds
  # that release whatever MIX_ENV the shell exports (build_release.sh honours
  # an exported MIX_ENV and writes `_build/$MIX_ENV/rel`). Beside a stale prod
  # release, the build stub writes the release of the env it was given (prod
  # when none, as build_release.sh does) and records that env.
  test "install.sh builds the prod release it installs under any exported MIX_ENV" do
    base = tmp_base()
    root = Path.join(base, "repo")
    scripts = Path.join(root, "scripts")
    File.mkdir_p!(Path.join(scripts, "dev"))
    File.cp!(@install, Path.join(scripts, "install.sh"))
    File.chmod!(Path.join(scripts, "install.sh"), 0o755)
    mark = Path.join(base, "mark")

    executable(Path.join(scripts, "dev/build_release.sh"), """
    #!/bin/sh
    env="${MIX_ENV:-prod}"
    printf '%s' "$env" >"$P89A_MARK"
    rel="$P89A_ROOT/_build/$env/rel/swarm_code_cli"
    mkdir -p "$rel/bin" "$rel/releases"
    printf '#!/bin/sh\\n# built %s\\n' "$env" >"$rel/bin/ncode"
    chmod 0755 "$rel/bin/ncode"
    printf cookie >"$rel/releases/COOKIE"
    """)

    for env <- ["dev", "test", nil] do
      stale = Path.join(root, "_build/prod/rel/swarm_code_cli")
      File.rm_rf!(Path.join(root, "_build"))
      File.mkdir_p!(Path.join(stale, "bin"))
      File.mkdir_p!(Path.join(stale, "releases"))
      executable(Path.join(stale, "bin/ncode"), "#!/bin/sh\n# stale\n")
      File.write!(Path.join(stale, "releases/COOKIE"), "cookie")
      prefix = Path.join(base, "prefix-#{env || "unset"}")
      File.rm_rf!(mark)

      {output, code} =
        System.cmd("/bin/bash", ["-c", "scripts/install.sh"],
          cd: root,
          env: [
            {"MIX_ENV", env},
            {"CDPATH", nil},
            {"NCODE_PREFIX", prefix},
            {"SWARMCODE_PREFIX", nil},
            {"HOME", Path.join(base, "home")},
            {"P89A_MARK", mark},
            {"P89A_ROOT", root}
          ],
          stderr_to_stdout: true
        )

      assert code == 0, "MIX_ENV=#{inspect(env)}: #{output}"
      assert File.read(mark) == {:ok, "prod"}, "MIX_ENV=#{inspect(env)}: #{output}"
      assert File.ls!(Path.join(root, "_build")) == ["prod"]
      installed = Path.join(prefix, "share/ncode/bin/ncode")
      assert File.read!(installed) == "#!/bin/sh\n# built prod\n", "MIX_ENV=#{inspect(env)}"
    end
  end

  # pass 89a (residuals, packaging 2 item g): the overlay copies are removed
  # on every way out, by a trap set before the first copy (Git tracks
  # rel/overlays/bin and does not ignore the copies). A copy of the script in
  # a scratch checkout (a port check stub that passes, the port it copies)
  # fails at its second copy when the provider loader is missing and leaves
  # nothing in rel/overlays/bin; with the loader there, a TERM that reaches
  # the script while `mix release` runs (a `mise` stub writes the cookie,
  # then sends TERM to its parent) ends the build with 143, the overlays
  # removed, never "Release ready".
  test "build_release.sh removes its overlay copies on every way out" do
    first_copy = index_of(~r{^cp -- .*"\$overlay_root/bin/})
    assert is_integer(first_copy)

    for trap <- ["trap cleanup_overlay EXIT", "trap 'exit 130' INT", "trap 'exit 143' TERM"] do
      at = index_of(~r/^#{Regex.escape(trap)}$/)
      assert is_integer(at) and at < first_copy, trap
    end

    base = tmp_base()
    mark = Path.join(base, "mark")

    mise =
      {"mise",
       """
       #!/bin/sh
       case "$*" in
         *"mix release"*)
           mkdir -p "_build/$MIX_ENV/rel/swarm_code_cli/releases"
           printf cookie >"_build/$MIX_ENV/rel/swarm_code_cli/releases/COOKIE"
           printf ' release' >>"$P89A_MARK"
           kill -TERM "$PPID"
           ;;
         *) printf ' helpers' >>"$P89A_MARK" ;;
       esac
       exit 0
       """}

    path = stub_env(base, {"Darwin", "arm64"}, [mise])

    for {label, loader?, code, ran} <- [
          {"no-loader", false, 1, {:error, :enoent}},
          {"term", true, 143, {:ok, " helpers release"}}
        ] do
      root = Path.join(base, label)
      dev = Path.join(root, "scripts/dev")
      port = Path.join(root, "_build/terminal-port/release")
      File.mkdir_p!(dev)
      File.mkdir_p!(port)
      File.mkdir_p!(Path.join(root, "apps/swarm_code_daemon"))
      File.cp!(@script, Path.join(dev, "build_release.sh"))
      File.chmod!(Path.join(dev, "build_release.sh"), 0o755)
      executable(Path.join(dev, "check_terminal_port.sh"), "#!/bin/sh\nexit 0\n")
      if loader?, do: File.write!(Path.join(dev, "load_provider_env.sh"), "# provider env\n")
      executable(Path.join(port, "swarm-terminal-port"), "port")
      File.rm_rf!(mark)

      {output, status} =
        System.cmd("/bin/bash", ["-c", "scripts/dev/build_release.sh"],
          cd: root,
          env:
            path ++
              [
                {"CDPATH", nil},
                {"MIX_ENV", "prod"},
                {"NCODE_ALLOW_DRIFT", "1"},
                {"P89A_MARK", mark}
              ],
          stderr_to_stdout: true
        )

      assert status == code, "#{label}: #{output}"
      assert File.read(mark) == ran, "#{label}: #{output}"
      assert File.ls!(Path.join(root, "rel/overlays/bin")) == [], "#{label}: #{output}"
      refute output =~ "Release ready", label
    end
  end

  # pass 89a (residuals, packaging 2 item g): install.sh makes the new copy
  # beside the install and swaps it in only once it is whole. A copy that
  # fails (a file it cannot read), a release without its cookie and a swap
  # that fails (an `mv` first on PATH refuses to rename the new copy) each
  # end non-zero with the previous install exactly as it was (the same
  # entries, inodes, modes and bytes), no shim written and nothing left
  # beside it. A good release then replaces it whole, in the mode mkdir
  # gives under the shell's umask.
  test "install.sh keeps the previous install until the new copy is whole" do
    base = tmp_base()
    root = Path.join(base, "repo")
    scripts = Path.join(root, "scripts")
    File.mkdir_p!(Path.join(scripts, "dev"))
    File.cp!(@install, Path.join(scripts, "install.sh"))
    File.chmod!(Path.join(scripts, "install.sh"), 0o755)
    executable(Path.join(scripts, "dev/build_release.sh"), "#!/bin/sh\nexit 0\n")
    rel = Path.join(root, "_build/prod/rel/swarm_code_cli")
    prefix = Path.join(base, "prefix")
    share = Path.join(prefix, "share/ncode")

    File.mkdir_p!(Path.join(share, "bin"))
    File.mkdir_p!(Path.join(share, "releases"))
    File.mkdir_p!(Path.join(prefix, "bin"))
    executable(Path.join(share, "bin/ncode"), "#!/bin/sh\n# previous\n")
    File.write!(Path.join(share, "releases/COOKIE"), "previous cookie")
    File.chmod!(Path.join(share, "releases/COOKIE"), 0o600)
    File.write!(Path.join(share, "previous-only"), "kept")
    previous = tree(share)

    release = fn change ->
      File.rm_rf!(rel)
      File.mkdir_p!(Path.join(rel, "bin"))
      File.mkdir_p!(Path.join(rel, "releases"))
      File.mkdir_p!(Path.join(rel, "lib"))
      executable(Path.join(rel, "bin/ncode"), "#!/bin/sh\n# new\n")
      File.write!(Path.join(rel, "releases/COOKIE"), "cookie")
      File.write!(Path.join(rel, "lib/app.beam"), "beam")
      change.()
    end

    real_mv = System.find_executable("mv")

    mv =
      {"mv", "#!/bin/sh\ncase \"$*\" in *.ncode-new.*) exit 1 ;; esac\nexec #{real_mv} \"$@\"\n"}

    install = fn stubs ->
      System.cmd("/bin/bash", ["-c", "umask 022; scripts/install.sh"],
        cd: root,
        env:
          stub_env(base, {"Darwin", "arm64"}, stubs) ++
            [
              {"CDPATH", nil},
              {"MIX_ENV", nil},
              {"NCODE_PREFIX", prefix},
              {"SWARMCODE_PREFIX", nil},
              {"HOME", Path.join(base, "home")}
            ],
        stderr_to_stdout: true
      )
    end

    unreadable = fn ->
      File.write!(Path.join(rel, "lib/unreadable.beam"), "beam")
      File.chmod!(Path.join(rel, "lib/unreadable.beam"), 0o000)
    end

    for {label, change, stubs} <- [
          {"a file it cannot read", unreadable, []},
          {"no cookie", fn -> File.rm!(Path.join(rel, "releases/COOKIE")) end, []},
          {"the swap fails", fn -> :ok end, [mv]}
        ] do
      release.(change)
      {output, status} = install.(stubs)
      assert status != 0, "#{label}: #{output}"
      assert tree(share) == previous, "#{label}: #{output}"
      assert File.ls!(Path.join(prefix, "share")) == ["ncode"], "#{label}: #{output}"
      assert File.ls!(Path.join(prefix, "bin")) == [], label
    end

    release.(fn -> :ok end)
    {output, 0} = install.([])
    assert output =~ "Installed ncode"
    assert File.read!(Path.join(share, "bin/ncode")) == "#!/bin/sh\n# new\n"
    assert File.read!(Path.join(share, "lib/app.beam")) == "beam"
    refute File.exists?(Path.join(share, "previous-only"))
    assert File.ls!(Path.join(prefix, "share")) == ["ncode"]
    assert Bitwise.band(File.stat!(share).mode, 0o777) == 0o755
    assert Bitwise.band(File.stat!(Path.join(share, "releases/COOKIE")).mode, 0o777) == 0o600
    assert File.read!(Path.join(prefix, "bin/ncode")) =~ ~s(exec "#{share}/bin/ncode" "$@")
  end

  # The entries under `dir` (and `dir` itself as "."): type, mode, inode and
  # the bytes of each regular file.
  defp tree(dir) do
    [dir | Path.wildcard(Path.join(dir, "**"), match_dot: true)]
    |> Map.new(fn path ->
      stat = File.lstat!(path)
      bytes = if stat.type == :regular, do: File.read!(path)
      name = if path == dir, do: ".", else: Path.relative_to(path, dir)
      {name, {stat.type, Bitwise.band(stat.mode, 0o7777), stat.inode, bytes}}
    end)
  end

  defp tmp_base do
    base = Path.join(System.tmp_dir!(), "p89pkg-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(base) end)
    base
  end

  defp sha256(path), do: :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)

  # pass 89a: a release tree as build_release.sh leaves it, with Mix's exact
  # start_erl.data bytes (no final newline, Mix.Release.make_start_erl/2), its
  # ERTS and boot file, native executables built for `target`, and an
  # application file and folder that only their owner may read.
  defp fixture_release(rel, target \\ "darwin-arm64", version \\ "1.0.0") do
    for dir <- ["bin", "releases/#{version}", "erts-16.0.1/bin", "lib/ncode-#{version}/ebin"] do
      File.mkdir_p!(Path.join(rel, dir))
    end

    ebin = Path.join(rel, "lib/ncode-#{version}/ebin")

    File.write!(Path.join(rel, "releases/start_erl.data"), "16.0.1 #{version}")
    File.write!(Path.join(rel, "releases/#{version}/start.boot"), "boot")
    File.write!(Path.join(rel, "releases/COOKIE"), "cookie")
    File.chmod!(Path.join(rel, "releases/COOKIE"), 0o644)
    File.write!(Path.join(rel, "bin/load_provider_env.sh"), "# provider env\n")
    File.write!(Path.join(ebin, "ncode.beam"), "beam")
    File.chmod!(Path.join(ebin, "ncode.beam"), 0o600)
    File.chmod!(ebin, 0o700)

    for name <- ["ncode", "swarm_code_cli"] do
      executable(Path.join(rel, "bin/" <> name), "#!/bin/sh\n# #{name}\n")
    end

    executable(
      Path.join(rel, "bin/swarm-terminal-port"),
      @headers[target] <> "# swarm-terminal-port\n"
    )

    executable(Path.join(rel, "erts-16.0.1/bin/beam.smp"), @headers[target] <> "# beam.smp\n")
    rel
  end

  defp executable(path, bytes) do
    File.write!(path, bytes)
    File.chmod!(path, 0o755)
  end

  # pass 89a: a scratch checkout holding a copy of the packer and the default
  # release, `_build/prod/rel/swarm_code_cli`.
  defp checkout(repo) do
    File.mkdir_p!(Path.join(repo, "scripts/dev"))
    File.cp!(@package, Path.join(repo, "scripts/dev/package_release.sh"))
    File.chmod!(Path.join(repo, "scripts/dev/package_release.sh"), 0o755)
    fixture_release(Path.join(repo, "_build/prod/rel/swarm_code_cli"))
    repo
  end

  # pass 89a: the packer called by a relative path from its checkout, with no
  # arguments, as the CI's bash step and T20 call it. A plain command, not
  # `exec`: bash runs an exec'd path as an absolute one, which never reaches
  # CDPATH.
  defp relative_pack(base, repo, env) do
    System.cmd("/bin/bash", ["-c", "scripts/dev/package_release.sh"],
      cd: repo,
      env: stub_env(base, {"Darwin", "arm64"}, []) ++ [{"MIX_ENV", "prod"} | env],
      stderr_to_stdout: true
    )
  end

  defp put_prior(out, name) do
    File.write!(Path.join(out, name), "prior archive")
    File.write!(Path.join(out, name <> ".sha256"), "prior sum\n")
  end

  defp assert_prior(out, name) do
    assert Enum.sort(File.ls!(out)) == [name, name <> ".sha256"]
    assert File.read!(Path.join(out, name)) == "prior archive"
    assert File.read!(Path.join(out, name <> ".sha256")) == "prior sum\n"
  end

  # pass 89a: runs package_release.sh itself, with a uname first on the child's
  # PATH that answers `system` to -s and `machine` to -m, and any other stub
  # programs given as {name, script}.
  defp pack(base, uname, args, stubs \\ []) do
    System.cmd(@package, args, env: stub_env(base, uname, stubs), stderr_to_stdout: true)
  end

  defp stub_env(base, {system, machine}, stubs) do
    dir = Path.join(base, "stub-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    uname = "#!/bin/sh\ncase \"$1\" in -s) echo #{system} ;; -m) echo #{machine} ;; esac\n"

    for {name, script} <- [{"uname", uname} | stubs] do
      File.write!(Path.join(dir, name), script)
      File.chmod!(Path.join(dir, name), 0o755)
    end

    [{"PATH", dir <> ":" <> System.get_env("PATH", "")}]
  end
end
