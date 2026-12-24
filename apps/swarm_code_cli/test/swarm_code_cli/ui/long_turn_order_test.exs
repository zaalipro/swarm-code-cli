defmodule SwarmCodeCLI.UI.LongTurnOrderTest do
  @moduledoc """
  The newest page of a long turn begins with its question and its answer, which are older
  than the steps between them and the rest of the page. Those steps take their place in time
  once they are read, from an older page or from the opened run's own watch. An older page
  changes nothing but the rows of the transcript, and none whose words are still coming, and
  is only asked for while there is room.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.UI.MainViewHelpers
  import SwarmCodeCLI.UI.Pass73Helpers, only: [snapshot: 2]

  alias SwarmCodeCLI.UI.{ReadModel, Reducer}
  alias SwarmCodeCLI.UI.DataSource.{Delivery, Delta, DTO, Request}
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

    state = answer(state, request, window("chat", [4, 5], before_cursor: id("chat", 4)))
    assert Turns.order(state) == ids("chat", [@question, @answer, 4, 5, 6, 7])

    # The oldest rows are read with the two messages in their place: they are there once.
    {state, [{:query, %Request{} = request}]} = Reducer.update(state, {:scroll, "main", :first})
    assert {:query, :transcript, "chat-4", :before, _, _} = request.kind
    state = answer(state, request, window("chat", [@question, @answer, 3]))
    assert Turns.order(state) == ids("chat", [@question, @answer, 3, 4, 5, 6, 7])
    assert {_, []} = Reducer.update(state, {:scroll, "main", :first})
  end

  defp answer(state, request, page) do
    delivery = %Delivery{
      kind: :response,
      request_id: request.request_id,
      watch_ref: nil,
      scope: request.scope,
      generation: request.generation,
      revision: nil,
      sequence: nil,
      body: %{page | request_id: request.request_id}
    }

    {state, _} = Reducer.update(state, {:data, delivery})
    state
  end

  defp delta(state, kind, id, body, fields \\ []) do
    watch = state.watches.workspace

    delta = %Delta{
      sequence: watch.sequence + 1,
      revision: watch.revision + 1,
      kind: kind,
      entity_id: id,
      run_id: if(kind == :run_update, do: id, else: "chat"),
      conversation_id: "c",
      body: body
    }

    delta = struct!(delta, fields)

    delivery = %Delivery{
      kind: :delta,
      watch_ref: watch.watch_ref,
      request_id: nil,
      scope: watch.scope,
      generation: watch.generation,
      revision: delta.revision,
      sequence: delta.sequence,
      body: delta
    }

    {state, _} = Reducer.update(state, {:data, delivery})
    state
  end

  test "what came and went since the snapshot is as it was when an older page arrives" do
    newest = window("chat", [@question, @answer, 6, 7], before_cursor: id("chat", 6))
    asked = approval("asked")

    state =
      [run("chat", :chat, 1)]
      |> open(snapshot: %{transcript: newest, interactions: [asked]})
      |> delta(:run_update, "later", run("later", :chat, 9))
      |> delta(:interaction_remove, "asked", nil)
      |> delta(:interaction_upsert, "waits", approval("waits"))
      |> delta(:agent_update, "a1", agent("a1", "chat", 1))

    facts = &{Map.keys(&1.runs), Map.keys(&1.interactions), Map.keys(&1.agents)}
    assert facts.(state.read_model) == {["chat", "later"], ["waits"], ["a1"]}

    {state, [{:query, request}]} = Reducer.update(state, {:scroll, "main", :first})
    state = answer(state, request, window("chat", [4, 5]))
    assert id("chat", 4) in Turns.order(state)
    assert facts.(state.read_model) == {["chat", "later"], ["waits"], ["a1"]}
  end

  defp approval(id) do
    %DTO.PendingInteraction{
      id: id,
      run_id: "chat",
      node_id: id,
      conversation_id: "c",
      kind: :approval,
      expected_revision: 1,
      allowed_actions: [:approve, :deny],
      approval: %DTO.Approval{
        tool: "run_command",
        permission: :execute,
        arguments_preview: "mix test"
      }
    }
  end

  # The answer as a page of the service has it at `revision`: the start of a long one.
  defp written(text, revision, state \\ :running) do
    row("chat", @answer,
      role: :assistant,
      state: state,
      text: binary_part(text, 0, min(byte_size(text), 8_192)),
      revision: revision
    )
  end

  defp write(state, text, revision),
    do:
      delta(state, :stream_append, id("chat", @answer), nil,
        channel: :text,
        attempt_id: "a",
        text: text,
        revision: revision
      )

  defp answer_text(state),
    do: ReadModel.transcript_item(state.read_model, id("chat", @answer)).text

  test "an answer being written keeps its words when an older page has it too" do
    # The second is longer than a page shows of it.
    for start <- ["one ", String.duplicate("one ", 5_000)] do
      items = [row("chat", @question), written("", 10), row("chat", 6), row("chat", 7)]
      newest = %DTO.TranscriptWindow{items: items, before_cursor: id("chat", 6)}
      state = open([run("chat", :chat, 1)], snapshot: %{transcript: newest})
      state = write(state, start, 11)

      # The service is ahead by the words that wait for the terminal, and joins the next.
      {state, [{:query, request}]} = Reducer.update(state, {:scroll, "main", :first})
      items = [row("chat", @question), written(start <> "two three ", 13), row("chat", 4)]
      older = %DTO.TranscriptWindow{items: items, before_cursor: id("chat", 4)}
      state = state |> answer(request, older) |> write("two three four ", 14)

      assert id("chat", 4) in Turns.order(state)
      assert answer_text(state) == start <> "two three four "

      # Once the turn has ended nothing more is written, and the newer row is the answer.
      {state, [{:query, request}]} = Reducer.update(state, {:scroll, "main", :first})
      page = %DTO.TranscriptWindow{items: [written("all of it", 15, :done), row("chat", 3)]}
      assert state |> answer(request, page) |> answer_text() == "all of it"
    end
  end

  test "older rows are asked for while there is room for a page of them" do
    newest = window("chat", Enum.to_list(601..800), before_cursor: id("chat", 601))
    state = open([run("chat", :chat, 1)], snapshot: %{transcript: newest})
    {state, [{:query, request}]} = Reducer.update(state, {:scroll, "main", :first})
    older = window("chat", Enum.to_list(401..600), before_cursor: id("chat", 401))
    state = answer(state, request, older)
    assert Turns.order(state) == ids("chat", Enum.to_list(401..800))

    # Another page would take the place of these: the view stays where it is.
    {state, effects} = Reducer.update(state, {:scroll, "main", :first})
    assert effects == []
    assert state.watches.workspace.status == :ready
    assert Turns.order(state) == ids("chat", Enum.to_list(401..800))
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
