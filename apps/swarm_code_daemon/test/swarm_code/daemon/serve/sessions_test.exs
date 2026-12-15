defmodule SwarmCode.Daemon.Serve.SessionsTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias SwarmCode.Daemon.Serve.Sessions
  alias SwarmCode.Daemon.Service
  alias SwarmCode.Daemon.Service.RequestRouter
  alias SwarmCode.Protocol.{Envelope, Frame, Message, Scope, ServiceHandshake, ServiceRequest}
  alias SwarmCode.Test.SocketKeeper

  # A backend whose stop waits for the test's `:go` (fix round 1, F8).
  defmodule SlowBackend do
    use GenServer

    def start_link(test), do: GenServer.start_link(__MODULE__, test)

    @impl true
    def init(test) do
      Process.flag(:trap_exit, true)
      {:ok, test}
    end

    @impl true
    def terminate(_reason, test) do
      send(test, {:terminating, self()})

      receive do
        :go -> :ok
      end
    end
  end

  # A slow backend that says which conversation it holds (fix round 4, F114).
  def start_slow_holder(holders, test, conversation) do
    {:ok, pid} = SlowBackend.start_link(test)
    Agent.update(holders, &Map.put(&1, conversation, pid))
    {:ok, pid}
  end

  # A backend that says which conversation it holds (fix round 1, F5 and C1).
  def start_holder(holders, conversation),
    do:
      Agent.start_link(fn ->
        me = self()
        Agent.update(holders, &Map.put(&1, conversation, me))
        :backend
      end)

  @lobby String.duplicate("L", 43)
  @global %Scope{kind: :global, id: nil, generation: 0}
  @canary "sk-canary-89a-0123456789"
  @params %{
    "project_root" => "/p",
    "conversation" => "latest",
    "approval_mode" => nil,
    "extra_read_roots" => [],
    "interactive" => false,
    "effort" => nil
  }

  test "ambiguous id prefix keeps all rows and bounds titles only on the wire" do
    alias SwarmCode.Domain.Conversations.Conversation
    alias SwarmCode.Domain.Repo
    world = SwarmCode.Test.C020Backend.setup_world("titles-#{Ecto.UUID.generate()}")
    {:ok, opened} = SwarmCode.Daemon.Service.SessionSelection.open(world.root)
    long = "a\tb\n\u0085" <> String.duplicate("界", 125)
    huge = "e" <> String.duplicate("\u0301", 2_048)

    rows =
      for {title, n} <- Enum.with_index([long, "x" <> huge, huge, <<"bad", 255, 10>>], 1) do
        id = "abcdef00-0000-4000-8000-00000000000#{n}"
        Repo.insert!(%Conversation{id: id, project_id: opened.project.id, title: title})
      end

    params = %{
      @params
      | "project_root" => world.root,
        "conversation" => "abcdef00-0000-4000-8000-00000000000"
    }

    assert {:error, :conversation_ambiguous, %{"count" => 4, "matches" => matches}} =
             Sessions.open_session(params, %{})

    assert length(matches) == 4
    assert Jason.decode!(Jason.encode!(matches)) == matches
    titles = Map.new(matches, &{&1["id"], &1["title"]})

    assert Enum.map(rows, &titles[&1.id]) == [
             "a b  " <> String.duplicate("界", 115),
             "x",
             "(untitled)",
             "bad� "
           ]

    for row <- rows, do: assert(Repo.get!(Conversation, row.id).title == row.title)
  end

  defp session_map do
    %{
      project: %{
        id: Ecto.UUID.generate(),
        root_path: "/p",
        approval_mode: "read_only",
        trusted_at: nil
      },
      conversation: %{id: Ecto.UUID.generate()}
    }
  end

  # Any process stands in for PersistedBackend here.
  defp fake_spec(_session, _params, _epoch, _words),
    do: %{id: make_ref(), start: {Agent, :start_link, [fn -> :backend end]}, restart: :temporary}

  defp start(extra \\ []) do
    tasks = start_supervised!({Task.Supervisor, []}, id: :tasks)
    backends = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :backends)
    test = self()

    # Gate C round 3: the stand-in backends have no stop fence to ask.
    sessions =
      start_supervised!(
        {Sessions,
         Keyword.merge(
           [
             tasks: tasks,
             backends: backends,
             nonce: @lobby,
             source_epoch: Ecto.UUID.generate(),
             opener: fn _params, _env -> {:ok, session_map()} end,
             backend_spec: &fake_spec/4,
             discard: fn session -> send(test, {:discarded, session}) end,
             env: %{},
             retirable?: fn _backend -> true end,
             handoff?: fn _backend, _conversation -> true end,
             reuse?: fn _backend, _conversation, _params -> false end,
             stop_fence: fn _backend, _kind -> :ok end
           ],
           extra
         )}
      )

    {sessions, backends}
  end

  defp request(params, timeout_ms),
    do: %ServiceRequest{operation: :session_open, params: params, timeout_ms: timeout_ms}

  defp open(sessions, params \\ @params) do
    case GenServer.call(
           sessions,
           {:service_request, Ecto.UUID.generate(), @global, request(params, 5_000)}
         ) do
      {:ok, %{"op" => "result", "response_kind" => "session", "value" => value}} -> value
      _ -> flunk("expected a session result")
    end
  end

  # Neither assertion failures nor mailbox dumps should include the binding's nonce.
  defp admit(sessions, nonce) do
    case Sessions.admit(sessions, nonce) do
      {:ok, binding} when is_map(binding) ->
        {:ok, Map.take(binding, [:backend, :source_epoch, :capabilities])}

      :error ->
        :error

      _ ->
        :unexpected
    end
  end

  # An open from a supervised caller (the connection's worker in real life),
  # through the real request path: the call's own timeout is the request's
  # `timeout_ms`, as `RequestRouter.call/5` gives it (fix round 4, F6).
  defp open_async(callers, sessions, params, timeout_ms \\ 5_000) do
    Task.Supervisor.async_nolink(callers, fn ->
      RequestRouter.call(
        sessions,
        self(),
        Ecto.UUID.generate(),
        @global,
        request(params, timeout_ms)
      )
    end)
  end

  defp backends_of(sessions), do: Map.keys(:sys.get_state(sessions).sessions)

  defp eventually(fun, n \\ 200) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> receive(after: (20 -> eventually(fun, n - 1)))
    end
  end

  # pass 89a admission lane (A2): an answered open reserves its session for
  # its own client until that client's first hello. A test that models a
  # client that came and left runs one: admitted (by a process of its own),
  # gone, and the table has seen it go. Answers the backend.
  defp visit(sessions, value) do
    test = self()
    ref = make_ref()

    start_supervised!(
      {Task, fn -> send(test, {:visited, ref, admit(sessions, value["nonce"])}) end},
      id: {:visit, ref}
    )

    backend =
      receive do
        {:visited, ^ref, {:ok, %{backend: backend}}} -> backend
        {:visited, ^ref, _other} -> flunk("the visiting client was not admitted")
      after
        2_000 -> flunk("the visiting client did not answer")
      end

    assert eventually(fn -> match?(%{clients: 0}, :sys.get_state(sessions).sessions[backend]) end)
    backend
  end

  # An opener that says it started and waits for the test's go.
  defp gated_opener(test) do
    fn params, _env ->
      send(test, {:opening, params["conversation"], self()})

      receive do
        :go -> {:ok, session_map()}
      end
    end
  end

  test "session.open answers a fresh nonce and epoch, and admit binds them" do
    {sessions, _} = start()
    value = open(sessions)
    assert value["status"] == "opened", "expected session.open to succeed"
    has_mode? = Map.has_key?(value, "settings_mode")
    assert has_mode?, "missing settings mode"
    nonce_size? = is_binary(value["nonce"]) and byte_size(value["nonce"]) == 43
    assert nonce_size?, "unexpected session nonce size"
    assert {:ok, _} = Ecto.UUID.cast(value["source_epoch"])
    assert {:ok, binding} = admit(sessions, value["nonce"])
    assert binding.source_epoch == value["source_epoch"]
    assert binding.capabilities == Service.default_capabilities()
    assert binding.backend != sessions

    assert {:ok, %{backend: ^sessions, capabilities: [:session]}} =
             admit(sessions, @lobby)

    assert admit(sessions, String.duplicate("X", 43)) == :error
    other = open(sessions)
    same_nonce? = other["nonce"] == value["nonce"]
    refute same_nonce?, "a second open answered the same nonce"
    refute other["source_epoch"] == value["source_epoch"]
  end

  test "a refusal starts no backend" do
    detail = %{"count" => 2, "matches" => []}
    {sessions, _} = start(opener: fn _p, _e -> {:error, :conversation_ambiguous, detail} end)

    expected? =
      match?(
        %{"status" => "refused", "reason" => "conversation_ambiguous", "detail" => ^detail},
        open(sessions)
      )

    assert expected?, "unexpected session.open result"

    assert Sessions.count(sessions) == 0
  end

  test "the new refusals keep their words" do
    for {reason, detail} <- [
          {:conversation_busy, %{"why" => "open"}},
          {:effort_conflict, %{"effort" => "high"}}
        ] do
      {sessions, _} = start(opener: fn _p, _e -> {:error, reason, detail} end)
      word = Atom.to_string(reason)

      expected? =
        match?(%{"status" => "refused", "reason" => ^word, "detail" => ^detail}, open(sessions))

      assert expected?, "unexpected session.open result"
      stop_supervised!(Sessions)
      stop_supervised!(:backends)
      stop_supervised!(:tasks)
    end
  end

  test "past the limit a session.open is refused" do
    {sessions, _} = start(max_sessions: 1)
    assert open(sessions)["status"] == "opened", "expected session.open to succeed"
    expected? = match?(%{"status" => "refused", "reason" => "capacity_exceeded"}, open(sessions))
    assert expected?, "unexpected session.open result"
  end

  test "an opener that crashes is refused, logs no secret, and the table keeps working" do
    {sessions, _} =
      start(opener: fn _p, _e -> raise "boom #{@canary}" end, env: %{"OPENAI_API_KEY" => @canary})

    log =
      capture_log(fn ->
        expected? =
          match?(%{"status" => "refused", "reason" => "session_unavailable"}, open(sessions))

        assert expected?, "unexpected session.open result"
      end)

    logged? = log =~ @canary
    refute logged?, "unexpected session diagnostic"
    assert Sessions.count(sessions) == 0
    assert {:ok, _} = admit(sessions, @lobby)
  end

  test "only the provider env is kept, and the status redacts it" do
    {sessions, _} =
      start(env: %{"OPENAI_API_KEY" => @canary, "HOME" => "/h", "AWS_SECRET" => "x"})

    assert :sys.get_state(sessions).env == %{"OPENAI_API_KEY" => @canary}
    {:status, _pid, _module, items} = :sys.get_status(sessions)
    refute inspect(items, limit: :infinity, printable_limit: :infinity) =~ @canary
  end

  # GA2 (GA-12): an open held in its opener keeps its raw nonce in the job
  # table; the status must not show it (nor the master's), and a nonce
  # already answered must not reappear in a later status. Assertions use
  # boolean match results only, never the nonce itself.
  test "GA-12: the status never shows a queued or answered session nonce" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    {sessions, _} = start(opener: gated_opener(self()))

    status_text = fn ->
      {:status, _pid, _module, items} = :sys.get_status(sessions)
      inspect(items, limit: :infinity, printable_limit: :infinity)
    end

    # Booleans first, constant messages: a failing assertion must not print
    # the status text (it would hold the leaked nonce) or the nonce itself.
    no_nonce = fn text ->
      token_shaped? = Regex.match?(~r/[A-Za-z0-9_-]{43}/, text)
      lobby? = String.contains?(text, @lobby)
      refute token_shaped?, "the status text holds a nonce-shaped token"
      refute lobby?, "the status text holds the lobby nonce"
      :ok
    end

    first = open_async(callers, sessions, %{@params | "conversation" => "a"})
    assert_receive {:opening, "a", a_opener}, 2_000
    no_nonce.(status_text.())
    send(a_opener, :go)

    first_result = Task.yield(first, 5_000)

    nonce =
      case first_result do
        {:ok, {:ok, %{"value" => %{"status" => "opened", "nonce" => nonce}}}} -> nonce
        _other -> flunk("the first open did not answer opened with a nonce")
      end

    second = open_async(callers, sessions, %{@params | "conversation" => "b"})
    assert_receive {:opening, "b", b_opener}, 2_000
    text = status_text.()
    no_nonce.(text)
    answered? = String.contains?(text, nonce)
    refute answered?, "the status text holds the answered session nonce"
    send(b_opener, :go)
    reply = Task.yield(second, 5_000)
    opened? = match?({:ok, {:ok, %{"value" => %{"status" => "opened"}}}}, reply)
    assert opened?, "the second open did not answer opened"
  end

  test "GA-12: format_status redacts the last message and the log" do
    state = :sys.get_state(start(grace_ms: 200) |> elem(0))
    status = %{state: state, message: {:admit, @lobby}, log: [{:info, "x"}]}

    # Booleans first, constant messages: an unredacted field must not be
    # printed by the failure (the message holds the lobby nonce).
    formatted = Sessions.format_status(status)
    message_redacted? = formatted.message == :redacted
    log_redacted? = formatted.log == :redacted
    env_redacted? = formatted.state.env == :redacted
    jobs_redacted? = formatted.state.jobs == :redacted
    job_table_redacted? = formatted.state.job_table == :redacted
    assert message_redacted?, "format_status kept the last message"
    assert log_redacted?, "format_status kept the log"
    assert env_redacted?, "format_status kept the env"
    assert jobs_redacted?, "format_status kept the jobs"
    assert job_table_redacted?, "format_status kept the job table"
  end

  test "opens run one at a time, in order" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    {sessions, _} = start(opener: gated_opener(self()))

    first = open_async(callers, sessions, %{@params | "conversation" => "a"})
    assert_receive {:opening, "a", a}, 2_000
    second = open_async(callers, sessions, %{@params | "conversation" => "b"})
    refute_receive {:opening, "b", _}, 200
    send(a, :go)
    reply = Task.yield(first, 5_000)
    opened? = match?({:ok, {:ok, %{"value" => %{"status" => "opened"}}}}, reply)
    assert opened?, "the first open did not answer opened"
    assert_receive {:opening, "b", b}, 2_000
    send(b, :go)
    reply = Task.yield(second, 5_000)
    opened? = match?({:ok, {:ok, %{"value" => %{"status" => "opened"}}}}, reply)
    assert opened?, "the second open did not answer opened"
    assert Sessions.count(sessions) == 2
  end

  test "an open whose caller left is rolled back: backend stopped, creation discarded" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    {sessions, backends} = start(opener: gated_opener(self()))

    caller = open_async(callers, sessions, @params)
    assert_receive {:opening, "latest", opener}, 2_000
    :ok = Task.Supervisor.terminate_child(callers, caller.pid)
    # The table has handled the caller's DOWN before the opener finishes.
    assert eventually(fn -> :sys.get_state(sessions).callers == %{} end)
    send(opener, :go)
    assert_receive {:discarded, %{conversation: _}}, 2_000
    assert eventually(fn -> DynamicSupervisor.count_children(backends).active == 0 end)
    assert Sessions.count(sessions) == 0
  end

  # GA2 (GA-17): a gated opener held past a 1_000 ms request's deadline
  # (the table answers at 750 ms, leaving the full 250 ms margin), instead
  # of a 50 ms deadline with 12 ms of slack.
  test "an open that ends past its deadline is refused and rolled back" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    test = self()

    opener = fn _params, _env ->
      send(test, {:opening, self()})
      receive(do: (:go -> {:ok, session_map()}))
    end

    {sessions, backends} = start(opener: opener)
    task = open_async(callers, sessions, @params, 1_000)
    assert_receive {:opening, opener_pid}, 2_000

    reply = Task.yield(task, 5_000)

    unavailable? =
      match?(
        {:ok, {:ok, %{"value" => %{"status" => "refused", "reason" => "session_unavailable"}}}},
        reply
      )

    assert unavailable?, "the open was not refused with session_unavailable"

    send(opener_pid, :go)
    assert_receive {:discarded, _}, 2_000
    assert eventually(fn -> DynamicSupervisor.count_children(backends).active == 0 end)
  end

  # GA2 (GA-17): grace raised from 10 ms to 200 ms so listing the backend
  # cannot race the retire.
  test "a session nobody joins retires after its grace" do
    {sessions, _} = start(grace_ms: 200)
    open(sessions)
    [backend] = backends_of(sessions)
    ref = Process.monitor(backend)
    assert_receive {:DOWN, ^ref, :process, ^backend, _}, 2_000
    assert eventually(fn -> Sessions.count(sessions) == 0 end)
  end

  test "a client keeps its backend; the last one leaving starts the grace" do
    {sessions, _} = start(grace_ms: 200)
    value = open(sessions)
    test = self()

    client =
      start_supervised!(
        {Task,
         fn ->
           send(test, {:admitted, admit(sessions, value["nonce"])})
           receive(do: (:leave -> :ok))
         end},
        id: :client
      )

    assert_receive {:admitted, {:ok, %{backend: backend}}}
    ref = Process.monitor(backend)
    refute_receive {:DOWN, ^ref, _, _, _}, 400
    send(client, :leave)
    assert_receive {:DOWN, ^ref, :process, ^backend, _}, 2_000
  end

  test "a backend that is not retirable stays until it is, and the check gets the backend" do
    flag = start_supervised!({Agent, fn -> false end}, id: :flag)
    test = self()

    {sessions, _} =
      start(
        grace_ms: 200,
        idle_check_ms: 200,
        retirable?: fn backend ->
          send(test, {:asked, backend})
          Agent.get(flag, & &1)
        end
      )

    open(sessions)
    [backend] = backends_of(sessions)
    assert_receive {:asked, ^backend}, 1_000
    assert_receive {:asked, ^backend}, 1_000
    assert Sessions.count(sessions) == 1
    ref = Process.monitor(backend)
    Agent.update(flag, fn _ -> true end)
    assert_receive {:DOWN, ^ref, :process, ^backend, _}, 2_000
  end

  test "run.pending answers what the run registry says" do
    known = Ecto.UUID.generate()
    {sessions, _} = start(pending?: &(&1 == known))

    ask = fn id ->
      GenServer.call(
        sessions,
        {:service_request, Ecto.UUID.generate(), @global,
         %ServiceRequest{operation: :run_pending, params: %{"run_id" => id}, timeout_ms: 5_000}}
      )
    end

    pending? =
      match?(
        {:ok, %{"response_kind" => "run_pending", "value" => %{"pending" => true}}},
        ask.(known)
      )

    assert pending?, "expected the registered run to be pending"

    absent? = match?({:ok, %{"value" => %{"pending" => false}}}, ask.(Ecto.UUID.generate()))
    assert absent?, "expected the unknown run not to be pending"
  end

  test "admit answers :error for a nil or malformed nonce without asking, and within its bound" do
    {sessions, _} = start()
    # A suspended table answers nothing: a malformed nonce must not reach it.
    :ok = :sys.suspend(sessions)

    for nonce <- [nil, 42, "short", String.duplicate("*", 43), @lobby <> "L"] do
      assert admit(sessions, nonce) == :error
    end

    # A well-formed nonce the table cannot answer in time is `:error` after 1_000 ms.
    started = System.monotonic_time(:millisecond)
    assert admit(sessions, @lobby) == :error
    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed >= 1_000 and elapsed < 2_500
    :ok = :sys.resume(sessions)
    assert {:ok, %{capabilities: [:session]}} = admit(sessions, @lobby)

    dead = start_supervised!({Task, fn -> receive(do: (:never -> :ok)) end}, id: :dead)
    ref = Process.monitor(dead)
    :ok = stop_supervised!(:dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}
    assert admit(dead, @lobby) == :error
  end

  test "a backend refused its conversation is conversation_busy, and the open is discarded" do
    busy = fn _session, _params, _epoch, _words ->
      %{
        id: make_ref(),
        start: {Function, :identity, [{:error, {:conversation_busy, :queued}}]},
        restart: :temporary
      }
    end

    {sessions, backends} = start(backend_spec: busy)

    expected? =
      match?(
        %{
          "status" => "refused",
          "reason" => "conversation_busy",
          "detail" => %{"why" => "queued"}
        },
        open(sessions)
      )

    assert expected?, "unexpected session.open result"

    assert_receive {:discarded, %{conversation: _}}, 2_000
    assert DynamicSupervisor.count_children(backends).active == 0
    assert Sessions.count(sessions) == 0
  end

  test "an opener's unknown refusal is session_unavailable, without its detail" do
    {sessions, _} = start(opener: fn _p, _e -> {:error, :no_such_word, %{"path" => "/p"}} end)

    expected? =
      match?(
        %{"status" => "refused", "reason" => "session_unavailable", "detail" => nil},
        open(sessions)
      )

    assert expected?, "unexpected session.open result"
  end

  # -- fix round 1 ------------------------------------------------------------

  # An opener and a backend spec that share a holders table: the opener
  # answers `{:held, pid}` while a backend of its conversation lives.
  defp holder_fakes(holders, test, gate? \\ false) do
    opener = fn params, _env ->
      conversation = params["conversation"]
      send(test, {:opening, conversation, self()})
      if gate?, do: receive(do: (:go -> :ok))

      case Agent.get(holders, &Map.get(&1, conversation)) do
        pid when is_pid(pid) ->
          if Process.alive?(pid),
            do: {:held, pid, conversation},
            else: {:ok, held_session(conversation)}

        nil ->
          {:ok, held_session(conversation)}
      end
    end

    spec = fn session, _params, _epoch, _words ->
      %{
        id: make_ref(),
        start: {__MODULE__, :start_holder, [holders, session.conversation.name]},
        restart: :temporary
      }
    end

    {opener, spec}
  end

  defp held_session(conversation),
    do: put_in(session_map(), [:conversation, :name], conversation)

  defp router_open(callers, sessions, params, timeout_ms) do
    Task.Supervisor.async_nolink(callers, fn ->
      RequestRouter.call(
        sessions,
        self(),
        Ecto.UUID.generate(),
        @global,
        request(params, timeout_ms)
      )
    end)
  end

  test "F5: a late open is rolled back before the next open of its conversation runs" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    {opener, spec} = holder_fakes(holders, self(), true)
    {sessions, backends} = start(opener: opener, backend_spec: spec)

    a = open_async(callers, sessions, %{@params | "conversation" => "x"}, 1_000)
    assert_receive {:opening, "x", a_opener}, 2_000
    b = open_async(callers, sessions, %{@params | "conversation" => "x"}, 5_000)
    # A's deadline passes while it is blocked; it hears session_unavailable.
    reply = Task.yield(a, 2_000)
    unavailable? = match?({:ok, {:ok, %{"value" => %{"reason" => "session_unavailable"}}}}, reply)
    assert unavailable?, "A did not hear session_unavailable"
    send(a_opener, :go)
    # A's backend is stopped and its open discarded before B opens.
    assert_receive {:discarded, _}, 2_000
    assert_receive {:opening, "x", b_opener}, 2_000
    send(b_opener, :go)
    reply = Task.yield(b, 5_000)
    opened? = match?({:ok, {:ok, %{"value" => %{"status" => "opened"}}}}, reply)
    assert opened?, "B did not answer opened"
    assert DynamicSupervisor.count_children(backends).active == 1
  end

  test "F6: a caller behind a blocked open hears session_unavailable within its request's timeout" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    {sessions, _} = start(opener: gated_opener(self()))

    _a = open_async(callers, sessions, %{@params | "conversation" => "a"})
    assert_receive {:opening, "a", a}, 2_000
    started = System.monotonic_time(:millisecond)
    b = router_open(callers, sessions, %{@params | "conversation" => "b"}, 1_000)

    # Through the real request path: an answer, not an exit of the call.
    reply = Task.yield(b, 2_000)

    unavailable? =
      match?(
        {:ok, {:ok, %{"value" => %{"status" => "refused", "reason" => "session_unavailable"}}}},
        reply
      )

    assert unavailable?, "B was not refused with session_unavailable"

    assert System.monotonic_time(:millisecond) - started < 1_000
    send(a, :go)
    # B never runs: it was settled and left the lane.
    refute_receive {:opening, "b", _}, 200
  end

  test "F6: a refusal that arrives after the deadline is session_unavailable, answered once" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    test = self()

    opener = fn _params, _env ->
      send(test, {:opening, self()})
      receive(do: (:go -> {:error, :conversation_not_found, nil}))
    end

    {sessions, _} = start(opener: opener)
    task = router_open(callers, sessions, @params, 1_000)
    assert_receive {:opening, pid}, 2_000

    reply = Task.yield(task, 2_000)

    unavailable? =
      match?(
        {:ok, {:ok, %{"value" => %{"reason" => "session_unavailable", "detail" => nil}}}},
        reply
      )

    assert unavailable?, "the open did not hear session_unavailable without a detail"

    send(pid, :go)
    # The table settles the late refusal without a second reply and keeps working.
    assert eventually(fn -> :sys.get_state(sessions).lane == nil end)
    assert {:ok, _} = admit(sessions, @lobby)
  end

  test "F7: a backend spec that raises after the open is refused and discards the open once" do
    spec = fn _session, _params, _epoch, _words -> raise "spec #{@canary}" end
    {sessions, backends} = start(backend_spec: spec)

    log =
      capture_log(fn ->
        expected? =
          match?(%{"status" => "refused", "reason" => "session_unavailable"}, open(sessions))

        assert expected?, "unexpected session.open result"
      end)

    logged? = log =~ @canary
    refute logged?, "unexpected session diagnostic"
    assert_receive {:discarded, %{conversation: _}}, 2_000
    refute_receive {:discarded, _}, 100
    assert DynamicSupervisor.count_children(backends).active == 0
    assert Sessions.count(sessions) == 0
  end

  test "F8: a retire stop that dies is run again, then the table stops the backend itself" do
    test = self()

    slow = fn _session, _params, _epoch, _words ->
      %{
        id: make_ref(),
        start: {SlowBackend, :start_link, [test]},
        restart: :temporary,
        shutdown: :infinity
      }
    end

    # Retirable once: after that only the table's own decision stops it.
    once = start_supervised!({Agent, fn -> true end}, id: :once)

    {sessions, backends} =
      start(
        backend_spec: slow,
        grace_ms: 200,
        idle_check_ms: 200,
        retirable?: fn _backend -> Agent.get_and_update(once, &{&1, false}) end
      )

    tasks = :sys.get_state(sessions).tasks

    log =
      capture_log(fn ->
        open(sessions)
        assert_receive {:terminating, backend}, 2_000
        # The stop's task is blocked in the backends' terminate_child: kill it twice.
        first = only_task(tasks)
        Process.exit(first, :kill)

        assert eventually(fn ->
                 match?([pid] when pid != first, Task.Supervisor.children(tasks))
               end)

        second = only_task(tasks)
        Process.exit(second, :kill)

        # F106: the table's own stop is a lane task too; the table answers
        # admissions and counts while the backend is still shutting down.
        assert eventually(fn ->
                 match?([pid] when pid not in [first, second], Task.Supervisor.children(tasks))
               end)

        assert {:ok, %{capabilities: [:session]}} = admit(sessions, @lobby)
        assert Sessions.count(sessions) == 1

        # Round 3 (F8): the table's own stop fails too; it is run again later
        # as a lane job, whatever `retirable?` says now, until the backend is gone.
        third = only_task(tasks)
        Process.exit(third, :kill)

        assert eventually(fn ->
                 match?(
                   [pid] when pid not in [first, second, third],
                   Task.Supervisor.children(tasks)
                 )
               end)

        assert %{ref: _} = :sys.get_state(sessions).lane

        assert Sessions.count(sessions) == 1
        ref = Process.monitor(backend)
        send(backend, :go)
        assert_receive {:DOWN, ^ref, :process, ^backend, _}, 2_000
        assert eventually(fn -> Task.Supervisor.children(tasks) == [] end)
        assert eventually(fn -> Sessions.count(sessions) == 0 end)
        idle? = match?(%{lane: nil, job_table: jobs} when jobs == %{}, :sys.get_state(sessions))
        assert idle?, "expected an idle session table"
      end)

    logged? = log =~ "a session stop failed; it runs again"
    assert logged?, "missing session diagnostic"
    logged? = log =~ "a session stop failed twice; its backend is stopped"
    assert logged?, "missing session diagnostic"
    logged? = log =~ "could not be stopped; it is stopped again later"
    assert logged?, "missing session diagnostic"
    assert DynamicSupervisor.count_children(backends).active == 0
  end

  test "F8: a rollback whose stops all fail is stopped later, then discarded once" do
    test = self()

    slow = fn _session, _params, _epoch, _words ->
      %{
        id: make_ref(),
        start: {SlowBackend, :start_link, [test]},
        restart: :temporary,
        shutdown: :infinity
      }
    end

    callers = start_supervised!({Task.Supervisor, []}, id: :callers)

    {sessions, backends} =
      start(backend_spec: slow, opener: gated_opener(test), idle_check_ms: 10)

    tasks = :sys.get_state(sessions).tasks

    capture_log(fn ->
      late = open_async(callers, sessions, @params, 1_000)
      assert_receive {:opening, "latest", opener}, 2_000

      reply = Task.yield(late, 2_000)

      unavailable? =
        match?({:ok, {:ok, %{"value" => %{"reason" => "session_unavailable"}}}}, reply)

      assert unavailable?, "the late open did not hear session_unavailable"

      send(opener, :go)
      # The rollback's stop, its second try and the table's own stop are killed.
      assert_receive {:terminating, backend}, 2_000
      first = only_task(tasks)
      Process.exit(first, :kill)

      assert eventually(fn ->
               match?([pid] when pid != first, Task.Supervisor.children(tasks))
             end)

      second = only_task(tasks)
      Process.exit(second, :kill)

      assert eventually(fn ->
               match?([pid] when pid not in [first, second], Task.Supervisor.children(tasks))
             end)

      third = only_task(tasks)
      Process.exit(third, :kill)

      assert eventually(fn ->
               match?(
                 [pid] when pid not in [first, second, third],
                 Task.Supervisor.children(tasks)
               )
             end)

      refute_received {:discarded, _}
      send(backend, :go)
      assert_receive {:discarded, _}, 2_000
      assert eventually(fn -> Task.Supervisor.children(tasks) == [] end)
      refute_receive {:discarded, _}, 100
    end)

    assert DynamicSupervisor.count_children(backends).active == 0
    # GA5-OOS-a (OOS33): an open job holds a raw nonce, so a failure here
    # never prints the table.
    no_jobs? = :sys.get_state(sessions).job_table == %{}
    assert no_jobs?, "jobs left in the table"
  end

  defp only_task(tasks) do
    assert eventually(fn -> length(Task.Supervisor.children(tasks)) == 1 end)
    [pid] = Task.Supervisor.children(tasks)
    pid
  end

  test "C1: an open of a conversation whose backend has no client retires it and opens again" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    {opener, spec} = holder_fakes(holders, self())
    # Not retirable on its own: only the reattach stops it.
    {sessions, backends} =
      start(opener: opener, backend_spec: spec, retirable?: fn _ -> false end)

    first = open(sessions, %{@params | "conversation" => "x"})
    assert first["status"] == "opened", "expected session.open to succeed"
    [old] = backends_of(sessions)
    ref = Process.monitor(old)
    # Its client came and left (A2: until then the session is reserved).
    ^old = visit(sessions, first)

    second = open(sessions, %{@params | "conversation" => "x"})
    assert second["status"] == "opened", "expected session.open to succeed"
    same_nonce? = second["nonce"] == first["nonce"]
    refute same_nonce?, "expected different session nonces"
    assert_receive {:DOWN, ^ref, :process, ^old, _}, 2_000
    assert admit(sessions, first["nonce"]) == :error
    assert {:ok, %{backend: new}} = admit(sessions, second["nonce"])
    refute new == old
    assert DynamicSupervisor.count_children(backends).active == 1
  end

  test "C1: a conversation whose backend has a connected client stays conversation_busy" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    {opener, spec} = holder_fakes(holders, self())
    {sessions, _} = start(opener: opener, backend_spec: spec)
    first = open(sessions, %{@params | "conversation" => "x"})
    test = self()

    start_supervised!(
      {Task,
       fn ->
         send(test, {:admitted, admit(sessions, first["nonce"])})
         receive(do: (:leave -> :ok))
       end},
      id: :client
    )

    assert_receive {:admitted, {:ok, %{backend: backend}}}

    expected? =
      match?(
        %{
          "status" => "refused",
          "reason" => "conversation_busy",
          "detail" => %{"why" => "open"}
        },
        open(sessions, %{@params | "conversation" => "x"})
      )

    assert expected?, "unexpected session.open result"

    assert Process.alive?(backend)
  end

  # -- fix round 2 ------------------------------------------------------------

  test "F104: queued opens that expire or whose caller left leave the lane's queue" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    {sessions, _} = start(opener: gated_opener(self()))
    _a = open_async(callers, sessions, %{@params | "conversation" => "a"})
    assert_receive {:opening, "a", a}, 2_000

    # Waves of opens expire behind the blocked one; none stays queued.
    for _wave <- 1..3 do
      tasks =
        for _ <- 1..5,
            do: open_async(callers, sessions, %{@params | "conversation" => "b"}, 1_000)

      for task <- tasks do
        reply = Task.yield(task, 2_000)

        unavailable? =
          match?({:ok, {:ok, %{"value" => %{"reason" => "session_unavailable"}}}}, reply)

        assert unavailable?, "a queued open did not hear session_unavailable"
      end

      state = :sys.get_state(sessions)
      assert :queue.len(state.jobs) == 0
      assert map_size(state.job_table) == 1
    end

    # A caller that leaves while queued leaves the queue too.
    gone = open_async(callers, sessions, %{@params | "conversation" => "c"})
    assert eventually(fn -> :queue.len(:sys.get_state(sessions).jobs) == 1 end)
    :ok = Task.Supervisor.terminate_child(callers, gone.pid)
    assert eventually(fn -> :queue.len(:sys.get_state(sessions).jobs) == 0 end)
    assert map_size(:sys.get_state(sessions).job_table) == 1

    send(a, :go)
    assert eventually(fn -> Sessions.count(sessions) == 1 end)
    refute_receive {:opening, _, _}, 200
  end

  test "F107: a reattach opens the conversation whose holder it stopped, not what latest names then" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    latest = start_supervised!({Agent, fn -> "x" end}, id: :latest)
    test = self()
    {_opener, spec} = holder_fakes(holders, test)

    # `latest` resolves to x; another session then makes y the latest one.
    opener = fn params, _env ->
      conversation =
        case params["conversation"] do
          "latest" -> Agent.get_and_update(latest, &{&1, "y"})
          named -> named
        end

      send(test, {:resolved, params["conversation"], conversation})

      case Agent.get(holders, &Map.get(&1, conversation)) do
        pid when is_pid(pid) ->
          if Process.alive?(pid),
            do: {:held, pid, conversation},
            else: {:ok, held_session(conversation)}

        nil ->
          {:ok, held_session(conversation)}
      end
    end

    {sessions, backends} =
      start(opener: opener, backend_spec: spec, retirable?: fn _ -> false end)

    first = open(sessions, %{@params | "conversation" => "x"})
    assert first["status"] == "opened", "expected session.open to succeed"

    assert_receive {:resolved, "x", "x"}
    old = Agent.get(holders, & &1["x"])
    ref = Process.monitor(old)
    ^old = visit(sessions, first)

    assert open(sessions, %{@params | "conversation" => "latest"})["status"] == "opened",
           "expected session.open to succeed"

    assert_receive {:resolved, "latest", "x"}
    assert_receive {:DOWN, ^ref, :process, ^old, _}, 2_000
    # The open ran again for x, by its name: y was never opened.
    assert_receive {:resolved, "x", "x"}
    refute_received {:resolved, _, "y"}
    assert Map.keys(Agent.get(holders, & &1)) == ["x"]
    assert Agent.get(holders, & &1["x"]) != old
    assert DynamicSupervisor.count_children(backends).active == 1
  end

  test "F103: a holder that owns work is not stopped by an open of its conversation" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    test = self()
    {opener, spec} = holder_fakes(holders, test)

    {sessions, _} =
      start(
        opener: opener,
        backend_spec: spec,
        retirable?: fn _ -> false end,
        handoff?: fn backend, conversation ->
          send(test, {:handoff?, backend, conversation})
          false
        end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [holder] = backends_of(sessions)
    ^holder = visit(sessions, first)

    expected? =
      match?(
        %{
          "status" => "refused",
          "reason" => "conversation_busy",
          "detail" => %{"why" => "open"}
        },
        open(sessions, %{@params | "conversation" => "x"})
      )

    assert expected?, "unexpected session.open result"

    assert_received {:handoff?, ^holder, "x"}
    # It keeps its work and its nonce; nobody stopped it.
    assert Process.alive?(holder)
    assert {:ok, %{backend: ^holder}} = admit(sessions, first["nonce"])
  end

  # -- fix round 3 ------------------------------------------------------------

  test "F112: a reattach stops the holder only if it still hands over at the stop" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    # The open's first look says yes; the commit's look, once the holder
    # admits nobody, says no (it no longer holds the conversation, or owns work).
    answers = start_supervised!({Agent, fn -> [true, false, false] end}, id: :answers)
    test = self()
    {opener, spec} = holder_fakes(holders, test)

    {sessions, backends} =
      start(
        opener: opener,
        backend_spec: spec,
        retirable?: fn _ -> false end,
        handoff?: fn backend, conversation ->
          send(test, {:handoff?, backend, conversation})
          Agent.get_and_update(answers, fn [answer | rest] -> {answer, rest} end)
        end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [holder] = backends_of(sessions)
    ^holder = visit(sessions, first)

    expected? =
      match?(
        %{"status" => "refused", "reason" => "conversation_busy"},
        open(sessions, %{@params | "conversation" => "x"})
      )

    assert expected?, "unexpected session.open result"

    assert_received {:handoff?, ^holder, "x"}
    assert_received {:handoff?, ^holder, "x"}
    # Not stopped: it admits its client again, and its grace runs again.
    assert Process.alive?(holder)

    idle? =
      match?(%{timer: {_timer, _token}, clients: 0}, :sys.get_state(sessions).sessions[holder])

    assert idle?, "expected an idle session with a timer"
    assert {:ok, %{backend: ^holder}} = admit(sessions, first["nonce"])
    assert DynamicSupervisor.count_children(backends).active == 1
  end

  # A real Service in front of the table (the lobby's own connections).
  defp service!(sessions) do
    dir =
      Path.join(
        "/tmp",
        "p89s-#{:os.getpid()}-#{Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)}"
      )

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "s")
    # T5-F16: before the Service, so the test's client sockets close after it.
    SocketKeeper.start!()

    start_supervised!(
      {Service,
       socket_path: path,
       nonce: @lobby,
       source_epoch: :sys.get_state(sessions).lobby.source_epoch,
       backend: sessions,
       capabilities: [:session],
       admit: &Sessions.admit(sessions, &1)}
    )

    path
  end

  defp connect(path, nonce) do
    {:ok, socket} =
      :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :raw], 1000)

    socket = SocketKeeper.keep(socket)

    hello = %Message{
      version: 1,
      type: :hello,
      request_id: Ecto.UUID.generate(),
      nonce: nonce,
      scope: nil,
      sequence: nil,
      occurred_at: nil,
      body: ServiceHandshake.hello()
    }

    :ok = :gen_tcp.send(socket, Frame.encode!(hello))
    {socket, next(socket)}
  end

  defp next(socket) do
    with {:ok, <<length::32>>} <- :gen_tcp.recv(socket, 4, 5000),
         {:ok, bytes} <- :gen_tcp.recv(socket, length, 5000) do
      Envelope.decode(bytes)
    end
  end

  defp send_request(socket, nonce, %ServiceRequest{} = request) do
    {:ok, body} = ServiceRequest.encode(request, @global)

    message = %Message{
      version: 1,
      type: :request,
      request_id: Ecto.UUID.generate(),
      nonce: nonce,
      scope: @global,
      sequence: nil,
      occurred_at: nil,
      body: body
    }

    :gen_tcp.send(socket, Frame.encode!(message))
  end

  @tag :capture_log
  test "F6: through the socket, a blocked open and the one behind it are typed refusals" do
    test = self()

    # Blocked until the test's go, then refused: the refusal comes late.
    opener = fn params, _env ->
      send(test, {:opening, params["conversation"], self()})
      receive(do: (:go -> {:error, :conversation_not_found, nil}))
    end

    {sessions, _} = start(opener: opener)
    path = service!(sessions)
    {first, {:ok, %Message{type: :hello_ok}}} = connect(path, @lobby)
    {second, {:ok, %Message{type: :hello_ok}}} = connect(path, @lobby)

    :ok = send_request(first, @lobby, request(%{@params | "conversation" => "a"}, 1_000))
    assert_receive {:opening, "a", a}, 2_000
    :ok = send_request(second, @lobby, request(%{@params | "conversation" => "b"}, 1_000))

    # Both answers are the table's `session_unavailable`, before the
    # connection's own deadline would answer `deadline_expired`.
    for socket <- [first, second] do
      refused? =
        match?(
          {:ok,
           %Message{
             type: :response,
             body: %{"value" => %{"status" => "refused", "reason" => "session_unavailable"}}
           }},
          next(socket)
        )

      assert refused?, "expected a session refusal on the wire"
    end

    # The late refusal is answered once (nothing more on the wire), and the
    # open behind it never ran.
    send(a, :go)
    assert eventually(fn -> :sys.get_state(sessions).lane == nil end)
    silent? = :gen_tcp.recv(first, 0, 200) == {:error, :timeout}
    assert silent?, "unexpected extra lobby reply"
    refute_received {:opening, "b", _}

    # The lobby keeps answering on the same connection.
    :ok = send_request(first, @lobby, request(%{@params | "conversation" => "c"}, 2_000))
    assert_receive {:opening, "c", c}, 2_000
    send(c, :go)

    refused? =
      match?(
        {:ok,
         %Message{
           type: :response,
           body: %{"value" => %{"status" => "refused", "reason" => "conversation_not_found"}}
         }},
        next(first)
      )

    assert refused?, "expected a session refusal on the wire"
  end

  # -- fix round 4 ------------------------------------------------------------

  test "F114: a handoff whose stop is interrupted never admits the dying holder again" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    slow_first = start_supervised!({Agent, fn -> true end}, id: :slow_first)
    test = self()
    {opener, plain} = holder_fakes(holders, test)

    # The first backend of x stops slowly (its terminate/2 waits for `:go`).
    spec = fn session, params, epoch, words ->
      if Agent.get_and_update(slow_first, &{&1, false}),
        do: %{
          id: make_ref(),
          start: {__MODULE__, :start_slow_holder, [holders, test, session.conversation.name]},
          restart: :temporary,
          shutdown: :infinity
        },
        else: plain.(session, params, epoch, words)
    end

    {sessions, backends} =
      start(opener: opener, backend_spec: spec, retirable?: fn _ -> false end)

    tasks = :sys.get_state(sessions).tasks
    first = open(sessions, %{@params | "conversation" => "x"})
    assert_receive {:opening, "x", _}
    [holder] = backends_of(sessions)
    ^holder = visit(sessions, first)

    log =
      capture_log(fn ->
        second = open_async(callers, sessions, %{@params | "conversation" => "x"})
        assert_receive {:opening, "x", _}, 2_000
        # The handoff is decided; its stop has the holder inside terminate/2.
        assert_receive {:terminating, ^holder}, 2_000
        stop = only_task(tasks)
        Process.exit(stop, :kill)

        # The supervisor goes on stopping it; the table never admits it again.
        assert eventually(fn ->
                 match?([pid] when pid != stop, Task.Supervisor.children(tasks))
               end)

        assert admit(sessions, first["nonce"]) == :error
        assert Process.alive?(holder)

        ref = Process.monitor(holder)
        send(holder, :go)
        assert_receive {:DOWN, ^ref, :process, ^holder, _}, 2_000

        # The open behind the stop opens x again, in a new backend.
        assert_receive {:opening, "x", _}, 2_000

        value =
          case Task.yield(second, 5_000) do
            {:ok, {:ok, %{"value" => %{"status" => "opened"} = value}}} -> value
            _other -> flunk("the open behind the stop did not answer opened")
          end

        assert {:ok, %{backend: new}} = admit(sessions, value["nonce"])
        refute new == holder
        assert admit(sessions, first["nonce"]) == :error
      end)

    logged? = log =~ "a session stop failed; it runs again"
    assert logged?, "missing session diagnostic"
    logged? = log =~ "handoff failed"
    refute logged?, "unexpected session diagnostic"
    assert DynamicSupervisor.count_children(backends).active == 1
  end

  test "F114: a handoff decision that fails stops nothing and admits the holder again" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    test = self()
    {opener, spec} = holder_fakes(holders, test)
    # The open's first look says yes; the decision fails before it answers;
    # the open run again hears no.
    looks = start_supervised!({Agent, fn -> 0 end}, id: :looks)

    {sessions, _backends} =
      start(
        opener: opener,
        backend_spec: spec,
        retirable?: fn _ -> false end,
        handoff?: fn _backend, _conversation ->
          case Agent.get_and_update(looks, &{&1, &1 + 1}) do
            0 -> true
            1 -> exit(:failed_before_answering)
            _ -> false
          end
        end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [holder] = backends_of(sessions)
    ^holder = visit(sessions, first)

    log =
      capture_log(fn ->
        expected? =
          match?(
            %{"status" => "refused", "reason" => "conversation_busy"},
            open(sessions, %{@params | "conversation" => "x"})
          )

        assert expected?, "unexpected session.open result"
      end)

    logged? = log =~ "handoff failed; its backend stays"
    assert logged?, "missing session diagnostic"
    assert Process.alive?(holder)
    assert {:ok, %{backend: ^holder}} = admit(sessions, first["nonce"])
  end

  # An opener that configures a held conversation too (the default opener's
  # shape since fix round 4): `{:held, holder, id, session}`.
  # Its sessions' conversation id is the conversation's name, so an open that
  # runs again (for the id it resolved) finds the same holder (fix round 5).
  defp reusing_opener(holders, test) do
    fn params, _env ->
      conversation = params["conversation"]
      send(test, {:opening, conversation, self()})
      session = put_in(held_session(conversation), [:conversation, :id], conversation)

      case Agent.get(holders, &Map.get(&1, conversation)) do
        pid when is_pid(pid) ->
          if Process.alive?(pid),
            do: {:held, pid, conversation, session},
            else: {:ok, session}

        nil ->
          {:ok, session}
      end
    end
  end

  test "F103: an idle holder opened like the open is reused and keeps all it owns" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    test = self()
    {_opener, spec} = holder_fakes(holders, test)

    {sessions, backends} =
      start(
        opener: reusing_opener(holders, test),
        backend_spec: spec,
        retirable?: fn _ -> false end,
        handoff?: fn _backend, _conversation ->
          send(test, :handoff_asked)
          true
        end,
        reuse?: fn backend, conversation, params ->
          send(test, {:reuse?, backend, conversation, params["approval_mode"]})
          true
        end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [holder] = backends_of(sessions)
    ^holder = visit(sessions, first)
    second = open(sessions, %{@params | "conversation" => "x"})

    # The same backend, nothing stopped, a nonce and an epoch of its own.
    assert second["status"] == "opened", "expected session.open to succeed"
    same_nonce? = second["nonce"] == first["nonce"]
    refute same_nonce?, "expected different session nonces"
    refute second["source_epoch"] == first["source_epoch"]
    assert_received {:reuse?, ^holder, "x", nil}
    refute_received :handoff_asked
    assert Process.alive?(holder)
    assert backends_of(sessions) == [holder]
    assert DynamicSupervisor.count_children(backends).active == 1

    epoch = second["source_epoch"]

    assert {:ok, %{backend: ^holder, source_epoch: ^epoch}} =
             admit(sessions, second["nonce"])

    # F117: the reuse took the first open's place; its nonce admits nobody.
    assert admit(sessions, first["nonce"]) == :error
  end

  # -- fix round 5 ------------------------------------------------------------

  # pass 89a admission lane (A2 = B8 = E34, F110; owner decision Q3: the
  # newest opener is refused). This test pinned newest-wins before: a second
  # and a third open before the first client's hello took the backend and
  # revoked the first nonce. Now the first open's session is reserved until
  # its client is admitted (or its grace passes, G5 below): later opens are
  # conversation_busy and the first nonce admits.
  test "F117/A2: opens before the first client's hello are busy; the first nonce admits" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    test = self()
    {_opener, spec} = holder_fakes(holders, test)

    {sessions, _} =
      start(
        opener: reusing_opener(holders, test),
        backend_spec: spec,
        retirable?: fn _ -> false end,
        reuse?: fn backend, _conversation, _params ->
          send(test, {:reuse?, backend})
          true
        end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    assert first["status"] == "opened", "expected session.open to succeed"
    [holder] = backends_of(sessions)

    # The second and the third open come before the first client's hello.
    for _ <- 1..2 do
      busy? =
        match?(
          %{
            "status" => "refused",
            "reason" => "conversation_busy",
            "detail" => %{"why" => "open"}
          },
          open(sessions, %{@params | "conversation" => "x"})
        )

      assert busy?, "a later open took a reserved session"
    end

    # Nobody asked the reserved holder to be reused; the first nonce admits.
    refute_received {:reuse?, _}
    assert backends_of(sessions) == [holder]
    assert map_size(:sys.get_state(sessions).digests) == 1

    client =
      start_supervised!(
        {Task,
         fn ->
           send(test, {:admitted, admit(sessions, first["nonce"])})
           receive(do: (:leave -> :ok))
         end},
        id: :client
      )

    epoch = first["source_epoch"]
    assert_receive {:admitted, {:ok, %{backend: ^holder, source_epoch: ^epoch}}}

    expected? =
      match?(
        %{"status" => "refused", "reason" => "conversation_busy"},
        open(sessions, %{@params | "conversation" => "x"})
      )

    assert expected?, "unexpected session.open result"

    # The client leaves: the next open is reused (one session drives a
    # backend, F117), and the client's nonce no longer reaches it.
    ref = Process.monitor(client)
    send(client, :leave)
    assert_receive {:DOWN, ^ref, :process, ^client, _}
    assert eventually(fn -> :sys.get_state(sessions).sessions[holder].clients == 0 end)
    fourth = open(sessions, %{@params | "conversation" => "x"})
    assert fourth["status"] == "opened", "expected session.open to succeed"
    assert_received {:reuse?, ^holder}
    assert backends_of(sessions) == [holder]
    assert admit(sessions, first["nonce"]) == :error

    # The reuse is reserved for its own opener too: a fifth open before the
    # fourth's hello is busy, and the fourth nonce admits.
    busy? =
      match?(
        %{"status" => "refused", "reason" => "conversation_busy"},
        open(sessions, %{@params | "conversation" => "x"})
      )

    assert busy?, "a later open took a reserved reuse"
    epoch = fourth["source_epoch"]
    assert {:ok, %{backend: ^holder, source_epoch: ^epoch}} = admit(sessions, fourth["nonce"])
  end

  test "F118: a reuse decided before an admission came and went is not committed; the open looks again" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    test = self()
    {_opener, spec} = holder_fakes(holders, test)

    {sessions, _} =
      start(
        opener: reusing_opener(holders, test),
        backend_spec: spec,
        retirable?: fn _ -> false end,
        handoff?: fn _backend, _conversation -> false end,
        # The barrier: the open's task has read the holder's facts and waits
        # for the test before it answers.
        reuse?: fn backend, _conversation, _params ->
          send(test, {:reuse_read, self(), backend})
          receive(do: ({:answer, answer} -> answer))
        end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [holder] = backends_of(sessions)
    # Its client came and left once (A2: until then the session is reserved).
    ^holder = visit(sessions, first)
    second = open_async(callers, sessions, %{@params | "conversation" => "x"})
    assert_receive {:reuse_read, worker, ^holder}, 2_000

    # Meanwhile the first open's client connects (it could switch the holder
    # to another conversation here) and leaves.
    client =
      start_supervised!(
        {Task,
         fn ->
           send(test, {:admitted, admit(sessions, first["nonce"])})
           receive(do: (:leave -> :ok))
         end},
        id: :client
      )

    assert_receive {:admitted, {:ok, %{backend: ^holder}}}
    ref = Process.monitor(client)
    send(client, :leave)
    assert_receive {:DOWN, ^ref, :process, ^client, _}
    assert eventually(fn -> :sys.get_state(sessions).sessions[holder].clients == 0 end)

    # The stale yes is not committed: the open asks the holder again, which
    # now says no (it shows another conversation), and nothing hands over.
    send(worker, {:answer, true})
    assert_receive {:reuse_read, again, ^holder}, 2_000
    send(again, {:answer, false})

    reply = Task.yield(second, 5_000)

    busy? =
      match?(
        {:ok, {:ok, %{"value" => %{"status" => "refused", "reason" => "conversation_busy"}}}},
        reply
      )

    assert busy?, "the second open was not refused with conversation_busy"

    # The first open's nonce still reaches the holder: nothing was rebound.
    assert {:ok, %{backend: ^holder}} = admit(sessions, first["nonce"])
  end

  # GA2 (GA-15): a retire check that answers `true` late, after a client
  # was admitted meanwhile, must not stop the backend under it.
  #
  # pass 89a admission lane (G5): this test had a client whose first hello
  # came after its open's grace, during the retire check. The grace now
  # ends an answered open's nonce when its client never came (the G5 test
  # below pins that), so the client here is one that joined, left, and
  # reconnects with its nonce during the check: the same late yes, the same
  # admission it must not undo.
  test "GA-15: a late retire yes after an admission leaves the backend alone" do
    test = self()

    {sessions, _} =
      start(
        # Long enough that the visit below comes within the open's grace.
        grace_ms: 600,
        retirable?: fn backend ->
          send(test, {:asked, self(), backend})
          receive(do: ({:answer, answer} -> answer))
        end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [backend] = backends_of(sessions)
    ref = Process.monitor(backend)
    ^backend = visit(sessions, first)
    assert_receive {:asked, checker, ^backend}, 2_000

    client =
      start_supervised!(
        {Task,
         fn ->
           send(test, {:admitted, admit(sessions, first["nonce"])})
           receive(do: (:leave -> :ok))
         end},
        id: :client
      )

    assert_receive {:admitted, {:ok, %{backend: ^backend}}}

    send(checker, {:answer, true})
    # The table consumed the late yes and did not act on it.
    assert eventually(fn -> :sys.get_state(sessions).checks == %{} end)
    refute_receive {:DOWN, ^ref, :process, ^backend, _}, 400
    assert Sessions.count(sessions) == 1
    assert {:ok, %{backend: ^backend}} = admit(sessions, first["nonce"])

    refute_receive {:asked, _, ^backend}, 2_500
    send(client, :leave)
  end

  # GA2 (GA-15): a reuse committed onto a holder whose retire check
  # unadmitted it meanwhile must not resurrect it: the open runs again
  # behind the stop, on a new backend.
  test "GA-15: a reuse held while the holder retires runs again behind the stop" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    test = self()
    {_opener, spec} = holder_fakes(holders, test)

    {sessions, backends} =
      start(
        opener: reusing_opener(holders, test),
        backend_spec: spec,
        grace_ms: 200,
        idle_check_ms: 200,
        reuse?: fn backend, _conversation, _params ->
          send(test, {:reuse_read, self(), backend})
          receive(do: ({:answer, answer} -> answer))
        end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [holder] = backends_of(sessions)
    _holder_ref = Process.monitor(holder)
    ^holder = visit(sessions, first)

    second = open_async(callers, sessions, %{@params | "conversation" => "x"}, 30_000)
    assert_receive {:reuse_read, worker, ^holder}, 2_000

    # While the reuse decision is held, the holder's grace expires and its
    # retire check unadmits it and queues its stop. The lane is busy with
    # the second open, so the stop runs right after it settles.
    assert eventually(fn -> :sys.get_state(sessions).digests == %{} end)

    send(worker, {:answer, true})

    new_nonce =
      case Task.yield(second, 5_000) do
        {:ok, {:ok, %{"value" => %{"status" => "opened", "nonce" => nonce}}}} -> nonce
        _other -> flunk("the second open did not answer opened with a nonce")
      end

    assert Sessions.count(sessions) == 1
    assert admit(sessions, first["nonce"]) == :error
    assert {:ok, %{backend: new_backend}} = admit(sessions, new_nonce)
    refute new_backend == holder
    assert DynamicSupervisor.count_children(backends).active == 1
  end

  test "F103: a holder that is not reusable is handed over (no work) as before" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    test = self()
    {_opener, spec} = holder_fakes(holders, test)

    {sessions, _} =
      start(
        opener: reusing_opener(holders, test),
        backend_spec: spec,
        retirable?: fn _ -> false end,
        reuse?: fn _backend, _conversation, _params -> false end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [old] = backends_of(sessions)
    ref = Process.monitor(old)
    ^old = visit(sessions, first)
    second = open(sessions, %{@params | "conversation" => "x"})
    assert second["status"] == "opened", "expected session.open to succeed"
    assert_receive {:DOWN, ^ref, :process, ^old, _}, 2_000
    assert admit(sessions, first["nonce"]) == :error
    assert {:ok, %{backend: new}} = admit(sessions, second["nonce"])
    refute new == old
  end

  # -- phase gate A (GA1) -----------------------------------------------------

  test "G1: at capacity the held conversation is reused or handed over; a new one is refused" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    reuse = start_supervised!({Agent, fn -> true end}, id: :reuse)
    test = self()
    {_opener, spec} = holder_fakes(holders, test)

    # Not retirable (a live run, or one waiting for an approval).
    {sessions, backends} =
      start(
        max_sessions: 1,
        opener: reusing_opener(holders, test),
        backend_spec: spec,
        retirable?: fn _ -> false end,
        reuse?: fn _backend, _conversation, _params -> Agent.get(reuse, & &1) end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [holder] = backends_of(sessions)
    ^holder = visit(sessions, first)

    # A reuse takes no slot.
    second = open(sessions, %{@params | "conversation" => "x"})
    assert second["status"] == "opened", "expected session.open to succeed"
    assert backends_of(sessions) == [holder]
    same_nonce? = second["nonce"] == first["nonce"]
    refute same_nonce?, "expected different session nonces"
    ^holder = visit(sessions, second)

    # Nor does a handoff: the holder goes, a new backend takes its slot.
    Agent.update(reuse, fn _ -> false end)
    ref = Process.monitor(holder)
    third = open(sessions, %{@params | "conversation" => "x"})
    assert third["status"] == "opened", "expected session.open to succeed"
    assert_receive {:DOWN, ^ref, :process, ^holder, _}, 2_000
    assert {:ok, %{backend: new}} = admit(sessions, third["nonce"])
    refute new == holder

    # A new conversation would start a second backend: refused, and its
    # creation discarded.
    expected? =
      match?(
        %{"status" => "refused", "reason" => "capacity_exceeded"},
        open(sessions, %{@params | "conversation" => "y"})
      )

    assert expected?, "unexpected session.open result"

    assert_receive {:discarded, _}
    assert DynamicSupervisor.count_children(backends).active == 1
  end

  test "a declined handoff still counts its holder against the session limit" do
    answers = start_supervised!({Agent, fn -> [] end}, id: :answers)
    next = fn -> Agent.get_and_update(answers, fn [answer | rest] -> {answer, rest} end) end
    session = held_session("x")
    Agent.update(answers, fn _ -> [{:ok, session}] end)

    # pass 89a capacity sweep: a holder that declines its handoff owns work,
    # so it is not retirable either (this test's start/1 default said it
    # was, which the sweep would now act on).
    {sessions, backends} =
      start(
        max_sessions: 1,
        opener: fn _, _ -> next.() end,
        handoff?: fn _, _ -> next.() end,
        retirable?: fn _ -> false end
      )

    params = %{@params | "conversation" => "x"}
    first = open(sessions, params)
    expected? = match?(%{"status" => "opened"}, first)
    assert expected?, "unexpected session.open result"
    [holder] = backends_of(sessions)
    ^holder = visit(sessions, first)
    Agent.update(answers, fn _ -> [{:held, holder, "x"}, true, false, {:ok, session}] end)
    expected? = match?(%{"reason" => "capacity_exceeded"}, open(sessions, params))
    assert expected?, "unexpected session.open result"
    assert_receive {:discarded, ^session}
    assert DynamicSupervisor.count_children(backends).active == 1
  end

  test "G1: two new opens at the limit give one session and one capacity_exceeded" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    {sessions, backends} = start(max_sessions: 1, opener: gated_opener(self()))

    a = open_async(callers, sessions, %{@params | "conversation" => "a"})
    assert_receive {:opening, "a", a_opener}, 2_000
    # Queued behind it, admitted to the lane at the limit.
    b = open_async(callers, sessions, %{@params | "conversation" => "b"})
    assert eventually(fn -> :queue.len(:sys.get_state(sessions).jobs) == 1 end)
    send(a_opener, :go)
    # GA5-OOS-a (OOS28/29/31/32): A's answer holds its session nonce, so it is
    # taken before any wait whose failure would list this mailbox.
    reply = Task.yield(a, 5_000)
    opened? = match?({:ok, {:ok, %{"value" => %{"status" => "opened"}}}}, reply)
    assert opened?, "A did not answer opened"
    assert_receive {:opening, "b", b_opener}, 2_000
    send(b_opener, :go)
    reply = Task.yield(b, 5_000)

    refused? =
      match?(
        {:ok, {:ok, %{"value" => %{"status" => "refused", "reason" => "capacity_exceeded"}}}},
        reply
      )

    assert refused?, "B was not refused with capacity_exceeded"

    assert Sessions.count(sessions) == 1
    assert DynamicSupervisor.count_children(backends).active == 1
  end

  test "G1: opens queued or running are bounded at twice the limit" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    {sessions, _} = start(max_sessions: 1, opener: gated_opener(self()))

    a = open_async(callers, sessions, %{@params | "conversation" => "a"})
    assert_receive {:opening, "a", a_opener}, 2_000
    b = open_async(callers, sessions, %{@params | "conversation" => "b"})
    assert eventually(fn -> :queue.len(:sys.get_state(sessions).jobs) == 1 end)

    # A third is refused at once, before any opener runs.
    third = open(sessions, %{@params | "conversation" => "c"})
    refused? = match?(%{"status" => "refused", "reason" => "capacity_exceeded"}, third)
    assert refused?, "the third open was not refused with capacity_exceeded"

    refute_received {:opening, "c", _}
    send(a_opener, :go)
    # GA5-OOS-a: A's nonce-bearing answer leaves the mailbox before the wait.
    reply = Task.yield(a, 5_000)
    opened? = match?({:ok, {:ok, %{"value" => %{"status" => "opened"}}}}, reply)
    assert opened?, "A did not answer opened"
    assert_receive {:opening, "b", b_opener}, 2_000
    send(b_opener, :go)
    reply = Task.yield(b, 5_000)
    refused? = match?({:ok, {:ok, %{"value" => %{"reason" => "capacity_exceeded"}}}}, reply)
    assert refused?, "B was not refused with capacity_exceeded"
  end

  test "G19: the backends supervisor's own limit is capacity_exceeded" do
    tasks = start_supervised!({Task.Supervisor, []}, id: :tasks)

    backends =
      start_supervised!(
        {DynamicSupervisor, strategy: :one_for_one, max_children: 1},
        id: :backends
      )

    # A backend the table no longer counts still takes the supervisor's slot.
    {:ok, _stray} = DynamicSupervisor.start_child(backends, fake_spec(nil, nil, nil, nil))
    test = self()

    sessions =
      start_supervised!(
        {Sessions,
         tasks: tasks,
         backends: backends,
         nonce: @lobby,
         source_epoch: Ecto.UUID.generate(),
         max_sessions: 2,
         opener: fn _params, _env -> {:ok, session_map()} end,
         backend_spec: &fake_spec/4,
         discard: fn session -> send(test, {:discarded, session}) end,
         env: %{}}
      )

    log =
      capture_log(fn ->
        expected? =
          match?(%{"status" => "refused", "reason" => "capacity_exceeded"}, open(sessions))

        assert expected?, "unexpected session.open result"
      end)

    logged? = log =~ "did not start"
    refute logged?, "unexpected session diagnostic"
    assert_receive {:discarded, _}
    assert Sessions.count(sessions) == 0
  end

  test "G2: an open that leaves while its handoff is decided stops nothing" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    looks = start_supervised!({Agent, fn -> 0 end}, id: :looks)
    test = self()
    {opener, spec} = holder_fakes(holders, test)

    # The open's first look says yes; the lane's decision waits for the test.
    {sessions, backends} =
      start(
        opener: opener,
        backend_spec: spec,
        retirable?: fn _ -> false end,
        handoff?: fn _backend, _conversation ->
          if Agent.get_and_update(looks, &{&1, &1 + 1}) == 0 do
            true
          else
            send(test, {:deciding, self()})
            receive(do: ({:answer, answer} -> answer))
          end
        end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    assert_receive {:opening, "x", _}
    [holder] = backends_of(sessions)
    ref = Process.monitor(holder)
    ^holder = visit(sessions, first)
    second = open_async(callers, sessions, %{@params | "conversation" => "x"})
    assert_receive {:opening, "x", _}, 2_000
    assert_receive {:deciding, decider}, 2_000

    # The open's caller goes while the decision runs; then the decision says yes.
    :ok = Task.Supervisor.terminate_child(callers, second.pid)
    assert eventually(fn -> :sys.get_state(sessions).callers == %{} end)
    send(decider, {:answer, true})

    # Not stopped: it admits its client again and its grace runs again.
    assert eventually(fn -> :sys.get_state(sessions).lane == nil end)
    refute_received {:DOWN, ^ref, :process, ^holder, _}

    idle? =
      match?(%{timer: {_timer, _token}, clients: 0}, :sys.get_state(sessions).sessions[holder])

    assert idle?, "expected an idle session with a timer"
    assert {:ok, %{backend: ^holder}} = admit(sessions, first["nonce"])
    refute_receive {:opening, "x", _}, 200
    assert DynamicSupervisor.count_children(backends).active == 1
  end

  test "G2: once the handoff's stop is decided, an open whose caller left still opens and keeps its backend" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    slow_first = start_supervised!({Agent, fn -> true end}, id: :slow_first)
    test = self()
    {held_opener, plain} = holder_fakes(holders, test)

    # The conversation exists before every open (nothing is created).
    opener = fn params, env ->
      case held_opener.(params, env) do
        {:ok, session} ->
          {:ok, Map.put(session, :created, %{project: false, conversation: false})}

        other ->
          other
      end
    end

    # The first backend of x stops slowly (its terminate/2 waits for `:go`).
    spec = fn session, params, epoch, words ->
      if Agent.get_and_update(slow_first, &{&1, false}),
        do: %{
          id: make_ref(),
          start: {__MODULE__, :start_slow_holder, [holders, test, session.conversation.name]},
          restart: :temporary,
          shutdown: :infinity
        },
        else: plain.(session, params, epoch, words)
    end

    {sessions, backends} =
      start(opener: opener, backend_spec: spec, retirable?: fn _ -> false end)

    first = open(sessions, %{@params | "conversation" => "x"})
    assert_receive {:opening, "x", _}
    [holder] = backends_of(sessions)
    ^holder = visit(sessions, first)
    second = open_async(callers, sessions, %{@params | "conversation" => "x"})
    assert_receive {:opening, "x", _}, 2_000
    # The stop is decided and under way; the open waits behind it.
    assert_receive {:terminating, ^holder}, 2_000
    :ok = Task.Supervisor.terminate_child(callers, second.pid)
    assert eventually(fn -> :sys.get_state(sessions).callers == %{} end)
    send(holder, :go)

    # The open runs anyway: the new backend is a session nobody is connected
    # to (its grace runs), the conversation's next drain owner.
    assert_receive {:opening, "x", _}, 2_000
    assert eventually(fn -> match?([pid] when pid != holder, backends_of(sessions)) end)
    [new] = backends_of(sessions)
    idle? = match?(%{clients: 0, timer: {_timer, _token}}, :sys.get_state(sessions).sessions[new])
    assert idle?, "expected an idle session with a timer"
    assert Agent.get(holders, & &1["x"]) == new
    refute_received {:discarded, _}
    assert DynamicSupervisor.count_children(backends).active == 1
  end

  # -- pass 89a admission lane ------------------------------------------------

  # F122: three clients reconnect to one conversation. B's reuse is decided
  # on a stale stamp (A's client came and left meanwhile), so B runs again
  # behind C; C reuses the session first. B, the earlier open that ran again,
  # must not revoke C's later nonce: B is refused, C's nonce admits.
  test "F122: in a three-way reconnect an earlier open never revokes a later nonce" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    looks = start_supervised!({Agent, fn -> 0 end}, id: :looks)
    test = self()
    {_opener, spec} = holder_fakes(holders, test)

    {sessions, _} =
      start(
        opener: reusing_opener(holders, test),
        backend_spec: spec,
        retirable?: fn _ -> false end,
        handoff?: fn _backend, _conversation -> false end,
        # The first look (B's) waits for the test; every later one says yes.
        reuse?: fn backend, _conversation, _params ->
          if Agent.get_and_update(looks, &{&1, &1 + 1}) == 0 do
            send(test, {:reuse_read, self(), backend})
            receive(do: ({:answer, answer} -> answer))
          else
            true
          end
        end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [holder] = backends_of(sessions)
    ^holder = visit(sessions, first)

    b = open_async(callers, sessions, %{@params | "conversation" => "x"})
    assert_receive {:reuse_read, worker, ^holder}, 2_000
    c = open_async(callers, sessions, %{@params | "conversation" => "x"})
    assert eventually(fn -> :queue.len(:sys.get_state(sessions).jobs) == 1 end)

    # A's client comes and leaves again: B's yes is stale and B runs again,
    # now behind C.
    ^holder = visit(sessions, first)
    send(worker, {:answer, true})

    c_nonce =
      case Task.yield(c, 5_000) do
        {:ok, {:ok, %{"value" => %{"status" => "opened", "nonce" => nonce}}}} -> nonce
        _other -> flunk("C did not answer opened")
      end

    busy? =
      match?(
        {:ok, {:ok, %{"value" => %{"status" => "refused", "reason" => "conversation_busy"}}}},
        Task.yield(b, 5_000)
      )

    assert busy?, "B, run again, was not refused with conversation_busy"
    assert backends_of(sessions) == [holder]
    assert admit(sessions, first["nonce"]) == :error
    assert {:ok, %{backend: ^holder}} = admit(sessions, c_nonce)
  end

  # G5: a reservation whose client never comes ends with its grace; the
  # session then is like any other nobody is connected to (here: reused).
  test "G5: an answered open nobody joins is reserved until its grace, then reusable" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    test = self()
    {_opener, spec} = holder_fakes(holders, test)

    {sessions, _} =
      start(
        opener: reusing_opener(holders, test),
        backend_spec: spec,
        grace_ms: 1_000,
        retirable?: fn backend ->
          send(test, {:retire_asked, backend})
          false
        end,
        reuse?: fn _backend, _conversation, _params -> true end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [holder] = backends_of(sessions)

    # Within the grace the session waits for its own client.
    busy? =
      match?(
        %{"status" => "refused", "reason" => "conversation_busy"},
        open(sessions, %{@params | "conversation" => "x"})
      )

    assert busy?, "a later open took a reserved session"
    refute_received {:retire_asked, _}

    # The grace passes (the retirement check is its barrier): not retirable,
    # so it stays, but no longer reserved, and the nonce nobody used admits
    # nobody, before any other open came.
    assert_receive {:retire_asked, ^holder}, 3_000
    assert admit(sessions, first["nonce"]) == :error
    assert Process.alive?(holder)
    assert backends_of(sessions) == [holder]

    # The next open reuses it, with its own nonce.
    second = open(sessions, %{@params | "conversation" => "x"})
    assert second["status"] == "opened", "expected session.open to succeed"
    assert backends_of(sessions) == [holder]
    assert admit(sessions, first["nonce"]) == :error
    assert {:ok, %{backend: ^holder}} = admit(sessions, second["nonce"])
  end

  # G5 (the abandoned reuse): a client that joined keeps its nonce past its
  # grace while the backend stays (it may reconnect). A reuse whose client
  # never comes loses its nonce at its grace, before any replacement, while
  # the backend (kept: not retirable, a live run in real life) stays
  # reusable with the next open's nonce.
  test "G5: an abandoned reuse loses its nonce at its grace; the kept backend is reused again" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    test = self()
    {_opener, spec} = holder_fakes(holders, test)

    {sessions, _} =
      start(
        opener: reusing_opener(holders, test),
        backend_spec: spec,
        grace_ms: 300,
        idle_check_ms: 60_000,
        retirable?: fn backend ->
          send(test, {:retire_asked, backend})
          false
        end,
        reuse?: fn _backend, _conversation, _params -> true end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [holder] = backends_of(sessions)
    ^holder = visit(sessions, first)

    # The joined client's grace passes; it reconnects with its own nonce.
    assert_receive {:retire_asked, ^holder}, 3_000
    ^holder = visit(sessions, first)

    # The reuse: its client never comes.
    second = open(sessions, %{@params | "conversation" => "x"})
    assert second["status"] == "opened", "expected session.open to succeed"
    assert admit(sessions, first["nonce"]) == :error
    reserved = :sys.get_state(sessions).sessions[holder]
    assert reserved.awaiting

    # Its grace passes: the reservation and the nonce end; nothing replaced
    # it, the backend stays.
    assert eventually(fn -> not :sys.get_state(sessions).sessions[holder].awaiting end)
    assert admit(sessions, second["nonce"]) == :error
    assert Process.alive?(holder)
    assert backends_of(sessions) == [holder]
    refute :sys.get_state(sessions).sessions[holder].key == reserved.key

    # Still reusable: the next open binds its own nonce.
    third = open(sessions, %{@params | "conversation" => "x"})
    assert third["status"] == "opened", "expected session.open to succeed"
    assert backends_of(sessions) == [holder]
    assert {:ok, %{backend: ^holder}} = admit(sessions, third["nonce"])
    assert admit(sessions, second["nonce"]) == :error
  end

  # Capacity sweep: at the limit an open asks the sessions nobody is
  # connected to, oldest first, whether one may retire; the first yes is
  # stopped and the open takes its slot. A session with work (no) and a
  # reserved one (never asked) stay.
  test "capacity: at the limit the oldest retirable idle session gives its slot" do
    busy = start_supervised!({Agent, fn -> MapSet.new() end}, id: :busy)
    test = self()

    {sessions, backends} =
      start(
        max_sessions: 3,
        retirable?: fn backend ->
          send(test, {:retire_asked, backend})
          not MapSet.member?(Agent.get(busy, & &1), backend)
        end
      )

    a = open(sessions)
    [a_backend] = backends_of(sessions)
    ^a_backend = visit(sessions, a)
    b = open(sessions)
    [b_backend] = backends_of(sessions) -- [a_backend]
    ^b_backend = visit(sessions, b)
    # C is answered and its client has not come yet (reserved).
    _c = open(sessions)
    [c_backend] = backends_of(sessions) -- [a_backend, b_backend]

    # A, the oldest, has a live run: it says no; B says yes and goes.
    Agent.update(busy, &MapSet.put(&1, a_backend))
    b_ref = Process.monitor(b_backend)
    d = open(sessions)
    assert d["status"] == "opened", "expected session.open to succeed"
    assert_received {:retire_asked, ^a_backend}
    assert_received {:retire_asked, ^b_backend}
    refute_received {:retire_asked, ^c_backend}
    # The first run's creation went; the run behind the stop made its own.
    assert_received {:discarded, _}
    assert_receive {:DOWN, ^b_ref, :process, ^b_backend, _}, 2_000
    assert admit(sessions, b["nonce"]) == :error
    assert Process.alive?(a_backend) and Process.alive?(c_backend)
    assert eventually(fn -> Sessions.count(sessions) == 3 end)
    assert DynamicSupervisor.count_children(backends).active == 3

    # Nothing else may retire: the next new open is refused, nothing stops.
    [d_backend] = backends_of(sessions) -- [a_backend, c_backend]
    ^d_backend = visit(sessions, d)
    Agent.update(busy, &MapSet.put(&1, d_backend))

    refused? =
      match?(%{"status" => "refused", "reason" => "capacity_exceeded"}, open(sessions))

    assert refused?, "expected capacity_exceeded"
    assert_receive {:discarded, _}
    assert DynamicSupervisor.count_children(backends).active == 3
  end

  # Gate C round 3 (E30): the sweep's yes is read before the stop; asked
  # again in its own callback (`stop_fence`), the backend has work by then.
  # It stays, admitting with its nonce, and the open does not count its
  # slot: capacity_exceeded, nothing stopped.
  test "capacity: a sweep's stop the backend's fence keeps frees no slot" do
    keep = start_supervised!({Agent, fn -> MapSet.new() end}, id: :keep)
    test = self()

    {sessions, backends} =
      start(
        max_sessions: 2,
        retirable?: fn _backend -> true end,
        stop_fence: fn backend, kind ->
          send(test, {:fenced, backend, kind})
          if MapSet.member?(Agent.get(keep, & &1), backend), do: :kept, else: :ok
        end
      )

    a = open(sessions)
    [a_backend] = backends_of(sessions)
    ^a_backend = visit(sessions, a)
    b = open(sessions)
    [b_backend] = backends_of(sessions) -- [a_backend]
    ^b_backend = visit(sessions, b)
    Agent.update(keep, &(&1 |> MapSet.put(a_backend) |> MapSet.put(b_backend)))
    a_ref = Process.monitor(a_backend)

    refused? =
      match?(%{"status" => "refused", "reason" => "capacity_exceeded"}, open(sessions))

    assert refused?, "expected capacity_exceeded"
    assert_received {:fenced, ^a_backend, :retire}
    refute_received {:fenced, ^b_backend, _}
    refute_received {:DOWN, ^a_ref, :process, ^a_backend, _}
    assert DynamicSupervisor.count_children(backends).active == 2
    assert Sessions.count(sessions) == 2
    assert {:ok, %{backend: ^a_backend}} = admit(sessions, a["nonce"])
  end

  # Capacity sweep, the race: the open's sweep and the slot's own grace
  # check ask the same idle session at once, and the grace check's yes comes
  # first, queueing that session's stop behind the running open. The open's
  # yes then runs it again right behind that stop (not before it, where the
  # slot is still taken and it would answer capacity_exceeded), and it takes
  # the freed slot. A live session (it says no) and a reserved one (never
  # asked) are not stopped.
  test "capacity: a grace check and the sweep both say yes; the open runs behind the stop" do
    busy = start_supervised!({Agent, fn -> MapSet.new() end}, id: :busy)
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    test = self()

    {sessions, backends} =
      start(
        max_sessions: 3,
        grace_ms: 60_000,
        idle_check_ms: 60_000,
        retirable?: fn backend ->
          send(test, {:retire_asked, self(), backend})

          if MapSet.member?(Agent.get(busy, & &1), backend),
            do: false,
            else: receive(do: ({:answer, answer} -> answer))
        end
      )

    live = open(sessions)
    [live_backend] = backends_of(sessions)
    ^live_backend = visit(sessions, live)
    Agent.update(busy, &MapSet.put(&1, live_backend))
    idle = open(sessions)
    [idle_backend] = backends_of(sessions) -- [live_backend]
    ^idle_backend = visit(sessions, idle)
    _reserved = open(sessions)
    [reserved_backend] = backends_of(sessions) -- [live_backend, idle_backend]
    refs = Map.new([live_backend, idle_backend, reserved_backend], &{&1, Process.monitor(&1)})

    # The new open finds every slot taken: its sweep asks the live session
    # (no), then the idle one, and waits.
    opening = open_async(callers, sessions, @params)
    assert_receive {:retire_asked, _sweeper, ^live_backend}, 2_000
    assert_receive {:retire_asked, sweeper, ^idle_backend}, 2_000

    # Meanwhile the idle session's own grace ends: its check says yes first,
    # and its stop waits behind the running open.
    %{timer: {_timer, token}} = :sys.get_state(sessions).sessions[idle_backend]
    send(sessions, {:retire, idle_backend, token})
    assert_receive {:retire_asked, checker, ^idle_backend}, 2_000
    send(checker, {:answer, true})
    assert eventually(fn -> :queue.len(:sys.get_state(sessions).jobs) == 1 end)
    assert admit(sessions, idle["nonce"]) == :error

    # The sweep's yes: the open waits for that stop, then takes the slot.
    send(sweeper, {:answer, true})

    opened? =
      match?(
        {:ok, {:ok, %{"value" => %{"status" => "opened"}}}},
        Task.yield(opening, 5_000)
      )

    assert opened?, "the open behind the decided stop did not open"
    idle_ref = refs[idle_backend]
    assert_receive {:DOWN, ^idle_ref, :process, ^idle_backend, _}, 2_000
    live_ref = refs[live_backend]
    reserved_ref = refs[reserved_backend]
    refute_received {:DOWN, ^live_ref, _, _, _}
    refute_received {:DOWN, ^reserved_ref, _, _, _}
    refute_received {:retire_asked, _, ^reserved_backend}
    assert eventually(fn -> Sessions.count(sessions) == 3 end)
    assert DynamicSupervisor.count_children(backends).active == 3
  end

  # E35, in the table: an open that names no conversation (`skip_held`)
  # whose pick's reuse went stale (an admission came and went) never pins
  # that conversation, as a named open does (F118): it runs again as it
  # came, so its scan decides anew and an older free conversation is opened
  # rather than a conversation_busy.
  test "E35: an implicit open whose stale reuse is voided looks again instead of pinning" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    test = self()
    {_opener, spec} = holder_fakes(holders, test)

    # "latest" names "x" (held) until "x" is taken by a client; the scan
    # then picks "y", which nobody holds.
    picks = start_supervised!({Agent, fn -> "x" end}, id: :picks)

    opener = fn params, _env ->
      send(test, {:opening, params["conversation"], self()})

      name =
        if params["conversation"] == "latest",
          do: Agent.get(picks, & &1),
          else: params["conversation"]

      session = put_in(held_session(name), [:conversation, :id], name)

      case Agent.get(holders, &Map.get(&1, name)) do
        pid when is_pid(pid) -> {:held, pid, name, session}
        nil -> {:ok, session}
      end
    end

    {sessions, _} =
      start(
        opener: opener,
        backend_spec: spec,
        retirable?: fn _ -> false end,
        handoff?: fn _backend, _conversation -> false end,
        reuse?: fn backend, _conversation, _params ->
          send(test, {:reuse_read, self(), backend})
          receive(do: ({:answer, answer} -> answer))
        end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [holder] = backends_of(sessions)
    ^holder = visit(sessions, first)
    assert_receive {:opening, "x", _}

    implicit =
      open_async(
        callers,
        sessions,
        Map.put(%{@params | "conversation" => "latest"}, "skip_held", true)
      )

    assert_receive {:opening, "latest", _}, 2_000
    assert_receive {:reuse_read, worker, ^holder}, 2_000

    # A client of "x" comes and goes: the yes is stale. From now on the
    # scan would pass "x" over (its holder is busy again in real life).
    ^holder = visit(sessions, first)
    Agent.update(picks, fn _ -> "y" end)
    send(worker, {:answer, true})

    reply = Task.yield(implicit, 5_000)
    assert_received {:opening, "latest", _}
    refute_received {:opening, "x", _}

    opened_y? =
      match?(
        {:ok, {:ok, %{"value" => %{"status" => "opened", "conversation_id" => "y"}}}},
        reply
      )

    assert opened_y?, "the implicit open did not open the free conversation"
    assert {:ok, %{backend: ^holder}} = admit(sessions, first["nonce"])
  end

  # E35, a declined handoff (the implicit variant of F112): an open that
  # names no conversation picks "x", whose idle holder may hand over at the
  # open's first look. Before the table takes that yes, the holder's client
  # comes back (it starts a !cmd in real life) and leaves, so the lane's
  # look at the commit declines. The open never pins "x" (a named open's
  # F107): it scans again from the newest, passes "x" over and opens the
  # older free "y"; "x" keeps its holder, its work and its nonce.
  test "E35: an implicit open whose handoff is declined at the commit looks again" do
    holders = start_supervised!({Agent, fn -> %{} end}, id: :holders)
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    answers = start_supervised!({Agent, fn -> [:gate, false, false] end}, id: :answers)
    picks = start_supervised!({Agent, fn -> "x" end}, id: :picks)
    test = self()
    {_opener, spec} = holder_fakes(holders, test)

    opener = fn params, _env ->
      send(test, {:opening, params["conversation"], self()})

      name =
        if params["conversation"] == "latest",
          do: Agent.get(picks, & &1),
          else: params["conversation"]

      case Agent.get(holders, &Map.get(&1, name)) do
        pid when is_pid(pid) -> {:held, pid, name}
        nil -> {:ok, put_in(held_session(name), [:conversation, :id], name)}
      end
    end

    {sessions, backends} =
      start(
        opener: opener,
        backend_spec: spec,
        retirable?: fn _ -> false end,
        handoff?: fn backend, conversation ->
          send(test, {:handoff?, self(), backend, conversation})

          case Agent.get_and_update(answers, fn [answer | rest] -> {answer, rest} end) do
            :gate -> receive(do: ({:answer, answer} -> answer))
            answer -> answer
          end
        end
      )

    first = open(sessions, %{@params | "conversation" => "x"})
    [holder] = backends_of(sessions)
    ^holder = visit(sessions, first)
    assert_receive {:opening, "x", _}

    implicit =
      open_async(
        callers,
        sessions,
        Map.put(%{@params | "conversation" => "latest"}, "skip_held", true)
      )

    assert_receive {:opening, "latest", _}, 2_000
    assert_receive {:handoff?, worker, ^holder, "x"}, 2_000

    # The holder's client comes back and leaves (with work of its own); the
    # scan passes "x" over from now on.
    ^holder = visit(sessions, first)
    Agent.update(picks, fn _ -> "y" end)
    send(worker, {:answer, true})

    reply = Task.yield(implicit, 5_000)
    # The lane's look at the commit said no.
    assert_received {:handoff?, _lane, ^holder, "x"}
    assert_received {:opening, "latest", _}
    refute_received {:opening, "x", _}

    opened_y? =
      match?(
        {:ok, {:ok, %{"value" => %{"status" => "opened", "conversation_id" => "y"}}}},
        reply
      )

    assert opened_y?, "the implicit open did not open the older free conversation"
    # "x" stays with its holder, which was never stopped and admits its client.
    assert Agent.get(holders, & &1["x"]) == holder
    assert {:ok, %{backend: ^holder}} = admit(sessions, first["nonce"])
    assert DynamicSupervisor.count_children(backends).active == 2
  end

  # Capacity, an open queued ahead of a decided retirement: at the limit the
  # lane is busy with another job when a new open is queued; then the only
  # idle session's own grace check says yes, so its stop is queued behind
  # that open. When the open starts, the session admits nobody (no sweep
  # candidate) but still holds its slot: the open runs again right behind
  # that stop instead of answering capacity_exceeded, its backend starts
  # only once the retiring one is gone, and nobody else is asked or stopped.
  test "capacity: an open queued ahead of a decided retirement runs behind its stop" do
    busy = start_supervised!({Agent, fn -> MapSet.new() end}, id: :busy)
    watched = start_supervised!({Agent, fn -> nil end}, id: :watched)
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    test = self()

    {sessions, backends} =
      start(
        max_sessions: 2,
        grace_ms: 60_000,
        idle_check_ms: 60_000,
        opener: fn params, _env ->
          if params["conversation"] == "hold" do
            send(test, {:holding, self()})
            receive(do: (:go -> {:error, :conversation_not_found, nil}))
          else
            {:ok, session_map()}
          end
        end,
        backend_spec: fn session, params, epoch, words ->
          with pid when is_pid(pid) <- Agent.get(watched, & &1),
               do: send(test, {:starting, Process.alive?(pid)})

          fake_spec(session, params, epoch, words)
        end,
        retirable?: fn backend ->
          send(test, {:retire_asked, self(), backend})

          if MapSet.member?(Agent.get(busy, & &1), backend),
            do: false,
            else: receive(do: ({:answer, answer} -> answer))
        end
      )

    live = open(sessions)
    [live_backend] = backends_of(sessions)
    ^live_backend = visit(sessions, live)
    Agent.update(busy, &MapSet.put(&1, live_backend))
    idle = open(sessions)
    [idle_backend] = backends_of(sessions) -- [live_backend]
    ^idle_backend = visit(sessions, idle)
    Agent.update(watched, fn _ -> idle_backend end)
    idle_ref = Process.monitor(idle_backend)
    live_ref = Process.monitor(live_backend)

    # Another job holds the lane; the new open waits behind it.
    holding = open_async(callers, sessions, %{@params | "conversation" => "hold"})
    assert_receive {:holding, gate}, 2_000
    opening = open_async(callers, sessions, @params)
    assert eventually(fn -> :queue.len(:sys.get_state(sessions).jobs) == 1 end)

    # The idle session's grace check says yes first: its stop is queued
    # behind the waiting open, and it admits nobody from now on.
    %{timer: {_timer, token}} = :sys.get_state(sessions).sessions[idle_backend]
    send(sessions, {:retire, idle_backend, token})
    assert_receive {:retire_asked, checker, ^idle_backend}, 2_000
    send(checker, {:answer, true})
    assert eventually(fn -> :queue.len(:sys.get_state(sessions).jobs) == 2 end)
    assert admit(sessions, idle["nonce"]) == :error

    send(gate, :go)

    held_refused? =
      match?(
        {:ok, {:ok, %{"value" => %{"reason" => "conversation_not_found"}}}},
        Task.yield(holding, 5_000)
      )

    assert held_refused?, "the job holding the lane did not end"

    opened? =
      match?(
        {:ok, {:ok, %{"value" => %{"status" => "opened"}}}},
        Task.yield(opening, 5_000)
      )

    assert opened?, "the open queued ahead of a decided stop was refused"
    # Its backend started once the retiring one was gone, never before.
    assert_receive {:starting, false}, 2_000
    refute_received {:starting, true}
    assert_receive {:DOWN, ^idle_ref, :process, ^idle_backend, _}, 2_000
    refute_received {:DOWN, ^live_ref, _, _, _}
    refute_received {:retire_asked, _, ^live_backend}
    assert eventually(fn -> Sessions.count(sessions) == 2 end)
    assert DynamicSupervisor.count_children(backends).active == 2
  end

  # G6/T4-F6: the table answers at least 1 ms before the request's own
  # timeout (a quarter of it, at most 250 ms), so even a 1-3 ms request
  # hears a typed refusal first rather than a transport timeout.
  test "G6: the open's answer comes at least 1 ms before its request's timeout" do
    for {timeout, within} <- [
          {1, 0},
          {2, 1},
          {3, 2},
          {4, 3},
          {8, 6},
          {1_000, 750},
          {2_000, 1_750},
          {600_000, 599_750}
        ] do
      assert Sessions.answer_within(timeout) == within
    end

    assert Sessions.answer_within(0) == 0
    assert Sessions.answer_within(nil) == 0
  end

  test "max_connections leaves room for a lobby and a session connection each" do
    assert Sessions.max_connections(Sessions.default_max_sessions()) == 2 * 32 + 16
  end

  # Gate C (OOS05): `quiesce/2`'s workers are linked to its caller (the
  # serve's close). A raise inside one (here a backends supervisor whose
  # children are not a list) is its answer, never the caller's end through
  # the link.
  test "OOS05: a raise inside quiesce's worker is a timeout; the caller lives on" do
    answering = fn reply ->
      fn ->
        loop = fn loop ->
          receive do
            {:"$gen_call", from, _request} ->
              GenServer.reply(from, reply.())
              loop.(loop)
          end
        end

        loop.(loop)
      end
    end

    backends = start_supervised!({Task, answering.(fn -> :not_a_list end)}, id: :fake_backends)
    table = start_supervised!({Task, answering.(fn -> backends end)}, id: :fake_table)
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)

    log =
      capture_log(fn ->
        caller = Task.Supervisor.async_nolink(callers, fn -> Sessions.quiesce(table, 2_000) end)
        send(self(), {:answer, Task.yield(caller, 5_000) || Task.shutdown(caller, :brutal_kill)})
      end)

    assert_received {:answer, answer}
    answered? = answer == {:ok, {:error, :timeout}}
    assert answered?, "the caller ended without answering {:error, :timeout}"
    assert log =~ "its sessions could not be listed"
  end

  # Gate C (Service.terminate): the clients' stop got 5 s of the Service's
  # own 5 s shutdown, so a client that does not stop ended the Service
  # before it removed its socket. Now the clients (then the desktop watch)
  # get `terminate_ms/0` of it and are killed past it; the socket goes.
  test "Service.terminate: clients that do not stop are killed in time and the socket is removed" do
    assert Service.terminate_ms() < Service.shutdown_ms()
    assert Service.child_spec([]).shutdown == Service.shutdown_ms()

    backend = start_supervised!({Agent, fn -> :backend end}, id: :fake_backend)

    dir =
      Path.join(
        "/tmp",
        "p89t-#{:os.getpid()}-#{Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)}"
      )

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "s")

    service =
      start_supervised!(
        {Service,
         socket_path: path, nonce: @lobby, source_epoch: Ecto.UUID.generate(), backend: backend},
        id: :service
      )

    test = self()

    stuck = fn ->
      Process.flag(:trap_exit, true)
      send(test, {:stuck, self()})
      receive(do: (:ncode_test_never -> :ok))
    end

    clients = :sys.get_state(service).clients

    {:ok, _} =
      DynamicSupervisor.start_child(clients, %{
        id: :stuck,
        start: {Task, :start_link, [stuck]},
        restart: :temporary,
        shutdown: :infinity
      })

    assert_receive {:stuck, client}, 2_000
    on_exit(fn -> Process.exit(client, :kill) end)
    assert File.exists?(path)
    clients_ref = Process.monitor(clients)

    started = System.monotonic_time(:millisecond)
    assert :ok = stop_supervised(:service)
    elapsed = System.monotonic_time(:millisecond) - started

    refute File.exists?(path), "the socket was left behind"
    assert elapsed < Service.shutdown_ms(), "the Service outlived its shutdown"
    assert_receive {:DOWN, ^clients_ref, :process, ^clients, _}, 1_000
  end
end
