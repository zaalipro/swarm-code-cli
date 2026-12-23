defmodule SwarmCodeCLI.UI.Projector.SceneBudgetTest do
  @moduledoc """
  rel F3 / ux F2: a long conversation in a big terminal overflowed the paint
  budget and the draw error closed the session. Every demo conversation, with
  and without the run palette and the dashboard over it, must project into a
  scene that Paint admits at every size a terminal can be.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.UI.MainViewHelpers

  alias SwarmCodeCLI.Demo.Conversation
  alias SwarmCodeCLI.UI.{Capabilities, Paint, Projector, Size}
  alias SwarmCodeCLI.UI.Paint.{Budget, Options}

  @sizes [{250, 70}, {160, 45}, {120, 36}, {90, 30}, {80, 24}, {500, 200}]
  @layers [[], [{:run_palette, "p"}], [{:runs_dashboard, "d"}], [:help]]

  for scene <- [:long, :failed_workflow, :swarm, :approval] do
    test "#{scene} paints at every size, under every overlay" do
      for {columns, rows} <- @sizes, layers <- @layers, tier <- [:measured, :rich] do
        size = %Size{columns: columns, rows: rows}
        caps = %Capabilities{size: size, color_mode: :truecolor, glyph_tier: tier}
        state = Conversation.state(unquote(scene), size, caps)
        state = %{state | layers: layers, focus: if(layers == [], do: "composer", else: "query")}
        {scene, _table} = Projector.project(state)

        assert {:ok, _plan} =
                 Paint.build(scene, %Options{color_mode: :truecolor, glyph_tier: tier}),
               "#{columns}x#{rows} #{inspect(layers)} #{tier}"
      end
    end
  end

  # Runs in frames: 20 live runs with six agents each, and one with 30.
  defp many_runs(size, tier) do
    runs =
      for n <- 1..20,
          do: run("r#{n}", if(n == 1, do: :chat, else: :swarm), n, calls([1, 2, 3, 4, 5, 6, 7]))

    agents =
      for n <- 1..20, k <- 1..if(n == 2, do: 30, else: 6) do
        fields = [title: "Reader #{k}", now: "reading the scheduler", said: "It looks right."]
        agent("r#{n}-#{k}", "r#{n}", k, fields ++ calls([3, 2, 1, 3, 2, 1]))
      end

    code = "It is **here**:\n\n```elixir\ndef run(queue), do: {:ok, queue}\n```"

    items =
      for k <- 1..30, kind <- [:tool, :words] do
        if kind == :tool,
          do: call("item-#{k}", "r2", "r2-#{k}", 100 - k, "read lib/part_#{k}.ex"),
          else: words("words-#{k}", "r2", "r2-#{k}", 100 - k, code)
      end

    state = runs |> open(agents: agents, columns: size.columns, rows: size.rows)
    caps = %{state.capabilities | color_mode: :truecolor, glyph_tier: tier}
    put_items(%{state | capabilities: caps}, items)
  end

  for {name, view} <- [
        {"All runs with 20 entries", :runs},
        {"an opened swarm of 30 agents", {:entry, {:run, "r2"}}}
      ] do
    test "#{name} paints at every size, under every overlay" do
      for {columns, rows} <- @sizes, layers <- @layers, tier <- [:measured, :rich] do
        state = many_runs(%Size{columns: columns, rows: rows}, tier)
        view = unquote(Macro.escape(view))
        focus = if(layers == [], do: "composer", else: "query")

        {scene, _table} =
          Projector.project(%{state | main_view: view, layers: layers, focus: focus})

        assert {:ok, _plan} =
                 Paint.build(scene, %Options{color_mode: :truecolor, glyph_tier: tier}),
               "#{columns}x#{rows} #{inspect(layers)} #{tier}"
      end
    end
  end

  test "the node ceiling grows with the terminal and keeps its floor" do
    assert Budget.node_limit(0, 0) == Budget.limits().nodes
    assert Budget.node_limit(250, 70) > Budget.node_limit(160, 45)
    assert Budget.node_limit(160, 45) > Budget.node_limit(80, 24)
  end
end
