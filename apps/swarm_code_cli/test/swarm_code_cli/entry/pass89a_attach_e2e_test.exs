defmodule SwarmCodeCLI.Release.Pass89aAttachE2ETest do
  @moduledoc """
  pass 89a: `ncode -p` attached to a real serve stack on the fixture database
  and a loopback model: the turn runs in the serve, the answer comes back
  through the session's socket, and the serve keeps running after the
  one-shot ends. Each test starts its own stack (`start_stack/2`).
  """
  use ExUnit.Case, async: false
  @moduletag timeout: 120_000
  @moduletag :capture_log
  import ExUnit.CaptureIO

  alias SwarmCode.Daemon.Serve.{Claim, Sessions, Stack}
  alias SwarmCode.Daemon.Service.{RunProcesses, SessionConfiguration}
  alias SwarmCode.Domain.{Conversations, Engine, Projects}
  alias SwarmCode.Domain.Engine.RunServer
  alias SwarmCode.Test.C020Backend, as: Fixture
  alias SwarmCode.Test.ServeStackOwner
  alias SwarmCodeCLI.Release.{Acp, Headless, ServeClient}
  alias SwarmCodeCLI.Test.{AcpPipe, FakeServe}

  # What an attached -p reads from this process's env (C25, C54).
  @env_names ~w(SWARM_MODEL_OVERRIDE NCODE_EFFORT SWARM_EFFORT)
  @acp_refusal "ncode acp cannot attach to ncode serve yet. Stop ncode serve (ncode serve stop) to use ncode acp."

  setup do
    # C27: random, not VM-local, and short (the socket path limit).
    {:ok, _} = Application.ensure_all_started(:crypto)
    suffix = "#{:os.getpid()}-#{Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)}"
    world = Fixture.setup_world("attach-#{suffix}")
    # `SessionSelection.open/2` matches the project by its real path
    # (`System.tmp_dir!()` is a symlink on macOS).
    {:ok, real} = SwarmCode.Domain.Tools.Path.real_path(world.root)
    {:ok, project} = Projects.update(world.project, %{root_path: real})
    {:ok, project} = Projects.trust(project)
    world = %{world | root: real, project: project}

    # C25/C54: neither the shell's env nor an earlier test's serve decides an open.
    saved = Map.new(@env_names, &{&1, System.get_env(&1)})
    Enum.each(@env_names, &System.delete_env/1)
    SessionConfiguration.clear_override()
    SessionConfiguration.clear_env_effort()

    on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      SessionConfiguration.clear_override()
      SessionConfiguration.clear_env_effort()
    end)

    {:ok, conversation} = Conversations.create(project.id)

    {conversation, _provider, _server} =
      Fixture.provider!(world, conversation, fn _ -> {:text, "attached-ok"} end)

    dir = Path.join("/tmp", "p89a-#{suffix}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{world: world, conversation: conversation, socket: Path.join(dir, "daemon.sock")}
  end

  # C23: the stack's owner is a process of the test supervisor, started after
  # the fixture Repo, so the stack is stopped (and joined) before the Repo.
  # C27: a grace long enough for a client's connect and hello after its open.
  defp start_stack(c, extra \\ []) do
    test = self()

    opts =
      Keyword.merge(
        [socket_path: c.socket, version: "1.0.0", env: %{}, grace_ms: 1_000, idle_check_ms: 50],
        extra
      )

    start_supervised!(
      Supervisor.child_spec({Task, fn -> ServeStackOwner.own(test, opts) end},
        id: :stack_owner,
        shutdown: Stack.stop_budget_ms() + 1_000
      )
    )

    assert_receive {:stack, {:ok, stack, info}}, 10_000

    probe = %{
      socket: info.socket,
      nonce: info.nonce,
      source_epoch: info.source_epoch,
      version: "1.0.0",
      pid: 1,
      body_version: 1,
      started_at: "2026-12-11T10:00:00Z"
    }

    Map.merge(c, %{stack: stack, info: info, probe: probe})
  end

  defp attach(c), do: fn nil -> {:attach, c.probe} end

  # C18/C48: later keys win, so a test's `project_root:` reaches Headless.run.
  # Every attached run stays out of the local storage and the real log.
  defp opts(c, extra) do
    Keyword.merge(
      [
        project_root: c.world.root,
        attach: attach(c),
        route_logs: false,
        with_saved_session: fn _opts, _fun -> flunk("an attached -p opened its own storage") end
      ],
      extra
    )
  end

  defp headless(mode, options) do
    stdout =
      capture_io(fn ->
        capture_io(:stderr, fn -> send(self(), {:code, Headless.run(mode, options)}) end)
      end)

    assert_received {:code, code}
    {code, stdout}
  end

  # As headless/2, with what the run printed on stderr.
  defp headless_with_stderr(mode, options) do
    test = self()

    stdout =
      capture_io(fn ->
        stderr =
          capture_io(:stderr, fn -> send(test, {:code, Headless.run(mode, options)}) end)

        send(test, {:stderr, stderr})
      end)

    assert_received {:code, code}
    assert_received {:stderr, stderr}
    {code, stdout, stderr}
  end

  # GB5c-B20: a caller the test kills is a temporary child of the test
  # supervisor, so a failure before the kill leaves no caller behind.
  defp start_caller(id, fun),
    do: start_supervised!(Supervisor.child_spec({Task, fun}, id: id, restart: :temporary))

  # R3-11.4: the one-shot says which runs it tracks, from its own process.
  defp hook(test), do: fn info -> send(test, {:tracked, self(), info}) end

  # The first model call waits for the test; any later one answers at once.
  defp held_reply(test) do
    fn
      1 ->
        send(test, {:held, self()})

        receive do
          :release -> {:text, "late-ok"}
        end

      _turn ->
        {:text, "ok"}
    end
  end

  test "-p answers through the serve, and the serve keeps running", c do
    c = start_stack(c)
    {:ok, output} = StringIO.open("")

    capture_io(:stderr, fn ->
      code =
        Headless.run(
          {:prompt, "hello serve", :json},
          opts(c, conversation: c.conversation.id, output: output)
        )

      send(self(), {:code, code})
    end)

    assert_received {:code, 0}
    {_, text} = StringIO.contents(output)
    summary = text |> String.split("\n", trim: true) |> List.last() |> Jason.decode!()
    assert summary["state"] == "done"
    assert summary["text"] =~ "attached-ok"
    assert summary["conversation_id"] == c.conversation.id
    assert Fixture.eventually(fn -> Sessions.count(c.info.sessions) == 0 end)
    # T11-F10: the serve still answers after the one-shot (a stopped stack
    # would also show no session). The nonce is never part of a message.
    assert {:ok, client, _hello} =
             ServeClient.connect(c.probe.socket, c.probe.nonce, timeout: 2_000)

    assert :ok = ServeClient.close(client)
  end

  # C28 (U39): the lobby client of the open is gone while the session's own
  # connection still carries the turn.
  test "the lobby client closes once the session is open, while the turn goes on", c do
    c = start_stack(c)
    test = self()

    {conversation, _provider, _server} =
      Fixture.provider!(c.world, c.conversation, held_reply(test))

    lobby_on_start = fn pid ->
      send(test, {:lobby, pid})

      receive do
        :go -> :ok
      after
        5_000 -> :ok
      end
    end

    # U34 (C23): the outer `after` stops the conversation's runs however the
    # body ends, a timeout waiting for `:held` included; the inner one
    # releases the model once its handler is known.
    try do
      one_shot =
        start_supervised!(
          {Task,
           fn ->
             {status, out} =
               headless(
                 {:prompt, "answer later", :json},
                 opts(c,
                   conversation: conversation.id,
                   lobby_on_start: lobby_on_start,
                   tracked_hook: hook(test)
                 )
               )

             send(test, {:done, status, out})
           end},
          id: :lobby_one_shot
        )

      assert_receive {:lobby, lobby}, 10_000
      lobby_ref = Process.monitor(lobby)
      send(lobby, :go)
      assert_receive {:held, handler}, 30_000

      try do
        assert_receive {:tracked, pid, {:started, [_ | _]}}, 30_000
        %{client: source} = :sys.get_state(pid)
        source_ref = Process.monitor(source)
        task_ref = Process.monitor(one_shot)
        assert_receive {:DOWN, ^lobby_ref, :process, ^lobby, _}, 5_000
        refute_received {:DOWN, ^source_ref, :process, _, _}
        refute_received {:DOWN, ^task_ref, :process, _, _}
        send(handler, :release)
        assert_receive {:done, 0, out}, 30_000
        assert Jason.decode!(out)["text"] =~ "late-ok"
      after
        send(handler, :release)
      end
    after
      Engine.stop_all(conversation.id)
    end
  end

  # C20/C49 (F121): a second -p within the grace reuses the clientless backend.
  test "a second -p on the same conversation reuses the serve's backend", c do
    c = start_stack(c, grace_ms: 10_000)

    reply = fn
      1 -> {:text, "first-ok"}
      _turn -> {:text, "second-ok"}
    end

    {conversation, _provider, _server} = Fixture.provider!(c.world, c.conversation, reply)

    {code, out} = headless({:prompt, "one", :json}, opts(c, conversation: conversation.id))
    assert code == 0
    assert Jason.decode!(out)["text"] =~ "first-ok"
    holder = Claim.holder(conversation.id)
    assert is_pid(holder)
    assert Sessions.count(c.info.sessions) == 1

    # The serve has seen the first client leave: the next open reattaches
    # instead of finding a connected holder (conversation_busy).
    assert Fixture.eventually(fn ->
             Enum.all?(:sys.get_state(c.info.sessions).sessions, fn {_backend, session} ->
               session.clients == 0
             end)
           end)

    {code, out} = headless({:prompt, "two", :json}, opts(c, conversation: conversation.id))
    assert code == 0
    second = Jason.decode!(out)
    assert second["text"] =~ "second-ok"
    assert second["conversation_id"] == conversation.id
    assert Claim.holder(conversation.id) == holder
    assert Sessions.count(c.info.sessions) == 1
  end

  test "--model is refused while attached, as an option or as the launcher's env", c do
    c = start_stack(c)
    {code, stdout} = headless({:prompt, "x", :json}, opts(c, model: "other"))
    assert code == 2
    assert Jason.decode!(stdout)["reason"] == "usage"

    System.put_env("SWARM_MODEL_OVERRIDE", "other")
    {code, stdout} = headless({:prompt, "x", :json}, opts(c, []))
    System.delete_env("SWARM_MODEL_OVERRIDE")
    assert code == 2
    assert Jason.decode!(stdout)["reason"] == "usage"
  end

  # GB5a-T11-F9: an empty --model is none, as an empty env value already was.
  test "an empty --model is not refused while attached", c do
    c = start_stack(c)

    {code, stdout} =
      headless({:prompt, "x", :json}, opts(c, model: "", conversation: c.conversation.id))

    assert code == 0
    assert %{"exit_code" => 0, "reason" => nil} = Jason.decode!(stdout)
  end

  # GB5a-T11-OOS: the own path's client supervisor has the attached path's
  # guard, so a killed caller (an `ncode acp` prompt worker cancelled in a
  # long-lived VM) leaves no session tree behind.
  test "killing the own path's caller stops its session supervisor", c do
    test = self()

    {conversation, _provider, _server} =
      Fixture.provider!(c.world, c.conversation, held_reply(test))

    {:ok, io} = StringIO.open("")

    open = fn _opts, fun ->
      {:ok, fun.(%{project: c.world.project, conversation: conversation})}
    end

    try do
      caller =
        start_caller(:own_killed_caller, fn ->
          Process.group_leader(self(), io)

          Headless.run(
            {:prompt, "hold on", :json},
            project_root: c.world.root,
            conversation: conversation.id,
            attach: fn nil -> :own end,
            route_logs: false,
            with_saved_session: open,
            tracked_hook: hook(test)
          )
        end)

      assert_receive {:held, handler}, 30_000

      try do
        assert_receive {:tracked, one_shot, {:started, [_run_id]}}, 30_000
        source = :sys.get_state(one_shot).client
        {:parent, supervisor} = Process.info(source, :parent)
        supervisor_ref = Process.monitor(supervisor)
        Process.exit(caller, :kill)
        assert_receive {:DOWN, ^supervisor_ref, :process, ^supervisor, _}, 20_000
      after
        send(handler, :release)
      end
    after
      Engine.stop_all(conversation.id)
      StringIO.close(io)
    end
  end

  test "--plain is refused while attached", c do
    c = start_stack(c)
    {code, _stdout, stderr} = headless_with_stderr({:plain, :text}, opts(c, []))
    assert code == 2
    # GB5c-B25: the words Task 17's smoke greps (report/2's form).
    assert hd(String.split(stderr, "\n")) ==
             "ncode: --plain cannot attach to the ncode serve running on this machine."

    assert Sessions.count(c.info.sessions) == 0
  end

  # GB5c-B17: a serve that closes while a -p is attached ends the -p with
  # session_closed; the client stops no run (the serve's own close does).
  test "a serve that stops accepting ends an attached -p with session_closed, and no run is stopped",
       c do
    c = start_stack(c)
    test = self()

    {conversation, _provider, _server} =
      Fixture.provider!(c.world, c.conversation, held_reply(test))

    try do
      start_supervised!(
        {Task,
         fn ->
           {status, out} =
             headless(
               {:prompt, "hold on", :json},
               opts(c, conversation: conversation.id, tracked_hook: hook(test))
             )

           send(test, {:done, status, out})
         end},
        id: :closing_one_shot
      )

      assert_receive {:held, handler}, 30_000

      try do
        assert_receive {:tracked, _pid, {:started, [run_id]}}, 30_000
        assert Stack.stop_accepting(c.stack) == :ok
        assert_receive {:done, 1, out}, 30_000
        assert %{"exit_code" => 1, "reason" => "session_closed"} = Jason.decode!(out)
        assert RunProcesses.alive?(run_id)

        assert Enum.any?(
                 Conversations.list_runs(conversation.id),
                 &(&1.id == run_id and &1.status == "running")
               )
      after
        send(handler, :release)
      end
    after
      Engine.stop_all(conversation.id)
    end
  end

  # C22 (U35): signal only once the one-shot tracks the exact run; that same
  # run then finishes in the serve with its answer.
  defp hang_case(c, signal, expected_code, word) do
    c = start_stack(c)
    test = self()
    {:ok, other} = Conversations.create(c.world.project.id)
    {other, _provider, _server} = Fixture.provider!(c.world, other, held_reply(test))

    # U34/U35 (C23): as in the lobby test, the outer `after` stops `other`'s
    # runs even when `:held` never arrives; the inner one releases the model.
    try do
      one_shot =
        start_supervised!(
          {Task,
           fn ->
             {status, out} =
               headless(
                 {:prompt, "hold on", :json},
                 opts(c, conversation: other.id, tracked_hook: hook(test))
               )

             send(test, {:done, status, out})
           end},
          id: :hang_one_shot
        )

      assert_receive {:held, handler}, 30_000

      try do
        assert_receive {:tracked, _pid, {:started, [run_id]}}, 30_000
        assert Enum.any?(Conversations.list_runs(other.id), &(&1.id == run_id))
        send(one_shot, {:shutdown_signal, signal})
        assert_receive {:done, ^expected_code, out}, 30_000
        assert %{"exit_code" => ^expected_code, "reason" => ^word} = Jason.decode!(out)
        send(handler, :release)

        assert Fixture.eventually(fn ->
                 Enum.any?(
                   Conversations.list_runs(other.id),
                   &(&1.id == run_id and &1.status == "done")
                 )
               end)

        assert Enum.any?(
                 Conversations.list_messages(other.id),
                 &(&1.role == "assistant" and &1.content == "late-ok")
               )
      after
        send(handler, :release)
      end
    after
      Engine.stop_all(other.id)
    end
  end

  test("a hang-up ends an attached -p with 129 and the run finishes in the serve", c,
    do: hang_case(c, :sighup, 129, "sighup")
  )

  test("SIGTERM ends an attached -p with 143 and the run finishes in the serve", c,
    do: hang_case(c, :sigterm, 143, "sigterm")
  )

  # C19 (r3-rulings T11-Q1, (b); R3-11.10): a killed caller skips the `after`
  # of attached_session/5; its guard still ends the client tree (the one-shot,
  # the source and their supervisor), and the serve-owned run goes on.
  test "killing the attached caller ends its client tree, and the held run finishes in the serve",
       c do
    c = start_stack(c)
    test = self()

    {conversation, _provider, _server} =
      Fixture.provider!(c.world, c.conversation, held_reply(test))

    # The caller's group leader is a StringIO this test opened, so the
    # one-shot's last line has somewhere to go after the caller dies.
    {:ok, io} = StringIO.open("")

    try do
      caller =
        start_caller(:attached_killed_caller, fn ->
          Process.group_leader(self(), io)

          Headless.run(
            {:prompt, "hold on", :json},
            opts(c, conversation: conversation.id, tracked_hook: hook(test))
          )
        end)

      assert_receive {:held, handler}, 30_000

      try do
        # 1. The one-shot's pid, through tracked_hook.
        assert_receive {:tracked, one_shot, {:started, [run_id]}}, 30_000
        # 2. Its source, and the client supervisor that is the source's parent.
        source = :sys.get_state(one_shot).client
        {:parent, supervisor} = Process.info(source, :parent)
        # 3. Monitor all three, then kill the caller.
        one_shot_ref = Process.monitor(one_shot)
        source_ref = Process.monitor(source)
        supervisor_ref = Process.monitor(supervisor)
        Process.exit(caller, :kill)
        # 4. All three go down; the held run is still live.
        assert_receive {:DOWN, ^one_shot_ref, :process, ^one_shot, _}, 5_000
        assert_receive {:DOWN, ^source_ref, :process, ^source, _}, 5_000
        assert_receive {:DOWN, ^supervisor_ref, :process, ^supervisor, _}, 5_000
        assert RunProcesses.alive?(run_id)

        assert Enum.any?(
                 Conversations.list_runs(conversation.id),
                 &(&1.id == run_id and &1.status == "running")
               )

        # 5. The serve has seen the client leave (the reuse test's barrier) ...
        assert Fixture.eventually(fn ->
                 Enum.all?(:sys.get_state(c.info.sessions).sessions, fn {_backend, session} ->
                   session.clients == 0
                 end)
               end)

        # ... a second attached -p on the conversation attaches and exits 0
        # (it may be a steer of the held run, so it ends once the run does) ...
        start_supervised!(
          {Task,
           fn ->
             {status, out} =
               headless(
                 {:prompt, "and now", :json},
                 opts(c, conversation: conversation.id, tracked_hook: hook(test))
               )

             send(test, {:done, status, out})
           end},
          id: :reattach_one_shot
        )

        assert_receive {:tracked, _second, {_disposition, [_ | _]}}, 30_000
        send(handler, :release)
        assert_receive {:done, 0, _out}, 30_000

        # ... and the held run ends done in the serve after the release.
        assert Fixture.eventually(fn ->
                 Enum.any?(
                   Conversations.list_runs(conversation.id),
                   &(&1.id == run_id and &1.status == "done")
                 )
               end)
      after
        send(handler, :release)
      end
    after
      Engine.stop_all(conversation.id)
      StringIO.close(io)
    end
  end

  # C21 (U35): the one-shot saw the steer before the checks below; the
  # deterministic no-deny/no-limit proof is in pass89a_one_shot_attached_test.exs.
  test "a run another client started is steered, and its approval is left alone", c do
    c = start_stack(c)
    test = self()
    {:ok, other} = Conversations.create(c.world.project.id)

    {other, _provider, _server} =
      Fixture.provider!(c.world, other, Fixture.command_then_text("touch foreign-marker"))

    try do
      {:ok, run_id} = Engine.start_chat_turn(other, "run the marker")
      assert Fixture.eventually(fn -> RunServer.pending_interactions(run_id) != [] end)
      # U31: the identity of the approval that waits (its op node and kind).
      [%{node_id: approval_node, kind: :approval}] = RunServer.pending_interactions(run_id)

      same_approval? = fn ->
        Enum.any?(
          RunServer.pending_interactions(run_id),
          &(&1.node_id == approval_node and &1.kind == :approval)
        )
      end

      one_shot =
        start_supervised!(
          {Task,
           fn ->
             {status, out} =
               headless(
                 {:prompt, "and also this", :json},
                 opts(c, conversation: other.id, tracked_hook: hook(test))
               )

             send(test, {:done, status, out})
           end},
          id: :foreign_one_shot
        )

      assert_receive {:tracked, pid, {:steered, ids}}, 30_000
      assert run_id in ids
      # A barrier: every delivery that came with or before the steer is handled.
      _ = :sys.get_state(pid)
      assert same_approval?.()
      refute File.exists?(Path.join(c.world.root, "foreign-marker"))
      caller_ref = Process.monitor(one_shot)
      send(one_shot, {:shutdown_signal, :sighup})
      assert_receive {:done, 129, _out}, 30_000
      # After the attached caller has exited, the same approval still waits.
      assert_receive {:DOWN, ^caller_ref, :process, ^one_shot, _}, 5_000
      assert same_approval?.()
    after
      Engine.stop_all(other.id)
    end
  end

  # C18/C48: the untrusted folder reaches Headless.run; both modes are refused.
  test "--approval auto or full in an untrusted project is refused by the serve", c do
    c = start_stack(c)
    other = Path.join(c.world.path, "other-project")
    File.mkdir_p!(other)

    for approval <- ["auto", "full_access"] do
      {code, stdout} =
        headless(
          {:prompt, "x", :json},
          opts(c, project_root: other, conversation: "new", approval_mode: approval)
        )

      assert code == 3
      assert Jason.decode!(stdout)["reason"] == "untrusted_approval"
    end

    assert Sessions.count(c.info.sessions) == 0
  end

  # r3-contracts R3 (C24, U38): refused by the client's encoder, before the serve.
  test "a --resume title past 120 characters is a usage error, and no backend starts", c do
    c = start_stack(c)

    {code, stdout} =
      headless({:prompt, "x", :json}, opts(c, conversation: String.duplicate("t", 121)))

    assert code == 2
    assert Jason.decode!(stdout)["reason"] == "usage"
    assert Sessions.count(c.info.sessions) == 0
  end

  # U07: the lobby that greets must be the serve detection found.
  test "a lobby that greets with another epoch is sent no session.open", c do
    fake = FakeServe.start(fn _request -> :close end, events: self())

    probe = %{
      socket: fake.socket,
      nonce: fake.nonce,
      source_epoch: "7d01acff-7777-4777-8777-777777777777",
      version: "1.0.0",
      pid: 1,
      body_version: 1,
      started_at: "2026-12-11T10:00:00Z"
    }

    {code, stdout} =
      headless({:prompt, "x", :json}, opts(c, attach: fn nil -> {:attach, probe} end))

    assert code == 1
    assert Jason.decode!(stdout)["reason"] == "session_unavailable"
    assert_receive {:fake_serve, :hello}, 2_000
    assert_receive {:fake_serve, :closed}, 2_000
    refute_received {:fake_serve, {:request, _}}
  end

  # C25/C54: the client's effort reaches the serve; the same effort opens.
  test "an attached -p at the serve's effort runs", c do
    c = start_stack(c, env: %{"NCODE_EFFORT" => "high"})
    System.put_env("NCODE_EFFORT", "high")
    {code, stdout} = headless({:prompt, "x", :json}, opts(c, conversation: c.conversation.id))
    assert code == 0
    assert Jason.decode!(stdout)["text"] =~ "attached-ok"
  end

  # C25/C54: dropping `effort` from open_params would let this one open.
  test "an attached -p asking another effort than the serve's is refused", c do
    c = start_stack(c, env: %{"NCODE_EFFORT" => "high"})
    System.put_env("NCODE_EFFORT", "low")
    {code, stdout} = headless({:prompt, "x", :json}, opts(c, conversation: c.conversation.id))
    assert code == 2
    assert Jason.decode!(stdout)["reason"] == "usage"
    assert Sessions.count(c.info.sessions) == 0
  end

  # r3-contracts R2: ncode acp does not attach in 89a.
  test "ncode acp refuses a prompt while ncode serve runs, and attaches nothing", c do
    c = start_stack(c)
    test = self()

    run_prompt = fn mode, options ->
      send(test, {:acp_options, options})

      Headless.run(
        mode,
        Keyword.merge(options,
          attach: attach(c),
          route_logs: false,
          with_saved_session: fn _opts, _fun ->
            send(test, :own_storage)
            {:ok, 0}
          end
        )
      )
    end

    capture_io(:stderr, fn ->
      input = AcpPipe.pipe()
      output = AcpPipe.sink(test)

      agent =
        Task.async(fn ->
          Acp.loop(input, output: output, run_prompt: run_prompt, close_ms: 5_000)
        end)

      AcpPipe.push(input, %{
        "jsonrpc" => "2.0",
        "id" => 100,
        "method" => "session/new",
        "params" => %{"cwd" => c.world.root, "mcpServers" => []}
      })

      assert_receive {:acp_out, %{"id" => 100, "result" => %{"sessionId" => session}}}, 2_000

      AcpPipe.push(input, %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "session/prompt",
        "params" => %{
          "sessionId" => session,
          "prompt" => [%{"type" => "text", "text" => "x"}]
        }
      })

      assert_receive {:acp_out,
                      %{"id" => 1, "error" => %{"code" => -32_603, "message" => @acp_refusal}}},
                     10_000

      AcpPipe.eof(input)
      assert Task.await(agent) == 0
    end)

    assert_received {:acp_options, options}
    assert options[:serve_refusal] == Acp.serve_refusal()
    refute_received :own_storage
    assert Sessions.count(c.info.sessions) == 0

    # GB5c-B12: that refusal ends a -p with exit 2 and the reason usage.
    {code, stdout} =
      headless({:prompt, "x", :json}, opts(c, serve_refusal: Acp.serve_refusal()))

    assert code == 2
    assert %{"exit_code" => 2, "reason" => "usage"} = Jason.decode!(stdout)
    assert Sessions.count(c.info.sessions) == 0
  end

  # GB5c-B16: the attached one-shot asks the serve (`run.pending` through the
  # probe) whether a finished workflow still starts its next turn; the own
  # path asks its own process registry.
  test "the attached one-shot's launch check asks the serve; the own path's asks RunProcesses" do
    run_id = "77777777-7777-4777-8777-777777777777"

    serve =
      FakeServe.start(
        fn %{params: %{"run_id" => id}} ->
          {:ok,
           %{
             "op" => "result",
             "response_kind" => "run_pending",
             "value" => %{"pending" => id == run_id}
           }}
        end,
        events: self()
      )

    probe = %{socket: serve.socket, nonce: serve.nonce, source_epoch: serve.source_epoch}
    attached = Headless.one_shot_options({:attached, probe}, "/tmp", [])
    assert attached[:attached?] == true
    assert attached[:launch_pending?].(run_id) == true
    assert_receive {:fake_serve, {:request, :run_pending}}, 2_000

    own = Headless.one_shot_options(:own, "/tmp", [])
    assert own[:launch_pending?] == (&RunProcesses.pending?/1)
    refute own[:attached?]
  end
end
