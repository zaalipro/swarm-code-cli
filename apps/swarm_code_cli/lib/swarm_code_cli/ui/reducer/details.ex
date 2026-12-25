defmodule SwarmCodeCLI.UI.Reducer.Details do
  @moduledoc false
  alias SwarmCodeCLI.UI.{ReadModel, State}
  alias SwarmCodeCLI.UI.Reducer.Watch
  alias SwarmCodeCLI.UI.DataSource.{Request, DTO}

  def open(state, run_id, ref_id) do
    ref =
      DTO.Details.find(
        Map.values(state.read_model.transcript) ++ Map.values(state.read_model.interactions),
        run_id,
        ref_id
      )

    if ref && length(state.layers) < 32 do
      # A message without a run is read as the conversation's: the inspector watches runs.
      {slot, {state, effects}} =
        if runless?(state, run_id, ref_id),
          do: {:workspace, {state, []}},
          else: {:inspector, Watch.open(state, :inspector, :run, run_id)}

      detail = %{
        slot: slot,
        run_id: run_id,
        ref: ref,
        window: nil,
        status: :idle,
        request_id: nil,
        error: nil,
        history: [],
        requested_offset: 0,
        direction: :next,
        line: 0
      }

      context = %{focus: state.focus, hidden_focus: state.hidden_focus}

      state = %{
        state
        | detail: detail,
          layers: [{:detail, run_id, ref_id} | state.layers],
          layer_contexts: [context | state.layer_contexts],
          hidden_focus: state.focus,
          focus: "detail"
      }

      {state, queried} = request(state, 0, :next)
      {state, effects ++ queried}
    else
      {state, []}
    end
  end

  defp runless?(state, run_id, ref_id) do
    model = state.read_model

    state.watches.workspace.scope != nil and not Map.has_key?(model.runs, run_id) and
      Enum.any?(Map.values(model.transcript), fn item ->
        ReadModel.runless?(model, item) and
          DTO.Details.find([item], run_id, ref_id) != nil
      end)
  end

  @doc "The buttons the window has besides Cancel: `previous`, and `next` (or a retry)."
  @spec buttons(map() | nil) :: [String.t()]
  def buttons(%{status: :error}), do: ["next"]

  def buttons(%{status: :idle} = detail) do
    more? = detail.window != nil and detail.window.next_offset != nil
    if(detail.history != [], do: ["previous"], else: []) ++ if(more?, do: ["next"], else: [])
  end

  def buttons(_loading), do: []

  @doc "A move past the end or the start of the part shown, after one that did not come too."
  def move(%{detail: %{status: :error} = detail} = state, direction)
      when direction != detail.direction do
    case page(%{state | detail: %{detail | status: :idle}}, direction) do
      {_no_such_part, []} -> {state, []}
      moved -> moved
    end
  end

  def move(state, direction), do: page(state, direction)

  @doc "The next part or the one before; after an error the part that did not come."
  def page(%{detail: nil} = state, _), do: {state, []}

  def page(state, direction) do
    detail = state.detail

    offset =
      cond do
        detail.status == :loading -> nil
        detail.status == :error -> detail.requested_offset
        direction == :previous -> List.first(detail.history)
        detail.window -> detail.window.next_offset
        true -> nil
      end

    direction = if detail.status == :error, do: detail.direction, else: direction
    if is_integer(offset), do: request(state, offset, direction), else: {state, []}
  end

  def response(%{detail: nil} = state, _, _), do: {state, []}

  def response(state, request, %DTO.DetailWindow{} = window) do
    detail = state.detail
    {:query_detail, ref, offset, bytes} = request.kind

    cond do
      detail.request_id != request.request_id or
          state.watches[detail.slot].scope != request.scope ->
        {state, []}

      window.state == :error ->
        # Its words stand there: after the part shown, or before it.
        line = if detail.window && detail.direction != :previous, do: :last, else: 0
        detail = %{detail | status: :error, request_id: nil, error: window.error, line: line}
        {%{state | detail: detail, requests: Map.delete(state.requests, request.request_id)}, []}

      # The first page says how long the text is: a call's size is known before the
      # text to read is made of it, and that has other bytes.
      is_nil(window.detail_ref) or window.detail_ref.id != ref or
        (detail.window != nil and window.detail_ref.total_bytes != detail.ref.total_bytes) or
        window.offset != offset or byte_size(window.text) > bytes ->
        {state, []}

      true ->
        history =
          cond do
            detail.direction == :previous ->
              Enum.drop(detail.history, 1)

            detail.window && detail.window.offset != window.offset ->
              [detail.window.offset | Enum.take(detail.history, 31)]

            true ->
              detail.history
          end

        detail = %{
          detail
          | status: :idle,
            request_id: nil,
            error: nil,
            ref: window.detail_ref,
            window: window,
            history: history,
            # Read back into, a part is read from its end.
            line: if(detail.direction == :previous, do: :last, else: 0)
        }

        {%{state | detail: detail, requests: Map.delete(state.requests, request.request_id)}, []}
    end
  end

  def response(state, _, _), do: {state, []}

  defp request(state, offset, direction) do
    watch = state.watches[state.detail.slot]
    {id, state} = State.next_id(state, :detail)

    request = %Request{
      request_id: id,
      kind: {:query_detail, state.detail.ref.id, offset, 16_384},
      scope: watch.scope,
      generation: watch.generation,
      origin: {:query, :detail},
      deadline: state.now + state.deadline_ms,
      expected_response: :detail_window
    }

    detail = %{
      state.detail
      | status: :loading,
        request_id: id,
        requested_offset: offset,
        direction: direction,
        error: nil
    }

    {%{state | detail: detail, requests: Map.put(state.requests, id, request)},
     [{:query, request}]}
  end
end
