defmodule SwarmCodeCLI.UI.WholeCallTest do
  @moduledoc """
  An approval card shows the whole call, or it says how much of it is not there and
  Enter opens the whole: read page by page, back with Esc, answered as before.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers, only: [screen_text: 1]

  alias SwarmCodeCLI.Companion
  alias SwarmCodeCLI.Test.Pass73Scenes
  alias SwarmCodeCLI.UI.{Composer, Init, Input, Keymap, Reducer}
  alias SwarmCodeCLI.UI.DataSource.{AdmissionError, Delivery, DTO}
  alias SwarmCodeCLI.UI.Projector.{ApprovalCard, Status}
  alias SwarmCodeCLI.UI.Projector.Panel.{Draw, Model}

  @id "demo-approval-80"
  @ref "demo-op-80:arguments"
  @mark "⋯ 298,112 bytes not shown ⋯"

  defp state(approval, opts \\ []) do
    {columns, rows} = Keyword.get(opts, :size, {120, 44})
    state = Pass73Scenes.screenshot_11(columns, rows, Keyword.take(opts, [:draft, :ascii?]))
    item = state.read_model.interactions[@id]

    approval =
      struct!(
        %DTO.Approval{
          permission: :write,
          classification: :normal,
          allowed_decisions: [:approve, :deny, :deny_stop]
        },
        approval
      )

    state = put_in(state.read_model.interactions[@id], %{item | approval: approval})
    if opts[:open?] == false, do: state, else: open(state)
  end

  defp open(state) do
    {fresh, _} =
      Reducer.init(%Init{
        size: state.size,
        capabilities: state.capabilities,
        source_epoch: "epoch",
        destination: state.destination
      })

    %{state | watches: fresh.watches, layers: [{:approval, @id}], focus: "cancel"}
  end

  defp item(state), do: state.read_model.interactions[@id]

  defp call(tool, args, opts \\ []) do
    fields = Keyword.get(opts, :fields, [])

    state(
      [tool: tool, arguments_preview: Jason.encode!(args)] ++ fields,
      Keyword.delete(opts, :fields)
    )
  end

  defp long_write(opts \\ []) do
    body = Enum.map_join(1..20, "\n", &"head #{&1}")
    tail = Enum.map_join(1..12, "\n", &"tail #{&1}") <> "\nthe very last line"
    text = "docs/long.md\ncontent · 7,501 lines · 300,000 bytes\n#{body}\n#{@mark}\n#{tail}"
    ref = %DTO.DetailRef{id: @ref, total_bytes: 300_012}
    state([tool: "write_file", arguments_preview: text, arguments_detail_ref: ref], opts)
  end

  defp press(state, input) do
    {:ok, action} = Keymap.resolve(input, state, %{})
    Reducer.update(state, action)
  end

  defp answer(state, effects, fields) do
    {:query, request} =
      Enum.find(effects, &match?({:query, %{kind: {:query_detail, _, _, _}}}, &1))

    delivery = %Delivery{
      kind: :response,
      request_id: request.request_id,
      watch_ref: nil,
      scope: request.scope,
      generation: request.generation,
      revision: nil,
      sequence: nil,
      body: struct!(%DTO.DetailWindow{request_id: request.request_id}, fields)
    }

    {state, _} = Reducer.update(state, {:data, delivery})
    {state, request}
  end

  test "every argument of a call that fits is on its card" do
    text =
      call(
        "run_command",
        %{"command" => "mix test", "timeout_ms" => 900_000, "background" => false},
        fields: [command: "mix test", cwd: "."]
      )
      |> screen_text()

    assert text =~ "$ mix test"
    assert text =~ "timeout_ms: 900000"
    assert text =~ "background: false"
    refute text =~ "whole call"

    edits = [
      %{"old_string" => "a", "new_string" => "b", "replace_all" => true},
      %{"old_string" => "c", "new_string" => "d"}
    ]

    text =
      call("edit_file", %{"path" => "a.ex", "edits" => edits, "note" => "n"}) |> screen_text()

    for part <- ["a.ex", "- a", "+ b", "replace_all: true", "- c", "+ d"],
        do: assert(text =~ part)

    # A server gets the text or the value: they do not look the same.
    text =
      call("mcp__x__y", %{"path" => "p", "force" => "true", "dry" => false, "a: b" => 1})
      |> screen_text()

    for part <- ["force: \"true\"", "dry: false", "\"a: b\": 1"], do: assert(text =~ part)
  end

  test "a server's call names each argument, also one that is empty" do
    for {args, parts} <- [
          {%{"path" => "notes.md", "content" => ""}, ["path: notes.md", ~s(content: "")]},
          {%{"command" => "ls", "cmd" => "rm", "workdir" => ".", "host" => "prod"},
           ["command: ls", "cmd: rm", "workdir: .", "host: prod"]},
          {%{"filename" => "data.db", "content" => "abc", "new" => "def", "file" => "x"},
           ["filename: data.db", "content: abc", "new: def", "file: x"]}
        ],
        mode <- [:read_only, :auto] do
      fields = [approval_mode: mode, cwd: "."]
      text = call("mcp__fs__act", args, fields: fields) |> screen_text()
      for part <- parts, do: assert(text =~ part)
      refute text =~ "in the project "
    end
  end

  test "a write that empties a file says so" do
    for mode <- [:read_only, :auto] do
      fields = [approval_mode: mode]
      args = %{"path" => "notes.md", "content" => ""}
      text = call("write_file", args, fields: fields) |> screen_text()
      assert text =~ "notes.md"
      assert text =~ ~s(content: "")

      args = %{"path" => "notes.md", "old_string" => "", "new_string" => ""}
      text = call("edit_file", args, fields: fields) |> screen_text()
      assert text =~ ~s(old_string: "")
      assert text =~ ~s(new_string: "")
    end
  end

  test "a call is named by its files" do
    files = for path <- ["lib/a.ex", "config/prod.exs"], do: %{"path" => path, "edits" => []}
    state = call("edit_files", %{"files" => files})
    assert Model.request(item(state)) == "edit 2 files: lib/a.ex, config/prod.exs"
    assert screen_text(overlay(state)) =~ "asked to edit 2 files: lib/a.ex"
    state = call("edit_files", %{"files" => Enum.take(files, 1)})
    assert Model.request(item(state)) == "edit lib/a.ex"

    # A text that starts like JSON has the tool's name before it.
    text = "write_file\n{{slug}}/README.md\ncontent · 9 lines · 7,000 bytes\na"
    state = state(tool: "write_file", arguments_preview: text)
    assert Model.request(item(state)) == "edit {{slug}}/README.md"
    assert ApprovalCard.facts(item(state)).path == "{{slug}}/README.md"
    refute screen_text(state) =~ "write_file"
  end

  # The service writes them out; what it did not is written out here.
  test "characters that hide or reorder text are drawn as their names" do
    args = %{"command" => "ls a\u202Eb\u{E0041}c\rd"}

    for state <- [
          call("run_command", args),
          state(tool: "run_command", arguments_preview: args["command"])
        ] do
      text = screen_text(state)
      assert text =~ "U+202E"
      assert text =~ "U+E0041"
      assert text =~ "CR"
      refute text =~ ~r/[\x{202E}\x{E0041}\r]/u
    end
  end

  test "a reason too long for its rows can be read to its end" do
    why = Enum.map_join(1..60, " ", &"because#{&1}") <> " and THE-REASON-ENDS"
    args = %{"command" => "ls", "justification" => why}
    state = call("run_command", args, fields: [command: "ls", reason: String.slice(why, 0, 300)])
    assert screen_text(state) =~ "Enter shows all"
    {state, []} = press(state, Input.key(:enter))
    assert screen_text(state) =~ "THE-REASON-ENDS"
  end

  test "a long call shows how it begins and ends, its size, and what Enter does" do
    for size <- [{120, 44}, {80, 24}] do
      state = long_write(size: size)
      text = screen_text(state)
      assert text =~ "docs/long.md"
      assert text =~ "the very last line"
      assert text =~ ~r/⋯ .* ⋯/
      assert text =~ "Enter opens the whole call · 293.0 KB"
      assert Composer.enter_action(state) == :open_call
      assert Status.enter_words(:open_call) == "open the whole call"
      refute Keymap.show_all?(state, @id)
    end

    # Enter sends a message that is being typed, so the card does not claim it.
    state = long_write(draft: "wait for me")
    assert screen_text(state) =~ "the whole call is 293.0 KB"
    refute screen_text(state) =~ "Enter opens"
    refute Composer.enter_action(state) == :open_call
    refute long_write(ascii?: true) |> screen_text() =~ "⋯"
  end

  test "a long command is shell text, and its own words cannot pass for the arguments" do
    text = ~s(echo '{"command":"ls"}'\n#{@mark}\necho THE-DANGEROUS-END > danger.txt)
    ref = %DTO.DetailRef{id: @ref, total_bytes: 10_100}
    state = state(tool: "run_command", arguments_preview: text, arguments_detail_ref: ref)
    shown = screen_text(state)
    assert shown =~ "$ echo '{"
    assert shown =~ "THE-DANGEROUS-END"
    assert Model.request(item(state)) =~ "THE-DANGEROUS-END"
    assert ApprovalCard.facts(item(state)).arguments == %{}

    # Nor does a long reason take the rows its end is in.
    why = Enum.map_join(1..40, "\n", &"reason #{&1}")
    lines = Enum.map_join(1..40, "\n", &"echo #{&1}")
    text = "#{lines}\n#{text}\n— #{why}"
    state = state(tool: "run_command", arguments_preview: text, arguments_detail_ref: ref)
    shown = screen_text(state)
    for part <- ["$ echo 1", "THE-DANGEROUS-END", "— reason 1"], do: assert(shown =~ part)
  end

  # Such a text has the tool's name on a line before it.
  test "a command that starts like JSON after a blank does not begin with the tool's name" do
    for blank <- ["", "\n", "  "] do
      text = "run_command\n#{blank}{ echo a; }\n#{@mark}\necho THE-DANGEROUS-END"
      ref = %DTO.DetailRef{id: @ref, total_bytes: 10_100}
      state = state(tool: "run_command", arguments_preview: text, arguments_detail_ref: ref)
      refute screen_text(state) =~ "$ run_command"
      assert screen_text(state) =~ "{ echo a; }"
    end
  end

  test "Tab goes to the buttons that are drawn, and Enter there does what they say" do
    ref = %DTO.DetailRef{id: @ref, total_bytes: 300_000}
    page = String.duplicate("a line\n", 2_000)
    {opened, effects} = press(long_write(), Input.key(:enter))
    fields = [detail_ref: ref, offset: 0, text: page, next_offset: 14_000]
    {first, _} = answer(opened, effects, fields)
    refute screen_text(first) =~ "Previous page"

    {next, []} = press(first, Input.key(:tab))
    assert next.focus == "next"
    {_scene, table} = SwarmCodeCLI.UI.Projector.project(next)
    assert {:ok, {:detail_page, :next} = action} = Keymap.resolve(Input.key(:enter), next, table)
    {_, effects} = Reducer.update(next, action)
    assert Enum.any?(effects, &match?({:query, %{kind: {:query_detail, @ref, 14_000, _}}}, &1))
  end

  test "Enter opens the whole call, pages read on, Esc comes back to a card that y answers" do
    state = long_write()
    {opened, effects} = press(state, Input.key(:enter))
    assert [{:detail, _run, @ref}, {:approval, @id}] = opened.layers

    # The text to read has another length than the call it was made of.
    total = 300_020
    page = String.duplicate("a", 16_383) <> "\n"
    ref = %DTO.DetailRef{id: @ref, total_bytes: total}

    {opened, _} =
      answer(opened, effects, detail_ref: ref, offset: 0, text: page, next_offset: 16_384)

    assert opened.detail.window.text == page
    assert screen_text(opened) =~ "The whole call"

    answered = put_in(opened.read_model.interactions, %{})
    assert screen_text(answered) =~ "This call was answered"

    {next, effects} = Reducer.update(opened, {:detail_page, :next})

    {next, request} =
      answer(next, effects,
        detail_ref: ref,
        offset: 16_384,
        text: String.duplicate("b", 16_384),
        next_offset: 32_768
      )

    assert {:query_detail, @ref, 16_384, _} = request.kind
    assert next.detail.window.offset == 16_384

    {back, _} = press(next, Input.key(:escape))
    assert [{:approval, @id}] = back.layers
    assert screen_text(back) =~ "Enter opens the whole call"

    assert {:ok, {:invoke, {:resolve_approval, _, _, @id, _, :approve}, _}} =
             Keymap.resolve(Input.text_fragment(:press, "y", []), back, %{})
  end

  test "the keys read a whole call from its first line to its last, and back" do
    parts = for n <- 1..3, do: Enum.map_join(1..60, "", &"part #{n} line #{&1}\n")
    [size | _] = sizes = Enum.map(parts, &byte_size/1)
    ref = %DTO.DetailRef{id: @ref, total_bytes: Enum.sum(sizes)}

    load = fn state, effects ->
      {:query, %{kind: {_, _, offset, _}}} =
        Enum.find(effects, &match?({:query, %{kind: {:query_detail, _, _, _}}}, &1))

      n = div(offset, size)
      next = if n < 2, do: (n + 1) * size

      {state, _} =
        answer(state, effects,
          detail_ref: ref,
          offset: offset,
          text: Enum.at(parts, n),
          next_offset: next
        )

      state
    end

    {opened, effects} = press(long_write(), Input.key(:enter))
    first = load.(opened, effects)
    text = screen_text(first)
    assert text =~ "part 1 line 1 "
    assert text =~ "PgUp/PgDn scroll"
    refute text =~ "Enter chooses"

    {down, []} = press(first, Input.key(:down))
    refute screen_text(down) =~ "part 1 line 1 "
    assert screen_text(down) =~ "part 1 line 2 "
    {up, []} = press(down, Input.key(:up))
    assert screen_text(up) == text

    # Every line is on the screen once on the way down.
    walk = fn walk, state, seen ->
      seen = seen <> screen_text(state)

      case press(state, Input.key(:page_down)) do
        {^state, []} -> {state, seen}
        {state, []} -> walk.(walk, state, seen)
        {state, effects} -> walk.(walk, load.(state, effects), seen)
      end
    end

    {last, seen} = walk.(walk, first, "")
    for n <- 1..3, line <- 1..60, do: assert(seen =~ "part #{n} line #{line} ")
    assert last.detail.window.offset == 2 * size
    assert screen_text(last) =~ "part 3 line 60"

    {top, []} = press(last, Input.key(:home))
    {back, effects} = press(top, Input.key(:page_up))
    assert load.(back, effects) |> screen_text() =~ "part 2 line 60"
  end

  test "a window that does not open says why" do
    ref = %DTO.DetailRef{id: @ref, total_bytes: 5_242_880}

    for {code, words} <- [
          stale_revision: "no longer waits",
          capacity_exceeded: "5.0 MB, too large to open here",
          source_unavailable: "could not be loaded"
        ] do
      state = long_write()
      state = put_in(state.read_model.interactions[@id].approval.arguments_detail_ref, ref)
      {opened, effects} = press(state, Input.key(:enter))
      {failed, _} = answer(opened, effects, state: :error, error: AdmissionError.new(code))
      assert screen_text(failed) =~ words
    end
  end

  test "a next part that does not come says why where it was asked for" do
    text = Enum.map_join(1..200, "", &"line #{&1} of the part\n")
    ref = %DTO.DetailRef{id: @ref, total_bytes: byte_size(text) + byte_size("the rest\n")}
    {opened, effects} = press(long_write(), Input.key(:enter))
    fields = [detail_ref: ref, text: text, next_offset: byte_size(text)]
    {first, _} = answer(opened, effects, fields)
    {last, []} = press(first, Input.key(:end))
    {asked, effects} = press(last, Input.key(:page_down))
    error = AdmissionError.new(:source_unavailable)
    {failed, _} = answer(asked, effects, state: :error, error: error)

    assert screen_text(failed) =~ "could not be loaded"
    assert screen_text(failed) =~ "line 200 of the part"

    # Asked for again, it comes.
    {again, effects} = press(failed, Input.key(:page_down))
    fields = [detail_ref: ref, offset: byte_size(text), text: "the rest\n"]
    {came, _} = answer(again, effects, fields)
    assert screen_text(came) =~ "the rest"
    refute screen_text(came) =~ "could not be loaded"
  end

  test "after a part that did not come the keys go where they point, and Retry asks again" do
    ref = %DTO.DetailRef{id: @ref, total_bytes: 300_000}
    {opened, effects} = press(long_write(), Input.key(:enter))
    part = &[detail_ref: ref, offset: &1, text: "a line\n", next_offset: &1 + 7]
    {first, _} = answer(opened, effects, part.(0))
    {second, effects} = Reducer.update(first, {:detail_page, :next})
    {second, _} = answer(second, effects, part.(7))
    {third, effects} = Reducer.update(second, {:detail_page, :next})
    error = AdmissionError.new(:source_unavailable)
    {failed, _} = answer(third, effects, state: :error, error: error)
    assert failed.detail.status == :error

    asks = fn effects -> for {:query, %{kind: {_, _, offset, _}}} <- effects, do: offset end
    {_, effects} = Reducer.update(failed, {:detail_page, :next})
    assert asks.(effects) == [14]
    {top, []} = press(failed, Input.key(:home))
    {back, effects} = press(top, Input.key(:page_up))
    assert asks.(effects) == [0]

    # And the other way round.
    {failed, _} = answer(back, effects, state: :error, error: error)
    {_, effects} = Reducer.update(failed, {:detail_page, :next})
    assert asks.(effects) == [0]
    {bottom, []} = press(failed, Input.key(:end))
    {_, effects} = press(bottom, Input.key(:page_down))
    assert asks.(effects) == [14]
  end

  test "what quotes a request in a few rows says how much is missing" do
    long = String.duplicate("word ", 400)
    state = state(tool: "run_command", arguments_preview: "ls")

    assert ["ls -la"] = Draw.quoted("ls -la", 40, 2, state)
    assert [_, last] = Draw.quoted(long, 40, 2, state)
    assert last =~ ~r/… \+1\.\d KB$/u
    assert [one] = Draw.quoted("ls -la", 40, 2, state, 10_000)
    assert one =~ ~r/^ls -la \+9\.8 KB$/

    # The run's own list has the start of the command only.
    command = String.duplicate("echo a ", 400)
    state = call("run_command", %{"command" => command}, fields: [command: command])
    ask = %{verb: :command, id: @id}
    assert [_, last] = Model.ask_rows(ask, "echo a …", 40, 2, state)
    assert last =~ ~r/… \+2\.\d KB$/u
  end

  test "a card may be longer than the call it was made of" do
    ref = %DTO.DetailRef{id: @ref, total_bytes: 20}
    written_out = "a<U+202E>b<U+202E>c<U+202E>d"
    state = state(tool: "write_file", arguments_preview: written_out, arguments_detail_ref: ref)
    assert {:ok, _} = DTO.PendingInteraction.validate(item(state))
  end

  defp overlay(state) do
    agent = Pass73Scenes.angular_id()
    state = put_in(state.read_model.interactions[@id].approval.agent_id, agent)
    {:ok, state} = Reducer.Overlay.open(%{state | layers: []}, item(state).run_id, agent)
    state
  end

  test "the workflow a call would run is named wherever the call is answered" do
    long = "refactor-authentication-and-deploy-prod"
    read_only = [fields: [approval_mode: :read_only]]

    for {name, opts} <- [
          {"deploy-prod", read_only ++ [size: {100, 30}]},
          {"deploy-prod", read_only ++ [size: {80, 24}]},
          {long, [size: {80, 24}]},
          {long, []}
        ] do
      state = call("workflow_run", %{"name" => name, "continue" => true}, opts)
      assert screen_text(state) =~ name
    end

    # Once is enough where the header has room for all of it.
    state = call("workflow_run", %{"name" => "deploy-prod", "args" => %{"a" => 1}})
    text = screen_text(state)
    assert text =~ "run the workflow /deploy-prod"
    assert text =~ ~s(args: {"a":1})
    refute text =~ "name: deploy-prod"

    [need] = companion_needs(state)
    assert need.command == ~s(name: deploy-prod\nargs: {"a":1})

    for size <- [{80, 24}, {120, 44}] do
      state = call("workflow_run", %{"name" => long}, size: size) |> overlay()
      assert screen_text(state) =~ "name: " <> long
    end
  end

  test "an agent's own view says in which folder its command would run" do
    args = %{"command" => "rm -rf data", "workdir" => "apps/billing", "timeout_ms" => 5}

    for size <- [{80, 24}, {120, 44}, {200, 50}] do
      opts = [size: size, fields: [command: "rm -rf data", cwd: "apps/billing"]]
      text = call("run_command", args, opts) |> overlay() |> screen_text()
      assert text =~ "rm -rf data"
      assert text =~ "workdir: apps/billing"
    end

    opts = [fields: [command: "rm -rf data", cwd: "."]]
    state = call("run_command", %{"command" => "rm -rf data"}, opts)
    refute state |> overlay() |> screen_text() =~ "workdir"
  end

  test "the companion page has the call as the card does" do
    [need] = long_write() |> companion_needs()
    assert need.command =~ "docs/long.md\ncontent · 7,501 lines"
    assert need.command =~ @mark
    [need] = call("run_command", %{"command" => "ls", "timeout_ms" => 5}) |> companion_needs()
    assert need.command == "ls\ntimeout_ms: 5"
  end

  defp companion_needs(state), do: Companion.View.build(state, 5).needs
end
