defmodule SwarmCodeCLI.UI.Projector.ToolCallsTest do
  @moduledoc """
  Runs in frames, stage 6: how much of the tool calls shows at `/logs minimal`,
  `medium` and `verbose`, in the transcript, under a worker's line and in an
  opened swarm; the count row of medium and the keys that open and fold it.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers, only: [screen: 1]
  import SwarmCodeCLI.UI.MainViewHelpers
  import SwarmCodeCLI.UI.Pass73Helpers, only: [press!: 2, letter: 1, ctrl: 1]

  alias SwarmCodeCLI.UI.{Input, Keymap, Layout, Reducer, SafeText, ScrollMetrics}
  alias SwarmCodeCLI.UI.DataSource.{Delivery, Delta, DTO}
  alias SwarmCodeCLI.UI.Projector.{AgentFrames, FrameList}
  alias SwarmCodeCLI.UI.Projector.Workspace.Turns

  @levels [:minimal, :medium, :verbose]
  @enter Input.key(:enter)

  defp at(state, level), do: %{state | tool_calls: level}

  # What the lead of the chat turn "a" did, in order: words and calls.
  defp turn(items, opts \\ []) do
    {run, opts} = Keyword.pop(opts, :run, [])
    run = run("a", :chat, 1, [started_at: now() - 100_000] ++ run)
    open([run], opts) |> put_items(items) |> Map.put(:now, now())
  end

  defp asked, do: item("ask", "a", 100, role: :user, text: "check the basket")

  defp step(id, text), do: item(id, "a", 90, kind: :thinking, role: :tool, text: text)

  defp answer(text, fields \\ []), do: item("answer", "a", 99, [text: text] ++ fields)

  defp tool(id, name, title, fields \\ []) do
    {text, fields} = Keyword.pop(fields, :text, "")
    %{call(id, "a", nil, 80, title, [name: name] ++ fields) | text: text}
  end

  defp read(id, path), do: tool(id, "read_file", "read " <> path, files: [path])

  defp chat do
    [
      asked(),
      answer("I read the basket first.\n\nThe tests come next.\n\nThe total was rounded twice."),
      step("w1", "I read the basket first."),
      read("r1", "lib/basket.ex"),
      read("r2", "lib/basket.ex"),
      read("r3", "lib/price.ex"),
      tool("g1", "grep", "grep round"),
      tool("e1", "edit_file", "edit lib/basket.ex",
        added: 1,
        removed: 1,
        hunk: "@@ -1,1 +1,1 @@\n-round(total)\n+total"
      ),
      step("w2", "The tests come next."),
      tool("c1", "run_command", "run: mix format", text: "exit code 0\n"),
      tool("c2", "run_command", "run: mix test",
        text: "exit code 1\n3 tests, 1 failure",
        detail: "exit code 1"
      ),
      tool("s1", "web_search", "web search \"rounding\"")
    ]
  end

  # The rows of the transcript, item by item.
  defp drawn(state) do
    width = ScrollMetrics.viewport(state, :main).width

    for id <- Turns.view_order(state),
        row <- Turns.rows(state, Turns.context(state, item!(state, id).run_id), id, width),
        do: {id, row |> Turns.render_spans(width, state) |> text()}
  end

  defp item!(state, id), do: state.read_model.transcript[id]
  defp text(spans), do: spans |> Enum.map_join(&SafeText.value(&1.text)) |> String.trim_trailing()
  defp rows(state), do: state |> drawn() |> Enum.map(&elem(&1, 1))
  defp row_of(state, id), do: for({^id, text} <- drawn(state), do: text)

  defp main(state) do
    rect = Layout.for_state(state).rects.main

    state
    |> screen()
    |> Enum.slice(rect.y, rect.height)
    |> Enum.map(&(&1 |> String.slice(0, rect.width) |> String.trim_trailing()))
  end

  defp select(state, id), do: %{state | focus: "main", selection: %{"main" => id}}
  defp selected(state), do: state.selection["main"]
  defp update!(state, action), do: state |> Reducer.update(action) |> elem(0)

  defp change(state, id, fun),
    do: update_in(state.read_model.transcript[id], fun)

  describe "the three levels" do
    test "minimal: words, the written file and what went wrong" do
      rows = chat() |> turn() |> at(:minimal) |> rows()

      body = rows |> Enum.drop(4) |> Enum.map(&String.replace(&1, ~r/ {2,}/, "  "))

      assert body == [
               "  I read the basket first.",
               "  ✓ edit  lib/basket.ex  +1 −1  1.2s",
               "  The tests come next.",
               "  ✓ run  mix test  exit code 1  1.2s",
               "",
               "  The total was rounded twice."
             ]
    end

    test "medium: the same and one count under each message" do
      state = chat() |> turn() |> at(:medium)
      assert row_of(state, "r1") == ["      read 2 files · searched the code once"]
      assert row_of(state, "c1") == ["      ran 1 command · searched the web once"]
      for id <- ~w(r2 r3 g1 s1), do: assert(row_of(state, id) in [[], tail(state)], id)
      assert length(rows(state)) == length(rows(at(state, :minimal))) + 2
    end

    test "verbose is the default and has every call and the diff" do
      state = turn(chat())
      assert state.tool_calls == :verbose
      for id <- ~w(r1 r2 r3 g1 c1 c2), do: assert([_] = row_of(state, id))
      assert [_edit, "      @@ -1,1 +1,1 @@" | _] = row_of(state, "e1")
    end

    test "the painted rows are the heights, with a call opened and with one selected" do
      for level <- @levels,
          state <- [turn(chat()), turn(chat(), columns: 100)],
          opened <- [[], ["r1"], ["tools:r1", "r2", "e1"]] do
        state = %{at(state, level) | expansions: MapSet.new(opened)}
        height = ScrollMetrics.height_fun(state, :main)
        by_item = Enum.frequencies_by(drawn(state), &elem(&1, 0))
        # The first run on screen has no blank row above it.
        for id <- Turns.view_order(state),
            id != "ask",
            do: assert(height.(id) == Map.get(by_item, id, 0), "#{level} #{id}")

        painted = Enum.reject(main(state), &(&1 == ""))
        drawn = state |> rows() |> Enum.reject(&(&1 == ""))
        assert Enum.take(painted, length(drawn)) == drawn
      end
    end

    # The end of the turn is drawn with its last item, whatever that is.
    defp tail(state),
      do: state |> drawn() |> Enum.filter(&(elem(&1, 0) == "s1")) |> Enum.map(&elem(&1, 1))
  end

  describe "calls with a row at every level" do
    @alone [
      running: [status: :running, duration_ms: nil],
      queued: [status: :queued],
      waiting_approval: [status: :waiting_approval],
      waiting_question: [status: :waiting_question],
      failed: [status: :failed],
      denied: [status: :failed, detail: "denied by user"],
      stopped: [status: :stopped],
      interrupted: [status: :interrupted],
      exit_code: [exit_code: 2],
      exit_words: [text: "exit code 2\nno such task"],
      exit_unknown: [text: "exit code unknown (the command exited without reporting a status)"],
      background: [background: true],
      still_running: [background: true, background_state: "still running"],
      killed: [background: true, background_state: "ended (exit not recorded)"],
      changed: [added: 0, removed: 3]
    ]

    for {name, fields} <- @alone do
      test "#{name}" do
        state =
          turn([asked(), tool("x", "run_command", "run: make", unquote(Macro.escape(fields)))])

        for level <- [:minimal, :medium],
            do: assert(Enum.count(rows(at(state, level)), &(&1 =~ "make")) == 1, "#{level}")
      end
    end

    test "an answered question and every tool that writes" do
      for name <-
            ~w(ask_user write_file edit_file edit_files move_file delete_file integrate_agent) do
        state = turn([asked(), tool("x", name, "do the thing")])
        assert Enum.any?(rows(at(state, :minimal)), &(&1 =~ "the thing")), name
      end
    end

    test "a command that ended with 0, and a look at one that still runs, are finished calls" do
      for fields <- [
            [text: "exit code 0\nok"],
            [exit_code: 0],
            [background: true, background_state: "exit 0", exit_code: 0],
            [title: "poll background process 12", text: "exit code pending\n"]
          ] do
        call = tool("x", "run_command", "run: make", fields)

        state =
          turn([asked(), %{call | tool: struct!(call.tool, Keyword.take(fields, [:title]))}])

        refute Enum.any?(rows(at(state, :minimal)), &(&1 =~ ~r/make|poll/)), inspect(fields)
      end
    end

    test "errors, shell commands and the end of a failed run stay" do
      items = [
        asked(),
        item("err", "a", 70, kind: :error, text: "the provider closed the connection"),
        item("sh", "a", 60, kind: :shell, role: :user, text: "$ ls\nmix.exs\n[exit 0]"),
        read("r1", "lib/basket.ex")
      ]

      state = turn(items, run: [state: :failed, error: "rate limited"])
      text = state |> at(:minimal) |> rows() |> Enum.join("\n")
      assert text =~ "the provider closed the connection"
      assert text =~ "$ ls"
      assert text =~ "Failed · rate limited"
      refute text =~ "basket.ex"
    end
  end

  describe "the count row" do
    test "its words, in their order, each file, folder and page once" do
      calls = [
        tool("x1", "remember", "remember"),
        tool("x2", "git_status", "git status"),
        tool("x3", "git_log", "git log"),
        tool("x4", "spawn_agent", "spawn one"),
        tool("x5", "spawn_agent", "spawn two"),
        tool("x6", "list_dir", "list lib"),
        tool("x7", "list_dir", "list lib"),
        tool("x8", "web_fetch", "fetch https://example.com/a"),
        tool("x9", "web_fetch", "fetch https://example.com/b"),
        tool("y1", "mcp__finder__web_search", "search"),
        tool("y2", "web_search", "web search"),
        tool("y3", "find_files", "find *.ex"),
        tool("y4", "grep", "grep a"),
        tool("y5", "grep", "grep b"),
        tool("y6", "run_command", "run: ls"),
        tool("y7", "run_command", "run: pwd"),
        read("y8", "lib/a.ex"),
        tool("y9", "mcp__tracker__search_issues", "search issues")
      ]

      state = turn([asked() | calls], columns: 260) |> at(:medium)

      assert [
               "      read 1 file · ran 2 commands · searched the code 3 times · " <>
                 "searched the web 2 times · opened 2 pages · listed 1 folder · " <>
                 "started 2 agents · checked git · used 2 other tools"
             ] == Enum.filter(row_of(state, "x1"), &(&1 =~ "read"))
    end

    test "it stays where it is while calls arrive, run and end" do
      base = [asked(), step("w1", "First."), answer("First."), read("r1", "lib/a.ex")]
      running = tool("r2", "read_file", "read lib/b.ex", status: :running, duration_ms: nil)
      failed = tool("r3", "read_file", "read lib/c.ex", status: :failed)

      place = fn items ->
        rows = turn(items) |> at(:medium) |> rows()
        {Enum.find_index(rows, &(&1 =~ "read 1 file" or &1 =~ "read 2 files")), length(rows)}
      end

      {row, height} = place.(base)
      assert {row, height + 1} == place.(base ++ [running])
      ended = %{running | tool: %{running.tool | status: :done}}
      assert {row, height} == place.(base ++ [ended])
      assert {row, height + 1} == place.(base ++ [ended, failed])
    end

    test "too long for the screen it ends in …" do
      calls = [read("r1", "a"), tool("c", "run_command", "run: ls"), tool("g", "grep", "grep x")]
      calls = calls ++ [tool("f", "web_fetch", "fetch x"), tool("l", "list_dir", "list lib")]
      state = turn([asked() | calls], columns: 80, rows: 30) |> at(:medium)
      state = %{state | size: %{state.size | columns: 40}}
      ctx = Turns.context(state, "a")
      [row] = state |> Turns.rows(ctx, "r1", 40) |> Enum.filter(&(&1[:keep_right] == true))
      text = row |> Turns.render_spans(40, state) |> text()
      assert String.ends_with?(text, "…") and String.length(text) <= 39
    end
  end

  describe "an answer" do
    test "has a blank row above it only when something is drawn there" do
      items = [asked(), answer("All good."), read("r1", "lib/a.ex")]
      rows = fn level -> items |> turn() |> at(level) |> rows() |> Enum.drop(3) end

      assert [_header, "    All good."] = rows.(:minimal)
      assert [_header, "      read 1 file", "", "    All good."] = rows.(:medium)
      assert [_header, "    ✓ read" <> _, "", "    All good."] = rows.(:verbose)
    end
  end

  describe "opening a group" do
    test "Enter shows its calls, Enter on one of them opens that one's output" do
      ref = %DTO.DetailRef{id: "r1:text", total_bytes: 900}

      state =
        turn(chat()) |> at(:medium) |> change("r1", &%{&1 | detail_ref: ref}) |> select("r1")

      assert {:ok, {:expand, "tools:r1", true}} = Keymap.resolve(@enter, state, %{})
      opened = press!(state, @enter)

      for id <- ~w(r1 r2 r3 g1), do: assert([_] = row_of(opened, id))
      assert row_of(opened, "r1") |> hd() =~ "read  lib/basket.ex"
      # The other group is still a count.
      assert row_of(opened, "c1") == row_of(state, "c1")
      assert {:ok, {:open_detail, "a", "r1:text"}} = Keymap.resolve(@enter, opened, %{})
    end

    test "Space, l and o open it too, h folds it from any of its rows" do
      state = turn(chat()) |> at(:medium) |> select("r1")

      for key <- [" ", "l", "o"] do
        opened = press!(state, letter(key))
        assert MapSet.to_list(opened.expansions) == ["tools:r1"], key
        assert press!(opened, letter("h")) |> row_of("r1") == row_of(state, "r1")

        folded = opened |> select("r3") |> press!(letter("h"))
        assert MapSet.size(folded.expansions) == 0
        assert selected(folded) == "r1"
      end

      assert press!(state, letter("h")).expansions == MapSet.new()
    end

    test "h folds a call's own output before the group" do
      state = turn(chat()) |> at(:medium) |> change("r2", &%{&1 | text: "defmodule Basket"})
      state = %{select(state, "r2") | expansions: MapSet.new(["tools:r1", "r2"])}
      assert Enum.any?(row_of(state, "r2"), &(&1 =~ "defmodule"))
      state = press!(state, letter("h"))
      assert MapSet.to_list(state.expansions) == ["tools:r1"]
      assert press!(state, letter("h")).expansions == MapSet.new()
    end

    test "a group stays open when a call before it ends" do
      slow = tool("r0", "read_file", "read lib/slow.ex", status: :running, duration_ms: nil)
      state = turn([asked(), slow, read("r1", "lib/a.ex")]) |> at(:medium) |> select("r1")
      opened = press!(state, @enter)
      ended = change(opened, "r0", &put_in(&1.tool.status, :done))
      assert Enum.count(rows(ended), &(&1 =~ ~r/✓ read/)) == 2
      assert press!(ended, letter("h")) |> rows() |> Enum.any?(&(&1 =~ "read 2 files"))
    end

    test "the output of a written file opens on demand, without its diff" do
      state = turn(chat()) |> at(:minimal) |> change("e1", &%{&1 | text: "edited one line"})
      assert [_] = row_of(state, "e1")

      assert [_, "      edited one line"] =
               row_of(%{state | expansions: MapSet.new(["e1"])}, "e1")
    end
  end

  describe "select mode" do
    test "steps over calls without a row" do
      for level <- [:minimal, :medium] do
        state = turn(chat()) |> at(level) |> select("w1")
        stops = Enum.scan(1..4, state, fn _, state -> press!(state, letter("j")) end)
        expected = if level == :minimal, do: ~w(e1 w2 c2 s1), else: ~w(r1 e1 w2 c1)
        assert Enum.map(stops, &selected/1) == expected
      end
    end

    test "the selection leaves a call the level hides for the nearest row" do
      state = turn(chat()) |> select("r2")
      assert update!(state, {:tool_calls, :medium}) |> selected() == "r1"
      assert update!(state, {:tool_calls, :minimal}) |> selected() == "w1"
      assert update!(select(state, "c2"), {:tool_calls, :minimal}) |> selected() == "c2"
    end

    test "and a call that ends while it is selected" do
      running = tool("r2", "read_file", "read lib/b.ex", status: :running, duration_ms: nil)
      items = [asked(), step("w1", "First."), answer("First."), read("r1", "lib/a.ex"), running]
      items = items ++ [step("last", "")]
      before = turn(items) |> at(:medium) |> select("r2")
      ended = change(before, "r2", &put_in(&1.tool.status, :done))
      assert SwarmCodeCLI.UI.Reducer.Pages.keep_drawn(ended, before) |> selected() == "r1"
    end

    test "Ctrl-T never starts on a call without a row" do
      items = [asked(), step("w1", "First."), answer("First."), read("r1", "lib/a.ex")]
      state = turn(items) |> at(:minimal)
      assert row_of(state, "r1") == []
      state = press!(state, ctrl("t"))
      assert state.focus == "main"
      assert selected(state) == "w1"
    end

    test "a selected call that ends does not move the text being read" do
      words = Enum.map_join(1..80, "\n\n", &"line #{&1}")
      running = tool("r1", "read_file", "read lib/a.ex", status: :running, duration_ms: nil)
      items = [asked(), step("w1", words), answer(words), read("r0", "lib/b.ex"), running]

      for level <- @levels do
        state = turn(items, rows: 30) |> at(level) |> press!(ctrl("t"))
        assert selected(state) == "r1"
        reading = state |> press!(Input.key(:page_up)) |> press!(Input.key(:page_up))
        assert {"w1", _, _} = reading.scrolls.main.anchor

        ended = deliver(reading, %{running | tool: %{running.tool | status: :done}})
        kept = %{minimal: "w1", medium: "r0", verbose: "r1"}
        assert selected(ended) == kept[level]
        assert ended.scrolls.main.anchor == reading.scrolls.main.anchor, "#{level}"
        # Selected, the words have a rail beside them.
        top =
          &(&1
            |> main()
            |> Enum.take(10)
            |> Enum.map(fn row -> String.replace(row, ~r/^[▐ ]+/u, "") end))

        assert top.(ended) == top.(reading), "#{level}"
      end
    end

    test "the view follows when it stood on the call that lost its row" do
      state = turn(chat()) |> select("r2")
      scroll = %{state.scrolls.main | follow?: false, anchor: {"r2", 0, :top}}
      state = %{state | scrolls: %{state.scrolls | main: scroll}}
      assert update!(state, {:tool_calls, :medium}).scrolls.main.anchor == {"r1", 0, :top}
    end

    test "Enter and o open nothing on a call that is not drawn but carries the answer" do
      state = turn(chat()) |> change("s1", &with_output/1)

      for level <- [:minimal, :medium] do
        hidden = state |> at(level) |> press!(ctrl("t"))
        assert selected(hidden) == "s1"
        assert row_of(hidden, "s1") == ["", "    The total was rounded twice."]
        for key <- [@enter, letter("o")], do: assert(opens(hidden, key) == :ignore, "#{level}")
      end

      # With a row of its own it opens as before: at verbose, or in an opened group.
      group = %{at(state, :medium) | expansions: MapSet.new(["tools:c1"])}

      for shown <- [state, group], key <- [@enter, letter("o")] do
        shown = select(shown, "s1")
        assert Enum.any?(row_of(shown, "s1"), &(&1 =~ "search \"rounding\""))
        assert opens(shown, key) == {:ok, {:open_detail, "a", "s1:text"}}
      end
    end

    defp with_output(item),
      do: %{item | detail_ref: %DTO.DetailRef{id: item.id <> ":text", total_bytes: 900}}

    defp opens(state, key), do: Keymap.resolve(key, state, %{})

    # The same item again, as the service sends it.
    defp deliver(state, item) do
      watch = state.watches.workspace
      sequence = watch.sequence + 1

      delta = %Delta{
        kind: :node_upsert,
        entity_id: item.id,
        run_id: item.run_id,
        conversation_id: "c",
        body: %{item | revision: sequence},
        revision: sequence,
        sequence: sequence
      }

      update!(
        state,
        {:data,
         %Delivery{
           kind: :delta,
           watch_ref: watch.watch_ref,
           request_id: nil,
           scope: watch.scope,
           generation: watch.generation,
           revision: sequence,
           sequence: sequence,
           body: delta
         }}
      )
    end
  end

  describe "under a worker's line" do
    defp with_worker(items, fields \\ []) do
      lead = agent("lead", "a", 1, role: :assistant, depth: 0)
      state = turn(items, agents: [lead, agent("scout", "a", 2, fields)])
      %{state | expansions: MapSet.new(["k0"])}
    end

    test "an opened line has the calls of the level, counted between its words" do
      items = [
        asked(),
        call("k0", "a", "scout", 80, "read lib/a.ex", name: "read_file"),
        call("k1", "a", "scout", 70, "write lib/b.ex", name: "write_file"),
        call("k2", "a", "scout", 60, "read lib/c.ex", name: "read_file"),
        item("k3", "a", 50, agent_id: "scout", text: "Both files are fine.")
      ]

      lane = fn level ->
        items
        |> with_worker()
        |> at(level)
        |> row_of("k0")
        |> Enum.drop_while(&(not (&1 =~ ~r/scout/i)))
        |> tl()
      end

      assert ["      ✓ write" <> _, "      Both files are fine."] = lane.(:minimal)
      assert ["        read 2 files", "      ✓ write" <> _, "      Both" <> _] = lane.(:medium)
      assert length(lane.(:verbose)) == 4
    end

    test "a spawn has its agent's line at every level: no count has it and no group" do
      said = [asked(), answer("First."), step("w1", "First.")]
      spawn = tool("sp", "spawn_agent", "spawn scout")
      work = call("k0", "a", "scout", 80, "read lib/a.ex", name: "read_file")
      state = %{with_worker(said ++ [spawn, work]) | expansions: MapSet.new()}

      for level <- @levels do
        assert row_of(at(state, level), "sp") == [], "#{level}"
        refute Turns.count_row?(at(state, level), "sp")
      end

      # One that failed has no line: its own row says so.
      state = change(state, "sp", &%{&1 | tool: %{&1.tool | status: :failed}})
      for level <- @levels, do: assert([_row] = row_of(at(state, level), "sp"))

      # Among other calls it is not counted, and the group is theirs.
      items = said ++ [spawn, read("r1", "lib/b.ex"), work]
      state = %{with_worker(items) | expansions: MapSet.new()}
      folded = state |> at(:medium) |> select("r1")
      assert ["      read 1 file"] = row_of(folded, "r1")
      opened = press!(folded, @enter)
      assert selected(opened) == "r1"
      assert MapSet.to_list(opened.expansions) == ["tools:r1"]
      refolded = press!(opened, letter("h"))
      assert {selected(refolded), MapSet.size(refolded.expansions)} == {"r1", 0}
    end

    test "Enter on the worker's line is no count" do
      items = [asked(), call("k0", "a", "scout", 80, "read lib/a.ex", name: "read_file")]
      state = %{with_worker(items) | expansions: MapSet.new()}
      refute Turns.count_row?(at(state, :medium), "k0")
    end

    test "Enter and o on the worker's line open its call's output at every level" do
      items = [
        asked(),
        answer("All good."),
        call("k0", "a", "scout", 80, "read lib/a.ex", name: "read_file"),
        call("k1", "a", "scout", 70, "read lib/b.ex", name: "read_file")
      ]

      state =
        %{with_worker(items) | expansions: MapSet.new()}
        |> change("k0", &with_output/1)
        |> change("k1", &with_output/1)

      for level <- @levels, key <- [@enter, letter("o")] do
        line = state |> at(level) |> select("k0")
        assert Enum.any?(row_of(line, "k0"), &(&1 =~ ~r/scout/i))
        assert opens(line, key) == {:ok, {:open_detail, "a", "k0:text"}}, "#{level}"

        # A later call of the agent has a row of its own at verbose only.
        later = select(line, "k1")
        rows = row_of(later, "k1")

        if level == :verbose do
          assert ["      ✓ read  lib/b.ex" <> _, "", "    All good."] = rows
          assert opens(later, key) == {:ok, {:open_detail, "a", "k1:text"}}
        else
          assert rows == ["", "    All good."]
          assert opens(later, key) == :ignore, "#{level}"
        end
      end
    end

    test "at verbose Enter and o open a spawn's output, which has no row there either" do
      items = [
        asked(),
        answer("All good."),
        call("k0", "a", "scout", 80, "read lib/a.ex", name: "read_file"),
        tool("sp", "spawn_agent", "spawn scout")
      ]

      state = items |> with_worker() |> change("sp", &with_output/1) |> select("sp")

      for key <- [@enter, letter("o")] do
        assert row_of(state, "sp") == ["", "    All good."]
        assert opens(state, key) == {:ok, {:open_detail, "a", "sp:text"}}
        assert opens(at(state, :minimal), key) == :ignore
      end
    end
  end

  describe "an opened run" do
    defp list(state) do
      width = ScrollMetrics.viewport(state, :main).width
      blocks = AgentFrames.blocks(state, width)

      # A block says its height before it is drawn.
      for {_key, height, rows} <- blocks, do: assert(length(rows.()) == height)
      %{total: total} = FrameList.layout(blocks)
      rows = FrameList.window(blocks, 0, total, width - 1, state)
      assert length(rows) == total
      Enum.map(rows, &text(&1.spans))
    end

    test "its frames and its lead follow the level, and heights hold" do
      state = open_swarm(rows: 60)
      minimal = state |> at(:minimal) |> list() |> Enum.join("\n")
      medium = state |> at(:medium) |> list() |> Enum.join("\n")
      verbose = list(state) |> Enum.join("\n")

      refute minimal =~ "fetch" or minimal =~ "read  bench" or minimal =~ "queue benchmarks"
      assert minimal =~ "write docs/broadway.md" and not (minimal =~ "@@")
      assert medium =~ "opened 1 page" and medium =~ "read 1 file"
      assert medium =~ "searched the web once" and not (medium =~ "@@")
      assert verbose =~ "fetch the Oban guides" and verbose =~ "@@"
    end

    test "its lead's count leaves out the agents, which have a frame each" do
      spawned =
        for {name, status} <- [{"Oban", :done}, {"Broadway", :done}, {"Exq", :running}] do
          call("sp-#{name}", "s", "lead-s", 241, "agent #{name}",
            name: "spawn_agent",
            status: status
          )
        end

      state = open_swarm(rows: 60)
      kept = Enum.map(state.read_model.order.workspace, &item!(state, &1))
      state = put_items(state, Enum.sort_by(spawned ++ kept, & &1.at))

      for level <- @levels do
        text = state |> at(level) |> list() |> Enum.join("\n")
        refute text =~ "started" or text =~ "agent Exq"
        assert text =~ "searched the web once" == (level == :medium)
      end
    end

    test "at minimal a frame still says what its agent does now" do
      rows = open_swarm(rows: 60) |> at(:minimal) |> list()
      title = Enum.find_index(rows, &(&1 =~ "Exq report"))
      assert Enum.at(rows, title) =~ "searching the web"
      assert rows |> Enum.drop(title) |> Enum.any?(&(&1 =~ "search exq benchmark"))
    end

    test "a workflow's frames too" do
      for level <- @levels do
        text = open_workflow(rows: 60) |> at(level) |> list() |> Enum.join("\n")
        assert text =~ "mix hex.outdated"
        assert text =~ "ran 1 command" == (level == :medium)
        assert text =~ "mix compile" == (level == :verbose)
      end
    end

    test "each call's count ends with the agent's words" do
      extra = call("exq-5", "s", "exq", 39, "read bench/broadway.exs", name: "read_file")
      state = open_swarm(rows: 60) |> at(:medium)
      kept = Enum.map(state.read_model.order.workspace, &item!(state, &1))
      rows = state |> put_items(Enum.sort_by([extra | kept], & &1.at)) |> list()
      assert Enum.count(rows, &(&1 =~ "read 1 file")) == 2
    end
  end
end
