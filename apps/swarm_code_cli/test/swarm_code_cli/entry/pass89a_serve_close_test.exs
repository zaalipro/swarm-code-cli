defmodule SwarmCodeCLI.Release.Pass89aServeCloseTest do
  @moduledoc """
  pass 89a: a serve closing on SIGTERM with a run live. The runs are stopped
  (here `Daemon.Shutdown.run(teardown: false)`, as `signals_close_test` does)
  after the serve stopped accepting and before its tree stops, and the run is
  left `stopped`. Also the serve's shutdown mark, the close deadline's sum,
  and the real storage in isolated child VMs.
  """
  use ExUnit.Case, async: false

  @moduletag timeout: 120_000
  @moduletag :capture_log

  alias SwarmCode.Daemon.Serve.Stack
  alias SwarmCode.Daemon.Shutdown
  alias SwarmCode.Domain.{Conversations, Engine}
  alias SwarmCode.Test.C020Backend, as: Fixture
  alias SwarmCodeCLI.Release.{PersistedSession, Serve, Signals}

  setup do
    world = Fixture.setup_world("serve-close")
    {:ok, conversation} = Conversations.create(world.project.id)
    on_exit(fn -> Engine.stop_all(conversation.id) end)
    {conversation, _provider, _server} = Fixture.provider!(world, conversation, fn _ -> :hang end)
    # Random, not VM-local (the pass's ruling, as in manifest_test).
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    dir = Path.join("/tmp", "scl-p89c-#{:os.getpid()}-#{suffix}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{conversation: conversation, socket: Path.join(dir, "daemon.sock")}
  end

  test "SIGTERM stops the live run after accepting stops and before the tree, and exits 143",
       c do
    test = self()
    {:ok, run_id} = Engine.start_chat_turn(c.conversation, "hold on")
    assert Fixture.eventually(fn -> run_id in Engine.running_run_ids() end)
    manifest = Path.join(Path.dirname(c.socket), "daemon.json")

    stop_runs = fn ->
      send(test, {:stopping_runs, self()})
      receive(do: (:go_on -> :ok))
      Shutdown.run(teardown: false)
    end

    serve =
      start_supervised!({Task,
       fn ->
         # The serve's "listening" line goes to stderr; kept out of the run's output.
         {code, _stderr} =
           ExUnit.CaptureIO.with_io(:stderr, fn ->
             Serve.foreground(
               signals: false,
               storage: fn _boot, _log, fun -> {:ok, fun.(:launcher)} end,
               socket_path: c.socket,
               storage_pids: [],
               stop_runs: stop_runs,
               on_stack: fn stack -> send(test, {:stack, stack}) end,
               stack: [env: %{}]
             )
           end)

         send(test, {:code, code})
       end})

    assert_receive {:stack, stack}, 30_000
    assert File.exists?(manifest)
    ref = Process.monitor(stack)
    send(serve, {:shutdown_signal, :sigterm})
    assert_receive {:stopping_runs, ^serve}, 30_000

    try do
      # Nobody new can attach, the tree still stands, and the run still lives.
      refute File.exists?(manifest)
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

    assert [%{status: "stopped"}] =
             Enum.filter(Conversations.list_runs(c.conversation.id), &(&1.id == run_id))

    assert Engine.running_run_ids() == []
  end

  test "a signal's close of a serve may take a session's window plus the tree's stop budget" do
    assert Serve.close_deadline_ms() == Signals.deadline_ms() + Stack.stop_budget_ms()
  end

  test "the serve's shutdown mark is scoped to with_shutdown_once/1 and restored after" do
    refute PersistedSession.shutdown_taken?()
    # Outside the scope the mark does nothing: every other caller keeps its
    # fallback shutdown.
    assert :ok = PersistedSession.mark_shutdown_taken()
    refute PersistedSession.shutdown_taken?()

    assert PersistedSession.with_shutdown_once(fn ->
             before = PersistedSession.shutdown_taken?()
             :ok = PersistedSession.mark_shutdown_taken()
             {before, PersistedSession.shutdown_taken?()}
           end) == {false, true}

    # A raise inside the scope still restores the previous (absent) mark.
    assert_raise RuntimeError, fn ->
      PersistedSession.with_shutdown_once(fn ->
        :ok = PersistedSession.mark_shutdown_taken()
        raise "inside"
      end)
    end

    refute PersistedSession.shutdown_taken?()
  end

  describe "the real storage in a child VM" do
    @describetag timeout: 180_000

    defp child_code_path do
      :code.get_path()
      |> Enum.map(&List.to_string/1)
      |> Enum.reject(&(&1 == "."))
      |> Enum.map(&Path.expand/1)
      |> Enum.uniq()
      |> Enum.flat_map(&["-pa", &1])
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
          60_000 -> flunk("no #{inspect(text)} from the VM: #{seen}")
        end
      end
    end

    defp child_exit(port, seen \\ "") do
      receive do
        {^port, {:data, data}} -> child_exit(port, seen <> data)
        {^port, {:exit_status, status}} -> {status, seen}
      after
        60_000 -> flunk("the VM did not end: #{seen}")
      end
    end

    # A scratch database of the current schema, its own HOME, XDG roots,
    # config folder and socket folder (0700). Nothing points at real data.
    defp scratch(_c) do
      source = SchemaFixture.database!(:current, SwarmCode.Daemon.Test.LeaseFixture.build_root())
      database = Path.join(Path.dirname(source), "swarm_code.db")
      File.rename!(source, database)
      root = Path.dirname(database)
      suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
      sock_dir = Path.join("/tmp", "scl-p89r-#{:os.getpid()}-#{suffix}")
      File.mkdir_p!(sock_dir)
      File.chmod!(sock_dir, 0o700)
      on_exit(fn -> File.rm_rf!(sock_dir) end)

      %{
        database: database,
        root: root,
        socket: Path.join(sock_dir, "daemon.sock"),
        gate: Path.join(root, "gate"),
        marker: Path.join(root, "project/session-end.log")
      }
    end

    # The child's prelude: test application env set by hand (`-pa` loads no
    # config), and the test boot built inside the child (its closures cannot
    # cross the VM boundary), as in `repo_launcher_test.exs`.
    defp prelude(s) do
      """
      :ok = Application.load(:tzdata)
      Application.put_env(:tzdata, :autoupdate, :disabled)
      :ok = Application.load(:swarm_code_daemon)
      Application.put_env(:swarm_code_daemon, :domain_config_dir, #{inspect(Path.join(s.root, "config"))})
      Application.put_env(:swarm_code_daemon, :summarize_agents, false)
      alias SwarmCodeCLI.Release.{PersistedSession, Serve}
      database = #{inspect(s.database)}
      root = #{inspect(s.root)}
      uid = File.stat!(root).uid
      none = fn -> :none end
      active = fn -> {:active, %{pid: 731, application: "SwarmCode"}} end

      boot = fn detector ->
        [
          platform: :linux,
          mode: :test,
          home: root,
          env: Map.new(~w(XDG_DATA_HOME XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_RUNTIME_DIR), &{&1, root}),
          database_path: database,
          app_version: "0.2.2",
          desktop_detector: detector,
          directory_ensure: fn path, owner ->
            case File.mkdir(path) do
              :ok -> File.chmod!(path, 0o700)
              {:error, :eexist} -> :ok
            end

            SwarmCode.Daemon.Platform.PrivateDirectory.ensure(path, owner)
          end,
          identity: fn ->
            {:ok,
             %SwarmCode.Daemon.Platform.ProcessIdentity{
               uid: uid,
               pid: String.to_integer(System.pid()),
               process_start_id: "serve-real-storage",
               boot_id: "serve-real-storage"
             }}
          end
        ]
      end

      log = Path.join(root, "serve.log")

      step = fn name, ok? -> IO.puts(if ok?, do: "step \#{name} ok", else: "step \#{name} FAILED") end
      """
    end

    defp start_child(s, body) do
      elixir = System.find_executable("elixir") || flunk("elixir executable is unavailable")

      env =
        [{"HOME", s.root}, {"SWARM_CODE_CONFIG_DIR", Path.join(s.root, "config")}] ++
          for(
            x <- ~w(XDG_DATA_HOME XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_RUNTIME_DIR),
            do: {x, s.root}
          )

      port =
        Port.open({:spawn_executable, elixir}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          env: for({k, v} <- env, do: {String.to_charlist(k), String.to_charlist(v)}),
          args: child_code_path() ++ ["-e", prelude(s) <> body]
        ])

      {:os_pid, os_pid} = Port.info(port, :os_pid)

      on_exit(fn ->
        System.cmd("/bin/kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
      end)

      {port, os_pid}
    end

    test "both launcher arities, a refusal, a callback failure and the lease re-acquired", c do
      s = scratch(c)

      {port, _} =
        start_child(s, """
        step.("foundation",
          PersistedSession.with_foundation([boot_config: boot.(none)], fn -> :foundation end) ==
            {:ok, :foundation})

        step.("serve",
          PersistedSession.with_serve_storage(boot.(none), log, fn launcher ->
            if is_pid(launcher) and SwarmCode.Daemon.RepoLauncher.status(launcher).phase == :live,
              do: :serve,
              else: :not_ready
          end) == {:ok, :serve})

        step.("refusal",
          match?(
            {:error, %{status: 3, code: :desktop_active}},
            PersistedSession.with_serve_storage(boot.(active), log, fn _ -> :never end)
          ))

        step.("callback",
          match?(
            {:error, %{status: 1, reason: :unexpected_error}},
            PersistedSession.with_serve_storage(boot.(none), log, fn _ -> raise "callback failed" end)
          ))

        step.("again",
          PersistedSession.with_foundation([boot_config: boot.(none)], fn -> :again end) ==
            {:ok, :again})

        System.halt(0)
        """)

      assert {0, output} = child_exit(port)

      for name <- ~w(foundation serve refusal callback again),
          do: assert(output =~ "step #{name} ok")

      refute output =~ "FAILED"
    end

    test "a TERM closes a real serve with one Daemon.Shutdown: one session_end, then the lease is free",
         c do
      s = scratch(c)
      project_root = Path.dirname(s.marker)

      {port, os_pid} =
        start_child(s, """
        project_root = #{inspect(project_root)}
        File.mkdir_p!(Path.join(project_root, ".swarm_code"))

        File.write!(
          Path.join(project_root, ".swarm_code/config.json"),
          ~s({"hooks":{"session_end":[{"command":"echo \\\\"$NCODE_EVENT\\\\" >> '#{s.marker}'"}]}})
        )

        code =
          Serve.foreground(
            boot: boot.(none),
            socket_path: #{inspect(s.socket)},
            stack: [env: %{}],
            on_stack: fn _stack ->
              alias SwarmCode.Domain.Projects
              {:ok, project} = Projects.create(%{name: "Hooked", root_path: project_root})
              {:ok, project} = Projects.trust(project)
              {:ok, _} = Projects.touch(project)
              IO.puts("up")
            end
          )

        System.halt(code)
        """)

      child_output(port, "up")
      {_, 0} = System.cmd("/bin/kill", ["-TERM", Integer.to_string(os_pid)])
      assert {143, _output} = child_exit(port)
      # B42: the serve's close ran Daemon.Shutdown; the storage's close did not run it again.
      assert File.read!(s.marker) |> String.split("\n", trim: true) == ["session_end"]

      {again, _} =
        start_child(s, """
        step.("again", PersistedSession.with_foundation([boot_config: boot.(none)], fn -> :again end) == {:ok, :again})
        System.halt(0)
        """)

      assert {0, output} = child_exit(again)
      assert output =~ "step again ok"
    end

    # B45: a TERM while the storage opens, then a refusal whose cleanup
    # stalls at its entry: the hold has ended, so the deadline (1,000 ms
    # here) halts with 143.
    test "a held startup refusal with a stalled cleanup ends at the deadline", c do
      s = scratch(c)

      {port, os_pid} =
        start_child(s, """
        gate = #{inspect(s.gate)}

        gated = fn ->
          IO.puts("opening")
          wait = fn wait -> if File.exists?(gate), do: :ok, else: (Process.sleep(20); wait.(wait)) end
          wait.(wait)
          active.()
        end

        code =
          Serve.foreground(
            boot: boot.(gated),
            socket_path: #{inspect(s.socket)},
            stack: [env: %{}],
            close_deadline_ms: 1_000,
            after_hold: fn ->
              IO.puts("cleanup")
              Process.sleep(:infinity)
            end
          )

        System.halt(code)
        """)

      child_output(port, "opening")
      {_, 0} = System.cmd("/bin/kill", ["-TERM", Integer.to_string(os_pid)])
      File.write!(s.gate, "")
      assert {143, output} = child_exit(port)
      assert output =~ "cleanup"
    end

    test "a refusal without a signal or a stall keeps its own status", c do
      s = scratch(c)

      {port, _} =
        start_child(s, """
        System.halt(Serve.foreground(boot: boot.(active), socket_path: #{inspect(s.socket)}, stack: [env: %{}]))
        """)

      assert {3, output} = child_exit(port)
      assert output =~ "The ncode app is open"
    end
  end
end
