defmodule SwarmCodeCLI.UI.Settings.EditorsDrawTest do
  @moduledoc """
  Every settings row that opens an editor, opened and moved one step each
  way, still draws a valid screen. An invalid one closes the session: the
  effort row did (Enter, then ← from `Max`), because the saved value was
  drawn with a text style that does not exist.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.C75Helpers, only: [rich: 1]
  import SwarmCodeCLI.UI.C74U3Helpers

  alias SwarmCodeCLI.UI.{Pass73Helpers, Projector, Scene}
  alias SwarmCodeCLI.UI.Settings.{Nav, Sections}

  @size [columns: 140, rows: 36]

  defp valid?(state), do: state |> Projector.project() |> elem(0) |> Scene.validate() == :ok

  defp open(section, tune) do
    {state, _fake} = opened(section, state: tune.(Pass73Helpers.ready([], @size)))
    state
  end

  defp editing?(state), do: match?(%{settings: %{mode: :editing}}, state)

  for {tier, tune} <- [rich: :rich, basic: :itself] do
    test "a choice row stays drawable while its choice moves (#{tier})" do
      tune = if unquote(tune) == :rich, do: &rich/1, else: & &1

      opened =
        for %{id: section} <- Sections.all(),
            state = open(section, tune),
            row <- Nav.rows(state),
            editing = state |> press(row.id, :enter) |> elem(0),
            editing?(editing) do
          for step <- [:left, :right], reduce: editing do
            state ->
              state = state |> verb(step) |> elem(0)
              assert valid?(state), "#{section} #{row.id}: #{step} draws an invalid screen"
              state
          end

          row.id
        end

      assert "key:efforts.default" in opened
    end
  end
end
