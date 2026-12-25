defmodule SwarmCodeCLI.UI.Projector.Panel.Model do
  @moduledoc """
  What the side panel says, derived from the read model (pass72 P1-P5, R1-R7).

  Pure: every fact comes from the run and agent summaries, the pending
  interactions and the transcript the read model already holds. The pass-72
  wire fields (owner S: an agent's `now`, `lane`, `finding`, `finding_refs`,
  `files_changed`, a run's `needs_you`, `reported`/`total`, the kind facts)
  are read through `Map.get/3` with a default, so the panel works before and
  after they arrive; what is not known is left out, never invented (R5).
  """
  alias SwarmCodeCLI.UI.DataSource.Lane
  alias SwarmCodeCLI.UI.MainView
  alias SwarmCodeCLI.UI.Projector.Support
  alias SwarmCodeCLI.UI.Projector.Panel.{Draw, Glyph, Name}
  alias SwarmCodeCLI.UI.Projector.Inspector.{Hive, Words}

  # `:turn_limit` is the client's own (pass 75): the wire says `done` with
  # `stop_reason: "turn_budget"`, never a new state.
  @p3 [
    :working,
    :thinking,
    :waiting,
    :needs_you,
    :done,
    :failed,
    :queued,
    :paused,
    :stopped,
    :turn_limit
  ]
  @lane_kinds [:think, :tools, :write, :you, :idle, :fail]
  @live [:queued, :running, :streaming, :waiting_question, :waiting_approval, :paused, :retrying]

  # ------------------------------------------------------------------ runs

  @doc """
  The run the transcript shows (R4), or `nil`. While a deep research is selected
  there is no run to act on (`Support.run/1`), but what only shows one, the strip
  and the palette's agents, stays on the conversation's newest.
  """
  def in_chat(state), do: Support.run(state) || newest(state)

  defp newest(state) do
    state
    |> MainView.entries()
    |> Enum.flat_map(& &1.runs)
    |> Enum.max_by(&{&1.created_sequence, &1.id}, fn -> nil end)
  end

  @doc """
  The runs the panel draws, in display order: the run in chat first, then the
  other live runs, newest first. Superseded runs never show.
  """
  def runs(state) do
    chat = in_chat(state)

    others =
      state.read_model.runs
      |> Map.values()
      |> Enum.filter(&(&1.state in @live))
      |> Enum.reject(&(chat && &1.id == chat.id))
      |> Enum.sort_by(&{-&1.created_sequence, &1.id})

    if chat, do: [chat | others], else: others
  end

  @doc """
  Finished runs of the chat on screen, newest first, not counting the one in
  chat: the first `limit` of them, or with `:counts` (pass 75)
  `%{count: n, stopped: s, finished: f}` over all of them.
  """
  def earlier(state, limit \\ 3) do
    chat = in_chat(state)
    conversation = chat && chat.conversation_id

    state.read_model.runs
    |> Map.values()
    |> Enum.filter(&(&1.conversation_id == conversation and &1.state not in @live))
    |> Enum.reject(&(&1.state == :superseded or (chat && &1.id == chat.id)))
    |> Enum.sort_by(&{-&1.created_sequence, &1.id})
    |> then(&if(limit == :counts, do: counts(&1), else: Enum.take(&1, limit)))
  end

  # pass 75 (7.5): the panel draws no earlier run of its own, only one worded
  # row, so every earlier run is beyond its window: how many, how many
  # failed or were stopped, how many finished.
  defp counts(runs) do
    %{
      count: length(runs),
      stopped: Enum.count(runs, &(&1.state in [:failed, :stopped])),
      finished: Enum.count(runs, &(&1.state == :done))
    }
  end

  @doc "The run kind the theme knows (`:chat` is the assistant, `:consensus` the judge)."
  def kind(%{kind: :chat}), do: :assistant
  def kind(%{kind: :consensus}), do: :consensus_judge
  def kind(%{kind: kind}), do: kind

  @doc "The theme role of a run kind's mark."
  def kind_role(run) do
    case kind(run) do
      :assistant -> :text_primary
      :goal -> :run_goal
      :swarm -> :run_swarm
      :workflow -> :run_workflow
      :research -> :run_research
      :consensus_judge -> :run_consensus_judge
      :ultra -> :run_ultra
    end
  end

  @doc "Elapsed milliseconds of a run or an agent, up to now while it lives."
  def elapsed(%{started_at: s} = item, state) when is_integer(s) and s > 0 do
    finish = Map.get(item, :finished_at)

    cond do
      is_integer(finish) and finish >= s -> finish - s
      is_integer(state.now) and state.now >= s -> state.now - s
      true -> nil
    end
  end

  def elapsed(item, _state) do
    case Map.get(item, :elapsed_ms) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> nil
    end
  end

  @doc "`02:14` (a run's clock, R4 header)."
  def clock(nil), do: nil

  def clock(ms) do
    s = div(ms, 1000)
    m = div(s, 60)

    if m >= 60,
      do: "#{div(m, 60)}:#{pad2(rem(m, 60))}:#{pad2(rem(s, 60))}",
      else: "#{pad2(m)}:#{pad2(rem(s, 60))}"
  end

  @doc "`1:44` (an agent's elapsed)."
  def short_clock(nil), do: nil

  def short_clock(ms) do
    s = div(ms, 1000)
    m = div(s, 60)
    if m >= 60, do: "#{div(m, 60)}h#{pad2(rem(m, 60))}", else: "#{m}:#{pad2(rem(s, 60))}"
  end

  @doc "Tokens with `k` and no decimals under 100k (R6)."
  def tokens(n) when not is_integer(n) or n <= 0, do: nil
  def tokens(n) when n < 1_000, do: Integer.to_string(n)
  def tokens(n) when n < 1_000_000, do: "#{div(n + 500, 1000)}k"
  def tokens(n), do: :erlang.float_to_binary(n / 1_000_000, decimals: 1) <> "M"

  @doc """
  `$0.14` (pass 75, R9): a price is two decimals whatever it is, `$0.00`
  included; nil when unpriced (nil, or anything that is not a number), so
  the caller draws tokens instead.
  """
  def money(nil), do: nil
  def money(x) when is_number(x), do: "$" <> :erlang.float_to_binary(x / 1, decimals: 2)
  def money(_), do: nil

  defp pad2(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  defp tokens_of(agent) do
    case agent.tokens do
      n when is_integer(n) and n > 0 -> n
      _ -> token_count(agent)
    end
  end

  @doc "Tokens in and out of a run or agent."
  def token_count(item), do: (Map.get(item, :tokens_in) || 0) + (Map.get(item, :tokens_out) || 0)

  # ---------------------------------------------------------------- agents

  @doc """
  The run's agents as panel rows, in panel order: the lead (or the one
  assistant of a chat turn) first, then the agents under it by depth and start.
  Each is a map of what R1 allows the panel to say.
  """
  def agents(state, run) do
    lanes = state |> Hive.lanes_for(run) |> Enum.map(&with_run_facts(&1, run))
    pending = pending(state, run)
    subs = Enum.reject(lanes, &lead?/1)
    affixes = affixes(Enum.map(subs, &Hive.name/1))

    {views, _} =
      Enum.map_reduce(lanes, 0, fn agent, index ->
        lead? = lead?(agent)
        view = view(agent, run, lanes, pending, affixes, if(lead?, do: nil, else: index), state)
        {view, if(lead?, do: index, else: index + 1)}
      end)

    Enum.map(views, &Map.put(&1, :status_text, status_text(&1, views, state)))
  end

  defp lead?(%{role: role}), do: role in [:lead, :assistant]

  # A chat turn's one assistant stands for the run: the run summary carries
  # its sentence and lane.
  @run_facts [:lane, :now, :finding, :finding_refs, :files_changed, :activity]

  defp with_run_facts(%{role: :assistant, id: id} = agent, %{id: id} = run) do
    Enum.reduce(@run_facts, agent, fn key, acc ->
      case {Map.get(acc, key), Map.get(run, key)} do
        {nil, value} when not is_nil(value) -> Map.put(acc, key, value)
        _ -> acc
      end
    end)
  end

  defp with_run_facts(agent, _run), do: agent

  defp view(agent, run, lanes, pending, affixes, index, state) do
    asks = Enum.filter(pending, &asks_for?(&1, agent, lanes))
    p3 = p3_state(agent, lanes, asks)
    name = Hive.name(agent)

    %{
      id: agent.id,
      run_id: run.id,
      name: name,
      # pass73 T10: one name everywhere (`Panel.Name`); narrow rows cut it.
      display: Name.display(agent, affixes, run),
      role: agent.role,
      depth: Map.get(agent, :depth, 0),
      parent_id: Map.get(agent, :parent_id),
      name_role: name_role(agent, run, index),
      lane_role: lane_role(agent, run, index),
      state: p3,
      raw_state: agent.state,
      needs_you?: p3 == :needs_you,
      asks: asks,
      lane: lane(agent, state.now),
      now: now(agent),
      finding: finding(agent, state),
      refs: refs(agent, state),
      files_changed: agent.files_changed,
      error: present(agent.error),
      error_kind: Map.get(agent, :error_kind),
      retry_at: Map.get(agent, :retry_at),
      elapsed: Lane.elapsed_ms(agent, state.now) || elapsed(agent, state),
      started_at: Map.get(agent, :started_at),
      finished_at: Map.get(agent, :finished_at),
      tokens: tokens_of(agent),
      cost: Map.get(agent, :cost_usd),
      # pass 75: turns, the Summarizer's line, the turn-limit agent's last
      # words, and what the V2 row draws from them.
      turn: Map.get(agent, :turn),
      max_turns: Map.get(agent, :max_turns),
      last_words: Map.get(agent, :last_words),
      summary: Map.get(agent, :summary),
      summary_rev: Map.get(agent, :summary_rev),
      revision: Map.get(agent, :revision),
      lane_at: Map.get(agent, :lane_at),
      # Runs in frames: whether its own copy of the project has changes, its
      # tool calls (`Lane.calls_window/4`) and what it last said.
      changes_stat: Map.get(agent, :changes_stat),
      calls: Map.get(agent, :calls, ""),
      calls_at: Map.get(agent, :calls_at),
      said: Map.get(agent, :said),
      title?: Name.ai_title?(agent),
      figure: figure(agent, p3, state.now, state),
      attention: attention(p3, p3 in [:working, :thinking] and quiet?(agent, state.now))
    }
  end

  @doc """
  The figure at the end of a V2 agent row (6.4), in this precedence: a
  turn-limit stop's `✗ 30/30`, a working agent's `quiet 1m` after 60 s
  without an event, its `turn/max_turns` (warning from 80 %), else nil.
  """
  @spec figure(map(), atom(), non_neg_integer(), map()) :: {String.t(), atom()} | nil
  def figure(agent, p3, now_ms, state) do
    max_turns = Map.get(agent, :max_turns)
    turn = Map.get(agent, :turn) || 0

    cond do
      p3 == :turn_limit and is_integer(max_turns) ->
        {Glyph.get(:turn_limit, state) <> " #{max_turns}/#{max_turns}", :error}

      p3 in [:working, :thinking] and quiet?(agent, now_ms) ->
        {"quiet #{div(now_ms - agent.lane_at, 60_000)}m", :warning}

      is_integer(max_turns) and max_turns > 0 ->
        {"#{turn}/#{max_turns}", if(turn / max_turns >= 0.8, do: :warning, else: :text_muted)}

      true ->
        nil
    end
  end

  defp quiet?(agent, now_ms),
    do:
      is_integer(Map.get(agent, :lane_at)) and is_integer(now_ms) and
        now_ms - agent.lane_at >= 60_000

  @doc """
  How much a row needs the eye (6.2), lowest first: needs you, stopped
  (failed, turn limit, stopped), quiet, working, waiting, the rest.
  """
  @spec attention(atom(), boolean()) :: 0..5
  def attention(:needs_you, _quiet?), do: 0
  def attention(p3, _quiet?) when p3 in [:failed, :turn_limit, :stopped], do: 1
  def attention(p3, true) when p3 in [:working, :thinking], do: 2
  def attention(p3, _quiet?) when p3 in [:working, :thinking], do: 3
  def attention(:waiting, _quiet?), do: 4
  def attention(_p3, _quiet?), do: 5

  @doc """
  The words after the name on a V2 agent row (5.8) and their role: a request
  says `asks you` or `wants to run`; else the Summarizer's line while AI
  status lines are on; else the Lead's waiting words (a harness fact); else
  the rule sentence, faint. The held summary is drawn whatever its
  `summary_rev` (the daemon sends only one it still holds, D-S5).
  """
  @spec status_text(map(), [map()], map()) :: {String.t(), atom()}
  def status_text(view, views, state) do
    cond do
      view.state == :needs_you ->
        {if(asks_question?(view), do: "asks you", else: "wants to run"), :text_muted}

      Map.get(state, :agent_summaries?, true) and is_binary(view.summary) and
          String.trim(view.summary) != "" ->
        {view.summary, :text_muted}

      view.role == :lead and view.state == :waiting ->
        {lead_words(view, views), :text_muted}

      true ->
        {elem(sentence(view, state, true), 0), :text_faint}
    end
  end

  defp asks_question?(%{asks: [%{verb: :question} | _]}), do: true
  defp asks_question?(%{asks: [], raw_state: :waiting_question}), do: true
  defp asks_question?(_view), do: false

  # The daemon's `now` for a waiting Lead, in the panel's words: a count reads
  # `waiting for 2`, one agent's slug its name (`waiting on Docs accuracy`).
  defp lead_words(view, views) do
    now = view.now || now_sentence(view)

    case Regex.run(~r/^waiting on (\d+) agents$/, now) do
      [_, n] ->
        "waiting for " <> n

      nil ->
        case now do
          "waiting on " <> slug ->
            case Enum.find(views, &(&1.name == slug and &1.id != view.id)) do
              %{display: display} -> "waiting on " <> display
              nil -> now
            end

          _ ->
            now
        end
    end
  end

  # Name colours (R11): lane colours for agents only; the lead and the one
  # assistant in text weight, the judge in its own role.
  defp name_role(%{role: role}, _run, _index) when role in [:lead, :assistant], do: :text_primary
  defp name_role(%{role: :judge}, _run, _index), do: :text_muted
  defp name_role(_agent, %{kind: :goal}, _index), do: :run_goal
  defp name_role(_agent, _run, index), do: lane_colour(index)

  defp lane_role(%{role: role}, _run, _index) when role in [:lead, :assistant], do: :text_primary
  defp lane_role(%{role: :judge}, _run, _index), do: :text_muted
  defp lane_role(_agent, %{kind: :goal}, _index), do: :run_goal
  defp lane_role(_agent, _run, index), do: lane_colour(index)

  defp lane_colour(nil), do: :text_primary
  defp lane_colour(index), do: :"agent_lane_#{rem(index, 5) + 1}"

  @doc """
  The agent's state in the one set (P3, R9). The wire's own P3 value wins;
  otherwise it is read off the domain state: waiting on you is `:needs_you`,
  a lead running while its agents run is `:waiting` (on them), a model call
  in flight is `:thinking`, tools are `:working`.
  """
  def p3_state(agent, lanes, asks \\ []) do
    explicit = Map.get(agent, :activity) || agent.panel_state

    # The wire's own P3 state wins (owner S); `:working` is also its default,
    # so it is trusted only while the agent really runs.
    trusted? =
      explicit in @p3 and
        (explicit != :working or agent.state in [:running, :retrying])

    cond do
      # pass 75: a turn-limit stop is a stop (the wire's `done` + reason).
      Map.get(agent, :stop_reason) == "turn_budget" -> :turn_limit
      # A request that waits on the user wins over a live wire state (the
      # wire's default `:working` can lag the pending interaction).
      asks != [] and explicit not in [:done, :failed, :stopped] -> :needs_you
      trusted? -> explicit
      asks != [] -> :needs_you
      Words.waiting?(agent.state) -> :needs_you
      agent.state == :failed -> :failed
      agent.state in [:stopped, :interrupted, :superseded] -> :stopped
      agent.state == :done -> :done
      agent.state == :queued -> :queued
      agent.state == :paused -> :paused
      lead?(agent) and waiting_on_others?(agent, lanes) -> :waiting
      agent.state == :streaming -> :thinking
      true -> :working
    end
  end

  defp waiting_on_others?(lead, lanes) do
    lead.state in [:running, :streaming] and
      Enum.any?(lanes, fn a ->
        a.id != lead.id and
          a.state in [:running, :streaming, :waiting_approval, :waiting_question]
      end) and lead.state != :streaming
  end

  @doc "The state word (R9: every glyph is followed by its word in full mode)."
  def word(:working), do: "working"
  def word(:thinking), do: "thinking"
  def word(:waiting), do: "waiting"
  def word(:needs_you), do: "needs you"
  def word(:done), do: "done"
  def word(:failed), do: "failed"
  def word(:stopped), do: "stopped"
  def word(:queued), do: "queued"
  def word(:paused), do: "paused"
  def word(:turn_limit), do: "turn limit"

  @doc "The role of a state's glyph (R11)."
  def glyph_role(:needs_you), do: :warning
  def glyph_role(:failed), do: :error
  def glyph_role(:done), do: :success
  def glyph_role(:turn_limit), do: :error
  def glyph_role(state) when state in [:working, :thinking], do: :text_primary
  def glyph_role(:queued), do: :text_faint
  def glyph_role(_), do: :text_muted

  @doc "The role of a state's word."
  def word_role(:needs_you), do: :warning
  def word_role(:failed), do: :error
  def word_role(:done), do: :success
  def word_role(:turn_limit), do: :error
  def word_role(_), do: :text_muted

  # --------------------------------------------------------- the sentence

  @doc """
  The one sentence an agent row carries (R2): what it asks > its failure and
  retry > its finding once done > what it does now. `compact?` picks the
  action form of the request (`approve: mix test …`) over the short one
  (`wants to run a command`, since the band carries the text in full mode).
  """
  def sentence(view, state, compact? \\ false) do
    cond do
      view.state == :needs_you ->
        {ask_sentence(view, compact?), :warning}

      view.state == :failed ->
        {failure(view, state), :error}

      view.state == :done and view.finding ->
        {view.finding, :text_primary}

      true ->
        {now_sentence(view), :text_primary}
    end
  end

  defp ask_sentence(%{asks: [ask | _]}, true), do: answer_verb("approve: " <> ask.text, ask)
  defp ask_sentence(%{asks: [ask | _]}, false), do: short_ask(ask)
  defp ask_sentence(_view, _compact?), do: "waiting for your answer"

  defp answer_verb("approve: " <> text, %{verb: :question}), do: "answer: " <> text
  defp answer_verb(text, _ask), do: text

  @doc "What a pending interaction asks for, in five words (the full row)."
  def short_ask(%{verb: :question}), do: "waiting for your answer"
  def short_ask(%{verb: :command}), do: "wants to run a command"
  def short_ask(%{verb: :edit}), do: "wants to edit a file"
  def short_ask(%{verb: :workflow}), do: "wants to run a workflow"
  def short_ask(%{verb: {:tool, tool}}), do: "wants to use " <> tool
  def short_ask(%{kind: :question}), do: "waiting for your answer"
  def short_ask(%{approval: %{tool: "run_command"}}), do: "wants to run a command"
  def short_ask(%{approval: %{tool: "workflow_run"}}), do: "wants to run a workflow"

  def short_ask(%{approval: %{tool: tool}})
      when tool in ["edit_file", "write_file", "edit_files"],
      do: "wants to edit a file"

  def short_ask(%{approval: %{tool: tool}}) when is_binary(tool) and tool != "",
    do: "wants to use " <> tool

  def short_ask(_ask), do: "needs your permission"

  @doc "The literal request (R3): the command, `edit <path>`, or the question."
  def request(%{kind: :question, question: %{prompt: prompt}}) when is_binary(prompt),
    do: first_line(prompt)

  # pass73 T10: a command is one line here, flattened, however many lines it
  # has (the owner's `curl … | python3 -c "` ran across four band rows); the
  # card and the overlay show it whole.
  def request(%{approval: %{command: command}}) when is_binary(command) and command != "",
    do: flat(command)

  def request(%{approval: %{tool: tool, arguments_preview: preview}} = item)
      when tool in ["edit_file", "write_file", "edit_files"] do
    # The text of a call too long for its arguments begins with its files.
    facts = SwarmCodeCLI.UI.Projector.ApprovalCard.facts(item)

    "edit " <>
      (facts.path || (facts.text && first_line(facts.text)) || files(facts.arguments) ||
         path_of(preview))
  end

  def request(%{approval: %{tool: "run_command", arguments_preview: preview}})
      when is_binary(preview) do
    case Jason.decode(preview) do
      {:ok, %{"command" => command}} when is_binary(command) ->
        flat(command)

      # The service's own text of a long call, whatever that quotes.
      _ when binary_part(preview, 0, 1) != "{" ->
        flat(preview)

      _ ->
        # The closing quote may be past an older service's cut.
        case Regex.run(~r/"command"\s*:\s*"((?:[^"\\]|\\.)*)/, preview) do
          [_, command] -> command |> unescape() |> flat()
          _ -> flat(preview)
        end
    end
  end

  # pass73 G2 (QA Q2-07): the workflow by its command, not "workflow_run {…}".
  def request(%{approval: %{tool: "workflow_run"}} = item) do
    case SwarmCodeCLI.UI.Projector.ApprovalCard.facts(item) do
      %{text: "name: " <> name} -> workflow_request(first_line(name))
      %{text: text} when is_binary(text) -> "a workflow"
      %{arguments: arguments} -> workflow_request(arguments["name"])
    end
  end

  def request(%{approval: %{arguments_preview: preview, tool: tool}}) when is_binary(preview),
    do: String.trim(tool <> " " <> first_line(preview))

  def request(%{text: text}) when is_binary(text), do: first_line(text)
  def request(_), do: ""

  defp files(%{"files" => [_ | _] = files}) do
    names = for %{"path" => path} when is_binary(path) <- files, do: path
    several = if length(files) > 1, do: "#{length(files)} files: ", else: ""
    if names != [], do: several <> Enum.join(names, ", ")
  end

  defp files(_arguments), do: nil

  defp workflow_request(name) when is_binary(name) and name != "",
    do: "/" <> (name |> String.trim() |> String.trim_leading("/"))

  defp workflow_request(_name), do: "a one-off workflow"

  @doc "What an ask says, in at most `rows` rows; of a request that says how much is missing."
  def ask_rows(%{verb: :question}, text, cells, rows, state),
    do: Draw.wrap(text, cells, rows, state)

  # The run's own list has only the start of a long command; the approval has more
  # of it, or the size of all of it.
  def ask_rows(ask, text, cells, rows, state) do
    item =
      if ask.verb == :command,
        do:
          state.read_model.interactions
          |> Map.values()
          |> Enum.find(&(&1.kind == :approval and &1.id == ask.id))

    ref = item && item.approval && item.approval.arguments_detail_ref
    text = if item, do: request(item), else: text
    Draw.quoted(text, cells, rows, state, ref && ref.total_bytes)
  end

  @doc "`text` on one line: its lines joined by a space, runs of blanks as one."
  def flat(text) when is_binary(text),
    do: text |> String.replace(~r/\s+/u, " ") |> String.trim()

  def flat(_), do: ""

  # A JSON string cut by the preview's byte limit does not decode; its
  # escapes are read here so the band never shows `\n` for a line break.
  defp unescape(text) do
    Regex.replace(~r/\\(["\\\/nrt])/, text, fn
      _, "n" -> "\n"
      _, "r" -> "\n"
      _, "t" -> " "
      _, other -> other
    end)
  end

  defp path_of(preview) when is_binary(preview) do
    case Regex.run(~r/"(?:path|file_path|file)"\s*:\s*"([^"]+)"/, preview) do
      [_, path] -> path
      _ -> first_line(preview)
    end
  end

  defp path_of(_), do: ""

  defp failure(view, state) do
    base = view.error || "failed"

    retry =
      case view.retry_at do
        at when is_integer(at) and is_integer(state.now) and at > state.now ->
          " · retry in #{div(at - state.now + 999, 1000)} s"

        _ ->
          ""
      end

    first_line(base) <> retry
  end

  # With no words of its own the row says only what is not already the state
  # word; `""` leaves the sentence out.
  # A stopped agent's last `now` is no longer true, so it is not shown; the
  # state word already says "stopped" (pass72 G20, QA Q23: "stopped stopped").
  defp now_sentence(%{state: :stopped}), do: "before it finished"
  defp now_sentence(%{state: :turn_limit} = view), do: view.now || "no answer: turn limit"

  defp now_sentence(view) do
    view.now ||
      case view.state do
        :waiting -> "waiting on the others"
        :queued -> "not started yet"
        :stopped -> "before it finished"
        :done -> "finished"
        _ -> ""
      end
  end

  # The server's own words, never an internal label: the isolation notice
  # ("isolated in swarm/…") and ids are not sentences (owner bug, P1).
  defp now(agent) do
    superseded =
      if Map.get(agent, :launched_by_superseded, false),
        do: SwarmCodeCLI.UI.SafeText.value(SwarmCodeCLI.UI.SafeText.chrome(:superseded_child))

    [superseded, agent.now, agent.step]
    |> Enum.map(&present/1)
    |> Enum.find(&sentence?/1)
    |> then(&(&1 && first_line(&1)))
  end

  # A step that only names a state is not a sentence ("queued queued").
  @bare_words ~w(queued running done failed waiting thinking working streaming paused stopped)

  @doc "Whether `text` may be shown as an agent's sentence (no isolation or branch text)."
  def sentence?(nil), do: false

  def sentence?(text) do
    String.downcase(text) not in @bare_words and
      not String.starts_with?(text, "isolated in ") and
      not Regex.match?(~r/\bswarm\/[0-9a-f]{6,}/, text)
  end

  # ------------------------------------------------------------- findings

  @doc "The agent's finding: the wire's, else the first sentence of its last report."
  # pass 75: a turn-limit stop has no finding (its last words are not one).
  def finding(%{stop_reason: "turn_budget"}, _state), do: nil

  def finding(agent, state) do
    case present(agent.finding) do
      nil -> agent |> reports(state) |> Enum.find_value(&first_sentence/1)
      text -> first_line(text)
    end
  end

  @doc "Up to five `path:line` references (the wire's, else parsed from the report)."
  def refs(agent, state) do
    case agent.finding_refs do
      [_ | _] = refs -> Enum.take(refs, 5)
      _ -> agent |> reports(state) |> Enum.find(&first_sentence/1) |> parse_refs()
    end
  end

  @ref ~r/(?<![\w\/])((?:[\w.-]+\/)*[\w.-]+\.[a-z]{1,5}:\d+)/

  defp parse_refs(nil), do: []

  defp parse_refs(text) do
    @ref
    |> Regex.scan(text)
    |> Enum.map(fn [_, ref | _] -> Path.basename(ref) end)
    |> Enum.uniq()
    |> Enum.take(5)
  end

  # A chat turn's one assistant stands for the run: its report is the answer.
  # The agent's last three texts, newest first: the newest can be only the
  # branch notice the engine appends to a worker's report.
  defp reports(%{state: :done, id: id, role: :assistant}, state),
    do: texts(state, &(&1.run_id == id and &1.role == :assistant))

  defp reports(%{state: :done, id: id}, state),
    do: texts(state, &(Map.get(&1, :agent_id) == id and &1.role != :user))

  defp reports(_agent, _state), do: []

  defp texts(state, keep?) do
    state.read_model.transcript
    |> Map.values()
    |> Enum.filter(&(&1.kind == :text and is_binary(&1.text) and keep?.(&1)))
    |> Enum.sort_by(&{&1.created_sequence, &1.id}, :desc)
    |> Enum.take(3)
    |> Enum.map(& &1.text)
  end

  defp first_sentence(text), do: sentences(text, 1)

  @doc """
  The first `n` sentences of `text` as plain words: markdown marks, headings
  and list markers dropped, whitespace folded, at most 160 characters.
  """
  def sentences(nil, _n), do: nil

  def sentences(text, n) do
    text
    |> String.replace(~r/^\s*(#+|[-*+]|\d+\.)\s+/m, "")
    |> String.replace(~r/[#*`>]+/, " ")
    |> String.split(["\n\n"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or notice?(&1) or not sentence?(&1)))
    |> case do
      [] ->
        nil

      # "The first line is:" says nothing without what follows it.
      [para, next | _] when binary_part(para, byte_size(para) - 1, 1) == ":" ->
        (para <> " " <> next)
        |> String.replace(~r/\s+/, " ")
        |> String.slice(0, 160)

      [para | _] ->
        para
        |> String.replace(~r/\s+/, " ")
        |> String.split(~r/(?<=[.!?])\s/)
        |> Enum.take(n)
        |> Enum.join(" ")
        |> String.trim()
        |> then(&if(n == 1, do: String.trim_trailing(&1, "."), else: &1))
        |> String.slice(0, 160)
    end
  end

  # The engine's own notices in a worker's report ("[Changes on branch
  # swarm/…]", "Delta patch captured: …") are not what the agent found.
  defp notice?(para),
    do: String.starts_with?(para, "[") or String.starts_with?(para, "Delta patch captured")

  # ---------------------------------------------------------------- lanes

  @doc """
  The rolling 60-second lane (P4): the wire's cells, newest last, as kinds
  `:think | :tools | :write | :you | :idle | :fail`; `nil` when the wire sent
  none (the row then carries only the sentence: an unknown lane is not drawn).
  """
  def lane(agent, now \\ nil) do
    cells = if is_list(agent.lane), do: Lane.window(agent, now, 12), else: []

    case cells do
      cells when is_list(cells) and cells != [] -> Enum.map(cells, &lane_kind/1)
      _ -> nil
    end
  end

  defp lane_kind(:wait_you), do: :you
  defp lane_kind(kind) when kind in @lane_kinds, do: kind
  defp lane_kind(kind) when is_binary(kind), do: kind |> known_kind()
  defp lane_kind(_), do: :idle

  for k <- @lane_kinds, do: defp(known_kind(unquote(Atom.to_string(k))), do: unquote(k))
  defp known_kind("thinking"), do: :think
  defp known_kind("tool"), do: :tools
  defp known_kind(_), do: :idle

  @doc "The last `n` cells of a lane, padded with idle on the left."
  def window(nil, _n), do: nil

  def window(cells, n) do
    kept = Enum.take(cells, -n)
    List.duplicate(:idle, n - length(kept)) ++ kept
  end

  # ------------------------------------------------------------ needs you

  @doc """
  What waits on you in `run`, oldest first, as asks `%{id, kind, text, verb,
  agent_id, node_id, at}`: the run summary's `needs_you` (owner S's band
  entries) when it has any, else the run's pending interactions, one per ask
  (pass 75: `UI.Question.needs/1`, every approval plus each ask's first row).
  """
  def pending(state, run) do
    case run.needs_you do
      [_ | _] = wire ->
        wire |> Enum.map(&from_wire/1) |> Enum.sort_by(&{&1.at, &1.id})

      _ ->
        state
        |> SwarmCodeCLI.UI.Question.needs()
        |> Enum.filter(&(&1.run_id == run.id))
        |> Enum.map(&from_interaction/1)
        |> Enum.sort_by(&{&1.at, &1.id})
    end
  end

  defp from_wire(entry) do
    kind = Map.get(entry, :kind, :approval)
    raw = Map.get(entry, :text) || ""
    text = if kind in [:question, :gate], do: first_line(raw), else: flat(raw)

    %{
      id: Map.get(entry, :node_id) || Map.get(entry, :agent_id) || text,
      kind: kind,
      text: text,
      verb: wire_verb(kind, text, Map.get(entry, :tool)),
      agent_id: Map.get(entry, :agent_id),
      node_id: Map.get(entry, :node_id),
      at: Map.get(entry, :requested_at) || 0,
      # pass 75 (M3): an ask's question headers and its first question's
      # option count, for the band's words; `source` gates its age (M10).
      questions: Map.get(entry, :questions) || [],
      options: Map.get(entry, :options) || 0,
      source: :wire
    }
  end

  defp wire_verb(:question, _text, _tool), do: :question
  defp wire_verb(:gate, _text, _tool), do: :question
  defp wire_verb(_kind, _text, "run_command"), do: :command
  defp wire_verb(_kind, _text, "workflow_run"), do: :workflow

  defp wire_verb(_kind, _text, tool) when tool in ["edit_file", "write_file", "edit_files"],
    do: :edit

  defp wire_verb(_kind, _text, tool) when is_binary(tool) and tool != "",
    do: {:tool, humanize(tool)}

  defp wire_verb(_kind, "edit " <> _, _tool), do: :edit
  defp wire_verb(_kind, _text, _tool), do: :command

  defp humanize(tool), do: tool |> String.replace(~r/[_.]+/u, " ") |> String.trim()

  defp from_interaction(interaction) do
    tool = interaction.approval && interaction.approval.tool

    verb =
      cond do
        interaction.kind == :question -> :question
        tool == "run_command" -> :command
        tool == "workflow_run" -> :workflow
        tool in ["edit_file", "write_file", "edit_files"] -> :edit
        is_binary(tool) and tool != "" -> {:tool, humanize(tool)}
        true -> :command
      end

    %{
      id: interaction.id,
      kind: interaction.kind,
      text: request(interaction),
      verb: verb,
      agent_id: interaction.approval && interaction.approval.agent_id,
      node_id: interaction.node_id,
      at: interaction.created_at,
      questions: [],
      options: 0,
      source: :interaction
    }
  end

  defp asks_for?(ask, agent, lanes) do
    waiting = Enum.filter(lanes, &Words.waiting?(&1.state))

    cond do
      is_binary(ask.agent_id) -> ask.agent_id == agent.id
      ask.node_id == agent.id -> true
      Enum.any?(lanes, &(&1.id == ask.node_id)) -> false
      # The op node is not an agent: the one agent waiting on you asked.
      length(waiting) == 1 -> hd(waiting).id == agent.id
      # Otherwise the lead (or the one assistant) asked.
      true -> lead?(agent)
    end
  end

  @doc """
  Of the agents in `views` waiting on you, the one whose ask is oldest: the
  one the band lists first and the approval card opens on (pass73 T10), not
  the first in the tree. `nil` when none waits.
  """
  def first_waiting(views) do
    case Enum.filter(views, & &1.needs_you?) do
      [] -> nil
      waiting -> Enum.min_by(waiting, &ask_age/1)
    end
  end

  defp ask_age(view) do
    case Map.get(view, :asks, []) do
      [] -> {1, nil}
      asks -> {0, asks |> Enum.map(&{&1.at, &1.id}) |> Enum.min()}
    end
  end

  @doc """
  Everything waiting on you across `runs`, oldest first: `{interaction, run,
  agent view}` (the agent may be nil when the read model does not hold it).
  """
  def needs(state, runs, views_by_run) do
    runs
    |> Enum.flat_map(fn run ->
      views = Map.get(views_by_run, run.id, [])

      pending(state, run)
      |> Enum.map(fn ask ->
        view = Enum.find(views, fn v -> Enum.any?(v.asks, &(&1.id == ask.id)) end)
        {ask, run, view}
      end)
    end)
    |> Enum.sort_by(fn {ask, _run, _view} -> {ask.at, ask.id} end)
  end

  # ---------------------------------------------------------------- names

  @doc """
  The prefix and suffix every sibling shares (R14), as `{prefix, suffix}`.
  An affix ends (prefix) or starts (suffix) at a `-`, `:`, `_` or space
  (`reviewer-*`, `review:*`, `*-review`), counts only for three or more
  siblings (D2's research frame keeps `reader-docs` and `reader-code`), and
  never leaves a name empty. pass72 G3 (QA Q3): the shared
  prefix is dropped too, so `reviewer-plugs` and `reviewer-auth` read
  `plugs` and `auth` instead of two identical `reviewer` rows.
  """
  def affixes(names) when length(names) < 3, do: {"", ""}

  def affixes(names) do
    prefix = names |> Enum.map(&Regex.split(~r/(?<=[-:_ ])/u, &1)) |> common() |> Enum.join()

    suffix =
      names
      |> Enum.map(&(Regex.split(~r/(?=[-:_ ])/u, &1) |> Enum.reverse()))
      |> common()
      |> Enum.reverse()
      |> Enum.join()

    cond do
      Enum.any?(names, &(byte_size(&1) <= byte_size(prefix) + byte_size(suffix))) ->
        {"", ""}

      names |> Enum.map(&Name.trim(&1, {prefix, suffix})) |> Enum.uniq() |> length() <
          length(Enum.uniq(names)) ->
        {"", ""}

      true ->
        {prefix, suffix}
    end
  end

  defp common([first | rest]) do
    first
    |> Enum.with_index()
    |> Enum.take_while(fn {part, i} -> Enum.all?(rest, &(Enum.at(&1, i) == part)) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.take(max(0, min_len([first | rest]) - 1))
  end

  defp min_len(lists), do: lists |> Enum.map(&length/1) |> Enum.min()

  # ------------------------------------------------------------- helpers

  @doc """
  A run's title on one line, without the empty parameters a workflow's
  command line carries (`/review-changes base= dimensions=a,b` reads
  `/review-changes dimensions=a,b`; pass72 G13, QA Q25).
  """
  def title(%{title: title}) when is_binary(title) do
    title
    |> first_line()
    |> String.replace(~r/(?:^|\s)[\w\-]+=(?=\s|$)/u, "")
    |> String.replace(~r/\s{2,}/u, " ")
    |> String.trim()
  end

  def title(_run), do: ""

  @doc "The first line of `text`, trimmed."
  def first_line(text) when is_binary(text),
    do: text |> String.split(["\r\n", "\n"], parts: 2) |> hd() |> String.trim()

  def first_line(_), do: ""

  def present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  def present(_), do: nil
end
