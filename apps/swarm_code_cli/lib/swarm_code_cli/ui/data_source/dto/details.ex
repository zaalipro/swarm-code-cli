defmodule SwarmCodeCLI.UI.DataSource.DTO.Details do
  @moduledoc false
  alias SwarmCodeCLI.UI.DataSource.DTO

  def refs(%DTO.TranscriptItem{} = item),
    do: Enum.reject([item.detail_ref, item.reasoning_detail_ref], &is_nil/1)

  def refs(%DTO.PendingInteraction{approval: %DTO.Approval{arguments_detail_ref: ref}}),
    do: if(ref, do: [ref], else: [])

  def refs(_), do: []

  # The longest text the service opens.
  @opened 4_000_000

  @doc "Why the text of `ref` did not open, in words."
  def failure(%{code: :stale_revision}, _ref),
    do: "This call no longer waits for an answer: it was answered, or its run ended."

  def failure(%{code: :capacity_exceeded}, %{total_bytes: total}) when total > @opened,
    do: "This is #{Float.round(total / 1_048_576, 1)} MB, too large to open here."

  def failure(%{code: :capacity_exceeded}, _ref),
    do: "This is too large to open here, or ncode is busy."

  def failure(_error, _ref), do: "This could not be loaded; try again."

  def find(items, run_id, ref_id) do
    Enum.find_value(items, fn item ->
      if item.run_id == run_id, do: Enum.find(refs(item), &(&1.id == ref_id))
    end)
  end
end
