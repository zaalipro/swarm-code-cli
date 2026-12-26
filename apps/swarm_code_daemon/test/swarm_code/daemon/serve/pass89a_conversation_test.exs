defmodule SwarmCode.Daemon.Serve.Pass89aConversationTest do
  # pass 89a conversation lane (E29, B9, B11): what an attached session's
  # conversation owns, on the real paths: clients admitted through the
  # sessions table, their serve backends, `Serve.Claim` in the domain registry,
  # the frozen command dispatcher's `/delete` and `/resume`, `!cmd` and the
  # shell watch's elsewhere facts and toasts. A fixture database under the tmp
  # dir; models are loopback fixtures, nothing reaches a provider.
  use ExUnit.Case, async: false

  alias SwarmCode.Daemon.Serve.{Claim, Sessions}
  alias SwarmCode.Daemon.Service.{Elsewhere, LiveRuns, RequestRouter}
  alias SwarmCode.Daemon.Service.{SessionConfiguration, SessionSelection}
  alias SwarmCode.Domain.{Conversations, Repo}
  alias SwarmCode.Domain.Conversations.Message
  alias SwarmCode.Domain.Engine.Questions
  alias SwarmCode.Protocol.{Scope, ServiceRequest}
  alias SwarmCode.Test.{C020Backend, RunReaper}

  import Ecto.Query, only: [from: 2]

  @global %Scope{kind: :global, id: nil, generation: 0}
  @lobby String.duplicate("L", 43)

  setup do
    world = C020Backend.setup_world("conv89a", mode: "read_only")
    # Stopped before the fixture Repo (reverse start order), so a test's runs
    # end while their Repo is up.
    start_supervised!(RunReaper)

    # The project as the serve's opener keys it (its real root); `a` is its
    # only conversation.
    {:ok, opened} = SessionSelection.open(world.root, conversation: :new)
    SessionConfiguration.clear_override()
    SessionConfiguration.clear_env_effort()

    on_exit(fn ->
      SessionConfiguration.clear_override()
      SessionConfiguration.clear_env_effort()
    end)

    backends = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :backends)
    tasks = start_supervised!({Task.Supervisor, []}, id: :tasks)

    sessions =
      start_supervised!(
        {Sessions,
         [
           tasks: tasks,
           backends: backends,
           nonce: @lobby,
           source_epoch: Ecto.UUID.generate(),
           env: %{}
         ]}
      )

    %{world: world, project: opened.project, a: opened.conversation, sessions: sessions}
  end

  # -- helpers ----------------------------------------------------------------

  defp conversation!(c, project_id \\ nil) do
    {:ok, conversation} = Conversations.create(project_id || c.project.id)
    conversation
  end

  defp scope(conversation_id), do: %Scope{kind: :conversation, id: conversation_id, generation: 1}

  defp open(c, conversation_id, root \\ nil, interactive? \\ true) do
    params = %{
      "project_root" => root || c.world.root,
      "conversation" => conversation_id,
      "approval_mode" => nil,
      "extra_read_roots" => [],
      "interactive" => interactive?,
      "effort" => nil
    }

    case RequestRouter.call(
           c.sessions,
           self(),
           Ecto.UUID.generate(),
           @global,
           %ServiceRequest{operation: :session_open, params: params, timeout_ms: 5_000}
         ) do
      {:ok, %{"response_kind" => "session", "value" => value}} -> value
      _ -> flunk("expected a session result")
    end
  end

  # A client admitted with an open's nonce that stays connected for the rest
  # of the test. Answers the backend it was admitted to.
  defp client!(c, value) do
    test = self()
    ref = make_ref()

    start_supervised!(
      {Task,
       fn ->
         case Sessions.admit(c.sessions, value["nonce"]) do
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
    backend
  end

  # An attached session on `conversation_id`: opened, then its client admitted.
  defp attach!(c, conversation_id, root \\ nil) do
    value = open(c, conversation_id, root)
    assert value["status"] == "opened", "expected session.open to succeed"
    client!(c, value)
  end

  defp call(backend, operation, params, scope) do
    case GenServer.call(
           backend,
           {:service_request, "conv-#{System.unique_integer([:positive])}", scope,
            %ServiceRequest{operation: operation, params: params, timeout_ms: 5_000}},
           10_000
         ) do
      {:ok, %{"value" => %{"nonce" => _}}} -> flunk("unexpected session reply from backend")
      {:ok, %{"value" => value}} -> value
      _other -> flunk("expected a result from the backend")
    end
  end

  defp dispatch(backend, conversation_id, text),
    do:
      call(
        backend,
        :dispatch_send,
        %{
          "action" => "send",
          "text" => text,
          "target" => %{"kind" => "main", "id" => nil},
          "attachment_refs" => []
        },
        scope(conversation_id)
      )

  defp queue(backend, conversation_id, text),
    do:
      call(
        backend,
        :dispatch_send,
        %{
          "action" => "queue",
          "text" => text,
          "target" => %{"kind" => "main", "id" => nil},
          "attachment_refs" => []
        },
        scope(conversation_id)
      )

  # Stands in for a chat turn's RunServer until `:finish`. It leaves the
  # registry before it ends, so the dispatcher's own check of running work
  # (`Engine.running_runs/1`) cannot see it after the backend hears its end.
  defp turn!(conversation_id) do
    test = self()
    ref = make_ref()
    run_id = Ecto.UUID.generate()

    pid =
      start_supervised!(
        {Task,
         fn ->
           {:ok, _} =
             Registry.register(
               SwarmCode.Domain.Registry,
               {:run, run_id},
               {conversation_id, "chat"}
             )

           send(test, {:turn, ref})

           receive do
             :finish -> Registry.unregister(SwarmCode.Domain.Registry, {:run, run_id})
           end
         end},
        id: {:turn, ref}
      )

    assert_receive {:turn, ^ref}
    pid
  end

  # The fixture database refuses every new conversation from here on (a real
  # database fault, not a seam: `Conversations.create/1` raises).
  defp refuse_new_conversations! do
    Repo.query!(
      "CREATE TRIGGER pass89a_no_new_conversation BEFORE INSERT ON conversations " <>
        "BEGIN SELECT RAISE(ABORT, 'pass89a test: no new conversation'); END"
    )
  end

  defp project_conversations(project_id),
    do:
      Repo.all(
        from(c in SwarmCode.Domain.Conversations.Conversation,
          where: c.project_id == ^project_id,
          select: c.id
        )
      )

  defp shell!(backend, conversation_id, command),
    do: call(backend, :shell_run, %{"command" => command}, scope(conversation_id))

  # A `!cmd` that runs until `release` exists, then prints `marker`.
  defp held_command(release, marker),
    do: "while [ ! -e #{release} ]; do sleep 0.05; done; echo #{marker}"

  defp release_path(c),
    do: Path.join(c.world.root, "release-#{System.unique_integer([:positive])}")

  defp eventually(fun, n \\ 200) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> receive(after: (20 -> eventually(fun, n - 1)))
    end
  end

  # A backend outside serve (`ncode` with no serve): it claims nothing.
  defp standalone!(c) do
    start_supervised!(%{
      id: make_ref(),
      start:
        {SwarmCode.Daemon.Service.PersistedBackend, :start_link,
         [
           [
             mode: :persisted,
             repo: Repo,
             project_root: c.world.root,
             project_id: c.project.id,
             conversation_id: c.a.id,
             source_epoch: Ecto.UUID.generate()
           ]
         ]},
      restart: :temporary
    })
    |> C020Backend.settle_slash_extras()
  end

  defp shown(backend), do: :sys.get_state(backend).opts[:conversation_id]
  defp shell_idle?(backend), do: :sys.get_state(backend).shell == nil

  defp messages(conversation_id, role),
    do:
      Repo.all(
        from(m in Message,
          where: m.conversation_id == ^conversation_id and m.role == ^role,
          order_by: [asc: m.position],
          select: m.content
        )
      )

  defp drained?(id) do
    runs = Conversations.list_runs(id)

    runs != [] and Enum.all?(runs, &(&1.status == "done")) and
      id not in LiveRuns.conversation_ids()
  end

  defp sidebar(backend, conversation_id),
    do:
      call(
        backend,
        :conversation_list,
        %{"cursor" => nil, "page_size" => 50, "byte_limit" => 262_144},
        scope(conversation_id)
      )

  # -- E29 --------------------------------------------------------------------

  # The frozen dispatcher deletes the conversation first and then answers the
  # project's newest other one. When another attached session holds that one,
  # the deleting session may not stay on the deleted row: it lands on a new
  # conversation it can hold, says why, and lets the deleted one go.
  test "E29: /delete beside a held last conversation lands on a new one; the next prompt runs there",
       c do
    {a, _provider, _server} = C020Backend.provider!(c.world, c.a, fn _turn -> {:text, "ok"} end)
    b = conversation!(c)
    holder = attach!(c, b.id)
    backend = attach!(c, a.id)

    outcome = dispatch(backend, a.id, "/delete")
    assert outcome["status"] == "accepted", "the delete was answered #{outcome["status"]}"
    assert [fresh] = outcome["identifiers"]
    refute fresh in [a.id, b.id]
    # The terminal follows a notice of this title to the conversation it names.
    assert %{"kind" => "notice", "title" => "Conversation", "text" => words} = outcome["feedback"]
    assert words =~ "another ncode session"

    # Deleted, and nothing of it is held; the fresh one is this session's.
    assert Conversations.get(a.id) == nil
    project_id = c.project.id
    assert %{project_id: ^project_id} = Conversations.get(fresh)
    assert shown(backend) == fresh
    assert Claim.holder(fresh) == backend
    assert Claim.holder(a.id) == nil
    refute Map.has_key?(:sys.get_state(backend).queues.entries, a.id)

    # The other session is untouched.
    assert Claim.holder(b.id) == holder
    assert shown(holder) == b.id

    # The sidebar's next answer: the fresh one is current, the deleted one gone.
    list = sidebar(backend, fresh)
    ids = Enum.map(list["items"], & &1["id"])
    assert list["current_id"] == fresh
    assert fresh in ids and b.id in ids
    refute a.id in ids

    # The next prompt runs in the fresh conversation.
    {:ok, _} =
      Conversations.update(Conversations.get(fresh), %{
        chat_provider_id: a.chat_provider_id,
        chat_model: "fixture"
      })

    sent = dispatch(backend, fresh, "after the delete")
    assert {sent["status"], sent["disposition"]} == {"accepted", "started"}
    assert eventually(fn -> drained?(fresh) end, 600)
    assert messages(fresh, "user") == ["after the delete"]
    assert messages(b.id, "user") == []
  end

  test "E29: /delete beside a free conversation still switches to it and lets the deleted one go",
       c do
    b = conversation!(c)
    backend = attach!(c, c.a.id)

    outcome = dispatch(backend, c.a.id, "/delete")
    assert {outcome["status"], outcome["identifiers"]} == {"accepted", [b.id]}
    assert Conversations.get(c.a.id) == nil
    assert shown(backend) == b.id
    assert Claim.holder(b.id) == backend
    assert Claim.holder(c.a.id) == nil
  end

  # A `/delete` queued during a turn runs when the turn ends, drained by the
  # backend itself: the same rule holds there, and the backend lives on.
  test "E29: a queued /delete beside a held last conversation lands on a new one; the backend lives",
       c do
    {a, _provider, _server} = C020Backend.provider!(c.world, c.a, fn _turn -> {:text, "ok"} end)
    b = conversation!(c)
    holder = attach!(c, b.id)
    backend = attach!(c, a.id)
    monitor = Process.monitor(backend)
    turn = turn!(a.id)

    queued = queue(backend, a.id, "/delete")
    assert {queued["status"], queued["disposition"]} == {"accepted", "queued"}
    assert Conversations.get(a.id) != nil
    watch_shell!(backend)

    send(turn, :finish)

    # A crashed backend fails here (`:sys.get_state/1` exits), not later.
    assert eventually(fn -> Conversations.get(a.id) == nil and shown(backend) != a.id end)

    fresh = shown(backend)
    refute fresh in [a.id, b.id]

    # The switch asked the shell watch to look again; as soon as it does it
    # hears where the session went, and why.
    assert_receive {:service_resync, ^backend, "shell"}
    watch_shell!(backend)
    toast = toast_until!(backend, "Conversation")
    assert toast["conversation_id"] == fresh
    assert toast["text"] =~ "another ncode session"
    project_id = c.project.id
    assert %{project_id: ^project_id} = Conversations.get(fresh)
    assert Claim.holder(fresh) == backend
    assert Claim.holder(a.id) == nil
    refute Map.has_key?(:sys.get_state(backend).queues.entries, a.id)
    refute_received {:DOWN, ^monitor, :process, _, _}

    # The other session is untouched.
    assert Claim.holder(b.id) == holder
    assert shown(holder) == b.id

    list = sidebar(backend, fresh)
    assert list["current_id"] == fresh
    refute a.id in Enum.map(list["items"], & &1["id"])

    {:ok, _} =
      Conversations.update(Conversations.get(fresh), %{
        chat_provider_id: a.chat_provider_id,
        chat_model: "fixture"
      })

    sent = dispatch(backend, fresh, "after the queued delete")
    assert {sent["status"], sent["disposition"]} == {"accepted", "started"}
    assert eventually(fn -> drained?(fresh) end, 600)
    assert messages(fresh, "user") == ["after the queued delete"]
    assert messages(b.id, "user") == []
  end

  # When no conversation can be held or created (the database refuses new
  # rows, the only other one is held), the session cannot stay on the deleted
  # row: it answers in words, says them on the shell watch, and ends. The
  # other session and its conversation are untouched; nothing is orphaned.
  test "E29: with nothing to hold or create, /delete ends the session in words; the holder is untouched",
       c do
    b = conversation!(c)
    holder = attach!(c, b.id)
    backend = attach!(c, c.a.id)
    watch_shell!(backend)
    monitor = Process.monitor(backend)
    refuse_new_conversations!()

    outcome = dispatch(backend, c.a.id, "/delete")
    assert %{"status" => "rejected", "reason" => %{"text" => words}} = outcome
    assert words =~ "this session ends"

    assert_receive {:DOWN, ^monitor, :process, _, {:shutdown, :conversation_deleted}}, 2_000

    assert_received {:service_delta, ^backend, "shell",
                     %{
                       "kind" => "toast",
                       "body" => %{"title" => "Conversation", "text" => ^words}
                     }}

    assert Conversations.get(c.a.id) == nil
    assert project_conversations(c.project.id) == [b.id]
    assert Claim.holder(c.a.id) == nil
    assert Claim.holder(b.id) == holder
    assert shown(holder) == b.id
  end

  test "E29: a queued /delete with nothing to land on ends the session too, without a crash",
       c do
    b = conversation!(c)
    holder = attach!(c, b.id)
    backend = attach!(c, c.a.id)
    monitor = Process.monitor(backend)
    turn = turn!(c.a.id)

    assert queue(backend, c.a.id, "/delete")["disposition"] == "queued"
    refuse_new_conversations!()
    send(turn, :finish)

    assert_receive {:DOWN, ^monitor, :process, _, {:shutdown, :conversation_deleted}}, 3_000
    assert Conversations.get(c.a.id) == nil
    assert project_conversations(c.project.id) == [b.id]
    assert Claim.holder(b.id) == holder
    assert shown(holder) == b.id
  end

  # -- B9 ---------------------------------------------------------------------

  # A `!cmd` belongs to the conversation it was typed in: a switch away keeps
  # that conversation's claim until the command ends, its output is saved
  # there, and the conversation shown meanwhile never shows it.
  test "B9: a !cmd keeps its conversation through /resume; a second client waits; output lands there",
       c do
    b = conversation!(c)
    a = c.a.id
    backend = attach!(c, a)
    release = release_path(c)
    marker = "b9-#{System.unique_integer([:positive])}"

    try do
      assert shell!(backend, a, held_command(release, marker))["status"] == "accepted"
      assert dispatch(backend, a, "/resume #{b.id}")["status"] == "accepted"
      assert shown(backend) == b.id

      # A stays held while its command runs, so a second client waits.
      assert Claim.holder(a) == backend
      busy = open(c, a)
      assert {busy["status"], busy["reason"]} == {"refused", "conversation_busy"}

      # B shows no running command and refuses a second one, in words that
      # do not point at a key that cannot stop it here.
      shells = C020Backend.workspace(backend, scope(b.id))["shells"]
      refute Enum.any?(shells, &(&1["state"] == "running"))
      refused = shell!(backend, b.id, "echo second")
      assert %{"status" => "rejected", "reason" => %{"code" => "busy", "text" => text}} = refused
      assert text =~ "another conversation"
      # Esc in B has nothing of B's to stop: A's command goes on.
      stop = call(backend, :shell_stop, %{}, scope(b.id))
      assert stop["status"] == "rejected"
      refute shell_idle?(backend)
    after
      File.write(release, "")
    end

    assert eventually(fn -> shell_idle?(backend) end, 400)
    assert [output] = messages(a, "shell")
    assert output =~ marker
    assert messages(b.id, "shell") == []
    assert eventually(fn -> Claim.holder(a) == nil end)
    assert Claim.holder(b.id) == backend

    # Now the second client opens A, and the next command in B works there.
    second = attach!(c, a)
    assert Claim.holder(a) == second
    assert shown(second) == a

    assert shell!(backend, b.id, "echo #{marker}-b")["status"] == "accepted"
    assert eventually(fn -> shell_idle?(backend) end, 400)
    assert [output_b] = messages(b.id, "shell")
    assert output_b =~ "#{marker}-b"
    assert [_only] = messages(a, "shell")
    assert Claim.holder(b.id) == backend
    assert Claim.holder(a) == second
  end

  test "B9: back to the !cmd's conversation before it ends; its claim stays, the other goes", c do
    b = conversation!(c)
    a = c.a.id
    backend = attach!(c, a)
    release = release_path(c)
    marker = "b9-back-#{System.unique_integer([:positive])}"

    try do
      assert shell!(backend, a, held_command(release, marker))["status"] == "accepted"
      assert dispatch(backend, a, "/resume #{b.id}")["status"] == "accepted"
      assert Claim.holder(a) == backend
      assert dispatch(backend, b.id, "/resume #{a}")["status"] == "accepted"
      assert shown(backend) == a
      assert Claim.holder(b.id) == nil

      shells = C020Backend.workspace(backend, scope(a))["shells"]
      assert [%{"conversation_id" => ^a}] = Enum.filter(shells, &(&1["state"] == "running"))
    after
      File.write(release, "")
    end

    assert eventually(fn -> shell_idle?(backend) end, 400)
    assert [output] = messages(a, "shell")
    assert output =~ marker
    assert messages(b.id, "shell") == []
    assert Claim.holder(a) == backend
  end

  # A running `!cmd` keeps its conversation (/sessions spec: `/delete` asks as the page
  # does); once it is stopped the conversation goes, and the one the session lands on
  # runs, shows and stops its own at once.
  test "B9: /delete waits for a running !cmd; the next !cmd and Esc work where it lands",
       c do
    b = conversation!(c)
    a = c.a.id
    backend = attach!(c, a)
    deleted_then_own_command!(c, backend, a, b.id)
    assert Claim.holder(a) == nil
    assert Claim.holder(b.id) == backend
  end

  test "B9 outside serve: /delete waits for a running !cmd too", c do
    b = conversation!(c)
    deleted_then_own_command!(c, standalone!(c), c.a.id, b.id)
  end

  defp deleted_then_own_command!(c, backend, a, b) do
    monitor = Process.monitor(backend)
    release = release_path(c)
    held = release_path(c)
    marker = "b9-gone-#{System.unique_integer([:positive])}"

    try do
      assert shell!(backend, a, held_command(release, marker))["status"] == "accepted"
      %{task: %Task{pid: shell_pid}} = :sys.get_state(backend).shell
      shell_monitor = Process.monitor(shell_pid)

      refused = dispatch(backend, a, "/delete")
      assert refused["status"] == "rejected"
      assert refused["reason"]["text"] =~ "unfinished work"
      assert Process.alive?(shell_pid) and Conversations.get(a) != nil

      assert call(backend, :shell_stop, %{}, scope(a))["status"] == "accepted"
      assert_receive {:DOWN, ^shell_monitor, :process, _, _}, 2_000
      assert eventually(fn -> shell_idle?(backend) end, 400)

      assert dispatch(backend, a, "/delete")["status"] == "accepted"
      assert shown(backend) == b
      assert Conversations.get(a) == nil

      # B runs its own `!cmd` at once, shows it running, and Esc stops it.
      assert shell!(backend, b, held_command(held, marker <> "-held"))["status"] == "accepted"
      shells = C020Backend.workspace(backend, scope(b))["shells"]
      assert [%{"conversation_id" => ^b}] = Enum.filter(shells, &(&1["state"] == "running"))
      assert call(backend, :shell_stop, %{}, scope(b))["status"] == "accepted"
      assert eventually(fn -> shell_idle?(backend) end, 400)
    after
      File.write(release, "")
      File.write(held, "")
    end

    refute_received {:DOWN, ^monitor, :process, _, _}
    assert messages(a, "shell") == []
    assert [stopped] = messages(b, "shell")
    assert stopped =~ "[exit stopped by the user]"

    assert shell!(backend, b, "echo #{marker}-b")["status"] == "accepted"
    assert eventually(fn -> shell_idle?(backend) end, 400)
    assert [^stopped, output] = messages(b, "shell")
    assert output =~ "#{marker}-b"
  end

  # -- B11 --------------------------------------------------------------------

  # Stands in for a RunServer: registered like one until the test ends.
  defp live_run(conversation_id) do
    test = self()
    run_id = Ecto.UUID.generate()

    pid =
      spawn_link(fn ->
        {:ok, _} =
          Registry.register(SwarmCode.Domain.Registry, {:run, run_id}, {conversation_id, "chat"})

        send(test, {:registered, self()})
        receive(do: (:finish -> :ok))
      end)

    assert_receive {:registered, ^pid}
    on_exit(fn -> send(pid, :finish) end)
    run_id
  end

  defp wait!(conversation_id) do
    run = Ecto.UUID.generate()
    node = Ecto.UUID.generate()
    on_exit(fn -> Questions.delete_run(run) end)
    Questions.put(conversation_id, run, node, :approval)
    {run, node}
  end

  defp watch_shell!(backend) do
    request = %ServiceRequest{
      operation: :watch,
      timeout_ms: 1000,
      params: %{
        "watch_ref" => "shell",
        "slot" => "shell",
        "page_size" => 20,
        "byte_limit" => 262_144
      }
    }

    assert {:watch, 0, _, "shell_snapshot", body} =
             GenServer.call(backend, {:service_watch, self(), "watch-shell", @global, request})

    send(backend, {:service_ready, self(), "shell"})
    body["elsewhere"]
  end

  # The shell watch's deltas (each acknowledged) until an elsewhere body
  # `done?` accepts; answers every elsewhere body and waiting toast seen on
  # the way, so a test can check that none named another project.
  defp elsewhere_until!(backend, done?, seen \\ %{bodies: [], toasts: []}) do
    assert_receive {:service_delta, ^backend, "shell", delta}, 3_000
    send(backend, {:service_credit, self(), "shell", delta["sequence"]})

    case delta do
      %{"kind" => "elsewhere", "body" => body} ->
        seen = %{seen | bodies: seen.bodies ++ [body]}
        if done?.(body), do: seen, else: elsewhere_until!(backend, done?, seen)

      %{"kind" => "toast", "body" => %{"title" => "Waiting for you"} = toast} ->
        elsewhere_until!(backend, done?, %{seen | toasts: seen.toasts ++ [toast]})

      _other ->
        elsewhere_until!(backend, done?, seen)
    end
  end

  # The shell watch's deltas (each acknowledged) until a toast titled `title`.
  defp toast_until!(backend, title) do
    assert_receive {:service_delta, ^backend, "shell", delta}, 3_000
    send(backend, {:service_credit, self(), "shell", delta["sequence"]})

    case delta do
      %{"kind" => "toast", "body" => %{"title" => ^title} = toast} -> toast
      _other -> toast_until!(backend, title)
    end
  end

  defp waiting_ids(body), do: Enum.map(body["waiting"], & &1["conversation_id"])

  defp project_two!(c) do
    root = Path.join(c.world.path, "project-two")
    File.mkdir_p!(root)
    System.cmd("git", ["init", "-q", root])
    {:ok, opened} = SessionSelection.open(root, conversation: :new)
    {root, opened.project, opened.conversation}
  end

  test "B11: attached sessions of two projects hear only their own project's waits and runs", c do
    {root2, project2, two} = project_two!(c)
    two_b = conversation!(c, project2.id)
    {:ok, other} = Conversations.update(conversation!(c), %{title: "Other here"})

    one = attach!(c, c.a.id)
    backend_two = attach!(c, two.id, root2)
    assert backend_two != one

    # A run and a wait of project two, before either shell watch.
    _run_two = live_run(two.id)
    wait!(two.id)

    # Project one's attached session: nothing of project two.
    assert %{"total" => 0, "live" => 0, "waiting" => []} = watch_shell!(one)
    # Project two's: its own run, in its shown conversation.
    assert %{"total" => 1, "live" => 0, "waiting" => []} = watch_shell!(backend_two)

    # A new wait in project two, then a run and a wait in project one's
    # other conversation: one is told of its own only, toast and fact.
    wait!(two_b.id)
    _run_one = live_run(other.id)
    {_run, node} = wait!(other.id)

    seen = elsewhere_until!(one, &(waiting_ids(&1) == [other.id]))
    body = List.last(seen.bodies)
    assert [%{"id" => ^node, "title" => "Other here"}] = body["waiting"]
    assert {body["total"], body["live"]} == {1, 1}
    assert Enum.map(seen.toasts, & &1["conversation_id"]) == [other.id]
    assert Enum.all?(seen.bodies, &(waiting_ids(&1) in [[], [other.id]] and &1["total"] <= 1))

    # Project two hears its new wait, not project one's.
    seen_two = elsewhere_until!(backend_two, &(waiting_ids(&1) == [two_b.id]))
    body_two = List.last(seen_two.bodies)
    assert {body_two["total"], body_two["live"]} == {1, 0}
    assert Enum.map(seen_two.toasts, & &1["conversation_id"]) == [two_b.id]
    assert Enum.all?(seen_two.bodies, &(&1["total"] == 1 and &1["live"] == 0))

    # The facts with no project stay the whole VM's (outside serve).
    assert %{total: 2, live: 2, waiting: waits} = Elsewhere.facts(c.a.id)

    assert Enum.sort(Enum.map(waits, & &1.conversation_id)) ==
             Enum.sort([two.id, two_b.id, other.id])

    assert %{total: 1, live: 1, waiting: [%{conversation_id: other_id}]} =
             Elsewhere.facts(c.a.id, c.project.id)

    assert other_id == other.id
  end

  test "B11: a session outside serve keeps hearing every project's waits and runs", c do
    {_root2, _project2, two} = project_two!(c)
    standalone = standalone!(c)

    _run_two = live_run(two.id)
    wait!(two.id)

    assert %{"total" => 1, "live" => 1, "waiting" => [wait]} = watch_shell!(standalone)
    assert wait["conversation_id"] == two.id
  end

  # The shell deltas already sent to the test (each acknowledged, so the
  # backend sends what the watch's credit held back) that are "Finished"
  # toasts, without waiting for any new one.
  defp finished_toasts(backend, found \\ []) do
    receive do
      {:service_delta, ^backend, "shell", delta} ->
        send(backend, {:service_credit, self(), "shell", delta["sequence"]})
        :sys.get_state(backend)

        case delta do
          %{"kind" => "toast", "body" => %{"title" => "Finished"} = toast} ->
            finished_toasts(backend, found ++ [toast])

          _other ->
            finished_toasts(backend, found)
        end
    after
      0 -> found
    end
  end

  # Gate C-1 (B11 class): one serve hosts the sessions of several projects. A
  # run's end is toasted ("Finished", in the engine's own words) in its own
  # project's attached sessions only; a session outside serve still toasts
  # every project's, as before.
  test "B11: a run's end is toasted in its own project's attached sessions only", c do
    {root2, _project2, two} = project_two!(c)
    {two, _provider, _server} = C020Backend.provider!(c.world, two, fn _turn -> {:text, "ok"} end)

    one = attach!(c, c.a.id)
    backend_two = attach!(c, two.id, root2)
    standalone = standalone!(c)
    for backend <- [one, backend_two, standalone], do: watch_shell!(backend)

    # What the engine says when a run ends: the VM-wide notice and the typed one.
    SwarmCode.Domain.PubSub.subscribe(SwarmCode.Domain.PubSub, "notifications")
    SwarmCode.Domain.Engine.Events.ui_subscribe()

    assert %{"status" => "accepted", "disposition" => "started"} =
             dispatch(backend_two, two.id, "FINISH-MARK")

    assert eventually(fn -> drained?(two.id) end)
    [run] = Conversations.list_runs(two.id)
    run_id = run.id
    assert_receive {:notification, :finished, text}, 15_000
    assert_receive {:run_notice, %{run_id: ^run_id, status: :done}}, 15_000
    assert text =~ "finished: FINISH-MARK"

    # Project one's session heard both notices, and toasts neither.
    :sys.get_state(one)
    assert finished_toasts(one) == []

    # Project two's session: the engine's words, about that run.
    toast = toast_until!(backend_two, "Finished")
    assert {toast["text"], toast["run_id"], toast["conversation_id"]} == {text, run_id, two.id}
    # Outside serve: as before, from the VM-wide notice.
    assert toast_until!(standalone, "Finished")["text"] == text
  end

  test "a workflow that came back by itself is told in its own project's sessions only", c do
    {root2, _project2, two} = project_two!(c)
    one = attach!(c, c.a.id)
    backend_two = attach!(c, two.id, root2)
    standalone = standalone!(c)
    for backend <- [one, backend_two, standalone], do: watch_shell!(backend)

    run_id = Ecto.UUID.generate()

    SwarmCode.Domain.Engine.Events.ui_broadcast(
      {:workflow_notice,
       %{
         run_id: run_id,
         conversation_id: two.id,
         level: "info",
         text: "Workflow Ship resumed"
       }}
    )

    for backend <- [backend_two, standalone] do
      toast = toast_until!(backend, "ncode")

      assert {toast["text"], toast["run_id"], toast["conversation_id"]} ==
               {"Workflow Ship resumed", run_id, two.id}
    end

    :sys.get_state(one)
    refute_received {:service_delta, ^one, "shell", %{"kind" => "toast"}}
  end

  # The status lines of a run's agents cost a model call each, and only the full
  # screen draws them. One backend can serve an `ncode -p` and then a screen.
  test "only a session the full screen opened writes its agents' status lines", c do
    # An `ncode -p` is refused without a model.
    C020Backend.provider!(c.world, c.a, fn _turn -> {:text, "ok"} end)

    # A client that comes, is asked about and leaves: its backend, and whether
    # that backend writes the lines meanwhile.
    visit = fn conversation_id, interactive? ->
      value = open(c, conversation_id, nil, interactive?)
      assert value["status"] == "opened", "expected session.open to succeed"

      visited =
        Task.await(
          Task.async(fn ->
            {:ok, %{backend: backend}} = Sessions.admit(c.sessions, value["nonce"])
            {backend, :sys.get_state(backend).agent_lines}
          end)
        )

      assert eventually(fn ->
               :sys.get_state(c.sessions).sessions[elem(visited, 0)].clients == 0
             end)

      visited
    end

    assert {backend, false} = visit.(c.a.id, false)
    assert {^backend, true} = visit.(c.a.id, true)
    assert {^backend, false} = visit.(c.a.id, false)
    assert {other, true} = visit.(conversation!(c).id, true)
    assert other != backend
  end
end
