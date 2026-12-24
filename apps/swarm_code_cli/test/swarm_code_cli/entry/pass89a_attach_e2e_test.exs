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
  import Ecto.Query, only: [from: 2]

  alias SwarmCode.Daemon.Serve.{Claim, Sessions, Stack}
  alias SwarmCode.Daemon.Service.{RunProcesses, SessionConfiguration}
  alias SwarmCode.Domain.{Conversations, Engine, Projects, Providers, Repo}
  alias SwarmCode.Domain.Conversations.Conversation
  alias SwarmCode.Domain.Engine.{Questions, RunServer}
  alias SwarmCode.Protocol.{Scope, ServiceRequest}
  alias SwarmCode.Test.C020Backend, as: Fixture
  alias SwarmCode.Test.LoopbackHTTP, as: HTTP
  alias SwarmCode.Test.ServeStackOwner
  alias SwarmCodeCLI.Release.{Acp, Attach, Headless, ServeClient}
  alias SwarmCodeCLI.Test.{AcpPipe, FakeServe}
  alias SwarmCodeCLI.UI.DataSource
  alias SwarmCodeCLI.UI.DataSource.{Delivery, DTO, Request}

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

  # C21, A3 (B7/E32): the -p's message joins a turn another client started
  # and left waiting. The -p ends by itself (exit 1, `turn_waiting`, no
  # signal) without answering or stopping that turn and releases the
  # conversation; an interactive open of it then answers the same wait.
  # `add_dir?`: the -p opened with --add-dir, so the interactive open (without
  # it) takes the conversation over instead of reusing the -p's backend.
  defp foreign_wait_case(c, kind, add_dir?) do
    c = start_stack(c)
    test = self()
    {:ok, other} = Conversations.create(c.world.project.id)
    marker = Path.join(c.world.root, "foreign-marker")

    reply =
      case kind do
        :approval ->
          Fixture.command_then_text("touch foreign-marker")

        :question ->
          fn
            1 ->
              {:tool, "ask_user",
               %{
                 "questions" => [
                   %{
                     "question" => "Which colour?",
                     "options" => [%{"label" => "Red"}, %{"label" => "Blue"}]
                   }
                 ]
               }}

            _turn ->
              {:text, "Answered."}
          end
      end

    {other, _provider, _server} = Fixture.provider!(c.world, other, reply)
    extra = if add_dir?, do: [extra_read_roots: [c.world.path]], else: []

    try do
      {:ok, run_id} = Engine.start_chat_turn(other, "run the marker")
      assert Fixture.eventually(fn -> RunServer.pending_interactions(run_id) != [] end)
      # U31: the identity of the wait (its node and kind).
      [%{node_id: waiting_node, kind: ^kind}] = RunServer.pending_interactions(run_id)
      # The wait's revision as the service projects it (`expected_revision` is
      # the wait's start in microseconds, `PersistedBackend.pending_interaction/3`).
      revision_before = wait_revision(other.id, run_id, waiting_node)

      start_supervised!(
        {Task,
         fn ->
           result =
             headless_with_stderr(
               {:prompt, "and also this", :json},
               opts(c, [conversation: other.id, tracked_hook: hook(test)] ++ extra)
             )

           send(test, {:done, result})
         end},
        id: :foreign_one_shot
      )

      assert_receive {:tracked, _pid, {:steered, ids}}, 30_000
      assert run_id in ids
      # No signal: the -p ends by itself.
      assert_receive {:done, {1, stdout, stderr}}, 30_000
      summary = Jason.decode!(stdout)
      assert %{"exit_code" => 1, "reason" => "turn_waiting"} = summary
      if kind == :question, do: assert(summary["question"] == "Which colour?")
      assert stderr =~ "ncode --resume #{other.id}"
      refute stderr =~ "was stopped"

      # Nothing was answered or stopped: the same wait is there, not registered again.
      assert [%{node_id: ^waiting_node, kind: ^kind}] = RunServer.pending_interactions(run_id)
      assert wait_revision(other.id, run_id, waiting_node) == revision_before
      assert RunProcesses.alive?(run_id)
      refute File.exists?(marker)

      # The serve has seen the -p leave (the reuse test's barrier) ...
      assert Fixture.eventually(fn ->
               Enum.all?(:sys.get_state(c.info.sessions).sessions, fn {_backend, session} ->
                 session.clients == 0
               end)
             end)

      # ... so an interactive open of the conversation is not refused, and it
      # answers the same wait at the revision the -p left it at.
      source = reopen(c, other.id)
      [item] = pending_items(source, other.id)
      assert item.run_id == run_id and item.node_id == waiting_node and item.kind == kind
      assert item.expected_revision == revision_before
      assert %DTO.Outcome{status: :accepted} = answer(source, other.id, item)

      assert Fixture.eventually(fn ->
               Enum.any?(
                 Conversations.list_runs(other.id),
                 &(&1.id == run_id and &1.status == "done")
               )
             end)

      if kind == :approval, do: assert(File.exists?(marker))
    after
      Engine.stop_all(other.id)
    end
  end

  test("a run another client left waiting for an approval: -p ends, an open answers it", c,
    do: foreign_wait_case(c, :approval, false)
  )

  test("the same with --add-dir, whose open takes the conversation over", c,
    do: foreign_wait_case(c, :approval, true)
  )

  test("a run another client left waiting on a question: -p ends, an open answers it", c,
    do: foreign_wait_case(c, :question, false)
  )

  test("the question case with --add-dir", c, do: foreign_wait_case(c, :question, true))

  test "--fail-on-denied finds what a long turn was refused before the message joined it", c do
    c = start_stack(c)
    test = self()
    {:ok, other} = Conversations.create(c.world.project.id)
    {other, _provider, _server} = Fixture.provider!(c.world, other, held_reply(test))

    try do
      {:ok, run_id} = Engine.start_chat_turn(other, "read it all")
      assert_receive {:held, model}, 30_000
      now = DateTime.utc_now()

      # The first of its 450 steps was refused: two pages of the turn are newer.
      for n <- 1..450 do
        at = DateTime.add(now, n, :millisecond)

        Repo.insert!(%SwarmCode.Domain.Conversations.Node{
          run_id: run_id,
          kind: "op",
          op_type: if(n == 1, do: "write_file", else: "read_file"),
          title: "notes.md",
          status: if(n == 1, do: "failed", else: "done"),
          error: if(n == 1, do: "blocked by rule write_file"),
          position: n,
          inserted_at: at,
          updated_at: at
        })
      end

      start_supervised!(
        {Task,
         fn ->
           options = [conversation: other.id, tracked_hook: hook(test), fail_on_denied: true]
           result = headless_with_stderr({:prompt, "and also this", :json}, opts(c, options))
           send(test, {:done, result})
         end},
        id: :joining_one_shot
      )

      assert_receive {:tracked, _pid, {:steered, ids}}, 30_000
      assert run_id in ids
      send(model, :release)

      assert_receive {:done, {1, stdout, stderr}}, 60_000

      assert %{"reason" => "denied", "state" => "done", "denied" => [denied]} =
               Jason.decode!(stdout)

      assert denied == %{"tool" => "write_file", "command" => "notes.md"}
      assert stderr =~ "1 tool call(s) were denied"
    after
      Engine.stop_all(other.id)
    end
  end

  # The start of the wait of `node_id`, in microseconds: what the service
  # sends as its `expected_revision`.
  defp wait_revision(conversation_id, run_id, node_id) do
    [wait] =
      Enum.filter(
        Questions.list(conversation_id),
        &(&1.run_id == run_id and &1.node_id == node_id)
      )

    DateTime.to_unix(wait.since, :microsecond)
  end

  # An interactive client (the screen's open: interactive, no --approval, no
  # --add-dir) of `conversation_id`, bound to this process.
  defp reopen(c, conversation_id) do
    assert {:ok, lobby, _hello} =
             ServeClient.connect(c.probe.socket, c.probe.nonce, timeout: 5_000)

    answer =
      try do
        ServeClient.open_session(
          lobby,
          Attach.open_params(c.world.root, conversation_id, interactive: true)
        )
      after
        ServeClient.close(lobby)
      end

    assert {:ok, opened} = answer
    assert opened.conversation_id == conversation_id

    # GA5-OOS-a: start_supervised!/1 would print the spec, session nonce
    # included, if the source did not start.
    started =
      start_supervised(
        Supervisor.child_spec(
          {DataSource.Daemon,
           socket_path: c.probe.socket, nonce: opened.nonce, source_epoch: opened.source_epoch},
          id: :reopened_source
        )
      )

    source =
      case started do
        {:ok, source} -> source
        _other -> flunk("the reopened data source did not start")
      end

    assert {:ok, "reopen"} = DataSource.bind_owner(source, self(), "reopen")
    source
  end

  defp reopen_scope(conversation_id),
    do: %Scope{kind: :conversation, id: conversation_id, generation: 0}

  defp reopen_call(source, function, %Request{request_id: id} = request) do
    assert :ok = apply(DataSource, function, [source, request])

    assert_receive {:swarm_code_ui_data, _epoch, token,
                    %Delivery{kind: :response, request_id: ^id, body: body}},
                   15_000

    :ok = DataSource.consume(source, token, :applied)
    body
  end

  defp pending_items(source, conversation_id) do
    window =
      reopen_call(source, :query, %Request{
        request_id: "reopen-pending",
        kind: {:query, :pending, nil, :before, 50, 65_536},
        scope: reopen_scope(conversation_id),
        generation: 0,
        origin: {:query, :pending},
        deadline: System.system_time(:millisecond) + 15_000,
        expected_response: :pending_interactions
      })

    Enum.filter(window.items, &(&1.state == :pending))
  end

  defp answer(source, conversation_id, %DTO.PendingInteraction{} = item) do
    kind =
      case item.kind do
        :approval ->
          {:resolve_approval, item.run_id, item.node_id, item.id, item.expected_revision,
           :approve}

        :question ->
          [option | _] = item.question.options

          {:answer_question, item.run_id, item.node_id, item.id, item.expected_revision,
           [option.id]}
      end

    reopen_call(source, :command, %Request{
      request_id: "reopen-answer",
      kind: kind,
      scope: reopen_scope(conversation_id),
      generation: 0,
      origin: {:interaction, item.id, item.expected_revision},
      deadline: System.system_time(:millisecond) + 15_000,
      expected_response: :outcome
    })
  end

  # B6 (C16): an attached -p with a limit only it could enforce is refused
  # before it connects at all, so no session.open (and no run) ever happens.
  test "--max-turns or --max-budget-usd are refused while attached, before any connection", c do
    fake = FakeServe.start(fn _request -> :close end, events: self())

    probe = %{
      socket: fake.socket,
      nonce: fake.nonce,
      source_epoch: fake.source_epoch,
      version: "1.0.0",
      pid: 1,
      body_version: 1,
      started_at: "2026-12-11T10:00:00Z"
    }

    for limits <- [[max_turns: 3], [max_budget_usd: 0.5], [max_turns: 3, max_budget_usd: 0.5]] do
      {code, stdout, stderr} =
        headless_with_stderr(
          {:prompt, "x", :json},
          opts(c, [attach: fn nil -> {:attach, probe} end] ++ limits)
        )

      assert code == 2

      assert %{"exit_code" => 2, "reason" => "usage", "state" => "not_started"} =
               Jason.decode!(stdout)

      assert stderr =~
               "ncode: --max-turns and --max-budget-usd cannot limit runs in the ncode serve running on this machine."

      assert stderr =~ "ncode serve stop"
    end

    refute_received {:fake_serve, :accepted}
    refute_received {:fake_serve, :hello}
  end

  # E31: an attached -p with its own --approval never adds its message to a
  # turn another session started (that turn keeps its own mode); refused
  # before any steer, both ways round.
  #
  # pass 89a gate C (GCS2): with `images`, the refused -p staged them first;
  # they go with the refusal, so a later prompt (the same backend, or a new
  # one reading the staging back) carries none of them.
  defp approval_mismatch_case(c, run_mode, asked, images \\ []) do
    c = start_stack(c, grace_ms: 10_000)
    test = self()
    {:ok, other} = Conversations.create(c.world.project.id)
    {other, _provider, _server} = Fixture.provider!(c.world, other, held_reply(test))
    {:ok, run_id} = Engine.start_chat_turn(other, "held turn", [], approval_mode: run_mode)
    Enum.each(images, &png!(c, &1))

    try do
      assert_receive {:held, handler}, 30_000

      try do
        start_supervised!(
          {Task,
           fn ->
             result =
               headless_with_stderr(
                 {:prompt, "MISMATCH-MARK", :json},
                 opts(c,
                   conversation: other.id,
                   approval_mode: asked,
                   tracked_hook: hook(test),
                   images: images
                 )
               )

             send(test, {:done, result})
           end},
          id: :mismatch_one_shot
        )

        assert_receive {:done, {1, stdout, stderr}}, 20_000
        assert %{"exit_code" => 1, "reason" => "prompt_not_sent"} = Jason.decode!(stdout)
        assert stderr =~ "--approval does not apply to it"
        refute_received {:tracked, _, _}
        refute Enum.any?(Conversations.list_messages(other.id), &(&1.content == "MISMATCH-MARK"))
        assert RunProcesses.alive?(run_id)
      after
        send(handler, :release)
      end

      assert Fixture.eventually(fn ->
               Enum.any?(
                 Conversations.list_runs(other.id),
                 &(&1.id == run_id and &1.status == "done")
               )
             end)

      # No steer reached the run, before or after it ended.
      refute Enum.any?(Conversations.list_messages(other.id), &(&1.content == "MISMATCH-MARK"))

      if images != [] do
        {code, out} =
          headless(
            {:prompt, "LATER-MARK", :json},
            opts(c, conversation: other.id, approval_mode: asked)
          )

        assert {code, Jason.decode!(out)["reason"]} == {0, nil}
        assert no_attachments?(other.id, "LATER-MARK")
      end
    after
      Engine.stop_all(other.id)
    end
  end

  test("--approval read-only does not join a full-access turn another session started", c,
    do: approval_mismatch_case(c, "full_access", "read_only")
  )

  test("--approval full does not join a read-only turn another session started", c,
    do: approval_mismatch_case(c, "read_only", "full_access")
  )

  test("gate C: a refused -p with --image leaves no image for a later prompt", c,
    do: approval_mismatch_case(c, "full_access", "read_only", ["one.png", "two.png"])
  )

  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0::64>>

  # A minimal PNG in the project folder, which `--image` reads by its relative path.
  defp png!(c, name) do
    File.write!(Path.join(c.world.root, name), @png)
    name
  end

  # The user row with `text` exists once, and carries no image.
  defp no_attachments?(conversation_id, text) do
    case Enum.filter(Conversations.list_messages(conversation_id), &(&1.content == text)) do
      [message] -> message.attachments in [nil, []]
      _none_or_more -> false
    end
  end

  # pass 89a gate C (GCS2): the second `--image` cannot be attached, so the -p
  # ends before its prompt; the first image, already staged, goes with it.
  test "gate C: a -p whose second --image fails leaves its first one staged for nothing", c do
    c = start_stack(c, grace_ms: 10_000)
    png!(c, "first.png")

    {code, stdout, stderr} =
      headless_with_stderr(
        {:prompt, "NEVER-MARK", :json},
        opts(c, conversation: c.conversation.id, images: ["first.png", "missing.png"])
      )

    assert code == 1
    assert %{"reason" => "prompt_not_sent"} = Jason.decode!(stdout)
    assert stderr =~ "missing.png could not be attached"

    refute Enum.any?(
             Conversations.list_messages(c.conversation.id),
             &(&1.content == "NEVER-MARK")
           )

    {code, out} =
      headless({:prompt, "LATER-MARK", :json}, opts(c, conversation: c.conversation.id))

    assert {code, Jason.decode!(out)["reason"]} == {0, nil}
    assert no_attachments?(c.conversation.id, "LATER-MARK")
  end

  # pass 89a gate C (GCS2, round 2): the client itself refuses the prompt
  # after its `--image` was staged (the conversation's chat provider cannot
  # answer: no key, not a local address), so no send of that -p reaches the
  # serve again. Its image goes when it leaves: once the provider is fixed,
  # the next -p of the conversation carries none.
  test "gate C: a -p the client refuses after its --image leaves no image for a later prompt",
       c do
    c = start_stack(c, grace_ms: 10_000)
    png!(c, "shot.png")
    usable = Conversations.get(c.conversation.id)

    {:ok, keyless} =
      Providers.create(%{
        name: "keyless-#{System.unique_integer([:positive])}",
        kind: "openai_compatible",
        base_url: "https://provider.invalid/v1",
        models: ["fixture"],
        default_model: "fixture"
      })

    {:ok, _} =
      Conversations.update(usable, %{chat_provider_id: keyless.id, chat_model: "fixture"})

    {code, stdout, stderr} =
      headless_with_stderr(
        {:prompt, "NEVER-MARK", :json},
        opts(c, conversation: c.conversation.id, images: ["shot.png"])
      )

    assert code == 1
    assert %{"reason" => "prompt_not_sent"} = Jason.decode!(stdout)
    # The image was attached; the prompt is what the client refused.
    refute stderr =~ "could not be attached"
    assert stderr =~ "cannot take a prompt right now"

    refute Enum.any?(
             Conversations.list_messages(c.conversation.id),
             &(&1.content == "NEVER-MARK")
           )

    {:ok, _} =
      Conversations.update(Conversations.get(c.conversation.id), %{
        chat_provider_id: usable.chat_provider_id,
        chat_model: usable.chat_model
      })

    {code, out} =
      headless({:prompt, "LATER-MARK", :json}, opts(c, conversation: c.conversation.id))

    assert {code, Jason.decode!(out)["reason"]} == {0, nil}
    assert no_attachments?(c.conversation.id, "LATER-MARK")
  end

  # pass 89a gate C-1: `/attach` as the -p's own prompt would stage an image
  # for a later message, which a -p never sends (its own images go when it
  # leaves). It is refused before anything is sent (exit 1, prompt_not_sent),
  # its `--image` included: nothing is staged, and the next -p of the
  # conversation carries no image.
  test "gate C: a -p whose prompt is /attach is refused and stages nothing", c do
    c = start_stack(c, grace_ms: 10_000)
    png!(c, "shot.png")
    png!(c, "first.png")

    {code, stdout, stderr} =
      headless_with_stderr(
        {:prompt, "/attach shot.png", :json},
        opts(c, conversation: c.conversation.id, images: ["first.png"])
      )

    assert code == 1
    assert %{"reason" => "prompt_not_sent"} = Jason.decode!(stdout)
    assert stderr =~ "give the image to the prompt with --image"

    assert SwarmCode.Daemon.Service.CommandLedger.staged_attachments(
             c.world.project.id,
             c.conversation.id
           ) == []

    {code, out} =
      headless({:prompt, "LATER-MARK", :json}, opts(c, conversation: c.conversation.id))

    assert {code, Jason.decode!(out)["reason"]} == {0, nil}
    assert no_attachments?(c.conversation.id, "LATER-MARK")
  end

  # pass 89a gate C-3: `/ attach shot.png` (a blank after the slash) is
  # `/attach` to the parser; it used to be sent, stage shot.png durably for
  # the conversation's next message and exit 0. It is refused the same way,
  # with or without `--image`, and the next -p carries no image.
  test "gate C-3: a -p whose prompt is / attach is refused and stages nothing", c do
    c = start_stack(c, grace_ms: 10_000)
    png!(c, "shot.png")
    png!(c, "first.png")

    for {images, mark} <- [{[], "LATER-MARK-1"}, {["first.png"], "LATER-MARK-2"}] do
      {code, stdout, stderr} =
        headless_with_stderr(
          {:prompt, "/ attach shot.png", :json},
          opts(c, conversation: c.conversation.id, images: images)
        )

      assert {code, Jason.decode!(stdout)["reason"]} == {1, "prompt_not_sent"}
      assert stderr =~ "give the image to the prompt with --image"

      assert SwarmCode.Daemon.Service.CommandLedger.staged_attachments(
               c.world.project.id,
               c.conversation.id
             ) == []

      {code, out} = headless({:prompt, mark, :json}, opts(c, conversation: c.conversation.id))
      assert {code, Jason.decode!(out)["reason"]} == {0, nil}
      assert no_attachments?(c.conversation.id, mark)
    end
  end

  # A loopback model that answers by what it is asked: a compaction ("Compact
  # this conversation", held when :compaction is in `hold`), a message with
  # HOLD (held when :turn is), anything else at once. A held call tells the
  # test `{:held, tag, pid}` and waits for `:release`.
  defp content_provider!(c, conversation, hold) do
    test = self()

    server =
      HTTP.start(fn socket, request, _turn ->
        last =
          request.body
          |> Jason.decode!()
          |> Map.fetch!("messages")
          |> List.last()
          |> Jason.encode!()

        cond do
          String.contains?(last, "Compact this conversation") ->
            hold_call(test, :compaction in hold, :compaction)
            sse(socket, "## Goal\nsummary")

          String.contains?(last, "HOLD") ->
            hold_call(test, :turn in hold, :turn)
            sse(socket, "held-ok")

          true ->
            sse(socket, "plain-ok")
        end
      end)

    on_exit(fn -> HTTP.stop(server) end)

    {:ok, provider} =
      Providers.create(%{
        name: "content-#{System.unique_integer([:positive])}",
        kind: "openai_compatible",
        base_url: server.url <> "/v1",
        models: ["fixture"],
        default_model: "fixture"
      })

    {:ok, conversation} =
      Conversations.update(conversation, %{chat_provider_id: provider.id, chat_model: "fixture"})

    _ = c
    conversation
  end

  defp hold_call(test, true, tag) do
    send(test, {:held, tag, self()})
    receive(do: (:release -> :ok))
  end

  defp hold_call(_test, false, _tag), do: :ok

  defp sse(socket, text) do
    HTTP.stream(socket, [
      HTTP.sse(%{
        "choices" => [%{"index" => 0, "delta" => %{"content" => text}, "finish_reason" => "stop"}]
      })
    ])
  end

  # E33: an attached -p meets a compaction it did not start. Its prompt is
  # refused (exit 1, prompt_not_sent) instead of being queued and reported as
  # done; the conversation's queue is unchanged.
  test "an attached -p during a held /compact is refused, and the queue stays empty", c do
    c = start_stack(c, grace_ms: 10_000)
    conversation = content_provider!(c, c.conversation, [:compaction])

    {code, out} = headless({:prompt, "first", :json}, opts(c, conversation: conversation.id))
    assert code == 0 and Jason.decode!(out)["text"] =~ "plain-ok"

    {:ok, compact_id} = Engine.start_compact(conversation, "")

    try do
      assert_receive {:held, :compaction, compactor}, 30_000

      try do
        {code, stdout, stderr} =
          headless_with_stderr(
            {:prompt, "second", :json},
            opts(c, conversation: conversation.id)
          )

        assert code == 1
        assert %{"exit_code" => 1, "reason" => "prompt_not_sent"} = Jason.decode!(stdout)
        assert stderr =~ "ncode -p does not wait on the queue"
        assert (Conversations.get(conversation.id).queued || []) == []
        assert RunProcesses.alive?(compact_id)
      after
        send(compactor, :release)
      end

      assert Fixture.eventually(fn -> Conversations.get_run(compact_id).status == "done" end)
      assert (Conversations.get(conversation.id).queued || []) == []
      refute Enum.any?(Conversations.list_messages(conversation.id), &(&1.content == "second"))
    after
      Engine.stop_all(conversation.id)
    end
  end

  # pass 89a gate C (GCS1): with an image too. Its `/attach` used to stage
  # it, and the prompt then started a turn beside the compaction (images
  # cannot wait in the queue) instead of being refused as README says.
  test "an attached -p with --image during a held /compact is refused, and nothing starts", c do
    c = start_stack(c, grace_ms: 10_000)
    conversation = content_provider!(c, c.conversation, [:compaction])
    png!(c, "shot.png")

    {code, out} = headless({:prompt, "first", :json}, opts(c, conversation: conversation.id))
    assert code == 0 and Jason.decode!(out)["text"] =~ "plain-ok"

    {:ok, compact_id} = Engine.start_compact(conversation, "")

    try do
      assert_receive {:held, :compaction, compactor}, 30_000

      try do
        {code, stdout, stderr} =
          headless_with_stderr(
            {:prompt, "IMAGE-MARK", :json},
            opts(c, conversation: conversation.id, images: ["shot.png"])
          )

        assert {code, Jason.decode!(stdout)["reason"]} == {1, "prompt_not_sent"}
        assert stderr =~ "ncode -p does not wait on the queue"
        assert (Conversations.get(conversation.id).queued || []) == []

        refute Enum.any?(
                 Conversations.list_messages(conversation.id),
                 &(&1.content == "IMAGE-MARK")
               )

        assert conversation.id |> Conversations.list_runs() |> Enum.map(& &1.kind) |> Enum.sort() ==
                 ["chat", "compact"]

        assert RunProcesses.alive?(compact_id)
      after
        send(compactor, :release)
      end

      assert Fixture.eventually(fn -> Conversations.get_run(compact_id).status == "done" end)

      # GCS2: the refused prompt's image is not carried by the next one.
      {code, out} =
        headless({:prompt, "AFTER-MARK", :json}, opts(c, conversation: conversation.id))

      assert {code, Jason.decode!(out)["reason"]} == {0, nil}
      assert no_attachments?(conversation.id, "AFTER-MARK")
    after
      Engine.stop_all(conversation.id)
    end
  end

  # E36: the conversation asked for an automatic compaction, so the prompt's
  # turn is chained onto one. The -p waits for that turn and answers with it:
  # its text, its state and its id (`run_id`), never the compaction's alone;
  # for a plain prompt and for a /plan alike.
  defp chained_case(c, prompt, stored) do
    c = start_stack(c, grace_ms: 10_000)
    test = self()
    conversation = content_provider!(c, c.conversation, [:turn])

    {code, out} = headless({:prompt, "first", :json}, opts(c, conversation: conversation.id))
    assert code == 0 and Jason.decode!(out)["text"] =~ "plain-ok"
    :ok = Conversations.mark_compact_due(conversation.id)

    try do
      start_supervised!(
        {Task,
         fn ->
           send(
             test,
             {:done,
              headless(
                {:prompt, prompt, :json},
                opts(c, conversation: conversation.id, tracked_hook: hook(test))
              )}
           )
         end},
        id: :chained_one_shot
      )

      assert_receive {:tracked, _pid, {:started, [compact_id]}}, 30_000
      assert Conversations.get_run(compact_id).kind == "compact"
      assert_receive {:held, :turn, handler}, 30_000

      try do
        # The compaction is done and its turn is held: the -p waits for it.
        assert Fixture.eventually(fn -> Conversations.get_run(compact_id).status == "done" end)
        refute_receive {:done, _}, 1_500
      after
        send(handler, :release)
      end

      assert_receive {:done, {0, out}}, 30_000
      summary = Jason.decode!(out)
      assert %{"exit_code" => 0, "state" => "done", "reason" => nil} = summary
      assert summary["text"] =~ "held-ok"
      refute summary["text"] =~ "summary"
      assert [%{"id" => ^compact_id, "launched" => false}, turn] = summary["runs"]
      assert summary["run_id"] == turn["id"]
      assert turn["kind"] == "chat" and turn["state"] == "done" and turn["launched"] == false
      assert turn["parent_run_id"] == nil
      assert Conversations.get_run(turn["id"]).launched_by_run_id == nil

      assert Enum.any?(
               Conversations.list_messages(conversation.id),
               &(&1.run_id == turn["id"] and &1.role == "user" and &1.content == stored)
             )
    after
      Engine.stop_all(conversation.id)
    end
  end

  test("an attached -p whose turn waits for an automatic compaction answers with the turn", c,
    do: chained_case(c, "HOLD-NEXT", "HOLD-NEXT")
  )

  test(
    "an attached -p /plan whose turn waits for an automatic compaction answers with the turn",
    c,
    do: chained_case(c, "/plan HOLD-NEXT the release", "HOLD-NEXT the release")
  )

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

  # pass 89a gate C (GCS3): a SIGTERM or SIGHUP while session.open waits,
  # then a refused open: the signal decides the exit and its reason, not the
  # refusal (as on the own path); nothing but the open is asked of the serve.
  test "a signal while the open waits is the exit's cause when the open then fails", c do
    test = self()

    busy =
      {:ok,
       %{
         "op" => "result",
         "response_kind" => "session",
         "value" => %{
           "status" => "refused",
           "reason" => "conversation_busy",
           "detail" => %{"why" => "open"}
         }
       }}

    for {signal, code, word, name} <- [
          {:sigterm, 143, "sigterm", "SIGTERM"},
          {:sighup, 129, "sighup", "SIGHUP"}
        ] do
      fake = FakeServe.start(fn _request -> {:wait_for, test, busy} end, events: self())

      probe = %{
        socket: fake.socket,
        nonce: fake.nonce,
        source_epoch: fake.source_epoch,
        version: "1.0.0",
        pid: 1,
        body_version: 1,
        started_at: "2026-12-11T10:00:00Z"
      }

      caller =
        start_supervised!(
          {Task,
           fn ->
             send(
               test,
               {:done,
                headless_with_stderr(
                  {:prompt, "x", :json},
                  opts(c, attach: fn nil -> {:attach, probe} end)
                )}
             )
           end},
          id: {:signal_open, signal}
        )

      assert_receive {:fake_serve_waiting, serve, ref}, 10_000
      :ok = SwarmCodeCLI.Release.Signals.notify(caller, signal)
      send(serve, {:fake_serve_release, ref})
      assert_receive {:done, {^code, stdout, stderr}}, 10_000

      assert %{"exit_code" => ^code, "reason" => ^word, "state" => "not_started"} =
               Jason.decode!(stdout)

      assert stderr =~ "closed by #{name} while opening the session in ncode serve."
      refute stderr =~ "open in another"

      assert_receive {:fake_serve, {:request, :session_open}}
      refute_received {:fake_serve, {:request, _other}}
    end
  end

  # pass 89a gate C (integrated): `/resume-run` resumes a chat under the
  # project's mode (`Engine.resume_run/1` takes none), so an attached -p with
  # its own --approval refuses it before anything starts; it never becomes a
  # run of that session, and a later -p of the same mode starts its own turn
  # instead of joining a turn of another mode.
  test "an attached -p --approval read-only refuses /resume-run in a full-access project", c do
    c = start_stack(c, grace_ms: 10_000)
    test = self()
    {:ok, project} = Projects.update(c.world.project, %{approval_mode: "full_access"})
    c = %{c | world: %{c.world | project: project}}

    reply = fn
      1 ->
        send(test, {:held, self()})
        receive(do: (:release -> {:text, "first"}))

      _turn ->
        {:text, "ok"}
    end

    {conversation, _provider, _server} = Fixture.provider!(c.world, c.conversation, reply)
    {:ok, stopped} = Engine.start_chat_turn(conversation, "held turn", [])

    try do
      assert_receive {:held, handler}, 30_000
      :ok = Engine.stop_all(conversation.id)
      send(handler, :release)
      assert Fixture.eventually(fn -> Conversations.get_run(stopped).status == "stopped" end)

      {code, stdout, stderr} =
        headless_with_stderr(
          {:prompt, "/resume-run", :json},
          opts(c, conversation: conversation.id, approval_mode: "read_only")
        )

      assert {code, Jason.decode!(stdout)["reason"]} == {1, "prompt_not_sent"}
      assert stderr =~ "/resume-run resumes the run under the project's approval mode"
      assert Enum.map(Conversations.list_runs(conversation.id), & &1.id) == [stopped]

      {code, out} =
        headless(
          {:prompt, "NEXT-MARK", :json},
          opts(c, conversation: conversation.id, approval_mode: "read_only")
        )

      summary = Jason.decode!(out)
      assert {code, summary["state"]} == {0, "done"}
      assert summary["run_id"] != stopped
      assert Conversations.get_run(summary["run_id"]).resumed_from_run_id == nil

      assert [message] =
               Enum.filter(
                 Conversations.list_messages(conversation.id),
                 &(&1.content == "NEXT-MARK")
               )

      assert message.run_id == summary["run_id"]
    after
      Engine.stop_all(conversation.id)
    end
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

  # pass 89a admission lane (capacity sweep): the launcher's default for -p
  # (`SWARM_CONVERSATION=new`, here `conversation: "new"`), run again and
  # again past max_sessions. One slot is reserved by an answered open whose
  # client has not come yet; the other is the jobs'. Each finished job's
  # session keeps its slot through its grace, so every job after the first
  # finds the serve at its limit: the open retires the finished session
  # (never the reserved one) and opens a new conversation. Every job ends
  # done in a conversation of its own, the prompt stored once; the open
  # that met the limit leaves no empty conversation behind.
  test "capacity: sequential default -p jobs past max_sessions each open their own conversation",
       c do
    c = start_stack(c, max_sessions: 2, grace_ms: 30_000)
    project_id = c.world.project.id

    count = fn ->
      Repo.aggregate(from(v in Conversation, where: v.project_id == ^project_id), :count)
    end

    # The reserved slot: an open answered, its client not come.
    {:ok, lobby, _hello} = ServeClient.connect(c.probe.socket, c.probe.nonce, timeout: 5_000)

    {:ok, reserved} =
      ServeClient.open_session(lobby, Attach.open_params(c.world.root, c.conversation.id))

    :ok = ServeClient.close(lobby)
    reserved_backend = Claim.holder(c.conversation.id)
    assert is_pid(reserved_backend)
    reserved_ref = Process.monitor(reserved_backend)
    before = count.()

    conversations =
      for n <- 1..3 do
        {code, out} = headless({:prompt, "job #{n}", :json}, opts(c, conversation: "new"))
        summary = Jason.decode!(out)
        assert {code, summary["state"]} == {0, "done"}, "job #{n} did not end done"
        assert summary["text"] =~ "attached-ok"
        assert Sessions.count(c.info.sessions) <= 2

        # The serve has seen the job's client leave (its session is idle).
        assert Fixture.eventually(fn ->
                 Enum.all?(:sys.get_state(c.info.sessions).sessions, fn {backend, session} ->
                   backend == reserved_backend or session.clients == 0
                 end)
               end)

        summary["conversation_id"]
      end

    assert length(Enum.uniq(conversations)) == 3
    refute c.conversation.id in conversations
    # Exactly the three conversations the jobs used: none left empty.
    assert count.() == before + 3

    for {id, n} <- Enum.with_index(conversations, 1) do
      prompts =
        for %{role: "user", content: content} <- Conversations.list_messages(id), do: content

      assert prompts == ["job #{n}"], "job #{n}'s prompt is not stored exactly once"
    end

    # The reserved slot was never taken: its backend lives, still reserved
    # for its own client, whose nonce still admits.
    refute_received {:DOWN, ^reserved_ref, _, _, _}
    assert Claim.holder(c.conversation.id) == reserved_backend
    assert %{awaiting: true} = :sys.get_state(c.info.sessions).sessions[reserved_backend]
    # Only whether it admits: a failed match must not print the binding.
    admitted? =
      match?(
        {:ok, %{backend: ^reserved_backend}},
        Sessions.admit(c.info.sessions, reserved.nonce)
      )

    assert admitted?, "the reserved open's nonce no longer admits"
  end

  # A1 (admission lane): a switch into a conversation an idle serve session
  # holds, opened with long --add-dir folders and running a !cmd, is refused
  # in words inside the client's refusal bound (`DTO.Refusal`, 500 bytes; the
  # folders are not listed then). Through the real socket, data source and
  # decoder, by Home's conversation.open and by /resume ID: each answers the
  # refusal, and the session stays connected and answers its next request
  # (words past the bound made the decoder close the data source).
  test "A1: a refused switch past a holder's long folders leaves the session connected", c do
    c = start_stack(c, grace_ms: 30_000)
    test = self()
    {:ok, target} = Conversations.create(c.world.project.id)
    release = Path.join(c.world.root, "a1-release-#{System.unique_integer([:positive])}")

    roots =
      for n <- 1..4 do
        dir = Path.join(c.world.root, String.duplicate("#{n}", 120))
        File.mkdir_p!(dir)
        dir
      end

    # The holder: opened with the folders; its client came and left.
    {:ok, lobby, _hello} = ServeClient.connect(c.probe.socket, c.probe.nonce, timeout: 5_000)

    answer =
      try do
        ServeClient.open_session(
          lobby,
          Attach.open_params(c.world.root, target.id, interactive: true, extra_read_roots: roots)
        )
      after
        ServeClient.close(lobby)
      end

    assert {:ok, held} = answer
    holder = Claim.holder(target.id)
    assert is_pid(holder)

    start_supervised!(
      Supervisor.child_spec(
        {Task,
         fn ->
           admitted? =
             match?({:ok, %{backend: ^holder}}, Sessions.admit(c.info.sessions, held.nonce))

           send(test, {:visited, admitted?})
         end},
        id: :a1_visit,
        restart: :temporary
      )
    )

    assert_receive {:visited, true}, 5_000

    assert Fixture.eventually(fn ->
             match?(
               %{clients: 0, awaiting: false},
               :sys.get_state(c.info.sessions).sessions[holder]
             )
           end)

    try do
      # ... and a !cmd runs there, so it cannot hand over now.
      command = "while [ ! -e #{release} ]; do sleep 0.05; done"

      assert {:ok, %{"value" => %{"status" => "accepted"}}} =
               GenServer.call(
                 holder,
                 {:service_request, "a1-shell",
                  %Scope{kind: :conversation, id: target.id, generation: 1},
                  %ServiceRequest{
                    operation: :shell_run,
                    params: %{"command" => command},
                    timeout_ms: 5_000
                  }},
                 10_000
               )

      assert length(:sys.get_state(holder).extra_read_roots) == 4
      source = reopen(c, c.conversation.id)
      deadline = System.system_time(:millisecond) + 15_000

      switches = [
        %Request{
          request_id: "a1-open",
          kind: {:conversation_open, target.id},
          scope: %Scope{kind: :global, id: nil, generation: 0},
          generation: 0,
          origin: {:conversation, :open},
          deadline: deadline,
          expected_response: :outcome
        },
        %Request{
          request_id: "a1-resume",
          kind: {:dispatch, :send, "/resume #{target.id}", :main, []},
          scope: reopen_scope(c.conversation.id),
          generation: 0,
          origin: {:draft, {c.conversation.id, :main}},
          deadline: deadline,
          expected_response: :outcome
        }
      ]

      for request <- switches do
        assert %DTO.Outcome{status: :rejected, reason: %DTO.Refusal{code: "busy", text: text}} =
                 reopen_call(source, :command, Request.validate!(request))

        assert byte_size(text) <= 500

        assert String.starts_with?(
                 text,
                 "After pending work ends: ncode --resume #{target.id}, or now with its " <>
                   "--add-dir folders"
               )

        refute text =~ String.duplicate("1", 120)
      end

      # Still connected: the next request is answered, nothing moved.
      assert pending_items(source, c.conversation.id) == []
      assert Claim.holder(target.id) == holder
      assert :sys.get_state(holder).shell != nil
    after
      File.write!(release, "")
    end
  end
end
