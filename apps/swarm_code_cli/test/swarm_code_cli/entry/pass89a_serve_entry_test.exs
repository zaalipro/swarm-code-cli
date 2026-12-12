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

    test "with nothing at the canonical paths the real check is clear" do
      assert release_vm(@update_check, [], scratch_home!()) == {"", 0}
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
  # not captured (under LC_ALL=C on Linux the elixir launcher warns there).
  defp release_vm(expression, args, home, env \\ []) do
    System.cmd(
      System.find_executable("elixir"),
      vm_paths() ++ ["-e", expression, "--" | args],
      env: [{"HOME", home} | env]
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

  describe "a signal during a control, in a VM of its own" do
    @stop ~S"""
    SwarmCodeCLI.Release.ServeControl.stop(
      probe: fn -> {:running, %{pid: 7}} end,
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
