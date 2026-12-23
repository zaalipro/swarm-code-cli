defmodule SwarmCodeCLI.UI.DataSource.DTO.ConversationsPage do
  @moduledoc """
  A keyset page of one tab of the /sessions page. The three counts are of the whole
  tabs, whatever the search. `next_cursor` is opaque: the sort values and the id of
  the last row, so that the next page survives that row's archive or delete.
  """
  use SwarmCodeCLI.UI.DataSource.DTO.Schema,
    fields: [
      request_id: {:optional, :id},
      state: {:enum, [:ready, :error]},
      error: {:optional, :error},
      tab: {:enum, [:project, :archived, :all]},
      project: {:text, 256},
      project_id: {:optional, :id},
      current_id: {:optional, :id},
      project_count: :count,
      archived_count: :count,
      all_count: :count,
      items: {:list, {:dto, SwarmCodeCLI.UI.DataSource.DTO.ConversationRow}},
      next_cursor: {:optional, {:text, 256}}
    ],
    defaults: [
      request_id: nil,
      state: :ready,
      error: nil,
      tab: :project,
      project: "",
      project_id: nil,
      current_id: nil,
      project_count: 0,
      archived_count: 0,
      all_count: 0,
      items: [],
      next_cursor: nil
    ]
end
