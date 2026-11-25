defmodule SwarmCode.Domain.Outcomes do
  @moduledoc """
  Pass 78 CRIT-1: local, never-uploaded 12-week outcomes computed in SQL from
  existing `runs` and `nodes` columns.

  No schema change, no migration, no external I/O. Every query filters `runs`
  through `runs_finished_at_index` (`finished_at >= since` UNION ALL
  `finished_at IS NULL`, further bounded by `coalesce(started_at, inserted_at)`)
  and probes `nodes` through `nodes_run_id_index`, returning only bounded
  aggregate rows. Runs are counted in the week they started; file edits and tool
  calls in the week the operation itself ran, whenever its run started.
  """
  import Ecto.Query

  alias SwarmCode.Domain.Conversations.{Node, Run}
  alias SwarmCode.Domain.Repo

  @default_weeks 12
  @default_tool_limit 12

  @known_kinds ~w(chat swarm workflow research compact)
  @all_kinds ~w(chat swarm workflow research compact other)
  @edit_ops ~w(edit_file write_file edit_files)
  @internal_ops ~w(llm compact)
  @terminal_node_statuses ~w(done failed stopped)

  @doc "Default number of ISO Monday-start UTC weeks in an outcomes snapshot."
  @spec default_weeks() :: pos_integer()
  def default_weeks, do: @default_weeks

  @doc "Ordered run kind keys present in `by_kind` maps."
  @spec kinds() :: [String.t()]
  def kinds, do: @all_kinds

  @doc """
  Computes a bounded local outcomes snapshot for the last `weeks` ISO Monday
  UTC weeks ending with the week containing `now`.

  Options:
  - `:weeks` — number of weeks (`1..52`, default `12`)
  - `:now` — reference `%DateTime{}` in UTC (default `DateTime.utc_now/0`)
  - `:tool_limit` — maximum tools returned in `:tools` (`1..100`, default `12`)
  """
  @spec snapshot(keyword()) :: map()
  def snapshot(opts \\ []) do
    ctx = build_context(opts)
    q = build_queries(ctx)

    run_rows = Repo.all(q.runs)
    edit_rows = Repo.all(q.edits)
    tool_rows = Repo.all(q.tools)

    assemble(ctx, run_rows, edit_rows, tool_rows)
  end

  @doc false
  @spec queries(keyword()) :: %{
          runs: Ecto.Query.t(),
          edits: Ecto.Query.t(),
          tools: Ecto.Query.t()
        }
  def queries(opts \\ []) do
    opts |> build_context() |> build_queries()
  end

  # ------------------------------------------------------------------ queries

  defp build_context(opts) do
    weeks = opts |> Keyword.get(:weeks, @default_weeks) |> clamp(1, 52)
    tool_limit = opts |> Keyword.get(:tool_limit, @default_tool_limit) |> clamp(1, 100)
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    today = DateTime.to_date(now)

    # ISO week: Monday = 1 .. Sunday = 7. Matches SQLite `date(ts, 'weekday 0', '-6 days')`.
    current_monday = Date.add(today, -(Date.day_of_week(today) - 1))
    since_date = Date.add(current_monday, -(weeks - 1) * 7)
    until_date = Date.add(current_monday, 6)
    next_monday = Date.add(current_monday, 7)

    since_dt = DateTime.new!(since_date, ~T[00:00:00.000000], "Etc/UTC")
    until_dt = DateTime.new!(next_monday, ~T[00:00:00.000000], "Etc/UTC")
    week_starts = for i <- 0..(weeks - 1), do: Date.add(since_date, i * 7)

    %{
      weeks: weeks,
      tool_limit: tool_limit,
      since_date: since_date,
      until_date: until_date,
      since_dt: since_dt,
      until_dt: until_dt,
      week_starts: week_starts
    }
  end

  defp build_queries(ctx) do
    runs_sub = window_runs_query(ctx.since_dt, ctx.until_dt)
    # pass 78 fix R25: the operations are bucketed by their own time, so they are read from
    # every run that can hold one inside the window, not only from the runs that started in it.
    ops_sub = overlapping_runs_query(ctx.since_dt, ctx.until_dt)

    runs_query =
      from(s in subquery(runs_sub),
        group_by: [
          fragment("date(coalesce(?, ?), 'weekday 0', '-6 days')", s.started_at, s.inserted_at),
          s.kind,
          s.status
        ],
        select: {
          fragment("date(coalesce(?, ?), 'weekday 0', '-6 days')", s.started_at, s.inserted_at),
          s.kind,
          s.status,
          count(s.id)
        },
        limit: ^(ctx.weeks * 64)
      )

    edits_query =
      from(s in subquery(ops_sub),
        join: n in Node,
        on: n.run_id == s.id,
        where:
          n.kind == "op" and
            n.status == "done" and
            n.op_type in ^@edit_ops and
            fragment(
              "coalesce(?, ?, ?, ?) >= ? AND coalesce(?, ?, ?, ?) < ?",
              n.started_at,
              s.started_at,
              n.inserted_at,
              s.inserted_at,
              type(^ctx.since_dt, :utc_datetime_usec),
              n.started_at,
              s.started_at,
              n.inserted_at,
              s.inserted_at,
              type(^ctx.until_dt, :utc_datetime_usec)
            ),
        group_by:
          fragment(
            "date(coalesce(?, ?, ?, ?), 'weekday 0', '-6 days')",
            n.started_at,
            s.started_at,
            n.inserted_at,
            s.inserted_at
          ),
        select: {
          fragment(
            "date(coalesce(?, ?, ?, ?), 'weekday 0', '-6 days')",
            n.started_at,
            s.started_at,
            n.inserted_at,
            s.inserted_at
          ),
          count(n.id)
        },
        limit: ^(ctx.weeks + 2)
      )

    tools_query =
      from(s in subquery(ops_sub),
        join: n in Node,
        on: n.run_id == s.id,
        where:
          n.kind == "op" and
            not is_nil(n.op_type) and
            n.op_type != "" and
            n.op_type not in ^@internal_ops and
            n.status in ^@terminal_node_statuses and
            fragment(
              "coalesce(?, ?, ?, ?) >= ? AND coalesce(?, ?, ?, ?) < ?",
              n.started_at,
              s.started_at,
              n.inserted_at,
              s.inserted_at,
              type(^ctx.since_dt, :utc_datetime_usec),
              n.started_at,
              s.started_at,
              n.inserted_at,
              s.inserted_at,
              type(^ctx.until_dt, :utc_datetime_usec)
            ),
        group_by: n.op_type,
        select: %{
          tool: n.op_type,
          total: count(n.id),
          done: fragment("sum(CASE WHEN ? = 'done' THEN 1 ELSE 0 END)", n.status),
          failed: fragment("sum(CASE WHEN ? = 'failed' THEN 1 ELSE 0 END)", n.status),
          stopped: fragment("sum(CASE WHEN ? = 'stopped' THEN 1 ELSE 0 END)", n.status),
          # pass 78 fix R26: the headline totals are over every tool of the window. They were
          # summed from the rows this query returns, which are ranked by failure rate and cut
          # at the limit, so many rarely-used failing tools hid one heavily-used working one.
          # A window function is computed before LIMIT.
          all_calls: fragment("sum(count(?)) OVER ()", n.id),
          all_failed:
            fragment("sum(sum(CASE WHEN ? = 'failed' THEN 1 ELSE 0 END)) OVER ()", n.status)
        },
        order_by: [
          desc:
            fragment(
              "CAST(sum(CASE WHEN ? = 'failed' THEN 1 ELSE 0 END) AS REAL) / count(?)",
              n.status,
              n.id
            ),
          desc: fragment("sum(CASE WHEN ? = 'failed' THEN 1 ELSE 0 END)", n.status),
          desc: count(n.id),
          asc: n.op_type
        ],
        # The rows shown plus one, which only says that there are more.
        limit: ^(ctx.tool_limit + 1)
      )

    %{runs: runs_query, edits: edits_query, tools: tools_query}
  end

  # Probing `runs_finished_at_index` via two disjoint branches (`finished_at >= since`
  # and `finished_at IS NULL`) avoids a full scan of `runs` and drives indexed
  # lookups into `nodes_run_id_index` for edits and tool failure rates.
  defp window_runs_query(since_dt, until_dt) do
    finished =
      from(r in Run,
        where:
          r.finished_at >= ^since_dt and
            coalesce(r.started_at, r.inserted_at) >= ^since_dt and
            coalesce(r.started_at, r.inserted_at) < ^until_dt,
        select: %{
          id: r.id,
          kind: r.kind,
          status: r.status,
          started_at: r.started_at,
          inserted_at: r.inserted_at
        }
      )

    open =
      from(r in Run,
        where:
          is_nil(r.finished_at) and
            coalesce(r.started_at, r.inserted_at) >= ^since_dt and
            coalesce(r.started_at, r.inserted_at) < ^until_dt,
        select: %{
          id: r.id,
          kind: r.kind,
          status: r.status,
          started_at: r.started_at,
          inserted_at: r.inserted_at
        }
      )

    union_all(finished, ^open)
  end

  # pass 78 fix R25: the runs an operation of the window can belong to — finished since the
  # window began, or not finished — whenever they started. The same two index branches as
  # `window_runs_query/2`; the operation's own time is filtered where the nodes are joined.
  defp overlapping_runs_query(since_dt, until_dt) do
    finished =
      from(r in Run,
        where: r.finished_at >= ^since_dt and coalesce(r.started_at, r.inserted_at) < ^until_dt,
        select: %{id: r.id, started_at: r.started_at, inserted_at: r.inserted_at}
      )

    open =
      from(r in Run,
        where: is_nil(r.finished_at) and coalesce(r.started_at, r.inserted_at) < ^until_dt,
        select: %{id: r.id, started_at: r.started_at, inserted_at: r.inserted_at}
      )

    union_all(finished, ^open)
  end

  # ----------------------------------------------------------------- assembly

  defp assemble(ctx, run_rows, edit_rows, tool_rows) do
    week_map =
      Map.new(ctx.week_starts, fn date ->
        iso = Date.to_iso8601(date)

        {iso,
         %{
           week_start: date,
           iso: iso,
           label: Calendar.strftime(date, "%b %-d"),
           runs: 0,
           by_kind: empty_kinds(),
           by_status: empty_statuses(),
           open: empty_open(),
           edits: 0
         }}
      end)

    week_map =
      Enum.reduce(run_rows, week_map, fn {iso, kind, status, count}, acc ->
        n = to_int(count)

        case Map.fetch(acc, iso) do
          {:ok, week} when n > 0 ->
            k = normalize_kind(kind)
            st = normalize_status(status)

            updated = %{
              week
              | runs: week.runs + n,
                by_kind: Map.update!(week.by_kind, k, &(&1 + n)),
                by_status: Map.update!(week.by_status, st, &(&1 + n)),
                open: count_open(week.open, status, n)
            }

            Map.put(acc, iso, updated)

          _ ->
            acc
        end
      end)

    week_map =
      Enum.reduce(edit_rows, week_map, fn {iso, count}, acc ->
        n = to_int(count)

        case Map.fetch(acc, iso) do
          {:ok, week} when n > 0 ->
            Map.put(acc, iso, %{week | edits: week.edits + n})

          _ ->
            acc
        end
      end)

    weeks = Enum.map(ctx.week_starts, &Map.fetch!(week_map, Date.to_iso8601(&1)))

    all_tools =
      Enum.map(tool_rows, fn row ->
        total = to_int(row.total)
        done = to_int(row.done)
        failed = to_int(row.failed)
        stopped = to_int(row.stopped)
        rate = if total > 0, do: failed / total, else: 0.0

        %{
          tool: row.tool,
          total: total,
          done: done,
          failed: failed,
          stopped: stopped,
          failure_rate: rate,
          failure_pct: round(rate * 100)
        }
      end)

    tools = Enum.take(all_tools, ctx.tool_limit)
    tools_truncated? = length(all_tools) > ctx.tool_limit

    total_runs = Enum.reduce(weeks, 0, &(&1.runs + &2))
    total_edits = Enum.reduce(weeks, 0, &(&1.edits + &2))

    {total_tool_calls, total_tool_failures} =
      case tool_rows do
        [row | _] -> {to_int(row.all_calls), to_int(row.all_failed)}
        [] -> {0, 0}
      end

    total_by_kind =
      Enum.reduce(weeks, empty_kinds(), fn w, acc ->
        Map.merge(acc, w.by_kind, fn _k, a, b -> a + b end)
      end)

    total_by_status =
      Enum.reduce(weeks, empty_statuses(), fn w, acc ->
        Map.merge(acc, w.by_status, fn _k, a, b -> a + b end)
      end)

    total_open =
      Enum.reduce(weeks, empty_open(), fn w, acc ->
        Map.merge(acc, w.open, fn _k, a, b -> a + b end)
      end)

    tool_failure_rate =
      if total_tool_calls > 0, do: total_tool_failures / total_tool_calls, else: nil

    %{
      weeks_count: ctx.weeks,
      since: ctx.since_date,
      until: ctx.until_date,
      empty?: total_runs == 0 and total_edits == 0 and tools == [],
      totals: %{
        runs: total_runs,
        done: total_by_status.done,
        failed: total_by_status.failed,
        stopped: total_by_status.stopped,
        interrupted: total_by_status.interrupted,
        active: total_by_status.active,
        running: total_open.running,
        paused: total_open.paused,
        waiting_user: total_open.waiting_user,
        edits: total_edits,
        tool_calls: total_tool_calls,
        tool_failures: total_tool_failures,
        tool_failure_rate: tool_failure_rate,
        by_kind: total_by_kind
      },
      weeks: weeks,
      max_week_runs: weeks |> Enum.map(& &1.runs) |> Enum.max(fn -> 0 end),
      max_week_edits: weeks |> Enum.map(& &1.edits) |> Enum.max(fn -> 0 end),
      tools: tools,
      tools_truncated?: tools_truncated?
    }
  end

  defp empty_kinds, do: Map.new(@all_kinds, &{&1, 0})

  defp empty_statuses, do: %{done: 0, failed: 0, stopped: 0, interrupted: 0, active: 0}

  # pass 78 fix R28: `by_status.active` is every run that is not over. `open` keeps its three
  # stored statuses apart, so a week says how many of its open runs are going, held, or waiting
  # for an answer.
  defp empty_open, do: %{running: 0, paused: 0, waiting_user: 0}

  defp count_open(open, "running", n), do: Map.update!(open, :running, &(&1 + n))
  defp count_open(open, "paused", n), do: Map.update!(open, :paused, &(&1 + n))
  defp count_open(open, "waiting_user", n), do: Map.update!(open, :waiting_user, &(&1 + n))
  defp count_open(open, _other, _n), do: open

  defp normalize_kind(k) when k in @known_kinds, do: k
  defp normalize_kind(_other), do: "other"

  defp normalize_status("done"), do: :done
  defp normalize_status("failed"), do: :failed
  defp normalize_status("stopped"), do: :stopped
  defp normalize_status("interrupted"), do: :interrupted
  defp normalize_status(_other), do: :active

  defp to_int(n) when is_integer(n), do: n
  defp to_int(n) when is_float(n), do: trunc(n)
  defp to_int(_), do: 0

  defp clamp(n, min_v, max_v) when is_integer(n), do: n |> max(min_v) |> min(max_v)
  defp clamp(_other, min_v, _max_v), do: min_v
end
