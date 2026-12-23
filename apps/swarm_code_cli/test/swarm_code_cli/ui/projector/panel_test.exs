defmodule SwarmCodeCLI.UI.Projector.PanelTest do
  @moduledoc """
  pass72 owner P: the D side panel (`Projector.Panel`), its strip and its
  order, on the `Demo.Panel` scenes that copy the D2 mockups, and the owner's
  pass-70 bugs as regressions.
  """
  use ExUnit.Case, async: true

  alias SwarmCodeCLI.Demo.Panel, as: Scenes
  alias SwarmCodeCLI.UI.{Capabilities, Layout, Paint, Projector, SafeText, Size, Width}
  alias SwarmCodeCLI.UI.Paint.{Options, Plan}
  alias SwarmCodeCLI.UI.Projector.{Panel, PanelOrder}
  alias SwarmCodeCLI.UI.Projector.Panel.Glyph

  defp caps(size, opts) do
    %Capabilities{
      size: size,
      color_mode: Keyword.get(opts, :mode, :truecolor),
      ascii?: Keyword.get(opts, :ascii?, false),
      glyph_tier: Keyword.get(opts, :tier, :rich),
      ambiguous_width: Keyword.get(opts, :policy, :narrow)
    }
  end

  defp state(scene, columns, rows, opts \\ []) do
    size = %Size{columns: columns, rows: rows}
    state = Scenes.state(scene, size, caps(size, opts))
    state = Map.put(state, :panel_mode, Keyword.get(opts, :panel, :full))

    case Keyword.get(opts, :hint) do
      nil -> state
      labels -> Map.put(state, :hint, %{labels: labels, typed: ""})
    end
  end

  defp screen(state) do
    {scene, _} = Projector.project(state)

    options = %Options{
      color_mode: state.capabilities.color_mode,
      ascii?: state.capabilities.ascii?
    }

    {:ok, plan} = Paint.build(scene, options)
    assert plan.diagnostics == []

    for y <- 0..(state.size.rows - 1) do
      for x <- 0..(state.size.columns - 1), reduce: "" do
        acc ->
          case Plan.cell(plan, x, y) do
            {:glyph, glyph, _, _} -> acc <> glyph
            _ -> acc
          end
      end
    end
  end

  defp panel_text(state) do
    rect = Layout.for_state(state).rects.inspector
    policy = state.capabilities.ambiguous_width

    state
    |> screen()
    |> Enum.slice(rect.y, rect.height)
    |> Enum.map(fn row ->
      {_, rest, _} = Width.take_cells(row, rect.x, policy)
      rest
    end)
  end

  defp row_text(block), do: Enum.map_join(block.spans, &SafeText.value(&1.text))

  # ------------------------------------------------------------- glyphs

  test "every panel glyph is one cell: rich under narrow, measured under both, ASCII is ASCII" do
    for {token, {rich, measured, ascii}} <- Glyph.table() do
      assert Width.cells(rich, :narrow) == 1, "#{token} rich #{rich}"
      assert Width.cells(measured, :narrow) == 1, "#{token} measured #{measured}"
      assert Width.cells(measured, :wide) == 1, "#{token} measured #{measured} (wide)"
      assert byte_size(ascii) == 1 and ascii < <<128>>, "#{token} ascii #{ascii}"
    end
  end

  # -------------------------------------------------- the pane's edge

  test "every panel row is exactly the pane's width, for every scene, mode, size and policy" do
    for scene <- Scenes.scenes(),
        {c, r} <- [{160, 45}, {120, 36}, {130, 24}],
        policy <- [:narrow, :wide],
        panel <- [:full, :compact],
        tier <- [:rich, :measured] do
      st = state(scene, c, r, policy: policy, panel: panel, tier: tier)
      rect = Layout.for_state(st).rects.inspector
      rows = Panel.project(st, rect, :xl)

      assert length(rows) <= rect.height, "#{scene} #{c}x#{r} #{panel}: #{length(rows)} rows"

      for block <- rows do
        text = row_text(block)

        assert Width.cells(text, policy) == rect.width,
               "#{scene} #{c}x#{r} #{policy} #{panel} #{tier}: #{inspect(text)}"
      end
    end
  end

  # Runs in frames: the side list, whatever form its entries take.
  test "every row is exactly the pane's width with 2, 5 and 12 entries" do
    for count <- [2, 5, 12],
        rows <- [30, 45, 60],
        width <- [38, 46, 56],
        policy <- [:narrow, :wide],
        panel <- [:full, :compact],
        caps <- [
          [glyph_tier: :rich, color_mode: :truecolor],
          [glyph_tier: :measured, color_mode: :truecolor],
          [ascii?: true, color_mode: :monochrome]
        ],
        hint? <- [false, true] do
      st = SwarmCodeCLI.UI.MainViewHelpers.crowd(count, rows: rows)
      caps = struct!(st.capabilities, [ambiguous_width: policy] ++ caps)
      st = %{st | capabilities: caps, panel_mode: panel}

      st =
        if hint? do
          plan = Panel.plan(st, width, rows - 2)
          entries = plan |> Enum.map(&elem(&1, 1)) |> Enum.reject(&is_nil/1)
          %{st | hint: %{labels: SwarmCodeCLI.UI.Hint.labels(entries), typed: ""}}
        else
          st
        end

      blocks = Panel.project(st, %{width: width, height: rows - 2}, :xl)
      assert length(blocks) == rows - 2, "#{count} entries at #{width}x#{rows} #{panel}"

      for block <- blocks do
        text = row_text(block)

        assert Width.cells(text, policy) == width,
               "#{count} entries at #{width}x#{rows} #{policy} #{panel}: #{inspect(text)}"
      end
    end
  end

  test "regression: nothing is painted past the panel's last content column" do
    for scene <- Scenes.scenes(), policy <- [:narrow, :wide] do
      st = state(scene, 160, 45, policy: policy, tier: :measured)

      for row <- panel_text(st) do
        # The pane's last cell is its right margin.
        assert String.ends_with?(row, " "), "#{scene} #{policy}: #{inspect(row)}"
        assert Width.cells(row, policy) == 46
      end
    end
  end

  test "regression: no stray column of half blocks beside the agents" do
    for scene <- Scenes.scenes(), tier <- [:rich, :measured] do
      rows = panel_text(state(scene, 160, 45, tier: tier))
      grid = Enum.map(rows, &String.graphemes/1)

      for x <- 0..45 do
        column = Enum.map(grid, &Enum.at(&1, x))

        runs =
          column
          |> Enum.chunk_by(&(&1 == "▐"))
          |> Enum.filter(&(hd(&1) == "▐"))
          |> Enum.map(&length/1)

        assert Enum.all?(runs, &(&1 < 3)), "#{scene} #{tier}: a ▐ column at #{x}"
      end
    end
  end

  test "regression: no status pill, operation, tool name or isolation text in the panel" do
    for scene <- Scenes.scenes() do
      text = scene |> state(160, 45) |> panel_text() |> Enum.join("\n")

      refute text =~ " active "
      refute text =~ "isolated in"
      refute text =~ "read_file"
      refute text =~ "run_command"
      refute text =~ "Operations"
      refute text =~ ~r/swarm\/[0-9a-f]{6}/
    end
  end

  test "regression: names are whole while the row has room (R14), the shared suffix shown once" do
    text = :panel_swarm_2 |> state(160, 45) |> panel_text() |> Enum.join("\n")

    # pass 75 V2: an agents row is glyph, the whole name, then its status.
    assert text =~ ~r/◒ Engine lifecycle  tracing/u
    assert text =~ ~r/◒ Data persistence  weighing/u
    # pass 75 V2: the header no longer says the shared suffix; no name repeats it.
    refute text =~ ~r/(lifecycle|persistence|tools|desktop)-review/
    refute text =~ "Engine lifec…"
  end

  defp renamed(scene, names, opts) do
    state = state(scene, 160, 45, opts)
    model = state.read_model

    agents =
      Map.new(model.agents, fn {id, a} ->
        # pass 75: a node without an AI title has its slug as its title.
        name = Map.get(names, a.name, a.name)
        {id, %{a | name: name, title: name}}
      end)

    %{state | read_model: %{model | agents: agents}}
  end

  test "regression (QA Q3): a shared prefix is dropped too, and the rows stay distinct" do
    names = %{
      "engine-lifecycle-review" => "reviewer-controllers",
      "data-persistence-review" => "reviewer-plugs-auth",
      "llm-tools-review" => "reviewer-liveviews",
      "web-ui-desktop-review" => "reviewer-accounts"
    }

    full = :panel_swarm_2 |> renamed(names, []) |> panel_text() |> Enum.join("\n")
    # pass 75 V2: the header no longer says the shared part; no name repeats it.
    refute full =~ ~r/reviewer-(controllers|plugs|liveviews|accounts)/i
    assert full =~ ~r/◒ Controllers +\S/u
    assert full =~ ~r/! Accounts +wants to run/
    refute full =~ "reviewer…"

    compact = :panel_swarm_2 |> renamed(names, panel: :compact) |> panel_text()
    rows = Enum.filter(compact, &(&1 =~ ~r/^\s+(?:\S )?[◒◌!✗] \S/u))
    shorts = Enum.map(rows, &(Regex.run(~r/[◒◌!✗] (\S+)/u, &1) |> List.last()))
    assert length(shorts) >= 4
    assert shorts == Enum.uniq(shorts), Enum.join(compact, "\n")
    assert Enum.join(compact, "\n") =~ "names drop reviewer-*"
  end

  test "regression (QA Q3): workflow step names split on ':'; band, row and panel agree" do
    names = %{
      "engine-lifecycle-review" => "review:correctness",
      "data-persistence-review" => "review:security",
      "llm-tools-review" => "review:performance",
      "web-ui-desktop-review" => "review:maintainability"
    }

    compact = :panel_swarm_2 |> renamed(names, panel: :compact) |> panel_text()
    text = Enum.join(compact, "\n")
    refute text =~ "review:…"
    # pass73 T10: the band and the row say the same whole name.
    assert text =~ ~r/! Maintainability\b/u
    assert text =~ ~r/^ │ \S Maintainability wants to run/mu
    assert text =~ ~r/Correctness /u

    full = :panel_swarm_2 |> renamed(names, []) |> panel_text() |> Enum.join("\n")
    assert full =~ "Maintainability"
    refute full =~ "review:ma…"
  end

  # --------------------------------------------------------- the frames

  test "swarm frame 2: header, the band with the literal command and ^N, found, the agents" do
    rows = :panel_swarm_2 |> state(160, 45) |> panel_text() |> Enum.map(&String.trim_trailing/1)
    text = Enum.join(rows, "\n")

    # pass 75 V2 (7.1): the in-chat run's title row from column 0, then its
    # kind, place, tokens and price (`+`: its agents carry no price), clock.
    assert Enum.at(rows, 0) == "▌⋔ architecture review"
    assert Enum.at(rows, 1) =~ ~r/^   swarm · in chat · 65k · \$0\.15\+ +02:14$/
    # pass 75 V2 (7.2, S3): the band's title, then per request its agent,
    # the literal command and why it asks, with the warning bar.
    assert text =~ ~r/^ ! 1 needs you · oldest first +\^N answer$/m
    assert text =~ ~r/^ │ ⋔ Web ui desktop wants to run$/m
    assert text =~ ~r/^ │   mix test test\/swarm_code_web\/live$/m
    assert text =~ ~r/^ │   run a command · read-only asks$/m
    # pass 75 V2 (6.1-6.6): one row per agent that is not done, by attention;
    # no tree, no lanes, no legend.
    assert text =~ ~r/^ agents +3 live$/m
    assert text =~ ~r/^ ⋔ ! Web ui desktop +wants to run$/m
    assert text =~ ~r/^   ◒ Engine lifecycle  tracing where stop is…$/m
    assert text =~ ~r/^   ◌ Lead +waiting on 3 reviewers$/m
    refute text =~ "▅▅▅▅▂"
    refute text =~ "├"
    assert text =~ "\n     Fake provider never reaches the refusal"
    refute text =~ "»"
    assert text =~ "fake.ex:88 · anthropic.ex:301"
    # pass 75 V2 (7.3): the found block: count, gauge, why, the finished agent.
    assert text =~ " found           1 of 4 in · no files changed"
    assert text =~ " ⋔ ▄▄▄▄▄▄▄▄▄ ▁▁▁▁▁▁▁▁▁ ▁▁▁▁▁▁▁▁▁ ▁▁▁▁▁▁▁▁▁"
    assert text =~ "   the Lead reports once all 4 are in"
    assert text =~ ~r/   ✓ Llm tools +1:22 · 9k/
    refute text =~ "last 60 s"
    # pass 75 V2 (7.6): the keys row is the last content row, top-anchored.
    assert rows |> Enum.reject(&(&1 == "")) |> List.last() == " ^F agents  ^N needs you  ^B panel"
    assert List.last(rows) == ""
  end

  test "the band is absent when nothing waits (frame 3), and findings take the done rows" do
    text = :panel_swarm_3 |> state(160, 45) |> panel_text() |> Enum.join("\n")

    refute text =~ "NEEDS YOU"
    # pass 75 V2 (7.3): a finished agent's conclusion and its refs in `found`.
    assert text =~ ~r/   ✓ Engine lifecycle +1:28 · 19k/
    assert text =~ "\n     stop reason read before the flush"
    assert text =~ "\n     run_server.ex:214 · agent_server.ex:88"
    assert text =~ "found           3 of 4 in"
  end

  test "regression: a stopped swarm counts only done agents and never says the Lead is merging" do
    state = state(:panel_swarm_3, 160, 45)
    model = state.read_model
    run_id = Projector.Support.run(state).id

    stopped = fn
      %{state: :done} = agent -> agent
      agent -> %{agent | state: :stopped, panel_state: :stopped}
    end

    model = %{
      model
      | runs: Map.update!(model.runs, run_id, &%{&1 | state: :stopped}),
        agents: Map.new(model.agents, fn {id, a} -> {id, stopped.(a)} end)
    }

    text = %{state | read_model: model} |> panel_text() |> Enum.join("\n")

    refute text =~ "is merging"
    # pass 75 V2: a run that no longer runs says no why-line at all.
    refute text =~ ~r/the Lead (reports|waits|is writing)/
    # pass72 G20 (QA Q23): the state word is not said twice.
    assert text =~ "before it finished"
    refute text =~ ~r/stopped\s+stopped/
    refute text =~ "weighing flush vs retry order"
    assert text =~ "found           3 of 4 in"
  end

  test "regression: a worker's finding skips the engine's branch notice (real run, pass72)" do
    state = state(:panel_swarm_3, 160, 45)
    model = state.read_model
    {id, agent} = Enum.find(model.agents, fn {_, a} -> a.name == "llm-tools-review" end)
    agent = %{agent | finding: nil, finding_refs: []}

    report = %SwarmCodeCLI.UI.DataSource.DTO.TranscriptItem{
      id: "notice-1",
      run_id: agent.run_id,
      conversation_id: "c",
      node_id: "notice-node",
      agent_id: id,
      revision: 1,
      role: :assistant,
      kind: :text,
      state: :done,
      text:
        "The first line of `mix help compile` output is:\n\n**Compiles source files**\n\n" <>
          "[Changes on branch swarm/f57efad4/run-mix-help-a7aff23e (65 files changed, " <>
          "+299 -17711). Integrate them with the integrate_agent tool when they are good.]\n" <>
          "Delta patch captured: 624204 bytes, 65 files changed",
      reasoning: "",
      created_sequence: 99_999,
      at: 0
    }

    model = %{
      model
      | agents: Map.put(model.agents, id, agent),
        transcript: Map.put(model.transcript, report.id, report)
    }

    text = %{state | read_model: model} |> panel_text() |> Enum.join("\n")

    refute text =~ "Changes on branch"
    assert text =~ "\n     The first line of mix help compile"
    assert text =~ "Compiles source files"
  end

  test "compact: one row per agent that is not done: mark, glyph, its one name, its figure" do
    rows = :panel_swarm_2 |> state(160, 45, panel: :compact) |> panel_text()
    text = Enum.join(rows, "\n")

    assert text =~ "! 1 needs you · oldest first"
    # pass 75 (7.9): a compact run is its header's row 1.
    assert text =~ ~r/^▌⋔ architecture review +$/m
    # pass73 T10: the full panel's name, never a shorter word for the agent.
    # pass 75 (7.9): no lane, no status text; a done agent has no row.
    assert text =~ ~r/^   ◒ Engine lifecycle +$/m
    assert text =~ ~r/^ ⋔ ! Web ui desktop +$/m
    refute text =~ "Llm tools"
    assert text =~ " found           1 of 4 in"
    assert text =~ ~r/^ │ ⋔ Web ui desktop wants to run *$/m
    assert text =~ ~r/^ │   mix test/m
    # pass 75 (7.9): the spent and keys rows end the content.
    content = rows |> Enum.map(&String.trim_trailing/1) |> Enum.reject(&(&1 == ""))
    assert List.last(content) == " ^F agents  ^N needs you  ^B panel"
    assert Enum.at(content, -2) =~ ~r/^ spent \$0\.15\+ · 65k tokens · 1 run$/
  end

  test "heavy full: no load row, two requests oldest first, every run's header row" do
    text = :panel_heavy |> state(160, 45) |> panel_text() |> Enum.join("\n")

    # pass 75 V2: no load row; the rows past the pane are counted, and the
    # spent and keys rows stay whole under them.
    refute text =~ "5 runs · 17 agents"

    assert text =~
             ~r/^ \+\d+ more · Ctrl-G all runs *\n spent \$1\.71\+ · 223k tokens · 5 runs *\n \^F agents  \^N needs you  \^B panel/m

    assert text =~ ~r/^▌⋔ architecture review *$/m
    assert text =~ ~r/^ ⚖ should runs own worktrees\? +03:10 *$/m
    # Every shown run's agents are in the one agents block.
    assert text =~ ~r/^ ⋔ ! Plug +wants to run *$/m
    assert text =~ ~r/^ ⧉ ✗ Retry tests +tests failed/m
    assert text =~ "! 2 need you · oldest first"
    assert text =~ ~r/│ ⋔ Plug wants to run *\n │   edit lib\/api\/plug.ex/
    assert text =~ ~r/│ ⋔ Plug wants to run(.|\n)*│ ⋔ Web ui desktop wants to run/
    assert text =~ ~r/^ ⋔ api hardening  0 of 3 in +05:02 *$/m
    assert text =~ ~r/^ ◉ suite green +11:40 *$/m
    assert text =~ ~r/^ ⧉ ship retry +04:12 *$/m
  end

  # pass 75 (7.5): the chat's earlier runs are one worded row, no `×` rows.
  test "earlier runs are one worded row: finished, stopped or runs, one run singular" do
    st = state(:panel_chat, 160, 45)
    rows = st |> panel_text() |> Enum.map(&String.trim_trailing/1)
    assert " earlier  2 finished runs in this chat Ctrl-R" in rows
    refute Enum.any?(rows, &(&1 =~ "×"))
    refute Enum.any?(rows, &(&1 =~ "architecture review"))

    runs = st.read_model.runs
    [first, second] = runs |> Map.values() |> Enum.filter(&(&1.state == :done))

    with_states = fn states ->
      model = st.read_model

      runs =
        Enum.zip([first, second], states)
        |> Enum.reduce(runs, fn {run, s}, acc -> Map.put(acc, run.id, %{run | state: s}) end)

      %{st | read_model: %{model | runs: runs}} |> panel_text() |> Enum.join("\n")
    end

    assert with_states.([:stopped, :failed]) =~ " earlier  2 stopped runs in this chat"
    assert with_states.([:done, :failed]) =~ " earlier  2 runs in this chat"

    one = %{st | read_model: %{st.read_model | runs: Map.delete(runs, first.id)}}
    assert one |> panel_text() |> Enum.join("\n") =~ " earlier  1 finished run in this chat"

    # With no earlier run there is no row.
    none = %{st | read_model: %{st.read_model | runs: Map.drop(runs, [first.id, second.id])}}
    refute none |> panel_text() |> Enum.join("\n") =~ "earlier"
  end

  test "heavy compact fits 160x45 and 120x36 and keeps every run" do
    for {c, r} <- [{160, 45}, {120, 36}] do
      text = :panel_heavy |> state(c, r, panel: :compact) |> panel_text() |> Enum.join("\n")

      for title <- ["architecture review", "api hardening", "suite green", "ship retry"] do
        assert text =~ title, "#{c}x#{r}: #{title}"
      end

      assert text =~ "need you"
    end
  end

  test "hint mode: a badge before each glyph, the glyph stays, the band keeps its badge" do
    st = state(:panel_swarm_2, 160, 45)
    entries = PanelOrder.entries(st)
    web = Enum.find(entries, &match?({:agent, _, "agent-80-5", true}, &1))
    lead = Enum.find(entries, &match?({:agent, _, "agent-80-1", _}, &1))
    run = Enum.find(entries, &match?({:run, _}, &1))
    assert web && lead && run

    text =
      :panel_swarm_2
      |> state(160, 45, hint: %{"s" => web, "d" => lead, "1" => run})
      |> panel_text()
      |> Enum.join("\n")

    assert text =~ " 1  ▌⋔ architecture review"
    assert text =~ " d  ◌ Lead"
    assert text =~ " s  ! Web ui desktop"
    # pass 75: the band's letter follows its warning bar, before the mark.
    assert text =~ " │  s  ⋔ Web ui desktop wants to run"
    assert text =~ "^F again"
    assert text =~ "Esc"
  end

  # pass72 F: the finisher's seam fix. `Hint.labels/1` names agents as
  # `{:agent, run, node}` (no needs-you flag); the panel keyed its badges on the
  # four-element entry, so real hint mode drew no agent badge at all.
  test "hint mode with Hint.labels/1 over PanelOrder draws every agent's badge" do
    st = state(:panel_swarm_2, 160, 45)
    labels = st |> PanelOrder.entries() |> SwarmCodeCLI.UI.Hint.labels()
    web = SwarmCodeCLI.UI.Hint.label_for(labels, {:agent, "demo-panel-run-80", "agent-80-5"})
    lead = SwarmCodeCLI.UI.Hint.label_for(labels, {:agent, "demo-panel-run-80", "agent-80-1"})
    assert web && lead

    text = st |> Map.put(:hint, %{labels: labels, typed: ""}) |> panel_text() |> Enum.join("\n")

    assert text =~ " #{lead}  ◌ Lead"
    assert text =~ " #{web}  ! Web ui desktop"
    assert text =~ " 1  ▌⋔ architecture review"

    narrow = state(:panel_swarm_2, 100, 28)
    nlabels = narrow |> PanelOrder.entries() |> SwarmCodeCLI.UI.Hint.labels()
    strip = narrow |> Map.put(:hint, %{labels: nlabels, typed: ""}) |> screen() |> Enum.at(1)
    nweb = SwarmCodeCLI.UI.Hint.label_for(nlabels, {:agent, "demo-panel-run-80", "agent-80-5"})
    assert strip =~ nweb <> "  Web"
  end

  test "regression (QA Q9): letters go to the band's rows in its order, none to hidden ones" do
    # Full keeps three band rows and folds the runs not in chat; the fourth
    # request (plug, in a folded run) is only in "+1 more".
    st = state(:panel_heavy, 160, 45)
    model = st.read_model
    base = model.interactions["demo-approval-70"]
    chat = %{model.interactions["demo-approval-80"] | created_at: 1_788_436_600_000}
    model = %{model | interactions: Map.put(model.interactions, "demo-approval-80", chat)}

    more =
      for {id, run, agent, at} <- [
            {"demo-approval-60", "demo-panel-run-60", "agent-60-1", 1_788_436_700_000},
            {"demo-approval-20", "demo-panel-run-20", "agent-20-3", 1_788_436_760_000}
          ],
          into: %{} do
        {id,
         %{
           base
           | id: id,
             run_id: run,
             node_id: "op-" <> id,
             created_at: at,
             approval: %{base.approval | agent_id: agent}
         }}
      end

    st = %{st | read_model: %{model | interactions: Map.merge(model.interactions, more)}}
    labels = st |> PanelOrder.entries() |> SwarmCodeCLI.UI.Hint.labels()

    assert labels["s"] == {:agent, "demo-panel-run-80", "agent-80-5"}
    assert labels["f"] == {:agent, "demo-panel-run-60", "agent-60-1"}
    assert labels["g"] == {:agent, "demo-panel-run-20", "agent-20-3"}
    # pass 75 V2: plug's run is no longer folded, so its agents row takes a letter.
    assert SwarmCodeCLI.UI.Hint.label_for(labels, {:agent, "demo-panel-run-70", "agent-70-4"})

    text = st |> Map.put(:hint, %{labels: labels, typed: ""}) |> panel_text() |> Enum.join("\n")
    assert text =~ "+1 more"

    assert text =~ ~r/\^F again: needs you  Esc/

    for {label, {:agent, _, _}} <- labels do
      assert text =~ " #{label} ", "badge #{label} is not drawn:\n" <> text
    end
  end

  test "regression (QA Q19): a tool approval says its tool, and the band's reason fits" do
    st = state(:panel_swarm_2, 160, 45)
    run = st.read_model.runs["demo-panel-run-80"]

    entry = %SwarmCodeCLI.UI.DataSource.DTO.NeedsYou{
      agent_id: "agent-80-5",
      node_id: "demo-op-80",
      agent_name: "web-ui-desktop-review",
      kind: :approval,
      text: "workflow control",
      reason: "",
      requested_at: 1,
      tool: "workflow_control"
    }

    model = st.read_model
    model = %{model | runs: Map.put(model.runs, run.id, %{run | needs_you: [entry]})}

    workspace =
      model.snapshots |> Map.get(:workspace) |> Map.put(:approval_mode, :auto)

    model = %{model | snapshots: Map.put(model.snapshots, :workspace, workspace)}
    text = %{st | read_model: model} |> panel_text() |> Enum.join("\n")

    # pass 75 V2: the agents row says `wants to run`; the band says the tool.
    assert text =~ ~r/! Web ui desktop +wants to run *$/m
    refute text =~ "wants to run a command"
    assert text =~ ~r/^ │   use workflow control · auto asks *$/m
    assert text =~ ~r/^ ! 1 needs you · oldest first +\^N answer *$/m
  end

  # pass 75 (M3, 18.3, M10): an ask's band words come from its headers and
  # option count; its age only from a wire time at or before now.
  test "the band's words for an ask: headers, options, your own words, the age" do
    st = state(:panel_swarm_2, 160, 45)
    run = st.read_model.runs["demo-panel-run-80"]

    band = fn fields ->
      entry =
        struct!(
          %SwarmCodeCLI.UI.DataSource.DTO.NeedsYou{
            agent_id: "agent-80-5",
            node_id: "demo-op-81",
            agent_name: "web-ui-desktop-review",
            kind: :question,
            text: "Which should the plan make better first?\nMore context",
            requested_at: st.now - 12_000
          },
          fields
        )

      model = %{
        st.read_model
        | runs: Map.put(st.read_model.runs, run.id, %{run | needs_you: [entry]})
      }

      %{st | read_model: model} |> panel_text() |> Enum.map(&String.trim_trailing/1)
    end

    rows = band.(questions: ["Focus"], options: 4)
    assert " │ ⋔ Web ui desktop asks                 0:12" in rows
    assert " │   1 question: Focus" in rows
    assert " │   4 options, or your own words" in rows
    refute Enum.any?(rows, &(&1 =~ "answer it in the chat"))

    rows = band.(questions: ["Focus", "Scope", "Risk"], options: 2)
    assert " │   3 questions: Focus, Scope, Risk" in rows
    refute Enum.any?(rows, &(&1 =~ "options, or your own words"))

    rows = band.(questions: [], options: 1)
    assert " │   Which should the plan make better first?" in rows
    assert " │   1 option, or your own words" in rows

    rows = band.(questions: [], options: 0)
    assert " │   your own words" in rows

    # An older daemon's microsecond stamp is far past now: no age.
    rows = band.(questions: ["Focus"], options: 4, requested_at: st.now * 1000)
    assert " │ ⋔ Web ui desktop asks" in rows
  end

  test "a dangerous command's band row says it asks even in full access" do
    st = state(:panel_swarm_2, 160, 45)
    [id] = Map.keys(st.read_model.interactions)
    item = st.read_model.interactions[id]
    item = %{item | approval: %{item.approval | classification: :dangerous}}
    st = put_in(st.read_model.interactions[id], item)
    rows = st |> panel_text() |> Enum.map(&String.trim_trailing/1)

    assert " │   dangerous: asks even in full access" in rows
    refute " │   run a command · read-only asks" in rows
  end

  test "PanelOrder: runs and agents in display order; a folded run keeps its needs-you agent" do
    entries = PanelOrder.entries(state(:panel_swarm_2, 160, 45))

    # The band's row is drawn under the run's header, before the tree (G8).
    assert [{:run, "demo-panel-run-80"}, {:agent, _, "agent-80-5", true} | rest] = entries
    assert {:agent, "demo-panel-run-80", "agent-80-1", false} in rest

    assert {:agent, "demo-panel-run-80", "agent-80-5", true} in entries

    heavy = PanelOrder.entries(state(:panel_heavy, 160, 45))
    assert {:agent, "demo-panel-run-70", "agent-70-4", true} in heavy
    assert Enum.count(heavy, &match?({:run, _}, &1)) == 5
  end

  test "under 120 columns the panel is one strip: needs you, R of T in, the turn limit, $ (S5)" do
    st = state(:panel_swarm_2, 100, 28)
    rects = Layout.for_state(st).rects
    refute Map.has_key?(rects, :inspector)
    assert rects.tabline.y == 1 and rects.tabline.height == 1

    strip = st |> screen() |> Enum.at(1) |> String.trim_trailing()
    # pass 75 (8.2, S5): the chat, what waits on you, the swarm's count, the
    # price on the right; no per-agent list, no fill.
    assert strip =~ ~r/^ ▌⋔ architecture review  ! 1 needs you \^N   ⋔ 1 of 4 in +\$0\.15$/

    assert [{:run, _} | agents] = PanelOrder.entries(st)
    assert length(agents) == 5

    # The most recent turn-limit stop, by its one name, whole while it fits.
    st = turn_limited(st)
    strip = st |> screen() |> Enum.at(1) |> String.trim_trailing()
    assert strip =~ "   ⋔ 1 of 4 in · ✗ Engine lifecycle turn limit"

    [{row, _, _} | _] = SwarmCodeCLI.UI.Projector.Strip.plan(st, 100)
    roles = Map.new(row.spans, &{SafeText.value(&1.text), &1.style})
    error = SwarmCodeCLI.UI.Theme.style(:error, st.capabilities).foreground
    assert roles["✗"].foreground == error
    assert roles[" turn limit"].foreground == error
    refute Enum.any?(row.spans, &(&1.style.background not in [nil, :reset]))
  end

  test "at 80 columns the strip drops the name, then shortens the title" do
    at = fn columns ->
      state(:panel_swarm_2, columns, 28)
      |> turn_limited()
      |> screen()
      |> Enum.at(1)
      |> String.trim_trailing()
    end

    # The name goes first; the title and the price stay whole.
    strip = at.(80)
    assert strip =~ "▌⋔ architecture review  ! 1 needs you ^N   ⋔ 1 of 4 in · ✗ turn limit"
    refute strip =~ "Engine"
    assert strip =~ ~r/\$0\.15$/

    # Then the title is cut to 12 cells.
    strip = at.(70)
    assert strip =~ "▌⋔ architectur…  ! 1 needs you ^N   ⋔ 1 of 4 in · ✗ turn limit"
    assert strip =~ ~r/\$0\.15$/
  end

  # Engine lifecycle ran out of turns.
  defp turn_limited(st) do
    agent = st.read_model.agents["agent-80-2"]

    agent =
      %{agent | state: :done, finished_at: st.now - 1_000}
      |> Map.merge(%{panel_state: :done, stop_reason: "turn_budget", turn: 30, max_turns: 30})

    put_in(st.read_model.agents["agent-80-2"], agent)
  end

  test "hidden: no dock, no strip, main takes the width" do
    for c <- [160, 100] do
      st = state(:panel_swarm_2, c, 30, panel: :hidden)
      rects = Layout.for_state(st).rects
      refute Map.has_key?(rects, :inspector)
      refute Map.has_key?(rects, :tabline)
      assert rects.main.width == c
      assert PanelOrder.entries(st) == []
    end
  end

  test "NO_COLOR and ASCII: every state keeps its ASCII glyph and its words" do
    st = state(:panel_heavy, 160, 45, mode: :monochrome, ascii?: true, tier: :measured)
    text = st |> panel_text() |> Enum.join("\n")

    # pass 75 V2: a row has no state word; its ASCII glyph and status say it.
    assert text =~ ~r/S ! Web ui desktop +wants to run/
    assert text =~ ~r/o Engine lifecycle +tracing where/
    assert text =~ ~r/\. Lead +waiting on 3 reviewers/
    # The heavy frame keeps no found details; frame 2's does, in ASCII too.
    two = state(:panel_swarm_2, 160, 45, mode: :monochrome, ascii?: true, tier: :measured)
    assert two |> panel_text() |> Enum.join("\n") =~ ~r/   v Llm tools +1:22 · 9k/
    assert text =~ "S ######### --------- --------- ---------"

    compact = state(:panel_heavy, 160, 45, mode: :monochrome, ascii?: true, panel: :compact)
    ctext = compact |> panel_text() |> Enum.join("\n")
    assert ctext =~ "! Web"
    assert ctext =~ "x Retry"
    # A done agent is in the full panel's found block, not a compact row.
    refute ctext =~ "v Llm"

    for row <- panel_text(st) do
      assert String.replace(row, ["·", "…"], "") =~ ~r/^[\x20-\x7e]*$/, inspect(row)
    end
  end
end
