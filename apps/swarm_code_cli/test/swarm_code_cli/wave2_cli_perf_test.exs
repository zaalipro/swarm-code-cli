defmodule SwarmCodeCLI.Wave2CliPerfTest do
  use ExUnit.Case, async: true

  alias SwarmCode.Protocol.{Frame, FrameDecoder, Message, Scope}

  alias SwarmCodeCLI.UI.{
    Capabilities,
    Init,
    MarkdownCache,
    SafeText,
    SceneSlot,
    SessionRuntime,
    Size,
    Width
  }

  alias SwarmCodeCLI.UI.DataSource.{DTO, Delivery, Fake, Request, Watch}
  alias SwarmCodeCLI.UI.DataSource.Daemon.Codec
  alias SwarmCodeCLI.UI.DataSource.Fake.{Script, Source}
  alias SwarmCodeCLI.UI.Paint.Text
  alias SwarmCodeCLI.UI.Projector.MarkdownRows

  @plain %{foreground: nil, background: nil, modifiers: []}
  @red %{foreground: {:ansi, :red}, background: nil, modifiers: [:bold]}

  defp run(text, style \\ @plain, action \\ nil),
    do: %{text: text, style: style, action_id: action}

  describe "#17 Paint.Text incremental wrap" do
    test "matches original prefix-remeasuring algorithm across all Unicode vectors and widths" do
      fixture = Path.expand("../fixtures/unicode_width/vectors.json", __DIR__)
      vectors = fixture |> File.read!() |> Jason.decode!() |> Map.fetch!("vectors")

      samples =
        Enum.map(vectors, & &1["text"]) ++
          [
            "ქართული ენა და ლიტერატურა 界a界 مرحبا",
            "👩‍💻🇬🇪🇺🇸🇬éx",
            "ⴱ⵿ⴲ א‍ל ᨕᨗ‍ᨐ ꓹꓼ لَا",
            "<\u0338=\u0338>\u0338❤︎A️1️⃣",
            "🇦🇧🇨🇩🇪🇫"
          ]

      for text <- samples, policy <- [:narrow, :wide], width <- [1, 2, 3, 4, 10, 40] do
        single = [run(text)]
        assert Text.lines(single, width, policy, 20) == ref_lines(single, width, policy, 20)

        split =
          text
          |> String.codepoints()
          |> Enum.with_index()
          |> Enum.map(fn {cp, i} ->
            run(cp, if(rem(i, 2) == 0, do: @red, else: @plain), "a#{rem(i, 3)}")
          end)

        assert Text.lines(split, width, policy, 20) == ref_lines(split, width, policy, 20)
      end
    end

    test "non-ASCII wrapping scales linearly instead of quadratically with line width" do
      short = [run(String.duplicate("ქ", 100))]
      long = [run(String.duplicate("ქ", 400))]
      assert {:ok, [s_line]} = Text.lines(short, 100, :narrow, 1)
      assert {:ok, [l_line]} = Text.lines(long, 400, :narrow, 1)
      assert s_line.cells == 100
      assert l_line.cells == 400

      short_work = reductions(fn -> Text.lines(short, 100, :narrow, 1) end)
      long_work = reductions(fn -> Text.lines(long, 400, :narrow, 1) end)
      # 4x longer line: O(W) is ~4x, O(W^2) would be ~16x
      assert long_work < short_work * 7
    end

    test "Width.append_grapheme matches Width.cells incrementally for all vector pairs" do
      fixture = Path.expand("../fixtures/unicode_width/vectors.json", __DIR__)
      vectors = fixture |> File.read!() |> Jason.decode!() |> Map.fetch!("vectors")
      texts = vectors |> Enum.map(& &1["text"]) |> Enum.take(40)

      for a <- texts, b <- Enum.take(texts, 15), mode <- [:narrow, :wide] do
        full = a <> b

        if not String.contains?(full, ["\n", "\r"]) do
          {_, final_cells} =
            Enum.reduce(String.graphemes(full), {Width.new_line_state(), 0}, fn g, {st, _} ->
              {occ, _w, next_st} = Width.append_grapheme(st, g, mode)
              {next_st, occ}
            end)

          assert final_cells == Width.cells(full, mode), inspect({full, mode})
        end
      end
    end
  end

  test "the symbols of frames and bars take the short way to the same answer" do
    require Width

    symbols =
      for cp <- [0x23A1..0x23AF, 0x2500..0x259F, 0x25B0..0x25B1, 0x2800..0x28FF, 0x1FB00..0x1FB3B],
          cp <- cp,
          do: <<cp::utf8>>

    for symbol <- symbols do
      <<cp::utf8>> = symbol
      assert Width.is_drawing(cp)
      assert Width.cells(symbol, :narrow) == 1

      # A letter beside them sends the whole text the long way.
      for text <- [symbol <> symbol, "a" <> symbol <> "a"], tail <- ["", "é"] do
        assert {:ok, safe} = SafeText.external(text <> tail, SafeText.Limits.content())
        assert SafeText.value(safe) == text <> tail
      end

      # What follows starts afresh, as after any other single cell.
      for next <- ["a", "\u0338", symbol, "\uFE0F", "\u200D"] do
        {_state, cells} =
          Enum.reduce([symbol, next], {Width.new_line_state(), 0}, fn part, {state, _} ->
            {cells, _width, state} = Width.append_grapheme(state, part, :narrow)
            {state, cells}
          end)

        assert cells == Width.cells(symbol <> next, :narrow), inspect(symbol <> next)
      end
    end
  end

  describe "#18 FrameDecoder bytes and Codec zero-reencode" do
    test "push_with_bytes returns exact wire frame lengths matching Frame.encode" do
      msg1 = %Message{
        version: 1,
        type: :request,
        request_id: "11111111-1111-4111-8111-111111111111",
        nonce: String.duplicate("A", 43),
        scope: %Scope{
          kind: :conversation,
          id: "22222222-2222-4222-8222-222222222222",
          generation: 1
        },
        sequence: nil,
        occurred_at: nil,
        body: %{
          "op" => "query",
          "slot" => "transcript",
          "cursor" => nil,
          "direction" => "after",
          "page_size" => 50,
          "byte_limit" => 65_536,
          "timeout_ms" => 4_000
        }
      }

      {:ok, frame1} = Frame.encode(msg1)
      bytes1 = IO.iodata_length(frame1)
      payload = IO.iodata_to_binary([frame1, frame1])

      assert {:ok, [{^msg1, ^bytes1}, {^msg1, ^bytes1}], _decoder} =
               FrameDecoder.push_with_bytes(FrameDecoder.new(), payload)
    end

    test "request_frame and watch_request_frame return exact pre-encoded iodata" do
      scope = %Scope{
        kind: :conversation,
        id: "22222222-2222-4222-8222-222222222222",
        generation: 2
      }

      wire_id = "11111111-1111-4111-8111-111111111112"
      nonce = String.duplicate("A", 43)

      watch = %Watch{
        watch_ref: "w-1",
        slot: :workspace,
        scope: scope,
        generation: 2,
        page_size: 20,
        byte_limit: 65_536
      }

      assert {:ok, w_msg, w_frame} = Codec.watch_request_frame(watch, wire_id, nonce, 5_000)
      assert {:ok, ^w_msg} = Codec.watch_request(watch, wire_id, nonce, 5_000)
      assert IO.iodata_to_binary(w_frame) == IO.iodata_to_binary(Frame.encode!(w_msg))

      req = %Request{
        request_id: "r-1",
        kind: {:query, :transcript, nil, :after, 20, 65_536},
        scope: scope,
        generation: 2,
        expected_response: :transcript_window,
        deadline: 10_000,
        origin: {:query, :transcript}
      }

      assert {:ok, r_msg, r_frame} = Codec.request_frame(req, wire_id, nonce, 1_000)
      assert {:ok, ^r_msg} = Codec.request(req, wire_id, nonce, 1_000)
      assert IO.iodata_to_binary(r_frame) == IO.iodata_to_binary(Frame.encode!(r_msg))
    end
  end

  describe "#21 MarkdownCache streaming slot and SessionRuntime delta coalescing" do
    test "streaming deltas replace their slot in place without evicting finished turns" do
      finished_key = {:crypto.hash(:sha256, "finished"), 80, :narrow, :unicode, false}
      finished_val = [%{segments: [{"done", :plain}]}]
      cache = MarkdownCache.merge(nil, %{finished_key => finished_val}, :conv_a)
      big_chunk = String.duplicate("x", 600_000)

      cache =
        Enum.reduce(1..10, cache, fn i, acc ->
          s_key = {:crypto.hash(:sha256, "stream-#{i}"), 80, :narrow, :unicode, false}
          MarkdownCache.merge(acc, %{}, :conv_a, %{{:answer, "a1"} => {s_key, big_chunk}})
        end)

      assert MarkdownCache.get(cache, finished_key) == finished_val
      assert map_size(cache.streaming) == 1
      last_key = {:crypto.hash(:sha256, "stream-10"), 80, :narrow, :unicode, false}
      assert MarkdownCache.get(cache, last_key) == big_chunk
    end

    test "collect_with_streaming clears both process dictionary keys on raise" do
      assert_raise RuntimeError, fn ->
        MarkdownRows.collect_with_streaming(fn -> raise "boom" end)
      end

      assert Process.get(MarkdownRows) == nil
      assert Process.get({MarkdownRows, :streaming}) == nil
    end

    test "SessionRuntime defers projection on :delta deliveries until the frame tick" do
      {:ok, script} =
        Script.decode(File.read!(Path.expand("../fixtures/fake/three_run_script.json", __DIR__)))

      source = start_supervised!({Source, script: script, source_epoch: "epoch"})

      client =
        start_supervised!(
          {Fake, source: source, source_epoch: "epoch", client_id: "w2-delta-client"}
        )

      size = %Size{columns: 120, rows: 40}
      caps = %Capabilities{size: size}

      init = %Init{
        size: size,
        capabilities: caps,
        source_epoch: "epoch",
        destination: {:conversation, Script.id(:a)},
        now: Script.clock_ms()
      }

      runtime =
        start_supervised!({SessionRuntime, init: init, data_source: client, frame_ms: 60_000})

      {:ok, tid} = SessionRuntime.register_terminal(runtime, self(), 0, caps)
      wait_running(runtime)
      # A first snapshot that came after the delta would draw at once.
      wait_ready(runtime)

      %{draw: {:timer, id}} = SessionRuntime.status(runtime)
      send(runtime, {:frame, id})
      assert_receive {:draw, token, rev1}
      send(runtime, {:draw_result, token, rev1, :ok})

      ui = SessionRuntime.snapshot(runtime)
      {_slot, watch} = Enum.find(ui.watches, fn {s, _} -> s == :shell end)

      real_delta = %Delivery{
        kind: :delta,
        watch_ref: watch.watch_ref,
        request_id: nil,
        scope: watch.scope,
        generation: watch.generation,
        revision: watch.revision + 1,
        sequence: watch.sequence + 1,
        body: %SwarmCodeCLI.UI.DataSource.Delta{
          kind: :counts_update,
          sequence: watch.sequence + 1,
          revision: watch.revision + 1,
          body: %DTO.Counts{running: 1, waiting: 0, paused: 0, failed: 0, done: 0, unseen: 0}
        }
      }

      send(runtime, {:swarm_code_ui_data, "epoch", real_delta})
      sys_state = :sys.get_state(runtime)
      assert sys_state.lazy? == false
      assert sys_state.delta_coalesce? == false
      assert sys_state.dirty? == true
      assert {:error, :stale_revision} = SceneSlot.fetch(tid, rev1 + 1)

      %{draw: {:timer, frame_id}} = SessionRuntime.status(runtime)
      send(runtime, {:frame, frame_id})
      assert_receive {:draw, _tok2, rev2}
      assert rev2 > rev1
      assert {:ok, _scene} = SceneSlot.fetch(tid, rev2)
      assert :sys.get_state(runtime).dirty? == false
    end
  end

  defp wait_running(runtime, attempts \\ 200)
  defp wait_running(_, 0), do: flunk("runtime did not bind")

  defp wait_running(runtime, n) do
    if SessionRuntime.status(runtime).phase == :running,
      do: :ok,
      else: receive(after: (10 -> wait_running(runtime, n - 1)))
  end

  defp wait_ready(runtime, attempts \\ 500)
  defp wait_ready(_, 0), do: flunk("the first snapshots did not come")

  defp wait_ready(runtime, n) do
    %{shell: shell, workspace: workspace} = SessionRuntime.snapshot(runtime).watches

    if shell.status == :ready and workspace.status == :ready do
      :ok
    else
      receive do
      after
        10 -> wait_ready(runtime, n - 1)
      end
    end
  end

  defp reductions(fun) do
    fun.()
    {:reductions, before} = Process.info(self(), :reductions)
    fun.()
    {:reductions, ending} = Process.info(self(), :reductions)
    ending - before
  end

  # Exact reference copy of the pre-Wave-2 Paint.Text algorithm for golden equivalence.
  defp ref_lines(runs, width, policy, max_rows),
    do: ref_wrap(runs, width, policy, max_rows, [], "", 0, [], false)

  defp ref_wrap(_runs, _width, _policy, 0, _units, _text, _cells, acc, _line_open),
    do: {:ok, Enum.reverse(acc)}

  defp ref_wrap(runs, width, policy, rows, units, text, cells, acc, line_open) do
    case ref_next(runs) do
      :eof ->
        result = if line_open, do: [%{units: Enum.reverse(units), cells: cells} | acc], else: acc
        {:ok, Enum.reverse(result)}

      {:ok, grapheme, owner, rest} ->
        if grapheme in ["\n", "\r\n"] do
          ref_wrap(
            rest,
            width,
            policy,
            rows - 1,
            [],
            "",
            0,
            [%{units: Enum.reverse(units), cells: cells} | acc],
            true
          )
        else
          {grapheme, rest} =
            if Width.cells(text <> grapheme, policy) > width do
              case ref_next(rest) do
                {:ok, following, _o, tail} ->
                  combined = grapheme <> following

                  if Width.cells(combined, policy) > 0 and
                       Width.cells(combined, policy) <
                         Width.cells(grapheme, policy) + Width.cells(following, policy),
                     do: {combined, tail},
                     else: {grapheme, rest}

                _ ->
                  {grapheme, rest}
              end
            else
              {grapheme, rest}
            end

          ref_place(grapheme, owner, rest, width, policy, rows, units, text, cells, acc)
        end
    end
  end

  defp ref_place(grapheme, owner, rest, width, policy, rows, units, text, cells, acc) do
    candidate = text <> grapheme
    occupied = Width.cells(candidate, policy)

    cond do
      occupied <= width ->
        unit = %{
          text: grapheme,
          width: Width.cells(grapheme, policy),
          style: owner.style,
          action_id: owner.action_id
        }

        updated =
          if unit.width > 0 and cells + unit.width == occupied,
            do: [unit | units],
            else: ref_merge(units, unit, cells, occupied, policy)

        ref_wrap(rest, width, policy, rows, updated, candidate, occupied, acc, true)

      units == [] ->
        ref_wrap(rest, width, policy, rows - 1, [], "", 0, [%{units: [], cells: 0} | acc], false)

      rows == 1 ->
        {:ok, Enum.reverse([%{units: Enum.reverse(units), cells: cells} | acc])}

      true ->
        ref_place(grapheme, owner, rest, width, policy, rows - 1, [], "", 0, [
          %{units: Enum.reverse(units), cells: cells} | acc
        ])
    end
  end

  defp ref_merge([previous | rest], unit, cells, occupied, policy) do
    text = previous.text <> unit.text
    width = Width.cells(text, policy)
    merged = %{previous | text: text, width: width}

    if width > 0 and cells - previous.width + width == occupied,
      do: [merged | rest],
      else: ref_merge(rest, merged, cells - previous.width, occupied, policy)
  end

  defp ref_next([]), do: :eof
  defp ref_next([%{text: ""} | rest]), do: ref_next(rest)

  defp ref_next([%{text: text} = owner | rest]) do
    {grapheme, tail} = String.next_grapheme(text)

    if tail == "",
      do: ref_extend(grapheme, owner, rest),
      else: {:ok, grapheme, owner, [%{owner | text: tail} | rest]}
  end

  defp ref_extend(grapheme, owner, [%{text: ""} | rest]), do: ref_extend(grapheme, owner, rest)
  defp ref_extend(grapheme, owner, []), do: {:ok, grapheme, owner, []}

  defp ref_extend(grapheme, owner, [%{text: text} = next_owner | rest] = runs) do
    {following, tail} = String.next_grapheme(text)
    {combined, remaining} = String.next_grapheme(grapheme <> following)

    cond do
      combined == grapheme ->
        {:ok, grapheme, owner, runs}

      remaining != "" ->
        {:ok, combined, owner,
         [%{next_owner | text: remaining}, %{next_owner | text: tail} | rest]}

      tail != "" ->
        {:ok, combined, owner, [%{next_owner | text: tail} | rest]}

      true ->
        ref_extend(combined, owner, rest)
    end
  end
end
