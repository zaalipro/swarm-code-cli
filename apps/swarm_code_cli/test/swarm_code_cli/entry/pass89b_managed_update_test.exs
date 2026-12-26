defmodule SwarmCodeCLI.Release.Pass89bManagedUpdateTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias SwarmCode.Daemon.Serve.{Claim, Sessions, Stack}
  alias SwarmCode.Domain
  alias SwarmCode.Domain.Tools.BackgroundProcs
  alias SwarmCode.Protocol.{Scope, ServiceRequest}
  alias SwarmCode.Test.{C020Backend, ServeStackOwner}
  alias SwarmCodeCLI.Release.{Attach, Managed, Serve, ServeClient, ServeControl}
  alias SwarmCodeCLI.Test.ChildVM

  setup do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    world = C020Backend.setup_world("update-#{suffix}")
    {:ok, root} = Domain.Tools.Path.real_path(world.root)
    {:ok, _} = Domain.Projects.update(world.project, %{root_path: root})
    home = Path.join("/tmp", "u89-#{suffix}")
    File.mkdir!(home)
    on_exit(fn -> File.rm_rf!(home) end)
    {:ok, paths} = Attach.paths(home)
    File.mkdir_p!(Path.dirname(paths.socket))
    File.chmod!(Path.dirname(paths.socket), 0o700)
    %{home: home, socket: paths.socket, open: Attach.open_params(root, :new, interactive: true)}
  end

  # Only the database lease and the runtime-wide teardown are stand-ins. The
  # real foreground loop owns the stack and orders the close, including EOF.
  defp foreground(c, opts \\ []) do
    test = self()

    {other, opts} = Keyword.pop(opts, :other_installation, false)

    start = fn opts ->
      opts =
        if other,
          do: Keyword.put(opts, :installation, ServeControl.installation(c.home)),
          else: opts

      with {:ok, stack, info} <- Stack.start(opts) do
        send(test, {:started, stack, info})
        {:ok, stack, info}
      end
    end

    owner =
      start_supervised!(
        {Task,
         fn ->
           {code, _} =
             ExUnit.CaptureIO.with_io(:stderr, fn ->
               Serve.foreground(
                 signals: false,
                 storage: fn _, _, run -> {:ok, run.(:launcher)} end,
                 socket_path: c.socket,
                 storage_pids: [],
                 stack: [env: %{}] ++ opts,
                 stack_api: [start: start],
                 stop_runs: fn -> send(test, {:stop_runs, File.exists?(c.socket)}) end
               )
             end)

           send(test, {:exit_code, code})
         end},
        id: :foreground
      )

    assert_receive {:started, stack, info}, 10_000
    on_exit(fn -> Stack.stop(stack) end)
    Map.put(info, :owner, owner)
  end

  defp lobby(info) do
    {:ok, client, _} = ServeClient.connect(info.socket, info.nonce)
    client
  end

  defp status(info) do
    {:ok, result} = Managed.status(fn -> {:running, info} end, "session")
    result
  end

  defp update(info),
    do: %{
      "epoch" => info.source_epoch,
      "update" => "if_idle",
      "installation" => ServeControl.installation()
    }

  defp busy(info, client) do
    assert {:error, "busy"} = ServeClient.profile(client, update(info))
    assert status(info)["update"] == "busy"
    assert :atomics.get(info.closing, 1) == 0
    refute_received {:stop_runs, _}
  end

  defp closed(info, timeout \\ 5_000) do
    assert_receive {:stop_runs, false}, timeout
    assert_receive {:exit_code, 0}, 5_000
    refute File.exists?(info.manifest)
    refute File.exists?(info.socket)
    refute_received {:stop_runs, _}
  end

  defp managed(c, action) do
    entry = ~s|SwarmCodeCLI.Release.main(["managed-v1", "#{action}"])|

    ChildVM.start(System.find_executable("elixir"), ChildVM.code_path() ++ ["-e", entry, "--"], [
      {"HOME", c.home}
    ])
  end

  defp event("ncode-v1:" <> json), do: Jason.decode!(json)

  test "managed status reports the service version and apply acknowledges the epoch before clean exit",
       c do
    info = foreground(c)
    epoch = info.source_epoch
    assert {0, output} = ChildVM.exit_status(managed(c, "status"), 10_000)

    assert %{
             "epoch" => ^epoch,
             "state" => "running",
             "protocol" => 1,
             "update" => "idle",
             "version" => version
           } = event(output)

    assert version == to_string(Application.spec(:swarm_code_daemon, :vsn))
    child = managed(c, "apply")
    assert event(ChildVM.output_until(child, "\n", 10_000)) == %{"ready" => epoch}
    refute Map.has_key?(event(output), "installation")
    frame = Jason.encode!(%{"epoch" => epoch, "update" => "if_idle"})

    true =
      Port.command(child.port, [String.pad_leading(to_string(byte_size(frame)), 8, "0"), frame])

    assert {0, answer} = ChildVM.exit_status(child, 10_000)
    assert event(answer) == %{"epoch" => epoch, "update" => "closing"}
    closed(info)
  end

  test "a same-version service running from another installation cannot be closed", c do
    info = foreground(c, other_installation: true)
    assert {:error, "incompatible"} = Managed.status(fn -> {:running, info} end, "session")
    child = managed(c, "apply")
    assert event(ChildVM.output_until(child, "\n", 10_000)) == %{"ready" => info.source_epoch}
    frame = Jason.encode!(%{"epoch" => info.source_epoch, "update" => "if_idle"})

    true =
      Port.command(child.port, [String.pad_leading(to_string(byte_size(frame)), 8, "0"), frame])

    assert {1, answer} = ChildVM.exit_status(child, 10_000)
    assert event(answer) == %{"error" => "stale"}
    assert :atomics.get(info.closing, 1) == 0
    assert File.exists?(info.manifest)
    refute_received {:stop_runs, _}
  end

  test "the SSH frame cannot supply another installation's identity", c do
    info = foreground(c, other_installation: true)
    child = managed(c, "apply")
    assert event(ChildVM.output_until(child, "\n", 10_000)) == %{"ready" => info.source_epoch}
    frame = Jason.encode!(%{update(info) | "installation" => ServeControl.installation(c.home)})

    true =
      Port.command(child.port, [String.pad_leading(to_string(byte_size(frame)), 8, "0"), frame])

    assert {1, answer} = ChildVM.exit_status(child, 10_000)
    assert event(answer) == %{"error" => "invalid"}
    assert :atomics.get(info.closing, 1) == 0
  end

  test "installation identity changes when a new tree takes the same path", c do
    path = Path.join(c.home, "release")
    File.mkdir!(path)
    id = ServeControl.installation(path)
    assert is_binary(id)
    File.rename!(path, path <> ".old")
    assert is_nil(ServeControl.installation(path))
    File.mkdir!(path)
    refute ServeControl.installation(path) == id
  end

  test "a stack without a foreground close owner reports its own version but never advertises or accepts an update",
       c do
    test = self()
    opts = [socket_path: c.socket, version: "2.3.4", env: %{}]

    start_supervised!({Task, fn -> ServeStackOwner.own(test, opts) end},
      shutdown: Stack.stop_budget_ms() + 1_000
    )

    assert_receive {:stack, {:ok, _, info}}, 10_000
    result = status(info)
    refute Map.has_key?(result, "update")
    assert result["version"] == "2.3.4"
    assert {:error, "busy"} = ServeClient.profile(lobby(info), update(info))
    assert :atomics.get(info.closing, 1) == 0
  end

  test "only an exact global if_idle request is valid, and a stale epoch never closes the current serve",
       c do
    info = foreground(c)
    send(info.owner, {:serve_update, make_ref()})
    client = lobby(info)
    global = %Scope{kind: :global, id: nil, generation: 0}
    wire = Map.merge(update(info), %{"op" => "profile.v1", "timeout_ms" => 5_000})
    assert {:ok, %ServiceRequest{operation: :profile}} = ServiceRequest.decode(wire, global)

    assert {:error, _} =
             ServiceRequest.decode(wire, %{global | kind: :conversation, id: Ecto.UUID.generate()})

    for bad <- [
          Map.delete(wire, "epoch"),
          Map.delete(wire, "installation"),
          %{wire | "installation" => nil},
          %{wire | "installation" => String.duplicate("a", 65)},
          %{wire | "installation" => String.duplicate("z", 64)},
          %{wire | "epoch" => 1},
          %{wire | "update" => nil},
          %{wire | "update" => "force"},
          Map.put(wire, "id", Ecto.UUID.generate()),
          Map.put(wire, "revision", 0),
          Map.put(wire, "extra", true)
        ] do
      assert {:error, _} = ServiceRequest.decode(bad, global)
      assert {:error, _} = ServeClient.profile(client, Map.drop(bad, ~w(op timeout_ms)))
    end

    assert {:error, "stale"} =
             ServeClient.profile(client, %{update(info) | "epoch" => Ecto.UUID.generate()})

    assert status(info)["update"] == "idle"
    assert :atomics.get(info.closing, 1) == 0
    refute_received {:stop_runs, _}
  end

  test "the same admission lane excludes an open in progress, its reservation, the connected client and the grace after disconnect",
       c do
    test = self()

    opener = fn params, env, holders ->
      send(test, {:opening, self()})

      receive do
        :proceed -> Sessions.open_session(params, env, holders)
      end
    end

    info = foreground(c, opener: opener)
    client = lobby(info)
    another = lobby(info)
    assert status(info)["update"] == "idle"

    start_supervised!(
      {Task, fn -> send(test, {:opened, ServeClient.open_session(another, c.open)}) end},
      id: :open
    )

    assert_receive {:opening, worker}, 2_000
    assert Sessions.count(info.sessions) == 0
    busy(info, client)
    send(worker, :proceed)
    assert_receive {:opened, {:ok, opened}}, 5_000
    busy(info, client)
    holder = Claim.holder(opened.conversation_id)

    peer =
      start_supervised!(
        {Task,
         fn ->
           {:ok, %{backend: ^holder}} = Sessions.admit(info.sessions, opened.nonce)
           send(test, :connected)

           receive do
             :leave -> :ok
           end
         end},
        id: :peer
      )

    assert_receive :connected, 2_000
    busy(info, client)
    send(peer, :leave)
    idle_table = :sys.get_state(info.sessions).idle_table
    assert C020Backend.eventually(fn -> Sessions.idle_holder?(idle_table, holder) end)
    busy(info, client)
    assert Claim.holder(opened.conversation_id) == holder

    # Keep the fixture Repo alive through the ordinary shutdown of this backend.
    send(info.owner, {:shutdown_signal, :sigterm})
    assert_receive {:exit_code, 143}, 5_000
  end

  test "an accepted update fences both existing and new lobbies until the requesting connection closes",
       c do
    info = foreground(c)
    client = lobby(info)
    other = lobby(info)

    assert ServeClient.profile(client, update(info)) ==
             {:ok, %{"epoch" => info.source_epoch, "update" => "closing"}}

    assert :atomics.get(info.closing, 1) == 1
    assert {:error, {:refused, :session_unavailable, _}} = ServeClient.open_session(other, c.open)
    assert {:error, "busy"} = ServeClient.profile(other, update(info))
    assert :error = Sessions.admit(info.sessions, info.nonce)
    assert Sessions.count(info.sessions) == 0
    ServeClient.close(other)
    refute_received {:stop_runs, _}
    assert File.exists?(info.manifest)
    ServeClient.close(client)
    # EOF, not the longer fallback, must trigger the normal close.
    closed(info, 1_500)
  end

  test "the update watchdog ends a stuck foreground close without an OS signal", c do
    {code, output} = watchdog_child(c, :close)
    assert output =~ "entered shutdown"
    assert code == 1
  end

  test "the update watchdog stays armed through storage shutdown", c do
    {code, output} = watchdog_child(c, :storage)
    assert output =~ "closing storage"
    assert code == 1
  end

  test "a successful update disarms the watchdog even if its caller stays up", c do
    {code, output} = watchdog_child(c, :clean)
    assert output =~ "storage closed"
    assert code == 0
  end

  defp watchdog_child(c, stall) do
    entry = """
    stall = #{inspect(stall)}
    wait = fn ->
      receive do
        {:shutdown_signal, _} -> System.halt(42)
      after
        3_000 -> System.halt(43)
      end
    end
    start = fn _ ->
      closing = :atomics.new(1, [])
      :atomics.put(closing, 1, 1)
      send(self(), {:serve_update, closing})
      {:ok, self(), %{closing: closing, sessions: self()}}
    end
    ok = fn _ -> :ok end
    code = SwarmCodeCLI.Release.Serve.foreground(
      close_deadline_ms: 300,
      storage: fn _, _, run ->
        result = run.(:launcher)
        IO.puts("closing storage")
        if stall == :storage, do: wait.()
        IO.puts("storage closed")
        {:ok, result}
      end,
      socket_path: #{inspect(c.socket)},
      storage_pids: [],
      stack_api: [start: start, stop_accepting: ok, quiesce: ok, stop: ok],
      stop_runs: fn ->
        IO.puts("entered shutdown")
        if stall == :close, do: wait.()
      end
    )
    receive do
      {:shutdown_signal, _} -> System.halt(42)
    after
      1_000 -> System.halt(code)
    end
    """

    child =
      ChildVM.start(
        System.find_executable("elixir"),
        ChildVM.code_path() ++ ["-e", entry, "--"],
        [{"HOME", c.home}]
      )

    ChildVM.exit_status(child, 10_000)
  end

  test "a client that keeps its socket open cannot stall an accepted close", c do
    info = foreground(c)
    assert {:ok, %{"update" => "closing"}} = ServeClient.profile(lobby(info), update(info))
    closed(info)
  end

  test "detached owners, pending chains and background work prevent update with no sessions", c do
    info = foreground(c)
    client = lobby(info)
    run = Ecto.UUID.generate()
    cid = Ecto.UUID.generate()
    assert Sessions.count(info.sessions) == 0

    for {key, value} <- [
          {{:run, run}, {cid, "chat"}},
          {{:chain, cid, run}, nil},
          {{:workflow, run}, nil},
          {{:workflow_resume, run}, nil},
          {{:research, run}, nil},
          {{:swarm_launch, cid}, nil},
          {{:run, run}, :unknown}
        ] do
      {:ok, _} = Registry.register(Domain.Registry, key, value)
      busy(info, client)
      Registry.unregister(Domain.Registry, key)
    end

    keys = BackgroundProcs.put(run, [2_147_483_647], "fixture")

    try do
      busy(info, client)
    after
      BackgroundProcs.delete(keys)
    end

    task =
      Task.Supervisor.async_nolink(Domain.TaskSupervisor, fn ->
        receive do
          :done -> :ok
        end
      end)

    try do
      busy(info, client)
    after
      send(task.pid, :done)
      Task.await(task)
    end

    assert C020Backend.eventually(fn -> status(info)["update"] == "idle" end)
  end

  test "a research handing off to a pending report during the idle check cannot be missed", c do
    info = foreground(c)
    client = lobby(info)
    owner = self()
    supervisor = Process.whereis(Domain.Research.Supervisor)
    key = {:research, System.unique_integer([:positive])}
    {:ok, _} = Registry.register(Domain.Registry, key, nil)
    :ok = :sys.suspend(supervisor)

    pending =
      try do
        start_supervised!(
          {Task, fn -> send(owner, {:answer, ServeClient.profile(client, update(info))}) end},
          id: :request
        )

        assert C020Backend.eventually(
                 fn ->
                   match?(
                     {:message_queue_len, n} when n > 0,
                     Process.info(supervisor, :message_queue_len)
                   )
                 end,
                 8
               )

        # The report task starts before the retiring server gives up its registry key.
        task =
          Task.Supervisor.async_nolink(Domain.TaskSupervisor, fn ->
            receive do
              :done -> :ok
            end
          end)

        Registry.unregister(Domain.Registry, key)
        task
      after
        :sys.resume(supervisor)
      end

    try do
      assert_receive {:answer, {:error, "busy"}}, 2_000
      assert :atomics.get(info.closing, 1) == 0
      refute_received {:stop_runs, _}
    after
      send(pending.pid, :done)
      Task.await(pending)
    end

    assert C020Backend.eventually(fn -> status(info)["update"] == "idle" end)
  end

  test "an owner-exit cleanup keeps the service busy until the guardian has finished", c do
    info = foreground(c)
    client = lobby(info)
    parent = self()

    cleanup = fn ->
      send(parent, {:cleaning, self()})

      receive do
        :done -> :ok
      after
        5_000 -> :timeout
      end
    end

    owner =
      start_supervised!(
        {Task,
         fn ->
           Domain.OSProcess.run("sh", ["-c", "printf 'ready\\n'; read -r wait"],
             on_line: {fn "ready", _ -> send(parent, :copying) end, nil},
             on_owner_exit: cleanup,
             timeout: 10_000
           )
         end},
        id: :copy
      )

    assert_receive :copying, 2_000
    monitor = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}, 2_000
    assert_receive {:cleaning, guardian}, 5_000
    ref = Process.monitor(guardian)

    try do
      refute List.keymember?(Domain.OSProcess.tracked_guards(), guardian, 0)
      busy(info, client)
    after
      send(guardian, :done)
    end

    assert_receive {:DOWN, ^ref, :process, ^guardian, :normal}, 2_000
    assert C020Backend.eventually(fn -> status(info)["update"] == "idle" end)
  end

  test "a missing runtime component is not evidence of idleness", c do
    info = foreground(c)
    client = lobby(info)
    assert status(info)["update"] == "idle"
    stop_supervised!(Domain.Repo)
    assert {:error, "busy"} = ServeClient.profile(client, update(info))
    assert :atomics.get(info.closing, 1) == 0
    refute_received {:stop_runs, _}
  end

  test "slow advisory checks cannot queue ahead of a fresh lobby hello", c do
    info = foreground(c)
    clients = for _ <- 1..6, do: lobby(info)
    parent = self()
    runs = Domain.Engine.RunSupervisor
    :ok = :sys.suspend(runs)

    try do
      :ok = :sys.suspend(info.sessions)

      try do
        for client <- clients do
          start_supervised!(
            {Task,
             fn ->
               send(
                 parent,
                 {:probe, ServeClient.profile(client, %{"epoch" => info.source_epoch})}
               )
             end},
            id: client
          )
        end

        assert C020Backend.eventually(
                 fn ->
                   {:messages, messages} = Process.info(info.sessions, :messages)

                   Enum.count(messages, &match?({:"$gen_call", _, {:profile_status, _}}, &1)) ==
                     length(clients)
                 end,
                 50
               )
      after
        :sys.resume(info.sessions)
      end

      fresh = lobby(info)
      ServeClient.close(fresh)
      for _ <- clients, do: assert_receive({:probe, {:ok, %{"update" => "busy"}}}, 2_000)
      assert :atomics.get(info.closing, 1) == 0
    after
      :sys.resume(runs)
      Enum.each(clients, &ServeClient.close/1)
    end
  end

  test "an unresponsive run owner is busy, not an indefinitely blocked sessions table", c do
    info = foreground(c)
    client = lobby(info)
    runs = Domain.Engine.RunSupervisor
    :ok = :sys.suspend(runs)

    try do
      test = self()

      start_supervised!(
        {Task, fn -> send(test, {:answer, ServeClient.profile(client, update(info))}) end},
        id: :request
      )

      assert_receive {:answer, {:error, "busy"}}, 2_000
      assert Sessions.count(info.sessions) == 0
      assert :atomics.get(info.closing, 1) == 0
    after
      :sys.resume(runs)
    end

    assert status(info)["update"] == "idle"
  end
end
