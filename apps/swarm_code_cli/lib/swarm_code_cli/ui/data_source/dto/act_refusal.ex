defmodule SwarmCodeCLI.UI.DataSource.DTO.ActRefusal do
  @moduledoc "A session an act of the /sessions page left as it was, and why."
  use SwarmCodeCLI.UI.DataSource.DTO.Schema,
    fields: [
      id: :id,
      reason: {:enum, [:running, :queued, :held, :open, :gone, :failed]}
    ],
    defaults: [id: nil, reason: :failed]
end
