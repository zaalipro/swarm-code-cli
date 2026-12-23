defmodule SwarmCodeCLI.UI.Motion do
  @moduledoc """
  Runs in frames: the one thing on screen that moves by itself, the light in
  the bar of what works (`Projector.RunFrame.bar/3`). Pure: `ui.now` is the
  clock, and `SessionRuntime` repaints every `step_ms/0` only while `light?/1`
  holds, so a session where it does not costs what it did.
  """
  alias SwarmCodeCLI.UI.{MainView, State}

  @step_ms 250

  @doc "How long the light stays on its cells, and the repaint's interval while it moves."
  @spec step_ms() :: pos_integer()
  def step_ms, do: @step_ms

  @doc """
  Whether the light moves: an entry works, nothing covers the shell with its
  frames, the terminal has the focus and motion is not reduced.
  """
  @spec light?(State.t()) :: boolean()
  def light?(ui) do
    not ui.capabilities.reduced_motion? and ui.terminal_focus == :gained and
      ui.layers == [] and ui.settings == nil and ui.sessions == nil and ui.home == nil and
      ui.overlay == nil and
      MainView.many?(ui) and Enum.any?(MainView.entries(ui), &(&1.state == :working))
  end

  @doc "How many steps the light has taken; 0 while it stands still."
  @spec tick(State.t()) :: non_neg_integer()
  def tick(ui), do: if(light?(ui), do: div(ui.now, @step_ms), else: 0)
end
