defmodule SwarmCodeCLI.UI.Projector.PanelEntriesTest do
  @moduledoc """
  Runs in frames, the side panel: one frame per entry, how the entry in view
  grows, how the list folds, and which row stands for which run or agent.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.UI.MainViewHelpers

  alias SwarmCodeCLI.UI.{Hint, Layout, MainView, Reducer, SafeText, Theme}
  alias SwarmCodeCLI.UI.DataSource.DTO
  alias SwarmCodeCLI.UI.Projector.{AllRuns, Panel, PanelOrder}
  alias SwarmCodeCLI.UI.Projector.Panel.Entries

  defp rich(state),
    do: %{
      state
      | capabilities: %{state.capabilities | glyph_tier: :rich, color_mode: :truecolor},
        panel_mode: :full
    }

  defp row_text(block), do: Enum.map_join(block.spans, &SafeText.value(&1.text))

  defp plan(state, height \\ 43, width \\ 46), do: Panel.plan(rich(state), width, height)

  defp rows(state, height \\ 43, width \\ 46) do
    for {block, _target, _opts} <- plan(state, height, width),
        do: block |> row_text() |> String.trim_trailing()
  end

  defp drawn(state, height \\ 43, width \\ 46),
    do:
      state
      |> rows(height, width)
      |> Enum.reverse()
      |> Enum.drop_while(&(&1 == ""))
      |> Enum.reverse()

  # Each row of the frame whose title names `name`, without its edges.
  defp frame(state, name, height \\ 43) do
    [_title | rest] =
      state |> rows(height) |> Enum.drop_while(&(not (&1 =~ "╭─ " and &1 =~ name)))

    rest
    |> Enum.take_while(&(not String.starts_with?(&1, "╰")))
    |> Enum.map(&(&1 |> String.slice(2..-3//1) |> String.trim_trailing()))
  end

  defp targets(state, height \\ 43),
    do: state |> plan(height) |> Enum.map(&elem(&1, 1)) |> Enum.reject(&is_nil/1)

  defp update_run(state, id, fields),
    do: update_in(state.read_model.runs[id], &struct!(&1, fields))

  defp update_agent(state, id, fields),
    do: update_in(state.read_model.agents[id], &struct!(&1, fields))

  # ------------------------------------------------------------ the drawing

  test "All runs open, the swarm selected and grown: the drawing of the spec" do
    piece = fn cells -> String.duplicate("\u{1FB0B}", cells) end
    bar = fn cells -> Enum.map_join(cells, " ", piece) end

    assert drawn(example()) == [
             " 2 working · 1 failed",
             " All runs                                open",
             "",
             "╭─ ✳ Assistant ──────────── working  5m 19s ─╮",
             "│ review the checkout code          ▄▆▄▃▅▄▄▃ │",
             "│ #{bar.([5, 5, 5, 5, 5])}  step 1 of 5 │",
             "│ ● running a command                        │",
             "╰────────────────────────────────────────────╯",
             "╭─ ⋔ Swarm ──────────────── working  4m 06s ─╮",
             "▌ compare three queue libraries      ▂▄▃▅▄▄▃ │",
             "▌ #{bar.([9, 9, 8])}  2 of 3 ended │",
             "▌ ● 1 working · 1 changed no files           │",
             "▌ ! Oban report              ▁▃▃▂▁▁   2m 41s │",
             "▌ ✓ Broadway report           ▃▃▃▂▂   3m 02s │",
             "▌ ● Exq report                ▃▂▃▃▂▃  3m 38s │",
             "╰────────────────────────────────────────────╯",
             "╭─ ◫ Workflow ──────────── ✗ failed  2m 05s ─╮",
             "│ find outdated packages              ▂▅▂▁   │",
             "│ #{bar.([6, 6, 6, 6])}  3 of 4 phases │",
             "│ all 8 agents failed                        │",
             "╰────────────────────────────────────────────╯",
             "",
             " spent 0 tokens · 3 runs",
             " ^F agents  ^N needs you  ^B panel"
           ]
  end

  test "the counts name every state there is, and only those" do
    assert hd(rows(crowd(7))) == " 1 needs you · 3 working · 1 failed · 2 done"

    # What matters less is at the end, where a narrow row is cut.
    state = crowd(3) |> update_run("a", state: :paused) |> update_run("s", state: :stopped)
    assert hd(rows(state)) == " 1 failed · 1 paused · 1 stopped"

    [{counts, _, _} | _] = plan(crowd(5))
    caps = rich(crowd(5)).capabilities
    styles = Map.new(counts.spans, &{SafeText.value(&1.text), &1.style})
    assert styles["1 needs you"].foreground == Theme.style(:warning, caps).foreground
    assert :bold in styles["1 needs you"].modifiers
    assert styles["1 failed"].foreground == Theme.style(:error, caps).foreground
    assert styles["3 working"].foreground == Theme.style(:text_muted, caps).foreground
  end

  test "All runs is open only while the main area shows it" do
    assert " All runs                                open" in rows(example())
    opened = %{example() | main_view: {:entry, :assistant}}
    assert " All runs" in rows(opened)
    # The opened entry grows then.
    assert "▸ Read the domain layer" in frame(opened, "Assistant")
  end

  # ----------------------------------------------------------- the growth

  test "a plan of many steps shows seven around the current one" do
    steps = fn current ->
      for n <- 1..12 do
        status =
          if n < current, do: :done, else: if(n == current, do: :in_progress, else: :pending)

        %DTO.PlanItem{text: "Step #{n}", status: status}
      end
    end

    at = fn current ->
      %{example() | runs_cursor: :assistant}
      |> update_run("a", plan: steps.(current))
      |> frame("Assistant")
      |> Enum.drop(3)
    end

    assert at.(6) ==
             ["✓ Step 3", "✓ Step 4", "✓ Step 5", "▸ Step 6", "· Step 7", "· Step 8", "· Step 9"]

    assert hd(at.(1)) == "▸ Step 1" and length(at.(1)) == 7
    assert List.last(at.(12)) == "▸ Step 12" and length(at.(12)) == 7
  end

  test "a judged turn without a plan grows by its judges" do
    judges = for n <- 1..2, do: agent("j#{n}", "a", n, role: :judge, title: "Judge #{n}")

    state =
      %{example() | runs_cursor: :assistant}
      |> update_run("a", plan: [], kind: :consensus, consensus: true, round: 1, rounds: 3)
      |> put_agents(example_agents() ++ judges)

    assert [_request, bar, _note, "● Judge 1" <> _, "● Judge 2" <> _] = frame(state, "Assistant")
    assert bar =~ "round 1 of 3"

    # A plan stands before them.
    plan = [%DTO.PlanItem{text: "One step", status: :in_progress}]
    assert "▸ One step" in frame(update_run(state, "a", plan: plan), "Assistant")
    refute Enum.any?(frame(update_run(state, "a", plan: plan), "Assistant"), &(&1 =~ "Judge"))
  end

  test "a workflow grows by its phases" do
    assert Enum.drop(frame(%{example() | runs_cursor: {:run, "w"}}, "Workflow"), 2) == [
             "all 8 agents failed",
             "✗ Baseline                   2 of 2 failed",
             "✗ Hunt                       4 of 4 failed",
             "· Verify                       not started",
             "✗ Report                     2 of 2 failed"
           ]

    assert Enum.drop(frame(open_workflow(), "Workflow"), 2) == [
             "● Hunt",
             "✓ Baseline                    1 of 1 ended",
             "● Hunt                        0 of 2 ended",
             "· Report                       not started"
           ]

    # A phase that came to its end without an agent never had one.
    [first, second, _report] = open_workflow().read_model.runs["f"].phases
    ended = %DTO.Phase{name: "Report", state: :done, agent_count: 0}
    state = update_run(open_workflow(), "f", phases: [first, second, ended])
    assert "· Report                         no agents" in frame(state, "Workflow")

    # An agent that is no phase's: only the phases' own counts are left.
    state = open_workflow()
    stray = agent("stray", "f", 9, started_at: now())
    agents = Map.values(state.read_model.agents) ++ [stray]

    assert "✓ Baseline                    1 of 1 ended" in frame(
             put_agents(state, agents),
             "Workflow"
           )
  end

  test "a research, which has no run, is a frame that does not grow and no target" do
    state = rich(example())
    [entry | _] = MainView.entries(state)

    research = %{
      entry
      | key: {:research, "9"},
        kind: :research,
        role: :run_research_frame,
        name: "Research",
        run: nil,
        runs: [],
        request: "which queue is fastest"
    }

    ctx = %{
      state: %{state | runs_cursor: {:research, "9"}},
      width: 46,
      mode: :full,
      entries: [research],
      current: research,
      side?: false,
      views: %{},
      hint?: false,
      labels: %{}
    }

    [framed | _] = forms = Entries.candidates(ctx, [], [], 40)
    rows = framed.()
    texts = Enum.map(rows, &(&1 |> elem(0) |> row_text()))
    assert Enum.at(texts, 3) =~ ~r/^╭─ . Research ─+ working  5m 19s ─╮$/u
    assert Enum.at(texts, 4) =~ "which queue is fastest"
    # The counts, All runs and a blank row, then title, request, bar, bottom.
    assert length(rows) == 7

    for build <- forms, {_block, target, _opts} <- build.(), do: assert(target == nil)
  end

  # ------------------------------------------------------------- the notes

  test "the note says what waits, who works, or why nobody does" do
    note = fn state, name -> state |> frame(name) |> Enum.at(2) end

    assert note.(crowd(4), "Swarm 2") == "asks a question  Ctrl-N answer"

    approval = update_run(example(), "s", state: :waiting_approval)
    assert note.(approval, "Swarm") == "asks for approval  Ctrl-N answer"

    failed = update_agent(example(), "broadway", state: :failed, panel_state: :failed)
    assert note.(failed, "Swarm") == "● 1 working · 1 failed · 1 changed no fil…"

    # An agent that was stopped has not failed.
    stopped = update_agent(example(), "broadway", state: :stopped, panel_state: :stopped)
    assert note.(stopped, "Swarm") == "● 1 working · 1 changed no files"
    phase = open_workflow() |> update_agent("dev", state: :stopped, panel_state: :stopped)
    assert "● Hunt                        1 of 2 ended" in frame(phase, "Workflow")

    # What the run itself stopped on, when not all of its agents did.
    broken =
      update_run(failed, "s", state: :failed, error: "The disk is full.", finished_at: now())

    assert note.(broken, "Swarm") == "✗ The disk is full."

    # Ended with nothing to say: the agents follow the bar.
    quiet =
      update_run(example(), "s", state: :done, finished_at: now())
      |> update_agent("oban", changes_stat: nil)
      |> update_agent("exq", state: :done, panel_state: :done, finished_at: now())

    assert note.(quiet, "Swarm") =~ ~r/^✓ Oban report/
  end

  test "a failed run with agents that did not fail says why, or how many did" do
    note = fn state, name -> state |> frame(name) |> Enum.at(2) end
    error = "The provider refused: no credits"
    fail = &update_agent(&1, &2, state: :failed, panel_state: :failed, error: &3)

    swarm = fn agent_error, run_error ->
      %{example() | runs_cursor: :assistant}
      |> fail.("oban", agent_error)
      |> fail.("exq", agent_error)
      |> update_run("s", state: :failed, error: run_error, finished_at: now())
    end

    workflow = fn agent_error, run_error ->
      %{open_workflow() | main_view: :runs, runs_cursor: :assistant}
      |> fail.("dev", agent_error)
      |> update_run("f", state: :failed, error: run_error, finished_at: now())
    end

    for {failed, name, counts} <- [
          {swarm, "Swarm", "2 of 3 agents failed"},
          {workflow, "Workflow", "1 of 3 agents failed"}
        ] do
      # All runs leaves the run's error to its frame's body, a side frame has none.
      assert note.(failed.(error, error), name) == "✗ " <> error
      assert note.(failed.(error, nil), name) == "✗ " <> error
      assert note.(failed.(nil, nil), name) == counts
    end

    # Two errors and none of the run's: neither is the reason.
    two = nil |> swarm.(nil) |> fail.("oban", "one") |> fail.("exq", "two")
    assert note.(two, "Swarm") == "2 of 3 agents failed"

    styles = fn state ->
      for {block, _, _} <- plan(state), span <- block.spans, do: {SafeText.value(span.text), span}
    end

    {_, span} = nil |> swarm.(nil) |> styles.() |> List.keyfind("2 of 3 agents failed", 0)
    caps = rich(example()).capabilities
    assert span.style.foreground == Theme.style(:error, caps).foreground
  end

  test "all agents failed is said also of agents the client does not hold" do
    note = fn state -> state |> frame("Workflow") |> Enum.at(2) end
    state = put_agents(example(), [])
    assert note.(state) == "all 8 agents failed"
    assert note.(update_run(state, "w", phases: [])) == "all agents failed"
  end

  test "the counts stand beside the lead's words only when both fit" do
    state = update_agent(example(), "exq", panel_state: :waiting)
    note = fn width -> Enum.find(rows(state, 43, width), &(&1 =~ "Lead waits")) end

    for width <- [38, 46] do
      assert note.(width) =~ "● Lead waits for 1 agent  "
      refute note.(width) =~ "changed"
    end

    assert note.(56) =~ ~r/● Lead waits for 1 agent +1 changed no files │$/

    # Of two counts the failed one stays longest.
    state = update_agent(state, "broadway", state: :failed, panel_state: :failed)
    assert Enum.any?(rows(state), &(&1 =~ ~r/● Lead waits for 1 agent +1 failed │$/))
  end

  # -------------------------------------------------------------- folding

  # The forms of the list, as one letter per entry: Grown, Framed, Line.
  defp shape(state, height) do
    for {block, {:run, _}, _} <- plan(state, height) do
      text = row_text(block)
      if String.starts_with?(text, "╭"), do: "F", else: "L"
    end
    |> Enum.join()
    |> Kernel.<>(
      if Enum.any?(targets(state, height), &match?({:agent, _, _, _}, &1)), do: "+", else: ""
    )
  end

  test "the list folds in the order of the spec, and never cuts a frame" do
    shapes = for height <- 43..5//-1, do: shape(example(), height)

    assert Enum.dedup(shapes) |> Enum.take(4) == ["FFF+", "FFL+", "FFL", "LLL"]

    # An ended entry in view keeps its growth as long as the others fold.
    state = %{example() | runs_cursor: {:run, "w"}}

    grown = fn height ->
      "✗ Hunt                       4 of 4 failed" in frame(state, "Workflow", height)
    end

    assert grown.(27)
    assert Enum.dedup(for height <- 43..10//-1, do: shape(state, height)) == ["FFF", "FFL", "LLL"]

    # Every frame drawn is whole, whatever the height.
    for count <- [2, 5, 12], height <- 8..60 do
      rows = rows(crowd(count), height)
      assert Enum.count(rows, &(&1 =~ ~r/^╭/)) == Enum.count(rows, &(&1 =~ ~r/^╰/))
      assert length(rows) == height
    end
  end

  test "an entry on one row: how far it is and its time, or the word of its state" do
    assert Enum.slice(rows(example(), 12), 3, 3) == [
             "  ✳ Assistant  review the checko… 1/5  5m 19s",
             "▌ ⋔ Swarm  compare three queue l… 2/3  4m 06s",
             "  ◫ Workflow  find outdated… ✗ failed  2m 05s"
           ]

    compact = %{rich(example()) | panel_mode: :compact}

    assert for({block, _, _} <- Panel.plan(compact, 46, 43), do: row_text(block))
           |> Enum.count(&(&1 =~ ~r/[╭╰]/u)) == 0
  end

  test "a one-row entry keeps its numbers when the count beside the bar is cut" do
    state = update_run(crowd(5), "goal", goal_iteration: 10, goal_iterations: 100)
    assert Enum.any?(rows(state, 20), &(&1 =~ ~r/Goal .* 10\/100  1m 00s$/))
  end

  test "12 entries at 30 rows: whole rows above the tail, every entry there" do
    state = crowd(12)
    rows = drawn(state, 28)
    [_keys, spent, "", last | _] = Enum.reverse(rows)
    # The runs the list has: the earlier chat turns are the assistant's.
    assert spent == " spent 0 tokens · 12 runs"
    assert last =~ ~r/^  \S \S/u
    assert Enum.count(targets(state, 28), &match?({:run, _}, &1)) == 12
    refute Enum.any?(rows, &(&1 =~ "earlier"))
  end

  test "more entries than rows: the wheel moves them, and the side list's cursor stays in view" do
    state = crowd(20)
    rows = drawn(state, 18)
    assert " more below" in rows
    assert List.last(rows) == " ^F agents  ^N needs you  ^B panel"

    scrolled = drawn(%{state | panel_scroll: 500}, 18)
    assert " more above" in scrolled
    last = state |> MainView.entries() |> List.last()
    assert Enum.any?(scrolled, &(&1 =~ last.name <> " "))

    side = Map.merge(state, %{main_view: {:entry, :assistant}, runs_side?: true})

    for scroll <- [0, 3, 500], key <- [:all | Enum.map(MainView.entries(state), & &1.key)] do
      drawn = drawn(%{side | runs_cursor: key, panel_scroll: scroll}, 18)
      # One row has the edge: the cursor's.
      wanted =
        if key == :all,
          do: "All runs",
          else: Enum.find(MainView.entries(state), &(&1.key == key)).name

      assert Enum.any?(drawn, &(String.starts_with?(&1, "▌") and &1 =~ wanted)),
             "#{inspect(key)} #{scroll}"
    end
  end

  # ------------------------------------------------ hints and the cursor

  test "each title row stands for its run and each grown agent row for its agent" do
    agents = for id <- ~w(oban broadway exq), do: {:agent, "s", id, false}
    assert targets(example()) == [{:run, "a"}, {:run, "s"}] ++ agents ++ [{:run, "w"}]
    assert targets(example(), 12) == [{:run, "a"}, {:run, "s"}, {:run, "w"}]
    assert PanelOrder.entries(rich(example())) == targets(example())
  end

  test "hint mode: the letters stand before the chip, the mark and an agent's glyph" do
    state = rich(example())
    state = %{state | hint: %{labels: Hint.labels(targets(state)), typed: ""}}
    rows = drawn(state)
    assert Enum.any?(rows, &(&1 =~ ~r/^╭─ 2  ⋔ Swarm ─+ working  4m 06s ─╮$/u))
    assert Enum.any?(rows, &(&1 =~ ~r/^▌  s  ! Oban report .+ 2m 41s │$/u))
    assert Enum.any?(drawn(state, 12), &(&1 =~ ~r/^▌  2  ⋔ Swarm  compare/u))

    # A digit opens its entry.
    {next, _} = Reducer.update(state, {:hint, {:key, "3"}})
    assert next.main_view == {:entry, {:run, "w"}}
  end

  test "the panel and the main area select the same entry, wherever the cursor is" do
    tint = fn state, key ->
      role = Enum.find(MainView.entries(state), &(&1.key == key)).role
      Theme.tone(role, :tint, state.capabilities)
    end

    # Only the selected entry's rows have a background up to their last cell.
    background = fn block -> List.last(block.spans).style.background end

    for count <- [2, 5, 12],
        state = rich(crowd(count)),
        entries = MainView.entries(state),
        %{key: key} <- entries do
      state = %{state | runs_cursor: key}
      keys = Map.new(entries, &{{:run, &1.run.id}, &1.key})

      panel =
        for {block, {:run, _} = target, _} <- Panel.plan(state, 46, 43),
            tint = background.(block),
            do: {keys[target], tint}

      main =
        for {drawn, _rows, draw} <- AllRuns.blocks(state, 123),
            drawn != nil,
            tint = Enum.find_value(draw.(), background),
            do: {drawn, tint}

      assert panel == [{key, tint.(state, key)}], "#{count} #{inspect(key)}"
      assert main == panel
    end
  end

  test "the side list shows its cursor and the key that opens" do
    state = Map.merge(rich(example()), %{main_view: {:entry, :assistant}, runs_side?: true})
    assert Layout.for_state(state).rects[:inspector]

    on = %{state | runs_cursor: {:run, "w"}}
    assert Enum.count(rows(on), &(&1 =~ ~r/^╰─+ Enter open ─╯$/u)) == 1
    assert "✗ Hunt                       4 of 4 failed" in frame(on, "Workflow")

    all = %{state | runs_cursor: :all}
    assert "▌All runs" in rows(all)
    refute Enum.any?(rows(all), &(&1 =~ "Enter open"))

    # Without the keys no frame offers one.
    refute Enum.any?(rows(example()), &(&1 =~ "Enter open"))
  end

  # ---------------------------------------------- this conversation only

  test "a live run and a question of another conversation change nothing" do
    state = crowd(5)

    other =
      run("other", :swarm, 90,
        conversation_id: "elsewhere",
        cost_usd: 2.5,
        tokens_out: 4_000,
        state: :waiting_question,
        needs_you: [%{kind: :question, node_id: "n", text: "Elsewhere?", requested_at: now()}]
      )

    ask = %DTO.PendingInteraction{
      id: "ask-other",
      kind: :approval,
      state: :pending,
      run_id: "other",
      node_id: "n",
      conversation_id: "elsewhere",
      expected_revision: 1,
      allowed_actions: [:approve, :deny]
    }

    with_other = put_in(state.read_model.runs["other"], other)
    with_other = put_in(with_other.read_model.interactions["ask-other"], ask)
    assert rows(with_other) == rows(state)
    assert Enum.any?(rows(state), &(&1 =~ "! 1 needs you · oldest first"))
    assert {:run, "other"} not in targets(with_other)
  end

  test "with one entry the panel is the run's own, as before" do
    state = put_runs(example(), [hd(example_runs())])
    rows = rows(state)
    assert hd(rows) == "▌✳ review the checkout code"
    refute Enum.any?(rows, &(&1 =~ "All runs"))
    # Nor does a research of another chat make it a list.
    assert rows(put_researches(state, [research("7")])) == rows
  end
end
