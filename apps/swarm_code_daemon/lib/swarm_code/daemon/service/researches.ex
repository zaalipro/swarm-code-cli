defmodule SwarmCode.Daemon.Service.Researches do
  @moduledoc """
  Runs in frames: the deep researches of a project, for the shell watch (the
  `researches` delta and `ShellSnapshot.researches`).

  A research runs in a hidden conversation of its own and no column says where
  it was started, so it is a fact of the project: every live one, and those
  that ended while this backend was up (`since`). The terminal decides which of
  them belong beside the runs on screen.

  A read is two bounded queries and one for the rounds; `PersistedBackend` does
  it in owned work, never in a callback. `percent` is left out: it is partly a
  clock, and a fact that moves by itself would be sent again on every read.
  """
  alias SwarmCode.Domain.Research

  @listed 5
  @ended 20
  @title_bytes 200

  @doc """
  The newest #{@listed} researches of `project_id` that are live or ended after
  `since`, in their wire form. Without a project there are none.
  """
  @spec facts(binary() | nil, DateTime.t()) :: [map()]
  def facts(nil, _since), do: []

  def facts(project_id, %DateTime{} = since) do
    live = list(project_id, ~w(queued running), nil)
    ended = project_id |> list(~w(done failed stopped), @ended) |> Enum.filter(&after?(&1, since))

    # `list/1` puts pinned rows first.
    rows =
      (live ++ ended)
      |> Enum.sort_by(&{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id}, :desc)
      |> Enum.take(@listed)

    steps = rows |> Enum.map(& &1.id) |> Research.steps_for()
    Enum.map(rows, &fact(&1, Map.get(steps, &1.id, [])))
  end

  @doc "The body of the shell watch's `researches` delta."
  @spec body([map()]) :: map()
  def body(facts), do: %{"list" => facts}

  @doc "Whether one of `facts` is still queued, running or writing its report."
  @spec live?([map()]) :: boolean()
  def live?(facts), do: Enum.any?(facts, &(&1["state"] in ~w(queued running reporting)))

  defp list(project_id, status, limit),
    do: Research.list(project_id: project_id, project: true, status: status, limit: limit)

  defp after?(%{finished_at: %DateTime{} = at}, since), do: DateTime.after?(at, since)
  defp after?(_row, _since), do: false

  defp fact(row, steps) do
    # The length of a round only feeds `percent`; given here, `progress/3`
    # does not estimate it from the history.
    progress = Research.progress(row, steps, round_ms: 1)

    %{
      "id" => Integer.to_string(row.id),
      "title" => title(row.question),
      "state" => if(progress.phase == :reporting, do: "reporting", else: row.status),
      "round" => progress.round,
      "rounds" => progress.rounds,
      "planned" => progress.planned,
      "reported" => progress.reported,
      "started_at" => ms(row.started_at),
      "finished_at" => ms(row.finished_at)
    }
  end

  # The question on one line.
  defp title(question), do: question |> String.split() |> Enum.join(" ") |> clip()

  defp clip(text) when byte_size(text) <= @title_bytes, do: text

  defp clip(text),
    do: text |> binary_part(0, @title_bytes) |> utf8_prefix() |> String.trim_trailing()

  defp utf8_prefix(text),
    do:
      if(String.valid?(text),
        do: text,
        else: utf8_prefix(binary_part(text, 0, byte_size(text) - 1))
      )

  defp ms(%DateTime{} = at), do: max(DateTime.to_unix(at, :millisecond), 0)
  defp ms(_none), do: nil
end
