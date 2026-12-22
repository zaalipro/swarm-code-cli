defmodule SwarmCodeCLI.UI.Projector.AgentFrames do
  @moduledoc """
  An opened swarm or workflow, agent by agent: what was asked and what its
  lead did, as the transcript has them, then one frame per agent with the
  agent's words and tool calls, by phase where the phases say whose is whose,
  and how the run ended. Pure.

  Every block is one row or a group of rows. The rows of the transcript are
  `Turns`'; a frame puts them between its edges.
  """
  alias SwarmCodeCLI.UI.{MainView, SafeText, State}
  alias SwarmCodeCLI.UI.Projector.{AllRuns, FrameList, RunFrame}
  alias SwarmCodeCLI.UI.Projector.Panel.{Draw, Model}
  alias SwarmCodeCLI.UI.Projector.Workspace.Turns
  alias SwarmCodeCLI.UI.Scene.Block

  # So much of an agent's name that its columns and its time always fit.
  @name_cells 22
  @time_cells 9

  @doc "The rows of the opened entry on a `width` by `height` screen, at the state's offset."
  @spec content(State.t(), pos_integer(), non_neg_integer()) :: [Block.VirtualList.t()]
  def content(state, width, height) do
    blocks = blocks(state, width)
    offset = offset(state, FrameList.layout(blocks), height)
    rows = FrameList.window(blocks, offset, height, width - 1, state)
    [%Block.VirtualList{total_count: length(rows), first_index: 0, items: rows}]
  end

  @doc """
  The first row on screen: the state's, unless the message just sent would not
  be there. The rows above it are still arriving, and the message itself comes
  only once its run has it.
  """
  @spec offset(State.t(), FrameList.layout(), non_neg_integer()) :: non_neg_integer()
  def offset(%{runs_message: nil} = state, _layout, _height), do: state.runs_offset

  def offset(%{runs_message: run_id} = state, layout, height),
    do: FrameList.keep_visible(state.runs_offset, layout, {:message, run_id}, height)

  @doc """
  The opened entry on a screen of `width` cells: a block per agent and what
  stands around them. The last message of a run is `{:message, run_id}`.
  """
  @spec blocks(State.t(), pos_integer()) :: [FrameList.block()]
  def blocks(state, width) do
    # The last column stays free, as in the transcript.
    width = width - 1
    entry = MainView.opened(state)
    agents = MainView.agents(state, entry)
    runs = Enum.map(entry.runs, &{&1, Turns.split_items(state, &1.id)})
    {_run, {own, items}} = List.last(runs)
    ctx = Turns.own_context(state, entry.run.id, own, entry.name)

    # One blank row between what belongs together.
    (above(entry, runs, state, width) ++
       agent_groups(entry, agents, items, state, width) ++
       [ending(entry, agents, ctx, state, width)])
    |> Enum.reject(&(&1 == []))
    |> Enum.intersperse([line([], width, state)])
    |> Enum.concat()
  end

  # ------------------------------------------------- what the run did itself

  # The request and the rows of each run of the entry that are no sub-agent's.
  defp above(entry, [{first, {asked, _items}} | _] = runs, state, width) do
    request =
      if Enum.any?(asked, &(&1.role == :user and &1.target_kind != :steer)),
        do: [],
        else: Turns.request_rows(entry.request, first.started_at, state, width + 1)

    own =
      for {run, {items, _theirs}} <- runs do
        ctx = Turns.own_context(state, run.id, items, entry.name)
        ending = if run.id == entry.run.id, do: [], else: Turns.footer_rows(ctx, state, width + 1)
        {before, message, rest} = around_message(ctx.items)
        rows = &Turns.own_rows(&1, ctx, state, width + 1)

        transcript(
          [
            {nil, rows.(before)},
            {{:message, run.id}, rows.(message)},
            {nil, rows.(rest) ++ ending}
          ],
          width,
          state
        )
      end

    nothing? = Enum.all?(runs, fn {_run, loaded} -> loaded == {[], %{}} end)

    [older(entry, state, width), transcript([{nil, request}], width, state)] ++
      own ++ [if(nothing? and MainView.loading?(state), do: loading(width, state), else: [])]
  end

  defp older(%{run: %{id: id}}, state, width) do
    with %{scope: %{id: ^id}} <- Map.get(state.watches, :inspector),
         %{before_cursor: cursor} when cursor != nil <- Map.get(state.pages, :inspector) do
      text = "Older messages: Enter on an agent shows all of it."
      [line([{" " <> text, :text_muted}], width, state)]
    else
      _ -> []
    end
  end

  defp loading(width, state),
    do: [line([{" " <> Turns.loading_text(state), :text_muted}], width, state)]

  # The last message of a run's own items, and what stands before and after it.
  defp around_message(items) do
    case items |> Enum.reverse() |> Enum.split_while(&(&1.role != :user)) do
      {_, []} -> {items, [], []}
      {rest, [message | before]} -> {Enum.reverse(before), [message], Enum.reverse(rest)}
    end
  end

  # Rows of the transcript, in blocks. Which ones start with a blank row is its
  # matter, not this list's.
  defp transcript([], _width, _state), do: []

  defp transcript([{key, rows} | others], width, state) do
    case Enum.drop_while(rows, &(&1.segs == [])) do
      [] ->
        transcript(others, width, state)

      rows ->
        for {key, [_ | _] = rows} <- [{key, rows} | others], do: block(key, rows, width, state)
    end
  end

  defp block(key, rows, width, state),
    do: {key, length(rows), fn -> Enum.map(rows, &whole(&1, width, state)) end}

  defp whole(row, width, state) do
    spans = Turns.render_spans(row, width + 1, state)
    used = Enum.sum_by(spans, &Draw.cells(SafeText.value(&1.text), state))
    %Block.RichText{spans: spans ++ Draw.row([], [], width - used, state, margin: 0).spans}
  end

  defp line(segments, width, state),
    do: {nil, 1, fn -> [Draw.row(segments, [], width, state)] end}

  # ------------------------------------------------------------- the agents

  defp agent_groups(entry, agents, items, state, width) do
    selected = MainView.selected_agent(state)

    if stopped_alike?(entry, agents) do
      [stopped(entry, agents, selected, state, width)]
    else
      Enum.flat_map(phases(entry, agents, state, width), fn {heading, own} ->
        [first | others] = Enum.map(own, &agent(&1, items, entry, selected, state, width))

        if AllRuns.frames?(width),
          do: [heading ++ [first] | Enum.map(others, &[&1])],
          else: [heading ++ [first | others]]
      end)
    end
  end

  # A workflow's phases head their agents where the counts say whose is whose.
  defp phases(%{kind: :workflow, run: %{phases: [_ | _] = phases}} = entry, agents, state, width) do
    case MainView.phase_agents(phases, agents) do
      nil ->
        [{[], agents}]

      placed ->
        for {{phase, [_ | _] = own}, part} <- Enum.zip(placed, MainView.parts(state, entry)) do
          count = "  #{length(own)} #{if length(own) == 1, do: "agent", else: "agents"}"
          name = {" " <> phase.name, :text_primary, [:bold]}
          mark = AllRuns.phase_mark(phase, part, state)
          {[line([mark, name, {count, :text_muted}], width, state)], own}
        end
    end
  end

  defp phases(_entry, agents, _state, _width), do: [{[], agents}]

  defp agent(agent, items, entry, selected, state, width) do
    {token, color, words, words_role} = AllRuns.agent_words(agent, entry.role, state)
    mark = Draw.g(token, state)
    selected? = agent.id == selected.id

    if AllRuns.frames?(width) do
      inner = width - 4
      body = body(agent, Map.get(items, agent.id, []), inner, state)

      draw = fn ->
        RunFrame.frame(
          %{
            width: width,
            kind_role: entry.role,
            chip: mark <> " " <> Draw.elide(agent.display, @name_cells, state),
            head: [{words, words_role}],
            right: right(agent, inner, entry.role, state),
            body: Enum.map(body, &drawn(&1, inner, state)),
            selected?: selected?,
            hint?: true
          },
          state
        )
      end

      # The title and the bottom.
      {agent.id, length(body) + 2, draw}
    else
      edge = if selected?, do: Draw.g(:frame_sel, state), else: " "

      left = [
        {edge <> " ", {:tone, entry.role, :full}},
        {mark <> " ", color},
        {agent.display, {:tone, entry.role, :full}, [:bold]},
        {"  " <> words, words_role}
      ]

      {agent.id, 1, fn -> [Draw.row(left, [], width, state, margin: 0)] end}
    end
  end

  # Its tool calls on the clock all runs share, and its time.
  defp right(agent, inner, role, state) do
    time = if agent.elapsed, do: RunFrame.time_text(agent.elapsed), else: ""

    agent
    |> AllRuns.agent_calls(inner, role, state)
    |> Enum.drop_while(fn {text, _role} -> String.trim(text) == "" end)
    |> case do
      [] -> [{String.trim(time), :text_muted}]
      calls -> calls ++ [{String.pad_leading(time, @time_cells), :text_muted}]
    end
  end

  # What it said and called; the last it said, while none of its words is loaded.
  defp body(agent, items, inner, state) do
    said =
      if Enum.any?(items, &Turns.words?/1),
        do: nil,
        else: Model.present(agent.said) || agent.finding

    rows = if said, do: said |> AllRuns.words() |> Draw.wrap(inner, 3, state), else: []

    Enum.map(rows, &{[{&1, :text_primary}], []}) ++ Turns.agent_rows(state, items, inner + 1)
  end

  defp drawn(%{segs: _} = row, inner, state),
    do: {:spans, Turns.render_spans(row, inner + 1, state)}

  defp drawn(row, _inner, _state), do: row

  # --------------------------------------------------- when nothing went well

  # Every agent failed on the same: one frame each would say it over and over.
  defp stopped_alike?(entry, agents) do
    not MainView.live?(entry) and Enum.all?(agents, &(&1.state == :failed)) and
      match?([_], AllRuns.errors(entry, agents))
  end

  defp stopped(entry, agents, selected, state, width) do
    why =
      for {left, right} <- AllRuns.failure_rows(entry, agents, width - 4, state),
          do: {nil, 1, fn -> [Draw.row(left, right, width, state, margin: 2)] end}

    why ++ [names(agents, selected, entry, state, width)]
  end

  # The cursor is on one of the names, so this row is the one kept on screen;
  # the first names give way to it.
  defp names(agents, selected, entry, state, width) do
    index = Enum.find_index(agents, &(&1.id == selected.id))

    cells = fn from ->
      agents |> Enum.slice(from..index) |> Enum.sum_by(&(Draw.cells(&1.display, state) + 3))
    end

    skipped = Enum.find(0..index, index, &(cells.(&1) <= width - 10))

    names =
      for agent <- Enum.drop(agents, skipped) do
        if agent.id == selected.id,
          do: [
            {Draw.g(:frame_sel, state) <> " ", {:tone, entry.role, :full}},
            {agent.display <> "  ", :text_primary, [:bold]}
          ],
          else: [{"  " <> agent.display <> "  ", :text_muted}]
      end

    more = if skipped > 0, do: [{"+#{skipped} ", :text_faint}], else: []
    segments = more ++ List.flatten(names)
    {selected.id, 1, fn -> [Draw.row(segments, [], width, state, margin: 0)] end}
  end

  # How the run ended. What all its agents stopped on is said once.
  defp ending(entry, agents, ctx, state, width) do
    error = Model.present(entry.run.error)
    error = if error, do: error |> Turns.humane_error() |> Model.flat()

    ctx =
      if stopped_alike?(entry, agents) and error in AllRuns.errors(entry, agents),
        do: %{ctx | run: %{entry.run | error: nil}},
        else: ctx

    transcript([{nil, Turns.footer_rows(ctx, state, width + 1)}], width, state)
  end
end
