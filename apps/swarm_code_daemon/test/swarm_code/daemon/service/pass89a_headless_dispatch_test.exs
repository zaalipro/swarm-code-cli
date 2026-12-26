defmodule SwarmCode.Daemon.Service.Pass89aHeadlessDispatchTest do
  @moduledoc """
  pass 89a (lane headless): what the persisted backend does with an
  `ncode -p` send.

  - E33: a send with `"queue" => false` is refused where it would wait on the
    conversation's queue (behind a compaction, or a `/compact` behind a running
    turn), and the queue stays as it was; the screen's send (no key) queues as
    before.
  - E31: a backend opened with its own `--approval` adds a message only to a
    turn it started; another turn is refused before any steer (a plain send and
    an explicit `run.steer`), and a backend without `--approval` steers it as
    before.
  - E36: a send whose turn the engine chains onto an automatic compaction: the
    compaction's summary carries `chained`, the turn's `continues_run_id`
    (its `parent_run_id` stays nil, so every screen that reads it is
    unchanged), and `RunProcesses.pending?/1` answers for the compaction while
    its chain waits. The same holds for a command that starts a chat turn
    (`/plan`, a custom command), sent or drained from the queue; the turn is
    found by its place after the compaction's row, never by its text, so an
    older message with the same words is never taken for it. A `/compact` the
    user typed is not `chained`.
  """
  use ExUnit.Case, async: false
  @moduletag timeout: 120_000
  @moduletag :capture_log

  alias SwarmCode.Daemon.Service.{CommandLedger, PersistedBackend, RunProcesses}
  alias SwarmCode.Domain.{Conversations, Engine, Projects, Providers, Repo, Research}
  alias SwarmCode.Test.C020Backend, as: Fixture
  alias SwarmCode.Test.LoopbackHTTP, as: HTTP

  setup do
    world = Fixture.setup_world("headless-dispatch")
    {:ok, project} = Projects.trust(world.project)
    world = %{world | project: project}
    {:ok, conversation} = Conversations.create(project.id)
    on_exit(fn -> Engine.stop_all(conversation.id) end)
    %{world: world, conversation: conversation, scope: Fixture.scope(conversation)}
  end

  # Answers by what the request asks. A compaction (when `:compaction` is in
  # `hold`), a message containing HOLD (when `:turn` is) and a resumed turn
  # (when `:resume` is) tell the test `{:held, tag, pid}` and wait for
  # `:release`; everything else answers at once.
  defp provider!(c, hold) do
    test = self()

    server =
      HTTP.start(fn socket, request, _turn ->
        last =
          request.body
          |> Jason.decode!()
          |> Map.fetch!("messages")
          |> List.last()
          |> Jason.encode!()

        # After a compaction the summary and the earlier requests stand in front
        # of the message, in the same one.
        own = last |> String.split(~S(\n\n)) |> List.last()

        cond do
          String.contains?(last, "Compact this conversation") ->
            held(test, :compaction in hold, :compaction)
            sse(socket, "## Goal\nsummary")

          String.contains?(own, "HOLD") ->
            held(test, :turn in hold, :turn)
            sse(socket, "held-ok")

          # `Engine.resume_prompt/3`: what a resumed chat turn reads.
          String.contains?(last, "Continue the interrupted turn") ->
            held(test, :resume in hold, :resume)
            sse(socket, "resumed-ok")

          true ->
            sse(socket, "plain-ok")
        end
      end)

    on_exit(fn -> HTTP.stop(server) end)

    {:ok, provider} =
      Providers.create(%{
        name: "headless-#{System.unique_integer([:positive])}",
        kind: "openai_compatible",
        base_url: server.url <> "/v1",
        models: ["fixture"],
        default_model: "fixture"
      })

    {:ok, conversation} =
      Conversations.update(c.conversation, %{chat_provider_id: provider.id, chat_model: "fixture"})

    %{c | conversation: conversation}
  end

  defp held(test, true, tag) do
    send(test, {:held, tag, self()})
    receive(do: (:release -> :ok))
  end

  defp held(_test, false, _tag), do: :ok

  defp sse(socket, text) do
    HTTP.stream(socket, [
      HTTP.sse(%{
        "choices" => [%{"index" => 0, "delta" => %{"content" => text}, "finish_reason" => "stop"}]
      })
    ])
  end

  # A plain send, with `extra` dispatch params (the `queue` key).
  defp send_text(backend, scope, text, extra \\ %{}) do
    params =
      Map.merge(
        %{
          "action" => "send",
          "text" => text,
          "target" => %{"kind" => "main", "id" => nil},
          "attachment_refs" => []
        },
        extra
      )

    {:ok, %{"value" => value}} = Fixture.command(backend, "send", scope, :dispatch_send, params)
    value
  end

  defp queued(c), do: Conversations.get(c.conversation.id).queued || []

  defp all_done?(c),
    do: Enum.all?(Conversations.list_runs(c.conversation.id), &(&1.status == "done"))

  defp first_turn(c, backend) do
    assert %{"status" => "accepted", "disposition" => "started"} =
             send_text(backend, c.scope, "first")

    assert Fixture.eventually(fn -> all_done?(c) end)
  end

  defp summaries(backend, scope), do: Fixture.workspace(backend, scope)["runs"]

  # Every run of the conversation has ended, its process and chain too, once
  # `drained` holds (a queued prompt has started): nothing writes after the
  # test's Repo stops.
  defp settle(c, drained \\ fn -> true end) do
    assert Fixture.eventually(fn ->
             drained.() and
               Enum.all?(
                 Conversations.list_runs(c.conversation.id),
                 &(&1.status != "running" and not RunProcesses.pending?(&1.id))
               )
           end)
  end

  defp started?(c, text),
    do:
      Enum.any?(
        Conversations.list_messages(c.conversation.id),
        &(&1.content == text and is_binary(&1.run_id))
      )

  describe "E33: a send that asked never to wait" do
    test "is refused behind a compaction, and the screen's send still queues", c do
      c = provider!(c, [:compaction])
      backend = Fixture.start_backend(c.world, c.conversation)
      first_turn(c, backend)

      {:ok, _compact} = Engine.start_compact(c.conversation, "")
      assert_receive {:held, :compaction, compactor}, 30_000

      try do
        refused = send_text(backend, c.scope, "second", %{"queue" => false})

        assert %{
                 "status" => "rejected",
                 "identifiers" => [],
                 "reason" => %{"code" => "would_queue", "text" => words}
               } = refused

        assert words =~ "ncode -p does not wait on the queue"
        assert queued(c) == []

        # Absent or true, the queue takes it as before (the screen, `--plain`).
        assert %{"status" => "accepted", "disposition" => "queued"} =
                 send_text(backend, c.scope, "third", %{"queue" => true})

        assert queued(c) == ["third"]
      after
        send(compactor, :release)
      end

      settle(c, fn -> queued(c) == [] and started?(c, "third") end)
    end

    test "a /compact behind a running turn is refused, and nothing is queued", c do
      c = provider!(c, [:turn])
      backend = Fixture.start_backend(c.world, c.conversation)
      first_turn(c, backend)

      assert %{"disposition" => "started", "identifiers" => [run_id]} =
               send_text(backend, c.scope, "HOLD on")

      assert_receive {:held, :turn, handler}, 30_000

      try do
        assert %{"status" => "rejected", "reason" => %{"code" => "would_queue"}} =
                 send_text(backend, c.scope, "/compact", %{"queue" => false})

        assert queued(c) == []
        assert RunProcesses.alive?(run_id)

        assert %{"status" => "accepted", "disposition" => "queued"} =
                 send_text(backend, c.scope, "/compact")

        assert queued(c) == ["/compact"]
      after
        send(handler, :release)
      end

      settle(c, fn ->
        queued(c) == [] and
          Enum.any?(Conversations.list_runs(c.conversation.id), &(&1.kind == "compact"))
      end)
    end

    # Gate C-3: the parser reads `/ compact` (a blank after the slash) as
    # `/compact`, and the backend now names it the same way. It used to
    # count as no known command and start a compaction beside the running
    # turn; for a -p it is refused, and the screen's send queues it.
    test "a / compact behind a running turn is refused like /compact, and nothing starts", c do
      c = provider!(c, [:turn])
      backend = Fixture.start_backend(c.world, c.conversation)
      first_turn(c, backend)

      assert %{"disposition" => "started", "identifiers" => [run_id]} =
               send_text(backend, c.scope, "HOLD on")

      assert_receive {:held, :turn, handler}, 30_000

      try do
        runs = Enum.map(Conversations.list_runs(c.conversation.id), & &1.id)

        assert %{
                 "status" => "rejected",
                 "identifiers" => [],
                 "reason" => %{"code" => "would_queue"}
               } = send_text(backend, c.scope, "/ compact", %{"queue" => false})

        assert Enum.map(Conversations.list_runs(c.conversation.id), & &1.id) == runs
        refute Enum.any?(Conversations.list_runs(c.conversation.id), &(&1.kind == "compact"))
        assert queued(c) == []
        assert RunProcesses.alive?(run_id)

        assert %{"status" => "accepted", "disposition" => "queued"} =
                 send_text(backend, c.scope, "/ compact")

        assert queued(c) == ["/ compact"]
        assert Enum.map(Conversations.list_runs(c.conversation.id), & &1.id) == runs
      after
        send(handler, :release)
      end

      settle(c, fn ->
        queued(c) == [] and
          Enum.any?(Conversations.list_runs(c.conversation.id), &(&1.kind == "compact"))
      end)
    end
  end

  describe "E31: a backend with its own --approval" do
    test "does not add to a turn it did not start, while the screen's backend does", c do
      c = provider!(c, [:turn])

      {:ok, run_id} =
        Engine.start_chat_turn(c.conversation, "HOLD elsewhere", [], approval_mode: "full_access")

      assert_receive {:held, :turn, handler}, 30_000

      try do
        backend = Fixture.start_backend(c.world, c.conversation, approval_mode: "read_only")

        assert %{
                 "status" => "rejected",
                 "identifiers" => [],
                 "reason" => %{"code" => "approval_mismatch", "text" => words}
               } = send_text(backend, c.scope, "MISMATCH-MARK")

        assert words =~ "--approval does not apply to it"

        assert {:ok,
                %{
                  "value" => %{
                    "status" => "rejected",
                    "reason" => %{"code" => "approval_mismatch"}
                  }
                }} =
                 Fixture.command(backend, "steer", c.scope, :run_steer, %{
                   "run_id" => run_id,
                   "node_id" => nil,
                   "text" => "MISMATCH-MARK",
                   "attachment_refs" => []
                 })

        refute Enum.any?(
                 Conversations.list_messages(c.conversation.id),
                 &(&1.content == "MISMATCH-MARK")
               )

        assert queued(c) == []

        # Without --approval (the screen) the same send joins the turn.
        screen = Fixture.start_backend(c.world, c.conversation)

        assert %{"status" => "accepted", "disposition" => "steered", "identifiers" => [^run_id]} =
                 send_text(screen, c.scope, "JOINED-MARK")
      after
        send(handler, :release)
      end

      settle(c)
    end

    test "adds to the turn it started itself", c do
      c = provider!(c, [:turn])
      backend = Fixture.start_backend(c.world, c.conversation, approval_mode: "read_only")

      assert %{"disposition" => "started", "identifiers" => [run_id]} =
               send_text(backend, c.scope, "HOLD mine")

      assert_receive {:held, :turn, handler}, 30_000

      try do
        assert %{"status" => "accepted", "disposition" => "steered", "identifiers" => [^run_id]} =
                 send_text(backend, c.scope, "and this")
      after
        send(handler, :release)
      end

      settle(c)
    end
  end

  describe "E36: a send chained onto an automatic compaction" do
    test "names the compaction, and the turn names what it continues; no launcher", c do
      c = provider!(c, [:compaction, :turn])
      backend = Fixture.start_backend(c.world, c.conversation, approval_mode: "read_only")
      first_turn(c, backend)
      [first] = Conversations.list_runs(c.conversation.id)
      :ok = Conversations.mark_compact_due(c.conversation.id)

      assert %{"status" => "accepted", "disposition" => "started", "identifiers" => [compact_id]} =
               send_text(backend, c.scope, "HOLD next")

      assert Conversations.get_run(compact_id).kind == "compact"
      assert_receive {:held, :compaction, compactor}, 30_000

      # While the compaction runs, its chain waits under its id: the send's
      # turn exists nowhere else.
      assert RunProcesses.chained?(compact_id) and RunProcesses.pending?(compact_id)
      send(compactor, :release)
      assert_receive {:held, :turn, handler}, 30_000

      try do
        [chat] =
          Enum.filter(
            Conversations.list_runs(c.conversation.id),
            &(&1.kind == "chat" and &1.id not in [first.id, compact_id])
          )

        assert chat.launched_by_run_id == nil

        assert Fixture.eventually(fn ->
                 Enum.any?(summaries(backend, c.scope), &(&1["continues_run_id"] == compact_id))
               end)

        by_id = Map.new(summaries(backend, c.scope), &{&1["id"], &1})
        assert by_id[chat.id]["continues_run_id"] == compact_id
        assert by_id[chat.id]["parent_run_id"] == nil
        refute Map.has_key?(by_id[chat.id], "chained")
        assert by_id[compact_id]["chained"] == true
        refute Map.has_key?(by_id[compact_id], "continues_run_id")
        # Every other summary keeps its keys.
        refute Map.has_key?(by_id[first.id], "continues_run_id")
        refute Map.has_key?(by_id[first.id], "chained")

        # The turn is this backend's: a message joins it under its --approval.
        assert %{"disposition" => "steered", "identifiers" => [chat_id]} =
                 send_text(backend, c.scope, "also")

        assert chat_id == chat.id
      after
        send(handler, :release)
      end

      assert Fixture.eventually(fn -> all_done?(c) end)
      settle(c)
      refute RunProcesses.chained?(compact_id)
    end

    # The chain's turn of `compact_id`: the chat run whose user message the
    # engine stored after the compaction's row.
    defp chained_turn(c, backend, compact_id) do
      assert Fixture.eventually(fn ->
               Enum.any?(summaries(backend, c.scope), &(&1["continues_run_id"] == compact_id))
             end)

      by_id = Map.new(summaries(backend, c.scope), &{&1["id"], &1})
      [turn] = Enum.filter(Map.values(by_id), &(&1["continues_run_id"] == compact_id))
      assert by_id[compact_id]["chained"] == true
      assert turn["parent_run_id"] == nil
      turn
    end

    test "a /plan and a custom command are linked by place, not by text", c do
      c = provider!(c, [])

      File.mkdir_p!(Path.join(c.world.root, ".swarm_code/commands"))

      File.write!(
        Path.join(c.world.root, ".swarm_code/commands/deploy.md"),
        "---\ndescription: Ship it\n---\nDeploy $ARGUMENTS now\n"
      )

      backend = Fixture.start_backend(c.world, c.conversation)
      first_turn(c, backend)

      for {text, stored} <- [
            {"/plan the release", "the release"},
            {"/deploy web", "Deploy web now"}
          ] do
        :ok = Conversations.mark_compact_due(c.conversation.id)

        assert %{"disposition" => "started", "identifiers" => [compact_id]} =
                 send_text(backend, c.scope, text, %{"queue" => false})

        assert Conversations.get_run(compact_id).kind == "compact"
        turn = chained_turn(c, backend, compact_id)

        [message] =
          Enum.filter(
            Conversations.list_messages(c.conversation.id),
            &(&1.run_id == turn["id"] and &1.role == "user")
          )

        assert message.role == "user" and message.content == stored
        settle(c)
      end

      assert all_done?(c)
    end

    test "an older message with the same words is not taken for the turn", c do
      c = provider!(c, [:turn])
      backend = Fixture.start_backend(c.world, c.conversation)

      assert %{"disposition" => "started", "identifiers" => [old_id]} =
               send_text(backend, c.scope, "continue")

      assert Fixture.eventually(fn -> all_done?(c) end)
      :ok = Conversations.mark_compact_due(c.conversation.id)

      assert %{"disposition" => "started", "identifiers" => [compact_id]} =
               send_text(backend, c.scope, "continue")

      turn = chained_turn(c, backend, compact_id)
      assert turn["id"] not in [old_id, compact_id]
      assert Conversations.get_run(turn["id"]).kind == "chat"
      settle(c)
    end

    test "a /plan drained from the queue is linked too", c do
      c = provider!(c, [:turn])
      backend = Fixture.start_backend(c.world, c.conversation)
      first_turn(c, backend)

      assert %{"disposition" => "started"} = send_text(backend, c.scope, "HOLD on")
      assert_receive {:held, :turn, handler}, 30_000

      try do
        # The screen queues it behind the live turn (Tab: a command runs
        # beside a live turn otherwise), and the turn's end finds the
        # conversation due for a compaction.
        assert %{"disposition" => "queued"} =
                 send_text(backend, c.scope, "/plan queued work", %{"action" => "queue"})

        :ok = Conversations.mark_compact_due(c.conversation.id)
      after
        send(handler, :release)
      end

      assert Fixture.eventually(fn ->
               queued(c) == [] and
                 Enum.any?(Conversations.list_runs(c.conversation.id), &(&1.kind == "compact"))
             end)

      [compaction] =
        Enum.filter(Conversations.list_runs(c.conversation.id), &(&1.kind == "compact"))

      turn = chained_turn(c, backend, compaction.id)

      assert Enum.any?(
               Conversations.list_messages(c.conversation.id),
               &(&1.run_id == turn["id"] and &1.content == "queued work")
             )

      settle(c)
    end

    test "a /compact the user typed is not chained", c do
      c = provider!(c, [])
      backend = Fixture.start_backend(c.world, c.conversation)
      first_turn(c, backend)

      assert %{"disposition" => "started", "identifiers" => [compact_id]} =
               send_text(backend, c.scope, "/compact", %{"queue" => false})

      assert Fixture.eventually(fn -> all_done?(c) end)
      by_id = Map.new(summaries(backend, c.scope), &{&1["id"], &1})
      refute Map.has_key?(by_id[compact_id], "chained")
      refute Enum.any?(Map.values(by_id), &(&1["continues_run_id"] == compact_id))
      settle(c)
    end

    # pass 89a gate C (GCS5): the lookup that links the turn to the
    # compaction can fail (a busy database, a pool timeout). That is not "no
    # chain": the compaction stays `chained` until the lookup answers, so
    # `ncode -p` never reports the compaction alone (its lost-chain branch,
    # one_shot_follow_test), and the link is made once the lookup works.
    test "a chain lookup that fails keeps the compaction chained until it answers", c do
      c = provider!(c, [:compaction])
      failing = start_supervised!({Agent, fn -> true end})

      lookup = fn run_id, conversation_id ->
        # a busy database as the backend meets it: the query raises
        if Agent.get(failing, & &1),
          do: raise("database busy"),
          else: PersistedBackend.chained_message_for_test(run_id, conversation_id)
      end

      backend = Fixture.start_backend(c.world, c.conversation, chain_lookup: lookup)
      first_turn(c, backend)
      :ok = Conversations.mark_compact_due(c.conversation.id)

      assert %{"disposition" => "started", "identifiers" => [compact_id]} =
               send_text(backend, c.scope, "next", %{"queue" => false})

      assert Conversations.get_run(compact_id).kind == "compact"
      assert_receive {:held, :compaction, compactor}, 30_000

      # Unknown: chained, and nothing continues it yet.
      by_id = Map.new(summaries(backend, c.scope), &{&1["id"], &1})
      assert by_id[compact_id]["chained"] == true
      refute Enum.any?(Map.values(by_id), &(&1["continues_run_id"] == compact_id))

      send(compactor, :release)

      assert Fixture.eventually(fn ->
               all_done?(c) and length(Conversations.list_runs(c.conversation.id)) == 3
             end)

      # Still failing after the compaction and its turn ended: still chained,
      # with no turn named, which `ncode -p` reports as a turn it could not
      # follow (exit 1), never as the compaction's success.
      by_id = Map.new(summaries(backend, c.scope), &{&1["id"], &1})
      assert by_id[compact_id]["chained"] == true
      refute Enum.any?(Map.values(by_id), &(&1["continues_run_id"] == compact_id))

      # The lookup works again: the next projection links the turn.
      :ok = Agent.update(failing, fn _ -> false end)
      turn = chained_turn(c, backend, compact_id)
      assert Conversations.get_run(turn["id"]).kind == "chat"
      settle(c)
    end

    test "a /compact the user typed is not chained when the lookup fails either", c do
      c = provider!(c, [])
      lookup = fn _run_id, _conversation_id -> raise "database busy" end
      backend = Fixture.start_backend(c.world, c.conversation, chain_lookup: lookup)
      first_turn(c, backend)

      assert %{"disposition" => "started", "identifiers" => [compact_id]} =
               send_text(backend, c.scope, "/compact", %{"queue" => false})

      assert Fixture.eventually(fn -> all_done?(c) end)
      by_id = Map.new(summaries(backend, c.scope), &{&1["id"], &1})
      refute Map.has_key?(by_id[compact_id], "chained")
      settle(c)
    end
  end

  # -- pass 89a gate C (integrated) ------------------------------------------

  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0::64>>

  defp png!(c, name) do
    File.write!(Path.join(c.world.root, name), @png)
    name
  end

  defp staged(c, backend),
    do:
      {Enum.sort(:sys.get_state(backend).attachment_ids),
       Enum.sort(CommandLedger.staged_attachments(c.world.project.id, c.conversation.id))}

  defp attach!(backend, scope, name, extra) do
    assert %{"status" => "accepted", "result" => %{"kind" => "attachment"}, "identifiers" => [id]} =
             send_text(backend, scope, "/attach " <> name, extra)

    id
  end

  defp report!(c) do
    {:ok, row} = Research.create(%{"question" => "fixture", "project_id" => c.world.project.id})
    {:ok, row} = Research.update(row, %{status: "done"})
    File.write!(Research.result_path(row), "report")
    row.id
  end

  # The image and report ids of the user message with these words.
  defp sent_with(c, text) do
    [message] =
      Enum.filter(Conversations.list_messages(c.conversation.id), &(&1.content == text))

    {Enum.map(message.attachments || [], & &1["id"]), message.research_ids || []}
  end

  describe "gate C: an ncode -p send with images" do
    # GCS1: README says an attached -p prompt sent while a compaction runs is
    # refused and not stored; with an image it used to start a turn beside
    # the compaction. GCS2: what it staged for that prompt is unstaged, and
    # the screen's draft image stays.
    test "is refused behind a compaction, and only its own image is unstaged", c do
      c = provider!(c, [:compaction])
      backend = Fixture.start_backend(c.world, c.conversation)
      first_turn(c, backend)
      draft = attach!(backend, c.scope, png!(c, "draft.png"), %{})

      {:ok, compact_id} = Engine.start_compact(c.conversation, "")
      assert_receive {:held, :compaction, compactor}, 30_000

      try do
        own = attach!(backend, c.scope, png!(c, "own.png"), %{"queue" => false})
        assert staged(c, backend) == {Enum.sort([draft, own]), Enum.sort([draft, own])}

        assert %{"status" => "rejected", "reason" => %{"code" => "would_queue"}} =
                 send_text(backend, c.scope, "IMAGE-MARK", %{"queue" => false})

        assert staged(c, backend) == {[draft], [draft]}
        assert queued(c) == []

        refute Enum.any?(
                 Conversations.list_messages(c.conversation.id),
                 &(&1.content == "IMAGE-MARK")
               )

        assert Enum.map(Conversations.list_runs(c.conversation.id), & &1.kind) |> Enum.sort() == [
                 "chat",
                 "compact"
               ]

        assert RunProcesses.alive?(compact_id)

        # The screen's send (no `queue` key) with its draft image still starts
        # its turn at once, beside the compaction, as before.
        assert %{"status" => "accepted", "disposition" => "started"} =
                 send_text(backend, c.scope, "SCREEN-MARK")

        assert staged(c, backend) == {[], []}
      after
        send(compactor, :release)
      end

      settle(c)
    end

    # GCS2: a second `/attach` that fails ends the -p before its prompt; the
    # image the first one staged is unstaged, so no later send carries it.
    test "a failed /attach unstages the images it staged before", c do
      c = provider!(c, [])
      backend = Fixture.start_backend(c.world, c.conversation)
      _first = attach!(backend, c.scope, png!(c, "one.png"), %{"queue" => false})

      assert %{"status" => "rejected"} =
               send_text(backend, c.scope, "/attach missing.png", %{"queue" => false})

      assert staged(c, backend) == {[], []}

      assert %{"status" => "accepted", "disposition" => "started"} =
               send_text(backend, c.scope, "LATER-MARK", %{"queue" => false})

      assert Fixture.eventually(fn -> all_done?(c) end)

      [message] =
        Enum.filter(Conversations.list_messages(c.conversation.id), &(&1.content == "LATER-MARK"))

      assert message.attachments in [nil, []]
      settle(c)
    end

    # A swarm takes no image. The -p's own is refused with its prompt; one
    # the screen left staged is not the -p's to send or to drop.
    test "a swarm is refused with its own image, and starts beside the screen's draft", c do
      c = provider!(c, [])
      backend = Fixture.start_backend(c.world, c.conversation)
      draft = attach!(backend, c.scope, png!(c, "draft.png"), %{})
      _own = attach!(backend, c.scope, png!(c, "own.png"), %{"queue" => false})

      assert %{"status" => "rejected", "reason" => %{"code" => "text_only"}} =
               send_text(backend, c.scope, "/swarm SWARM-MARK", %{"queue" => false})

      assert staged(c, backend) == {[draft], [draft]}
      assert Conversations.list_runs(c.conversation.id) == []

      # The screen itself is told: the draft is its own.
      assert %{"status" => "rejected", "reason" => %{"code" => "text_only"}} =
               send_text(backend, c.scope, "/swarm SWARM-MARK")

      assert %{"status" => "accepted", "disposition" => "started"} =
               send_text(backend, c.scope, "/swarm SWARM-MARK", %{"queue" => false})

      assert staged(c, backend) == {[draft], [draft]}
      settle(c)
    end

    # What the screen left staged is not the -p's to send or to drop, whatever
    # its prompt starts: a goal, a turn or a message said to the running turn.
    test "its prompt takes its own image only, never the screen's draft or report", c do
      c = provider!(c, [:turn])
      backend = Fixture.start_backend(c.world, c.conversation)
      draft = attach!(backend, c.scope, png!(c, "draft.png"), %{})
      report = report!(c)

      assert %{"status" => "accepted"} =
               send_text(backend, c.scope, "/deep_research #{report}")

      for text <- ["/goal GOAL-MARK", "MESSAGE-MARK"] do
        own = attach!(backend, c.scope, png!(c, "own.png"), %{"queue" => false})

        assert %{"status" => "accepted", "disposition" => "started"} =
                 send_text(backend, c.scope, text, %{"queue" => false})

        assert sent_with(c, text) == {[own], []}
        assert staged(c, backend) == {[draft], [draft]}
        assert :sys.get_state(backend).research_ids == [report]
        assert Fixture.eventually(fn -> all_done?(c) end)
        settle(c)
      end

      assert %{"disposition" => "started"} = send_text(backend, c.scope, "HOLD-MARK")
      assert_receive {:held, :turn, turn}, 30_000
      # The screen's own turn took its draft; it stages another.
      later = attach!(backend, c.scope, png!(c, "later.png"), %{})

      assert %{"status" => "accepted", "disposition" => "steered"} =
               send_text(backend, c.scope, "STEER-MARK", %{"queue" => false})

      assert sent_with(c, "STEER-MARK") == {[], []}
      assert staged(c, backend) == {[later], [later]}
      send(turn, :release)
      settle(c)

      # A new backend reads the draft back; it is still the screen's.
      :ok = GenServer.stop(backend)
      fresh = Fixture.start_backend(c.world, c.conversation)

      for text <- ["/goal FRESH-GOAL", "FRESH-MESSAGE"] do
        assert %{"status" => "accepted", "disposition" => "started"} =
                 send_text(fresh, c.scope, text, %{"queue" => false})

        assert sent_with(c, text) == {[], []}
        assert staged(c, fresh) == {[later], [later]}
        assert Fixture.eventually(fn -> all_done?(c) end)
        settle(c)
      end

      assert %{"disposition" => "started"} = send_text(fresh, c.scope, "SCREEN-MARK")
      assert sent_with(c, "SCREEN-MARK") == {[later], []}
      settle(c)
    end

    # GCS2 (round 2): a -p whose prompt never reaches the backend (the client
    # refused it, say for a chat provider that cannot answer, or the -p was
    # killed after its `/attach`) sends nothing more. Its own images go when
    # its client leaves (the connection that watched ends, after unwatching
    # like `Connection.terminate/2` does), never on the unwatch alone, and
    # when the backend stops; the screen's draft image stays every time.
    test "its own images go when its client leaves, or when the backend stops", c do
      c = provider!(c, [])
      backend = Fixture.start_backend(c.world, c.conversation)
      draft = attach!(backend, c.scope, png!(c, "draft.png"), %{})
      test = self()

      client =
        start_supervised!(
          {Task,
           fn ->
             request = %SwarmCode.Protocol.ServiceRequest{
               operation: :watch,
               timeout_ms: 5_000,
               params: %{
                 "watch_ref" => "ws",
                 "slot" => "workspace",
                 "page_size" => 50,
                 "byte_limit" => 262_144
               }
             }

             {:watch, 0, _, _, _} =
               GenServer.call(backend, {:service_watch, self(), "watch-ws", c.scope, request})

             send(test, :watching)
             receive(do: (:unwatch -> :ok))
             # As a closing connection does: its watches first, then it ends.
             send(backend, {:service_unwatch, self(), "ws"})
             # The unwatch is handled before this call (one sender, in order).
             send(test, {:unwatched, :sys.get_state(backend).watches})
             receive(do: (:leave -> :ok))
           end},
          id: :one_shot_client,
          restart: :temporary
        )

      assert_receive :watching, 5_000
      own = attach!(backend, c.scope, png!(c, "own.png"), %{"queue" => false})
      assert staged(c, backend) == {Enum.sort([draft, own]), Enum.sort([draft, own])}

      # An unwatch alone (an overflow, a resync) is not a leave.
      send(client, :unwatch)
      assert_receive {:unwatched, watches}, 5_000
      assert watches == %{}
      assert staged(c, backend) == {Enum.sort([draft, own]), Enum.sort([draft, own])}

      ref = Process.monitor(client)
      send(client, :leave)
      assert_receive {:DOWN, ^ref, :process, _, :normal}, 5_000
      assert Fixture.eventually(fn -> staged(c, backend) == {[draft], [draft]} end)

      # Nobody watches now; a -p's `/attach` whose client never got a watch
      # goes when the backend stops, and a new backend reads back the draft.
      second = attach!(backend, c.scope, png!(c, "second.png"), %{"queue" => false})
      assert staged(c, backend) == {Enum.sort([draft, second]), Enum.sort([draft, second])}
      :ok = GenServer.stop(backend)

      assert CommandLedger.staged_attachments(c.world.project.id, c.conversation.id) == [draft]
      fresh = Fixture.start_backend(c.world, c.conversation)
      assert :sys.get_state(fresh).attachment_ids == [draft]
    end

    # Gate C-3: a -p's `/ attach` (a blank after the slash, `/attach` to the
    # parser) is its own image too: it used to stay staged when the -p's
    # next send was refused, and through the backend's stop, so the next
    # backend read it back for an unrelated message.
    test "an image its / attach staged goes like one of /attach", c do
      c = provider!(c, [])
      backend = Fixture.start_backend(c.world, c.conversation)
      draft = attach!(backend, c.scope, png!(c, "draft.png"), %{})

      assert %{
               "status" => "accepted",
               "result" => %{"kind" => "attachment"},
               "identifiers" => [own]
             } =
               send_text(backend, c.scope, "/ attach " <> png!(c, "own.png"), %{"queue" => false})

      assert staged(c, backend) == {Enum.sort([draft, own]), Enum.sort([draft, own])}

      assert %{"status" => "rejected"} =
               send_text(backend, c.scope, "/attach missing.png", %{"queue" => false})

      assert staged(c, backend) == {[draft], [draft]}

      text = "  /\tATTACH " <> png!(c, "second.png") <> " "

      assert %{
               "status" => "accepted",
               "result" => %{"kind" => "attachment"},
               "identifiers" => [second]
             } =
               send_text(backend, c.scope, text, %{"queue" => false})

      assert staged(c, backend) == {Enum.sort([draft, second]), Enum.sort([draft, second])}
      :ok = GenServer.stop(backend)

      assert CommandLedger.staged_attachments(c.world.project.id, c.conversation.id) == [draft]
      fresh = Fixture.start_backend(c.world, c.conversation)
      assert :sys.get_state(fresh).attachment_ids == [draft]
    end

    # Gate C-1: a -p whose prompt switches the session to another conversation
    # (`/new`; `/clear` and `/resume <id>` answer the same way). Its own image
    # was staged in the conversation it leaves, and it goes from there; the
    # screen's draft stays, the other conversation gets nothing, and the next
    # message of the first conversation carries the draft only.
    test "its own images go from the conversation it leaves when its prompt switches", c do
      c = provider!(c, [])
      backend = Fixture.start_backend(c.world, c.conversation)
      draft = attach!(backend, c.scope, png!(c, "draft.png"), %{})
      own = attach!(backend, c.scope, png!(c, "own.png"), %{"queue" => false})
      assert staged(c, backend) == {Enum.sort([draft, own]), Enum.sort([draft, own])}

      assert %{"status" => "accepted", "identifiers" => [other]} =
               send_text(backend, c.scope, "/new", %{"queue" => false})

      assert other != c.conversation.id
      assert :sys.get_state(backend).opts[:conversation_id] == other
      assert :sys.get_state(backend).attachment_ids == []
      assert CommandLedger.staged_attachments(c.world.project.id, c.conversation.id) == [draft]
      assert CommandLedger.staged_attachments(c.world.project.id, other) == []

      # Nothing of it is left to unstage when the backend stops.
      :ok = GenServer.stop(backend)
      assert CommandLedger.staged_attachments(c.world.project.id, c.conversation.id) == [draft]

      fresh = Fixture.start_backend(c.world, c.conversation)
      assert :sys.get_state(fresh).attachment_ids == [draft]

      assert %{"status" => "accepted", "disposition" => "started"} =
               send_text(fresh, c.scope, "AFTER-MARK")

      assert Fixture.eventually(fn -> all_done?(c) end)

      [message] =
        Enum.filter(Conversations.list_messages(c.conversation.id), &(&1.content == "AFTER-MARK"))

      assert Enum.map(message.attachments, & &1["id"]) == [draft]
      assert CommandLedger.staged_attachments(c.world.project.id, c.conversation.id) == []
      settle(c)
    end
  end

  describe "gate C: GCS7, a chat turn that ends before the steer" do
    # The chat runs are read once; a turn that ends after that read answers
    # the steer `{:error, :not_running}`. Here a registered stand-in for a
    # chat run leaves the registry and ends when the steer reaches it: the
    # send gets an ordinary answer and the backend lives on.
    test "the send gets an ordinary answer, and the backend answers the next request", c do
      c = provider!(c, [])
      backend = Fixture.start_backend(c.world, c.conversation)
      run_id = Ecto.UUID.generate()
      test = self()

      stand_in =
        start_supervised!(
          {Task,
           fn ->
             {:ok, _} =
               Registry.register(
                 SwarmCode.Domain.Registry,
                 {:run, run_id},
                 {c.conversation.id, "chat"}
               )

             send(test, :registered)

             receive do
               {:"$gen_call", _from, _steer} ->
                 Registry.unregister(SwarmCode.Domain.Registry, {:run, run_id})
             end
           end},
          restart: :temporary
        )

      ref = Process.monitor(stand_in)
      assert_receive :registered

      assert %{"status" => "accepted", "disposition" => "started", "identifiers" => [started]} =
               send_text(backend, c.scope, "STEER-MARK")

      assert_receive {:DOWN, ^ref, :process, _, _}
      assert started != run_id
      assert %{"runs" => _} = Fixture.workspace(backend, c.scope)
      settle(c)
    end
  end

  describe "gate C: resuming under the session's own --approval" do
    defp stopped_chat!(c) do
      {:ok, run} =
        Conversations.insert_run_row(%{
          conversation_id: c.conversation.id,
          kind: "chat",
          status: "stopped",
          prompt: "stopped turn",
          started_at: DateTime.utc_now()
        })

      run
    end

    test "/resume-run is refused before it resumes anything, and without --approval it resumes",
         c do
      {:ok, project} = Projects.update(c.world.project, %{approval_mode: "full_access"})
      c = provider!(%{c | world: %{c.world | project: project}}, [])
      run = stopped_chat!(c)
      backend = Fixture.start_backend(c.world, c.conversation, approval_mode: "read_only")

      assert %{
               "status" => "rejected",
               "identifiers" => [],
               "reason" => %{"code" => "approval_mismatch", "text" => words}
             } = send_text(backend, c.scope, "/resume-run", %{"queue" => false})

      assert words =~ "/resume-run resumes the run under the project's approval mode"
      assert Enum.map(Conversations.list_runs(c.conversation.id), & &1.id) == [run.id]
      assert :sys.get_state(backend).started_runs == []

      # The screen (no --approval) resumes it, under the project's mode.
      screen = Fixture.start_backend(c.world, c.conversation)

      assert %{"status" => "accepted", "disposition" => "started"} =
               send_text(screen, c.scope, "/resume-run")

      assert Fixture.eventually(fn ->
               Enum.any?(
                 Conversations.list_runs(c.conversation.id),
                 &(&1.resumed_from_run_id == run.id)
               )
             end)

      settle(c)
    end

    # Round 3: a `/resume-run` another session left queued (the desktop's
    # Option-Enter, then a quit) is drained at this backend's start. It still
    # resumes, under the project's mode, but it is not this backend's own
    # turn: a message of this --approval session is refused there instead of
    # steered into a full-access turn (it was steered at 239787e0).
    test "a queued /resume-run it drains is not its own turn", c do
      {:ok, project} = Projects.update(c.world.project, %{approval_mode: "full_access"})
      c = provider!(%{c | world: %{c.world | project: project}}, [:resume])
      run = stopped_chat!(c)
      {:ok, _} = Conversations.append_queued(c.conversation.id, "/resume-run")

      backend = Fixture.start_backend(c.world, c.conversation, approval_mode: "read_only")
      assert_receive {:held, :resume, handler}, 30_000

      try do
        assert [resumed] =
                 Enum.filter(
                   Conversations.list_runs(c.conversation.id),
                   &(&1.resumed_from_run_id == run.id)
                 )

        assert RunProcesses.alive?(resumed.id)
        assert queued(c) == []

        assert %{
                 "status" => "rejected",
                 "identifiers" => [],
                 "reason" => %{"code" => "approval_mismatch", "text" => words}
               } = send_text(backend, c.scope, "AFTER-RESUME", %{"queue" => false})

        assert words =~ "--approval does not apply to it"

        refute Enum.any?(
                 Conversations.list_messages(c.conversation.id),
                 &(&1.content == "AFTER-RESUME")
               )

        assert queued(c) == []
        assert :sys.get_state(backend).started_runs == []
      after
        send(handler, :release)
      end

      settle(c)
    end

    # A workflow resumes under the mode it was launched with, and one launched
    # without --approval under the project's mode now: it goes on only when
    # that is this session's mode (round 2: the second case used to be
    # refused, against README's "--approval names the mode the workflow
    # resumes under").
    test "/workflow resume goes on only for a workflow that resumes under this --approval", c do
      backend = Fixture.start_backend(c.world, c.conversation, approval_mode: "read_only")

      for {project_mode, stored, code} <- [
            {"auto", nil, "approval_mismatch"},
            {"read_only", nil, nil},
            {"read_only", "auto", "approval_mismatch"},
            {"auto", "read_only", nil}
          ] do
        {:ok, _} =
          Projects.update(Projects.get(c.world.project.id), %{approval_mode: project_mode})

        {:ok, run} =
          Conversations.insert_run_row(%{
            conversation_id: c.conversation.id,
            kind: "workflow",
            status: "done",
            prompt: "/flow",
            started_at: DateTime.utc_now()
          })

        wf =
          Repo.insert!(%SwarmCode.Domain.Workflows.Run{
            run_id: run.id,
            conversation_id: c.conversation.id,
            display_name: "flow-" <> String.slice(run.id, 0, 8),
            source: "meta = %{name: \"flow\"}",
            budget: 10,
            max_live: 2,
            approval_override: stored
          })

        assert %{"status" => "rejected", "reason" => %{"code" => answer}} =
                 send_text(backend, c.scope, "/workflow resume " <> wf.run_id, %{"queue" => false})

        # A workflow launched with this mode passes the check and gets the
        # command's own answer (this one finished, so it is not paused).
        if code, do: assert(answer == code), else: refute(answer == "approval_mismatch")
        assert Conversations.get_run(run.id).status == "done"
      end
    end
  end
end
