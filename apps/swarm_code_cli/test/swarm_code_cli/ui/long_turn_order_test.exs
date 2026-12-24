defmodule SwarmCodeCLI.UI.LongTurnOrderTest do
  @moduledoc """
  The newest page of a long turn begins with its question and its answer, which are older
  than the steps between them and the rest of the page. Those steps take their place in time
  once they are read, from an older page or from the opened run's own watch.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.UI.MainViewHelpers
  import SwarmCodeCLI.UI.Pass73Helpers, only: [snapshot: 2]

  alias SwarmCodeCLI.UI.{ReadModel, Reducer}
  alias SwarmCodeCLI.UI.DataSource.{Delivery, DTO, Request}
  alias SwarmCodeCLI.UI.Projector.Workspace.Turns

  @question 1
  @answer 2

  defp row(run, @question = n), do: row(run, n, role: :user, text: "the question")
  defp row(run, @answer = n), do: row(run, n, role: :assistant, text: "the answer")
  defp row(run, n), do: row(run, n, role: :tool, kind: :tool, text: "ok")

  defp row(run, n, fields), do: item(id(run, n), run, 0, [created_sequence: n] ++ fields)

  defp id(run, n), do: "#{run}-#{n}"
  defp ids(run, numbers), do: Enum.map(numbers, &id(run, &1))

  defp window(run, numbers, fields \\ []),
    do: struct!(%DTO.TranscriptWindow{items: Enum.map(numbers, &row(run, &1))}, fields)

  defp hold(state, slot, body),
    do: %{state | read_model: ReadModel.snapshot(state.read_model, slot, body)}

  test "an older page of the turn stands under its question" do
    newest = window("chat", [@question, @answer, 6, 7], before_cursor: id("chat", 6))
    state = open([run("chat", :chat, 1)], snapshot: %{transcript: newest})
    {state, [{:query, %Request{} = request}]} = Reducer.update(state, {:scroll, "main", :first})
    assert {:query, :transcript, "chat-6", :before, _, _} = request.kind

    older = window("chat", [4, 5], request_id: request.request_id, before_cursor: id("chat", 4))

    {state, _} =
      Reducer.update(
        state,
        {:data,
         %Delivery{
           kind: :response,
           request_id: request.request_id,
           watch_ref: nil,
           scope: request.scope,
           generation: request.generation,
           revision: nil,
           sequence: nil,
           body: older
         }}
      )

    assert Turns.order(state) == ids("chat", [@question, @answer, 4, 5, 6, 7])
  end

  test "an opened run's rows and the conversation's are one row of steps" do
    runs = [run("chat", :chat, 1), run("s", :swarm, 2)]
    {state, _} = Reducer.update(open(runs), {:main_view, {:open, {:run, "s"}}})
    items = window("s", [@question, @answer, 4, 5, 6]).items ++ [row("chat", 3)]

    state =
      state
      |> hold(:workspace, snapshot(runs, %{transcript: %DTO.TranscriptWindow{items: items}}))
      |> hold(:inspector, %DTO.RunDetailSnapshot{
        transcript: window("s", [@question, @answer, 6, 7])
      })

    assert Turns.order(state) ==
             ids("s", [@question, @answer, 4, 5, 6, 7]) ++ ids("chat", [3])
  end
end
