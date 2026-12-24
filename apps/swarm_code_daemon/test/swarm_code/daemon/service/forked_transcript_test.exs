defmodule SwarmCode.Daemon.Service.ForkedTranscriptTest do
  @moduledoc """
  A fork copies the messages of its conversation without their runs: the transcript shows
  them as the turns they were, and once each when the fork goes on.
  """
  use ExUnit.Case, async: false
  import SwarmCode.Test.C020Backend

  alias SwarmCode.Domain.{Conversations, Repo}
  alias SwarmCode.Domain.Conversations.{Message, Node, Run}
  alias SwarmCode.Protocol.ServiceRequest

  @long String.duplicate("a long answer ", 1_000)

  setup do
    world = setup_world("Forked")
    {:ok, source} = Conversations.create(world.project.id)

    for {question, answer} <- [{"first question", "first answer"}, {"second question", @long}] do
      run = run!(source)
      say!(source, "user", question, run)
      say!(source, "assistant", answer, run)
    end

    {:ok, fork} = Conversations.fork(source, 1_000)
    %{world: world, source: source, fork: fork}
  end

  defp run!(conversation) do
    now = DateTime.utc_now()

    Repo.insert!(%Run{
      conversation_id: conversation.id,
      kind: "chat",
      status: "done",
      started_at: now,
      finished_at: now
    })
  end

  defp say!(conversation, role, text, run \\ nil, position \\ nil) do
    position = position || length(Conversations.list_messages(conversation.id)) + 1

    Repo.insert!(%Message{
      conversation_id: conversation.id,
      role: role,
      content: text,
      run_id: run && run.id,
      position: position
    })
  end

  defp items(backend, conversation),
    do: workspace(backend, scope(conversation))["transcript"]["items"]

  defp said(items), do: Enum.map(items, &{&1["role"], String.slice(&1["text"], 0, 15)})

  @copied [
    {"user", "first question"},
    {"assistant", "first answer"},
    {"user", "second question"},
    {"assistant", "a long answer a"}
  ]

  test "a fork opens with the turns it copied, and a long one opens whole", c do
    backend = start_backend(c.world, c.fork)
    items = items(backend, c.fork)

    assert said(items) == @copied
    assert Enum.all?(items, &(&1["kind"] == "text" and &1["state"] == "done"))

    # A prompt and its answer are one turn, the two turns are not.
    assert [one, one, two, two] = Enum.map(items, & &1["run_id"])
    refute one == two
    assert workspace(backend, scope(c.fork))["runs"] == []

    long = List.last(items)
    bytes = byte_size(@long)
    assert %{"id" => ref, "total_bytes" => ^bytes} = long["detail_ref"]

    assert {:ok, %{"value" => %{"state" => state, "text" => text}}} =
             command(backend, "detail", scope(c.fork), :detail, %{
               "detail_ref" => ref,
               "offset" => 0,
               "bytes" => 65_536
             })

    refute state == "error"
    assert text == @long
  end

  test "the fork goes on: what it copied stays above its own turns, each once", c do
    run = run!(c.fork)
    say!(c.fork, "user", "third question", run)
    say!(c.fork, "assistant", "third answer", run)
    # A message that waits for its run is not something the fork copied.
    say!(c.fork, "user", "still waiting")

    backend = start_backend(c.world, c.fork)
    items = items(backend, c.fork)

    assert said(items) ==
             @copied ++ [{"user", "third question"}, {"assistant", "third answer"}]

    assert Enum.uniq_by(items, & &1["id"]) == items

    # The source shows what it did before, and a fork of the fork has all of it.
    assert said(items(start_backend(c.world, c.source), c.source)) == @copied
    {:ok, again} = Conversations.fork(c.fork, 1_000)
    assert length(items(start_backend(c.world, again), again)) == 7
  end

  test "what followed an answer without a prompt of its own is a turn of its own", c do
    {:ok, source} = Conversations.create(c.world.project.id)

    # An answer that started a swarm, the swarm's report, a turn the engine started.
    for {role, text} <- [
          {"user", "question"},
          {"assistant", "I started a swarm"},
          {"swarm", "the report"},
          {"assistant", "what it means"},
          {"user", "thanks"}
        ],
        do: say!(source, role, text, run!(source))

    {:ok, fork} = Conversations.fork(source, 1_000)
    items = items(start_backend(c.world, fork), fork)

    assert [question, answer, report, next, thanks] = items
    assert question["run_id"] == question["id"] and answer["run_id"] == question["id"]
    for item <- [report, next, thanks], do: assert(item["run_id"] == item["id"])
  end

  defp watch(backend, conversation, ref) do
    watch = %ServiceRequest{
      operation: :watch,
      timeout_ms: 1_000,
      params: %{
        "watch_ref" => ref,
        "slot" => "workspace",
        "page_size" => 200,
        "byte_limit" => 1_048_576
      }
    }

    {:watch, 0, _, _, body} =
      GenServer.call(backend, {:service_watch, self(), "watch", scope(conversation), watch})

    send(backend, {:service_ready, self(), ref})
    body["transcript"]
  end

  defp rewind(backend, conversation, message) do
    {:ok, %{"value" => %{"status" => "accepted"}}} =
      command(backend, "rewind", scope(conversation), :rewind_apply, %{
        "message_id" => message,
        "scope" => "conversation"
      })
  end

  test "rewinding to a copied prompt starts the conversation's watch again", c do
    # The terminal can have paged in more of the copied messages than the newest page
    # has, and none at all are on that page under a turn that is longer than it.
    for steps <- [0, 230] do
      {:ok, fork} = Conversations.fork(c.source, 1_000)
      run = run!(fork)
      own = say!(fork, "user", "third question", run)

      for n <- 1..steps//1 do
        step = %Node{run_id: run.id, kind: "op", op_type: "read_file", name: "read_file"}
        Repo.insert!(%{step | title: "step", status: "done", result: "ok", position: n})
      end

      backend = start_backend(c.world, fork)
      [_, _, prompt, _] = Enum.take(Conversations.list_messages(fork.id), 4)
      watch(backend, fork, "first")

      # A turn of its own folds with its run: the older rows on screen stay.
      rewind(backend, fork, own.id)
      refute_received {:service_resync, _, _}

      rewind(backend, fork, prompt.id)
      assert_received {:service_resync, ^backend, "first"}

      left = for item <- watch(backend, fork, "again")["items"], item["tool"] == nil, do: item
      copied = Enum.reject(left, &(&1["id"] == own.id))
      assert said(copied) == if(steps == 0, do: Enum.take(@copied, 2), else: [])
    end
  end

  test "the transcript pages through copied messages", c do
    backend = start_backend(c.world, c.fork)

    page = fn cursor ->
      {:ok, %{"value" => value}} =
        command(backend, "page", scope(c.fork), :query, %{
          "slot" => "transcript",
          "cursor" => cursor,
          "direction" => "before",
          "page_size" => 2,
          "byte_limit" => 262_144
        })

      value
    end

    newest = page.(nil)
    assert said(newest["items"]) == Enum.take(@copied, -2)
    assert said(page.(newest["before_cursor"])["items"]) == Enum.take(@copied, 2)
  end
end
