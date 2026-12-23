defmodule SwarmCodeCLI.UI.KeyWindow do
  @moduledoc """
  The keys window (Ctrl-/): the keys of the place it was opened from, and Enter
  to change one. This module says what is in it; `Reducer.KeyWindow` changes it
  and `Projector.KeyWindow` draws it.

  The layer is `{:keys, window}`:

    * `context`: the row of the binding table the keys are read against,
    * `query`: what was typed to search, `selected`: the row under the cursor,
    * `capture`: the state of `Settings.Editors.KeyCapture` while a new key is
      awaited (then every key is data), else nil,
    * `said`: `{words, role}` of the last change, or nil.

  Settings › Key bindings shows every place at once; this shows one.
  """

  alias SwarmCodeCLI.UI.Keymap
  alias SwarmCodeCLI.UI.Keymap.{Bindings, Docs, Overrides}
  alias SwarmCodeCLI.UI.Projector.KeyLabel

  @type window :: %{
          context: atom(),
          query: binary(),
          selected: non_neg_integer(),
          capture: map() | nil,
          said: {binary(), atom()} | nil
        }
  @type row :: %{
          id: binary(),
          label: binary(),
          help: binary(),
          group: atom(),
          keys: binary(),
          fixed?: boolean(),
          changed?: boolean()
        }

  @max_query 64
  # The session's keys first: the mode, the logs, the palette. The caret's last.
  @groups [:session, :runs, :act, :layers, :focus, :navigate, :edit]

  @doc "An untouched window for `context`."
  @spec new(atom()) :: window()
  def new(context), do: %{context: context, query: "", selected: 0, capture: nil, said: nil}

  @doc "Whether `window` is one this module made."
  @spec valid?(term()) :: boolean()
  def valid?(%{context: context, query: query, selected: at, capture: capture, said: said}),
    do:
      context in Bindings.contexts() and is_binary(query) and
        String.length(query) <= @max_query and is_integer(at) and at >= 0 and
        (is_nil(capture) or is_map(capture)) and
        (is_nil(said) or match?({words, role} when is_binary(words) and is_atom(role), said))

  def valid?(_window), do: false

  @doc "The longest search."
  @spec max_query() :: pos_integer()
  def max_query, do: @max_query

  @doc "The rows the search keeps, in the order they are drawn."
  @spec rows(map(), window()) :: [row()]
  def rows(state, %{context: context, query: query}) do
    overrides = Keymap.overrides(state)
    needle = query |> String.trim() |> String.downcase()

    rows =
      for binding <- Bindings.for_context(context),
          # Attached, the plain presenter is not offered (as on the help sheet).
          binding.id != :presenter_handoff or not Map.get(state, :attached?, false),
          do: row(binding, context, overrides, state.capabilities.ascii?)

    rows = Enum.filter(rows, &(needle == "" or found?(&1, needle)))
    order = groups(context)
    Enum.sort_by(rows, &Enum.find_index(order, fn group -> group == &1.group end))
  end

  @doc "The row under the cursor, or nil."
  @spec selected(map(), window()) :: row() | nil
  def selected(state, window) do
    rows = rows(state, window)
    Enum.at(rows, min(window.selected, max(length(rows) - 1, 0)))
  end

  @doc "The place's name, as on the help sheet."
  @spec title(window()) :: binary()
  def title(%{context: context}), do: Docs.title(context)

  defp row(binding, context, overrides, ascii?) do
    id = binding.id

    %{
      id: Atom.to_string(id),
      label: binding.label,
      help: binding.help,
      group: binding.group,
      keys: binding |> Bindings.keys_in_context(context, overrides) |> labels(ascii?),
      fixed?: Overrides.fixed?(id),
      changed?: Overrides.keys_for(overrides, id) != :default
    }
  end

  # Two spellings say what to press; the help sheet and Settings list them all.
  defp labels([], _ascii?), do: "no key"

  defp labels(keys, ascii?) do
    case KeyLabel.labels(keys, ascii?) do
      ["1", "2" | _] -> KeyLabel.joined(keys, ascii?)
      labels -> labels |> Enum.take(2) |> Enum.join(" / ")
    end
  end

  defp found?(row, needle),
    do: Enum.any?([row.label, row.help, row.keys], &String.contains?(String.downcase(&1), needle))

  # Vim's own keys lead in its two modes, where they are the point.
  defp groups(context) do
    rest = @groups ++ (Bindings.groups() -- [:vim | @groups])
    if context in [:composer_normal, :composer_visual], do: [:vim | rest], else: rest ++ [:vim]
  end
end
