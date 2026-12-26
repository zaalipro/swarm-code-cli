defmodule SwarmCode.Daemon.Service.ConversationActsTest do
  @moduledoc """
  The /sessions page's changes (`conversations.act`) through the persisted backend: what
  each action does, why a session is left as it is, and what happens when a request is
  cut short. `/delete` typed in the chat is refused for the same reasons.
  """
  use ExUnit.Case, async: false
  import Ecto.Query
  import SwarmCode.Test.C020Backend

  alias SwarmCode.Daemon.Service.{ConversationActs, ConversationExport, QueueRecovery}
  alias SwarmCode.Domain.{Conversations, Projects, Repo}
  alias SwarmCode.Domain.Conversations.{Conversation, Run}
  alias SwarmCode.Protocol.{Scope, ServiceRequest}

  @global %Scope{kind: :global, id: nil, generation: 0}

  setup do
    world = setup_world("Acts")
    downloads = Path.join(world.path, "downloads")
    File.mkdir_p!(downloads)
    Application.put_env(:swarm_code_daemon, :export_dir, downloads)
    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :export_dir) end)

    open = conversation!(world.project, "Open session")
    %{world: world, project: world.project, open: open, downloads: downloads}
  end

  defp conversation!(project, title, changes \\ []) do
    {:ok, conversation} = Conversations.create(project.id)

    # The research a row may name need not exist.
    Repo.query!("PRAGMA foreign_keys = OFF")

    Repo.update_all(from(c in Conversation, where: c.id == ^conversation.id),
      set: [title: title] ++ changes
    )

    Repo.query!("PRAGMA foreign_keys = ON")

    stored(conversation.id)
  end

  defp stored(id), do: Repo.get(Conversation, id)

  defp run!(conversation, status) do
    Repo.insert!(%Run{
      conversation_id: conversation.id,
      kind: "workflow",
      status: status,
      started_at: now()
    })
  end

  defp say!(conversation, text) do
    {:ok, message} =
      Conversations.create_message(%{
        conversation_id: conversation.id,
        role: "user",
        content: text
      })

    message
  end

  defp act(backend, action, ids, options) do
    request = %ServiceRequest{
      operation: :conversations_act,
      params: %{"action" => action, "ids" => ids, "title" => options[:title]},
      timeout_ms: options[:timeout_ms] || 5_000
    }

    {:ok, %{"response_kind" => "outcome", "value" => value}} =
      GenServer.call(
        backend,
        {:service_request, options[:id] || id("act"), @global, request},
        15_000
      )

    value
  end

  defp acted(backend, action, ids, options \\ []) do
    value = act(backend, action, ids, options)
    assert value["status"] == "accepted"
    assert value["result"]["kind"] == "conversations"
    value
  end

  defp refused(value), do: Map.new(value["result"]["refused"], &{&1["id"], &1["reason"]})
  defp notice(value), do: value["reason"]["text"]

  test "rename, pin and unpin move nothing", c do
    session = conversation!(c.project, "Before", updated_at: ~U[2026-10-01 10:00:00.000000Z])
    backend = start_backend(c.world, c.open)

    assert %{"result" => %{"done" => 1, "refused" => []}} =
             acted(backend, "rename", [session.id], title: "After · déjà")

    acted(backend, "pin", [session.id])
    renamed = stored(session.id)
    assert renamed.title == "After · déjà"
    assert renamed.pinned_at
    assert renamed.updated_at == session.updated_at

    acted(backend, "pin", [session.id])
    assert stored(session.id).pinned_at == renamed.pinned_at
    acted(backend, "unpin", [session.id])
    assert stored(session.id).pinned_at == nil
  end

  test "a paused run of a folded turn does not keep its session; one that runs does", c do
    [folded, live] = for title <- ~w(folded live), do: conversation!(c.project, title)
    run!(folded, "paused")
    run!(live, "running")
    Repo.update_all(Run, set: [superseded_at: DateTime.utc_now()])
    backend = start_backend(c.world, c.open)

    value = acted(backend, "archive", [folded.id, live.id])
    assert refused(value) == %{live.id => "running"}
    assert stored(folded.id).archived_at

    value = acted(backend, "delete", [folded.id, live.id])
    assert refused(value) == %{live.id => "running"}
    refute stored(folded.id)
  end

  test "archive and bring back, the open session too; unfinished work keeps a session", c do
    [free, live, paused, asks, queued] =
      for title <- ~w(free live paused asks queued), do: conversation!(c.project, title)

    run!(free, "done")
    run!(live, "running")
    run!(paused, "paused")
    run!(asks, "waiting_user")
    {:ok, _} = Conversations.append_queued(queued.id, "later")
    gone = Ecto.UUID.generate()
    research = conversation!(c.project, "research", research_id: 4)
    backend = start_backend(c.world, c.open)

    ids = Enum.map([free, live, paused, asks, queued, c.open, research], & &1.id) ++ [gone]
    value = acted(backend, "archive", ids)
    assert value["result"]["done"] == 2

    assert refused(value) == %{
             live.id => "running",
             paused.id => "running",
             asks.id => "running",
             queued.id => "queued",
             research.id => "gone",
             gone => "gone"
           }

    assert stored(free.id).archived_at
    assert stored(c.open.id).archived_at
    refute stored(live.id).archived_at

    # The backend still shows the open one, and `/sessions` can open an archived one.
    assert :sys.get_state(backend).opts[:conversation_id] == c.open.id

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             command(backend, "open", scope(c.open), :conversation_open, %{
               "conversation_id" => free.id
             })

    assert stored(free.id).archived_at

    acted(backend, "unarchive", [free.id, c.open.id])
    assert stored(free.id).archived_at == nil
  end

  test "a fork is a session of its own, and the terminal stays where it is", c do
    session = conversation!(c.project, String.duplicate("long title ", 10), archived_at: now())
    say!(session, "one")
    say!(session, "two")
    run!(session, "running")
    backend = start_backend(c.world, c.open)

    assert %{"identifiers" => [fork], "result" => %{"done" => 1}} =
             acted(backend, "fork", [session.id])

    assert %{archived_at: nil, title: "Fork: long title" <> _} = stored(fork)
    assert length(Conversations.list_messages(fork)) == 2
    assert :sys.get_state(backend).opts[:conversation_id] == c.open.id
  end

  test "an export writes a file for each session and never over another", c do
    other_root = Path.join(c.world.path, "other")
    File.mkdir_p!(other_root)
    {:ok, other} = Projects.create(%{name: "Other", root_path: other_root})
    one = conversation!(c.project, "Same name")
    two = conversation!(other, "Same name")
    say!(one, "what the first one asked")
    say!(two, "what the second one asked")
    backend = start_backend(c.world, c.open)

    first = acted(backend, "export", [one.id])["result"]["path"]
    assert Path.dirname(first) == c.downloads
    assert File.read!(first) =~ "what the first one asked"

    value = acted(backend, "export", [one.id, two.id])
    assert value["result"]["path"] == c.downloads
    assert length(File.ls!(c.downloads)) == 3
    texts = for name <- File.ls!(c.downloads), do: File.read!(Path.join(c.downloads, name))
    assert Enum.count(texts, &(&1 =~ "what the first one asked")) == 2
    assert Enum.count(texts, &(&1 =~ "what the second one asked")) == 1
  end

  test "without a Downloads folder a file goes to its own project, never to a removed one", c do
    Application.put_env(:swarm_code_daemon, :export_dir, Path.join(c.world.path, "nowhere"))
    other_root = Path.join(c.world.path, "other")
    File.mkdir_p!(other_root)
    {:ok, other} = Projects.create(%{name: "Other", root_path: other_root})
    one = conversation!(c.project, "Here")
    two = conversation!(other, "There")
    backend = start_backend(c.world, c.open)

    assert %{"done" => 2, "path" => nil} = acted(backend, "export", [one.id, two.id])["result"]
    assert [_] = Path.wildcard(Path.join(other_root, "*.md"))

    File.rm_rf!(other_root)
    value = acted(backend, "export", [two.id])
    assert refused(value) == %{two.id => "failed"}
    refute File.exists?(other_root)
  end

  test "a delete takes what is free and says why it left the rest", c do
    titles = ~w(free paused queued journaled chained shell)

    [free, paused, queued, journaled, chained, shell] =
      sessions = for title <- titles, do: conversation!(c.project, title)

    say!(free, "hello")
    run!(paused, "paused")
    {:ok, _} = Conversations.append_queued(queued.id, "later")
    journal!(journaled.id, ["kept for later"])
    {:ok, _} = Registry.register(SwarmCode.Domain.Registry, {:chain, chained.id, "run"}, nil)
    backend = start_backend(c.world, shell)

    shell_command(backend, shell)

    # The `!cmd` goes on in the session it was typed in.
    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             command(backend, "open", scope(shell), :conversation_open, %{
               "conversation_id" => c.open.id
             })

    ids = Enum.map(sessions, & &1.id) ++ [c.open.id]
    value = acted(backend, "delete", ids)

    assert refused(value) == %{
             paused.id => "running",
             queued.id => "queued",
             journaled.id => "queued",
             chained.id => "running",
             shell.id => "running",
             c.open.id => "open"
           }

    assert value["result"]["done"] == 1
    assert stored(free.id) == nil
    for %{id: id} <- [paused, queued, journaled, chained, shell, c.open], do: assert(stored(id))
    assert Process.alive?(backend)
  end

  test "a hundred sessions at once, each on its own", c do
    sessions = for n <- 1..99, do: conversation!(c.project, "Session #{n}")
    for {session, n} <- Enum.with_index(sessions), rem(n, 3) == 0, do: run!(session, "paused")
    backend = start_backend(c.world, c.open)

    value = acted(backend, "delete", [c.open.id | Enum.map(sessions, & &1.id)])
    assert value["result"]["done"] == 66
    assert Enum.frequencies(Map.values(refused(value))) == %{"open" => 1, "running" => 33}
    assert Repo.aggregate(from(x in Conversation, where: x.id != ^c.open.id), :count) == 33
  end

  test "the same request answers the same, and does nothing twice", c do
    session = conversation!(c.project, "Once")
    backend = start_backend(c.world, c.open)
    request = id("twice")
    first = act(backend, "fork", [session.id], id: request)
    assert act(backend, "fork", [session.id], id: request) == first
    assert Repo.aggregate(from(x in Conversation, where: like(x.title, "Fork:%")), :count) == 1
  end

  test "a request cut short says its outcome is not known; a switch does not cut it", c do
    test = self()

    slow = fn action, ids, title, facts ->
      send(test, {:acting, self()})
      receive do: (:go_on -> :ok)
      ConversationActs.run(action, ids, title, facts)
    end

    [one, two] = for title <- ~w(one two), do: conversation!(c.project, title)
    backend = start_backend(c.world, c.open, work: %{conversations_act: slow})

    assert %{"status" => "outcome_unknown"} = act(backend, "delete", [one.id], timeout_ms: 50)
    assert_receive {:acting, _}

    asked = Task.async(fn -> acted(backend, "delete", [one.id]) end)
    assert_receive {:acting, worker}

    # Nothing opens what is being deleted.
    assert {:ok, %{"value" => %{"status" => "rejected", "reason" => %{"text" => words}}}} =
             command(backend, "open", scope(c.open), :conversation_open, %{
               "conversation_id" => one.id
             })

    assert words == "That conversation is being deleted."

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             command(backend, "open", scope(c.open), :conversation_open, %{
               "conversation_id" => two.id
             })

    send(worker, :go_on)
    assert Task.await(asked)["result"]["done"] == 1
    assert stored(one.id) == nil
    assert Process.alive?(backend)
  end

  test "a run whose row has ended keeps its session until its process has ended too", c do
    session = conversation!(c.project, "Hook still runs")
    run = run!(session, "done")
    backend = start_backend(c.world, c.open)
    test = self()

    # As a workflow's process between its last row and the turn it starts next.
    process =
      spawn_link(fn ->
        {:ok, _} =
          Registry.register(SwarmCode.Domain.Registry, {:run, run.id}, {session.id, "workflow"})

        send(test, :registered)
        receive do: (:end -> :ok)
      end)

    assert_receive :registered
    assert refused(acted(backend, "delete", [session.id])) == %{session.id => "running"}
    assert stored(session.id)

    down = Process.monitor(process)
    send(process, :end)
    assert_receive {:DOWN, ^down, :process, ^process, _reason}
    assert %{"result" => %{"done" => 1}} = acted(backend, "delete", [session.id])
    assert stored(session.id) == nil
  end

  test "exports of one name at the same moment are a file each", c do
    sessions =
      for n <- 1..6 do
        session = conversation!(c.project, "Same name")
        say!(session, "words of #{n}")
        Repo.preload(session, :project)
      end

    files =
      sessions
      |> Task.async_stream(&ConversationExport.write/1, max_concurrency: 6)
      |> Enum.map(fn {:ok, {:ok, file}} -> File.read!(file) end)

    assert length(File.ls!(c.downloads)) == 6
    for n <- 1..6, do: assert(Enum.count(files, &(&1 =~ "words of #{n}")) == 1)
  end

  test "Home and the pages of this terminal follow every change", c do
    session = conversation!(c.project, "Watched")
    backend = start_backend(c.world, c.open)
    before = :sys.get_state(backend).home_revision
    acted(backend, "archive", [session.id])
    assert eventually(fn -> :sys.get_state(backend).home_revision > before end)

    # So does a change another terminal made.
    before = :sys.get_state(backend).home_revision
    {:ok, _} = Conversations.set_archived(session.id, false)
    assert eventually(fn -> :sys.get_state(backend).home_revision > before end)
  end

  describe "/delete typed in the chat" do
    test "is refused while work is paused, messages wait or a !cmd runs", c do
      paused = conversation!(c.project, "Paused")
      run!(paused, "paused")
      backend = start_backend(c.world, paused)
      assert {:ok, %{"value" => value}} = send_text(backend, scope(paused), "/delete")
      assert value["status"] == "rejected"
      assert notice(value) =~ "unfinished work: running, paused or waiting for you"

      queued = conversation!(c.project, "Queued")
      journal!(queued.id, ["later"])

      busy = conversation!(c.project, "Shell")

      for {session, words} <- [{queued, "queued messages"}, {busy, "unfinished work"}] do
        assert {:ok, %{"value" => %{"status" => "accepted"}}} =
                 command(backend, "open", @global, :conversation_open, %{
                   "conversation_id" => session.id
                 })

        if session == busy, do: shell_command(backend, busy)
        assert {:ok, %{"value" => value}} = send_text(backend, scope(session), "/ delete")
        assert value["status"] == "rejected"
        assert notice(value) =~ words
      end

      for %{id: id} <- [paused, queued, busy], do: assert(stored(id))
    end

    test "queued, it is refused the same way, and what waits behind it still goes", c do
      session = conversation!(c.project, "Busy queue")
      run!(session, "paused")
      {:ok, _} = Conversations.append_queued(session.id, "/delete")
      backend = start_backend(c.world, session)

      assert eventually(fn -> not Conversations.queued?(session.id) end)
      :sys.get_state(backend)
      assert stored(session.id)
    end

    test "queued before the start, it tells the first screen that watches where it went", c do
      session = conversation!(c.project, "Deletes itself")
      {:ok, _} = Conversations.append_queued(session.id, "/delete")
      backend = start_backend(c.world, session)
      assert eventually(fn -> stored(session.id) == nil end)
      assert :sys.get_state(backend).opts[:conversation_id] == c.open.id

      watch_shell(backend, "s")
      send(backend, {:service_ready, self(), "s"})
      assert_moved(backend, "s", c.open.id)
      # Once.
      assert :sys.get_state(backend).moved == nil
    end

    test "queued, a screen whose watch is not ready yet hears of it on its next one", c do
      session = conversation!(c.project, "Deletes itself")
      backend = start_backend(c.world, session)
      watch_shell(backend, "early")
      {:ok, _} = Conversations.append_queued(session.id, "/delete")
      send(backend, {:drain_queue, session.id})
      assert eventually(fn -> stored(session.id) == nil end)

      watch_shell(backend, "next")
      send(backend, {:service_ready, self(), "next"})
      assert_moved(backend, "next", c.open.id)
    end

    test "never stays on a deleted session when the next one is being deleted", c do
      test = self()

      slow = fn _action, _ids, _title, _facts ->
        send(test, :acting)
        receive do: (:never -> :ok)
      end

      shown = conversation!(c.project, "Shown")
      backend = start_backend(c.world, shown, work: %{conversations_act: slow})
      spawn_link(fn -> act(backend, "delete", [c.open.id], timeout_ms: 10_000) end)
      assert_receive :acting

      assert {:ok, %{"value" => value}} = send_text(backend, scope(shown), "/delete")
      assert %{"status" => "accepted", "identifiers" => [next]} = value
      assert value["feedback"]["text"] =~ "is being deleted too"
      assert stored(shown.id) == nil
      refute next in [shown.id, c.open.id]
      assert :sys.get_state(backend).opts[:conversation_id] == next
      assert stored(next)
    end

    test "still deletes a free session, and never lands on an archived one", c do
      conversation!(c.project, "Archived, newest",
        archived_at: now(),
        updated_at: DateTime.add(now(), 60, :second)
      )

      session = conversation!(c.project, "Free")
      backend = start_backend(c.world, session)
      assert {:ok, %{"value" => value}} = send_text(backend, scope(session), "/delete")
      assert %{"status" => "accepted", "identifiers" => [next]} = value
      assert next == c.open.id
      assert stored(session.id) == nil
    end
  end

  defp watch_shell(backend, ref) do
    request = %ServiceRequest{
      operation: :watch,
      timeout_ms: 1_000,
      params: %{
        "watch_ref" => ref,
        "slot" => "shell",
        "page_size" => 20,
        "byte_limit" => 262_144
      }
    }

    assert {:watch, 0, _, _, _} =
             GenServer.call(backend, {:service_watch, self(), "watch-" <> ref, @global, request})
  end

  defp assert_moved(backend, ref, to) do
    assert_receive {:service_delta, ^backend, ^ref,
                    %{"kind" => "toast", "body" => %{"conversation_id" => ^to}}},
                   2_000
  end

  defp now, do: DateTime.utc_now()

  # A `!cmd` that runs until the backend stops.
  defp shell_command(backend, conversation) do
    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             command(backend, "shell", scope(conversation), :shell_run, %{"command" => "sleep 30"})

    assert :sys.get_state(backend).shell.conversation_id == conversation.id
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
end
