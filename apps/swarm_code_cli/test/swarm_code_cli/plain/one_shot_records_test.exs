defmodule SwarmCodeCLI.Plain.OneShotRecordsTest do
  @moduledoc """
  The records of `--output-format stream-json` are what the conversation's watch delivers. A
  run's end is heard on another watch too, and its answer is read by a query of its own, so
  the command can be over before the watch has delivered the last of either. Before the
  summary every run the command followed has its last state among the records, and every
  answer its words: each once, in the shape the watch gives them.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Test.OneShotHarness
  alias SwarmCodeCLI.Test.OneShotHarness, as: H
  alias SwarmCodeCLI.UI.DataSource.{Delta, DTO, Request}

  @later "77777777-7777-4777-8777-777777777777"
  @flow "66666666-6666-4666-8666-666666666666"
  @other "88888888-8888-4888-8888-888888888888"
  @interaction "99999999-9999-4999-8999-999999999999"

  @answer "The answer is 42."

  setup do
    source = start_supervised!({H.Source, {self(), :test_answers_run_pages}})
    {:ok, output} = StringIO.open("")
    {:ok, error} = StringIO.open("")
    %{source: source, output: output, error: error}
  end

  # The turn as far as the watch always tells it: it runs, and its answer is empty.
  defp running(context) do
    context
    |> start(format: :stream_json)
    |> accept()
    |> run_update(:running)
    |> upsert(message(""))
  end

  defp ended(extra \\ []), do: run(:done, [revision: 90] ++ extra)

  defp answer(text, extra \\ []),
    do: message(text, [state: :done, revision: 91, created_sequence: 1] ++ extra)

  # The records about runs, answers and what waits, and the summary after them.
  defp output(context) do
    lines = context.output |> text() |> String.split("\n", trim: true)
    {records, [summary]} = lines |> Enum.map(&Jason.decode!/1) |> Enum.split(-1)
    assert summary["type"] == "summary"

    records =
      for %{"stream" => "stdout", "text" => text} <- records,
          not String.starts_with?(text, "OUTCOME "),
          do: String.trim_trailing(text, "\n")

    {records, summary["text"]}
  end

  @running ["RUN #{H.run_id()}@1 running list the notes", "TEXT #{H.run_id()}/#{H.root()} "]
  @done "RUN #{H.run_id()}@90 done list the notes"

  defp item(text), do: "TEXT #{H.run_id()}/#{H.root()} " <> text
  defp words(text), do: "TEXT #{H.run_id()}/#{H.message_id()} " <> text

  # What the records say of the streamed answer, put together.
  defp streamed(records) do
    prefix = words("")

    for record <- records, String.starts_with?(record, prefix), into: "" do
      String.replace_prefix(record, prefix, "")
    end
  end

  test "an answer the watch had not begun is one record, after the run's end", context do
    session = running(context) |> shell_runs([ended()])
    complete(session, [ended()], [answer(@answer)])

    assert code(session) == 0
    assert output(context) == {@running ++ [@done, item(@answer)], @answer}
  end

  test "of an answer that was half written only the rest follows", context do
    session = running(context) |> stream("The answer ") |> shell_runs([ended()])
    complete(session, [ended()], [answer(@answer)])

    assert code(session) == 0

    assert output(context) ==
             {@running ++ [words("The answer "), @done, words("is 42.")], @answer}
  end

  test "an answer that was written whole is not written again", context do
    session =
      running(context) |> stream("The answer ") |> stream("is 42.") |> shell_runs([ended()])

    complete(session, [ended()], [answer(@answer)])

    assert code(session) == 0

    assert output(context) ==
             {@running ++ [words("The answer "), words("is 42."), @done], @answer}
  end

  test "nothing is added to what the watch told to its end", context do
    session = running(context) |> stream(@answer) |> run_update(:done) |> upsert(answer(@answer))
    complete(session, [ended()], [answer(@answer)])

    assert code(session) == 0
    done = "RUN #{H.run_id()}@4 done list the notes"
    assert output(context) == {@running ++ [words(@answer), done, item(@answer)], @answer}
  end

  test "what the watch says while the answer is read is not said again", context do
    session = running(context) |> stream("The answer ") |> shell_runs([ended()])

    assert_receive {:source,
                    {:request, :query, %Request{kind: {:query, :workspace, _, _, _, _}} = query}},
                   5_000

    session = stream(session, "is 42.")
    send(self(), {:source, {:request, :query, query}})
    complete(session, [ended()], [answer(@answer)])

    assert code(session) == 0

    assert output(context) ==
             {@running ++ [words("The answer "), words("is 42."), @done], @answer}
  end

  test "an attempt that restarted unheard is followed by the whole answer", context do
    session = running(context) |> stream("Perhaps it") |> shell_runs([ended()])
    complete(session, [ended()], [answer(@answer, attempt_id: "attempt-2")])

    assert code(session) == 0
    assert {records, @answer} = output(context)
    assert records == @running ++ [words("Perhaps it"), @done, item(@answer)]
  end

  describe "after words that were taken back" do
    defp taken_back(context) do
      running(context)
      |> stream("The answer is 41")
      |> delta(%Delta{
        kind: :stream_reset,
        entity_id: H.message_id(),
        run_id: H.run_id(),
        conversation_id: H.conversation(),
        channel: :text,
        attempt_id: "attempt-1",
        text: "The answer"
      })
      |> shell_runs([ended()])
    end

    defp taken_back_records,
      do: @running ++ [words("The answer is 41"), "RESET " <> words("The answer"), @done]

    test "the rest follows what was kept", context do
      session = taken_back(context)
      complete(session, [ended()], [answer(@answer)])

      assert code(session) == 0
      assert output(context) == {taken_back_records() ++ [words(" is 42.")], @answer}
    end

    test "nothing follows when the answer ends there", context do
      session = taken_back(context)
      complete(session, [ended()], [answer("The answer")])

      assert code(session) == 0
      assert {records, _text} = output(context)
      assert records == taken_back_records()
    end
  end

  test "thoughts that were written are not written again with the answer", context do
    thoughts = "REASONING #{H.run_id()}/#{H.message_id()} six by seven"

    session =
      running(context) |> stream("six by seven", channel: :reasoning) |> shell_runs([ended()])

    complete(session, [ended()], [answer(@answer, reasoning: "six by seven")])

    assert code(session) == 0
    assert output(context) == {@running ++ [thoughts, @done, item(@answer)], @answer}
  end

  describe "an answer over 8 KB, whose rest is read by its reference" do
    # Three bytes a character: a round number of bytes ends inside one.
    @long String.duplicate("€", 16_000)
    @shown binary_part(@long, 0, 8_190)
    @preview "(preview; detail detail-1; total 48000 bytes) "

    defp reference, do: %DTO.DetailRef{id: "detail-1", total_bytes: byte_size(@long)}
    defp long, do: answer(@shown, detail_ref: reference())

    defp read_rest(session, offset) do
      assert_receive {:source,
                      {:request, :query,
                       %Request{kind: {:query_detail, "detail-1", ^offset, _}} = query}},
                     5_000

      size = min(16_383, byte_size(@long) - offset)
      next = if offset + size < byte_size(@long), do: offset + size

      respond(session, query, %DTO.DetailWindow{
        detail_ref: reference(),
        offset: offset,
        text: binary_part(@long, offset, size),
        next_offset: next
      })

      if next, do: read_rest(session, next), else: session
    end

    test "is the record of its item: a preview that names the rest", context do
      session = running(context) |> shell_runs([ended()])
      complete(session, [ended()], [long()])
      read_rest(session, 8_190)

      assert code(session) == 0
      assert output(context) == {@running ++ [@done, item(@preview <> @shown)], @long}
    end

    test "has no more than that record when the watch gave it", context do
      session = running(context) |> run_update(:done) |> upsert(long())
      complete(session, [ended()], [long()])
      read_rest(session, 8_190)

      assert code(session) == 0
      done = "RUN #{H.run_id()}@3 done list the notes"
      assert output(context) == {@running ++ [done, item(@preview <> @shown)], @long}
    end

    test "is written to its end when its start was streamed", context do
      session = running(context) |> stream("€€") |> shell_runs([ended()])
      complete(session, [ended()], [long()])
      read_rest(session, 8_190)

      assert code(session) == 0
      assert {records, @long} = output(context)
      assert streamed(records) == @long
      refute Enum.any?(records, &(&1 =~ "preview"))
    end

    test "has nothing twice when more than the preview was streamed", context do
      session = running(context) |> stream(binary_part(@long, 0, 18_000)) |> shell_runs([ended()])
      complete(session, [ended()], [long()])
      read_rest(session, 18_000)

      assert code(session) == 0
      assert {records, @long} = output(context)
      assert streamed(records) == @long
      refute Enum.any?(records, &(&1 =~ "preview"))
    end

    test "nor when the watch gave a preview after the streamed words", context do
      so_far = %DTO.DetailRef{id: "detail-1", total_bytes: 18_000}

      session =
        running(context)
        |> stream(binary_part(@long, 0, 18_000))
        |> upsert(message(@shown, detail_ref: so_far))
        |> shell_runs([ended()])

      complete(session, [ended()], [long()])
      read_rest(session, 18_000)

      assert code(session) == 0
      assert {records, @long} = output(context)
      assert streamed(records) == @long
    end
  end

  test "two answers have theirs in order, also when the later one was streamed first", context do
    flow = child(@flow, :workflow, :done, H.run_id(), created_sequence: 3, revision: 92)
    later = child(@later, :chat, :done, @flow, created_sequence: 9, revision: 93)
    second = [id: "m2", run_id: @later, node_id: "root-2", created_sequence: 10]

    session =
      running(context)
      |> child_update(%{later | state: :running})
      |> upsert(message("", second))
      |> stream("It is ", entity_id: "m2", run_id: @later)
      |> shell_runs([flow, later, ended()])

    complete(session, [ended(), flow, later], [
      answer("Launched it."),
      answer("It is shipped.", second)
    ])

    assert code(session) == 0
    assert {records, "Launched it.\n\nIt is shipped."} = output(context)

    assert Enum.drop(records, 2) == [
             "RUN #{@later}@3 running use 4 agents to review",
             "TEXT #{@later}/root-2 ",
             "TEXT #{@later}/m2 It is ",
             @done,
             item("Launched it."),
             "RUN #{@flow}@92 done use 4 agents to review",
             "RUN #{@later}@93 done use 4 agents to review",
             "TEXT #{@later}/m2 shipped."
           ]
  end

  test "an answer that is read from its run's page has its record too", context do
    session = running(context) |> stream("The answer ") |> shell_runs([ended()])
    complete(session, [ended()], [])

    assert_receive {:source,
                    {:request, :query, %Request{kind: {:query, :inspector, _, _, _, _}} = query}},
                   5_000

    respond(session, query, %DTO.RunDetailSnapshot{
      transcript: %DTO.TranscriptWindow{items: [answer(@answer)]}
    })

    assert code(session) == 0

    assert output(context) ==
             {@running ++ [words("The answer "), @done, words("is 42.")], @answer}
  end

  test "a run this command neither started nor joined is not told", context do
    other = child(@other, :chat, :done, nil, revision: 80)
    session = running(context) |> shell_runs([other, ended()])

    complete(session, [other, ended()], [
      answer("Not asked for.", id: "m3", run_id: @other, node_id: "root-3"),
      answer(@answer)
    ])

    assert code(session) == 0
    assert output(context) == {@running ++ [@done, item(@answer)], @answer}
  end

  test "a question the run was stopped for is not asked again after it", context do
    question = %DTO.PendingInteraction{
      id: @interaction,
      run_id: H.run_id(),
      node_id: H.root(),
      conversation_id: H.conversation(),
      kind: :question,
      expected_revision: 1,
      allowed_actions: [:answer_question],
      question: %DTO.Question{prompt: "Which folder?", options: []}
    }

    session =
      running(context)
      |> delta(%Delta{
        kind: :interaction_upsert,
        entity_id: @interaction,
        run_id: H.run_id(),
        conversation_id: H.conversation(),
        body: question
      })

    assert_receive {:source, {:request, :command, %Request{kind: {:run_control, :stop, _}}}},
                   5_000

    stopped = run(:stopped, revision: 90)
    session = shell_runs(session, [stopped])
    complete(session, [stopped], [answer("Half", state: :stopped)])

    assert code(session) == 1
    assert {records, "Half"} = output(context)
    assert Enum.count(records, &(&1 =~ "Which folder?")) == 1

    assert Enum.take(records, -2) == [
             "RUN #{H.run_id()}@90 stopped list the notes",
             item("Half")
           ]
  end
end
