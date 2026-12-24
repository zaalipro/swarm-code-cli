defmodule SwarmCode.Daemon.Service.LongTurnPageTest do
  @moduledoc """
  A turn's question and answer are its first two rows, so a turn with more rows than one
  page holds lost both from the newest page. That page now carries the question and the
  answer of every run it shows, in place of as many of its oldest steps and added messages,
  and paging back finds those.
  """
  use ExUnit.Case, async: false
  import SwarmCode.Test.C020Backend

  alias SwarmCode.Daemon.Service.PersistedProjection
  alias SwarmCode.Domain.{Conversations, Repo}
  alias SwarmCode.Domain.Conversations.{Message, Node, Run}
  alias SwarmCode.Protocol.Scope

  @start ~U[2026-01-01 00:00:00.000000Z]

  setup_all do: setup_world("long-turn")

  setup c do
    {:ok, conversation} = Conversations.create(c.project.id)
    %{conversation: conversation}
  end

  defp at(second), do: DateTime.add(@start, second, :second)

  defp run!(conversation, second, extra \\ []) do
    row = %Run{
      conversation_id: conversation.id,
      kind: "chat",
      status: "done",
      started_at: at(second),
      finished_at: at(second),
      inserted_at: at(second),
      updated_at: at(second)
    }

    row |> struct!(extra) |> Repo.insert!()
  end

  defp say!(run, second, role, text, extra \\ []) do
    row = %Message{
      conversation_id: run.conversation_id,
      run_id: run.id,
      role: role,
      content: text,
      position: second,
      inserted_at: at(second),
      updated_at: at(second)
    }

    row |> struct!(extra) |> Repo.insert!()
  end

  defp read!(run, second) do
    Repo.insert!(%Node{
      run_id: run.id,
      kind: "op",
      op_type: "read_file",
      name: "read_file",
      title: "read #{second}",
      status: "done",
      result: "ok",
      position: second,
      inserted_at: at(second),
      updated_at: at(second)
    })
  end

  # A question, an answer and `count` steps, from `second` on.
  defp turn!(conversation, second, count) do
    run = run!(conversation, second)
    question = say!(run, second + 1, "user", "the question at #{second}")
    answer = say!(run, second + 2, "assistant", "the answer at #{second}")
    steps = for i <- 1..count, do: read!(run, second + 2 + i)
    %{run: run, question: question, answer: answer, steps: steps}
  end

  defp page(backend, scope, slot, cursor \\ nil, size \\ 200, bytes \\ 1_048_576) do
    {:ok, %{"value" => value}} =
      command(backend, "page", scope, :query, %{
        "slot" => slot,
        "cursor" => cursor,
        "direction" => "before",
        "page_size" => size,
        "byte_limit" => bytes
      })

    assert byte_size(Jason.encode!(value)) <= bytes
    if slot == "transcript", do: value, else: value["transcript"]
  end

  defp ids(rows),
    do:
      Enum.map(rows, fn
        %{"id" => id} -> id
        %{id: id} -> id
      end)

  test "the newest page of a long turn has its question and its answer", c do
    turn = turn!(c.conversation, 0, 230)
    backend = start_backend(c, c.conversation)
    run_scope = %Scope{kind: :run, id: turn.run.id, generation: 3}

    for {scope, slot} <- [
          {scope(c.conversation), "workspace"},
          {scope(c.conversation), "transcript"},
          {run_scope, "inspector"}
        ] do
      items = page(backend, scope, slot)["items"]

      assert [question, answer | steps] = items
      assert {question["role"], question["text"]} == {"user", "the question at 0"}
      assert {answer["role"], answer["text"]} == {"assistant", "the answer at 0"}
      # In place of the two oldest steps of the page, which ends where it did.
      assert length(items) == 200
      assert ids(steps) == ids(Enum.take(turn.steps, -198))
    end
  end

  test "paging back from it finds every step", c do
    turn = turn!(c.conversation, 0, 430)
    backend = start_backend(c, c.conversation)
    scope = scope(c.conversation)

    newest = page(backend, scope, "transcript")
    middle = page(backend, scope, "transcript", newest["before_cursor"])
    oldest = page(backend, scope, "transcript", middle["before_cursor"])

    assert newest["after_cursor"] == nil and oldest["before_cursor"] == nil

    # A page read with a cursor is the plain run of rows it always was.
    assert ids(middle["items"]) == turn.steps |> Enum.slice(32, 200) |> ids()

    found = Enum.flat_map([oldest, middle, newest], &ids(&1["items"]))
    all = ids([turn.question, turn.answer | turn.steps])
    assert Enum.uniq(found) |> Enum.sort() == Enum.sort(all)
  end

  test "every run the page shows has its messages", c do
    # Two turns that ran side by side, and one that ended long before.
    old = turn!(c.conversation, 0, 5)
    first = turn!(c.conversation, 100, 1)
    second = turn!(c.conversation, 110, 1)
    for i <- 1..150, run <- [first.run, second.run], do: read!(run, 200 + i)

    {:ok, rows, before_cursor, nil} =
      PersistedProjection.records(c.conversation.id, nil, nil, "before", 200)

    assert length(rows) == 200
    shown = MapSet.new(rows, & &1.id)

    for turn <- [first, second],
        message <- [turn.question, turn.answer],
        do: assert(message.id in shown)

    refute old.answer.id in shown
    assert ids(rows) == rows |> Enum.sort_by(& &1.inserted_at, DateTime) |> ids()

    {:ok, older, _, _} =
      PersistedProjection.records(c.conversation.id, nil, before_cursor, "before", 200)

    # 3 turns' messages, 5 + 1 + 1 first steps, 300 side by side.
    assert (rows ++ older) |> Enum.uniq_by(& &1.id) |> length() == 6 + 7 + 300
  end

  # Messages a running turn took in, one a second from `second` on.
  defp added!(run, second, count) do
    for i <- 1..count,
        do: say!(run, second + i, "user", "more", reply_to_run_id: run.id)
  end

  test "messages added to a turn do not stand in for its question", c do
    run = run!(c.conversation, 0)
    question = say!(run, 1, "user", "the question")
    answer = say!(run, 2, "assistant", "the answer")
    added = added!(run, 2, 130)
    steps = for i <- 1..220, do: read!(run, 200 + i)

    {:ok, rows, _, _} = PersistedProjection.records(c.conversation.id, nil, nil, "before", 200)
    # The added ones are found by paging back, with the steps they came between.
    assert ids(rows) == ids([question, answer | Enum.take(steps, -198)])
    refute Enum.any?(added, &(&1.id in ids(rows)))
  end

  test "a page of messages added to a turn has its question and its answer", c do
    for steps <- [1, 0] do
      {:ok, conversation} = Conversations.create(c.project.id)
      run = run!(conversation, 0)
      question = say!(run, 1, "user", "the question")
      answer = say!(run, 2, "assistant", "the answer")
      before = for i <- 1..steps//1, do: read!(run, 2 + i)
      added = added!(run, 10, 199 + (1 - steps) * 20)
      backend = start_backend(c, conversation)
      run_scope = %Scope{kind: :run, id: run.id, generation: 3}

      for {scope, slot} <- [{scope(conversation), "workspace"}, {run_scope, "inspector"}] do
        items = page(backend, scope, slot)["items"]
        assert ids(items) == ids([question, answer | Enum.take(added, -198)])
      end

      newest = page(backend, scope(conversation), "transcript")
      older = page(backend, scope(conversation), "transcript", newest["before_cursor"])
      found = Enum.uniq(ids(older["items"]) ++ ids(newest["items"]))
      assert Enum.sort(found) == Enum.sort(ids([question, answer] ++ before ++ added))
    end
  end

  test "the last steps of the page make room when messages follow them", c do
    first = turn!(c.conversation, 0, 2)
    for i <- 1..99, do: message_pair!(c.conversation, 10 * i)

    {:ok, rows, _, _} = PersistedProjection.records(c.conversation.id, nil, nil, "before", 200)
    assert length(rows) == 200
    assert Enum.take(ids(rows), 2) == ids([first.question, first.answer])
    refute Enum.any?(first.steps, &(&1.id in ids(rows)))
  end

  defp message_pair!(conversation, second) do
    run = run!(conversation, second)
    say!(run, second + 1, "user", "short question")
    say!(run, second + 2, "assistant", "short answer")
  end

  # Text that is six times as long in JSON.
  @escaped String.duplicate("\e", 9_000)

  test "long messages brought to the page are shown by their start, never refused", c do
    turns =
      for i <- 1..50 do
        run = run!(c.conversation, i)
        say!(run, 100 + i, "user", @escaped)
        %{run: run, answer: say!(run, 200 + i, "assistant", @escaped, reasoning: @escaped)}
      end

    for i <- 0..199, do: read!(Enum.at(turns, rem(i, 50)).run, 400 + i)
    backend = start_backend(c, c.conversation)

    for slot <- ["workspace", "transcript"] do
      items = page(backend, scope(c.conversation), slot)["items"]
      assert length(items) == 200

      for %{answer: answer} <- turns do
        item = Enum.find(items, &(&1["id"] == answer.id))
        assert item["text"] != "" and String.starts_with?(@escaped, item["text"])
        assert %{"id" => _, "total_bytes" => 9_000} = item["detail_ref"]
      end
    end
  end

  test "a small page that held its steps holds the question and the answer too", c do
    run = run!(c.conversation, 0)
    say!(run, 1, "user", String.duplicate("a long question ", 200))
    say!(run, 2, "assistant", String.duplicate("a long answer ", 200))
    for i <- 1..20, do: read!(run, 2 + i)
    backend = start_backend(c, c.conversation)

    older = page(backend, scope(c.conversation), "transcript", nil, 4)["before_cursor"]
    plain = page(backend, scope(c.conversation), "transcript", older, 4)
    bytes = byte_size(Jason.encode!(plain)) + 512

    items = page(backend, scope(c.conversation), "transcript", nil, 4, bytes)["items"]
    assert ["user", "assistant", "tool", "tool"] = Enum.map(items, & &1["role"])
  end

  test "a message that was rewound away is not brought back", c do
    turn = turn!(c.conversation, 0, 1)
    gone = say!(turn.run, 5, "user", "taken back", superseded_at: at(6))
    for i <- 1..230, do: read!(turn.run, 10 + i)

    {:ok, rows, _, _} = PersistedProjection.records(c.conversation.id, nil, nil, "before", 200)
    assert turn.answer.id in ids(rows)
    refute gone.id in ids(rows)
  end

  test "a conversation that fits one page is what it was", c do
    turn = turn!(c.conversation, 0, 20)

    assert {:ok, rows, nil, nil} =
             PersistedProjection.records(c.conversation.id, nil, nil, "before", 200)

    assert ids(rows) == ids([turn.question, turn.answer | turn.steps])
  end
end
