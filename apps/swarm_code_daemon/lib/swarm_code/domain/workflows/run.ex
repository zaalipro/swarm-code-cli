defmodule SwarmCode.Domain.Workflows.Run do
  @moduledoc """
  The workflow half of a run row (`runs` with `kind: "workflow"`): the frozen
  script and args, the budget, the current phase, the pause/gate state and the
  result (spec 09 §1.1).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:run_id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  schema "workflow_runs" do
    field(:conversation_id, :binary_id)
    field(:definition_name, :string)
    field(:scope, :string)
    field(:display_name, :string)
    field(:source, :string)
    field(:args, :map, default: %{})
    field(:budget, :integer)
    field(:max_live, :integer)
    field(:agents_admitted, :integer, default: 0)
    field(:phases, {:array, :string}, default: [])
    field(:phase_details, :map, default: %{})
    field(:phase, :string)
    field(:pause_kind, :string)
    field(:pause_message, :string)
    field(:gate_question, :string)
    field(:gate_options, {:array, :string}, default: [])
    field(:result, :string)
    field(:logs, {:array, :map}, default: [])
    field(:created_by, :string, default: "user")
    field(:auto_continue, :boolean, default: false)
    field(:launch_message_id, :binary_id)

    # pass 79 (SAFE-1 / FLOW-1): the approval override the run was launched
    # with (`read_only | auto | full_access`; nil: none, the project's mode
    # decides). Written once, at insert, by `Workflows.launch/1` through
    # `put_approval_override/2`, which takes only an insert changeset (a loaded
    # row raises). Never cast: it is not in `@fields`, so no update (the
    # Runner, a control, a LiveView) can set or widen it.
    field(:approval_override, :string)

    # pass74 (spec 74) BUGS-58: set by `Workflows.retry_failed/1` on the struct
    # handed to the Runner (never cast, never stored): the lowest journal seq
    # the retry deleted. A call at or after it whose fingerprint changed —
    # because a retried result now feeds it — is re-run instead of failing the
    # run with a journal mismatch.
    field(:retry_from_seq, :integer, virtual: true)

    timestamps(type: :utc_datetime_usec)
  end

  @fields ~w(run_id conversation_id definition_name scope display_name source args budget
             max_live agents_admitted phases phase_details phase pause_kind pause_message
             gate_question gate_options result logs created_by auto_continue
             launch_message_id)a

  def changeset(run, attrs) do
    run
    |> cast(attrs, @fields)
    |> validate_required([:run_id, :display_name, :source, :budget, :max_live])
    |> validate_number(:budget, greater_than_or_equal_to: 1, less_than_or_equal_to: 1024)
    |> validate_number(:max_live, greater_than_or_equal_to: 1, less_than_or_equal_to: 64)
  end

  @approval_overrides ~w(read_only auto full_access)

  @doc """
  pass 79: puts the launch's approval override on an insert changeset. Only
  `Workflows.insert_run/2` calls it, with the mode `Workflows.launch/1`
  checked (`Engine.check_approval_mode/2`); nil leaves the column NULL.

  A mode is accepted only on a changeset of a row not yet inserted
  (`__meta__.state == :built`): on a row loaded from the database it raises
  `FunctionClauseError`, so no caller can set or widen a stored override.
  """
  @spec put_approval_override(Ecto.Changeset.t(), String.t() | nil) :: Ecto.Changeset.t()
  def put_approval_override(changeset, nil), do: changeset

  def put_approval_override(
        %Ecto.Changeset{data: %{__meta__: %Ecto.Schema.Metadata{state: :built}}} = changeset,
        mode
      ) do
    changeset
    |> put_change(:approval_override, mode)
    |> validate_inclusion(:approval_override, @approval_overrides)
  end
end
