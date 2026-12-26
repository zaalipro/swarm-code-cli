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

  alias SwarmCode.Daemon.Serve.{Claim, Stack}
  alias SwarmCode.Daemon.Shutdown
  alias SwarmCode.Domain.{Conversations, Engine, Projects}
  alias SwarmCode.Protocol.Scope
  alias SwarmCode.Test.C020Backend, as: Fixture

  alias SwarmCodeCLI.Release.{
    Attach,
    PersistedSession,
    Serve,
    ServeClient,
    ServeControl,
    ServeLifecycle,
    Signals
  }

  alias SwarmCodeCLI.Test.ChildVM
  alias SwarmCodeCLI.UI.DataSource
  alias SwarmCodeCLI.UI.DataSource.{Delivery, DTO, Request}

  # Random, not VM-local (the pass's ruling, as in manifest_test).
  defp socket_dir(prefix) do
    {:ok, _} = Application.ensure_all_started(:crypto)
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    dir = Path.join("/tmp", "#{prefix}-#{:os.getpid()}-#{suffix}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  # pass 89a gate C (launcher advice, parked by Gate B): the full-screen view's preflight
  # names `-p` first, since `--plain` is refused while a serve runs.
  test "the no-terminal advice names -p and says when --plain works" do
    advice = PersistedSession.pipes_advice()
    assert advice =~ ~s(ncode -p "prompt")
    assert advice =~ "ncode --plain works only while no ncode serve runs"
    assert SwarmCodeCLI.Release.Attach.plain_refusal().action =~ "Use ncode -p"
  end

  describe "a live run" do
    # T8-F10: only this test needs the fixture world (git, Repo, migrations,
    # loopback HTTP, a provider).
    setup do
      world = Fixture.setup_world("serve-close")
      {:ok, conversation} = Conversations.create(world.project.id)
      on_exit(fn -> Engine.stop_all(conversation.id) end)

      {conversation, _provider, _server} =
        Fixture.provider!(world, conversation, fn _ -> :hang end)

      %{conversation: conversation, socket: Path.join(socket_dir("scl-p89c"), "daemon.sock")}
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
  end

  # Gate C-4 (GCS4, README "SIGTERM … closes the serve in order"): from the
  # start of the close no queued prompt starts and a send that reaches a
  # session is refused. Until the close's quiesce, the sessions' closing
  # flag was unset for all of `stop_accepting/1`, whose owner call can take
  # the Service's whole stop (its clients get up to 4 s) and, when it times
  # out, its full bound: a turn that ended meanwhile started its queued
  # successor (which the runs' stop then ended, out of the queue), and a
  # send through a connection not yet closed started a turn.
  #
  # Through the real release close (`Serve.foreground/1`) on the real stack:
  # the stack's `start/1` and `stop_accepting/1` are the real calls, wrapped
  # only to say what they answered, when the close entered the second and
  # what the start's closing flag held then; the test never sets the flag.
  # The barriers, in order, each a message:
  #   1. the stack's owner is suspended before the signal, so the close's
  #      `stop_accepting/1` call waits in its mailbox;
  #   2. `{:accepting, flag}`: the close is inside `stop_accepting/1`;
  #   3. the held turn is released and ends on its own; the backend has
  #      consumed its end once its queue monitor is gone;
  #   4. a send through the session's own connection, still open;
  #   5. no `{:accepted, _}` yet: steps 3 and 4 ran inside the call;
  #   6. the owner resumes (`:answers`: the call succeeds late) or the call
  #      reaches its bound first (`:times_out`, exit 1), then
  #      `{:stopping_runs, _}` holds the runs' stop until the test has
  #      looked, and the close ends with its code.
  # On a failure, the `after` resumes the owner and releases the turn.
  describe "a close held inside stop_accepting" do
    setup do
      world = Fixture.setup_world("serve-close-c4")
      # The lobby's open matches the project by its real path
      # (`System.tmp_dir!()` is a symlink on macOS).
      {:ok, real} = SwarmCode.Domain.Tools.Path.real_path(world.root)
      {:ok, project} = Projects.update(world.project, %{root_path: real})
      world = %{world | root: real, project: project}
      {:ok, conversation} = Conversations.create(project.id)
      on_exit(fn -> Engine.stop_all(conversation.id) end)

      %{
        world: world,
        conversation: conversation,
        socket: Path.join(socket_dir("scl-c4"), "daemon.sock")
      }
    end

    test(
      "a stop_accepting that answers late: a finished turn starts no queued prompt, a send is refused, exit 143",
      c,
      do: held_close_case(c, :answers)
    )

    test("a stop_accepting that times out: the same, and the code is 1", c,
      do: held_close_case(c, :times_out)
    )
  end

  defp held_close_case(c, outcome) do
    test = self()

    # The turn's one model call waits for the test; any later call says so.
    reply = fn
      1 ->
        send(test, {:held, self()})
        receive(do: (:release -> {:text, "late-ok"}))

      call ->
        send(test, {:model_call, call})
        {:text, "ok"}
    end

    {conversation, _provider, _server} = Fixture.provider!(c.world, c.conversation, reply)
    manifest = Path.join(Path.dirname(c.socket), "daemon.json")

    # Both wrappers run in the serve's own process: the start keeps its
    # closing flag there for the wrapped stop_accepting/1 to read.
    start = fn opts ->
      with {:ok, stack, info} <- Stack.start(opts) do
        Process.put(:c4_closing, info.closing)
        send(test, {:started, stack, Map.take(info, [:socket, :nonce, :closing])})
        {:ok, stack, info}
      end
    end

    stop_accepting = fn stack ->
      send(test, {:accepting, :atomics.get(Process.get(:c4_closing), 1)})
      answer = Stack.stop_accepting(stack)
      send(test, {:accepted, answer})
      answer
    end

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
               stack: [env: %{}],
               stack_api: [start: start, stop_accepting: stop_accepting]
             )
           end)

         send(test, {:code, code})
       end})

    assert_receive {:started, stack, %{socket: socket, nonce: nonce, closing: closing}}, 30_000
    source = session!(c, socket, nonce, conversation.id)
    backend = Claim.holder(conversation.id)
    assert is_pid(backend)

    resume = fn ->
      try do
        :sys.resume(stack)
      catch
        :exit, _gone -> :ok
      end
    end

    monitors = fn ->
      get_in(:sys.get_state(backend, 5_000).queues.entries, [conversation.id, :monitors]) || %{}
    end

    assert %DTO.Outcome{status: :accepted, disposition: :started, identifiers: [run_id]} =
             command!(
               source,
               "c4-hold",
               conversation.id,
               {:dispatch, :send, "hold on", :main, []}
             )

    assert_receive {:held, handler}, 30_000

    try do
      assert %DTO.Outcome{status: :accepted, disposition: :queued, identifiers: []} =
               command!(
                 source,
                 "c4-queue",
                 conversation.id,
                 {:dispatch, :queue, "successor", :main, []}
               )

      runs = length(Conversations.list_runs(conversation.id))
      # The backend watches the held turn's end (its queue monitor).
      assert Fixture.eventually(fn -> map_size(monitors.()) > 0 end)
      assert :atomics.get(closing, 1) == 0

      # Barriers 1 and 2.
      :ok = :sys.suspend(stack)
      send(serve, {:shutdown_signal, :sigterm})
      assert_receive {:accepting, flag_at_entry}, 30_000

      # Barrier 3: the turn ends on its own, and the backend consumed its end.
      send(handler, :release)

      assert Fixture.eventually(fn ->
               Enum.any?(
                 Conversations.list_runs(conversation.id),
                 &(&1.id == run_id and &1.status == "done")
               )
             end)

      assert Fixture.eventually(fn -> run_id not in Engine.running_run_ids() end)
      assert Fixture.eventually(fn -> monitors.() == %{} end)

      # Barrier 4: a send through the session's connection, still open.
      late =
        command!(source, "c4-late", conversation.id, {:dispatch, :send, "late", :main, []})

      # Barrier 5: all of it ran inside the close's stop_accepting/1 call.
      in_call =
        receive do
          {:accepted, answer} -> {:answered, answer}
        after
          0 -> :waiting
        end

      model_calls = model_calls()

      facts = %{
        flag_at_entry: flag_at_entry,
        in_call: in_call,
        predecessor: run_status(conversation.id, run_id),
        answered: answered?(conversation.id, "late-ok"),
        queued: Conversations.get(conversation.id).queued,
        runs: length(Conversations.list_runs(conversation.id)),
        live: Engine.running_run_ids(),
        model_calls: model_calls,
        late:
          {late.status, late.reason && late.reason.code, late.reason && late.reason.text,
           late.identifiers}
      }

      assert facts == %{
               flag_at_entry: 1,
               in_call: :waiting,
               predecessor: "done",
               answered: true,
               queued: ["successor"],
               runs: runs,
               live: [],
               model_calls: [],
               late:
                 {:rejected, "busy",
                  "ncode serve is closing, so this was not sent and nothing started. " <>
                    "Send it again once ncode serve is back.", []}
             }

      # Barrier 6.
      {expected_answer, code} =
        case outcome do
          :answers ->
            resume.()
            {:ok, 143}

          :times_out ->
            {{:error, :timeout}, 1}
        end

      assert_receive {:accepted, ^expected_answer}, 30_000
      assert_receive {:stopping_runs, ^serve}, 30_000
      if outcome == :answers, do: refute(File.exists?(manifest))
      resume.()
      send(serve, :go_on)
      assert_receive {:code, ^code}, 60_000

      # Nothing the close did started the queued prompt either.
      assert Conversations.get(conversation.id).queued == ["successor"]
      assert length(Conversations.list_runs(conversation.id)) == runs
      assert Engine.running_run_ids() == []
      assert model_calls() == []
      refute File.exists?(manifest)
    after
      resume.()
      send(handler, :release)
    end
  end

  # The lobby's open, then the session's own connection: a screen's
  # (interactive, no --approval), bound to this process. The source is
  # temporary: the serve's close ends its connection.
  defp session!(c, socket, nonce, conversation_id) do
    assert {:ok, lobby, _hello} = ServeClient.connect(socket, nonce, timeout: 5_000)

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
           socket_path: socket, nonce: opened.nonce, source_epoch: opened.source_epoch},
          id: :c4_session,
          restart: :temporary
        )
      )

    source =
      case started do
        {:ok, source} -> source
        _other -> flunk("the session's data source did not start")
      end

    assert {:ok, "c4"} = DataSource.bind_owner(source, self(), "c4")
    source
  end

  defp command!(source, id, conversation_id, kind) do
    request =
      Request.validate!(%Request{
        request_id: id,
        kind: kind,
        scope: %Scope{kind: :conversation, id: conversation_id, generation: 0},
        generation: 0,
        origin: {:draft, {conversation_id, :main}},
        deadline: System.system_time(:millisecond) + 15_000,
        expected_response: :outcome
      })

    assert :ok = DataSource.command(source, request)

    assert_receive {:swarm_code_ui_data, _epoch, token,
                    %Delivery{kind: :response, request_id: ^id, body: body}},
                   15_000

    :ok = DataSource.consume(source, token, :applied)
    body
  end

  # The model calls after the held one, in the order they came.
  defp model_calls do
    receive do
      {:model_call, call} -> [call | model_calls()]
    after
      0 -> []
    end
  end

  defp run_status(conversation_id, run_id) do
    Enum.find_value(Conversations.list_runs(conversation_id), &(&1.id == run_id && &1.status))
  end

  defp answered?(conversation_id, text) do
    Enum.any?(
      Conversations.list_messages(conversation_id),
      &(&1.role == "assistant" and &1.content == text)
    )
  end

  # T8-F1 (b): the close's order, through recorders of the stack's calls.
  # Gate C (GCS4): the quiesce gets what the start answered (the sessions
  # table and its closing flag), never the stack's owner and never the nonce.
  # Gate C-4: each recorder says what the flag held when it was called. The
  # stand-in quiesce sets nothing, so the 1 every step sees is the close's
  # own, set at its start, before stop_accepting/1.
  test "the close stops accepting, quiesces the sessions, stops the runs, then the stack" do
    test = self()
    fake_stack = start_supervised!({Agent, fn -> :stack end})
    fake_sessions = start_supervised!({Agent, fn -> :sessions end}, id: :fake_sessions)
    closing = :atomics.new(1, [])
    info = %{sessions: fake_sessions, closing: closing, nonce: "p89a-public-test-value"}

    record = fn step ->
      fn arg -> send(test, {:step, step, arg, :atomics.get(closing, 1)}) && :ok end
    end

    serve =
      start_supervised!({Task,
       fn ->
         # The "listening" line goes to stderr; kept out of the run's output.
         {code, _stderr} =
           ExUnit.CaptureIO.with_io(:stderr, fn ->
             Serve.foreground(
               signals: false,
               storage: fn _boot, _log, fun -> {:ok, fun.(:launcher)} end,
               socket_path: "/unused/daemon.sock",
               storage_pids: [],
               stop_runs: fn -> record.(:stop_runs).(nil) end,
               on_stack: fn stack -> send(test, {:stack, stack}) end,
               stack_api: [
                 start: fn _opts -> {:ok, fake_stack, info} end,
                 stop_accepting: record.(:stop_accepting),
                 quiesce: record.(:quiesce),
                 stop: record.(:stop)
               ]
             )
           end)

         send(test, {:code, code})
       end})

    assert_receive {:stack, ^fake_stack}, 5_000
    assert :atomics.get(closing, 1) == 0
    send(serve, {:shutdown_signal, :sigterm})
    assert_receive {:code, 143}, 5_000

    steps =
      for _ <- 1..4,
          do: receive(do: ({:step, step, arg, flag} -> {step, arg, flag}), after: (0 -> nil))

    assert [
             {:stop_accepting, ^fake_stack, 1},
             {:quiesce, quiesced, 1},
             {:stop_runs, nil, 1},
             {:stop, ^fake_stack, 1}
           ] = steps

    assert quiesced == %{sessions: fake_sessions, closing: closing}
    # GB1b-B15: no call is made twice (B48: `stop/1` runs once, never retried).
    refute_received {:step, _, _, _}
  end

  # Gate C-4: the close after a failure (a callback that raised once the
  # stack had started) sets the flag at its start too, before it stops
  # accepting; the raise goes on after the close.
  test "the close after a failure sets the closing flag before it stops accepting" do
    test = self()
    fake_stack = start_supervised!({Agent, fn -> :stack end})
    fake_sessions = start_supervised!({Agent, fn -> :sessions end}, id: :fake_sessions)
    closing = :atomics.new(1, [])

    record = fn step ->
      fn _arg -> send(test, {:step, step, :atomics.get(closing, 1)}) && :ok end
    end

    assert_raise RuntimeError, "on_stack failed", fn ->
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Serve.foreground(
          signals: false,
          storage: fn _boot, _log, fun -> {:ok, fun.(:launcher)} end,
          socket_path: "/unused/daemon.sock",
          storage_pids: [],
          stop_runs: fn -> record.(:stop_runs).(nil) end,
          on_stack: fn _stack -> raise "on_stack failed" end,
          stack_api: [
            start: fn _opts -> {:ok, fake_stack, %{sessions: fake_sessions, closing: closing}} end,
            stop_accepting: record.(:stop_accepting),
            quiesce: record.(:quiesce),
            stop: record.(:stop)
          ]
        )
      end)
    end

    steps =
      for _ <- 1..4, do: receive(do: ({:step, step, flag} -> {step, flag}), after: (0 -> nil))

    assert steps == [stop_accepting: 1, quiesce: 1, stop_runs: 1, stop: 1]
    refute_received {:step, _, _}
  end

  # A stand-in start answers what a real one does (`Stack.info()`): the
  # close needs the sessions' closing flag (gate C-4), and sets it even when
  # its quiesce fails.
  test "a quiesce that fails makes the close's code 1 and the close goes on" do
    test = self()
    fake_stack = start_supervised!({Agent, fn -> :stack end})
    fake_sessions = start_supervised!({Agent, fn -> :sessions end}, id: :fake_sessions)
    closing = :atomics.new(1, [])

    serve =
      start_supervised!({Task,
       fn ->
         # The "listening" line goes to stderr; kept out of the run's output.
         {code, _stderr} =
           ExUnit.CaptureIO.with_io(:stderr, fn ->
             Serve.foreground(
               signals: false,
               storage: fn _boot, _log, fun -> {:ok, fun.(:launcher)} end,
               socket_path: "/unused/daemon.sock",
               storage_pids: [],
               stop_runs: fn -> send(test, :stop_runs) end,
               on_stack: fn stack -> send(test, {:stack, stack}) end,
               stack_api: [
                 start: fn _opts ->
                   {:ok, fake_stack, %{sessions: fake_sessions, closing: closing}}
                 end,
                 stop_accepting: fn _ -> :ok end,
                 quiesce: fn _ -> {:error, :timeout} end,
                 stop: fn _ -> send(test, :stop) && :ok end
               ]
             )
           end)

         send(test, {:code, code})
       end})

    assert_receive {:stack, ^fake_stack}, 5_000
    send(serve, {:shutdown_signal, :sigterm})
    assert_receive {:code, 1}, 5_000
    assert_received :stop_runs
    assert_received :stop
    refute_received :stop
    assert :atomics.get(closing, 1) == 1
  end

  # Workflows that paused because their provider did not answer come back by
  # themselves in a serve: once its storage is open and its stack is up, and no
  # more from the moment its close begins, or an update asks for one.
  test "paused workflows come back while the serve is up and no more once it closes" do
    alias SwarmCode.Domain.Workflows.Runner.Watchdog
    test = self()
    fake_stack = start_supervised!({Agent, fn -> :stack end})
    fake_sessions = start_supervised!({Agent, fn -> :sessions end}, id: :fake_sessions)
    closing = :atomics.new(1, [])
    note = fn name -> send(test, {name, Process.whereis(Watchdog)}) end

    serve =
      start_supervised!({Task,
       fn ->
         # The "listening" line goes to stderr; kept out of the run's output.
         {code, _stderr} =
           ExUnit.CaptureIO.with_io(:stderr, fn ->
             Serve.foreground(
               signals: false,
               storage: fn _boot, _log, fun ->
                 note.(:storage_open)
                 {:ok, fun.(:launcher)}
               end,
               socket_path: "/unused/daemon.sock",
               storage_pids: [],
               stop_runs: fn -> note.(:stop_runs) end,
               stack_api: [
                 start: fn _opts ->
                   note.(:stack_start)
                   {:ok, fake_stack, %{sessions: fake_sessions, closing: closing}}
                 end,
                 stop_accepting: fn _ -> note.(:stop_accepting) && :ok end,
                 quiesce: fn _ -> :ok end,
                 stop: fn _ -> :ok end
               ]
             )
           end)

         send(test, {:code, code})
       end})

    assert_receive {:storage_open, nil}, 5_000
    assert_receive {:stack_start, nil}, 5_000
    assert Fixture.eventually(fn -> is_pid(Process.whereis(Watchdog)) end)

    # The flag an update that found the serve idle sets before the serve hears.
    resume = :sys.get_state(Watchdog).funs.resume
    :atomics.put(closing, 1, 1)
    assert resume.(%{run_id: Ecto.UUID.generate()}) == {:error, :not_paused}
    :atomics.put(closing, 1, 0)

    send(serve, {:shutdown_signal, :sigterm})
    assert_receive {:stop_accepting, nil}, 5_000
    assert_receive {:stop_runs, nil}, 5_000
    assert_receive {:code, 143}, 5_000
    assert Process.whereis(Watchdog) == nil
  end

  # T8-F3: the shutdown's worker never outlives the call.
  test "stop_live_runs/2 past its bound answers [] and its worker is dead" do
    test = self()

    blocked = fn ->
      send(test, {:worker, self()})
      receive(do: (:ncode_test_never -> %{stopped_runs: [:never]}))
    end

    started = System.monotonic_time(:millisecond)
    caller = Task.async(fn -> PersistedSession.stop_live_runs(blocked, 100) end)
    assert_receive {:worker, worker}, 2_000
    ref = Process.monitor(worker)
    assert Task.await(caller, 2_000) == []
    assert System.monotonic_time(:millisecond) - started < 2_000
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 1_000
  end

  test "stop_live_runs/2 answers the runs a quick shutdown stopped" do
    assert PersistedSession.stop_live_runs(fn -> %{stopped_runs: [:one]} end, 1_000) == [:one]
  end

  # T8-F2: the serve's recovery never runs on behind a published serve.
  test "recover_strictly/2 past its bound refuses and its worker is dead" do
    test = self()

    blocked = fn ->
      send(test, {:worker, self()})
      receive(do: (:ncode_test_never -> :ok))
    end

    caller = Task.async(fn -> PersistedSession.recover_strictly(blocked, 100) end)
    assert_receive {:worker, worker}, 2_000
    ref = Process.monitor(worker)
    assert Task.await(caller, 2_000) == {:error, :recovery_timeout}
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 1_000
  end

  test "recover_strictly/2 logs a raise in the recovery and goes on" do
    assert PersistedSession.recover_strictly(fn -> raise "recovery broke" end, 1_000) == :ok
    assert PersistedSession.recover_strictly(fn -> :done end, 1_000) == :ok
  end

  # GB1a-T8-OOS-link: the workers are unlinked, so a worker that raises or
  # exits never ends its caller.
  test "stop_live_runs/2 with a worker that raises or exits answers [] and its caller lives on" do
    assert PersistedSession.stop_live_runs(fn -> raise "shutdown broke" end, 1_000) == []
    assert PersistedSession.stop_live_runs(fn -> exit(:shutdown_broke) end, 1_000) == []
    assert PersistedSession.stop_live_runs(fn -> :no_runs end, 1_000) == []
  end

  test "recover_strictly/2 with a worker ended by a linked exit refuses; its caller lives on" do
    test = self()

    # GB1a-F102: the worker waits for `:go`, sent once both monitors are
    # set, so neither can miss its process's end. The `spawn_link` is the
    # linked exit under test (GB1a-F101: it ends at once, nothing outlives
    # the test).
    linked_exit = fn ->
      send(test, {:worker, self()})
      receive(do: (:go -> :ok))
      _ = spawn_link(fn -> exit(:recovery_broke) end)
      receive(do: (:ncode_test_never -> :ok))
    end

    caller = Task.async(fn -> PersistedSession.recover_strictly(linked_exit, 5_000) end)
    caller_ref = Process.monitor(caller.pid)
    assert_receive {:worker, worker}, 2_000
    worker_ref = Process.monitor(worker)
    send(worker, :go)
    assert Task.await(caller, 5_000) == {:error, :recovery_timeout}
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}, 1_000
    # The caller ended by returning, not through the worker's link.
    assert_receive {:DOWN, ^caller_ref, :process, _, :normal}, 1_000
  end

  test "a shutdown worker that raises: the serve's close goes on and keeps its code" do
    test = self()
    fake_stack = start_supervised!({Agent, fn -> :stack end})
    fake_sessions = start_supervised!({Agent, fn -> :sessions end}, id: :fake_sessions)
    # What a real start answers (`Stack.info()`); the close needs its flag.
    info = %{sessions: fake_sessions, closing: :atomics.new(1, [])}
    record = fn step -> fn _stack -> send(test, {:step, step}) && :ok end end

    stop_runs = fn ->
      send(test, {:step, :stop_runs})
      PersistedSession.stop_live_runs(fn -> raise "shutdown broke" end, 1_000)
    end

    serve =
      start_supervised!({Task,
       fn ->
         # The "listening" line goes to stderr; kept out of the run's output.
         {code, _stderr} =
           ExUnit.CaptureIO.with_io(:stderr, fn ->
             Serve.foreground(
               signals: false,
               storage: fn _boot, _log, fun -> {:ok, fun.(:launcher)} end,
               socket_path: "/unused/daemon.sock",
               storage_pids: [],
               stop_runs: stop_runs,
               on_stack: fn stack -> send(test, {:stack, stack}) end,
               stack_api: [
                 start: fn _opts -> {:ok, fake_stack, info} end,
                 stop_accepting: record.(:stop_accepting),
                 quiesce: record.(:quiesce),
                 stop: record.(:stop)
               ]
             )
           end)

         send(test, {:code, code})
       end})

    ref = Process.monitor(serve)
    assert_receive {:stack, ^fake_stack}, 5_000
    send(serve, {:shutdown_signal, :sigterm})
    assert_receive {:code, 143}, 5_000
    assert_receive {:DOWN, ^ref, :process, ^serve, :normal}, 5_000

    steps = for _ <- 1..4, do: receive(do: ({:step, step} -> step), after: (0 -> nil))
    assert steps == [:stop_accepting, :quiesce, :stop_runs, :stop]
    # GB1b-B15: no call is made twice (B48: `stop/1` runs once, never retried).
    refute_received {:step, _}
  end

  test "a signal's close of a serve may take a session's window plus the tree's stop budget" do
    assert Serve.close_deadline_ms() == Signals.deadline_ms() + Stack.stop_budget_ms()
  end

  # pass 89a gate C (Q-13.3, option B): a signal during the storage's opening
  # is held until the opening ends (the launcher's readiness, then the boot
  # recovery), so a stop may take that bound and then the whole close.
  test "a stop's window is the storage's opening bound plus the close deadline" do
    assert PersistedSession.storage_ready_ms() == 120_000
    assert PersistedSession.recovery_timeout_ms() == 30_000

    assert Serve.opening_bound_ms() ==
             PersistedSession.storage_ready_ms() + PersistedSession.recovery_timeout_ms()

    assert Serve.stop_window_ms() == Serve.opening_bound_ms() + Serve.close_deadline_ms()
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

    # A scratch database of the current schema (or of `lineage`), its own
    # HOME, XDG roots, config folder and socket folder (0700). Nothing points
    # at real data.
    defp scratch(_c, lineage \\ :current) do
      source = SchemaFixture.database!(lineage, SwarmCode.Daemon.Test.LeaseFixture.build_root())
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

      ChildVM.start(elixir, ChildVM.code_path() ++ ["-e", prelude(s) <> body], env)
    end

    defp child_output(child, text), do: ChildVM.output_until(child, text, 60_000)
    defp child_exit(child), do: ChildVM.exit_status(child, 60_000)
    defp term!(child), do: {_, 0} = System.cmd("/bin/kill", ["-TERM", "#{child.os_pid}"])

    test "both launcher arities, a refusal, a callback failure and the lease re-acquired", c do
      s = scratch(c)

      port =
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

      port =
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
      term!(port)
      assert {143, _output} = child_exit(port)
      # B42: the serve's close ran Daemon.Shutdown; the storage's close did not run it again.
      assert File.read!(s.marker) |> String.split("\n", trim: true) == ["session_end"]

      again =
        start_child(s, """
        step.("again", PersistedSession.with_foundation([boot_config: boot.(none)], fn -> :again end) == {:ok, :again})
        System.halt(0)
        """)

      assert {0, output} = child_exit(again)
      assert output =~ "step again ok"
    end

    # GB1b-B18 (R3-8.1): a serve callback that raises before the serve's
    # close marked the shutdown: the storage's close runs the fallback
    # `Daemon.Shutdown` once, so the hooked project sees one session_end.
    test "a callback that raises before the close: the storage's fallback runs one session_end",
         c do
      s = scratch(c)
      project_root = Path.dirname(s.marker)

      port =
        start_child(s, """
        project_root = #{inspect(project_root)}
        File.mkdir_p!(Path.join(project_root, ".swarm_code"))

        File.write!(
          Path.join(project_root, ".swarm_code/config.json"),
          ~s({"hooks":{"session_end":[{"command":"echo \\\\"$NCODE_EVENT\\\\" >> '#{s.marker}'"}]}})
        )

        step.("callback",
          match?(
            {:error, %{status: 1, reason: :unexpected_error}},
            PersistedSession.with_serve_storage(boot.(none), log, fn _launcher ->
              alias SwarmCode.Domain.Projects
              {:ok, project} = Projects.create(%{name: "Hooked", root_path: project_root})
              {:ok, project} = Projects.trust(project)
              {:ok, _} = Projects.touch(project)
              raise "callback failed"
            end)
          ))

        System.halt(0)
        """)

      assert {0, output} = child_exit(port)
      assert output =~ "step callback ok"
      # The close was never reached, so nothing marked the shutdown: the
      # fallback ran it, once.
      assert File.read!(s.marker) |> String.split("\n", trim: true) == ["session_end"]
    end

    # Gate C (B05, pre-existing): `ncode -p`'s own storage
    # (`with_saved_session/2`) stopped the live runs after the session and
    # then again in the storage's close, so a trusted project's session_end
    # hooks ran twice. Now once; a session whose callback raised (before its
    # own stop) still gets the close's fallback, once. A keyless loopback
    # provider lets the session open; nothing is sent to it.
    test "B05: -p's own storage runs Daemon.Shutdown once, and its fallback once after a raise",
         c do
      s = scratch(c)
      project_root = Path.dirname(s.marker)

      port =
        start_child(s, """
        for name <- ~w(SWARM_MODEL_OVERRIDE NCODE_EFFORT SWARM_EFFORT SWARM_CONVERSATION SWARM_SETTINGS_ONLY),
            do: System.delete_env(name)

        alias SwarmCode.Domain.{Projects, Providers}
        project_root = #{inspect(project_root)}
        marker = #{inspect(s.marker)}
        File.mkdir_p!(Path.join(project_root, ".swarm_code"))

        File.write!(
          Path.join(project_root, ".swarm_code/config.json"),
          ~s({"hooks":{"session_end":[{"command":"echo \\\\"$NCODE_EVENT\\\\" >> '#{s.marker}'"}]}})
        )

        hooks = fn ->
          case File.read(marker) do
            {:ok, text} -> length(String.split(text, "\\n", trim: true))
            {:error, :enoent} -> 0
          end
        end

        step.("setup",
          PersistedSession.with_foundation([boot_config: boot.(none)], fn ->
            {:ok, _} =
              Providers.create(%{
                name: "loopback",
                kind: "openai_compatible",
                base_url: "http://127.0.0.1:9/v1",
                models: ["fixture"],
                default_model: "fixture"
              })

            :ready
          end) == {:ok, :ready})

        options = [boot_config: boot.(none), project_root: project_root, conversation: :new]
        before = hooks.()

        step.("own",
          PersistedSession.with_saved_session(options, fn session ->
            {:ok, _} = Projects.trust(session.project)
            :done
          end) == {:ok, :done})

        IO.puts("own hooks " <> Integer.to_string(hooks.() - before))
        before = hooks.()

        step.("raised",
          match?(
            {:error, %{reason: :unexpected_error}},
            PersistedSession.with_saved_session(options, fn _session -> raise "callback failed" end)
          ))

        IO.puts("raised hooks " <> Integer.to_string(hooks.() - before))
        System.halt(0)
        """)

      assert {0, output} = child_exit(port)
      for name <- ~w(setup own raised), do: assert(output =~ "step #{name} ok")
      refute output =~ "FAILED"
      assert output =~ "own hooks 1\n"
      assert output =~ "raised hooks 1\n"
    end

    # Gate C (B05, the TUI's own path): the full screen on the session's own
    # backend stopped the live runs once the screen closed (`tui/3`) and then
    # again in the storage's close, so a trusted project's session_end hooks
    # ran twice. `tui_session_for_test/3` runs the real `with_storage/4` and
    # `tui/3`; `run_ui/5` starts the session's own PersistedBackend and
    # Service. Only the terminal side is a stand-in (`run_ui/5`'s seams): a
    # source, an owner that ends normally once it is watched, a runtime that
    # has already ended, and no sweep of /tmp.
    test "B05: the TUI's own path runs Daemon.Shutdown once", c do
      s = scratch(c)
      project_root = Path.dirname(s.marker)

      port =
        start_child(s, """
        for name <- ~w(SWARM_MODEL_OVERRIDE NCODE_EFFORT SWARM_EFFORT SWARM_CONVERSATION SWARM_SETTINGS_ONLY SWARM_RESUME_PICKER),
            do: System.delete_env(name)

        # `tui_session_for_test/3` (like `run_for_test/1`) asks Mix for the
        # test environment; this child VM has no Mix running of its own.
        {:ok, _} = Application.ensure_all_started(:mix)
        Mix.env(:test)

        alias SwarmCode.Domain.{Projects, Providers}
        project_root = #{inspect(project_root)}
        marker = #{inspect(s.marker)}
        File.mkdir_p!(Path.join(project_root, ".swarm_code"))

        File.write!(
          Path.join(project_root, ".swarm_code/config.json"),
          ~s({"hooks":{"session_end":[{"command":"echo \\\\"$NCODE_EVENT\\\\" >> '#{s.marker}'"}]}})
        )

        hooks = fn ->
          case File.read(marker) do
            {:ok, text} -> length(String.split(text, "\\n", trim: true))
            {:error, :enoent} -> 0
          end
        end

        step.("setup",
          PersistedSession.with_foundation([boot_config: boot.(none)], fn ->
            {:ok, _} =
              Providers.create(%{
                name: "loopback",
                kind: "openai_compatible",
                base_url: "http://127.0.0.1:9/v1",
                models: ["fixture"],
                default_model: "fixture"
              })

            :ready
          end) == {:ok, :ready})

        start_source = fn sup, _options ->
          {:ok, pid} =
            Supervisor.start_child(
              sup,
              Supervisor.child_spec({Task, fn -> receive(do: (:ncode_test_never -> :ok)) end},
                id: :b05_source,
                restart: :temporary
              )
            )

          pid
        end

        screen = fn sup, _setup, _source ->
          launcher = self()

          watched = fn again ->
            {:monitored_by, by} = Process.info(self(), :monitored_by)

            if launcher in by,
              do: :ok,
              else: receive(do: (:ncode_test_never -> :ok), after: (5 -> again.(again)))
          end

          {:ok, owner} =
            Supervisor.start_child(
              sup,
              Supervisor.child_spec({Task, fn -> watched.(watched) end},
                id: :b05_owner,
                restart: :temporary
              )
            )

          {:ok, runtime} =
            Supervisor.start_child(
              sup,
              Supervisor.child_spec({Task, fn -> :ok end}, id: :b05_runtime, restart: :temporary)
            )

          ref = Process.monitor(runtime)
          receive(do: ({:DOWN, ^ref, :process, ^runtime, _} -> :ok))
          {owner, runtime}
        end

        before = hooks.()

        answer =
          PersistedSession.tui_session_for_test(boot.(none), project_root,
            on_session: fn session -> {:ok, _} = Projects.trust(session.project) end,
            start_source: start_source,
            screen: screen,
            sweep: fn -> [] end
          )

        case answer do
          {:ok, {:ok, outcome, summary}} ->
            IO.puts("tui outcome " <> inspect(outcome) <> " stopped " <> inspect(is_list(summary.stopped)))

          other ->
            IO.puts("tui other " <> inspect(other, limit: 12))
        end

        IO.puts("tui hooks " <> Integer.to_string(hooks.() - before))
        System.halt(0)
        """)

      assert {0, output} = child_exit(port)
      assert output =~ "step setup ok"
      refute output =~ "FAILED"
      assert output =~ "tui outcome :ok stopped true\n"
      assert output =~ "tui hooks 1\n"
    end

    # Workflows that paused because their provider did not answer come back by
    # themselves in the full screen of a session that owns its storage, while
    # the screen is there: not while the storage opens, and not from the moment
    # the terminal has gone (the process may then stay for its runs). Never in
    # `ncode settings`, `-p`, `--plain` and acp (`with_saved_session/2`) or
    # `ncode config` (`with_foundation/2`).
    test "paused workflows come back by themselves only while an own full screen is there", c do
      s = scratch(c)
      project_root = Path.dirname(s.marker)

      port =
        start_child(s, """
        for name <- ~w(SWARM_MODEL_OVERRIDE NCODE_EFFORT SWARM_EFFORT SWARM_CONVERSATION SWARM_SETTINGS_ONLY SWARM_RESUME_PICKER),
            do: System.delete_env(name)

        {:ok, _} = Application.ensure_all_started(:mix)
        Mix.env(:test)
        File.mkdir_p!(#{inspect(project_root)})
        project_root = #{inspect(project_root)}

        note = fn name ->
          there? = Process.whereis(SwarmCode.Domain.Workflows.Runner.Watchdog) != nil
          IO.puts(name <> " " <> if(there?, do: "comes back", else: "stays paused"))
        end

        step.("config",
          PersistedSession.with_foundation([boot_config: boot.(none)], fn ->
            {:ok, _} =
              SwarmCode.Domain.Providers.create(%{
                name: "loopback",
                kind: "openai_compatible",
                base_url: "http://127.0.0.1:9/v1",
                models: ["fixture"],
                default_model: "fixture"
              })

            note.("config")
            :ready
          end) == {:ok, :ready})

        options = [boot_config: boot.(none), project_root: project_root, conversation: :new]

        step.("headless",
          PersistedSession.with_saved_session(options, fn _session ->
            note.("headless")
            :done
          end) == {:ok, :done})

        # A part of the session that ends with it: what is there once the
        # screen has gone.
        start_source = fn name ->
          fn sup, _options ->
            {:ok, pid} =
              Supervisor.start_child(
                sup,
                Supervisor.child_spec(
                  {Task,
                   fn ->
                     Process.flag(:trap_exit, true)
                     receive(do: ({:EXIT, _, _} -> note.(name <> " after the screen")))
                   end},
                  id: :watchdog_source,
                  restart: :temporary
                )
              )

            pid
          end
        end

        # The terminal's owner ends once the session watches it, by itself or
        # with the hang-up that a closed window sends.
        screen = fn name, signal ->
          fn sup, _setup, _source ->
            launcher = self()

            watched = fn again ->
              {:monitored_by, by} = Process.info(self(), :monitored_by)
              if launcher in by, do: :ok, else: receive(after: (5 -> again.(again)))
            end

            {:ok, owner} =
              Supervisor.start_child(
                sup,
                Supervisor.child_spec(
                  {Task,
                   fn ->
                     watched.(watched)
                     note.(name <> " on screen")

                     if signal do
                       send(launcher, {:shutdown_signal, signal})
                       receive(do: (:ncode_test_never -> :ok))
                     end
                   end},
                  id: :watchdog_owner,
                  restart: :temporary
                )
              )

            {:ok, runtime} =
              Supervisor.start_child(
                sup,
                Supervisor.child_spec({Task, fn -> :ok end}, id: :watchdog_runtime, restart: :temporary)
              )

            ref = Process.monitor(runtime)
            receive(do: ({:DOWN, ^ref, :process, ^runtime, _} -> :ok))
            {owner, runtime}
          end
        end

        for {name, signal, settings} <- [
              {"own", nil, nil},
              {"hung up", :sighup, nil},
              {"settings", nil, "1"}
            ] do
          if settings, do: System.put_env("SWARM_SETTINGS_ONLY", settings)

          answer =
            PersistedSession.tui_session_for_test(boot.(none), project_root,
              on_session: fn _session -> note.(name <> " opening") end,
              start_source: start_source.(name),
              screen: screen.(name, signal),
              sweep: fn -> [] end
            )

          expected = if signal, do: {:signal, signal}, else: :ok
          step.(name, match?({:ok, {:ok, ^expected, _summary}}, answer))
          note.(name <> " closed")
        end

        System.halt(0)
        """)

      assert {0, output} = child_exit(port)
      refute output =~ "FAILED"
      for name <- ~w(config headless own settings), do: assert(output =~ "step #{name} ok")
      assert output =~ "step hung up ok"

      told = for line <- String.split(output, "\n"), line =~ "comes back", do: line
      assert told == ["own on screen comes back", "hung up on screen comes back"], output

      for name <-
            ["config", "headless", "settings on screen"] ++
              for(
                session <- ["own", "hung up", "settings"],
                part <- ["opening", "after the screen", "closed"],
                do: session <> " " <> part
              ),
          do: assert(output =~ name <> " stays paused", output)
    end

    # pass 89a gate C (Q-13.3): a SIGKILL while the storage opens and makes
    # its verified backup, at a test hook of the backup (FoundationGate's
    # `backup_options`): `:after_snapshot` (the VACUUM's copy made, not yet
    # verified; a kill inside the VACUUM itself is not reachable through these
    # seams, the broker's pause fault being a `DirectoryHelper` option the
    # backup never passes) and `:after_database_link` (the final database
    # linked, its manifest not yet). Each point twice, on fresh scratch data:
    # the VM alone (its directory broker sees its input close and removes what
    # it owns), then the VM and every process below it, broker first (systemd's
    # final SIGKILL to the unit's cgroup under KillMode=mixed). Records what is
    # left in the backups folder and what the next start answers.
    for point <- [:after_snapshot, :after_database_link] do
      @tag point: point
      test "Q-13.3: a SIGKILL at #{point} of the verified backup, the VM alone and the VM with everything below it",
           c do
        alone = sigkill_round(c, c.point, :vm)
        # The broker outlived the VM, cleaned up and ended: nothing is left,
        # the lease came back and the next start backs up and migrates.
        assert alone.lingering == []
        assert alone.left == []
        assert alone.answer == "ok"
        assert alone.migrated?

        all = sigkill_round(c, c.point, :vm_and_below)
        assert all.lingering == []
        # Nothing of the canonical database changed while nothing migrated.
        assert all.canonical_unchanged?
        hidden = Enum.filter(all.left, &String.starts_with?(&1, "."))
        assert hidden != []

        case c.point do
          :after_snapshot ->
            # Only hidden staging names (the copy, the source pins): the next
            # start ignores them, makes its own backup and migrates; they stay
            # (no sweep) and cost disk only.
            assert hidden == all.left
            assert all.answer == "ok"
            assert all.migrated?
            assert Enum.all?(hidden, &(&1 in all.after_start))

          :after_database_link ->
            # A database-only final path: the next start that needs the
            # migration is refused (backup_failed), the canonical database
            # unchanged, until that one file is moved away by hand.
            final = Enum.reject(all.left, &String.starts_with?(&1, "."))
            assert [database_only] = final
            assert String.ends_with?(database_only, ".sqlite3")
            refute (Path.basename(database_only, ".sqlite3") <> ".manifest.json") in all.left
            assert all.answer == "error backup_failed"
            refute all.migrated?
            assert all.after_start == all.left

            File.rm!(Path.join(all.backups, database_only))
            assert %{answer: "ok", migrations: n} = start_again(all.s)
            assert n > all.migrations_before
        end
      end
    end

    # One Q-13.3 round on fresh scratch data: a child VM opens the storage
    # with a backup hook that parks at `point` and prints the broker's OS pid;
    # the test SIGKILLs the VM alone (`:vm`) or every process below it first
    # and then the VM (`:vm_and_below`); waits (bounded) until everything
    # below it has gone; lists the backups folder; starts again.
    defp sigkill_round(c, point, mode) do
      s = scratch(c, {:prefix, 20_261_015_000_003})
      backups = Path.join(s.root, "backups")
      canonical = File.read!(s.database)
      migrations_before = migration_count(s.database)

      port =
        start_child(s, """
        point = #{inspect(point)}

        hook = fn
          ^point, context ->
            IO.puts("parked broker " <> Integer.to_string(context.anchor.helper.os_pid))
            receive(do: (:ncode_test_never -> :ok))

          _point, _context ->
            :ok
        end

        _ =
          PersistedSession.with_foundation(
            [boot_config: Keyword.put(boot.(none), :backup_options, test_hook: hook)],
            fn -> :never end
          )

        IO.puts("never parked")
        System.halt(1)
        """)

      seen = child_output(port, ~r/parked broker \d+\n/)
      [_, broker] = Regex.run(~r/parked broker (\d+)\n/, seen)
      below = descendants(port.os_pid)
      assert String.to_integer(broker) in below

      case mode do
        :vm -> kill!([port.os_pid])
        :vm_and_below -> kill!(below ++ [port.os_pid])
      end

      # 128 + SIGKILL
      assert {137, _} = child_exit(port)
      lingering = await_gone(below, System.monotonic_time(:millisecond) + 15_000)
      left = Enum.sort(File.ls!(backups))
      canonical_unchanged? = File.read!(s.database) == canonical
      again = start_again(s)

      %{
        s: s,
        backups: backups,
        lingering: lingering,
        left: left,
        canonical_unchanged?: canonical_unchanged?,
        answer: again.answer,
        migrations_before: migrations_before,
        migrated?: is_integer(again.migrations) and again.migrations > migrations_before,
        after_start: Enum.sort(File.ls!(backups))
      }
    end

    # A plain start of the storage (the lease, the verified backup, the
    # migrations); `answer` is "ok" or "error <startup code>".
    defp start_again(s) do
      port =
        start_child(s, """
        answer =
          PersistedSession.with_foundation([boot_config: boot.(none)], fn ->
            [[n]] = SwarmCode.Domain.Repo.query!("SELECT count(*) FROM schema_migrations").rows
            n
          end)

        case answer do
          {:ok, n} -> IO.puts("answer ok migrations " <> Integer.to_string(n))
          {:error, failure} -> IO.puts("answer error " <> inspect(Map.get(failure, :code)))
        end

        System.halt(0)
        """)

      assert {0, output} = child_exit(port)

      case Regex.run(~r/answer (ok migrations (\d+)|error :?(\w+))\n/, output) do
        [_, _, n] -> %{answer: "ok", migrations: String.to_integer(n)}
        [_, _, "", code] -> %{answer: "error " <> code, migrations: nil}
        nil -> flunk("no answer from the start: #{String.slice(output, -2_000, 2_000)}")
      end
    end

    defp migration_count(database) do
      {:ok, conn} = Exqlite.Sqlite3.open(database, mode: :readonly)

      try do
        {:ok, statement} = Exqlite.Sqlite3.prepare(conn, "SELECT count(*) FROM schema_migrations")
        {:row, [n]} = Exqlite.Sqlite3.step(conn, statement)
        :ok = Exqlite.Sqlite3.release(conn, statement)
        n
      after
        :ok = Exqlite.Sqlite3.close(conn)
      end
    end

    # The OS processes below `os_pid` (its ports' programs: the directory
    # broker, erl_child_setup, …), from one `ps` listing.
    defp descendants(os_pid) do
      {out, 0} = System.cmd("/bin/ps", ["-axo", "pid=,ppid="])

      edges =
        for line <- String.split(out, "\n", trim: true),
            [pid, ppid] <- [String.split(line)],
            do: {String.to_integer(pid), String.to_integer(ppid)}

      below(edges, [os_pid], [])
    end

    defp below(_edges, [], found), do: Enum.reverse(found)

    defp below(edges, [parent | rest], found) do
      children = for {pid, ^parent} <- edges, pid not in found, do: pid
      below(edges, rest ++ children, Enum.reverse(children) ++ found)
    end

    defp kill!(pids) do
      args = ["-KILL" | Enum.map(pids, &Integer.to_string/1)]
      {_, _} = System.cmd("/bin/kill", args, stderr_to_stdout: true)
      :ok
    end

    # The pids of `pids` still alive at `deadline` (ms, monotonic); [] once
    # all have gone. Bounded; a lingering one is killed afterwards, as it is
    # this test's own.
    defp await_gone([], _deadline), do: []

    defp await_gone(pids, deadline) do
      alive =
        Enum.filter(pids, fn pid ->
          match?(
            {_, 0},
            System.cmd("/bin/kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true)
          )
        end)

      left = deadline - System.monotonic_time(:millisecond)

      cond do
        alive == [] ->
          []

        left <= 0 ->
          kill!(alive)
          alive

        true ->
          receive(do: (:ncode_test_never -> :ok), after: (min(50, left) -> :ok))
          await_gone(alive, deadline)
      end
    end

    # B45: a TERM while the storage opens, then a refusal whose cleanup
    # stalls at its entry: the hold has ended, so the deadline (1,000 ms
    # here) halts with 143.
    test "a held startup refusal with a stalled cleanup ends at the deadline", c do
      s = scratch(c)

      port =
        start_child(s, """
        gate = #{inspect(s.gate)}

        gated = fn ->
          IO.puts("opening")
          wait = fn wait ->
            if File.exists?(gate), do: :ok, else: receive(after: (20 -> wait.(wait)))
          end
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
              receive do: (:ncode_test_never -> :ok)
            end
          )

        System.halt(code)
        """)

      child_output(port, "opening")
      term!(port)
      File.write!(s.gate, "")
      assert {143, output} = child_exit(port)
      assert output =~ "cleanup"
    end

    # T8-F2: a recovery that does not end within its bound (100 ms here) is
    # a refusal: exit 1 with its words, no stack, no manifest or socket, and
    # its worker is dead when the serve returns (seen by a monitor inside
    # the child, which the worker tells its pid first).
    test "a recovery past its bound refuses the serve and kills its worker", c do
      s = scratch(c)
      manifest = Path.join(Path.dirname(s.socket), "daemon.json")

      port =
        start_child(s, """
        main = self()

        watcher =
          spawn_link(fn ->
            receive do
              {:worker, pid} ->
                ref = Process.monitor(pid)
                receive do: ({:DOWN, ^ref, :process, _, _} -> send(main, :worker_down))
            end
          end)

        code =
          Serve.foreground(
            boot: boot.(none),
            socket_path: #{inspect(s.socket)},
            stack: [env: %{}],
            recovery_timeout_ms: 100,
            boot_run: fn ->
              send(watcher, {:worker, self()})
              receive do: (:ncode_test_never -> :ok)
            end,
            on_stack: fn _stack -> IO.puts("stack started") end
          )

        receive do
          :worker_down -> IO.puts("worker down")
        after
          2_000 -> IO.puts("worker alive")
        end

        System.halt(code)
        """)

      assert {1, output} = child_exit(port)
      assert output =~ "serve could not finish recovering its data in time."
      assert output =~ "Run ncode serve again; if this repeats, check serve.log."
      assert output =~ "worker down"
      refute output =~ "stack started"
      refute File.exists?(manifest)
      refute File.exists?(s.socket)
    end

    test "a refusal without a signal or a stall keeps its own status", c do
      s = scratch(c)

      port =
        start_child(s, """
        System.halt(Serve.foreground(boot: boot.(active), socket_path: #{inspect(s.socket)}, stack: [env: %{}]))
        """)

      assert {3, output} = child_exit(port)
      assert output =~ "The ncode app is open"
      # GB1b-B22: the refusal is also in serve.log, the file the serve's
      # startup diagnostic reads (the child's HOME is the scratch root).
      serve_log = Path.join(Serve.state_dir(s.root), "serve.log")
      assert File.read!(serve_log) =~ "ncode serve could not start: The ncode app is open"
    end

    # pass 89a updates lane round 3: `ServeControl` against the child's
    # scratch storage, with the real manifest reader, probe, kill -0, ps and
    # id; no systemd (macOS words), and a signal that is only recorded.
    defp control(s) do
      test = self()

      [
        platform: :macos,
        home: s.root,
        state_dir: Serve.state_dir(s.root),
        owner_record: Path.join(s.root, "instance_owner.json"),
        find: fn _ -> nil end,
        paths: fn ->
          {:ok, %{socket: s.socket, manifest: Path.join(Path.dirname(s.socket), "daemon.json")}}
        end,
        signal: fn pid ->
          send(test, {:signal, pid})
          {"", 0}
        end,
        say: &send(test, {:say, &1}),
        warn: &send(test, {:warn, &1})
      ]
    end

    # stdout and stderr (a failure is said there, T14-F10/A5) in the order
    # they were said.
    defp said do
      receive do
        {:say, line} -> [line | said()]
        {:warn, line} -> [line | said()]
      after
        0 -> []
      end
    end

    defp go!(s, name), do: File.write!(Path.join(s.root, "go-" <> name), "")

    # B1 (the lease held without its owner record) and B5 (a stale manifest
    # is the serve's own start's to remove, under the lease): the serve is
    # held right after it took the lease and before its owner record is
    # published, and again after the record was removed and before the lease
    # is let go. At both moments only the serve's storage record says it is
    # there: update refuses, stop refuses and signals nothing. Its start
    # removes the stale manifest; once it has closed, update clears.
    test "B1/B5: a serve between taking the lease and publishing its record, and between removing it and letting go, is never 'not running'",
         c do
      s = scratch(c)
      ctl = control(s)
      manifest = Path.join(Path.dirname(s.socket), "daemon.json")
      record = Path.join(s.root, "instance_owner.json")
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

      assert {:refuse, %{status: 3, message: "ncode serve is not running, but it left " <> _}} =
               ServeControl.update_preflight(ctl)

      port =
        start_child(s, """
        gate = fn name ->
          IO.puts("gate " <> name)
          go = Path.join(root, "go-" <> name)
          wait = fn wait ->
            if File.exists?(go), do: :ok, else: receive(after: (20 -> wait.(wait)))
          end
          wait.(wait)
        end

        lease_options = [
          owner_atomic_replace_opts: [
            publish: fn temp, path, _replace ->
              gate.("publish")
              File.rename(temp, path)
            end
          ],
          cleanup_barrier: fn -> gate.("cleanup") end
        ]

        code =
          Serve.foreground(
            boot: Keyword.put(boot.(none), :lease_options, lease_options),
            socket_path: #{inspect(s.socket)},
            stack: [env: %{}],
            on_stack: fn _stack -> IO.puts("serving") end
          )

        System.halt(code)
        """)

      starting_or_stopping = fn ->
        assert {:ok, [{pid, _written, _path}]} = ServeLifecycle.markers(Serve.state_dir(s.root))

        assert ServeControl.update_preflight(ctl) ==
                 {:refuse,
                  %{
                    status: 3,
                    message: "ncode serve (pid #{pid}) is starting or stopping.",
                    action: "Run ncode serve stop, then ncode update."
                  }}

        assert ServeControl.stop(ctl) == 1

        assert hd(said()) ==
                 "ncode: ncode serve (pid #{pid}) is starting or stopping, and ncode could not confirm that process is it."

        refute_received {:signal, _}

        # round 10 (A4/D27/F41): a client's own start meets the held lease
        # with no owner record; its words (from its real storage open, in a
        # VM of its own) are a serve's starting or stopping: wait, then
        # status. No process is looked up (process 1 included), and nothing
        # says Ctrl-C, which would end a foreground serve at once.
        client =
          start_child(s, """
          Application.put_env(:swarm_code_cli, :lease_command, fn pid ->
            IO.puts("lookup " <> Integer.to_string(pid))
            {"", 1}
          end)

          case PersistedSession.with_foundation([boot_config: boot.(none)], fn -> :opened end) do
            {:error, failure} ->
              IO.puts("code " <> inspect(Map.get(failure, :code)))
              IO.puts("message " <> failure.message)
              IO.puts("action " <> failure.action)

            other ->
              IO.puts("unexpected " <> inspect(other))
          end

          System.halt(0)
          """)

        assert {0, words} = child_exit(client)
        assert words =~ "code :data_lease_held\n"

        assert words =~
                 "message ncode serve is using your conversations; it is starting or stopping.\n"

        assert words =~
                 "action Wait a moment, then run ncode again; if it stays, run ncode serve status.\n"

        refute words =~ "lookup"
        refute words =~ "Ctrl-C"
        refute words =~ "unexpected"
        pid
      end

      # the lease is held, its owner record not yet published
      child_output(port, "gate publish")
      refute File.exists?(record)
      pid = starting_or_stopping.()
      # nothing touched the stale manifest
      assert Jason.decode!(File.read!(manifest))["started_at"] == "2026-01-01T00:00:00Z"

      go!(s, "publish")
      child_output(port, "serving")
      # its start removed the stale manifest and wrote its own
      assert {:refuse, %{status: 3, message: "ncode serve is running (pid " <> _}} =
               ServeControl.update_preflight(ctl)

      refute Jason.decode!(File.read!(manifest))["started_at"] == "2026-01-01T00:00:00Z"

      # the record removed, the lease not yet let go
      term!(port)
      child_output(port, "gate cleanup")
      refute File.exists?(record)
      refute File.exists?(manifest)
      assert starting_or_stopping.() == pid

      go!(s, "cleanup")
      assert {143, _output} = child_exit(port)
      assert ServeLifecycle.markers(Serve.state_dir(s.root)) == {:ok, []}
      assert ServeControl.update_preflight(ctl) == :clear
    end

    # pass 89a updates lane round 11 (C14/D26): a real serve start holding a
    # free scratch lease meets another protocol's manifest, first beside a
    # socket something answers on, then alone. The lease excludes a holder of
    # the same data, not them: the start is refused with exit 3 and the
    # guarded way out, and the manifest and the listener are left as they
    # were. `ncode serve status` names the manifest alone with that way out,
    # and following it (removing the file by hand) lets the next start go on.
    @tag :r11
    test "round 11: a real start under a free lease never removes another protocol's manifest or a live socket",
         c do
      s = scratch(c)
      ctl = control(s)
      manifest = Path.join(Path.dirname(s.socket), "daemon.json")
      body = SwarmCode.Protocol.ServiceHandshake.hello()["body_version"]
      foreign = Jason.encode!(%{"body_version" => body + 1, "version" => "9.0.0", "pid" => 5151})
      File.write!(manifest, foreign)
      File.chmod!(manifest, 0o600)

      start = fn ->
        start_child(s, """
        code =
          Serve.foreground(
            boot: boot.(none),
            socket_path: #{inspect(s.socket)},
            stack: [env: %{}],
            on_stack: fn _stack -> IO.puts("serving") end
          )

        System.halt(code)
        """)
      end

      words =
        "ncode: #{manifest} names an ncode serve of another protocol, which this ncode never removes.\n" <>
          "  Stop that serve with the ncode that started it; if none runs, and ps -A -o pid=,command= lists no ncode serve, remove #{manifest}, then start ncode serve again.\n"

      {:ok, listener} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, s.socket}}])
      assert {3, output} = child_exit(start.())
      assert output =~ words
      refute output =~ "serving"
      assert File.read!(manifest) == foreign
      assert {:ok, probe} = :gen_tcp.connect({:local, s.socket}, 0, [:binary], 1_000)
      :gen_tcp.close(probe)
      :gen_tcp.close(listener)
      File.rm!(s.socket)

      assert {3, output} = child_exit(start.())
      assert output =~ words
      assert File.read!(manifest) == foreign

      assert ServeControl.status(ctl) == 1

      assert Enum.take(said(), 2) == [
               "ncode serve: unknown (#{manifest} names ncode serve version 9.0.0, and nothing answers on its socket)",
               "  Stop that serve with the ncode that started it; if none runs, and ps -A -o pid=,command= lists no ncode serve, remove #{manifest} (ncode serve never removes another version's), then try again."
             ]

      assert {:refuse, %{status: 3}} = ServeControl.update_preflight(ctl)
      assert File.read!(manifest) == foreign
      refute_received {:signal, _}

      # the way out, by hand: the next start goes on and serves
      File.rm!(manifest)
      port = start.()
      child_output(port, "serving")
      term!(port)
      assert {143, _output} = child_exit(port)
      assert ServeControl.update_preflight(ctl) == :clear
    end

    # B6: an owner record nobody can read sends status and stop to ncode
    # doctor; doctor's storage open (ConfigCommand's `foundation`) replaces
    # it while it holds the lease and removes its own when it closes; then
    # update clears.
    test "B6: an owner record nobody can read: the guidance is ncode doctor, which clears it",
         c do
      s = scratch(c)
      ctl = control(s)
      record = Path.join(s.root, "instance_owner.json")
      File.write!(record, "not json")
      File.chmod!(record, 0o600)

      assert ServeControl.status(ctl) == 1
      [status, action | _] = said()
      assert status =~ "ncode serve: unknown (ncode could not read #{record}"
      assert action =~ "Run ncode doctor"
      assert ServeControl.stop(ctl) == 1
      assert said() |> Enum.join("\n") =~ "Run ncode doctor"

      assert {:refuse, %{status: 3}} = ServeControl.update_preflight(ctl)

      port =
        start_child(s, """
        code =
          SwarmCodeCLI.Release.ConfigCommand.run(["doctor"],
            foundation: &PersistedSession.with_foundation([boot_config: boot.(none)], &1),
            cli_path: Path.join(root, "cli.json"),
            cwd: root
          )

        IO.puts("doctor ended " <> Integer.to_string(code))
        System.halt(0)
        """)

      assert {0, output} = child_exit(port)
      assert output =~ "doctor ended"
      refute output =~ "a session is open"
      refute File.exists?(record)
      assert ServeControl.update_preflight(ctl) == :clear
      refute_received {:signal, _}
    end
  end
end
