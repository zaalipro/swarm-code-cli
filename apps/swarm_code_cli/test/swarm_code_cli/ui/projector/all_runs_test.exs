defmodule SwarmCodeCLI.UI.Projector.AllRunsTest do
  @moduledoc """
  Runs in frames, stage 4: All runs, its scrolling, the pinned head of an
  opened entry and the assistant's transcript with a marker for every other
  entry.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers, only: [cell_style: 3, locate: 2, plan: 1, screen: 1]
  import SwarmCodeCLI.UI.MainViewHelpers
  import SwarmCodeCLI.UI.Pass73Helpers, only: [ctrl: 1, press!: 2, run_update: 2]

  alias SwarmCodeCLI.UI.{
    Input,
    Layout,
    MainView,
    Reducer,
    SafeText,
    ScrollMetrics,
    State,
    Theme,
    Width
  }

  alias SwarmCodeCLI.UI.DataSource.DTO
  alias SwarmCodeCLI.UI.Projector.{AllRuns, FrameList, ShellItems}
  alias SwarmCodeCLI.UI.Projector.Panel.Draw
  alias SwarmCodeCLI.UI.Projector.Workspace.Turns

  @tiers [
    [glyph_tier: :rich, color_mode: :truecolor],
    [glyph_tier: :measured, color_mode: :truecolor],
    [ascii?: true, color_mode: :monochrome]
  ]

  defp tier(state, caps), do: %{state | capabilities: struct!(state.capabilities, caps)}
  defp rich(state), do: tier(state, glyph_tier: :rich, color_mode: :truecolor)
  defp opened(state, key), do: %{state | main_view: {:entry, key}}
  defp down, do: Input.key(:press, :down, [])
  defp row_text(block), do: Enum.map_join(block.spans, &SafeText.value(&1.text))
  defp width(state), do: ScrollMetrics.viewport(state, :main).width

  # The whole list, whatever is on screen, and where each entry stands.
  defp layout(state, width) do
    blocks = AllRuns.blocks(state, width)
    layout = %{total: total} = FrameList.layout(blocks)
    Map.put(layout, :rows, FrameList.window(blocks, 0, total, width - 1, state))
  end

  defp list(state),
    do: state |> layout(width(state)) |> Map.fetch!(:rows) |> Enum.map(&row_text/1)

  # The rows of one entry's frame, without its edges.
  defp frame(state, key) do
    %{rows: rows, spans: spans} = layout(state, width(state))
    %{first: first, height: height} = Enum.find(spans, &(&1.key == key))

    rows
    |> Enum.slice(first + 1, height - 2)
    |> Enum.map(&(&1 |> row_text() |> String.slice(2..-3//1) |> String.trim_trailing()))
  end

  defp main(state) do
    rect = Layout.for_state(state).rects.main

    state
    |> screen()
    |> Enum.slice(rect.y, rect.height)
    |> Enum.map(&(&1 |> String.slice(0, rect.width) |> String.trim_trailing()))
  end

  defp put_model(state, fields), do: %{state | read_model: struct!(state.read_model, fields)}

  defp update_run(state, id, fields),
    do: update_in(state.read_model.runs[id], &struct!(&1, fields))

  defp update_agent(state, id, fields),
    do: update_in(state.read_model.agents[id], &struct!(&1, fields))

  # Every state and kind a frame can have.
  defp all_kinds(opts) do
    state = example(opts)
    long = String.duplicate("比較 three long words ", 30)

    runs = [
      run("goal", :goal, 4,
        title: "/goal keep the tests green",
        goal_iteration: 2,
        goal_iterations: 5
      ),
      run("author", :chat, 5, title: "/create-workflow a nightly check"),
      run("ask", :swarm, 6, title: long, state: :waiting_question),
      run("retry", :swarm, 7, state: :retrying, retry_detail: "2/5 · HTTP 500"),
      run("paused", :workflow, 8, state: :paused, stop_label: "provider down"),
      run("flow", :workflow, 9,
        title: "/check-all",
        phases: [
          %DTO.Phase{
            name: ("Prepare " <> long) |> String.slice(0, 100),
            state: :done,
            agent_count: 1
          },
          %DTO.Phase{name: "Check", state: :running, agent_count: 2, live: 2}
        ]
      ),
      ended(run("stop", :swarm, 10), :stopped, 11_000),
      ended(run("fail", :swarm, 11, error: long), :failed, 12_000),
      ended(run("done", :ultra, 12), :done, 13_000)
    ]

    agents =
      [
        agent("goal-a", "goal", 1, role: :assistant, said: long, now: long),
        agent("author-a", "author", 1, role: :assistant, said: long),
        agent("ask-1", "ask", 1, title: long, said: long, now: long, state: :waiting_question),
        agent("flow-1", "flow", 1, state: :done, panel_state: :done),
        agent("flow-2", "flow", 2, now: "reading"),
        agent("flow-3", "flow", 3, now: "writing"),
        agent("done-a", "done", 1, role: :lead, state: :done, panel_state: :done, finding: long)
      ] ++ for(n <- 1..14, do: agent("r#{n}", "retry", n, now: long))

    model = state.read_model

    put_model(state,
      runs: Map.merge(model.runs, Map.new(runs, &{&1.id, &1})),
      agents: Map.merge(model.agents, Map.new(agents, &{&1.id, &1}))
    )
  end

  # ------------------------------------------------------------ the drawing

  test "every row is as wide as the main area but its last column" do
    for {columns, rows} <- [{170, 45}, {140, 45}, {120, 36}, {100, 30}, {80, 24}],
        policy <- [:narrow, :wide],
        caps <- @tiers do
      state = all_kinds(columns: columns, rows: rows) |> tier([ambiguous_width: policy] ++ caps)
      width = width(state)

      for block <- layout(state, width).rows do
        assert Width.cells(row_text(block), policy) == width - 1,
               "#{columns} #{policy} #{inspect(caps)}: #{row_text(block)}"
      end

      for key <- [:assistant, {:run, "s"}, {:run, "w"}, {:run, "retry"}, {:run, "fail"}] do
        entry = Enum.find(MainView.entries(state), &(&1.key == key))

        for block <- AllRuns.head(state, entry, width),
            do: assert(Width.cells(row_text(block), policy) == width - 1)
      end
    end
  end

  test "a main area too narrow for frames has one row per entry" do
    state = rich(example())
    %{rows: rows, spans: spans} = layout(state, 40)
    rows = Enum.map(rows, &row_text/1)

    assert Enum.map(spans, & &1.height) == [1, 1, 1]
    assert Enum.all?(rows, &(Width.cells(&1, :narrow) == 39))
    assert Enum.at(rows, 1) =~ ~r/^  ✳ Assistant  review the.* working$/
    assert Enum.at(rows, 2) =~ ~r/^▌ ⋔ Swarm  compare.* working$/
    assert Enum.at(rows, 3) =~ ~r/^  ◫ Workflow  find.* ✗ failed$/
  end

  # The spec's drawing of the main area: same structure, same widths.
  test "the three runs of the spec at 170 columns" do
    [started, checking] =
      for seconds <- [200, 100], do: Turns.clock(now() - seconds * 1_000)

    expected = """
                                                                                                      tool calls, last 5 min
    ╭─ ✳ Assistant  review the checkout code ────────────────────────────────────────────────────────────── working  5m 19s ─╮
    │ 🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋 🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋 🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋 🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋 🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋  step 1 of 5    ▃▄▅▃▂▆▇▅▃▂▄▅▃▂▁▃▅▆▄▃▂▄▅▃▂▃▄▅▃▂▄▃ │
    │ ● running a command                                                                              Read the domain layer │
    │ #{started}  I will start with the payment module.                                                                           │
    │ #{checking}  The retry path looks wrong, I am checking it.                                                                   │
    ╰────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╯

    ╭─ ⋔ Swarm  compare three queue libraries ───────────────────────────────────────────────────────────── working  4m 06s ─╮
    ▌ 🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋 🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋 🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋  2 of 3 ended          ▂▃▂▄▅▃▂▁▃▅▆▄▃▂▄▅▃▂▃▄▅▃▂▄▃ │
    ▌ ● Lead waits for 1 agent                                                                                               │
    ▌ ! Oban report            ended, changed no files                                                ▁▄▂▂▃▂▂▁▁▁      2m 41s │
    ▌                          Now I will write the report.                                                                  │
    ▌ ✓ Broadway report        finished                                                                ▃▃▃▃▂▃▃▂▂▂     3m 02s │
    ▌                          wrote docs/broadway.md                                                                        │
    ▌ ● Exq report             searching the web                                                        ▅▂▂▃▂▂▃▂▂▃▂   3m 38s │
    ▌                          Two of the four benchmarks are too old to use.                                                │
    ╰─────────────────────────────────────────────────────────────────────────────────────────────────────────── Enter open ─╯

    ╭─ ◫ Workflow  find outdated packages ──────────────────────────────────────────────────────────────── ✗ failed  2m 05s ─╮
    │ 🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋 🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋 🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋 🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋🬋  3 of 4 phases           ▃▂▁▃▅▆▄▃▂▂▁▁▁           │
    │ ✗ Baseline        ✗ Hunt            · Verify         ✗ Report                                                          │
    │ All 8 agents stopped on the same error: unknown provider for model x/y                                                 │
    │ Check Workflow model in Settings (F2), then run /outdated-packages again.                                              │
    ╰────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╯
    """

    rows = [columns: 170, rows: 45] |> example() |> rich() |> main()
    assert rows |> Enum.join("\n") |> String.trim_trailing() == String.trim_trailing(expected)
  end

  # In ASCII the bar says its states by its characters; the light stands still.
  test "the same runs in ASCII at 80 columns" do
    [started, checking] =
      for seconds <- [200, 100], do: Turns.clock(now() - seconds * 1_000)

    expected = """
                                                           tool calls, last 5 min
    +- * Assistant  review the checkout code ------------------- working  5m 19s -+
    | ###----- -------- -------- ------- -------  step 1 of 5    ~~~+-=-.+~-~-=-~ |
    | * running a command                                   Read the domain layer |
    | #{started}  I will start with the payment module.                                |
    | #{checking}  The retry path looks wrong, I am checking it.                        |
    +-----------------------------------------------------------------------------+

    +- S Swarm  compare three queue libraries ------------------ working  4m 06s -+
    > !!!!!!!!!!!!!! ############# ----####-----  2 of 3 ended      .-=-.+~-~-=-~ |
    > * Lead waits for 1 agent                                                    |
    > ! Oban report            ended, changed no files           _--.__    2m 41s |
    >                          Now I will write the report.                       |
    > v Broadway report        finished                           ---..    3m 02s |
    >                          wrote docs/broadway.md                             |
    > * Exq report             searching the web                  -.--.-   3m 38s |
    >                          Two of the four benchmarks are too old to use.     |
    +---------------------------------------------------------------- Enter open -+

    +- # Workflow  find outdated packages --------------------- x failed  2m 05s -+
    | xxxxxxxxxx xxxxxxxxxx ---------- xxxxxxxxx  3 of 4 phases      ..~=-._      |
    | x Baseline x Hunt     . Verify   x Report                                   |
    | All 8 agents stopped on the same error: unknown provider for model x/y      |
    | Check Workflow model in Settings (F2), then run /outdated-packages again.   |
    +-----------------------------------------------------------------------------+
    """

    caps = [ascii?: true, color_mode: :monochrome, reduced_motion?: true]
    state = [columns: 80, rows: 45] |> example() |> tier(caps)

    assert state |> list() |> Enum.map_join("\n", &String.trim_trailing/1) ==
             String.trim_trailing(expected)
  end

  test "the selected frame is another one in ASCII and in monochrome" do
    for caps <- [
          [ascii?: true, color_mode: :truecolor],
          [glyph_tier: :rich, color_mode: :monochrome]
        ] do
      state = tier(example(), caps)
      other = frame_rows(%{state | runs_cursor: :assistant}, {:run, "s"})
      selected = frame_rows(state, {:run, "s"})

      assert Enum.map(selected, &row_text/1) != Enum.map(other, &row_text/1)
      # Not by its last row alone.
      assert Enum.at(selected, 1) |> row_text() != Enum.at(other, 1) |> row_text()
    end

    # And its chip is reversed where there is no colour.
    state = tier(example(), glyph_tier: :rich, color_mode: :monochrome)
    assert reversed_chip?(state)
    refute reversed_chip?(%{state | runs_cursor: :assistant})
  end

  defp reversed_chip?(state) do
    [title | _] = frame_rows(state, {:run, "s"})
    :reversed in Enum.find(title.spans, &(value(&1) =~ "Swarm")).style.modifiers
  end

  defp value(span), do: SafeText.value(span.text)

  defp frame_rows(state, key) do
    %{rows: rows, spans: spans} = layout(state, width(state))
    %{first: first, height: height} = Enum.find(spans, &(&1.key == key))
    Enum.slice(rows, first, height)
  end

  # ------------------------------------------------------ what a frame says

  describe "the row of what happens now" do
    test "a retry says its attempt, a paused run why, an ended one nothing" do
      state = all_kinds([])
      assert Enum.at(frame(state, {:run, "retry"}), 1) == "⦁ retrying 2/5 · HTTP 500"
      assert Enum.at(frame(state, {:run, "paused"}), 1) == "provider down"
      assert [_bar] = frame(state, {:run, "stop"})
    end

    test "a paused run's own reason is one clean row, however long" do
      long = String.duplicate("比較 the provider is away ", 8)
      state = update_run(all_kinds([]), "paused", error: "Out of\nagents. " <> long)
      assert [_bar, why] = frame(state, {:run, "paused"})
      assert why =~ "Out of agents. 比較 the provider"
      state = update_run(state, "paused", error: "Tried 5 times. No answer (econnrefused).")
      assert [_bar, "Tried 5 times. No answer (econnrefused)."] = frame(state, {:run, "paused"})
      state = update_run(state, "paused", error: "\e[31mred\e[0m reason")
      assert [_bar, why] = frame(state, {:run, "paused"})
      assert why =~ "red"
      refute why =~ "\e"
    end

    test "a run that waits for the user says for what, and which key answers" do
      ask = %DTO.NeedsYou{
        kind: :approval,
        agent_id: "exq",
        node_id: "op",
        text: "mix test --failed",
        tool: "run_command",
        requested_at: 1
      }

      state = update_run(example(), "s", needs_you: [ask])

      assert ["! waits for your approval", "mix test --failed", "Ctrl-N answer" | rest] =
               tl(frame(state, {:run, "s"}))

      # Its agents stay in their rows.
      assert Enum.at(rest, 0) =~ "! Oban report"

      question = %{ask | kind: :question, text: "Which library?", tool: nil}
      state = update_run(state, "s", needs_you: [question])

      assert ["! waits for your answer", "Which library?", "Ctrl-N answer" | _] =
               tl(frame(state, {:run, "s"}))

      assert Enum.any?(list(state), &(&1 =~ ~r/Swarm .* ! needs you +4m 06s/))
    end

    test "turns left show from 12 on, and push out a step that does not fit" do
      now_row = &Enum.at(frame(&1, :assistant), 1)
      state = update_agent(example(), "lead-a", turn: 187, max_turns: 200)
      assert now_row.(state) =~ ~r/running a command +Read the domain layer$/

      state = update_agent(state, "lead-a", turn: 188)
      assert now_row.(state) =~ ~r/running a command +Read the domain layer  12 turns left$/

      step = %DTO.PlanItem{text: String.duplicate("a long step ", 12), status: :in_progress}
      state = update_run(state, "a", plan: [step])
      assert now_row.(state) =~ ~r/running a command +12 turns left$/

      # Alone it is cut and not dropped.
      state = update_agent(state, "lead-a", turn: 100)
      assert now_row.(state) =~ ~r/running a command +a long step .*…$/
    end

    test "a workflow has its live phase there, once: where the phases have no row" do
      names = ["Prepare", "Read", "Check", "Compare", "Decide", "Write", "Test", "Report"]

      workflow = fn state, names ->
        phases =
          for name <- names,
              do: %DTO.Phase{
                name: name,
                state: if(name == "Prepare", do: :running, else: :queued)
              }

        flow = run("flow", :workflow, 4, title: "/check", phases: phases)
        put_model(state, runs: Map.put(state.read_model.runs, "flow", flow))
      end

      # None of its agents has started yet.
      state = example() |> rich() |> workflow.(["Prepare", "Report"])
      assert [_bar, phases] = frame(state, {:run, "flow"})
      assert phases =~ ~r/^● Prepare +· Report$/

      state = [columns: 80] |> example() |> rich() |> workflow.(names)
      assert [_bar, "● Prepare"] = frame(state, {:run, "flow"})
    end

    test "a lead that works itself says what it does" do
      state = update_agent(example(), "lead-s", panel_state: :working, now: "reading mix.exs")
      assert Enum.at(frame(state, {:run, "s"}), 1) == "⦁ reading mix.exs"
    end
  end

  # Every frame ends where the next one's place begins.
  defp whole!(state) do
    for entry <- MainView.entries(state) do
      rows = frame_rows(state, entry.key)
      assert row_text(hd(rows)) =~ entry.name
      assert row_text(List.last(rows)) =~ ~r/^⎣.*⎦$/
      assert Enum.count(rows, &(row_text(&1) =~ ~r/^[⎡⎣]/u)) == 2
    end
  end

  describe "the body" do
    test "the assistant's newest message takes at most three rows, older ones one each" do
      state = example()
      [start | _] = Enum.reject(example_items(), &(&1.run_id != "a"))
      long = String.duplicate("one two three ", 60)

      items =
        [start] ++
          for {text, n} <- Enum.with_index(["first", "second", long, long]),
              do: item("m-#{n}", "a", 90 - n, kind: :thinking, text: text)

      answer =
        item("a-1", "a", 318,
          state: :streaming,
          text: Enum.join(["first", "second", long, long], "\n\n")
        )

      state = put_items(state, [start, answer | tl(items)])
      [_bar, _now | body] = frame(state, :assistant)

      assert [older, middle, newest, second, third] = body
      assert older =~ ~r/^\d\d:\d\d  second$/
      assert middle =~ ~r/^\d\d:\d\d  one two three.*…$/
      assert newest =~ ~r/^\d\d:\d\d  one two three/
      assert second =~ ~r/^       one two three|^       two three|^       three/
      assert third =~ ~r/…$/
    end

    test "without a loaded message it is what the agent said last, and no time" do
      state =
        example() |> put_items([]) |> update_agent("lead-a", said: "Checking the last test.")

      assert Enum.at(frame(state, :assistant), 2) == "Checking the last test."
    end

    test "an ended turn has its last words on one row" do
      state = update_run(example(), "a", state: :done, finished_at: now(), plan: nil)
      assert [_bar, "The retry path looks wrong, I am checking it."] = frame(state, :assistant)
    end

    test "a workflow being written has its author's last message" do
      state =
        example()
        |> put_model(
          runs: %{
            "a" => run("a", :chat, 1),
            "n" => run("n", :chat, 2, title: "/create-workflow a nightly check")
          }
        )
        |> put_items([item("n-1", "n", 5, text: "The first phase reads the schedule.")])

      assert ["being written", _, "The first phase reads the schedule."] =
               state
               |> frame({:run, "n"})
               |> List.update_at(0, &(&1 |> String.split("  ", trim: true) |> Enum.at(1)))
    end

    test "what an agent does now and said last are drawn once when they are the same" do
      state =
        update_agent(example(), "exq", now: "I run the checks.", said: "I run\nthe checks. ")

      rows = frame(state, {:run, "s"})
      assert List.last(rows) =~ ~r/^⦁ Exq report +I run the checks\. /
      assert Enum.count(rows, &(&1 =~ "I run the checks.")) == 1
      whole!(state)

      # Two things to say are two rows.
      state = update_agent(state, "exq", said: "I run the checks. All of them.")
      assert ["⦁ Exq report" <> _, said] = state |> frame({:run, "s"}) |> Enum.take(-2)
      assert String.trim(said) == "I run the checks. All of them."
      whole!(state)

      # Where its row has no room for them all, the row under it has them.
      long = "I run the checks of both parts now."
      state = [columns: 80] |> example() |> update_agent("exq", now: long, said: long)
      assert ["⦁ Exq report" <> cut, said] = state |> frame({:run, "s"}) |> Enum.take(-2)
      assert cut =~ "…" and String.trim(said) == long
    end

    test "the assistant's newest message is left out when the row above has its words" do
      last = "The retry path looks wrong, I am checking it."
      state = update_agent(example(), "lead-a", now: last)

      assert [_bar, now, first] = frame(state, :assistant)
      assert now =~ ~r/^⦁ The retry path looks wrong, I am checking it\. +Read the domain layer$/
      assert first =~ ~r/^\d\d:\d\d  I will start with the payment module\.$/
      whole!(state)

      # A turn that waits says so above, and what it said last stays.
      paused = update_run(state, "a", state: :paused)
      assert List.last(frame(paused, :assistant)) =~ last

      # The turn that writes a workflow says its last words the same way.
      author = run("n", :chat, 4, title: "/create-workflow a nightly check")
      state = put_model(state, runs: Map.put(state.read_model.runs, "n", author))
      lead = agent("lead-n", "n", 1, role: :assistant, now: "The first phase reads it.")
      state = put_agents(state, [lead | Map.values(state.read_model.agents)])
      state = put_items(state, [item("n-1", "n", 5, text: "The first phase reads it.")])
      assert [_bar, "⦁ The first phase reads it."] = frame(state, {:run, "n"})
      whole!(state)
    end

    test "agents: a failed one says its error, files are counted, the 13th is not drawn" do
      state = example()

      changes =
        for n <- 1..3,
            do: %DTO.Change{
              id: "c#{n}",
              agent_id: "exq",
              path: "lib/#{n}.ex",
              at: n,
              file_state: :modified
            }

      state =
        state
        |> put_model(changes: Map.new(changes, &{&1.id, &1}))
        |> update_agent("oban", state: :failed, panel_state: :failed, error: "HTTP 500")

      rows = frame(state, {:run, "s"})
      assert Enum.any?(rows, &(&1 =~ ~r/^✗ Oban report +HTTP 500 /))
      assert Enum.any?(rows, &(&1 =~ ~r/^ {25}wrote lib\/3\.ex  \+2 more$/))

      for {count, drawn, last} <- [
            {7, 7, ~r/^⦁ S7/},
            {12, 12, ~r/^⦁ S12/},
            {13, 12, ~r/^\+1 agents$/}
          ] do
        agents =
          for n <- 1..count,
              do: agent("s#{n}", "s", n, title: "S#{n}", said: "words", now: "reading")

        rows = state |> put_agents(agents) |> frame({:run, "s"})
        assert Enum.count(rows, &(&1 =~ ~r/^⦁ S\d/)) == drawn
        assert List.last(rows) =~ last
        refute Enum.any?(rows, &(&1 =~ "words"))
      end

      # The ones that need the eye are drawn first of all.
      agents =
        for n <- 1..14,
            do:
              agent("s#{n}", "s", n,
                title: "S#{n}",
                state: if(n == 14, do: :failed, else: :running),
                panel_state: if(n == 14, do: :failed, else: :working),
                error: "HTTP 500"
              )

      assert state
             |> put_agents(agents)
             |> frame({:run, "s"})
             |> Enum.any?(&(&1 =~ ~r/^✗ S14 +HTTP 500/))
    end

    test "a running workflow has the agents of the phase that runs" do
      rows = frame(all_kinds([]), {:run, "flow"})
      assert Enum.count(rows, &(&1 =~ ~r/^⦁ .* (reading|writing) /)) == 2
      refute Enum.any?(rows, &(&1 =~ "finished"))
    end

    test "agents that failed for different reasons have at most three of them" do
      state = example()

      state =
        for {error, n} <- Enum.with_index(["one", "two", "three", "four"], 1), reduce: state do
          state -> update_agent(state, "w#{n}", error: error)
        end

      assert ["8 failed", "✗ one", "✗ two", "✗ three"] =
               state |> frame({:run, "w"}) |> Enum.drop(2)

      whole!(state)
    end

    test "an ended run says first how many of its agents failed" do
      state = update_run(example(), "s", state: :done, finished_at: now())
      state = update_agent(state, "lead-s", said: "Oban fits best.", panel_state: :done)
      assert ["Oban fits best."] = tl(frame(state, {:run, "s"}))

      failed =
        for id <- ["broadway", "exq"], reduce: state do
          state ->
            update_agent(state, id, state: :failed, panel_state: :failed, error: "HTTP 500")
        end

      assert ["2 failed", "Oban fits best."] = tl(frame(failed, {:run, "s"}))
      whole!(failed)

      rows = frame_rows(failed, {:run, "s"})
      span = rows |> Enum.flat_map(& &1.spans) |> Enum.find(&(value(&1) == "2 failed"))
      assert span.style.foreground == Theme.style(:error, failed.capabilities).foreground

      # An agent that ran out of turns failed too, one that was stopped did not.
      stopped =
        failed
        |> update_agent("exq", state: :stopped, panel_state: :stopped)
        |> update_agent("oban", panel_state: :turn_limit)
        |> update_run("s", state: :stopped)

      assert ["2 failed", "Oban fits best."] = tl(frame(stopped, {:run, "s"}))

      # The one error of a failed run says itself how many stopped on it.
      failed = update_run(failed, "s", state: :failed)

      assert ["2 of 3 agents stopped on the same error: HTTP 500"] =
               tl(frame(failed, {:run, "s"}))

      # The turn of the assistant has helpers, not agents.
      helper = agent("h", "a", 2, state: :failed, panel_state: :failed)
      state = update_run(state, "a", state: :done, finished_at: now(), plan: nil)
      state = put_agents(state, [helper | Map.values(state.read_model.agents)])
      assert [_bar, "The retry path looks wrong, I am checking it."] = frame(state, :assistant)
    end

    test "a swarm whose agents all failed on the model names its own setting" do
      state = update_run(example(), "s", state: :failed, finished_at: now())

      state =
        for id <- ["oban", "broadway", "exq"], reduce: state do
          state ->
            update_agent(state, id,
              state: :failed,
              panel_state: :failed,
              error: "unknown provider for model x/y"
            )
        end

      assert [
               "All 3 agents stopped on the same error: unknown provider for model x/y",
               "Check Worker model in Settings (F2), then run /swarm again."
             ] = tl(frame(state, {:run, "s"}))
    end

    test "agents whose provider does not serve the model name the setting, and retry is said once" do
      error =
        ~s(The model "x/y" is not available from Acme. Choose another model, then Retry. ) <>
          "(HTTP 502: unknown provider for model x/y)"

      fields = [state: :failed, panel_state: :failed, error_kind: "model_missing", error: error]

      state =
        for id <- ["oban", "broadway", "exq"],
            reduce: update_run(example(), "s", state: :failed, finished_at: now()) do
          state -> update_agent(state, id, fields)
        end

      rows = tl(frame(state, {:run, "s"}))
      assert Enum.join(rows, " ") =~ "All 3 agents stopped on the same error: The model"
      assert List.last(rows) == "Check Worker model in Settings (F2)."

      # The kind decides, not the words.
      state =
        for n <- 1..8, reduce: example() do
          state -> update_agent(state, "w#{n}", error: "gone", error_kind: "model_missing")
        end

      assert List.last(frame(state, {:run, "w"})) == "Check Workflow model in Settings (F2)."
      whole!(state)
    end

    test "a failed turn says its own error, whatever its helpers failed on" do
      error = "unknown provider for model x/y"

      helpers =
        for id <- ["h1", "h2"], run <- ["a", "author"] do
          agent(id <> run, run, 2, state: :failed, panel_state: :failed, error: error)
        end

      author = run("author", :chat, 4, title: "/create-workflow a nightly check")
      state = example()
      agents = Map.merge(state.read_model.agents, Map.new(helpers, &{&1.id, &1}))
      runs = Map.put(state.read_model.runs, "author", author)

      state =
        for id <- ["a", "author"], reduce: put_model(state, runs: runs, agents: agents) do
          state -> update_run(state, id, state: :failed, finished_at: now(), error: error)
        end

      assert [_bar, "✗ unknown provider for model x/y", said] = frame(state, :assistant)
      assert said == "The retry path looks wrong, I am checking it."

      # The turn that writes a workflow is one too: its helpers are not the workflow's agents.
      assert [_bar, "✗ unknown provider for model x/y"] = frame(state, {:run, "author"})
    end

    test "no frame ever lists a tool call" do
      refute Enum.any?(list(example()), &(&1 =~ "payment.ex" or &1 =~ "queue benchmarks"))
    end
  end

  test "more than 20 runs: the first 20, how many more, and the one the cursor is on" do
    runs = for n <- 1..25, do: ended(run("r#{n}", :swarm, n), :done, n * 1_000 + 500)
    state = %{open(runs) | main_view: :runs}
    %{spans: spans} = layout(state, width(state))

    assert length(spans) == 20
    assert List.last(list(state)) =~ ~r/^ 5 earlier runs · Ctrl-G/

    # Down stops at the last frame drawn.
    last = Enum.reduce(1..30, state, fn _, state -> press!(state, down()) end)
    assert last.runs_cursor == List.last(spans).key

    # An older one that was open keeps its frame when Esc comes back.
    state = %{state | runs_cursor: {:run, "r1"}}
    assert List.last(layout(state, width(state)).spans).key == {:run, "r1"}
    assert List.last(list(state)) =~ ~r/^ 4 earlier runs · Ctrl-G/
  end

  test "without an assistant the last ! command stands under the frames" do
    shell = %DTO.ShellItem{
      id: "x",
      conversation_id: "c",
      command: "mix test",
      output: "one\ntwo\nthree\nfour",
      state: :done,
      exit_code: 2,
      at: 5
    }

    older = %{shell | id: "y", command: "ls", at: 4}
    runs = [run("s1", :swarm, 1), run("s2", :swarm, 2)]
    state = %{open(runs) | main_view: :runs} |> put_model(shells: %{"x" => shell, "y" => older})

    assert ["", "    $ mix test" <> status, "      one", "      two", "      three"] =
             state |> list() |> Enum.take(-5) |> Enum.map(&String.trim_trailing/1)

    assert String.trim(status) == "exit 2"

    refute Enum.any?(list(put_model(example(), shells: %{"x" => shell})), &(&1 =~ "mix test"))
  end

  test "without an assistant the messages on their way stand under the frames" do
    sending = %{
      id: "d1",
      conversation_id: "c",
      run_id: nil,
      text: "and the licences?",
      status: :sending,
      at: 0,
      reason: nil
    }

    waiting = fn state ->
      queued = Map.put(state.read_model.snapshots.workspace, :queued_texts, ["then tidy up"])
      state = put_in(state.read_model.snapshots.workspace, queued)
      Map.put(state, :deliveries, [sending])
    end

    runs = [run("s1", :swarm, 1), run("w1", :workflow, 2)]
    state = waiting.(%{open(runs) | main_view: :runs})
    rows = state |> list() |> Enum.take(-5) |> Enum.map(&String.trim_trailing/1)

    assert ["", "  ▐ then tidy up", queued, "  ▐ and the licences?", sent] = rows
    assert queued =~ ~r/^ +queued · sends after the running turn/
    assert sent =~ ~r/^ +sending/

    # Nothing of it is a frame: the arrows and Enter never stop there.
    %{spans: spans} = layout(state, width(state))
    assert spans |> Enum.map(& &1.key) |> Enum.reject(&is_nil/1) |> length() == 2

    # The assistant's transcript has them, so nothing is said twice.
    refute Enum.any?(list(waiting.(example())), &(&1 =~ ~r/then tidy up|and the licences/))
  end

  # ---------------------------------------------------------- the scrolling

  test "the frame under the cursor is on screen, whole or from its title on" do
    for rows <- [20, 30, 45], columns <- [170, 100] do
      state = %{all_kinds(columns: columns, rows: rows) | runs_cursor: nil}
      {entries, 0} = MainView.listed(state)
      count = length(entries)
      moves = List.duplicate(:down, count) ++ List.duplicate(:up, count)

      Enum.reduce(moves, state, fn direction, state ->
        {state, []} = Reducer.update(state, {:main_view, {:move, direction}})
        assert_visible(state)
        state
      end)
    end
  end

  defp assert_visible(state) do
    entry = MainView.selected(state)
    rows = main(state)
    height = ScrollMetrics.content_height(state, :main)
    span = Enum.find(layout(state, width(state)).spans, &(&1.key == entry.key))

    assert at = Enum.find_index(rows, &(&1 =~ ~r/^\S+ \S+ #{Regex.escape(entry.name)}  /u)),
           Enum.join(rows, "\n")

    if span.height <= height - 2,
      do: assert(Enum.at(rows, at + span.height - 1) =~ "Enter open", Enum.join(rows, "\n")),
      else: assert(at <= 1, Enum.join(rows, "\n"))
  end

  test "a cut list says how many rows are above and below" do
    row = &Draw.row([{"row #{&1}", :text_primary}], [], 30, example())

    # Two frames of four rows and a blank one after each.
    blocks =
      for {key, first, count} <- [{:a, 1, 4}, {nil, 5, 1}, {:b, 6, 4}, {nil, 10, 1}],
          do: {key, count, fn -> Enum.map(first..(first + count - 1), row) end}

    window = fn offset, height ->
      blocks
      |> FrameList.window(offset, height, 30, example())
      |> Enum.map(&(&1 |> row_text() |> String.trim()))
    end

    assert window.(0, 10) == for(n <- 1..10, do: "row #{n}")
    assert window.(0, 4) == ["row 1", "row 2", "row 3", "▾ 7 more rows  PgDn"]
    assert window.(3, 4) == ["▴ 4 more rows  PgUp", "row 5", "row 6", "▾ 4 more rows  PgDn"]
    assert window.(6, 4) == ["▴ 7 more rows  PgUp", "row 8", "row 9", "row 10"]
    # Clamped when drawn: rows go while the runs work.
    assert window.(60, 4) == window.(6, 4)
    assert window.(3, 1) == ["row 4"]
    assert window.(3, 0) == []

    assert FrameList.layout(blocks) == %{
             total: 10,
             spans: [%{key: :a, first: 0, height: 4}, %{key: :b, first: 5, height: 4}]
           }

    # What is not on screen is not drawn.
    unseen = {:unseen, 5, fn -> flunk("drawn") end}
    assert [_, _, _] = FrameList.window([hd(blocks), unseen], 0, 3, 30, example())
  end

  test "keep_visible moves no further than it must" do
    layout = %{
      total: 60,
      spans: [
        %{key: :a, first: 5, height: 6},
        %{key: :b, first: 12, height: 6},
        %{key: :tall, first: 19, height: 30},
        %{key: :last, first: 50, height: 10}
      ]
    }

    keep = &FrameList.keep_visible(&1, layout, &2, 20)
    # The first frame brings the rows above it.
    assert keep.(12, :a) == 0
    assert keep.(3, :b) == 3
    assert keep.(12, :b) == 11
    assert keep.(0, :b) == 0
    # A frame taller than the view shows its top, coming from either side.
    assert keep.(0, :tall) == 18
    assert keep.(40, :tall) == 18
    assert keep.(18, :last) == 40
    assert keep.(99, :gone) == 40
  end

  test "the wheel and the paging keys move the frames, never the transcript behind them" do
    state = %{example(rows: 16) | runs_cursor: :assistant}
    state = put_in(state.pages[:workspace].before_cursor, "older")
    height = ScrollMetrics.content_height(state, :main)
    total = length(layout(state, width(state)).rows)

    scroll = fn state, operation ->
      {next, effects} = Reducer.update(state, {:scroll, "main", operation})
      assert effects == []
      assert next.scrolls == state.scrolls and next.pages == state.pages
      assert next.runs_cursor == state.runs_cursor
      next
    end

    assert scroll.(state, {:line, 3}).runs_offset == 3
    assert scroll.(state, {:line, -3}).runs_offset == 0
    assert scroll.(state, :last).runs_offset == total - height
    assert scroll.(scroll.(state, :last), :first).runs_offset == 0

    # Each page starts with the rows the "more rows" lines covered.
    [last_drawn | _] = state |> main() |> Enum.take(height - 1) |> Enum.reverse()
    paged = scroll.(state, {:page, 1})
    assert paged.runs_offset == height - 2
    refute last_drawn in (paged |> main() |> Enum.take(1))
    assert Enum.at(list(state), height - 1) |> String.trim_trailing() == Enum.at(main(paged), 1)
  end

  # What closes a page that could not be drawn lays out no row (`step_out/1`).
  test "a run left without a layout is on screen, and moving goes on from there" do
    state = 20 |> crowd(columns: 80, rows: 24) |> rich()
    %{key: key, request: request} = state |> MainView.entries() |> List.last()
    refute Enum.any?(main(state), &(&1 =~ request))

    {left, _effects} = state |> opened(key) |> Reducer.MainView.step_out()
    assert MainView.of(left) == :runs and MainView.current(left).key == key
    drawn = main(left)
    assert Enum.any?(drawn, &(&1 =~ request)), Enum.join(drawn, "\n")

    # Where the keys that choose would have put it.
    %{runs_offset: offset} = Reducer.MainView.handle(opened(state, key), :back)
    assert offset > 0 and main(%{left | runs_offset: offset}) == drawn
    {scrolled, []} = Reducer.update(left, {:scroll, "main", {:line, -3}})
    assert scrolled.runs_offset == offset - 3
    {moved, _effects} = Reducer.update(left, {:main_view, {:move, :down}})
    assert moved.runs_offset == offset
  end

  test "an approval card over All runs covers no frame title" do
    ask = %DTO.PendingInteraction{
      id: "ask",
      run_id: "s",
      conversation_id: "c",
      node_id: "op",
      kind: :approval,
      state: :pending,
      expected_revision: 3,
      allowed_actions: [:approve, :deny],
      created_at: 1,
      approval: %DTO.Approval{
        tool: "run_command",
        command: "mix test",
        arguments_preview: "",
        agent_id: "exq"
      }
    }

    for rows <- [30, 45] do
      state = example(rows: rows) |> rich() |> put_model(interactions: %{"ask" => ask})
      state = update_agent(state, "exq", state: :waiting_approval, panel_state: :needs_you)
      state = update_run(state, "s", state: :waiting_approval)
      drawn = main(state)

      card = Enum.find_index(drawn, &(&1 =~ ~r/^ +╭─ ! .*wants to run a command/u))
      assert card, Enum.join(drawn, "\n")
      bottom = Enum.find_index(drawn, &(&1 =~ ~r/^ +╰─+╯$/u))
      # On the composer, with its one blank row.
      assert bottom == length(drawn) - 2

      # The list has the rows above the card and its blank one: each title that
      # belongs there is on screen, and the rows that do not fit are counted
      # below, not covered.
      %{total: total, spans: spans} = layout(state, width(state))
      height = card - 1
      cut = total - state.runs_offset - height
      drawn_rows = if cut > 0, do: height - 1, else: height

      titles =
        for %{key: key, first: first} <- spans, first - state.runs_offset < drawn_rows do
          name = Enum.find(MainView.entries(state), &(&1.key == key)).name
          title = Enum.at(drawn, first - state.runs_offset)
          assert title =~ ~r/^╭─ \S+ #{name}  /u, Enum.join(drawn, "\n")
          key
        end

      if rows == 30 do
        assert titles == [:assistant, {:run, "s"}]
        assert Enum.at(drawn, drawn_rows) == " ↓ #{cut + 1} more rows  PgDn"
      else
        assert titles == [:assistant, {:run, "s"}, {:run, "w"}] and cut <= 0
      end

      assert Enum.any?(drawn, &(&1 =~ ~r/^╭─ ⋔ Swarm .* ! needs you/))
    end
  end

  # ----------------------------------------------------- the title, the head

  test "the title row is the path to what is open" do
    state = rich(example())
    assert hd(screen(state)) =~ ~r/  All runs$/

    state = opened(state, {:run, "s"})
    assert hd(screen(state)) =~ ~r/  All runs ›  ⋔ Swarm$/
    refute hd(screen(state)) =~ "Assistant"

    {x, 0} = locate(state, "⋔ Swarm")
    chip = cell_style(plan(state), x, 0)
    assert chip.background == Theme.tone(:run_swarm, :full, state.capabilities).value
  end

  test "an opened entry has its bar, what happens now and a rule above its rows" do
    [bar, now, rule | rows] = example() |> rich() |> opened({:run, "s"}) |> main()
    assert bar =~ ~r/^ 🬋+ 🬋+ 🬋+  2 of 3 ended/u
    assert now =~ ~r/^ ● Lead waits for 1 agent$/
    assert rule =~ ~r/^ ─+$/u
    assert hd(rows) =~ "/swarm compare three queue libraries"

    [bar, phases, rule | _] = example() |> rich() |> opened({:run, "w"}) |> main()
    assert bar =~ "3 of 4 phases"
    assert phases =~ ~r/^ ✗ Baseline +✗ Hunt +· Verify +✗ Report$/
    assert rule =~ ~r/^ ─+$/u

    # An ended one with nothing to say has no second row.
    state = update_run(example(), "a", state: :done, finished_at: now(), plan: nil)
    [_bar, rule | _] = state |> rich() |> opened(:assistant) |> main()
    assert rule =~ ~r/^ ─+$/u
  end

  test "an opened run without a row says so while they are on their way, and has nothing to scroll" do
    state = example()
    runs = Map.put(state.read_model.runs, "goal", run("goal", :goal, 4))
    state = state |> put_model(runs: runs) |> opened({:run, "goal"})

    # The first action opens the run's own watch.
    {state, _effects} = Reducer.update(state, {:scroll, "main", {:line, -3}})
    assert Enum.at(main(state), 3) == "  loading…"
    assert ScrollMetrics.order(state, :main, :workspace) == []
    assert {state, []} = Reducer.update(state, {:scroll, "main", {:line, -3}})

    # It has none.
    ready = put_in(state.watches.inspector.status, :ready)
    assert ready |> main() |> Enum.drop(3) |> Enum.all?(&(&1 == ""))
  end

  # --------------------------------------------- the assistant's transcript

  describe "the marker of another run" do
    # As the painter has it, with the shell commands in place.
    defp transcript(state) do
      state = ShellItems.merge(state)
      width = width(state)
      {blocks, _first, _total} = Turns.viewport(state, width, 10_000)
      rows = blocks |> Enum.map_join("\n", &row_text/1) |> String.split("\n")

      heights = state |> Turns.view_order() |> Enum.map(&Turns.height(state, width, &1))
      assert length(rows) == Enum.sum(heights)
      Enum.map(rows, &String.trim_trailing/1)
    end

    defp at(rows, pattern), do: Enum.find_index(rows, &(&1 =~ pattern))

    test "is two rows at its place in time, and none of the run's own" do
      rows = example() |> rich() |> opened(:assistant) |> transcript()
      swarm = at(rows, ~r/^  ⋔ Swarm  compare three queue libraries  working  4m 06s$/)
      workflow = at(rows, ~r/^  ◫ Workflow  find outdated packages  ✗ failed  2m 05s$/)

      assert swarm && workflow == swarm + 2, Enum.join(rows, "\n")
      assert Enum.at(rows, swarm - 1) == "" and Enum.at(rows, swarm + 1) == ""
      assert length(rows) == workflow + 1
      refute Enum.any?(rows, &(&1 =~ "queue benchmarks" or &1 =~ "/swarm"))

      # Narrow: the request gives way to how the run ended.
      rows = [columns: 80] |> example() |> rich() |> opened(:assistant)
      long = String.duplicate("compare the queue libraries ", 5)
      rows = rows |> update_run("s", title: long) |> transcript()
      assert at(rows, ~r/^  ⋔ Swarm  compare the .*…  working  4m 06s$/)
    end

    test "has a blank row after it, also before a turn without a prompt" do
      state = example() |> rich() |> opened(:assistant)
      # The engine starts a turn when a run it launched has ended.
      follow = ended(run("b", :chat, 4, parent_run_id: "s"))
      state = put_model(state, runs: Map.put(state.read_model.runs, "b", follow))
      answer = item("b-1", "b", 9, text: "Both are done.")
      rows = state |> put_items(example_items() ++ [answer]) |> transcript()

      marker = at(rows, ~r/^  ◫ Workflow  find outdated packages/)
      assert ["", "  ✳ Assistant" <> _, "    Both are done."] = Enum.drop(rows, marker + 1)

      # With one entry nothing stands between two turns, as before.
      state = put_model(state, runs: Map.take(state.read_model.runs, ["a", "b"]))
      rows = state |> put_items(Enum.take(example_items(), 5) ++ [answer]) |> transcript()
      header = length(rows) - 2
      assert Enum.at(rows, header) =~ "✳ Assistant"
      assert Enum.at(rows, header - 1) =~ "The retry path looks wrong"
    end

    test "of a workflow whose author turn is not loaded is on the workflow's first row" do
      state = example()
      author = run("author", :chat, 4, title: "/create-workflow a nightly check", state: :done)

      flow =
        run("flow", :workflow, 5, title: "/nightly", parent_run_id: "author", started_at: now())

      runs = Map.merge(state.read_model.runs, %{"author" => author, "flow" => flow})

      state =
        state
        |> put_model(runs: runs)
        |> put_items(
          example_items() ++
            [
              item("f-0", "flow", 3, role: :user, text: "/nightly"),
              item("f-1", "flow", 2, text: "Read the schedule.")
            ]
        )
        |> opened(:assistant)
        |> rich()

      rows = transcript(state)
      assert at(rows, ~r/^  ◫ Workflow 2  a nightly check  working/), Enum.join(rows, "\n")
      refute Enum.any?(rows, &(&1 =~ "Read the schedule"))

      # With both loaded there is one marker, on the author's first row.
      author_item =
        item("n-0", "author", 9, role: :user, text: "/create-workflow a nightly check")

      items = example_items() ++ [author_item, state.read_model.transcript["f-0"]]
      rows = state |> put_items(items) |> transcript()
      assert Enum.count(rows, &(&1 =~ "a nightly check")) == 1
    end

    test "leaves the ! commands, the queued messages and the approval notices between runs" do
      shell = %DTO.ShellItem{
        id: "x",
        conversation_id: "c",
        command: "mix test",
        output: "ok",
        state: :done,
        exit_code: 0,
        at: now() - 90_000
      }

      items =
        Enum.map(example_items(), &if(&1.id == "w-0", do: %{&1 | at: now() - 50_000}, else: &1))

      state =
        example()
        |> put_items(items)
        |> rich()
        |> opened(:assistant)
        |> put_model(shells: %{"x" => shell})

      state =
        put_in(
          state.read_model.snapshots.workspace,
          Map.put(state.read_model.snapshots.workspace, :queued_texts, ["then tidy up"])
        )

      notice = %{conversation_id: "c", from: :auto, to: :full_access, at: now() - 200_000}
      state = Map.put(state, :policy_notices, [notice])

      rows = transcript(state)
      swarm = at(rows, ~r/⋔ Swarm  compare/)
      workflow = at(rows, ~r/◫ Workflow  find/)
      command = at(rows, ~r/^    \$ mix test +exit 0$/)
      notice = at(rows, ~r/^    Approvals: auto → full access$/)
      queued = at(rows, ~r/▏ then tidy up$/)

      assert command && notice && queued, Enum.join(rows, "\n")
      assert swarm < command and command < workflow
      # The workflow was the newest run then: its marker carries the notice.
      assert notice == workflow + 1
      # The queue is the assistant's, though other runs are newer.
      assert queued < swarm
      assert Enum.at(rows, queued + 1) =~ "queued · sends after the running turn"
    end

    test "is what the opened run is not: its own transcript has every row" do
      state = example() |> rich() |> opened({:run, "s"})

      state =
        put_items(
          state,
          example_items() ++
            [
              item("s-2", "s", 20,
                role: :user,
                text: "also compare the licences",
                target_kind: :steer
              )
            ]
        )

      rows = transcript(state)
      assert at(rows, ~r/▏ \/swarm compare three queue libraries/)
      assert at(rows, ~r/search queue benchmarks/)
      # A message the user sent to the lead.
      assert at(rows, ~r/▏ also compare the licences/)
      refute Enum.any?(rows, &(&1 =~ "checkout" or &1 =~ "outdated"))

      # Queued messages are the assistant's.
      state =
        put_in(
          state.read_model.snapshots.workspace,
          Map.put(state.read_model.snapshots.workspace, :queued_texts, ["then tidy up"])
        )

      refute at(transcript(state), ~r/then tidy up/)
    end

    test "a failed swarm says what failed and what to do" do
      state = example() |> rich() |> opened({:run, "s"})
      state = update_run(state, "s", state: :failed, finished_at: now(), error: "HTTP 500")
      rows = transcript(state)
      assert at(rows, ~r/Failed · HTTP 500/)
      assert at(rows, ~r/Ctrl-P → Retry failed run/)
    end
  end

  # Every wheel line measures the transcript. Asking for the markers again for
  # each run made that quadratic in the runs, with one entry too.
  test "scrolling works out once which runs are markers" do
    for swarms? <- [false, true] do
      [short, long] =
        for count <- [100, 200] do
          runs =
            for n <- 1..count,
                do:
                  ended(run("r#{n}", if(swarms? and rem(n, 2) == 0, do: :swarm, else: :chat), n))

          items = for n <- 1..count, do: item("i#{n}", "r#{n}", count - n, text: "words")
          state = runs |> open() |> put_items(items) |> opened(:assistant)
          reductions(fn -> Reducer.update(state, {:scroll, "main", {:line, -1}}) end)
        end

      assert long < 3 * short
    end
  end

  defp reductions(fun) do
    fun.()
    {:reductions, before} = Process.info(self(), :reductions)
    fun.()
    {:reductions, ending} = Process.info(self(), :reductions)
    ending - before
  end

  # --------------------------------------------------------------- the keys

  test "select mode starts on the last row the opened run draws" do
    state = opened(example(), :assistant)
    selected = press!(state, ctrl("t"))
    # The newest item is the workflow's marker, the last row on screen.
    assert selected.selection["main"] == "w-0"

    items =
      example_items() ++
        [item("w-1", "w", 100, text: "hidden"), item("s-9", "s", 5, text: "hidden")]

    selected = state |> put_items(items) |> press!(ctrl("t"))
    assert selected.selection["main"] == "w-0"
  end

  test "Esc back to All runs shows the frame it came from" do
    state = %{all_kinds(rows: 24) | runs_cursor: nil}

    for %{key: key} <- MainView.entries(state) do
      state = state |> opened(key) |> press!(Input.key(:press, :escape, []))
      assert MainView.of(state) == :runs and state.runs_cursor == key
      assert_visible(state)
    end
  end

  test "a turn of the assistant's that starts is not announced" do
    state = example() |> Map.put(:notice, nil)
    turn = run("turn", :chat, 20, parent_run_id: "s", title: "and the summary")
    {next, _effects} = run_update(state, turn)
    assert Map.has_key?(next.read_model.runs, "turn")
    assert next.notice == nil

    {next, _effects} = run_update(state, run("again", :swarm, 21, parent_run_id: "a"))
    assert next.notice == {:command_feedback, "Swarm 2 started."}
  end

  test "a projection works the entries out once" do
    state = example()
    held = MainView.with_entries(state)
    assert held.entries == MainView.entries(state)
    # What was held answers, whatever the runs say.
    assert MainView.entries(put_model(held, runs: %{})) == held.entries
    assert MainView.many?(put_model(held, runs: %{}))
    # A dialog draws another destination within the same projection.
    assert MainView.entries(%{held | destination: {:run, "s"}}) == []
    assert %State{}.entries == nil
  end
end
