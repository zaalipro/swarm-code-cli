defmodule SwarmCodeCLI.UI.DataSource.DTO.PreviewMessage do
  @moduledoc "One message in a session's preview; `cut` when only its start is here."
  use SwarmCodeCLI.UI.DataSource.DTO.Schema,
    fields: [
      role: {:enum, [:user, :assistant, :swarm, :workflow, :compact, :error, :shell]},
      text: {:text, 2_048},
      cut: :boolean,
      at: :count
    ],
    defaults: [role: :user, text: "", cut: false, at: 0]
end
