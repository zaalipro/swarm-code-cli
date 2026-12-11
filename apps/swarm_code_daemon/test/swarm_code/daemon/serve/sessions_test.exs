defmodule SwarmCode.Daemon.Serve.SessionsTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias SwarmCode.Daemon.Serve.Sessions
  alias SwarmCode.Daemon.Service
  alias SwarmCode.Protocol.{Scope, ServiceRequest}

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
             retirable?: fn _backend -> true end
           ],
           extra
         )}
      )

    {sessions, backends}
  end

  defp request(params, timeout_ms),
    do: %ServiceRequest{operation: :session_open, params: params, timeout_ms: timeout_ms}

  defp open(sessions, params \\ @params) do
    assert {:ok, %{"op" => "result", "response_kind" => "session", "value" => value}} =
             GenServer.call(
               sessions,
               {:service_request, Ecto.UUID.generate(), @global, request(params, 5_000)}
             )

    value
  end

  # An open from a supervised caller (the connection's worker in real life).
  defp open_async(callers, sessions, params, timeout_ms \\ 5_000) do
    Task.Supervisor.async_nolink(callers, fn ->
      GenServer.call(
        sessions,
        {:service_request, Ecto.UUID.generate(), @global, request(params, timeout_ms)},
        10_000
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
    assert value["status"] == "opened"
    assert Map.has_key?(value, "settings_mode")
    assert byte_size(value["nonce"]) == 43
    assert {:ok, _} = Ecto.UUID.cast(value["source_epoch"])
    assert {:ok, binding} = Sessions.admit(sessions, value["nonce"])
    assert binding.source_epoch == value["source_epoch"]
    assert binding.capabilities == Service.default_capabilities()
    assert binding.backend != sessions

    assert {:ok, %{backend: ^sessions, capabilities: [:session]}} =
             Sessions.admit(sessions, @lobby)

    assert Sessions.admit(sessions, String.duplicate("X", 43)) == :error
    other = open(sessions)
    refute other["nonce"] == value["nonce"]
    refute other["source_epoch"] == value["source_epoch"]
  end

  test "a refusal starts no backend" do
    detail = %{"count" => 2, "matches" => []}
    {sessions, _} = start(opener: fn _p, _e -> {:error, :conversation_ambiguous, detail} end)

    assert %{"status" => "refused", "reason" => "conversation_ambiguous", "detail" => ^detail} =
             open(sessions)

    assert Sessions.count(sessions) == 0
  end

  test "the new refusals keep their words" do
    for {reason, detail} <- [
          {:conversation_busy, %{"why" => "open"}},
          {:effort_conflict, %{"effort" => "high"}}
        ] do
      {sessions, _} = start(opener: fn _p, _e -> {:error, reason, detail} end)
      word = Atom.to_string(reason)
      assert %{"status" => "refused", "reason" => ^word, "detail" => ^detail} = open(sessions)
      stop_supervised!(Sessions)
      stop_supervised!(:backends)
      stop_supervised!(:tasks)
    end
  end

  test "past the limit a session.open is refused" do
    {sessions, _} = start(max_sessions: 1)
    assert open(sessions)["status"] == "opened"
    assert %{"status" => "refused", "reason" => "capacity_exceeded"} = open(sessions)
  end

  test "an opener that crashes is refused, logs no secret, and the table keeps working" do
    {sessions, _} =
      start(opener: fn _p, _e -> raise "boom #{@canary}" end, env: %{"OPENAI_API_KEY" => @canary})

    log =
      capture_log(fn ->
        assert %{"status" => "refused", "reason" => "session_unavailable"} = open(sessions)
      end)

    refute log =~ @canary
    assert Sessions.count(sessions) == 0
    assert {:ok, _} = Sessions.admit(sessions, @lobby)
  end

  test "only the provider env is kept, and the status redacts it" do
    {sessions, _} =
      start(env: %{"OPENAI_API_KEY" => @canary, "HOME" => "/h", "AWS_SECRET" => "x"})

    assert :sys.get_state(sessions).env == %{"OPENAI_API_KEY" => @canary}
    {:status, _pid, _module, items} = :sys.get_status(sessions)
    refute inspect(items, limit: :infinity, printable_limit: :infinity) =~ @canary
  end

  test "opens run one at a time, in order" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    {sessions, _} = start(opener: gated_opener(self()))

    first = open_async(callers, sessions, %{@params | "conversation" => "a"})
    assert_receive {:opening, "a", a}, 2_000
    second = open_async(callers, sessions, %{@params | "conversation" => "b"})
    refute_receive {:opening, "b", _}, 200
    send(a, :go)
    assert {:ok, {:ok, %{"value" => %{"status" => "opened"}}}} = Task.yield(first, 5_000)
    assert_receive {:opening, "b", b}, 2_000
    send(b, :go)
    assert {:ok, {:ok, %{"value" => %{"status" => "opened"}}}} = Task.yield(second, 5_000)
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

  test "an open that ends past its deadline is refused and rolled back" do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    test = self()

    opener = fn _params, _env ->
      started = System.monotonic_time(:millisecond)
      send(test, :opening)
      # Poll until the request's 50 ms deadline is surely behind us.
      wait = fn wait ->
        if System.monotonic_time(:millisecond) - started < 150,
          do: receive(after: (20 -> wait.(wait))),
          else: :ok
      end

      wait.(wait)
      {:ok, session_map()}
    end

    {sessions, backends} = start(opener: opener)
    task = open_async(callers, sessions, @params, 50)
    assert_receive :opening, 2_000

    assert {:ok, {:ok, %{"value" => %{"status" => "refused", "reason" => "session_unavailable"}}}} =
             Task.yield(task, 5_000)

    assert_receive {:discarded, _}, 2_000
    assert eventually(fn -> DynamicSupervisor.count_children(backends).active == 0 end)
  end

  test "a session nobody joins retires after its grace" do
    {sessions, _} = start(grace_ms: 10)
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
           send(test, {:admitted, Sessions.admit(sessions, value["nonce"])})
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
        grace_ms: 10,
        idle_check_ms: 10,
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

    assert {:ok, %{"response_kind" => "run_pending", "value" => %{"pending" => true}}} =
             ask.(known)

    assert {:ok, %{"value" => %{"pending" => false}}} = ask.(Ecto.UUID.generate())
  end

  test "admit answers :error for a nil or malformed nonce without asking, and within its bound" do
    {sessions, _} = start()
    # A suspended table answers nothing: a malformed nonce must not reach it.
    :ok = :sys.suspend(sessions)

    for nonce <- [nil, 42, "short", String.duplicate("*", 43), @lobby <> "L"] do
      assert Sessions.admit(sessions, nonce) == :error
    end

    # A well-formed nonce the table cannot answer in time is `:error` after 1_000 ms.
    started = System.monotonic_time(:millisecond)
    assert Sessions.admit(sessions, @lobby) == :error
    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed >= 1_000 and elapsed < 2_500
    :ok = :sys.resume(sessions)
    assert {:ok, %{capabilities: [:session]}} = Sessions.admit(sessions, @lobby)

    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}
    assert Sessions.admit(dead, @lobby) == :error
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

    assert %{
             "status" => "refused",
             "reason" => "conversation_busy",
             "detail" => %{"why" => "queued"}
           } = open(sessions)

    assert_receive {:discarded, %{conversation: _}}, 2_000
    assert DynamicSupervisor.count_children(backends).active == 0
    assert Sessions.count(sessions) == 0
  end

  test "an opener's unknown refusal is session_unavailable, without its detail" do
    {sessions, _} = start(opener: fn _p, _e -> {:error, :no_such_word, %{"path" => "/p"}} end)

    assert %{"status" => "refused", "reason" => "session_unavailable", "detail" => nil} =
             open(sessions)
  end

  test "max_connections leaves room for a lobby and a session connection each" do
    assert Sessions.max_connections(Sessions.default_max_sessions()) == 2 * 32 + 16
  end
end
