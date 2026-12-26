defmodule SwarmCodeCLI.UI.Projector.AgentFramesTest do
  @moduledoc """
  Runs in frames, 4.6 and 4.7: an opened swarm or workflow is what was asked,
  what its lead did and one frame per agent; its scrolling and its cursor.
  Which watch it opens is `MainViewWatchTest`.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers, only: [screen: 1]
  import SwarmCodeCLI.UI.MainViewHelpers
  import SwarmCodeCLI.UI.Pass73Helpers, only: [ctrl: 1, press!: 2]

  alias SwarmCodeCLI.UI.{Input, Layout, MainView, Reducer, SafeText, ScrollMetrics, Theme, Width}
  alias SwarmCodeCLI.UI.DataSource.DTO
  alias SwarmCodeCLI.UI.Projector.{AgentFrames, FrameList}
  alias SwarmCodeCLI.UI.Projector.Workspace.Turns

  @tiers [
    [glyph_tier: :rich, color_mode: :truecolor],
    [glyph_tier: :measured, color_mode: :truecolor],
    [ascii?: true, color_mode: :monochrome]
  ]

  @up Input.key(:up)
  @down Input.key(:down)
  @enter Input.key(:enter)
  @esc Input.key(:escape)

  defp tier(state, caps), do: %{state | capabilities: struct!(state.capabilities, caps)}
  defp rich(state), do: tier(state, glyph_tier: :rich, color_mode: :truecolor)
  defp row_text(block), do: Enum.map_join(block.spans, &SafeText.value(&1.text))
  defp width(state), do: ScrollMetrics.viewport(state, :main).width

  defp layout(state) do
    blocks = AgentFrames.blocks(state, width(state))
    layout = %{total: total} = FrameList.layout(blocks)
    Map.put(layout, :rows, FrameList.window(blocks, 0, total, width(state) - 1, state))
  end

  # The whole list as text, whatever is on screen.
  defp list(state),
    do: state |> layout() |> Map.fetch!(:rows) |> Enum.map(&String.trim_trailing(row_text(&1)))

  defp text(state), do: Enum.map_join(list(state), &(&1 <> "\n"))

  # One agent's frame, with its edges.
  defp frame(state, id) do
    %{rows: rows, spans: spans} = layout(state)
    %{first: first, height: height} = Enum.find(spans, &(&1.key == id))
    Enum.slice(rows, first, height)
  end

  # The rows inside it.
  defp inside(state, id) do
    state
    |> frame(id)
    |> Enum.slice(1..-2//1)
    |> Enum.map(&(&1 |> row_text() |> String.slice(2..-3//1) |> String.trim_trailing()))
  end

  defp main(state) do
    rect = Layout.for_state(state).rects.main

    state
    |> screen()
    |> Enum.slice(rect.y, rect.height)
    |> Enum.map(&(&1 |> String.slice(0, rect.width) |> String.trim_trailing()))
  end

  defp update_run(state, id, fields),
    do: update_in(state.read_model.runs[id], &struct!(&1, fields))

  defp update_agent(state, id, fields),
    do: update_in(state.read_model.agents[id], &struct!(&1, fields))

  defp add_items(state, items) do
    kept = Enum.map(state.read_model.order.workspace, &state.read_model.transcript[&1])
    put_items(state, kept ++ items)
  end

  defp update!(state, action), do: state |> Reducer.update(action) |> elem(0)
  defp at(rows, pattern), do: Enum.find_index(rows, &(&1 =~ pattern))

  # Agents in every state, with every kind of row, in two scripts.
  defp every_state(opts) do
    long = String.duplicate("比較 three long words ", 30)
    code = "Look:\n\n```elixir\ndef run(queue), do: queue\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |"

    agents =
      for {{state, panel}, n} <-
            Enum.with_index(
              [
                done: :done,
                failed: :failed,
                stopped: :stopped,
                failed: :turn_limit,
                waiting_approval: :needs_you,
                waiting_question: :waiting,
                paused: :paused,
                queued: :queued,
                running: :working,
                running: :thinking
              ],
              5
            ) do
        agent("more#{n}", "s", n,
          title: if(rem(n, 2) == 0, do: long),
          state: state,
          panel_state: panel,
          now: long,
          said: long,
          error: if(state == :failed, do: long),
          started_at: now() - 200_000 + n * 1_000
        )
      end

    items = [
      words("m-1", "s", "more5", 30, long),
      call("m-2", "s", "more5", 29, "run: " <> long),
      words("m-3", "s", "more6", 28, code),
      call("m-4", "s", "more6", 27, "run: mix test", status: :failed, exit_code: 2),
      item("m-5", "s", 26, kind: :error, role: :system, text: long)
    ]

    state = open_swarm(opts)

    update_in(state.read_model.agents, &Map.merge(&1, Map.new(agents, fn a -> {a.id, a} end)))
    |> add_items(items)
  end

  # ------------------------------------------------------------- the drawing

  test "every row is as wide as the main area but its last column" do
    for {columns, rows} <- [{170, 45}, {140, 45}, {120, 36}, {100, 30}, {80, 24}],
        policy <- [:narrow, :wide],
        caps <- @tiers,
        example <- [&every_state/1, &open_workflow/1] do
      state =
        [columns: columns, rows: rows] |> example.() |> tier([ambiguous_width: policy] ++ caps)

      width = width(state)

      for block <- layout(state).rows do
        assert Width.cells(row_text(block), policy) == width - 1,
               "#{columns} #{policy} #{inspect(caps)}: #{row_text(block)}"
      end

      # As painted, too: nothing wraps, and no row is longer than the area.
      assert length(main(state)) == Layout.for_state(state).rects.main.height
    end
  end

  test "an area too narrow for frames has one row per agent" do
    state = rich(open_swarm())
    blocks = AgentFrames.blocks(state, 39)

    assert [{"oban", 1, _}, {"broadway", 1, _}, {"exq", 1, row}] =
             Enum.filter(blocks, &is_binary(elem(&1, 0)))

    assert [row] = row.()
    assert Width.cells(row_text(row), :narrow) == 38
    assert row_text(row) =~ ~r/^▌ ● Exq report  searching/
  end

  # -------------------------------------------------------- the opened agent

  describe "an opened agent" do
    test "closes on the swarm as it was" do
      state = rich(open_swarm(columns: 170, rows: 30))
      state = state |> press!(@up) |> press!(@up) |> press!(@down)
      assert state.agent_cursor == "broadway"

      opened = press!(state, @enter)
      assert %{run_id: "s", node_id: "broadway"} = opened.overlay

      # Its rows go on arriving under it.
      opened = add_items(opened, [words("late", "s", "oban", 1, "One more thing.")])
      fields = [:main_view, :agent_cursor, :runs_offset, :runs_cursor]
      assert Map.take(press!(opened, @esc), fields) == Map.take(state, fields)
    end

    test "leaves the cursor on the last agent the user stepped to" do
      state = rich(open_swarm(columns: 100, rows: 20))
      opened = press!(state, @enter)
      assert opened.overlay.node_id == "exq"

      stepped = opened |> press!(Input.key(:left)) |> press!(Input.key(:left))
      assert stepped.overlay.node_id == "oban"
      # Nothing of the swarm moves under it.
      assert stepped.agent_cursor == "exq"
      assert stepped.runs_offset == opened.runs_offset

      closed = press!(stepped, @esc)
      assert closed.overlay == nil and closed.agent_cursor == "oban"
      assert at(main(closed), ~r/Oban report .*41s/)
    end

    test "leaves it where it was after the lead, which has no frame" do
      state = rich(open_swarm())
      state = update!(state, {:overlay_open, "s", "lead-s"})
      closed = press!(state, @esc)
      assert closed.overlay == nil and closed.agent_cursor == nil
    end

    test "an agent of another run moves nothing" do
      state = rich(open_swarm())
      closed = state |> update!({:overlay_open, "a", "lead-a"}) |> press!(@esc)
      assert closed.agent_cursor == nil and closed.runs_offset == state.runs_offset
    end
  end

  test "an opened swarm at 170 columns" do
    [asked, later] = for seconds <- [246, 60], do: Turns.clock(now() - seconds * 1_000)

    expected = """
      ▏ /swarm compare three queue libraries                                                                             #{asked}

      ⋔ Lead                                                                                                thinking ▮  4m 06s
        ✓ search queue benchmarks
        One agent for each library.
        Oban is done, I wait for the other two.

      ▏ also compare the licences                                                                                        #{later}
          → Swarm

    ╭─ ! Oban report  ended, changed no files ────────────────────────────────────────────────────── ▁▄▂▂▃▂▂▁▁▁      2m 41s ─╮
    │ ✓ fetch the Oban guides                                                                                           1.2s │
    │                                                                                                                        │
    │ Now I will write the report.                                                                                           │
    │ no file changes                                                                                                        │
    ╰────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╯

    ╭─ ✓ Broadway report  finished ────────────────────────────────────────────────────────────────── ▃▃▃▃▂▃▃▂▂▂     3m 02s ─╮
    │ ✓ write docs/broadway.md                                                                                   +2 −0  1.2s │
    │   @@ -0,0 +1,2 @@                                                                                                      │
    │   +# Broadway                                                                                                          │
    │   +Back-pressure is built in.                                                                                          │
    │                                                                                                                        │
    │ Broadway                                                                                                               │
    │                                                                                                                        │
    │ Back-pressure is built in.                                                                                             │
    ╰────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╯

    ╭─ ● Exq report  searching the web ─────────────────────────────────────────────────────────────── ▅▂▂▃▂▂▃▂▂▃▂   3m 38s ─╮
    ▌ I compare the four benchmarks first.                                                                                   │
    ▌ ✓ read  bench/exq.exs                                                                                             1.2s │
    ▌ Two of the four benchmarks are too old to use.                                                                         │
    ▌ ▮ search exq benchmark                                                                                            5.0s │
    ╰─────────────────────────────────────────────────────────────────────────────────────────────────────────── Enter open ─╯
    """

    assert [columns: 170, rows: 45] |> open_swarm() |> rich() |> text() == expected
  end

  test "an opened workflow at 170 columns: its agents by phase" do
    asked = Turns.clock(now() - 130_000)

    expected = """
      ▏ /outdated-packages                                                                                               #{asked}

     ✓ Baseline  1 agent
    ╭─ ✓ Baseline build  finished ──────────────────────────────────────────────────────────────────────── ▁▃▂▆      1m 08s ─╮
    │ ✓ run   mix compile                                                                                               1.2s │
    │                                                                                                                        │
    │ The build is green.                                                                                                    │
    ╰────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╯

     ● Hunt  2 agents
    ╭─ ● Runtime packages  running mix hex.outdated ────────────────────────────────────────────────────────── ▁▃▃      55s ─╮
    ▌ I list what is outdated.                                                                                               │
    ▌ ▮ run   mix hex.outdated                                                                                           12s │
    ╰─────────────────────────────────────────────────────────────────────────────────────────────────────────── Enter open ─╯

    ╭─ ◐ Development packages  thinking ────────────────────────────────────────────────────────────────────── ▁▁▁      54s ─╮
    │ Two linters are a major version behind.                                                                                │
    ╰────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╯
    """

    assert [columns: 170, rows: 45] |> open_workflow() |> rich() |> text() == expected
  end

  test "the swarm in ASCII at 80 columns" do
    [asked, later] = for seconds <- [246, 60], do: Turns.clock(now() - seconds * 1_000)

    expected = """
      | /swarm compare three queue libraries                                  #{asked}

      S Lead                                                     thinking |  4m 06s
        + search queue benchmarks
        One agent for each library.
        Oban is done, I wait for the other two.

      | also compare the licences                                             #{later}
          -> Swarm

    +- ! Oban report  ended, changed no files ----------------- _--.__    2m 41s -+
    | + fetch the Oban guides                                                1.2s |
    |                                                                             |
    | Now I will write the report.                                                |
    | no file changes                                                             |
    +-----------------------------------------------------------------------------+

    +- v Broadway report  finished ----------------------------- ---..    3m 02s -+
    | + write docs/broadway.md                                        +2 -0  1.2s |
    |   @@ -0,0 +1,2 @@                                                           |
    |   +# Broadway                                                               |
    |   +Back-pressure is built in.                                               |
    |                                                                             |
    | Broadway                                                                    |
    |                                                                             |
    | Back-pressure is built in.                                                  |
    +-----------------------------------------------------------------------------+

    +- * Exq report  searching the web ------------------------- -.--.-   3m 38s -+
    > I compare the four benchmarks first.                                        |
    > + read  bench/exq.exs                                                  1.2s |
    > Two of the four benchmarks are too old to use.                              |
    > | search exq benchmark                                                 5.0s |
    +---------------------------------------------------------------- Enter open -+
    """

    state = [columns: 80, rows: 45] |> open_swarm() |> tier(ascii?: true, color_mode: :monochrome)
    assert text(state) == expected
  end

  test "the selected agent is another one in ASCII and in monochrome" do
    for caps <- [
          [ascii?: true, color_mode: :truecolor],
          [glyph_tier: :rich, color_mode: :monochrome]
        ] do
      state = tier(open_swarm(), caps)
      selected = Enum.map(frame(state, "exq"), &row_text/1)
      other = Enum.map(frame(%{state | agent_cursor: "oban"}, "exq"), &row_text/1)

      # Not by the title or the last row alone.
      assert Enum.at(selected, 1) != Enum.at(other, 1)
      assert Enum.at(selected, 2) != Enum.at(other, 2)
    end
  end

  test "the frame's tint is under every span but a card's own" do
    state = rich(open_swarm())
    code = "Look at this:\n\n```elixir\ndef run(queue), do: queue\n```"
    state = add_items(state, [words("exq-5", "s", "exq", 2, code)])
    tint = Theme.tone(:run_swarm, :tint, state.capabilities)
    faint = Theme.style(:text_faint, state.capabilities).foreground

    [title | body] = frame(state, "exq")
    assert Enum.count(title.spans, &(&1.style.background != tint)) == 1

    {card, plain} =
      Enum.split_with(body, fn row -> Enum.any?(row.spans, &(&1.style.background != tint)) end)

    assert Enum.map_join(card, "\n", &row_text/1) =~ "def run(queue), do: queue"
    refute plain == []
    for row <- plain, span <- row.spans, do: refute(span.style.foreground == faint)

    # Without the cursor nothing has the tint, and the card is the same card.
    others = frame(%{state | agent_cursor: "oban"}, "exq")
    refute Enum.any?(others, fn row -> Enum.any?(row.spans, &(&1.style.background == tint)) end)

    backgrounds = fn rows ->
      for row <- rows, span <- row.spans, uniq: true, do: span.style.background
    end

    assert backgrounds.(card) -- [tint] == backgrounds.(others) -- [nil, chip(others)]
  end

  # The background of the chip in a frame's title.
  defp chip([title | _]),
    do: Enum.find(title.spans, &(SafeText.value(&1.text) =~ "Exq report")).style.background

  # ------------------------------------------------------- what a frame says

  describe "an agent's frame" do
    test "has what the agent said last while none of its words is loaded" do
      state = add_items(rich(open_swarm()), [])
      asked = Enum.filter(example_items(), &(&1.run_id == "s"))
      state = put_items(state, asked)

      assert inside(state, "exq") == ["Two of the four benchmarks are too old to use."]
      assert inside(state, "oban") == ["Now I will write the report."]
      assert inside(state, "broadway") == []

      # At most three rows of it, above the calls that are loaded.
      state =
        state
        |> put_items(asked ++ [call("exq-2", "s", "exq", 150, "read bench/exq.exs")])
        |> update_agent("exq", said: String.duplicate("one two three ", 60))

      assert ["one two" <> _, "" <> _, last, call] = inside(state, "exq")
      assert last =~ ~r/…$/ and call =~ "bench/exq.exs"

      # An ended agent that said nothing has its finding.
      state = update_agent(state, "broadway", finding: "Back-pressure is **built in**.")
      assert inside(state, "broadway") == ["Back-pressure is built in."]
    end

    test "never has what the model thought" do
      state = rich(open_swarm())
      refute at(list(state), "Which pages are there at all?")

      # Thinking is no word either: `said` still stands in for them.
      thought = words("exq-1", "s", "exq", 40, "Which one is it?", thought: true)
      state = put_items(state, [thought])
      assert inside(state, "exq") == ["Two of the four benchmarks are too old to use."]
    end

    test "ends with its report, which is there once" do
      report = "The first page is short.\n\nThe second one is longer."

      state =
        put_items(rich(open_swarm()), [
          item("oban-0", "s", 240, agent_id: "oban", text: report),
          words("oban-1", "s", "oban", 200, "I read both pages."),
          call("oban-2", "s", "oban", 190, "fetch the Oban guides"),
          words("oban-3", "s", "oban", 90, report)
        ])

      assert ["I read both pages.", call, "" | rows] = inside(state, "oban")
      assert call =~ "fetch the Oban guides"

      assert Enum.reject(rows, &(&1 == "")) == [
               "The first page is short.",
               "The second one is longer."
             ]
    end

    test "has no report while its item holds what the engine notes" do
      state =
        put_items(rich(open_swarm()), [
          item("exq-0", "s", 218, agent_id: "exq", state: :running, text: "waiting for a slot"),
          words("exq-1", "s", "exq", 200, "I compare the four benchmarks first.")
        ])

      assert inside(state, "exq") == ["I compare the four benchmarks first."]
    end

    test "says how much of a long text the service kept" do
      cut = %DTO.DetailRef{id: "exq-1", total_bytes: 10_000}

      text = words("exq-1", "s", "exq", 200, "The start of it.", detail_ref: cut)
      state = put_items(rich(open_swarm()), [text])
      assert ["The start of it.", more] = inside(state, "exq")
      assert more =~ ~r/^… .+ more$/
    end
  end

  # ------------------------------------------------- what the run did itself

  # The swarm of `open_swarm/1` after its lead's last words.
  defp lead_done(state, text, items, fields \\ []) do
    state
    |> update_run("s", state: :done, finished_at: now())
    |> update_in([Access.key!(:read_model), Access.key!(:transcript), "s-2"], fn item ->
      struct!(item, [state: :done, text: text] ++ fields)
    end)
    |> add_items(items)
  end

  defp above(rows), do: Enum.take(rows, at(rows, ~r/^╭─/u))
  defp count(rows, text), do: Enum.count(rows, &(&1 =~ text))

  defp assert_in_order(rows, texts) do
    found = Enum.map(texts, &at(rows, &1))
    assert Enum.all?(found) and found == Enum.sort(found), inspect(Enum.zip(texts, found))
  end

  describe "above the agents" do
    test "the lead's messages in their time, and its report once at the end" do
      state = rich(open_swarm())
      working = ["search queue", "One agent for", "Oban is done", "also compare", ~r/^╭─/u]
      assert_in_order(list(state), ["▏ /swarm compare", ~r/⋔ Lead .* thinking/u | working])

      # Its item has its last words alone, and so has the swarm's own message.
      report = "Use Broadway.\n\nIt has back-pressure."

      done =
        lead_done(state, report, [
          words("s-6", "s", "lead-s", 3, report),
          item("s-7", "s", 1, kind: :system, agent_id: "lead-s", text: report)
        ])

      rows = list(done)
      assert_in_order(rows, List.insert_at(working, 4, "Use Broadway."))
      for text <- ["Use Broadway.", "back-pressure."], do: assert(count(above(rows), text) == 1)

      # Another word of the swarm is no repeat.
      stopped = item("s-7", "s", 1, kind: :system, text: "Swarm stopped by user.")
      assert at(list(add_items(state, [stopped])), "Swarm stopped by user.")
    end

    test "a message the report begins with, whole, and not the start of the report" do
      state = rich(open_swarm())

      # The service cut the last step's words shorter than the report.
      cut = %DTO.DetailRef{id: "s-7", total_bytes: 3_000}

      rows =
        state
        |> lead_done("Use Broadway. It has back-pressure.", [
          words("s-6", "s", "lead-s", 30, "Use Broadway."),
          words("s-7", "s", "lead-s", 3, "Use Broadway. It has", detail_ref: cut)
        ])
        |> list()
        |> above()

      assert Enum.filter(rows, &(&1 =~ "Broadway")) ==
               ["    Use Broadway.", "    Use Broadway. It has back-pressure."]
    end

    test "how much of a long message the service kept, and no key that does nothing here" do
      cut = &%DTO.DetailRef{id: &1, total_bytes: 20_000}
      state = rich(open_swarm())

      state =
        add_items(state, [words("s-6", "s", "lead-s", 30, "A plan.", detail_ref: cut.("s-6"))])

      state = lead_done(state, "Use Broadway.", [], detail_ref: cut.("s-2"))
      rows = list(state)

      for text <- ["A plan.", "Use Broadway."],
          do: assert(Enum.at(rows, at(rows, text) + 1) =~ ~r/^    … 20.0 kB more$/)

      # Select mode has no rows to choose from in an opened swarm.
      assert press!(state, ctrl("t")).focus == "composer"
    end

    test "the lead's calls but the ones that started the agents" do
      spawned = item("s-5", "s", 239, kind: :tool, role: :tool)
      spawned = %{spawned | tool: %DTO.ToolCall{name: "spawn_agent", title: "Exq", status: :done}}

      failed = %{
        spawned
        | id: "s-6",
          tool: %{spawned.tool | status: :failed, title: "a fourth one"}
      }

      rows = open_swarm() |> rich() |> add_items([spawned, failed]) |> list()
      refute at(above(rows), "Exq")
      assert at(above(rows), "fourth one")
    end

    test "a message the user sent to the lead, with the entry's own name" do
      state = open_swarm()
      other = run("s2", :swarm, 9, title: "another one")
      state = put_in(state.read_model.runs["s2"], other)
      rows = state |> rich() |> list()

      sent = at(rows, "▏ also compare the licences")
      assert Enum.at(rows, sent + 1) == "      → Swarm 1"
      assert sent < at(rows, ~r/^╭─/u)
    end

    test "a blank row between the user's last message and the report after it" do
      late = item("s-6", "s", 2, role: :user, text: "and the prices", target_kind: :steer)

      rows =
        open_swarm() |> rich() |> add_items([late]) |> lead_done("Use Broadway.", []) |> list()

      assert ["      → Swarm", "", "    Use Broadway.", "" | _] =
               Enum.drop(rows, at(rows, "▏ and the prices") + 1)
    end

    test "the request, also when its message is not loaded" do
      state = rich(open_swarm())
      items = Enum.reject(state.read_model.transcript, &match?({"s-0", _}, &1))
      state = put_items(state, items |> Enum.map(&elem(&1, 1)) |> Enum.sort_by(& &1.at))

      asked = Turns.clock(now() - 246_000)
      assert [request, "", lead | _] = list(state)
      assert request =~ ~r/^  ▏ compare three queue libraries +#{asked}$/
      assert lead =~ "⋔ Lead"
    end

    test "loading… until the run's own rows are here" do
      state = rich(open_swarm())
      # The first action opens the run's watch.
      state = update!(put_items(state, []), {:scroll, "main", {:line, 0}})
      assert MainView.loading?(state)
      assert [request, "", "  loading…", "", title | _] = list(state)
      assert request =~ "compare three queue libraries" and title =~ "Oban report"

      # A run without rows of its own is not loading for ever.
      ready = put_in(state.watches.inspector.status, :ready)
      assert [_request, "", title | _] = list(ready)
      assert title =~ "Oban report"

      # Nor does it say so when some rows are here.
      some = put_items(state, [words("exq-1", "s", "exq", 9, "One."), item("a-9", "a", 1, [])])
      refute at(list(some), "loading")
    end

    test "that there are older rows than the newest 200" do
      state = update!(rich(open_swarm()), {:scroll, "main", {:line, 0}})
      state = put_in(state.watches.inspector.status, :ready)
      older = "  Older messages: Enter on an agent shows all of it."
      refute at(list(state), older)

      page = %DTO.PageInfo{before_cursor: "r1"}
      state = %{state | pages: Map.put(state.pages, :inspector, page)}
      assert [^older, "", request | _] = list(state)
      assert request =~ "/swarm compare three queue libraries"

      # A page of details left it behind.
      other = put_in(state.watches.inspector.scope.id, "w")
      refute at(list(other), older)
    end
  end

  test "a workflow and the turn that wrote it" do
    state = open_workflow()

    runs = %{
      "f" => %{state.read_model.runs["f"] | parent_run_id: "author"},
      "author" =>
        ended(run("author", :chat, 3, title: "/create-workflow a nightly check"), :done, now())
    }

    # The answer of a chat turn has the words of all its steps.
    steps = ["I read the project first.", "I write its phases."]

    items = [
      item("n-0", "author", 200, role: :user, text: "/create-workflow a nightly check"),
      item("n-1", "author", 199, text: Enum.join(steps ++ ["It has three phases."], "\n\n"))
      | for(
          {text, n} <- Enum.with_index(steps),
          do: words("n-#{n + 2}", "author", nil, 198 - n, text)
        )
    ]

    state = update_in(state.read_model.runs, &Map.merge(&1, runs))
    state = add_items(%{state | main_view: {:entry, {:run, "author"}}}, items)
    rows = state |> rich() |> list()

    asked = at(rows, "/create-workflow a nightly check")
    answer = at(rows, "It has three phases.")
    launched = at(rows, "▏ /outdated-packages")
    assert asked < answer and answer < launched and launched < at(rows, "✓ Baseline  1 agent")
    for text <- steps, do: assert(count(rows, text) == 1)
    assert at(rows, ~r/^╭─ ● Runtime packages  running mix hex.outdated/u)
  end

  # -------------------------------------------------------------- the phases

  describe "the phases of a workflow" do
    test "head their agents in the order they started" do
      phases = [
        %DTO.Phase{name: "Read", state: :done, agent_count: 1},
        %DTO.Phase{name: "Skip", state: :done, agent_count: 0},
        %DTO.Phase{name: "Write", state: :running, agent_count: 2}
      ]

      agents = [%{id: "a"}, %{id: "b"}, %{id: "c"}]

      assert [{%{name: "Read"}, [%{id: "a"}]}, {%{name: "Skip"}, []}, {_, [%{id: "b"}, _]}] =
               MainView.phase_agents(phases, agents)

      assert MainView.phase_agents(phases, tl(agents)) == nil
      assert MainView.phase_agents(phases, [%{id: "d"} | agents]) == nil
    end

    test "are not there where the counts do not add up" do
      state = rich(open_workflow())
      [first | phases] = state.read_model.runs["f"].phases
      state = update_run(state, "f", phases: [%{first | agent_count: 2} | phases])
      rows = list(state)

      refute at(rows, ~r/^ \S (Baseline|Hunt)  \d/u)
      assert Enum.count(rows, &(&1 =~ ~r/^╭─/u)) == 3
      # The pinned head has them all the same.
      assert Enum.at(main(state), 1) =~ ~r/✓ Baseline +● Hunt +· Report/
    end
  end

  # ------------------------------------------------------------ how it ended

  test "a paused workflow says why and what goes on with it under its agents" do
    fields = [state: :paused, error: "Out of agents.", pause_kind: "budget"]
    rows = open_workflow() |> rich() |> update_run("f", fields) |> list()
    why = at(rows, ~r/Paused · Out of agents\./)
    assert why > at(rows, "Baseline build")
    assert Enum.at(rows, why + 1) =~ "/workflow resume f budget=N goes on with it"
  end

  describe "a failed run" do
    test "says why and what to do under its agents" do
      state = open_swarm() |> rich() |> update_run("s", state: :failed, error: "HTTP 500")
      state = update_run(state, "s", finished_at: now())
      rows = list(state)

      failed = at(rows, ~r/Failed · HTTP 500/)
      assert failed > at(rows, "Exq report")
      assert Enum.at(rows, failed + 1) =~ "Ctrl-P → Retry failed run"
      assert length(rows) == failed + 2
    end

    test "whose agents all stopped on one error says it once" do
      state = %{rich(example()) | main_view: {:entry, {:run, "w"}}}
      rows = list(state)

      assert [
               request,
               "",
               "  All 8 agents stopped on the same error: unknown provider for model x/y",
               "  Check Workflow model in Settings (F2), then run /outdated-packages again.",
               "▌ W1    W2    W3    W4    W5    W6    W7    W8"
             ] = rows

      assert request =~ "/outdated-packages"

      # The cursor walks the names, and Enter opens the agent.
      state = press!(press!(state, @down), @down)
      assert List.last(list(state)) =~ ~r/^  W1    W2  ▌ W3    W4/
      assert press!(state, @enter).overlay.node_id == "w3"
    end

    test "with more names than fit keeps the cursor's in view" do
      state = %{rich(example(rows: 20)) | main_view: {:entry, {:run, "w"}}}

      agents =
        for n <- 1..40 do
          agent("w#{n}", "w", n,
            title: "Package reader #{n}",
            state: :failed,
            panel_state: :failed,
            error: "HTTP 500"
          )
        end

      # What the lead did fills the screen twice.
      items =
        for n <- 1..60, do: item("l-#{n}", "w", 200 - n, kind: :tool, tool: tool("part #{n}"))

      state = state |> put_agents(agents) |> add_items(items)

      Enum.reduce(1..40, state, fn n, state ->
        assert state |> main() |> Enum.any?(&(&1 =~ ~r/▌ Package reader #{n}( |$)/u)) or n == 1
        press!(state, @down)
      end)
    end

    test "of a swarm does not repeat what its agents stopped on" do
      error = "unknown provider for model x/y"
      fields = [state: :failed, panel_state: :failed, error: error]

      state =
        for id <- ["oban", "broadway", "exq"], reduce: rich(open_swarm()) do
          state -> update_agent(state, id, fields)
        end

      # While it runs the agents have their frames.
      assert Enum.count(list(state), &(&1 =~ ~r/^╭─/u)) == 3

      ended = &update_run(state, "s", state: :failed, finished_at: now(), error: &1)
      rows = list(ended.(error))
      refute at(rows, ~r/^╭─/u)
      assert Enum.count(rows, &(&1 =~ error)) == 1
      assert at(rows, "Check Worker model in Settings (F2), then run /swarm again.")
      assert at(rows, "▌ Oban report    Broadway report    Exq report")
      assert at(rows, "Ctrl-P → Retry failed run")

      # Its own error is another matter.
      assert at(list(ended.("the lead gave up")), "Failed · the lead gave up")
    end

    test "of a swarm whose model is not available says where to change it and how to retry" do
      error = ~s(The model "x/y" is not available from Acme. Choose another model, then Retry.)
      fields = [state: :failed, error: error, error_kind: "model_missing"]

      state =
        for id <- ["oban", "broadway", "exq"], reduce: rich(open_swarm()) do
          state -> update_agent(state, id, [panel_state: :failed] ++ fields)
        end

      rows = list(update_run(state, "s", [finished_at: now()] ++ fields))
      assert at(rows, ~r/^  Check Worker model in Settings \(F2\)\.$/)
      assert List.last(rows) =~ ~r/^ +Ctrl-P → Retry failed run$/
      refute at(rows, "then run /swarm again")
      assert Enum.count(rows, &(&1 =~ "is not available")) == 1
    end
  end

  defp tool(title), do: %DTO.ToolCall{name: "read_file", title: title, status: :done}

  # ----------------------------------------------------------- the scrolling

  test "the agent under the cursor is on screen, whole or from its title on" do
    for rows <- [20, 30, 45], columns <- [170, 100] do
      state = rich(every_state(columns: columns, rows: rows))
      ids = Enum.map(MainView.agents(state, MainView.opened(state)), & &1.id)
      assert length(ids) == 13

      # Up to the first agent, then down to the last one.
      Enum.reduce([{@up, hd(ids)}, {@down, List.last(ids)}], state, fn {input, last}, state ->
        state =
          Enum.reduce(ids, state, fn _id, state ->
            state = press!(state, input)
            assert_visible(state)
            state
          end)

        assert state.agent_cursor == last
        state
      end)
    end
  end

  defp assert_visible(state) do
    %{id: id} = MainView.selected_agent(state)
    rows = main(state)
    height = ScrollMetrics.content_height(state, :main)
    head = length(rows) - height
    %{spans: spans, rows: all} = layout(state)
    span = Enum.find(spans, &(&1.key == id))
    at = span.first - state.runs_offset
    screen = Enum.join(rows, "\n")

    # The screen has a blank behind a wide character.
    start = &(&1 |> String.replace(" ", "") |> String.slice(0, 60))
    assert at >= 0 and at < height, screen
    title = all |> Enum.at(span.first) |> row_text()
    assert start.(Enum.at(rows, head + at)) == start.(title), screen

    if span.height <= height - 2,
      do: assert(Enum.at(rows, head + at + span.height - 1) =~ "Enter open", screen),
      else: assert(at <= 1, screen)
  end

  test "a lead with twice the screen's rows: the cursor on the first agent shows its title" do
    for rows <- [20, 30, 45] do
      state = rich(open_swarm(columns: 100, rows: rows))

      items =
        for n <- 1..(2 * rows), do: item("l-#{n}", "s", 239, kind: :tool, tool: tool("t#{n}"))

      state = add_items(state, items)
      state = state |> press!(@up) |> press!(@up) |> press!(@up)
      assert state.agent_cursor == "oban"
      assert_visible(state)
    end
  end

  test "the wheel and the paging keys move the frames, and ask for no page" do
    state = update!(rich(open_swarm(columns: 100, rows: 24)), {:scroll, "main", :first})
    state = %{state | pages: Map.put(state.pages, :inspector, %DTO.PageInfo{before_cursor: "r1"})}
    state = put_in(state.pages[:workspace].before_cursor, "older")
    height = ScrollMetrics.content_height(state, :main)
    total = length(layout(state).rows)

    scroll = fn state, operation ->
      {next, effects} = Reducer.update(state, {:scroll, "main", operation})
      assert effects == []
      assert next.scrolls == state.scrolls and next.pages == state.pages
      assert next.agent_cursor == state.agent_cursor
      next
    end

    assert scroll.(state, {:line, 3}).runs_offset == 3
    assert scroll.(state, {:line, -3}).runs_offset == 0
    assert scroll.(state, {:page, 1}).runs_offset == height - 2
    assert scroll.(state, :last).runs_offset == total - height
    assert scroll.(scroll.(state, :last), {:page, -9}).runs_offset == 0
  end
end
