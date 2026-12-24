defmodule SwarmCodeCLI.Plain.OneShotRunPageTest do
  @moduledoc """
  The final read of `ncode -p` is one page of the conversation, and a long turn, or what it
  launched, is more rows than that. An answer that is not on the page is read from its run's
  own page, asked for by the run's id; one that is on neither is said, never exit 0 with an
  empty text.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Test.OneShotHarness
  alias SwarmCodeCLI.Test.OneShotHarness, as: H
  alias SwarmCodeCLI.UI.DataSource.{AdmissionError, DTO, Request}

  @later "77777777-7777-4777-8777-777777777777"
  @swarm "66666666-6666-4666-8666-666666666666"

  setup do
    source = start_supervised!({H.Source, {self(), :test_answers_run_pages}})
    {:ok, output} = StringIO.open("")
    {:ok, error} = StringIO.open("")
    %{source: source, output: output, error: error}
  end

  defp json(context), do: context.output |> text() |> String.trim() |> Jason.decode!()

  # The one-shot asks for the page of `run_id`, the newest rows of that run alone.
  defp run_page_request(run_id) do
    assert_receive {:source,
                    {:request, :query,
                     %Request{kind: {:query, :inspector, nil, :before, 200, _}} = query}},
                   5_000

    assert {query.scope.kind, query.scope.id} == {:run, run_id}
    query
  end

  defp run_page(session, run_id, items) do
    respond(session, run_page_request(run_id), %DTO.RunDetailSnapshot{
      transcript: %DTO.TranscriptWindow{items: items}
    })
  end

  defp refuse_run_page(session, run_id) do
    respond(session, run_page_request(run_id), %DTO.Outcome{
      status: :rejected,
      error: AdmissionError.new(:not_allowed)
    })
  end

  defp detail_request(id, offset) do
    assert_receive {:source,
                    {:request, :query, %Request{kind: {:query_detail, ^id, ^offset, _}} = request}},
                   5_000

    request
  end

  # The last page of an answer's detail.
  defp detail(session, ref, offset, text) do
    respond(session, detail_request(ref.id, offset), %DTO.DetailWindow{
      detail_ref: ref,
      offset: offset,
      text: text,
      next_offset: nil
    })
  end

  defp refute_run_page,
    do:
      refute_received(
        {:source, {:request, :query, %Request{kind: {:query, :inspector, _, _, _, _}}}}
      )

  # The rows of a long turn: steps, none of them the answer. The lead's own row is an
  # assistant's too.
  defp steps do
    [
      message("a worker's reply", id: "agent-1", node_id: "agent-1"),
      message("notes", id: "step-1", node_id: "step-1", role: :tool, kind: :tool)
    ]
  end

  defp ended(context, options \\ []) do
    context |> start([format: :json] ++ options) |> accept() |> run_update(:done)
  end

  test "an answer that is not on the final page is read from its run's page", context do
    session = ended(context)
    complete(session, [run(:done)], steps())
    run_page(session, H.run_id(), steps() ++ [message("the whole answer")])

    assert code(session) == 0

    assert %{"exit_code" => 0, "state" => "done", "reason" => nil, "text" => "the whole answer"} =
             json(context)
  end

  test "an answer that is on the final page is not asked for again", context do
    session = ended(context)
    complete(session, [run(:done)], [message("here")])
    assert code(session) == 0
    assert json(context)["text"] == "here"
    refute_run_page()
  end

  test "text prints the rest of an answer that stopped growing on the way", context do
    session =
      context
      |> start()
      |> accept()
      |> run_update(:running)
      |> upsert(message("the first words"))
      |> run_update(:done)

    complete(session, [run(:done)], steps())
    run_page(session, H.run_id(), [message("the first words and the last")])
    assert code(session) == 0
    assert text(context.output) == "the first words and the last\n"
    assert text(context.error) == ""
  end

  test "the rest of a long answer on a run's page comes by its reference", context do
    session = ended(context)
    complete(session, [run(:done)], [])
    ref = %DTO.DetailRef{id: "detail-1", total_bytes: 19}
    run_page(session, H.run_id(), [message("first part", detail_ref: ref)])

    detail(session, ref, 10, " the rest")
    assert code(session) == 0
    assert json(context)["text"] == "first part the rest"
  end

  test "answers are printed in the order they were given, whichever page had them", context do
    later = child(@later, :chat, :done, H.run_id(), created_sequence: 9)

    session =
      context |> start(format: :json) |> accept() |> child_update(later) |> run_update(:done)

    complete(session, [run(:done), later], [
      message("the second", id: "m2", run_id: @later, node_id: "root-2", created_sequence: 10)
    ])

    run_page(session, H.run_id(), [message("the first", created_sequence: 2)])
    assert code(session) == 0
    assert json(context)["text"] == "the first\n\nthe second"
  end

  test "an answer is printed to its end before the next one starts", context do
    later = child(@later, :chat, :done, H.run_id(), created_sequence: 9)
    session = context |> start() |> accept() |> child_update(later) |> run_update(:done)

    complete(session, [run(:done), later], [
      message("second", id: "m2", run_id: @later, node_id: "root-2", created_sequence: 10)
    ])

    ref = %DTO.DetailRef{id: "detail-1", total_bytes: 15}

    run_page(session, H.run_id(), [
      message("first begin", detail_ref: ref, created_sequence: 2)
    ])

    detail(session, ref, 11, " end")
    assert code(session) == 0
    assert text(context.output) == "first begin end\n\nsecond\n"
  end

  test "the rest that cannot be read leaves the next answer and exits 1", context do
    later = child(@later, :chat, :done, H.run_id(), created_sequence: 9)

    session =
      context |> start(format: :json) |> accept() |> child_update(later) |> run_update(:done)

    ref = %DTO.DetailRef{id: "detail-1", total_bytes: 15}

    complete(session, [run(:done), later], [
      message("first begin", detail_ref: ref, created_sequence: 2),
      message("second", id: "m2", run_id: @later, node_id: "root-2", created_sequence: 10)
    ])

    for _ <- 1..2 do
      respond(session, detail_request("detail-1", 11), %DTO.Outcome{
        status: :rejected,
        error: AdmissionError.new(:not_allowed)
      })
    end

    assert code(session) == 1

    assert %{"reason" => "answer_incomplete", "text" => "first begin\n\nsecond"} = json(context)
  end

  for format <- [:json, :stream_json] do
    test "#{format} has the answers in order when the later one was heard first", context do
      later = child(@later, :chat, :done, H.run_id(), created_sequence: 9)
      file = Path.join(System.tmp_dir!(), "answers-#{System.unique_integer([:positive])}.txt")
      on_exit(fn -> File.rm(file) end)

      second =
        message("second", id: "m2", run_id: @later, node_id: "root-2", created_sequence: 10)

      session =
        context
        |> start(format: unquote(format), output_file: file)
        |> accept()
        |> child_update(later)
        |> upsert(second)
        |> run_update(:done)

      complete(session, [run(:done), later], [second])
      run_page(session, H.run_id(), [message("first", created_sequence: 2)])
      assert code(session) == 0

      summary = context.output |> text() |> String.split("\n", trim: true) |> List.last()
      assert Jason.decode!(summary)["text"] == "first\n\nsecond"
      assert File.read!(file) == "first\n\nsecond"
    end
  end

  test "a finished turn without an answer on either page is not a success", context do
    # What a service of an older version answers for a long turn.
    session = ended(context)
    complete(session, [run(:done)], steps())
    run_page(session, H.run_id(), steps())

    assert code(session) == 1

    assert %{
             "exit_code" => 1,
             "state" => "done",
             "reason" => "answer_incomplete",
             "text" => "",
             "error" => "the run finished, but its answer could not be read in full."
           } = json(context)
  end

  test "a run's page that fails is asked for once more", context do
    session = ended(context)
    complete(session, [run(:done)], [])
    refuse_run_page(session, H.run_id())
    run_page(session, H.run_id(), [message("at last")])
    assert code(session) == 0
    assert json(context)["text"] == "at last"
  end

  test "a run's page that fails twice leaves the others' answers and exits 1", context do
    later = child(@later, :chat, :done, H.run_id(), created_sequence: 9)

    session =
      context |> start(format: :json) |> accept() |> child_update(later) |> run_update(:done)

    complete(session, [run(:done), later], [
      message("the second", id: "m2", run_id: @later, node_id: "root-2")
    ])

    for _ <- 1..2, do: refuse_run_page(session, H.run_id())
    assert code(session) == 1
    assert %{"reason" => "answer_incomplete", "text" => "the second"} = json(context)
  end

  test "an answer that was stored empty is one", context do
    session = ended(context)
    complete(session, [run(:done)], [])
    run_page(session, H.run_id(), [message("")])
    assert code(session) == 0
    assert json(context)["text"] == ""
  end

  test "a compaction's summary is no answer it owes, wherever it is read", context do
    summary = message("## Goal", kind: :system)
    session = ended(context)
    complete(session, [run(:done)], [])
    run_page(session, H.run_id(), [summary])
    assert code(session) == 0
    assert %{"exit_code" => 0, "reason" => nil, "text" => ""} = json(context)
  end

  test "a swarm and a workflow owe none", context do
    swarm = child(@swarm, :swarm, :done, H.run_id())
    flow = child(@later, :workflow, :done, H.run_id(), created_sequence: 3)

    session =
      context
      |> start(format: :json)
      |> accept()
      |> child_update(swarm)
      |> child_update(flow)
      |> run_update(:done)

    complete(session, [run(:done), swarm, flow], [message("ok")])
    assert code(session) == 0
    refute_run_page()
  end

  test "a goal's turn and a judged one owe theirs", context do
    judged = child(@later, :consensus, :done, H.run_id(), created_sequence: 9)

    session =
      context |> start(format: :json) |> accept() |> child_update(judged) |> run_update(:done)

    complete(session, [run(:done, kind: :goal), judged], [])
    run_page(session, H.run_id(), [message("shipped", created_sequence: 1)])
    run_page(session, @later, [])
    assert code(session) == 1
    assert %{"reason" => "answer_incomplete", "text" => "shipped"} = json(context)
  end

  test "a turn that failed prints what it wrote and says that it failed", context do
    session = context |> start(format: :json) |> accept() |> run_update(:failed)
    complete(session, [run(:failed, error: "HTTP 500")], steps())
    run_page(session, H.run_id(), [message("half of it")])
    assert code(session) == 1

    assert %{"reason" => "run_failed", "state" => "failed", "text" => "half of it"} =
             json(context)
  end

  # What was refused before the prompt joined the turn was never heard, and is older than
  # the final page when the turn is long.
  describe "--fail-on-denied on a turn the prompt joined" do
    defp joined(context, options \\ []) do
      flags = [format: :json, attached?: true, fail_on_denied: true]
      session = start(context, Keyword.merge(flags, options))

      session
      |> respond(session.dispatch, %DTO.Outcome{
        status: :accepted,
        identifiers: [H.run_id()],
        disposition: :steered
      })
      |> run_update(:done)
      |> tap(&complete(&1, [run(:done)], [message("the answer") | steps()]))
    end

    # The page of the turn before `cursor`, which says where the one before it ends.
    defp back(session, cursor, items, before) do
      assert_receive {:source,
                      {:request, :query,
                       %Request{kind: {:query, :inspector, ^cursor, :before, 200, _}} = query}},
                     5_000

      assert {query.scope.kind, query.scope.id} == {:run, H.run_id()}
      window = %DTO.TranscriptWindow{items: items, before_cursor: before}
      respond(session, query, %DTO.RunDetailSnapshot{transcript: window})
    end

    defp refused do
      message("blocked by rule write_file",
        id: "step-0",
        node_id: "step-0",
        role: :tool,
        kind: :tool,
        tool: %DTO.ToolCall{name: "write_file", title: "notes.md", status: :failed}
      )
    end

    test "one that is older than the final page is found", context do
      session = joined(context)
      back(session, nil, steps(), "step-1")
      back(session, "step-1", [refused()], "older")

      assert code(session) == 1

      assert %{"reason" => "denied", "text" => "the answer", "denied" => [denied]} =
               json(context)

      assert denied == %{"tool" => "write_file", "command" => "notes.md"}
      # One is enough to know how it ends.
      refute_run_page()
    end

    test "a turn without one is read to its start and is a success", context do
      session = joined(context)
      back(session, nil, steps(), "step-1")
      back(session, "step-1", steps(), nil)

      assert code(session) == 0
      assert %{"reason" => nil, "denied" => []} = json(context)
      assert text(context.error) == ""
    end

    test "not without the flag, nor for a turn that was heard from its start", context do
      session = joined(context, fail_on_denied: false)
      assert code(session) == 0
      refute_run_page()

      session = ended(context, fail_on_denied: true)
      complete(session, [run(:done)], [message("the answer")])
      assert code(session) == 0
      refute_run_page()
    end

    @unchecked "the run finished, but not all of its tool calls could be checked for denials."

    test "steps that cannot be read are no success", context do
      session = joined(context)

      for _ <- 1..2, do: refuse_run_page(session, H.run_id())
      assert code(session) == 1

      assert %{"reason" => "answer_incomplete", "text" => "the answer", "error" => @unchecked} =
               json(context)
    end

    test "nor is a turn longer than what is read back", context do
      session = joined(context)
      back(session, nil, steps(), "step-1")
      for _ <- 2..20, do: back(session, "step-1", steps(), "step-1")

      assert code(session) == 1
      assert %{"reason" => "answer_incomplete", "error" => @unchecked} = json(context)
      refute_run_page()
    end

    test "a run the turn launched is read back too", context do
      swarm = child(@swarm, :swarm, :done, H.run_id())
      session = start(context, format: :json, attached?: true, fail_on_denied: true)

      session =
        session
        |> respond(session.dispatch, %DTO.Outcome{
          status: :accepted,
          identifiers: [H.run_id()],
          disposition: :steered
        })
        |> child_update(swarm)
        |> run_update(:done)

      complete(session, [run(:done), swarm], [message("the answer")])
      back(session, nil, steps(), nil)
      run_page(session, @swarm, [%{refused() | run_id: @swarm}])

      assert code(session) == 1
      assert %{"reason" => "denied"} = json(context)
    end
  end
end
