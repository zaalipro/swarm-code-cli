defmodule SwarmCodeCLI.Demo.Sessions do
  @moduledoc """
  Gallery scenes of the /sessions page (`Fixtures.sessions_state/3`): the list
  with its preview, the question before a delete, All projects, and the narrow
  form. Made-up data only.
  """
  alias SwarmCodeCLI.UI.{Capabilities, Fixtures, Size, State}
  alias SwarmCodeCLI.UI.Settings.Confirm

  @scenes [main: {118, 30}, delete: {118, 30}, all: {150, 36}, small: {60, 20}]

  @doc "The `{scene, {columns, rows}}` pairs of the gallery."
  def examples, do: @scenes

  @spec state(atom(), Size.t(), Capabilities.t()) :: State.t()
  def state(scene, %Size{} = size, %Capabilities{} = capabilities),
    do: Fixtures.sessions_state(size, capabilities, options(scene))

  defp options(:main), do: [marks: [2, 3]]
  defp options(:all), do: [tab: :all]
  defp options(:small), do: []

  defp options(:delete) do
    confirm = %Confirm{
      title: "Delete “Fix login bug”?",
      lines: [
        "5 runs, 48 messages and the saved versions of files are removed.",
        "This cannot be undone.",
        "2 agent branches that were never merged stay in the project, but ncode stops " <>
          "listing them."
      ],
      danger: "Delete",
      letter: "y"
    }

    [mode: {:confirm, %{confirm: confirm, rows: [%{id: "x"}], marked?: false, numbers: nil}}]
  end
end
