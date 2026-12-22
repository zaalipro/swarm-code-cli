defmodule SwarmCodeCLI.UI.DataSource.DTO.WorkspaceMetadata do
  @moduledoc "Saved conversation mode and model metadata for the workspace header."
  use SwarmCodeCLI.UI.DataSource.DTO.Schema,
    wire_defaults: [
      project: nil,
      models: [],
      approval_mode: nil,
      trusted: nil,
      chat_provider: nil,
      chat_provider_usable: nil,
      context_used: nil,
      context_window: nil,
      cost_usd: nil,
      title: nil,
      queued: 0,
      queued_texts: [],
      git_branch: nil,
      git_dirty: nil,
      effort_levels: [],
      swarm_effort_levels: [],
      validator_model: nil,
      desktop_running: false,
      queued_count: 0,
      queue_paused: false,
      queue_revision: nil,
      staged_images: 0,
      effort_effective: nil,
      effort_source: nil,
      effort_not_offered: nil,
      swarm_effort_effective: nil,
      swarm_effort_source: nil,
      swarm_effort_not_offered: nil,
      scheduled_effort_default: nil,
      scheduled_effort_levels: [],
      local_zone: nil,
      slash_extras: %{"custom" => [], "workflows" => []}
    ],
    fields: [
      conversation_id: :id,
      mode: {:enum, [:build, :plan, :ultra, :workflow, :consensus]},
      project: {:optional, {:text, 200}},
      chat_model: {:optional, :text},
      swarm_model: {:optional, :text},
      effort: {:optional, :text},
      swarm_effort: {:optional, :text},
      # pass74 S1-11 (R5): the service sends up to 400 models.
      models: {:list, {:dto, SwarmCodeCLI.UI.DataSource.DTO.ModelOption}, 400},
      # pass70 C1 (see WorkspaceSnapshot): project approval mode and trust,
      # the chat model's provider, the context gauge, the conversation's
      # spend and title.
      approval_mode: {:optional, {:enum, [:read_only, :auto, :full_access]}},
      trusted: {:optional, :boolean},
      chat_provider: {:optional, {:text, 200}},
      # pass74 S1-11 (D11): whether that provider can answer (a key, or a
      # private-host base URL); false with no provider; nil when not known.
      chat_provider_usable: {:optional, :boolean},
      context_used: {:optional, :count},
      context_window: {:optional, :count},
      cost_usd: {:optional, :float},
      title: {:optional, {:text, 256}},
      # pass71 S5: prompts of this conversation queued behind its live turn.
      queued: :count,
      # pass73 T3/T8: what waits there, oldest first (at most 20, 2 KB each).
      queued_texts: {:list, {:text, 2048}},
      # cli020 C22: the project's Git branch and how many paths changed (nil
      # outside a repository or when Git did not answer in 2 s).
      git_branch: {:optional, {:text, 80}},
      git_dirty: {:optional, :count},
      # cli020 C17: the levels /effort and /swarm_effort accept here, and the
      # validator model (the main model when the conversation names none).
      effort_levels: {:list, {:text, 32}, 16},
      swarm_effort_levels: {:list, {:text, 32}, 16},
      validator_model: {:optional, {:text, 256}},
      # cli020 C4: the ncode app is open on the same database.
      desktop_running: :boolean,
      # cli020 C1: the queue count (0.2.0 name), whether a user stop paused it, and the revision queue.edit compares (16 hex).
      queued_count: :count,
      queue_paused: :boolean,
      queue_revision: {:optional, {:text, 16}},
      # Runs in frames: images attached to the next message for the assistant.
      staged_images: :count,
      # cli022 F4: the level each slot sends (`effort`/`swarm_effort`
      # are the conversation's own, nil while it follows a default) and where
      # the asked level came from: the conversation, this session's NCODE_EFFORT (chat
      # only) or Settings' default.
      effort_effective: {:optional, {:text, 32}},
      effort_source: {:optional, {:enum, [:conversation, :env, :default]}},
      # Effort review C2: the asked level when the model in force lacks it
      # (`effort_effective` is then the model's default).
      effort_not_offered: {:optional, {:text, 32}},
      swarm_effort_effective: {:optional, {:text, 32}},
      swarm_effort_source: {:optional, {:enum, [:conversation, :env, :default]}},
      swarm_effort_not_offered: {:optional, {:text, 32}},
      # cli022 int (F1): Settings' scheduled effort and the Mac's zone, the
      # defaults a new scheduled task shows.
      scheduled_effort_default: {:optional, {:text, 32}},
      # Effort review C9: the levels a new scheduled task's model offers.
      scheduled_effort_levels: {:list, {:text, 32}, 16},
      local_zone: {:optional, {:text, 64}},
      # C-FEAT-1/8: the project's custom commands and workflows, for the `/`
      # popup and /help (an older daemon sends none).
      slash_extras: {:dto, SwarmCodeCLI.UI.DataSource.DTO.SlashExtras}
    ],
    defaults: [
      conversation_id: nil,
      mode: :build,
      project: nil,
      chat_model: nil,
      swarm_model: nil,
      effort: nil,
      swarm_effort: nil,
      models: [],
      approval_mode: nil,
      trusted: nil,
      chat_provider: nil,
      chat_provider_usable: nil,
      context_used: nil,
      context_window: nil,
      cost_usd: nil,
      title: nil,
      queued: 0,
      queued_texts: [],
      git_branch: nil,
      git_dirty: nil,
      effort_levels: [],
      swarm_effort_levels: [],
      validator_model: nil,
      desktop_running: false,
      queued_count: 0,
      queue_paused: false,
      queue_revision: nil,
      staged_images: 0,
      effort_effective: nil,
      effort_source: nil,
      effort_not_offered: nil,
      swarm_effort_effective: nil,
      swarm_effort_source: nil,
      swarm_effort_not_offered: nil,
      scheduled_effort_default: nil,
      scheduled_effort_levels: [],
      local_zone: nil,
      slash_extras: %SwarmCodeCLI.UI.DataSource.DTO.SlashExtras{}
    ]
end
