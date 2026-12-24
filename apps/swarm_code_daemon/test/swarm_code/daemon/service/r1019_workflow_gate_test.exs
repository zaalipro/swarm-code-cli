defmodule SwarmCode.Daemon.Service.R1019WorkflowGateTest do
  @moduledoc """
  Pass 77 C-VER-1: a workflow parked on `await_user` holds its question on the
  workflow row. The TUI used to see only "waiting" with no card to answer: the
  gate is now projected as a one-question interaction (id = the run), and
  `question.answer` (or `workflows resume ID --answer`) resumes the run with the
  answer.
  """
  use ExUnit.Case, async: false
  @moduletag :capture_log

  import SwarmCode.Test.C020Backend
  alias SwarmCode.Daemon.Service.FeatureRequest
  alias SwarmCode.Domain.{Conversations, Engine, FeatureCatalog, Projects, Workflows}
  alias SwarmCode.Protocol.{ServiceRequest}

  @program """
  meta = %{name: "gate-test", description: "Asks once"}
  answer = await_user("Apply the fixes?", options: ["yes", "no"])
  complete("answered: " <> answer)
  """

  # The questions a model writes: without a list of options, longer than a
  # terminal reads, with options that differ in their last words only.
  @open_program """
  meta = %{name: "gate-open", description: "Asks without options"}
  answer = await_user("What should I do?")
  complete("answered: " <> answer)
  """

  @long_program """
  meta = %{name: "gate-long", description: "Asks at length"}
  answer = await_user("Read this plan. " <> String.duplicate("a žluťoučký step, ", 3_600) <> "Shall I start?")
  complete("answered: " <> answer)
  """

  @options_program """
  meta = %{name: "gate-options", description: "Asks with long options"}
  steps = String.duplicate("back up, migrate, restart, ", 200)
  answer = await_user("Where?", options: [steps <> "on staging", steps <> "on production"])
  complete("answered: " <> answer)
  """

  @huge_program """
  meta = %{name: "gate-huge", description: "Asks with an option no card holds"}
  everything = String.duplicate("everything, ", 6_000) <> "and restart"
  answer = await_user("Go on?", options: [everything, "stop"])
  complete("answered: " <> answer)
  """

  setup_all do
    world = setup_world("wf-gate")
    {:ok, _} = Projects.trust(world.project)
    dir = Path.join([world.root, ".swarm_code", "workflows"])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "gate-test.exs"), @program)
    File.write!(Path.join(dir, "gate-open.exs"), @open_program)
    File.write!(Path.join(dir, "gate-long.exs"), @long_program)
    File.write!(Path.join(dir, "gate-options.exs"), @options_program)
    File.write!(Path.join(dir, "gate-huge.exs"), @huge_program)
    world
  end

  setup c do
    {:ok, conv} = Conversations.create(c.project.id)
    {conv, _, _} = provider!(c, conv, fn _ -> {:text, "unused"} end)
    on_exit(fn -> Engine.stop_all(conv.id) end)
    %{conversation: conv}
  end

  # A real workflow run, parked on its gate.
  defp parked(c, name \\ "gate-test") do
    assert {:ok, wf} =
             FeatureCatalog.start_workflow(%{
               conversation_id: c.conversation.id,
               name: name
             })

    assert eventually(fn -> Conversations.get_run(wf.run_id).status == "waiting_user" end)
    wf.run_id
  end

  defp pending(backend, c) do
    {:ok, %{"value" => %{"items" => items}}} = query(backend, scope(c.conversation), "pending")
    items
  end

  test "the gate is a question card with the workflow's options, answered from the TUI", c do
    run_id = parked(c)
    backend = start_backend(c, c.conversation)

    assert [gate] = pending(backend, c)
    assert gate["kind"] == "question"
    assert gate["run_id"] == run_id
    assert gate["node_id"] == run_id
    assert gate["question"]["prompt"] == "Apply the fixes?"
    assert Enum.map(gate["question"]["options"], & &1["label"]) == ["yes", "no"]
    assert gate["allowed_actions"] == ["answer_question"]

    workspace = workspace(backend, scope(c.conversation))
    run = Enum.find(workspace["runs"], &(&1["id"] == run_id))
    assert run["state"] == "waiting_question"

    yes = Enum.find(gate["question"]["options"], &(&1["label"] == "yes"))

    assert {:ok, %{"value" => %{"status" => "accepted", "identifiers" => [^run_id]}}} =
             command(backend, "answer", scope(c.conversation), :question_answer, %{
               "run_id" => run_id,
               "node_id" => gate["node_id"],
               "interaction_id" => gate["id"],
               "expected_revision" => gate["expected_revision"],
               "answers" => [yes["id"]],
               "custom_text" => ""
             })

    assert eventually(fn -> Conversations.get_run(run_id).status == "done" end)
    assert Workflows.get_run(run_id).result =~ "answered: yes"
    assert pending(backend, c) == []
  end

  defp answer(backend, c, gate, answers, text) do
    command(backend, "gate", scope(c.conversation), :question_answer, %{
      "run_id" => gate["run_id"],
      "node_id" => gate["node_id"],
      "interaction_id" => gate["id"],
      "expected_revision" => gate["expected_revision"],
      "answers" => answers,
      "custom_text" => text
    })
  end

  test "a gate without options is a card with none, answered in your own words", c do
    run_id = parked(c, "gate-open")
    backend = start_backend(c, c.conversation)

    assert [%{"allowed_actions" => ["answer_question"]} = gate] = pending(backend, c)
    assert gate["question"]["prompt"] == "What should I do?"
    assert gate["question"]["options"] == []

    # Enter on an empty line is no answer.
    assert {:ok, %{"value" => %{"status" => "rejected"}}} = answer(backend, c, gate, [], " ")
    assert Conversations.get_run(run_id).status == "waiting_user"

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             answer(backend, c, gate, [], "split it in two")

    assert eventually(fn -> Conversations.get_run(run_id).status == "done" end)
    assert Workflows.get_run(run_id).result =~ "answered: split it in two"
  end

  test "a question of 70 KB arrives cut and says so", c do
    run_id = parked(c, "gate-long")
    whole = Workflows.get_run(run_id).gate_question
    assert byte_size(whole) > 70_000

    backend = start_backend(c, c.conversation)
    assert [gate] = pending(backend, c)
    prompt = gate["question"]["prompt"]
    assert byte_size(prompt) <= 16_384
    assert byte_size(prompt) > 16_000
    assert String.valid?(prompt)

    assert [start, mark, ending] = String.split(prompt, " … ")
    assert mark == "(cut, #{div(byte_size(whole), 1024)} KB in all)"
    assert String.starts_with?(whole, start)
    assert String.ends_with?(whole, ending)
    assert ending =~ "Shall I start?"

    # The conversation is read with it, and the answer still reaches the run.
    assert [%{"question" => %{"prompt" => ^prompt}}] =
             workspace(backend, scope(c.conversation))["interactions"]

    assert {:ok, %{"value" => %{"status" => "accepted"}}} = answer(backend, c, gate, [], "go")
    assert eventually(fn -> Conversations.get_run(run_id).status == "done" end)
  end

  test "options that differ in their last words arrive whole and are answered whole", c do
    for {position, ending} <- [{0, "on staging"}, {1, "on production"}] do
      run_id = parked(c, "gate-options")
      stored = Workflows.get_run(run_id).gate_options
      assert Enum.all?(stored, &(byte_size(&1) > 5_000))
      backend = start_backend(c, c.conversation)
      assert [gate] = pending(backend, c)
      options = gate["question"]["options"]
      assert Enum.map(options, & &1["label"]) == stored

      assert {:ok, %{"value" => %{"status" => "accepted"}}} =
               answer(backend, c, gate, [Enum.at(options, position)["id"]], "")

      assert eventually(fn -> Conversations.get_run(run_id).status == "done" end)
      result = Workflows.get_run(run_id).result
      assert result =~ "answered: " <> Enum.at(stored, position)
      assert result =~ ending
    end
  end

  # One text of the wire holds 64 KB: only options past that are shown shortened,
  # and the workflow still gets the whole text.
  test "an option no card can hold is shown by its start and end, and answered whole", c do
    run_id = parked(c, "gate-huge")
    [huge, "stop"] = Workflows.get_run(run_id).gate_options
    assert byte_size(huge) > 70_000

    backend = start_backend(c, c.conversation)
    assert [gate] = pending(backend, c)
    assert [first, %{"label" => "stop"}] = gate["question"]["options"]
    assert byte_size(first["label"]) <= 65_536
    assert first["label"] =~ "KB in all)"
    assert String.ends_with?(first["label"], "and restart")

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             answer(backend, c, gate, [first["id"]], "")

    assert eventually(fn -> Conversations.get_run(run_id).status == "done" end)
    assert Workflows.get_run(run_id).result =~ "answered: " <> huge
  end

  test "a typed answer wins over the options", c do
    run_id = parked(c)
    backend = start_backend(c, c.conversation)
    assert [gate] = pending(backend, c)

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             command(backend, "typed", scope(c.conversation), :question_answer, %{
               "run_id" => run_id,
               "node_id" => gate["node_id"],
               "interaction_id" => gate["id"],
               "expected_revision" => gate["expected_revision"],
               "answers" => [],
               "custom_text" => "only the safe ones"
             })

    assert eventually(fn -> Conversations.get_run(run_id).status == "done" end)
    assert Workflows.get_run(run_id).result =~ "answered: only the safe ones"
  end

  test "a stale revision is refused and the run stays parked", c do
    run_id = parked(c)
    backend = start_backend(c, c.conversation)
    assert [gate] = pending(backend, c)

    assert {:ok, %{"value" => %{"status" => "rejected"}}} =
             command(backend, "stale", scope(c.conversation), :question_answer, %{
               "run_id" => run_id,
               "node_id" => gate["node_id"],
               "interaction_id" => gate["id"],
               "expected_revision" => gate["expected_revision"] + 1,
               "answers" => [],
               "custom_text" => "late"
             })

    assert Conversations.get_run(run_id).status == "waiting_user"
  end

  test "`workflows resume ID` with an answer resumes the parked run", c do
    run_id = parked(c)

    request = %ServiceRequest{
      operation: :feature_command,
      timeout_ms: 5_000,
      params: %{
        "feature" => "workflows",
        "action" => "resume",
        "id" => run_id,
        "attributes" => %{"answer" => "yes"}
      }
    }

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             FeatureRequest.execute(request, scope(c.conversation), "resume-answer", 0)

    assert eventually(fn -> Conversations.get_run(run_id).status == "done" end)
    assert Workflows.get_run(run_id).result =~ "answered: yes"
  end

  test "an answer that is not a short string is refused before any run is touched", c do
    run_id = parked(c)

    for attrs <- [%{"answer" => 5}, %{"answer" => String.duplicate("a", 4_001)}, %{"x" => "y"}] do
      request = %ServiceRequest{
        operation: :feature_command,
        timeout_ms: 5_000,
        params: %{
          "feature" => "workflows",
          "action" => "resume",
          "id" => run_id,
          "attributes" => attrs
        }
      }

      assert {:ok, %{"value" => %{"status" => "rejected"}}} =
               FeatureRequest.execute(request, scope(c.conversation), "bad-answer", 0)
    end

    assert Conversations.get_run(run_id).status == "waiting_user"
  end
end
