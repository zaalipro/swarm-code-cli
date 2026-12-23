defmodule SwarmCodeCLI.UI.Sessions do
  @moduledoc """
  The state of the /sessions page: `state.sessions`, a page over the shell and
  over Home, under Settings.

  Pure. Rows live here and nowhere else: `state.conversations` feeds the palette,
  `/resume` and Home, which must never show an archived session or one of another
  project. `Reducer.Sessions` changes this struct, `Projector.Sessions` draws it.

  `lists` holds one list per tab, with the search it answers. The selection
  follows the session's id; `at` is the row it was on, so that the next row takes
  its place when it goes. `arriving` is a fork that is not in the list yet: it is
  selected when a list with it comes.
  """

  alias SwarmCodeCLI.UI.DataSource.DTO
  alias SwarmCodeCLI.UI.Settings.{Buffer, Confirm}

  @tabs [:project, :archived, :all]
  @max_rows 1_000
  @max_marks 100

  defstruct tab: :project,
            query: "",
            lists: %{},
            counts: nil,
            project: nil,
            project_id: nil,
            selected: nil,
            at: 0,
            arriving: nil,
            marks: %{},
            mode: :browse,
            page: nil,
            again?: false,
            asked_revision: 0,
            error?: false,
            previews: %{},
            preview: nil,
            rest: nil,
            acts: %{}

  @type tab :: :project | :archived | :all
  @type row :: DTO.ConversationRow.t()
  @type loaded :: %{query: binary(), rows: [row()], next: binary() | nil}
  @type mode ::
          :browse
          | {:search, Buffer.t()}
          | {:rename, binary(), Buffer.t(), binary() | nil}
          | {:confirm,
             %{
               confirm: Confirm.t(),
               rows: [row()],
               marked?: boolean(),
               numbers: binary() | nil
             }}
  @type t :: %__MODULE__{}

  @verbs [
    :up,
    :down,
    :page_up,
    :page_down,
    :first,
    :last,
    :tab_next,
    :tab_previous,
    :search,
    :enter,
    :rename,
    :archive,
    :fork,
    :export,
    :pin,
    :delete,
    :new,
    :copy,
    :mark,
    :mark_all,
    :escape,
    :close,
    :interrupt,
    :next_need,
    :answer,
    :toggle
  ]

  @keys [:left, :right, :home, :end, :backspace, :delete] ++
          for(letter <- ~w(a e u w), do: {:ctrl, letter})

  @doc "Whether `verb` is one a key of the page resolves to."
  @spec verb?(term()) :: boolean()
  def verb?(verb) when verb in @verbs, do: true
  def verb?({:key, key}), do: key in @keys
  def verb?({:wheel, delta}), do: is_integer(delta)

  def verb?({kind, text}) when kind in [:text, :paste],
    do: is_binary(text) and byte_size(text) <= 1_048_576 and String.valid?(text)

  def verb?(_verb), do: false

  @doc "The page as it opens."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  def tabs, do: @tabs
  def max_rows, do: @max_rows
  def max_marks, do: @max_marks

  @doc "The key context: letters act, letters type, or a question waits."
  @spec context(t()) :: :sessions | :sessions_text | :sessions_confirm
  def context(%__MODULE__{mode: {:search, _}}), do: :sessions_text
  def context(%__MODULE__{mode: {:rename, _, _, _}}), do: :sessions_text
  def context(%__MODULE__{mode: {:confirm, _}}), do: :sessions_confirm
  def context(%__MODULE__{}), do: :sessions

  @doc "The list of the tab in view, or nil before it was read for this search."
  @spec list(t()) :: loaded() | nil
  def list(%__MODULE__{} = page) do
    case Map.get(page.lists, page.tab) do
      %{query: query} = list when query == page.query -> list
      _ -> nil
    end
  end

  @doc "The loaded rows of the tab in view, as they are drawn."
  @spec rows(t()) :: [row()]
  def rows(page) do
    case list(page) do
      nil -> []
      %{rows: rows} -> rows
    end
  end

  @spec selected(t()) :: row() | nil
  def selected(page), do: Enum.find(rows(page), &(&1.id == page.selected))

  @doc "The rows `a`, `e`, `p` and `d` act on: the marked ones, else the selected one."
  @spec targets(t()) :: [row()]
  def targets(%__MODULE__{marks: marks}) when map_size(marks) > 0, do: Map.values(marks)
  def targets(page), do: page |> selected() |> List.wrap()

  @doc "Whether the row belongs to the project of this terminal."
  @spec here?(t(), row()) :: boolean()
  def here?(page, row), do: row.project_id != nil and row.project_id == page.project_id

  @doc "Puts the selection on `index`, held to the rows there are."
  @spec select_at(t(), integer()) :: t()
  def select_at(page, index) do
    rows = rows(page)
    at = index |> min(length(rows) - 1) |> max(0)

    case Enum.at(rows, at) do
      nil -> %{page | selected: nil, at: 0}
      row -> %{page | selected: row.id, at: at}
    end
  end

  @doc """
  The selection after the rows changed: the same session where it is now, else
  the one that took its row.
  """
  @spec settle(t()) :: t()
  def settle(page) do
    # A new fork is selected, but never while a name is typed into another row.
    renaming? = match?({:rename, _, _, _}, page.mode)
    arrived = not renaming? && page.arriving && place(page, page.arriving)
    held = place(page, page.selected)

    cond do
      arrived -> %{select_at(page, arrived) | arriving: nil}
      held -> %{page | at: held}
      true -> select_at(page, page.at)
    end
  end

  defp place(page, id), do: Enum.find_index(rows(page), &(&1.id == id))

  @doc "What a preview was read for: it is read again when one of these moved."
  @spec preview_key(row()) :: term()
  def preview_key(row), do: {row.updated_at, row.runs, row.title}

  @doc "The preview of `row`, or nil while it is read or when reading it failed."
  @spec preview(t(), row()) :: DTO.ConversationPreview.t() | nil
  def preview(page, row) do
    case Map.get(page.previews, row.id) do
      {_key, %DTO.ConversationPreview{} = preview} -> preview
      _ -> nil
    end
  end

  @doc "Whether the preview of `row` was answered for the row as it is now."
  @spec preview_fresh?(t(), row()) :: boolean()
  def preview_fresh?(page, row) do
    key = preview_key(row)
    match?({^key, _}, Map.get(page.previews, row.id))
  end

  # -------------------------------------------------------------- geometry

  @doc """
  Where the page puts things on a screen of `columns` x `rows`:

    * `list` the list's width, `preview` the preview's first column or nil;
    * `body` the first row and the number of rows of the list;
    * `search` `:header` when the search has its place beside the tabs, `:line`
      when it takes the line under them.
  """
  @spec grid(pos_integer(), pos_integer()) :: map()
  def grid(columns, rows) do
    preview? = columns >= 110

    list =
      if preview?, do: columns |> Kernel.*(58) |> div(100) |> max(66) |> min(104), else: columns

    %{
      list: list,
      preview: if(preview?, do: list + 2),
      body: {2, max(rows - 5, 1)},
      search: if(columns >= 100, do: :header, else: :line),
      runs?: columns >= 70,
      words?: columns >= 60
    }
  end

  @doc "How many sessions a PgUp or PgDn passes."
  @spec page_rows(map()) :: pos_integer()
  def page_rows(%{size: %{columns: columns, rows: rows}}) do
    %{body: {_, height}} = grid(columns, rows)
    max(height - 2, 1)
  end

  def page_rows(_state), do: 10
end
