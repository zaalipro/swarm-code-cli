defmodule SwarmCodeCLI.Release.Pass89aServeEntryTest do
  @moduledoc """
  pass 89a: `ncode serve …` in the release: the words it checks again, the
  update check, `serve logs` in a VM of its own (the default, --lines, UTF-8
  under LC_ALL=C) and the rows of serve.log.
  """
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO
  alias SwarmCodeCLI.Release.{Bridge, Serve, ServeControl, Words}

  # A bare VM writes Logger lines to stdout; the release routes them elsewhere.
  @release_main ~S{Logger.configure(level: :none); SwarmCodeCLI.Release.main(System.argv())}
  @update_check ~S{Logger.configure(level: :none); SwarmCodeCLI.Release.Serve.update_check()}

  @serve_help [
    "       ncode serve [--foreground]      keep ncode running for the clients that attach",
    "       ncode serve install | status | stop | logs [--lines N]",
    "       ncode bridge                    stdin and stdout to the local ncode serve socket (ssh)",
    "  serve             Ctrl-C ends a foreground serve at once; ncode serve stop",
    "                    closes it cleanly (the runs stop, the database closes)"
  ]

  # r3-contracts §1 (Q19): the four refusals, as message and action.
  @refusals [
    {"ncode serve is running (pid 4242).",
     "Run ncode serve stop, then ncode update, then start ncode serve again."},
    {"ncode serve (pid 4242) does not answer.", "Run ncode serve stop, then ncode update."},
    {"ncode serve version 0.9.0 (pid 4242) is running.",
     "Stop it with the ncode that started it, then run ncode update."},
    {"ncode could not tell whether ncode serve is running.",
     "Run ncode serve status, stop it if it runs, then run ncode update again."}
  ]

  test "the release checks serve's words again" do
    for {args, words} <- [
          {["nope"], "serve takes --foreground, install, status, stop or logs [--lines N]."},
          {["install", "now"], "serve takes"},
          {["logs", "--count", "5"], "serve takes"},
          {["logs", "--lines", "0"], "--lines needs a number from 1 to 5000."},
          {["logs", "--lines", "5001"], "--lines needs a number from 1 to 5000."},
          {["logs", "--lines", "x"], "--lines needs a number from 1 to 5000."}
        ] do
      assert capture_io(:stderr, fn -> send(self(), {:code, Serve.run(args)}) end) =~ words
      assert_received {:code, 2}
    end
  end

  test "Serve and Bridge export their entries and the release lists both in its usage" do
    assert {:module, _} = Code.ensure_loaded(Serve)
    assert {:module, _} = Code.ensure_loaded(Bridge)
    assert function_exported?(Serve, :main, 1)
    assert function_exported?(Serve, :update_check, 0)
    assert function_exported?(Bridge, :main, 1)
    usage = String.split(SwarmCodeCLI.Release.usage(), "\n")
    for line <- @serve_help, do: assert(line in usage, line)
  end

  test "a signal that came during a control is its exit code" do
    assert Serve.signalled(0) == 0
    send(self(), {:shutdown_signal, :sigterm})
    assert Serve.signalled(0) == 143
    send(self(), {:shutdown_signal, :sighup})
    assert Serve.signalled(1) == 129
  end

  describe "the update check (r3-contracts §1, Q19)" do
    test "each refusal prints its words on stderr and returns its status, 3" do
      for {message, action} <- @refusals,
          failure <- [
            Words.failure(3, message, action),
            Words.failure(3, message <> " " <> action, "")
          ] do
        stderr =
          capture_io(:stderr, fn ->
            send(
              self(),
              {:code, Serve.update_check_code(preflight: fn -> {:refuse, failure} end)}
            )
          end)

        assert stderr =~ message <> " " <> action <> "\n"
        assert_received {:code, 3}
      end
    end

    test "a clear answer is 0 and prints nothing" do
      stderr =
        capture_io(:stderr, fn ->
          send(self(), {:code, Serve.update_check_code(preflight: fn -> :clear end)})
        end)

      refute stderr =~ "ncode update"
      assert_received {:code, 0}
    end

    test "with nothing at the canonical paths the real check is clear, and says so on stdout" do
      assert release_vm(@update_check, [], scratch_home!()) ==
               {Serve.update_clear_token() <> "\n", 0}
    end

    test "the launcher checks for the same clearance line the release prints" do
      launcher = File.read!(Path.expand("../../../../../rel/overlays/bin/ncode", __DIR__))
      assert launcher =~ "local token='#{Serve.update_clear_token()}'"
      refute Serve.update_clear_token() =~ ~r/['"\\$`]/
    end

    # pass 89a C14 in a VM of its own: the real manifest reader, kill -0 and
    # the lease reader against a scratch HOME.
    @tag timeout: 120_000
    test "a manifest left by a serve that is gone: update refuses, serve stop leaves it with the way out, update clears once it is gone" do
      home = scratch_home!()
      {:ok, %{manifest: manifest}} = SwarmCodeCLI.Release.Attach.paths(home)
      File.mkdir_p!(Path.dirname(manifest))
      File.chmod!(Path.dirname(manifest), 0o700)
      # the pid of a shell that has ended (reaped by System.cmd)
      {gone, 0} = System.cmd("sh", ["-c", "echo $$"])

      File.write!(
        manifest,
        Jason.encode!(%{
          "body_version" => 1,
          "nonce" => Base.url_encode64(:binary.copy(<<7>>, 32), padding: false),
          "pid" => String.to_integer(String.trim(gone)),
          "source_epoch" => "0b0e4c1e-6d1f-4b5e-9c1a-2f6f1d7e8a90",
          "started_at" => "2026-01-01T00:00:00Z",
          "version" => "1.1.0"
        })
      )

      File.chmod!(manifest, 0o600)

      assert {out, 3} = release_vm(@update_check, [], home, [], stderr: true)
      assert out =~ "ncode serve is not running, but it left #{manifest} behind."
      refute out =~ Serve.update_clear_token()

      assert out =~ "Start ncode serve once (it removes that file when it starts)"

      assert {status, 1} = release_vm(@release_main, ["serve", "status"], home)

      assert status =~
               "ncode serve: not running (it left #{manifest} behind; starting ncode serve once removes it)"

      assert File.exists?(manifest)

      # updates lane round 3 (B5): a control never moves or removes it; the
      # serve's own start does, under the lease (the real one:
      # pass89a_serve_close_test)
      assert {stop, 0} = release_vm(@release_main, ["serve", "stop"], home)
      assert stop =~ "ncode serve is not running; it left #{manifest} behind.\n"
      assert File.exists?(manifest)

      File.rm!(manifest)
      assert release_vm(@update_check, [], home) == {Serve.update_clear_token() <> "\n", 0}
    end

    # updates lane round 4 in a VM of its own: a storage record naming
    # process 1 (a Linux serve that is a container's first process), read by
    # the real marker reader in a scratch HOME. Process 1 is never checked or
    # signalled (R3-14.3), so its record is never taken as absence.
    @tag timeout: 120_000
    test "a storage record naming process 1: update refuses, status is unknown, stop is exit 1 and the record stays; without it, update clears" do
      home = scratch_home!()
      state = Serve.state_dir(home)
      File.mkdir_p!(state)
      File.chmod!(state, 0o700)
      marker = SwarmCodeCLI.Release.ServeLifecycle.path(state, 1)
      File.write!(marker, Jason.encode!(%{"pid" => 1}))
      File.chmod!(marker, 0o600)

      assert {out, 3} = release_vm(@update_check, [], home, [], stderr: true)
      assert out =~ "ncode could not tell whether ncode serve is running."
      refute out =~ Serve.update_clear_token()

      assert {status, 1} = release_vm(@release_main, ["serve", "status"], home)

      assert status =~
               "ncode serve: unknown (#{marker} says process 1 is an ncode serve that is starting or stopping"

      refute status =~ "not running"

      # a refusal is said on stderr only (T14-F10/A5)
      assert {"", 1} = release_vm(@release_main, ["serve", "stop"], home)
      assert {stop, 1} = release_vm(@release_main, ["serve", "stop"], home, [], stderr: true)
      assert stop =~ "ncode: #{marker} says process 1 is an ncode serve"
      refute stop =~ "kill"
      refute stop =~ "not running"
      refute stop =~ "stopped."
      assert File.read!(marker) == ~s({"pid":1})

      File.rm!(marker)
      assert release_vm(@update_check, [], home) == {Serve.update_clear_token() <> "\n", 0}
    end
  end

  describe "positive clearance under signals, in a VM of its own (T15-F2, F3, F6, F7)" do
    @describetag timeout: 120_000

    # The gate prints "ready <os pid>", then waits until the signal has been
    # delivered to this process (the trap's message), says "delivered" and
    # puts it back, so the signal arrives inside the gated step. "delivered"
    # tells a trapped signal from a VM the signal itself ended (SIGHUP's
    # default also reads 129).
    @gate ~S"""
    fn ->
      IO.puts("ready #{System.pid()}")
      receive do
        {:shutdown_signal, _} = message ->
          IO.puts("delivered")
          send(self(), message)
      after
        20_000 -> raise "signal not delivered"
      end
    end
    """

    for {signal, status} <- [{"-TERM", 143}, {"-HUP", 129}] do
      test "SIG#{String.trim_leading(signal, "-")} during the update check is #{status}, with no clearance line" do
        call = """
        gate = #{@gate}
        SwarmCodeCLI.Release.Serve.update_check(preflight: fn -> gate.(); :clear end)
        """

        {code, lines} = gated_vm(call, scratch_home!(), unquote(signal))
        assert "delivered" in lines
        assert code == unquote(status)
        refute Serve.update_clear_token() in lines
      end
    end

    test "a SIGTERM during the update check's log flush is 143, with no clearance line" do
      call = """
      SwarmCodeCLI.Release.Serve.update_check(preflight: fn -> :clear end, flush: #{@gate})
      """

      {code, lines} = gated_vm(call, scratch_home!(), "-TERM")
      assert "delivered" in lines
      assert code == 143
      refute Serve.update_clear_token() in lines
    end

    test "serve stop traps its signals through Serve.main, and one during the log flush is its code" do
      call = """
      SwarmCodeCLI.Release.Serve.main(["stop"], flush: #{@gate})
      """

      {code, lines} = gated_vm(call, scratch_home!(), "-TERM")
      assert "ncode serve is not running." in lines
      assert "delivered" in lines
      assert code == 143
    end

    test "control?/1: every command but a serve in the foreground traps signals" do
      for args <- [["stop"], ["status"], ["install"], ["logs"], ["logs", "--lines", "5"], ["x"]] do
        assert Serve.control?(args), inspect(args)
      end

      refute Serve.control?(["--foreground"])
      assert Serve.control?([]) == match?({:unix, :linux}, :os.type())
    end

    test "Release.main hands serve stop to Serve.main" do
      assert release_vm(@release_main, ["serve", "stop"], scratch_home!()) ==
               {"ncode serve is not running.\n", 0}
    end
  end

  # pass 89a A4/D27/F41 (OOS14) and the updates lane: the command line of a
  # real VM started the way the release's `eval` starts one (`elixir --eval
  # ENTRY -- ARGS`), or its `start` (`elixir --no-halt`): what `serve
  # --foreground` looks like to ps, the identity checks, the lease-holder
  # words and `serve stop` with a stand-in signal. A bare `serve` is not it
  # (the launcher sends `--foreground` on macOS), but it may be a Mac serve
  # an older or unnormalised launcher started, so a lease it holds is refused
  # and never signalled (updates lane round 3, B2); a `-p` whose prompt ends
  # like a serve's arguments, and the full-screen release, are known not to
  # be one.
  describe "the command line ps shows for a serve" do
    @describetag timeout: 90_000

    test "serve --foreground is this installation's serve; a bare serve may be one; a -p or the full screen is not" do
      root = List.to_string(:code.root_dir())
      test = self()

      for {args, kind} <- [
            {["serve", "--foreground"], :serve},
            {["serve"], :maybe},
            # what the launcher runs for `ncode -p "fix it -- serve --foreground"`
            {["-p", "fix it -- serve --foreground"], :not_serve},
            # the full-screen release (`bin/swarm_code_cli start`)
            {:start, :not_serve}
          ] do
        serve? = kind == :serve
        {port, pid} = parked_vm(args)
        assert {:ok, %{command: command}} = ps(pid)

        assert String.ends_with?(
                 command,
                 if(args == :start, do: "-extra --no-halt", else: Enum.join(args, " "))
               )

        assert ServeControl.serve_command?(command, root) == serve?
        assert ServeControl.serve_args?(command) == serve?

        home = scratch_home!()

        # ps counts whole seconds: a lease taken "now" is no earlier than the
        # VM's start as ps rounds it.
        acquired = DateTime.utc_now() |> DateTime.add(2, :second) |> DateTime.to_iso8601()

        # The real uid, ps and kill -0; a stand-in lease, a runtime folder
        # with nothing in it, no systemd, and a signal that only ends the
        # parked VM (it never sends one).
        d = [
          home: home,
          platform: :macos,
          find: fn _ -> nil end,
          probe: fn -> :stopped end,
          paths: fn ->
            {:ok,
             %{socket: Path.join(home, "daemon.sock"), manifest: Path.join(home, "daemon.json")}}
          end,
          lease: fn -> {:ok, %{pid: pid, acquired_at: acquired}} end,
          signal: fn signalled ->
            send(test, {:signal, signalled})
            true = Port.command(port, "\n")
            {"", 0}
          end,
          say: &send(test, {:say, &1}),
          warn: &send(test, {:warn, &1})
        ]

        preflight = ServeControl.update_preflight(d)
        code = ServeControl.stop(d)

        case kind do
          :serve ->
            assert preflight ==
                     {:refuse,
                      Words.failure(
                        3,
                        "ncode serve (pid #{pid}) is starting or stopping.",
                        "Run ncode serve stop, then ncode update."
                      )}

            # args == ["serve", "--foreground"]: signalled, and its end is seen
            assert code == 0
            assert_received {:signal, ^pid}
            assert said() == ["ncode serve stopped."]

          :maybe ->
            assert {:refuse,
                    %{status: 3, message: "ncode could not tell whether ncode serve is running."}} =
                     preflight

            assert code == 1

            # T14-F10/A5: a failure is said on stderr
            assert said() == []

            assert warned() == [
                     "ncode: process #{pid}, which is using your conversations, may be an ncode serve that ncode cannot confirm.",
                     "  Check it with ps -p #{pid} -o command=; if it is ncode serve, end it with kill #{pid}, then try again."
                   ]

            refute_received {:signal, _}
            assert Port.command(port, "\n")

          :not_serve ->
            assert preflight == :clear
            assert code == 0
            assert said() == ["ncode serve is not running."]
            refute_received {:signal, _}
            assert Port.command(port, "\n")
        end

        assert_receive {^port, {:exit_status, 0}}, 15_000
      end
    end
  end

  # A VM started with the release's own eval (`--eval ENTRY -- ARGS`) and
  # `args`, parked by an erl `-eval` that runs before Elixir starts, so ENTRY
  # never runs (and its code is not on the path): its command line is the
  # release's, it prints "ready <os pid>" and halts at one line on stdin.
  # ELIXIR_ERL_OPTIONS is split on blanks, so the expression has none.
  defp parked_vm(args) do
    park = ~S|-eval io:put_chars("ready\x20"++os:getpid()++"\n"),io:get_line(""),erlang:halt(0)|

    # `:start` is the release's `start` (the full-screen view): `elixir --no-halt`.
    argv =
      if args == :start,
        do: ["--no-halt"],
        else: ["--eval", ServeControl.release_entry(), "--" | args]

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        {:line, 4096},
        args: argv,
        env: [{~c"ELIXIR_ERL_OPTIONS", String.to_charlist(park)}]
      ])

    assert_receive {^port, {:data, {:eol, "ready " <> pid}}}, 15_000
    {port, String.to_integer(pid)}
  end

  defp ps(pid) do
    {out, 0} =
      System.cmd("/bin/ps", [
        "-ww",
        "-o",
        "uid=",
        "-o",
        "etime=",
        "-o",
        "command=",
        "-p",
        "#{pid}"
      ])

    ServeControl.parse_ps(out)
  end

  # Runs `call` (an expression that halts the VM) in a VM of its own with
  # HOME = `home`, waits for its "ready <pid>" line, sends `signal` to that
  # pid and returns {exit status, the lines it printed}.
  defp gated_vm(call, home, signal) do
    expression = "Logger.configure(level: :none)\n" <> call

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        {:line, 4096},
        args: vm_paths() ++ ["-e", expression],
        env: [{~c"HOME", String.to_charlist(home)}]
      ])

    assert_receive {^port, {:data, {:eol, "ready " <> pid}}}, 15_000
    assert pid =~ ~r/\A[1-9][0-9]*\z/
    assert {_, 0} = System.cmd("kill", [signal, pid])
    collect(port, [])
  end

  defp collect(port, lines) do
    receive do
      {^port, {:data, {:eol, line}}} -> collect(port, [line | lines])
      {^port, {:data, {:noeol, line}}} -> collect(port, [line | lines])
      {^port, {:exit_status, status}} -> {status, Enum.reverse(lines)}
    after
      30_000 -> flunk("the VM did not end: #{inspect(Enum.reverse(lines))}")
    end
  end

  describe "serve logs in a VM of its own" do
    test "the default is the last 200 rows; --lines takes 1 to 5000; UTF-8 under LC_ALL=C" do
      home = scratch_home!()
      state = Serve.state_dir(home)
      File.mkdir_p!(state)
      rows = Enum.map(1..200, &"row #{&1}") ++ ["café 東京"]
      text = fn rows -> Enum.map_join(rows, &(&1 <> "\n")) end
      File.write!(Path.join(state, "serve.log"), text.(rows))

      assert release_vm(@release_main, ["serve", "logs"], home) == {text.(tl(rows)), 0}

      assert release_vm(@release_main, ["serve", "logs", "--lines", "1"], home, [
               {"LC_ALL", "C"},
               {"LANG", "C"}
             ]) == {"café 東京\n", 0}

      assert release_vm(@release_main, ["serve", "logs", "--lines", "5000"], home) ==
               {text.(rows), 0}
    end
  end

  # T14-F10/A5: in a VM of its own, with the default sinks: a failure goes to
  # stderr only, its rows to stdout.
  describe "stdout and stderr of serve logs" do
    test "a log it cannot read is said on stderr only; a log it reads is printed on stdout" do
      home = scratch_home!()
      log = Path.join(Serve.state_dir(home), "serve.log")
      File.mkdir_p!(log)

      assert release_vm(@release_main, ["serve", "logs"], home) == {"", 1}

      assert release_vm(@release_main, ["serve", "logs"], home, [], stderr: true) ==
               {"ncode: ncode serve could not read its log #{log}.\n", 1}

      File.rmdir!(log)
      File.write!(log, "one\n")
      assert release_vm(@release_main, ["serve", "logs"], home) == {"one\n", 0}
    end
  end

  describe "serve.log rows are valid UTF-8 (U24)" do
    test "invalid bytes and a cut sequence become U+FFFD; valid text stays" do
      dir = scratch_home!()
      test = self()

      File.write!(
        Path.join(dir, "serve.log"),
        "café 東京\nbad " <> <<0xFF>> <> " byte\ncut " <> <<0xE2, 0x80>>
      )

      assert ServeControl.logs(5, state_dir: dir, say: &send(test, {:say, &1})) == 0
      assert said() == ["café 東京", "bad � byte", "cut �"]
    end

    test "a 4 MiB window that starts inside a character drops its partial first line" do
      dir = scratch_home!()
      test = self()
      # 4,194,313 bytes: the last 4 MiB start at byte 9, the second byte of an
      # "é", so the window starts mid-line and T14's tail/3 drops that line (X1).
      File.write!(Path.join(dir, "serve.log"), [:binary.copy("é", 2_097_153), "\nlast!\n"])
      assert ServeControl.logs(2, state_dir: dir, say: &send(test, {:say, &1})) == 0
      rows = said()
      assert rows == ["last!"]
    end
  end

  # Short and random (a socket path stays under 104 bytes, and a folder a
  # killed run left never collides): the pattern of manifest_test.exs.
  defp scratch_home! do
    {:ok, _} = Application.ensure_all_started(:crypto)
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    home = Path.join("/tmp", "p89h-#{:os.getpid()}-#{suffix}")
    File.mkdir!(home)
    File.chmod!(home, 0o700)
    on_exit(fn -> File.rm_rf!(home) end)
    home
  end

  # A VM of its own (the release halts it): this build's CLI, core and daemon
  # code and Jason, with HOME = `home`. Returns {stdout, exit code}; stderr is
  # not captured (under LC_ALL=C on Linux the elixir launcher warns there)
  # unless `stderr: true`, which merges it.
  defp release_vm(expression, args, home, env \\ [], opts \\ []) do
    System.cmd(
      System.find_executable("elixir"),
      vm_paths() ++ ["-e", expression, "--" | args],
      env: [{"HOME", home} | env],
      stderr_to_stdout: Keyword.get(opts, :stderr, false)
    )
  end

  defp vm_paths do
    Enum.flat_map([:swarm_code_cli, :swarm_code_core, :swarm_code_daemon, :jason], fn app ->
      ["-pa", Application.app_dir(app, "ebin")]
    end)
  end

  defp said(rows \\ []) do
    receive do
      {:say, row} -> said([row | rows])
    after
      0 -> Enum.reverse(rows)
    end
  end

  defp warned(rows \\ []) do
    receive do
      {:warn, row} -> warned([row | rows])
    after
      0 -> Enum.reverse(rows)
    end
  end

  describe "a signal during a control, in a VM of its own" do
    # Round 10: a greeted pid is stopped once ps confirms it is this
    # installation's serve (a stand-in ps, uid and root here).
    @stop ~S"""
    SwarmCodeCLI.Release.ServeControl.stop(
      probe: fn -> {:running, %{pid: 7, started_at: "2026-01-01T00:00:00Z"}} end,
      root: "/opt/ncode",
      uid: fn -> {:ok, 1000} end,
      lease: fn -> :none end,
      identify: fn 7 ->
        {:ok, %{uid: 1000, elapsed_s: 2_000_000_000, command:
          "/opt/ncode/erts-16.3.1/bin/beam.smp -- -root /opt/ncode -bindir /opt/ncode/erts-16.3.1/bin -progname erl -- -noshell -extra --eval SwarmCodeCLI.Release.main(System.argv()) -- serve --foreground"}}
      end,
      find: fn _ -> nil end,
      signal: fn _ -> {"", 0} end,
      liveness: fn _, _ ->
        unless Process.put(:ready, true), do: IO.puts("ready #{System.pid()}")
        :alive
      end
    )
    """

    for {signal, status} <- [{"-TERM", 143}, {"-HUP", 129}] do
      @tag timeout: 60_000
      test "SIG#{String.trim_leading(signal, "-")} during stop's wait is #{status}" do
        {port, []} = signal_control(@stop, scratch_home!(), unquote(signal))
        assert_receive {^port, {:exit_status, unquote(status)}}, 30_000
      end
    end

    @tag timeout: 60_000
    test "a signal during install's crontab write removes the temporary file" do
      home = scratch_home!()

      install = ~S"""
      SwarmCodeCLI.Release.ServeControl.install(
        platform: :linux, bin: "/opt/ncode/bin/ncode", find: & &1,
        uid: fn -> {:ok, 1000} end, probe: fn -> :stopped end,
        run: fn
          "systemctl", ["--user", "show-environment"], _ -> {"", 0}
          "loginctl", ["show-user", _, "-p", "Linger"], _ -> {"Linger=no\n", 0}
          "loginctl", ["enable-linger", _], _ -> {"", 1}
          "crontab", ["-l"], _ -> {"", 0}
          "crontab", [file], _ -> File.write!(Path.join(System.user_home!(), "called"), file); {"", 0}
        end,
        stage: fn path, text ->
          File.write!(path, text)
          File.chmod!(path, 0o600)
          IO.puts("ready #{System.pid()} #{path}")
          IO.gets("")
          # Wait for delivery, not just kill's return, before releasing the gate.
          receive do
            {:shutdown_signal, _} = message -> send(self(), message)
          after
            5_000 -> raise "signal not delivered"
          end
          :ok
        end
      )
      """

      {port, [path]} = signal_control(install, home, "-TERM")
      assert Port.command(port, "\n")
      assert_receive {^port, {:exit_status, 143}}, 30_000
      refute File.exists?(path)
      refute File.exists?(Path.join(home, "called"))
    end

    # Installer lane, round 3 (B3): the traps of a control
    # (`Serve.trap_control/1`, as `Serve.main/2` installs them) hand their
    # section hold to install, so a first SIGHUP during a rollback's long
    # step (`disable --now`, held here until the test lets it go) starts no
    # deadline until the rollback is done. The deadline is 0 and the halt
    # only says so: an unheld watchdog says it at once, during the step.
    @tag timeout: 60_000
    test "a first SIGHUP during install's rollback starts no deadline until the rollback is done" do
      home = scratch_home!()

      install = ~S"""
      control =
        SwarmCodeCLI.Release.Serve.trap_control(
          deadline_ms: 0,
          halt: fn code, why -> IO.puts("halted #{code} #{why}") end
        )

      SwarmCodeCLI.Release.ServeControl.install(control ++ [
        platform: :linux, bin: "/opt/ncode/bin/ncode", find: & &1,
        state_dir: Path.join(System.user_home!(), "state"),
        uid: fn -> {:ok, 1000} end, probe: fn -> :stopped end,
        create: fn path, text, mode -> File.write!(path, text, [:exclusive]); File.chmod!(path, mode) end,
        warn: &IO.puts("warn " <> &1),
        run: fn exe, args, _ ->
          IO.puts(Enum.join(["run", exe | args], " "))

          case args do
            ["show-user", _, "-p", "Linger"] -> {"Linger=no\n", 0}
            ["--user", "enable", "--now", _] -> {"Failed\n", 1}
            ["--user", "disable", "--now", _] ->
              IO.puts("ready #{System.pid()}")
              receive do
                {:shutdown_signal, _} = message -> IO.puts("delivered"); send(self(), message)
              after
                20_000 -> raise "signal not delivered"
              end
              IO.gets("")
              {"", 0}
            _ -> {"", 0}
          end
        end
      ])
      """

      {port, []} = signal_control(install, home, "-HUP")
      assert_receive {^port, {:data, {:eol, "delivered"}}}, 15_000
      refute_receive {^port, {:data, {:eol, "halted" <> _}}}, 500
      assert Port.command(port, "\n")
      {status, lines} = collect(port, [])
      assert status == 129
      {halted, said} = Enum.split_with(lines, &String.starts_with?(&1, "halted"))

      assert said == [
               "run systemctl --user show-environment",
               "run loginctl show-user 1000 -p Linger",
               "run loginctl enable-linger 1000",
               "run systemctl --user daemon-reload",
               "run systemctl --user enable --now ncode.service",
               "run systemctl --user disable --now ncode.service",
               "run systemctl --user daemon-reload",
               "run loginctl disable-linger 1000",
               "warn ncode: systemctl --user enable --now ncode.service failed, so ncode serve is not installed; nothing of it is left.",
               "warn   See journalctl --user -u ncode.service and #{home}/state/serve.log."
             ]

      # The deadline started only after the rollback's last step.
      assert halted in [[], ["halted 129 deadline"]]
      undone = Enum.find_index(lines, &(&1 == "run loginctl disable-linger 1000"))
      for line <- halted, do: assert(Enum.find_index(lines, &(&1 == line)) > undone)
      refute File.exists?(Path.join(home, ".config/systemd/user/ncode.service"))
    end
  end

  defp signal_control(call, home, signal) do
    expression = """
    Logger.configure(level: :none)
    SwarmCodeCLI.Release.Signals.install(self())
    code = (#{call}) |> SwarmCodeCLI.Release.Serve.signalled()
    System.halt(code)
    """

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        {:line, 4096},
        args: vm_paths() ++ ["-e", expression],
        env: [{~c"HOME", String.to_charlist(home)}]
      ])

    assert_receive {^port, {:data, {:eol, "ready " <> ready}}}, 15_000
    [pid | rest] = String.split(ready, " ", parts: 2)
    assert pid =~ ~r/\A[1-9][0-9]*\z/
    assert {_, 0} = System.cmd("kill", [signal, pid])
    {port, rest}
  end
end
