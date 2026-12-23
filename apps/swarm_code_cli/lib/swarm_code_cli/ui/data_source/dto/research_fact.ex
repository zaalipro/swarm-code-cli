defmodule SwarmCodeCLI.UI.DataSource.DTO.ResearchFact do
  @moduledoc """
  Runs in frames: one deep research of the project (a row of
  `DTO.Researches`). `title` is its question; `round` of `rounds` is the one it
  is in (0 before the first), with the agents `planned` for it and those that
  have `reported`. `reporting` is a research whose last round ended and that
  writes its report. Times are unix milliseconds.
  """
  use SwarmCodeCLI.UI.DataSource.DTO.Schema,
    fields: [
      id: :id,
      title: {:text, 200},
      state: {:enum, [:queued, :running, :reporting, :done, :failed, :stopped]},
      round: :count,
      rounds: :count,
      planned: :count,
      reported: :count,
      started_at: {:optional, :count},
      finished_at: {:optional, :count}
    ],
    defaults: [
      id: nil,
      title: "",
      state: :queued,
      round: 0,
      rounds: 1,
      planned: 0,
      reported: 0,
      started_at: nil,
      finished_at: nil
    ]

  @doc "Whether the research is still at work."
  @spec live?(t()) :: boolean()
  def live?(%__MODULE__{state: state}), do: state in [:queued, :running, :reporting]
end
