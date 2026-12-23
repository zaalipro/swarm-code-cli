defmodule SwarmCodeCLI.UI.Sessions.ProjectorTest do
  @moduledoc """
  The /sessions page as it is painted: its parts at every size and in every glyph
  tier, what a narrow screen drops, and that nothing in a title or a message can
  break it.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers, only: [screen: 1, screen_text: 1, plan: 1]

  alias SwarmCodeCLI.UI.Keymap.Overrides

  alias SwarmCodeCLI.UI.{
    Capabilities,
    Fixtures,
    Input,
    Keymap,
    Projector,
    Reducer,
    Sessions,
    Size
  }

  alias SwarmCodeCLI.UI.Settings.{Buffer, Confirm}

  @tiers [
    [ascii?: true],
    [],
    [glyph_tier: :rich, color_mode: :truecolor],
    [ambiguous_width: :wide]
  ]

  defp page({columns, rows}, opts \\ [], caps \\ []) do
    size = %Size{columns: columns, rows: rows}
    Fixtures.sessions_state(size, struct!(%Capabilities{size: size}, caps), opts)
  end

  defp line(state, words), do: Enum.find(screen(state), &(&1 =~ words))

  defp confirm(extra) do
    confirm =
      struct!(
        %Confirm{title: "Delete “Fix login bug”?", danger: "Delete", letter: "y"},
        extra
      )

    {:confirm, %{confirm: confirm, rows: [%{id: "x"}], marked?: false, numbers: nil}}
  end

  test "the list, the marks, the state words and the preview" do
    state = page({118, 30}, marks: [2])
    text = screen_text(state)

    for words <- [
          "This project 42",
          "Archived 7",
          "All projects 113",
          "/ search titles and your messages",
          "Pinned",
          "Recent",
          "1 marked",
          "a archive · e export · p pin · d delete",
          "5 runs · 48 messages · 212k tokens · $0.84",
          "2 agent branches not merged",
          "Now do the same for the admin login."
        ],
        do: assert(text =~ words)

    assert line(state, "Checkout rewrite") =~ "working      3 runs   now"
    assert line(state, "Compare three") =~ "! waiting"
    assert line(state, "Fix login bug  ") =~ ~r/open +5 runs +2 h/
    assert line(state, "Nightly") =~ "scheduled"
    assert line(state, "Speed up") =~ "unread"
    assert line(state, "Müşteri") =~ "in use"
    assert line(state, "Nightly") =~ ~r/✓ Nightly/
  end

  test "the selected row reads without colour: an edge of its own" do
    state = page({118, 30}, [], ascii?: true)
    assert Enum.filter(screen(state), &String.starts_with?(&1, ">")) |> length() == 1
    assert line(state, ">") =~ "Fix login bug"
  end

  test "a narrow screen drops the preview, then the run counts, then the words" do
    assert screen_text(page({109, 24})) =~ "5 runs"
    refute screen_text(page({109, 24})) =~ "212k tokens"
    assert screen_text(page({110, 24})) =~ "212k"
    refute screen_text(page({69, 24})) =~ "5 runs"
    assert screen_text(page({60, 24})) =~ "! waiting"
    refute screen_text(page({59, 24})) =~ "waiting"
    assert line(page({59, 24}), "Compare three") =~ "!"
  end

  test "All projects names the project of each" do
    text = screen_text(page({150, 30}, tab: :all))
    assert text =~ ~r/Fix login bug +shop +open/
  end

  test "a list longer than the screen keeps the selection in view" do
    base = page({80, 20})
    [first | _] = Sessions.rows(base.sessions)
    rows = for n <- 1..300, do: %{first | id: "row-#{n}", title: "Row #{n}.", pinned: false}
    state = page({80, 20}, rows: rows)

    for at <- [0, 9, 150, 299] do
      moved = %{state | sessions: Sessions.select_at(state.sessions, at)}
      assert screen_text(moved) =~ "Row #{at + 1}."
    end
  end

  test "empty lists say what to do" do
    assert screen_text(page({80, 20}, tab: :archived, rows: [])) =~ "Press a on a session"
    assert screen_text(page({80, 20}, rows: [])) =~ "Press n to start one."

    # The key is the one that works now; without one the sentence is left out.
    remapped = fn keys -> %{page({80, 20}, rows: []) | key_overrides: Overrides.compile(keys)} end
    assert screen_text(remapped.(%{"sessions_new" => ["w"]})) =~ "Press w to start one."
    refute screen_text(remapped.(%{"sessions_new" => []})) =~ "to start one"

    none = screen_text(page({80, 20}, rows: [], query: "zzz"))
    assert none =~ "Nothing matches “zzz”. Esc clears the search."
    assert none =~ "/ zzz"

    failed = page({80, 20}, rows: [])
    failed = %{failed | sessions: %{failed.sessions | lists: %{}, error?: true}}
    assert screen_text(failed) =~ "could not be read. Enter tries again."
  end

  test "the two text fields hold the caret, however long their text" do
    long = String.duplicate("日本語 title ", 9)
    typing = page({80, 20}, mode: {:search, Buffer.new(long, max: 480)}, query: "x")
    typing = %{typing | terminal_focus: :gained}

    {scene, _} = Projector.project(typing)
    assert %{y: 1, visible?: true, x: x} = scene.cursor
    assert x < 80

    [_, second | _] = Sessions.rows(typing.sessions)
    rename = {:rename, second.id, Buffer.new(long, max: 480), "At most 120 characters."}
    renaming = %{page({118, 30}, mode: rename) | terminal_focus: :gained}
    {scene, _} = Projector.project(renaming)
    assert %{visible?: true, x: x, y: y} = scene.cursor
    assert x in 4..40
    assert Enum.at(screen(renaming), y) =~ "title"
    assert screen_text(renaming) =~ "At most 120 characters."
  end

  test "the question covers the page and names the button's letter" do
    text = screen_text(page({90, 24}, mode: confirm(lines: ["5 runs are removed."])))
    assert text =~ "Delete “Fix login bug”?"
    assert text =~ "5 runs are removed."
    assert text =~ "[ Cancel ]   [ y  Delete ]"
    assert screen_text(page({50, 14}, mode: confirm(counting?: true))) =~ "counting…"
  end

  # The page stays drawn under what its own keys open: its footer must read its
  # own key context, not the one of the window in front.
  test "stays drawn under every window its own keys open" do
    for {mode, keys} <- [
          {:browse, ["?", {:function, 1}, "/^", "p^"]},
          {{:rename, "x", Buffer.new("title", max: 480), nil}, [{:function, 1}, "/^"]},
          {confirm(lines: ["x"]), [{:function, 1}, "/^"]}
        ],
        key <- keys do
      state = page({118, 30}, mode: mode)
      {:ok, action} = Keymap.resolve(input(key), state, %{})
      {over, _} = Reducer.update(state, action)
      assert [_ | _] = over.layers, "#{inspect(key)} opened nothing"
      assert Enum.at(screen(over), 0) =~ "Sessions"
    end
  end

  defp input(<<letter::binary-size(1), "^">>),
    do: Input.text_fragment(:press, letter, [:control])

  defp input(<<letter::binary-size(1)>>), do: Input.text_fragment(:press, letter, [])
  defp input(key), do: {:key, :press, key, []}

  test "every size and tier paints within its cells" do
    row = hd(Sessions.rows(page({80, 20}).sessions))
    wide = String.duplicate("日本語", 40)
    rows = [%{row | title: wide, project: wide, root_path: "/Users/dev/" <> wide} | odd_rows(row)]

    for size <- [{50, 14}, {59, 16}, {60, 20}, {70, 20}, {109, 24}, {110, 24}, {200, 60}],
        caps <- @tiers,
        options <- [[], [tab: :all], [tab: :archived], [mode: confirm(lines: [wide])]] do
      state = page(size, [rows: rows] ++ options, caps)
      assert plan(state)
      assert screen(state) |> length() == elem(size, 1)
    end
  end

  defp odd_rows(row) do
    [
      %{row | id: "a", title: "", project_id: nil, project: "", root_path: nil},
      %{row | id: "b", title: "e\u0301👩‍👩‍👧 \u202Eabc", updated_at: 0},
      %{row | id: "c", title: "x", runs: 123_456, waiting: 9}
    ]
  end
end
