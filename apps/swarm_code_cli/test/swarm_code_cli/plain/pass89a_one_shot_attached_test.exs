defmodule SwarmCodeCLI.Plain.Pass89aOneShotAttachedTest do
  @moduledoc """
  pass 89a: `Plain.OneShot` as a client of `ncode serve` (`attached?: true`),
  on the harness source. The launch checks run in one owned job, and an answer
  the serve could not give ends the one-shot with `session_unavailable`
  (addendum C15/C47, C16, C17, R3-11.1); a signal stops nothing (C22); a
  steered run of another client is neither answered nor limited (C21), and
  when it waits on an approval or a question the one-shot ends with
  `turn_waiting` instead of holding the conversation (A3); a queued prompt is
  not a success (E33).
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Test.OneShotHarness
  alias SwarmCodeCLI.Test.OneShotHarness, as: H
  alias SwarmCodeCLI.UI.DataSource.{DTO, Request}

  @workflow "77777777-7777-4777-8777-777777777777"
  @workflow2 "88888888-8888-4888-8888-888888888888"
  @continuation "99999999-9999-4999-8999-999999999999"
  @interaction "66666666-6666-4666-8666-666666666666"
  @unknown "ncode serve stopped answering whether a finished workflow still starts its next turn."

  setup do
    source = start_supervised!({H.Source, self()})
    {:ok, output} = StringIO.open("")
    {:ok, error} = StringIO.open("")
    %{source: source, output: output, error: error}
  end

  defp json(context), do: context.output |> text() |> String.trim() |> Jason.decode!()
  defp attached(context, options), do: start(context, [attached?: true, format: :json] ++ options)
  defp flow, do: child(@workflow, :workflow, :done, H.run_id(), title: "review flow")
  defp flow2, do: child(@workflow2, :workflow, :done, H.run_id(), title: "second flow")

  # Answers from a list, one per call; `:unavailable` once it runs out.
  defp answers(list) do
    agent = start_supervised!({Agent, fn -> list end})

    checker = fn _id ->
      Agent.get_and_update(agent, fn
        [answer | rest] -> {answer, rest}
        [] -> {:unavailable, []}
      end)
    end

    {agent, checker}
  end

  # Tells the test about each call (from the check job) and waits for its answer.
  defp held(test) do
    fn id ->
      send(test, {:checking, self(), id})

      receive do
        {:answer, answer} -> answer
      after
        10_000 -> :unavailable
      end
    end
  end

  defp answer_check(id, answer) do
    assert_receive {:checking, checker, ^id}, 5_000
    send(checker, {:answer, answer})
    checker
  end

  # (1) C47/C15: false before the query, :unavailable at the completion read.
  test "an answer the serve could not give at the completion read ends with exit 1", context do
    {agent, checker} = answers([false, :unavailable])

    session =
      attached(context, launch_pending?: checker)
      |> accept()
      |> child_update(flow())
      |> run_update(:done)

    complete(session, [run(:done), flow()], [])
    assert code(session) == 1
    assert %{"exit_code" => 1, "reason" => "session_unavailable"} = json(context)
    assert text(context.error) =~ @unknown
    assert Agent.get(agent, & &1) == []
  end

  # (2) C17: not knowing outranks a pending launch when attached.
  test "a pending launch does not hide an unanswered one", context do
    checker = fn id -> if id == @workflow, do: true, else: :unavailable end

    session =
      attached(context, launch_pending?: checker)
      |> accept()
      |> child_update(flow())
      |> child_update(flow2())
      |> run_update(:done)

    assert code(session) == 1
    assert %{"reason" => "session_unavailable"} = json(context)
    refute_received {:source, {:request, :query, %Request{}}}
  end

  # (3) C17: a checker that raises is not knowing.
  test "a checker that raises ends with exit 1", context do
    session =
      attached(context, launch_pending?: fn _id -> raise "lobby gone" end)
      |> accept()
      |> child_update(flow())
      |> run_update(:done)

    assert code(session) == 1
    assert %{"reason" => "session_unavailable"} = json(context)
  end

  # (4) C16: a job that ends without an answer is not knowing.
  test "a check job that dies without an answer ends with exit 1", context do
    session =
      attached(context, launch_pending?: fn _id -> Process.exit(self(), :kill) end)
      |> accept()
      |> child_update(flow())
      |> run_update(:done)

    assert code(session) == 1
    assert %{"reason" => "session_unavailable"} = json(context)
  end

  # (5) C17: ordinary waiting is not a failure; false at completion reads once.
  test "pending, then not: one completion read and exit 0", context do
    {agent, checker} = answers([true, false, false])

    session =
      attached(context, launch_pending?: checker, recheck_ms: 1)
      |> accept()
      |> child_update(flow())
      |> run_update(:done)

    complete(session, [run(:done), flow()], [])
    assert code(session) == 0
    assert %{"exit_code" => 0} = json(context)
    assert Agent.get(agent, & &1) == []
    refute_received {:source, {:request, :query, %Request{}}}
  end

  # (6) U02: a workflow only the completion snapshot showed is asked about,
  # and the conversation is read again. GB5c-B21: each completion read's
  # check is seen for that workflow's id before it is answered.
  test "a workflow only the completion read showed is asked about, then read again", context do
    session =
      attached(context, launch_pending?: held(self()))
      |> accept()
      |> run_update(:done)

    complete(session, [run(:done), flow()], [])
    answer_check(@workflow, false)
    continuation = child(@continuation, :chat, :done, @workflow, created_sequence: 3)
    complete(session, [run(:done), flow(), continuation], [])
    answer_check(@workflow, false)
    assert code(session) == 0
    assert %{"runs" => [_, _, %{"id" => @continuation}]} = json(context)
  end

  # (7) C16: a held check neither blocks a signal nor outlives the one-shot,
  # and a delivery while it is out starts no second one.
  test "a signal ends the one-shot while a check is held, and the check ends with it", context do
    session =
      attached(context, launch_pending?: held(self()))
      |> accept()
      |> child_update(flow())
      |> run_update(:done)

    assert_receive {:checking, checker, @workflow}, 5_000
    ref = Process.monitor(checker)
    session = upsert(session, message("still here"))
    _ = :sys.get_state(session.owner)
    refute_receive {:checking, _, _}, 200
    send(session.task.pid, {:shutdown_signal, :sighup})
    assert code(session) == 129
    assert %{"exit_code" => 129, "reason" => "sighup"} = json(context)
    assert_receive {:DOWN, ^ref, :process, ^checker, _}, 5_000
  end

  # (8) U32: answers about an older set of ended workflows are not used.
  test "a stale answer is dropped and the current set of workflows is asked", context do
    session =
      attached(context, launch_pending?: held(self()))
      |> accept()
      |> child_update(flow())
      |> run_update(:done)

    assert_receive {:checking, first, @workflow}, 5_000
    session = child_update(session, flow2())
    _ = :sys.get_state(session.owner)
    send(first, {:answer, false})
    answer_check(@workflow, false)
    answer_check(@workflow2, false)
    complete(session, [run(:done), flow(), flow2()], [])
    answer_check(@workflow, false)
    answer_check(@workflow2, false)
    assert code(session) == 0
  end

  # (9) C22: attached, a signal finishes with its code and stops nothing.
  defp signal_case(context, signal, exit_code, word) do
    session = attached(context, []) |> accept() |> run_update(:running)
    _ = :sys.get_state(session.owner)
    send(session.task.pid, {:shutdown_signal, signal})
    assert code(session) == exit_code
    assert %{"exit_code" => ^exit_code, "reason" => ^word} = json(context)
    assert text(context.error) =~ "the runs keep going in ncode serve"
    refute_received {:source, {:request, :command, %Request{kind: {:run_control, :stop, _}}}}
  end

  test("SIGHUP ends an attached one-shot with 129 and stops nothing", context,
    do: signal_case(context, :sighup, 129, "sighup")
  )

  test("SIGTERM ends an attached one-shot with 143 and stops nothing", context,
    do: signal_case(context, :sigterm, 143, "sigterm")
  )

  # (10) C21, A3 (B7/E32): a run this one-shot only steered is another
  # client's: its approval is neither answered nor stopped, and no limit
  # applies; the one-shot ends by itself (exit 1, `turn_waiting`) so the
  # conversation can be opened to answer it, and says how.
  test "a steered run of another client that waits on an approval ends the one-shot, untouched",
       context do
    session =
      steered(context, max_turns: 1)
      |> run_update(:waiting_approval)
      |> agent_update(2)
      |> interaction(approval(H.run_id(), 1))

    assert code(session) == 1

    assert %{
             "exit_code" => 1,
             "reason" => "turn_waiting",
             "state" => "waiting_approval",
             "question" => nil
           } = json(context)

    error = text(context.error)
    assert error =~ "that turn waits for an approval (run_command touch marker)"
    assert error =~ "ncode --resume #{H.conversation()}"
    refute error =~ "was stopped"
    refute text(context.output) =~ "ncode:"
    # Nothing was denied, answered or stopped: the one-shot sent no command.
    refute_received {:source, {:request, :command, _}}
    assert_received {:source, :close}
  end

  test "a steered run of another client that asks a question ends the one-shot, untouched",
       context do
    question = %DTO.PendingInteraction{
      id: @interaction,
      run_id: H.run_id(),
      node_id: H.root(),
      conversation_id: H.conversation(),
      kind: :question,
      expected_revision: 1,
      allowed_actions: [:answer_question],
      question: %DTO.Question{
        prompt: "Which colour?\nPick one.",
        options: [
          %DTO.QuestionOption{id: "red", label: "Red"},
          %DTO.QuestionOption{id: "blue", label: "Blue"}
        ],
        total: 1
      }
    }

    session =
      steered(context, [])
      |> run_update(:waiting_question)
      |> interaction(question)

    assert code(session) == 1

    assert %{"exit_code" => 1, "reason" => "turn_waiting", "question" => "Which colour?"} =
             json(context)

    assert text(context.error) =~ ~s(that turn asks "Which colour?")
    refute_received {:source, {:request, :command, _}}
  end

  # (11) U32: a descendant that arrives while the completion check is out
  # makes that snapshot stale; the turn is not finished from it.
  test "a run that arrives during the completion check is waited for", context do
    session =
      attached(context, launch_pending?: held(self()))
      |> accept()
      |> child_update(flow())
      |> run_update(:done)

    answer_check(@workflow, false)
    complete(session, [run(:done), flow()], [])
    assert_receive {:checking, checker, @workflow}, 5_000
    running = child(@continuation, :chat, :running, @workflow, created_sequence: 3)
    session = child_update(session, running)
    _ = :sys.get_state(session.owner)
    checker_ref = Process.monitor(checker)
    send(checker, {:answer, false})
    # The job has answered (its reply is in the one-shot's mailbox before it ends).
    assert_receive {:DOWN, ^checker_ref, :process, ^checker, _}, 5_000
    # The stale snapshot ended nothing: the new run is tracked and awaited.
    state = :sys.get_state(session.owner)
    assert state.phase == :running
    assert @continuation in state.followed
    refute_received {:code, _}

    session = child_update(session, %{running | state: :done})
    answer_check(@workflow, false)
    complete(session, [run(:done), flow(), %{running | state: :done}], [])
    answer_check(@workflow, false)
    assert code(session) == 0
    assert %{"runs" => [_, _, %{"id" => @continuation}]} = json(context)
  end

  # (13) T11-F2: a descendant and its approval that both arrive while the
  # completion check is out are answered right after the stale answer, with
  # no further delivery (an approval never expires, so the run would send
  # nothing more); the one-shot then finishes once the descendant ends.
  test "an approval that arrives during the completion check is answered at once", context do
    session =
      attached(context, launch_pending?: held(self()))
      |> accept()
      |> child_update(flow())
      |> run_update(:done)

    answer_check(@workflow, false)
    complete(session, [run(:done), flow()], [])
    assert_receive {:checking, checker, @workflow}, 5_000
    waiting = child(@continuation, :chat, :waiting_approval, @workflow, created_sequence: 3)

    approval = %DTO.PendingInteraction{
      id: @interaction,
      run_id: @continuation,
      node_id: H.root(),
      conversation_id: H.conversation(),
      kind: :approval,
      expected_revision: 4,
      allowed_actions: [:approve, :deny],
      approval: %DTO.Approval{
        tool: "run_command",
        command: "touch marker",
        arguments_preview: "{}"
      }
    }

    session = session |> child_update(waiting) |> interaction(approval)
    _ = :sys.get_state(session.owner)
    refute_received {:source, {:request, :command, _}}
    send(checker, {:answer, false})

    assert_receive {:source, {:request, :command, %Request{} = deny}}, 5_000

    assert deny.kind ==
             {:resolve_approval, @continuation, H.root(), @interaction, 4, :deny}

    session = respond(session, deny, %DTO.Outcome{status: :accepted})
    done = %{waiting | state: :done}
    session = child_update(session, done)
    answer_check(@workflow, false)
    complete(session, [run(:done), flow(), done], [])
    answer_check(@workflow, false)
    assert code(session) == 0
    assert %{"exit_code" => 0, "runs" => [_, _, %{"id" => @continuation}]} = json(context)
    assert text(context.error) =~ "run_command touch marker"
  end

  defp approval(run_id, revision) do
    %DTO.PendingInteraction{
      id: @interaction,
      run_id: run_id,
      node_id: H.root(),
      conversation_id: H.conversation(),
      kind: :approval,
      expected_revision: revision,
      allowed_actions: [:approve, :deny],
      approval: %DTO.Approval{
        tool: "run_command",
        command: "touch marker",
        arguments_preview: "{}"
      }
    }
  end

  defp steered(context, options) do
    session = attached(context, options)

    respond(session, session.dispatch, %DTO.Outcome{
      status: :accepted,
      identifiers: [H.run_id()],
      disposition: :steered
    })
  end

  # (14) GB5a-B11: an approval that arrived while the completion query was
  # out is answered when the snapshot comes back unsettled, with no further
  # delivery.
  test "an unsettled completion snapshot answers an approval that arrived meanwhile", context do
    session = start(context, format: :json) |> accept() |> run_update(:done)

    session =
      session
      |> run_update(:waiting_approval)
      |> interaction(approval(H.run_id(), 3))

    _ = :sys.get_state(session.owner)
    refute_received {:source, {:request, :command, _}}
    complete(session, [run(:waiting_approval)], [])

    assert_receive {:source, {:request, :command, %Request{} = deny}}, 5_000
    assert deny.kind == {:resolve_approval, H.run_id(), H.root(), @interaction, 3, :deny}

    session =
      session
      |> respond(deny, %DTO.Outcome{status: :accepted})
      |> run_update(:done)

    complete(session, [run(:done)], [])
    assert code(session) == 0
  end

  # (15) GB5a-B11: a live child past the budget that arrived while the
  # completion query was out is stopped when the snapshot comes back.
  test "an unsettled completion snapshot stops a child that is over the budget", context do
    child = child(@continuation, :swarm, :running, H.run_id(), cost_usd: 0.04)

    session =
      start(context, format: :json, max_budget_usd: 0.05)
      |> accept()
      |> run_update(:done, cost_usd: 0.03)

    session = child_update(session, child)
    _ = :sys.get_state(session.owner)
    refute_received {:source, {:request, :command, _}}
    complete(session, [run(:done, cost_usd: 0.03), child], [])

    assert_receive {:source,
                    {:request, :command, %Request{kind: {:run_control, :stop, @continuation}}}},
                   5_000

    stopped = %{child | state: :stopped}
    session = child_update(session, stopped)
    complete(session, [run(:done, cost_usd: 0.03), stopped], [])
    assert code(session) == 1
    assert text(context.error) =~ "stopped at --max-budget-usd 0.05"
  end

  # (16) A3: a foreign turn that does not wait on anybody is followed to its
  # end like any steered run, and nothing is said about it.
  test "a foreign turn that waits on nobody is followed to its end", context do
    session =
      steered(context, [])
      |> run_update(:running)
      |> upsert(message("joined"))

    _ = :sys.get_state(session.owner)
    refute text(context.error) =~ "joined a turn"
    session = run_update(session, :done)
    complete(session, [run(:done)], [message("joined")])
    assert code(session) == 0
    assert %{"exit_code" => 0, "reason" => nil, "text" => "joined"} = json(context)
    refute_received {:source, {:request, :command, _}}
  end

  test "an own turn's approval is denied as before, with no foreign words", context do
    session =
      attached(context, [])
      |> accept()
      |> run_update(:waiting_approval)
      |> interaction(approval(H.run_id(), 1))

    assert_receive {:source,
                    {:request, :command, %Request{kind: {:resolve_approval, _, _, _, _, :deny}}}},
                   5_000

    _ = :sys.get_state(session.owner)
    refute text(context.error) =~ "joined a turn"
    send(session.task.pid, {:shutdown_signal, :sighup})
    assert code(session) == 129
  end

  # E33: a prompt the service queued anyway (an older service, or a key it
  # ignored) is not a success: nothing here would see its answer.
  test "a queued prompt ends with run_not_started and is not sent again", context do
    session = attached(context, [])

    respond(session, session.dispatch, %DTO.Outcome{
      status: :accepted,
      identifiers: [],
      disposition: :queued
    })

    assert code(session) == 1

    assert %{"exit_code" => 1, "reason" => "run_not_started", "state" => "not_started"} =
             json(context)

    assert text(context.error) =~ "does not follow it"
    refute_received {:source, {:request, :command, _}}
  end

  # E31/E33: the service's own sentence says why a prompt was refused.
  test "a refused prompt says the service's words", context do
    session = attached(context, [])

    respond(session, session.dispatch, %DTO.Outcome{
      status: :rejected,
      error: SwarmCodeCLI.UI.DataSource.AdmissionError.new(:not_allowed),
      reason: %DTO.Refusal{code: "would_queue", text: "It would wait on the queue."}
    })

    assert code(session) == 1
    assert %{"reason" => "prompt_not_sent", "error" => error} = json(context)
    assert error == "the prompt was not sent: It would wait on the queue."
  end
end
