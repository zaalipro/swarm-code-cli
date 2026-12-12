defmodule SwarmCodeCLI.UI.Pass89aAttachedQuitTest do
  @moduledoc """
  pass 89a: a session attached to `ncode serve` leaves the runs running
  there, so its quit does not offer to stop them and its `/` list and `/help`
  say so; a session that owns its runtime still asks, as before.
  """
  use ExUnit.Case, async: true
  import SwarmCodeCLI.UI.Pass73Helpers

  alias SwarmCodeCLI.UI.{Reducer, SlashPalette, Switcher}
  alias SwarmCodeCLI.UI.DataSource.DTO
  alias SwarmCodeCLI.UI.Projector.Dialog

  defp quit(state), do: state |> press!(ctrl("c")) |> press(ctrl("c"))

  # The help sheet opened the way /help opens it: help_lines/2 describes the
  # layers below :help, so the layer must be on the stack.
  defp help_text(state) do
    {help, _effects} = Reducer.update(state, {:open_layer, :help})
    assert [:help | _] = help.layers
    help |> Dialog.help_lines(160) |> Enum.join("\n")
  end

  # The shell watch's fact: 3 live runs in the session, 2 of them elsewhere.
  defp with_elsewhere(state),
    do: put_in(state.read_model.elsewhere, %DTO.Elsewhere{total: 3, live: 2, waiting: []})

  test "attached, a quit with a live run closes at once" do
    state = ready([run("r", :running, actions: [])], init: [attached?: true])
    {state, effects} = quit(state)
    assert state.lifecycle == :closing
    assert state.quit_live_runs == 0
    assert {:detach, 0} in effects
  end

  test "owning its runtime, a quit with a live run still asks" do
    state = ready([run("r", :running, actions: [])])
    {state, _effects} = quit(state)
    assert [{:unsent_changes, :detach} | _] = state.layers
    assert state.quit_live_runs == 1
  end

  test "attached, a quit with unsent work asks about the work only" do
    state =
      ready([run("r", :running, actions: [])], init: [attached?: true])
      |> type("keep me")
      |> with_elsewhere()

    {next, effects} = Reducer.update(state, {:quit_requested, :detach})
    assert [{:unsent_changes, :detach} | _] = next.layers
    assert next.lifecycle == :running
    assert {next.quit_live_runs, next.quit_live_elsewhere} == {0, 0}
    assert text(next) == "keep me"
    refute {:detach, 0} in effects

    # The same fact in a session that owns its runtime reaches both counters.
    owned = ready([run("r", :running, actions: [])]) |> type("keep me") |> with_elsewhere()
    {owned, _effects} = Reducer.update(owned, {:quit_requested, :detach})
    assert {owned.quit_live_runs, owned.quit_live_elsewhere} == {3, 2}
  end

  test "attached, /quit with a stoppable live run detaches and sends no request" do
    {state, effects} =
      ready([run("r", :running)], init: [attached?: true]) |> type("/quit") |> send()

    assert state.lifecycle == :closing
    assert {:detach, 0} in effects
    assert requests(effects) == []
  end

  test "attached? must be a boolean" do
    assert_raise ArgumentError, fn -> booting(init: [attached?: :yes]) end
  end

  test "attached, the / list says /quit leaves the runs going in ncode serve" do
    attached = ready([], init: [attached?: true]) |> type("/qu")
    quit = Enum.find(SlashPalette.entries(attached), &(&1.name == "quit"))
    assert quit.desc == "Leave ncode; the runs keep going in ncode serve"

    own = ready([]) |> type("/qu")
    quit = Enum.find(SlashPalette.entries(own), &(&1.name == "quit"))
    assert quit.desc =~ "running work of this session stops"
  end

  test "attached, /help says /quit leaves the runs going in ncode serve" do
    attached = help_text(ready([], init: [attached?: true]))
    assert attached =~ ~r/\/quit\s+Leave ncode; the runs keep going in ncode serve/
    refute attached =~ "running work of this session stops"

    own = help_text(ready([]))
    assert own =~ ~r/\/quit\s+Leave ncode; running work of this session stops/
    refute own =~ "the runs keep going in ncode serve"
  end

  ## pass 89a (Gate B B09): the plain presenter cannot attach to ncode serve

  @plain_words "The plain presenter cannot attach to ncode serve; use ncode -p."

  test "attached, Shift-P's handoff is a notice and nothing exits" do
    state = ready([run("r", :running, actions: [])], init: [attached?: true]) |> type("keep me")
    {next, effects} = Reducer.update(state, {:presenter_handoff_requested, :plain})
    assert next.notice == {:command_feedback, @plain_words}
    assert effects == []
    assert next.lifecycle == :running
    assert next.exit_pending == nil
    assert next.layers == state.layers
    assert text(next) == "keep me"

    # A confirmation that was never offered does nothing either.
    assert {^next, []} = Reducer.update(next, {:presenter_handoff_confirmed, :plain})
  end

  test "owning its runtime, the handoff still hands off" do
    {next, effects} = Reducer.update(ready([]), {:presenter_handoff_requested, :plain})
    assert next.lifecycle == :closing
    assert {:presenter_handoff, :plain} in effects
    refute next.notice == {:command_feedback, @plain_words}
  end

  test "attached, the switcher and the help sheet do not offer the plain presenter" do
    plain = {:local, {:presenter_handoff_requested, :plain}}
    attached = ready([], init: [attached?: true])
    own = ready([])

    refute Enum.any?(Switcher.catalogue(attached), &(&1.target == plain))
    assert Enum.any?(Switcher.catalogue(own), &(&1.target == plain))

    # The binding's context is the transcript (select mode).
    refute help_text(%{attached | focus: "main"}) =~ "plain presenter"
    assert help_text(%{own | focus: "main"}) =~ "Hand off to the plain presenter"
  end
end
