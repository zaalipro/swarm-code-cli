defmodule SwarmCodeCLI.UI.Reducer.KeyWindow do
  @moduledoc """
  The keys window's changes (`UI.KeyWindow`). A new key goes through Settings'
  own capture editor, so what may be a key, who holds it now, and the swap or
  replace it offers are the same in both places; it is saved in `cli.json`'s
  `keys` and works at once.
  """

  alias SwarmCodeCLI.UI.{Keymap, KeyWindow}
  alias SwarmCodeCLI.UI.Keymap.{Bindings, KeyName, Overrides}
  alias SwarmCodeCLI.UI.Projector.KeyLabel
  alias SwarmCodeCLI.UI.Settings.Editors.KeyCapture

  @doc "Opens the window for the place the keys are in now; once at a time."
  def open(state) do
    if Enum.any?(state.layers, &match?({:keys, _}, &1)) do
      {state, []}
    else
      window = state |> Keymap.Context.of() |> KeyWindow.new()

      {%{
         state
         | layers: [{:keys, window} | state.layers],
           selection: Map.delete(state.selection, "dialog_scroll")
       }, []}
    end
  end

  @doc "One key of the window (`Keymap.Layers`)."
  def handle(%{layers: [{:keys, window} | _]} = state, verb), do: step(state, window, verb)
  def handle(state, _verb), do: {state, []}

  defp step(state, window, {:move, to}) do
    last = max(length(KeyWindow.rows(state, window)) - 1, 0)

    at =
      case to do
        :first -> 0
        :last -> last
        by -> min(max(min(window.selected, last) + by, 0), last)
      end

    put(state, %{window | selected: at, said: nil})
  end

  defp step(state, window, {:query, operation}) do
    query =
      case operation do
        {:append, text} -> String.slice(window.query <> text, 0, KeyWindow.max_query())
        :backspace -> String.slice(window.query, 0, max(String.length(window.query) - 1, 0))
      end

    put(state, %{window | query: query, selected: 0, said: nil})
  end

  defp step(state, window, :change) do
    with %{} = row <- KeyWindow.selected(state, window),
         {:ok, capture} <-
           KeyCapture.init(row, %{mode: :binding, binding: row.id, label: row.label}, ctx(state)) do
      put(state, %{window | capture: capture, said: nil})
    else
      nil -> {state, []}
      {:error, words} -> put(state, %{window | said: {words, :warning}})
    end
  end

  defp step(state, window, :reset) do
    keys = source(state)

    case KeyWindow.selected(state, window) do
      %{id: id} = row when is_map_key(keys, id) ->
        rest = Map.delete(keys, id)

        case lost(keys, rest) do
          [] -> save(state, window, rest, row)
          [loser] -> undo_swap(state, window, row, Map.delete(rest, loser), loser)
          [loser | _] -> put(state, %{window | said: {taken_words(state, row, loser), :warning}})
        end

      %{} = row ->
        put(state, %{window | said: {"“#{row.label}” has the key it came with.", :text_muted}})

      nil ->
        {state, []}
    end
  end

  defp step(state, %{capture: nil}, {:raw, _key}), do: {state, []}

  # Esc, and Ctrl-C with it, gives up the change and stays in the window; an
  # Enter still held from choosing the row is no answer.
  defp step(state, window, {:raw, {:escape, _mods}}), do: put(state, %{window | capture: nil})

  defp step(state, window, {:raw, {code, [:control]}}) when code in ["c", "C"],
    do: put(state, %{window | capture: nil})

  defp step(state, %{capture: %{phase: :capture}}, {:raw, {:enter, []}}), do: {state, []}

  defp step(state, window, {:raw, key}) do
    if types?(window, key),
      do: put(state, %{window | capture: typing_refusal(window.capture, key)}),
      else: capture(state, window, key)
  end

  defp capture(state, window, key) do
    case KeyCapture.handle(window.capture, {:raw, key}, ctx(state)) do
      {:cont, capture} ->
        put(state, %{window | capture: capture})

      {:cancel, _capture} ->
        put(state, %{window | capture: nil})

      {:commit, keys, _capture} ->
        save(state, window, keys, KeyWindow.selected(state, window))
    end
  end

  # A letter types where the window was opened, so as a key it would do nothing.
  defp types?(%{capture: %{phase: :capture}} = window, {code, mods}),
    do:
      is_binary(code) and mods -- [:shift] == [] and window.context in Bindings.typing_contexts()

  defp types?(_window, _key), do: false

  defp typing_refusal(capture, key) do
    name = KeyName.name(key)

    %{
      capture
      | phase: :refused,
        pressed: name,
        proposal: nil,
        message: "#{name} types here: use Ctrl, Alt or an F-key"
    }
  end

  defp save(state, window, keys, row) do
    state = %{state | key_overrides: Overrides.compile(keys)}
    now = Enum.find(KeyWindow.rows(state, %{window | query: ""}), &(&1.id == row.id))
    said = {"“#{row.label}” is #{now.keys} now.", :success}

    {state, []} = put(state, %{window | capture: nil, said: said})
    {state, [{:save_preferences, %{keys: keys}}]}
  end

  # The actions whose own changes `rest` would drop, and `keys` does not.
  defp lost(keys, rest),
    do: Enum.map(Overrides.compile(rest).errors -- Overrides.compile(keys).errors, &elem(&1, 0))

  # Two actions that swapped keys each have the other's: neither goes back
  # alone, so both do. Any other holder keeps the key it was given.
  defp undo_swap(state, window, row, rest, loser) do
    keys = source(state)

    if lost(keys, Map.delete(keys, loser)) == [row.id] and lost(keys, rest) == [] do
      {state, effects} = save(state, window, rest, row)
      %{layers: [{:keys, window} | _]} = state
      other = Overrides.effective_binding(state.key_overrides, Overrides.id(loser))
      {words, role} = window.said

      also =
        " “#{other.label}” is #{KeyLabel.label(hd(other.keys), state.capabilities.ascii?)} again."

      {state, []} = put(state, %{window | said: {words <> also, role}})
      {state, effects}
    else
      put(state, %{window | said: {taken_words(state, row, loser), :warning}})
    end
  end

  # Who has the key this action came with: the one whose own change would go.
  defp taken_words(state, row, loser) do
    id = Overrides.id(loser)
    theirs = Overrides.effective_keys(Keymap.overrides(state), id)
    key = row.id |> Overrides.id() |> Bindings.keys_for() |> Enum.find(&(&1 in theirs))
    label = Bindings.fetch(id).label

    if key,
      do:
        "#{KeyLabel.label(key, state.capabilities.ascii?)} is “#{label}” now: change that first.",
      else: "“#{label}” has its key now: change that first."
  end

  defp put(%{layers: [_ | rest]} = state, window),
    do: {%{state | layers: [{:keys, window} | rest]}, []}

  defp source(state) do
    case Map.get(state.prefs || %{}, "keys") do
      %{} = keys -> keys
      _ -> %{}
    end
  end

  @doc false
  # What the capture editor reads.
  def ctx(state),
    do: %{
      overrides: Keymap.overrides(state),
      prefs: state.prefs,
      now: state.now,
      caps: state.capabilities
    }
end
