defmodule SwarmCode.Daemon.Serve.ClaimTest do
  # pass 89a fix round 1 (F18): the conversation claim of `ncode serve` on the
  # real paths: `Serve.Claim` in `SwarmCode.Domain.Registry`, the persisted
  # backend's claim at init and at a switch, its queue drains, `retirable?/2`,
  # `SessionConfiguration.prepare_shared/2` and the sessions table with the
  # real opener and backend. A fixture database under the tmp dir; nothing
  # reaches a provider.
  use ExUnit.Case, async: false

  alias SwarmCode.Daemon.Serve.{Claim, Sessions}
  alias SwarmCode.Daemon.Service.PersistedBackend, as: Backend
  alias SwarmCode.Daemon.Service.{CommandLedger, LiveRuns, QueueRecovery, QueueState}
  alias SwarmCode.Daemon.Service.RequestRouter
  alias SwarmCode.Daemon.Service.SessionConfiguration
  alias SwarmCode.Daemon.Service.SessionSelection
  alias SwarmCode.Domain.{Cache, Conversations, Engine, Providers, Repo}
  alias SwarmCode.Domain.Conversations.{Conversation, Message}
  alias SwarmCode.Protocol.{Scope, ServiceRequest}
  alias SwarmCode.Test.{C020Backend, RunReaper}

  import Ecto.Query, only: [from: 2]

  @global %Scope{kind: :global, id: nil, generation: 0}
  @lobby String.duplicate("L", 43)

  setup do
    world = C020Backend.setup_world("claim89a", mode: "read_only")
    # GA5-T1: stopped before the fixture Repo (reverse start order), so the
    # test's runs end while their Repo is up; an on_exit would run after it.
    start_supervised!(RunReaper)

    # The project as `SessionSelection` (and so the serve's opener) keys it: its real root.
    {:ok, opened} = SessionSelection.open(world.root, conversation: :new)
    SessionConfiguration.clear_override()
    SessionConfiguration.clear_env_effort()

    on_exit(fn ->
      SessionConfiguration.clear_override()
      SessionConfiguration.clear_env_effort()
    end)

    backends = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :backends)
    %{world: world, project: opened.project, x: opened.conversation, backends: backends}
  end

  defp conversation!(c) do
    {:ok, conversation} = Conversations.create(c.project.id)
    conversation
  end

  defp backend_spec(c, conversation, extra) do
    opts =
      Keyword.merge(
        [
          mode: :persisted,
          repo: Repo,
          project_root: c.world.root,
          project_id: c.project.id,
          conversation_id: conversation.id,
          source_epoch: Ecto.UUID.generate(),
          claim_conversation: true
        ],
        extra
      )

    %{id: make_ref(), start: {Backend, :start_link, [opts]}, restart: :temporary}
  end

  defp start_backend(c, conversation, extra \\ []) do
    case DynamicSupervisor.start_child(c.backends, backend_spec(c, conversation, extra)) do
      {:ok, pid} -> {:ok, C020Backend.settle_slash_extras(pid)}
      other -> other
    end
  end

  defp call(backend, operation, params, scope \\ @global) do
    case GenServer.call(
           backend,
           {:service_request, "claim-#{System.unique_integer([:positive])}", scope,
            %ServiceRequest{operation: operation, params: params, timeout_ms: 5_000}},
           10_000
         ) do
      {:ok, %{"value" => %{"nonce" => _}}} -> flunk("unexpected session reply from backend")
      reply -> reply
    end
  end

  defp journal!(conversation_id, texts) do
    dir = QueueRecovery.dir()
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)

    File.write!(
      Path.join(dir, conversation_id <> ".json"),
      Jason.encode!(%{"version" => 1, "conversation_id" => conversation_id, "texts" => texts})
    )
  end

  defp eventually(fun, n \\ 200) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> receive(after: (20 -> eventually(fun, n - 1)))
    end
  end

  defp sessions(c, extra) do
    tasks = start_supervised!({Task.Supervisor, []}, id: :tasks)

    start_supervised!(
      {Sessions,
       [
         tasks: tasks,
         backends: c.backends,
         nonce: @lobby,
         source_epoch: Ecto.UUID.generate(),
         env: %{}
       ] ++ extra}
    )
  end

  defp open(sessions, c, conversation, extra \\ %{}, timeout_ms \\ 5_000) do
    params =
      Map.merge(
        %{
          "project_root" => c.world.root,
          "conversation" => conversation,
          "approval_mode" => nil,
          "extra_read_roots" => [],
          "interactive" => true,
          "effort" => nil
        },
        extra
      )

    # The real request path: the call's own timeout is the request's (F6).
    case RequestRouter.call(
           sessions,
           self(),
           Ecto.UUID.generate(),
           @global,
           %ServiceRequest{operation: :session_open, params: params, timeout_ms: timeout_ms}
         ) do
      {:ok, %{"response_kind" => "session", "value" => value}} -> value
      _ -> flunk("expected a session result")
    end
  end

  # Gate C runtime lane (F38): an open that runs again behind a journal
  # hand-over the test holds waits for that journal's lock in its own
  # restore (`QueueRecovery.restore/0`, `:global.trans/3`), which retries
  # after random sleeps that double from 250 ms up to 8 s (OTP's
  # `global:random_sleep/1`). Its 5 s request (about 4 s to answer,
  # `Sessions.answer_within/1`) could pass its deadline after the hold ended
  # and answer `session_unavailable` (updates-r12/green7-claim.log;
  # runtime-r1/claim-repeat4.log, seed 4045). These opens get room for the
  # longest of those sleeps, so their answer is the decision's alone.
  @journal_open_ms 30_000

  # pass 89a admission lane (A2): an answered open reserves its session for
  # its own client until that client's first hello. A test that models a
  # client that came and left runs one (a process of its own, admitted, then
  # gone) and waits for the table to see it go. Answers the backend.
  defp visit(sessions, value) do
    test = self()
    ref = make_ref()

    start_supervised!(
      {Task,
       fn ->
         case Sessions.admit(sessions, value["nonce"]) do
           {:ok, %{backend: backend}} when is_pid(backend) -> send(test, {:visited, ref, backend})
           _other -> send(test, {:visited, ref, :not_admitted})
         end
       end},
      id: {:visit, ref}
    )

    assert_receive {:visited, ^ref, backend}, 2_000
    assert is_pid(backend), "the visiting client was not admitted"

    assert eventually(fn ->
             match?(%{clients: 0}, :sys.get_state(sessions).sessions[backend])
           end)

    backend
  end

  # GA2 (GA-14): a holder that ends while its registry partition is
  # suspended leaves a stale entry in ETS: `Registry.lookup` still names the
  # dead pid, but `holder/1` and `check/2` count it as none. Removing the
  # `Process.alive?` filter in `Claim.holder/1` makes `check/2` answer
  # `:busy` here (and the rerun open a spurious conversation_busy).
  test "Claim: take, check, holder and release; a dead holder holds nothing", c do
    test = self()

    holder =
      start_supervised!(
        {Task,
         fn ->
           send(test, {:took, Claim.take(c.x.id)})

           receive do
             :release -> send(test, {:released, Claim.release(c.x.id)})
           end

           receive(do: (:never -> :ok))
         end},
        id: :holder
      )

    assert_receive {:took, :ok}
    assert Claim.holder(c.x.id) == holder
    assert Claim.check(c.x.id) == {:error, :busy}
    assert Claim.take(c.x.id) == {:error, :busy}
    refute Claim.available?(c.x.id)
    send(holder, :release)
    assert_receive {:released, :ok}
    assert Claim.holder(c.x.id) == nil

    # A holder that ends without releasing, its registry entry still there:
    # suspend the partition so it cannot hear the exit, stop the holder,
    # and read the stale entry back before resuming it.
    partition =
      SwarmCode.Domain.Registry
      |> Supervisor.which_children()
      |> Enum.find_value(fn {_id, pid, _, _} -> pid end)

    :ok = :sys.suspend(partition)

    try do
      dead =
        start_supervised!(
          {Task,
           fn ->
             :ok = Claim.take(c.x.id)
             send(test, {:holding, self()})
             receive(do: (:never -> :ok))
           end},
          id: :dead_holder
        )

      assert_receive {:holding, ^dead}

      assert Claim.holder(c.x.id) == dead
      ref = Process.monitor(dead)
      :ok = stop_supervised!(:dead_holder)
      assert_receive {:DOWN, ^ref, :process, ^dead, _}
      refute Process.alive?(dead)

      assert [{^dead, _value}] =
               Registry.lookup(SwarmCode.Domain.Registry, {:serve_conversation, c.x.id})

      assert Claim.holder(c.x.id) == nil
      assert Claim.check(c.x.id) == :ok
    after
      :ok = :sys.resume(partition)
    end

    assert Claim.take(c.x.id) == :ok
    assert Claim.holder(c.x.id) == self()
    assert Claim.check(c.x.id) == :ok
    assert Claim.take(c.x.id) == :ok
    assert Claim.release(c.x.id) == :ok
    assert Claim.holder(c.x.id) == nil
  end

  test "Claim: an own policy is refused a stored queue and a journal-only queue", c do
    {:ok, _} = Conversations.append_queued(c.x.id, "stored")
    assert Claim.check(c.x.id, own_policy?: true) == {:error, :queued}
    assert Claim.check(c.x.id) == :ok

    # F3: an empty stored queue with a journal still waiting is queued too.
    y = conversation!(c)
    journal!(y.id, ["journaled"])
    refute Conversations.queued?(y.id)
    assert QueueRecovery.pending?(y.id)
    assert Claim.check(y.id, own_policy?: true) == {:error, :queued}

    # The backend stores the journal first, then refuses its own policy.
    assert {:error, {:conversation_busy, :queued}} =
             start_backend(c, y, approval_mode: "read_only")

    assert Conversations.queued?(y.id)
    refute QueueRecovery.pending?(y.id)
    assert Claim.holder(y.id) == nil

    # The serve's preflight does the same for a journal-only conversation.
    z = conversation!(c)
    journal!(z.id, ["journaled"])

    params = %{
      "project_root" => c.world.root,
      "conversation" => z.id,
      "approval_mode" => "read_only",
      "interactive" => true,
      "effort" => nil
    }

    queued? =
      match?(
        {:error, :conversation_busy, %{"why" => "queued"}},
        Sessions.open_session(params, %{})
      )

    assert queued?, "expected a queued conversation refusal"
    assert Conversations.queued?(z.id)
  end

  test "a second serve backend of a conversation is conversation_busy; others do not claim", c do
    assert {:ok, a} = start_backend(c, c.x)
    assert Claim.holder(c.x.id) == a
    assert {:error, {:conversation_busy, :busy}} = start_backend(c, c.x)

    # A backend outside serve neither claims nor is refused.
    assert {:ok, plain} = start_backend(c, c.x, claim_conversation: false)
    assert Claim.holder(c.x.id) == a
    assert :ok = DynamicSupervisor.terminate_child(c.backends, plain)
  end

  test "a switch into a held conversation is refused; a switch away lets the old one go", c do
    y = conversation!(c)
    {:ok, a} = start_backend(c, c.x)
    {:ok, b} = start_backend(c, y)

    refused = call(b, :conversation_open, %{"conversation_id" => c.x.id})
    assert inspect(refused) =~ "That conversation is open in another ncode session"
    assert :sys.get_state(b).opts[:conversation_id] == y.id

    assert {:ok, %{"value" => %{"status" => "accepted", "identifiers" => [z]}}} =
             call(a, :conversation_new, %{})

    assert Claim.holder(z) == a
    assert Claim.holder(c.x.id) == nil

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             call(b, :conversation_open, %{"conversation_id" => c.x.id})

    assert Claim.holder(c.x.id) == b
    assert Claim.holder(y.id) == nil
  end

  test "F2: a switch keeps the claim while the old queue drains; a drain is fenced", c do
    {:ok, a} = start_backend(c, c.x)

    :sys.replace_state(a, fn state ->
      {queues, _generation} = QueueState.activate(state.queues, c.x.id)
      %{state | queues: queues}
    end)

    assert {:ok, %{"value" => %{"status" => "accepted", "identifiers" => [z]}}} =
             call(a, :conversation_new, %{})

    # X's queue is still A's work: A keeps its claim and is not retirable.
    assert Claim.holder(c.x.id) == a
    assert Claim.holder(z) == a
    refute Backend.retirable?(a, 5_000)

    # The drain finds nothing more: the entry goes and the claim with it.
    generation = :sys.get_state(a).queues.entries[c.x.id].generation
    send(a, {:drain_queue, c.x.id, generation})
    assert eventually(fn -> Claim.holder(c.x.id) == nil end)
    assert Backend.retirable?(a, 5_000)

    # A drain of a conversation A does not hold pops nothing.
    w = conversation!(c)
    {:ok, _} = Conversations.append_queued(w.id, "not yours")

    :sys.replace_state(a, fn state ->
      {queues, _generation} = QueueState.activate(state.queues, w.id)
      %{state | queues: queues}
    end)

    generation = :sys.get_state(a).queues.entries[w.id].generation
    send(a, {:drain_queue, w.id, generation})
    assert eventually(fn -> :sys.get_state(a).queues.entries == %{} end)
    assert Conversations.queued?(w.id)
  end

  test "retirable?/2 reads settings tasks, queue entries and stored prompts", c do
    {:ok, a} = start_backend(c, c.x)
    assert Backend.retirable?(a, 5_000)

    # F4: a running settings task (non-cancellable ones too) keeps the backend.
    :sys.replace_state(a, fn state ->
      %{state | settings_tasks: %{state.settings_tasks | running: %{"fake" => :task}}}
    end)

    refute Backend.retirable?(a, 5_000)

    :sys.replace_state(a, fn state ->
      %{state | settings_tasks: %{state.settings_tasks | running: %{}}}
    end)

    assert Backend.retirable?(a, 5_000)

    # A held prompt is a queue entry.
    :sys.replace_state(a, fn state ->
      {queues, _generation} = QueueState.activate(state.queues, c.x.id)
      %{state | queues: QueueState.hold(queues, c.x.id, "held")}
    end)

    refute Backend.retirable?(a, 5_000)

    :sys.replace_state(a, fn state ->
      %{state | queues: QueueState.remove(state.queues, c.x.id)}
    end)

    {:ok, _} = Conversations.append_queued(c.x.id, "stored")
    refute Backend.retirable?(a, 5_000)

    # Phase gate A (K0): the same stored prompt behind an idle paused entry
    # (a stop paused it, nothing held) does not keep the backend...
    hold_paused!(a, c.x.id, [])
    assert Backend.retirable?(a, 5_000)

    # ...but a held prompt does, and so does a journal still waiting.
    :sys.replace_state(a, fn state ->
      %{state | queues: QueueState.hold(state.queues, c.x.id, "held")}
    end)

    refute Backend.retirable?(a, 5_000)

    :sys.replace_state(a, fn state ->
      %{state | queues: QueueState.keep_held(state.queues, c.x.id, [])}
    end)

    assert Backend.retirable?(a, 5_000)
    journal!(c.x.id, ["journaled"])
    refute Backend.retirable?(a, 5_000)
    File.rm!(Path.join(QueueRecovery.dir(), c.x.id <> ".json"))

    # A queue let go past its retry budget is the same; a stored queue that
    # can still go on (no mark) keeps the backend.
    :sys.replace_state(a, fn state ->
      %{
        state
        | queues: QueueState.remove(state.queues, c.x.id),
          queue_paused: MapSet.new(),
          queue_exhausted: MapSet.new([c.x.id])
      }
    end)

    assert Backend.retirable?(a, 5_000)
    :sys.replace_state(a, fn state -> %{state | queue_exhausted: MapSet.new()} end)
    refute Backend.retirable?(a, 5_000)
    # Back to the exhausted queue, so only the chain can keep it below.
    :sys.replace_state(a, fn state -> %{state | queue_exhausted: MapSet.new([c.x.id])} end)
    assert Backend.retirable?(a, 5_000)
    refute Backend.retirable?(spawn_dead(), 100)

    # GA2 (GA-18d): a compaction chain pending for this conversation (no live
    # run, nothing busy) keeps the backend until the chain ends.
    test = self()

    _chain =
      start_supervised!(
        {Task,
         fn ->
           {:ok, _} =
             Registry.register(
               SwarmCode.Domain.Registry,
               {:chain, c.x.id, Ecto.UUID.generate()},
               nil
             )

           send(test, :chain_registered)
           receive(do: (:never -> :ok))
         end},
        id: :chain_owner
      )

    # The chain is registered before the backend is asked (the task may not
    # have run yet when start_supervised! returns).
    assert_receive :chain_registered, 5_000
    refute Backend.retirable?(a, 5_000)
    :ok = stop_supervised!(:chain_owner)
    assert eventually(fn -> LiveRuns.chains(c.x.id) == [] end)
    assert Backend.retirable?(a, 5_000)
  end

  defp spawn_dead do
    pid = start_supervised!({Task, fn -> receive(do: (:never -> :ok)) end}, id: :dead)
    ref = Process.monitor(pid)
    :ok = stop_supervised!(:dead)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    pid
  end

  # GA2 (GA-18a/b): the real opener against this provider-free world. An
  # interactive open gets the setup session (Providers); a headless one is
  # refused `provider_required`. And the settings row's mode reaches the
  # open's answer as a value, not only as a present key.
  test "GA-18: interactive opens Providers, headless is refused, settings_mode is the row's mode",
       c do
    params = %{
      "project_root" => c.world.root,
      "conversation" => c.x.id,
      "approval_mode" => nil,
      "extra_read_roots" => [],
      "effort" => nil
    }

    refused? =
      match?(
        {:error, :provider_required, _},
        Sessions.open_session(Map.put(params, "interactive", false), %{})
      )

    assert refused?, "expected a provider refusal"

    session =
      case Sessions.open_session(Map.put(params, "interactive", true), %{}) do
        {:ok, session} -> session
        _ -> flunk("expected interactive session setup")
      end

    assert session.setup == :provider_required
    assert session.open_settings == "providers"

    {:ok, _setting} = SwarmCode.Domain.Settings.update(%{mode: "light"})

    sessions = sessions(c, [])
    value = open(sessions, c, c.x.id)
    assert value["setup"] == "provider_required"
    assert value["open_settings"] == "providers"
    assert value["settings_mode"] == "light"
  end

  test "F4: a running settings task keeps a backend past its grace; it retires after", c do
    # GA3b (GA-17): the real `retirable?` is watched, so the test sees the
    # checks made past the grace refuse while the settings task runs, rather
    # than clearing the task before the first check could happen.
    test = self()

    sessions =
      sessions(c,
        grace_ms: 200,
        idle_check_ms: 10,
        retirable?: fn b ->
          r = Backend.retirable?(b, 5_000)
          send(test, {:retire_checked, r})
          r
        end
      )

    assert open(sessions, c, c.x.id)["status"] == "opened", "expected session.open to succeed"
    [backend] = Map.keys(:sys.get_state(sessions).sessions)

    :sys.replace_state(backend, fn state ->
      %{state | settings_tasks: %{state.settings_tasks | running: %{"fake" => :task}}}
    end)

    ref = Process.monitor(backend)
    # Two retirement checks past the grace refuse; the backend stays.
    assert_receive {:retire_checked, false}, 3_000
    assert_receive {:retire_checked, false}, 3_000
    refute_received {:retire_checked, true}
    refute_received {:DOWN, ^ref, :process, ^backend, _}
    assert Sessions.count(sessions) == 1

    :sys.replace_state(backend, fn state ->
      %{state | settings_tasks: %{state.settings_tasks | running: %{}}}
    end)

    assert_receive {:retire_checked, true}, 3_000
    assert_receive {:DOWN, ^ref, :process, ^backend, _}, 2_000
    assert eventually(fn -> Claim.holder(c.x.id) == nil end)
  end

  test "F1: a created conversation another session adopted survives the losing open", c do
    y = conversation!(c)
    {:ok, b} = start_backend(c, y)

    # The new conversation is adopted by B (a switch) and written to, after its
    # open committed it and before the open's backend could claim it.
    opener = fn params, env ->
      {:ok, session} = Sessions.open_session(params, env)
      id = session.conversation.id

      {:ok, %{"value" => %{"status" => "accepted"}}} =
        call(b, :conversation_open, %{"conversation_id" => id})

      {:ok, _} =
        Conversations.create_message(%{conversation_id: id, role: "user", content: "mine"})

      {:ok, session}
    end

    sessions = sessions(c, opener: opener)

    expected? =
      match?(
        %{
          "status" => "refused",
          "reason" => "conversation_busy",
          "detail" => %{"why" => "open"}
        },
        open(sessions, c, "new")
      )

    assert expected?, "unexpected session.open result"

    # The winning session keeps the conversation, its claim and its message.
    adopted = :sys.get_state(b).opts[:conversation_id]
    refute adopted == y.id
    assert Conversations.get(adopted)
    assert Claim.holder(adopted) == b
    assert Repo.aggregate(from(m in Message, where: m.conversation_id == ^adopted), :count) == 1
  end

  test "F1: discard_unadopted deletes only an unheld conversation without messages", c do
    {:ok, fresh} = SessionSelection.open(c.world.root, conversation: :new)
    assert :ok = Sessions.discard_unadopted(fresh)
    assert Conversations.get(fresh.conversation.id) == nil

    {:ok, used} = SessionSelection.open(c.world.root, conversation: :new)

    {:ok, _} =
      Conversations.create_message(%{
        conversation_id: used.conversation.id,
        role: "user",
        content: "kept"
      })

    assert :kept = Sessions.discard_unadopted(used)
    assert Conversations.get(used.conversation.id)

    {:ok, held} = SessionSelection.open(c.world.root, conversation: :new)
    {:ok, holder} = start_backend(c, held.conversation)
    assert :kept = Sessions.discard_unadopted(held)
    assert Conversations.get(held.conversation.id)
    assert Claim.holder(held.conversation.id) == holder
  end

  test "F7: a backend spec that raises after a real creation leaves no row", c do
    count = fn -> Repo.aggregate(Conversation, :count) end
    before = count.()
    spec = fn _session, _params, _epoch, _words -> raise "spec failed" end
    sessions = sessions(c, backend_spec: spec)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        expected? =
          match?(
            %{"status" => "refused", "reason" => "session_unavailable"},
            open(sessions, c, "new")
          )

        assert expected?, "unexpected session.open result"
      end)

    logged? = log =~ "spec failed"
    refute logged?, "unexpected session diagnostic"
    assert count.() == before
  end

  test "C1: a held conversation with no client is retired and opened again", c do
    sessions = sessions(c, retirable?: fn _ -> false end)
    first = open(sessions, c, c.x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    old = Claim.holder(c.x.id)
    ref = Process.monitor(old)
    # Its client came and left (A2: until then the session is reserved).
    ^old = visit(sessions, first)

    # Opened otherwise than its holder (an own approval mode): not reused,
    # retired (fix round 4, F103).
    second = open(sessions, c, c.x.id, %{"approval_mode" => "read_only"})
    assert second["status"] == "opened", "expected session.open to succeed"
    same_nonce? = second["nonce"] == first["nonce"]
    refute same_nonce?, "expected different session nonces"
    assert_receive {:DOWN, ^ref, :process, ^old, _}, 2_000
    new = Claim.holder(c.x.id)
    assert is_pid(new) and new != old
    assert ^new = admitted_backend(sessions, second["nonce"])

    # This test process is now the session's client: the holder stays and
    # the open is busy.
    expected? =
      match?(%{"status" => "refused", "reason" => "conversation_busy"}, open(sessions, c, c.x.id))

    assert expected?, "unexpected session.open result"

    assert Claim.holder(c.x.id) == new
  end

  # -- fix round 2 ------------------------------------------------------------

  defp busy_requeue! do
    Application.put_env(:swarm_code_daemon, :busy_write_seam, fn
      :requeue_head -> raise DBConnection.ConnectionError, "connection not available"
      _other -> :ok
    end)
  end

  defp hold_paused!(backend, conversation_id, held) do
    :sys.replace_state(backend, fn state ->
      {queues, _generation} = QueueState.activate(state.queues, conversation_id)
      queues = Enum.reduce(held, queues, &QueueState.hold(&2, conversation_id, &1))
      %{state | queues: queues, queue_paused: MapSet.put(state.queue_paused, conversation_id)}
    end)
  end

  test "F101/F108: a switch away from a paused queue keeps its held head and stored tail", c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :busy_write_seam) end)
    {:ok, a} = start_backend(c, c.x)
    {:ok, _} = Conversations.append_queued(c.x.id, "tail")
    hold_paused!(a, c.x.id, ["head"])

    assert {:ok, %{"value" => %{"status" => "accepted"}}} = call(a, :conversation_new, %{})
    assert Conversations.get(c.x.id).queued == ["head", "tail"]
    refute QueueRecovery.pending?(c.x.id)
    assert Claim.holder(c.x.id) == nil
    refute Map.has_key?(:sys.get_state(a).queues.entries, c.x.id)

    # The database refuses the put-back: the journal keeps the only copy, and
    # the next restore puts it back ahead of the tail.
    y = conversation!(c)
    {:ok, b} = start_backend(c, y)
    {:ok, _} = Conversations.append_queued(y.id, "tail")
    hold_paused!(b, y.id, ["head"])
    busy_requeue!()

    assert {:ok, %{"value" => %{"status" => "accepted"}}} = call(b, :conversation_new, %{})
    assert Conversations.get(y.id).queued == ["tail"]
    assert QueueRecovery.pending?(y.id)
    Application.delete_env(:swarm_code_daemon, :busy_write_seam)
    :ok = QueueRecovery.restore()
    assert Conversations.get(y.id).queued == ["head", "tail"]
    refute QueueRecovery.pending?(y.id)
  end

  test "F108: a drain a serve backend may not run hands its held prompts over", c do
    {:ok, a} = start_backend(c, c.x)
    w = conversation!(c)
    {:ok, _} = Conversations.append_queued(w.id, "not yours")

    :sys.replace_state(a, fn state ->
      {queues, _generation} = QueueState.activate(state.queues, w.id)
      %{state | queues: QueueState.hold(queues, w.id, "held")}
    end)

    generation = :sys.get_state(a).queues.entries[w.id].generation
    send(a, {:drain_queue, w.id, generation})
    assert eventually(fn -> :sys.get_state(a).queues.entries == %{} end)
    assert Conversations.get(w.id).queued == ["held", "not yours"]
    refute QueueRecovery.pending?(w.id)
  end

  test "F105: a paused queue that is emptied leaves no entry to keep its backend", c do
    {:ok, a} = start_backend(c, c.x)
    {:ok, _} = Conversations.append_queued(c.x.id, "one")
    hold_paused!(a, c.x.id, [])

    # Paused with a prompt waiting: the drain keeps the entry. Phase gate A
    # (K0): that idle paused entry waits for a user, so it does not keep the
    # backend from retiring (the next backend drains the stored prompt).
    generation = :sys.get_state(a).queues.entries[c.x.id].generation
    send(a, {:drain_queue, c.x.id, generation})
    assert :sys.get_state(a).queues.entries[c.x.id]
    assert Backend.retirable?(a, 5_000)

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             call(
               a,
               :queue_edit,
               %{
                 "revision" => Backend.queue_revision(["one"]),
                 "action" => "clear",
                 "position" => nil
               },
               %Scope{kind: :conversation, id: c.x.id, generation: 3}
             )

    state = :sys.get_state(a)
    assert state.queues.entries == %{}
    refute MapSet.member?(state.queue_paused, c.x.id)
    assert Backend.retirable?(a, 5_000)

    # Emptied elsewhere while paused: the entry goes at its next drain.
    {:ok, _} = Conversations.append_queued(c.x.id, "two")
    hold_paused!(a, c.x.id, [])
    {:ok, _} = Conversations.set_queued(Conversations.get!(c.x.id), [])
    generation = :sys.get_state(a).queues.entries[c.x.id].generation
    send(a, {:drain_queue, c.x.id, generation})
    assert eventually(fn -> :sys.get_state(a).queues.entries == %{} end)
    assert Backend.retirable?(a, 5_000)
  end

  # GA2 (GA-13): the prompt moves journal -> database synchronously inside
  # the journal read (the `:pending` seam), so the read order is forced:
  # journal-first sees a journaled prompt and then the stored one, while
  # database-first reads an empty database and finds the journal already
  # moved (and empty). The 30-iteration concurrent form stays beside it.
  test "F102: an own-policy take never misses a prompt a restore moves inside its read", c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :queue_recovery_seam) end)
    y = conversation!(c)
    journal!(y.id, ["journaled"])

    Application.put_env(:swarm_code_daemon, :queue_recovery_seam, fn
      :pending -> QueueRecovery.hand_over(y.id, [])
      _other -> :ok
    end)

    # The move happens inside `pending?/1`, before the journal is read; the
    # take still refuses (the database read afterwards sees the prompt),
    # and so does a direct queued?/1. Without the journal-first order the
    # take would hold the conversation while the prompt waits stored.
    assert Claim.queued?(y.id)
    Application.delete_env(:swarm_code_daemon, :queue_recovery_seam)
    refute QueueRecovery.pending?(y.id)
    assert Conversations.get(y.id).queued == ["journaled"]
    assert Claim.take(y.id, own_policy?: true) == {:error, :queued}
    assert Claim.holder(y.id) == nil
    {:ok, _} = Conversations.set_queued(Conversations.get!(y.id), [])

    # The concurrent form, kept: the prompt is journaled, stored or both at
    # every moment, so the take is queued on every interleaving.
    test = self()

    for n <- 1..30 do
      journal!(y.id, ["journaled"])

      start_supervised!(
        {Task, fn -> send(test, {:restored, n, QueueRecovery.restore()}) end},
        id: {:restore, n}
      )

      assert Claim.take(y.id, own_policy?: true) == {:error, :queued}
      assert Claim.holder(y.id) == nil
      assert_receive {:restored, ^n, :ok}, 5_000
      assert Conversations.get(y.id).queued == ["journaled"]
      {:ok, _} = Conversations.set_queued(Conversations.get!(y.id), [])
    end

    # Unqueued, the take holds it.
    assert Claim.take(y.id, own_policy?: true) == :ok
    assert Claim.holder(y.id) == self()
    assert Claim.release(y.id) == :ok
  end

  test "F103: a held conversation whose backend owns work stays busy, its work untouched", c do
    sessions = sessions(c, retirable?: fn _ -> false end)
    first = open(sessions, c, c.x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(c.x.id)
    ^holder = visit(sessions, first)
    # Opened otherwise than the holder: it cannot be reused (fix round 4).
    other = %{"approval_mode" => "read_only"}

    # A settings task would stop with the backend.
    :sys.replace_state(holder, fn state ->
      %{state | settings_tasks: %{state.settings_tasks | running: %{"fake" => :task}}}
    end)

    refute Backend.handoff?(holder, c.x.id, 5_000)
    expected? = match?(%{"reason" => "conversation_busy"}, open(sessions, c, c.x.id, other))
    assert expected?, "unexpected session.open result"
    assert Claim.holder(c.x.id) == holder

    # Queue work of another conversation would be lost with it.
    w = conversation!(c)

    :sys.replace_state(holder, fn state ->
      {queues, _generation} = QueueState.activate(state.queues, w.id)
      %{state | queues: queues, settings_tasks: %{state.settings_tasks | running: %{}}}
    end)

    refute Backend.handoff?(holder, c.x.id, 5_000)
    expected? = match?(%{"reason" => "conversation_busy"}, open(sessions, c, c.x.id, other))
    assert expected?, "unexpected session.open result"
    assert Claim.holder(c.x.id) == holder

    # Queue work of the conversation itself passes to the next backend.
    :sys.replace_state(holder, fn state ->
      {queues, _generation} = QueueState.activate(state.queues, c.x.id)
      %{state | queues: QueueState.remove(queues, w.id)}
    end)

    assert Backend.handoff?(holder, c.x.id, 5_000)
    ref = Process.monitor(holder)

    assert open(sessions, c, c.x.id, other)["status"] == "opened",
           "expected session.open to succeed"

    assert_receive {:DOWN, ^ref, :process, ^holder, _}, 2_000
    assert is_pid(Claim.holder(c.x.id)) and Claim.holder(c.x.id) != holder
  end

  test "F103: a reopen like the first reuses its idle backend; its settings task and drains go on",
       c do
    sessions = sessions(c, retirable?: fn _ -> false end)
    first = open(sessions, c, c.x.id)
    holder = Claim.holder(c.x.id)
    ^holder = visit(sessions, first)
    w = conversation!(c)

    # Work a stop would end: a settings task, and the drain of another conversation.
    :sys.replace_state(holder, fn state ->
      {queues, _generation} = QueueState.activate(state.queues, w.id)

      %{
        state
        | queues: queues,
          settings_tasks: %{state.settings_tasks | running: %{"fake" => :task}}
      }
    end)

    params = %{
      "approval_mode" => nil,
      "extra_read_roots" => [],
      "project_root" => c.world.root
    }

    assert Backend.reusable?(holder, c.x.id, params, 5_000)
    refute Backend.reusable?(holder, w.id, params, 5_000)
    refute Backend.reusable?(holder, c.x.id, %{params | "approval_mode" => "read_only"}, 5_000)

    refute Backend.reusable?(
             holder,
             c.x.id,
             %{params | "extra_read_roots" => [c.world.root <> "/.."]},
             5_000
           )

    second = open(sessions, c, c.x.id)
    assert second["status"] == "opened", "expected session.open to succeed"
    assert second["conversation_id"] == c.x.id
    refute second["source_epoch"] == first["source_epoch"]
    assert ^holder = admitted_backend(sessions, second["nonce"])
    assert Claim.holder(c.x.id) == holder

    state = :sys.get_state(holder)
    assert state.settings_tasks.running == %{"fake" => :task}
    assert Map.has_key?(state.queues.entries, w.id)

    :sys.replace_state(holder, fn state ->
      %{
        state
        | queues: QueueState.remove(state.queues, w.id),
          settings_tasks: %{state.settings_tasks | running: %{}}
      }
    end)
  end

  # -- fix round 3 ------------------------------------------------------------

  # The admitted backend's pid or a fixed marker, never the admission's own
  # binding: a failed match would print its nonce in the mailbox dump.
  defp admitted_backend(sessions, nonce) do
    case Sessions.admit(sessions, nonce) do
      {:ok, %{backend: backend}} when is_pid(backend) -> backend
      _other -> :not_admitted
    end
  end

  defp entry(backend, conversation_id),
    do: :sys.get_state(backend).queues.entries[conversation_id]

  test "F112: a claim a switch took for a moment and let go is not handed over", c do
    {:ok, a} = start_backend(c, c.x, approval_mode: "read_only")
    y = conversation!(c)
    {:ok, _} = Conversations.append_queued(y.id, "queued")

    # An own policy's switch into a queued conversation registers its claim,
    # finds the queue, and lets the claim go again: A never held Y.
    refused = call(a, :conversation_open, %{"conversation_id" => y.id})
    assert inspect(refused) =~ "queued prompts"
    assert :sys.get_state(a).opts[:conversation_id] == c.x.id
    assert Claim.holder(y.id) == nil

    # Nothing owned and no queue work: only the claim it holds now decides.
    refute Backend.handoff?(a, y.id, 5_000)
    assert Backend.handoff?(a, c.x.id, 5_000)
  end

  test "F111: a switch's hand-over and a concurrent restore store the held head once", c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :busy_write_seam) end)
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    {:ok, a} = start_backend(c, c.x)
    {:ok, _} = Conversations.append_queued(c.x.id, "tail")
    hold_paused!(a, c.x.id, ["head"])
    test = self()

    # A barrier in A's hand-over: the journal is written, the head not yet stored.
    Application.put_env(:swarm_code_daemon, :busy_write_seam, fn
      :requeue_head ->
        if self() == a and Process.get(:f111_barrier) == nil do
          Process.put(:f111_barrier, :passed)
          send(test, {:journaled, self()})
          receive(do: (:go -> :ok))
        end

        :ok

      _other ->
        :ok
    end)

    switch = Task.Supervisor.async_nolink(callers, fn -> call(a, :conversation_new, %{}) end)
    assert_receive {:journaled, ^a}, 5_000
    assert QueueRecovery.pending?(c.x.id)

    # An unrelated restore (a lobby open, another backend's start) meanwhile:
    # it waits for A's hand-over instead of storing the journal's head too.
    restore = Task.Supervisor.async_nolink(callers, fn -> QueueRecovery.restore() end)
    assert Task.yield(restore, 300) == nil
    send(a, :go)

    assert {:ok, {:ok, %{"value" => %{"status" => "accepted"}}}} = Task.yield(switch, 10_000)
    assert {:ok, :ok} = Task.yield(restore, 15_000)
    assert Conversations.get(c.x.id).queued == ["head", "tail"]
    refute QueueRecovery.pending?(c.x.id)
  end

  test "F113: outside serve, clearing a paused queue only lifts the pause; a held prompt waits",
       c do
    {:ok, plain} = start_backend(c, c.x, claim_conversation: false)
    {:ok, _} = Conversations.append_queued(c.x.id, "tail")
    hold_paused!(plain, c.x.id, ["head"])

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             call(
               plain,
               :queue_edit,
               %{
                 "revision" => Backend.queue_revision(["tail"]),
                 "action" => "clear",
                 "position" => nil
               },
               %Scope{kind: :conversation, id: c.x.id, generation: 3}
             )

    # As before pass 89a: the pause is lifted, nothing is drained or stored.
    state = :sys.get_state(plain)
    refute MapSet.member?(state.queue_paused, c.x.id)
    assert QueueState.held(state.queues.entries[c.x.id]) == ["head"]
    assert Conversations.get(c.x.id).queued == []
  end

  test "F101: a serve backend pops no stored prompt while a journaled one waits ahead of it", c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :busy_write_seam) end)
    {:ok, a} = start_backend(c, c.x)
    {:ok, _} = Conversations.append_queued(c.x.id, "tail")
    hold_paused!(a, c.x.id, ["head"])
    busy_requeue!()

    # The switch away journals the head (the database refuses it) and lets X go.
    assert {:ok, %{"value" => %{"status" => "accepted"}}} = call(a, :conversation_new, %{})
    assert QueueRecovery.pending?(c.x.id)
    assert Claim.holder(c.x.id) == nil

    # The next session of X drains at its start: the tail stays behind the head.
    {:ok, b} = start_backend(c, c.x)

    assert eventually(fn ->
             match?(%{timer: timer} when is_reference(timer), entry(b, c.x.id))
           end)

    assert Conversations.get(c.x.id).queued == ["tail"]
    assert QueueRecovery.pending?(c.x.id)

    :ok = DynamicSupervisor.terminate_child(c.backends, b)
    Application.delete_env(:swarm_code_daemon, :busy_write_seam)
    :ok = QueueRecovery.restore()
    assert Conversations.get(c.x.id).queued == ["head", "tail"]
  end

  # -- fix round 4 ------------------------------------------------------------

  # A user row is visible before start_run registers the run. An empty
  # registry alone can therefore mean the last queued turn is still starting.
  defp drained?(id) do
    Enum.all?(Conversations.list_runs(id), &(&1.status == "done")) and
      id not in LiveRuns.conversation_ids()
  end

  defp user_texts(conversation_id),
    do:
      Repo.all(
        from(m in Message,
          where: m.conversation_id == ^conversation_id and m.role == "user",
          order_by: [asc: m.position, asc: m.inserted_at],
          select: m.content
        )
      )

  test "F115/F101: past its retry budget a journaled head waits; then head and tail drain in order",
       c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :busy_write_seam) end)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    {:ok, _} = Conversations.append_queued(x.id, "tail")
    # A switch away from X whose put-back met a busy database left the head here.
    journal!(x.id, ["head"])
    busy_requeue!()

    {:ok, b} = start_backend(c, x)
    # The drain waits on the journal; its retry budget is spent at once.
    assert eventually(fn -> match?(%{timer: timer} when is_reference(timer), entry(b, x.id)) end)

    :sys.replace_state(b, fn state ->
      %{
        state
        | queues: %{
            state.queues
            | entries: Map.update!(state.queues.entries, x.id, &%{&1 | retries: 8})
          }
      }
    end)

    # Exhausted, the same backend keeps the queue and tries again slowly
    # (warned once); nothing was popped behind the head.
    assert eventually(fn ->
             match?(%{warned: true, timer: timer} when is_reference(timer), entry(b, x.id))
           end)

    assert Process.alive?(b)
    assert Conversations.get(x.id).queued == ["tail"]
    assert QueueRecovery.pending?(x.id)

    # The database is free again: the head is stored and both drain, in order.
    Application.delete_env(:swarm_code_daemon, :busy_write_seam)
    assert eventually(fn -> user_texts(x.id) == ["head", "tail"] end, 600)
    assert Conversations.get(x.id).queued == []
    refute QueueRecovery.pending?(x.id)

    assert eventually(fn -> drained?(x.id) end, 600)
  end

  test "F116: a journal stored but not removed is not stored again by a retry", c do
    on_exit(fn ->
      Application.delete_env(:swarm_code_daemon, :busy_write_seam)
      Application.delete_env(:swarm_code_daemon, :queue_recovery_seam)
    end)

    {:ok, _} = Conversations.append_queued(c.x.id, "tail")
    journal!(c.x.id, ["head"])
    file = Path.join(QueueRecovery.dir(), c.x.id <> ".json")

    Application.put_env(:swarm_code_daemon, :queue_recovery_seam, fn
      :remove -> {:error, :eacces}
      _other -> :ok
    end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # Stored at the head; the removal fails and the journal stays on disk.
        :ok = QueueRecovery.hand_over(c.x.id, [])
        assert Conversations.get(c.x.id).queued == ["head", "tail"]
        assert File.exists?(file)
        refute QueueRecovery.pending?(c.x.id)

        # A retry (a restore at a backend start, a serve drain's journal_first
        # while the pop is busy) stores nothing again.
        :ok = QueueRecovery.restore()

        Application.put_env(:swarm_code_daemon, :busy_write_seam, fn
          :pop_queued -> raise DBConnection.ConnectionError, "connection not available"
          _other -> :ok
        end)

        {:ok, b} = start_backend(c, c.x)
        assert eventually(fn -> match?(%{retries: n} when n >= 2, entry(b, c.x.id)) end)
        assert Conversations.get(c.x.id).queued == ["head", "tail"]
        :ok = DynamicSupervisor.terminate_child(c.backends, b)
      end)

    diagnosed? = log =~ "the journal could not be removed"
    assert diagnosed?, "missing journal removal diagnostic"

    # Once the removal works, the journal goes and the queue is unchanged.
    Application.delete_env(:swarm_code_daemon, :busy_write_seam)
    Application.delete_env(:swarm_code_daemon, :queue_recovery_seam)
    :ok = QueueRecovery.restore()
    refute File.exists?(file)
    assert Conversations.get(c.x.id).queued == ["head", "tail"]

    # A new journal of the same prompt is a new one: it is stored.
    journal!(c.x.id, ["head"])
    :ok = QueueRecovery.restore()
    assert Conversations.get(c.x.id).queued == ["head", "head", "tail"]
  end

  # -- fix round 5 ------------------------------------------------------------

  test "F119: an own policy's reopen of a queued conversation is refused, not reused", c do
    sessions = sessions(c, retirable?: fn _ -> false end)
    own = %{"approval_mode" => "read_only"}
    first = open(sessions, c, c.x.id, own)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(c.x.id)
    ^holder = visit(sessions, first)

    # Its client left a stored prompt behind a paused queue. Paused first
    # (gate C, T8-F105): `visit/2` only asks the table, and the open answers
    # once the backend's init returned, possibly before it handled its own
    # `{:drain_queue, id}`; `hold_paused!/3`'s `:sys` call is answered after
    # that drain, so it cannot pop the prompt stored below (runtime r3: in
    # the other order it popped "tail" and put it back with a retry timer).
    hold_paused!(holder, c.x.id, [])
    {:ok, _} = Conversations.append_queued(c.x.id, "tail")

    params = %{
      "approval_mode" => "read_only",
      "extra_read_roots" => [],
      "project_root" => c.world.root
    }

    # The holder was opened like this open and could be reused, but its
    # drain would start the stored prompt under this session's own mode.
    assert Backend.reusable?(holder, c.x.id, params, 5_000)

    expected? =
      match?(
        %{
          "status" => "refused",
          "reason" => "conversation_busy",
          "detail" => %{"why" => "queued"}
        },
        open(sessions, c, c.x.id, own)
      )

    assert expected?, "unexpected session.open result"

    # Nothing was rebound or stopped.
    assert Claim.holder(c.x.id) == holder
    assert ^holder = admitted_backend(sessions, first["nonce"])
    assert Conversations.get(c.x.id).queued == ["tail"]
    # No drain popped it: a pop and put-back would have armed a retry.
    untouched? = match?(%{retries: 0, timer: nil, held: []}, entry(holder, c.x.id))
    assert untouched?, "a drain took the stored prompt"
  end

  test "F120: a held conversation with a connected client is busy before its configuration is checked",
       c do
    sessions = sessions(c, retirable?: fn _ -> false end)
    first = open(sessions, c, c.x.id)
    holder = Claim.holder(c.x.id)
    # This test process is the session's client.
    assert ^holder = admitted_backend(sessions, first["nonce"])

    # An effort other than the serve's: busy, not effort_conflict.
    expected? =
      match?(
        %{
          "status" => "refused",
          "reason" => "conversation_busy",
          "detail" => %{"why" => "open"}
        },
        open(sessions, c, c.x.id, %{"effort" => "high"})
      )

    assert expected?, "unexpected session.open result"

    # A conversation another backend holds (outside the table) is busy too.
    y = conversation!(c)
    {:ok, other} = start_backend(c, y)

    expected? =
      match?(
        %{"reason" => "conversation_busy", "detail" => %{"why" => "open"}},
        open(sessions, c, y.id, %{"effort" => "high"})
      )

    assert expected?, "unexpected session.open result"

    # A free conversation with that effort is refused for the effort.
    :ok = DynamicSupervisor.terminate_child(c.backends, other)
    assert eventually(fn -> Claim.holder(y.id) == nil end)

    expected? =
      match?(%{"reason" => "effort_conflict"}, open(sessions, c, y.id, %{"effort" => "high"}))

    assert expected?, "unexpected session.open result"
    assert Claim.holder(c.x.id) == holder
  end

  test "F115: a journaled head with nothing stored behind it waits on its backend, then runs",
       c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :busy_write_seam) end)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    # A switch away whose put-back met a busy database left only the journal.
    journal!(x.id, ["head"])
    busy_requeue!()

    {:ok, b} = start_backend(c, x)
    # The journal alone keeps the queue: its drain waits on a retry timer and
    # the backend is not retirable.
    assert eventually(fn -> match?(%{timer: timer} when is_reference(timer), entry(b, x.id)) end)
    assert Conversations.get(x.id).queued in [nil, []]
    refute Backend.retirable?(b, 5_000)

    # The database is free again: the same backend stores the head and runs it.
    Application.delete_env(:swarm_code_daemon, :busy_write_seam)
    assert eventually(fn -> user_texts(x.id) == ["head"] end, 600)
    refute QueueRecovery.pending?(x.id)
    assert eventually(fn -> drained?(x.id) end, 600)
    assert eventually(fn -> entry(b, x.id) == nil end)
  end

  test "prepare_shared keeps the override and sets the effort env once", c do
    alpha =
      provider!(%{name: "Alpha", models: ["a-model"], default_model: "a-model"})

    beta =
      provider!(%{
        name: "Beta",
        base_url: "https://beta.invalid/v1",
        models: ["b-model"],
        default_model: "b-model"
      })

    a = conversation!(c)
    b = conversation!(c)
    session = %{project: c.project, conversation: a}

    # An override in force (the serve's first run made one).
    assert {:ok, _} =
             SessionConfiguration.prepare(session, %{"SWARM_MODEL_OVERRIDE" => "beta/b-model"})

    SessionConfiguration.clear_env_effort()

    assert {:ok, _} =
             SessionConfiguration.prepare_shared(session, %{"NCODE_EFFORT" => "high"})

    assert %{provider_id: beta_id, model: "b-model", shared: true} =
             SessionConfiguration.override()

    assert beta_id == beta.id
    assert SessionConfiguration.env_effort().value == "high"

    assert {:ok, _} =
             SessionConfiguration.prepare_shared(%{session | conversation: b}, %{
               "NCODE_EFFORT" => "low"
             })

    assert SessionConfiguration.env_effort().value == "high"
    assert SessionConfiguration.override().model == "b-model"

    # F10: A's /model (through its serve backend) ends the override for A only.
    {:ok, backend} = start_backend(c, a)

    assert {:ok, _} =
             call(
               backend,
               :dispatch_send,
               %{
                 "action" => "send",
                 "text" => "/model #{alpha.id}|a-model",
                 "target" => %{"kind" => "main", "id" => nil},
                 "attachment_refs" => []
               },
               %Scope{kind: :conversation, id: a.id, generation: 3}
             )

    assert Conversations.get!(a.id).chat_model == "a-model"
    assert SessionConfiguration.overlay(Conversations.get!(a.id)).chat_model == "a-model"
    assert SessionConfiguration.overlay(Conversations.get!(b.id)).chat_model == "b-model"
    assert SessionConfiguration.override().model == "b-model"
    assert SessionConfiguration.override_for(a.id) == nil

    # Without a conversation named, a release under a serve changes nothing.
    :ok = SessionConfiguration.release(:chat)
    assert SessionConfiguration.overlay(Conversations.get!(b.id)).chat_model == "b-model"
  end

  # GA2 (GA-20): the Settings row's release names the backend's shown
  # conversation (A loses :chat, B keeps the serve override), and
  # /worker_model releases only :swarm. Each from a still-overridden state.
  test "GA-20: a values.patch of session.model releases :chat for A only; /worker_model only :swarm",
       c do
    alpha = provider!(%{name: "Alpha", models: ["a-model"], default_model: "a-model"})

    _beta =
      provider!(%{
        name: "Beta",
        base_url: "https://beta.invalid/v1",
        models: ["b-model"],
        default_model: "b-model"
      })

    a = conversation!(c)
    b = conversation!(c)
    session = %{project: c.project, conversation: a}

    seed_override = fn ->
      assert {:ok, _} =
               SessionConfiguration.prepare(session, %{"SWARM_MODEL_OVERRIDE" => "beta/b-model"})

      assert {:ok, _} =
               SessionConfiguration.prepare_shared(session, %{"NCODE_EFFORT" => "high"})

      assert SessionConfiguration.override_for(a.id) != nil
      assert SessionConfiguration.override_for(b.id) != nil
    end

    seed_override.()
    {:ok, backend} = start_backend(c, a)

    # (1) Settings values.patch of session.model through A's serve backend.
    params = %{
      "action" => "values.patch",
      "target" => nil,
      "attributes" => %{
        "changes" => [
          %{
            "key" => "session.model",
            "value" => %{"provider_id" => alpha.id, "model" => "a-model"},
            "target" => nil
          }
        ]
      },
      "expected" => %{"session.model" => %{"$any" => true}},
      "secrets" => [],
      "dry_run" => false
    }

    assert {:ok, %{"value" => %{"status" => status}}} =
             call(backend, :settings_command, params, %Scope{
               kind: :global,
               id: nil,
               generation: 3
             })

    assert status in ["accepted", "unchanged"], "settings patch status: #{status}"

    assert Conversations.get!(a.id).chat_model == "a-model"
    assert SessionConfiguration.overlay(Conversations.get!(a.id)).chat_model == "a-model"
    assert SessionConfiguration.override_for(a.id) == nil
    assert SessionConfiguration.override_for(b.id) != nil
    assert SessionConfiguration.overlay(Conversations.get!(b.id)).chat_model == "b-model"

    # (2) Fresh override, then /worker_model: only :swarm is released.
    seed_override.()

    assert {:ok, _} =
             call(
               backend,
               :dispatch_send,
               %{
                 "action" => "send",
                 "text" => "/worker_model #{alpha.id}|a-model",
                 "target" => %{"kind" => "main", "id" => nil},
                 "attachment_refs" => []
               },
               %Scope{kind: :conversation, id: a.id, generation: 3}
             )

    assert Conversations.get!(a.id).swarm_model == "a-model"
    assert SessionConfiguration.overlay(Conversations.get!(a.id)).swarm_model == "a-model"
    assert SessionConfiguration.overlay(Conversations.get!(a.id)).chat_model == "b-model"

    remaining = SessionConfiguration.override_for(a.id)
    assert remaining != nil
    assert SessionConfiguration.roles(remaining) == [:chat]
    assert SessionConfiguration.override_for(b.id) != nil
    assert SessionConfiguration.overlay(Conversations.get!(b.id)).chat_model == "b-model"
    assert SessionConfiguration.overlay(Conversations.get!(b.id)).swarm_model == "b-model"
  end

  # -- phase gate A (GA1) -----------------------------------------------------

  test "K0: a client leaves a paused stored queue; the session retires, a reopen drains it", c do
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    gate = start_supervised!({Agent, fn -> false end}, id: :gate)
    test = self()

    # The real retirement check, asked only once the test has set the scene.
    sessions =
      sessions(c,
        grace_ms: 10,
        idle_check_ms: 10,
        retirable?: fn backend ->
          Agent.get(gate, & &1) and Backend.retirable?(backend, 5_000)
        end
      )

    first = open(sessions, c, x.id)
    [backend] = Map.keys(:sys.get_state(sessions).sessions)

    client =
      start_supervised!(
        {Task,
         fn ->
           send(test, {:admitted, admitted_backend(sessions, first["nonce"])})
           receive(do: (:leave -> :ok))
         end},
        id: :client
      )

    assert_receive {:admitted, ^backend}
    # A stop paused the queue with a prompt stored behind it, nothing held.
    # Paused first (gate C, T8-F105): `hold_paused!/3`'s `:sys` call is
    # answered only after the start's own `{:drain_queue, id}`, which would
    # drain a prompt stored before it.
    hold_paused!(backend, x.id, [])
    {:ok, _} = Conversations.append_queued(x.id, "queued")
    Agent.update(gate, fn _ -> true end)
    ref = Process.monitor(backend)
    send(client, :leave)

    # The grace passes and the backend retires; the prompt stays stored.
    assert_receive {:DOWN, ^ref, :process, ^backend, _}, 2_000
    assert eventually(fn -> Claim.holder(x.id) == nil end)
    assert Conversations.get(x.id).queued == ["queued"]

    # No pause is kept: the next backend of X drains it at its start.
    assert open(sessions, c, x.id)["status"] == "opened", "expected session.open to succeed"
    assert eventually(fn -> user_texts(x.id) == ["queued"] end, 600)
    assert eventually(fn -> drained?(x.id) end, 600)
  end

  test "K0: a stored queue past its retry budget does not keep its session; a reopen drains it",
       c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :busy_write_seam) end)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    {:ok, _} = Conversations.append_queued(x.id, "queued")

    Application.put_env(:swarm_code_daemon, :busy_write_seam, fn
      :pop_queued -> raise DBConnection.ConnectionError, "connection not available"
      _other -> :ok
    end)

    # GA3b (GA3-Q1): the real retirement check, asked only once the test
    # has set the scene; a client is connected while the queue exhausts.
    gate = start_supervised!({Agent, fn -> false end}, id: :gate)
    test = self()

    sessions =
      sessions(c,
        grace_ms: 10,
        idle_check_ms: 10,
        retirable?: fn backend ->
          Agent.get(gate, & &1) and Backend.retirable?(backend, 5_000)
        end
      )

    first = open(sessions, c, x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    [backend] = Map.keys(:sys.get_state(sessions).sessions)
    ref = Process.monitor(backend)

    client =
      start_supervised!(
        {Task,
         fn ->
           send(test, {:admitted, admitted_backend(sessions, first["nonce"])})
           receive(do: (:leave -> :ok))
         end},
        id: :client
      )

    assert_receive {:admitted, ^backend}, 2_000

    # The drain at its start cannot pop; its retry budget is spent at once.
    assert eventually(fn ->
             match?(%{timer: timer} when is_reference(timer), entry(backend, x.id))
           end)

    :sys.replace_state(backend, fn state ->
      %{
        state
        | queues: %{
            state.queues
            | entries: Map.update!(state.queues.entries, x.id, &%{&1 | retries: 8})
          }
      }
    end)

    # Exhausted, its entry goes and the queue is marked exhausted.
    assert eventually(fn ->
             entry(backend, x.id) == nil and
               MapSet.member?(:sys.get_state(backend).queue_exhausted, x.id)
           end)

    # The client is still connected: nothing retires the backend.
    Agent.update(gate, fn _ -> true end)
    refute_receive {:DOWN, ^ref, :process, ^backend, _}, 200

    # The last client leaves; after the grace the table stops the backend
    # (terminate_child's :shutdown, so a crash does not pass). The prompt
    # stays stored.
    send(client, :leave)
    assert_receive {:DOWN, ^ref, :process, ^backend, :shutdown}, 5_000
    assert Conversations.get(x.id).queued == ["queued"]

    Application.delete_env(:swarm_code_daemon, :busy_write_seam)
    assert open(sessions, c, x.id)["status"] == "opened", "expected session.open to succeed"
    assert eventually(fn -> user_texts(x.id) == ["queued"] end, 600)
    assert eventually(fn -> drained?(x.id) end, 600)
  end

  test "F101: a held head that can be neither journaled nor stored stays, then is stored", c do
    on_exit(fn ->
      Application.delete_env(:swarm_code_daemon, :busy_write_seam)
      Application.delete_env(:swarm_code_daemon, :queue_recovery_seam)
    end)

    sessions = sessions(c, grace_ms: 60_000)
    first = open(sessions, c, c.x.id)
    test = self()

    client =
      start_supervised!(
        {Task,
         fn ->
           send(test, {:admitted, admitted_backend(sessions, first["nonce"])})
           receive(do: (:leave -> :ok))
         end},
        id: :client
      )

    assert_receive {:admitted, a} when is_pid(a), 2_000
    # Paused first (T8-F105), so the start's own drain cannot take "tail".
    hold_paused!(a, c.x.id, ["head"])
    {:ok, _} = Conversations.append_queued(c.x.id, "tail")
    busy_requeue!()

    Application.put_env(:swarm_code_daemon, :queue_recovery_seam, fn
      :write -> {:error, :enospc}
      _other -> :ok
    end)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:ok, %{"value" => %{"status" => "accepted"}}} = call(a, :conversation_new, %{})
    end)

    # The switch happened; the only copy of the head stays in A, with X's
    # entry and claim, and A does not retire.
    refute :sys.get_state(a).opts[:conversation_id] == c.x.id
    assert QueueState.held(entry(a, c.x.id)) == ["head"]
    assert Claim.holder(c.x.id) == a
    refute QueueRecovery.pending?(c.x.id)
    assert Conversations.get(c.x.id).queued == ["tail"]
    refute Backend.retirable?(a, 5_000)

    send(client, :leave)
    assert eventually(fn -> :sys.get_state(sessions).sessions[a].clients == 0 end)
    refute Backend.handoff?(a, c.x.id, 5_000)
    expected? = match?(%{"reason" => "conversation_busy"}, open(sessions, c, c.x.id))
    assert expected?, "unexpected session.open result"
    assert Claim.holder(c.x.id) == a
    assert QueueState.held(entry(a, c.x.id)) == ["head"]

    # Storage works again: the slow retry (fired here) stores the head
    # ahead of the tail, and the entry and the claim go.
    Application.delete_env(:swarm_code_daemon, :busy_write_seam)
    Application.delete_env(:swarm_code_daemon, :queue_recovery_seam)
    %{timer: timer, generation: generation} = entry(a, c.x.id)
    assert is_reference(timer)
    send(a, {:timeout, timer, {:queue_retry, c.x.id, generation}})
    assert eventually(fn -> entry(a, c.x.id) == nil end)
    assert Conversations.get(c.x.id).queued == ["head", "tail"]
    refute QueueRecovery.pending?(c.x.id)
    assert Claim.holder(c.x.id) == nil
  end

  test "F123: a file where the journal folder belongs is no journal; an idle backend retires",
       c do
    dir = QueueRecovery.dir()
    File.rm_rf!(dir)
    File.mkdir_p!(Path.dirname(dir))
    File.write!(dir, "not a folder")
    on_exit(fn -> File.rm(dir) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        refute QueueRecovery.pending?(c.x.id)
        refute Claim.queued?(c.x.id)
        # GA3b (GA3-Q6): retirement is gated until the test holds a monitor.
        gate = start_supervised!({Agent, fn -> false end}, id: :gate)

        sessions =
          sessions(c,
            grace_ms: 10,
            idle_check_ms: 10,
            retirable?: fn b -> Agent.get(gate, & &1) and Backend.retirable?(b, 5_000) end
          )

        assert open(sessions, c, c.x.id)["status"] == "opened", "expected session.open to succeed"
        [backend] = Map.keys(:sys.get_state(sessions).sessions)
        ref = Process.monitor(backend)
        Agent.update(gate, fn _ -> true end)
        assert_receive {:DOWN, ^ref, :process, ^backend, _}, 2_000
        :ok = QueueRecovery.restore()
      end)

    lines = Regex.scan(~r/the journal folder is not a folder that can be read/, log)
    diagnosed? = length(lines) == 1 and log =~ dir
    assert diagnosed?, "expected one journal folder diagnostic with its path"
  end

  test "G2: an open whose caller left after its holder stopped keeps its backend, which drains",
       c do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    calls = start_supervised!({Agent, fn -> 0 end}, id: :calls)
    test = self()

    # The third open of X (the one run again after its holder's handoff)
    # waits for the test before it opens.
    opener = fn params, env, reattachable ->
      if Agent.get_and_update(calls, &{&1, &1 + 1}) == 2 do
        send(test, {:reopening, self()})
        receive(do: (:go -> :ok))
      end

      Sessions.open_session(params, env, reattachable)
    end

    sessions =
      sessions(c,
        opener: opener,
        retirable?: fn _ -> false end,
        reuse?: fn _backend, _conversation, _params -> false end
      )

    first = open(sessions, c, x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(x.id)
    ref = Process.monitor(holder)
    ^holder = visit(sessions, first)
    # Its client left a stored prompt behind a paused queue. Paused first
    # (gate C, T8-F105): the open answers once the backend's init returned,
    # before it handled its own `{:drain_queue, id}`; `hold_paused!/3`'s
    # `:sys` call is answered after it, so that drain cannot take the prompt.
    hold_paused!(holder, x.id, [])
    {:ok, _} = Conversations.append_queued(x.id, "queued")

    params = %{
      "project_root" => c.world.root,
      "conversation" => x.id,
      "approval_mode" => nil,
      "extra_read_roots" => [],
      "interactive" => true,
      "effort" => nil
    }

    second =
      Task.Supervisor.async_nolink(callers, fn ->
        RequestRouter.call(
          sessions,
          self(),
          Ecto.UUID.generate(),
          @global,
          %ServiceRequest{operation: :session_open, params: params, timeout_ms: 5_000}
        )
      end)

    assert_receive {:reopening, reopener}, 5_000
    # The holder was stopped for this open; then the open's caller goes.
    assert_receive {:DOWN, ^ref, :process, ^holder, _}, 2_000
    :ok = Task.Supervisor.terminate_child(callers, second.pid)
    assert eventually(fn -> :sys.get_state(sessions).callers == %{} end)
    send(reopener, :go)

    # The new backend is kept as a session nobody is connected to, and it
    # drains the conversation's queue.
    assert eventually(fn -> user_texts(x.id) == ["queued"] end, 600)
    assert eventually(fn -> drained?(x.id) end, 600)
    [kept] = Map.keys(:sys.get_state(sessions).sessions)
    refute kept == holder
    assert Claim.holder(x.id) == kept
    assert :sys.get_state(sessions).sessions[kept].clients == 0, "expected no clients"
  end

  # T8-F1 round 2: the G2 handoff again, with the serve's close between the
  # holder's stop and the reopen: the replacement backend starts after
  # `Sessions.quiesce/2`, so it starts closing and its queue stays stored.
  test "T8-F1: a backend a handoff starts after the quiesce never drains its queue", c do
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    calls = start_supervised!({Agent, fn -> 0 end}, id: :calls)
    test = self()

    opener = fn params, env, reattachable ->
      if Agent.get_and_update(calls, &{&1, &1 + 1}) == 2 do
        send(test, {:reopening, self()})
        receive(do: (:go -> :ok))
      end

      Sessions.open_session(params, env, reattachable)
    end

    sessions =
      sessions(c,
        opener: opener,
        retirable?: fn _ -> false end,
        reuse?: fn _backend, _conversation, _params -> false end
      )

    first = open(sessions, c, x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(x.id)
    ref = Process.monitor(holder)
    ^holder = visit(sessions, first)
    hold_paused!(holder, x.id, [])
    {:ok, _} = Conversations.append_queued(x.id, "queued")
    runs_before = length(Conversations.list_runs(x.id))

    params = %{
      "project_root" => c.world.root,
      "conversation" => x.id,
      "approval_mode" => nil,
      "extra_read_roots" => [],
      "interactive" => true,
      "effort" => nil
    }

    second =
      Task.Supervisor.async_nolink(callers, fn ->
        RequestRouter.call(
          sessions,
          self(),
          Ecto.UUID.generate(),
          @global,
          %ServiceRequest{operation: :session_open, params: params, timeout_ms: 5_000}
        )
      end)

    assert_receive {:reopening, reopener}, 5_000
    assert_receive {:DOWN, ^ref, :process, ^holder, _}, 2_000
    :ok = Task.Supervisor.terminate_child(callers, second.pid)
    assert eventually(fn -> :sys.get_state(sessions).callers == %{} end)

    # The close: no backend is listed (the holder is gone), the flag is set.
    assert Sessions.quiesce(sessions, 5_000) == :ok
    send(reopener, :go)

    assert eventually(fn -> map_size(:sys.get_state(sessions).sessions) == 1 end, 250)
    [kept] = Map.keys(:sys.get_state(sessions).sessions)
    refute kept == holder
    assert Claim.holder(x.id) == kept
    # Barriers: the init's own `{:drain_queue, id}` and any drain it sends
    # itself are handled before these answers.
    for _ <- 1..3, do: :sys.get_state(kept)

    assert Conversations.get(x.id).queued == ["queued"]
    assert user_texts(x.id) == []
    assert length(Conversations.list_runs(x.id)) == runs_before
    assert %{closing: true} = :sys.get_state(kept)
  end

  test "RunReaper cancels a pending chain even without a registered run", c do
    test = self()
    id = c.x.id

    chain =
      start_supervised!(
        {Task,
         fn ->
           {:ok, _} =
             Registry.register(SwarmCode.Domain.Registry, {:chain, id, Ecto.UUID.generate()}, nil)

           send(test, :registered)

           receive do
             :cancel_chain -> send(test, :cancelled)
           end
         end}
      )

    ref = Process.monitor(chain)
    assert_receive :registered, 5_000
    refute id in LiveRuns.conversation_ids()
    assert :ok = stop_supervised(RunReaper)
    assert_received :cancelled
    assert_receive {:DOWN, ^ref, :process, ^chain, :normal}, 1_000
  end

  test "GA5-T1: RunReaper stops a live run and waits for its end while the Repo is up", c do
    test = self()

    # The first model call holds until the run is stopped; the test learns it began.
    reply = fn _turn ->
      send(test, :model_call_held)
      receive(do: (:never_sent -> {:text, "never"}))
    end

    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, reply)
    {:ok, run_id} = Engine.start_chat_turn(x, "hold on")
    assert eventually(fn -> run_id in Enum.map(LiveRuns.all(), & &1.run_id) end)
    assert_receive :model_call_held, 5_000

    # Temporary: the test supervisor must not start it again after the stop below.
    reapers =
      start_supervised!(%{
        id: :reapers,
        start: {Supervisor, :start_link, [[RunReaper], [strategy: :one_for_one]]},
        type: :supervisor,
        restart: :temporary
      })

    :ok = Supervisor.stop(reapers)

    assert LiveRuns.all() == []
    statuses = x.id |> Conversations.list_runs() |> Enum.map(&{&1.id, &1.status})
    assert {run_id, "running"} not in statuses
    assert Enum.any?(statuses, fn {id, _status} -> id == run_id end)
  end

  defp provider!(attrs) do
    {:ok, provider} =
      Providers.create(
        Map.merge(
          %{kind: "openai_compatible", base_url: "https://saved.invalid/v1", api_key: "saved"},
          attrs
        )
      )

    Cache.clear()
    provider
  end

  # -- the /sessions page on a serve ------------------------------------------

  defp act!(backend, action, ids) do
    assert {:ok, %{"value" => %{"status" => "accepted", "result" => result}}} =
             call(backend, :conversations_act, %{
               "action" => action,
               "ids" => ids,
               "title" => nil
             })

    result
  end

  defp held_rows(backend) do
    assert {:ok, %{"value" => %{"items" => items}}} =
             call(backend, :conversations_page, %{
               "tab" => "project",
               "query" => nil,
               "cursor" => nil,
               "page_size" => 50,
               "byte_limit" => 100_000
             })

    for %{"held" => true, "id" => id} <- items, do: id
  end

  test "a session another terminal has open is held: archived, never deleted", c do
    theirs = conversation!(c)
    free = conversation!(c)
    {:ok, mine} = start_backend(c, c.x)
    {:ok, other} = start_backend(c, theirs)
    assert held_rows(mine) == [theirs.id]

    result = act!(mine, "delete", [theirs.id, free.id])
    assert result["done"] == 1
    assert result["refused"] == [%{"id" => theirs.id, "reason" => "held"}]
    assert Repo.get(Conversation, theirs.id)
    # The claim of a delete goes with its session.
    refute Repo.get(Conversation, free.id)
    assert Claim.holder(free.id) == nil

    # Archiving stops nothing there.
    assert act!(mine, "archive", [theirs.id])["done"] == 1
    assert Claim.holder(theirs.id) == other
    assert Process.alive?(other)
  end

  test "a session whose terminal left is not marked as held, and still not deleted", c do
    theirs = conversation!(c)
    idle = :ets.new(:idle, [:set, :public])
    {:ok, mine} = start_backend(c, c.x, serve_idle: idle)
    {:ok, other} = start_backend(c, theirs)
    assert held_rows(mine) == [theirs.id]
    :ets.insert(idle, {other, true})
    assert held_rows(mine) == []

    assert act!(mine, "delete", [theirs.id])["refused"] == [
             %{"id" => theirs.id, "reason" => "held"}
           ]
  end

  # -- GB4 (B07): skip_held ---------------------------------------------------

  # Three conversations in `latest`'s order: newest, middle, oldest (`c.x`).
  defp ordered!(c) do
    newest = conversation!(c)
    middle = conversation!(c)
    now = DateTime.utc_now()

    for {conversation, hours} <- [{newest, 1}, {middle, 2}, {c.x, 3}] do
      at = DateTime.add(now, -hours * 3_600, :second)

      Repo.update_all(from(v in Conversation, where: v.id == ^conversation.id),
        set: [updated_at: at]
      )
    end

    {newest, middle}
  end

  defp skip_params(c, extra) do
    Map.merge(
      %{
        "project_root" => c.world.root,
        "conversation" => "latest",
        "approval_mode" => nil,
        "extra_read_roots" => [],
        "interactive" => true,
        "effort" => nil,
        "skip_held" => true
      },
      extra
    )
  end

  # Only the outcome's kind and conversation: a failure never prints the session.
  defp opened_shape({:ok, session}), do: {:ok, session.conversation.id}
  defp opened_shape({:held, pid, id, session}), do: {:held, pid, id, session.conversation.id}
  defp opened_shape({:error, reason, detail}), do: {:error, reason, detail}
  defp opened_shape(_other), do: :unexpected

  test "GB4: skip_held opens the newest conversation no connected session holds", c do
    {newest, middle} = ordered!(c)
    {:ok, holder} = start_backend(c, newest)
    assert Claim.holder(newest.id) == holder

    # (a) the newest is held by a connected holder: the next newest opens.
    expected? = opened_shape(Sessions.open_session(skip_params(c, %{}), %{})) == {:ok, middle.id}
    assert expected?, "unexpected skip_held selection"

    # (d) the same state without skip_held (an explicit latest) is refused (Q3).
    for params <- [
          Map.delete(skip_params(c, %{}), "skip_held"),
          skip_params(c, %{"skip_held" => false})
        ] do
      expected? =
        opened_shape(Sessions.open_session(params, %{})) ==
          {:error, :conversation_busy, %{"why" => "open"}}

      assert expected?, "unexpected skip_held selection"
    end

    # An explicit id of the held conversation is refused with skip_held too.
    expected? =
      opened_shape(Sessions.open_session(skip_params(c, %{"conversation" => newest.id}), %{})) ==
        {:error, :conversation_busy, %{"why" => "open"}}

    assert expected?, "unexpected skip_held selection"

    # (c) a holder the table could reattach counts as free: it is named.
    expected? =
      opened_shape(Sessions.open_session(skip_params(c, %{}), %{}, MapSet.new([holder]))) ==
        {:held, holder, newest.id, newest.id}

    assert expected?, "unexpected skip_held selection"

    assert Claim.holder(newest.id) == holder
  end

  test "GB4: skip_held opens a new conversation when every one is held", c do
    {newest, middle} = ordered!(c)
    held = [newest, middle, c.x]
    for conversation <- held, do: {:ok, _} = start_backend(c, conversation)

    result = Sessions.open_session(skip_params(c, %{}), %{})
    # GB6-F101: `assert/2` is a function, so a pattern given to it fails as
    # a MatchError and never shows its message; match? keeps the message.
    opened = opened_shape(result)
    assert match?({:ok, _id}, opened), "expected a new conversation id"
    {:ok, id} = opened
    refute id in Enum.map(held, & &1.id)
    created? = match?({:ok, %{created: %{conversation: true}}}, result)
    assert created?, "expected a new conversation"
    assert Repo.get(Conversation, id).project_id == c.project.id
  end

  test "GB4: skip_held passes over a queued conversation under an own approval", c do
    {newest, middle} = ordered!(c)
    {:ok, _} = Conversations.append_queued(newest.id, "stored")
    own = %{"approval_mode" => "read_only"}

    # (e) nobody holds the newest, but its queue would run under this mode.
    expected? = opened_shape(Sessions.open_session(skip_params(c, own), %{})) == {:ok, middle.id}
    assert expected?, "unexpected skip_held selection"

    # Without skip_held the same open is refused as queued; with the
    # project's policy the queued conversation is free.
    expected? =
      opened_shape(Sessions.open_session(Map.delete(skip_params(c, own), "skip_held"), %{})) ==
        {:error, :conversation_busy, %{"why" => "queued"}}

    assert expected?, "unexpected skip_held selection"

    expected? = opened_shape(Sessions.open_session(skip_params(c, %{}), %{})) == {:ok, newest.id}
    assert expected?, "unexpected skip_held selection"
  end

  test "GB4: through the table, a skip_held open beside a connected session takes another", c do
    {newest, middle} = ordered!(c)
    sessions = sessions(c, retirable?: fn _ -> false end)
    first = open(sessions, c, newest.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    # This test process is the first session's client.
    admitted? = is_pid(admitted_backend(sessions, first["nonce"]))
    assert admitted?, "expected the first session to be admitted"

    second = open(sessions, c, "latest", %{"skip_held" => true})
    assert second["status"] == "opened", "expected session.open to succeed"
    assert second["conversation_id"] == middle.id

    third = open(sessions, c, "latest")

    assert {third["status"], third["reason"]} == {"refused", "conversation_busy"},
           "expected a busy refusal"
  end

  # -- pass 89a admission lane ------------------------------------------------

  # A2 (Q3): two opens that name no conversation, both before either
  # client's hello, take different conversations: the first answered open
  # reserves its session, so the second passes it over instead of taking it
  # (and revoking the first nonce). A named open of the reserved one is busy.
  test "A2: two skip_held opens before any hello take different conversations", c do
    {newest, middle} = ordered!(c)
    sessions = sessions(c, retirable?: fn _ -> false end)

    first = open(sessions, c, "latest", %{"skip_held" => true})

    assert {first["status"], first["conversation_id"]} == {"opened", newest.id},
           "expected the newest conversation"

    second = open(sessions, c, "latest", %{"skip_held" => true})

    assert {second["status"], second["conversation_id"]} == {"opened", middle.id},
           "expected the next newest conversation"

    named = open(sessions, c, newest.id)

    assert {named["status"], named["reason"]} == {"refused", "conversation_busy"},
           "expected a busy refusal"

    # Both nonces admit their own backend.
    holder = Claim.holder(newest.id)
    assert ^holder = admitted_backend(sessions, first["nonce"])
    other = Claim.holder(middle.id)
    assert ^other = admitted_backend(sessions, second["nonce"])
    refute holder == other
  end

  # E35 (+ OOS11): an open that names no conversation passes over one whose
  # idle holder it could neither reuse (another read folder) nor take over
  # (a `!cmd` runs there), and keeps paging: the first free conversation is
  # on the second page. A named open of the held one stays busy (Q3), and
  # nothing the holder owns stops. With the holder's own read folder the
  # same open reuses it, its command still running.
  test "E35: skip_held passes over an idle holder it cannot take, onto the next page", c do
    extra = Path.join(c.world.root, "extra-#{System.unique_integer([:positive])}")
    File.mkdir_p!(extra)
    release = Path.join(c.world.root, "release-#{System.unique_integer([:positive])}")
    sessions = sessions(c, retirable?: fn _ -> false end)
    test = self()

    newest = conversation!(c)
    first = open(sessions, c, newest.id, %{"extra_read_roots" => [extra]})
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(newest.id)
    ^holder = visit(sessions, first)

    try do
      scope = %Scope{kind: :conversation, id: newest.id, generation: 1}
      command = "while [ ! -e #{release} ]; do sleep 0.05; done"

      assert {:ok, %{"value" => %{"status" => "accepted"}}} =
               call(holder, :shell_run, %{"command" => command}, scope)

      # The next 49 are held outside the table; `c.x` is free and older.
      others = for _ <- 1..49, do: conversation!(c)

      start_supervised!(
        {Task,
         fn ->
           for other <- others, do: :ok = Claim.take(other.id)
           send(test, :claimed)
           receive(do: (:never -> :ok))
         end},
        id: :outside_holder
      )

      assert_receive :claimed, 5_000
      now = DateTime.utc_now()
      order = [{newest, 1} | Enum.with_index(others, 2)] ++ [{c.x, 3_600}]

      for {conversation, seconds} <- order do
        Repo.update_all(from(v in Conversation, where: v.id == ^conversation.id),
          set: [updated_at: DateTime.add(now, -seconds, :second)]
        )
      end

      implicit = open(sessions, c, "latest", %{"skip_held" => true})

      assert {implicit["status"], implicit["conversation_id"]} == {"opened", c.x.id},
             "expected the free conversation on the second page"

      named = open(sessions, c, newest.id)

      assert {named["status"], named["reason"]} == {"refused", "conversation_busy"},
             "expected a busy refusal"

      assert Claim.holder(newest.id) == holder
      assert :sys.get_state(holder).shell != nil

      # Opened like the holder: the same implicit open reuses it, and its
      # command goes on.
      reused = open(sessions, c, "latest", %{"skip_held" => true, "extra_read_roots" => [extra]})

      assert {reused["status"], reused["conversation_id"]} == {"opened", newest.id},
             "expected the reusable holder's conversation"

      assert ^holder = admitted_backend(sessions, reused["nonce"])
      assert :sys.get_state(holder).shell != nil
    after
      File.write!(release, "")
    end

    assert eventually(fn -> :sys.get_state(holder).shell == nil end, 400)
  end

  # E35 (the lost pick): an open that names no conversation picked the
  # newest, which nobody held when its scan looked. Before its backend
  # started, another session switched into it (the barrier: the backend's
  # spec waits for the test). The backend's claim then fails; the open goes
  # on scanning after its pick, in its own task, and opens the next free
  # conversation instead of answering conversation_busy. Nothing is created
  # and the switching session keeps what it took.
  test "E35: a pick another session takes before the backend starts; the scan goes on", c do
    {newest, middle} = ordered!(c)
    test = self()

    # The switching session started on a conversation older than both.
    start_on = conversation!(c)

    Repo.update_all(from(v in Conversation, where: v.id == ^start_on.id),
      set: [updated_at: DateTime.add(DateTime.utc_now(), -5 * 3_600, :second)]
    )

    {:ok, switcher} = start_backend(c, start_on)

    gated = fn session, params, epoch, words ->
      if session.conversation.id == newest.id do
        send(test, {:spec_gate, self()})
        receive(do: (:go -> :ok))
      end

      Sessions.backend_spec(session, params, epoch, words)
    end

    sessions = sessions(c, retirable?: fn _ -> false end, backend_spec: gated)
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    count = Repo.aggregate(Conversation, :count)

    implicit =
      Task.Supervisor.async_nolink(callers, fn ->
        open(sessions, c, "latest", %{"skip_held" => true})
      end)

    assert_receive {:spec_gate, gate}, 5_000

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             call(switcher, :conversation_open, %{"conversation_id" => newest.id})

    assert Claim.holder(newest.id) == switcher
    send(gate, :go)
    assert {:ok, value} = Task.yield(implicit, 10_000)

    assert {value["status"], value["conversation_id"]} == {"opened", middle.id},
           "expected the next free conversation"

    assert Claim.holder(newest.id) == switcher
    opened = admitted_backend(sessions, value["nonce"])
    assert is_pid(opened)
    assert Claim.holder(middle.id) == opened
    assert Repo.aggregate(Conversation, :count) == count
  end

  # A1 with a holder an `ncode --resume ID` could not take as it is: an
  # idle serve session that holds the conversation with another read folder
  # and a running `!cmd`. A switch into it from another session, by
  # conversation.open and by /resume, is refused without asking that holder
  # in the backend's callback; the words come from the holder's own facts
  # and name what opens it: once its work has ended, or now with its
  # folders. Both work, and the words follow the facts (plain once the
  # command ended). The switching session stays where it was.
  test "A1: a switch into a holder that cannot hand over names what opens it, which works", c do
    extra = Path.join(c.world.root, "extra-#{System.unique_integer([:positive])}")
    File.mkdir_p!(extra)
    release = Path.join(c.world.root, "release-#{System.unique_integer([:positive])}")
    sessions = sessions(c, retirable?: fn _ -> false end)

    target = conversation!(c)
    first = open(sessions, c, target.id, %{"extra_read_roots" => [extra]})
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(target.id)
    ^holder = visit(sessions, first)

    own = conversation!(c)
    other = open(sessions, c, own.id)
    assert other["status"] == "opened", "expected session.open to succeed"
    switcher = Claim.holder(own.id)
    own_scope = %Scope{kind: :conversation, id: own.id, generation: 1}

    try do
      command = "while [ ! -e #{release} ]; do sleep 0.05; done"

      assert {:ok, %{"value" => %{"status" => "accepted"}}} =
               call(
                 holder,
                 :shell_run,
                 %{"command" => command},
                 %Scope{kind: :conversation, id: target.id, generation: 1}
               )

      roots = :sys.get_state(holder).extra_read_roots
      assert roots != []
      expected = Backend.resume_words(target.id, {:folders, roots})

      switches = [
        {:conversation_open, %{"conversation_id" => target.id}, @global},
        {:dispatch_send,
         %{
           "action" => "send",
           "text" => "/resume #{target.id}",
           "target" => %{"kind" => "main", "id" => nil},
           "attachment_refs" => []
         }, own_scope}
      ]

      for {operation, params, scope} <- switches do
        assert {:ok, %{"value" => outcome}} = call(switcher, operation, params, scope)

        assert %{"status" => "rejected", "reason" => %{"code" => "busy", "text" => text}} =
                 outcome

        assert text == expected
        # A1: the condition and the whole command first, then the folders' way.
        assert String.starts_with?(
                 text,
                 "After pending work ends: ncode --resume #{target.id}, or now with its " <>
                   "--add-dir folders (#{Enum.join(roots, ", ")})"
               )
      end

      assert :sys.get_state(switcher).opts[:conversation_id] == own.id
      assert Claim.holder(target.id) == holder
      assert :sys.get_state(holder).shell != nil

      # What the words say opens it now: the holder's folders (a reuse; its
      # command goes on).
      now = open(sessions, c, target.id, %{"extra_read_roots" => [extra]})
      assert now["status"] == "opened", "expected the open with the folders to succeed"
      assert ^holder = visit(sessions, now)
      assert :sys.get_state(holder).shell != nil

      # Once its command has ended, the plain command opens it (a handoff),
      # and the words say so.
      File.write!(release, "")
      assert eventually(fn -> :sys.get_state(holder).shell == nil end, 400)

      assert {:ok, %{"value" => %{"reason" => %{"text" => plain}}}} =
               call(switcher, :conversation_open, %{"conversation_id" => target.id})

      assert plain == Backend.resume_words(target.id, :plain)

      later = open(sessions, c, target.id)
      assert later["status"] == "opened", "expected the plain open to succeed"
      refute Claim.holder(target.id) == holder
      assert Claim.holder(target.id) == admitted_backend(sessions, later["nonce"])
    after
      File.write!(release, "")
    end
  end

  # pass 89a docs-sync lane: the README and AGENTS.md say the words follow the
  # holder's extra read folders now, not how it was opened. A holder opened
  # without --add-dir that added a folder with `/add-dir` names its folders,
  # a plain `ncode --resume ID` does not take it over while its `!cmd` runs,
  # and an open given that folder with --add-dir does.
  test "A1: a folder added with /add-dir counts like an --add-dir one", c do
    extra = Path.join(c.world.root, "extra-#{System.unique_integer([:positive])}")
    File.mkdir_p!(extra)
    release = Path.join(c.world.root, "release-#{System.unique_integer([:positive])}")
    sessions = sessions(c, retirable?: fn _ -> false end)

    target = conversation!(c)
    first = open(sessions, c, target.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(target.id)
    ^holder = visit(sessions, first)
    assert :sys.get_state(holder).extra_read_roots == []

    target_scope = %Scope{kind: :conversation, id: target.id, generation: 1}

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             call(
               holder,
               :dispatch_send,
               %{
                 "action" => "send",
                 "text" => "/add-dir #{extra}",
                 "target" => %{"kind" => "main", "id" => nil},
                 "attachment_refs" => []
               },
               target_scope
             )

    roots = :sys.get_state(holder).extra_read_roots
    assert [_one] = roots

    own = conversation!(c)
    other = open(sessions, c, own.id)
    assert other["status"] == "opened", "expected session.open to succeed"
    switcher = Claim.holder(own.id)

    try do
      command = "while [ ! -e #{release} ]; do sleep 0.05; done"

      assert {:ok, %{"value" => %{"status" => "accepted"}}} =
               call(holder, :shell_run, %{"command" => command}, target_scope)

      assert {:ok, %{"value" => outcome}} =
               call(switcher, :conversation_open, %{"conversation_id" => target.id})

      assert %{"status" => "rejected", "reason" => %{"code" => "busy", "text" => text}} = outcome
      assert text == Backend.resume_words(target.id, {:folders, roots})
      refute text == Backend.resume_words(target.id, :plain)

      # A plain open (no --add-dir) is not a reuse: refused, the holder and
      # its command go on.
      assert %{"status" => "refused", "reason" => "conversation_busy"} =
               open(sessions, c, target.id)

      assert Claim.holder(target.id) == holder
      assert :sys.get_state(holder).shell != nil

      # An open given the folder with --add-dir reuses it; its command goes on.
      now = open(sessions, c, target.id, %{"extra_read_roots" => [extra]})
      assert now["status"] == "opened", "expected the open with the folder to succeed"
      assert ^holder = visit(sessions, now)
      assert :sys.get_state(holder).shell != nil
    after
      File.write!(release, "")
    end
  end

  # A1, the refusal's durable completion: `/resume ID` into an idle holder is
  # a command, so its refusal is ledgered. The answer, and its replay from
  # memory, come from the backend at once; the ledger row is written by
  # owned work (`work.ledger_complete`, gated here), never in a callback of
  # the backend, which answers while that write waits. Once written, a fresh
  # backend of the project replays the same refusal from the ledger. A
  # refusal cut short by a switch away (its job cancelled while it reads the
  # holder's facts, gated here) answers the words that hold, and its row is
  # written once too, by the same owned path.
  test "A1: a switch's refusal is ledgered by owned work, exactly once", c do
    test = self()
    sessions = sessions(c, retirable?: fn _ -> false end)
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)

    target = conversation!(c)
    first = open(sessions, c, target.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(target.id)
    ^holder = visit(sessions, first)

    gated_write = fn project_id, request_id, reply ->
      send(test, {:ledger, self(), request_id})
      receive(do: (:write -> CommandLedger.complete(project_id, request_id, reply)))
    end

    gated_route = fn backend, conversation_id, timeout ->
      send(test, {:route, self()})
      receive(do: (:read -> Backend.resume_route(backend, conversation_id, timeout)))
    end

    own = conversation!(c)

    {:ok, switcher} =
      start_backend(c, own,
        serve_idle: :sys.get_state(sessions).idle_table,
        work: %{ledger_complete: gated_write, resume_route: gated_route}
      )

    scope = %Scope{kind: :conversation, id: own.id, generation: 1}

    resume = fn request_id ->
      {:service_request, request_id, scope,
       %ServiceRequest{
         operation: :dispatch_send,
         params: %{
           "action" => "send",
           "text" => "/resume #{target.id}",
           "target" => %{"kind" => "main", "id" => nil},
           "attachment_refs" => []
         },
         timeout_ms: 5_000
       }}
    end

    ask = fn request_id ->
      Task.Supervisor.async_nolink(callers, fn ->
        GenServer.call(switcher, resume.(request_id), 10_000)
      end)
    end

    # Answered once the holder's facts are read, before its row is written.
    asking = ask.("a1-ledger-1")
    assert_receive {:route, reader}, 2_000
    send(reader, :read)
    assert {:ok, reply} = Task.yield(asking, 5_000)

    assert {:ok, %{"value" => %{"status" => "rejected", "reason" => %{"text" => words}}}} =
             reply

    assert words == Backend.resume_words(target.id, :plain)

    # The write waits; meanwhile the backend answers, and the same request
    # replays from memory (nothing runs or is written again).
    assert_receive {:ledger, writer, "a1-ledger-1"}, 2_000
    assert GenServer.call(switcher, resume.("a1-ledger-1"), 2_000) == reply
    assert :sys.get_state(switcher).opts[:conversation_id] == own.id
    send(writer, :write)
    assert eventually(fn -> :sys.get_state(switcher).ledger_settles == %{} end)
    refute_received {:ledger, _, "a1-ledger-1"}

    # Cut short: a switch away cancels the job while it reads the facts.
    cut = ask.("a1-ledger-2")
    assert_receive {:route, stuck}, 2_000
    stuck_ref = Process.monitor(stuck)
    free = conversation!(c)

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             call(switcher, :conversation_open, %{"conversation_id" => free.id})

    assert {:ok, cut_reply} = Task.yield(cut, 5_000)

    assert {:ok, %{"value" => %{"status" => "rejected", "reason" => %{"text" => held}}}} =
             cut_reply

    assert held == Backend.resume_words(target.id, :unknown)
    assert_receive {:DOWN, ^stuck_ref, :process, ^stuck, _}, 2_000
    assert_receive {:ledger, writer2, "a1-ledger-2"}, 2_000
    send(writer2, :write)
    assert eventually(fn -> :sys.get_state(switcher).ledger_settles == %{} end)
    refute_received {:ledger, _, "a1-ledger-2"}

    # Both written: a fresh backend of that conversation (the switcher has
    # left it, so its own scope check refuses that scope now) replays each
    # refusal from the ledger.
    assert eventually(fn -> Claim.holder(own.id) == nil end)
    {:ok, other} = start_backend(c, own)
    assert GenServer.call(other, resume.("a1-ledger-1"), 5_000) == reply
    assert GenServer.call(other, resume.("a1-ledger-2"), 5_000) == cut_reply
    assert Claim.holder(target.id) == holder
  end

  # A1 ownership, on sessions of the table: a command a job answers is the
  # backend's own work from its admission until its ledger row is written.
  # The client is answered and leaves while that write waits (gated): the
  # capacity sweep (a limit of two) and a handoff (an open with another read
  # folder, so no reuse) both find the switcher busy and stop nothing. Once
  # the write lands, the sweep retires it, and a fresh backend of its
  # conversation replays the same refusal from the ledger.
  test "A1: a refusal's pending ledger write keeps its session after the client left", c do
    test = self()

    gated_write = fn project_id, request_id, reply ->
      send(test, {:ledger, self(), request_id})
      receive(do: (:write -> CommandLedger.complete(project_id, request_id, reply)))
    end

    s = owned_switch!(c, %{ledger_complete: gated_write})
    request = resume_request(s, "a1-owned-write", 5_000)

    assert {:ok, %{"value" => %{"status" => "rejected", "reason" => %{"text" => words}}}} =
             reply = GenServer.call(s.switcher, request, 10_000)

    assert words == Backend.resume_words(s.target.id, :plain)
    assert_receive {:ledger, writer, "a1-owned-write"}, 2_000
    leave!(s)

    fresh = waits_for_owned!(c, s)
    assert map_size(:sys.get_state(s.switcher).ledger_settles) == 1

    send(writer, :write)
    assert eventually(fn -> :sys.get_state(s.switcher).ledger_settles == %{} end)
    retired_and_replayed!(c, s, fresh, request, reply)
  end

  # A1 ownership, the interval before the write: the refusal's job still
  # reads the idle holder's facts (gated) when the client leaves. The same
  # sweep and handoff wait for it; read jobs are not kept this way. Once
  # answered (the holder's own words, not the cut-short ones), the row is
  # written, the session retires, and the refusal replays from the ledger.
  test "A1: a refusal still being decided keeps its session after the client left", c do
    test = self()

    gated_route = fn backend, conversation_id, timeout ->
      send(test, {:route, self()})
      receive(do: (:read -> Backend.resume_route(backend, conversation_id, timeout)))
    end

    s = owned_switch!(c, %{resume_route: gated_route})
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)
    request = resume_request(s, "a1-owned-job", 60_000)

    asking =
      Task.Supervisor.async_nolink(callers, fn -> GenServer.call(s.switcher, request, 70_000) end)

    assert_receive {:route, reader}, 2_000
    leave!(s)

    fresh = waits_for_owned!(c, s)

    send(reader, :read)
    assert {:ok, reply} = Task.yield(asking, 5_000)

    assert {:ok, %{"value" => %{"status" => "rejected", "reason" => %{"text" => words}}}} =
             reply

    assert words == Backend.resume_words(s.target.id, :plain)
    assert eventually(fn -> :sys.get_state(s.switcher).ledger_settles == %{} end)
    retired_and_replayed!(c, s, fresh, request, reply)
  end

  # Two sessions of a table limited to two: an idle holder of `target` that
  # runs a `!cmd` (so neither the sweep nor a handoff may take it) and the
  # switcher, a session of `own` whose backend runs with `work` (a test's
  # gates) and whose client stays until `leave!/1`.
  defp owned_switch!(c, work) do
    release = Path.join(c.world.root, "release-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.write(release, "") end)
    extra = Path.join(c.world.root, "extra-#{System.unique_integer([:positive])}")
    File.mkdir_p!(extra)
    own = conversation!(c)

    spec = fn session, params, epoch, words ->
      child = Sessions.backend_spec(session, params, epoch, words)

      if session.conversation.id == own.id do
        %{start: {module, fun, [opts]}} = child
        %{child | start: {module, fun, [Keyword.put(opts, :work, work)]}}
      else
        child
      end
    end

    sessions = sessions(c, max_sessions: 2, backend_spec: spec)

    target = conversation!(c)
    first = open(sessions, c, target.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(target.id)
    ^holder = visit(sessions, first)

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             call(
               holder,
               :shell_run,
               %{"command" => "while [ ! -e #{release} ]; do sleep 0.05; done"},
               %Scope{kind: :conversation, id: target.id, generation: 1}
             )

    assert :sys.get_state(holder).shell != nil

    second = open(sessions, c, own.id)
    assert second["status"] == "opened", "expected session.open to succeed"
    {client, switcher} = client!(sessions, second)
    assert Claim.holder(own.id) == switcher

    %{
      sessions: sessions,
      holder: holder,
      switcher: switcher,
      monitor: Process.monitor(switcher),
      client: client,
      own: own,
      target: target,
      extra: extra
    }
  end

  # A client admitted with an open's nonce that stays connected until told
  # to leave. Answers its process and the backend it was admitted to.
  defp client!(sessions, value) do
    test = self()
    ref = make_ref()

    pid =
      start_supervised!(
        {Task,
         fn ->
           case Sessions.admit(sessions, value["nonce"]) do
             {:ok, %{backend: backend}} when is_pid(backend) ->
               send(test, {:client, ref, backend})
               receive(do: (:leave -> :ok))

             _other ->
               send(test, {:client, ref, :not_admitted})
           end
         end},
        id: {:client, ref}
      )

    assert_receive {:client, ^ref, backend}, 2_000
    assert is_pid(backend), "the client was not admitted"
    {pid, backend}
  end

  defp leave!(s) do
    send(s.client, :leave)

    assert eventually(fn ->
             match?(%{clients: 0}, :sys.get_state(s.sessions).sessions[s.switcher])
           end)
  end

  defp resume_request(s, request_id, timeout_ms) do
    {:service_request, request_id, %Scope{kind: :conversation, id: s.own.id, generation: 1},
     %ServiceRequest{
       operation: :dispatch_send,
       params: %{
         "action" => "send",
         "text" => "/resume #{s.target.id}",
         "target" => %{"kind" => "main", "id" => nil},
         "attachment_refs" => []
       },
       timeout_ms: timeout_ms
     }}
  end

  # The switcher's command is still its own work: a third session finds no
  # slot (the holder's `!cmd` keeps the holder too), and an open of the
  # switcher's conversation with another read folder (no reuse) is busy.
  # Nothing stopped. Answers the conversation the refused open named.
  defp waits_for_owned!(c, s) do
    fresh = conversation!(c)
    no_slot = open(s.sessions, c, fresh.id)
    assert {no_slot["status"], no_slot["reason"]} == {"refused", "capacity_exceeded"}
    handoff = open(s.sessions, c, s.own.id, %{"extra_read_roots" => [s.extra]})
    assert {handoff["status"], handoff["reason"]} == {"refused", "conversation_busy"}
    monitor = s.monitor
    switcher = s.switcher
    refute_received {:DOWN, ^monitor, :process, ^switcher, _}
    assert Claim.holder(s.own.id) == switcher
    assert is_map_key(:sys.get_state(s.sessions).sessions, switcher)
    assert :sys.get_state(s.holder).shell != nil
    fresh
  end

  # Its command settled, the switcher is the session the sweep may take: the
  # refused open now opens, the switcher stopped. A fresh backend of its
  # conversation replays the refusal from the ledger.
  defp retired_and_replayed!(c, s, fresh, request, reply) do
    assert open(s.sessions, c, fresh.id)["status"] == "opened", "the sweep took no slot"
    monitor = s.monitor
    switcher = s.switcher
    assert_receive {:DOWN, ^monitor, :process, ^switcher, _}, 5_000
    assert Claim.holder(s.target.id) == s.holder
    assert eventually(fn -> Claim.holder(s.own.id) == nil end)

    {:ok, other} = start_backend(c, s.own)
    assert GenServer.call(other, request, 5_000) == reply
  end

  # -- gate C: the queue lane ---------------------------------------------------

  # The only copy of an accepted prompt, held in memory and not paused: a
  # drain popped it, its start failed and the database refused it back. The
  # hold is set here and the real drain runs on it: its put-back meets the
  # busy seam and arms a retry.
  defp hold_unpaused!(backend, conversation_id, text) do
    :sys.replace_state(backend, fn state ->
      {queues, _generation} = QueueState.activate(state.queues, conversation_id)
      %{state | queues: QueueState.hold(queues, conversation_id, text)}
    end)

    generation = entry(backend, conversation_id).generation
    send(backend, {:drain_queue, conversation_id, generation})

    assert eventually(fn ->
             match?(%{timer: timer} when is_reference(timer), entry(backend, conversation_id))
           end)
  end

  # A seam step that waits for the test once (the first call only), telling
  # the test which process reached it.
  defp hold_once(test, tag) do
    armed = :atomics.new(1, [])

    fn ->
      if :atomics.compare_exchange(armed, 1, 0, 1) == :ok do
        send(test, {tag, self()})
        receive(do: (:go -> :ok))
      end

      :ok
    end
  end

  @tag capture_log: true
  test "E30/GA3-L1/S2: a held head keeps its idle backend from a handoff; it is stored and runs once",
       c do
    on_exit(fn ->
      Application.delete_env(:swarm_code_daemon, :busy_write_seam)
      Application.delete_env(:swarm_code_daemon, :queue_recovery_seam)
    end)

    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    sessions = sessions(c, grace_ms: 60_000)
    first = open(sessions, c, x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(x.id)
    ref = Process.monitor(holder)

    # The database refuses the put-back, and no journal could be written
    # either: a stop would lose the prompt (terminate's hand-over).
    busy_requeue!()

    Application.put_env(:swarm_code_daemon, :queue_recovery_seam, fn
      :write -> {:error, :enospc}
      _other -> :ok
    end)

    hold_unpaused!(holder, x.id, "head")
    # Its client came and left: the holder is idle.
    ^holder = visit(sessions, first)
    refute Backend.handoff?(holder, x.id, 5_000)

    # S2: an own policy's reopen, and (E30) one with another read folder:
    # neither is reused, and neither hands the holder over.
    extra = Path.join(c.world.root, "extra-#{System.unique_integer([:positive])}")
    File.mkdir_p!(extra)

    for params <- [%{"approval_mode" => "read_only"}, %{"extra_read_roots" => [extra]}] do
      reply = open(sessions, c, x.id, params)
      refused? = reply["status"] == "refused" and reply["reason"] == "conversation_busy"
      assert refused?, "expected conversation_busy"
    end

    refute_received {:DOWN, ^ref, :process, ^holder, _}
    assert Claim.holder(x.id) == holder
    assert QueueState.held(entry(holder, x.id)) == ["head"]
    assert Conversations.get(x.id).queued in [nil, []]

    # Storage works again: the holder's own retry stores the head and runs
    # it, exactly once.
    Application.delete_env(:swarm_code_daemon, :busy_write_seam)
    Application.delete_env(:swarm_code_daemon, :queue_recovery_seam)

    with %{timer: timer, generation: generation} when is_reference(timer) <-
           entry(holder, x.id),
         do: send(holder, {:timeout, timer, {:queue_retry, x.id, generation}})

    assert eventually(fn -> user_texts(x.id) == ["head"] end, 600)
    assert eventually(fn -> drained?(x.id) end, 600)
    assert user_texts(x.id) == ["head"]
    assert Conversations.get(x.id).queued in [nil, []]
    refute QueueRecovery.pending?(x.id)
  end

  test "F115: prompts another backend's restore stores start the idle holder's drain, in order, once",
       c do
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    {:ok, holder} = start_backend(c, x)
    # Barrier: its start's drain found nothing; it holds X with no entry.
    _ = :sys.get_state(holder)
    assert entry(holder, x.id) == nil
    # Accepted prompts of X a former holder journaled (the database was busy).
    journal!(x.id, ["head", "tail"])
    assert QueueRecovery.pending?(x.id)

    # Another backend's start restores every journal: X's prompts are stored.
    y = conversation!(c)
    {:ok, _other} = start_backend(c, y)
    refute QueueRecovery.pending?(x.id)

    # The holder drains them with no send and no restart: in order, once.
    assert eventually(fn -> user_texts(x.id) == ["head", "tail"] end, 600)
    assert eventually(fn -> drained?(x.id) end, 600)
    assert user_texts(x.id) == ["head", "tail"]
    assert Conversations.get(x.id).queued in [nil, []]
    assert Claim.holder(x.id) == holder
  end

  @tag capture_log: true
  test "F38: a journal hand-over held past the quiesce bound starts no turn once released", c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :queue_recovery_seam) end)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    sessions = sessions(c, grace_ms: 60_000, retirable?: fn _ -> false end)
    first = open(sessions, c, x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(x.id)
    _ = :sys.get_state(holder)
    {:ok, _} = Conversations.append_queued(x.id, "tail")
    journal!(x.id, ["head"])
    runs_before = length(Conversations.list_runs(x.id))
    stall = hold_once(self(), :writing)

    Application.put_env(:swarm_code_daemon, :queue_recovery_seam, fn
      :write -> stall.()
      _other -> :ok
    end)

    # The holder's drain stores the journal first; that write is held.
    send(holder, {:drain_queue, x.id})
    assert_receive {:writing, writer}, 5_000

    # The serve's close: the holder still answers within the bound.
    assert Sessions.quiesce(sessions, 500) == :ok

    # Released while the close stops the runs: stored, and nothing popped.
    send(writer, :go)
    assert eventually(fn -> match?(%{journal: nil}, entry(holder, x.id)) end)
    refute QueueRecovery.pending?(x.id)
    for _ <- 1..3, do: :sys.get_state(holder)
    assert Conversations.get(x.id).queued == ["head", "tail"]
    assert user_texts(x.id) == []
    assert length(Conversations.list_runs(x.id)) == runs_before
    assert %{closing: true} = :sys.get_state(holder)
  end

  @tag capture_log: true
  test "F38: a pop under way when the serve's close sets its flag puts the prompt back", c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :busy_write_seam) end)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    sessions = sessions(c, grace_ms: 60_000, retirable?: fn _ -> false end)
    first = open(sessions, c, x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(x.id)
    _ = :sys.get_state(holder)
    runs_before = length(Conversations.list_runs(x.id))
    stall = hold_once(self(), :popping)

    Application.put_env(:swarm_code_daemon, :busy_write_seam, fn
      :pop_queued -> stall.()
      _other -> :ok
    end)

    {:ok, _} = Conversations.append_queued(x.id, "head")
    send(holder, {:drain_queue, x.id})
    assert_receive {:popping, ^holder}, 5_000

    # The close sets the table's flag; the holder, inside its pop, does not
    # answer within the bound.
    assert Sessions.quiesce(sessions, 300) == {:error, :timeout}

    # Released while the close stops the runs: the popped prompt goes back.
    send(holder, :go)
    for _ <- 1..3, do: :sys.get_state(holder)
    assert Conversations.get(x.id).queued == ["head"]
    assert user_texts(x.id) == []
    assert length(Conversations.list_runs(x.id)) == runs_before
    assert %{closing: true} = :sys.get_state(holder)
  end

  # A seam step that waits for `target` at its `n`th call only, telling it
  # which process reached it.
  defp hold_nth(target, tag, n) do
    calls = :atomics.new(1, [])

    fn ->
      if :atomics.add_get(calls, 1, 1) == n do
        send(target, {tag, self()})
        receive(do: (:go -> :ok))
      end

      :ok
    end
  end

  # The handoff decision of the sessions table, with the race of F38 put
  # between the open's first look (call 1, real) and the lane job's commit
  # (call 2): there the holder's drain begins handing a journal of two
  # accepted prompts over; the last is stored first, and the store of the
  # other waits on the busy-write seam. Call 2 is then asked of the holder
  # for real, and its answer goes to the test with the storing process.
  # Later looks keep the holder (`false`), so the open's answer is one place.
  defp racing_handoff(test, holder, conversation_id) do
    calls = :atomics.new(1, [])

    fn backend, id ->
      case :atomics.add_get(calls, 1, 1) do
        1 ->
          Backend.handoff?(backend, id, 5_000)

        2 ->
          me = self()
          stall = hold_nth(me, :storing, 2)

          Application.put_env(:swarm_code_daemon, :busy_write_seam, fn
            :requeue_head -> stall.()
            _other -> :ok
          end)

          journal!(conversation_id, ["a", "b"])
          send(holder, {:drain_queue, conversation_id})

          receive do
            {:storing, storer} ->
              answer = Backend.handoff?(backend, id, 5_000)
              send(test, {:decided, answer, storer})
              answer
          after
            5_000 -> false
          end

        _later ->
          false
      end
    end
  end

  @tag capture_log: true
  test "F38: a journal hand-over under way keeps its idle holder; each prompt is stored once, in order",
       c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :busy_write_seam) end)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    test = self()
    tasks = start_supervised!({Task.Supervisor, []}, id: :reopens)
    decide = start_supervised!({Agent, fn -> &Backend.handoff?(&1, &2, 5_000) end})
    handoff = fn backend, id -> Agent.get(decide, & &1).(backend, id) end
    sessions = sessions(c, grace_ms: 60_000, handoff?: handoff)
    first = open(sessions, c, x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(x.id)
    ref = Process.monitor(holder)
    # Its client came and left: the holder is idle, with nothing queued.
    ^holder = visit(sessions, first)
    Agent.update(decide, fn _ -> racing_handoff(test, holder, x.id) end)

    # An open of X with another read folder (no reuse): the first look sees
    # an idle holder that may hand over.
    extra = Path.join(c.world.root, "extra-#{System.unique_integer([:positive])}")
    File.mkdir_p!(extra)

    reopen =
      Task.Supervisor.async_nolink(tasks, fn ->
        open(sessions, c, x.id, %{"extra_read_roots" => [extra]}, @journal_open_ms)
      end)

    # At the commit the hand-over is under way: `b` is stored, `a` waits.
    assert_receive {:decided, answer, storer}, 5_000
    assert Conversations.get(x.id).queued == ["b"]
    assert QueueRecovery.pending?(x.id)
    # The hand-over is the holder's own work: it does not hand over (a stop
    # would cut the store short, and the next start would store `b` again)
    # and does not retire.
    refute answer, "the holder handed over in the middle of its journal hand-over"
    refute Backend.handoff?(holder, x.id, 5_000)
    refute Backend.retirable?(holder, 5_000)

    # Released: the open hears busy, nothing stopped, and the journal is
    # stored whole and drained, in order, once.
    send(storer, :go)
    reply = Task.await(reopen, @journal_open_ms + 5_000)
    refused? = reply["status"] == "refused" and reply["reason"] == "conversation_busy"
    assert refused?, "expected conversation_busy, got #{answer_words(reply)}"
    refute_received {:DOWN, ^ref, :process, ^holder, _}
    assert Claim.holder(x.id) == holder
    assert eventually(fn -> user_texts(x.id) == ["a", "b"] end, 600)
    assert eventually(fn -> drained?(x.id) end, 600)
    assert user_texts(x.id) == ["a", "b"]
    assert Conversations.get(x.id).queued in [nil, []]
    refute QueueRecovery.pending?(x.id)
    refute_received {:DOWN, ^ref, :process, ^holder, _}
    assert Claim.holder(x.id) == holder
  end

  @tag capture_log: true
  test "F38: a journal hand-over whose queue entry went meanwhile keeps its backend until it ends",
       c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :busy_write_seam) end)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    {:ok, a} = start_backend(c, x)
    # Barrier: its start's drain found nothing.
    _ = :sys.get_state(a)
    journal!(x.id, ["a", "b"])
    stall = hold_nth(self(), :storing, 2)

    Application.put_env(:swarm_code_daemon, :busy_write_seam, fn
      :requeue_head -> stall.()
      _other -> :ok
    end)

    send(a, {:drain_queue, x.id})
    assert_receive {:storing, storer}, 5_000

    # The entry goes (as `remove_queue/2` or a deleted conversation's
    # `forget_deleted/2` takes it, effects cancelled); its hand-over runs on
    # and is still this backend's work.
    :sys.replace_state(a, fn state ->
      %{state | queues: QueueState.remove(state.queues, x.id)}
    end)

    assert entry(a, x.id) == nil
    refute Backend.handoff?(a, x.id, 5_000)
    refute Backend.retirable?(a, 5_000)

    # Released: stored whole (its holder is told, F115) and drained in order, once.
    send(storer, :go)
    assert eventually(fn -> user_texts(x.id) == ["a", "b"] end, 600)
    assert eventually(fn -> drained?(x.id) end, 600)
    assert user_texts(x.id) == ["a", "b"]
    assert Conversations.get(x.id).queued in [nil, []]
    refute QueueRecovery.pending?(x.id)
    assert eventually(fn -> Backend.handoff?(a, x.id, 5_000) end)
  end

  # Gate C (F38 round 2): the queue entry a drain leaves when its journal
  # hand-over met a busy database (`retry_queue/3`): the journal still
  # waits, nothing is held, and its retry is armed. The timer is the
  # backend's own and long; the test delivers its message.
  defp arm_queue_retry!(backend, conversation_id) do
    :sys.replace_state(backend, fn state ->
      {queues, generation} = QueueState.activate(state.queues, conversation_id)
      timer = :erlang.start_timer(60_000, self(), {:queue_retry, conversation_id, generation})
      %{state | queues: QueueState.put_timer(queues, conversation_id, timer)}
    end)

    %{timer: timer, generation: generation} = entry(backend, conversation_id)
    {timer, generation}
  end

  # The handoff decision of the sessions table with the schedule of the
  # independent check put at the commit (call 2; the open's first look, call
  # 1, is real and sees nothing waiting). At the commit the holder's queue
  # waits on a journal of two accepted prompts nobody has stored yet, its
  # retry armed; the real answer is read, and that retry reaches the holder
  # before the answer reaches the table, so it is ahead of any stop in the
  # holder's mailbox. The journal is stored last first: the second store
  # (`a`) waits for the test. Later looks keep the holder (`false`).
  defp retry_at_commit(test, holder, conversation_id) do
    calls = :atomics.new(1, [])

    fn backend, id ->
      case :atomics.add_get(calls, 1, 1) do
        1 ->
          Backend.handoff?(backend, id, 5_000)

        2 ->
          stall = hold_nth(test, :storing, 2)

          Application.put_env(:swarm_code_daemon, :busy_write_seam, fn
            :requeue_head -> stall.()
            _other -> :ok
          end)

          journal!(conversation_id, ["a", "b"])
          {timer, generation} = arm_queue_retry!(holder, conversation_id)
          answer = Backend.handoff?(backend, id, 5_000)
          _ = Process.cancel_timer(timer)
          send(holder, {:timeout, timer, {:queue_retry, conversation_id, generation}})
          send(test, {:decided, answer})
          answer

        _later ->
          false
      end
    end
  end

  # An open's answer in words for a failure message: its status and reason
  # only, never the nonce an opened answer carries.
  defp answer_words(%{"status" => status} = reply) when is_binary(status),
    do: "#{status}/#{inspect(Map.get(reply, "reason"))}"

  defp answer_words(_other), do: "an answer of another shape"

  # Everything queued has run: nothing stored or journaled is left, at least
  # `turns` user messages exist, and no run of the conversation is live.
  defp settled?(conversation_id, turns) do
    Conversations.get(conversation_id).queued in [nil, []] and
      not QueueRecovery.pending?(conversation_id) and
      length(user_texts(conversation_id)) >= turns and drained?(conversation_id)
  end

  @tag capture_log: true
  test "F38 round 2: a holder whose journal waits is not handed over; a retry ahead of the stop stores nothing twice",
       c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :busy_write_seam) end)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    test = self()
    tasks = start_supervised!({Task.Supervisor, []}, id: :reopens)
    decide = start_supervised!({Agent, fn -> &Backend.handoff?(&1, &2, 5_000) end})
    handoff = fn backend, id -> Agent.get(decide, & &1).(backend, id) end
    sessions = sessions(c, grace_ms: 60_000, handoff?: handoff)
    first = open(sessions, c, x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(x.id)
    ref = Process.monitor(holder)
    # Its client came and left: the holder is idle, with nothing queued.
    ^holder = visit(sessions, first)
    Agent.update(decide, fn _ -> retry_at_commit(test, holder, x.id) end)

    # An open of X with another read folder (no reuse): the first look sees
    # an idle holder that may hand over.
    extra = Path.join(c.world.root, "extra-#{System.unique_integer([:positive])}")
    File.mkdir_p!(extra)

    reopen =
      Task.Supervisor.async_nolink(tasks, fn ->
        open(sessions, c, x.id, %{"extra_read_roots" => [extra]}, @journal_open_ms)
      end)

    # The retry ahead of any stop starts the holder's hand-over of the
    # journal: `b` is stored, `a` waits, past terminate's join (1 s) of a
    # hand-over in flight. A stop meanwhile would cut it short and the next
    # start would store `b` again.
    assert_receive {:decided, answer}, 5_000
    assert_receive {:storing, storer}, 5_000

    fate =
      receive do
        {:DOWN, ^ref, :process, ^holder, _} -> :stopped
      after
        1_500 -> :kept
      end

    send(storer, :go)
    reply = Task.await(reopen, @journal_open_ms + 5_000)

    # Every accepted prompt runs exactly once, in order.
    assert eventually(fn -> settled?(x.id, 2) end, 600)
    assert user_texts(x.id) == ["a", "b"]
    refute answer, "the holder handed over while its journal waited to be stored"
    assert fate == :kept, "the holder was stopped with its journal hand-over in flight"
    refused? = reply["status"] == "refused" and reply["reason"] == "conversation_busy"
    assert refused?, "expected conversation_busy, got #{answer_words(reply)}"
    assert Claim.holder(x.id) == holder
    # The journal stored and drained, the holder may hand over again.
    assert eventually(fn -> Backend.handoff?(holder, x.id, 5_000) end)
  end

  @tag capture_log: true
  test "F38 round 2: a backend stopped with its journal hand-over in flight ends it; the next start stores it once",
       c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :queue_recovery_seam) end)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    {:ok, a} = start_backend(c, x)
    # Barrier: its start's drain found nothing.
    _ = :sys.get_state(a)
    journal!(x.id, ["a", "b"])
    stall = hold_once(self(), :writing)

    Application.put_env(:swarm_code_daemon, :queue_recovery_seam, fn
      :write -> stall.()
      _other -> :ok
    end)

    # The drain hands the journal over as its own work; the write ahead of
    # any store is held.
    send(a, {:drain_queue, x.id})
    assert_receive {:writing, writer}, 5_000
    assert match?(%{journal: journal} when is_reference(journal), entry(a, x.id))
    writer_ref = Process.monitor(writer)
    a_ref = Process.monitor(a)

    # Its owner stops (a close, a crash's restart): the hand-over ends with
    # it, within the backend's own shutdown.
    assert DynamicSupervisor.terminate_child(c.backends, a) == :ok
    assert_receive {:DOWN, ^a_ref, :process, ^a, _}, 5_000
    assert_receive {:DOWN, ^writer_ref, :process, ^writer, _}, 5_000

    # Nothing stored after its owner ended, the journal whole, its lock free.
    assert Conversations.get(x.id).queued in [nil, []]
    assert QueueRecovery.pending?(x.id)

    assert eventually(fn ->
             :global.trans({{QueueRecovery, x.id}, self()}, fn -> :free end, [node()], 0) ==
               :free
           end)

    # The next start stores the journal and drains it, in order, once.
    Application.delete_env(:swarm_code_daemon, :queue_recovery_seam)
    {:ok, b} = start_backend(c, x)
    assert eventually(fn -> settled?(x.id, 2) end, 600)
    assert user_texts(x.id) == ["a", "b"]
    assert Claim.holder(x.id) == b
  end

  @tag capture_log: true
  test "F38 round 2: a prompt popped as the close began that the database refuses back is journaled at the stop",
       c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :busy_write_seam) end)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    sessions = sessions(c, grace_ms: 60_000, retirable?: fn _ -> false end)
    first = open(sessions, c, x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(x.id)
    _ = :sys.get_state(holder)
    runs_before = length(Conversations.list_runs(x.id))
    stall = hold_once(self(), :popping)

    Application.put_env(:swarm_code_daemon, :busy_write_seam, fn
      :pop_queued -> stall.()
      :requeue_head -> raise DBConnection.ConnectionError, "connection not available"
      _other -> :ok
    end)

    {:ok, _} = Conversations.append_queued(x.id, "head")
    send(holder, {:drain_queue, x.id})
    assert_receive {:popping, ^holder}, 5_000

    # The close sets the table's flag; the holder, inside its pop, does not
    # answer within the bound.
    assert Sessions.quiesce(sessions, 300) == {:error, :timeout}

    # Released: the popped prompt starts nothing; the database refuses it
    # back, so the holder keeps the only copy.
    send(holder, :go)
    assert eventually(fn -> QueueState.held(entry(holder, x.id)) == ["head"] end)
    assert %{closing: true} = :sys.get_state(holder)
    assert Conversations.get(x.id).queued in [nil, []]
    assert user_texts(x.id) == []
    assert length(Conversations.list_runs(x.id)) == runs_before

    # The close stops the holder: its stop journals the only copy (the
    # database still refuses it).
    ref = Process.monitor(holder)
    assert DynamicSupervisor.terminate_child(c.backends, holder) == :ok
    assert_receive {:DOWN, ^ref, :process, ^holder, _}, 5_000
    assert QueueRecovery.pending?(x.id)
    assert Conversations.get(x.id).queued in [nil, []]
    assert user_texts(x.id) == []
    assert length(Conversations.list_runs(x.id)) == runs_before

    # The next start (of a closing serve: it drains nothing) stores it, once.
    Application.delete_env(:swarm_code_daemon, :busy_write_seam)
    closing = :atomics.new(1, [])
    :ok = :atomics.put(closing, 1, 1)
    {:ok, next} = start_backend(c, x, serve_closing: closing)
    _ = :sys.get_state(next)
    assert Conversations.get(x.id).queued == ["head"]
    refute QueueRecovery.pending?(x.id)
    assert user_texts(x.id) == []
    assert length(Conversations.list_runs(x.id)) == runs_before
  end

  @tag capture_log: true
  test "Q3: a paused queue switched back to stores its held head at the retry and stays paused",
       c do
    on_exit(fn ->
      Application.delete_env(:swarm_code_daemon, :busy_write_seam)
      Application.delete_env(:swarm_code_daemon, :queue_recovery_seam)
    end)

    {:ok, a} = start_backend(c, c.x)
    {:ok, _} = Conversations.append_queued(c.x.id, "tail")
    hold_paused!(a, c.x.id, ["head"])
    busy_requeue!()

    Application.put_env(:swarm_code_daemon, :queue_recovery_seam, fn
      :write -> {:error, :enospc}
      _other -> :ok
    end)

    # The switch away keeps X's entry, claim and held head (F101); the
    # switch back comes before its slow retry.
    assert {:ok, %{"value" => %{"status" => "accepted"}}} = call(a, :conversation_new, %{})
    assert QueueState.held(entry(a, c.x.id)) == ["head"]

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             call(a, :conversation_open, %{"conversation_id" => c.x.id})

    assert :sys.get_state(a).opts[:conversation_id] == c.x.id

    Application.delete_env(:swarm_code_daemon, :busy_write_seam)
    Application.delete_env(:swarm_code_daemon, :queue_recovery_seam)
    %{timer: timer, generation: generation} = entry(a, c.x.id)
    assert is_reference(timer)
    send(a, {:timeout, timer, {:queue_retry, c.x.id, generation}})

    # Stored ahead of the tail; nothing started; the queue stays paused,
    # and its idle backend may retire (K0).
    assert eventually(fn -> QueueState.held(entry(a, c.x.id)) == [] end)
    assert Conversations.get(c.x.id).queued == ["head", "tail"]
    assert MapSet.member?(:sys.get_state(a).queue_paused, c.x.id)
    assert user_texts(c.x.id) == []
    refute QueueRecovery.pending?(c.x.id)
    assert Backend.retirable?(a, 5_000)
  end

  test "Q4: an unreadable journal its folder will not let go is no journal after a bounded retry",
       c do
    journal!(c.x.id, ["head"])
    dir = QueueRecovery.dir()
    file = Path.join(dir, c.x.id <> ".json")
    File.chmod!(file, 0o000)
    File.chmod!(dir, 0o500)

    on_exit(fn ->
      File.chmod(dir, 0o700)
      File.chmod(file, 0o600)
    end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert QueueRecovery.pending?(c.x.id)
        # Each hand-over tries to set it aside; the folder refuses the move.
        for _ <- 1..3, do: :ok = QueueRecovery.hand_over(c.x.id, [])
        refute QueueRecovery.pending?(c.x.id)
        refute Claim.queued?(c.x.id)

        # A serve backend's drain does not wait on it.
        {:ok, b} = start_backend(c, c.x)
        _ = :sys.get_state(b)
        assert entry(b, c.x.id) == nil
        :ok = QueueRecovery.restore()
      end)

    lines = Regex.scan(~r/cannot be moved out of its folder/, log)
    said_once? = length(lines) == 1 and log =~ dir
    assert said_once?, "expected one diagnostic naming the journal folder"
    # Nothing was deleted.
    File.chmod!(dir, 0o700)
    assert File.exists?(file)
  end

  test "Q4: a later journal of the conversation sets an unreadable one aside, never replaces it",
       c do
    y = conversation!(c)
    journal!(y.id, ["unread"])
    dir = QueueRecovery.dir()
    file = Path.join(dir, y.id <> ".json")
    aside = file <> ".unreadable"
    File.chmod!(file, 0o000)
    File.chmod!(dir, 0o500)

    on_exit(fn ->
      File.chmod(dir, 0o700)
      File.chmod(file, 0o600)
      File.chmod(aside, 0o600)
    end)

    ExUnit.CaptureLog.capture_log(fn ->
      # The folder refuses the set aside: past the bounded retry it is no journal.
      for _ <- 1..3, do: :ok = QueueRecovery.hand_over(y.id, [])
      refute QueueRecovery.pending?(y.id)
      # A stop's hand-over of a held prompt writes a journal of its own (the
      # write makes the folder the owner's again).
      :ok = QueueRecovery.hand_over(y.id, ["held"])
    end)

    assert Conversations.get(y.id).queued == ["held"]
    refute QueueRecovery.pending?(y.id)
    # The unreadable journal was set aside whole, not replaced.
    File.chmod!(dir, 0o700)
    assert File.exists?(aside), "the unreadable journal was replaced"
    File.chmod!(aside, 0o600)
    assert %{"texts" => ["unread"]} = aside |> File.read!() |> Jason.decode!()
  end

  # Gate C round 3 (Q4): the journals of `conversation_id` set aside, by path.
  defp set_asides(conversation_id) do
    dir = QueueRecovery.dir()

    case File.ls(dir) do
      {:ok, names} ->
        for name <- names,
            String.starts_with?(name, conversation_id <> ".json.unreadable"),
            do: Path.join(dir, name)

      {:error, _} ->
        []
    end
  end

  # Gate C round 3 (Q4): a journal its hand-overs could not look at (a folder
  # without its search bit lets it be listed, not read; one without any bit
  # hides it) is read once a hand-over with prompts of its own makes the
  # folder the owner's again: its prompts are stored ahead, once, and the
  # file is never replaced unread.
  test "Q4 round 3: a journal behind a folder that hid it is stored first, never replaced", c do
    dir = QueueRecovery.dir()
    on_exit(fn -> File.chmod(dir, 0o700) end)

    for mode <- [0o600, 0o000] do
      y = conversation!(c)
      journal!(y.id, ["old"])
      File.chmod!(dir, mode)

      ExUnit.CaptureLog.capture_log(fn ->
        for _ <- 1..3, do: :ok = QueueRecovery.hand_over(y.id, [])
        :ok = QueueRecovery.hand_over(y.id, ["held"])
      end)

      File.chmod!(dir, 0o700)
      assert Conversations.get(y.id).queued == ["old", "held"]
      refute QueueRecovery.pending?(y.id)
      refute File.exists?(Path.join(dir, y.id <> ".json"))
      assert set_asides(y.id) == []
    end
  end

  test "Q4 round 3: unreadable journals of one conversation set aside in turn all survive", c do
    y = conversation!(c)
    dir = QueueRecovery.dir()
    file = Path.join(dir, y.id <> ".json")

    ExUnit.CaptureLog.capture_log(fn ->
      for body <- ["first, not a journal", "second, not a journal"] do
        File.mkdir_p!(dir)
        File.chmod!(dir, 0o700)
        File.write!(file, body)
        assert QueueRecovery.pending?(y.id)
        :ok = QueueRecovery.hand_over(y.id, [])
        refute File.exists?(file)
      end
    end)

    bodies = y.id |> set_asides() |> Enum.map(&File.read!/1) |> Enum.sort()
    assert bodies == ["first, not a journal", "second, not a journal"]
  end

  # A file at the journal's path that a hand-over did not read is set aside
  # before its write; when it cannot be moved the write fails and the file
  # stays as it was: the caller keeps what it could neither journal nor store.
  @tag capture_log: true
  test "Q4 round 3: a journal that cannot be moved aside is never replaced; the caller keeps its prompts",
       c do
    on_exit(fn ->
      Application.delete_env(:swarm_code_daemon, :busy_write_seam)
      Application.delete_env(:swarm_code_daemon, :queue_recovery_seam)
    end)

    y = conversation!(c)
    dir = QueueRecovery.dir()
    file = Path.join(dir, y.id <> ".json")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    File.write!(file, "not a journal")

    Application.put_env(:swarm_code_daemon, :queue_recovery_seam, fn
      :set_aside -> {:error, :eperm}
      _other -> :ok
    end)

    # Refused its set aside: past the bounded retry it is no journal.
    for _ <- 1..3, do: :ok = QueueRecovery.hand_over(y.id, [])
    refute QueueRecovery.pending?(y.id)

    # A stop's hand-over meets it, and the database refuses the prompt.
    busy_requeue!()
    assert QueueRecovery.hand_over(y.id, ["held"]) == {:error, {:unsaved, ["held"]}}
    assert File.read!(file) == "not a journal"
    assert set_asides(y.id) == []

    # The database takes it: stored, and the file is still not replaced.
    Application.delete_env(:swarm_code_daemon, :busy_write_seam)
    assert QueueRecovery.hand_over(y.id, ["held"]) == :ok
    assert Conversations.get(y.id).queued == ["held"]
    assert File.read!(file) == "not a journal"
  end

  # A seam step that tells `test` of every call and waits for it on the
  # first one only.
  defp hold_first(test, tag) do
    armed = :atomics.new(1, [])

    fn ->
      first? = :atomics.compare_exchange(armed, 1, 0, 1) == :ok
      send(test, {tag, self()})
      if first?, do: receive(do: (:go -> :ok))
      :ok
    end
  end

  test "Q5: the journal folder's diagnostic is said once when two callers meet it at once", _c do
    dir = QueueRecovery.dir()
    File.rm_rf!(dir)
    File.mkdir_p!(Path.dirname(dir))
    File.write!(dir, "not a folder")
    # Every caller that reaches the flag's write unset is told to the test:
    # under the lock only the first does; the other then finds it set.
    stall = hold_first(self(), :once)

    on_exit(fn ->
      File.rm(dir)
      Application.delete_env(:swarm_code_daemon, :queue_recovery_seam)
    end)

    Application.put_env(:swarm_code_daemon, :queue_recovery_seam, fn
      :once -> stall.()
      _other -> :ok
    end)

    callers = start_supervised!({Task.Supervisor, []}, id: :callers)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        tasks =
          for _ <- 1..2,
              do: Task.Supervisor.async(callers, fn -> QueueRecovery.restore() end)

        assert_receive {:once, first}, 5_000
        # The other caller waits for the first one's decision.
        refute_receive {:once, _}, 200
        send(first, :go)
        Enum.each(tasks, &Task.await(&1, 15_000))
      end)

    refute_received {:once, _}
    lines = Regex.scan(~r/the journal folder is not a folder that can be read/, log)
    said_once? = length(lines) == 1 and log =~ dir
    assert said_once?, "expected one journal folder diagnostic"
  end

  # -- Gate C queue round 3 ----------------------------------------------------

  # Blocker 1: the journal hand-over `retire_facts/1` counts (`queue_journals`)
  # is the backend's own work even once no queue entry of its conversation is
  # left here. A stop paused Y while Y's hand-over ran, and the client then
  # switched to X: the holder shows and holds X, queues nothing, and no
  # journal of X waits. A handoff or a retirement then would cut Y's
  # hand-over short (`terminate/2`'s join) and the next restore would store
  # Y's stored prompts again.
  @tag capture_log: true
  test "F38 round 3: a journal hand-over of a conversation left behind keeps its holder; stored once, in order",
       c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :busy_write_seam) end)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)

    {y, _provider, _server} =
      C020Backend.provider!(c.world, conversation!(c), fn _turn -> {:text, "ok"} end)

    {:ok, a} = start_backend(c, x)
    _ = :sys.get_state(a)

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             call(a, :conversation_open, %{"conversation_id" => y.id})

    assert Claim.holder(y.id) == a

    # A hands Y's journal over as its own work: `b` is stored, `a` waits.
    journal!(y.id, ["a", "b"])
    stall = hold_nth(self(), :storing, 2)

    Application.put_env(:swarm_code_daemon, :busy_write_seam, fn
      :requeue_head -> stall.()
      _other -> :ok
    end)

    send(a, {:drain_queue, y.id})
    assert_receive {:storing, storer}, 5_000

    # A stop paused Y; the client then switches back to X: Y's entry and
    # claim go (`settle_claim/2`'s paused branch), its hand-over runs on.
    :sys.replace_state(a, fn state ->
      %{state | queue_paused: MapSet.put(state.queue_paused, y.id)}
    end)

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             call(a, :conversation_open, %{"conversation_id" => x.id})

    state = :sys.get_state(a)
    assert state.opts[:conversation_id] == x.id
    assert entry(a, y.id) == nil
    assert Map.keys(state.queues.entries) -- [x.id] == []
    assert map_size(state.queue_journals) == 1
    assert Claim.holder(x.id) == a
    assert Claim.holder(y.id) == nil
    refute QueueRecovery.pending?(x.id)

    refute Backend.handoff?(a, x.id, 5_000)
    refute Backend.retirable?(a, 5_000)

    # Released: Y's journal is stored whole, once, and the next owner of Y
    # runs its prompts in order; A may hand X over again.
    send(storer, :go)
    assert eventually(fn -> map_size(:sys.get_state(a).queue_journals) == 0 end)
    refute QueueRecovery.pending?(y.id)
    assert Conversations.get(y.id).queued == ["a", "b"]
    assert Backend.handoff?(a, x.id, 5_000)
    Application.delete_env(:swarm_code_daemon, :busy_write_seam)
    {:ok, b} = start_backend(c, y)
    assert eventually(fn -> settled?(y.id, 2) end, 600)
    assert user_texts(y.id) == ["a", "b"]
    assert Claim.holder(y.id) == b
  end

  # Blocker 3: the handoff decision of the sessions table with a drain step
  # put between the commit's answer and the stop. At the commit (call 2) the
  # real answer is read while the holder's X queue waits on an armed retry
  # with a prompt stored behind it; then the retry reaches the holder, whose
  # start the database refuses (`:create_turn`), whose put-back it refuses
  # too (`:requeue_head`) and whose journal cannot be written: the prompt is
  # held in memory only. Then the answer reaches the table. Later looks keep
  # the holder (`false`).
  defp held_after_commit(test, holder, conversation_id) do
    calls = :atomics.new(1, [])

    fn backend, id ->
      case :atomics.add_get(calls, 1, 1) do
        1 ->
          Backend.handoff?(backend, id, 5_000)

        2 ->
          {timer, generation} = arm_queue_retry!(holder, conversation_id)
          answer = Backend.handoff?(backend, id, 5_000)
          double_failure!()
          _ = Process.cancel_timer(timer)
          send(holder, {:timeout, timer, {:queue_retry, conversation_id, generation}})

          held? =
            eventually(fn -> QueueState.held(entry(holder, conversation_id)) == ["p"] end, 600)

          send(test, {:decided, answer, held?})
          answer

        _later ->
          false
      end
    end
  end

  # The database refuses a start and a put-back; no journal can be written.
  defp double_failure! do
    Application.put_env(:swarm_code_daemon, :busy_write_seam, fn
      tag when tag in [:create_turn, :requeue_head] ->
        raise DBConnection.ConnectionError, "connection not available"

      _other ->
        :ok
    end)

    Application.put_env(:swarm_code_daemon, :queue_recovery_seam, fn
      :write -> {:error, :enospc}
      _other -> :ok
    end)
  end

  defp clear_failures! do
    Application.delete_env(:swarm_code_daemon, :busy_write_seam)
    Application.delete_env(:swarm_code_daemon, :queue_recovery_seam)
  end

  @tag capture_log: true
  test "E30 round 3: a prompt held after the handoff's answer keeps its holder; it runs once",
       c do
    on_exit(&clear_failures!/0)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    test = self()
    tasks = start_supervised!({Task.Supervisor, []}, id: :reopens)
    decide = start_supervised!({Agent, fn -> &Backend.handoff?(&1, &2, 5_000) end})
    handoff = fn backend, id -> Agent.get(decide, & &1).(backend, id) end
    sessions = sessions(c, grace_ms: 60_000, handoff?: handoff)
    first = open(sessions, c, x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(x.id)
    ref = Process.monitor(holder)
    ^holder = visit(sessions, first)
    # Barrier (gate C runtime lane, E30 round 3): the open answers once the
    # backend's init returned, which only sent itself `{:drain_queue, id}`.
    # Handled after the prompt below was stored, that drain started it as a
    # turn before the double failure was set (updates-r12/green6-daemon.log:
    # the provider's request in the mailbox, no `:decided` in 10 s).
    _ = :sys.get_state(holder)
    {:ok, _} = Conversations.append_queued(x.id, "p")
    Agent.update(decide, fn _ -> held_after_commit(test, holder, x.id) end)

    extra = Path.join(c.world.root, "extra-#{System.unique_integer([:positive])}")
    File.mkdir_p!(extra)

    reopen =
      Task.Supervisor.async_nolink(tasks, fn ->
        open(sessions, c, x.id, %{"extra_read_roots" => [extra]})
      end)

    # The commit said yes; the prompt is the holder's only copy now.
    assert_receive {:decided, answer, held?}, 10_000
    assert answer, "expected the commit's real answer to hand over"
    assert held?, "the prompt was not held after the commit"
    reply = Task.await(reopen, 15_000)

    # Kept: a stop now would leave the prompt to a hand-over that fails.
    refused? = reply["status"] == "refused" and reply["reason"] == "conversation_busy"
    assert refused?, "expected conversation_busy, got #{answer_words(reply)}"
    refute_received {:DOWN, ^ref, :process, ^holder, _}
    assert Claim.holder(x.id) == holder
    assert QueueState.held(entry(holder, x.id)) == ["p"]

    # Storage works again: the holder's own retry stores it and runs it once.
    clear_failures!()

    with %{timer: timer, generation: generation} when is_reference(timer) <- entry(holder, x.id),
         do: send(holder, {:timeout, timer, {:queue_retry, x.id, generation}})

    assert eventually(fn -> settled?(x.id, 1) end, 600)
    assert user_texts(x.id) == ["p"]
    refute_received {:DOWN, ^ref, :process, ^holder, _}
  end

  # Blocker 3 (the same window for a retirement): the grace check's real
  # answer is read, then stored prompts reach the idle holder (another
  # backend's restore tells it, F115) and its drain holds one under the
  # double failure, before the answer reaches the table.
  defp held_after_retire_check(test, holder, conversation_id) do
    calls = :atomics.new(1, [])

    fn backend ->
      case :atomics.add_get(calls, 1, 1) do
        1 ->
          answer = Backend.retirable?(backend, 5_000)
          {:ok, _} = Conversations.append_queued(conversation_id, "p")
          double_failure!()
          send(holder, {:queue_stored, conversation_id})

          held? =
            eventually(fn -> QueueState.held(entry(holder, conversation_id)) == ["p"] end, 600)

          send(test, {:checked, answer, held?})
          answer

        _later ->
          false
      end
    end
  end

  @tag capture_log: true
  test "E30 round 3: a prompt held after the retirement's check keeps its backend; it runs once",
       c do
    on_exit(&clear_failures!/0)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    test = self()
    decide = start_supervised!({Agent, fn -> fn _backend -> false end end})
    retirable? = fn backend -> Agent.get(decide, & &1).(backend) end
    sessions = sessions(c, grace_ms: 50, idle_check_ms: 60_000, retirable?: retirable?)
    first = open(sessions, c, x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(x.id)
    ref = Process.monitor(holder)
    Agent.update(decide, fn _ -> held_after_retire_check(test, holder, x.id) end)
    ^holder = visit(sessions, first)
    # The grace the client's leave armed; its check carries this token.
    %{timer: {_timer, armed}} = :sys.get_state(sessions).sessions[holder]

    assert_receive {:checked, answer, held?}, 10_000
    assert answer, "expected the grace check's real answer to retire it"
    assert held?, "the prompt was not held after the check"

    # Barrier: the table decided (a grace armed again, or the session gone
    # with its backend).
    assert eventually(fn ->
             case :sys.get_state(sessions).sessions[holder] do
               nil -> true
               %{timer: {_timer, token}} -> token != armed
               _deciding -> false
             end
           end)

    # The stop's own look keeps it: the session admits again and waits.
    assert %{clients: 0} = :sys.get_state(sessions).sessions[holder]
    refute_received {:DOWN, ^ref, :process, ^holder, _}
    assert QueueState.held(entry(holder, x.id)) == ["p"]

    clear_failures!()

    with %{timer: timer, generation: generation} when is_reference(timer) <- entry(holder, x.id),
         do: send(holder, {:timeout, timer, {:queue_retry, x.id, generation}})

    assert eventually(fn -> settled?(x.id, 1) end, 600)
    assert user_texts(x.id) == ["p"]
    refute_received {:DOWN, ^ref, :process, ^holder, _}
  end

  # A stop's fence asked of a backend busy in a callback: the call gives up
  # (`:kept`) and the fence its late answer sets is lifted; the backend
  # drains as before.
  @tag capture_log: true
  test "E30 round 3: a stop fence whose call gave up is lifted; the backend drains again", c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :queue_recovery_seam) end)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    {:ok, a} = start_backend(c, x)
    _ = :sys.get_state(a)
    stall = hold_once(self(), :peeking)

    Application.put_env(:swarm_code_daemon, :queue_recovery_seam, fn
      :pending -> stall.()
      _other -> :ok
    end)

    # Its drain looks for a journal and waits there.
    send(a, {:drain_queue, x.id})
    assert_receive {:peeking, ^a}, 5_000
    assert Backend.fence_stop(a, :retire, 100) == :kept
    send(a, :go)

    # The late answer set the fence (nothing was owned); the lift follows it.
    assert eventually(fn -> :sys.get_state(a).fence == nil end)
    refute :sys.get_state(a).closing
    refute_received {_ref, :ok}

    {:ok, _} = Conversations.append_queued(x.id, "p")
    send(a, {:queue_stored, x.id})
    assert eventually(fn -> settled?(x.id, 1) end, 600)
    assert user_texts(x.id) == ["p"]
  end

  test "E30 round 3: a stop fence holds the drains; a backend with work is kept", c do
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    {:ok, a} = start_backend(c, x)
    _ = :sys.get_state(a)
    runs_before = length(Conversations.list_runs(x.id))

    # Clear: fenced. A stored prompt it hears of is not taken.
    assert Backend.fence_stop(a, {:handoff, x.id}, 5_000) == :ok
    {:ok, _} = Conversations.append_queued(x.id, "p")
    send(a, {:queue_stored, x.id})
    send(a, {:drain_queue, x.id})
    for _ <- 1..3, do: :sys.get_state(a)
    assert Conversations.get(x.id).queued == ["p"]
    assert length(Conversations.list_runs(x.id)) == runs_before

    # Asked again with a held prompt (its only copy): kept, and the fence an
    # earlier try set is lifted; the drains it skipped run again, storing the
    # held prompt ahead and running both, in order.
    :sys.replace_state(a, fn state ->
      {queues, _generation} = QueueState.activate(state.queues, x.id)
      %{state | queues: QueueState.hold(queues, x.id, "head")}
    end)

    assert Backend.fence_stop(a, {:handoff, x.id}, 5_000) == :kept
    assert :sys.get_state(a).fence == nil
    assert eventually(fn -> settled?(x.id, 2) end, 600)
    assert user_texts(x.id) == ["head", "p"]
  end

  # Blocker 4: whether a request of `operation` waits in `backend`'s mailbox.
  defp waiting_request?(backend, operation) do
    {:messages, messages} = Process.info(backend, :messages)

    Enum.any?(messages, fn
      {:"$gen_call", _from,
       {:service_request, _id, _scope, %ServiceRequest{operation: ^operation}}} ->
        true

      _other ->
        false
    end)
  end

  @tag capture_log: true
  test "T8-F1 round 3: a send waiting behind a slow callback when the serve's close began starts no turn",
       c do
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :busy_write_seam) end)
    {x, _provider, _server} = C020Backend.provider!(c.world, c.x, fn _turn -> {:text, "ok"} end)
    sessions = sessions(c, grace_ms: 60_000, retirable?: fn _ -> false end)
    first = open(sessions, c, x.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    holder = Claim.holder(x.id)
    _ = :sys.get_state(holder)
    runs_before = length(Conversations.list_runs(x.id))
    stall = hold_once(self(), :popping)

    Application.put_env(:swarm_code_daemon, :busy_write_seam, fn
      :pop_queued -> stall.()
      _other -> :ok
    end)

    {:ok, _} = Conversations.append_queued(x.id, "head")
    send(holder, {:drain_queue, x.id})
    assert_receive {:popping, ^holder}, 5_000

    # A client's send waits behind the pop, then the close begins.
    senders = start_supervised!({Task.Supervisor, []}, id: :senders)

    sent =
      Task.Supervisor.async_nolink(senders, fn ->
        call(
          holder,
          :dispatch_send,
          %{
            "action" => "send",
            "text" => "late",
            "target" => %{"kind" => "main", "id" => nil},
            "attachment_refs" => []
          },
          %Scope{kind: :conversation, id: x.id, generation: 1}
        )
      end)

    assert eventually(fn -> waiting_request?(holder, :dispatch_send) end)
    assert Sessions.quiesce(sessions, 300) == {:error, :timeout}

    # Released while the close stops the runs: the send is refused, nothing starts.
    send(holder, :go)
    reply = Task.await(sent, 15_000)
    refused? = match?({:ok, %{"value" => %{"status" => "rejected"}}}, reply)
    assert refused?, "expected the send to be refused"
    {:ok, %{"value" => %{"reason" => reason}}} = reply
    assert reason["code"] == "busy"
    for _ <- 1..3, do: :sys.get_state(holder)
    assert Conversations.get(x.id).queued == ["head"]
    assert user_texts(x.id) == []
    assert length(Conversations.list_runs(x.id)) == runs_before
  end
end
