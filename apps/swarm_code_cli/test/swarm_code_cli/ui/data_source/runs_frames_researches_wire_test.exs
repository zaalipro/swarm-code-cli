defmodule SwarmCodeCLI.UI.DataSource.RunsFramesResearchesWireTest do
  @moduledoc """
  Runs in frames, stage 8: the project's deep researches cross real JSON
  through the daemon codec as a shell-watch delta and as the optional key of
  the shell snapshot, which an older service (and one with nothing to say)
  leaves out, and the read model holds the newest list.
  """
  use ExUnit.Case, async: true
  alias SwarmCode.Protocol.{Envelope, Message, Scope}
  alias SwarmCodeCLI.TestSupport.HiveWire, as: Wire
  alias SwarmCodeCLI.UI.DataSource.{Delivery, Delta, DTO, Watch}
  alias SwarmCodeCLI.UI.DataSource.Daemon.Codec
  alias SwarmCodeCLI.UI.ReadModel

  @conversation "22222222-2222-4222-8222-222222222222"
  @nonce String.duplicate("A", 43)
  @global %Scope{kind: :global, id: nil, generation: 2}

  defp fact_wire(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "7",
        "title" => "Which markdown editors work offline?",
        "state" => "running",
        "round" => 2,
        "rounds" => 3,
        "planned" => 9,
        "reported" => 5,
        "started_at" => 1_791_000_000_000,
        "finished_at" => nil
      },
      overrides
    )
  end

  defp delta_wire(body, extra \\ %{}) do
    Map.merge(
      %{
        "kind" => "researches",
        "entity_id" => nil,
        "run_id" => nil,
        "conversation_id" => @conversation,
        "channel" => nil,
        "attempt_id" => nil,
        "text" => nil,
        "body" => body,
        "sequence" => 4,
        "revision" => 3
      },
      extra
    )
  end

  defp event(sequence, body) do
    {:ok, bytes} =
      Envelope.encode(%Message{
        version: 1,
        type: :event,
        request_id: nil,
        nonce: @nonce,
        scope: @global,
        sequence: sequence,
        occurred_at: "2026-12-22T00:00:00Z",
        body: body
      })

    {:ok, decoded} = Envelope.decode(IO.iodata_to_binary(bytes))
    Codec.event(decoded, shell_watch(), @nonce)
  end

  defp shell_watch,
    do: %Watch{
      watch_ref: "watch-1",
      slot: :shell,
      scope: @global,
      generation: 2,
      page_size: 20,
      byte_limit: 262_144
    }

  defp ready(extra) do
    shell =
      Wire.page()
      |> Map.merge(%{
        "runs" => [],
        "connection" => %{"state" => "connected", "source_epoch" => "epoch-1"},
        "counts" =>
          Map.new(~w(running waiting paused failed done unseen), fn state -> {state, 0} end),
        "rate_limits" => []
      })
      |> Map.merge(extra)

    event(9, %{
      "op" => "watch_ready",
      "watch_ref" => "watch-1",
      "revision" => 7,
      "body_kind" => "shell_snapshot",
      "value" => shell
    })
  end

  test "the DTO takes the service's items and refuses what a frame cannot draw" do
    assert {:ok, %DTO.Researches{list: [%DTO.ResearchFact{} = fact]}} =
             DTO.Researches.decode(%{"list" => [fact_wire()]})

    assert {fact.id, fact.state, fact.round, fact.rounds, fact.planned, fact.reported} ==
             {"7", :running, 2, 3, 9, 5}

    assert {:ok, %DTO.Researches{list: []}} = DTO.Researches.decode(%{"list" => []})

    for state <- ~w(queued running reporting done failed stopped) do
      assert {:ok, %DTO.ResearchFact{} = fact} =
               DTO.ResearchFact.decode(fact_wire(%{"state" => state, "started_at" => nil}))

      assert DTO.ResearchFact.live?(fact) == state in ~w(queued running reporting)
    end

    for bad <- [
          %{"list" => List.duplicate(fact_wire(), 6)},
          %{"list" => [fact_wire(%{"id" => 7})]},
          %{"list" => [fact_wire(%{"state" => "planning"})]},
          %{"list" => [fact_wire(%{"title" => String.duplicate("x", 201)})]},
          %{"list" => [fact_wire(%{"reported" => -1})]},
          %{"list" => [Map.delete(fact_wire(), "rounds")]},
          %{"list" => [Map.put(fact_wire(), "percent", 40)]},
          %{}
        ] do
      assert {:error, _} = DTO.Researches.decode(bad)
    end
  end

  test "a researches delta crosses the shell watch; one about a run or an entity is refused" do
    assert {:ok, %Delivery{kind: :delta, body: %Delta{kind: :researches, body: body}}} =
             event(4, %{
               "op" => "delta",
               "watch_ref" => "watch-1",
               "value" => delta_wire(%{"list" => [fact_wire()]})
             })

    assert %DTO.Researches{list: [%DTO.ResearchFact{id: "7"}]} = body

    for bad <- [
          delta_wire(%{"list" => []}, %{"entity_id" => "7"}),
          delta_wire(%{"list" => []}, %{"run_id" => @conversation}),
          delta_wire(nil)
        ],
        do: assert({:error, _} = Delta.decode(bad))
  end

  test "the shell snapshot carries them; a service without the key still opens a session" do
    assert {:ok, %Delivery{body: %DTO.ShellSnapshot{researches: nil}}} = ready(%{})

    assert {:ok, %Delivery{body: %DTO.ShellSnapshot{researches: %DTO.Researches{list: [_]}}}} =
             ready(%{"researches" => %{"list" => [fact_wire()]}})
  end

  test "the read model holds the newest list, and a snapshot without one empties it" do
    {:ok, first} = DTO.Researches.decode(%{"list" => [fact_wire()]})
    {:ok, second} = DTO.Researches.decode(%{"list" => [fact_wire(%{"reported" => 6})]})

    snapshot = %DTO.ShellSnapshot{
      counts: %DTO.Counts{},
      connection: %DTO.Connection{source_epoch: "e"},
      researches: first
    }

    assert %ReadModel{researches: []} = model = %ReadModel{}
    model = ReadModel.snapshot(model, :shell, snapshot)
    assert [%DTO.ResearchFact{reported: 5}] = model.researches

    assert {:ok, %{researches: [%{reported: 6}]} = model, [], []} =
             ReadModel.delta(model, :shell, %Delta{kind: :researches, body: second})

    # Another slot's snapshot says nothing about them.
    workspace = %DTO.WorkspaceSnapshot{
      conversation_id: @conversation,
      allowed_actions: [:send, :queue],
      runs: [],
      interactions: [],
      transcript: %DTO.TranscriptWindow{items: []},
      runs_page: %DTO.PageInfo{},
      interactions_page: %DTO.PageInfo{}
    }

    assert [%{reported: 6}] = ReadModel.snapshot(model, :workspace, workspace).researches
    assert [] == ReadModel.snapshot(model, :shell, %{snapshot | researches: nil}).researches
  end
end
