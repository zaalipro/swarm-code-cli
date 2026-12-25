defmodule SwarmCodeCLI.UI.Reducer.Pages do
  @moduledoc false
  alias SwarmCodeCLI.UI.Projector.Workspace.Turns
  alias SwarmCodeCLI.UI.Reducer.Details
  alias SwarmCodeCLI.UI.{State, Scroll, ScrollMetrics, PageState}
  alias SwarmCodeCLI.UI.DataSource.Request

  @page_size 200

  # pass73 T9: the most rows a wheel may push the side panel's view down.
  @panel_scroll_max 500

  # The help sheet is the one bare-atom layer with a body longer than a screen.
  def scroll(%{layers: [:help | _]} = state, "dialog", operation),
    do: scroll_dialog(state, operation)

  # pass75 interview: the question note pages the same way (14.9).
  def scroll(%{layers: [{kind, _} | _]} = state, "dialog", operation)
      when kind in [:approval, :command_report, :question],
      do: scroll_dialog(state, operation)

  # The window of a long text (a call, an output, a diff), by the wheel and by the keys.
  # It holds one part of the text at a time: a move on from the end of a part opens the
  # next one, and a move back from its start the one read before it.
  def scroll(%{layers: [{:detail, _, _} | _]} = state, region, operation)
      when region in ["detail", "dialog"] do
    dialog =
      SwarmCodeCLI.UI.Projector.Dialog.project(
        state,
        SwarmCodeCLI.UI.Layout.classify(state.size)
      )

    case dialog do
      %{body_visible_range: {first, last}, body_total_count: total} ->
        height = max(1, last - first)
        maximum = max(0, total - height)

        line =
          case operation do
            {:line, count} -> first + count
            {:half_page, count} -> first + max(1, div(height, 2)) * count
            {:page, count} -> first + height * count
            :first -> 0
            :last -> maximum
            _ -> first
          end

        cond do
          state.detail == nil -> {state, []}
          first == maximum and line > maximum -> Details.move(state, :next)
          first == 0 and line < 0 -> Details.move(state, :previous)
          true -> {put_in(state.detail[:line], line |> min(maximum) |> max(0)), []}
        end

      _ ->
        {state, []}
    end
  end

  # pass73 T9: the wheel over the side panel. The panel folds to fit its
  # height; only when even its most folded shape is cut does an offset show
  # more (`state.panel_scroll`, rows skipped, clamped by the panel when drawn).
  def scroll(state, "panel", {:line, count}) do
    offset = Map.get(state, :panel_scroll, 0) + count
    {Map.put(state, :panel_scroll, offset |> min(@panel_scroll_max) |> max(0)), []}
  end

  def scroll(state, "panel", operation) when operation in [:first, :follow],
    do: {Map.put(state, :panel_scroll, 0), []}

  # The navigator is not one of them. A session restored onto the deleted region
  # still carries `scrolls.navigator` and `selection["navigator"]`, and scrolling
  # a region that is drawn nowhere must leave both exactly as they were rather
  # than measure them against main's viewport and page the shell in behind them.
  def scroll(state, region, operation) when region in ["main", "inspector"] do
    key = region_key(region)
    slot = slot(state, key)
    ids = ScrollMetrics.order(state, key, slot)
    before = Map.get(state.scrolls, key, %Scroll{})
    height_for = ScrollMetrics.height_fun(state, key)
    page_height = max(1, ScrollMetrics.content_height(state, key))

    scroll =
      before
      |> Scroll.apply(operation, ids, page_height, height_for)
      |> refollow(operation, ids, page_height, height_for, Map.get(state.pages, slot), before)

    state = %{state | scrolls: Map.put(state.scrolls, key, scroll)}

    direction = direction(operation)

    if direction && edge?(scroll, operation, ids, direction, height_for),
      do: request(state, slot, direction),
      else: {state, []}
  end

  def scroll(state, _, _), do: {state, []}

  # pass70 Q1: paging down (PgDn, Ctrl-D) onto the last screen of the
  # conversation follows the stream again. Before, PgDn kept the anchor at the top of the view, so
  # a third press left one line on screen above a blank page, and a prompt
  # sent from there was drawn below the bottom edge. Only when the loaded
  # window is the newest one (no page after it) is its end the real end.
  #
  # pass73 G1 (QA Q1-03): a line move down does the same once the
  # conversation is longer than a page (or it was following already). The
  # wheel's notches past the bottom moved the anchor below the last screen,
  # where the view cannot follow, and the next notches up only paid that
  # back; wheeling to the bottom also left new output unfollowed. Over a
  # conversation that fits one page a line move from a detached view keeps
  # its exact anchor, as before.
  defp refollow(
         %Scroll{follow?: false, anchor: {id, line, _}} = scroll,
         {kind, delta},
         ids,
         height,
         height_for,
         page,
         before
       )
       when kind in [:page, :half_page, :line] and delta > 0 do
    newest? = page == nil or Map.get(page, :after_cursor) == nil

    moves? =
      kind != :line or before.follow? or
        lines_below(ids, List.first(ids), 0, height_for, height) > height

    if newest? and moves? and lines_below(ids, id, line, height_for, height) <= height,
      do: Scroll.apply(scroll, :follow, ids),
      else: scroll
  end

  defp refollow(scroll, _operation, _ids, _height, _height_for, _page, _before), do: scroll

  # The rows from the anchor's row to the end, counted only until they pass
  # `limit`, so a long conversation is never measured in full.
  defp lines_below(ids, id, line, height_for, limit) do
    ids
    |> Enum.drop_while(&(&1 != id))
    |> Enum.reduce_while({0, true}, fn item, {sum, first?} ->
      rows = max(0, height_for.(item)) - if(first?, do: line, else: 0)
      sum = sum + max(rows, 0)
      if sum > limit, do: {:halt, {sum, false}}, else: {:cont, {sum, false}}
    end)
    |> elem(0)
  end

  defp scroll_dialog(state, operation) do
    # The dialog already measures its wrapped body and sticky footer. Use that
    # same viewport so paging can reach every argument without changing focus
    # to an approving action. pass75 interview: paging the note keeps its
    # focus, which answers nothing by itself.
    state =
      if match?([{:question, _} | _], state.layers),
        do: state,
        else: %{state | focus: "cancel"}

    dialog =
      SwarmCodeCLI.UI.Projector.Dialog.project(state, SwarmCodeCLI.UI.Layout.classify(state.size))

    {first, last} = dialog.body_visible_range
    height = max(1, last - first)
    maximum = max(0, dialog.body_total_count - height)

    target =
      case operation do
        {:line, count} -> first + count
        {:half_page, count} -> first + max(1, div(height, 2)) * count
        {:page, count} -> first + height * count
        :first -> 0
        :last -> maximum
        _ -> first
      end

    selection = Map.put(state.selection, "dialog_scroll", min(maximum, max(0, target)))
    {%{state | selection: selection}, []}
  end

  def move(state, direction) do
    region = region_key(state.focus)
    slot = slot(state, region)
    key = Atom.to_string(region)
    current = Map.get(state.selection, key)
    ids = state |> ScrollMetrics.order(region, slot) |> drawn(state, region, current)
    index = Enum.find_index(ids, &(&1 == current)) || -1

    target =
      case direction do
        :first -> 0
        :last -> length(ids) - 1
        :next -> index + 1
        :previous -> index - 1
      end

    selection = Enum.at(ids, max(0, min(length(ids) - 1, target)))
    state = %{state | selection: Map.put(state.selection, key, selection)}

    scroll =
      case direction do
        :last ->
          Scroll.apply(Map.get(state.scrolls, region, %Scroll{}), :last, ids)

        _ ->
          %{
            Map.get(state.scrolls, region, %Scroll{})
            | follow?: false,
              anchor: if(selection, do: {selection, 0, :top}, else: nil)
          }
      end

    state = %{state | scrolls: Map.put(state.scrolls, region, scroll)}

    if direction in [:first, :last] or target < 0 or target >= length(ids),
      do: request(state, slot, if(direction in [:previous, :first], do: :before, else: :after)),
      else: {state, []}
  end

  # pass71 F13 (review R11): select mode stepped through the read model's
  # order, so `j`/`k` landed on items that draw nothing until selected (a
  # silent thought, a worker's calls under a folded lane). The main
  # transcript's stops are the items that draw a row unselected, plus the
  # current one.
  defp drawn(ids, state, :main, current) do
    unselected = %{state | selection: Map.delete(state.selection, "main")}
    height_for = ScrollMetrics.height_fun(unselected, :main)
    Enum.filter(ids, &(&1 == current or height_for.(&1) > 0))
  end

  defp drawn(ids, _state, _region, _current), do: ids

  # Runs in frames: with fewer tool calls shown (`State.tool_calls`) the
  # selected one can lose its row, when the level changes or when it ends. The
  # selection goes to a row of its group, else to the nearest one drawn. The view
  # stays, but where it stood on the lost row.
  def keep_drawn(%{focus: "main", layers: [], tool_calls: level} = state, before)
      when level != :verbose do
    id = Map.get(state.selection, "main")

    with true <- drawing(state) != drawing(before),
         %{kind: :tool} <- Map.get(state.read_model.transcript, id),
         height_for = ScrollMetrics.height_fun(state, :main),
         0 <- height_for.(id),
         other when other != nil <-
           Enum.find(Turns.group_rows(state, id), &(height_for.(&1) > 0)) ||
             nearest(state, id, height_for) do
      scroll =
        case Map.get(state.scrolls, :main, %Scroll{}) do
          %{follow?: false, anchor: {^id, _, _}} = scroll ->
            %{scroll | anchor: {other, 0, :top}}

          scroll ->
            scroll
        end

      %{
        state
        | selection: Map.put(state.selection, "main", other),
          scrolls: Map.put(state.scrolls, :main, scroll)
      }
    else
      _ -> state
    end
  end

  def keep_drawn(state, _before), do: state

  # What decides which rows are drawn and which one is selected.
  defp drawing(state),
    do:
      {state.read_model.transcript, state.expansions, state.tool_calls, state.focus, state.layers,
       state.selection}

  defp nearest(state, id, height_for) do
    ids = ScrollMetrics.order(state, :main, slot(state, :main))
    at = Enum.find_index(ids, &(&1 == id))

    ids
    |> Enum.with_index()
    |> Enum.sort_by(fn {_id, index} -> abs(index - (at || 0)) end)
    |> Enum.find_value(fn {other, _index} -> if height_for.(other) > 0, do: other end)
  end

  def request(state, slot, direction) do
    page = Map.get(state.pages, slot, %PageState{})
    watch = state.watches[slot]
    cursor = Map.fetch!(page, if(direction == :before, do: :before_cursor, else: :after_cursor))

    cond do
      watch.status == :error ->
        SwarmCodeCLI.UI.Reducer.Watch.retry(state, slot)

      watch.status != :ready or
          page.status in [:loading_before, :loading_after, :closed, :resyncing] ->
        {state, []}

      is_nil(cursor) and page.status != :error ->
        {state, []}

      # Without room for a page of the conversation's older rows, its answer would be
      # dropped for a fresh snapshot of the newest ones, and the view with it: what is
      # loaded stays.
      slot == :workspace and direction == :before and
          not SwarmCodeCLI.UI.ReadModel.room?(state.read_model, @page_size) ->
        {state, []}

      true ->
        {id, state} = State.next_id(state, :page)
        query_kind = if slot == :workspace, do: :transcript, else: slot

        request = %Request{
          request_id: id,
          kind: {:query, query_kind, cursor, direction, @page_size, 1_048_576},
          scope: watch.scope,
          generation: watch.generation,
          origin: {:query, query_kind},
          deadline: state.now + state.deadline_ms,
          expected_response: Request.query_response(query_kind)
        }

        page = %{
          page
          | status: if(direction == :before, do: :loading_before, else: :loading_after),
            request_id: id,
            direction: direction,
            error: nil
        }

        {%{
           state
           | pages: Map.put(state.pages, slot, page),
             requests: Map.put(state.requests, id, request)
         }, [{:query, request}]}
    end
  end

  def response(state, request, body) do
    slot =
      Enum.find([:shell, :workspace, :activity, :inspector], fn slot ->
        state.watches[slot].scope == request.scope and
          match?(%PageState{request_id: id} when id == request.request_id, state.pages[slot])
      end)

    if slot && expected?(request.expected_response, body) do
      old = hydrate(Map.get(state.read_model.snapshots, slot), state.read_model, slot)
      body = merge_page(old, body, state.pages[slot].direction)
      candidate = SwarmCodeCLI.UI.Reducer.Watch.install_snapshot(state, slot, body)

      candidate =
        if candidate.pages[slot].status == :error do
          page = %{
            state.pages[slot]
            | status: :error,
              request_id: nil,
              error: candidate.pages[slot].error
          }

          %{state | pages: Map.put(state.pages, slot, page)}
        else
          candidate
        end

      if SwarmCodeCLI.UI.ReadModel.bounded?(candidate.read_model) do
        {%{candidate | requests: Map.delete(candidate.requests, request.request_id)}, []}
      else
        SwarmCodeCLI.UI.Reducer.Watch.resync(
          %{state | requests: Map.delete(state.requests, request.request_id)},
          slot,
          :unbounded
        )
      end
    else
      {state, []}
    end
  end

  # A page brings rows of the transcript only. Everything else the slot covers is as it is
  # by now, not as its last snapshot had it: a run that started since would be gone, and an
  # approval that was answered would wait again.
  defp hydrate(%{transcript: %{} = transcript} = body, model, slot) do
    held = Map.get(model.coverage, slot, %{})

    facts =
      for {field, ids} <- held, field != :transcript, Map.has_key?(body, field), into: %{} do
        table = Map.fetch!(model, field)
        {field, for(id <- ids, row = table[id], do: row)}
      end

    body |> Map.merge(facts) |> Map.put(:transcript, hydrate(transcript, model, slot))
  end

  defp hydrate(%SwarmCodeCLI.UI.DataSource.DTO.TranscriptWindow{} = body, model, slot),
    do: %{
      body
      | items:
          Enum.map(
            Map.get(model.order, slot, []),
            &SwarmCodeCLI.UI.ReadModel.transcript_item(model, &1)
          )
          |> Enum.reject(&is_nil/1)
    }

  defp hydrate(%SwarmCodeCLI.UI.DataSource.DTO.ActivitySnapshot{} = body, model, slot),
    do: %{body | items: SwarmCodeCLI.UI.ReadModel.items(model, slot)}

  defp hydrate(%SwarmCodeCLI.UI.DataSource.DTO.ShellSnapshot{} = body, model, slot),
    do: %{body | runs: SwarmCodeCLI.UI.ReadModel.items(model, slot)}

  defp hydrate(body, _, _), do: body
  defp expected?(:shell_snapshot, %SwarmCodeCLI.UI.DataSource.DTO.ShellSnapshot{}), do: true

  defp expected?(:workspace_snapshot, %SwarmCodeCLI.UI.DataSource.DTO.WorkspaceSnapshot{}),
    do: true

  defp expected?(:workspace_snapshot, %SwarmCodeCLI.UI.DataSource.DTO.RunDetailSnapshot{}),
    do: true

  defp expected?(:transcript_window, %SwarmCodeCLI.UI.DataSource.DTO.TranscriptWindow{}), do: true
  defp expected?(:activity_snapshot, %SwarmCodeCLI.UI.DataSource.DTO.ActivitySnapshot{}), do: true

  defp expected?(:run_detail_snapshot, %SwarmCodeCLI.UI.DataSource.DTO.RunDetailSnapshot{}),
    do: true

  defp expected?(
         :pending_interactions,
         %SwarmCodeCLI.UI.DataSource.DTO.PendingInteractionWindow{}
       ),
       do: true

  defp expected?(_, _), do: false

  defp merge_page(
         %{transcript: %{} = transcript} = old,
         %SwarmCodeCLI.UI.DataSource.DTO.TranscriptWindow{} = page,
         direction
       ) do
    %{old | transcript: merge_page(transcript, page, direction)}
  end

  defp merge_page(%module{} = old, %module{} = page, direction) do
    field =
      if Map.has_key?(page, :items),
        do: :items,
        else: if(Map.has_key?(page, :runs), do: :runs, else: nil)

    if field do
      previous = Map.fetch!(old, field)
      incoming = Map.fetch!(page, field)
      rows = if direction == :before, do: incoming ++ previous, else: previous ++ incoming

      best =
        Enum.reduce(previous ++ incoming, %{}, fn row, acc ->
          Map.update(acc, row.id, row, fn existing ->
            if replaces?(row, existing), do: row, else: existing
          end)
        end)

      rows =
        rows |> Enum.uniq_by(& &1.id) |> Enum.map(&Map.fetch!(best, &1.id)) |> in_time(module)

      page
      |> Map.put(field, rows)
      |> Map.put(
        if(direction == :before, do: :after_cursor, else: :before_cursor),
        Map.get(old, if(direction == :before, do: :after_cursor, else: :before_cursor))
      )
    else
      page
    end
  end

  defp merge_page(_, page, _), do: page

  # The words of a message that is being written come over the watch, in order. A page can
  # have some that still wait there, and has only the start of a long text, so the row on
  # hand stays. (A node's row has the node's id: nothing is written into it.)
  defp replaces?(%SwarmCodeCLI.UI.DataSource.DTO.TranscriptItem{state: state} = row, _held)
       when row.id != row.node_id and
              state not in [:done, :failed, :stopped, :interrupted, :superseded],
       do: false

  defp replaces?(row, held), do: row_revision(row) > row_revision(held)

  # The newest page of a long turn begins with its question and its answer, so the steps
  # of an older page belong under them, not over them.
  defp in_time(rows, SwarmCodeCLI.UI.DataSource.DTO.TranscriptWindow),
    do: Enum.sort_by(rows, & &1.created_sequence)

  defp in_time(rows, _module), do: rows

  def slot(state, :main), do: if(state.destination == :activity, do: :activity, else: :workspace)
  def slot(_, :inspector), do: :inspector
  def slot(_, :navigator), do: :shell
  defp region_key("navigator"), do: :navigator
  defp region_key("inspector"), do: :inspector
  defp region_key(_), do: :main
  defp row_revision(row), do: Map.get(row, :revision, Map.get(row, :expected_revision, 0))
  defp direction(operation) when operation in [:last, :follow], do: :after
  defp direction(:first), do: :before
  defp direction({_, amount}) when amount < 0, do: :before
  defp direction({_, amount}) when amount > 0, do: :after
  defp direction(_), do: nil
  defp edge?(_, operation, _, _, _) when operation in [:first, :last, :follow], do: true

  defp edge?(scroll, _, ids, direction, height_for) do
    case scroll.anchor do
      nil ->
        true

      {id, line, _} ->
        if direction == :before,
          do: id == List.first(ids) and line == 0,
          else: id == List.last(ids) and line >= height_for.(id) - 1
    end
  end
end
