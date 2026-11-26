defmodule SwarmCode.Domain.Repo.Migrations.NodeEffort do
  use Ecto.Migration

  # Pass 80 (E5 / U8): the effort key an agent's requests carried, after the
  # model's own level list was applied. Additive only: NULL is "not recorded",
  # which is every op row and every row written before this pass.
  def change do
    alter table(:nodes) do
      add :effort, :string
    end
  end
end
