defmodule SwarmCode.Domain.Repo.Migrations.WorkflowRunApprovalOverride do
  use Ecto.Migration

  # Pass 79 (SAFE-1 / FLOW-1): the approval override a workflow run was
  # launched with, so a resume decides in it again. Additive only: NULL is
  # "no override, the project's mode decides", which is every existing row.
  def change do
    alter table(:workflow_runs) do
      add :approval_override, :string
    end
  end
end
