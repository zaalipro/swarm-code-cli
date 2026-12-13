defmodule SwarmCodeCLI.UI.DataSource.Pass89aHeadlessWireTest do
  @moduledoc """
  pass 89a (lane headless), the client half on the wire:

  - E33: a source opened for `ncode -p` (`dispatch_queue: false`) marks each
    send `"queue" => false`, and only sends; every other source sends no key.
  - E36: a run summary decodes with or without `continues_run_id` and
    `compaction` (the service sends them only when set), and a run never
    continues itself.
  """
  use ExUnit.Case, async: true
  alias SwarmCode.Protocol.{Scope, ServiceRequest}
  alias SwarmCodeCLI.TestSupport.HiveWire
  alias SwarmCodeCLI.UI.DataSource.{Daemon, DTO, Request}
  alias SwarmCodeCLI.UI.DataSource.Daemon.Codec

  @conversation "22222222-2222-4222-8222-222222222222"
  @other "77777777-7777-4777-8777-777777777777"
  @nonce String.duplicate("A", 43)
  @wire "11111111-1111-4111-8111-111111111111"
  @scope %Scope{kind: :conversation, id: @conversation, generation: 2}

  defp dispatch(action),
    do: %Request{
      request_id: "local-1",
      kind: {:dispatch, action, "hello", :main, []},
      scope: @scope,
      generation: 2,
      origin: {:draft, {@conversation, :main}},
      deadline: 5_000,
      expected_response: :outcome
    }

  defp body(request, opts) do
    assert {:ok, message} = Codec.request(request, @wire, @nonce, 0, opts)
    assert {:ok, %ServiceRequest{}} = ServiceRequest.decode(message.body, @scope)
    message.body
  end

  describe "E33: dispatch_queue" do
    test "false marks a send queue false; an explicit queue request keeps no key" do
      assert body(dispatch(:send), dispatch_queue: false)["queue"] == false
      refute Map.has_key?(body(dispatch(:queue), dispatch_queue: false), "queue")
    end

    test "every other source sends no key" do
      refute Map.has_key?(body(dispatch(:send), []), "queue")
      refute Map.has_key?(body(dispatch(:send), dispatch_queue: true), "queue")
      assert {:ok, message} = Codec.request(dispatch(:send), @wire, @nonce, 0)
      refute Map.has_key?(message.body, "queue")
    end

    test "the source takes a boolean dispatch_queue and nothing else" do
      path = "/tmp/pass89a-wire-#{System.unique_integer([:positive])}.sock"
      base = [socket_path: path, nonce: @nonce, source_epoch: @conversation]

      assert :sys.get_state(start_supervised!({Daemon, base})).dispatch_queue == true

      for value <- [true, false] do
        spec = %{
          id: {:source, value},
          start: {Daemon, :start_link, [base ++ [dispatch_queue: value]]}
        }

        assert :sys.get_state(start_supervised!(spec)).dispatch_queue == value
      end

      spec = %{id: :bad, start: {Daemon, :start_link, [base ++ [dispatch_queue: "no"]]}}
      assert {:error, _} = start_supervised(spec)
    end
  end

  describe "E36: the chain facts of a run summary" do
    test "absent, they default; present, they decode" do
      assert {:ok, %DTO.RunSummary{continues_run_id: nil, compaction: false}} =
               DTO.RunSummary.decode(HiveWire.run_summary())

      assert {:ok, %DTO.RunSummary{continues_run_id: @other, compaction: false}} =
               DTO.RunSummary.decode(Map.put(HiveWire.run_summary(), "continues_run_id", @other))

      assert {:ok, %DTO.RunSummary{compaction: true}} =
               DTO.RunSummary.decode(Map.put(HiveWire.run_summary(), "compaction", true))
    end

    test "a run never continues itself, and the facts are typed" do
      wire = HiveWire.run_summary()

      assert {:error, :invalid_dto} =
               DTO.RunSummary.decode(Map.put(wire, "continues_run_id", wire["id"]))

      assert {:error, :invalid_dto} =
               DTO.RunSummary.decode(Map.put(wire, "continues_run_id", "not an id\n"))

      assert {:error, :invalid_dto} = DTO.RunSummary.decode(Map.put(wire, "compaction", "yes"))
    end
  end
end
