defmodule SwarmCodeCLI.Release.Pass89aServeForegroundTest do
  @moduledoc """
  pass 89a: `ncode serve --foreground` without the real lease. The storage
  stands in for `PersistedSession.with_serve_storage/4`: it hands the serve
  a launcher and returns the serve's exit code, as the real one does after
  the domain's shutdown.
  """
  use ExUnit.Case, async: false
  @moduletag :capture_log
  import ExUnit.CaptureIO
  alias SwarmCodeCLI.Release.{PersistedSession, Serve, Words}

  setup do
    # Random, not VM-local: a folder a killed run left behind must not make
    # the next run's `mkdir!` fail (the pass's ruling, as in manifest_test).
    {:ok, _} = Application.ensure_all_started(:crypto)
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    dir = Path.join("/tmp", "scl-p89f-#{:os.getpid()}-#{suffix}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{socket: Path.join(dir, "daemon.sock"), manifest: Path.join(dir, "daemon.json")}
  end

  defp storage(test) do
    fn _boot, _log, fun ->
      send(test, :storage_opened)
      {:ok, fun.(:launcher)}
    end
  end

  defp eventually(fun, n \\ 250) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> receive(after: (20 -> eventually(fun, n - 1)))
    end
  end

  defp gated_runs(test) do
    fn ->
      send(test, {:stopping_runs, self()})
      receive(do: (:go_on -> :ok))
    end
  end

  test "a foreground serve writes its manifest; SIGTERM ends it with 143 and removes it", c do
    test = self()

    serve =
      start_supervised!(
        {Task,
         fn ->
           {code, _stderr} =
             with_io(:stderr, fn ->
               Serve.foreground(
                 signals: false,
                 storage: storage(test),
                 socket_path: c.socket,
                 storage_pids: [],
                 stop_runs: fn -> :ok end,
                 stack: [env: %{}]
               )
             end)

           send(test, {:code, code})
         end}
      )

    assert_receive :storage_opened
    assert eventually(fn -> File.exists?(c.manifest) end)
    send(serve, {:shutdown_signal, :sigterm})
    assert_receive {:code, 143}, 30_000
    refute File.exists?(c.manifest)
    refute File.exists?(c.socket)
  end

  test "a socket path that is taken is exit 1 with a sentence", c do
    File.write!(c.socket, "not a socket")

    output =
      capture_io(:stderr, fn ->
        send(
          self(),
          {:code,
           Serve.foreground(
             signals: false,
             storage: storage(self()),
             socket_path: c.socket,
             storage_pids: [],
             stop_runs: fn -> :ok end
           )}
        )
      end)

    assert_received {:code, 1}
    assert output =~ "ncode serve could not open its socket"
  end

  test "a storage refusal is reported with its own status, on stderr and in the log", c do
    refusal = fn _boot, _log, _fun ->
      {:error,
       Words.failure(
         3,
         "Another ncode session holds your conversations database.",
         "Quit it first.",
         :data_lease_held
       )}
    end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        output =
          capture_io(:stderr, fn ->
            send(
              self(),
              {:code, Serve.foreground(signals: false, storage: refusal, socket_path: c.socket)}
            )
          end)

        send(self(), {:stderr, output})
      end)

    assert_received {:code, 3}
    assert_received {:stderr, output}
    assert output =~ "holds your conversations database"

    assert log =~
             "ncode serve could not start: Another ncode session holds your conversations database. Quit it first."
  end

  test "the serve log is in the canonical state folder, whatever XDG_STATE_HOME says" do
    assert Serve.log_path() == Path.join(Serve.state_dir(), "serve.log")

    if System.get_env("XDG_STATE_HOME") in [nil, ""],
      do: assert(Path.dirname(Serve.log_path()) == Path.dirname(PersistedSession.log_path(nil)))

    home = Path.join("/tmp", "p89f-home")

    expected =
      if match?({:unix, :darwin}, :os.type()),
        do: Path.join([home, "Library", "Logs", "SwarmCode"]),
        else: Path.join([home, ".local", "state", "swarm-code"])

    previous = System.get_env("XDG_STATE_HOME")
    System.put_env("XDG_STATE_HOME", "/tmp/p89f-not-the-canonical-state")

    try do
      assert Serve.state_dir(home) == expected
    after
      if previous,
        do: System.put_env("XDG_STATE_HOME", previous),
        else: System.delete_env("XDG_STATE_HOME")
    end
  end

  defp start_serve(c, test, extra) do
    defaults = [
      signals: false,
      storage: storage(test),
      socket_path: c.socket,
      storage_pids: [],
      stop_runs: fn -> :ok end,
      on_stack: fn stack -> send(test, {:stack, stack}) end,
      stack: [env: %{}]
    ]

    start_supervised!({Task,
     fn ->
       # The serve's "listening" line goes to stderr; kept out of the run's output.
       {code, _stderr} =
         with_io(:stderr, fn -> Serve.foreground(Keyword.merge(defaults, extra)) end)

       send(test, {:code, code})
     end})
  end

  test "a SIGTERM during startup is kept and closes the serve once it is up", c do
    test = self()

    gated = fn _boot, _log, fun ->
      send(test, {:storage_opening, self()})
      receive(do: (:go -> {:ok, fun.(:launcher)}))
    end

    serve = start_serve(c, test, storage: gated)
    assert_receive {:storage_opening, opener}
    send(serve, {:shutdown_signal, :sigterm})
    send(opener, :go)
    assert_receive {:code, 143}, 30_000
    refute File.exists?(c.manifest)
  end

  test "a storage process ending closes the serve with 1", c do
    test = self()
    storage_pid = start_supervised!({Agent, fn -> :storage end}, id: :storage)
    _serve = start_serve(c, test, storage_pids: [storage_pid])
    assert_receive {:stack, _stack}, 30_000
    Process.exit(storage_pid, :kill)
    assert_receive {:code, 1}, 30_000
    refute File.exists?(c.manifest)
  end

  test "a part of the stack ending closes the serve with 1", c do
    test = self()
    _serve = start_serve(c, test, [])
    assert_receive {:stack, stack}, 30_000
    %{sessions: sessions} = :sys.get_state(stack)
    Process.exit(sessions, :kill)
    assert_receive {:code, 1}, 30_000
    refute File.exists?(c.manifest)
  end

  test "the close stops accepting, then stops the runs, then the tree", c do
    test = self()
    serve = start_serve(c, test, stop_runs: gated_runs(test))
    assert_receive {:stack, stack}, 30_000
    assert File.exists?(c.manifest)
    ref = Process.monitor(stack)
    send(serve, {:shutdown_signal, :sigterm})
    assert_receive {:stopping_runs, ^serve}, 30_000

    try do
      # The runs stop while nobody new can attach and the tree still stands.
      refute File.exists?(c.manifest)
      refute File.exists?(c.socket)
      assert %{sessions: sessions} = :sys.get_state(stack)
      assert is_pid(sessions)
      refute_received {:DOWN, ^ref, :process, ^stack, _}
    after
      send(serve, :go_on)
    end

    assert_receive {:DOWN, ^ref, :process, ^stack, _}, 60_000
    assert_receive {:code, 143}, 60_000
    refute_received {:stopping_runs, _}
  end

  @tag timeout: 120_000
  test "a stop_accepting that times out still stops the runs and the tree; the code is 1", c do
    test = self()
    serve = start_serve(c, test, stop_runs: gated_runs(test))
    assert_receive {:stack, stack}, 30_000
    ref = Process.monitor(stack)
    :ok = :sys.suspend(stack)

    try do
      send(serve, {:shutdown_signal, :sigterm})
      # stop_accepting/1 gives up after its own bound; the close goes on.
      assert_receive {:stopping_runs, ^serve}, 30_000
    after
      :ok = :sys.resume(stack)
    end

    try do
      # The resumed owner answers the late call: nobody new can attach.
      assert eventually(
               fn -> not File.exists?(c.manifest) and not File.exists?(c.socket) end,
               1_000
             )
    after
      send(serve, :go_on)
    end

    assert_receive {:DOWN, ^ref, :process, ^stack, _}, 60_000
    assert_receive {:code, 1}, 60_000
  end

  @tag timeout: 120_000
  test "a stop that times out makes the code 1 and is not tried again", c do
    test = self()
    serve = start_serve(c, test, stop_runs: gated_runs(test))
    assert_receive {:stack, stack}, 30_000
    ref = Process.monitor(stack)
    send(serve, {:shutdown_signal, :sigterm})
    assert_receive {:stopping_runs, ^serve}, 30_000
    :ok = :sys.suspend(stack)

    try do
      send(serve, :go_on)
      # stop/1 gives up after the stack's stop budget.
      assert_receive {:code, 1}, 90_000
    after
      :ok = :sys.resume(stack)
    end

    assert_receive {:DOWN, ^ref, :process, ^stack, _}, 60_000
    refute File.exists?(c.manifest)
  end

  test "a callback that raises after the start still closes the stack, and the raise goes on",
       c do
    test = self()

    assert_raise RuntimeError, "on_stack failed", fn ->
      Serve.foreground(
        signals: false,
        storage: storage(test),
        socket_path: c.socket,
        storage_pids: [],
        stop_runs: fn -> :ok end,
        stack: [env: %{}],
        on_stack: fn stack ->
          send(test, {:stack, stack, Process.monitor(stack)})
          raise "on_stack failed"
        end
      )
    end

    assert_received {:stack, stack, ref}
    assert_receive {:DOWN, ^ref, :process, ^stack, _}, 60_000
    refute File.exists?(c.manifest)
    refute File.exists?(c.socket)
  end

  test "a storage whose Repo is gone does not start the serve: exit 1, no socket", c do
    # No storage_pids: the serve looks its Repo up, and this test VM has none
    # outside a fixture world.
    assert Serve.foreground(
             signals: false,
             storage: storage(self()),
             socket_path: c.socket,
             stop_runs: fn -> :ok end,
             on_stack: fn _stack -> flunk("the serve started without its Repo") end,
             stack: [env: %{}]
           ) == 1

    refute File.exists?(c.manifest)
    refute File.exists?(c.socket)
  end

  describe "the startup hold in a real VM" do
    @describetag timeout: 60_000

    defp child_code_path do
      :code.get_path()
      |> Enum.map(&List.to_string/1)
      |> Enum.reject(&(&1 == "."))
      |> Enum.map(&Path.expand/1)
      |> Enum.uniq()
      |> Enum.flat_map(&["-pa", &1])
    end

    # The child runs the real `Serve.foreground/1`: real traps, a 1,000 ms
    # test-only close deadline, a storage gated on a stdin line, and a close
    # that blocks for ever in `stop_runs`. Its only way out after a TERM is
    # the watchdog's deadline (143).
    defp serve_script(socket, gated?) do
      """
      alias SwarmCodeCLI.Release.Serve
      # `-pa` loads no application: the serve's manifest names the daemon
      # application's version, as in a release.
      :ok = Application.load(:swarm_code_daemon)

      storage = fn _boot, _log, fun ->
        IO.puts("opening")
        if #{gated?}, do: IO.gets("")
        {:ok, fun.(:launcher)}
      end

      code =
        Serve.foreground(
          storage: storage,
          socket_path: #{inspect(socket)},
          storage_pids: [],
          stack: [env: %{}],
          close_deadline_ms: 1_000,
          on_stack: fn _stack -> IO.puts("up") end,
          stop_runs: fn ->
            IO.puts("closing")
            Process.sleep(:infinity)
          end
        )

      IO.puts("returned \#{code}")
      System.halt(code)
      """
    end

    defp start_serve_vm(c, gated?) do
      elixir = System.find_executable("elixir") || flunk("elixir executable is unavailable")
      home = Path.join(Path.dirname(c.socket), "home")
      File.mkdir_p!(home)

      port =
        Port.open({:spawn_executable, elixir}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          env: [{~c"HOME", String.to_charlist(home)}],
          args: child_code_path() ++ ["-e", serve_script(c.socket, gated?)]
        ])

      {:os_pid, os_pid} = Port.info(port, :os_pid)

      on_exit(fn ->
        System.cmd("/bin/kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
      end)

      {port, os_pid}
    end

    defp child_output(port, text, seen \\ "") do
      if seen =~ text do
        seen
      else
        receive do
          {^port, {:data, data}} ->
            child_output(port, text, seen <> data)

          {^port, {:exit_status, status}} ->
            flunk("the VM ended (#{status}) before #{inspect(text)}: #{seen}")
        after
          30_000 -> flunk("no #{inspect(text)} from the VM: #{seen}")
        end
      end
    end

    defp child_exit(port, seen \\ "") do
      receive do
        {^port, {:data, data}} -> child_exit(port, seen <> data)
        {^port, {:exit_status, status}} -> {status, seen}
      after
        20_000 -> flunk("the VM did not end: #{seen}")
      end
    end

    defp term!(os_pid), do: {_, 0} = System.cmd("/bin/kill", ["-TERM", Integer.to_string(os_pid)])

    test "a TERM while the storage opens is held; the deadline starts once it is open", c do
      {port, os_pid} = start_serve_vm(c, true)
      child_output(port, "opening")
      term!(os_pid)

      # Held: with a 1,000 ms deadline an unheld watchdog would have halted.
      receive do
        {^port, {:exit_status, status}} -> flunk("the held serve ended with #{status}")
      after
        2_000 -> :ok
      end

      true = Port.command(port, "go\n")
      assert {143, output} = child_exit(port)
      assert output =~ "closing"
      refute output =~ "returned"
    end

    test "a first TERM once the serve is up gets its deadline at once", c do
      {port, os_pid} = start_serve_vm(c, false)
      child_output(port, "up")
      term!(os_pid)
      assert {143, output} = child_exit(port)
      assert output =~ "closing"
      refute output =~ "returned"
    end
  end
end
