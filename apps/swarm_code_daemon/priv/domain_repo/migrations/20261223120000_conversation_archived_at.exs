defmodule SwarmCode.Domain.Repo.Migrations.ConversationArchivedAt do
  use Ecto.Migration

  # Pass 91: when the user put a session away, or null while it is in the lists. Additive: no
  # row changes. The index holds the archived rows only, for the archived list and its count.
  def change do
    alter table(:conversations) do
      add :archived_at, :utc_datetime_usec
    end

    create index(:conversations, [:archived_at], where: "archived_at IS NOT NULL")
  end
end
