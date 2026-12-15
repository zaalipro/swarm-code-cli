defmodule SwarmCodeCLI.Entry.Pass89aCiScriptsTest do
  # pass 89a, ci lane: the release workflow's helpers in scripts/ci, run as the
  # workflow and the serve smoke run them (the smoke's functions by sourcing
  # serve_smoke.sh). T17-F1 bounded's owned process group, F2 the sums check,
  # F3 the forwarding markers, F4 pty_run's writes, F5 bridge_signal's one
  # sentence, F8 the proxy's lifetime, D25 cleanup's settle, D28 the unpacked
  # archive. Nothing here runs a release, a network call or the real HOME.
  use ExUnit.Case, async: true

  @ci Path.expand("../../../../../scripts/ci", __DIR__)
  @smoke Path.join(@ci, "serve_smoke.sh")
  @package Path.expand("../../../../../scripts/dev/package_release.sh", __DIR__)
  @darwin_arm64 <<0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0, 0, 1, 0::96>>

  defp tmp_base do
    base = Path.join(System.tmp_dir!(), "p89ci-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    base
  end

  # bash with serve_smoke.sh sourced as its checks source it: $0 is not the
  # script (else its direct-run guard would run the smoke), $smoke_file is,
  # and $1... are the args.
  defp sourced(script, args \\ []) do
    System.cmd(
      "bash",
      [
        "-c",
        ~s(smoke_file=$1; shift; source "$smoke_file"\n) <> script,
        "harness",
        @smoke | args
      ],
      stderr_to_stdout: true
    )
  end

  defp python(code, args, opts \\ []) do
    System.cmd("python3", ["-I", "-c", code | args], [stderr_to_stdout: true] ++ opts)
  end

  defp script(name), do: Path.join(@ci, name)

  defp elapsed_ms(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {result, System.monotonic_time(:millisecond) - started}
  end

  # A process that survives `bounded` is killed here for hygiene, and the
  # line says whether it had to be.
  @child_gone ~S"""
  child=$(cat "$1")
  gone=no
  for _ in $(seq 1 100); do
    if ! kill -0 "$child" 2>/dev/null; then gone=yes; break; fi
    sleep 0.05
  done
  if [[ $gone == no ]]; then kill -KILL "$child" 2>/dev/null || true; fi
  echo "code=$code child_gone=$gone"
  """

  describe "bounded (T17-F1)" do
    test "a command that ends in time gives its own status, 128 + N after a signal" do
      assert {"code=7\n", 0} = sourced(~S{bounded 5 bash -c "exit 7" || echo "code=$?"})
      assert {"code=143\n", 0} = sourced(~S{bounded 5 bash -c 'kill -TERM $$' || echo "code=$?"})
      assert {"code=0\n", 0} = sourced(~S{bounded 5 true; echo "code=$?"})
    end

    test "out of time is 124: a TERM-ignoring command is killed after the grace, a TERM handler's exit 0 is still 124" do
      {{out, 0}, ms} =
        elapsed_ms(fn ->
          sourced(~S{bounded 1 bash -c 'trap "" TERM; exec sleep 30' || echo "code=$?"})
        end)

      assert out == "code=124\n"
      assert ms >= 10_000 and ms < 25_000, "took #{ms} ms"

      # The group's TERM also reaches the loop's sleep, which bash may report
      # on stderr before its trap exits 0; the status is still 124.
      assert {out, 0} =
               sourced(
                 ~S{bounded 1 bash -c 'trap "exit 0" TERM; while :; do sleep 0.1; done' || echo "code=$?"}
               )

      assert String.ends_with?(out, "code=124\n"), out
    end

    # The finding's case: a wrapper (ncode update runs its preflight VM as a
    # child) that dies on TERM while its child ignores it. The child is in the
    # command's group, which gets KILL while the wrapper is still unreaped.
    test "a wrapper's TERM-ignoring child ends with the timed-out command" do
      base = tmp_base()
      pidfile = Path.join(base, "child.pid")

      body =
        ~S"""
        code=0
        bounded 1 bash -c '(trap "" TERM; echo $BASHPID >"$1"; exec sleep 300); exit 0' wrap "$1" || code=$?
        """ <> @child_gone

      assert {out, 0} = sourced(body, [pidfile])
      assert out == "code=124 child_gone=yes\n"
    end

    # Once the command was reaped nothing is signalled: what an ended command
    # left in its group gets no signal from bounded (cleanup settles it).
    test "a command that ended in time is only reaped, never signalled afterwards" do
      base = tmp_base()
      pidfile = Path.join(base, "left.pid")

      body = ~S"""
      code=0
      bounded 5 bash -c 'sleep 300 & echo $! >"$1"' wrap "$1" || code=$?
      child=$(cat "$1")
      if kill -0 "$child" 2>/dev/null; then alive=yes; kill -KILL "$child"; else alive=no; fi
      echo "code=$code left_alive=$alive"
      """

      assert {"code=0 left_alive=yes\n", 0} = sourced(body, [pidfile])
    end

    test "bounded.py signalled ends the command's group first and exits 128 + N" do
      base = tmp_base()
      pidfile = Path.join(base, "child.pid")

      body =
        ~S"""
        python3 -I "$(dirname -- "$smoke_file")/bounded.py" 60 \
          bash -c '(trap "" TERM; echo $BASHPID >"$1"; exec sleep 300); exit 0' wrap "$1" &
        helper=$!
        for _ in $(seq 1 200); do [[ -s $1 ]] && break; sleep 0.05; done
        kill -TERM "$helper"
        code=0
        wait "$helper" || code=$?
        """ <> @child_gone

      assert {"code=143 child_gone=yes\n", 0} = sourced(body, [pidfile])
    end

    test "bounded.py usage and a command that cannot start" do
      assert {"usage: bounded.py SECONDS CMD [ARG...]\n", 2} =
               System.cmd("python3", ["-I", script("bounded.py"), "5"], stderr_to_stdout: true)

      assert {_, 2} =
               System.cmd("python3", ["-I", script("bounded.py"), "0", "true"],
                 stderr_to_stdout: true
               )

      assert {"bounded.py: could not start /nonexistent-ncode-ci\n", 127} =
               System.cmd("python3", ["-I", script("bounded.py"), "5", "/nonexistent-ncode-ci"],
                 stderr_to_stdout: true
               )
    end
  end

  describe "pty_run.py" do
    test "statuses: its own, 128 + N, 127, the deadline's 124 and usage" do
      pty = script("pty_run.py")
      env = [{"PTY_RUN_DEADLINE_S", nil}]

      assert {out, 7} =
               System.cmd("python3", ["-I", pty, "bash", "-c", "printf pty-ok; exit 7"], env: env)

      assert out =~ "pty-ok"

      assert {_, 143} =
               System.cmd("python3", ["-I", pty, "bash", "-c", "kill -TERM $$"], env: env)

      assert {_, 127} = System.cmd("python3", ["-I", pty, "/nonexistent-cmd"], env: env)

      {{out, code}, ms} =
        elapsed_ms(fn ->
          System.cmd("python3", ["-I", pty, "sleep", "30"],
            env: [{"PTY_RUN_DEADLINE_S", "1"}],
            stderr_to_stdout: true
          )
        end)

      assert {code, out} == {124, "pty_run.py: the command ran past 1 s\n"}
      assert ms < 10_000, "took #{ms} ms"
      assert {_, 2} = System.cmd("python3", ["-I", pty], stderr_to_stdout: true)
    end

    # T17-F4: a reader that keeps stdout open without draining it. The noisy
    # command fills the pipe; pty_run must still end at its deadline with 124
    # and leave no command behind, whether stderr is its own or the same
    # (full) pipe.
    @noisy ~S"""
    import json, os, signal, subprocess, sys, time
    pty_run, pidfile, shared = sys.argv[1], sys.argv[2], sys.argv[3] == "shared"
    noisy = ("import os, sys\nopen(sys.argv[1], 'w').write(str(os.getpid()))\n"
             "while True:\n    os.write(1, b'x' * 4096)\n")
    r, w = os.pipe()
    env = dict(os.environ, PTY_RUN_DEADLINE_S="2")
    start = time.monotonic()
    p = subprocess.Popen([sys.executable, "-I", pty_run, sys.executable, "-I", "-c", noisy, pidfile],
                         stdout=w, stderr=w if shared else subprocess.DEVNULL, env=env)
    os.close(w)
    try:
        code, hung = p.wait(timeout=20), False
    except subprocess.TimeoutExpired:
        p.kill()
        code, hung = p.wait(), True
    elapsed = time.monotonic() - start
    alive = False
    try:
        child = int(open(pidfile).read())
    except (OSError, ValueError):
        child = None
    if child:
        try:
            os.kill(child, 0)
            alive = True
        except ProcessLookupError:
            pass
        if alive:
            try:
                os.killpg(child, signal.SIGKILL)
            except OSError:
                pass
    os.close(r)
    print(json.dumps({"code": code, "hung": hung, "seconds": round(elapsed, 1), "child_alive": alive}))
    """

    for mode <- ["own", "shared"] do
      test "a full, undrained stdout ends at the deadline (stderr #{mode})" do
        base = tmp_base()

        {out, 0} =
          python(@noisy, [script("pty_run.py"), Path.join(base, "noisy.pid"), unquote(mode)])

        result = Jason.decode!(out)
        assert %{"code" => 124, "hung" => false, "child_alive" => false} = result
        assert result["seconds"] < 12, out
      end
    end
  end

  describe "bridge_signal.py (T17-F5)" do
    @fake_bridge ~S"""
    #!/usr/bin/env python3
    import json, os, signal, struct, sys
    if os.environ.get("FAKE_BRIDGE_PIDFILE"):
        open(os.environ["FAKE_BRIDGE_PIDFILE"], "w").write(str(os.getpid()))
    ok = os.environ.get("FAKE_BRIDGE_MODE", "ok") == "ok"
    codes = {signal.SIGTERM: 143 if ok else 0, signal.SIGHUP: 129 if ok else 0}
    for sig in codes:
        signal.signal(sig, lambda s, _f: os._exit(codes[s]))
    (n,) = struct.unpack(">I", sys.stdin.buffer.read(4))
    hello = json.loads(sys.stdin.buffer.read(n))
    if sys.argv[1:] != ["bridge"] or hello.get("type") != "hello":
        os._exit(9)
    reply = json.dumps({"v": 1, "type": "hello_ok"}).encode()
    sys.stdout.buffer.write(struct.pack(">I", len(reply)) + reply)
    sys.stdout.buffer.flush()
    while True:
        signal.pause()
    """

    defp bridge_fixture do
      base = tmp_base()
      manifest = Path.join(base, "daemon.json")
      File.write!(manifest, ~s({"nonce":"synthetic-test-nonce","pid":4242,"body_version":1}))
      File.chmod!(manifest, 0o600)
      fake = Path.join(base, "ncode")
      File.write!(fake, @fake_bridge)
      File.chmod!(fake, 0o755)
      %{base: base, manifest: manifest, fake: fake}
    end

    defp bridge_signal(args, env \\ []) do
      System.cmd("python3", ["-I", script("bridge_signal.py") | args],
        env: env,
        stderr_to_stdout: true
      )
    end

    test "an NCODE that cannot start is one sentence and exit 1, never a traceback" do
      %{base: base, manifest: manifest} = bridge_fixture()

      assert {"bridge_signal.py: could not start ncode bridge\n", 1} =
               bridge_signal([Path.join(base, "missing-ncode"), manifest, "TERM"])

      plain = Path.join(base, "not-executable")
      File.write!(plain, "#!/bin/sh\nexit 0\n")
      File.chmod!(plain, 0o644)

      assert {"bridge_signal.py: could not start ncode bridge\n", 1} =
               bridge_signal([plain, manifest, "HUP"])
    end

    test "a bridge that answers and ends with 143 or 129 passes; another code is one sentence" do
      %{manifest: manifest, fake: fake} = bridge_fixture()
      assert {"", 0} = bridge_signal([fake, manifest, "TERM"])
      assert {"", 0} = bridge_signal([fake, manifest, "HUP"])

      assert {"bridge_signal.py: ncode bridge ended with 0 after SIGTERM, not 143\n", 1} =
               bridge_signal([fake, manifest, "TERM"], [{"FAKE_BRIDGE_MODE", "zero"}])

      assert {"usage: bridge_signal.py NCODE MANIFEST TERM|HUP\n", 2} = bridge_signal([])
    end

    # select() failing while the reply is read: one sentence, and the bridge
    # it started is still killed and reaped.
    test "an error reading the bridge is one sentence and the bridge is reaped" do
      %{base: base, manifest: manifest, fake: fake} = bridge_fixture()
      pidfile = Path.join(base, "bridge.pid")

      harness = ~S"""
      import os, runpy, select, sys, time
      script, ncode, manifest, pidfile = sys.argv[1:5]
      def broken(*_args, **_kwargs):
          # Fails only once the bridge runs (its pid file is written first).
          end = time.monotonic() + 10
          while not os.path.exists(pidfile) and time.monotonic() < end:
              time.sleep(0.02)
          raise OSError(9, "Bad file descriptor")
      select.select = broken
      sys.argv = [script, ncode, manifest, "TERM"]
      try:
          runpy.run_path(script, run_name="__main__")
      except SystemExit as done:
          code = done.code
      pid = int(open(pidfile).read())
      try:
          os.kill(pid, 0)
          state = "running"
      except ProcessLookupError:
          state = "gone"
      sys.stdout.write("exit=%s bridge=%s\n" % (code, state))
      """

      assert {out, 0} =
               python(harness, [script("bridge_signal.py"), fake, manifest, pidfile],
                 env: [{"FAKE_BRIDGE_PIDFILE", pidfile}]
               )

      assert out ==
               "bridge_signal.py: could not read what ncode bridge sent\nexit=1 bridge=gone\n"
    end
  end

  describe "release_sums.py (T17-F2)" do
    @x86 "ncode-1.0.0-linux-x86_64.tar.gz"
    @arm "ncode-1.0.0-linux-arm64.tar.gz"

    defp sum_line(dir, name) do
      digest =
        :crypto.hash(:sha256, File.read!(Path.join(dir, name))) |> Base.encode16(case: :lower)

      "#{digest}  #{name}\n"
    end

    defp dist(files \\ [{@x86, "x86_64 archive bytes"}, {@arm, "arm64 archive bytes"}]) do
      dir = Path.join(tmp_base(), "dist")
      File.mkdir_p!(dir)

      for {name, bytes} <- files do
        File.write!(Path.join(dir, name), bytes)
        File.write!(Path.join(dir, name <> ".sha256"), sum_line(dir, name))
      end

      dir
    end

    defp sums(dir),
      do: System.cmd("python3", ["-I", script("release_sums.py"), dir], stderr_to_stdout: true)

    test "two architectures of one version give SHA256SUMS, x86_64 first" do
      dir = dist()
      expected = sum_line(dir, @x86) <> sum_line(dir, @arm)
      assert {^expected, 0} = sums(dir)
      assert File.read!(Path.join(dir, "SHA256SUMS")) == expected

      assert Enum.sort(File.ls!(dir)) ==
               Enum.sort([@x86, @x86 <> ".sha256", @arm, @arm <> ".sha256", "SHA256SUMS"])
    end

    test "a duplicated, swapped, extra or wrong sidecar line is refused and nothing is written" do
      cases = [
        {"the arm64 sidecar holds the x86_64 line", fn d -> {:arm, sum_line(d, @x86)} end},
        {"swapped", fn d -> [{:x86, sum_line(d, @arm)}, {:arm, sum_line(d, @x86)}] end},
        {"a second line", fn d -> {:arm, sum_line(d, @arm) <> sum_line(d, @x86)} end},
        {"the same line twice", fn d -> {:arm, sum_line(d, @arm) <> sum_line(d, @arm)} end},
        {"another digest", fn _d -> {:arm, String.duplicate("0", 64) <> "  #{@arm}\n"} end},
        {"CRLF", fn d -> {:arm, String.replace(sum_line(d, @arm), "\n", "\r\n")} end},
        {"no final newline", fn d -> {:arm, String.trim_trailing(sum_line(d, @arm))} end},
        {"one space", fn d -> {:arm, String.replace(sum_line(d, @arm), "  ", " ")} end}
      ]

      for {label, change} <- cases do
        dir = dist()

        for {arch, content} <- List.wrap(change.(dir)) do
          name = if arch == :x86, do: @x86, else: @arm
          File.write!(Path.join(dir, name <> ".sha256"), content)
        end

        assert {out, 1} = sums(dir), label

        assert out =~
                 ~r/\Arelease_sums\.py: ncode-1\.0\.0-linux-\S+\.tar\.gz\.sha256 is not exactly one line naming/,
               label

        refute File.exists?(Path.join(dir, "SHA256SUMS")), label
      end
    end

    test "a missing architecture or sidecar, two versions, a third archive or a stray name is refused" do
      assert {"release_sums.py: there is no arm64 archive\n", 1} = sums(dist([{@x86, "x"}]))

      dir = dist()
      File.rm!(Path.join(dir, @arm <> ".sha256"))

      assert {"release_sums.py: #{@arm}.sha256 is missing or not a regular file\n", 1} ==
               sums(dir)

      assert {"release_sums.py: the archives have two versions: 1.0.0 and 1.0.1\n", 1} =
               sums(dist([{@x86, "x"}, {"ncode-1.0.1-linux-arm64.tar.gz", "a"}]))

      assert {"release_sums.py: there is more than one x86_64 archive\n", 1} =
               sums(dist([{@x86, "x"}, {"ncode-1.0.1-linux-x86_64.tar.gz", "y"}, {@arm, "a"}]))

      dir = dist()
      File.write!(Path.join(dir, "ncode-1.0.0-darwin-arm64.tar.gz"), "mac")

      assert {"release_sums.py: ncode-1.0.0-darwin-arm64.tar.gz is neither a Linux release archive nor its sidecar\n",
              1} = sums(dir)

      assert {"usage: release_sums.py DIST\n", 2} =
               System.cmd("python3", ["-I", script("release_sums.py")], stderr_to_stdout: true)
    end
  end

  describe "unpack_release.sh (D28)" do
    defp tree(root, version \\ "1.0.0", data \\ nil) do
      for dir <- ["bin", "releases/#{version}", "erts-16.0.1/bin", "lib/ncode-#{version}/ebin"] do
        File.mkdir_p!(Path.join(root, dir))
      end

      File.write!(Path.join(root, "releases/start_erl.data"), data || "16.0.1 #{version}")
      File.write!(Path.join(root, "releases/#{version}/start.boot"), "boot")
      File.write!(Path.join(root, "releases/COOKIE"), "cookie")
      File.write!(Path.join(root, "bin/load_provider_env.sh"), "# provider env\n")
      File.write!(Path.join(root, "lib/ncode-#{version}/ebin/ncode.beam"), "beam")

      for path <-
            ~w(bin/ncode bin/swarm_code_cli bin/swarm-terminal-port erts-16.0.1/bin/beam.smp) do
        File.write!(Path.join(root, path), @darwin_arm64 <> "# #{path}\n")
        File.chmod!(Path.join(root, path), 0o755)
      end

      root
    end

    # An archive of `src`'s ncode-<version> folder (system tar, as install.sh
    # reads it) with its sidecar, after `change` edited the tree.
    defp archive(base, change \\ fn _top -> :ok end, version \\ "1.0.0") do
      src = Path.join(base, "src-#{System.unique_integer([:positive])}")
      top = tree(Path.join(src, "ncode-#{version}"), version)
      change.(top)
      name = "ncode-#{version}-linux-x86_64.tar.gz"
      out = Path.join(base, "out-#{System.unique_integer([:positive])}")
      File.mkdir_p!(out)
      path = Path.join(out, name)

      {_, 0} =
        System.cmd("tar", ["-czf", path, "-C", src, "ncode-#{version}"],
          env: [{"COPYFILE_DISABLE", "1"}]
        )

      File.write!(path <> ".sha256", sum_line(out, name))
      path
    end

    defp empty_dest(base) do
      dest = Path.join(base, "dest-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dest)
      dest
    end

    defp unpack(archive, dest) do
      System.cmd(script("unpack_release.sh"), [archive, dest], stderr_to_stdout: true)
    end

    test "an archive with its sidecar unpacks into an empty folder; the path is the one line" do
      base = tmp_base()
      dest = empty_dest(base)
      assert {out, 0} = unpack(archive(base), dest)
      {real, 0} = System.cmd("pwd", ["-P"], cd: Path.join(dest, "ncode-1.0.0"))
      assert out == real

      for path <-
            ~w(bin/ncode bin/swarm_code_cli bin/swarm-terminal-port erts-16.0.1/bin/beam.smp) do
        assert Bitwise.band(File.stat!(Path.join(dest, "ncode-1.0.0/" <> path)).mode, 0o100) ==
                 0o100
      end
    end

    # The packer's own archive round-trips (its name, sidecar and layout are
    # what this script reads).
    test "package_release.sh's archive unpacks" do
      base = tmp_base()
      rel = tree(Path.join(base, "rel"))
      out = Path.join(base, "packed")
      stubs = Path.join(base, "stubs")
      File.mkdir_p!(stubs)

      File.write!(
        Path.join(stubs, "uname"),
        "#!/bin/sh\ncase \"$1\" in -s) echo Darwin ;; -m) echo arm64 ;; esac\n"
      )

      File.chmod!(Path.join(stubs, "uname"), 0o755)

      {packed, 0} =
        System.cmd(@package, [rel, out],
          env: [{"PATH", stubs <> ":" <> System.get_env("PATH", "")}],
          stderr_to_stdout: true
        )

      assert packed =~ "Packed "
      dest = empty_dest(base)
      assert {line, 0} = unpack(Path.join(out, "ncode-1.0.0-darwin-arm64.tar.gz"), dest)
      assert String.ends_with?(line, "/ncode-1.0.0\n")
      assert File.read!(Path.join(dest, "ncode-1.0.0/releases/COOKIE")) == "cookie"
    end

    test "a missing runtime part, a linked launcher or another version in start_erl.data is refused" do
      base = tmp_base()

      cases = [
        {fn top -> File.rm!(Path.join(top, "erts-16.0.1/bin/beam.smp")) end,
         "ncode-1.0.0/erts-16.0.1/bin/beam.smp is not an executable file"},
        {fn top -> File.rm!(Path.join(top, "releases/1.0.0/start.boot")) end,
         "ncode-1.0.0/releases/1.0.0/start.boot is not a readable regular file"},
        {fn top -> File.rm_rf!(Path.join(top, "lib")) end, "ncode-1.0.0/lib is not a folder"},
        {fn top ->
           File.rm!(Path.join(top, "bin/ncode"))
           File.ln_s!("swarm_code_cli", Path.join(top, "bin/ncode"))
         end, "ncode-1.0.0/bin/ncode is not an executable file"},
        {fn top -> File.write!(Path.join(top, "releases/start_erl.data"), "16.0.1 1.0.1") end,
         "start_erl.data names another version"}
      ]

      for {change, words} <- cases do
        assert {out, 1} = unpack(archive(base, change), empty_dest(base))
        assert out =~ words
      end
    end

    test "a sidecar for another archive, a second line, a folder not empty and a member outside the top are refused" do
      base = tmp_base()
      path = archive(base)
      name = Path.basename(path)
      good = File.read!(path <> ".sha256")
      other = String.replace(good, name, "ncode-1.0.0-linux-arm64.tar.gz")

      for content <- [other, good <> good, String.trim_trailing(good)] do
        File.write!(path <> ".sha256", content)
        dest = empty_dest(base)
        assert {out, 1} = unpack(path, dest)
        assert out =~ "is not exactly one line naming #{name}"
        assert File.ls!(dest) == []
      end

      File.write!(path <> ".sha256", good)
      dest = empty_dest(base)
      File.write!(Path.join(dest, "left"), "x")
      assert {out, 1} = unpack(path, dest)
      assert out =~ "is not empty"

      # A file beside ncode-1.0.0/ in the archive: refused before anything is
      # written.
      extra = Path.join(base, "extra")
      tree(Path.join(extra, "ncode-1.0.0"))
      File.write!(Path.join(extra, "beside"), "x")
      beside_dir = Path.join(base, "beside")
      File.mkdir_p!(beside_dir)
      beside = Path.join(beside_dir, "ncode-1.0.0-linux-x86_64.tar.gz")

      {_, 0} =
        System.cmd("tar", ["-czf", beside, "-C", extra, "ncode-1.0.0", "beside"],
          env: [{"COPYFILE_DISABLE", "1"}]
        )

      File.write!(beside <> ".sha256", sum_line(beside_dir, Path.basename(beside)))
      dest = empty_dest(base)
      assert {out, 1} = unpack(beside, dest)
      assert out =~ "has a member outside ncode-1.0.0/"
      assert File.ls!(dest) == []

      assert {"usage: unpack_release.sh ARCHIVE DEST\n", 2} =
               System.cmd(script("unpack_release.sh"), [path], stderr_to_stdout: true)
    end
  end

  describe "the smoke's own steps (T17-F3, F8, D25)" do
    # A stand-in for `ncode bridge`: whatever comes in goes back out, so a
    # client that sends bytes makes the proxy print its marker.
    @echo_bridge "#!/bin/sh\nexec cat\n"

    @client ~S"""
    import socket, sys
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(10)
    s.connect(sys.argv[1])
    if sys.argv[2] == "greet":
        s.sendall(b"ping")
        got = b""
        while len(got) < 4:
            chunk = s.recv(4 - len(got))
            if not chunk:
                break
            got += chunk
        assert got == b"ping", got
    s.close()
    """

    # The proxy and the smoke's marker functions, as smoke() uses them: turn
    # bridges, the count before the version check, then the check's own
    # connection, the proxy's clean stop and the count after it.
    defp proxy_run(turn, probe) do
      base = tmp_base()
      fake = Path.join(base, "ncode")
      File.write!(fake, @echo_bridge)
      File.chmod!(fake, 0o755)
      client = Path.join(base, "client.py")
      File.write!(client, @client)

      body = ~S"""
      scratch=$1 fake=$2 client=$3 turn=$4 probe=$5
      sock="$scratch/run/daemon.sock"
      python3 -I "$(dirname -- "$smoke_file")/bridge_proxy.py" "$sock" "$fake" 60 >"$scratch/proxy.out" 2>&1 &
      proxy_pid=$!
      await 25 test -S "$sock" || { echo "no listen"; exit 1; }
      for _ in $(seq 1 "$turn"); do python3 -I "$client" "$sock" greet || exit 1; done
      if await 1 three_forwarded; then before=three; else before=fewer; fi
      last=$(last_bridge "$scratch/proxy.out")
      python3 -I "$client" "$sock" "$probe" || exit 1
      stop_proxy && stopped=clean || stopped=dirty
      old=$(grep -cE '^bridge [0-9]+ forwarded both ways$' "$scratch/proxy.out" || true)
      echo "before=$before last=$last stopped=$stopped turn=$(forwarded_count "$scratch/proxy.out" 1 "$last") probe=$(forwarded_count "$scratch/proxy.out" $((last + 1)) 2147483647) old=$old"
      """

      sourced(body, [base, fake, client, to_string(turn), probe])
    end

    test "turn 2's three markers are counted before the version check, which adds none" do
      assert {"before=three last=3 stopped=clean turn=3 probe=0 old=3\n", 0} =
               proxy_run(3, "dial")
    end

    # The defect: counted after the check, a check that greeted would make up
    # a missing turn bridge (old=3). The count before it sees only two, and the
    # count after the stop names the check's bridge.
    test "a version check that greets cannot make up a missing turn bridge" do
      assert {"before=fewer last=2 stopped=clean turn=2 probe=1 old=3\n", 0} =
               proxy_run(2, "greet")
    end

    # T17-F8: the deadline the proxy is started with, evaluated from the
    # smoke's own lines, exceeds the waits it serves plus bounded's two KILL
    # graces (10 s each).
    test "the proxy outlives the waits it serves" do
      body = ~S"""
      eval "$(grep -E '^  (listen_s=|proxy_s=)' "$smoke_file")"
      started=$(grep -cE 'bridge_proxy\.py" "\$dir2/daemon\.sock" "\$rel/bin/ncode" "\$proxy_s"' "$smoke_file")
      echo "started=$started margin=$((proxy_s - listen_s - turn2_s - markers_s - mismatch_s - 2 * 10))"
      """

      assert {out, 0} = sourced(body)
      assert [_, started, margin] = Regex.run(~r/\Astarted=(\d+) margin=(-?\d+)\n\z/, out)
      assert started == "1"
      assert String.to_integer(margin) >= 60
    end

    # D25: the scratch folder goes only once nothing of the smoke can use it.
    test "cleanup keeps the scratch folder and fails when the settle fails, removes it otherwise" do
      base = tmp_base()

      body = ~S"""
      run() {
        scratch=$(mktemp -d "$1/scr.XXXXXX") proxy_pid="" serve_pid="" model_pid="" settle_needed=$2
        eval "stop_owned() { $3; }"
        code=0
        ( cleanup ) 2>"$1/err" || code=$?
        if [[ -d $scratch ]]; then kept=yes; rm -rf -- "$scratch"; else kept=no; fi
        echo "code=$code kept=$kept err=$(tr -d '\n' <"$1/err" | sed "s|$scratch|SCRATCH|")"
      }
      run "$1" 1 'return 1'
      run "$1" 1 'return 0'
      run "$1" 0 'exit 9'
      """

      assert {out, 0} = sourced(body, [base])

      assert out ==
               "code=1 kept=yes err=serve_smoke: kept SCRATCH, which a process of this smoke may still use\n" <>
                 "code=0 kept=no err=\n" <>
                 "code=0 kept=no err=\n"
    end

    @settle_harness ~S"""
    import json, os, subprocess, sys, time
    script, home = sys.argv[1], sys.argv[2]
    gated = None
    if os.path.isdir("/proc/self"):
        # A serve still opening its storage: no daemon.json, no owner record,
        # only this smoke's HOME in its environment, in a session of its own.
        gated = subprocess.Popen([sys.executable, "-I", "-c", "import time; time.sleep(300)"],
                                 env={"HOME": home, "PATH": os.environ.get("PATH", "")},
                                 start_new_session=True)
    done = subprocess.run([sys.executable, "-I", script, home, home + "/daemon.json", home + "/owner.json"],
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60)
    ended = None
    if gated is not None:
        try:
            gated.wait(timeout=5)
            ended = True
        except subprocess.TimeoutExpired:
            gated.kill()
            gated.wait()
            ended = False
    print(json.dumps({"code": done.returncode, "out": done.stdout.decode(), "gated_ended": ended}))
    """

    # On a system without pidfd or /proc (macOS) it cannot check, so cleanup
    # keeps the folder; on Linux a process carrying the scratch HOME is ended
    # and awaited. The Linux branch runs only on Linux (the CI's full suite).
    test "settle_scratch.py ends a process carrying the scratch HOME, or says it cannot check" do
      base = tmp_base()
      home = Path.join(base, "home")
      File.mkdir_p!(home)
      {out, 0} = python(@settle_harness, [script("settle_scratch.py"), home])
      result = Jason.decode!(out)

      case :os.type() do
        {:unix, :linux} ->
          assert result == %{
                   "code" => 0,
                   "out" => "serve_smoke: stopped 1 leftover process(es) of this smoke\n",
                   "gated_ended" => true
                 }

        _other ->
          assert result == %{
                   "code" => 1,
                   "out" =>
                     "serve_smoke: cannot tell whether a process of this smoke still runs here (no pidfd or /proc)\n",
                   "gated_ended" => nil
                 }
      end

      assert {"usage: settle_scratch.py SCRATCH_HOME MANIFEST OWNER_RECORD\n", 2} =
               System.cmd("python3", ["-I", script("settle_scratch.py")], stderr_to_stdout: true)
    end
  end
end
