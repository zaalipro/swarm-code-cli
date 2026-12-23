defmodule SwarmCode.Daemon.Service.RunsFramesResearchesTest do
  @moduledoc """
  Runs in frames, stage 8: the project's deep researches as a fact of the shell
  watch. `Researches.facts/2` reads them from the rows; the persisted service
  reads it in owned work when a shell watch opens, when a research changed and
  every 2 s while one is live, and says it only when it changed.
  """
  use ExUnit.Case, async: false
  alias SwarmCode.Daemon.Service.Researches
  alias SwarmCode.Domain.{Conversations, Projects, Repo, Research}
  alias SwarmCode.Domain.Engine.Events
  alias SwarmCode.Domain.Research.Research, as: Row
  alias SwarmCode.Protocol.{Scope, ServiceRequest}
  alias SwarmCode.Test.C020Backend, as: World

  setup_all do
    World.setup_world("Researches")
  end

  setup c do
    Repo.delete_all(Row)
    {:ok, conversation} = Conversations.create(c.project.id)
    %{conversation: conversation, since: DateTime.utc_now()}
  end

  defp research!(project, question, attrs, steps \\ []) do
    {:ok, row} =
      Research.create(%{"question" => question, "level" => "medium", "project_id" => project.id})

    {:ok, row} = Research.update(row, attrs)
    for {index, step} <- steps, do: {:ok, _} = Research.upsert_step(row.id, index, step)
    row
  end

  defp tasks(count), do: for(n <- 1..count, do: %{"title" => "Part #{n}"})

  defp ago(since, seconds), do: DateTime.add(since, -seconds, :second)
  defp later(since, seconds), do: DateTime.add(since, seconds, :second)

  describe "the facts" do
    test "a running round says how many of its agents were planned and have reported", c do
      row =
        research!(
          c.project,
          "Which markdown\n  editors work offline?",
          %{status: "running", step: 2, steps_total: 3, started_at: ago(c.since, 90)},
          [
            {1, %{status: "done", tasks: tasks(4), notes: tasks(4)}},
            {2, %{status: "running", tasks: tasks(9), notes: tasks(5)}}
          ]
        )

      assert Researches.facts(c.project.id, c.since) == [
               %{
                 "id" => Integer.to_string(row.id),
                 "title" => "Which markdown editors work offline?",
                 "state" => "running",
                 "round" => 2,
                 "rounds" => 3,
                 "planned" => 9,
                 "reported" => 5,
                 "started_at" => DateTime.to_unix(ago(c.since, 90), :millisecond),
                 "finished_at" => nil
               }
             ]
    end

    test "queued, not planned yet, and writing the report", c do
      research!(c.project, "One", %{status: "queued"})
      research!(c.project, "Two", %{status: "running", step: 1, started_at: c.since})

      research!(
        c.project,
        "Three",
        %{status: "running", step: 1, steps_total: 1, started_at: c.since},
        [{1, %{status: "done", tasks: tasks(3), notes: tasks(3)}}]
      )

      facts = Researches.facts(c.project.id, c.since)

      # Newest first.
      assert Enum.map(facts, &{&1["title"], &1["state"], &1["planned"], &1["reported"]}) == [
               {"Three", "reporting", 3, 3},
               {"Two", "running", 0, 0},
               {"One", "queued", 0, 0}
             ]

      assert List.last(facts)["started_at"] == nil
      assert Researches.live?(facts)
      assert Researches.live?([hd(facts)])
    end

    test "one that ended counts from the backend's start only, another project's never", c do
      for {name, status, at} <- [
            {"before", "done", ago(c.since, 5)},
            {"done", "done", later(c.since, 5)},
            {"failed", "failed", later(c.since, 6)},
            {"stopped", "stopped", later(c.since, 7)}
          ],
          do: research!(c.project, name, %{status: status, finished_at: at})

      root = Path.join(c.path, "other-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      {:ok, other} = Projects.create(%{name: "Other", root_path: root})
      research!(other, "of another project", %{status: "running"})

      facts = Researches.facts(c.project.id, c.since)

      assert Enum.map(facts, &{&1["title"], &1["state"]}) ==
               [{"stopped", "stopped"}, {"failed", "failed"}, {"done", "done"}]

      assert hd(facts)["finished_at"] == DateTime.to_unix(later(c.since, 7), :millisecond)
      refute Researches.live?(facts)
      assert Researches.facts(nil, c.since) == []
    end

    test "are the newest five, a pinned one in its own place, with a bounded title", c do
      oldest = research!(c.project, "pinned", %{status: "running"})
      {:ok, _} = Research.toggle_pin(oldest.id)
      for n <- 1..5, do: research!(c.project, "research #{n}", %{status: "running"})
      long = String.duplicate("naïve ", 60)
      research!(c.project, long, %{status: "running"})

      facts = Researches.facts(c.project.id, c.since)
      assert [first | rest] = facts
      assert Enum.map(rest, & &1["title"]) == for(n <- 5..2//-1, do: "research #{n}")
      assert byte_size(first["title"]) in 195..200
      assert String.valid?(first["title"])
      assert String.starts_with?(long, String.trim_trailing(first["title"], "…"))
    end
  end

  # ------------------------------------------------------------------ service

  defp fact(id, state, reported \\ 0),
    do: %{
      "id" => id,
      "title" => "Which markdown editors work offline?",
      "state" => state,
      "round" => 1,
      "rounds" => 2,
      "planned" => 3,
      "reported" => reported,
      "started_at" => 1_791_000_000_000,
      "finished_at" => nil
    }

  # A backend whose reads this test counts and answers: each read tells the
  # test and waits for the facts it is to give.
  defp backend!(c) do
    test = self()

    read = fn project_id, since ->
      send(test, {:read, self(), project_id, since})

      receive do
        {:facts, facts} -> facts
        :crash -> exit(:kaboom)
      end
    end

    World.start_backend(c, c.conversation, work: %{researches: read})
  end

  # Answers the read under way, and waits until the backend has its answer.
  defp read!(backend, answer) do
    assert_receive {:read, reader, project_id, since}, 1_000
    send(reader, if(answer == :crash, do: :crash, else: {:facts, answer}))
    assert World.eventually(fn -> not match?(%{task: %{pid: ^reader}}, held(backend)) end)
    {project_id, since}
  end

  defp watch!(backend, slot \\ "shell", scope \\ %Scope{kind: :global, id: nil, generation: 0}) do
    request = %ServiceRequest{
      operation: :watch,
      timeout_ms: 1000,
      params: %{"watch_ref" => slot, "slot" => slot, "page_size" => 20, "byte_limit" => 262_144}
    }

    assert {:watch, 0, _, _kind, body} =
             GenServer.call(backend, {:service_watch, self(), "watch-#{slot}", scope, request})

    send(backend, {:service_ready, self(), slot})
    body
  end

  defp unwatch(backend, slot \\ "shell") do
    send(backend, {:service_unwatch, self(), slot})
    held(backend)
  end

  defp held(backend), do: :sys.get_state(backend).researches

  defp told!(timeout \\ 1_000) do
    assert_receive {:service_delta, backend, "shell", %{"kind" => "researches"} = delta}, timeout
    send(backend, {:service_credit, self(), "shell", delta["sequence"]})
    assert %{"entity_id" => nil, "run_id" => nil, "channel" => nil, "text" => nil} = delta
    delta["body"]
  end

  # The read of 2 s ago: time is not waited for, it is set back.
  defp long_ago(backend) do
    :sys.replace_state(backend, fn state ->
      %{state | researches: %{state.researches | read_at: state.researches.read_at - 60_000}}
    end)
  end

  describe "the service" do
    test "reads nothing until a client watches the shell", c do
      backend = backend!(c)
      Events.ui_broadcast({:research_runs_changed})
      watch!(backend, "workspace", World.scope(c.conversation))
      Events.ui_broadcast({:research_runs_changed})
      held(backend)
      refute_received {:read, _, _, _}
      assert %{task: nil, timer: nil, read_at: nil} = held(backend)
    end

    test "reads in a task when the watch opens, and says what it found", c do
      backend = backend!(c)
      before = DateTime.utc_now()
      body = watch!(backend)

      # The answer to the watch did not wait for the read, and has no key.
      refute Map.has_key?(body, "researches")

      facts = [fact("7", "running")]
      {project_id, since} = read!(backend, facts)
      assert project_id == c.project.id
      assert DateTime.compare(since, before) == :lt

      assert told!() == %{"list" => facts}
      # The next one is due in 2 s, not before.
      assert %{task: nil, timer: timer} = held(backend)
      assert Process.read_timer(timer) in 1..2_000
      refute_received {:read, _, _, _}

      # A second watch hears it in its snapshot.
      unwatch(backend)
      assert %{"researches" => %{"list" => ^facts}} = watch!(backend)
    end

    test "without a research there is no key and no delta", c do
      backend = backend!(c)
      refute Map.has_key?(watch!(backend), "researches")
      read!(backend, [])
      assert %{task: nil, timer: nil} = held(backend)
      refute_received {:service_delta, _, "shell", %{"kind" => "researches"}}
      unwatch(backend)
      refute Map.has_key?(watch!(backend), "researches")
    end

    test "changes that come together are read once per 2 s", c do
      backend = backend!(c)
      watch!(backend)
      Events.ui_broadcast({:research_runs_changed})
      Events.ui_broadcast({:research_runs_changed})
      held(backend)
      read!(backend, [])

      # Asked again while it read: one more, and not before its time.
      assert %{task: nil, timer: timer, again?: false} = held(backend)
      assert is_reference(timer)
      refute_received {:read, _, _, _}

      for _ <- 1..5, do: Events.ui_broadcast({:research_runs_changed})
      assert %{timer: ^timer, task: nil} = held(backend)
      refute_received {:read, _, _, _}

      # When it is due it is read, once.
      send(backend, {:timeout, timer, :researches_due})
      long_ago(backend)
      send(backend, {:timeout, timer, :researches_due})
      assert %{timer: rearmed, task: nil} = held(backend)
      assert is_reference(rearmed)
      send(backend, {:timeout, rearmed, :researches_due})
      read!(backend, [])
      assert %{task: nil, timer: nil} = held(backend)
      refute_received {:read, _, _, _}
    end

    test "a live one is read again, and said again only when it moved", c do
      backend = backend!(c)
      watch!(backend)
      read!(backend, [fact("7", "running", 1)])
      assert %{"list" => [%{"reported" => 1}]} = told!()

      again = fn ->
        long_ago(backend)
        send(backend, {:timeout, held(backend).timer, :researches_due})
      end

      again.()
      read!(backend, [fact("7", "running", 1)])
      assert is_reference(held(backend).timer)
      refute_received {:service_delta, _, "shell", %{"kind" => "researches"}}

      again.()
      read!(backend, [fact("7", "running", 2)])
      assert %{"list" => [%{"reported" => 2}]} = told!()

      again.()
      read!(backend, [fact("7", "done", 3)])
      assert %{"list" => [%{"state" => "done"}]} = told!()

      # Nothing is live any more: no timer until a research changes.
      assert %{task: nil, timer: nil} = held(backend)
      long_ago(backend)
      Events.ui_broadcast({:research_runs_changed})
      read!(backend, [])
      assert told!() == %{"list" => []}
    end

    test "a read that fails keeps what is held, and is tried again", c do
      backend = backend!(c)
      watch!(backend)
      facts = [fact("7", "running")]
      read!(backend, facts)
      told!()

      long_ago(backend)
      send(backend, {:timeout, held(backend).timer, :researches_due})
      ExUnit.CaptureLog.capture_log(fn -> read!(backend, :crash) end)
      assert %{facts: ^facts, task: nil, timer: timer} = held(backend)
      assert is_reference(timer)
      refute_received {:service_delta, _, "shell", %{"kind" => "researches"}}
    end

    test "a first read that fails, with nothing held yet, is tried again too", c do
      backend = backend!(c)
      watch!(backend)
      ExUnit.CaptureLog.capture_log(fn -> read!(backend, :crash) end)
      assert %{facts: [], task: nil, timer: timer} = held(backend)
      assert is_reference(timer)
      # Not before its time.
      refute_received {:read, _, _, _}

      long_ago(backend)
      send(backend, {:timeout, timer, :researches_due})
      read!(backend, [fact("7", "running")])
      assert %{"list" => [%{"id" => "7"}]} = told!()
    end

    test "the last shell watch that leaves takes the timer with it", c do
      backend = backend!(c)
      watch!(backend)
      read!(backend, [fact("7", "running")])
      told!()
      timer = held(backend).timer
      assert is_reference(timer)

      assert %{timer: nil, task: nil} = unwatch(backend)
      assert Process.read_timer(timer) == false

      # One that was still reading ends without asking for another.
      long_ago(backend)
      watch!(backend)
      assert_receive {:read, reader, _, _}, 1_000
      unwatch(backend)
      send(reader, {:facts, [fact("7", "running", 2)]})
      assert World.eventually(fn -> held(backend).task == nil end)
      assert held(backend).timer == nil
      refute_received {:read, _, _, _}
    end

    test "a service that stops ends its read", c do
      backend = backend!(c)
      watch!(backend)
      assert_receive {:read, reader, _, _}, 1_000
      ref = Process.monitor(reader)
      GenServer.stop(backend)
      assert_receive {:DOWN, ^ref, :process, ^reader, _}, 1_000
    end

    test "the rows of the project reach the shell watch", c do
      backend = World.start_backend(c, c.conversation)
      row = research!(c.project, "Which editors?", %{status: "running", step: 1})
      watch!(backend)
      id = Integer.to_string(row.id)
      assert %{"list" => [%{"id" => ^id, "state" => "running"}]} = told!()

      {:ok, _} = Research.update(row, %{status: "done", finished_at: DateTime.utc_now()})
      long_ago(backend)
      Research.Events.broadcast(row.id, {:research_updated, row})
      send(backend, {:timeout, held(backend).timer, :researches_due})
      assert %{"list" => [%{"id" => ^id, "state" => "done"}]} = told!()
    end
  end
end
