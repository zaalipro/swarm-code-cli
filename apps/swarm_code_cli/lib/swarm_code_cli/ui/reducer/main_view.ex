defmodule SwarmCodeCLI.UI.Reducer.MainView do
  @moduledoc """
  Runs in frames: what moves the main area between All runs and an opened
  entry (`UI.MainView`), and the two times it moves by itself: when a
  conversation opens with another run live, and when a run the user started
  appears. Nothing here does anything in a conversation with one entry.
  """
  alias SwarmCodeCLI.UI.{MainView, Reducer, Scroll, ScrollMetrics, State}
  alias SwarmCodeCLI.UI.Projector.{AgentFrames, AllRuns, FrameList}
  alias SwarmCodeCLI.UI.Reducer.{Home, Overlay, Rewind, Sessions, Watch}

  @fields [
    :main_view,
    :main_view_for,
    :runs_cursor,
    :runs_offset,
    :runs_message,
    :agent_cursor,
    :runs_side?
  ]

  @doc "The view's fields and their defaults: another conversation starts afresh."
  def fields, do: Map.take(%State{}, @fields)

  # ------------------------------------------------------------- the keys

  @doc """
  One `{:main_view, op}`: the next state, `{state, effects}` when it opened an
  entry, or `{state, action}` when the step is another action's (an agent's
  overlay, the Deep Research page).
  """
  def handle(state, op) do
    if MainView.many?(state), do: step(state, op), else: state
  end

  defp step(state, {:move, direction}) do
    cond do
      MainView.of(state) == :runs ->
        {entries, _earlier} = MainView.listed(state)
        keys = Enum.map(entries, & &1.key)
        cursor = move(keys, MainView.selected(state).key, direction)
        keep_visible(%{state | runs_cursor: cursor}, cursor)

      MainView.side?(state) ->
        rows = [:all | entry_keys(state)]

        at =
          if state.runs_cursor in rows, do: state.runs_cursor, else: MainView.current(state).key

        %{state | runs_cursor: move(rows, at, direction)}

      MainView.agents_body?(state) ->
        ids = Enum.map(MainView.agents(state, MainView.opened(state)), & &1.id)
        cursor = move(ids, MainView.selected_agent(state).id, direction)
        keep_visible(%{state | agent_cursor: cursor}, cursor)

      true ->
        state
    end
  end

  defp step(state, :open) do
    case MainView.of(state) do
      :runs ->
        open(state, MainView.selected(state).key)

      {:entry, key} ->
        cond do
          MainView.side?(state) and state.runs_cursor == :all -> to_runs(state, key)
          MainView.side?(state) -> open(state, MainView.current(state).key)
          MainView.agents_body?(state) -> open_agent(state)
          true -> state
        end
    end
  end

  defp step(state, {:open, key}), do: open(state, key)

  defp step(state, :back) do
    case MainView.of(state) do
      {:entry, key} ->
        if MainView.side?(state),
          do: %{state | runs_side?: false, last_escape_at: nil},
          else: to_runs(state, key)

      _ ->
        state
    end
  end

  defp step(state, :side) do
    case MainView.opened(state) do
      nil ->
        state

      %{key: key} ->
        if MainView.side?(state),
          do: %{state | runs_side?: false},
          else: typing(%{state | runs_side?: true, runs_cursor: key}, ["main", "inspector"])
    end
  end

  # A research runs in a conversation of its own, so its page opens instead.
  defp open(state, {:research, _}), do: {state, {:open_layer, {:library, :research}}}

  defp open(state, key) do
    if key in entry_keys(state) do
      # Under the agent overlay or Home the opened run would not show, and no
      # destination changes (D20), so nothing else closes Home.
      {state, page} = state |> Overlay.close() |> Sessions.close()
      {state, effects} = Home.close(state, :opened)

      {state |> opened(key) |> typing(["main"]), page ++ effects}
    else
      state
    end
  end

  # The entry as it opens: at its newest rows, no agent chosen.
  defp opened(state, key) do
    %{
      state
      | main_view: {:entry, key},
        scrolls: Map.put(state.scrolls, :main, Scroll.new()),
        runs_offset: 0,
        runs_message: nil,
        agent_cursor: nil,
        runs_side?: false,
        last_escape_at: nil
    }
  end

  defp open_agent(state) do
    agent = MainView.selected_agent(state)
    {%{state | agent_cursor: agent.id}, {:overlay_open, agent.run_id, agent.id}}
  end

  defp to_runs(state, key), do: state |> runs(key) |> keep_visible(key)

  defp runs(state, key) do
    typing(
      %{
        state
        | main_view: :runs,
          runs_cursor: key,
          runs_offset: 0,
          runs_side?: false,
          last_escape_at: nil
      },
      ["main", "inspector"]
    )
  end

  @doc """
  The view behind one that cannot be drawn: All runs behind an opened entry, the
  chat behind All runs, which stay when there is no chat. No row is laid out
  here: that could fail on the same data as the drawing did. All runs find the
  run that was open when they are drawn.
  """
  def step_out(state) do
    case MainView.of(state) do
      {:entry, key} -> %{runs(state, key) | runs_offset: :cursor, runs_message: nil}
      :runs -> typing(%{opened(state, :assistant) | main_view: :stream}, ["main"])
      :stream -> state
    end
    |> watch_opened()
  end

  # The frame under the cursor is on screen after every move; a message is no
  # frame of the list.
  defp keep_visible(state, key) do
    {layout, height, offset} = frames(state)
    frames = %{layout | spans: Enum.reject(layout.spans, &match?({:message, _}, &1.key))}
    offset = FrameList.keep_visible(offset, frames, key, height)
    %{state | runs_offset: offset, runs_message: nil}
  end

  @doc """
  What leaves the composer is what you look at next: the entry a message or a
  `!` command went to opens, at its newest rows. A list of frames has no end to
  follow: it keeps the message on screen, whatever arrives around it. A slash
  command moves nothing: the run it starts does.
  """
  def sent(%{overlay: nil} = state, [{:command, request}]) do
    with true <- MainView.many?(state),
         {key, run_id} when key != nil <- landed(state, request.kind) do
      state = if state.main_view == {:entry, key}, do: state, else: opened(state, key)
      %{state | runs_message: run_id}
    else
      _ -> state
    end
  end

  def sent(state, _effects), do: state

  # The entry a request puts the draft in and the live run that gets it as a
  # message. The service gives a message to the chat turn that runs; one that
  # is queued starts a turn of the assistant's.
  defp landed(state, {:steer, run_id, _, _, _}), do: {MainView.key_of(state, run_id), run_id}
  defp landed(_state, {:shell_run, _, _}), do: {:assistant, nil}

  defp landed(state, {:dispatch, operation, text, target, _}) do
    turn =
      if operation == :send and not match?({:reply, _}, target),
        do: MainView.assistant_turn(state)

    if not String.starts_with?(String.trim_leading(text), "/"),
      do: {:assistant, turn && turn.id}
  end

  defp landed(_state, _kind), do: nil

  @doc "Whether the main area is a list of frames, which `scroll/2` moves, and no transcript."
  def frames?(state), do: MainView.of(state) == :runs or MainView.agents_body?(state)

  @doc "The wheel and the paging keys over the frames: only they move."
  def scroll(state, operation) do
    {%{total: total}, height, offset} = frames(state)
    offset = FrameList.clamp(offset, total, height)

    offset =
      case operation do
        {:line, count} -> offset + count
        {:half_page, count} -> offset + count * max(1, div(height, 2))
        # The two rows that say how much is cut are no rows of the list.
        {:page, count} -> offset + count * max(1, height - 2)
        :first -> 0
        :last -> total
        _ -> offset
      end

    %{state | runs_offset: FrameList.clamp(offset, total, height), runs_message: nil}
  end

  # The list, the rows there are for it and the first one on screen.
  defp frames(state) do
    width = ScrollMetrics.viewport(state, :main).width
    height = ScrollMetrics.content_height(state, :main)
    list = if MainView.of(state) == :runs, do: AllRuns, else: AgentFrames
    layout = state |> list.blocks(width) |> FrameList.layout()
    {layout, height, list.offset(state, layout, height)}
  end

  defp entry_keys(state), do: Enum.map(MainView.entries(state), & &1.key)

  defp move(rows, at, direction) do
    index = Enum.find_index(rows, &(&1 == at)) || 0
    index = if direction == :down, do: index + 1, else: index - 1
    Enum.at(rows, index |> max(0) |> min(length(rows) - 1))
  end

  # The arrows choose from the composer: select mode's transcript is gone.
  defp typing(state, from) do
    if "composer" in Reducer.focus_graph(%{state | layers: []}) do
      shell_focus(state, fn kept ->
        if kept.focus in from,
          do: kept |> Map.put(:focus, "composer") |> Map.replace(:hidden_focus, nil),
          else: kept
      end)
    else
      state
    end
  end

  # What covers the shell (a page or a card, an agent, Settings) gives back the
  # focus it found, so a run that arrives meanwhile has to change that one.
  defp shell_focus(state, move) do
    state =
      case state.layer_contexts do
        [] -> move.(state)
        contexts -> %{state | layer_contexts: List.update_at(contexts, -1, move)}
      end

    state =
      if state.overlay, do: update_in(state.overlay.restore, move), else: state

    if match?(%{restore: %{focus: _}}, state.settings),
      do: update_in(state.settings.restore, move),
      else: state
  end

  @doc """
  Esc with many entries, once no `!` command is left to stop: it goes back one
  level and stops nothing. In All runs it says which key stops the selected
  run, and with no live run it is the first press of the rewind list's two: a
  research is no turn of this conversation.
  """
  def escape(state) do
    cond do
      MainView.of(state) != :runs ->
        {step(state, :back), []}

      stoppable = MainView.stoppable(state) ->
        {%{state | notice: {:command_feedback, "Ctrl-C stops #{stoppable.name}."}}, []}

      Enum.any?(MainView.entries(state), &(&1.run != nil and MainView.live?(&1))) ->
        {state, []}

      true ->
        case Rewind.escape(state) do
          {:open, next} -> Rewind.request(next, :pick)
          {:armed, next} -> {next, []}
        end
    end
  end

  # ------------------------------------------------- what moves by itself

  @doc """
  After every action: a conversation that has just opened shows All runs when
  another run than the assistant's is live, and a run the assistant started
  is announced. Neither moves a view the user is reading. All runs always has a
  selected entry, a closed agent page leaves the cursor on its agent, and the
  opened run has a watch of its own.
  """
  def after_update(before, next, action, effects) do
    next =
      next
      |> opened_conversation()
      |> selected_entry()
      |> first_agent(before)
      |> agent_closed(before)
      |> announce(before, action)

    {next, watched} = watch_opened(next)
    {next, effects ++ watched}
  end

  # The conversation's snapshot holds the newest 200 rows of all runs together:
  # an opened run's own watch brings its newest 200. A page of details uses the
  # same slot, and gives it back here when it closes.
  defp watch_opened(state) do
    wanted = watched_run(state)

    case Map.get(state.watches, :inspector) do
      nil ->
        {state, []}

      %{scope: scope} ->
        cond do
          Watch.paged?(state) or wanted == (scope && scope.id) -> {state, []}
          wanted == nil -> Watch.release(state, :inspector)
          state.watches.workspace.status == :ready -> Watch.open(state, :inspector, :run, wanted)
          true -> {state, []}
        end
    end
  end

  defp watched_run(%{main_view: {:entry, {:run, _}}} = state) do
    with %{run: %{id: id}} <- MainView.opened(state), do: id
  end

  defp watched_run(_state), do: nil

  defp opened_conversation(%{destination: {:conversation, id}, main_view_for: seen} = state)
       when seen != id do
    with %{status: :ready} <- Map.get(state.watches, :workspace),
         %{conversation_id: ^id} <- Map.get(state.read_model.snapshots, :workspace) do
      # `navigate/3` has reset the cursor.
      runs? = MainView.many?(state) and Enum.any?(MainView.entries(state), &draws_the_eye?/1)
      state = %{state | main_view_for: id, main_view: if(runs?, do: :runs, else: :stream)}

      # The launch, which has no history, keeps the focus it was given.
      if runs? and state.history != [], do: typing(state, ["main"]), else: state
    else
      _ -> state
    end
  end

  defp opened_conversation(state), do: state

  defp draws_the_eye?(%{kind: kind} = entry),
    do: kind not in [:assistant, :research] and MainView.live?(entry)

  # The entries change places when a run ends or the chat begins. What Ctrl-C and
  # a message go by is an entry from the first moment on, never "the first one",
  # and the list a second run brought up stays when the chat begins. Until the
  # conversation's snapshot is there only its researches are known, and none of
  # them takes the place of the selected run.
  defp selected_entry(%{destination: {:conversation, id}} = state) do
    with %{conversation_id: ^id} <- Map.get(state.read_model.snapshots, :workspace),
         :runs <- MainView.of(state) do
      view = if state.main_view == :stream, do: :runs, else: state.main_view
      %{state | main_view: view, runs_cursor: MainView.selected(state).key}
    else
      _ -> state
    end
  end

  defp selected_entry(state), do: state

  # An opened run is drawn agent by agent from its first agent on: select mode
  # ends with the rows it selected.
  defp first_agent(%{focus: "main"} = state, before) do
    if MainView.agents_body?(state) and not MainView.agents_body?(before),
      do: typing(state, ["main"]),
      else: state
  end

  defp first_agent(state, _before), do: state

  # An agent's page closes on the opened run as it was; only the cursor follows
  # when the user went on to another agent there.
  defp agent_closed(%{overlay: nil} = state, %{overlay: %{run_id: run, node_id: node}}) do
    with true <- MainView.agents_body?(state),
         %{run: %{id: ^run}} = entry <- MainView.opened(state),
         true <- MainView.selected_agent(state).id != node,
         true <- Enum.any?(MainView.agents(state, entry), &(&1.id == node)) do
      keep_visible(%{state | agent_cursor: node}, node)
    else
      _ -> state
    end
  end

  defp agent_closed(state, _before), do: state

  @doc "A run the user started is on screen now: All runs, with the cursor on it."
  def started(state, run_id) do
    key = MainView.key_of(state, run_id)

    if MainView.many?(state) and key not in [nil, :assistant] and
         MainView.of(state) != {:entry, key},
       do: to_runs(state, key),
       else: state
  end

  # The service sends a run to the shell and to the workspace watch, in either
  # order: only the first of the two finds it missing in `before`.
  defp announce(
         state,
         before,
         {:data, %{kind: :delta, body: %{kind: :run_update, entity_id: id}}}
       )
       when is_binary(id) do
    with false <- Map.has_key?(before.read_model.runs, id),
         %{parent_run_id: parent} = run when parent != nil <- Map.get(state.read_model.runs, id),
         true <- MainView.many?(state),
         # The assistant starting its own next turn is no news.
         key when key not in [nil, :assistant] <- MainView.key_of(state, id),
         # An author's own workflow is the entry the user already knows.
         false <- run.kind == :workflow and key != {:run, id},
         false <- MainView.of(state) == {:entry, key} do
      %{name: name} = Enum.find(MainView.entries(state), &(&1.key == key))
      hint = if MainView.of(state) == :runs, do: "", else: " Esc shows all runs."
      %{state | notice: {:command_feedback, "#{name} started.#{hint}"}}
    else
      _ -> state
    end
  end

  defp announce(state, _before, _action), do: state
end
