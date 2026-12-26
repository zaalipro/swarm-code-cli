defmodule SwarmCodeCLI.UI.Cli020.D12LastGoodFrameTest do
  @moduledoc """
  cli020 D12 (tui-code-8): a failed screen update keeps the last good scene
  and says so; five failures in a row close what is open over the
  conversation, one page at a time, and the session only when every page was
  closed once and the screen still cannot be drawn.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias SwarmCodeCLI.Test.Cli020Runtime
  alias SwarmCodeCLI.UI.{Input, Keymap, MainView, Projector, Scroll, SessionRuntime}
  alias SwarmCodeCLI.UI.DataSource.DTO
  alias SwarmCodeCLI.UI.DataSource.Fake.Script

  @chat Script.id(:a1)
  @swarm Script.id(:a2)

  # Fails the calls whose numbers are in `failing` (counted from 1).
  defp projector(failing) do
    counter = :counters.new(1, [])

    fun = fn ui ->
      :counters.add(counter, 1, 1)

      if :counters.get(counter, 1) in failing,
        do: raise("projector stub failure"),
        else: Projector.project(ui)
    end

    {fun, counter}
  end

  defp poke(runtime),
    do: Cli020Runtime.effect(runtime, {:paste_image, Cli020Runtime.conversation()})

  test "two failures then a success keep the session and the last good scene" do
    {fun, counter} = projector([2, 3])
    runtime = Cli020Runtime.start(projector: fun, os_type: {:unix, :linux}, env: %{})
    [{:latest, revision, _good}] = :ets.lookup(:sys.get_state(runtime).slot, :latest)
    poke(runtime)
    state = wait(runtime, fn s -> :counters.get(counter, 1) >= 4 and s.scene_failures == 0 end)
    assert state.phase == :running
    # The slot kept the good scene through the failures, then took a new one.
    assert [{:latest, newer, _}] = :ets.lookup(state.slot, :latest)
    assert newer > revision
    assert :counters.get(counter, 1) >= 4
  end

  test "the failure says so on the status line" do
    {fun, _counter} = projector([2])
    runtime = Cli020Runtime.start(projector: fun, os_type: {:unix, :linux}, env: %{})
    poke(runtime)

    state =
      wait(runtime, fn s ->
        s.ui.notice == {:command_feedback, "A screen update failed; showing the last good one."}
      end)

    assert state.phase == :running
  end

  test "a screen that never draws closes the session, each page of it tried once" do
    {fun, counter} = projector(Enum.to_list(2..1_000))
    runtime = Cli020Runtime.start(projector: fun, os_type: {:unix, :linux}, env: %{})
    poke(runtime)
    state = wait(runtime, fn s -> s.phase != :running end)
    assert state.phase != :running
    assert state.scene_failures == 5
    # The conversation opened on All runs; behind them is the chat, and nothing more.
    assert :counters.get(counter, 1) == 1 + 2 * 5
  end

  test "a page that is still there after it was closed ends the session" do
    runtime = undrawable(&(MainView.of(&1) == :runs))

    # Two swarms and no chat: there is nothing behind All runs.
    :sys.replace_state(runtime, fn state ->
      put_in(state.ui.read_model.runs[@chat].kind, :swarm)
    end)

    poke(runtime)
    state = wait(runtime, fn s -> s.phase != :running end)
    assert state.phase != :running
    assert MainView.of(state.ui) == :runs
  end

  # The error and its call hold the state that could not be drawn: the conversation.
  test "the log says what failed and where, never the text that was on screen" do
    counter = :counters.new(1, [])

    fun = fn ui ->
      :counters.add(counter, 1, 1)
      if :counters.get(counter, 1) == 2, do: only_atoms("MARKER-ON-SCREEN")
      Projector.project(ui)
    end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        runtime = Cli020Runtime.start(projector: fun, os_type: {:unix, :linux}, env: %{})
        poke(runtime)
        wait(runtime, fn s -> :counters.get(counter, 1) >= 3 and s.scene_failures == 0 end)
      end)

    assert log =~ "the screen update raised: (FunctionClauseError)"
    assert log =~ "only_atoms/1"
    assert log =~ "d12_last_good_frame_test.exs:"
    refute log =~ "MARKER"
  end

  defp only_atoms(value) when is_atom(value), do: value

  # The owner's session ended on a settings page that could not be drawn.
  test "a settings page or a dialog that cannot be drawn closes, the session goes on" do
    over? = fn ui -> ui.settings != nil or ui.layers != [] end

    fun = fn ui ->
      if over?.(ui), do: raise("projector stub failure"), else: Projector.project(ui)
    end

    runtime = Cli020Runtime.start(projector: fun, os_type: {:unix, :linux}, env: %{})

    for key <- [2, 1] do
      SessionRuntime.input(runtime, Input.key({:function, key}))
      state = wait(runtime, &(match?({_, "This page" <> _}, &1.ui.notice) and not over?.(&1.ui)))

      assert {:command_feedback, "This page could not be drawn, so it was closed." <> _} =
               state.ui.notice

      state = wait(runtime, &(&1.scene_failures == 0))
      assert state.phase == :running
      refute over?.(state.ui)
      :sys.replace_state(runtime, &put_in(&1.ui.notice, nil))
    end
  end

  test "an agent's page that cannot be drawn closes, the conversation is as it was" do
    runtime = undrawable(&(&1.overlay != nil))
    :ok = SessionRuntime.action(runtime, {:main_view, {:open, :assistant}})
    put_agent(runtime)
    type(runtime, "a draft to keep")
    scroll = %Scroll{follow?: false, anchor: {"message-A-1", 0, :top}}
    :sys.replace_state(runtime, &put_in(&1.ui.scrolls[:main], scroll))
    before = SessionRuntime.snapshot(runtime)

    log = closing(runtime, {:overlay_open, @swarm, "agent-1"})
    ui = SessionRuntime.snapshot(runtime)

    assert ui.overlay == nil
    assert Keymap.draft_text(ui) == "a draft to keep"
    assert ui.focus == before.focus
    assert ui.scrolls[:main] == scroll
    assert MainView.of(ui) == {:entry, :assistant}
    assert log =~ "closed what could not be drawn (in front: an agent)"
    refute log =~ "a draft to keep"
    refute log =~ "MARKER"
  end

  test "an opened run that cannot be drawn gives way to All runs, and those to the chat" do
    runtime = undrawable(&(MainView.of(&1) == {:entry, {:run, @swarm}}))
    type(runtime, "a draft to keep")
    log = closing(runtime, {:main_view, {:open, {:run, @swarm}}})
    ui = SessionRuntime.snapshot(runtime)

    assert MainView.of(ui) == :runs
    assert ui.runs_cursor == {:run, @swarm}
    assert Keymap.draft_text(ui) == "a draft to keep"
    assert ui.focus == "composer"
    assert log =~ "(in front: an opened run, :swarm)"
    refute log =~ ui.read_model.runs[@swarm].title
    refute log =~ "a draft to keep"

    :sys.replace_state(runtime, fn state ->
      %{state | projector: failing_on(&(MainView.of(&1) == :runs))}
    end)

    log = closing(runtime, {:main_view, {:move, :up}})
    ui = SessionRuntime.snapshot(runtime)
    assert MainView.of(ui) == {:entry, :assistant}
    assert ui.scrolls[:main].follow?
    assert Keymap.draft_text(ui) == "a draft to keep"
    assert log =~ "(in front: All runs)"
  end

  test "an opened run that closes gives back its watch and the rows only it had" do
    runtime = undrawable(fn _ui -> false end)
    :ok = SessionRuntime.action(runtime, {:main_view, {:open, {:run, @swarm}}})
    opened = wait(runtime, &(&1.ui.watches.inspector.status == :ready)).ui
    assert opened.watches.inspector.scope.id == @swarm
    assert is_map_key(opened.read_model.coverage, :inspector)

    :sys.replace_state(runtime, fn state ->
      %{state | projector: failing_on(&(MainView.of(&1) == {:entry, {:run, @swarm}}))}
    end)

    closed(runtime, fn -> poke(runtime) end)
    ui = SessionRuntime.snapshot(runtime)
    assert MainView.of(ui) == :runs
    assert ui.watches.inspector.scope == nil
    refute is_map_key(ui.read_model.coverage, :inspector)
    # The service hears it too: a watch opens and closes as often as the run does.
    assert is_binary(opened.watches.inspector.watch_ref)
    assert ui.watches.inspector.watch_ref == nil
  end

  test "the badges, the list of files and Activity close too" do
    runtime = undrawable(&(&1.hint != nil))
    type(runtime, "see @li")

    log = closing(runtime, {:hint, :open})
    ui = SessionRuntime.snapshot(runtime)
    assert ui.hint == nil
    assert log =~ "(in front: the badges)"

    :sys.replace_state(runtime, fn state ->
      %{state | projector: failing_on(&SwarmCodeCLI.UI.Reducer.PathCompletion.open?/1)}
    end)

    log = files_closing(runtime)
    ui = SessionRuntime.snapshot(runtime)
    assert ui.path_completion.dismissed?
    assert Keymap.draft_text(ui) == "see @li"
    assert log =~ "(in front: the list of files)"
    refute log =~ "MARKER"

    :sys.replace_state(runtime, fn state ->
      %{state | projector: failing_on(&(&1.destination == :activity))}
    end)

    log = closing(runtime, {:navigate, :activity})
    ui = SessionRuntime.snapshot(runtime)
    assert ui.destination == {:conversation, Cli020Runtime.conversation()}
    assert Keymap.draft_text(ui) == "see @li"
    assert log =~ "(in front: Activity)"
  end

  defp failing_on(undrawable?) do
    fn ui ->
      if undrawable?.(ui), do: raise("projector stub failure"), else: Projector.project(ui)
    end
  end

  defp undrawable(undrawable?),
    do:
      Cli020Runtime.start(projector: failing_on(undrawable?), os_type: {:unix, :linux}, env: %{})

  # What the log says while `action` opens a page that cannot be drawn and it closes.
  defp closing(runtime, action) do
    closed(runtime, fn -> :ok = SessionRuntime.action(runtime, action) end)
  end

  defp type(runtime, text) do
    :ok = SessionRuntime.action(runtime, {:focus_region, "composer"})
    :ok = SessionRuntime.input(runtime, Input.paste(text))
    assert Keymap.draft_text(SessionRuntime.snapshot(runtime)) == text
  end

  defp files_closing(runtime) do
    closed(runtime, fn ->
      :sys.replace_state(runtime, fn %{ui: ui} = state ->
        {key, query} = SwarmCodeCLI.UI.Reducer.PathCompletion.context(ui)

        files = %{
          key: key,
          query: query,
          items: [%{id: "lib/MARKER.ex", label: "lib/MARKER.ex", directory?: false}],
          index: 0,
          request_id: nil,
          dismissed?: false
        }

        %{state | ui: %{ui | path_completion: files}}
      end)

      poke(runtime)
    end)
  end

  defp closed(runtime, fun) do
    :sys.replace_state(runtime, &put_in(&1.ui.notice, nil))

    ExUnit.CaptureLog.capture_log(fn ->
      fun.()

      # Until the screen without the page was drawn, which forgets what was given up.
      state =
        wait(runtime, &(match?({_, "This page" <> _}, &1.ui.notice) and &1.given_up == []))

      assert {:command_feedback, "This page could not be drawn, so it was closed." <> _} =
               state.ui.notice

      assert state.given_up == []
      assert state.phase == :running
    end)
  end

  defp put_agent(runtime) do
    agent = %DTO.AgentSummary{
      id: "agent-1",
      run_id: @swarm,
      name: "MARKER-AGENT",
      role: :worker,
      depth: 1,
      started_at: 1_000,
      revision: 1,
      state: :running,
      panel_state: :working
    }

    :sys.replace_state(runtime, &put_in(&1.ui.read_model.agents["agent-1"], agent))
  end

  defp wait(runtime, fun, attempts \\ 200)
  defp wait(runtime, _fun, 0), do: :sys.get_state(runtime)

  defp wait(runtime, fun, n) do
    state = :sys.get_state(runtime)
    if fun.(state), do: state, else: receive(after: (10 -> wait(runtime, fun, n - 1)))
  end
end
