defmodule SwarmCode.Daemon.Service.RetryRunTest do
  @moduledoc """
  cli020 C6 (ux-live-4): `run.retry` retries a failed or stopped run as the
  desktop's ↻ Retry does: the user message that launched it goes out again, as
  a run of its own beside whatever runs; a stale revision is refused.
  """
  use ExUnit.Case, async: false
  import SwarmCode.Test.C020Backend
  alias SwarmCode.Daemon.Service.CommandLedger
  alias SwarmCode.Domain.{Conversations, Engine}

  setup_all do
    setup_world("retry")
  end

  defp failed_turn(c, prompt, reply \\ fn _ -> {:text, "Second time lucky."} end) do
    {:ok, conv} = Conversations.create(c.project.id)
    on_exit(fn -> Engine.stop_all(conv.id) end)
    {conv, _, _} = provider!(c, conv, reply)

    {:ok, run} =
      Conversations.create_run(%{
        conversation_id: conv.id,
        kind: "chat",
        prompt: prompt,
        status: "failed",
        started_at: DateTime.utc_now(),
        finished_at: DateTime.utc_now()
      })

    {:ok, _} =
      Conversations.create_message(%{
        conversation_id: conv.id,
        role: "user",
        content: prompt,
        run_id: run.id
      })

    {conv, run}
  end

  defp retry(backend, conv, run_id, revision),
    do:
      command(backend, "retry", scope(conv), :run_retry, %{
        "run_id" => run_id,
        "revision" => revision
      })

  test "a failed chat run retries into a new run with the same prompt", c do
    {conv, run} = failed_turn(c, "Explain the build")
    backend = start_backend(c, conv)
    body = Enum.find(workspace(backend, scope(conv))["runs"], &(&1["id"] == run.id))
    assert body["state"] == "failed"
    # cli020 qa: the client admits `run.retry` only when the run offers it;
    # live QA saw `r` and "Retry failed run" refused with "not allowed".
    assert body["allowed_actions"] == ["retry"]
    assert {:ok, _} = SwarmCodeCLI.UI.DataSource.DTO.RunSummary.decode(body)

    assert {:ok, %{"value" => %{"status" => "accepted", "identifiers" => [new_run]}}} =
             retry(backend, conv, run.id, body["revision"])

    assert new_run != run.id
    assert Conversations.get_run(new_run).prompt == "Explain the build"
  end

  # The retry of `run` with the revision the workspace shows now.
  defp retry_now(backend, conv, run) do
    body = Enum.find(workspace(backend, scope(conv))["runs"], &(&1["id"] == run.id))
    {:ok, %{"value" => value}} = retry(backend, conv, run.id, body["revision"])
    value
  end

  # A turn that `text` started and that stays live: its model never answers.
  defp live_turn!(backend, conv, text) do
    assert {:ok, %{"value" => %{"disposition" => "started", "identifiers" => [live]}}} =
             send_text(backend, scope(conv), text)

    live
  end

  defp stop!(conv, run_id) do
    Engine.stop_run(run_id)
    assert eventually(fn -> run_id not in Engine.running_runs(conv.id) end)
    assert eventually(fn -> Conversations.get_run(run_id).status == "stopped" end)
  end

  defp png!(c) do
    File.write!(
      Path.join(c.root, "shot.png"),
      <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0::64>>
    )

    "shot.png"
  end

  defp said_to(conv, run_id),
    do: for(m <- Conversations.list_messages(conv.id), m.run_id == run_id, do: m.content)

  describe "beside live work" do
    for {name, text} <- [{"a goal", "/goal ship it"}, {"another chat turn", "Something else"}] do
      test "the retry of a chat turn is a turn of its own, never said to #{name}", c do
        {conv, run} = failed_turn(c, "Explain the build", fn _ -> :hang end)
        backend = start_backend(c, conv)
        live = live_turn!(backend, conv, unquote(text))

        assert %{"status" => "accepted", "disposition" => "started", "identifiers" => [new]} =
                 retry_now(backend, conv, run)

        assert new not in [run.id, live]
        assert %{prompt: "Explain the build", goal_id: nil} = Conversations.get_run(new)
        assert "Explain the build" in said_to(conv, new)
        refute "Explain the build" in said_to(conv, live)
        assert Enum.sort(Engine.running_runs(conv.id)) == Enum.sort([live, new])
      end
    end

    test "the retry waits for a compaction, then starts", c do
      reply = fn
        2 -> :hang
        _ -> {:text, "An answer."}
      end

      {conv, run} = failed_turn(c, "Explain the build", reply)
      backend = start_backend(c, conv)
      live_turn!(backend, conv, "Something to summarise")
      assert eventually(fn -> Engine.running_runs(conv.id) == [] end)
      compaction = live_turn!(backend, conv, "/compact")

      assert %{"status" => "accepted", "disposition" => "queued"} =
               retry_now(backend, conv, run)

      assert Conversations.get!(conv.id).queued == ["Explain the build"]
      # The failed run and the first turn: nothing started beside the compaction.
      assert length(Conversations.list_runs(conv.id)) == 3
      assert Engine.running_runs(conv.id) == [compaction]
    end
  end

  # A summary written while a turn runs would stand above that turn's answer.
  test "the retry of a /compact waits for the running turn, as a typed one does", c do
    reply = fn
      1 -> {:text, "An answer."}
      _ -> :hang
    end

    {conv, _run} = failed_turn(c, "Explain the build", reply)
    backend = start_backend(c, conv)
    live_turn!(backend, conv, "Something to summarise")
    assert eventually(fn -> Engine.running_runs(conv.id) == [] end)
    compaction = live_turn!(backend, conv, "/compact")
    stop!(conv, compaction)

    live = live_turn!(backend, conv, "Something else")

    {:ok, %{"value" => %{"status" => "accepted", "identifiers" => [image]}}} =
      send_text(backend, scope(conv), "/attach " <> png!(c))

    assert %{"status" => "accepted", "disposition" => "queued"} =
             retry_now(backend, conv, %{id: compaction})

    assert Conversations.get!(conv.id).queued == ["/compact"]
    assert Engine.running_runs(conv.id) == [live]

    stop!(conv, live)

    assert eventually(fn ->
             Enum.map(Engine.running_runs(conv.id), &Conversations.get_run(&1).kind) ==
               ["compact"]
           end)

    assert :sys.get_state(backend).attachment_ids == [image]
  end

  # An automatic compaction has no message of the user's: only its run says
  # what it was. Its text is no message to the model.
  test "the retry of an automatic compaction compacts again", c do
    reply = fn
      1 -> {:text, "An answer."}
      _ -> :hang
    end

    {conv, _run} = failed_turn(c, "Explain the build", reply)
    backend = start_backend(c, conv)
    live_turn!(backend, conv, "Something to summarise")
    assert eventually(fn -> Engine.running_runs(conv.id) == [] end)
    {:ok, automatic} = Engine.start_compact(Conversations.get!(conv.id), "", auto: true)
    assert said_to(conv, automatic) == [""]
    stop!(conv, automatic)

    assert %{"status" => "accepted", "disposition" => "started", "identifiers" => [again]} =
             retry_now(backend, conv, %{id: automatic})

    assert Conversations.get_run(again).kind == "compact"
    stop!(conv, again)

    live = live_turn!(backend, conv, "Something else")

    assert %{"status" => "accepted", "disposition" => "queued"} =
             retry_now(backend, conv, %{id: automatic})

    assert Conversations.get!(conv.id).queued == ["/compact"]
    assert Engine.running_runs(conv.id) == [live]
  end

  # A resumed run's own message says only `/resume`: what is retried is what was
  # asked at first, however often it was resumed.
  test "the retry of a resumed run sends what the first attempt was asked", c do
    for {text, kind} <- [
          {"/goal ship it", "chat"},
          {"Explain the build", "chat"},
          {"/swarm explain the build", "swarm"}
        ] do
      {conv, run} = failed_turn(c, text, fn _ -> :hang end)
      backend = start_backend(c, conv)
      %{"identifiers" => [first]} = retry_now(backend, conv, run)
      stop!(conv, first)

      resumed =
        Enum.reduce(1..2, nil, fn _, _ ->
          resumed = live_turn!(backend, conv, "/resume-run")
          stop!(conv, resumed)
          resumed
        end)

      assert Conversations.get_run(resumed).resumed_from_run_id != nil

      assert %{"status" => "accepted", "disposition" => "started", "identifiers" => [new]} =
               retry_now(backend, conv, %{id: resumed})

      assert text in said_to(conv, new)

      assert %{kind: ^kind, resumed_from_run_id: nil, goal_id: goal_id} =
               Conversations.get_run(new)

      if text == "/goal ship it", do: assert(Conversations.get_goal(goal_id).text == "ship it")
      stop!(conv, new)

      # Without the first attempt nothing says what was asked: it is told.
      {:ok, _} = Conversations.delete_turn(conv.id, first)
      runs = length(Conversations.list_runs(conv.id))

      assert %{"status" => "rejected", "reason" => %{"code" => "not_retryable", "text" => words}} =
               retry_now(backend, conv, %{id: resumed})

      assert words =~ "deleted"
      assert length(Conversations.list_runs(conv.id)) == runs
    end
  end

  test "a failed goal turn retries as a goal", c do
    {conv, run} = failed_turn(c, "/goal ship it", fn _ -> :hang end)
    backend = start_backend(c, conv)
    live = live_turn!(backend, conv, "Something else")

    assert %{"disposition" => "started", "identifiers" => [new]} =
             retry_now(backend, conv, run)

    assert new != live
    assert Conversations.get_goal(Conversations.get_run(new).goal_id).text == "ship it"
  end

  test "what is staged for the next message neither goes with a retry nor stops it", c do
    image_file = png!(c)

    for prompt <- ["Explain the build", "/swarm explain the build"] do
      {conv, run} = failed_turn(c, prompt, fn _ -> :hang end)
      backend = start_backend(c, conv)

      {:ok, %{"value" => %{"status" => "accepted", "identifiers" => [image]}}} =
        send_text(backend, scope(conv), "/attach " <> image_file)

      assert %{"disposition" => "started", "identifiers" => [new]} =
               retry_now(backend, conv, run)

      assert [%{attachments: []}] =
               Enum.filter(
                 Conversations.list_messages(conv.id),
                 &(&1.run_id == new and &1.role == "user")
               )

      assert :sys.get_state(backend).attachment_ids == [image]
      assert workspace(backend, scope(conv))["staged_images"] == 1
      assert CommandLedger.staged_attachments(c.project.id, conv.id) == [image]
    end
  end

  test "a stale revision is refused", c do
    {conv, run} = failed_turn(c, "Stale one")
    backend = start_backend(c, conv)
    body = Enum.find(workspace(backend, scope(conv))["runs"], &(&1["id"] == run.id))

    assert {:ok, %{"value" => %{"status" => "rejected", "reason" => %{"code" => "stale"}}}} =
             retry(backend, conv, run.id, body["revision"] + 1)

    assert length(Conversations.list_runs(conv.id)) == 1
  end
end
