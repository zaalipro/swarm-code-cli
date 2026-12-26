defmodule SwarmCodeCLI.UI.Projector.Workspace.Turns do
  @moduledoc """
  The rows of the main transcript: a conversation, not a log.

  The persisted daemon creates a turn's answer before the model steps and tool
  calls that produce it, and every model step is a `:thinking` item whose
  text is what that step said. Read in that order the reply sat above the
  work and every other row said "thinking". Here a run reads as it happened:

      ▐ Read mix.exs and list the files under lib/…             (the prompt, on a card)

      ✳ assistant  deepseek-v4.1-flash                17s · 19k tok
        I'll read the requested files first.            (what step 1 said)
        ✓ read   mix.exs                         94 lines     6ms
        ✓ list   lib                  ailogic/ ailogic_web/…   14ms

        ## Dependencies …                               (the rest of the answer)

  * The prompt is a card with an accent rail.
  * The lead's turn has one header row: its mark and name, the model, and on
    the right what it is doing now (`writing ▮`, `thinking ▮`, `running grep ▮`)
    or, once finished, how long it took and what it spent.
  * A model step shows the words it said, when those words are the start of the
    answer; otherwise it takes no row (its time is in the header) until it is
    selected or expanded.
  * Tool calls are one row each, no speaker: status mark, verb, target, and on
    the right the summary and duration. Edits show `+3 −1`.
  * The answer is the message minus what the steps already said, after the
    last item of the run, in markdown (lists, tables, code on a card).
  * A worker's items collapse into one lane line (`✦ worker-a ✓ 16s · 2 tools
    "…"`) that expands in place; agents with no item yet get a queued line.
  * A failed run ends in an error card with what to do next.
  * At `/logs minimal` a finished call that went well takes no row, and at
    `/logs medium` the calls under one message take one row that counts them.

  Every row belongs to exactly one item, so the height `ScrollMetrics` reports
  for an item is exactly the rows painted for it. Rows are specs (styled
  segments plus an optional fill) until they are visible; only the visible
  window becomes spans.
  """
  alias SwarmCodeCLI.UI.{MainView, ReadModel, SafeText, Theme, Width}
  alias SwarmCodeCLI.UI.DataSource.DTO
  alias SwarmCodeCLI.UI.Scene.{Block, Span}
  alias SwarmCodeCLI.UI.Projector.{Density, Markdown, RunFrame, RunRow, Support}
  alias SwarmCodeCLI.UI.Projector.Panel.{Draw, Model, Name}
  alias SwarmCodeCLI.UI.Projector.Panel.Glyph, as: PanelGlyph

  @margin 2
  @body 4
  # pass71 F2: an expanded row shows this many lines of what it has (5 hid most
  # of a 2 KB output behind a count that nothing opened).
  @preview 20
  @verb_cells 6
  @summary_cells 36
  @lanes [:agent_lane_1, :agent_lane_2, :agent_lane_3, :agent_lane_4, :agent_lane_5]
  @worker_roles [:worker, :sub, :judge]
  # Tool calls that have a row of their own at every level: they wrote a file,
  # or asked the user.
  @always_shown ~w(write_file edit_file edit_files move_file delete_file integrate_agent ask_user)
  @commands ~w(run_command bash shell)
  # What a count row counts, in its order.
  @counted [:read, :command, :code, :web, :page, :folder, :agent, :git, :other]
  @live [:queued, :running, :streaming, :retrying, :waiting_question, :waiting_approval, :paused]

  @doc "Cells before the first cell of a transcript row's mark (the selection rail sits in them)."
  def margin, do: @margin

  @doc "The column prose and tool rows start at."
  def body_column, do: @body

  # --- order and view ---------------------------------------------------------------

  @doc """
  Every transcript item in reading order: runs in the order their first item
  arrived, each run's items in the daemon's order (creation order), so text,
  tools and text read as they happened.
  """
  def order(state) do
    ids =
      case Map.get(state.read_model.order, :workspace, []) do
        [] -> state.read_model.transcript |> Map.keys() |> Enum.sort()
        ids -> ids
      end

    transcript = state.read_model.transcript

    {groups, runs} =
      Enum.reduce(with_watched(state, ids), {%{}, []}, fn id, {groups, runs} ->
        case Map.get(transcript, id) do
          %{run_id: run_id} ->
            runs = if Map.has_key?(groups, run_id), do: runs, else: [run_id | runs]
            {Map.update(groups, run_id, [id], &[id | &1]), runs}

          _ ->
            {groups, runs}
        end
      end)

    runs |> Enum.reverse() |> Enum.flat_map(&(groups |> Map.fetch!(&1) |> Enum.reverse()))
  end

  # Runs in frames: an opened run has a watch of its own. Its rows and those only the
  # conversation has of that run stand in time: both begin with the run's question and
  # answer, whatever steps they hold.
  defp with_watched(state, ids) do
    transcript = state.read_model.transcript

    with [first | _] = own <- Map.get(state.read_model.order, :inspector, []),
         %{key: {:run, _}, run: %{id: run_id}} <- MainView.opened(state),
         %{run_id: ^run_id} <- Map.get(transcript, first) do
      {mine, rest} = Enum.split_with(ids, &match?(%{run_id: ^run_id}, Map.get(transcript, &1)))

      (mine ++ own)
      |> Enum.uniq()
      |> Enum.sort_by(&created_sequence(transcript, &1))
      |> Enum.concat(rest)
    else
      _ -> ids
    end
  end

  defp created_sequence(transcript, id) do
    case Map.get(transcript, id) do
      %{created_sequence: sequence} -> sequence
      _ -> 0
    end
  end

  @doc """
  The runs the main view shows, in reading order: one run for a run
  destination, every run of the conversation that has not been replaced by a
  newer turn for a conversation destination, and an opened entry's own runs
  when it is not the assistant ("runs in frames").
  """
  def view_runs(state), do: view_runs(state, order(state))

  defp view_runs(state, ordered) do
    case state.destination do
      {:run, id} ->
        [id]

      {:conversation, conversation} ->
        case MainView.opened(state) do
          %{key: key, runs: runs} when key != :assistant -> Enum.map(runs, & &1.id)
          _ -> conversation_runs(state, conversation, ordered)
        end

      _ ->
        []
    end
  end

  defp conversation_runs(state, conversation, ordered) do
    transcript = state.read_model.transcript
    runs = state.read_model.runs

    ordered
    |> Enum.map(&Map.get(transcript, &1))
    |> Enum.filter(&(&1 && &1.conversation_id == conversation))
    |> Enum.map(& &1.run_id)
    |> Enum.concat(
      runs
      |> Map.values()
      |> Enum.filter(&(&1.conversation_id == conversation))
      |> Enum.sort_by(&{&1.created_sequence, &1.id})
      |> Enum.map(& &1.id)
    )
    |> Enum.uniq()
    |> Enum.reject(&match?(%{state: :superseded}, Map.get(runs, &1)))
  end

  @doc "The ids the main view shows, in reading order."
  def view_order(state) do
    ordered = order(state)
    view_order(state, ordered, view_runs(state, ordered))
  end

  defp view_order(state, ordered, runs) do
    rank = runs |> Enum.with_index() |> Map.new()
    transcript = state.read_model.transcript

    ordered
    |> Enum.filter(fn id ->
      case Map.get(transcript, id) do
        %{run_id: run_id} -> Map.has_key?(rank, run_id)
        _ -> false
      end
    end)
    |> Enum.with_index()
    |> Enum.sort_by(fn {id, index} ->
      {Map.fetch!(rank, Map.fetch!(transcript, id).run_id), index}
    end)
    |> Enum.map(&elem(&1, 0))
  end

  # --- the run context ----------------------------------------------------------------

  @doc """
  What laying out one run's items needs to know about the others: which item
  carries the header, which one the answer and the tail, what each step said,
  and how workers group.
  """
  def context(state, run_id) do
    marker = marker(state, fn -> view_order(state) end)
    context_for_items(state, run_id, run_items(state, run_id), marker)
  end

  defp run_items(state, run_id) do
    state
    |> order()
    |> Enum.flat_map(fn id ->
      case ReadModel.transcript_item(state.read_model, id) do
        %{run_id: ^run_id} = item -> [item]
        _ -> []
      end
    end)
  end

  # Runs in frames: in the opened assistant each other entry is one marker, on
  # the first of its items in view order: `items` says which item draws which
  # entry, `runs` whose items draw nothing else.
  defp marker(state, view_order) do
    runs = marker_runs(state)

    items =
      if runs == %{} do
        %{}
      else
        for(
          id <- view_order.(),
          entry = runs[Map.fetch!(state.read_model.transcript, id).run_id],
          do: {id, entry}
        )
        |> Enum.uniq_by(fn {_id, entry} -> entry.key end)
        |> Map.new()
      end

    %{runs: runs, items: items}
  end

  defp marker_runs(state) do
    if match?(%{key: :assistant}, MainView.opened(state)) do
      for entry <- MainView.entries(state),
          entry.key != :assistant,
          run <- entry.runs,
          into: %{},
          do: {run.id, entry}
    else
      %{}
    end
  end

  defp context_for_items(state, run_id, items, marker) do
    run = Map.get(state.read_model.runs, run_id)
    agents = state.read_model.agents
    worker? = &worker?(&1, agents)

    answer =
      Enum.find(items, &(&1.role == :assistant and &1.kind == :text and not worker?.(&1)))

    lead_work = Enum.reject(items, &(&1.role == :user or worker?.(&1)))

    # The header opens the turn right under the prompt, whichever item the
    # daemon created first: the answer in a chat turn, a worker's first call
    # when the lead's own items are still to come.
    header =
      Enum.find(items, &(&1.role != :user and &1.kind != :error)) ||
        answer || Enum.find(items, &(&1.role != :user))

    steps = Enum.filter(lead_work, &(&1.kind == :thinking))
    {step_texts, residual} = decompose(answer && answer.text, steps)

    # cli020 E10 (ux-live-6): a finished swarm's `swarm` report message (an
    # assistant item after the work) repeats the Lead's last words, which the
    # Lead's answer and its last step already show: drawn once.
    shown =
      [answer && answer.text | Map.values(step_texts)]
      |> Enum.filter(&is_binary/1)
      |> MapSet.new(&String.trim/1)
      |> MapSet.delete("")

    repeats =
      for item <- lead_work,
          item.role == :assistant and item.kind == :text,
          answer == nil or item.id != answer.id,
          MapSet.member?(shown, String.trim(item.text || "")),
          into: %{},
          do: {item.id, true}

    workers =
      items
      |> Enum.filter(worker?)
      |> Enum.group_by(& &1.agent_id)

    first_by_worker =
      items
      |> Enum.filter(worker?)
      |> Enum.reduce(%{}, fn item, acc -> Map.put_new(acc, item.agent_id, item.id) end)

    # pass72 G9 (QA Q10): a worker whose first item came after the swarm's
    # stop notice still draws its line above that notice, the Lead's block
    # closing after its last agent.
    {late, before_notice} = late_workers(items, first_by_worker)

    %{
      run: run,
      run_id: run_id,
      items: items,
      items_by_id: Map.new(items, &{&1.id, &1}),
      late: late,
      before_notice: before_notice,
      first_id: items |> List.first() |> then(&(&1 && &1.id)),
      last_id: items |> List.last() |> then(&(&1 && &1.id)),
      continues: continues(items),
      answer: answer,
      repeats: repeats,
      header_id: header && header.id,
      step_texts: step_texts,
      residual: residual,
      workers: workers,
      first_by_worker: first_by_worker,
      worker_ids: Map.new(first_by_worker, fn {agent, id} -> {id, agent} end),
      # pass 75 (8.1): the panel's views of the run's agents, once per card.
      views: views_for_run(state, run),
      marker: marker,
      lead_tools: Enum.filter(lead_work, &(&1.kind == :tool)),
      notices: notices(state, run, items),
      view_first?: false,
      pending?: false,
      tool_groups: %{},
      open_calls: %{}
    }
    |> with_tool_groups(state)
  end

  @doc """
  What the run's own agent has said, oldest first, as `%{at, text}`: the
  words the transcript shows, without the tool calls between them.
  """
  def messages(state, run_id) do
    ctx = context(state, run_id)
    lead = Enum.reject(ctx.items, &(&1.role == :user or worker_item?(&1, ctx)))

    said =
      for item <- lead,
          text = spoken(item, ctx),
          String.trim(text) != "",
          do: %{at: said_at(item), text: text}

    # The answer's own words follow the work, though its item is older.
    case ctx.answer && String.trim(ctx.residual) do
      text when text in [nil, ""] -> said
      text -> said ++ [%{at: lead |> List.last() |> said_at(), text: text}]
    end
  end

  defp spoken(%{id: id}, %{answer: %{id: id}}), do: nil
  defp spoken(%{kind: :thinking, id: id}, ctx), do: Map.get(ctx.step_texts, id)

  defp spoken(%{kind: :text, role: :assistant} = item, ctx),
    do: if(not Map.has_key?(ctx.repeats, item.id), do: item.text)

  defp spoken(_item, _ctx), do: nil

  defp said_at(%{at: at}) when is_integer(at) and at > 0, do: at
  defp said_at(_item), do: nil

  # --- a run drawn agent by agent ("runs in frames") ----------------------------------

  @doc """
  The items of `run_id` in reading order: those of no sub-agent, and each
  sub-agent's by its id.
  """
  def split_items(state, run_id) do
    {theirs, own} =
      state |> run_items(run_id) |> Enum.split_with(&worker?(&1, state.read_model.agents))

    {own, Enum.group_by(theirs, & &1.agent_id)}
  end

  @doc """
  The context of a run's `own` items (`split_items/2`) for `own_rows/4`: its
  sub-agents are drawn elsewhere, and a message it got later went to `name`.
  """
  def own_context(state, run_id, own, name) do
    state
    |> context_for_items(run_id, own, %{runs: %{}, items: %{}})
    |> Map.put(:frames, name)
    |> lead_words()
    |> with_tool_groups(state)
  end

  # A chat turn's answer has the words of all its steps, which `decompose/2`
  # finds in it. A swarm's lead has an item with its last words alone, and with
  # none while it works: its steps say their own, but for the last one when that
  # is the report, and the swarm's own message, the report again, says nothing.
  defp lead_words(%{run: %{kind: :chat}} = ctx), do: ctx

  defp lead_words(ctx) do
    report = String.trim((ctx.answer && ctx.answer.text) || "")
    steps = Enum.filter(ctx.items, &(&1.kind == :thinking and words?(&1)))
    last = List.last(steps)
    steps = if last && repeats_start?(report, last.text), do: Enum.drop(steps, -1), else: steps

    again =
      for %{kind: :system, text: text, id: id} <- ctx.items,
          report != "" and String.trim(text) == report,
          into: %{},
          do: {id, true}

    %{
      ctx
      | step_texts: Map.new(steps, &{&1.id, String.trim(&1.text)}),
        residual: report,
        repeats: Map.merge(ctx.repeats, again)
    }
  end

  @doc """
  The rows of `items`, some of the run's own, as the transcript has them, but
  for its end: that is `footer_rows/3`, for after its agents.
  """
  def own_rows(items, ctx, state, width),
    do: Enum.flat_map(items, &item_rows(&1, ctx, state, width))

  @doc "What was asked, as a message row, when the message itself is not loaded."
  def request_rows(text, at, state, width) do
    item = %DTO.TranscriptItem{id: "request", role: :user, state: :done, text: text, at: at || 0}
    user_rows(item, %{first_id: item.id, last_id: item.id, view_first?: true}, state, width)
  end

  @doc """
  One sub-agent's `items` from the first column on: what it said, its tool
  calls and, last, its report. How much of the calls shows is decided here.
  """
  def agent_rows(state, items, width) do
    {reports, steps} = Enum.split_with(items, &(&1.kind == :text))
    report = Enum.find(reports, &words?/1)
    last = steps |> Enum.filter(&words?/1) |> List.last()

    # Its last step's words are its report.
    repeated = if report && last && repeats_start?(report.text, last.text), do: last.id

    steps = Enum.reject(steps, &(&1.id == repeated))
    counts = tool_groups(steps, state, &words?/1)

    rows =
      Enum.flat_map(steps, fn
        %{kind: :tool} = item ->
          call_rows(item, counts, state, width, 0)

        item ->
          if words?(item),
            do: prose_rows(item.text, state, width, 0) ++ rest_rows(item, 0, state),
            else: []
      end)

    closing =
      if report,
        do:
          report_rows(report.text, agent(report, state), state, width, 0) ++
            rest_rows(report, 0, state),
        else: []

    if rows == [] or closing == [], do: rows ++ closing, else: rows ++ [blank() | closing]
  end

  @doc """
  Whether a sub-agent's item is words it said: a step with an answer, or its
  report, which until it is done holds what the engine notes.
  """
  def words?(%{kind: :thinking, thought: thought?, text: text}),
    do: not thought? and String.trim(text) != ""

  def words?(%{kind: :text, state: state, text: text}),
    do: state == :done and String.trim(text) != ""

  def words?(_item), do: false

  defp repeats_start?(report, words),
    do: report |> String.trim() |> String.starts_with?(String.trim(words))

  @doc "What stands where rows are still on their way."
  def loading_text(state), do: "loading" <> ellipsis(state)

  @doc "One of the rows above as spans, in `width - 1` cells or fewer."
  def render_spans(row, width, state), do: render(row, width, state, false)

  # pass73 T7: every change of the approval policy prints a notice in the
  # transcript ("Approvals: auto → full access", K's `policy_notices`), after
  # the item that was the newest when it happened: in the run that had
  # started last by then, its last item not newer than the change.
  defp notices(state, run, items) do
    case {Map.get(state, :policy_notices, []), run} do
      {[_ | _] = all, %{conversation_id: conversation}} when items != [] ->
        runs =
          state.read_model.runs
          |> Map.values()
          |> Enum.filter(&(&1.conversation_id == conversation))

        all
        |> Enum.filter(&(Map.get(&1, :conversation_id) == conversation))
        |> Enum.filter(fn notice -> current_run(runs, notice.at) == run.id end)
        |> Enum.reduce(%{}, fn notice, acc ->
          anchor =
            items
            |> Enum.filter(&(is_integer(&1.at) and &1.at <= notice.at))
            |> List.last()
            |> Kernel.||(List.last(items))

          Map.update(acc, anchor.id, [notice], &(&1 ++ [notice]))
        end)
        |> Map.new(fn {id, list} -> {id, Enum.sort_by(list, & &1.at)} end)

      _ ->
        %{}
    end
  end

  defp current_run(runs, at) when is_integer(at) do
    runs
    |> Enum.filter(&((Map.get(&1, :started_at) || 0) <= at))
    |> Enum.max_by(&{Map.get(&1, :started_at) || 0, &1.created_sequence, &1.id}, fn -> nil end)
    |> then(&(&1 && &1.id))
  end

  defp current_run(_runs, _at), do: nil

  @doc """
  The run whose block the pending sends close (pass73 T3/T8): the live chat
  turn of the conversation in view, else the last run shown. A run that is
  only a marker has no block, and nor has another entry than the assistant.
  """
  def pending_run(state, runs) do
    case MainView.opened(state) do
      %{key: key} when key != :assistant ->
        nil

      _ ->
        markers = marker_runs(state)
        runs = Enum.reject(runs, &is_map_key(markers, &1))

        live =
          runs
          |> Enum.map(&Map.get(state.read_model.runs, &1))
          |> Enum.filter(&match?(%{kind: :chat, state: s} when s in @live, &1))
          |> List.last()

        (live && live.id) || List.last(runs)
    end
  end

  defp late_workers(items, first_by_worker) do
    case Enum.find_index(items, &stop_said?/1) do
      nil ->
        {MapSet.new(), %{}}

      index ->
        notice = Enum.at(items, index)
        firsts = MapSet.new(Map.values(first_by_worker))

        late =
          items
          |> Enum.drop(index + 1)
          |> Enum.map(& &1.id)
          |> Enum.filter(&MapSet.member?(firsts, &1))

        {MapSet.new(late), if(late == [], do: %{}, else: %{notice.id => late})}
    end
  end

  defp worker?(%{agent_id: id}, agents) when is_binary(id) do
    case Map.get(agents, id) do
      %{role: role} -> role in @worker_roles
      _ -> false
    end
  end

  defp worker?(_item, _agents), do: false

  # The answer is the message; each step's text is what that step said, and a
  # model's message is those texts one after another. When the message starts
  # with them in order, each step shows its own words above its tool calls
  # and the answer keeps only what follows. Otherwise the steps stay folded
  # and the answer is shown whole: nothing is ever said twice or dropped.
  defp decompose(nil, _steps), do: {%{}, ""}
  defp decompose(text, []), do: {%{}, text}

  defp decompose(text, steps) do
    Enum.reduce_while(steps, {%{}, text}, fn step, {shown, rest} ->
      said = String.trim(step.text || "")
      rest = String.trim_leading(rest)

      cond do
        said == "" ->
          {:cont, {shown, rest}}

        # pass73 finisher (live check): a step whose words the daemon cut to
        # its 2 KB preview (`detail_ref`) is the answer's own beginning, cut
        # mid-word. Taking it off the answer split a compaction summary at
        # byte 2048 ("5. `li", a blank row, then "b/ailogic…" with its code
        # spans turned inside out); the answer keeps its words whole.
        Map.get(step, :detail_ref) != nil and String.starts_with?(rest, said) ->
          {:halt, {shown, rest}}

        String.starts_with?(rest, said) ->
          {:cont, {Map.put(shown, step.id, said), cut(rest, said)}}

        # pass72 G9 (QA Q10): the answer streams behind its newest step, so
        # an answer that is the start of a step's words is that step still
        # being written, not a mismatch that folds every step to the end.
        rest != "" and String.starts_with?(said, rest) ->
          {:halt, {Map.put(shown, step.id, said), ""}}

        # A step the answer does not start with keeps the steps before it in
        # place; the answer shows the rest whole, so nothing is dropped.
        map_size(shown) > 0 ->
          {:halt, {shown, rest}}

        true ->
          {:halt, {%{}, text}}
      end
    end)
  end

  defp cut(rest, said), do: binary_part(rest, byte_size(said), byte_size(rest) - byte_size(said))

  # --- rows of one item ------------------------------------------------------------------

  @doc "Row specs of item `id` for a `width`-cell transcript (see the moduledoc)."
  def rows(state, ctx, id, width) do
    width = max(8, min(width, 500))

    item =
      case Map.fetch(ctx, :items_by_id) do
        {:ok, map} -> Map.get(map, id)
        :error -> Enum.find(ctx.items, &(&1.id == id))
      end

    case item do
      nil -> []
      item -> item_rows(item, ctx, state, width)
    end
  end

  @doc "The height `ScrollMetrics` reports for item `id`: exactly the rows painted."
  def height(state, width, id), do: height_fun(state, width).(id)

  @doc """
  A reusable item-height function for one transcript snapshot at `width`.
  Precomputes run contexts once in O(N) instead of rebuilding them per item,
  so scrolling and select-mode stepping stay smooth on large sessions.
  """
  def height_fun(state, width) do
    width = max(8, min(width, 500))
    transcript = state.read_model.transcript
    ordered = order(state)
    runs = view_runs(state, ordered)
    first_run = List.first(runs)
    pending = pending_run(state, runs)
    items_by_run = group_items_by_run(ordered, transcript)
    marker = marker(state, fn -> view_order(state, ordered, runs) end)

    allowed_runs =
      if runs == [],
        do: Map.keys(items_by_run),
        else: runs

    ctxs =
      Map.new(allowed_runs, fn run_id ->
        items = Map.get(items_by_run, run_id, [])

        ctx = %{
          context_for_items(state, run_id, items, marker)
          | view_first?: first_run == run_id,
            pending?: run_id == pending
        }

        {run_id, ctx}
      end)

    fn id ->
      case Map.get(transcript, id) do
        nil ->
          1

        %{run_id: run_id} ->
          case Map.fetch(ctxs, run_id) do
            {:ok, ctx} -> length(rows(state, ctx, id, width))
            :error -> 0
          end
      end
    end
  end

  defp group_items_by_run(ordered, transcript) do
    ordered
    |> Enum.reduce(%{}, fn id, acc ->
      case Map.get(transcript, id) do
        %{run_id: run_id} = item -> Map.update(acc, run_id, [item], &[item | &1])
        _ -> acc
      end
    end)
    |> Map.new(fn {run_id, rev} -> {run_id, Enum.reverse(rev)} end)
  end

  # Runs in frames: a run of another entry is that entry's marker and nothing
  # else, but for what happened to the conversation meanwhile.
  defp item_rows(%{id: id, run_id: run}, %{marker: %{runs: runs} = marker} = ctx, state, width)
       when is_map_key(runs, run) do
    rows = if entry = marker.items[id], do: marker_rows(entry, state, width), else: []
    rows ++ notice_rows(Map.get(ctx.notices, id, []), state)
  end

  # cli020 E15 (decision 4c, C15): a `!command` the user ran stands alone:
  # no turn header, no answer, its own block.
  defp item_rows(%{kind: :shell} = item, _ctx, state, width),
    do: [blank() | shell_rows(item, state, width)]

  defp item_rows(item, ctx, state, width) do
    late = Map.get(ctx, :late, MapSet.new())

    own =
      cond do
        item.role == :user ->
          user_rows(item, ctx, state, width)

        MapSet.member?(late, item.id) ->
          []

        Map.has_key?(ctx.worker_ids, item.id) ->
          lane_rows(item, ctx, state, width)

        worker_item?(item, ctx) ->
          worker_detail_rows(item, ctx, state, width)

        true ->
          Enum.flat_map(
            Map.get(Map.get(ctx, :before_notice, %{}), item.id, []),
            &lane_rows(Enum.find(ctx.items, fn i -> i.id == &1 end), ctx, state, width)
          ) ++ lead_rows(item, ctx, state, width)
      end

    header = if item.id == ctx.header_id, do: header_rows(ctx, state, width), else: []

    tail =
      if item.id == ctx.last_id,
        do:
          tail_rows(ctx, state, width) ++
            if(Map.get(ctx, :pending?, false), do: pending_rows(ctx, state, width), else: []),
        else: []

    notices = notice_rows(Map.get(Map.get(ctx, :notices, %{}), item.id, []), state)

    # The header opens the lead's turn, so it comes before the item's own
    # rows; the answer and the footer close the run after the last item.
    if item.role == :user,
      do: own ++ header ++ tail ++ notices,
      else: header ++ own ++ tail ++ notices
  end

  #   ⋔ Swarm 2  compare three queue libraries  ✓ done  4m 40s
  defp marker_rows(entry, state, width) do
    policy = state.capabilities.ambiguous_width
    {word, role} = MainView.word(entry, state)
    ms = MainView.elapsed(entry, state)

    name = [
      {"  ", :plain},
      {entry.mark <> " " <> entry.name, {:role, {:tone, entry.role, :full}, [:bold]}}
    ]

    ending = [
      {"  " <> word, {:role, role, []}},
      {if(ms, do: "  " <> String.trim(RunFrame.time_text(ms)), else: ""), :faint}
    ]

    # The request gives way to how it ended; one cell of it says nothing.
    room = width - 3 - Markdown.segments_cells(name ++ ending, policy)

    request =
      if room > 1, do: [{"  " <> Draw.elide(entry.request, room, state), :muted}], else: []

    [blank(), spec(name ++ request ++ ending, nil)]
  end

  defp repeats?(summary, target) when is_binary(summary) and is_binary(target) do
    head = summary |> String.trim() |> String.trim_trailing("…") |> String.trim()
    head != "" and String.starts_with?(String.trim(target), head)
  end

  defp repeats?(_summary, _target), do: false

  defp worker_item?(item, ctx),
    do: is_binary(item.agent_id) and Map.has_key?(ctx.first_by_worker, item.agent_id)

  # --- a shell command ----------------------------------------------------------------

  #     $ mix test --failed                                   exit 1
  #       1 test, 1 failure
  #       …
  # The text is the command, then its output (the persisted message is
  # `"$ cmd\noutput\n[exit N]"`, C15); the item's `exit` wins over the
  # trailer. Running, it says `running… ▮`.
  defp shell_rows(item, state, width) do
    {command, output, trailer} = shell_parts(item.text || "")
    exit = if Map.has_key?(item, :exit) and item.exit != nil, do: item.exit, else: trailer

    status =
      cond do
        exit in [:stopped, "stopped"] or item.state == :stopped ->
          [{"stopped", {:role, :warning, []}}]

        is_integer(exit) and exit == 0 ->
          [{"exit 0", :muted}]

        is_integer(exit) ->
          [{"exit #{exit}", {:role, :error, []}}]

        item.state in [:running, :streaming, :queued] ->
          caret = SafeText.value(Support.glyph(:caret, state))
          [{"running#{ellipsis(state)} " <> caret, {:role, :accent, []}}]

        item.state == :failed ->
          [{"failed", {:role, :error, []}}]

        true ->
          []
      end

    head =
      spec(
        [
          {String.duplicate(" ", @body), :plain},
          {"$ ", {:role, :accent, [:bold]}},
          {admitted(command, state), :text},
          {:right, status}
        ],
        nil
      )

    [head | preview(output, :muted, state, width, @body + 2, item.detail_ref)]
  end

  @doc "A `!` command and the first `output` rows of what it printed, one block a row."
  def shell_blocks(item, output, state, width) do
    [blank() | shell_rows(item, state, width)]
    |> Enum.take(output + 2)
    |> Enum.map(&%Block.RichText{spans: render(&1, width, state, false)})
  end

  defp shell_parts(text) do
    {command, rest} =
      case String.split(text, ["\r\n", "\n"]) do
        ["$ " <> command | rest] -> {command, rest}
        [command | rest] -> {command, rest}
      end

    case List.last(rest) do
      "[exit " <> tail ->
        code =
          case tail |> String.trim_trailing("]") |> Integer.parse() do
            {n, ""} -> n
            _ -> if String.starts_with?(tail, "stopped"), do: :stopped, else: nil
          end

        {command, rest |> Enum.drop(-1) |> Enum.join("\n"), code}

      _ ->
        {command, Enum.join(rest, "\n"), nil}
    end
  end

  # --- the prompt -------------------------------------------------------------------------

  defp user_rows(item, ctx, state, width) do
    policy = state.capabilities.ambiguous_width
    inner = max(1, width - @body - 1)
    text = admitted(item.text, state)

    lines =
      text
      |> String.split(["\r\n", "\n"])
      |> Enum.flat_map(&prompt_lines(&1, inner, policy))
      |> then(&if(&1 == [], do: [""], else: &1))

    rail = rail_glyph(state)
    card = if item.state == :superseded, do: :text_muted, else: :text

    time =
      if is_integer(item.at) and item.at > 0, do: clock(item.at), else: nil

    # pass73 T5: "workflow" as the composer showed it, highlighted.
    pieces = keyword_lines(text, lines, card)

    rows =
      lines
      |> Enum.zip(pieces)
      |> Enum.with_index()
      |> Enum.map(fn {{line, pieces}, index} ->
        segs = [{"  ", :plain}, {rail, :user_rail}, {" ", :text} | pieces]

        segs =
          if (index == 0 and time) &&
               Width.cells(line, policy) + Width.cells(time, policy) + 2 <= inner,
             do: segs ++ [{:right, [{time, :faint}]}],
             else: segs

        spec(segs, {@margin, :user_card})
      end)

    # One blank row before every run but the first one on screen. pass73 T3:
    # a message inside a run (a steer) stands apart from the work around it,
    # a blank row above and one below unless it ends the run.
    lead = if item.id == ctx.first_id and ctx.view_first?, do: [], else: [blank()]

    trail = if item.id in [ctx.first_id, ctx.last_id], do: [], else: [blank()]

    lead ++ rows ++ steer_rows(item, ctx, state) ++ trail ++ continued_rows(item, ctx, state)
  end

  # pass73 G2 (QA Q2-10): the rows a run adds after a message it took in (a
  # steer) sat under that message with no name while other turns ran; one
  # line says whose they are. Only where the run's own work follows.
  defp continued_rows(item, ctx, state) do
    if item.id in [ctx.first_id, ctx.last_id] or
         not MapSet.member?(Map.get(ctx, :continues, MapSet.new()), item.id) or
         not steered?(item, state) do
      []
    else
      kind = RunRow.theme_kind((ctx.run && ctx.run.kind) || :chat)
      {_letter, kind_role} = Theme.run_kind(kind)
      mark = SafeText.value(Support.glyph(Theme.run_mark(kind), state))

      [
        spec(
          [
            {"  ", :plain},
            {mark, {:role, kind_role, [:bold]}},
            {" ", :text},
            {speaker(ctx, state), {:role, kind_role, [:bold]}},
            {" continued", :faint}
          ],
          nil
        )
      ]
    end
  end

  # pass73 T5: the keyword spans of the message (K's `WorkflowKeyword`),
  # and for a message that went as `/create-workflow` the command itself,
  # cut into each wrapped line: `[{piece, style}]` per line.
  @create_workflow "/create-workflow"

  defp keyword_lines(text, lines, card) do
    spans = keyword_spans(text)

    if spans == [] do
      Enum.map(lines, &[{&1, card}])
    else
      {pieces, _} =
        Enum.map_reduce(lines, 0, fn line, cursor ->
          case line != "" && :binary.match(text, line, scope: {cursor, byte_size(text) - cursor}) do
            {at, length} -> {cut_spans(line, at, spans, card), at + length}
            _ -> {[{line, card}], cursor}
          end
        end)

      pieces
    end
  end

  defp keyword_spans(text) do
    case text do
      @create_workflow <> " " <> rest ->
        offset = byte_size(@create_workflow) + 1

        [{0, byte_size(@create_workflow)}] ++
          Enum.map(SwarmCodeCLI.UI.WorkflowKeyword.spans(rest), fn {at, n} -> {at + offset, n} end)

      _ ->
        SwarmCodeCLI.UI.WorkflowKeyword.spans(text)
    end
  end

  # `line` sits at byte `at` of the message; the spans that fall in it are
  # the keyword's style, the rest the card's.
  defp cut_spans(line, at, spans, card) do
    stop = at + byte_size(line)

    {pieces, cursor} =
      spans
      |> Enum.filter(fn {from, n} -> from < stop and from + n > at end)
      |> Enum.reduce({[], at}, fn {from, n}, {acc, cursor} ->
        from = max(from, cursor)
        to = min(from + n, stop)
        before = binary_part(line, cursor - at, from - cursor)
        word = binary_part(line, from - at, to - from)
        {[{word, {:role, :run_workflow, [:bold]}}, {before, card} | acc], to}
      end)

    rest = binary_part(line, cursor - at, stop - cursor)

    [{rest, card} | pieces]
    |> Enum.reverse()
    |> Enum.reject(fn {piece, _} -> piece == "" end)
  end

  # pass73 T3/T8: a message the running turn took in (S's `target_kind:
  # :steer`, or K's delivery marked `:steered` until that arrives) says so
  # under itself. In an opened swarm it names the swarm: its lead reads it.
  defp steered_rows(item, ctx, state) do
    if steered?(item, state),
      do: [under(arrow(state) <> " " <> (ctx[:frames] || "to the running turn"))],
      else: []
  end

  # A line under a message that says where it went.
  defp under(words), do: spec([{String.duplicate(" ", @body + 2), :plain}, {words, :faint}], nil)

  defp steered?(%{run_id: run, text: text} = item, state) when is_binary(text) do
    trimmed = String.trim(text)

    Map.get(item, :target_kind) == :steer or
      Enum.any?(
        Map.get(state, :deliveries, []),
        &(Map.get(&1, :status) == :steered and Map.get(&1, :run_id) == run and
            String.trim(Map.get(&1, :text) || "") == trimmed)
      )
  end

  defp steered?(_item, _state), do: false

  # The user messages of a run that the run's own items follow (pass73 G2).
  defp continues(items) do
    items
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.flat_map(fn
      [%{role: :user, id: id}, %{role: role}] when role != :user -> [id]
      _ -> []
    end)
    |> MapSet.new()
  end

  defp arrow(%{capabilities: %{ascii?: true}}), do: "->"

  defp arrow(state) do
    if Width.cells("→", state.capabilities.ambiguous_width) == 1, do: "→", else: "›"
  end

  # pass73 T3/T8: what was sent while the turn runs and has not started yet,
  # after the live turn: S's `queued_texts` (the daemon's queue, oldest
  # first), else K's deliveries still `:queued`; and a send still on its way.
  defp pending_rows(ctx, state, width) do
    live? = is_map(ctx.run) and ctx.run.state in @live
    pending_rows(ctx.run && ctx.run.conversation_id, live?, state, width)
  end

  defp pending_rows(conversation, live?, state, width) do
    deliveries = Map.get(state, :deliveries, []) |> Enum.reverse()
    queued = queued_texts(state, conversation)
    mine = Enum.filter(deliveries, &(Map.get(&1, :conversation_id) == conversation))

    # fix round U8: a queued message whose text is already in the transcript
    # has left the queue (it started), so its "queued" row goes with it.
    # cli020 qa2 (U8): without the daemon's queue (a run view) the fallback
    # rows mean "sends after the running turn", so they need a running turn;
    # under a run that ended they were drained or dropped long ago.
    queued =
      case queued do
        nil when not live? ->
          []

        nil ->
          for d <- mine,
              Map.get(d, :status) == :queued,
              text = Map.get(d, :text) || "",
              not sent?(state, conversation, String.trim(text), Map.get(d, :at)),
              do: text

        texts ->
          texts
      end

    sending =
      for d <- mine,
          Map.get(d, :status) == :sending,
          text = String.trim(Map.get(d, :text) || ""),
          text != "",
          not sent?(state, conversation, text, Map.get(d, :at)),
          do: text

    rows =
      Enum.flat_map(
        queued,
        &pending_card(&1, "queued · sends after the running turn", state, width)
      ) ++
        Enum.flat_map(sending, &pending_card(&1, "sending…", state, width))

    if rows == [], do: [], else: [blank() | rows]
  end

  @doc """
  The same rows for a conversation that has no transcript to close with them
  yet ("runs in frames"), one block a row.
  """
  def pending_blocks(%{destination: {:conversation, id}} = state, width),
    do:
      id
      |> pending_rows(false, state, width)
      |> Enum.map(&%Block.RichText{spans: render(&1, width, state, false)})

  # fix round U8: the snapshot's queue is the queue of ITS conversation; in a
  # view of a run of another conversation it says nothing (the sends of this
  # one are the fallback), so a drained queue's rows cannot linger there.
  defp queued_texts(state, conversation) do
    snapshot = Map.get(state.read_model.snapshots, :workspace)
    owner = snapshot && Map.get(snapshot, :conversation_id)

    case snapshot && Map.get(snapshot, :queued_texts) do
      texts when is_list(texts) and (is_nil(conversation) or owner == conversation) ->
        Enum.filter(texts, &is_binary/1)

      _ ->
        nil
    end
  end

  # A send whose message is already in the transcript is no longer pending.
  defp sent?(state, conversation, text, at) do
    Enum.any?(state.read_model.transcript, fn {_, item} ->
      item.role == :user and item.conversation_id == conversation and
        String.trim(item.text || "") in [text, @create_workflow <> " " <> text] and
        (not is_integer(at) or not is_integer(item.at) or item.at >= at - 60_000)
    end)
  end

  defp pending_card(text, mark, state, width) do
    policy = state.capabilities.ambiguous_width
    inner = max(1, width - @body - 1)
    line = text |> admitted(state) |> SwarmCodeCLI.UI.Projector.Panel.Model.flat()

    line =
      if Width.cells(line, policy) > inner, do: Width.elide(line, inner, :end, policy), else: line

    [
      spec(
        [{"  ", :plain}, {rail_glyph(state), :faint}, {" ", :text}, {line, :muted}],
        {@margin, :user_card}
      ),
      spec([{String.duplicate(" ", @body + 2), :plain}, {mark, :faint}], nil)
    ]
  end

  # pass73 T7: "Approvals: auto → full access", one row each.
  defp notice_rows([], _state), do: []

  defp notice_rows(notices, state) do
    for notice <- notices do
      to = mode_words(Map.get(notice, :to))

      words =
        case Map.get(notice, :from) do
          nil ->
            [{"Approvals: ", :muted}, {to, :strong}]

          from ->
            [
              {"Approvals: ", :muted},
              {mode_words(from), :muted},
              {" " <> arrow(state) <> " ", :faint},
              {to, :strong}
            ]
        end

      spec([{String.duplicate(" ", @body), :plain} | words], nil)
    end
  end

  defp mode_words(:read_only), do: "read-only"
  defp mode_words(:auto), do: "auto"
  defp mode_words(:full_access), do: "full access"
  defp mode_words(other) when is_binary(other), do: other
  defp mode_words(_), do: "unknown"

  # pass72 G11 (QA Q12): a steer sent from the agent overlay says whom it
  # went to, under the message. Runs in frames: one to the run's lead names the
  # run, and nothing more: the lead reads it later, not in the running turn.
  defp steer_rows(%{run_id: run, text: text} = item, ctx, state) when is_binary(text) do
    trimmed = String.trim(text)

    case Enum.find(Map.get(state, :steers, []), &match?({^run, ^trimmed, _, _}, &1)) do
      {_, _, node, name} ->
        case led_entry(state, run, node) do
          nil ->
            # pass73 T10: by the agent's one name, as the panel says it.
            name = Name.for_node(state, run, node, name) || name
            [under("steered to " <> name) | steered_rows(item, ctx, state)]

          %{name: name} ->
            [under(arrow(state) <> " " <> name)]
        end

      nil ->
        steered_rows(item, ctx, state)
    end
  end

  defp steer_rows(_item, _ctx, _state), do: []

  # With many entries: the entry whose lead `node` is.
  defp led_entry(state, run, node) do
    if MainView.many?(state) and
         match?([%{id: ^node} | _], SwarmCodeCLI.UI.Reducer.Hint.agents(state, run)),
       do: MainView.entry_of(state, run)
  end

  # A blank line in the prompt stays a blank row, and a wrapped continuation
  # starts at the card's left edge rather than on the space it broke at.
  defp prompt_lines("", _inner, _policy), do: [""]

  defp prompt_lines(line, inner, policy) do
    case SwarmCodeCLI.UI.Prose.wrap(line, inner, policy) do
      [first | rest] -> [first | Enum.map(rest, &String.trim_leading(&1, " "))]
      [] -> [""]
    end
  end

  # --- the lead's turn -----------------------------------------------------------------------

  defp header_rows(ctx, state, _width) do
    run = ctx.run
    kind = RunRow.theme_kind((run && run.kind) || :chat)
    {_letter, kind_role} = Theme.run_kind(kind)
    mark = SafeText.value(Support.glyph(Theme.run_mark(kind), state))

    name = speaker(ctx, state)

    model = run && present(run.model)

    left =
      [
        {"  ", :plain},
        {mark, {:role, kind_role, [:bold]}},
        {" ", :text},
        {name, {:role, kind_role, [:bold]}}
      ] ++
        if(model, do: [{"  " <> model, :faint}], else: [])

    right = header_state(ctx, state)

    # Runs in frames: among the markers of other runs a turn without a prompt
    # starts with a blank row too, as one with a prompt does.
    apart? = ctx.marker.runs != %{} and not ctx.view_first?
    blank_before = if ctx.header_id != ctx.first_id or apart?, do: [blank()], else: []
    blank_before ++ [spec(left ++ [{:right, right}], nil)]
  end

  # pass73 T10: the turn is spoken by its agent under its one name
  # (`Panel.Name`): "Lead", or a chat turn's role label ("Workflow author"
  # for a `/create-workflow` turn, where it used to say "assistant").
  defp speaker(ctx, state) do
    answering =
      case ctx.answer && agent(ctx.answer, state) do
        %{role: role} = agent when role in [:lead, :assistant] -> agent
        _ -> nil
      end

    lead =
      answering ||
        state.read_model.agents
        |> Map.values()
        |> Enum.find(&(&1.run_id == ctx.run_id and &1.role in [:lead, :assistant]))

    cond do
      lead ->
        Name.of(state, lead)

      # With no agent the turn is spoken by what it is, capitalised like
      # every other role label ("Workflow", as "Planner"; QA Q1-11).
      (kind = ctx.run && ctx.run.kind) in [:consensus, :research, :workflow, :goal, :ultra] ->
        kind |> Atom.to_string() |> String.capitalize()

      true ->
        Name.role_label(%{}, ctx.run)
    end
  end

  # What the turn is doing now, or what it came to.
  defp header_state(ctx, state) do
    run = ctx.run
    caret = SafeText.value(Support.glyph(:caret, state))

    cond do
      run == nil ->
        []

      run.state in [:waiting_approval, :waiting_question] ->
        [{"waiting for you", {:role, :warning, [:bold]}}]

      run.state in [:running, :streaming, :retrying, :queued] ->
        # cli020 E12 (ux-live-3, ux-live-23): a retry says which attempt and
        # why (C5's `retry_detail`, "retrying 2/5 · HTTP 500"); `writing`
        # from the answer's first words, even while its newest step holds
        # the same words (the residual is then empty).
        retry = retry_words(run)

        doing =
          cond do
            tool = Enum.find(ctx.lead_tools, &(&1.state in [:running, :streaming])) ->
              "running " <> verb(tool.tool || %DTO.ToolCall{})

            retry != nil ->
              retry

            # cli020 qa: a saved session's answer item takes its run's
            # state (`running`), a live session's says `streaming`.
            ctx.answer != nil and ctx.answer.state in [:streaming, :running] and
                String.trim(ctx.answer.text || "") != "" ->
              "writing"

            run.state == :retrying ->
              "retrying"

            run.state == :queued ->
              "queued"

            true ->
              "thinking"
          end

        [{doing <> " " <> caret, {:role, :accent, []}}] ++ spend(run, state, true)

      run.state == :paused ->
        [{"paused", {:role, :warning, []}}] ++ spend(run, state, true)

      run.state == :failed ->
        [{"failed", {:role, :error, [:bold]}}] ++ stop_chip(run) ++ spend(run, state, true)

      run.state in [:stopped, :interrupted] ->
        [{Atom.to_string(run.state), :muted}] ++ stop_chip(run) ++ spend(run, state, true)

      true ->
        case stop_chip(run) do
          [] -> spend(run, state, false)
          chip -> tl_space(chip) ++ spend(run, state, true)
        end
    end
  end

  @doc """
  `retrying 2/5 · HTTP 500` while the run retries, `waiting for the network ·
  29m left` while its call waits, or nil.
  """
  def retry_words(run) do
    case Map.get(run, :retry_detail) do
      "retrying" <> _ = detail -> detail
      "waiting " <> _ = detail -> detail
      detail when is_binary(detail) and detail != "" -> "retrying " <> detail
      _ -> nil
    end
  end

  # Why a turn ended, when that is news: "turn limit", "rate limit". A turn
  # that simply finished says nothing more than its time.
  @quiet_stops ["", "done", "completed", "complete", "finished", "end turn", "end_turn", "stop"]

  defp stop_chip(run) do
    case stop_label(run) do
      nil -> []
      label -> [{"  " <> label, {:role, :warning, []}}]
    end
  end

  @doc "Why the run ended, when that is news, or nil."
  def stop_label(run) do
    label = Map.get(run, :stop_label)

    if is_binary(label) and String.downcase(String.trim(label)) not in @quiet_stops and
         String.downcase(label) != Atom.to_string(run.state),
       do: label
  end

  defp tl_space([{"  " <> text, style} | rest]), do: [{text, style} | rest]
  defp tl_space(chip), do: chip

  defp spend(run, state, leading?) do
    tokens = (run.tokens_in || 0) + (run.tokens_out || 0)

    parts =
      [elapsed(run, state), if(tokens > 0, do: compact(tokens) <> " tok")]
      |> Enum.reject(&is_nil/1)

    case parts do
      [] -> []
      parts -> [{if(leading?, do: "  ", else: "") <> Enum.join(parts, " · "), :faint}]
    end
  end

  defp elapsed(%{started_at: started, finished_at: finished}, _state)
       when is_integer(started) and is_integer(finished) and finished >= started,
       do: duration_text(finished - started)

  defp elapsed(%{started_at: started, state: state}, %{now: now})
       when is_integer(started) and started > 0 and is_integer(now) and now > started and
              state in @live,
       do: duration_text(now - started)

  defp elapsed(_, _), do: nil

  defp lead_rows(%{kind: :thinking} = item, ctx, state, width),
    do: step_rows(item, ctx, state, width)

  defp lead_rows(%{kind: :tool} = item, ctx, state, width) do
    cond do
      calls = ctx.tool_groups[item.id] -> [count_row(calls, @body)]
      call_drawn?(item, ctx, state) -> tool_rows(item, state, width)
      true -> []
    end
  end

  # cli020 E12: a failed run prints its error once, in its failure block.
  defp lead_rows(%{kind: :error} = item, ctx, state, width) do
    if failure_repeat?(item, ctx), do: [], else: error_rows(item, state, width)
  end

  # The answer's own position holds nothing but the header; its words follow
  # the work, after the run's last item.
  defp lead_rows(%{id: id}, %{answer: %{id: id}}, _state, _width), do: []

  # cli020 E10: a report whose words the turn already shows.
  defp lead_rows(%{id: id}, %{repeats: repeats}, _state, _width)
       when is_map_key(repeats, id),
       do: []

  defp lead_rows(item, ctx, state, width) do
    slot = if item.state in [:streaming, :running], do: {:lead, item.id}, else: nil
    prose_rows(item.text, state, width, @body, slot) ++ cut_rows(item, ctx, state)
  end

  # What a step said, where the answer started with it; else nothing unless
  # the step is selected or expanded, and then its time and its reasoning.
  defp step_rows(item, ctx, state, width) do
    said = Map.get(ctx.step_texts, item.id)
    expanded? = MapSet.member?(state.expansions, item.id)
    selected? = selected?(state, item.id)

    words = if said, do: prose_rows(said, state, width, @body), else: []

    # A step of an opened swarm's lead says its own words, not the answer's:
    # what is cut off them stands nowhere else.
    words = if said && ctx[:frames], do: words ++ cut_rows(item, ctx, state), else: words

    detail =
      if expanded? or (selected? and words == []) do
        duration = item.tool && tool_duration(item.tool, state)
        label = if duration, do: "thought · " <> duration, else: "thought"

        marker =
          SafeText.value(Support.glyph(if(expanded?, do: :expanded, else: :collapsed), state))

        line =
          spec([{String.duplicate(" ", @body), :plain}, {marker <> " " <> label, :faint}], nil)

        thought = if item.reasoning != "", do: item.reasoning, else: item.text || ""
        [line | if(expanded?, do: preview(thought, :muted, state, width), else: [])]
      else
        []
      end

    words ++ detail
  end

  # --- how much of the tool calls shows -------------------------------------------------------

  @doc """
  Whether a tool call has a row of its own at the level in force: at verbose
  every one; else one that runs, waits, went wrong, wrote a file or asked the
  user. Of the others medium has a count (`count_row?/2`), minimal nothing.
  """
  def tool_shown?(item, state) do
    tool = item.tool || %DTO.ToolCall{}

    level(state) == :verbose or
      if(item.tool, do: tool.status, else: item.state) not in [:done, :superseded] or
      tool.name in @always_shown or
      Enum.any?([tool.added, tool.removed, tool.diff_ref], &(&1 != nil)) or
      went_on?(item, tool)
  end

  defp level(state), do: Map.get(state, :tool_calls, :verbose)

  # A finished call of a command that still runs, or did not end with 0. Only
  # one in the background has fields for that; the others' output starts with it.
  defp went_on?(_item, %{exit_code: code}) when is_integer(code) and code != 0, do: true

  defp went_on?(_item, %{background_state: words}) when is_binary(words) and words != "",
    do: words != "exit 0"

  defp went_on?(_item, %{background: true, exit_code: code}), do: is_nil(code)

  defp went_on?(item, %{name: name} = tool) when name in @commands do
    case Enum.find([item.text, tool.detail], &String.starts_with?(&1 || "", "exit code ")) do
      nil -> false
      # The command it asks about has its own row.
      "exit code pending" <> _ -> not poll?(tool)
      words -> first_line(words) != "exit code 0"
    end
  end

  defp went_on?(_item, _tool), do: false

  # At medium: the calls without a row between one message and the next, by
  # the first of them, whose place their count takes.
  defp tool_groups(items, state, words?) do
    if level(state) == :medium do
      items
      |> Enum.reduce([[]], fn item, [calls | groups] = all ->
        cond do
          words?.(item) -> [[] | all]
          item.kind == :tool and not tool_shown?(item, state) -> [[item | calls] | groups]
          true -> all
        end
      end)
      |> Enum.reject(&(&1 == []))
      |> Map.new(&{List.last(&1).id, Enum.reverse(&1)})
    else
      %{}
    end
  end

  # The turn's own groups: `tool_groups` those that are a count, `open_calls`
  # the calls of the opened ones, each with the key that folds its group. A
  # spawn whose agent has a line or a frame has no row to stand for.
  defp with_tool_groups(ctx, state) do
    if level(state) == :medium and not is_map_key(ctx.marker.runs, ctx.run_id) do
      groups =
        ctx.items
        |> Enum.reject(&(worker_item?(&1, ctx) or silent_spawn?(&1, ctx)))
        |> tool_groups(state, &says?(&1, ctx))

      {opened, folded} =
        Enum.split_with(groups, fn {_id, calls} -> open_key(calls, state) end)

      open_calls =
        for {_id, calls} <- opened,
            key = open_key(calls, state),
            call <- calls,
            into: %{},
            do: {call.id, key}

      %{ctx | tool_groups: Map.new(folded), open_calls: open_calls}
    else
      ctx
    end
  end

  # A call that ended later can become the first of an opened group, which
  # stays open.
  defp open_key(calls, state),
    do: Enum.find_value(calls, &(group_key(&1.id) in state.expansions && group_key(&1.id)))

  defp group_key(id), do: "tools:" <> id

  # Whether an item of the turn itself draws words, which end a group.
  defp says?(%{role: :user}, _ctx), do: true
  defp says?(%{kind: :shell}, _ctx), do: true
  defp says?(%{kind: :thinking, id: id}, ctx), do: is_map_key(ctx.step_texts, id)
  defp says?(%{kind: :error} = item, ctx), do: not failure_repeat?(item, ctx)

  defp says?(%{kind: kind, id: id, text: text}, ctx) when kind in [:text, :system],
    do:
      not match?(%{answer: %{id: ^id}}, ctx) and not is_map_key(ctx.repeats, id) and
        String.trim(text || "") != ""

  defp says?(_item, _ctx), do: false

  @doc """
  The group of tool calls the item stands in at medium: `{:folded, key}` when
  it draws their count, `{:open, key}` when it is one of an opened group's
  rows, else nil. `key` in `State.expansions` is what opens the group.
  """
  def tool_group(state, id) do
    if ctx = call_context(state, id) do
      cond do
        is_map_key(ctx.tool_groups, id) -> {:folded, group_key(id)}
        key = ctx.open_calls[id] -> {:open, key}
        true -> nil
      end
    end
  end

  @doc """
  The items that stand for the group of the call `id` at medium: the one that
  draws its count, or the calls of an opened group, in order.
  """
  def group_rows(state, id) do
    case call_context(state, id) do
      %{open_calls: %{^id => key} = calls} = ctx ->
        for item <- ctx.items, calls[item.id] == key, do: item.id

      %{tool_groups: groups} ->
        for {first, calls} <- groups, Enum.any?(calls, &(&1.id == id)), do: first

      nil ->
        []
    end
  end

  defp call_context(state, id) do
    with :medium <- level(state),
         %{kind: :tool, run_id: run_id} <- Map.get(state.read_model.transcript, id) do
      context(state, run_id)
    else
      _ -> nil
    end
  end

  @doc "Whether the row of item `id` counts calls instead of showing one."
  def count_row?(state, id), do: match?({:folded, _key}, tool_group(state, id))

  @doc """
  Whether the level leaves the call `id` without a row. As the last item of its
  turn it still has the answer's rows, so select mode can stand on it.
  """
  def hidden_call?(state, id) do
    with true <- level(state) != :verbose,
         %{kind: :tool, run_id: run_id} = item <- Map.get(state.read_model.transcript, id) do
      ctx = context(state, run_id)

      cond do
        # The row of another entry, or a worker's line.
        is_map_key(ctx.marker.runs, run_id) or is_map_key(ctx.worker_ids, id) -> false
        worker_item?(item, ctx) -> not tool_shown?(item, state)
        true -> not own_call_drawn?(item, ctx, state)
      end
    else
      _ -> false
    end
  end

  defp call_drawn?(item, ctx, state),
    do:
      not silent_spawn?(item, ctx) and
        (tool_shown?(item, state) or is_map_key(ctx.open_calls, item.id))

  # pass72 D9 (owner bug): a spawn and its agent's line were two rows for one
  # agent; the agent's line stays, the spawn row goes unless it failed.
  defp silent_spawn?(%{tool: %{name: "spawn_agent", status: status}}, ctx),
    do: status != :failed and (map_size(ctx.workers) > 0 or is_map_key(ctx, :frames))

  defp silent_spawn?(_item, _ctx), do: false

  # A call where nothing opens a group: in an agent's frame or under its line.
  defp call_rows(item, counts, state, width, indent) do
    cond do
      calls = counts[item.id] -> [count_row(calls, indent)]
      tool_shown?(item, state) -> tool_rows(item, state, width, indent)
      true -> []
    end
  end

  #       read 6 files · ran 2 commands · searched the code 3 times
  # Under the verbs of the rows it stands for.
  defp count_row(calls, indent) do
    calls = Enum.group_by(calls, &counted_as((&1.tool && &1.tool.name) || ""), & &1.tool)
    words = for kind <- @counted, tools = calls[kind], do: count_words(kind, tools)
    pad = String.duplicate(" ", indent + 2)

    [{pad, :plain}, {Enum.join(words, " · "), :muted}]
    |> spec(nil)
    |> Map.put(:keep_right, true)
  end

  defp counted_as("read_file"), do: :read
  defp counted_as(name) when name in @commands, do: :command
  defp counted_as(name) when name in ["grep", "find_files"], do: :code
  defp counted_as("web_search"), do: :web
  defp counted_as("web_fetch"), do: :page
  defp counted_as("list_dir"), do: :folder
  defp counted_as("spawn_agent"), do: :agent
  defp counted_as("git_" <> _), do: :git

  # A search tool of an MCP server; `search_issues` is no web search.
  defp counted_as("mcp__" <> name) do
    if String.ends_with?(name, "_search") or String.contains?(name, "web_search"),
      do: :web,
      else: :other
  end

  defp counted_as(_name), do: :other

  defp count_words(:read, tools), do: "read " <> number(places(tools), "file")
  defp count_words(:command, tools), do: "ran " <> number(length(tools), "command")
  defp count_words(:code, tools), do: "searched the code " <> times(length(tools))
  defp count_words(:web, tools), do: "searched the web " <> times(length(tools))
  defp count_words(:page, tools), do: "opened " <> number(places(tools), "page")
  defp count_words(:folder, tools), do: "listed " <> number(places(tools), "folder")
  defp count_words(:agent, tools), do: "started " <> number(length(tools), "agent")
  defp count_words(:git, _tools), do: "checked git"
  defp count_words(:other, tools), do: "used " <> number(length(tools), "other tool")

  defp number(1, word), do: "1 " <> word
  defp number(n, word), do: "#{n} #{word}s"
  defp times(1), do: "once"
  defp times(n), do: "#{n} times"

  # The same file, page or folder again is not another one.
  defp places(tools) do
    tools
    |> Enum.uniq_by(&if(&1.files == [], do: target(&1, verb(&1)), else: &1.files))
    |> length()
  end

  # --- tool rows ------------------------------------------------------------------------------

  defp tool_rows(item, state, width, indent \\ @body) do
    tool = item.tool || %DTO.ToolCall{}
    status = if item.tool, do: tool.status, else: item.state
    # A command that ran but exited non-zero failed, as far as the reader cares.
    code = Map.get(tool, :exit_code)
    status = if status == :done and is_integer(code) and code != 0, do: :failed, else: status

    # pass71 F12 (review R4): a command handed to the background, or a poll
    # that found it still running, has no exit code yet; a green check said it
    # had succeeded. It shows the clock until a poll reports the code.
    # cli020 E19 (ux-live-12): C10 says how a backgrounded command ended
    # (`exit 0`, `killed at quit`, `still running`, `ended (exit not
    # recorded)`); that replaces `exit code pending` and the `background` word.
    ended = background_state(tool)

    pending? =
      status == :done and is_nil(code) and background_pending?(item, tool) and
        (ended == nil or ended == "still running")

    {mark, mark_style} =
      cond do
        pending? -> {glyph(:clock_mark, state), {:role, :info, []}}
        ended != nil -> status_mark(ended_status(ended), state)
        true -> status_mark(status, state)
      end

    verb = verb(tool)
    target = target(tool, verb)

    diff = diff_source(item, tool)
    counts = edit_counts(item, tool, diff, state)

    summary =
      cond do
        counts != [] -> nil
        ended != nil -> nil
        pending? and poll?(tool) -> "still running"
        true -> summary_line(tool) || last_line(item, tool) || bytes(tool.result_bytes)
      end

    # pass72 G9 (QA Q10): a summary that only repeats the target (an ask's
    # question) is said once.
    summary = if repeats?(summary, target), do: nil, else: summary

    duration = tool_duration(tool, state)

    right =
      counts ++
        if(summary,
          do: [{Density.safe(summary, state, @summary_cells) |> SafeText.value(), :muted}],
          else: []
        ) ++
        if(ended,
          do: [{ended, ended_style(ended)}],
          else: exit_words(tool)
        ) ++
        if(duration, do: [{"  " <> duration, :faint}], else: [])

    left = [
      {String.duplicate(" ", indent), :plain},
      {mark, mark_style},
      {" ", :text},
      {pad_verb(verb), :muted},
      {target, if(status in [:failed], do: {:role, :error, []}, else: :text)}
    ]

    expanded? = MapSet.member?(state.expansions, item.id)

    # pass71 V3 (R5): an edit shows its first hunk in place, expanded or not;
    # pass73 T1: unless `/diff off` (K's `show_diffs`), when every tool row
    # is its one line and Enter opens the diff or the output.
    body =
      cond do
        diff && show_diffs?(state) -> first_hunk(diff, tool, state, width, indent + 2)
        not expanded? -> []
        true -> preview(item.text, :muted, state, width, indent + 2, item.detail_ref)
      end

    [spec(left ++ [{:right, right}], nil) | body]
  end

  # A switch of its own that only verbose has a use for.
  defp show_diffs?(state),
    do: level(state) == :verbose and Map.get(state, :show_diffs, true) != false

  defp background_pending?(item, tool),
    do:
      Map.get(tool, :background) == true or
        (is_binary(item.text) and String.starts_with?(item.text, "exit code pending"))

  defp poll?(tool), do: String.starts_with?(tool.title || "", "poll background process")

  defp background_state(tool) do
    case Map.get(tool, :background_state) do
      words when is_binary(words) and words != "" -> words
      _ -> nil
    end
  end

  defp ended_status("exit 0"), do: :done
  defp ended_status("exit " <> _), do: :failed
  defp ended_status("killed" <> _), do: :stopped
  defp ended_status("still running"), do: :running
  defp ended_status(_words), do: :done

  defp ended_style("exit 0"), do: :muted
  defp ended_style("exit " <> _), do: {:role, :error, []}
  defp ended_style("killed" <> _), do: {:role, :warning, []}
  defp ended_style("still running"), do: {:role, :info, []}
  defp ended_style(_words), do: :muted

  # A command that failed says its exit code; one handed to the background
  # says so, since its output keeps arriving after the row.
  defp exit_words(tool) do
    code = Map.get(tool, :exit_code)

    cond do
      Map.get(tool, :background) == true -> [{"  background", {:role, :info, []}}]
      is_integer(code) and code != 0 -> [{"  exit #{code}", {:role, :error, []}}]
      true -> []
    end
  end

  defp diff?(text) when is_binary(text),
    do: String.contains?(text, "\n@@ ") or String.starts_with?(text, "@@ ")

  defp diff?(_), do: false

  @diff_preview 12

  # pass74 (§2.15 `terminal.diff_lines`): the lines of a hunk drawn before
  # "… N more lines", from cli.json through `state.prefs` (4–200), else 12.
  defp diff_preview(state) do
    prefs = Map.get(state, :prefs) || %{}

    case Map.get(prefs, "diff_lines") do
      n when is_integer(n) and n >= 4 and n <= 200 -> n
      _ -> @diff_preview
    end
  end

  # The diff an edit row shows: the daemon's first hunk (`ToolCall.hunk`,
  # pass71 S contract, read with `Map.get` until it is on the wire), else the
  # item's own text when that is a unified diff.
  defp diff_source(item, tool) do
    case Map.get(tool, :hunk) do
      hunk when is_binary(hunk) and hunk != "" ->
        if diff?(hunk), do: hunk, else: nil

      _ ->
        if diff?(item.text), do: item.text, else: nil
    end
  end

  # The body lines of a unified diff, without its file headers.
  defp diff_lines(text, state) do
    text
    |> admitted(state)
    |> String.trim_trailing("\n")
    |> String.split(["\r\n", "\n"])
    |> Enum.reject(
      &(String.starts_with?(&1, "--- ") or String.starts_with?(&1, "+++ ") or
          String.starts_with?(&1, "diff --git ") or String.starts_with?(&1, "index "))
    )
    |> Enum.drop_while(&(not String.starts_with?(&1, "@@")))
  end

  # An edit's first hunk, in place: its `@@` line and at most `diff_preview/1` lines in
  # the diff colours, then how many lines the whole diff has beyond them.
  defp first_hunk(text, tool, state, width, indent) do
    policy = state.capabilities.ambiguous_width
    inner = max(1, width - indent - 1)
    pad = String.duplicate(" ", indent)
    lines = diff_lines(text, state)

    {hunk, _rest} =
      case lines do
        [head | body] ->
          {[head | Enum.take_while(body, &(not String.starts_with?(&1, "@@")))], []}

        [] ->
          {[], []}
      end

    shown = Enum.take(hunk, diff_preview(state))

    # The daemon may send only the first hunk and count the rest.
    total =
      case Map.get(tool, :diff_lines) do
        n when is_integer(n) and n >= length(lines) -> n
        _ -> length(lines)
      end

    more = total - length(shown)

    rows =
      for line <- shown do
        {head, _rest, _cells} = Width.take_cells(line, inner, policy)
        [{piece, kind}] = SwarmCodeCLI.UI.Projector.Syntax.line(head, :diff) |> fallback(head)
        spec([{pad, :plain}, {piece, {:syntax, kind}}], {indent, :code_card})
      end

    hint =
      if more > 0,
        do:
          "#{ellipsis(state)} #{more} more #{if more == 1, do: "line", else: "lines"} · Enter opens"

    if hint, do: rows ++ [spec([{pad, :plain}, {hint, :faint}], nil)], else: rows
  end

  defp fallback([], head), do: [{head, :plain}]
  defp fallback(tokens, _head), do: tokens

  defp pad_verb(verb) do
    if String.length(verb) >= @verb_cells,
      do: verb <> " ",
      else: String.pad_trailing(verb, @verb_cells)
  end

  # pass73 G2 (QA Q2-07): the workflow tools title themselves by their raw
  # names ("workflow_save format-and-test", "workflow_list"); their rows say
  # them in words, with what follows the name as the target.
  @tool_verbs %{
    "workflow_list" => "list workflows",
    "workflow_smoke_check" => "check workflow",
    "workflow_save" => "save workflow",
    "workflow_run" => "run workflow",
    "workflow_control" => "workflow",
    # C-FEAT-2: the skill tool reads "load skill release-notes", not the raw name.
    "load_skill" => "load skill"
  }

  # The tool's verb: the first word of its title ("read mix.exs" → "read",
  # "run: ls" → "run"), else its name in words.
  defp verb(%DTO.ToolCall{name: name}) when is_map_key(@tool_verbs, name),
    do: Map.fetch!(@tool_verbs, name)

  defp verb(%DTO.ToolCall{title: title, name: name}) do
    case Regex.run(~r/^([a-z][a-z_]*):?\s/u, title || "") do
      [_, word] -> word
      nil -> String.replace(name || "tool", "_", " ")
    end
  end

  defp target(%DTO.ToolCall{title: title, name: name}, _verb)
       when is_map_key(@tool_verbs, name) do
    title = first_line(title) || ""

    if String.starts_with?(title, name),
      do: title |> String.replace_prefix(name, "") |> String.trim(),
      else: title
  end

  defp target(%DTO.ToolCall{title: title} = tool, verb) do
    title = first_line(title) || ""

    rest =
      case Regex.run(~r/^[a-z][a-z_]*:?\s+(.*)$/u, title) do
        [_, rest] -> rest
        nil -> title
      end

    rest =
      if rest == "" and title == "", do: String.replace(tool.name || "", "_", " "), else: rest

    if rest == verb, do: "", else: rest
  end

  # `+3 −1` for an edit, from the counts the daemon sends or its `+N −M` detail.
  defp edit_counts(item, tool, diff, state) do
    added = Map.get(item, :added) || Map.get(tool, :added)
    removed = Map.get(item, :removed) || Map.get(tool, :removed)

    {added, removed} =
      cond do
        is_integer(added) or is_integer(removed) ->
          {added || 0, removed || 0}

        match = Regex.run(~r/^\+(\d+)\s*[−-](\d+)$/u, String.trim(tool.detail || "")) ->
          [_, a, r] = match
          {String.to_integer(a), String.to_integer(r)}

        # The counts of a diff the row shows whole (never of a first hunk alone).
        diff != nil and not is_binary(Map.get(tool, :hunk)) ->
          lines = diff_lines(diff, state)

          {Enum.count(lines, &String.starts_with?(&1, "+")),
           Enum.count(lines, &String.starts_with?(&1, "-"))}

        true ->
          {nil, nil}
      end

    if is_integer(added),
      do: [
        {"+#{added}", {:role, :success, []}},
        {if(state.capabilities.ascii?, do: " -", else: " −") <> "#{removed}", {:role, :error, []}}
      ],
      else: []
  end

  # A backend's detail often repeats the path the title already names
  # ("lib/x.ex (1196 lines) defmodule…" under "read lib/x.ex"); the row says
  # the path once and keeps what the detail adds.
  defp summary_line(tool) do
    detail = first_line(tool.detail)

    case {detail, tool.files} do
      {text, [path | _]} when is_binary(text) and is_binary(path) and path != "" ->
        if String.starts_with?(text, path) do
          text
          |> String.replace_prefix(path, "")
          |> String.replace(~r/^\s*\((.*?)\)\s*/, "\\1 · ")
          |> String.trim()
          |> String.trim_trailing("·")
          |> String.trim()
          |> case do
            "" -> nil
            rest -> rest
          end
        else
          text
        end

      _ ->
        detail
    end
  end

  # A command's verdict is usually its last line ("11 tests, 1 failure"); a
  # read's is not, so only commands say it.
  defp last_line(%{text: text}, %{name: name})
       when is_binary(text) and text != "" and name in @commands do
    tail = binary_part(text, max(0, byte_size(text) - 512), min(byte_size(text), 512))

    tail
    |> String.split(["\r\n", "\n"])
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> List.last()
    |> case do
      nil -> nil
      line -> if String.valid?(line), do: line, else: nil
    end
  end

  defp last_line(_item, _tool), do: nil

  # --- workers ------------------------------------------------------------------------------------

  # One line per worker at its first item: mark in its lane colour, name,
  # state and time, how many tools, and the first words of its report.
  defp lane_rows(item, ctx, state, width) do
    agent_id = Map.fetch!(ctx.worker_ids, item.id)
    items = Map.get(ctx.workers, agent_id, [])
    agent = Map.get(state.read_model.agents, agent_id)
    expanded? = MapSet.member?(state.expansions, item.id)

    line = lane_line(agent, agent_id, items, ctx, state)

    detail =
      if expanded? do
        counts = tool_groups(items, state, &(&1.kind not in [:tool, :thinking]))
        Enum.flat_map(items, &worker_detail_rows(&1, ctx, state, width, counts))
      else
        stopped_report_rows(items, agent, ctx, state, width)
      end

    [line | detail]
  end

  # pass71 F14 (review R9): a swarm stopped before the lead's synthesis kept
  # only the quoted first line of each finished worker's report, so the work
  # it had paid for was out of sight. Its first rows show under the lane line.
  @report_rows 12

  defp stopped_report_rows(items, agent, %{run: %{state: run_state}}, state, width)
       when run_state in [:stopped, :failed, :interrupted] do
    report =
      items
      |> Enum.filter(&(&1.kind == :text and &1.role != :user))
      |> List.last()

    if report && agent && agent.state == :done do
      rows = report_rows(report.text, agent, state, width, @body + 2)
      shown = Enum.take(rows, @report_rows)
      more = length(rows) - length(shown)

      if more > 0,
        do:
          shown ++
            [
              spec(
                [
                  {String.duplicate(" ", @body + 2), :plain},
                  {"#{ellipsis(state)} #{more} more rows · l opens the lane", :faint}
                ],
                nil
              )
            ],
        else: shown
    else
      []
    end
  end

  defp stopped_report_rows(_items, _agent, _ctx, _state, _width), do: []

  # cli020 E13 (ux-live-2): the engine's note to the Lead ("[Changes on
  # branch … Integrate them with the integrate_agent tool when they are
  # good.]", "[No file changes.]") is not drawn; a dim row says what changed.
  defp report_rows(text, agent, state, width, indent) do
    {body, stat} = worker_report(text || "", agent && Map.get(agent, :changes_stat))
    rows = prose_rows(body, state, width, indent)

    if stat,
      do: rows ++ [spec([{String.duplicate(" ", indent), :plain}, {stat, :faint}], nil)],
      else: rows
  end

  @worker_note ~r/\s*\[(?:Changes on branch [^\n]*?\((?<stat>[^\n]*)\)\. Integrate them with the integrate_agent tool when they are good\.|(?<none>No file changes\.))\]\s*\z/u

  @doc false
  @spec worker_report(String.t(), String.t() | nil) :: {String.t(), String.t() | nil}
  def worker_report(text, changes_stat) when is_binary(text) do
    case Regex.named_captures(@worker_note, text) do
      %{"none" => "No file changes."} ->
        {strip_note(text), "no file changes"}

      %{"stat" => note_stat} ->
        {strip_note(text), stat_words(changes_stat) || stat_words(note_stat) || note_stat}

      nil ->
        {text, nil}
    end
  end

  defp strip_note(text), do: text |> String.replace(@worker_note, "") |> String.trim_trailing()

  # `3 files changed, 40 insertions(+), 2 deletions(-)` or `+40 −2` →
  # `+40 −2 in 3 files`.
  defp stat_words(stat) when is_binary(stat) and stat != "" do
    number = fn regexes ->
      Enum.find_value(regexes, fn re ->
        case Regex.run(re, stat) do
          [_, n] -> String.to_integer(n)
          _ -> nil
        end
      end)
    end

    files = number.([~r/(\d+) files? changed/u])
    added = number.([~r/(\d+) insertions?\(\+\)/u, ~r/\+(\d+)/u]) || 0
    removed = number.([~r/(\d+) deletions?\(-\)/u, ~r/[−-](\d+)/u]) || 0

    cond do
      files == nil and added == 0 and removed == 0 -> nil
      files == nil -> "+#{added} −#{removed}"
      true -> "+#{added} −#{removed} in #{files} #{if files == 1, do: "file", else: "files"}"
    end
  end

  defp stat_words(_stat), do: nil

  # A worker's other items take no row until its lane is expanded; expanded,
  # each shows under the lane line (`counts` are its calls that are counted).
  defp worker_detail_rows(item, ctx, state, width, counts \\ nil) do
    force? = counts != nil
    first = Map.get(ctx.first_by_worker, item.agent_id)
    expanded? = MapSet.member?(state.expansions, first)

    cond do
      force? and item.kind == :tool ->
        call_rows(item, counts, state, width, @body + 2)

      force? and item.kind == :text ->
        report_rows(item.text, agent(item, state), state, width, @body + 2)

      force? and item.kind == :error ->
        error_rows(item, state, width)

      force? ->
        []

      expanded? or item.id == first ->
        []

      selected?(state, item.id) and (item.kind != :tool or tool_shown?(item, state)) ->
        tool_rows(item, state, width, @body + 2)

      true ->
        []
    end
  end

  # pass72 D9: one line per agent inside the lead's block, with the panel's
  # own glyph, state word and sentence (`Panel.Model`), its elapsed and
  # tokens on the right, and no isolation or branch text:
  #
  #   ├ ● engine-lifecycle  working    tracing where stop is saved   1:44 · 16k
  defp lane_line(agent, agent_id, items, ctx, state) do
    lane = lane(agent, ctx, state)
    view = Map.get(ctx.views, agent_id)

    name =
      (view && view.display) ||
        (agent && Name.display(agent, Name.affixes(state, ctx.run_id), ctx.run)) || "worker"

    p3 = (view && view.state) || lane_state(agent, items)
    {sentence, sentence_role} = if view, do: Model.sentence(view, state), else: {"", :text_muted}

    # A failed call the agent has not moved past stays on its line (R2).
    failure =
      items
      |> Enum.filter(&(&1.kind == :error))
      |> List.last()
      |> then(&(&1 && first_line(admitted(&1.text, state))))

    {sentence, sentence_role} =
      cond do
        # pass 75: a turn-limit stop says the daemon's rule sentence.
        p3 == :turn_limit and view != nil ->
          {view.now || "no answer: turn limit", :error}

        # pass 75: the finding without `»` (S2).
        p3 == :done and view != nil and view.finding != nil ->
          refs = List.first(view.refs)
          finding = view.finding <> if(refs, do: " · " <> Path.basename(refs), else: "")
          {finding, sentence_role}

        failure != nil and p3 not in [:done, :needs_you] ->
          {failure, :error}

        true ->
          {sentence, sentence_role}
      end

    order = worker_order(ctx) ++ Enum.map(queued_workers(ctx, state), & &1.id)
    last? = List.last(order) == agent_id
    connector = PanelGlyph.get(if(last?, do: :elbow, else: :tee), state)
    name_w = worker_name_width(ctx, state)
    duration = view && view.elapsed && view.elapsed >= 1_000 && Model.short_clock(view.elapsed)
    tokens = agent && Model.tokens(Model.token_count(agent))
    meta = [duration, tokens] |> Enum.reject(&(&1 in [nil, false])) |> Enum.join(" · ")
    # pass 75 (R2.5): a turn-limit agent's own last words, muted, after its
    # rule sentence.
    last =
      if (p3 == :turn_limit and view) && view.last_words,
        do: [{" · last: " <> view.last_words, :muted}],
        else: []

    spec(
      [
        {String.duplicate(" ", @body), :plain},
        # final QA-4: S2/S3 draw the connectors `:text_faint`, and the
        # needs-you `!` and word plain `:warning` with the sentence `tp`.
        {connector, {:role, :text_faint, []}},
        {" ", :text},
        {PanelGlyph.get(p3, state), {:role, Model.glyph_role(p3), []}},
        {" ", :text},
        {pad_cells(name, name_w, state), {:role, lane, []}},
        {" ", :text},
        # pass 75 (D-L13): the word column is 13 cells, S2's spacing.
        {pad_cells(Model.word(p3), 13, state), {:role, word_role(p3), []}},
        {sentence, sentence_style(sentence_role, p3)}
      ] ++
        last ++
        [{:right, if(meta != "", do: [{meta, :faint}], else: [])}],
      nil
    )
    # pass72 G5 (QA Q6): the sentence gives way to the meta, cut with `…`.
    |> Map.put(:keep_right, true)
  end

  # The run's agents as the panel sees them, by id: one `Model.agents/2`
  # call per run card, not one per line (pass 75, 8.1).
  defp views_for_run(state, run) when is_map(run),
    do: state |> Model.agents(run) |> Map.new(&{&1.id, &1})

  defp views_for_run(_state, _run), do: %{}

  defp lane_state(nil, items) do
    case items |> List.last() |> then(&(&1 && &1.state)) do
      :done -> :done
      :failed -> :failed
      s when s in [:waiting_approval, :waiting_question] -> :needs_you
      _ -> :working
    end
  end

  defp lane_state(agent, _items), do: Model.p3_state(agent, [agent])

  defp word_role(:needs_you), do: :warning
  defp word_role(p3), do: Model.word_role(p3)

  defp sentence_style(_role, :needs_you), do: :text
  defp sentence_style(:warning, _p3), do: {:role, :warning, []}
  defp sentence_style(:error, _p3), do: {:role, :error, []}
  defp sentence_style(_role, :done), do: :muted
  defp sentence_style(_role, _p3), do: :text

  # Workers in the order their lines appear.
  defp worker_order(ctx) do
    ctx.items
    |> Enum.filter(&Map.has_key?(ctx.worker_ids, &1.id))
    |> Enum.map(&Map.fetch!(ctx.worker_ids, &1.id))
  end

  defp worker_name_width(ctx, state) do
    shown = worker_order(ctx) ++ Enum.map(queued_workers(ctx, state), & &1.id)

    shown
    |> Enum.map(&Map.get(ctx.views, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&Width.cells(&1.display, state.capabilities.ambiguous_width))
    |> Enum.max(fn -> 8 end)
    |> min(24)
    |> Kernel.+(1)
  end

  defp pad_cells(text, n, state) do
    policy = state.capabilities.ambiguous_width
    # pass 75 (4.4): a name too long for its column ends in `…`, never cut
    # in the middle.
    text = if Width.cells(text, policy) > n, do: Width.elide(text, n, :end, policy), else: text
    text <> String.duplicate(" ", max(0, n - Width.cells(text, policy)))
  end

  defp lane(nil, _ctx, _state), do: :agent_lane_1

  defp lane(agent, ctx, state) do
    workers =
      state.read_model.agents
      |> Map.values()
      |> Enum.filter(&(&1.run_id == ctx.run_id and &1.role in @worker_roles))
      |> Enum.sort_by(&{&1.started_at || 0, &1.id})

    index = Enum.find_index(workers, &(&1.id == agent.id)) || 0
    Enum.at(@lanes, rem(index, length(@lanes)))
  end

  # --- the end of a run ---------------------------------------------------------------------------

  # After the run's last item: workers that have not started, the answer, and
  # for a run that failed or stopped, a card saying what happened.
  defp tail_rows(%{frames: _name} = ctx, state, width), do: answer_rows(ctx, state, width)

  defp tail_rows(ctx, state, width) do
    queued = queued_rows(ctx, state)
    answer = answer_rows(ctx, state, width)
    footer = footer_rows(ctx, state, width)
    queued ++ answer ++ footer
  end

  # Workers that have not started yet close the list in the same one-line form.
  defp queued_rows(ctx, state) do
    ctx
    |> queued_workers(state)
    |> Enum.map(&lane_line(&1, &1.id, [], ctx, state))
  end

  defp queued_workers(ctx, state) do
    state.read_model.agents
    |> Map.values()
    |> Enum.filter(fn agent ->
      agent.run_id == ctx.run_id and agent.role in @worker_roles and
        not Map.has_key?(ctx.first_by_worker, agent.id)
    end)
    |> Enum.sort_by(&{&1.started_at || 0, &1.id})
  end

  defp answer_rows(%{answer: nil}, _state, _width), do: []

  defp answer_rows(ctx, state, width) do
    text = String.trim(ctx.residual)
    shown_before? = Enum.any?(ctx.items, &drawn_work?(&1, ctx, state))
    slot = if ctx.answer.state in [:streaming, :running], do: {:answer, ctx.answer.id}, else: nil

    cond do
      text == "" ->
        []

      shown_before? ->
        [blank() | prose_rows(text, state, width, @body, slot)] ++
          cut_rows(ctx.answer, ctx, state)

      true ->
        prose_rows(text, state, width, @body, slot) ++ cut_rows(ctx.answer, ctx, state)
    end
  end

  # pass71 F1 (review R1): a reply longer than what the daemon sends inline
  # (8 KB) says so under its last row, and names the key that opens it all. No
  # key does in an opened swarm, whose rows select mode cannot reach.
  defp cut_rows(item, %{frames: _name}, state), do: rest_rows(item, @body, state)

  defp cut_rows(item, _ctx, state) do
    key =
      if selected?(state, item.id), do: "Enter opens it all", else: "Ctrl-T, Enter opens it all"

    rest_rows(item, @body, state, " · " <> key)
  end

  defp rest_rows(item, indent, state, key \\ "")

  defp rest_rows(%{detail_ref: %{total_bytes: total}} = item, indent, state, key)
       when is_integer(total) do
    more = bytes(max(total - byte_size(item.text || ""), 1))
    text = "#{ellipsis(state)} #{more} more" <> key
    [spec([{String.duplicate(" ", indent), :plain}, {text, :faint}], nil)]
  end

  defp rest_rows(_item, _indent, _state, _key), do: []

  # Whether an item of the turn draws a row between the header and the
  # answer: a call, an error, a worker's lane, a step that says something.
  # A folded step draws nothing, so the answer follows the header directly.
  defp drawn_work?(item, ctx, state) do
    cond do
      item.id == ctx.answer.id or item.role == :user -> false
      item.kind == :error and failure_repeat?(item, ctx) -> false
      item.kind == :error -> true
      Map.has_key?(ctx.worker_ids, item.id) -> true
      item.kind == :tool and level(state) != :verbose -> own_call_drawn?(item, ctx, state)
      item.kind == :tool -> true
      Map.has_key?(ctx.step_texts, item.id) -> true
      item.kind == :text and not worker_item?(item, ctx) -> String.trim(item.text || "") != ""
      true -> false
    end
  end

  defp own_call_drawn?(item, ctx, state),
    do:
      not worker_item?(item, ctx) and
        (is_map_key(ctx.tool_groups, item.id) or call_drawn?(item, ctx, state))

  defp failure_repeat?(item, %{run: %{state: :failed} = run}) do
    reason = present(run.error) || present(Map.get(run, :stop_label))
    reason != nil and humane_error(String.trim(item.text || "")) == humane_error(reason)
  end

  defp failure_repeat?(_item, _ctx), do: false

  @doc false
  # cli020 E12 (ux-live-3): an error the user can act on, in words. A
  # refused connection is not a dropped one.
  @spec humane_error(String.t()) :: String.t()
  def humane_error(text) when is_binary(text) do
    if String.contains?(String.downcase(text), "econnrefused"),
      do: "Cannot connect to the provider (connection refused).",
      else: String.trim(text)
  end

  @doc """
  How the run of `ctx` ended: a failed one says what failed and what to do; a
  stopped one says so once. A paused workflow says why, and what goes on with it.
  """
  def footer_rows(%{run: %{state: :failed} = run}, state, width) do
    reason = present(run.error) || present(Map.get(run, :stop_label))
    reason = reason && humane_error(reason)
    words = if reason, do: "Failed · " <> reason, else: "Failed"
    card = {@body, :error_card}

    [blank()] ++
      card_rows(words, glyph(:fail, state) <> " ", {:role, :error, []}, card, state, width) ++
      card_rows(next_step(run, state), "  ", :faint, card, state, width)
  end

  def footer_rows(%{run: %{state: :paused, kind: :workflow} = run}, state, width) do
    why =
      if reason = present(run.error) do
        words = "Paused · " <> (reason |> admitted(state) |> Model.flat())
        card_rows(words, "  ", {:role, :warning, []}, nil, state, width)
      end

    [blank()] ++ (why || []) ++ card_rows(goes_on(run, state), "  ", :faint, nil, state, width)
  end

  def footer_rows(%{run: %{state: :stopped}} = ctx, _state, _width) do
    residual = String.trim(ctx.residual || "")

    cond do
      # pass70 Q6: the engine ends a stopped answer with "_(stopped)_" itself
      # and the header already says stopped; a third line said it again.
      ctx.answer && String.ends_with?(residual, "_(stopped)_") ->
        []

      # pass71 F14 (review R9): a stopped swarm's own message says it
      # ("Swarm stopped by user."), wherever in the turn it sits.
      Enum.any?(ctx.items, &stop_said?/1) ->
        []

      ctx.answer && residual != "" ->
        [spec([{String.duplicate(" ", @body), :plain}, {"stopped", :faint}], nil)]

      true ->
        [spec([{String.duplicate(" ", @body), :plain}, {"stopped by you", :faint}], nil)]
    end
  end

  def footer_rows(_ctx, _state, _width), do: []

  # cli020 qa: beside the docked panel a hint was cut ("/model to sw"); every
  # line of the card wraps.
  defp card_rows(words, lead, style, fill, state, width) do
    inner = max(1, width - @body - 3)

    words
    |> admitted(state)
    |> SwarmCodeCLI.UI.Prose.wrap(inner, state.capabilities.ambiguous_width)
    |> Enum.with_index(fn line, index ->
      lead = if index == 0, do: lead, else: "  "
      spec([{String.duplicate(" ", @body), :plain}, {lead <> line, style}], fill)
    end)
  end

  # What goes on with a paused workflow. One whose provider did not answer comes
  # back by itself, except in a session opened for its settings.
  defp goes_on(%{id: id, pause_kind: kind}, state) do
    command = "/workflow resume " <> id

    cond do
      kind == "budget" ->
        "#{command} budget=N goes on with it, N being a higher number of agents."

      kind == "infrastructure" and Map.get(state.launch_facts, :workflows_resume?, true) ->
        "It goes on by itself once the provider answers; #{command} does it now."

      true ->
        command <> " goes on with it."
    end
  end

  # The swarm's own message has the `swarm` role, which arrives as a
  # `:system` item.
  defp stop_said?(%{kind: kind, role: role, text: text})
       when kind in [:text, :system] and role != :user and is_binary(text),
       do: text |> String.trim() |> String.ends_with?("stopped by user.")

  defp stop_said?(_item), do: false

  # What to do about a failed turn: wait for the retry the daemon scheduled,
  # or retry it and perhaps switch model.
  @doc false
  # cli020 E9 (ux-live-4): the words name the real keys, `r` (D16) and the
  # palette's "Retry failed run" row, which E9 puts first.
  def next_step_text(run, state), do: next_step(run, state)

  # fix round U2: `r` retries only in select mode (focus "main"); in the
  # composer it types an `r`, so the words name the palette row there.
  defp retry_keys(%{focus: "main"}), do: "r retries · Ctrl-P Retry failed run"
  defp retry_keys(state), do: "Ctrl-P " <> hint_arrow(state) <> " Retry failed run"

  defp hint_arrow(%{capabilities: %{ascii?: true}}), do: "->"

  defp hint_arrow(%{capabilities: %{ambiguous_width: policy}}),
    do: if(Width.cells("→", policy) == 1, do: "→", else: "›")

  defp hint_arrow(_state), do: "→"

  defp next_step(run, state) do
    retry_at = Map.get(run, :retry_at)
    now = Map.get(state, :now)
    provider = present(Map.get(run, :provider_name))

    cond do
      is_integer(retry_at) and is_integer(now) and retry_at > now ->
        "retrying in " <>
          duration_text(retry_at - now) <> if(provider, do: " · " <> provider, else: "")

      true ->
        by = if provider, do: " by " <> provider, else: ""

        refused? = String.contains?(String.downcase(Map.get(run, :error) || ""), "econnrefused")

        case if(refused?, do: "refused", else: Map.get(run, :error_kind)) do
          "refused" -> "is the provider running? · " <> retry_keys(state)
          "model_missing" -> model_step(run) <> retry_keys(state)
          "rate_limit" -> "rate limited" <> by <> " · retry in a moment · /model to switch"
          "usage_limit" -> "out of quota" <> by <> " · /model to switch model"
          "overloaded" -> "provider busy · " <> retry_keys(state) <> " · /model to switch"
          "unauthorized" -> "the key was refused · check the provider in settings"
          "context_overflow" -> "too long for the model · /compact, then retry"
          "network" -> "connection dropped · " <> retry_keys(state)
          "timeout" -> "timed out · " <> retry_keys(state)
          _ -> retry_keys(state) <> " · /model to switch model"
        end
    end
  end

  # The provider does not serve the model: the error says so and to choose
  # another, this says where the run's own model is chosen. A swarm or workflow
  # without an error of its own stands under the one its agents stopped on, and
  # that names the setting already.
  defp model_step(%{kind: kind} = run) when kind in [:swarm, :workflow] do
    cond do
      present(Map.get(run, :error)) == nil -> ""
      kind == :swarm -> "/worker_model to switch model · "
      true -> "change Workflow model in Settings (F2) · "
    end
  end

  defp model_step(_run), do: "/model to switch model · "

  # --- errors, previews, prose -----------------------------------------------------------------------

  defp error_rows(item, state, width) do
    inner = max(1, width - @body - 3)
    mark = SafeText.value(Support.glyph(:fail, state))

    name =
      case agent(item, state) do
        %{name: name} = agent when is_binary(name) and name != "" ->
          Name.of(state, agent) <> " · "

        _ ->
          ""
      end

    (name <> humane_error(item.text || ""))
    |> admitted(state)
    |> String.split(["\r\n", "\n"])
    |> Enum.flat_map(&SwarmCodeCLI.UI.Prose.wrap(&1, inner, state.capabilities.ambiguous_width))
    |> Enum.with_index()
    |> Enum.map(fn {line, index} ->
      lead = if index == 0, do: mark <> " ", else: "  "
      spec([{String.duplicate(" ", @body), :plain}, {lead <> line, {:role, :error, []}}], nil)
    end)
  end

  # The first `@preview` source lines, each clipped to one row, then the count.
  # pass71 F2 (review R2): with a detail ref the text is only the daemon's
  # 2 KB preview, so the count says how much is left in bytes and Enter opens
  # it (`Keymap.content_activate/2`); without one the whole text is here and
  # Enter folds it, so the count names no key.
  defp preview(text, style, state, width, indent \\ @body + 2, ref \\ nil) do
    policy = state.capabilities.ambiguous_width
    inner = max(1, width - indent - 1)

    lines =
      case text |> admitted(state) |> String.trim_trailing("\n") do
        "" -> []
        body -> String.split(body, ["\r\n", "\n", "\r"])
      end

    shown = Enum.take(lines, @preview)
    more = length(lines) - length(shown)
    pad = String.duplicate(" ", indent)

    rows =
      for line <- shown do
        {head, _rest, _cells} = Width.take_cells(line, inner, policy)
        spec([{pad, :plain}, {head, style}], nil)
      end

    tail =
      case ref do
        %{total_bytes: total} when is_integer(total) ->
          left = bytes(max(total - byte_size(text || ""), 1))
          lines = if more > 0, do: "#{more}+ more lines, ", else: ""
          "#{ellipsis(state)} #{lines}#{left} more · Enter opens"

        _ when more > 0 ->
          "#{ellipsis(state)} #{more} more #{if more == 1, do: "line", else: "lines"}"

        _ ->
          nil
      end

    if tail, do: rows ++ [spec([{pad, :plain}, {tail, :faint}], nil)], else: rows
  end

  defp prose_rows(text, state, width, indent, stream_slot \\ nil) do
    case admitted(text, state) do
      "" ->
        []

      source ->
        inner = max(1, width - indent - 1)
        pad = {String.duplicate(" ", indent), :plain}

        # cli020 E31: from `state.markdown_cache` when it holds the text.
        source
        |> SwarmCodeCLI.UI.Projector.MarkdownRows.rows(inner, state, stream_slot)
        |> Enum.map(fn
          %{fill: :code_card, segments: segments, header: true} ->
            spec([pad | segments] ++ copy_hint(state), {indent, :code_card})

          %{fill: :code_card, segments: segments} ->
            spec([pad | segments], {indent, :code_card})

          %{segments: segments} ->
            spec([pad | segments], nil)
        end)
    end
  end

  # In select mode a code card's header says how to copy it.
  defp copy_hint(%{focus: "main", layers: []} = state) do
    _ = state
    [{:right, [{"y", {:role, :info, [:bold]}}, {" copy ", :faint}]}]
  end

  defp copy_hint(_state), do: []

  # --- facts ------------------------------------------------------------------------------------------

  defp status_mark(:done, state), do: {glyph(:check, state), {:role, :success, []}}

  defp status_mark(status, state) when status in [:failed],
    do: {glyph(:fail, state), {:role, :error, []}}

  defp status_mark(status, state) when status in [:stopped, :interrupted, :superseded],
    do: {glyph(:fail, state), :faint}

  defp status_mark(status, state) when status in [:waiting_question, :waiting_approval],
    do: {glyph(:waiting, state), {:role, :warning, [:bold]}}

  defp status_mark(status, state)
       when status in [:running, :streaming, :queued, :retrying, :paused],
       do: {glyph(:caret, state), {:role, :accent, []}}

  defp status_mark(_, state), do: {glyph(:check, state), :faint}

  # A zero is what a backend sends when it has no timing, and "0.0s" would
  # read as a measurement; only a real span is shown.
  defp tool_duration(%{duration_ms: ms}, _state) when is_integer(ms) and ms > 0,
    do: duration_text(ms)

  # A running tool with no duration yet counts from its start on the state clock.
  defp tool_duration(%{started_at: started, finished_at: nil, status: status}, %{now: now})
       when is_integer(started) and started > 0 and status in [:running, :streaming] and
              is_integer(now) and now > started,
       do: duration_text(now - started)

  defp tool_duration(_, _), do: nil

  @doc "Local wall-clock `HH:MM` of a unix-millisecond stamp."
  def clock(ms) when is_integer(ms) do
    {{_, _, _}, {hour, minute, _}} = :calendar.system_time_to_local_time(ms, :millisecond)
    pad2(hour) <> ":" <> pad2(minute)
  end

  @doc ~S|"20ms", "0.4s", "12s", "1m 02s" or "1h 02m".|
  def duration_text(ms) when is_integer(ms) and ms < 100, do: "#{ms}ms"

  def duration_text(ms) when is_integer(ms) and ms < 10_000,
    do: :erlang.float_to_binary(ms / 1000, decimals: 1) <> "s"

  def duration_text(ms) when is_integer(ms) and ms < 60_000, do: "#{div(ms, 1000)}s"

  def duration_text(ms) when is_integer(ms) and ms < 3_600_000,
    do: "#{div(ms, 60_000)}m #{pad2(rem(div(ms, 1000), 60))}s"

  def duration_text(ms) when is_integer(ms),
    do: "#{div(ms, 3_600_000)}h #{pad2(rem(div(ms, 60_000), 60))}m"

  @doc "`940`, `19k`, `1.2M`."
  def compact(n) when n < 1_000, do: Integer.to_string(n)
  def compact(n) when n < 1_000_000, do: "#{div(n + 500, 1_000)}k"
  def compact(n), do: :erlang.float_to_binary(n / 1_000_000, decimals: 1) <> "M"

  defp first_line(nil), do: nil

  defp first_line(text) when is_binary(text) do
    case text |> String.split(["\r\n", "\n", "\r"], parts: 2) |> hd() |> String.trim() do
      "" -> nil
      line -> line
    end
  end

  defp bytes(n) when is_integer(n) and n <= 0, do: nil
  defp bytes(n) when is_integer(n) and n < 1_000, do: "#{n} B"

  defp bytes(n) when is_integer(n) and n < 1_000_000,
    do: :erlang.float_to_binary(n / 1_000, decimals: 1) <> " kB"

  defp bytes(n) when is_integer(n),
    do: :erlang.float_to_binary(n / 1_000_000, decimals: 1) <> " MB"

  defp bytes(_), do: nil

  defp agent(%{agent_id: id}, state) when is_binary(id), do: Map.get(state.read_model.agents, id)
  defp agent(_, _), do: nil

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_), do: nil

  defp selected?(state, id),
    do: state.focus == "main" and state.layers == [] and Map.get(state.selection, "main") == id

  defp glyph(token, state), do: SafeText.value(Support.glyph(token, state))
  defp rail_glyph(state), do: SafeText.value(Support.rail(state))

  defp ellipsis(%{capabilities: %{ascii?: true}}), do: "..."
  defp ellipsis(_), do: "…"

  defp pad2(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  defp limits(state),
    do: %{SafeText.Limits.content() | ambiguous_width: state.capabilities.ambiguous_width}

  # Bounded, escaped source text; over the budget it reads as the limit notice.
  defp admitted(text, state) when is_binary(text),
    do: text |> Density.external(limits(state)) |> SafeText.value()

  defp admitted(_, _), do: ""

  defp spec(segs, fill), do: %{segs: segs, fill: fill}
  defp blank, do: %{segs: [], fill: nil}

  # --- the viewport ------------------------------------------------------------------------------------

  @doc """
  The visible slice of the transcript: `{blocks, first_index, total, newer}`.

  Following the stream, items are taken from the end until `height` rows are
  filled; scrolled, from the anchor's item and row. Only the items that reach
  the screen are laid out, and only their visible rows become spans, so the
  scene is bounded by the viewport, never by the length of the conversation.
  """
  def viewport(state, width, height) do
    scroll = Map.get(state.scrolls, :main)
    follow? = scroll == nil or scroll.follow? == true
    viewport(state, width, height, follow?)
  end

  # pass70 Q1: scrolled so near the end that the rows from the anchor down do
  # not fill the view, the view is drawn from the end instead, like following:
  # the last row sits on the bottom edge and nothing is left blank below it.
  defp viewport(state, width, height, follow?) do
    ordered = order(state)
    transcript = state.read_model.transcript
    runs = view_runs(state, ordered)
    ids = view_order(state, ordered, runs)
    items_by_run = group_items_by_run(ordered, transcript)
    first_run = List.first(runs)
    pending_run = pending_run(state, runs)
    marker = marker(state, fn -> ids end)
    scroll = Map.get(state.scrolls, :main)
    anchor = scroll && scroll.anchor

    index =
      case anchor do
        {id, _, _} -> Enum.find_index(ids, &(&1 == id)) || 0
        _ -> 0
      end

    candidates = Enum.with_index(ids)
    candidates = if follow?, do: Enum.reverse(candidates), else: Enum.drop(candidates, index)

    {blocks, left, first, _cache} =
      Enum.reduce_while(candidates, {[], height, index, %{}}, fn
        _, {blocks, left, first, cache} when left <= 0 ->
          {:halt, {blocks, 0, first, cache}}

        {id, item_index}, {blocks, left, first, cache} ->
          run_id = Map.fetch!(transcript, id).run_id

          {ctx, cache} =
            case Map.fetch(cache, run_id) do
              {:ok, ctx} ->
                {ctx, cache}

              :error ->
                ctx = %{
                  context_for_items(state, run_id, Map.get(items_by_run, run_id, []), marker)
                  | view_first?: run_id == first_run,
                    pending?: run_id == pending_run
                }

                {ctx, Map.put(cache, run_id, ctx)}
            end

          offset =
            case anchor do
              {^id, line, _} when not follow? -> line
              _ -> 0
            end

          {block, used} =
            state
            |> rows(ctx, id, width)
            |> window(offset, left, follow?, state, width, selected?(state, id))

          first = if follow? and used > 0, do: item_index, else: first

          if block,
            do: {:cont, {[block | blocks], left - used, first, cache}},
            else: {:cont, {blocks, left, first, cache}}
      end)

    hidden_above? = index > 0 or match?({_, line, _} when line > 0, anchor)

    if not follow? and left > 0 and hidden_above? do
      viewport(state, width, height, true)
    else
      blocks = if follow?, do: blocks, else: Enum.reverse(blocks)
      {blocks, min(first, length(ids)), length(ids)}
    end
  end

  @doc "The visible slice of `rows` as one block, and how many rows it holds."
  def window(rows, offset, limit, follow?, state, width, selected? \\ false) do
    visible =
      cond do
        limit <= 0 -> []
        follow? -> Enum.take(rows, -limit)
        true -> rows |> Enum.drop(max(0, offset)) |> Enum.take(limit)
      end

    spans =
      visible
      |> Enum.map(&render(&1, width, state, selected?))
      |> Enum.intersperse([newline(state)])
      |> List.flatten()

    {if(visible == [], do: nil, else: %Block.RichText{spans: spans}), length(visible)}
  end

  defp newline(state), do: %Span{text: safe("\n", state), style: style_of(:plain, state)}

  # One row spec to spans: the right-aligned group placed against the right
  # margin when it fits (dropped when it does not), the row clipped to the
  # width, the fill painted from its column to the margin, the selection rail
  # in the first cell, and neighbouring spans of one style merged.
  defp render(%{segs: segs, fill: fill} = row, width, state, selected?) do
    policy = state.capabilities.ambiguous_width
    avail = max(1, width - 1)

    {left, right} =
      case List.last(segs) do
        {:right, right} -> {Enum.drop(segs, -1), right}
        _ -> {segs, []}
      end

    left = Enum.reject(left, fn {text, _} -> text == "" end)
    right = Enum.reject(right, fn {text, _} -> text == "" end)
    left_cells = Markdown.segments_cells(left, policy)
    right_cells = Markdown.segments_cells(right, policy)

    keep_right? = Map.get(row, :keep_right, false)
    room = avail - 2 - right_cells

    segs =
      cond do
        right != [] and left_cells + 2 + right_cells <= avail ->
          left ++ [{String.duplicate(" ", avail - left_cells - right_cells), :plain}] ++ right

        keep_right? and right != [] and room >= div(avail, 2) ->
          left = ellipsis(left, room, policy)
          used = Markdown.segments_cells(left, policy)
          left ++ [{String.duplicate(" ", avail - used - right_cells), :plain}] ++ right

        keep_right? ->
          ellipsis(left, avail, policy)

        true ->
          clip(left, avail, policy)
      end

    fill = fill || if(selected?, do: {@margin, :hover})

    segs =
      case fill do
        nil ->
          segs

        {_, _} ->
          used = Markdown.segments_cells(segs, policy)
          if used < avail, do: segs ++ [{String.duplicate(" ", avail - used), :plain}], else: segs
      end

    segs = if selected?, do: with_rail(segs, state, policy), else: segs
    segs = if segs == [], do: [{" ", :plain}], else: segs

    segs
    |> backgrounds(fill, policy)
    |> Enum.map(fn {text, key, background} -> {text, style_of(key, state, background)} end)
    |> Enum.chunk_by(&elem(&1, 1))
    |> Enum.map(fn [{_, style} | _] = group ->
      %Span{text: safe(Enum.map_join(group, &elem(&1, 0)), state), style: style}
    end)
  end

  # `clip/3` with a `…` in the last cell when anything was cut.
  defp ellipsis(segs, width, policy) do
    if Markdown.segments_cells(segs, policy) <= width do
      segs
    else
      kept = segs |> clip(max(width - 1, 0), policy) |> trim_trailing_space()

      case List.last(kept) do
        {_, key} -> kept ++ [{"…", key}]
        nil -> [{"…", :plain}]
      end
    end
  end

  defp trim_trailing_space(segs) do
    case List.last(segs) do
      {text, key} ->
        case String.trim_trailing(text) do
          "" -> segs |> Enum.drop(-1) |> trim_trailing_space()
          trimmed -> List.replace_at(segs, -1, {trimmed, key})
        end

      nil ->
        segs
    end
  end

  defp clip(segs, width, policy) do
    {kept, _} =
      Enum.reduce_while(segs, {[], 0}, fn {text, key}, {acc, used} ->
        cells = Width.cells(text, policy)

        cond do
          used + cells <= width ->
            {:cont, {[{text, key} | acc], used + cells}}

          used >= width ->
            {:halt, {acc, used}}

          true ->
            {taken, _rest, taken_cells} = Width.take_cells(text, width - used, policy)
            {:halt, {[{taken, key} | acc], used + taken_cells}}
        end
      end)

    Enum.reverse(kept)
  end

  # The rail replaces the row's first cell, which is always indentation.
  defp with_rail([{text, key} | rest], state, policy) do
    rail = [{rail_glyph(state), {:role, :accent, []}}]

    case Width.take_cells(text, 1, policy) do
      {" ", tail, 1} -> rail ++ if(tail == "", do: rest, else: [{tail, key} | rest])
      _ -> rail ++ [{text, key} | rest]
    end
  end

  defp with_rail([], state, _policy), do: [{rail_glyph(state), {:role, :accent, []}}]

  # Each segment with the background it sits on: the fill from its column
  # onwards, nothing before it.
  defp backgrounds(segs, nil, _policy), do: Enum.map(segs, fn {text, key} -> {text, key, nil} end)

  defp backgrounds(segs, {from, background}, policy) do
    {out, _} =
      Enum.reduce(segs, {[], 0}, fn {text, key}, {acc, column} ->
        cells = Width.cells(text, policy)

        cond do
          column >= from ->
            {[{text, key, background} | acc], column + cells}

          column + cells <= from ->
            {[{text, key, nil} | acc], column + cells}

          true ->
            {head, tail, head_cells} = Width.take_cells(text, from - column, policy)

            {[{tail, key, background}, {head, key, nil} | acc],
             column + head_cells + Width.cells(tail, policy)}
        end
      end)

    out |> Enum.reverse() |> Enum.reject(fn {text, _, _} -> text == "" end)
  end

  # --- styles ----------------------------------------------------------------------------------------

  @syntax %{
    keyword: :agent_lane_2,
    string: :agent_lane_1,
    number: :agent_lane_3,
    atom: :agent_lane_3,
    type: :agent_lane_5,
    function: :text_primary,
    variable: :agent_lane_4,
    comment: :text_faint,
    punct: :text_muted,
    plain: :text_primary,
    add: :success,
    del: :error,
    hunk: :info,
    meta: :text_muted
  }

  @doc false
  def style_of(key, state, background \\ nil)

  def style_of(key, state, background) do
    base = key_style(key, state)

    # A chip keeps its own surface on a card (pass71 V2: the code card's
    # language chip).
    case base.background == nil && background && surface(background, state) do
      falsy when falsy in [nil, false] -> base
      color -> %{base | background: color}
    end
  end

  defp key_style(:plain, state), do: tint(:text_primary, state)
  defp key_style(:text, state), do: tint(:text_primary, state)
  defp key_style(:muted, state), do: tint(:text_muted, state)
  defp key_style(:faint, state), do: tint(:text_faint, state)
  defp key_style(:strong, state), do: tint(:text_primary, state, [:bold])
  defp key_style(:em, state), do: tint(:text_primary, state, [:italic])
  defp key_style(:strong_em, state), do: tint(:text_primary, state, [:bold, :italic])

  defp key_style(:code, state),
    do: %{tint(:text_primary, state) | background: surface(:chip, state)}

  defp key_style(:link, state), do: tint(:info, state, [:underlined])
  defp key_style(:url, state), do: tint(:text_faint, state)
  defp key_style(:heading, state), do: tint(:text_primary, state, [:bold])
  defp key_style(:subheading, state), do: tint(:text_primary, state, [:bold])
  defp key_style(:bullet, state), do: tint(:text_muted, state)
  defp key_style(:number, state), do: tint(:text_muted, state)
  defp key_style(:quote_rail, state), do: tint(:text_ghost, state)
  defp key_style(:quote, state), do: tint(:text_muted, state, [:italic])
  defp key_style(:rule, state), do: tint(:text_ghost, state)
  defp key_style(:table_head, state), do: tint(:text_primary, state, [:bold])

  defp key_style(:code_lang, state),
    do: %{tint(:text_muted, state) | background: surface(:chip, state)}

  defp key_style(:code_text, state), do: tint(:text_primary, state)
  defp key_style(:user_rail, state), do: tint(:accent, state)
  defp key_style({:syntax, kind}, state), do: tint(Map.get(@syntax, kind, :text_primary), state)

  defp key_style({:role, {:tone, _kind, _tone} = role, modifiers}, state),
    do: Draw.style(role, state, modifiers)

  defp key_style({:role, role, modifiers}, state), do: tint(role, state, modifiers)
  defp key_style(_other, state), do: tint(:text_primary, state)

  defp tint(role, state, modifiers \\ []) do
    %{RunRow.tinted(role, state) | background: nil, modifiers: modifiers}
  end

  # Card surfaces, from the theme's backgrounds; nothing in monochrome.
  defp surface(:user_card, state), do: background(:hover, state)
  defp surface(:code_card, state), do: background(:card, state)
  defp surface(:chip, state), do: background(:hover, state)
  defp surface(:hover, state), do: background(:hover, state)
  defp surface(:error_card, state), do: background(:chip_err, state)

  defp background(role, state), do: Theme.style(role, state.capabilities).background

  # Re-escape complete clusters in source-sized chunks, then concatenate under
  # SafeText's larger escaped-output budget.
  defp safe(text, state) do
    limits = limits(state)

    if byte_size(text) <= limits.input_bytes do
      {:ok, safe} = SafeText.external(text, limits)
      safe
    else
      text
      |> String.graphemes()
      |> Enum.chunk_while(
        {[], 0},
        fn grapheme, {parts, bytes} ->
          if bytes + byte_size(grapheme) > limits.input_bytes do
            {:cont, parts |> Enum.reverse() |> Enum.join(), {[grapheme], byte_size(grapheme)}}
          else
            {:cont, {[grapheme | parts], bytes + byte_size(grapheme)}}
          end
        end,
        fn {parts, _} -> {:cont, parts |> Enum.reverse() |> Enum.join(), {[], 0}} end
      )
      |> Enum.map(fn chunk ->
        {:ok, safe} = SafeText.external(chunk, limits)
        safe
      end)
      |> SafeText.concat()
    end
  end
end
