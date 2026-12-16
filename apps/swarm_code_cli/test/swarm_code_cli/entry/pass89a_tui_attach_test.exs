defmodule SwarmCodeCLI.Release.Pass89aTuiAttachTest do
  @moduledoc """
  pass 89a: the full screen attached to the `ncode serve` running on this
  machine: opening the session (the lobby closed on every path), a signal
  during the open, the conversation the closing words name, and the words
  themselves.
  """
  use ExUnit.Case, async: false
  # The runtime logs the closes these tests cause on purpose.
  @moduletag :capture_log
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias SwarmCodeCLI.Release.{Attach, PersistedSession, ServeClient, Signals, Words}
  alias SwarmCodeCLI.Test.{Cli020Runtime, FakeServe}
  alias SwarmCodeCLI.UI.SessionRuntime
  alias SwarmCodeCLI.UI.DataSource.Fake.Script

  @id "7d01acff-1111-4111-8111-111111111111"

  defp probe(serve),
    do: %{
      socket: serve.socket,
      nonce: serve.nonce,
      source_epoch: serve.source_epoch,
      version: "1.0.0",
      pid: 4242,
      body_version: 1,
      started_at: "2026-12-11T10:00:00Z"
    }

  @opened %{
    "status" => "opened",
    "nonce" => Base.url_encode64(:binary.copy(<<9>>, 32), padding: false),
    "source_epoch" => "7d01acff-7777-4777-8777-777777777777",
    "project_id" => "7d01acff-8888-4888-8888-888888888888",
    "project_root" => "/p",
    "conversation_id" => @id,
    "trusted" => true,
    "approval_mode" => "auto",
    "notice" => nil,
    "setup" => nil,
    "open_settings" => nil,
    "settings_mode" => "light"
  }

  @busy %{"status" => "refused", "reason" => "conversation_busy", "detail" => %{"why" => "open"}}

  defp reply(value),
    do: {:ok, %{"op" => "result", "response_kind" => "session", "value" => value}}

  defp opened_serve(opts \\ []), do: FakeServe.start(fn _ -> reply(@opened) end, opts)

  defp close_output(outcome, root, id, log \\ nil) do
    close =
      if log,
        do: fn -> PersistedSession.attached_close(outcome, root, id, log) end,
        else: fn -> PersistedSession.attached_close(outcome, root, id) end

    {{status, out}, err} = with_io(:stderr, fn -> with_io(close) end)
    {status, out, err}
  end

  # An isolated log that is deliberately not empty, so report/1 would add
  # its Details line if it ran.
  defp nonempty_log do
    name = "p89a-log-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    dir = Path.join(System.tmp_dir!(), name)
    # mkdir!/1 fails on an existing folder, so the cleanup only ever removes ours.
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    log = Path.join(dir, "cli.log")
    File.write!(log, "an earlier line\n")
    log
  end

  # Polls the runtime's screen state until `ready?` holds (200 tries, 10 ms apart).
  defp await_screen(runtime, ready?, what, n \\ 200)

  defp await_screen(runtime, _ready?, what, 0) do
    ui = SessionRuntime.snapshot(runtime)

    flunk(
      "#{what} never happened: destination #{inspect(ui.destination)}, runs #{inspect(Map.keys(ui.read_model.runs))}"
    )
  end

  defp await_screen(runtime, ready?, what, n) do
    if ready?.(SessionRuntime.snapshot(runtime)) do
      :ok
    else
      receive do
      after
        10 -> await_screen(runtime, ready?, what, n - 1)
      end
    end
  end

  # Opens A attached, runs `steer` on the live runtime, then quits with /quit
  # and returns what the launcher's helper names.
  defp a_then(steer) do
    fn opened ->
      runtime = Cli020Runtime.start(init: [attached?: true], instruction_sink: self())
      steer.(runtime)
      monitor = Process.monitor(runtime)
      :ok = SessionRuntime.action(runtime, {:slash_local, :quit})
      Cli020Runtime.close_like_a_terminal(runtime)
      assert_receive {:DOWN, ^monitor, :process, ^runtime, :normal}, 5_000
      {:ok, PersistedSession.current_conversation(runtime, opened.conversation_id)}
    end
  end

  defp a_serve,
    do: FakeServe.start(fn _ -> reply(Map.put(@opened, "conversation_id", Script.id(:a))) end)

  defp b_workspace?(ui, b),
    do:
      SwarmCodeCLI.UI.Home.current_conversation_id(ui) == b and
        match?(%{conversation_id: ^b}, ui.read_model.snapshots[:workspace])

  ## The closing words

  test "the attached exit text erases the start line and says how to come back" do
    text = PersistedSession.attached_summary_text("/nonexistent/project", @id)
    assert String.starts_with?(text, "\r\e[2K")
    assert text =~ "Left ncode serve; its runs keep going there."
    assert text =~ "Resume: ncode /nonexistent/project --resume #{@id}"
    refute text =~ "Spent"
  end

  test "attached_close says where the runs are and how to come back" do
    {0, out, err} = close_output(:ok, "/p", @id)
    assert out =~ "Left ncode serve; its runs keep going there."
    assert out =~ "Resume: ncode /p --resume #{@id}"
    assert err == ""

    for {signal, code, name} <- [{:sigterm, 143, "SIGTERM"}, {:sighup, 129, "SIGHUP"}] do
      {^code, out, err} = close_output({:signal, signal}, "/p", @id)
      assert out =~ "Left ncode serve; its runs keep going there."
      assert out =~ "Resume: ncode /p --resume #{@id}"
      assert err == "ncode: closed by #{name}; ncode serve keeps its runs going.\n"
    end

    log = nonempty_log()

    {1, out, err} =
      close_output({:failed, PersistedSession.serve_closed_failure()}, "/p", @id, log)

    assert out == ""

    assert err ==
             "ncode: The connection to ncode serve closed.\nncode: reconnect with ncode /p --resume #{@id}\n"

    refute err =~ log

    assert PersistedSession.serve_closed_failure().message ==
             "The connection to ncode serve closed."

    refute err =~ "daemon"
    refute out <> err =~ "keep going"
    refute out <> err =~ "keeps its runs going"

    log = nonempty_log()

    failure =
      Words.failure(3, "the screen failed.", "Run ncode again; your conversation is saved.")

    {3, out, err} = close_output({:failed, failure}, "/p", @id, log)
    assert out == ""
    assert err =~ "ncode: the screen failed."
    assert err =~ "  Details: " <> log
    assert err =~ "ncode: reconnect with ncode /p --resume #{@id}"
    refute err =~ "Run ncode again"
    refute out <> err =~ "keep going"
    refute out <> err =~ "keeps its runs going"
  end

  ## Opening the session

  test "attach_session sends the add-dir folders and the effort, and closes the lobby" do
    test = self()

    serve =
      FakeServe.start(
        fn request ->
          send(test, {:params, request.params})
          reply(@opened)
        end,
        events: self()
      )

    env = %{"SWARM_ADD_DIRS" => "/p89a/one\n/p89a/two", "NCODE_EFFORT" => "high"}
    assert {:ok, opened} = PersistedSession.attach_session(probe(serve), "/p", :latest, env)
    assert opened.settings_mode == "light"
    assert_receive {:params, params}
    assert params["interactive"] == true
    assert params["effort"] == "high"
    assert params["extra_read_roots"] == ["/p89a/one", "/p89a/two"]
    assert params["skip_held"] == false
    assert_receive {:fake_serve, :closed}, 1_000

    # GB4 (B07): Home, the picker and settings ask for a conversation nobody holds.
    assert {:ok, _} =
             PersistedSession.attach_session(probe(serve), "/p", :latest, %{}, skip_held: true)

    assert_receive {:params, %{"skip_held" => true}}
  end

  # GB4 fix round 2 (F101): `ncode settings` skips a held newest conversation
  # only while no conversation is named; `NCODE_CONVERSATION=latest` (the
  # launcher's SWARM_CONVERSATION) keeps the busy refusal. The fake serve
  # answers like a serve whose newest conversation a connected client holds.
  test "a settings launch skips the held newest only without a conversation override" do
    test = self()

    serve =
      FakeServe.start(fn request ->
        send(test, {:skip_held, request.params["skip_held"]})
        if request.params["skip_held"] == true, do: reply(@opened), else: reply(@busy)
      end)

    launch = fn conversation ->
      saved =
        Map.new(
          ~w(SWARM_SETTINGS_ONLY SWARM_CONVERSATION SWARM_RESUME_PICKER),
          &{&1, System.get_env(&1)}
        )

      try do
        System.put_env("SWARM_SETTINGS_ONLY", "1")
        System.delete_env("SWARM_RESUME_PICKER")

        if conversation,
          do: System.put_env("SWARM_CONVERSATION", conversation),
          else: System.delete_env("SWARM_CONVERSATION")

        {selection, opening} = PersistedSession.tui_selection()
        # GB4-F102: only the keys this test sets; an inherited
        # SWARM_MODEL_OVERRIDE (or effort, or --add-dir) is not its subject.
        env = Map.take(System.get_env(), Map.keys(saved))
        opts = PersistedSession.attach_open_opts(selection, opening, env)

        PersistedSession.attached_run(probe(serve), "/p", selection, env, opts, fn opened ->
          {:done, opened.conversation_id}
        end)
      after
        Enum.each(saved, fn
          {key, nil} -> System.delete_env(key)
          {key, value} -> System.put_env(key, value)
        end)
      end
    end

    # No override: the newest nobody holds opens.
    assert {:ok, :done, %{conversation_id: @id}} = launch.(nil)
    assert_receive {:skip_held, true}
    # An empty override is no override.
    assert {:ok, :done, %{conversation_id: @id}} = launch.("")
    assert_receive {:skip_held, true}

    # An explicit `latest`: the held newest is refused, not skipped.
    assert {:error, failure} = launch.("latest")
    assert_receive {:skip_held, false}
    assert failure.reason == :session_unavailable
    assert failure.message == "That conversation is open in another ncode session."
  end

  test "attach_session refuses --model, maps refusals and a dead serve" do
    serve = FakeServe.start(fn _ -> :close end, events: self())

    assert PersistedSession.attach_session(probe(serve), "/p", :latest, %{
             "SWARM_MODEL_OVERRIDE" => "gpt-x"
           }) == {:error, Attach.model_refusal()}

    refute_receive {:fake_serve, :accepted}, 200

    # Positive control: without --model the same fake is dialled.
    _ = PersistedSession.attach_session(probe(serve), "/p", :latest, %{})
    assert_receive {:fake_serve, :accepted}, 1_000
    # That fake closes at the request; its event is taken here so the busy
    # fake's close below is the busy fake's own.
    assert_receive {:fake_serve, :closed}, 1_000

    busy = FakeServe.start(fn _ -> reply(@busy) end, events: self())
    assert {:error, refused} = PersistedSession.attach_session(probe(busy), "/p", :latest, %{})
    assert refused == Attach.refusal(:conversation_busy, %{why: :open}, :latest)
    assert_receive {:fake_serve, :closed}, 1_000

    gone = %{probe(serve) | socket: Path.join(Path.dirname(serve.socket), "gone.sock")}
    assert {:error, unavailable} = PersistedSession.attach_session(gone, "/p", :latest, %{})
    assert unavailable == Attach.unavailable()
  end

  test "a title the wire refuses is a usage failure and opens nothing" do
    serve = opened_serve(events: self())

    assert {:error, failure} =
             PersistedSession.attach_session(probe(serve), "/p", String.duplicate("a", 121), %{})

    assert failure == Attach.invalid_request()
    assert %{status: 2, reason: :usage} = failure
    refute failure.action =~ "serve stop"
    assert_receive {:fake_serve, :closed}, 1_000
    refute_received {:fake_serve, {:request, _}}
  end

  test "a folder over the wire's path bound is a usage failure and opens nothing" do
    serve = opened_serve(events: self())
    env = %{"SWARM_ADD_DIRS" => "/" <> String.duplicate("a", 4096)}

    assert {:error, failure} = PersistedSession.attach_session(probe(serve), "/p", :latest, env)
    assert failure == Attach.invalid_request()
    assert %{status: 2, reason: :usage} = failure
    refute failure.action =~ "serve stop"
    assert_receive {:fake_serve, :closed}, 1_000
    refute_received {:fake_serve, {:request, _}}
  end

  test "a lobby that greets with another epoch gets no session.open" do
    serve = opened_serve(events: self())
    probe = %{probe(serve) | source_epoch: "7d01acff-9999-4999-8999-999999999999"}

    assert PersistedSession.attach_session(probe, "/p", :latest, %{}) ==
             {:error, Attach.unavailable()}

    assert_receive {:fake_serve, :hello}
    assert_receive {:fake_serve, :closed}, 1_000
    refute_received {:fake_serve, {:request, _}}

    assert {:ok, again, _} = ServeClient.connect(serve.socket, serve.nonce, timeout: 1_000)
    ServeClient.close(again)
  end

  ## A signal during the open, a failure after it

  test "a signal during the open is settled before the screen starts" do
    test = self()
    sup = start_supervised!(Task.Supervisor)

    for {signal, code, name} <- [{:sigterm, 143, "SIGTERM"}, {:sighup, 129, "SIGHUP"}],
        body <- [@opened, @busy] do
      serve = FakeServe.start(fn _ -> {:wait_for, test, reply(body)} end)

      task =
        Task.Supervisor.async(sup, fn ->
          PersistedSession.attached_run(probe(serve), "/p", :new, %{}, fn _ ->
            send(test, :screen_started)
            {:ok, @id}
          end)
        end)

      assert_receive {:fake_serve_waiting, fake, ref}, 5_000
      :ok = Signals.notify(task.pid, signal)
      send(fake, {:fake_serve_release, ref})
      result = Task.await(task, 10_000)
      refute_received :screen_started

      if body == @opened do
        assert result ==
                 {:ok, {:signal, signal}, %{attached: true, root: "/p", conversation_id: @id}}

        {^code, out, err} = close_output({:signal, signal}, "/p", @id)
        assert out =~ "Resume: ncode /p --resume #{@id}"
        assert err == "ncode: closed by #{name}; ncode serve keeps its runs going.\n"
      else
        assert result == {:signal_before_open, signal}

        {{status, out}, err} =
          with_io(:stderr, fn ->
            with_io(fn -> PersistedSession.opening_signal_close(signal) end)
          end)

        assert status == code
        assert err == "ncode: closed by #{name} while opening the session.\n"
        assert out == ""
      end
    end
  end

  test "a local start failure after the open keeps the opened conversation" do
    serve = opened_serve()
    f = Words.failure(3, "the port could not start.", "Run it again.")

    assert {:ok, {:failed, ^f}, %{attached: true, root: "/p", conversation_id: @id}} =
             PersistedSession.attached_run(probe(serve), "/p", :new, %{}, fn _ ->
               throw({PersistedSession, f})
             end)

    {3, out, err} = close_output({:failed, f}, "/p", @id)
    assert err =~ "ncode: reconnect with ncode /p --resume #{@id}"
    refute err =~ "Run it again."
    assert out == ""
    refute out <> err =~ "keep going"
    refute out <> err =~ "keeps its runs going"
  end

  test "an unexpected crash after the open logs no reason" do
    serve = opened_serve()
    canary = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    log =
      capture_log(fn ->
        assert {:ok,
                {:failed,
                 %{
                   status: 1,
                   message: "ncode stopped unexpectedly.",
                   action: "",
                   reason: :unexpected_error
                 }},
                %{conversation_id: @id}} =
                 PersistedSession.attached_run(probe(serve), "/p", :latest, %{}, fn _ ->
                   raise "boom " <> canary
                 end)
      end)

    if :binary.match(log, canary) != :nomatch, do: flunk("the crash reason reached the log")
    # The opened map (the ui's argument) carries the session nonce.
    if :binary.match(log, @opened["nonce"]) != :nomatch, do: flunk("the nonce reached the log")
    assert log =~ "stopped unexpectedly (error, RuntimeError)"
    # A stack frame, with its arguments replaced by their count.
    assert log =~ "SwarmCodeCLI.Release.PersistedSession.run_attached_ui/2"
  end

  # Gate B T10-F101: a fun whose clause misses the opened map crashes with a
  # FunctionClauseError whose top frame carries the argument list (the opened
  # map, nonce included); only arities_only/1 keeps it out of the log.
  test "a crash whose frame holds the opened map logs its arity, never the map" do
    serve = opened_serve()
    canary = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    ui = fn %{never_in_an_opened_map: ^canary} -> {:ok, @id} end

    log =
      capture_log(fn ->
        result = PersistedSession.attached_run(probe(serve), "/p", :latest, %{}, ui)

        failed? =
          match?(
            {:ok, {:failed, %{status: 1, reason: :unexpected_error}}, %{conversation_id: @id}},
            result
          )

        assert failed?
      end)

    if :binary.match(log, @opened["nonce"]) != :nomatch, do: flunk("the nonce reached the log")
    if :binary.match(log, canary) != :nomatch, do: flunk("the fun's pattern reached the log")

    if :binary.match(log, @opened["source_epoch"]) != :nomatch,
      do: flunk("an argument reached the log")

    if :binary.match(log, "conversation_id") != :nomatch, do: flunk("an argument reached the log")
    refute log =~ "no function clause matching"
    assert log =~ "stopped unexpectedly (error, FunctionClauseError)"
    # The fun's own frame, with its one argument replaced by the count.
    assert log =~ "anonymous fn/1 in SwarmCodeCLI.Release.Pass89aTuiAttachTest."
    assert log =~ "SwarmCodeCLI.Release.PersistedSession.run_attached_ui/2"
  end

  ## run_ui's transport setup and its receive loop (Gate B B10)

  test "transport_setup: attached uses the opened session's nonce and epoch, never the lobby's" do
    serve = FakeServe.start(fn _ -> :close end)
    probe = probe(serve)

    opened = %{
      nonce: Base.url_encode64(:binary.copy(<<9>>, 32), padding: false),
      source_epoch: "7d01acff-7777-4777-8777-777777777777"
    }

    setup =
      PersistedSession.transport_setup({:attached, probe.socket, opened}, fn ->
        flunk("the attached transport started an own backend")
      end)

    assert setup.attached? == true
    assert setup.init_epoch == opened.source_epoch
    same_nonce? = setup.options[:nonce] == opened.nonce
    lobby_nonce? = setup.options[:nonce] == probe.nonce
    assert same_nonce?
    refute lobby_nonce?
    assert setup.options[:source_epoch] == opened.source_epoch
    refute setup.init_epoch == probe.source_epoch
    assert setup.options[:socket_path] == probe.socket
  end

  test "transport_setup: own starts its source and is not attached" do
    test = self()
    own = PersistedSession.source_setup("/tmp/p89a-own/s", "own-nonce", "own-epoch")

    setup =
      PersistedSession.transport_setup(:own, fn ->
        send(test, :own_started)
        own
      end)

    assert_received :own_started
    assert setup.attached? == false
    assert setup.init_epoch == "own-epoch"
    assert setup.options == own.options
  end

  defp parked(id) do
    pid =
      start_supervised!(
        Supervisor.child_spec(
          {Task,
           fn ->
             receive do
               :stop -> :ok
             end
           end},
          id: id,
          restart: :temporary
        )
      )

    {pid, Process.monitor(pid)}
  end

  test "await_ui: a source loss the runtime named ends as the serve-closed failure" do
    {owner, owner_ref} = parked(:p89a_owner)
    {sup, sup_ref} = parked(:p89a_sup_loop)

    send(self(), {:session_closed, :source_unavailable})
    send(owner, :stop)

    assert PersistedSession.await_ui(owner, owner_ref, sup, sup_ref) ==
             {:failed, PersistedSession.serve_closed_failure()}

    refute_received {:session_closed, _}
  end

  # A stand-in terminal owner: it stops normally once `watcher` monitors it,
  # so run_ui's monitor sees `:normal`, never `:noproc`.
  defp owner_that_stops_once_watched(watcher) do
    if watcher in (Process.info(self(), :monitored_by) |> elem(1)) do
      :ok
    else
      receive do
      after
        5 -> owner_that_stops_once_watched(watcher)
      end
    end
  end

  test "run_ui attached: the opened session's source, an attached Init, a source loss fails" do
    test = self()
    serve = FakeServe.start(fn _ -> :close end)
    probe = probe(serve)

    opened = %{
      nonce: Base.url_encode64(:binary.copy(<<9>>, 32), padding: false),
      source_epoch: "7d01acff-7777-4777-8777-777777777777"
    }

    start_source = fn sup, options ->
      send(
        test,
        {:source_options, options[:nonce] == opened.nonce, options[:nonce] == probe.nonce,
         options[:source_epoch], options[:socket_path]}
      )

      {:ok, pid} =
        Supervisor.start_child(
          sup,
          Supervisor.child_spec(
            {Task,
             fn ->
               receive do
                 :stop -> :ok
               end
             end},
            id: :p89a_fake_source,
            restart: :temporary
          )
        )

      pid
    end

    screen = fn sup, setup, source ->
      send(test, {:screen, setup.attached?, setup.init_epoch, is_pid(source)})
      launcher = self()

      {:ok, owner} =
        Supervisor.start_child(
          sup,
          Supervisor.child_spec(
            {Task, fn -> owner_that_stops_once_watched(launcher) end},
            id: :p89a_fake_owner,
            restart: :temporary
          )
        )

      # What the runtime says when its data source goes away.
      send(launcher, {:session_closed, :source_unavailable})
      # GB3-F105: a runtime pid that has already ended (not a name), so
      # current_conversation/2 falls back to the opening id.
      {:ok, runtime} =
        Supervisor.start_child(
          sup,
          Supervisor.child_spec({Task, fn -> :ok end},
            id: :p89a_ended_runtime,
            restart: :temporary
          )
        )

      ref = Process.monitor(runtime)
      assert_receive {:DOWN, ^ref, :process, ^runtime, _}, 5_000
      {owner, runtime}
    end

    result =
      PersistedSession.run_ui(
        %{conversation: %{id: @id}},
        nil,
        nil,
        {:attached, probe.socket, opened},
        start_source: start_source,
        screen: screen,
        # GB3-F104: no probe of the user's sessions in /tmp.
        sweep: fn -> send(test, :swept) && [] end
      )

    assert result == {{:failed, PersistedSession.serve_closed_failure()}, @id}
    assert_received :swept

    assert_received {:source_options, true, false, epoch, socket}
    assert epoch == opened.source_epoch
    assert socket == probe.socket
    assert_received {:screen, true, init_epoch, true}
    assert init_epoch == opened.source_epoch
    refute_received {:session_closed, _}
  end

  test "await_ui: an owner that stops normally with no close named is :ok" do
    {owner, owner_ref} = parked(:p89a_owner_ok)
    {sup, sup_ref} = parked(:p89a_sup_ok)
    send(owner, :stop)
    assert PersistedSession.await_ui(owner, owner_ref, sup, sup_ref) == :ok
  end

  test "await_ui: a signal ends the loop; the close notices left are drained" do
    {owner, owner_ref} = parked(:p89a_owner_sig)
    {sup, sup_ref} = parked(:p89a_sup_sig)
    send(self(), {:shutdown_signal, :sigterm})

    assert PersistedSession.await_ui(owner, owner_ref, sup, sup_ref) == {:signal, :sigterm}

    # Gate B T10-OOS: what the runtime named after the signal stays unread
    # until run_ui's cleanup drains it.
    send(self(), {:session_closed, :source_unavailable})
    send(self(), {:session_closed, "a frame could not be drawn"})
    send(self(), :unrelated)
    assert PersistedSession.drain_session_closed() == :ok
    refute_received {:session_closed, _}
    assert_received :unrelated
  end

  ## The data source

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  def start_link(opts), do: {:error, {:failed, opts}}

  test "an own child start failure logs no options" do
    sup =
      start_supervised!(%{
        id: :own_sup,
        start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]},
        type: :supervisor
      })

    canary = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    log =
      capture_log(fn ->
        result = catch_throw(PersistedSession.child!(sup, __MODULE__, nonce: canary))
        failed? = match?({PersistedSession, %{status: 1}}, result)
        assert failed?
      end)

    if :binary.match(log, canary) != :nomatch, do: flunk("child start logged its options")
    # GB2-F101: the start answered an error and nothing exited, so the line
    # says `start_failed` (as `start_source!/2` does), not `exit`.
    assert log =~ "#{inspect(__MODULE__)} did not start (start_failed)"
  end

  test "an own child whose spec raises logs the exception's name, never its options" do
    sup =
      start_supervised!(%{
        id: :own_sup,
        start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]},
        type: :supervisor
      })

    canary = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    log =
      capture_log(fn ->
        # `String` has no child_spec/1, so the spec itself raises ArgumentError.
        result = catch_throw(PersistedSession.child!(sup, String, nonce: canary))
        failed? = match?({PersistedSession, %{status: 1}}, result)
        assert failed?
      end)

    if :binary.match(log, canary) != :nomatch, do: flunk("child start logged its options")
    # GB2-F101: the exception's module as Elixir writes it, not "Elixir.ArgumentError".
    assert log =~ "String did not start (ArgumentError)"
    refute log =~ "Elixir.ArgumentError"
  end

  test "a data source that does not start logs no nonce" do
    sup =
      start_supervised!(%{
        id: :p89a_sup,
        start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]},
        type: :supervisor
      })

    canary = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    log =
      capture_log(fn ->
        assert {PersistedSession, %{status: 1, message: "ncode could not start its session."}} =
                 catch_throw(
                   PersistedSession.start_source!(sup,
                     socket_path: "/tmp/p89a-none.sock",
                     nonce: canary,
                     source_epoch: "",
                     timeout: 30_000
                   )
                 )
      end)

    if :binary.match(log, canary) != :nomatch, do: flunk("the source start logged a nonce")
    assert log =~ "did not start (start_failed)"
  end

  test "the attached screen connects with the session's credentials, not the lobby's" do
    serve = FakeServe.start(fn _ -> :close end)
    probe = probe(serve)

    opened = %{
      nonce: Base.url_encode64(:binary.copy(<<9>>, 32), padding: false),
      source_epoch: "7d01acff-7777-4777-8777-777777777777"
    }

    setup = PersistedSession.attached_source(probe.socket, opened)
    assert setup.init_epoch == opened.source_epoch

    assert setup.options == [
             socket_path: probe.socket,
             nonce: opened.nonce,
             source_epoch: opened.source_epoch,
             timeout: 30_000
           ]

    refute setup.options[:nonce] == probe.nonce
    refute setup.init_epoch == probe.source_epoch
  end

  test "an attached screen starts its watches when the session bridge takes over two seconds" do
    alias SwarmCodeCLI.UI.{Capabilities, DataSource, Init, Size}

    serve =
      FakeServe.start(fn _ -> :silent end,
        capabilities: [:watch],
        hello: {:delay, 2_661},
        events: self()
      )

    setup = PersistedSession.transport_setup({:attached, serve.socket, serve}, fn -> flunk() end)
    client = start_supervised!({DataSource.Daemon, setup.options})
    size = %Size{columns: 120, rows: 40}
    caps = %Capabilities{size: size}

    init = %Init{
      size: size,
      capabilities: caps,
      source_epoch: setup.init_epoch,
      destination: {:conversation, @id},
      attached?: setup.attached?
    }

    runtime =
      start_supervised!({SessionRuntime, init: init, data_source: client, frame_ms: 60_000})

    assert {:ok, _} = SessionRuntime.register_terminal(runtime, self(), 0, caps)
    assert_receive {:fake_serve, :hello}, 2_000
    assert_receive {:fake_serve, {:request, :watch}}, 6_000
    assert SessionRuntime.status(runtime).phase == :running
  end

  ## The conversation the closing words name

  test "a gone runtime with no message gives the opening id" do
    pid =
      start_supervised!(
        Supervisor.child_spec(
          {Task,
           fn ->
             receive do
               :stop -> :ok
             end
           end},
          id: :p89a_gone_runtime,
          restart: :temporary
        )
      )

    monitor = Process.monitor(pid)
    :ok = stop_supervised!(:p89a_gone_runtime)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 2_000
    assert PersistedSession.current_conversation(pid, @id) == @id
  end

  test "A, then B's conversation, then /quit names B" do
    b = Script.id(:b)

    steer = fn runtime ->
      :ok = SessionRuntime.action(runtime, {:navigate, {:conversation, b}})
      await_screen(runtime, &b_workspace?(&1, b), "B's workspace")
    end

    result = PersistedSession.attached_run(probe(a_serve()), "/p", :latest, %{}, a_then(steer))
    assert {:ok, :ok, %{attached: true, root: "/p", conversation_id: ^b} = summary} = result
    {0, out, err} = close_output(:ok, summary.root, summary.conversation_id)
    assert out =~ "Resume: ncode /p --resume " <> b <> "\n"
    refute out =~ Script.id(:a)
    assert err == ""
  end

  test "A, then a run of B, then /quit names B" do
    b = Script.id(:b)

    steer = fn runtime ->
      :ok = SessionRuntime.action(runtime, {:navigate, {:run, Script.id(:b1)}})

      await_screen(
        runtime,
        fn ui -> SwarmCodeCLI.UI.Home.current_conversation_id(ui) == b end,
        "b1 resolving to B"
      )
    end

    result = PersistedSession.attached_run(probe(a_serve()), "/p", :latest, %{}, a_then(steer))
    assert {:ok, :ok, %{attached: true, root: "/p", conversation_id: ^b} = summary} = result
    {0, out, err} = close_output(:ok, summary.root, summary.conversation_id)
    assert out =~ "Resume: ncode /p --resume " <> b <> "\n"
    refute out =~ Script.id(:a)
    assert err == ""
  end

  test "a signal while the runtime still runs names its live conversation" do
    b = Script.id(:b)

    ui = fn opened ->
      runtime = Cli020Runtime.start(init: [attached?: true], instruction_sink: self())
      :ok = SessionRuntime.action(runtime, {:navigate, {:conversation, b}})
      await_screen(runtime, &b_workspace?(&1, b), "B's workspace")

      {{:signal, :sigterm},
       PersistedSession.current_conversation(runtime, opened.conversation_id)}
    end

    result = PersistedSession.attached_run(probe(a_serve()), "/p", :latest, %{}, ui)
    assert {:ok, {:signal, :sigterm}, %{conversation_id: ^b} = summary} = result
    {143, out, err} = close_output({:signal, :sigterm}, summary.root, summary.conversation_id)
    assert out =~ "Resume: ncode /p --resume " <> b <> "\n"
    refute out =~ Script.id(:a)
    assert err == "ncode: closed by SIGTERM; ncode serve keeps its runs going.\n"
    # The runtime still runs; stopped here, inside the test's captured log.
    # Its last words name B to the launcher, which run_ui's after takes on the
    # signal path (T10-F7).
    stop_supervised!(SessionRuntime)
    {:messages, mailbox} = Process.info(self(), :messages)
    assert Enum.any?(mailbox, &match?({:session_conversation, _, ^b}, &1))
    :ok = PersistedSession.drain_session_conversation()
    refute_received {:session_conversation, _, _}
  end
end
