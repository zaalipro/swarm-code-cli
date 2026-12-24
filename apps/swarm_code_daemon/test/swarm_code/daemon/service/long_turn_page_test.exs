defmodule SwarmCode.Daemon.Service.LongTurnPageTest do
  @moduledoc """
  A turn's question and answer are its first two rows, so a turn with more rows than one
  page holds lost both from the newest page. That page is the question and the answer of
  every run it shows, when they are older, and then the newest rows without a gap, as many
  as leave room for those messages. Paging back starts at the first of these rows and finds
  everything before it.
  """
  use ExUnit.Case, async: false
  import SwarmCode.Test.C020Backend

  alias SwarmCode.Daemon.Service.PersistedProjection
  alias SwarmCode.Domain.{Conversations, Repo}
  alias SwarmCode.Domain.Conversations.{Message, Node, Run}
  alias SwarmCode.Protocol
  alias SwarmCode.Protocol.{Scope, ServiceRequest}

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

  defp read!(run, second, result \\ "ok") do
    Repo.insert!(%Node{
      run_id: run.id,
      kind: "op",
      op_type: "read_file",
      name: "read_file",
      title: "read #{second}",
      status: "done",
      result: result,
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
      # The page ends where it did, and its steps start two later.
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

  # The body of the watch a terminal opens on `scope`, as its `watch_ready` has it.
  defp watch(backend, scope, slot, ref) do
    params = %{
      "watch_ref" => ref,
      "slot" => slot,
      "page_size" => 200,
      "byte_limit" => 1_048_576
    }

    request = %ServiceRequest{operation: :watch, timeout_ms: 5_000, params: params}

    assert {:watch, sequence, revision, kind, body} =
             GenServer.call(backend, {:service_watch, self(), "watch", scope, request})

    send(backend, {:service_unwatch, self(), ref})
    {sequence, revision, kind, body}
  end

  test "the watch of a conversation says where its older rows start", c do
    turn = turn!(c.conversation, 0, 430)
    backend = start_backend(c, c.conversation)
    scope = scope(c.conversation)

    for {scope, slot} <- [
          {scope, "workspace"},
          {%Scope{kind: :run, id: turn.run.id, generation: 3}, "inspector"}
        ] do
      {_, _, _, %{"transcript" => newest}} = watch(backend, scope, slot, "ref-" <> slot)
      assert newest["before_cursor"] == Enum.at(turn.steps, -198).id
      assert newest["after_cursor"] == nil

      older = page(backend, scope(c.conversation), "transcript", newest["before_cursor"])
      assert ids(older["items"]) == turn.steps |> Enum.slice(32, 200) |> ids()
    end

    # A conversation that has no more rows says so.
    {:ok, short} = Conversations.create(c.project.id)
    turn!(short, 0, 3)
    backend = start_backend(c, short)
    {_, _, _, %{"transcript" => whole}} = watch(backend, scope(short), "workspace", "short")
    assert {length(whole["items"]), whole["before_cursor"]} == {5, nil}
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

  defp message_pair!(conversation, second) do
    run = run!(conversation, second)
    question = say!(run, second + 1, "user", "short question")
    [question, say!(run, second + 2, "assistant", "short answer")]
  end

  # The newest page and the ones before it, newest first, `size` rows each.
  defp pages(conversation, size, scope \\ nil) do
    read = &PersistedProjection.records(conversation.id, scope, &1, "before", size)

    Stream.unfold(:newest, fn
      nil ->
        nil

      cursor ->
        {:ok, rows, before, _} = read.(if(cursor != :newest, do: cursor))
        {{ids(rows), before}, before}
    end)
    |> Enum.to_list()
  end

  test "a turn whose question does not fit leaves the page whole", c do
    first = turn!(c.conversation, 0, 2)
    pairs = for i <- 1..99, do: message_pair!(c.conversation, 10 * i)

    assert [{newest, before}, {older, nil}] = pages(c.conversation, 200)
    assert newest == pairs |> List.flatten() |> ids()
    assert before == hd(newest)
    assert older == ids([first.question, first.answer | first.steps])
  end

  test "a page of short turns starts at a question, and a step between them stays", c do
    turns =
      for i <- 1..100 do
        [question, answer] = message_pair!(c.conversation, 10 * i)
        run = %{id: question.run_id}
        if i == 99, do: [question, answer, read!(run, 10 * i + 3)], else: [question, answer]
      end

    assert [{newest, before}, {older, nil}] = pages(c.conversation, 200)
    assert newest == turns |> tl() |> List.flatten() |> ids()
    assert before == hd(newest)
    assert older == turns |> hd() |> ids()
  end

  test "of two turns side by side the page shows both messages of each, or none", c do
    long = turn!(c.conversation, 0, 20)
    pair = message_pair!(c.conversation, 100)
    last = for i <- 1..2, do: read!(long.run, 200 + i)

    assert {:ok, rows, before, nil} =
             PersistedProjection.records(c.conversation.id, nil, nil, "before", 4)

    assert ids(rows) == ids([long.question, long.answer | last])
    assert before == hd(last).id

    {:ok, older, _, _} =
      PersistedProjection.records(c.conversation.id, nil, before, "before", 4)

    assert ids(older) == ids(Enum.take(long.steps, -2) ++ pair)
  end

  test "a page does not start at an answer a fork copied without its question", c do
    copied =
      for second <- 1..6 do
        Repo.insert!(%Message{
          conversation_id: c.conversation.id,
          role: if(rem(second, 2) == 1, do: "user", else: "assistant"),
          content: "copied #{second}",
          position: second,
          inserted_at: at(second),
          updated_at: at(second)
        })
      end

    turn = turn!(c.conversation, 100, 1)
    own = [turn.question, turn.answer | turn.steps]
    pages = &pages(c.conversation, &1)

    assert [{newest, before}, {older, nil}] = pages.(6)
    assert newest == ids(Enum.take(copied, -2) ++ own)
    assert before == hd(newest)
    assert older == ids(Enum.take(copied, 4))

    # One that starts at a question is as long as it may be.
    assert [{newest, _}, {_, nil}] = pages.(7)
    assert newest == ids(Enum.take(copied, -4) ++ own)
  end

  test "a page too small for a question, an answer and a row is the newest rows", c do
    turn = turn!(c.conversation, 0, 9)
    [second, last] = Enum.take(turn.steps, -2)
    page = &hd(pages(c.conversation, &1))

    assert page.(1) == {[last.id], last.id}
    assert page.(2) == {[second.id, last.id], second.id}
    assert page.(3) == {ids([turn.question, turn.answer, last]), last.id}
  end

  test "whatever ran beside whatever, a page has whole pairs and paging back finds all", c do
    :rand.seed(:exsss, {1, 2, 3})

    for _ <- 1..12 do
      {:ok, conversation} = Conversations.create(c.project.id)

      {turns, _second} =
        Enum.map_reduce(1..6, 0, fn n, second ->
          turn = turn!(conversation, second, 1)
          for i <- 1..:rand.uniform(9), do: read!(turn.run, second + 100 + :rand.uniform(60) + i)

          if :rand.uniform(2) == 1 do
            extra = [reply_to_run_id: turn.run.id, position: 10_000 * n]
            say!(turn.run, second + 20 + :rand.uniform(100), "user", "more", extra)
          end

          {turn, second + :rand.uniform(30) + 3}
        end)

      {:ok, all, nil, nil} = PersistedProjection.records(conversation.id, nil, nil, "before", 200)
      all = ids(all)
      size = 3 + :rand.uniform(20)
      pages = pages(conversation, size)
      {newest, before} = hd(pages)

      # Its end is the newest rows without a gap; what stands before them is messages.
      messages = Enum.flat_map(turns, &ids([&1.question, &1.answer]))
      from = Enum.find_index(newest, &(&1 == (before || hd(newest))))
      {brought, rows} = Enum.split(newest, from)
      assert rows != [] and rows == Enum.take(all, -length(rows))
      assert brought -- messages == []
      assert length(newest) <= size and Enum.uniq(newest) == newest

      for %{run: run, question: question, answer: answer} <- turns do
        {:ok, own, nil, nil} =
          PersistedProjection.records(
            conversation.id,
            %{kind: :run, id: run.id},
            nil,
            "before",
            200
          )

        if Enum.any?(ids(own), &(&1 in newest)),
          do: assert(question.id in newest and answer.id in newest)
      end

      # Joined, the pages are the conversation: only the brought back are read twice.
      older = pages |> tl() |> Enum.reverse() |> Enum.flat_map(&elem(&1, 0))
      assert older ++ rows == all
    end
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

  # The message `body` travels in, with its longest scope, nonce and reference.
  defp sent(scope, body, type) do
    Protocol.Frame.encode(%Protocol.Message{
      version: 1,
      type: type,
      request_id: if(type == :response, do: Ecto.UUID.generate()),
      nonce: Base.url_encode64(:binary.copy(<<255>>, 32), padding: false),
      scope: scope,
      sequence: if(type == :event, do: 0),
      occurred_at: DateTime.to_iso8601(DateTime.utc_now()),
      body: body
    })
  end

  test "a snapshot is measured as it is sent, with what the message has around it", c do
    run = run!(c.conversation, 0)
    say!(run, 1, "user", String.duplicate("\e", 8_192))
    answer = say!(run, 2, "assistant", "")
    for i <- 1..198, do: read!(run, 2 + i, String.duplicate("\e", 693))
    conversation = scope(c.conversation)

    # The longest reference a terminal may give its watch, each byte of it two in JSON.
    ref = String.duplicate("\"", 256)

    watched = fn slot, scope ->
      {_, revision, kind, body} = watch(start_backend(c, c.conversation), scope, slot, ref)

      {body["transcript"], body,
       sent(
         scope,
         %{
           "op" => "watch_ready",
           "watch_ref" => ref,
           "revision" => revision,
           "body_kind" => kind,
           "value" => body
         },
         :event
       )}
    end

    asked = fn slot, scope ->
      body = page(start_backend(c, c.conversation), scope, slot)
      reply = %{"op" => "result", "response_kind" => "transcript_window", "value" => body}
      {body, body, sent(scope, reply, :response)}
    end

    whole = Protocol.Frame.max_value_bytes()

    for {read, slot, scope} <- [
          {watched, "workspace", conversation},
          {watched, "inspector", %Scope{kind: :run, id: run.id, generation: 3}},
          {asked, "transcript", conversation}
        ],
        bytes <- [1_048_576, whole + 1, whole] do
      # The answer is as long as makes the body `bytes` long with every text at its longest.
      Repo.update!(Ecto.Changeset.change(answer, content: "."))
      {_, body, {:ok, _}} = read.(slot, scope)
      room = bytes - byte_size(Jason.encode!(body)) + 1
      assert room in 1_000..8_192
      Repo.update!(Ecto.Changeset.change(answer, content: String.duplicate(".", room)))

      # Past what a message holds the texts are shorter, and nothing is left out.
      assert {transcript, _body, {:ok, _frame}} = read.(slot, scope)
      assert [_question, %{"text" => text} | _] = transcript["items"]
      assert length(transcript["items"]) == 200
      assert byte_size(text) == if(bytes == whole, do: room, else: min(room, 2_048))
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
