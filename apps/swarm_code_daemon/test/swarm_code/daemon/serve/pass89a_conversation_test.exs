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

  defp open(c, conversation_id, root \\ nil) do
    params = %{
      "project_root" => root || c.world.root,
      "conversation" => conversation_id,
      "approval_mode" => nil,
      "extra_read_roots" => [],
      "interactive" => true,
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
    assert %{"kind" => "notice", "text" => words} = outcome["feedback"]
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

  test "B9: a !cmd whose conversation was deleted ends without a row or a crash; its claim goes",
       c do
    b = conversation!(c)
    a = c.a.id
    backend = attach!(c, a)
    monitor = Process.monitor(backend)
    release = release_path(c)
    marker = "b9-gone-#{System.unique_integer([:positive])}"

    try do
      assert shell!(backend, a, held_command(release, marker))["status"] == "accepted"
      assert dispatch(backend, a, "/delete")["status"] == "accepted"
      assert shown(backend) == b.id
      assert Conversations.get(a) == nil
      assert Claim.holder(a) == nil
    after
      File.write(release, "")
    end

    assert eventually(fn -> shell_idle?(backend) end, 400)
    refute_received {:DOWN, ^monitor, :process, _, _}
    assert messages(b.id, "shell") == []
    assert messages(a, "shell") == []
    assert shell!(backend, b.id, "echo #{marker}-b")["status"] == "accepted"
    assert eventually(fn -> shell_idle?(backend) end, 400)
    assert [output] = messages(b.id, "shell")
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

    standalone =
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

    _run_two = live_run(two.id)
    wait!(two.id)

    assert %{"total" => 1, "live" => 1, "waiting" => [wait]} = watch_shell!(standalone)
    assert wait["conversation_id"] == two.id
  end
end
