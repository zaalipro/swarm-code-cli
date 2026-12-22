defmodule SwarmCodeCLI.UI.Projector.RunFrameTest do
  @moduledoc """
  Runs in frames, stage 2: a run's frame, its bar and its tool-call columns
  (`Projector.RunFrame`) and the chips `Panel.Draw` keeps in a filled row.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers, only: [fixture: 3]

  alias SwarmCodeCLI.UI.{Paint, SafeText, Theme, Width}
  alias SwarmCodeCLI.UI.Projector.Panel.Draw
  alias SwarmCodeCLI.UI.Projector.RunFrame

  @widths [38, 46, 56, 72, 92, 122]
  @modes [:truecolor, :ansi256, :ansi16, :monochrome]
  @states [:ended, :live, :waiting, :none, :warn, :fail]
  @tiers [
    [glyph_tier: :rich, color_mode: :truecolor],
    [glyph_tier: :measured, color_mode: :truecolor],
    [ascii?: true, color_mode: :truecolor]
  ]

  defp state(caps \\ [glyph_tier: :rich, color_mode: :truecolor]),
    do: fixture(:chat, {122, 40}, caps)

  defp ascii, do: state(ascii?: true)
  defp row_text(block), do: Enum.map_join(block.spans, &SafeText.value(&1.text))
  defp texts(blocks), do: Enum.map(blocks, &row_text/1)
  defp seg_text(segments), do: Enum.map_join(segments, &elem(&1, 0))
  defp parts(states, role \\ :run_swarm), do: Enum.map(states, &%{state: &1, role: role})
  defp hex({:rgb, r, g, b}), do: r * 65_536 + g * 256 + b

  defp example(fields \\ %{}) do
    Map.merge(
      %{
        width: 46,
        kind_role: :run_swarm,
        chip: "⋔ Swarm",
        head: [{"compare three queue libraries", :text_primary}],
        right: [{"working", :text_muted}, {"  4m 06s", :text_faint}],
        body: [
          {[{"● 1 working", :text_primary}], []},
          {[{"Broadway report", :text_primary}], [{"3m 02s", :text_faint}]}
        ],
        selected?: false,
        hint?: false,
        badge: nil
      },
      fields
    )
  end

  # ---------------------------------------------------------------- frame

  test "every row is exactly as wide as asked" do
    heads = [
      [],
      [{"compare three queue libraries", :text_primary}],
      [{String.duplicate("比較する", 20), :text_primary}],
      [{String.duplicate("word ", 100), :text_primary}]
    ]

    for width <- @widths,
        policy <- [:narrow, :wide],
        caps <- @tiers,
        selected? <- [true, false],
        head <- heads,
        badge <- [nil, {" a ", :on_accent, [:bold]}] do
      frame =
        example(%{
          width: width,
          head: head,
          selected?: selected?,
          hint?: true,
          badge: badge,
          body: [{head, []}, {head, [{"  2m 41s", :text_faint}]}, {[], []}, {[], head}]
        })

      rows = texts(RunFrame.frame(frame, state([ambiguous_width: policy] ++ caps)))
      assert length(rows) == 6

      for row <- rows, do: assert(Width.cells(row, policy) == width, inspect(row))
    end
  end

  test "a frame that is not selected" do
    assert texts(RunFrame.frame(example(%{width: 72, hint?: true}), state())) == [
             "╭─ ⋔ Swarm  compare three queue libraries ─────────── working  4m 06s ─╮",
             "│ ● 1 working                                                          │",
             "│ Broadway report                                               3m 02s │",
             "╰──────────────────────────────────────────────────────────────────────╯"
           ]
  end

  test "a selected frame has a thick left edge and says Enter open" do
    frame = example(%{selected?: true, hint?: true, head: []})

    assert texts(RunFrame.frame(frame, state())) == [
             "╭─ ⋔ Swarm ──────────────── working  4m 06s ─╮",
             "▌ ● 1 working                                │",
             "▌ Broadway report                     3m 02s │",
             "╰─────────────────────────────── Enter open ─╯"
           ]

    assert List.last(texts(RunFrame.frame(%{frame | hint?: false}, state()))) ==
             "╰────────────────────────────────────────────╯"

    ascii = %{frame | chip: "Y Swarm", body: [{[{"* 1 working", :text_primary}], []}]}

    assert texts(RunFrame.frame(ascii, ascii())) == [
             "+- Y Swarm ---------------- working  4m 06s -+",
             "> * 1 working                                |",
             "+------------------------------- Enter open -+"
           ]
  end

  test "the title gives up its head, then the time, then the chip's text" do
    title = fn fields -> hd(texts(RunFrame.frame(example(fields), state()))) end

    assert title.(%{width: 56}) == "╭─ ⋔ Swarm  compare three queue li… ─ working  4m 06s ─╮"
    assert title.(%{width: 36}) == "╭─ ⋔ Swarm  co… ─ working  4m 06s ─╮"

    long = %{width: 38, chip: "⋔ Swarm 12 of many"}
    assert title.(long) == "╭─ ⋔ Swarm 12 of many ───── working ─╮"

    assert title.(%{width: 38, chip: "⋔ A name that is much too long"}) ==
             "╭─ ⋔ A name that is much… ─ working ─╮"
  end

  test "a body row that fills the frame is not elided; a longer one is" do
    body = fn left, right ->
      frame = example(%{body: [{[{left, :plain}], right}]})
      Enum.at(texts(RunFrame.frame(frame, state())), 1)
    end

    full = String.duplicate("x", 42)
    assert body.(full, []) == "│ #{full} │"
    assert body.(full <> "x", []) == "│ #{String.duplicate("x", 41)}… │"

    assert body.(full, [{"3m 02s", :plain}]) == "│ #{String.duplicate("x", 34)}… 3m 02s │"

    bar = RunFrame.bar(parts([:ended, :live, :none]), 42, state())
    row = Enum.at(texts(RunFrame.frame(example(%{body: [{bar, []}]}), state())), 1)
    assert row == "│ #{seg_text(bar)} │"
    refute row =~ "…"
  end

  test "colours: a dim edge and a quiet chip, or the kind's edge, a solid chip and the tint" do
    caps = state().capabilities
    tone = &Theme.tone(:run_swarm, &1, caps)

    [title, body | _] = RunFrame.frame(example(), state())
    assert hd(title.spans).style.foreground == tone.(:dim)
    assert hd(body.spans).style.foreground == tone.(:dim)
    chip = Enum.find(title.spans, &(SafeText.value(&1.text) == " ⋔ Swarm "))
    assert chip.style.foreground == tone.(:full)
    assert chip.style.background == tone.(:quiet)
    assert chip.style.modifiers == [:bold]
    assert Enum.all?(body.spans, &is_nil(&1.style.background))

    rows = RunFrame.frame(example(%{selected?: true, hint?: true}), state())
    [title, body | _] = rows
    assert hd(title.spans).style.foreground == tone.(:full)
    assert List.last(body.spans).style.foreground == tone.(:full)
    chip = Enum.find(title.spans, &(SafeText.value(&1.text) == " ⋔ Swarm "))
    assert chip.style.foreground == tone.(:ink)
    assert chip.style.background == tone.(:full)

    for row <- rows, span <- row.spans, span != chip do
      assert span.style.background == tone.(:tint)
      # faint is under the contrast floor on the tint
      refute span.style.foreground == Theme.style(:text_faint, caps).foreground
    end
  end

  test "a row that is drawn already stands between the edges as it is" do
    drawn = fn segments, st -> {:spans, Draw.row(segments, [], 20, st, margin: 0).spans} end

    for policy <- [:narrow, :wide], caps <- @tiers, selected? <- [true, false] do
      st = state([ambiguous_width: policy] ++ caps)
      spans = [drawn.([{"比較 read a page", :text_faint}], st), {:spans, []}]
      frame = example(%{body: spans, selected?: selected?})

      for row <- texts(RunFrame.frame(frame, st)),
          do: assert(Width.cells(row, policy) == 46, inspect(row))
    end

    st = state()
    chip = {" code ", {:chip, :run_goal, :quiet}}
    row = drawn.([{"read ", :text_faint}, chip, {" on", :text_primary}], st)
    frame = example(%{body: [row]})

    [_, body, _] = RunFrame.frame(frame, st)
    assert row_text(body) == "│ read  code  on" <> String.duplicate(" ", 29) <> "│"
    {:spans, spans} = row
    assert Enum.slice(body.spans, 1, length(spans)) == spans

    # Selected it takes the tint, but for what has a background of its own.
    [_, body, _] = RunFrame.frame(%{frame | selected?: true}, st)
    tint = Theme.tone(:run_swarm, :tint, st.capabilities)
    [read, code, on] = body.spans |> Enum.slice(1, 3) |> Enum.map(& &1.style)
    assert read.background == tint and on.background == tint
    assert read.foreground == Theme.style(:text_muted, st.capabilities).foreground
    assert code.background == Theme.tone(:run_goal, :quiet, st.capabilities)
  end

  test "without a tint the edge, the chip and the words still show the selection" do
    for mode <- [:ansi16, :monochrome] do
      st = state(color_mode: mode)
      [title, body | _] = RunFrame.frame(example(%{selected?: true, hint?: true}), st)
      assert Enum.all?(body.spans, &is_nil(&1.style.background))
      assert row_text(body) =~ ~r/^▐ /u
      chip = Enum.find(title.spans, &(SafeText.value(&1.text) =~ "Swarm"))

      if mode == :monochrome,
        do: assert(:reversed in chip.style.modifiers),
        else: assert(chip.style.background.value == {:ansi, :bright_cyan})
    end
  end

  test "times are whole seconds, at least 6 cells" do
    assert RunFrame.time_text(0) == "    0s"
    assert RunFrame.time_text(9_999) == "    9s"
    assert RunFrame.time_text(10_250) == "   10s"
    assert RunFrame.time_text(246_900) == "4m 06s"
    assert RunFrame.time_text(3_720_000) == "1h 02m"
    assert RunFrame.time_text(754_000) == "12m 34s"
  end

  # ------------------------------------------------------------------ bar

  test "the bar is exactly as wide as asked" do
    for n <- [0, 1, 4, 5, 30, 60], cells <- [1, 3, 20, 35, 69], caps <- @tiers do
      parts = @states |> Stream.cycle() |> Enum.take(n) |> parts()
      text = seg_text(RunFrame.bar(parts, cells, state(caps)))
      assert Width.cells(text, :narrow) == cells, "#{n} parts in #{cells}"
    end
  end

  test "pieces share the cells, the first ones get what is left over" do
    text = fn states, cells ->
      seg_text(RunFrame.bar(parts(states), cells, ascii()))
    end

    assert text.([:ended, :none, :none], 13) == "#### ---- ---"
    assert text.([:ended, :fail, :warn, :waiting], 7) == "# x ! ?"
    # no room for blanks
    assert text.([:ended, :fail, :warn, :waiting], 6) == "##xx!?"
  end

  test "more parts than cells: one bar that keeps every state visible" do
    parts = parts([:fail, :warn] ++ List.duplicate(:ended, 58))

    assert seg_text(RunFrame.bar(parts, 20, ascii())) ==
             "x!" <> String.duplicate("#", 18)

    parts =
      parts(List.duplicate(:none, 30) ++ List.duplicate(:live, 15) ++ List.duplicate(:ended, 15))

    assert seg_text(RunFrame.bar(parts, 20, ascii())) ==
             "#####" <> "-##--" <> "----------"
  end

  test "fewer cells than states: the failure is never the one cut" do
    text = &seg_text(RunFrame.bar(parts(&1), &2, ascii()))
    assert text.([:none, :live, :ended, :waiting, :warn, :fail], 3) == "x!?"
    assert text.([:fail, :warn, :ended], 2) == "x!"
    assert text.([:ended, :fail], 1) == "x"
  end

  test "the light stays inside its piece, reaches both ends and moves one cell a tick" do
    for n <- [1, 2, 3, 7, 20, 60], i <- [0, 3] do
      before = List.duplicate(:none, i)
      # i pieces of n cells before the live one
      cells = (i + 1) * n + i

      seen =
        for tick <- 0..200 do
          text = seg_text(RunFrame.bar(parts(before ++ [:live]), cells, ascii(), tick))
          piece = String.slice(text, -n, n)
          rest = String.slice(text, 0, cells - n)
          refute rest =~ "#"
          assert [_, light, _] = Regex.run(~r/^(-*)(#+)(-*)$/, piece) |> tl()
          assert String.length(light) == min(n, round(n * 0.34) |> max(2) |> min(9))
          {from, _} = :binary.match(piece, "#")
          from
        end

      room = n - min(n, round(n * 0.34) |> max(2) |> min(9))
      assert Enum.min(seen) == 0
      assert Enum.max(seen) == room

      for [a, b] <- Enum.chunk_every(seen, 2, 1, :discard),
          do: assert(abs(a - b) == min(room, 1))
    end
  end

  test "the light stands still while the motion is off" do
    parts = parts([:live, :live, :none])
    st = state()

    bars = for now <- [0, 250, 999, 60_000], do: RunFrame.bar(parts, 41, %{st | now: now})
    assert Enum.uniq(bars) == [RunFrame.bar(parts, 41, st, 0)]
  end

  test "few colours: every state has its own characters" do
    for mode <- [:monochrome, :ansi16], tier <- [:rich, :measured] do
      st = state(color_mode: mode, glyph_tier: tier)
      text = fn part -> seg_text(RunFrame.bar(parts([part]), 3, st)) end

      assert Enum.map([:ended, :warn, :fail, :waiting, :none], text) ==
               ["▰▰▰", "!!!", "xxx", "???", "▱▱▱"]

      assert text.(:live) == "▰▰▱"

      assert seg_text(
               RunFrame.bar(parts([:ended, :fail]), 5, %{
                 st
                 | capabilities: %{st.capabilities | ascii?: true}
               })
             ) == "## xx"
    end
  end

  test "the bar's colours" do
    role = :run_goal

    assert RunFrame.bar(parts([:ended, :warn, :fail, :none, :waiting, :live], role), 23, state()) ==
             [
               {bar(3), {:tone, role, :full}},
               {" ", :plain},
               {bar(3), :warning},
               {" ", :plain},
               {bar(3), :error},
               {" ", :plain},
               {bar(3), {:tone, role, :dark}},
               {" ", :plain},
               {bar(3), {:tone, role, :half}},
               {" ", :plain}
             ] ++ [{bar(1), {:tone, role, :half}}, {bar(2), {:tone, role, :full}}]
  end

  defp bar(n), do: String.duplicate("\u{1FB0B}", n)

  # -------------------------------------------------------------- columns

  test "columns: a fixed scale, a dim floor and a blank outside the run" do
    counts = [nil, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 40, nil]

    assert RunFrame.columns(counts, 10, :run_swarm, state()) == [
             {" ", :plain},
             {"▁", {:tone, :run_swarm, :dim}},
             {"▂▃▄▅▆▆▇▇██", {:tone, :run_swarm, :full}},
             {" ", :plain}
           ]

    # The same speed at 30 seconds a column has the same height.
    assert seg_text(RunFrame.columns([0, 1, 3, 6, 25], 30, :run_swarm, state())) == "▁▂▂▃█"
    assert seg_text(RunFrame.columns([0, 1, 9], 10, :run_swarm, ascii())) == "_.#"
    assert RunFrame.columns([], 10, :run_swarm, state()) == []
  end

  # -------------------------------------------------------- the research frame

  test "the research frame draws in every colour mode, in its own pink" do
    role = :run_research_frame

    colors = %{
      truecolor: {:rgb, 0xF2, 0x7B, 0xB8},
      ansi256: {:indexed, 211},
      ansi16: {:ansi, :bright_magenta},
      monochrome: nil
    }

    for mode <- @modes do
      st = state(color_mode: mode)

      body = [
        {RunFrame.bar(parts(@states, role), 42, st), []},
        {[{"reading", :text_primary}], RunFrame.columns([nil, 0, 3, 9], 10, role, st)}
      ]

      frame = example(%{kind_role: role, chip: "◈ Research", body: body, hint?: true})

      for selected? <- [true, false],
          row <- RunFrame.frame(%{frame | selected?: selected?}, st),
          span <- row.spans do
        inherited = %{foreground: nil, background: nil, modifiers: []}
        assert {:ok, _} = Paint.Style.resolve(span.style, inherited, mode)
      end

      [title | _] = RunFrame.frame(%{frame | selected?: true}, st)
      edge = hd(title.spans).style.foreground
      assert (edge && edge.value) == colors[mode]
    end

    [_, bar | _] =
      RunFrame.frame(
        example(%{kind_role: role, body: [{RunFrame.bar(parts([:live], role), 9, state()), []}]}),
        state()
      )

    assert for(span <- bar.spans, do: hex(span.style.foreground.value))
           |> Enum.filter(&(&1 in [0xF27BB8, 0x9D5379, 0x703E57])) ==
             [0x703E57, 0xF27BB8, 0x9D5379, 0x703E57]
  end

  # ----------------------------------------------------------------- Draw

  test "Draw: a chip keeps its own background in a filled row, other text takes the row's" do
    st = state()
    tint = {:tone, :run_swarm, :tint}
    caps = st.capabilities

    for role <- [:on_accent, :on_warn] do
      assert Draw.style(role, st, [], tint).background == Theme.style(role, caps).background
    end

    assert Draw.style({:chip, :run_goal, :quiet}, st, [], tint).background ==
             Theme.tone(:run_goal, :quiet, caps)

    assert Draw.style(:chip_ok, st, [], tint).background == Theme.tone(:run_swarm, :tint, caps)

    assert Draw.style(:text_muted, st, [], :card).background ==
             Theme.style(:card, caps).background

    assert Draw.style({:tone, :run_goal, :dim}, st).background == nil
  end
end
