defmodule SwarmCodeCLI.UI.DataSource.DTO.ConversationPreview do
  @moduledoc """
  What the /sessions page shows of a session that is not open: its totals and its
  newest messages, oldest of them first. `cost_usd` is nil when no run has a price,
  `branches` counts agent branches that were never merged.
  """
  use SwarmCodeCLI.UI.DataSource.DTO.Schema,
    fields: [
      request_id: {:optional, :id},
      state: {:enum, [:ready, :error]},
      error: {:optional, :error},
      id: {:optional, :id},
      title: {:text, 480},
      project: {:text, 256},
      created_at: :count,
      updated_at: :count,
      runs: :count,
      messages: :count,
      tokens: :count,
      cost_usd: {:optional, :float},
      branches: :count,
      items: {:list, {:dto, SwarmCodeCLI.UI.DataSource.DTO.PreviewMessage}, 12}
    ],
    defaults: [
      request_id: nil,
      state: :ready,
      error: nil,
      id: nil,
      title: "",
      project: "",
      created_at: 0,
      updated_at: 0,
      runs: 0,
      messages: 0,
      tokens: 0,
      cost_usd: nil,
      branches: 0,
      items: []
    ]
end
