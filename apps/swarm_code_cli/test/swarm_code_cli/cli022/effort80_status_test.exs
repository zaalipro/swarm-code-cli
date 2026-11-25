defmodule SwarmCodeCLI.Cli022.Effort80StatusTest do
  @moduledoc """
  Effort review C2 (spec 80, B1): when the asked effort level is not offered
  by the model in force, the status line shows the level sent with the asked
  level marked in the warning role: `medium (xhigh not offered)`.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers

  alias SwarmCodeCLI.UI.Reducer.EffortPicker
  alias SwarmCodeCLI.UI.Theme

  defp status(state), do: state |> screen() |> List.last()

  defp chat(caps \\ []),
    do:
      fixture(:chat, {120, 30}, caps)
      |> put_workspace(chat_model: "claude-sonnet-5", effort: nil)

  test "status line marks the asked level when the model in force lacks it, in warning role" do
    state =
      chat(color_mode: :truecolor)
      |> put_workspace(
        effort: "xhigh",
        effort_effective: "medium",
        effort_source: :conversation,
        effort_not_offered: "xhigh"
      )

    line = status(state)
    assert line =~ "claude-sonnet-5 · medium (xhigh not offered)"

    {x, y} = locate(state, "medium (xhigh not offered)")
    warning = Theme.style(:warning, state.capabilities).foreground.value
    assert cell_style(plan(state), x, y).foreground == warning
  end

  test "without effort_not_offered the status line stays muted without a mark" do
    state =
      chat(color_mode: :truecolor)
      |> put_workspace(
        effort: "medium",
        effort_effective: "medium",
        effort_source: :conversation,
        effort_not_offered: nil
      )

    line = status(state)
    assert line =~ "claude-sonnet-5 · medium"
    refute line =~ "not offered"

    {x, y} = locate(state, "medium")
    muted = Theme.style(:text_muted, state.capabilities).foreground.value
    assert cell_style(plan(state), x, y).foreground == muted
  end

  test "EffortPicker.shown/2 and not_offered/2 format workspace effort facts" do
    nil_ws = %{chat() | read_model: %{chat().read_model | snapshots: %{}}}
    assert EffortPicker.not_offered(nil_ws, :chat) == nil
    assert EffortPicker.shown(nil_ws, :chat) == nil

    offered = put_workspace(chat(), effort_effective: "high", effort_not_offered: nil)
    assert EffortPicker.not_offered(offered, :chat) == nil
    assert EffortPicker.shown(offered, :chat) == "high"

    missing =
      put_workspace(chat(),
        effort_effective: "medium",
        effort_not_offered: "xhigh",
        swarm_effort_effective: "high",
        swarm_effort_not_offered: "off"
      )

    assert EffortPicker.not_offered(missing, :chat) == "xhigh"
    assert EffortPicker.shown(missing, :chat) == "medium (xhigh not offered)"
    assert EffortPicker.not_offered(missing, :swarm) == "off"
    assert EffortPicker.shown(missing, :swarm) == "high (off not offered)"
  end
end
