defmodule SwarmCodeCLI.UI.Projector.AllRuns do
  @moduledoc """
  All runs: one frame per entry of `UI.MainView`, with its bar, what happens
  in it now and the few words that matter; never a tool call. The same bar
  and the same words are the pinned head of an opened entry (`head/3`). Pure.

  Every block is one row. Rows of a frame are `{left, right}` segments
  (`RunFrame.frame/2`).
  """
  alias SwarmCodeCLI.UI.{Keymap, MainView, State}
  alias SwarmCodeCLI.UI.DataSource.Lane
  alias SwarmCodeCLI.UI.Projector.{FrameList, KeyLabel, RunFrame, ShellItems}
  alias SwarmCodeCLI.UI.Projector.Panel.{Draw, Model}
  alias SwarmCodeCLI.UI.Projector.Workspace.Turns
  alias SwarmCodeCLI.UI.Scene.Block

  # Narrower than this no frame is drawn, and an entry is one row.
  @min_inner 36
  @count_cells 13
  # An agent's mark, its name of 22 cells and the blanks after both.
  @agent_indent 25
  @time_cells 9
  # A message's `HH:MM` and two blanks.
  @clock_cells 7
  # More agents than this have one row each, and more than that are counted.
  @detailed_agents 6
  @drawn_agents 12
  @few_turns 12

  @doc "The rows of All runs on a `width` by `height` screen, at the state's offset."
  @spec content(State.t(), pos_integer(), non_neg_integer()) :: [Block.VirtualList.t()]
  def content(state, width, height) do
    blocks = blocks(state, width)
    offset = offset(state, FrameList.layout(blocks), height)
    rows = FrameList.window(blocks, offset, height, width - 1, state)
    [%Block.VirtualList{total_count: length(rows), first_index: 0, items: rows}]
  end

  @doc """
  The first row on screen: the state's, or the one that shows the selected entry
  while what moved the cursor there laid out no row (`:cursor`).
  """
  @spec offset(State.t(), FrameList.layout(), non_neg_integer()) :: non_neg_integer()
  def offset(%{runs_offset: :cursor} = state, layout, height),
    do: FrameList.keep_visible(0, layout, MainView.selected(state).key, height)

  def offset(state, _layout, _height), do: state.runs_offset

  @doc "All runs on a screen of `width` cells: a block per entry and what stands between them."
  @spec blocks(State.t(), pos_integer()) :: [FrameList.block()]
  def blocks(state, width) do
    # The last column stays free, as in the transcript.
    width = width - 1
    {entries, earlier} = MainView.listed(state)
    selected = MainView.selected(state)
    frames? = frames?(width)
    draw = if frames?, do: &frame/4, else: &single/4
    blank = row(fn -> Draw.blank(width, state) end)

    frames = Enum.map(entries, &draw.(&1, &1.key == selected.key, width, state))
    frames = if frames?, do: Enum.intersperse(frames, blank), else: frames

    [row(fn -> scale(width, state) end)] ++
      frames ++ earlier(earlier, blank, width, state) ++ unanswered(entries, width + 1, state)
  end

  @doc "Whether a frame of `width` cells says anything; below that a run or an agent is one row."
  @spec frames?(integer()) :: boolean()
  def frames?(width), do: width - 4 >= @min_inner

  # A row of its own that is no entry's.
  defp row(draw), do: {nil, 1, fn -> [draw.()] end}

  # What the columns are, above the first one of them.
  defp scale(width, state) do
    if columns(width - 4),
      do: Draw.row([], [{"tool calls, last 5 min", :text_faint}], width, state, margin: 2),
      else: Draw.blank(width, state)
  end

  defp earlier(0, _blank, _width, _state), do: []

  defp earlier(count, blank, width, state) do
    text = "#{count} earlier #{if count == 1, do: "run", else: "runs"} · "
    key = key(:runs_dashboard, state)
    [blank, row(fn -> Draw.row([{text <> key, :text_faint}], [], width, state) end)]
  end

  # A `!` command and the messages still on their way stand in the assistant's
  # transcript; without one the last command and all messages are drawn here.
  defp unanswered(entries, width, state) do
    if Enum.any?(entries, &(&1.key == :assistant)) do
      []
    else
      shell =
        for item <- List.wrap(ShellItems.newest(state)),
            do: Turns.shell_blocks(item, 3, state, width)

      for [_ | _] = rows <- shell ++ [Turns.pending_blocks(state, width)],
          do: {nil, length(rows), fn -> rows end}
    end
  end

  defp single(entry, selected?, width, state) do
    right = [MainView.word(entry, state)]
    {entry.key, 1, fn -> [line(entry, selected?, [], right, width, state)] end}
  end

  @doc "An entry on one row: its edge when selected, a hint's badge, its chip, its request."
  @spec line(
          MainView.entry(),
          boolean(),
          [RunFrame.segment()],
          [RunFrame.segment()],
          pos_integer(),
          State.t()
        ) :: Block.RichText.t()
  def line(entry, selected?, badge, right, width, state) do
    edge = if selected?, do: Draw.g(:frame_sel, state), else: " "

    left =
      [{edge <> " ", {:tone, entry.role, :full}}] ++
        badge ++
        [
          {entry.mark <> " " <> entry.name, {:tone, entry.role, :full}, [:bold]},
          {"  " <> entry.request, :text_primary}
        ]

    background = if selected?, do: {:tone, entry.role, :tint}
    Draw.row(left, right, width, state, margin: 0, background: background)
  end

  # ---------------------------------------------------------------- a frame

  defp frame(entry, selected?, width, state) do
    inner = width - 4
    people = people(entry, state)

    now = now_row(entry, people, inner, state)
    below = phase_row(entry, inner, state) ++ now ++ body(entry, people, now, inner, state)

    draw = fn ->
      RunFrame.frame(
        %{
          width: width,
          kind_role: entry.role,
          chip: entry.mark <> " " <> entry.name,
          head: [{entry.request, :text_primary, [:bold]}],
          right: right(entry, state),
          body: [bar_row(entry, inner, state) | below],
          selected?: selected?,
          hint?: true
        },
        state
      )
    end

    # The title, the bar and the bottom.
    {entry.key, length(below) + 3, draw}
  end

  @doc "The right side of an entry's title: the word of its state, then its time."
  @spec right(MainView.entry(), State.t()) :: [RunFrame.segment()]
  def right(entry, state) do
    time =
      case MainView.elapsed(entry, state) do
        nil -> []
        ms -> [{"  " <> RunFrame.time_text(ms), :text_muted}]
      end

    [MainView.word(entry, state) | time]
  end

  @doc """
  The rows above the transcript of an opened entry: its bar, its phases or
  what happens now, and a rule.
  """
  @spec head(State.t(), MainView.entry(), pos_integer()) :: [Block.RichText.t()]
  def head(state, entry, width) do
    inner = max(1, width - 3)

    second =
      with [] <- phase_row(entry, inner, state),
           do: now_row(entry, people(entry, state), inner, state)

    Enum.map([bar_row(entry, inner, state) | second], fn {left, right} ->
      Draw.row(left, right, width - 1, state)
    end) ++ [Draw.rule(width - 1, state, {:tone, entry.role, :dim})]
  end

  defp people(%{run: nil}, _state), do: people([])
  defp people(%{run: run}, state), do: state |> Model.agents(run) |> people()

  @doc """
  The one who speaks for a run and the agents it started, as the bar has
  them, from the run's `Panel.Model.agents/2`.
  """
  @spec people([map()]) :: %{lead: map() | nil, agents: [map()]}
  def people(views) do
    {leads, agents} = Enum.split_with(views, &(&1.role in [:lead, :assistant]))

    %{lead: List.first(leads), agents: Enum.sort_by(agents, &{&1.started_at, &1.id})}
  end

  # ------------------------------------------------- the bar and the phases

  # The columns that fit and the five-second slots in each: the same time in
  # every row, so runs and agents can be compared.
  defp columns(inner) when inner >= 90, do: {32, 2}
  defp columns(inner) when inner >= 60, do: {16, 4}
  defp columns(_inner), do: nil

  @doc "The columns with an agent's tool calls in a frame of `inner` cells, or none."
  @spec agent_calls(map(), pos_integer(), atom(), State.t()) :: [RunFrame.segment()]
  def agent_calls(agent, inner, role, state) do
    columns =
      cond do
        inner >= 90 -> {16, 4}
        inner >= 60 -> {8, 8}
        true -> nil
      end

    calls(agent, columns, role, state)
  end

  defp bar_cells(inner) do
    columns = with {count, _slots} <- columns(inner), do: count + 2
    max(1, inner - 2 - @count_cells - (columns || 0))
  end

  defp bar_row(entry, inner, state) do
    count = entry |> then(&MainView.count(state, &1)) |> Draw.pad_to(@count_cells, state)

    left =
      state
      |> MainView.parts(entry)
      |> RunFrame.bar(bar_cells(inner), state)
      |> Kernel.++([{"  " <> count, :text_primary}])

    calls = calls(entry.run || %{}, columns(inner), entry.role, state)
    {left ++ if(calls == [], do: [], else: [{"  ", :plain} | calls]), []}
  end

  @doc "An entry's run's or an agent's tool calls: so many columns of so many five-second slots."
  @spec calls(map(), {pos_integer(), pos_integer()} | nil, atom(), State.t()) ::
          [RunFrame.segment()]
  def calls(_item, nil, _role, _state), do: []

  def calls(item, {cells, slots}, role, state) do
    item
    |> Lane.calls_window(state.now, cells, slots)
    |> RunFrame.columns(slots * div(Lane.cell_ms(), 1000), role, state)
  end

  # Each phase under its piece of the bar, while its name is still readable.
  defp phase_row(
         %{kind: :workflow, run: %{kind: kind, phases: [_ | _] = phases}} = entry,
         inner,
         state
       )
       when kind != :chat do
    case RunFrame.piece_widths(length(phases), bar_cells(inner)) do
      [_ | _] = widths ->
        if Enum.min(widths) >= 8 do
          left =
            [phases, MainView.parts(state, entry), widths]
            |> Enum.zip_with(fn [phase, part, width] -> phase(phase, part, width, state) end)
            |> Enum.intersperse([{" ", :plain}])

          [{List.flatten(left), []}]
        else
          []
        end

      nil ->
        []
    end
  end

  defp phase_row(_entry, _inner, _state), do: []

  defp phase(phase, part, width, state) do
    role = if part.state == :live, do: :text_primary, else: :text_muted
    [phase_mark(phase, part, state), {Draw.pad_to(" " <> phase.name, width - 1, state), role}]
  end

  @doc "A phase's mark: `part` is its piece of the bar (`MainView.parts/2`)."
  @spec phase_mark(map(), map(), State.t()) :: RunFrame.segment()
  def phase_mark(phase, %{state: part, role: role}, state) do
    {token, color} =
      case part do
        :ended -> {:done, :success}
        :live -> {:working, {:tone, role, :full}}
        :fail -> {:failed, :error}
        :none -> {:lane_idle, :text_faint}
        :waiting when phase.state == :paused -> {:paused, :text_muted}
        :waiting -> {:bang, :warning}
      end

    {Draw.g(token, state), color}
  end

  # ------------------------------------------------------- what happens now

  defp now_row(entry, people, inner, state) do
    case now(entry, people, phase_row(entry, inner, state) != [], state) do
      [] -> []
      left -> [{left, facts(entry, people.lead, left, inner, state)}]
    end
  end

  @doc """
  What happens in the entry now or why it ended, `[]` when there is nothing
  to say; `phases?` when its phases have a row of their own beside it.
  """
  @spec now(MainView.entry(), map(), boolean(), State.t()) :: [RunFrame.segment()]
  def now(%{state: :needs_you, run: run}, _people, _phases?, state) do
    what = if asks(run, state) == :question, do: "answer", else: "approval"
    [{Draw.g(:bang, state) <> " waits for your " <> what, :warning}]
  end

  def now(%{state: :working, role: role} = entry, people, phases?, state) do
    case doing(entry, people, phases?, state) do
      nil -> []
      words -> [{Draw.g(:working, state) <> " ", {:tone, role, :full}}, {words, :text_primary}]
    end
  end

  # An ended run has a row only for why it ended, once: its agents' own
  # errors stand in the body.
  def now(%{state: :failed, run: %{} = run} = entry, %{agents: agents}, _phases?, state) do
    why = failure(run)

    said? =
      Model.present(run.error) != nil and
        Enum.any?(errors(entry, agents), &String.contains?(why, &1))

    if why && not said?, do: [{Draw.g(:failed, state) <> " " <> why, :error}], else: []
  end

  # `paused` stands in the frame's title, and here why.
  def now(%{state: :paused, run: %{} = run}, _people, _phases?, _state) do
    why = Model.present(run.error) || Turns.stop_label(run)
    if why, do: [{Model.flat(why), :warning}], else: []
  end

  def now(%{research: %{state: :done}}, _people, _phases?, _state),
    do: [{"report ready", :text_muted}]

  def now(%{run: run}, _people, _phases?, _state),
    do: if(label = run && Turns.stop_label(run), do: [{label, :warning}], else: [])

  @doc "Why a failed run failed, in its own words on one line, or nil when it does not say."
  @spec failure(map()) :: binary() | nil
  def failure(run) do
    if error = Model.present(run.error),
      do: error |> Turns.humane_error() |> Model.flat(),
      else: Turns.stop_label(run)
  end

  @doc "What the run waits for: the answer to a question or an approval."
  @spec asks(map(), State.t()) :: :question | :approval
  def asks(run, state) do
    question? =
      case Model.pending(state, run) do
        [%{kind: kind} | _] -> kind != :approval
        [] -> run.state != :waiting_approval
      end

    if question?, do: :question, else: :approval
  end

  @doc "The key that answers what waits for the user, or `[]` when nothing is bound to it."
  @spec answer_key(State.t()) :: [RunFrame.segment()]
  def answer_key(state) do
    case key(:next_need_chord, state) do
      "" -> []
      key -> [{key, :key, [:bold]}, {" answer", :text_muted}]
    end
  end

  # Nobody of a research is on the wire: its round says how far it is.
  defp doing(%{research: %{state: :queued}}, _people, _phases?, _state), do: "queued"
  defp doing(%{research: %{state: :reporting}}, _people, _phases?, _state), do: "writing report"
  defp doing(%{research: %{planned: 0}}, _people, _phases?, _state), do: "planning"

  defp doing(%{research: %{planned: planned, reported: reported}}, _people, _phases?, _state),
    do:
      "#{min(reported, planned)} of #{planned} #{if planned == 1, do: "agent", else: "agents"} reported"

  defp doing(%{run: nil}, _people, _phases?, _state), do: nil

  defp doing(%{run: %{state: :retrying} = run}, _people, _phases?, _state),
    do: Turns.retry_words(run) || "retrying"

  # A workflow has no lead, but a stand-in until its first agent starts: its
  # phase says it where the phases have no row.
  defp doing(%{kind: :workflow, run: %{kind: kind, phases: phases}}, _people, phases?, _state)
       when kind != :chat do
    live = Enum.find(phases, &(&1.state == :running))
    if live && not phases?, do: live.name
  end

  # Nobody speaks for the run yet: its helpers can be loaded first.
  defp doing(_entry, %{lead: nil}, _phases?, _state), do: nil

  defp doing(entry, %{lead: lead, agents: agents}, _phases?, state) do
    live = Enum.count(agents, &(MainView.agent_part(&1) in [:live, :waiting, :none]))

    if entry.kind == :swarm and live > 0 and (lead.state == :waiting or lead.now == nil) do
      "Lead waits for #{live} #{if live == 1, do: "agent", else: "agents"}"
    else
      sentence(lead, state)
    end
  end

  # What an agent does now, or the word of its state.
  defp sentence(agent, state) do
    case Model.sentence(agent, state) do
      {"", _role} -> Model.word(agent.state)
      {words, _role} -> words
    end
  end

  # The assistant's step and the turns it has left, beside what it does now.
  defp facts(_entry, nil, _left, _inner, _state), do: []

  defp facts(entry, lead, left, inner, state) do
    turns = MainView.live?(entry) && turns_left(lead)
    turns = if turns, do: [{turns, :warning}], else: []

    room =
      inner - 2 - min(cells(left, state), div(inner, 2)) -
        if(turns == [], do: 0, else: cells(turns, state) + 2)

    case step(entry) do
      nil ->
        turns

      step ->
        cond do
          Draw.cells(step, state) <= room ->
            [{step, :text_muted}] ++ if(turns == [], do: [], else: [{"  ", :plain} | turns])

          turns == [] ->
            [{Draw.elide(step, room, state), :text_muted}]

          true ->
            turns
        end
    end
  end

  defp step(%{kind: :assistant, run: %{plan: [_ | _] = plan}} = entry) do
    current = if MainView.live?(entry), do: Enum.find(plan, &(&1.status == :in_progress))
    current && Model.present(Model.flat(current.text))
  end

  defp step(_entry), do: nil

  defp turns_left(%{turn: turn, max_turns: limit}) when is_integer(turn) and is_integer(limit) do
    case limit - turn do
      1 -> "1 turn left"
      left when left in 0..@few_turns//1 -> "#{left} turns left"
      _ -> nil
    end
  end

  defp turns_left(_lead), do: nil

  # ---------------------------------------------------------------- the body

  # `now` is the row above it, if there is one.
  defp body(%{run: nil}, _people, _now, _inner, _state), do: []

  defp body(%{state: :needs_you} = entry, people, now, inner, state),
    do: ask_rows(entry.run, inner, state) ++ work_rows(entry, people, now, inner, state)

  defp body(%{state: state_} = entry, people, now, inner, state)
       when state_ in [:working, :paused],
       do: work_rows(entry, people, now, inner, state)

  defp body(entry, %{lead: lead, agents: agents}, _now, inner, state) do
    failures = if entry.state == :failed, do: failure_rows(entry, agents, inner, state), else: []

    cond do
      failures == [] ->
        said = List.wrap(last_words(entry, lead, state))
        failed_rows(entry, agents) ++ Enum.map(said, &{[{&1, :text_muted}], []})

      # The one error says itself how many agents stopped on it.
      match?([_], errors(entry, agents)) ->
        failures

      true ->
        failed_rows(entry, agents) ++ failures
    end
  end

  defp failed_rows(%{kind: kind, run: %{kind: run}}, agents)
       when kind in [:swarm, :workflow] and run != :chat do
    case Enum.count(agents, &failed?/1) do
      0 -> []
      failed -> [{[{"#{failed} failed", :error}], []}]
    end
  end

  defp failed_rows(_entry, _agents), do: []

  # What the run found, or the last its agent said. A chat turn's finding is
  # only how its answer begins.
  defp last_words(entry, lead, state) do
    finding = if entry.kind not in [:assistant, :goal], do: lead && lead.finding

    said =
      with nil <- finding, [_ | _] = messages <- messages(entry, lead, state) do
        List.last(messages).text
      else
        [] -> lead && (lead.finding || Model.present(lead.last_words))
        finding -> finding
      end

    if said, do: words(said)
  end

  # The card with the whole question opens as always; here is what it is about.
  defp ask_rows(run, inner, state) do
    question =
      case Model.pending(state, run) do
        [ask | _] -> Model.ask_rows(ask, words(ask.text), inner, 2, state)
        [] -> []
      end

    answer = with [_ | _] = key <- answer_key(state), do: [{key, []}]
    Enum.map(question, &{[{&1, :warning, [:bold]}], []}) ++ answer
  end

  defp work_rows(%{kind: kind} = entry, people, now, inner, state)
       when kind in [:assistant, :goal],
       do: message_rows(entry, people.lead, now, inner, state)

  # The turn that writes a workflow: its helpers are not the workflow's agents.
  defp work_rows(%{kind: :workflow, run: %{kind: :chat}} = entry, people, now, inner, state) do
    for %{text: text} <- entry |> messages(people.lead, state) |> Enum.take(-1),
        not said?(now, text, inner, state),
        do: {[{words(text), :text_primary}], []}
  end

  defp work_rows(%{kind: :workflow, run: run} = entry, %{agents: agents}, _now, inner, state),
    do: agent_rows(entry, phase_agents(run.phases, agents), inner, state)

  defp work_rows(%{kind: :swarm} = entry, %{agents: agents}, _now, inner, state),
    do: agent_rows(entry, agents, inner, state)

  defp work_rows(_entry, _people, _now, _inner, _state), do: []

  # Whether the row above ends with the very words of `text`, and with room for
  # them all: then they are not drawn again.
  defp said?([{left, right}], text, inner, state) do
    room = if right == [], do: inner, else: inner - 1 - cells(right, state)
    said = left |> List.last() |> elem(0) |> String.trim()
    said == words(text) and cells(left, state) <= room
  end

  defp said?([], _text, _inner, _state), do: false

  # --------------------------------------------------------------- messages

  defp message_rows(entry, lead, now, inner, state) do
    messages = entry |> messages(lead, state) |> Enum.take(-3)
    indent = if Enum.any?(messages, & &1.at), do: @clock_cells, else: 0
    {older, newest} = Enum.split(messages, -1)
    newest = Enum.reject(newest, &said?(now, &1.text, inner, state))

    for(
      {message, row} <- Enum.map(older, &{&1, words(&1.text)}),
      do: message_row(message.at, row, :text_muted, indent)
    ) ++
      for %{at: at, text: text} <- newest,
          {row, i} <- text |> words() |> Draw.wrap(inner - indent, 3, state) |> Enum.with_index(),
          do: message_row(if(i == 0, do: at), row, :text_primary, indent)
  end

  defp message_row(at, text, role, indent) do
    clock = if at, do: Turns.clock(at), else: ""
    {[{String.pad_trailing(clock, indent), :text_faint}, {text, role}], []}
  end

  # What the run's own agent said; before any of it is loaded, its last words.
  defp messages(%{run: run}, lead, state) do
    case Turns.messages(state, run.id) do
      [] -> for text <- List.wrap(lead && Model.present(lead.said)), do: %{at: nil, text: text}
      messages -> messages
    end
  end

  @doc "The start of a text as plain words on one line: three rows hold no more."
  @spec words(binary()) :: binary()
  def words(text) do
    text
    |> String.slice(0, 1_000)
    |> String.replace(~r/^\s*(#+|[-*+]|\d+\.)\s+/m, "")
    |> String.replace(~r/\*\*|`+/, "")
    |> Model.flat()
  end

  # ----------------------------------------------------------------- agents

  # The agents of the phase that runs; where none is known to be its own, the
  # ones at work.
  defp phase_agents(phases, agents) do
    running = &(elem(&1, 0).state in [:running, :waiting, :paused])

    case phases |> MainView.phase_agents(agents) |> List.wrap() |> Enum.find(running) do
      {_phase, own} -> own
      nil -> Enum.filter(agents, &(MainView.agent_part(&1) in [:live, :waiting]))
    end
  end

  defp agent_rows(entry, agents, inner, state) do
    detailed? = length(agents) <= @detailed_agents
    urgent = agents |> Enum.sort_by(& &1.attention) |> Enum.take(@drawn_agents)

    rows =
      for agent <- agents, agent in urgent do
        row = agent_row(agent, entry.role, inner, state)

        if detailed?,
          do: [row] ++ said_rows(agent, row, inner, state) ++ wrote_rows(agent, inner, state),
          else: [row]
      end

    case length(agents) - length(urgent) do
      0 -> List.flatten(rows)
      left -> List.flatten(rows) ++ [{[{"+#{left} agents", :text_muted}], []}]
    end
  end

  defp agent_row(agent, role, inner, state) do
    {token, color, words, words_role} = agent_words(agent, role, state)
    name = Draw.pad_to(agent.display, @agent_indent - 3, state)
    time = if agent.elapsed, do: RunFrame.time_text(agent.elapsed), else: ""

    {[
       {Draw.g(token, state) <> " ", color},
       {name <> " ", {:tone, role, :full}, [:bold]},
       {words, words_role}
     ],
     agent_calls(agent, inner, role, state) ++
       [{String.pad_leading(time, @time_cells), :text_muted}]}
  end

  @doc "An agent's glyph and its role, and what it does or how it ended with that text's role."
  @spec agent_words(map(), atom(), State.t()) :: {atom(), term(), binary(), term()}
  def agent_words(agent, role, state) do
    sentence = sentence(agent, state)

    case {MainView.agent_part(agent), agent.state} do
      {:warn, _} -> {:bang, :warning, "ended, changed no files", :text_muted}
      {_, :done} -> {:done, :success, "finished", :text_muted}
      {_, :stopped} -> {:stopped, :text_muted, "stopped", :text_muted}
      {_, :needs_you} -> {:needs_you, :warning, sentence, :warning}
      {:fail, failed} -> {failed, :error, sentence, :error}
      {:live, live} -> {live, {:tone, role, :full}, sentence, :text_primary}
      {_, other} -> {other, Model.glyph_role(other), sentence, :text_muted}
    end
  end

  defp said_rows(agent, row, inner, state) do
    role = if agent.state in [:working, :thinking], do: :text_primary, else: :text_muted

    for text <- List.wrap(Model.present(agent.said) || agent.finding),
        not said?([row], text, inner, state),
        do: {[{indent(), :plain}, {words(text), role}], []}
  end

  # The newest file it wrote and how many others.
  defp wrote_rows(agent, inner, state) do
    paths =
      state.read_model.changes
      |> Map.values()
      |> Enum.filter(&(&1.agent_id == agent.id))
      |> Enum.sort_by(&{&1.at, &1.id}, :desc)
      |> Enum.uniq_by(& &1.path)

    case paths do
      [] ->
        []

      [newest | others] ->
        verb = if newest.file_state == :deleted, do: "deleted ", else: "wrote "
        more = if others == [], do: "", else: "  +#{length(others)} more"
        room = inner - @agent_indent - String.length(verb <> more)

        [
          {[
             {indent() <> verb, :text_faint},
             {Draw.elide(newest.path, room, state, :middle), :text_muted},
             {more, :text_faint}
           ], []}
        ]
    end
  end

  defp indent, do: String.duplicate(" ", @agent_indent)

  # --------------------------------------------------------------- failures

  @doc "Whether an agent failed: a stopped one has a failed piece of the bar, but it did not."
  @spec failed?(map()) :: boolean()
  def failed?(agent), do: agent.state in [:failed, :turn_limit]

  @doc """
  The different errors the agents of a swarm or workflow stopped on. A turn's
  helpers do not say why it failed: it has its own error and its last words.
  """
  @spec errors(MainView.entry(), [map()]) :: [binary()]
  def errors(%{kind: kind, run: %{kind: run}}, agents)
      when kind in [:swarm, :workflow] and run != :chat do
    for %{state: :failed, error: error} <- agents,
        text = Model.present(error) && error |> Turns.humane_error() |> Model.flat(),
        uniq: true,
        do: text
  end

  def errors(_entry, _agents), do: []

  @doc "Why a failed entry's agents stopped, and what to do about it, as `{left, right}` rows."
  @spec failure_rows(MainView.entry(), [map()], pos_integer(), State.t()) ::
          [{[RunFrame.segment()], [RunFrame.segment()]}]
  def failure_rows(entry, agents, inner, state) do
    case errors(entry, agents) do
      [] ->
        []

      [error] ->
        failed = Enum.count(agents, &(&1.state == :failed))
        said = stopped_words(failed, length(agents))

        rows =
          for {row, i} <- (said <> error) |> Draw.wrap(inner, 2, state) |> Enum.with_index() do
            if i == 0 and String.starts_with?(row, said),
              do: {[{said, :text_primary}, {String.replace_prefix(row, said, ""), :error}], []},
              else: {[{row, :error}], []}
          end

        missing? = Enum.any?(agents, &(&1.state == :failed and &1.error_kind == "model_missing"))
        rows ++ advice_rows(entry, error, missing?, inner, state)

      errors ->
        for error <- Enum.take(errors, 3),
            do: {[{Draw.g(:failed, state) <> " " <> error, :error}], []}
    end
  end

  defp stopped_words(1, 1), do: "Its agent stopped on this error: "
  defp stopped_words(1, all), do: "1 of #{all} agents stopped on this error: "
  defp stopped_words(all, all), do: "All #{all} agents stopped on the same error: "
  defp stopped_words(failed, all), do: "#{failed} of #{all} agents stopped on the same error: "

  # The provider does not know the model: the setting that names it, and how
  # to start the run again. An error of the kind `model_missing` says itself to
  # retry; a run from before there was one has only the provider's words.
  defp advice_rows(entry, error, missing?, inner, state) do
    setting = if entry.kind == :workflow, do: "Workflow model", else: "Worker model"
    check = "Check #{setting} in Settings (F2)"

    text =
      cond do
        missing? ->
          check <> "."

        String.contains?(error, "unknown provider for model") ->
          "#{check}, then run #{command(entry.run)} again."

        true ->
          ""
      end

    if text == "",
      do: [],
      else: for(row <- Draw.wrap(text, inner, 2, state), do: {[{row, :text_muted}], []})
  end

  defp command(%{kind: :swarm}), do: "/swarm"

  defp command(%{title: title}) do
    case String.split(title, " ", parts: 2) do
      ["/" <> _ = command | _] -> command
      _ -> "it"
    end
  end

  # ---------------------------------------------------------------- helpers

  defp cells(segments, state), do: Enum.sum_by(segments, &Draw.cells(elem(&1, 0), state))

  defp key(id, state) do
    case Keymap.Bindings.keys_for(id, Keymap.overrides(state)) do
      [key | _] -> KeyLabel.label(key, state.capabilities.ascii?)
      [] -> ""
    end
  end
end
