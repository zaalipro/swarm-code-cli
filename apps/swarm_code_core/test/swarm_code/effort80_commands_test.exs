defmodule SwarmCode.Effort80CommandsTest do
  use ExUnit.Case, async: true

  alias SwarmCode.Commands

  test "/effort and /worker_effort keep any valid model key as a string" do
    assert {:ok, %{action: :set_effort, target: :chat, effort: "off"}} =
             Commands.parse("/effort off", efforts: ["off", "high", "max"])

    assert {:ok, %{action: :set_effort, target: :swarm, effort: "on"}} =
             Commands.parse("/worker_effort on", swarm_efforts: ["on"])

    assert {:ok, %{action: :set_effort, target: :swarm, effort: "on", name: "worker_effort"}} =
             Commands.parse("/swarm_effort on", swarm_efforts: ["on"])

    assert {:ok, %{action: :set_effort, target: :chat, effort: "off"}} =
             Commands.parse("/effort OFF", efforts: ["off"])

    assert {:ok, %{action: :set_effort, target: :chat, effort: "xhigh"}} =
             Commands.parse("/effort xhigh", efforts: [:low, :xhigh])
  end

  test "invalid keys, keys not offered by the model, and oversized keys are refused" do
    assert {:error, %{type: :invalid_effort}} =
             Commands.parse("/effort medium", efforts: ["off", "high"])

    assert {:error, %{type: :invalid_effort}} = Commands.parse("/effort no!", efforts: ["no!"])

    long_key = String.duplicate("a", 25)

    assert {:error, %{type: :invalid_effort}} =
             Commands.parse("/effort " <> long_key, efforts: [long_key])

    assert {:error, %{type: :invalid_effort}} = Commands.parse("/effort xhigh")
  end

  test "no input becomes an atom" do
    key = "zq80-#{System.unique_integer([:positive])}"

    assert {:ok, %{action: :set_effort, target: :chat, effort: ^key}} =
             Commands.parse("/effort " <> key, efforts: [key])

    assert_raise ArgumentError, fn -> String.to_existing_atom(key) end
  end

  test "effort command usage hints match any model level" do
    assert Enum.find(Commands.catalogue(), &(&1.name == "effort")).args == "[default|<level>]"

    assert Enum.find(Commands.catalogue(), &(&1.name == "worker_effort")).args ==
             "[default|<level>]"
  end
end
