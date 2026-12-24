defmodule SwarmCodeCLI.UI.C75InterviewKeysTest do
  # pass 75 (task 251): every key of Requirement 14 on the question note.
  use ExUnit.Case, async: true

  import SwarmCodeCLI.UI.Pass73Helpers

  alias SwarmCodeCLI.UI.{Editor, FieldEditors, Input, Keymap, Paint, Projector, Question}
  alias SwarmCodeCLI.UI.DataSource.DTO
  alias SwarmCodeCLI.UI.Keymap.Bindings
  alias SwarmCodeCLI.UI.Paint.{Options, Plan}

  @node "n9"
  @lead "lead-1"

  # The ask of task 250: q0 single, q1 multi, q2 single, rows in hash order.
  defp row(id, index, opts \\ []) do
    {header, multiple, options} =
      case index do
        0 -> {"Format", false, ["CSV", "JSON", "Both", "XLSX"]}
        1 -> {"Fields", true, ["Status", "Assignee", "Email"]}
        2 -> {"Delivery", false, ["A file", "Mail"]}
      end

    %DTO.PendingInteraction{
      id: id,
      kind: :question,
      run_id: "r",
      node_id: @node,
      conversation_id: "c",
      expected_revision: 4,
      created_at: 5,
      allowed_actions: [:answer_question],
      question: %DTO.Question{
        prompt: header <> "?",
        index: index,
        header: header,
        total: Keyword.get(opts, :total, 3),
        multiple: multiple,
        agent_id: @lead,
        options:
          for {label, n} <- Enum.with_index(options, 1) do
            %DTO.QuestionOption{id: "o#{n}-#{index}", label: label}
          end
      }
    }
  end

  defp rows, do: [row("a-q2", 2), row("b-q0", 0), row("c-q1", 1)]

  defp opened(interactions, opts \\ []) do
    state =
      ready([run("r", :waiting_question, kind: :swarm, title: "add ticket export")],
        columns: 176,
        rows: 45,
        snapshot: %{interactions: interactions}
      )

    lead = %DTO.AgentSummary{id: @lead, run_id: "r", name: "Lead", role: :lead}
    state = put_in(state.read_model.agents[@lead], lead)
    if Keyword.get(opts, :grace, false), do: state, else: %{state | interaction_grace: nil}
  end

  defp key(code, mods \\ []), do: Input.key(code, mods)

  defp interview(state), do: Question.interview(state, @node)

  defp ticks(state, row_id), do: Map.get(state.selection, {:question, row_id}, [])

  defp screen(state) do
    {scene, _} = Projector.project(state)

    {:ok, plan} =
      Paint.build(scene, %Options{
        color_mode: state.capabilities.color_mode,
        ascii?: state.capabilities.ascii?
      })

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

  # The note's keys row (the empty chat under it has its own "Enter send").
  defp keys_row(state), do: Enum.find(screen(state), &(&1 =~ " move" and &1 =~ "Enter"))

  test "single select: a digit picks, the pick outlives the focus, Space does nothing" do
    state = opened(rows())
    assert [{:question, @node}] = state.layers

    state = press!(state, letter("2"))
    assert interview(state).picks["b-q0"] == "o2-0"
    assert state.focus == "o2-0"

    state = press!(state, key(:down))
    assert state.focus == "o3-0"
    ask = Question.ask(state, @node)
    current = Question.current(ask, interview(state))
    assert Question.answer(state, ask, current) == %{option_ids: ["o2-0"], custom_text: ""}

    assert press!(state, letter(" ")) == state
  end

  test "multi select: digits and Space tick, Tab visits other and comes back, ←/→ step" do
    state = opened(rows()) |> press!(letter("2")) |> press!(key(:enter))
    assert interview(state).step == 1

    state = state |> press!(letter("1")) |> press!(letter("2"))
    assert ticks(state, "c-q1") == ["o1-1", "o2-1"]

    state = press!(state, key(:down)) |> press!(key(:up))
    assert state.focus == "o2-1"
    state = press!(state, letter(" "))
    assert ticks(state, "c-q1") == ["o1-1"]

    state = press!(state, key(:tab))
    assert state.focus == "other"
    state = type(state, "also")

    assert state.field_editors
           |> FieldEditors.fetch({:question_other, "c-q1", 4})
           |> Editor.text() == "also"

    # ← in "other" moves the caret, the step stays.
    moved = press!(state, key(:left))
    assert interview(moved).step == 1
    assert moved.focus == "other"

    assert moved.field_editors
           |> FieldEditors.fetch({:question_other, "c-q1", 4})
           |> Editor.cursor() == 3

    state = press!(state, key(:tab))
    assert state.focus == "o2-1"

    state = press!(state, key(:left))
    assert interview(state).step == 0
    state = press!(state, key(:right))
    assert interview(state).step == 1
  end

  test "↑ and ↓ leave the own answer for the options, and the option they reach is sent" do
    state = opened([row("b-q0", 0, total: 1)]) |> press!(key(:tab)) |> type("hi")
    assert state.focus == "other"

    up = press!(state, key(:up))
    assert up.focus == "o4-0"
    assert press!(state, key(:down)).focus == "o1-0"
    assert press!(up, key(:down)).focus == "other"
    assert press!(up, key(:up)).focus == "o3-0"

    # The words stay in the field.
    ask = Question.ask(up, @node)
    assert Question.other_text(up, hd(ask.rows)) == "hi"
    assert Enum.join(screen(up)) =~ "hi"

    {_sent, effects} = press(up, key(:enter))

    assert Enum.map(requests(effects), & &1.kind) == [
             {:answer_question, "r", @node, "b-q0", 4, %{option_ids: ["o4-0"], custom_text: ""}}
           ]
  end

  test "in an own answer of several lines the arrows first move over its lines" do
    state =
      opened([row("b-q0", 0, total: 1)])
      |> press!(key(:tab))
      |> type("one")
      |> press!(Input.text_fragment(:press, "j", [:control]))
      |> type("two")

    second = press!(state, key(:up))
    assert second.focus == "other"
    assert press!(second, key(:up)).focus == "o4-0"
    assert press!(second, key(:down)).focus == "other"
    assert press!(state, key(:down)).focus == "o1-0"
  end

  test "an option reached from the own answer of an earlier question is the one sent" do
    state = opened(rows()) |> press!(key(:tab)) |> type("mine") |> press!(key(:up))
    state = state |> press!(key(:enter)) |> press!(letter("1"))
    ask = Question.ask(state, @node)

    assert Question.answer(state, ask, hd(ask.rows)) == %{option_ids: ["o4-0"], custom_text: ""}
  end

  test "the Enter words name what Enter does now" do
    one = opened([row("b-q0", 0, total: 1)])
    assert keys_row(one) =~ "Enter send to the Lead"

    state = opened(rows()) |> press!(letter("2")) |> press!(key(:enter))
    assert interview(state).step == 1
    assert keys_row(state) =~ "Enter next: Delivery"

    state = state |> press!(letter("1")) |> press!(key(:enter))
    assert interview(state).step == 2
    assert keys_row(state) =~ "Enter send 3 answers"
  end

  test "Esc sets the ask aside; ^N brings it back as it was" do
    state = opened(rows()) |> press!(letter("2")) |> press!(key(:enter))
    state = state |> press!(letter("1")) |> press!(key(:tab)) |> type("also")
    held = state

    state = press!(state, key(:escape))
    assert state.layers == []
    assert {@node, 4} in state.dismissed_interactions

    # The same revision arriving again does not reopen it.
    {state, _} = watch_ready(state, [run("r", :waiting_question)], %{interactions: rows()}, 1)
    assert state.layers == []

    chord = Bindings.fetch(:next_need_chord)
    [{letter, mods} | _] = chord.keys
    state = press!(state, Input.text_fragment(:press, letter, mods))
    assert [{:question, @node} | _] = state.layers
    assert interview(state).step == 1
    assert ticks(state, "c-q1") == ticks(held, "c-q1")

    assert state.field_editors
           |> FieldEditors.fetch({:question_other, "c-q1", 4})
           |> Editor.text() == "also"
  end

  test "PgDn keeps the focus; typing in the grace window goes to the draft" do
    state = opened(rows()) |> press!(key(:down))
    focus = state.focus
    assert press!(state, key(:page_down)).focus == focus

    graced = opened(rows(), grace: true)
    assert graced.interaction_grace != nil
    typed = press!(graced, letter("x"))
    assert text(typed) == "x"
    assert [{:question, @node} | _] = typed.layers

    dismissed = press!(typed, key(:escape))
    assert dismissed.layers == []
    assert {@node, 4} in dismissed.dismissed_interactions
  end

  # One question with sixteen options (the wire's most): at 120x20 the note
  # scrolls its body.
  defp long_opened do
    base = row("b-q0", 0, total: 1)

    options =
      for n <- 1..16, do: %DTO.QuestionOption{id: "o#{n}", label: "Choice #{n}"}

    state = opened([%{base | question: %{base.question | options: options}}])
    assert [{:question, @node}] = state.layers
    %{state | size: %SwarmCodeCLI.UI.Size{columns: 120, rows: 20}}
  end

  defp body_scroll(state), do: elem(Projector.project(state), 0).overlay.body_scroll

  # The number of the first option row the note draws.
  defp first_choice(state) do
    Enum.find_value(screen(state), fn line ->
      case Regex.run(~r/Choice (\d+)\b/, line) do
        [_, n] -> String.to_integer(n)
        nil -> nil
      end
    end)
  end

  test "PgDn and PgUp page a long note; the focus stays, and moving it brings the view back" do
    state = long_opened() |> press!(key(:down))
    focus = state.focus
    assert focus == "o1"
    assert body_scroll(state) == 0
    assert first_choice(state) == 1

    paged = press!(state, key(:page_down))
    assert paged.focus == focus
    assert body_scroll(paged) > 0
    assert first_choice(paged) > 1

    back = press!(paged, key(:page_up))
    assert back.focus == focus
    assert body_scroll(back) == 0
    assert first_choice(back) == 1

    # ↓ moves the focus: the paged offset goes and the focused row is in view.
    moved = press!(paged, key(:down))
    assert moved.focus == "o2"
    refute Map.has_key?(moved.selection, "dialog_scroll")
    assert first_choice(moved) == 1
  end

  test "Enter in the other field sends the words; it does not insert a newline" do
    state = opened([row("b-q0", 0, total: 1)]) |> press!(key(:tab))
    assert state.focus == "other"
    state = type(state, "hi")

    assert {:ok, {:interview, {:confirm, @node}}} = Keymap.resolve(key(:enter), state, %{})
    {sent, effects} = press(state, key(:enter))

    assert Enum.map(requests(effects), & &1.kind) == [
             {:answer_question, "r", @node, "b-q0", 4, %{option_ids: [], custom_text: "hi"}}
           ]

    assert sent.field_editors
           |> FieldEditors.fetch({:question_other, "b-q0", 4})
           |> Editor.text() == "hi"
  end

  # A workflow may ask without a list of options.
  defp open_row(id, index, opts) do
    base = row(id, index, opts)
    %{base | question: %{base.question | options: []}}
  end

  test "a question without options starts in your own words and offers no list" do
    state = opened([open_row("b-q0", 0, total: 1)])
    assert [{:question, @node}] = state.layers
    assert state.focus == "other"

    # Digits, `n` and Space are text here; nothing leads away from the field.
    state = type(state, "2 now, 1 later")

    for code <- [:tab, :up, :down], do: assert(press!(state, key(code)).focus == "other")

    drawn = Enum.join(screen(state), "\n")
    assert drawn =~ "Format?"
    assert drawn =~ "2 now, 1 later"
    assert drawn =~ "Enter send to the Lead"
    for words <- ["pick", " tick ", "to the list", " move"], do: refute(drawn =~ words)

    {_sent, effects} = press(state, key(:enter))

    assert Enum.map(requests(effects), & &1.kind) == [
             {:answer_question, "r", @node, "b-q0", 4,
              %{option_ids: [], custom_text: "2 now, 1 later"}}
           ]
  end

  test "Enter on an empty field of a question without options sends nothing" do
    state = opened([open_row("b-q0", 0, total: 1)])
    {same, effects} = press(state, key(:enter))
    assert requests(effects) == []
    assert same.focus == "other"
    assert [{:question, @node}] = same.layers
  end

  test "a question without options put aside comes back with its words and its field" do
    state = opened([open_row("b-q0", 0, total: 1)]) |> type("later") |> press!(key(:escape))
    assert state.layers == []

    [{letter, mods} | _] = Bindings.fetch(:next_need_chord).keys
    state = press!(state, Input.text_fragment(:press, letter, mods))
    assert state.focus == "other"
    ask = Question.ask(state, @node)
    assert Question.other_text(state, hd(ask.rows)) == "later"
  end

  test "keys on their way to the draft stay the draft's when such a question opens" do
    state = opened([open_row("b-q0", 0, total: 1)], grace: true) |> press!(letter("x"))
    assert text(state) == "x"
    ask = Question.ask(state, @node)
    assert Question.other_text(state, hd(ask.rows)) == ""
  end

  test "the next question of an ask starts in its field when it has no options" do
    state = opened([row("b-q0", 0), open_row("c-q1", 1, []), row("a-q2", 2)])
    assert state.focus == "dialog"

    state = state |> press!(letter("2")) |> press!(key(:enter))
    assert interview(state).step == 1
    assert state.focus == "other"

    state = state |> type("name and age") |> press!(key(:enter))
    assert interview(state).step == 2
    assert state.focus == "dialog"

    ask = Question.ask(state, @node)
    answers = Enum.map(Question.answers(state, ask), &elem(&1, 1))

    assert [%{option_ids: ["o2-0"]}, %{option_ids: [], custom_text: "name and age"}, nil] =
             answers
  end

  test "without a list the arrows change the question where the caret can go no further" do
    state = opened([row("b-q0", 0), open_row("c-q1", 1, []), row("a-q2", 2)])
    state = state |> press!(letter("2")) |> press!(key(:enter))
    assert {interview(state).step, state.focus} == {1, "other"}
    assert Enum.join(screen(state), "\n") =~ ~r/\S+ question/

    # Back to the first question, whose answer can be another one, and on again.
    back = press!(state, key(:left))
    assert {interview(back).step, back.focus} == {0, "o2-0"}
    back = back |> press!(letter("3")) |> press!(key(:right))
    assert {interview(back).step, back.focus} == {1, "other"}
    assert interview(back).picks["b-q0"] == "o3-0"
    assert interview(press!(back, key(:right))).step == 2

    # In the words of an answer they move the caret first.
    typed = type(state, "ab")

    caret = fn state ->
      state.field_editors |> FieldEditors.fetch({:question_other, "c-q1", 4}) |> Editor.cursor()
    end

    start = typed |> press!(key(:left)) |> press!(key(:left))
    assert {interview(start).step, caret.(start)} == {1, 0}
    left = press!(start, key(:left))
    assert interview(left).step == 0

    # The words are kept.
    again = press!(left, key(:right))
    assert interview(again).step == 1
    ask = Question.ask(again, @node)
    assert Question.other_text(again, Enum.at(ask.rows, 1)) == "ab"
    assert interview(press!(typed, key(:right))).step == 2
  end

  test "a single question without options leaves the arrows to its caret" do
    state = opened([open_row("b-q0", 0, total: 1)])
    for code <- [:left, :right], do: assert(press!(state, key(code)) == state)
    refute Enum.join(screen(state), "\n") =~ "←→"
  end

  test "a long question without options: PgUp reads its start, the field keeps the focus" do
    base = open_row("b-q0", 0, total: 1)

    prompt =
      "First words. " <> String.duplicate("One more step of the plan. ", 120) <> "Last words?"

    state = opened([%{base | question: %{base.question | prompt: prompt}}])
    state = %{state | size: %SwarmCodeCLI.UI.Size{columns: 120, rows: 30}}

    drawn = Enum.join(screen(state), "\n")
    assert drawn =~ "Last words?"
    refute drawn =~ "First words."

    paged = Enum.reduce(1..5, state, fn _, state -> press!(state, key(:page_up)) end)
    assert Enum.join(screen(paged), "\n") =~ "First words."
    assert paged.focus == "other"

    # Typing brings the field back into view.
    typed = type(paged, "yes, go")
    assert Enum.join(screen(typed), "\n") =~ "yes, go"
  end

  # The action an editor's timer delivers a second after the last typed character.
  defp typed(state, text) do
    {state, effects} = press(state, letter(text))
    assert [{:start_timer, _id, 1_000, action}] = effects
    {state, action}
  end

  test "a paged note stays where it is when the pause after typing ends" do
    long = String.duplicate("One more step of the plan. ", 120)
    prompt = "First words. " <> long <> "Last words?"
    small = %SwarmCodeCLI.UI.Size{columns: 120, rows: 30}

    long_question = fn row -> %{row | question: %{row.question | prompt: prompt}} end
    page_up = &Enum.reduce(1..5, &1, fn _, state -> press!(state, key(:page_up)) end)
    first? = &(Enum.join(screen(&1), "\n") =~ "First words.")

    # Without options, in the field; with options, back on their list.
    free = opened([long_question.(open_row("b-q0", 0, total: 1))])
    {free, free_pause} = typed(%{free | size: small}, "y")

    listed = opened([long_question.(row("b-q0", 0, total: 1))])
    listed = press!(%{listed | size: small}, key(:tab))
    assert listed.focus == "other"
    {listed, listed_pause} = typed(listed, "y")
    listed = press!(listed, key(:tab))
    refute listed.focus == "other"

    for {state, pause} <- [{free, free_pause}, {listed, listed_pause}] do
      refute first?.(state)
      paged = page_up.(state)
      assert first?.(paged)

      {after_pause, _} = SwarmCodeCLI.UI.Reducer.update(paged, pause)
      assert first?.(after_pause)
      assert after_pause.focus == paged.focus

      # The pause ended the undo step, and the next letter still brings the field back.
      assert after_pause.field_editors != paged.field_editors
    end

    refute free |> page_up.() |> press!(letter("e")) |> first?.()
  end

  test "the keymap table: → is :dialog_right in the dialog, and no key means two things" do
    right = Bindings.fetch(:dialog_right)
    assert {:right, []} in right.keys
    assert Bindings.key_in_context(right, :dialog) == {:right, []}

    pairs =
      for binding <- Bindings.all(),
          context <- binding.contexts,
          key <- binding.keys,
          do: {{context, key}, binding.id}

    duplicates =
      pairs
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.filter(fn {_pair, ids} -> length(Enum.uniq(ids)) > 1 end)

    assert duplicates == []
  end
end
