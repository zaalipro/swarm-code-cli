defmodule SwarmCode.Domain.Repo.Migrations.Wave3PerfIndexes do
  use Ecto.Migration

  # Wave 3 (#27 + #28):
  # - Drop redundant prefix index `runs_conversation_id_index`.
  # - Extend `runs_conversation_id_started_at_desc_index` (keeping its exact name,
  #   which hot_path_test and polish45a_storage_test assert) with `id DESC` so
  #   correlated latest-run seeks are ordered cleanly with no temp sort.
  # - Add `runs_started_at_desc_id_desc_index` for global newest-first run lists
  #   (`usage_rows/1` and `Workflows.RunRows.list/3`).
  # - Add sparse partial indexes covering unrestorable checkpoints, messages with
  #   attachments, recent user prompts, interrupted runs, and live nodes.
  def up do
    execute("DROP INDEX IF EXISTS runs_conversation_id_index")
    execute("DROP INDEX IF EXISTS runs_conversation_id_started_at_desc_index")

    execute(
      "CREATE INDEX IF NOT EXISTS runs_conversation_id_started_at_desc_index " <>
        "ON runs (conversation_id ASC, started_at DESC, id DESC)"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS runs_started_at_desc_id_desc_index " <>
        "ON runs (started_at DESC, id DESC)"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS checkpoints_unrestorable_node_id_index " <>
        "ON checkpoints (node_id) WHERE restorable = 0"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS messages_attachments_conversation_id_index " <>
        "ON messages (conversation_id) WHERE attachments IS NOT NULL AND attachments != '[]'"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS messages_user_recent_index " <>
        "ON messages (inserted_at DESC, position DESC) WHERE role = 'user'"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS runs_interrupted_conversation_id_index " <>
        "ON runs (conversation_id) WHERE interrupted = 1 AND status IN ('stopped', 'interrupted')"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS nodes_live_status_index " <>
        "ON nodes (status) WHERE status NOT IN ('done', 'failed', 'stopped')"
    )
  end

  def down do
    execute("DROP INDEX IF EXISTS nodes_live_status_index")
    execute("DROP INDEX IF EXISTS runs_interrupted_conversation_id_index")
    execute("DROP INDEX IF EXISTS messages_user_recent_index")
    execute("DROP INDEX IF EXISTS messages_attachments_conversation_id_index")
    execute("DROP INDEX IF EXISTS checkpoints_unrestorable_node_id_index")
    execute("DROP INDEX IF EXISTS runs_started_at_desc_id_desc_index")
    execute("DROP INDEX IF EXISTS runs_conversation_id_started_at_desc_index")

    execute(
      "CREATE INDEX IF NOT EXISTS runs_conversation_id_started_at_desc_index " <>
        "ON runs (conversation_id ASC, started_at DESC)"
    )

    execute("CREATE INDEX IF NOT EXISTS runs_conversation_id_index ON runs (conversation_id)")
  end
end
