defmodule SwarmCodeCLI.UI.KeyWindowTest do
  @moduledoc """
  Ctrl-/ shows the keys of the place it was pressed in, Enter changes one, Esc
  closes it.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers, only: [screen_text: 1]
  import SwarmCodeCLI.UI.Pass73Helpers

  alias SwarmCodeCLI.UI.{Capabilities, Effect, Input, KeyWindow, LayerSpec, Projector, Size}
  alias SwarmCodeCLI.UI.Init.Preferences
  alias SwarmCodeCLI.UI.Keymap.{Bindings, Overrides}

  @open Input.text_fragment(:press, "/", [:control])
  @enter Input.key(:enter)
  @esc Input.key(:escape)

  defp window(%{layers: [{:keys, window} | _]}), do: window
  defp opened(state \\ ready()), do: press!(state, @open)

  defp search(state, words),
    do: Enum.reduce(String.graphemes(words), state, &press!(&2, letter(&1)))

  defp selected(state), do: KeyWindow.selected(state, window(state))
  defp said(state), do: state |> window() |> Map.fetch!(:said) |> elem(0)
  defp saved(effects), do: for({:save_preferences, %{keys: keys}} <- effects, do: keys)

  # The search leaves one row, and Enter waits for its key.
  defp changing(state \\ opened(), words) do
    state = search(state, words)
    assert [_] = KeyWindow.rows(state, window(state))
    press!(state, @enter)
  end

  test "Ctrl-/ opens it however the terminal spells the key, and closes it again" do
    for {code, mods} <- [
          {"/", [:control]},
          {"_", [:control]},
          {"?", [:control]},
          {"/", [:control, :shift]},
          {"?", [:control, :shift]}
        ] do
      key = Input.text_fragment(:press, code, mods)
      state = press!(ready(), key)
      assert window(state).context == :composer
      assert press!(state, key).layers == []
    end
  end

  test "it shows the place's keys, the session's first" do
    state = opened()
    screen = screen_text(state)
    assert screen =~ "Keys · Composer"
    assert screen =~ "Enter changes the key"
    assert screen =~ "Esc closes"

    labels = Enum.map(KeyWindow.rows(state, window(state)), & &1.label)
    assert "Run mode" in Enum.take(labels, 12)
    assert length(labels) == length(Enum.uniq(Enum.map(Bindings.for_context(:composer), & &1.id)))

    transcript = press!(%{ready() | focus: "main"}, @open)
    assert window(transcript).context == :main
    assert screen_text(transcript) =~ "Keys · " <> KeyWindow.title(window(transcript))
  end

  test "Esc closes it, the draft and the focus as they were" do
    state = ready() |> type("half a thought") |> opened()
    closed = press!(state, @esc)
    assert closed.layers == []
    assert closed.focus == "composer"
    assert text(closed) == "half a thought"
  end

  test "letters search labels, words and keys, and never reach the draft" do
    state = search(opened(), "run mode")
    assert selected(state).id == "cycle_run_mode"
    assert screen_text(state) =~ "Search  run mode"
    assert text(state) == ""

    assert selected(search(opened(), "ctrl-o")).id == "cycle_tool_calls"
    assert screen_text(search(opened(), "zzz")) =~ "No key here is called that."

    state =
      search(opened(), "zz") |> press!(Input.key(:backspace)) |> press!(Input.key(:backspace))

    assert window(state).query == ""
  end

  test "the arrows move, and stop at both ends" do
    state = opened()
    assert window(press!(state, Input.key(:up))).selected == 0
    assert window(press!(state, Input.key(:down))).selected == 1
    last = length(KeyWindow.rows(state, window(state))) - 1
    state = press!(state, Input.key(:end))
    assert window(state).selected == last
    assert window(press!(state, Input.key(:down))).selected == last
    assert window(press!(state, Input.key(:page_up))).selected == last - 10
    assert window(press!(state, Input.key(:home))).selected == 0
  end

  test "Enter takes a new key: it is saved, works at once and stands in the row" do
    state = changing("next run mode")
    assert screen_text(state) =~ "press a key…"
    assert screen_text(state) =~ "Press the new key · Esc keeps the old one"

    {state, effects} = press(state, Input.key({:function, 6}))
    assert saved(effects) == [%{"cycle_run_mode" => ["F6"]}]
    assert Enum.all?(effects, &match?({:ok, _}, Effect.validate(&1)))
    assert state.prefs["keys"] == %{"cycle_run_mode" => ["F6"]}
    assert said(state) == "“Run mode” is F6 now."
    assert %{keys: "F6", changed?: true} = selected(state)
    assert screen_text(state) =~ "changed · F6"

    state = press!(state, @esc)
    {_state, effects} = press(state, Input.key({:function, 6}))
    assert [{:command, %{kind: {:dispatch, :send, "/plan", :main, []}}} | _] = effects
    assert {^state, []} = press(state, ctrl("y"))
  end

  test "a key another action has is offered as a swap" do
    asked = changing("next run mode") |> press!(ctrl("v"))
    assert screen_text(asked) =~ ~s(Ctrl-V is taken by "Paste image")
    assert screen_text(asked) =~ "swap: "

    {swapped, effects} = press(asked, letter("s"))
    assert saved(effects) == [%{"cycle_run_mode" => ["Ctrl-V"], "paste_image" => ["Ctrl-Y"]}]
    assert Overrides.effective_keys(swapped.key_overrides, :paste_image) == [{"y", [:control]}]

    again = press!(asked, letter("k"))
    assert window(again).capture.phase == :capture
  end

  # The logs' key works in the transcript too, where Ctrl-Y is a line up.
  test "a swap the other action cannot take is not offered, and s is no answer" do
    asked = changing("next run mode") |> press!(ctrl("o"))
    assert screen_text(asked) =~ ~s(Ctrl-O is taken by "Logs")
    refute screen_text(asked) =~ "swap: "
    assert window(press!(asked, letter("s"))) == window(asked)

    {taken, effects} = press(asked, letter("r"))
    assert saved(effects) == [%{"cycle_run_mode" => ["Ctrl-O"], "cycle_tool_calls" => []}]
    taken = Enum.reduce(1..13, taken, fn _, state -> press!(state, Input.key(:backspace)) end)
    assert %{keys: "no key"} = selected(search(taken, "tool calls in"))
  end

  test "Esc gives up a change and stays; Ctrl-C does the same; a held Enter is no key" do
    state = changing("next run mode")
    assert press!(state, @enter) == state

    for key <- [@esc, ctrl("c")] do
      kept = press!(state, key)
      assert window(kept).capture == nil
      assert kept.key_overrides == state.key_overrides
    end
  end

  test "a letter that types here, and a key with ⌘, are refused with words" do
    state = changing("next run mode")
    refused = press!(state, letter("m"))
    assert screen_text(refused) =~ "m types here: use Ctrl, Alt or an F-key"

    command = press!(state, Input.text_fragment(:press, "k", [:super]))
    assert screen_text(command) =~ "is the terminal's own: use Ctrl, Alt or an F-key"
    assert command.key_overrides == state.key_overrides

    assert window(press!(refused, letter("k"))).capture.phase == :capture
  end

  test "a fixed key says so" do
    state = opened() |> search("send") |> then(&press!(&1, Input.key(:home)))
    row = Enum.find(KeyWindow.rows(state, window(state)), & &1.fixed?)
    at = Enum.find_index(KeyWindow.rows(state, window(state)), &(&1 == row))
    state = Enum.reduce(1..at//1, state, fn _, state -> press!(state, Input.key(:down)) end)
    assert screen_text(state) =~ "this key is fixed"
    assert said(press!(state, @enter)) == ~s("#{row.label}" cannot be remapped)
  end

  test "Ctrl-R gives a key back, unless another action has it by now" do
    keys = %{"cycle_run_mode" => ["F6"], "paste_image" => ["Ctrl-Y"]}
    state = %{ready() | prefs: %{"keys" => keys}, key_overrides: Overrides.compile(keys)}
    state = opened(state)

    held = state |> search("next run mode") |> press!(ctrl("r"))
    assert said(held) == "Ctrl-Y is “Paste image” now: change that first."
    assert held.key_overrides == state.key_overrides

    {state, effects} = state |> search("ctrl-y") |> press(ctrl("r"))
    assert saved(effects) == [%{"cycle_run_mode" => ["F6"]}]
    assert said(state) == "“Paste image” is Ctrl-V now."

    {state, effects} = opened() |> search("next run mode") |> press(ctrl("r"))
    assert saved(effects) == []
    assert said(state) == "“Run mode” has the key it came with."
  end

  test "Ctrl-R on either of two swapped keys undoes the swap" do
    asked = changing("next run mode") |> press!(ctrl("v"))
    swapped = press!(asked, letter("s"))
    swapped = %{swapped | prefs: %{"keys" => swapped.key_overrides.source}}

    {state, effects} = press(swapped, ctrl("r"))
    assert saved(effects) == [%{}]
    assert said(state) == "“Run mode” is Ctrl-Y now. “Paste image” is Ctrl-V again."

    {state, effects} =
      Enum.reduce(1..13, swapped, fn _, state -> press!(state, Input.key(:backspace)) end)
      |> search("ctrl-y")
      |> press(ctrl("r"))

    assert saved(effects) == [%{}]
    assert said(state) == "“Paste image” is Ctrl-V now. “Run mode” is Ctrl-Y again."
  end

  test "the keys of the file are kept when one more is changed" do
    keys = %{"redraw" => ["F9"], "gone_action" => ["F8"]}
    state = %{ready() | prefs: %{"keys" => keys}, key_overrides: Overrides.compile(keys)}

    {_state, effects} =
      state |> opened() |> changing("next run mode") |> press(Input.key({:function, 6}))

    assert saved(effects) == [Map.put(keys, "cycle_run_mode", ["F6"])]
  end

  test "every window it can be in is a valid layer and a valid frame at every size" do
    for {columns, rows} <- [{170, 45}, {120, 30}, {80, 24}, {60, 16}],
        ascii? <- [false, true],
        color <- [:truecolor, :monochrome] do
      size = %Size{columns: columns, rows: rows}
      capabilities = %Capabilities{size: size, ascii?: ascii?, color_mode: color}
      state = opened(%{ready() | size: size, capabilities: capabilities})
      waiting = state |> search("next run mode") |> press!(@enter)

      for state <- [
            state,
            press!(state, Input.key(:end)),
            search(state, "zzz"),
            waiting,
            press!(waiting, ctrl("o")),
            press!(waiting, letter("m"))
          ] do
        assert {:ok, _} = LayerSpec.validate(hd(state.layers))
        {scene, _table} = Projector.project(state)
        assert :ok = SwarmCodeCLI.UI.Scene.validate(scene)
      end
    end
  end

  test "the saved keys are a preference the file takes" do
    assert Preferences.valid?(%{keys: %{"cycle_run_mode" => ["F6"]}})
    assert Preferences.valid?(%{keys: %{}})
    refute Preferences.valid?(%{keys: %{"cycle_run_mode" => "F6"}})
    assert Preferences.changes(%{keys: %{"a" => []}}) == %{"keys" => %{"a" => []}}

    dir = Path.join(System.tmp_dir!(), "key-window-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "cli.json")
    assert :ok = Preferences.write(path, %{keys: %{"cycle_run_mode" => ["F6"]}})
    assert %{values: %{"keys" => %{"cycle_run_mode" => ["F6"]}}} = Preferences.read_all(path)
  end
end
