defmodule SwarmCodeCLI.Release.Pass89aA1NoticeTest do
  @moduledoc """
  pass 89a admission lane (A1): attached to `ncode serve`, a switch into a
  conversation an idle serve session holds is refused with the service's
  words (`PersistedBackend.resume_words/2`), and the TUI shows them as one
  line on the status row (the toast), clipped at the terminal's width. When
  it opens and the whole `ncode --resume ID` come first, so both are on
  screen at 80 and at 120 columns (and the folders' way at 120): on Home (a
  row's Enter, `conversation.open`) and in a conversation (`/resume ID`, a
  dispatch the service refuses). The words are the daemon's own, so a change
  that pushes the condition or the command past the edge fails here, and
  they always fit the client's refusal bound (`DTO.Refusal`, 500 bytes).
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.OrbitHelpers

  alias SwarmCode.Daemon.Service.PersistedBackend
  alias SwarmCodeCLI.Cli020EHelpers, as: H
  alias SwarmCodeCLI.UI.{Drafts, Editor, Keymap, Reducer}
  alias SwarmCodeCLI.UI.DataSource.{AdmissionError, DTO}

  @widths [80, 120]

  # Each route's words and what must be read whole at each width: when it
  # opens with the whole command at 80, and the folders' way at 120 too.
  defp routes(id) do
    now = "Open it now: ncode --resume #{id}"
    wait = "After pending work ends: ncode --resume #{id}"
    folders = wait <> ", or now with its --add-dir folders"

    [
      {:plain, %{80 => [now], 120 => [now]}},
      {:wait, %{80 => [wait], 120 => [wait]}},
      {:unknown, %{80 => [wait], 120 => [wait]}},
      {{:folders, ["/Users/dev/notes"]}, %{80 => [wait], 120 => [folders]}},
      {{:folders, long_roots()}, %{80 => [wait], 120 => [folders]}}
    ]
  end

  # Four distinct folders of 120 bytes each (eight are allowed, of up to
  # 4,096 bytes): listed, the words would pass the client's bound.
  defp long_roots,
    do: for(n <- 1..4, do: "/Users/dev/" <> String.duplicate("#{n}", 109))

  test "the words always fit the client's refusal bound and decode" do
    target = summary(3).id

    for {route, _visible} <- routes(target) do
      words = PersistedBackend.resume_words(target, route)
      assert byte_size(words) <= 500

      assert {:ok, %DTO.Refusal{text: ^words}} =
               DTO.Refusal.decode(%{"code" => "busy", "text" => words})
    end

    # Folders are listed only while the words stay inside the bound.
    listed = PersistedBackend.resume_words(target, {:folders, ["/Users/dev/notes"]})
    assert listed =~ "(/Users/dev/notes)"
    unlisted = PersistedBackend.resume_words(target, {:folders, long_roots()})
    refute unlisted =~ "/Users/dev/"
  end

  defp refused(request, words),
    do: %DTO.Outcome{
      request_id: request.request_id,
      status: :rejected,
      error: AdmissionError.new(:not_allowed),
      reason: %DTO.Refusal{code: "busy", text: words}
    }

  defp on_screen?(state, text),
    do: Enum.any?(H.screen(state), &String.contains?(&1, text))

  # Home open, the overview answered, four conversations listed.
  defp home(width) do
    {state, _} = start(size: {width, 36})
    {state, effects} = step(state, :boot)
    [request] = queries(effects, :home_overview)
    {state, _} = answer_overview(state, request)
    put_conversations(state, Enum.map(1..4, &summary/1))
  end

  # A conversation in view, Home closed, the workspace delivered.
  defp conversation(width) do
    {state, _} = start(size: {width, 30}, home?: false)
    workspace_ready(state)
  end

  defp send_draft(state, text) do
    key = {conversation_id(), :main}
    {state, _} = Reducer.update(state, {:editor, key, {:insert, text}})
    assert Editor.text(Drafts.fetch(state.drafts, key).editor) == text
    intent = {:dispatch, :send, text, :main, []}
    {:ok, action} = Keymap.activate({:intent, intent}, state, %{"send" => {:intent, intent}})
    Reducer.update(state, action)
  end

  test "Home: a refused open shows when it opens and the whole command at 80 and 120 columns" do
    target = summary(3).id

    for width <- @widths, {route, visible} <- routes(target) do
      state = home(width)
      {state, effects} = step(state, {:home, {:open_row, 3}})
      assert [open] = commands(effects, :conversation_open)
      words = PersistedBackend.resume_words(target, route)
      {state, _} = respond(state, open, refused(open, words))

      assert state.notice == {:command_feedback, words}
      assert state.home != nil

      for text <- Map.fetch!(visible, width),
          do: assert(on_screen?(state, text), "not whole at #{width} columns: #{text}")
    end
  end

  test "a refused /resume ID shows when it opens and the whole command at 80 and 120 columns" do
    target = summary(3).id

    for width <- @widths, {route, visible} <- routes(target) do
      {state, effects} = send_draft(conversation(width), "/resume #{target}")
      assert [dispatch] = commands(effects, :dispatch)
      words = PersistedBackend.resume_words(target, route)
      {state, _} = respond(state, dispatch, refused(dispatch, words))

      assert state.notice == {:command_feedback, words}

      for text <- Map.fetch!(visible, width),
          do: assert(on_screen?(state, text), "not whole at #{width} columns: #{text}")
    end
  end
end
