defmodule SwarmCodeCLI.UI.DataSource.DTO.ConversationRow do
  @moduledoc """
  One session on the /sessions page. Instants are unix milliseconds, `runs` counts
  its runs, `waiting` the requests that wait for a person. `current` is the session
  this terminal shows, `held` one that another connected terminal holds.
  """
  use SwarmCodeCLI.UI.DataSource.DTO.Schema,
    fields: [
      id: :id,
      title: {:text, 480},
      # Both nil for a session without a project.
      project_id: {:optional, :id},
      project: {:text, 256},
      root_path: {:optional, {:text, 4096}},
      created_at: :count,
      updated_at: :count,
      archived_at: {:optional, :count},
      pinned: :boolean,
      scheduled: :boolean,
      runs: :count,
      live: :boolean,
      waiting: :count,
      unread: :boolean,
      current: :boolean,
      held: :boolean,
      last_prompt: {:optional, {:text, 400}}
    ],
    defaults: [
      id: nil,
      title: "",
      project_id: nil,
      project: "",
      root_path: nil,
      created_at: 0,
      updated_at: 0,
      archived_at: nil,
      pinned: false,
      scheduled: false,
      runs: 0,
      live: false,
      waiting: 0,
      unread: false,
      current: false,
      held: false,
      last_prompt: nil
    ]
end
