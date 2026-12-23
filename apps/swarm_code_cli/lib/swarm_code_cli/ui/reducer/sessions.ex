defmodule SwarmCodeCLI.UI.Reducer.Sessions do
  @moduledoc """
  The transitions of the /sessions page (`UI.Sessions`).

    * `open/1`, `close/1`;
    * `handle/2` is every `{:sessions, verb}` a key, a paste or the wheel gives;
    * `response/3` takes the answers of its three requests;
    * `after_update/2` runs after every reducer step and asks for what the page
      needs now: the list, its next page, the list again when a push says that
      sessions changed, and the preview of the session the selection rests on.

  One page request and one preview are out at a time. A page answer is used only
  when it is for the tab and the search in view, so a slow answer never shows up
  under another tab. What an act did is always the service's word: a session it
  refused stays marked, except the open one, which goes from its own row. A row that
  is being renamed stays in the list until the field closes, whatever became of its
  session: letters typed into a field never act on another row.
  """

  alias SwarmCode.Protocol.ServiceRequest
  alias SwarmCodeCLI.UI.{Home, Layout, Question, Reducer, Sessions, State}
  alias SwarmCodeCLI.UI.DataSource.{DTO, Request}
  alias SwarmCodeCLI.UI.Home.{CopyCommand, View}
  alias SwarmCodeCLI.UI.Reducer.Overlay
  alias SwarmCodeCLI.UI.Settings.{Buffer, Confirm}

  @page 50
  @most 200
  @page_bytes 524_288
  @preview_bytes 65_536
  @more_before 10
  @rest_ms 150
  @kept_previews 50
  @query_bytes 200
  @title_bytes 480

  @moves [:up, :down, :page_up, :page_down, :first, :last]

  # ---------------------------------------------------------- open and close

  @doc """
  Opens the page over the shell or Home; a layer or Settings keeps the keys. An agent's
  overlay closes, as it does for going anywhere else.
  """
  @spec open(State.t()) :: {State.t(), [term()]}
  def open(%{sessions: nil, settings: nil, layers: []} = state),
    do: {%{Overlay.close(state) | sessions: Sessions.new()}, []}

  def open(state), do: {state, []}

  @doc "Closes the page. An act that is still out goes on, and its answer is said."
  @spec close(State.t()) :: {State.t(), [term()]}
  def close(%{sessions: nil} = state), do: {state, []}

  def close(%{sessions: page} = state) do
    ids = for %{id: id} <- [page.page, page.preview], do: id
    timer = with {id, _} <- page.rest, do: [{:cancel_timer, id}]

    {%{state | sessions: nil, requests: Map.drop(state.requests, ids)},
     Enum.map(ids, &{:cancel_request, &1}) ++ List.wrap(timer)}
  end

  # ------------------------------------------------------------------ verbs

  @spec handle(State.t(), term()) :: {State.t(), [term()]}
  def handle(%{sessions: nil} = state, _verb), do: {state, []}
  def handle(%{sessions: %{mode: {:confirm, _}}} = state, verb), do: confirm(state, verb)
  def handle(%{sessions: %{mode: {:rename, _, _, _}}} = state, verb), do: rename(state, verb)
  def handle(%{sessions: %{mode: {:search, _}}} = state, verb), do: search(state, verb)

  # Enter and `n` leave the page once the service answered. What is typed meanwhile is
  # meant for the session that opens, not for the rows still on screen.
  def handle(state, verb) do
    if leaving?(state) and not looks?(verb), do: {state, []}, else: browse(state, verb)
  end

  defp leaving?(state) do
    Enum.any?(state.requests, fn {_id, request} ->
      request.origin in [{:conversation, :open}, {:conversation, :new}]
    end)
  end

  defp looks?({:wheel, _}), do: true

  defp looks?(verb),
    do: verb in @moves or verb in [:tab_next, :tab_previous, :escape, :close, :interrupt]

  defp browse(state, verb) when verb in @moves, do: {move(state, verb), []}
  defp browse(state, {:wheel, delta}), do: {wheel(state, delta), []}
  defp browse(state, :tab_next), do: {switch_tab(state, 1), []}
  defp browse(state, :tab_previous), do: {switch_tab(state, -1), []}

  defp browse(%{sessions: page} = state, :search),
    do: {set_mode(state, {:search, Buffer.new(page.query, max: @query_bytes)}), []}

  defp browse(state, :enter), do: enter(state)
  defp browse(state, :new), do: new_session(state)
  defp browse(state, :copy), do: with_selected(state, &copy/2)
  defp browse(state, :mark), do: {mark(state), []}
  defp browse(state, :mark_all), do: {mark_all(state), []}
  defp browse(state, :next_need), do: next_need(state)

  defp browse(state, :rename) do
    with_selected(state, fn state, row ->
      {set_mode(state, {:rename, row.id, Buffer.new(row.title, max: @title_bytes), nil}), []}
    end)
  end

  defp browse(%{sessions: %{tab: tab}} = state, :archive),
    do: act_on_targets(state, if(tab == :archived, do: :unarchive, else: :archive))

  defp browse(%{sessions: page} = state, :pin) do
    pinned? = Enum.all?(Sessions.targets(page), & &1.pinned)
    act_on_targets(state, if(pinned?, do: :unpin, else: :pin))
  end

  defp browse(state, :export), do: act_on_targets(state, :export)
  defp browse(state, :fork), do: with_selected(state, &act(&1, :fork, [&2], nil))
  defp browse(state, :delete), do: {ask_delete(state), []}

  # One step back: the search, then the marks, then the page.
  defp browse(%{sessions: %{query: query}} = state, :escape) when query != "",
    do: {set_query(state, ""), []}

  defp browse(%{sessions: %{marks: marks} = page} = state, :escape) when map_size(marks) > 0,
    do: {put(state, %{page | marks: %{}}), []}

  defp browse(state, verb) when verb in [:escape, :close, :interrupt], do: close(state)
  defp browse(state, _verb), do: {state, []}

  # -------------------------------------------------------------- selection

  defp move(%{sessions: page} = state, verb) do
    at =
      case verb do
        :up -> page.at - 1
        :down -> page.at + 1
        :page_up -> page.at - Sessions.page_rows(state)
        :page_down -> page.at + Sessions.page_rows(state)
        :first -> 0
        :last -> length(Sessions.rows(page)) - 1
      end

    put(state, %{Sessions.select_at(page, at) | arriving: nil})
  end

  defp wheel(state, delta) when delta < 0, do: move(state, :up)
  defp wheel(state, _delta), do: move(state, :down)

  defp switch_tab(%{sessions: page} = state, step) do
    tabs = Sessions.tabs()
    index = Enum.find_index(tabs, &(&1 == page.tab))
    tab = Enum.at(tabs, rem(index + step + length(tabs), length(tabs)))

    page = %{page | tab: tab, marks: %{}, arriving: nil, again?: true, error?: false}
    put(state, Sessions.select_at(page, 0))
  end

  defp mark(%{sessions: page} = state) do
    case Sessions.selected(page) do
      nil ->
        state

      %{id: id} when is_map_key(page.marks, id) ->
        state |> put(%{page | marks: Map.delete(page.marks, id)}) |> move(:down)

      row ->
        if map_size(page.marks) >= Sessions.max_marks(),
          do: note(state, "At most #{Sessions.max_marks()} sessions can be marked."),
          else: state |> put(%{page | marks: Map.put(page.marks, row.id, row)}) |> move(:down)
    end
  end

  defp mark_all(%{sessions: %{marks: marks} = page} = state) when map_size(marks) > 0,
    do: put(state, %{page | marks: %{}})

  defp mark_all(%{sessions: page} = state) do
    rows = Sessions.rows(page)
    marked = Enum.take(rows, Sessions.max_marks())
    state = put(state, %{page | marks: Map.new(marked, &{&1.id, &1})})

    if length(rows) > length(marked),
      do: note(state, "Marked the first #{length(marked)}: that is the most at once."),
      else: state
  end

  defp with_selected(%{sessions: page} = state, fun) do
    case Sessions.selected(page) do
      nil -> {state, []}
      row -> fun.(state, row)
    end
  end

  # -------------------------------------------------------------- the search

  defp search(state, verb) when verb in @moves, do: {move(state, verb), []}
  defp search(state, {:wheel, delta}), do: {wheel(state, delta), []}
  defp search(state, :tab_next), do: {switch_tab(state, 1), []}
  defp search(state, :tab_previous), do: {switch_tab(state, -1), []}
  defp search(state, :enter), do: {set_mode(state, :browse), []}
  defp search(state, :escape), do: {state |> set_mode(:browse) |> set_query(""), []}

  defp search(%{sessions: %{mode: {:search, buffer}}} = state, :interrupt) do
    if buffer.text == "", do: close(state), else: {typed(state, cleared(buffer)), []}
  end

  defp search(%{sessions: %{mode: {:search, buffer}}} = state, {:key, key}),
    do: {typed(state, Buffer.key(buffer, key)), []}

  defp search(%{sessions: %{mode: {:search, buffer}}} = state, {kind, text})
       when kind in [:text, :paste] do
    case Buffer.insert(buffer, one_line(text)) do
      {:ok, buffer} -> {typed(state, buffer), []}
      {:error, _} -> {note(state, "The search is too long."), []}
    end
  end

  defp search(state, _verb), do: {state, []}

  defp typed(state, %Buffer{} = buffer) do
    state |> set_mode({:search, buffer}) |> set_query(String.trim(buffer.text))
  end

  # Another search is another list: the marks stay, the selection starts over.
  defp set_query(%{sessions: %{query: query}} = state, query), do: state

  defp set_query(%{sessions: page} = state, query) do
    page = %{page | query: query, again?: true, error?: false, arriving: nil}
    put(state, Sessions.select_at(page, 0))
  end

  # -------------------------------------------------------------- the rename

  # The list is read again: it may have kept the row only for its field.
  defp rename(state, :escape), do: {state |> set_mode(:browse) |> again(), []}

  defp rename(%{sessions: %{mode: {:rename, id, buffer, _}}} = state, :interrupt) do
    if buffer.text == "",
      do: close(state),
      else: {set_mode(state, {:rename, id, cleared(buffer), nil}), []}
  end

  defp rename(%{sessions: %{mode: {:rename, id, buffer, _}}} = state, {:key, key}),
    do: {set_mode(state, {:rename, id, Buffer.key(buffer, key), nil}), []}

  defp rename(%{sessions: %{mode: {:rename, id, buffer, _}}} = state, {kind, text})
       when kind in [:text, :paste] do
    with {:ok, next} <- Buffer.insert(buffer, one_line(text)),
         true <- String.length(next.text) <= 120 do
      {set_mode(state, {:rename, id, next, nil}), []}
    else
      _ -> {set_mode(state, {:rename, id, buffer, "At most 120 characters."}), []}
    end
  end

  defp rename(%{sessions: %{mode: {:rename, id, buffer, _}} = page} = state, :enter) do
    title = String.trim(buffer.text)
    row = Enum.find(Sessions.rows(page), &(&1.id == id))

    cond do
      row == nil or title == row.title ->
        {state |> set_mode(:browse) |> again(), []}

      ServiceRequest.session_title?(title) ->
        state |> set_mode(:browse) |> act(:rename, [row], title)

      true ->
        words = "A title needs at least one character that can be seen."
        {set_mode(state, {:rename, id, buffer, words}), []}
    end
  end

  defp rename(state, _verb), do: {state, []}

  defp cleared(buffer), do: Buffer.new("", max: buffer.max)
  defp one_line(text), do: String.replace(text, ~r/[\x00-\x1F\x7F]+/u, " ")

  # ------------------------------------------------------------- the question

  defp ask_delete(%{sessions: page} = state) do
    marked? = map_size(page.marks) > 0

    case Sessions.targets(page) do
      [] ->
        state

      # The service would refuse it, and deleting the open one closes the page first.
      [%{live: true}] ->
        note(state, "Not deleted: " <> refused_words(:running, 1))

      [row] ->
        confirm = %{
          confirm: %Confirm{title: "Delete “#{row.title}”?", danger: "Delete", letter: "y"},
          rows: [row],
          marked?: marked?,
          numbers: row.id
        }

        state |> set_mode({:confirm, confirm}) |> count_numbers()

      rows ->
        lines = [
          "Their runs, messages and the saved versions of files are removed.",
          "This cannot be undone."
        ]

        confirm = %Confirm{
          title: "Delete #{length(rows)} sessions?",
          lines: lines,
          danger: "Delete",
          letter: "y"
        }

        set_mode(
          state,
          {:confirm, %{confirm: confirm, rows: rows, marked?: marked?, numbers: nil}}
        )
    end
  end

  # The numbers of the one session in question, once its preview is there. It is the
  # row as it was asked about: a new list may have left it out.
  defp count_numbers(%{sessions: %{mode: {:confirm, %{numbers: id} = asked}} = page} = state)
       when is_binary(id) do
    [row] = asked.rows

    {lines, counting?} =
      cond do
        not Sessions.preview_fresh?(page, row) -> {[], true}
        preview = Sessions.preview(page, row) -> {delete_lines(preview), false}
        true -> {["Its numbers could not be read." | delete_lines(nil)], false}
      end

    confirm = %{asked.confirm | lines: lines, counting?: counting?}
    asked = %{asked | confirm: confirm, numbers: if(counting?, do: id)}
    set_mode(state, {:confirm, asked})
  end

  defp count_numbers(state), do: state

  defp delete_lines(nil),
    do: [
      "Its runs, messages and the saved versions of files are removed.",
      "This cannot be undone."
    ]

  defp delete_lines(preview) do
    what =
      "#{count(preview.runs, "run")}, #{count(preview.messages, "message")} and the saved " <>
        "versions of files are removed."

    [what, "This cannot be undone."] ++
      if preview.branches > 0 do
        stay =
          if preview.branches == 1, do: "was never merged stays", else: "were never merged stay"

        it = if preview.branches == 1, do: "it", else: "them"

        [
          "#{count(preview.branches, "agent branch", "agent branches")} that #{stay} in the " <>
            "project, but ncode stops listing #{it}."
        ]
      else
        []
      end
  end

  defp count(number, one, many \\ nil)
  defp count(1, one, _many), do: "1 " <> one
  defp count(number, one, many), do: "#{number} #{many || one <> "s"}"

  defp confirm(state, verb) when verb in [:escape, :interrupt], do: {set_mode(state, :browse), []}

  defp confirm(%{sessions: %{mode: {:confirm, asked}}} = state, :toggle) do
    focus = if asked.confirm.focus == :safe, do: :danger, else: :safe
    {set_mode(state, {:confirm, %{asked | confirm: %{asked.confirm | focus: focus}}}), []}
  end

  defp confirm(%{sessions: %{mode: {:confirm, asked}}} = state, :enter) do
    if asked.confirm.focus == :safe,
      do: {set_mode(state, :browse), []},
      else: confirm(state, :answer)
  end

  # The button works once the numbers are there, or could not be read.
  defp confirm(%{sessions: %{mode: {:confirm, %{confirm: %{counting?: true}}}}} = state, :answer),
    do: {state, []}

  # What was asked about is what goes, also when a new list left a row out meanwhile.
  defp confirm(%{sessions: %{mode: {:confirm, asked}}} = state, :answer) do
    state = set_mode(state, :browse)
    current = Home.current_conversation_id(state)

    case asked do
      %{marked?: false, rows: [%{id: ^current}]} ->
        delete_open(state)

      # The service has it open, but another view (Activity) is in front of it.
      %{marked?: false, rows: [%{current: true}]} ->
        {note(state, "Open it first (Enter), then delete it."), []}

      %{rows: rows} ->
        act(state, :delete, rows, nil)
    end
  end

  defp confirm(state, _verb), do: {state, []}

  # The open session goes the way `/delete` does: the service deletes it and
  # opens the next one, and the screen follows (`Reducer.follow_service/2`).
  defp delete_open(state) do
    {left, closed} = close(state)
    {left, home} = Reducer.Home.close(left, :opened)

    case Reducer.sessions_command(left, "/delete") do
      {_, []} -> {note(state, not_ready(state)), []}
      {left, sent} -> {left, closed ++ home ++ sent}
    end
  end

  defp not_ready(state) do
    if Layout.for_state(state).mutations_visible?,
      do: "Not ready yet: try again in a moment.",
      else: "This terminal is too small to delete the open session: 16 rows are enough."
  end

  # ----------------------------------------------------- open, new, copy, need

  defp enter(%{sessions: page} = state) do
    case Sessions.selected(page) do
      nil when page.error? -> {put(state, %{page | error?: false, again?: true}), []}
      nil -> {state, []}
      row -> open_row(state, row)
    end
  end

  defp open_row(%{sessions: page} = state, row) do
    cond do
      row.id == Home.current_conversation_id(state) ->
        {state, closed} = close(state)
        {state, home} = Reducer.Home.close(state, :opened)
        {state, closed ++ home}

      Sessions.here?(page, row) ->
        Reducer.service_request(state, {:conversation_open, row.id}, {:conversation, :open})

      true ->
        copy(state, row)
    end
  end

  defp new_session(state),
    do: Reducer.service_request(state, {:conversation_new}, {:conversation, :new})

  defp copy(state, %{root_path: root} = row) when is_binary(root) do
    command = CopyCommand.command(root, row.id, View.launch_fact(state, :home))

    {note(state, "Copied: " <> command <> " — run it in a new terminal tab."), [{:copy, command}]}
  end

  defp copy(state, _row),
    do: {note(state, "This session has no project, and ncode opens a project's sessions."), []}

  # Ctrl-N: what waits in the open session, else the first row that waits.
  defp next_need(%{sessions: page} = state) do
    current = Home.current_conversation_id(state)
    need = Enum.find(Question.needs(state), &(&1.conversation_id == current))
    waiting = Enum.find_index(Sessions.rows(page), &(&1.waiting > 0))

    cond do
      need != nil ->
        {state, closed} = close(state)
        {state, home} = Reducer.Home.close(state, :opened)
        {state, opened} = Reducer.update(state, {:open_interaction, Question.ask_id(need)})
        {state, closed ++ home ++ opened}

      waiting != nil ->
        {put(state, Sessions.select_at(page, waiting)), []}

      true ->
        {note(state, "Nothing waits for you."), []}
    end
  end

  # ------------------------------------------------------------------- acts

  defp act_on_targets(%{sessions: page} = state, action) do
    case Sessions.targets(page) do
      [] -> {state, []}
      rows -> act(state, action, rows, nil)
    end
  end

  # The service does one row after the other: 30 s and 5 s for each.
  defp act(state, action, rows, title) do
    ids = Enum.map(rows, & &1.id)
    deadline = min(30_000 + 5_000 * length(ids), 600_000)
    kind = {:conversations_act, action, ids, title}

    {state, effects} = Reducer.service_request(state, kind, {:sessions, :act}, deadline)

    case {effects, rows} do
      {[{:command, %Request{request_id: id}}], [%{title: name}]} ->
        {put(state, %{state.sessions | acts: Map.put(state.sessions.acts, id, name)}), effects}

      _ ->
        {state, effects}
    end
  end

  # -------------------------------------------------------------- the answers

  @doc "The answer to a request with origin `{:sessions, :page | :preview | :act}`."
  @spec response(State.t(), Request.t(), term()) :: {State.t(), [term()]}
  def response(state, %Request{request_id: id, origin: origin} = request, body) do
    state = %{state | requests: Map.delete(state.requests, id)}

    case {origin, state.sessions} do
      {{:sessions, :act}, _} -> act_answer(state, request, body)
      {{:sessions, :page}, %{page: %{id: ^id}}} -> page_answer(state, body)
      {{:sessions, :preview}, %{preview: %{id: ^id}}} -> preview_answer(state, body)
      _ -> {state, []}
    end
  end

  defp page_answer(%{sessions: %{page: asked} = page} = state, %DTO.ConversationsPage{} = body) do
    in_view? = asked.tab == page.tab and asked.query == page.query
    page = %{page | page: nil}

    cond do
      body.state == :error ->
        {put(state, %{page | error?: in_view?, again?: page.again? and not in_view?}), []}

      not in_view? ->
        {put(state, counted(%{page | again?: true}, body)), []}

      true ->
        rows = Enum.uniq_by(asked.rows ++ body.items, & &1.id)

        if length(rows) < asked.cover and body.next_cursor != nil do
          ask_page(put(state, page), %{asked | rows: rows, cursor: body.next_cursor})
        else
          {put(state, page |> counted(body) |> listed(rows, body)), []}
        end
    end
  end

  defp page_answer(%{sessions: page} = state, _body),
    do: {put(state, %{page | page: nil, error?: true}), []}

  defp counted(page, body) do
    %{
      page
      | counts: %{
          project: body.project_count,
          archived: body.archived_count,
          all: body.all_count
        },
        project: body.project,
        project_id: body.project_id
    }
  end

  defp listed(page, rows, body) do
    first? = map_size(page.lists) == 0
    rows = keep_renamed(rows, page)
    list = %{query: page.query, rows: rows, next: body.next_cursor}
    page = %{page | lists: Map.put(page.lists, page.tab, list), error?: false}

    # The page opens on the session you are in.
    page =
      if first? and page.selected == nil and page.arriving == nil,
        do: %{page | selected: body.current_id},
        else: page

    page |> remark(rows) |> Sessions.settle()
  end

  # A mark shows and pins by the row as it is now.
  defp remark(page, rows) do
    marks =
      Enum.reduce(rows, page.marks, fn row, marks ->
        if is_map_key(marks, row.id), do: Map.put(marks, row.id, row), else: marks
      end)

    %{page | marks: marks}
  end

  # A row that went away while it is being renamed keeps its place and its field. Enter
  # still asks the service, which knows whether the session is there.
  defp keep_renamed(rows, %{mode: {:rename, id, _, _}} = page) do
    old = Sessions.rows(page)
    at = Enum.find_index(old, &(&1.id == id))

    if at == nil or Enum.any?(rows, &(&1.id == id)),
      do: rows,
      else: List.insert_at(rows, at, Enum.at(old, at))
  end

  defp keep_renamed(rows, _page), do: rows

  defp preview_answer(%{sessions: %{preview: asked} = page} = state, body) do
    answer =
      case body do
        %DTO.ConversationPreview{state: :ready} -> {asked.key, body}
        _ -> {asked.key, :failed}
      end

    kept =
      if map_size(page.previews) >= @kept_previews,
        do: Map.take(page.previews, [page.selected]),
        else: page.previews

    page = %{page | preview: nil, previews: Map.put(kept, asked.conversation, answer)}
    {state |> put(page) |> count_numbers(), []}
  end

  defp act_answer(state, %Request{request_id: id, kind: kind}, body) do
    {:conversations_act, action, ids, title} = kind
    name = state.sessions && Map.get(state.sessions.acts, id)

    case body do
      %DTO.Outcome{status: :accepted, result: %DTO.CommandResult{} = result} ->
        words = act_words(state, action, title || name, ids, result)
        {state |> forget(id) |> acted(action, ids, body) |> note(words), []}

      %DTO.Outcome{status: status, reason: reason} ->
        words =
          cond do
            is_struct(reason) and String.trim(reason.text) != "" -> String.trim(reason.text)
            status in [:outcome_unknown, :deadline_exceeded, :interrupted] -> unknown_words()
            true -> "That was not done."
          end

        {state |> forget(id) |> again() |> note(words), []}

      _ ->
        {state |> forget(id) |> again() |> note(unknown_words()), []}
    end
  end

  defp unknown_words, do: "ncode cannot tell how far that went. The list shows what is there now."

  defp forget(%{sessions: nil} = state, _id), do: state

  defp forget(%{sessions: page} = state, id),
    do: put(state, %{page | acts: Map.delete(page.acts, id)})

  defp again(%{sessions: nil} = state), do: state
  defp again(%{sessions: page} = state), do: put(state, %{page | again?: true})

  # What was done leaves the marks and, when it left the tab, the list; the
  # list is read again in any case.
  defp acted(%{sessions: nil} = state, _action, _ids, _outcome), do: state

  defp acted(%{sessions: page} = state, action, ids, %{result: result, identifiers: made}) do
    kept = for %{id: id, reason: reason} <- result.refused, reason != :gone, do: id
    done = ids -- kept
    open = for %{id: id, reason: :open} <- result.refused, do: id
    page = %{page | marks: Map.drop(page.marks, done ++ open), again?: true}

    page =
      cond do
        action in [:archive, :unarchive, :delete] -> drop_rows(page, done)
        action == :fork and made != [] -> %{page | arriving: hd(made)}
        true -> page
      end

    put(state, page)
  end

  defp drop_rows(page, ids) do
    case Sessions.list(page) do
      nil ->
        page

      list ->
        rows = list.rows |> Enum.reject(&(&1.id in ids)) |> keep_renamed(page)
        list = %{list | rows: rows}
        Sessions.settle(%{page | lists: Map.put(page.lists, page.tab, list)})
    end
  end

  # ------------------------------------------------------------------- words

  @done %{
    rename: "Renamed",
    pin: "Pinned",
    unpin: "Unpinned",
    archive: "Archived",
    unarchive: "Brought back",
    fork: "Forked",
    export: "Exported",
    delete: "Deleted"
  }

  defp act_words(state, action, name, ids, result) do
    done = result.done || 0
    single? = length(ids) == 1

    cond do
      action == :rename and result.refused == [] ->
        "Renamed to “#{name}”."

      single? and result.refused != [] ->
        "Not #{String.downcase(@done[action])}: " <> refused_words(hd(result.refused).reason, 1)

      true ->
        what = if single? and name != nil, do: "“#{name}”", else: Integer.to_string(done)

        "#{@done[action]} #{what}#{place(state, action, result.path, done)}." <>
          skipped_words(result.refused)
    end
  end

  defp place(state, :export, path, _done) when is_binary(path),
    do: " to " <> CopyCommand.abbreviate(path, View.launch_fact(state, :home)) <> machine(state)

  # Without a Downloads folder each file goes to its own project.
  defp place(state, :export, nil, done) when done > 1,
    do: " to the folders of their projects" <> machine(state)

  defp place(_state, _action, _path, _done), do: ""

  defp machine(state),
    do: if(Map.get(state, :attached?, false), do: " on the ncode serve machine", else: "")

  defp skipped_words([]), do: ""

  defp skipped_words(refused) do
    refused
    |> Enum.frequencies_by(& &1.reason)
    |> Enum.sort()
    |> Enum.map_join(fn {reason, count} ->
      were = if count == 1, do: "was", else: "were"
      " #{count} #{were} skipped: #{refused_words(reason, count)}"
    end)
  end

  defp refused_words(reason, count) do
    {it, has, is} = if count == 1, do: {"it", "has", "is"}, else: {"they", "have", "are"}

    case reason do
      :running -> "#{it} #{has} unfinished work. Stop that first."
      :queued -> "#{it} #{has} queued messages. Send or remove them first."
      :held -> "another ncode session has it open or is still finishing work there."
      :open -> "it is the open session. Press d on its own row to delete it."
      :gone -> "#{it} #{is} not there any more."
      :failed -> "something went wrong; the cause is in cli.log."
    end
  end

  # ------------------------------------------------------------ after a step

  @doc "Runs after every reducer step; see the moduledoc."
  @spec after_update(State.t(), State.t()) :: {State.t(), [term()]}
  def after_update(_prev, %{sessions: nil} = next), do: {next, []}

  def after_update(%{sessions: %{}, destination: from}, %{destination: to} = next)
      when from != to,
      do: close(next)

  def after_update(_prev, next) do
    next = reconcile(next)

    if match?(%{status: :ready}, Map.get(next.watches, :shell)) do
      {next, page} = follow_page(next)
      {next, preview} = follow_preview(next)
      {next, page ++ preview}
    else
      {next, []}
    end
  end

  # A request the reducer dropped (its watch was opened again) is not answered.
  defp reconcile(%{sessions: page} = next) do
    lost? = &(&1 != nil and not is_map_key(next.requests, &1.id))

    page = if lost?.(page.page), do: %{page | page: nil, again?: true}, else: page
    page = if lost?.(page.preview), do: %{page | preview: nil}, else: page
    put(next, page)
  end

  defp follow_page(%{sessions: page} = next) do
    list = Sessions.list(page)
    revision = next.read_model.home_revision
    stale? = page.again? or revision > page.asked_revision

    cond do
      page.page != nil ->
        {put(next, %{page | again?: stale?, asked_revision: revision}), []}

      stale? or (list == nil and not page.error?) ->
        cover = max(length(Sessions.rows(page)), @page)

        ask_page(put(next, %{page | asked_revision: revision, again?: false}), %{
          tab: page.tab,
          query: page.query,
          rows: [],
          cursor: nil,
          cover: cover
        })

      more?(page, list) ->
        ask_page(next, %{
          tab: page.tab,
          query: page.query,
          rows: list.rows,
          cursor: list.next,
          cover: length(list.rows) + 1
        })

      true ->
        {next, []}
    end
  end

  defp more?(_page, nil), do: false

  defp more?(page, list) do
    count = length(list.rows)

    list.next != nil and not page.error? and count < Sessions.max_rows() and
      page.at >= count - @more_before
  end

  defp ask_page(state, asked) do
    size = (asked.cover - length(asked.rows)) |> max(@page) |> min(@most)
    query = if asked.query == "", do: nil, else: asked.query
    kind = {:conversations_page, asked.tab, query, asked.cursor, size, @page_bytes}

    case Reducer.service_request(state, kind, {:sessions, :page}) do
      {state, [{:query, %Request{request_id: id}}] = effects} ->
        {put(state, %{state.sessions | page: Map.put(asked, :id, id)}), effects}

      {state, effects} ->
        {put(state, %{state.sessions | again?: false, error?: true}), effects}
    end
  end

  # The preview waits until the selection rests; a question that needs its
  # numbers does not.
  defp follow_preview(%{sessions: page} = next) do
    asked = asked_numbers(page)
    row = asked || (preview_shown?(next) && Sessions.selected(page)) || nil

    cond do
      row == nil or Sessions.preview_fresh?(page, row) -> rest(next, nil)
      page.preview != nil -> rest(next, nil)
      asked != nil -> ask_preview(next, row)
      match?({_, id} when id == row.id, page.rest) -> {next, []}
      true -> rest(next, row.id)
    end
  end

  defp asked_numbers(%{mode: {:confirm, %{numbers: id, rows: [row]}}}) when is_binary(id),
    do: row

  defp asked_numbers(_page), do: nil

  defp preview_shown?(%{size: %{columns: columns, rows: rows}}),
    do: Sessions.grid(columns, rows).preview != nil

  defp preview_shown?(_state), do: false

  # The one timer: nothing to wait for, or a new session to rest on.
  defp rest(%{sessions: page} = state, id) do
    cancel = with {timer, _} <- page.rest, do: [{:cancel_timer, timer}]

    case id do
      nil ->
        {put(state, %{page | rest: nil}), List.wrap(cancel)}

      id ->
        {timer, state} = State.next_id(state, :timer)

        {put(state, %{page | rest: {timer, id}}),
         List.wrap(cancel) ++ [{:start_timer, timer, @rest_ms, {:timer_fired, timer}}]}
    end
  end

  @doc "The selection rested on a session: its preview is asked for."
  @spec rested(State.t()) :: {State.t(), [term()]}
  def rested(%{sessions: %{rest: {_, id}} = page} = state) do
    state = put(state, %{page | rest: nil})

    case Sessions.selected(page) do
      %{id: ^id} = row when page.preview == nil -> ask_preview(state, row)
      _ -> {state, []}
    end
  end

  defp ask_preview(state, row) do
    kind = {:conversations_preview, row.id, @preview_bytes}

    case Reducer.service_request(state, kind, {:sessions, :preview}) do
      {state, [{:query, %Request{request_id: id}}] = effects} ->
        asked = %{id: id, conversation: row.id, key: Sessions.preview_key(row)}
        {state, timer} = rest(state, nil)
        {put(state, %{state.sessions | preview: asked}), timer ++ effects}

      {state, effects} ->
        {state, effects}
    end
  end

  # ----------------------------------------------------------------- helpers

  defp put(state, %Sessions{} = page), do: %{state | sessions: page}
  defp set_mode(%{sessions: page} = state, mode), do: put(state, %{page | mode: mode})
  defp note(state, words), do: %{state | notice: {:command_feedback, words}}
end
