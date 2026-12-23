defmodule SwarmCodeCLI.UI.Keymap.SessionsBindings do
  @moduledoc """
  The rows of the /sessions page in the binding table, group `:sessions`.
  `UI.Keymap.Bindings` appends them to its table, as it does Home's.

  Three contexts (`UI.Sessions.context/1`): `:sessions`, where letters act;
  `:sessions_text`, the search and the rename, where letters type; and
  `:sessions_confirm`, the question before a delete. `:global` bindings reach none
  of them: only the rows here and `passthrough/0` work on the page.
  """

  alias SwarmCodeCLI.UI.Keymap.Binding

  @contexts [:sessions, :sessions_text, :sessions_confirm]
  @typing_contexts [:sessions_text]
  @lists [:sessions, :sessions_text]

  @spec contexts() :: [atom()]
  def contexts, do: @contexts

  @doc "The contexts of the page where a bare printable key is data, never a binding."
  @spec typing_contexts() :: [atom()]
  def typing_contexts, do: @typing_contexts

  # {id, keys, verb, contexts, label, help, hint, repeat?}
  @rows [
    {:sessions_enter, [{:enter, []}], :enter, @contexts, "Open",
     "Open the session (another project's: copy the command that opens it there); in the search: go to the list; in a rename: save; in the question: press the button in focus",
     9, false},
    {:sessions_escape, [{:escape, []}], :escape, @contexts, "Back",
     "One step back: the text field or the question, the search, the marks, then the page", 1,
     false},
    {:sessions_up, [{:up, []}], :up, @lists, "Up", "The session above", 2, true},
    {:sessions_down, [{:down, []}], :down, @lists, "Down", "The session below", 2, true},
    {:sessions_page_up, [{:page_up, []}], :page_up, @lists, "Page up", "A screen of sessions up",
     0, true},
    {:sessions_page_down, [{:page_down, []}], :page_down, @lists, "Page down",
     "A screen of sessions down", 0, true},
    {:sessions_first, [{:home, []}], :first, [:sessions], "First", "The first session", 0, false},
    {:sessions_last, [{:end, []}], :last, [:sessions], "Last", "The last session loaded", 0,
     false},
    {:sessions_tab_next, [{:tab, []}], :tab_next, @lists, "Next tab",
     "This project, Archived, All projects", 3, false},
    {:sessions_tab_previous, [{:tab, [:shift]}, {:back_tab, []}], :tab_previous, @lists,
     "Previous tab", "The same three, backwards", 0, false},
    {:sessions_search, [{"/", []}], :search, [:sessions], "Search",
     "Search the titles and your messages of this tab", 4, false},
    {:sessions_rename, [{"r", []}], :rename, [:sessions], "Rename", "Rename it in its row", 8,
     false},
    {:sessions_archive, [{"a", []}], :archive, [:sessions], "Archive",
     "Put it away without losing anything; in the Archived tab: bring it back", 8, false},
    {:sessions_fork, [{"f", []}], :fork, [:sessions], "Fork",
     "Copy its messages into a new session", 6, false},
    {:sessions_export, [{"e", []}], :export, [:sessions], "Export",
     "Write it as Markdown to Downloads", 6, false},
    {:sessions_pin, [{"p", []}], :pin, [:sessions], "Pin", "Pin it to the top, or unpin it", 5,
     false},
    {:sessions_delete, [{"d", []}], :delete, [:sessions], "Delete",
     "Delete it for good, after a question", 7, false},
    {:sessions_new, [{"n", []}], :new, [:sessions], "New", "Start a new session and open it", 4,
     false},
    {:sessions_copy, [{"y", []}], :copy, [:sessions], "Copy command",
     "Copy the command that resumes it in a terminal", 3, false},
    {:sessions_mark, [{" ", []}], :mark, [:sessions], "Mark",
     "Mark it, or unmark it, and go to the next; a, e, p and d act on the marked ones", 3, true},
    {:sessions_mark_all, [{"A", []}], :mark_all, [:sessions], "Mark all",
     "Mark every session loaded, at most 100, or clear the marks", 0, false},
    {:sessions_next_need, [{"n", [:control]}], :next_need, [:sessions], "Waiting",
     "Open what waits for you in the open session, else go to the first session that waits", 0,
     false},
    {:sessions_close, [{"q", []}], :close, [:sessions], "Close", "Close the page", 0, false},
    {:sessions_interrupt, [{"c", [:control]}], :interrupt, @contexts, "Ctrl-C",
     "Clear the text field, else close the page (in the question: leave it)", 0, false},
    {:sessions_answer, [{"y", []}], :answer, [:sessions_confirm], "Delete",
     "Yes, delete it: this cannot be undone", 9, false},
    {:sessions_toggle, [{:tab, []}, {:tab, [:shift]}, {:back_tab, []}, {:left, []}, {:right, []}],
     :toggle, [:sessions_confirm], "Other button", "Move between Cancel and Delete", 2, false}
  ]

  @bindings Enum.map(@rows, fn {id, keys, verb, contexts, label, help, hint, repeat} ->
              %Binding{
                id: id,
                keys: keys,
                action: {:sessions, verb},
                contexts: contexts,
                group: :sessions,
                label: label,
                help: help,
                hint: hint,
                repeat: repeat
              }
            end)

  @doc "The page's rows of the binding table."
  @spec all() :: [Binding.t()]
  def all, do: @bindings

  @doc "Existing rows that also work on the page, by id, with the contexts they are added to."
  @spec passthrough() :: [{atom(), [atom()]}]
  def passthrough do
    [
      {:help, @contexts},
      {:key_window, @contexts},
      {:command_palette, @lists},
      {:settings_open, @lists},
      {:redraw, @contexts}
    ]
  end

  @doc """
  The page's footer, `[{ids, words}]`, in the order it is written. With marked
  rows only what acts on them is named, with no row only what needs none.
  """
  @spec footer(atom(), map()) :: [{[atom()], binary()}]
  def footer(:sessions, %{marked?: true} = facts) do
    [
      {[:sessions_archive], archive(facts)},
      {[:sessions_export], "export"},
      {[:sessions_pin], "pin"},
      {[:sessions_delete], "delete"},
      {[:sessions_mark], "mark"},
      {[:sessions_escape], "clear marks"}
    ]
  end

  # Nothing is selected: nothing to act on.
  def footer(:sessions, %{none?: true}),
    do: [
      {[:sessions_new], "new"},
      {[:sessions_search], "search"},
      {[:sessions_tab_next], "next tab"}
    ]

  def footer(:sessions, facts) do
    [
      {[:sessions_enter], if(facts.here?, do: "open", else: "copy command")},
      {[:sessions_rename], "rename"},
      {[:sessions_archive], archive(facts)},
      {[:sessions_fork], "fork"},
      {[:sessions_export], "export"},
      {[:sessions_pin], "pin"},
      {[:sessions_delete], "delete"},
      {[:sessions_mark], "mark"},
      {[:sessions_new], "new"},
      {[:sessions_copy], "copy command"},
      {[:sessions_search], "search"},
      {[:sessions_tab_next], "next tab"}
    ]
    |> Enum.uniq_by(&elem(&1, 1))
  end

  def footer(:sessions_text, %{rename?: true}),
    do: [{[:sessions_enter], "save"}, {[:sessions_escape], "cancel"}]

  def footer(:sessions_text, _facts),
    do: [
      {[:sessions_enter], "to the list"},
      {[:sessions_up, :sessions_down], "move"},
      {[:sessions_escape], "clear"}
    ]

  def footer(:sessions_confirm, _facts), do: []

  defp archive(%{archived?: true}), do: "bring back"
  defp archive(_facts), do: "archive"
end
