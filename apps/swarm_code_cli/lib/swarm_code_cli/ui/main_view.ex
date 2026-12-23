defmodule SwarmCodeCLI.UI.MainView do
  @moduledoc """
  Runs in frames: the runs of the conversation on screen as entries, and which
  entry the main area, the side list, the title and every key refer to. Pure.

  An entry is one piece of work: all chat turns together (the assistant), a
  workflow with the turn that wrote it, the turns of one goal, a run of its
  own, or a deep research, which has no run here (it runs in a hidden
  conversation), only what the service says of it. A conversation with one entry
  has no view to choose: `of/1` answers `:stream` and no key and no row changes.

  `Support.run/1` and the side panel's `:auto` mode ask this module, so
  `entries/1`, `many?/1` and `of/1` never ask `Support.run/1`, the panel or
  the layout.
  """
  alias SwarmCodeCLI.UI.{Keymap, Layout, State}
  alias SwarmCodeCLI.UI.DataSource.DTO.ResearchFact
  alias SwarmCodeCLI.UI.Projector.Inspector
  alias SwarmCodeCLI.UI.Projector.Inspector.Hive
  alias SwarmCodeCLI.UI.Projector.Panel.{Draw, Model}
  alias SwarmCodeCLI.UI.Reducer.Hint

  @type key :: :assistant | {:run, binary()} | {:research, binary()}
  @type entry :: %{
          key: key(),
          kind: :assistant | :swarm | :workflow | :goal | :research,
          role: atom(),
          mark: binary(),
          name: binary(),
          run: map() | nil,
          runs: [map()],
          research: ResearchFact.t() | nil,
          state: :needs_you | :working | :paused | :failed | :stopped | :done,
          request: binary(),
          started_at: non_neg_integer() | nil,
          finished_at: non_neg_integer() | nil
        }

  @typedoc "Where a message typed now goes; `key` is the entry it lands in."
  @type target :: %{
          to:
            :assistant
            | {:lead, run_id :: binary(), agent_id :: binary() | nil}
            | {:about, run_id :: binary()},
          key: key() | nil,
          role: atom(),
          name: binary(),
          hint: binary()
        }

  @live [:queued, :running, :streaming, :waiting_question, :waiting_approval, :paused, :retrying]
  @open [:needs_you, :working, :paused]

  # A run's theme kind to its entry's kind, role and name.
  @looks %{
    assistant: {:assistant, :run_assistant, "Assistant"},
    swarm: {:swarm, :run_swarm, "Swarm"},
    ultra: {:swarm, :run_ultra, "Ultra"},
    workflow: {:workflow, :run_workflow, "Workflow"},
    goal: {:goal, :run_goal, "Goal"},
    research: {:research, :run_research_frame, "Research"}
  }

  @count_cells 13

  # All runs draws this many frames.
  @listed 20

  @message_hint "Type a message, or / for commands…"
  @reads_late ". It reads this when all its agents are done."

  # -------------------------------------------------------------- entries

  @doc """
  The entries of the conversation on screen, in display order: the assistant,
  what works or waits by start, then what ended, newest end first; researches
  after the runs of either group. `[]` for any other destination.
  """
  @spec entries(State.t()) :: [entry()]
  def entries(%{entries: entries, destination: {:conversation, _}}) when is_list(entries),
    do: entries

  def entries(state) do
    {assistant, rest} =
      state
      |> groups()
      |> Enum.map(&entry(&1, state))
      |> numbered()
      |> Enum.split_with(&(&1.key == :assistant))

    {open, ended} = Enum.split_with(rest, &(&1.state in @open))

    # `rest` is in start order, the researches last.
    assistant ++
      open ++
      (ended
       |> Enum.reverse()
       |> Enum.sort_by(&{&1.research != nil, -(&1.finished_at || 0)}))
  end

  @doc """
  `state` with its entries worked out once, for a projection, which reads the
  runs many times and never changes them.
  """
  @spec with_entries(State.t()) :: State.t()
  def with_entries(state), do: %{state | entries: entries(state)}

  @doc """
  The entries All runs draws and how many it leaves out: the first 20, and an
  earlier one while the cursor is on it.
  """
  @spec listed(State.t()) :: {[entry()], non_neg_integer()}
  def listed(state) do
    {listed, rest} = state |> entries() |> Enum.split(@listed)
    {chosen, earlier} = Enum.split_with(rest, &(&1.key == state.runs_cursor))
    {listed ++ chosen, length(earlier)}
  end

  @doc "Whether the conversation on screen has two or more entries."
  @spec many?(State.t()) :: boolean()
  def many?(state), do: match?([_, _ | _], groups(state))

  @doc "The key of the entry `run_id` belongs to, or nil."
  @spec key_of(State.t(), binary()) :: key() | nil
  def key_of(state, run_id) do
    Enum.find_value(groups(state), fn %{key: key, runs: runs} ->
      if Enum.any?(runs, &(&1.id == run_id)), do: key
    end)
  end

  # The runs each entry holds, by start, then the researches. `created_sequence`
  # is when the run was created, so the order and the names' numbers never move.
  # An entry has its group's key and runs, so held entries answer for them.
  defp groups(%{entries: entries, destination: {:conversation, _}}) when is_list(entries),
    do: entries

  defp groups(%{destination: {:conversation, id}} = state),
    do: with_researches(run_groups(state, id), state, id)

  defp groups(_state), do: []

  defp run_groups(state, id) do
    runs =
      state.read_model.runs
      |> Map.values()
      |> Enum.filter(&(&1.conversation_id == id and &1.state != :superseded))
      |> Enum.sort_by(&{&1.created_sequence, &1.id})

    {authors, runs} = Enum.split_with(runs, &author?/1)
    author_ids = Enum.map(authors, & &1.id)

    {written, runs} =
      Enum.split_with(runs, &(&1.kind == :workflow and &1.parent_run_id in author_ids))

    {chat, runs} = Enum.split_with(runs, &(&1.kind in [:chat, :consensus]))
    {goals, runs} = Enum.split_with(runs, &(&1.kind == :goal))

    groups =
      Enum.map(authors, fn author ->
        group(:workflow, [author | Enum.filter(written, &(&1.parent_run_id == author.id))])
      end) ++
        (goals |> Enum.chunk_by(&(&1.request || &1.title)) |> Enum.map(&group(:goal, &1))) ++
        Enum.map(runs, &group(&1.kind, [&1]))

    groups =
      if chat == [], do: groups, else: [%{group(:assistant, chat) | key: :assistant} | groups]

    groups =
      Enum.sort_by(groups, fn %{runs: [first | _]} -> {first.created_sequence, first.id} end)

    if chat == [], do: copied(state, id) ++ groups, else: groups
  end

  # /sessions: the messages a fork copied have no run and are the assistant's, also
  # before it has a turn of its own here. A copied prompt stands for its turn: the
  # turn's id is its own, which no run's item has.
  defp copied(state, id) do
    prompt =
      state.read_model.transcript
      |> Map.values()
      |> Enum.filter(&(&1.conversation_id == id and &1.run_id == &1.id and &1.kind != :shell))
      |> Enum.max_by(&{&1.role == :user, &1.created_sequence, &1.id}, fn -> nil end)

    if prompt, do: [%{key: :assistant, look: :assistant, runs: [], prompt: prompt}], else: []
  end

  # A research is the project's. One the user started from this conversation
  # belongs to it; any other stands beside two entries, and never makes a
  # conversation with one entry into one with a view to choose.
  defp with_researches(groups, %{read_model: %{researches: []}}, _id), do: groups

  defp with_researches(groups, state, id) do
    # The service has the newest first.
    researches = Enum.reverse(state.read_model.researches)
    own = Enum.filter(researches, &(state.own_researches[&1.id] == id))
    shown = if match?([_, _ | _], groups ++ own), do: researches, else: own

    groups ++
      Enum.map(shown, &%{key: {:research, &1.id}, look: :research, runs: [], research: &1})
  end

  defp group(look, [first | _] = runs), do: %{key: {:run, first.id}, look: look, runs: runs}

  # The turn that writes a workflow; the workflow it starts is its child.
  defp author?(run),
    do: run.kind == :chat and String.starts_with?(run.title, "/create-workflow")

  defp entry(%{research: research} = group, state) do
    %{
      without_run(group, state)
      | research: research,
        state: if(ResearchFact.live?(research), do: :working, else: research.state),
        request: Model.flat(research.title),
        started_at: research.started_at,
        finished_at: research.finished_at
    }
  end

  defp entry(%{prompt: prompt} = group, state),
    do: %{
      without_run(group, state)
      | request: prompt.text |> String.slice(0, 512) |> Model.flat()
    }

  defp entry(%{key: key, look: look, runs: [first | _] = runs}, state) do
    {kind, role, name} = Map.fetch!(@looks, look)
    newest = List.last(runs)

    # The assistant is its newest live turn, else the newest one. The engine
    # starts turns too, with words of its own: those carry on what the user asked.
    {begun, run, asked} =
      if key == :assistant do
        run = List.last(Enum.filter(runs, &(&1.state in @live))) || newest
        {run, run, Enum.find([run | Enum.reverse(runs)], run, &(&1.parent_run_id == nil))}
      else
        {first, newest, first}
      end

    %{
      key: key,
      kind: kind,
      role: role,
      mark: Draw.mark(look, state),
      name: name,
      run: run,
      runs: runs,
      research: nil,
      state: entry_state(run),
      request: request(asked),
      started_at: begun.started_at,
      finished_at: run.finished_at
    }
  end

  defp without_run(%{key: key, look: look}, state) do
    {kind, role, name} = Map.fetch!(@looks, look)

    %{
      key: key,
      kind: kind,
      role: role,
      mark: Draw.mark(look, state),
      name: name,
      run: nil,
      runs: [],
      research: nil,
      state: :done,
      request: "",
      started_at: nil,
      finished_at: nil
    }
  end

  defp entry_state(%{state: state, needs_you: needs} = run) do
    cond do
      state in [:waiting_question, :waiting_approval] or needs != [] -> :needs_you
      state == :paused -> :paused
      state in @live -> :working
      state == :failed or (run.kind == :workflow and run.all_failed) -> :failed
      state == :done -> :done
      true -> :stopped
    end
  end

  # What was asked, on one line and without its command, or without the engine's
  # note on the workflow that ended.
  defp request(run) do
    (run.request || run.title)
    |> Model.flat()
    |> String.replace(~r/^(\/(swarm|goal|create-workflow)|\[workflow .*? finished\])( |$)/, "")
  end

  # Two entries of one name get their place among them (D5).
  defp numbered(entries) do
    names = Enum.frequencies_by(entries, & &1.name)

    {entries, _seen} =
      Enum.map_reduce(entries, %{}, fn %{name: name} = entry, seen ->
        n = Map.get(seen, name, 0) + 1
        entry = if names[name] > 1, do: %{entry | name: "#{name} #{n}"}, else: entry
        {entry, Map.put(seen, name, n)}
      end)

    entries
  end

  # ------------------------------------------------------------- the view

  @doc """
  What the main area shows. With many entries the chat is always the opened
  assistant, or the one run there is beside researches: they never open All
  runs by themselves. An entry that is gone falls back to All runs.
  """
  @spec of(State.t()) :: :stream | :runs | {:entry, key()}
  def of(state), do: view(state, groups(state))

  defp view(state, [_, _ | _] = entries) do
    key =
      case state.main_view do
        {:entry, key} -> key
        :stream -> chat_key(entries)
        :runs -> nil
      end

    if Enum.any?(entries, &(&1.key == key)), do: {:entry, key}, else: :runs
  end

  defp view(_state, _entries), do: :stream

  defp chat_key(entries) do
    case Enum.reject(entries, &match?({:research, _}, &1.key)) do
      [%{key: key}] -> key
      _ -> :assistant
    end
  end

  @doc "Whether the side list has the arrows; only where the side panel draws it."
  @spec side?(State.t()) :: boolean()
  def side?(state), do: state.runs_side? and match?({:entry, _}, of(state)) and side_drawn?(state)

  @doc "Whether the side panel, and so the side list, is on screen."
  @spec side_drawn?(State.t()) :: boolean()
  def side_drawn?(state),
    do:
      Inspector.tab(state) == :agents and Map.has_key?(Layout.for_state(state).rects, :inspector)

  @doc "The entry under the cursor; the first one for none, All runs or a gone key."
  @spec selected(State.t()) :: entry() | nil
  def selected(state) do
    entries = entries(state)
    find(entries, state.runs_cursor) || List.first(entries)
  end

  @doc "The opened entry, or nil."
  @spec opened(State.t()) :: entry() | nil
  def opened(state) do
    case of(state) do
      {:entry, key} -> find(entries(state), key)
      _ -> nil
    end
  end

  @doc """
  The entry every key, the side panel, the title and a message refer to: the
  cursor's one in All runs and in the side list, else the opened one.
  """
  @spec current(State.t()) :: entry() | nil
  def current(state) do
    entries = entries(state)

    case view(state, entries) do
      :stream ->
        List.first(entries)

      :runs ->
        find(entries, state.runs_cursor) || List.first(entries)

      {:entry, key} ->
        cursor = if side?(state), do: find(entries, state.runs_cursor)
        cursor || find(entries, key)
    end
  end

  defp find(entries, key), do: Enum.find(entries, &(&1.key == key))

  @doc "The sub-agents of the entry's run as `Panel.Model.agents/2` rows, without the lead, by start."
  @spec agents(State.t(), entry()) :: [map()]
  def agents(_state, %{run: nil}), do: []

  def agents(state, %{run: run}),
    do:
      state
      |> Model.agents(run)
      |> Enum.reject(&(&1.role in [:lead, :assistant]))
      |> Enum.sort_by(&{&1.started_at, &1.id})

  @doc """
  The agents of each phase as `[{phase, agents}]`, or nil where nothing says
  whose they are. An agent does not name its phase; `agents`, by start, are
  started phase by phase, so the phases' counts place them when they add up.
  """
  @spec phase_agents([map()], [map()]) :: [{map(), [map()]}] | nil
  def phase_agents(phases, agents) do
    if Enum.sum_by(phases, & &1.agent_count) == length(agents) do
      {placed, []} =
        Enum.map_reduce(phases, agents, fn phase, left ->
          {own, left} = Enum.split(left, phase.agent_count)
          {{phase, own}, left}
        end)

      placed
    end
  end

  @doc "Whether the opened entry is drawn agent by agent and not as a transcript."
  @spec agents_body?(State.t()) :: boolean()
  def agents_body?(state) do
    case opened(state) do
      %{kind: kind, run: %{id: id}} when kind in [:swarm, :workflow] ->
        state |> Hive.agents(id) |> Enum.any?(&(&1.role not in [:lead, :assistant]))

      _ ->
        false
    end
  end

  @doc "Whether the opened run's own rows are still on their way (`Reducer.MainView.after_update/4`)."
  @spec loading?(State.t()) :: boolean()
  def loading?(state),
    do:
      match?(
        %{status: status} when status not in [:ready, :error],
        Map.get(state.watches, :inspector)
      )

  @doc """
  The agent under the cursor of an opened entry; without one the first that
  works, else the first.
  """
  @spec selected_agent(State.t()) :: map() | nil
  def selected_agent(state) do
    agents = if entry = opened(state), do: agents(state, entry), else: []

    Enum.find(agents, &(&1.id == state.agent_cursor)) ||
      Enum.find(agents, &(&1.state in [:working, :thinking])) || List.first(agents)
  end

  # ---------------------------------------------------- where a message goes

  @doc """
  Who gets the message Enter sends, always of `current/1`: its lead while that
  reads messages; the assistant with the run as what the message is about
  (`{:about, run_id}`) for any other run; the assistant for itself and for a
  research, which has no run here. The input line shows the name. The lead's
  agent is nil until one of its run's agents is loaded.
  """
  @spec target(State.t()) :: target()
  def target(state) do
    if many?(state) do
      entry = current(state)
      lead(state, entry) || about(entry) || assistant(state, assistant_hint(entry))
    else
      assistant(state, @message_hint)
    end
  end

  @doc "The assistant as the target: where a command and all but a message go."
  @spec assistant(State.t(), binary()) :: target()
  def assistant(state, hint \\ @message_hint) do
    {_kind, role, name} = @looks.assistant
    key = if many?(state), do: :assistant
    %{to: :assistant, key: key, role: role, name: name, hint: hint}
  end

  defp lead(state, entry) do
    if run = led(entry) do
      agent = List.first(Hint.agents(state, run.id))

      hint =
        case entry.kind do
          :goal ->
            "Message the goal's agent"

          :workflow ->
            "Message the workflow author"

          :swarm ->
            "Message the lead" <> if(agents(state, entry) == [], do: "", else: @reads_late)
        end

      entry
      |> Map.take([:key, :role, :name])
      |> Map.merge(%{to: {:lead, run.id, agent && agent.id}, hint: hint})
    end
  end

  # The run whose lead reads messages: a workflow's is the turn that writes it,
  # also while the workflow it started already runs.
  defp led(%{kind: :workflow, runs: runs}),
    do: Enum.find(runs, &(&1.kind == :chat and &1.state in @live))

  defp led(%{kind: kind, state: state, run: run}) when kind in [:swarm, :goal] and state in @open,
    do: run

  defp led(_entry), do: nil

  defp about(%{kind: kind, name: name, run: run} = entry)
       when kind in [:swarm, :workflow, :goal] do
    entry
    |> Map.take([:key, :role, :name])
    |> Map.merge(%{to: {:about, run.id}, hint: "Ask about #{name}. The assistant answers."})
  end

  defp about(_entry), do: nil

  defp assistant_hint(%{key: :assistant}), do: @message_hint
  defp assistant_hint(%{name: name}), do: "#{name} takes no messages. This goes to the assistant."

  @doc """
  The dispatch target of a message that no lead gets. The service gives a
  message for the conversation (`:main`) to its newest live chat turn, which the
  turn that writes a workflow and a goal's own turn are too: while one of those
  runs, a message for the assistant says so (`:assistant`).
  """
  @spec dispatch_target(State.t()) :: :main | :assistant | {:reply, binary()}
  def dispatch_target(state) do
    case target(state).to do
      {:about, run_id} -> {:reply, run_id}
      _ -> if turns(state, &(&1.key != :assistant)) == [], do: :main, else: :assistant
    end
  end

  @doc "The assistant's live turn, which a message for it joins, or nil."
  @spec assistant_turn(State.t()) :: map() | nil
  def assistant_turn(state) do
    state
    |> turns(&(&1.key == :assistant))
    |> Enum.max_by(&{&1.started_at || 0, &1.created_sequence}, fn -> nil end)
  end

  # The live chat turns of the entries `of`. A swarm that works for a goal has a
  # lead, and a compaction takes no message.
  defp turns(state, of) do
    for %{runs: runs} = group <- groups(state),
        of.(group),
        run <- runs,
        run.state in @live and chat_turn?(state, run),
        do: run
  end

  defp chat_turn?(state, %{kind: :goal, id: id}),
    do: not Enum.any?(Hint.agents(state, id), &(&1.role == :lead))

  defp chat_turn?(_state, %{kind: kind, title: title}),
    do: kind in [:chat, :consensus] and not String.match?(title, ~r/^\/compact( |$)/)

  @doc "The entry `run_id` belongs to, or nil."
  @spec entry_of(State.t(), binary()) :: entry() | nil
  def entry_of(state, run_id) do
    key = key_of(state, run_id)
    key && find(entries(state), key)
  end

  # ------------------------------------------------------------- the keys

  @doc "Whether the view's own keys are live: an empty draft in the shell's composer."
  @spec keys?(State.t()) :: boolean()
  def keys?(state) do
    State.surface(state) == :shell and state.focus == "composer" and many?(state) and
      Keymap.draft_text(state) == ""
  end

  @doc "Whether Up, Down and Enter choose: All runs, the side list, an opened entry's agents."
  @spec choosing?(State.t()) :: boolean()
  def choosing?(state), do: of(state) == :runs or side?(state) or agents_body?(state)

  @doc """
  The run Ctrl-C stops: with many entries the newest live one of `current/1`
  that this session has not asked to stop yet, else the turn in view.
  """
  @spec stop_target(State.t()) :: map() | nil
  def stop_target(state) do
    if many?(state) do
      case current(state) do
        %{runs: runs} ->
          runs
          |> Enum.filter(&(&1.state in @live and &1.id not in state.stops_asked))
          |> List.last()

        nil ->
          nil
      end
    else
      Keymap.live_turn(state, @live)
    end
  end

  @doc "With many entries: the one Ctrl-C stops a run of now, or nil."
  @spec stoppable(State.t()) :: entry() | nil
  def stoppable(state) do
    case stop_target(state) do
      %{allowed_actions: actions} -> if :stop in actions, do: current(state)
      nil -> nil
    end
  end

  @doc "Whether the entry works, waits for you or is paused."
  @spec live?(entry()) :: boolean()
  def live?(entry), do: entry.state in @open

  @doc "The word of the entry's state and its role, as a frame's title says it."
  @spec word(entry(), State.t()) :: {binary(), atom() | tuple()}
  def word(%{state: :needs_you}, state), do: {Draw.g(:bang, state) <> " needs you", :warning}
  def word(%{state: :paused}, _state), do: {"paused", :text_muted}
  def word(%{state: :failed}, state), do: {Draw.g(:failed, state) <> " failed", :error}
  def word(%{state: :stopped}, _state), do: {"stopped", :text_muted}
  def word(%{state: :done}, state), do: {Draw.g(:done, state) <> " done", :success}

  def word(%{state: :working, role: role, run: run}, _state),
    do:
      {if(match?(%{state: :retrying}, run), do: "retrying", else: "working"),
       {:tone, role, :full}}

  @doc "How long the entry has run in ms, or nil while nothing says when it started or ended."
  @spec elapsed(entry(), State.t()) :: non_neg_integer() | nil
  def elapsed(entry, state),
    do: if(live?(entry) or entry.finished_at, do: Model.elapsed(entry, state))

  # -------------------------------------------------- the bar and its count

  @doc "The pieces of the entry's bar (`Projector.RunFrame.bar/3`): counted facts only (D6)."
  @spec parts(State.t(), entry()) :: [%{state: atom(), role: atom()}]
  def parts(state, entry),
    do: Enum.map(part_states(state, entry), &%{state: &1, role: entry.role})

  @doc "The count beside the bar, at most 13 cells; empty when there is nothing to count."
  @spec count(State.t(), entry()) :: binary()
  def count(state, entry) do
    text = count_text(state, entry)

    if Draw.cells(text, state) > @count_cells,
      do: String.replace(text, ~r/( of)? \S+$/, ""),
      else: text
  end

  defp part_states(_state, %{kind: :assistant, run: %{plan: [_ | _] = plan}} = entry) do
    Enum.map(plan, fn
      %{status: :done} -> :ended
      %{status: :in_progress} -> if entry.state in @open, do: run_part(entry), else: :none
      _ -> :none
    end)
  end

  defp part_states(
         _state,
         %{kind: :assistant, run: %{consensus: true, rounds: rounds} = run} = entry
       )
       when is_integer(rounds) and rounds > 1,
       do: steps(run.round, rounds, entry)

  defp part_states(_state, %{kind: :goal, run: %{goal_iterations: limit} = run} = entry)
       when is_integer(limit) and limit > 0,
       do: steps(run.goal_iteration, limit, entry)

  # Only the turn that writes it exists: its helpers are not the workflow's agents.
  defp part_states(_state, %{kind: :workflow, run: %{kind: :chat}} = entry),
    do: [run_part(entry)]

  defp part_states(_state, %{kind: :workflow, run: %{phases: [_ | _] = phases}}),
    do: Enum.map(phases, &phase_part/1)

  defp part_states(state, %{kind: kind} = entry) when kind in [:swarm, :workflow] do
    case agents(state, entry) do
      [] -> [run_part(entry)]
      agents -> Enum.map(agents, &agent_part/1)
    end
  end

  # One piece per agent of the round, the ones that have reported first.
  defp part_states(_state, %{research: %{planned: planned} = research} = entry)
       when planned > 0 do
    reported = min(research.reported, planned)
    rest = if research.state == :reporting, do: :ended, else: run_part(entry)
    List.duplicate(:ended, reported) ++ List.duplicate(rest, planned - reported)
  end

  defp part_states(_state, %{research: %{state: :reporting}}), do: [:ended]
  defp part_states(_state, entry), do: [run_part(entry)]

  # One piece per round or turn: the ones before the current one have ended.
  defp steps(current, count, entry) do
    current = current || 1

    for n <- 1..count do
      cond do
        n < current -> :ended
        n == current -> run_part(entry)
        true -> :none
      end
    end
  end

  # The run as one piece.
  defp run_part(%{state: :working}), do: :live
  defp run_part(%{state: state}) when state in [:needs_you, :paused], do: :waiting
  defp run_part(%{state: :done}), do: :ended
  defp run_part(_entry), do: :fail

  defp phase_part(%{state: :running}), do: :live
  defp phase_part(%{state: state}) when state in [:waiting, :paused], do: :waiting
  defp phase_part(%{state: :queued}), do: :none
  defp phase_part(%{agent_count: 0}), do: :none
  defp phase_part(%{state: :done}), do: :ended
  defp phase_part(%{state: :failed}), do: :fail

  @doc "The state of an agent's piece; `:warn` is its own copy of the project left unchanged (D7)."
  @spec agent_part(map()) :: atom()
  def agent_part(%{state: state}) when state in [:working, :thinking], do: :live
  def agent_part(%{state: state}) when state in [:needs_you, :waiting, :paused], do: :waiting
  def agent_part(%{state: state}) when state in [:failed, :stopped, :turn_limit], do: :fail
  def agent_part(%{state: :queued}), do: :none
  def agent_part(%{changes_stat: ""}), do: :warn
  def agent_part(_agent), do: :ended

  @doc "How far the entry is as `{n, total}`, or nil while there is no total to count to."
  @spec progress(State.t(), entry()) :: {non_neg_integer(), pos_integer()} | nil
  def progress(_state, %{kind: :assistant, run: %{plan: [_ | _] = plan}}) do
    done = Enum.count(plan, &(&1.status == :done))
    current = Enum.find_index(plan, &(&1.status == :in_progress)) || done
    {min(current + 1, length(plan)), length(plan)}
  end

  def progress(_state, %{kind: :assistant, run: %{consensus: true, rounds: rounds} = run})
      when is_integer(rounds) and rounds > 1,
      do: {run.round || 1, rounds}

  def progress(_state, %{kind: :goal, run: %{goal_iteration: turn, goal_iterations: limit}})
      when is_integer(turn) and is_integer(limit) and limit > 0,
      do: {turn, limit}

  # As in `part_states/2`: its helpers are not the workflow's agents.
  def progress(_state, %{kind: :workflow, run: %{kind: :chat}}), do: nil

  def progress(_state, %{kind: :workflow, run: %{phases: [_ | _] = phases}}),
    do: {Enum.count(phases, &(phase_part(&1) in [:ended, :fail])), length(phases)}

  def progress(state, %{kind: kind} = entry) when kind in [:swarm, :workflow] do
    case agents(state, entry) do
      [] -> nil
      agents -> {Enum.count(agents, &(agent_part(&1) in [:ended, :warn, :fail])), length(agents)}
    end
  end

  def progress(_state, %{research: %{round: round, rounds: rounds}})
      when round > 0 and rounds > 0,
      do: {min(round, rounds), rounds}

  def progress(_state, _entry), do: nil

  defp count_text(state, entry) do
    case progress(state, entry) do
      {n, total} -> counted(entry, n, total)
      nil -> uncounted(entry)
    end
  end

  defp counted(%{kind: :assistant, run: %{plan: [_ | _] = plan}}, n, total) do
    if Enum.all?(plan, &(&1.status == :done)),
      do: "#{total} of #{total} done",
      else: "step #{n} of #{total}"
  end

  defp counted(%{kind: kind}, n, total) when kind in [:assistant, :research],
    do: "round #{n} of #{total}"

  defp counted(%{kind: :goal}, n, total), do: "turn #{n} of #{total}"

  defp counted(%{kind: :workflow, run: %{phases: [_ | _]}}, n, total),
    do: "#{n} of #{total} phases"

  defp counted(_entry, n, total), do: "#{n} of #{total} ended"

  defp uncounted(%{kind: :assistant, state: state}) when state in @open, do: "no plan"

  defp uncounted(%{kind: :goal, run: %{goal_iteration: turn}}) when is_integer(turn),
    do: "turn #{turn}"

  # Nothing to count once the turn that writes it has ended.
  defp uncounted(%{kind: :workflow, run: %{kind: :chat}, state: state}) when state in @open,
    do: "being written"

  defp uncounted(%{kind: :swarm, state: state}) when state in @open, do: "splitting"
  defp uncounted(_entry), do: ""
end
