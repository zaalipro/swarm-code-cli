defmodule SwarmCodeCLI.Release.Pass89aA1NoticeTest do
  @moduledoc """
  pass 89a admission lane (A1): attached to `ncode serve`, a switch into a
  conversation an idle serve session holds is refused with the service's
  words (`PersistedBackend.resume_words/2`), and the TUI shows them as one
  line on the status row (the toast), clipped at the terminal's width. The
  recovery comes first, so the whole `ncode --resume ID` is on screen at 80
  and at 120 columns: on Home (a row's Enter, `conversation.open`) and in a
  conversation (`/resume ID`, a dispatch the service refuses). The words
  are the daemon's own, so a change that pushes the command past the edge
  fails here.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.OrbitHelpers

  alias SwarmCode.Daemon.Service.PersistedBackend
  alias SwarmCodeCLI.Cli020EHelpers, as: H
  alias SwarmCodeCLI.UI.{Drafts, Editor, Keymap, Reducer}
  alias SwarmCodeCLI.UI.DataSource.{AdmissionError, DTO}

  @widths [80, 120]

  defp routes(id),
    do: [
      {:plain, "ncode --resume #{id}"},
      {:wait, "ncode --resume #{id}"},
      {{:folders, ["/Users/dev/notes"]}, "ncode --resume #{id}"}
    ]

  defp refused(request, words),
    do: %DTO.Outcome{
      request_id: request.request_id,
      status: :rejected,
      error: AdmissionError.new(:not_allowed),
      reason: %DTO.Refusal{code: "busy", text: words}
    }

  defp on_screen?(state, command),
    do: Enum.any?(H.screen(state), &String.contains?(&1, command))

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

  test "Home: a refused open shows the whole ncode --resume command at 80 and 120 columns" do
    target = summary(3).id

    for width <- @widths, {route, command} <- routes(target) do
      state = home(width)
      {state, effects} = step(state, {:home, {:open_row, 3}})
      assert [open] = commands(effects, :conversation_open)
      words = PersistedBackend.resume_words(target, route)
      {state, _} = respond(state, open, refused(open, words))

      assert state.notice == {:command_feedback, words}
      assert state.home != nil
      assert on_screen?(state, command), "the command is not whole at #{width} columns"
    end
  end

  test "a refused /resume ID shows the whole ncode --resume command at 80 and 120 columns" do
    target = summary(3).id

    for width <- @widths, {route, command} <- routes(target) do
      {state, effects} = send_draft(conversation(width), "/resume #{target}")
      assert [dispatch] = commands(effects, :dispatch)
      words = PersistedBackend.resume_words(target, route)
      {state, _} = respond(state, dispatch, refused(dispatch, words))

      assert state.notice == {:command_feedback, words}
      assert on_screen?(state, command), "the command is not whole at #{width} columns"
    end
  end
end
