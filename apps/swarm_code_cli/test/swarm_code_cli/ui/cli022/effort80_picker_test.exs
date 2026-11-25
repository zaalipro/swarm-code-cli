defmodule SwarmCodeCLI.UI.Cli022.Effort80PickerTest do
  @moduledoc """
  Effort review C2 and C1 (spec 80, B2): when a stored or default level is not
  offered by the model in force, the effort picker and `/effort` dropdown mark
  and explain the level sent (`medium · xhigh not offered`, `default · medium
  (off not offered)`), and `off`/`on` show `No thinking` and `Thinking on`.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.UI.Pass73Helpers

  alias SwarmCodeCLI.Cli020EHelpers
  alias SwarmCodeCLI.UI.{Capabilities, Input, Projector, Reducer, Size, SlashPalette}
  alias SwarmCodeCLI.UI.Reducer.EffortPicker

  defp leveled(fields, caps \\ []) do
    size = %Size{columns: 150, rows: 40}

    init_opts =
      if caps == [], do: [], else: [capabilities: struct!(%Capabilities{size: size}, caps)]

    state = ready([], init: init_opts)

    workspace =
      Map.merge(
        state.read_model.snapshots.workspace,
        Map.new(
          [
            effort_levels: ~w(low medium high max),
            effort: "high",
            swarm_effort_levels: ~w(low high),
            swarm_effort: nil
          ] ++ fields
        )
      )

    %{
      state
      | read_model: %{
          state.read_model
          | snapshots: Map.put(state.read_model.snapshots, :workspace, workspace)
        }
    }
  end

  defp base(fields) do
    leveled(
      [
        effort_levels: ~w(low medium high max),
        effort: "medium",
        approval_mode: :auto
      ] ++ fields
    )
  end

  defp focused(state), do: Projector.Dialog.project(state, :wide).focused_control_id

  defp sent(effects),
    do: for(%{kind: {:dispatch, :send, text, :main, []}} <- requests(effects), do: text)

  test "picker opens on the sent row and marks an unoffered stored level with in use" do
    fields = [
      effort_levels: ~w(low medium high max),
      effort: "xhigh",
      effort_effective: "medium",
      effort_not_offered: "xhigh"
    ]

    {state, []} = Reducer.update(leveled(fields), {:slash_local, {:effort, :chat}})
    assert focused(state) == "effort-medium"
    assert Cli020EHelpers.screen_text(state) =~ "medium · xhigh not offered"

    {color_state, []} =
      Reducer.update(leveled(fields, color_mode: :truecolor), {:slash_local, {:effort, :chat}})

    color_text = Cli020EHelpers.screen_text(color_state)
    assert color_text =~ ~r/medium\s+· xhigh not offered/
    assert color_text =~ "in use"

    {_closed, effects} =
      Reducer.update(state, {:effort_pick, EffortPicker.selected(state, :chat)})

    assert sent(effects) == ["/effort medium"]
  end

  test "picker default row shows not offered without NCODE_EFFORT when env level is missing" do
    state =
      leveled(
        effort: nil,
        effort_effective: "medium",
        effort_source: :env,
        effort_not_offered: "off"
      )

    {state, []} = Reducer.update(state, {:slash_local, {:effort, :chat}})
    text = Cli020EHelpers.screen_text(state)
    assert text =~ "default · medium (off not offered)"
    refute text =~ "NCODE_EFFORT"
  end

  test "dropdown marks the sent row and selects it when the stored level is not offered" do
    state =
      type(
        base(effort: "xhigh", effort_effective: "medium", effort_not_offered: "xhigh"),
        "/effort "
      )

    current = for %{current?: true} = e <- SlashPalette.entries(state), do: e
    assert Enum.map(current, & &1.value) == ["medium"]
    assert hd(current).desc == "Balanced · xhigh not offered"
    assert SlashPalette.selected(state).value == "medium"

    {_next, effects} = press(state, Input.key(:enter))
    assert sent(effects) == ["/effort medium"]
  end

  test "dropdown default row shows shown/2 with env and global defaults" do
    env_state =
      type(
        base(
          effort: nil,
          effort_effective: "medium",
          effort_source: :env,
          effort_not_offered: "off"
        ),
        "/effort "
      )

    assert %{desc: "Follow NCODE_EFFORT · medium (off not offered)"} =
             Enum.find(SlashPalette.entries(env_state), &(&1.value == "default"))

    default_state =
      type(
        base(
          swarm_effort: nil,
          swarm_effort_levels: ~w(low medium high),
          swarm_effort_effective: "medium",
          swarm_effort_source: :default,
          swarm_effort_not_offered: "off"
        ),
        "/worker_effort "
      )

    assert %{desc: "Follow the global default · medium (off not offered)"} =
             Enum.find(SlashPalette.entries(default_state), &(&1.value == "default"))
  end

  test "dropdown describes off and on thinking levels" do
    state = type(base(effort_levels: ~w(off on)), "/effort ")
    by_value = Map.new(SlashPalette.entries(state), &{&1.value, &1.desc})
    assert by_value["off"] == "No thinking"
    assert by_value["on"] == "Thinking on"
  end

  test "Enter on /eff and /worker_eff in the slash palette opens the effort picker instead of completing" do
    {chat_state, chat_effects} = base([]) |> type("/eff") |> press(Input.key(:enter))
    assert [{:effort_picker, :chat} | _] = chat_state.layers
    assert text(chat_state) == ""
    assert requests(chat_effects) == []

    {worker_state, worker_effects} =
      base([]) |> type("/worker_eff") |> press(Input.key(:enter))

    assert [{:effort_picker, :swarm} | _] = worker_state.layers
    assert text(worker_state) == ""
    assert requests(worker_effects) == []
  end
end
