defmodule SwarmCode.Domain.Scheduled.Run do
  @moduledoc """
  One occurrence of a scheduled task: a time the scheduler started it, or left out.

  A time that was left out because an earlier run of the task still went on has a status of its
  own for what that run did (`skip_reason/1`); a plain `skipped` came too late to be started.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @skip_reasons %{
    "skipped_running" => "an earlier run was still working",
    "skipped_waiting" => "an earlier run was waiting for you",
    "skipped_paused" => "an earlier run was paused"
  }
  @busy_skips Map.keys(@skip_reasons)

  # Sakana task 8: a scheduled workflow that pauses or asks the user is not
  # running any more, but it is not finished either — the row mirrors the
  # engine run instead of claiming "running" for ever.
  @statuses ~w(claimed running paused waiting_user done failed skipped) ++ @busy_skips

  schema "scheduled_runs" do
    field(:run_id, :binary_id)
    field(:scheduled_for, :utc_datetime)
    field(:started_at, :utc_datetime_usec)
    field(:status, :string, default: "running")

    belongs_to(:task, SwarmCode.Domain.Scheduled.Task)
    belongs_to(:conversation, SwarmCode.Domain.Conversations.Conversation)

    timestamps(type: :utc_datetime_usec)
  end

  def statuses, do: @statuses

  @doc "The statuses of a time that was left out because an earlier run still went on."
  @spec busy_skips() :: [String.t()]
  def busy_skips, do: @busy_skips

  @doc "Whether the time was left out, for whatever reason."
  @spec skipped?(String.t()) :: boolean()
  def skipped?(status), do: status == "skipped" or status in @busy_skips

  @doc "Why the time was left out, in words; nil for a plain `skipped` and every other status."
  @spec skip_reason(String.t()) :: String.t() | nil
  def skip_reason(status), do: @skip_reasons[status]

  @fields ~w(task_id conversation_id run_id scheduled_for started_at status)a

  def changeset(run, attrs) do
    run
    |> cast(attrs, @fields)
    |> validate_required([:task_id, :scheduled_for, :status])
    |> validate_inclusion(:status, @statuses)
  end
end
