defmodule SwarmCodeCLI.UI.DataSource.DTO.Researches do
  @moduledoc """
  Runs in frames: the project's deep researches, the body of the shell watch's
  `researches` delta and the optional `researches` of its snapshot: the newest
  five that are live or ended since the service started, newest first. They
  run in conversations of their own, so nothing else on the wire names them.
  """
  use SwarmCodeCLI.UI.DataSource.DTO.Schema,
    fields: [list: {:list, {:dto, SwarmCodeCLI.UI.DataSource.DTO.ResearchFact}, 5}],
    defaults: [list: []]
end
