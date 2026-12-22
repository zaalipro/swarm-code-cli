defmodule SwarmCodeCLI.UI.Projector.Panel.Entries do
  @moduledoc """
  Runs in frames, the side list: what the panel draws in a conversation with
  two or more entries (`UI.MainView`). How many of them need you, work or have
  ended, the way to All runs, the needs-you band, then one frame per entry in
  the main area's order and with its selection. The entry every key refers to
  (`MainView.current/1`) grows by its plan, its agents or its phases.

  `candidates/4` goes from the richest form to one row per entry; `Panel`
  takes the first that fits, so a frame is drawn whole or not at all. Pure.
  """
  alias SwarmCodeCLI.UI.MainView
  alias SwarmCodeCLI.UI.Projector.{AllRuns, Panel, RunFrame}
  alias SwarmCodeCLI.UI.Projector.Panel.{Draw, PlanSection}

  @name_cells 20
  # Eight columns of 40 seconds, and the time beside an agent's.
  @columns {8, 8}
  @column_cells 8
  @time_cells 8
  @steps 7

  # What matters first: a narrow row loses its end.
  @counts [
    needs_you: "needs you",
    working: "working",
    failed: "failed",
    done: "done",
    paused: "paused",
    stopped: "stopped"
  ]

  @doc """
  The bodies as functions that draw them, richest first, without those that
  are taller than `height`; the last one always stands. `band` and `tail` are
  the panel's own rows.
  """
  @spec candidates(map(), [Panel.row()], [Panel.row()], integer()) :: [(-> [Panel.row()])]
  def candidates(ctx, band, tail, height) do
    top = [counts_row(ctx), all_runs_row(ctx), Panel.blank(ctx)] ++ band
    room = height - length(top) - length(tail)
    lines = Enum.map(ctx.entries, &{:line, &1})

    ctx
    |> framed()
    |> Enum.filter(&(Enum.sum_by(&1, fn form -> rows_of(form) end) <= room))
    |> Kernel.++([lines])
    |> Enum.map(fn forms -> fn -> top ++ Enum.flat_map(forms, &draw(ctx, &1)) ++ tail end end)
  end

  # Everything open and the current entry grown; what ended on one row each;
  # the current one like the others. Compact has no frames.
  defp framed(%{mode: :compact}), do: []

  defp framed(ctx) do
    entries =
      for entry <- ctx.entries do
        people = AllRuns.people(Map.get(ctx.views, entry.run && entry.run.id, []))
        note = note(entry, people, ctx.width - 4, ctx.state)
        growth = if current?(ctx, entry), do: growth(ctx, entry, people), else: []
        {entry, note, growth}
      end

    ended? = fn entry -> not MainView.live?(entry) end

    [
      Enum.map(entries, fn {entry, note, growth} -> {:frame, entry, note, growth} end),
      Enum.map(entries, fn {entry, note, growth} ->
        if ended?.(entry) and not current?(ctx, entry),
          do: {:line, entry},
          else: {:frame, entry, note, growth}
      end),
      Enum.map(entries, fn {entry, note, _growth} ->
        if ended?.(entry), do: {:line, entry}, else: {:frame, entry, note, []}
      end)
    ]
  end

  defp rows_of({:line, _entry}), do: 1
  # The title, the request, the bar and the bottom.
  defp rows_of({:frame, _entry, note, growth}), do: 4 + length(note) + length(growth)

  defp current?(ctx, entry), do: ctx.current.key == entry.key

  # The row the side list's cursor is on: `Panel` keeps it on screen.
  defp cursor?(ctx, entry), do: ctx.side? and not all_runs?(ctx) and current?(ctx, entry)
  defp all_runs?(ctx), do: ctx.side? and ctx.state.runs_cursor == :all

  # ------------------------------------------------------- above the list

  defp counts_row(ctx) do
    frequencies = Enum.frequencies_by(ctx.entries, & &1.state)

    words =
      for {state, word} <- @counts, n = frequencies[state] do
        case state do
          :needs_you when n > 1 -> {"#{n} need you", :warning, [:bold]}
          :needs_you -> {"1 " <> word, :warning, [:bold]}
          :failed -> {"#{n} " <> word, :error}
          _ -> {"#{n} " <> word, :text_muted}
        end
      end

    Panel.row(ctx, Enum.intersperse(words, {" · ", :text_muted}))
  end

  defp all_runs_row(ctx) do
    open = if MainView.of(ctx.state) == :runs, do: [{"open ", :text_faint}], else: []

    if all_runs?(ctx) do
      left = [{Panel.g(ctx, :frame_sel), :accent}, {"All runs", :text_primary}]
      Panel.row(ctx, left, open, margin: 0, cursor: true)
    else
      Panel.row(ctx, [{" All runs", :text_muted}], open, margin: 0)
    end
  end

  # ------------------------------------------------------------ an entry

  defp draw(ctx, {:line, entry}) do
    right = right(entry, ctx.state) ++ [{" ", :plain}]
    badge = badge(ctx, target(entry))
    block = AllRuns.line(entry, current?(ctx, entry), badge, right, ctx.width, ctx.state)
    [{block, target(entry), [cursor: cursor?(ctx, entry)]}]
  end

  defp draw(ctx, {:frame, entry, note, growth}) do
    inner = ctx.width - 4
    {targets, grown} = Enum.unzip(growth)

    blocks =
      RunFrame.frame(
        %{
          width: ctx.width,
          kind_role: entry.role,
          chip: entry.mark <> " " <> entry.name,
          head: [],
          right: AllRuns.right(entry, ctx.state),
          body:
            [request_row(entry, inner, ctx.state), bar_row(entry, inner, ctx.state)] ++
              note ++ grown,
          selected?: current?(ctx, entry),
          hint?: cursor?(ctx, entry),
          badge: ctx |> badge(target(entry)) |> List.first()
        },
        ctx.state
      )

    # Its title row stands for the run, an agent's row for the agent.
    [title | rest] = blocks
    targets = [nil, nil] ++ Enum.map(note, fn _row -> nil end) ++ targets ++ [nil]

    [
      {title, target(entry), [cursor: cursor?(ctx, entry)]}
      | Enum.zip_with(rest, targets, &{&1, &2, []})
    ]
  end

  defp target(%{run: nil}), do: nil
  defp target(%{run: run}), do: {:run, run.id}

  defp badge(%{hint?: true} = ctx, target) when target != nil do
    label = Map.get(ctx.labels, target)
    if label, do: Panel.badge_segments(ctx, label), else: []
  end

  defp badge(_ctx, _target), do: []

  # How far it is and for how long; what does not simply work says its state.
  defp right(%{state: :working} = entry, state) do
    time = entry |> AllRuns.right(state) |> tl()

    case MainView.progress(state, entry) do
      {n, total} -> [{"#{n}/#{total}", :text_primary} | time]
      nil -> time
    end
  end

  defp right(entry, state), do: AllRuns.right(entry, state)

  defp request_row(entry, inner, state) do
    # A research has no tool calls to say, so its question has their cells too.
    {calls, room} =
      if run = entry.run,
        do: {AllRuns.calls(run, @columns, entry.role, state), inner - @column_cells - 2},
        else: {[], inner}

    {[{Draw.elide(entry.request, room, state), :text_primary}], calls}
  end

  defp bar_row(entry, inner, state) do
    count = MainView.count(state, entry)
    count = if count == "", do: "", else: "  " <> count
    cells = inner - Draw.cells(count, state)

    {(state |> MainView.parts(entry) |> RunFrame.bar(cells, state)) ++ [{count, :text_primary}],
     []}
  end

  # ------------------------------------------------------------ its note

  # The counts, or the first of them, stand beside the words only when both
  # fit: the bar has them too.
  defp note(entry, people, inner, state) do
    case words(entry, people, state) do
      {[], []} -> []
      {[], counts} -> [{counts, []}]
      {left, right} -> [{left, beside(left, right, inner, state)}]
    end
  end

  defp beside(left, counts, inner, state) do
    Enum.find([counts, Enum.take(counts, 1)], [], fn right ->
      Enum.sum_by(left ++ right, &Draw.cells(elem(&1, 0), state)) < inner
    end)
  end

  defp words(%{state: :needs_you, run: run}, _people, state) do
    what = if AllRuns.asks(run, state) == :question, do: "a question", else: "for approval"
    {[{"asks " <> what <> "  ", :warning} | AllRuns.answer_key(state)], []}
  end

  defp words(entry, people, state) do
    now = AllRuns.now(entry, people, false, state)

    cond do
      not by_agent?(entry) -> {now, []}
      entry.state == :failed -> {failed_words(entry, people.agents, state), []}
      entry.kind == :swarm -> swarm_words(entry, people.agents, now, state)
      true -> {now, []}
    end
  end

  # Who works is said by the agents; nobody at work, by the lead.
  defp swarm_words(entry, agents, now, state) do
    part = fn part -> Enum.count(agents, &(MainView.agent_part(&1) == part)) end

    counts =
      for {n, word, role} <- [
            {Enum.count(agents, &failed?/1), "failed", :error},
            {part.(:warn), "changed no files", :text_muted}
          ],
          n > 0,
          do: {"#{n} #{word}", role}

    working = part.(:live)

    if entry.state == :working and working > 0 do
      words = parted([{"#{working} working", :text_primary} | counts])
      {[{Draw.g(:working, state) <> " ", {:tone, entry.role, :full}} | words], []}
    else
      {now, parted(counts)}
    end
  end

  # Every agent, or why: what the run says itself, the one error its agents
  # stopped on, or how many failed. The frame has no body that would say it.
  defp failed_words(%{run: run} = entry, agents, state) do
    failed = Enum.count(agents, &failed?/1)

    cond do
      agents == [] and run.all_failed ->
        [{all_failed(Enum.sum_by(run.phases, & &1.agent_count)), :error}]

      failed > 0 and failed == length(agents) ->
        [{all_failed(failed), :error}]

      why = AllRuns.failure(run) || shared_error(entry, agents) ->
        [{Draw.g(:failed, state) <> " " <> why, :error}]

      failed > 0 ->
        [{"#{failed} of #{length(agents)} agents failed", :error}]

      true ->
        []
    end
  end

  # The client may not hold an older run's agents: then its phases count them.
  defp all_failed(0), do: "all agents failed"
  defp all_failed(1), do: "its agent failed"
  defp all_failed(count), do: "all #{count} agents failed"

  defp shared_error(entry, agents) do
    case AllRuns.errors(entry, agents) do
      [error] -> error
      _ -> nil
    end
  end

  # A stopped agent has a failed piece of the bar, but it did not fail.
  defp failed?(agent), do: agent.state in [:failed, :turn_limit]

  defp parted(words), do: Enum.intersperse(words, {" · ", :text_muted})

  # A workflow's author has helpers, but they are not the workflow's agents.
  defp by_agent?(%{kind: kind, run: run}), do: kind in [:swarm, :workflow] and run.kind != :chat

  # -------------------------------------------------- the current entry

  defp growth(_ctx, %{run: nil}, _people), do: []

  defp growth(ctx, %{kind: kind, run: run} = entry, people) when kind in [:assistant, :goal] do
    case PlanSection.steps(run) do
      [] -> if run.consensus, do: agent_rows(ctx, entry, people.agents), else: []
      steps -> step_rows(entry, steps, ctx.state)
    end
  end

  defp growth(_ctx, %{kind: :workflow, run: %{kind: :chat}}, _people), do: []

  defp growth(ctx, %{kind: :workflow, run: %{phases: [_ | _] = phases}} = entry, people) do
    parts = MainView.parts(ctx.state, entry)

    placed =
      MainView.phase_agents(phases, people.agents) || Enum.map(phases, &{&1, nil})

    for {{phase, agents}, part} <- Enum.zip(placed, parts) do
      left = [AllRuns.phase_mark(phase, part, ctx.state), {" " <> phase.name, :text_primary}]
      {nil, {left, [phase_words(phase, agents)]}}
    end
  end

  defp growth(ctx, %{kind: kind} = entry, people) when kind in [:swarm, :workflow],
    do: agent_rows(ctx, entry, people.agents)

  defp growth(_ctx, _entry, _people), do: []

  defp phase_words(%{agent_count: 0}, _agents), do: {"no agents", :text_muted}

  # Nothing says whose the agents are: what the phase counts itself.
  defp phase_words(%{agent_count: count, state: :failed}, nil),
    do: {"#{count} of #{count} failed", :error}

  defp phase_words(%{agent_count: count, done: done}, nil),
    do: {"#{done || 0} of #{count} ended", :text_muted}

  defp phase_words(%{agent_count: count}, agents) do
    case Enum.count(agents, &failed?/1) do
      0 ->
        ended = Enum.count(agents, &(MainView.agent_part(&1) in [:ended, :warn, :fail]))
        {"#{ended} of #{count} ended", :text_muted}

      failed ->
        {"#{failed} of #{count} failed", :error}
    end
  end

  # At most seven steps, the current one in the middle.
  defp step_rows(entry, steps, state) do
    at =
      Enum.find_index(steps, &(elem(&1, 1) == :in_progress)) ||
        Enum.count(steps, &(elem(&1, 1) == :done))

    from = (at - div(@steps, 2)) |> min(length(steps) - @steps) |> max(0)

    for {text, status} <- Enum.slice(steps, from, @steps) do
      {token, mark, role} =
        case status do
          :done -> {:done, :success, :text_muted}
          :in_progress -> {:step, {:tone, entry.role, :full}, :text_primary}
          :pending -> {:lane_idle, :text_muted, :text_muted}
        end

      {nil, {[{Draw.g(token, state) <> " ", mark}, {text, role}], []}}
    end
  end

  defp agent_rows(ctx, entry, agents) do
    inner = ctx.width - 4

    for agent <- agents do
      badge = badge(ctx, {:agent, agent.run_id, agent.id})
      badge_cells = if badge == [], do: 0, else: 4
      room = inner - 2 - badge_cells - @column_cells - @time_cells - 1
      {token, color, _words, _role} = AllRuns.agent_words(agent, entry.role, ctx.state)
      time = if agent.elapsed, do: RunFrame.time_text(agent.elapsed), else: ""

      left =
        badge ++
          [
            {Draw.g(token, ctx.state) <> " ", color},
            {Draw.elide(agent.display, min(@name_cells, room), ctx.state),
             {:tone, entry.role, :full}}
          ]

      right =
        AllRuns.calls(agent, @columns, entry.role, ctx.state) ++
          [{String.pad_leading(time, @time_cells), :text_muted}]

      {{:agent, agent.run_id, agent.id, agent.state == :needs_you}, {left, right}}
    end
  end
end
