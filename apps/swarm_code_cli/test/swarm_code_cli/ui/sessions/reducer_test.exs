defmodule SwarmCodeCLI.UI.Sessions.ReducerTest do
  @moduledoc """
  The /sessions page through the reducer: what it asks for and when, what every
  key does, what the service's answers change, and how the page goes away.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.OrbitHelpers,
    only: [ready_shell: 1, run: 2, start: 0, start: 1, workspace_ready: 1, workspace_ready: 2]

  alias SwarmCodeCLI.UI.{Input, Keymap, Reducer, Sessions, State}
  alias SwarmCodeCLI.UI.DataSource.{Delivery, DTO, Request}

  @open "1a2b3c4d-0000-4000-8000-000000000001"
  @project "9b8a7c6d-0000-4000-8000-000000000001"
  @elsewhere "9b8a7c6d-0000-4000-8000-000000000002"

  defp id(n), do: "5e551000-0000-4000-8000-" <> String.pad_leading("#{n}", 12, "0")

  defp row(n, extra \\ []) do
    struct!(
      %DTO.ConversationRow{
        id: if(n == 1, do: @open, else: id(n)),
        title: "Session #{n}",
        project_id: @project,
        project: "shop",
        root_path: "/Users/dev/shop",
        created_at: 1,
        updated_at: 1_000_000 - n,
        current: n == 1
      },
      extra
    )
  end

  defp body(rows, extra \\ []) do
    struct!(
      %DTO.ConversationsPage{
        project: "shop",
        project_id: @project,
        current_id: @open,
        project_count: length(rows),
        all_count: length(rows) + 1,
        archived_count: 2,
        items: rows
      },
      extra
    )
  end

  defp act(state, verb), do: Reducer.update(state, {:sessions, verb})
  defp press(state, verb), do: state |> act(verb) |> elem(0)
  defp keys(state, verbs), do: Enum.reduce(verbs, state, &press(&2, &1))

  defp requests(effects),
    do: for({kind, %Request{} = r} <- effects, kind in [:query, :command], do: r)

  # The one request of this kind that is out.
  defp out(state, kind) do
    Enum.find(Map.values(state.requests), &(elem(&1.kind, 0) == kind))
  end

  defp answer(state, %Request{} = request, body) do
    body =
      if is_map_key(body, :request_id), do: %{body | request_id: request.request_id}, else: body

    Reducer.update(
      state,
      {:data,
       %Delivery{
         kind: :response,
         request_id: request.request_id,
         scope: request.scope,
         generation: request.generation,
         watch_ref: nil,
         revision: nil,
         sequence: nil,
         body: body
       }}
    )
  end

  defp answered(state, kind, body), do: state |> answer(out(state, kind), body) |> elem(0)

  defp opened(rows \\ Enum.map(1..4, &row/1), options \\ [], extra \\ []) do
    {state, _} = start([home?: false] ++ options)
    {state, _} = state |> workspace_ready() |> Reducer.update(:open_sessions)
    answered(state, :conversations_page, body(rows, extra))
  end

  defp outcome(fields),
    do: struct!(%DTO.Outcome{status: :accepted, request_id: "x"}, fields)

  defp result(done, refused \\ [], extra \\ []) do
    refused = for {id, reason} <- refused, do: %DTO.ActRefusal{id: id, reason: reason}

    outcome(
      [result: %DTO.CommandResult{kind: :conversations, done: done, refused: refused}] ++ extra
    )
  end

  defp words(state) do
    {:command_feedback, words} = state.notice
    words
  end

  defp ids(state), do: Enum.map(Sessions.rows(state.sessions), & &1.id)

  describe "opening" do
    test "asks for this project's sessions and selects the open one" do
      {state, _} = start(home?: false)
      {state, effects} = Reducer.update(state, :open_sessions)

      assert State.surface(state) == :sessions

      assert [%Request{kind: {:conversations_page, :project, nil, nil, 50, _}}] =
               requests(effects)

      state = answered(state, :conversations_page, body([row(2), row(1), row(3)]))
      assert state.sessions.selected == @open
      assert state.sessions.at == 1
      assert state.sessions.counts == %{project: 3, archived: 2, all: 4}
      # It feeds nothing that must never show an archived session.
      assert state.conversations == nil
    end

    test "waits for the shell, and a layer or Settings keeps the keys" do
      {state, _} = start(home?: false, shell: :loading)
      {state, effects} = Reducer.update(state, :open_sessions)
      assert requests(effects) == []

      {_, effects} = state |> ready_shell() |> act(:down)
      assert [%{kind: {:conversations_page, :project, _, _, _, _}}] = requests(effects)

      {state, _} = start(home?: false)
      {state, _} = Reducer.update(state, {:open_layer, :help})
      assert {%{sessions: nil}, _} = Reducer.update(state, :open_sessions)
    end

    test "over Home, Esc goes back to Home" do
      {state, _} = start()
      {state, _} = Reducer.update(state, :open_sessions)
      state = answered(state, :conversations_page, body([row(1)]))
      assert State.surface(state) == :sessions
      state = press(state, :escape)
      assert State.surface(state) == :home
      assert Enum.all?(Map.values(state.requests), &(elem(&1.origin, 0) != :sessions))
    end

    test "an answer that cannot be read is said on the page, and Enter asks again" do
      {state, _} = start(home?: false)
      {state, _} = Reducer.update(state, :open_sessions)

      failed = %DTO.ConversationsPage{
        state: :error,
        error: SwarmCodeCLI.UI.DataSource.AdmissionError.new(:capacity_exceeded)
      }

      state = answered(state, :conversations_page, failed)
      assert state.sessions.error?
      assert out(state, :conversations_page) == nil
      assert out(press(state, :enter), :conversations_page) != nil
    end
  end

  describe "the list" do
    test "moves, holds at the ends, and follows the session through a new list" do
      state = opened()
      assert keys(state, [:up, :up]).sessions.at == 0
      assert keys(state, [:down, :down, :down, :down, :down]).sessions.selected == id(4)
      assert press(state, :last).sessions.selected == id(4)

      state = press(state, :down)
      assert state.sessions.selected == id(2)
      state = %{state | read_model: %{state.read_model | home_revision: 9}}
      {state, _} = act(state, {:wheel, 0 - 3})
      state = press(state, :down)

      state = answered(state, :conversations_page, body([row(3), row(4), row(2), row(1)]))
      assert {state.sessions.selected, state.sessions.at} == {id(2), 2}
      # The revision is read once, not again and again.
      assert out(state, :conversations_page) == nil
    end

    test "asks for the next page near the end, once, and never past the bound" do
      rows = Enum.map(1..50, &row/1)
      state = opened(rows, [], next_cursor: "c1")
      assert out(state, :conversations_page) == nil

      state = keys(state, List.duplicate(:down, 40))

      assert %{kind: {:conversations_page, :project, nil, "c1", 50, _}} =
               out(state, :conversations_page)

      assert map_size(state.requests) == map_size(press(state, :down).requests)

      state = answered(state, :conversations_page, body(Enum.map(50..60, &row/1)))
      assert length(ids(state)) == 60
      assert state.sessions.selected == id(41)
    end

    test "a refresh reads as many rows as there were before it replaces them" do
      state = opened(Enum.map(1..50, &row/1), [], next_cursor: "c1")
      state = keys(state, List.duplicate(:down, 45))
      state = answered(state, :conversations_page, body(Enum.map(51..90, &row/1)))
      assert length(ids(state)) == 90

      state = %{state | read_model: %{state.read_model | home_revision: 3}} |> press(:up)

      assert %{kind: {:conversations_page, :project, nil, nil, 90, _}} =
               out(state, :conversations_page)

      state =
        answered(state, :conversations_page, body(Enum.map(1..60, &row/1), next_cursor: "c2"))

      assert length(ids(state)) == 90
      assert %{kind: {_, _, _, "c2", _, _}} = out(state, :conversations_page)

      state = answered(state, :conversations_page, body(Enum.map(61..89, &row/1)))
      assert length(ids(state)) == 89
    end

    test "Tab goes round the three tabs, and a late answer of another tab is not shown" do
      {state, _} = start(home?: false)
      {state, _} = Reducer.update(state, :open_sessions)
      late = out(state, :conversations_page)
      state = press(state, :tab_next)
      assert state.sessions.tab == :archived

      {state, effects} = answer(state, late, body([row(1)]))
      assert Sessions.rows(state.sessions) == []
      assert [%{kind: {:conversations_page, :archived, _, _, _, _}}] = requests(effects)

      assert keys(state, [:tab_next, :tab_next]).sessions.tab == :project
      assert press(state, :tab_previous).sessions.tab == :project
    end
  end

  describe "the search" do
    test "letters type, the newest text is asked for, Enter keeps it and Esc drops it" do
      state = opened() |> press(:search)
      assert Sessions.context(state.sessions) == :sessions_text

      state = keys(state, [{:text, "l"}, {:text, "o"}, {:text, "g"}])
      assert state.sessions.query == "log"
      first = out(state, :conversations_page)
      assert {_, :project, "l", _, _, _} = first.kind

      {state, effects} = answer(state, first, body([]))
      assert [%{kind: {:conversations_page, :project, "log", nil, _, _}}] = requests(effects)
      state = answered(state, :conversations_page, body([row(3)]))
      assert ids(state) == [id(3)]

      state = press(state, :enter)
      assert {state.sessions.mode, state.sessions.query} == {:browse, "log"}

      state = press(state, :escape)
      assert state.sessions.query == ""
      assert state.sessions != nil
    end

    test "a paste goes into the field on one line, Ctrl-C clears it, then closes the page" do
      state = opened() |> keys([:search, {:paste, "two\nwords"}])
      assert state.sessions.query == "two words"
      state = press(state, :interrupt)
      assert state.sessions.query == ""
      assert press(state, :interrupt).sessions == nil
    end

    test "a paste without a field reaches nothing" do
      state = opened()
      assert keys(state, [{:paste, "text"}, {:text, "x"}]).drafts == state.drafts
    end
  end

  describe "the acts" do
    test "archive takes the row away, selects the next one and reads the list again" do
      state = opened() |> press(:down)
      {state, effects} = act(state, :archive)
      ids = [id(2)]

      assert [%{kind: {:conversations_act, :archive, ^ids, nil}, deadline: deadline}] =
               requests(effects)

      assert deadline == state.now + 35_000

      {state, effects} = answer(state, out(state, :conversations_act), result(1))
      assert words(state) == "Archived “Session 2”."
      assert state.sessions.selected == id(3)
      assert [%{kind: {:conversations_page, :project, nil, nil, 50, _}}] = requests(effects)
    end

    test "in the Archived tab the same key brings back" do
      state = opened() |> press(:tab_next)
      state = answered(state, :conversations_page, body([row(5, archived_at: 5)]))
      assert {_, effects} = act(state, :archive)
      assert [%{kind: {:conversations_act, :unarchive, _, nil}}] = requests(effects)
    end

    test "marked rows are acted on together; a refused one stays marked and is counted" do
      state = opened() |> press(:down) |> keys([:mark, :mark, :mark])
      assert map_size(state.sessions.marks) == 3
      {state, effects} = act(state, :archive)
      assert [%{kind: {_, :archive, sent, nil}}] = requests(effects)
      assert Enum.sort(sent) == [id(2), id(3), id(4)]

      state = answered(state, :conversations_act, result(2, [{id(3), :running}]))

      assert words(state) ==
               "Archived 2. 1 was skipped: it has unfinished work. Stop that first."

      assert Map.keys(state.sessions.marks) == [id(3)]
    end

    test "a refusal of one session says why" do
      state = opened() |> press(:down) |> press(:archive)
      state = answered(state, :conversations_act, result(0, [{id(2), :queued}]))
      assert words(state) =~ "Not archived: it has queued messages."
      assert id(2) in ids(state)
    end

    test "an answer that never came is not called done" do
      state = opened() |> press(:down) |> press(:archive)
      state = answered(state, :conversations_act, outcome(status: :outcome_unknown))
      assert words(state) =~ "cannot tell"
      assert out(state, :conversations_page) != nil
    end

    test "the answer is said after the page was closed" do
      state = opened() |> press(:down) |> keys([:archive, :escape])
      assert state.sessions == nil
      assert out(state, :conversations_act) != nil
      state = answered(state, :conversations_act, result(1))
      assert words(state) == "Archived 1."
    end

    test "p pins, and unpins only when all are pinned" do
      state = opened([row(1), row(2, pinned: true), row(3)])
      pin = fn state -> state |> act(:pin) |> elem(1) |> requests() |> hd() |> Map.get(:kind) end
      assert {_, :pin, _, _} = pin.(state)
      assert {_, :unpin, _, _} = pin.(press(state, :down))
      assert {_, :pin, _, _} = pin.(keys(state, [:down, :mark, :mark]))
    end

    test "rename edits in the row: 1 to 120 characters on one line" do
      state = opened() |> keys([:down, :rename])
      assert {:rename, _, %{text: "Session 2"}, nil} = state.sessions.mode

      blank = keys(state, [{:key, {:ctrl, "u"}}, {:text, " "}, :enter])
      assert {:rename, _, _, "A title needs" <> _} = blank.sessions.mode

      long = press(state, {:paste, String.duplicate("a", 200)})
      assert {:rename, _, %{text: "Session 2"}, "At most 120 characters."} = long.sessions.mode

      assert press(state, :enter).sessions.mode == :browse
      assert out(press(state, :enter), :conversations_act) == nil

      state = keys(state, [{:text, "b"}, :enter])
      wanted = [id(2)]
      assert %{kind: {_, :rename, ^wanted, "Session 2b"}} = out(state, :conversations_act)
      assert words(answered(state, :conversations_act, result(1))) == "Renamed to “Session 2b”."
    end

    test "a field stays open when its session leaves the list: letters never act on another" do
      state = opened() |> keys([:down, :archive, :rename])
      state = answered(state, :conversations_act, result(1))
      state = answered(state, :conversations_page, body([row(1), row(3), row(4)]))
      assert {:rename, _, %{text: "Session 2"}, nil} = state.sessions.mode
      assert ids(state) == [@open, id(2), id(3), id(4)]
      assert state.sessions.selected == id(2)

      state = keys(state, [{:text, "d"}, {:text, "y"}])
      assert {:rename, _, %{text: "Session 2dy"}, nil} = state.sessions.mode

      wanted = [id(2)]

      assert %{kind: {_, :rename, ^wanted, "Session 2dy"}} =
               out(press(state, :enter), :conversations_act)

      # Without a change, or with Esc, the list is read again and the row goes.
      state = press(state, :escape)
      assert state.sessions.mode == :browse
      state = answered(state, :conversations_page, body([row(1), row(3), row(4)]))
      assert ids(state) == [@open, id(3), id(4)]
    end

    test "a fork that arrives does not take the selection from a field" do
      state = opened() |> keys([:down, :fork, :rename])
      state = answered(state, :conversations_act, result(1, [], identifiers: [id(9)]))
      page = body([row(9), row(1), row(2), row(3)])
      state = answered(state, :conversations_page, page)
      assert state.sessions.selected == id(2)
      state = state |> press(:escape) |> answered(:conversations_page, page)
      assert state.sessions.selected == id(9)
    end

    test "a fork is selected when the list with it comes" do
      state = opened() |> press(:down) |> press(:fork)
      state = answered(state, :conversations_act, result(1, [], identifiers: [id(9)]))
      assert words(state) == "Forked “Session 2”."
      state = answered(state, :conversations_page, body([row(9), row(1), row(2)]))
      assert state.sessions.selected == id(9)
    end

    test "export names the place, and the serve's machine when attached" do
      state = opened() |> press(:down) |> press(:export)
      done = result(1)
      done = %{done | result: %{done.result | path: "/Users/dev/Downloads/a.md"}}

      assert words(answered(state, :conversations_act, done)) ==
               "Exported “Session 2” to ~/Downloads/a.md."

      assert words(answered(%{state | attached?: true}, :conversations_act, done)) =~
               "on the ncode serve machine."
    end

    test "an export to several folders names none of them" do
      state = opened() |> keys([:down, :mark, :mark, :export])
      kind = %DTO.CommandResult{kind: :conversations, done: 2, refused: [], path: nil}
      state = answered(state, :conversations_act, outcome(result: kind))
      assert words(state) == "Exported 2 to the folders of their projects."
    end

    test "at most 100 rows can be marked" do
      state = opened(Enum.map(1..130, &row/1)) |> press(:mark_all)
      assert map_size(state.sessions.marks) == 100
      assert words(state) =~ "100"
      assert press(state, :mark_all).sessions.marks == %{}
      state = keys(state, [:last, :mark])
      assert map_size(state.sessions.marks) == 100
      assert words(state) =~ "At most 100"
    end
  end

  describe "deleting" do
    defp preview(n, extra \\ []) do
      struct!(
        %DTO.ConversationPreview{id: id(n), title: "Session #{n}", runs: 5, messages: 48},
        extra
      )
    end

    defp question(state) do
      {:confirm, %{confirm: confirm}} = state.sessions.mode
      confirm
    end

    test "asks first, with the numbers, and Cancel has the focus" do
      state = opened([row(1), row(2), row(3)], size: {90, 30}) |> keys([:down, :delete])
      assert %{title: "Delete “Session 2”?", counting?: true, focus: :safe} = question(state)
      # The button does nothing before the numbers are there.
      assert press(state, :answer).sessions.mode == state.sessions.mode

      state = answered(state, :conversations_preview, preview(2, branches: 2))

      assert %{counting?: false, lines: [what, "This cannot be undone.", branches]} =
               question(state)

      assert what == "5 runs, 48 messages and the saved versions of files are removed."
      assert branches =~ "2 agent branches that were never merged stay in the project"

      assert press(state, :enter).sessions.mode == :browse
      assert out(press(state, :enter), :conversations_act) == nil

      wanted = [id(2)]
      assert %{kind: {_, :delete, ^wanted, nil}} = out(press(state, :answer), :conversations_act)

      assert %{kind: {_, :delete, ^wanted, nil}} =
               out(keys(state, [:toggle, :enter]), :conversations_act)
    end

    test "numbers that cannot be read do not lock the button" do
      state = opened() |> keys([:down, :delete])

      failed = %DTO.ConversationPreview{
        state: :error,
        error: SwarmCodeCLI.UI.DataSource.AdmissionError.new(:invalid_origin)
      }

      state = answered(state, :conversations_preview, failed)
      assert %{counting?: false, lines: ["Its numbers could not be read." | _]} = question(state)
      assert out(press(state, :answer), :conversations_act) != nil
    end

    test "several are counted, without numbers" do
      state = opened() |> keys([:down, :mark, :mark, :delete])
      assert %{title: "Delete 2 sessions?", counting?: false} = question(state)
      state = press(state, :answer)
      assert %{kind: {_, :delete, sent, nil}} = out(state, :conversations_act)
      assert length(sent) == 2
    end

    test "what was asked about goes, also when the list left it out meanwhile" do
      state = opened() |> keys([:down, :delete])
      state = answered(state, :conversations_preview, preview(2, []))
      state = put_in(state.read_model.home_revision, state.read_model.home_revision + 1)
      {state, _} = Reducer.update(state, {:sessions, {:wheel, 0}})
      state = answered(state, :conversations_page, body([row(1), row(3)]))
      refute id(2) in ids(state)
      wanted = [id(2)]
      assert %{kind: {_, :delete, ^wanted, nil}} = out(press(state, :answer), :conversations_act)
    end

    test "its numbers come also when the list left it out before they did" do
      state = opened() |> keys([:down, :delete])
      state = put_in(state.read_model.home_revision, state.read_model.home_revision + 1)
      {state, _} = Reducer.update(state, {:sessions, {:wheel, 0}})
      state = answered(state, :conversations_page, body([row(1), row(3)]))
      assert %{counting?: true} = question(state)
      state = answered(state, :conversations_preview, preview(2, []))
      assert %{counting?: false, lines: ["5 runs, 48 messages" <> _ | _]} = question(state)
    end

    test "the open session behind another view is opened first" do
      state = opened()
      state = answered(press(state, :delete), :conversations_preview, %{preview(1) | id: @open})
      {state, effects} = act(%{state | destination: :activity}, :answer)
      assert requests(effects) == []
      assert words(state) == "Open it first (Enter), then delete it."
    end

    test "on a screen too small to send, the open session is not called not ready" do
      state = opened([row(1), row(2)], size: {80, 14}) |> press(:delete)
      state = answered(state, :conversations_preview, %{preview(1) | id: @open})
      state = press(state, :answer)
      assert words(state) =~ "too small to delete the open session"
    end

    test "the open session among the marked ones loses its mark: d on its row works then" do
      state = opened() |> keys([:mark, :mark, :delete, :answer])
      state = answered(state, :conversations_act, result(1, [{@open, :open}]))
      assert words(state) =~ "Press d on its own row"
      assert state.sessions.marks == %{}
    end

    test "a session that works is refused at once, and the page stays" do
      state = opened([row(1, live: true), row(2)]) |> press(:delete)
      assert state.sessions.mode == :browse
      assert words(state) == "Not deleted: it has unfinished work. Stop that first."
    end

    test "the open session goes as /delete does, and the page with it" do
      state = opened() |> press(:delete)
      state = answered(state, :conversations_preview, %{preview(1) | id: @open})
      {state, effects} = act(state, :answer)
      assert state.sessions == nil
      assert [%{kind: {:dispatch, :send, "/delete", _, _}}] = requests(effects)
    end
  end

  describe "opening a session" do
    test "another of this project is asked for, and the page goes when it is there" do
      state = opened() |> press(:down)
      {state, effects} = act(state, :enter)
      wanted = id(2)
      assert [%{kind: {:conversation_open, ^wanted}} = request] = requests(effects)
      assert state.sessions != nil

      {refused, _} =
        answer(state, request, %DTO.Outcome{
          status: :rejected,
          error: SwarmCodeCLI.UI.DataSource.AdmissionError.new(:not_allowed),
          reason: %DTO.Refusal{
            code: "conversation_busy",
            text: "Open it now: ncode --resume 5e551000"
          }
        })

      assert refused.sessions != nil
      assert words(refused) =~ "ncode --resume"

      {state, _} = answer(state, request, outcome(identifiers: [id(2)]))
      assert state.destination == {:conversation, id(2)}
      assert state.sessions == nil
      assert Enum.all?(Map.values(state.requests), &(elem(&1.origin, 0) != :sessions))
    end

    test "until it is there, letters do nothing: they are meant for the session" do
      for leave <- [:enter, :new] do
        state = opened() |> keys([:down, leave])

        for verb <- [:archive, :pin, :new, :delete, :rename, :mark, :fork, :export, :enter] do
          {same, effects} = act(state, verb)
          assert {requests(effects), same.sessions.mode} == {[], :browse}
          assert same.sessions.marks == %{}
        end

        assert press(state, :down).sessions.selected == id(3)
        assert press(state, :escape).sessions == nil
      end
    end

    test "an agent's overlay and the page are never open together" do
      {state, _} = start(home?: false)
      state = workspace_ready(state, runs: [run("r", :running)])
      agent = %DTO.AgentSummary{id: "n", run_id: "r"}
      state = %{state | read_model: %{state.read_model | agents: %{"n" => agent}}}
      before = {state.focus, state.selection}

      {state, _} = Reducer.update(state, {:overlay_open, "r", "n"})
      assert state.overlay.node_id == "n"
      {state, _} = Reducer.update(state, :open_sessions)
      assert state.sessions != nil
      assert {state.overlay, {state.focus, state.selection}} == {nil, before}

      # Picked in Ctrl-P over the page: the page gives way.
      {state, _} = Reducer.update(state, {:overlay_open, "r", "n"})
      assert {state.sessions, state.overlay.node_id} == {nil, "n"}
    end

    test "/sessions typed before the conversation loaded opens the page once it has" do
      for {words, surface} <- [{"/sessions", :sessions}, {"/home", :home}] do
        {state, _} = start(home?: false)

        inputs =
          for(letter <- String.graphemes(words), do: Input.text_fragment(:press, letter, [])) ++
            [Input.key(:press, :enter, [])]

        state =
          Enum.reduce(inputs, state, fn input, state ->
            {:ok, action} = Keymap.resolve(input, state, %{})
            state |> Reducer.update(action) |> elem(0)
          end)

        assert state.deferred_send != nil
        assert state |> workspace_ready() |> State.surface() == surface
      end
    end

    test "a message kept until the conversation loaded goes out under the page" do
      {state, _} = start(home?: false)
      state = %{state | focus: "composer"}

      state =
        for input <- [Input.text_fragment(:press, "h", []), Input.key(:press, :enter, [])],
            reduce: state do
          state ->
            {:ok, action} = Keymap.resolve(input, state, %{})
            state |> Reducer.update(action) |> elem(0)
        end

      assert state.deferred_send != nil
      {state, _} = Reducer.update(state, :open_sessions)
      state = workspace_ready(state)
      assert state.deferred_send == nil
      assert out(state, :dispatch) != nil
      assert state.sessions != nil
    end

    test "the open one just closes the page" do
      assert press(opened(), :enter).sessions == nil
    end

    test "one of another project is copied, as is any with y" do
      rows = [row(1), row(2, project_id: @elsewhere, root_path: "/Users/dev/other")]
      {state, effects} = opened(rows) |> press(:down) |> act(:enter)
      assert {:copy, "ncode ~/other -r 5e551000"} in effects
      assert words(state) =~ "Copied: ncode ~/other -r 5e551000 "

      {_, effects} = opened() |> press(:down) |> act(:copy)
      assert {:copy, "ncode ~/shop -r 5e551000"} in effects
    end

    test "one without a project says so" do
      rows = [row(1), row(2, project_id: nil, root_path: nil)]
      {state, effects} = opened(rows) |> press(:down) |> act(:enter)
      assert effects == []
      assert words(state) =~ "no project"
    end

    test "Ctrl-N goes to the first row that waits, and says when none does" do
      assert words(press(opened(), :next_need)) == "Nothing waits for you."
      state = opened([row(1), row(2), row(3, waiting: 1)]) |> press(:next_need)
      assert state.sessions.selected == id(3)
    end
  end

  describe "the preview" do
    test "is asked for when the selection rests, one at a time" do
      state = opened()
      {timer, @open} = state.sessions.rest
      {state, effects} = act(state, :down)
      wanted = id(2)
      assert {:cancel_timer, timer} in effects
      assert {next, ^wanted} = state.sessions.rest
      assert out(state, :conversations_preview) == nil

      {state, effects} = Reducer.update(state, {:timer_fired, next})
      assert [%{kind: {:conversations_preview, ^wanted, _}}] = requests(effects)
      state = answered(state, :conversations_preview, preview(2))
      assert Sessions.preview(state.sessions, row(2)).messages == 48
      # Resting on it again asks nothing.
      assert state.sessions.rest == nil
      refute Enum.any?(elem(act(state, :mark_all), 1), &match?({:start_timer, _, _, _}, &1))
    end

    test "is not asked for on a screen that does not show it" do
      state = opened([row(1), row(2)], size: {100, 30})
      assert state.sessions.rest == nil
    end
  end
end
