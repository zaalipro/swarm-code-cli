defmodule SwarmCodeCLI.UI.DataSource.RunsFramesWireTest do
  @moduledoc """
  Runs in frames, stage 1: the tool calls, last words, request and `all_failed`
  of the wire decode, default and keep their bounds; `Lane.calls_window/4` rolls
  the calls to the client's clock; and the fake carries the same facts.
  """
  use ExUnit.Case, async: true
  alias SwarmCodeCLI.TestSupport.HiveWire
  alias SwarmCodeCLI.UI.DataSource.{DTO, Lane}
  alias SwarmCodeCLI.UI.DataSource.Fake.Script

  @at 1_788_436_800_000

  describe "the optional keys" do
    test "a body without them decodes with the defaults" do
      assert {:ok, %DTO.AgentSummary{calls: "", calls_at: nil, said: nil}} =
               DTO.AgentSummary.decode(HiveWire.agent_summary())

      assert {:ok, %DTO.RunSummary{calls: "", calls_at: nil, request: nil, all_failed: false}} =
               DTO.RunSummary.decode(HiveWire.run_summary())

      assert {:ok, %DTO.TranscriptItem{thought: false}} =
               DTO.TranscriptItem.decode(HiveWire.transcript_item())
    end

    test "a body with them carries them" do
      calls = %{"calls" => String.duplicate("z", 64), "calls_at" => @at}
      agent = HiveWire.agent_summary() |> Map.merge(calls) |> Map.put("said", "I read the queue.")

      assert {:ok, %DTO.AgentSummary{calls_at: @at, said: "I read the queue."} = agent} =
               DTO.AgentSummary.decode(agent)

      assert agent.calls == String.duplicate("z", 64)

      run =
        HiveWire.run_summary()
        |> Map.merge(calls)
        |> Map.merge(%{"request" => String.duplicate("r", 512), "all_failed" => true})

      assert {:ok, %DTO.RunSummary{calls_at: @at, all_failed: true} = run} =
               DTO.RunSummary.decode(run)

      assert byte_size(run.request) == 512

      assert {:ok, %DTO.TranscriptItem{thought: true}} =
               HiveWire.transcript_item()
               |> Map.put("thought", true)
               |> DTO.TranscriptItem.decode()
    end

    test "a paused run may say its kind of pause" do
      assert {:ok, %DTO.RunSummary{pause_kind: nil}} =
               DTO.RunSummary.decode(HiveWire.run_summary())

      wire = Map.merge(HiveWire.run_summary(), %{"state" => "paused", "pause_kind" => "budget"})
      assert {:ok, %DTO.RunSummary{pause_kind: "budget"}} = DTO.RunSummary.decode(wire)
    end

    # Stage 6: how many images wait for the next message to the assistant.
    test "the workspace carries the staged images, none by default" do
      wire = %{
        "conversation_id" => "22222222-2222-4222-8222-222222222222",
        "mode" => "build",
        "chat_model" => nil,
        "swarm_model" => nil,
        "effort" => nil,
        "swarm_effort" => nil
      }

      assert {:ok, %{staged_images: 0}} = DTO.WorkspaceMetadata.decode(wire)

      assert {:ok, %{staged_images: 2}} =
               DTO.WorkspaceMetadata.decode(Map.put(wire, "staged_images", 2))

      assert {:error, _} = DTO.WorkspaceMetadata.decode(Map.put(wire, "staged_images", -1))
    end

    test "the bounds hold" do
      agent = HiveWire.agent_summary()
      run = HiveWire.run_summary()

      for {key, value} <- [
            {"calls", String.duplicate("1", 65)},
            {"calls", nil},
            {"calls_at", -1},
            {"said", String.duplicate("s", 201)}
          ] do
        assert {:error, _} = DTO.AgentSummary.decode(Map.put(agent, key, value)), key
      end

      for {key, value} <- [
            {"calls", String.duplicate("1", 65)},
            {"calls_at", -1},
            {"request", String.duplicate("r", 513)},
            {"all_failed", "yes"}
          ] do
        assert {:error, _} = DTO.RunSummary.decode(Map.put(run, key, value)), key
      end
    end
  end

  describe "calls_window/4" do
    defp item(calls, attrs \\ %{}),
      do:
        Map.merge(
          %{calls: calls, calls_at: @at, started_at: @at - 3_600_000, finished_at: nil},
          attrs
        )

    test "the last column holds now, and the calls move left with the clock" do
      # 5 s columns: `calls_at` ends a slot, so the column of now is still empty.
      assert Lane.calls_window(item("302"), @at, 5, 1) == [0, 3, 0, 2, 0]
      assert Lane.calls_window(item("302"), @at + 4_999, 5, 1) == [0, 3, 0, 2, 0]
      assert Lane.calls_window(item("302"), @at + 5_000, 5, 1) == [3, 0, 2, 0, 0]
      assert Lane.calls_window(item("302"), @at + 30_000, 5, 1) == [0, 0, 0, 0, 0]
      # The newest call happened in the slot that holds now.
      assert Lane.calls_window(item("302"), @at - 1, 5, 1) == [0, 0, 3, 0, 2]
    end

    test "an hour or a year later the window is still a window" do
      assert Lane.calls_window(item("z"), @at + 31_536_000_000, 32, 2) == List.duplicate(0, 32)
    end

    test "columns sum their slots and stay aligned until they move a whole place" do
      # `@at` is a whole minute, so 10 s and 40 s columns end on it, too.
      assert Lane.calls_window(item("1z03"), @at - 1, 3, 2) == [0, 36, 3]

      for ms <- [0, 5_000, 9_999] do
        assert Lane.calls_window(item("1z03"), @at + ms, 3, 2) == [36, 3, 0]
      end

      all = item(String.duplicate("1", 64))
      assert Lane.calls_window(all, @at - 1, 32, 2) == List.duplicate(2, 32)
      assert Lane.calls_window(all, @at - 1, 16, 4) == List.duplicate(4, 16)
      assert Lane.calls_window(all, @at - 1, 8, 8) == List.duplicate(8, 8)
    end

    test "before the start and after the end there is nothing to draw" do
      short = item("11", %{started_at: @at - 12_000, finished_at: @at - 1_000})
      assert Lane.calls_window(short, @at + 9_000, 6, 1) == [nil, 0, 1, 1, nil, nil]
      assert Lane.calls_window(item("11", %{started_at: nil}), @at, 3, 1) == [nil, nil, nil]
    end

    test "without calls the item's life is zeros" do
      none = item("", %{calls_at: nil, started_at: @at - 6_000})
      assert Lane.calls_window(none, @at - 1, 4, 1) == [nil, nil, 0, 0]
    end

    test "text that is no number counts as nothing" do
      assert Lane.calls_window(item("1-é2"), @at - 1, 4, 1) == [1, 0, 0, 2]
      assert Lane.calls_window(item("1", %{calls_at: nil}), @at - 1, 2, 1) == [0, 0]
    end
  end

  test "the fake's swarm has calls that add up, last words and its request" do
    path = Path.expand("../../../fixtures/fake/three_run_script.json", __DIR__)
    {:ok, script} = Script.decode(File.read!(path))
    run = script.runs[Script.id(:a2)]
    agents = for {_, agent} <- script.agents, agent.run_id == run.id, do: agent

    assert Enum.count(agents, &(&1.calls != "")) == 2
    assert Enum.count(agents, &is_binary(&1.said)) == 1
    assert is_binary(run.request) and run.request != run.title

    window = &Lane.calls_window(&1, @at, 26, 1)

    sum =
      agents
      |> Enum.map(window)
      |> Enum.zip_with(fn column -> Enum.sum(for n <- column, n, do: n) end)

    assert Enum.map(window.(run), &(&1 || 0)) == sum
    for item <- [run | agents], do: assert({:ok, _} = item.__struct__.validate(item))
  end
end
