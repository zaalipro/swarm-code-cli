defmodule SwarmCode.Daemon.Service.PersistedProjection do
  @moduledoc false
  import Ecto.Query
  alias SwarmCode.Domain.Repo
  alias SwarmCode.Domain.Checkpoints.Checkpoint
  alias SwarmCode.Domain.Conversations.{Conversation, Run, Message, Node}
  alias SwarmCode.Domain.Projects.Project

  # An op that is still open: the agent is on it, so its title is the agent's step.
  @open_ops ~w(running retrying awaiting_approval awaiting_answer paused)

  def runs(conversation, scope, cursor \\ nil, direction \\ "before", limit \\ 201) do
    base = from(r in Run, where: r.conversation_id == ^conversation)

    base =
      cond do
        scope && scope.kind == :run -> from(r in base, where: r.id == ^scope.id)
        scope && scope.kind == :runs -> from(r in base, where: r.id in ^scope.ids)
        true -> base
      end

    query =
      from(r in base,
        select: %{
          id: r.id,
          conversation_id: r.conversation_id,
          kind: r.kind,
          status: r.status,
          prompt: fragment("substr(?, 1, 2048)", r.prompt),
          label: fragment("substr(?, 1, 256)", r.label),
          root_node_id: r.root_node_id,
          launched_by_run_id: r.launched_by_run_id,
          consensus: r.consensus,
          goal_id: r.goal_id,
          # pass72 S: a consensus run's configured rounds (D4).
          consensus_rounds: fragment("json_extract(?, '$.rounds')", r.consensus_config),
          tokens_in: r.tokens_in,
          tokens_out: r.tokens_out,
          cost_usd: r.cost_usd,
          model: r.model,
          error_kind: r.error_kind,
          started_at: r.started_at,
          finished_at: r.finished_at,
          inserted_at: r.inserted_at,
          updated_at: r.updated_at,
          # cli020 qa (C16): a rewound turn's run reads as superseded.
          superseded_at: r.superseded_at
        }
      )

    page(query, cursor, direction, limit)
  end

  def records(conversation, scope, cursor \\ nil, direction \\ "before", limit \\ 201) do
    with {:ok, keys, before_cursor, after_cursor} <-
           page(records_keys_query(conversation, scope), cursor, direction, limit) do
      newest_of_more? =
        is_nil(cursor) and direction == "before" and before_cursor != nil and limit > 2

      {messages, keys} =
        if newest_of_more?, do: with_messages(conversation, keys), else: {[], keys}

      rows = records_by_ids(conversation, messages ++ Enum.map(keys, & &1.id))
      before_cursor = if before_cursor, do: hd(keys).id

      if newest_of_more?,
        do: from_a_question(rows, before_cursor, after_cursor),
        else: {:ok, rows, before_cursor, after_cursor}
    end
  end

  # The turns a fork copied have no run and stand before every one, so only the first row
  # of a page can be an answer without its question (its `run_id` names it): it is left
  # out, as the rows of a run whose messages have no room are.
  defp from_a_question(
         [%{copied: 1, id: id, run_id: question}, next | rows],
         _before,
         after_cursor
       )
       when question != id,
       do: {:ok, [next | rows], next.id, after_cursor}

  defp from_a_question(rows, before_cursor, after_cursor),
    do: {:ok, rows, before_cursor, after_cursor}

  # A turn's question and answer are its first two rows, so the newest rows of a turn
  # longer than a page have neither. The newest page is therefore the question and the
  # answer of every run it shows, when they are older, and then the newest rows without a
  # gap: as many as leave room for those messages. A row left out for them may be the last
  # one its run had there, and then that run needs none. So a run has both messages or is
  # not on the page. The cursor is the first of the rows, so paging back finds all that was
  # left out (and the messages again, in their place). When not even the newest row leaves
  # room for its run's messages, the page is the newest rows alone.
  defp with_messages(conversation, keys) do
    places = keys |> Enum.with_index() |> Map.new(fn {key, place} -> {key.id, place} end)
    ends = Map.new(keys, &{&1.run_id, places[&1.id]})

    messages =
      for {id, run} <- questions_and_answers(conversation, keys),
          do: {id, Map.get(places, id, -1), ends[run]}

    missing = fn first ->
      for {id, place, last} <- messages, place < first and first <= last, do: id
    end

    case Enum.find(0..(length(keys) - 1), &(length(missing.(&1)) <= &1)) do
      nil -> {[], keys}
      first -> {missing.(first), Enum.drop(keys, first)}
    end
  end

  # Those of the runs of `keys`, as `{id, run_id}`. A message added to a turn is neither:
  # it stands among the steps it came between. (A side chat's question replies to another
  # run.) A run has two, or a few with an error or a report, so the limit only cuts what
  # no page has room for.
  defp questions_and_answers(conversation, keys) do
    runs = for(%{run_id: run} when run != nil <- keys, do: run) |> Enum.uniq()

    Repo.all(
      from(m in Message,
        where: m.conversation_id == ^conversation and m.run_id in ^runs,
        where: is_nil(m.superseded_at) and m.inserted_at <= ^List.last(keys).inserted_at,
        where: m.role != "user" or is_nil(m.reply_to_run_id) or m.reply_to_run_id != m.run_id,
        order_by: [desc: m.inserted_at, desc: m.id],
        limit: ^(4 * length(keys)),
        select: {m.id, m.run_id}
      )
    )
  end

  defp records_keys_query(conversation, scope) do
    m =
      from(m in Message,
        join: r in Run,
        on: r.id == m.run_id,
        where: m.conversation_id == ^conversation
      )

    represented_answer = represented_answer_query(conversation)

    n =
      from(n in Node,
        as: :record_node,
        join: r in Run,
        as: :record_run,
        on: r.id == n.run_id,
        where: r.conversation_id == ^conversation,
        where:
          not ((n.id == r.root_node_id or
                  (n.status == "done" and n.parent_id == r.root_node_id and n.kind == "op" and
                     n.op_type == "llm")) and exists(subquery(represented_answer)))
      )

    m = if scope && scope.kind == :run, do: from([m, r] in m, where: r.id == ^scope.id), else: m
    n = if scope && scope.kind == :run, do: from([n, r] in n, where: r.id == ^scope.id), else: n

    m = from([m, r] in m, select: %{id: m.id, run_id: m.run_id, inserted_at: m.inserted_at})
    n = from([n, r] in n, select: %{id: n.id, run_id: n.run_id, inserted_at: n.inserted_at})

    if scope && scope.kind == :run do
      from(x in subquery(union_all(m, ^n)))
    else
      c =
        from(c in copied_query(conversation),
          select: %{id: c.id, run_id: c.run_id, inserted_at: c.inserted_at}
        )

      from(x in subquery(m |> union_all(^n) |> union_all(^c)))
    end
  end

  # /sessions: a fork copies the messages of its conversation without their runs.
  # They are the ones older than the conversation's first run; a later message
  # without a run is still waiting for it.
  defp copied_query(conversation) do
    first_run =
      from(r in Run,
        where: r.conversation_id == ^conversation,
        select: fragment("coalesce(min(?), '9999')", r.inserted_at)
      )

    from(c in Message,
      where: c.conversation_id == ^conversation and is_nil(c.run_id),
      where: is_nil(c.superseded_at) and c.role in ["user", "assistant", "swarm"],
      where: c.inserted_at < subquery(first_run)
    )
  end

  @doc """
  pass71 S6: the records of `ids` (node ids) exactly as `records/5` selects
  them: the same union, so every column loads with the same type.
  """
  def records_by_ids(_conversation, []), do: []

  def records_by_ids(conversation, ids) do
    Repo.all(
      from(x in records_query(conversation, nil, ids),
        order_by: [asc: x.inserted_at, asc: x.id]
      )
    )
  end

  defp records_query(conversation, scope, ids) do
    m =
      from(m in Message,
        join: r in Run,
        on: r.id == m.run_id,
        where: m.conversation_id == ^conversation
      )

    represented_answer = represented_answer_query(conversation)

    n =
      from(n in Node,
        as: :record_node,
        join: r in Run,
        as: :record_run,
        on: r.id == n.run_id,
        where: r.conversation_id == ^conversation,
        where:
          not ((n.id == r.root_node_id or
                  (n.status == "done" and n.parent_id == r.root_node_id and n.kind == "op" and
                     n.op_type == "llm")) and exists(subquery(represented_answer)))
      )

    m = if ids, do: from([m, r] in m, where: m.id in ^ids), else: m
    n = if ids, do: from([n, r] in n, where: n.id in ^ids), else: n
    m = if scope && scope.kind == :run, do: from([m, r] in m, where: r.id == ^scope.id), else: m
    n = if scope && scope.kind == :run, do: from([n, r] in n, where: r.id == ^scope.id), else: n

    # Both halves of the union list the same keys in the same order. The
    # message half is first, so its column types are the ones Ecto loads the
    # rows with: `agent_id`, `started_at` and `finished_at` are typed fields
    # here so an op node's timings and parent come back cast, not raw text.
    m =
      from([m, r] in m,
        select: %{
          id: m.id,
          run_id: m.run_id,
          node_id: fragment("coalesce(?, ?)", r.root_node_id, r.id),
          role: m.role,
          # pass71 F1: a prompt or reply is read up to 8 KB (the backend's
          # `@reply_bytes`); longer ones keep a detail ref.
          text: fragment("substr(coalesce(?, ''), 1, 8192)", m.content),
          reasoning: fragment("substr(coalesce(?, ''), 1, 2048)", m.reasoning),
          attachments: m.attachments,
          status: r.status,
          inserted_at: m.inserted_at,
          updated_at: m.updated_at,
          text_bytes: fragment("coalesce(octet_length(?), 0)", m.content),
          reasoning_bytes: fragment("coalesce(octet_length(?), 0)", m.reasoning),
          source_kind: m.role,
          op_type: fragment("null"),
          title: fragment("null"),
          detail: fragment("null"),
          input: fragment("null"),
          agent_id: r.root_node_id,
          started_at: m.inserted_at,
          finished_at: m.inserted_at,
          tokens_in: m.tokens_in,
          tokens_out: m.tokens_out,
          result_bytes: fragment("0"),
          # pass73 T3/T8: a steer is a user message the running turn took in
          # (`Engine.steer/4` stores it against the run it steers).
          steer:
            fragment(
              "case when ? = 'user' and ? is not null and ? = ? then 1 else 0 end",
              m.role,
              m.reply_to_run_id,
              m.reply_to_run_id,
              m.run_id
            ),
          thought: fragment("0"),
          copied: fragment("0")
        }
      )

    n =
      from([n, r] in n,
        select: %{
          id: n.id,
          run_id: n.run_id,
          node_id: n.id,
          role: fragment("case when ? = 'agent' then 'assistant' else 'tool' end", n.kind),
          # What the node produced, never its name: the client draws the
          # speaker line from the agent the item belongs to, so a name in the
          # body was a lead called "Lead" over three blank rows.
          # pass72 S: an agent's `detail` "isolated in <branch>" is the
          # engine's bookkeeping, never what the agent produced (the owner saw
          # the branch name as an agent's line): it is not the item's text.
          text:
            fragment(
              "substr(trim(coalesce(?, case when ? like 'isolated in %' then null else ? end, '') || char(10) || coalesce(?, ''), char(10)), 1, case when ? = 'agent' then 8192 else 2048 end)",
              n.result,
              n.detail,
              n.detail,
              n.error,
              n.kind
            ),
          reasoning: fragment("''"),
          attachments: fragment("'[]'"),
          status: n.status,
          inserted_at: n.inserted_at,
          updated_at: n.updated_at,
          text_bytes:
            fragment(
              "coalesce(octet_length(trim(coalesce(?, case when ? like 'isolated in %' then null else ? end, '') || char(10) || coalesce(?, ''), char(10))), 0)",
              n.result,
              n.detail,
              n.detail,
              n.error
            ),
          reasoning_bytes: fragment("0"),
          source_kind: n.kind,
          op_type: n.op_type,
          title: fragment("substr(coalesce(?, ''), 1, 200)", n.title),
          detail: fragment("substr(coalesce(?, ''), 1, 200)", n.detail),
          input: n.input,
          agent_id:
            fragment("case when ? = 'agent' then ? else ? end", n.kind, n.id, n.parent_id),
          started_at: n.started_at,
          finished_at: n.finished_at,
          tokens_in: n.tokens_in,
          tokens_out: n.tokens_out,
          result_bytes: fragment("coalesce(octet_length(?), 0)", n.result),
          steer: fragment("0"),
          # Runs in frames: a model step that said nothing has its thinking as
          # its text.
          thought:
            fragment(
              "case when ? = 'llm' and coalesce(?, '') = '' then 1 else 0 end",
              n.op_type,
              n.result
            ),
          copied: fragment("0")
        }
      )

    if scope && scope.kind == :run do
      from(x in subquery(union_all(m, ^n)))
    else
      c = copied_records_query(conversation, ids)
      from(x in subquery(m |> union_all(^n) |> union_all(^c)))
    end
  end

  # The copied messages as the message half lists its rows. A prompt and the answer
  # right after it are one turn: with no run to name, `run_id` is the prompt's id. What
  # came after that answer (a swarm's report, a next turn the engine started) had a run
  # of its own and is a turn of its own.
  defp copied_records_query(conversation, ids) do
    c = copied_query(conversation)
    c = if ids, do: from(c in c, where: c.id in ^ids), else: c

    from(c in c,
      select: %{
        id: c.id,
        run_id:
          fragment(
            "case when ? = 'user' then ? else coalesce((select case when p.role = 'user' then p.id end from messages p where p.conversation_id = ? and p.position < ? and p.role in ('user', 'assistant', 'swarm') and p.run_id is null and p.superseded_at is null order by p.position desc limit 1), ?) end",
            c.role,
            c.id,
            c.conversation_id,
            c.position,
            c.id
          ),
        node_id: c.id,
        role: c.role,
        text: fragment("substr(coalesce(?, ''), 1, 8192)", c.content),
        reasoning: fragment("substr(coalesce(?, ''), 1, 2048)", c.reasoning),
        attachments: c.attachments,
        status: fragment("'done'"),
        inserted_at: c.inserted_at,
        updated_at: c.updated_at,
        text_bytes: fragment("coalesce(octet_length(?), 0)", c.content),
        reasoning_bytes: fragment("coalesce(octet_length(?), 0)", c.reasoning),
        source_kind: c.role,
        op_type: fragment("null"),
        title: fragment("null"),
        detail: fragment("null"),
        input: fragment("null"),
        agent_id: fragment("null"),
        started_at: c.inserted_at,
        finished_at: c.inserted_at,
        tokens_in: c.tokens_in,
        tokens_out: c.tokens_out,
        result_bytes: fragment("0"),
        steer: fragment("0"),
        thought: fragment("0"),
        copied: fragment("1")
      }
    )
  end

  # Window eviction is not removal. Only retire nodes whose answer is now
  # represented by the canonical assistant message.
  def represented_node_ids(_conversation, []), do: []

  def represented_node_ids(conversation, ids) do
    answer = represented_answer_query(conversation)

    Repo.all(
      from(n in Node,
        as: :record_node,
        join: r in Run,
        as: :record_run,
        on: r.id == n.run_id,
        where:
          r.conversation_id == ^conversation and n.id in ^ids and
            (n.id == r.root_node_id or
               (n.status == "done" and n.parent_id == r.root_node_id and n.kind == "op" and
                  n.op_type == "llm")) and exists(subquery(answer)),
        select: n.id
      )
    )
  end

  # The run's root agent is represented by its answer as soon as the answer
  # exists, empty or streaming: a chat turn creates the assistant message
  # before the agent node, and two "Assistant · thinking" lines for one
  # answer read as two answers. The answering llm op is represented only
  # once the answer is complete and equal to its result.
  defp represented_answer_query(conversation) do
    from(m in Message,
      where:
        m.conversation_id == ^conversation and
          m.run_id == parent_as(:record_run).id and m.role == "assistant" and
          (parent_as(:record_node).id == parent_as(:record_run).root_node_id or
             (m.content != "" and parent_as(:record_node).status == "done" and
                parent_as(:record_node).parent_id == parent_as(:record_run).root_node_id and
                parent_as(:record_node).kind == "op" and parent_as(:record_node).op_type == "llm" and
                parent_as(:record_node).result == m.content)),
      select: 1
    )
  end

  # The most agents `agents/2` reads, the newest of all the runs asked for.
  @agents_limit 200
  def agents_limit, do: @agents_limit

  def agents(conversation, ids) do
    Repo.all(
      from(n in agents_query(conversation),
        where: n.run_id in ^ids,
        order_by: [desc: n.inserted_at, desc: n.id],
        limit: @agents_limit
      )
    )
  end

  @doc "pass71 S6: the agents of `ids` (node ids), selected as `agents/2` does."
  def agents_by_ids(_conversation, []), do: []

  def agents_by_ids(conversation, ids),
    do: Repo.all(from(n in agents_query(conversation), where: n.id in ^ids))

  defp agents_query(conversation) do
    from(n in Node,
      join: r in Run,
      on: r.id == n.run_id,
      where: r.conversation_id == ^conversation and n.kind == "agent",
      select: %{
        id: n.id,
        run_id: n.run_id,
        kind: n.kind,
        status: n.status,
        inserted_at: n.inserted_at,
        updated_at: n.updated_at,
        name: n.name,
        role: n.role,
        title: n.title,
        progress: n.progress,
        tokens_in: n.tokens_in,
        tokens_out: n.tokens_out,
        cost_usd: n.cost_usd,
        started_at: n.started_at,
        finished_at: n.finished_at,
        parent_id: n.parent_id,
        depth: n.depth,
        changes_stat: n.changes_stat,
        error: fragment("substr(coalesce(?, ''), 1, 200)", n.error),
        error_kind: n.error_kind,
        # Only a judge's result is read (its verdict JSON); everyone else's
        # stays in the database.
        result: fragment("case when ? like 'Judge%' then ? else null end", n.name, n.result),
        # pass72 S: the head of a finished agent's result (its finding and
        # the `path:line` it cites), its workflow phase, and its worktree (a
        # prefix the panel's sentences strip).
        result_head:
          fragment(
            "case when ? = 'done' then substr(?, 1, 4096) else null end",
            n.status,
            n.result
          ),
        phase: n.phase,
        workspace_path: n.workspace_path,
        # pass75: the agent's turns, its task's head and its report's tail
        # (the conclusion the headline falls back to, and the Summarizer's
        # notes).
        turn: n.turn,
        max_turns: n.max_turns,
        prompt_head: fragment("substr(coalesce(?, ''), 1, 300)", n.prompt),
        result_tail:
          fragment(
            "case when ? = 'done' then substr(?, -2048) else null end",
            n.status,
            n.result
          )
      }
    )
  end

  @panel_ops_per_agent 64
  @panel_ops_limit 4_000

  @doc "How many operations `panel_ops/2` reads: of one agent, and in all."
  def panel_ops_limits, do: {@panel_ops_per_agent, @panel_ops_limit}

  @doc """
  pass72 S: the operations the side panel reads for the agents of the live runs
  `ids`: each agent's newest 64 and every open one, newest first, 4,000 in all.
  The detail (an llm op's reasoning) is cut to 1 280 bytes, and `said` is the head
  of what a finished llm op answered. Clock-free, so a
  projection is a function of the database alone.
  """
  def panel_ops(_conversation, []), do: []

  def panel_ops(conversation, ids) do
    ranked =
      from(n in Node,
        join: r in Run,
        on: r.id == n.run_id,
        where: r.conversation_id == ^conversation and n.run_id in ^ids and n.kind == "op",
        select: %{
          id: n.id,
          run_id: n.run_id,
          parent_id: n.parent_id,
          op_type: n.op_type,
          status: n.status,
          title: fragment("substr(coalesce(?, ''), 1, 200)", n.title),
          detail: fragment("substr(coalesce(?, ''), 1, 1280)", n.detail),
          started_at: n.started_at,
          finished_at: n.finished_at,
          inserted_at: n.inserted_at,
          rank:
            over(row_number(),
              partition_by: n.parent_id,
              order_by: [desc: n.started_at, desc: n.inserted_at, desc: n.id]
            )
        }
      )

    # Results are long, and a run that works for hours has thousands: only
    # those of the operations it keeps are read.
    Repo.all(
      from(o in subquery(ranked),
        left_join: n in Node,
        on: n.id == o.id,
        where: o.rank <= ^@panel_ops_per_agent or o.status in ^@open_ops,
        order_by: [desc: o.started_at, desc: o.inserted_at, desc: o.id],
        limit: ^@panel_ops_limit,
        select: %{
          id: o.id,
          run_id: o.run_id,
          parent_id: o.parent_id,
          op_type: o.op_type,
          status: o.status,
          title: o.title,
          detail: o.detail,
          said:
            fragment(
              "case when ? = 'llm' and ? = 'done' then substr(coalesce(?, ''), 1, 400) end",
              o.op_type,
              o.status,
              n.result
            ),
          started_at: o.started_at,
          finished_at: o.finished_at
        }
      )
    )
  end

  @doc """
  Runs in frames: how many tool calls each agent of the runs `ids` started in
  each five-second slot (unix seconds divided by 5). A model call and a
  compaction are no tool calls. It reads a run's whole history; a live run's
  calls are followed from its newest operations (`PanelFacts.follow_calls/4`).
  """
  def tool_calls(_conversation, []), do: []

  def tool_calls(conversation, ids) do
    Repo.all(
      from(n in Node,
        join: r in Run,
        on: r.id == n.run_id,
        where:
          r.conversation_id == ^conversation and n.run_id in ^ids and n.kind == "op" and
            n.op_type not in ["llm", "compact"] and not is_nil(n.started_at),
        group_by: [
          n.run_id,
          n.parent_id,
          fragment("CAST(strftime('%s', ?) AS INTEGER) / 5", n.started_at)
        ],
        select: %{
          run_id: n.run_id,
          agent_id: n.parent_id,
          slot: fragment("CAST(strftime('%s', ?) AS INTEGER) / 5", n.started_at),
          count: count(n.id)
        }
      )
    )
  end

  @doc """
  pass72 S: what the agent overlay reads for one agent of a run of the
  conversation: `{:ok, %{agent, run, ops, changed, siblings}}` or `:error` when
  the node is not an agent of that run. `ops` are the agent's newest 400
  operations, oldest first, with the head of each detail and the tail of each
  result (a command's last output line); `changed` the files it wrote.
  """
  def agent_detail(conversation, run_id, node_id) do
    agent =
      Repo.one(
        from(n in Node,
          join: r in Run,
          on: r.id == n.run_id,
          where:
            r.conversation_id == ^conversation and r.id == ^run_id and n.id == ^node_id and
              n.kind == "agent",
          select: %{
            id: n.id,
            run_id: n.run_id,
            name: n.name,
            role: n.role,
            title: n.title,
            status: n.status,
            parent_id: n.parent_id,
            depth: n.depth,
            tokens_in: n.tokens_in,
            tokens_out: n.tokens_out,
            cost_usd: n.cost_usd,
            turn: n.turn,
            max_turns: n.max_turns,
            started_at: n.started_at,
            finished_at: n.finished_at,
            workspace_path: n.workspace_path,
            changes_stat: n.changes_stat,
            error: fragment("substr(coalesce(?, ''), 1, 400)", n.error),
            prompt: fragment("substr(coalesce(?, ''), 1, 4096)", n.prompt),
            result: fragment("substr(coalesce(?, ''), 1, 8192)", n.result),
            result_bytes: fragment("coalesce(octet_length(?), 0)", n.result),
            result_head:
              fragment(
                "case when ? = 'done' then substr(?, 1, 4096) else null end",
                n.status,
                n.result
              )
          }
        )
      )

    if agent do
      run =
        Repo.one(
          from(r in Run,
            where: r.id == ^run_id,
            select: %{id: r.id, root_node_id: r.root_node_id, model: r.model, status: r.status}
          )
        )

      ops =
        Repo.all(
          from(n in Node,
            where: n.run_id == ^run_id and n.parent_id == ^node_id and n.kind == "op",
            order_by: [desc: n.started_at, desc: n.inserted_at, desc: n.id],
            limit: 400,
            select: %{
              id: n.id,
              parent_id: n.parent_id,
              op_type: n.op_type,
              status: n.status,
              title: fragment("substr(coalesce(?, ''), 1, 200)", n.title),
              detail: fragment("substr(coalesce(?, ''), 1, 1280)", n.detail),
              result: fragment("substr(coalesce(?, ''), 1, 1024)", n.result),
              tail: fragment("substr(coalesce(?, ''), -400)", n.result),
              error: fragment("substr(coalesce(?, ''), 1, 200)", n.error),
              tokens_in: n.tokens_in,
              started_at: n.started_at,
              finished_at: n.finished_at
            }
          )
        )
        |> Enum.reverse()

      changed =
        Repo.all(
          from(c in Checkpoint,
            join: n in Node,
            on: n.id == c.node_id,
            where:
              c.conversation_id == ^conversation and c.run_id == ^run_id and
                (n.id == ^node_id or n.parent_id == ^node_id),
            group_by: c.path,
            order_by: [asc: min(c.inserted_at)],
            limit: 50,
            select: c.path
          )
        )

      siblings =
        Repo.all(
          from(n in Node,
            where: n.run_id == ^run_id and n.kind == "agent",
            order_by: [asc: n.inserted_at, asc: n.id],
            limit: 200,
            select: %{id: n.id, name: n.name, parent_id: n.parent_id, status: n.status}
          )
        )

      {:ok, %{agent: agent, run: run, ops: ops, changed: changed, siblings: siblings}}
    else
      :error
    end
  end

  @doc "pass72 S: how many distinct files each agent of the runs `ids` wrote: `%{agent_id => n}`."
  def files_changed(_conversation, []), do: %{}

  def files_changed(conversation, ids) do
    Repo.all(
      from(c in Checkpoint,
        join: n in Node,
        on: n.id == c.node_id,
        where: c.conversation_id == ^conversation and c.run_id in ^ids,
        group_by: fragment("case when ? = 'agent' then ? else ? end", n.kind, n.id, n.parent_id),
        select:
          {fragment("case when ? = 'agent' then ? else ? end", n.kind, n.id, n.parent_id),
           count(c.path, :distinct)}
      )
    )
    |> Enum.reject(fn {agent, _} -> is_nil(agent) end)
    |> Map.new()
  end

  @doc """
  pass72 S: `%{run_id => %{phases, phase, pause_kind, pause_message}}` for the
  workflow runs among `ids` (`pause_message` is why a paused run was parked).
  """
  def workflow_phases([]), do: %{}

  def workflow_phases(ids) do
    Repo.all(
      from(w in SwarmCode.Domain.Workflows.Run,
        where: w.run_id in ^ids,
        select:
          {w.run_id,
           %{
             phases: w.phases,
             phase: w.phase,
             pause_kind: w.pause_kind,
             pause_message: w.pause_message
           }}
      )
    )
    |> Map.new()
  end

  @doc """
  pass72 S: for the goal runs among `rows`, `%{run_id => %{iteration,
  iterations, status}}`: the run's place among its goal's runs (oldest first),
  how many runs the goal has had, and the goal's status.
  """
  def goal_facts(rows) do
    goal_ids = rows |> Enum.map(& &1.goal_id) |> Enum.filter(&is_binary/1) |> Enum.uniq()

    if goal_ids == [] do
      %{}
    else
      runs =
        Repo.all(
          from(r in Run,
            where: r.goal_id in ^goal_ids,
            order_by: [asc: r.inserted_at, asc: r.id],
            select: {r.goal_id, r.id}
          )
        )
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      status =
        Repo.all(
          from(g in SwarmCode.Domain.Conversations.Goal,
            where: g.id in ^goal_ids,
            select: {g.id, g.status}
          )
        )
        |> Map.new()

      for row <- rows, is_binary(row.goal_id), into: %{} do
        ids = Map.get(runs, row.goal_id, [])
        index = Enum.find_index(ids, &(&1 == row.id))

        {row.id,
         %{
           iteration: index && index + 1,
           iterations: length(ids),
           status: status[row.goal_id]
         }}
      end
    end
  end

  @doc """
  cli020 C23 (competitors-14): per run of `ids`, the input (its first 8 KB, as
  the op node keeps it) of the newest `update_plan` op of its lead agent: the
  run's live plan (F11). `%{run_id => json}`; a run without one is absent.
  """
  @spec plans(String.t(), [String.t()]) :: %{String.t() => String.t()}
  def plans(_conversation, []), do: %{}

  def plans(conversation, ids) do
    # cli020 qa: the lead is a node with role "lead" or the run's root agent
    # (a chat run's agent has role "assistant").
    ranked =
      from(o in Node,
        join: p in Node,
        on: p.id == o.parent_id,
        join: r in Run,
        on: r.id == o.run_id,
        where:
          r.conversation_id == ^conversation and o.run_id in ^ids and o.kind == "op" and
            o.op_type == "update_plan" and (p.role == "lead" or p.id == r.root_node_id),
        select: %{
          run_id: o.run_id,
          input: fragment("substr(coalesce(?, ''), 1, 8192)", o.input),
          rank:
            over(row_number(),
              partition_by: o.run_id,
              order_by: [desc: o.inserted_at, desc: o.id]
            )
        }
      )

    Repo.all(
      from(p in subquery(ranked),
        where: p.rank == 1,
        select: {p.run_id, p.input}
      )
    )
    |> Map.new()
  end

  @doc """
  cli020 C15: the conversation's newest `limit` shell messages (role `role`,
  no run, content `$ …`), newest first: the first 8 KB and the last 64 bytes
  of each (where `[exit …]` is) and its size, never the whole output.
  """
  @spec shell_messages(String.t(), String.t(), pos_integer()) :: [map()]
  def shell_messages(conversation, role, limit) do
    Repo.all(
      from(m in Message,
        where:
          m.conversation_id == ^conversation and is_nil(m.run_id) and m.role == ^role and
            is_nil(m.superseded_at) and like(m.content, "$ %"),
        order_by: [desc: m.position],
        limit: ^limit,
        select: %{
          id: m.id,
          head: fragment("substr(?, 1, 8192)", m.content),
          tail: fragment("substr(?, -64)", m.content),
          bytes: fragment("coalesce(octet_length(?), 0)", m.content),
          inserted_at: m.inserted_at,
          updated_at: m.updated_at
        }
      )
    )
  end

  @doc "The newest still-open op per agent of `ids`: `%{agent_id => op}`."
  def running_ops(_conversation, []), do: %{}

  def running_ops(conversation, ids) do
    Repo.all(
      from(n in Node,
        join: r in Run,
        on: r.id == n.run_id,
        where:
          r.conversation_id == ^conversation and n.run_id in ^ids and n.kind == "op" and
            n.status in ^@open_ops,
        order_by: [desc: n.started_at, desc: n.inserted_at, desc: n.id],
        limit: 400,
        select: %{
          parent_id: n.parent_id,
          op_type: n.op_type,
          title: fragment("substr(coalesce(?, ''), 1, 200)", n.title),
          started_at: n.started_at,
          # cli020 C5: a transport retry (`retrying 2/5 · <reason>`). Only a
          # retrying op's detail is read: a running op's detail moves with
          # every streaming tick, which reuses these rows (pass71 S6).
          status: n.status,
          detail:
            fragment(
              "CASE WHEN ? = 'retrying' THEN substr(coalesce(?, ''), 1, 200) END",
              n.status,
              n.detail
            )
        }
      )
    )
    |> Enum.reduce(%{}, fn op, acc -> Map.put_new(acc, op.parent_id, op) end)
  end

  @doc """
  The newest 200 checkpoints of `ids`, with the agent that wrote each one (the
  checkpoint's node is the write op; its parent is the agent) and that agent's
  worktree, so the path can be shown relative to it. A merge may add a checkpoint that only names
  what a rewind cannot give back of a file, its permissions say: such a file is shown once.
  """
  def checkpoints(_conversation, []), do: []

  def checkpoints(conversation, ids) do
    rows =
      Repo.all(
        from(c in Checkpoint,
          left_join: n in Node,
          on: n.id == c.node_id,
          left_join: a in Node,
          on:
            a.id == fragment("case when ? = 'agent' then ? else ? end", n.kind, n.id, n.parent_id),
          where: c.conversation_id == ^conversation and c.run_id in ^ids,
          order_by: [desc: c.inserted_at, desc: c.id],
          limit: 200,
          select: %{
            id: c.id,
            run_id: c.run_id,
            node_id: c.node_id,
            agent_id: a.id,
            workspace_path: a.workspace_path,
            path: c.path,
            restorable: c.restorable,
            inserted_at: c.inserted_at
          }
        )
      )

    held = for %{restorable: true} = row <- rows, into: MapSet.new(), do: {row.run_id, row.path}
    Enum.reject(rows, &(&1.restorable != true and {&1.run_id, &1.path} in held))
  end

  @doc """
  How many files each run of `ids` changed: `%{run_id => count}`. A file that an agent wrote in its
  own copy of the project and that was then merged into the project has two checkpoints, or three
  when a rewind cannot give back its permissions, and is one file.
  """
  def checkpoint_counts(_conversation, []), do: %{}

  def checkpoint_counts(conversation, ids) do
    Repo.all(
      from(c in Checkpoint,
        join: v in Conversation,
        on: v.id == c.conversation_id,
        left_join: p in Project,
        on: p.id == v.project_id,
        left_join: n in Node,
        on: n.id == c.node_id,
        left_join: a in Node,
        on:
          a.id == fragment("case when ? = 'agent' then ? else ? end", n.kind, n.id, n.parent_id),
        where: c.conversation_id == ^conversation and c.run_id in ^ids,
        group_by: c.run_id,
        select:
          {c.run_id,
           fragment(
             """
             count(distinct case
               when substr(?, 1, length(?) + 1) = ? || '/' then substr(?, length(?) + 2)
               when substr(?, 1, length(?) + 1) = ? || '/' then substr(?, length(?) + 2)
               else ? end)
             """,
             c.path,
             a.workspace_path,
             a.workspace_path,
             c.path,
             a.workspace_path,
             c.path,
             p.root_path,
             p.root_path,
             c.path,
             p.root_path,
             c.path
           )}
      )
    )
    |> Map.new()
  end

  @doc """
  pass70 C3: a keyset page of the project's conversations, newest first
  (`updated_at`, then id). Research conversations are the research's, not the
  user's, and archived ones were put away: both stay out. `cursor` is the id of the last row of the previous
  page. Returns `{:ok, rows, more?}` or `{:error, :invalid_request}`.
  """
  def conversations(project_id, cursor, limit) do
    base =
      from(c in Conversation,
        where: c.project_id == ^project_id and is_nil(c.research_id) and is_nil(c.archived_at)
      )

    boundary =
      if cursor,
        do:
          Repo.one(
            from(c in base, where: c.id == ^cursor, select: %{id: c.id, updated_at: c.updated_at})
          )

    if cursor && is_nil(boundary) do
      {:error, :invalid_request}
    else
      bounded =
        if boundary,
          do:
            from(c in base,
              where:
                c.updated_at < ^boundary.updated_at or
                  (c.updated_at == ^boundary.updated_at and c.id < ^boundary.id)
            ),
          else: base

      rows =
        Repo.all(
          from(c in bounded,
            order_by: [desc: c.updated_at, desc: c.id],
            limit: ^(limit + 1),
            select: %{
              id: c.id,
              title: fragment("substr(coalesce(?, ''), 1, 256)", c.title),
              inserted_at: c.inserted_at,
              updated_at: c.updated_at,
              last_seen_at: c.last_seen_at
            }
          )
        )

      {page, rest} = Enum.split(rows, limit)

      {:ok, decorate(page), rest != []}
    end
  end

  @doc """
  orbit S3: the project's conversations whose title, or any user message that
  is not superseded, contains `query` (ASCII case-insensitive; `%`, `_` and `\\`
  match themselves), newest first, at most `limit`. Research and archived
  conversations stay out, as in `conversations/3`, and the rows have the same shape. There is no
  next page: the caller asks for what it wants to see.
  """
  @spec conversation_search(String.t(), String.t(), pos_integer()) :: {:ok, [map()], false}
  def conversation_search(project_id, query, limit) do
    pattern = "%" <> escape_like(String.downcase(query, :ascii)) <> "%"

    rows =
      Repo.all(
        from(c in Conversation,
          as: :c,
          where:
            c.project_id == ^project_id and is_nil(c.research_id) and is_nil(c.archived_at) and
              (fragment("lower(coalesce(?, '')) LIKE ? ESCAPE '\\'", c.title, ^pattern) or
                 exists(
                   from(m in Message,
                     where:
                       m.conversation_id == parent_as(:c).id and m.role == "user" and
                         is_nil(m.superseded_at) and
                         fragment("lower(?) LIKE ? ESCAPE '\\'", m.content, ^pattern),
                     select: 1
                   )
                 )),
          order_by: [desc: c.updated_at, desc: c.id],
          limit: ^limit,
          select: %{
            id: c.id,
            title: fragment("substr(coalesce(?, ''), 1, 256)", c.title),
            inserted_at: c.inserted_at,
            updated_at: c.updated_at,
            last_seen_at: c.last_seen_at
          }
        )
      )

    {:ok, decorate(rows), false}
  end

  @doc false
  def escape_like(text), do: String.replace(text, ["\\", "%", "_"], &("\\" <> &1))

  @doc """
  Each row of a page with its run count and newest finish (`:stats`) and the
  first line of its newest prompt (`:last_prompt`), in two queries for the page.
  """
  @spec decorate([map()]) :: [map()]
  def decorate(page) do
    ids = Enum.map(page, & &1.id)

    stats =
      if ids == [],
        do: %{},
        else:
          Repo.all(
            from(r in Run,
              where: r.conversation_id in ^ids,
              group_by: r.conversation_id,
              select: {r.conversation_id, count(r.id), max(r.finished_at)}
            )
          )
          |> Map.new(fn {id, count, finished} -> {id, {count, finished}} end)

    prompts = last_prompts(ids)

    Enum.map(page, fn row ->
      row
      |> Map.put(:stats, Map.get(stats, row.id, {0, nil}))
      |> Map.put(:last_prompt, Map.get(prompts, row.id))
    end)
  end

  # cli020 C19 (ux-live-24): per conversation of the page, the first line of
  # its newest user message that is not superseded (80 characters), in one
  # query.
  defp last_prompts([]), do: %{}

  defp last_prompts(ids) do
    newest =
      from(m2 in Message,
        where:
          m2.conversation_id == parent_as(:prompt).conversation_id and m2.role == "user" and
            is_nil(m2.superseded_at),
        select: max(m2.position)
      )

    Repo.all(
      from(m in Message,
        as: :prompt,
        where:
          m.conversation_id in ^ids and m.role == "user" and is_nil(m.superseded_at) and
            m.position == subquery(newest),
        select: {m.conversation_id, fragment("substr(coalesce(?, ''), 1, 400)", m.content)}
      )
    )
    |> Map.new(fn {id, text} ->
      # A prompt that starts with blank lines still has a first line to show.
      line =
        text
        |> String.trim_leading()
        |> String.split("\n", parts: 2)
        |> hd()
        |> String.trim()
        |> String.slice(0, 80)

      {id, if(line == "", do: nil, else: line)}
    end)
  end

  @doc """
  pass70 C1/C6: the conversation's spend and its context gauge — the prompt
  tokens of its newest model call, which is what the next turn starts from.
  """
  def conversation_totals(conversation) do
    cost =
      Repo.one(
        from(r in Run,
          where: r.conversation_id == ^conversation,
          select: sum(r.cost_usd)
        )
      )

    # The newest run first, then its newest model call: two indexed lookups
    # instead of a scan of every node of the conversation.
    newest =
      Repo.one(
        from(r in Run,
          where: r.conversation_id == ^conversation,
          order_by: [desc: r.inserted_at, desc: r.id],
          limit: 1,
          select: r.id
        )
      )

    context =
      newest &&
        Repo.one(
          from(n in Node,
            where:
              n.run_id == ^newest and n.kind == "op" and n.op_type == "llm" and n.tokens_in > 0,
            order_by: [desc: n.inserted_at, desc: n.id],
            limit: 1,
            select: n.tokens_in
          )
        )

    %{cost_usd: cost, context_used: context}
  end

  def run_metadata(conversation, ids) do
    {:ok, rows, _, _} =
      runs(conversation, %{kind: :runs, ids: Enum.take(ids, 200)}, nil, "before", 200)

    rows
  end

  def detail(conversation, scope, id, channel, offset, bytes) do
    m = from(m in Message, where: m.conversation_id == ^conversation and m.id == ^id)

    n =
      from(n in Node,
        join: r in Run,
        on: r.id == n.run_id,
        where: r.conversation_id == ^conversation and n.id == ^id
      )

    m = if scope.kind == :run, do: from(m in m, where: m.run_id == ^scope.id), else: m
    n = if scope.kind == :run, do: from([n, r] in n, where: r.id == ^scope.id), else: n
    field = if channel == "reasoning", do: :reasoning, else: :content

    m =
      from(m in m,
        select: %{
          text:
            fragment(
              "substr(cast(coalesce(?, '') as blob), ?, ?)",
              field(m, ^field),
              ^(offset + 1),
              ^bytes
            ),
          total: fragment("coalesce(octet_length(?), 0)", field(m, ^field))
        }
      )

    message = Repo.one(m)

    if message || channel == "reasoning" do
      message
    else
      Repo.one(
        from([n, r] in n,
          select: %{
            # pass70 C8 (ux 2.5): exactly the text `records/5` measured for
            # the item's `detail_ref` (`text_bytes`); the name it used to
            # prepend made every total differ, and the client waited forever
            # for a window of the size it was promised.
            text:
              fragment(
                "substr(cast(trim(coalesce(?, case when ? like 'isolated in %' then null else ? end, '') || char(10) || coalesce(?, ''), char(10)) as blob), ?, ?)",
                n.result,
                n.detail,
                n.detail,
                n.error,
                ^(offset + 1),
                ^bytes
              ),
            total:
              fragment(
                "coalesce(octet_length(trim(coalesce(?, case when ? like 'isolated in %' then null else ? end, '') || char(10) || coalesce(?, ''), char(10))), 0)",
                n.result,
                n.detail,
                n.detail,
                n.error
              )
          }
        )
      )
    end
  end

  defp page(query, cursor, direction, limit) do
    query = from(x in subquery(query))

    boundary =
      if cursor,
        do:
          Repo.one(
            from(x in query,
              where: x.id == ^cursor,
              select: %{id: x.id, inserted_at: x.inserted_at}
            )
          )

    if cursor && is_nil(boundary) do
      {:error, :invalid_request}
    else
      bounded =
        cond do
          is_nil(boundary) ->
            query

          direction == "after" ->
            from(x in query,
              where:
                x.inserted_at > ^boundary.inserted_at or
                  (x.inserted_at == ^boundary.inserted_at and x.id > ^boundary.id)
            )

          true ->
            from(x in query,
              where:
                x.inserted_at < ^boundary.inserted_at or
                  (x.inserted_at == ^boundary.inserted_at and x.id < ^boundary.id)
            )
        end

      bounded =
        if direction == "after",
          do: from(x in bounded, order_by: [asc: x.inserted_at, asc: x.id]),
          else: from(x in bounded, order_by: [desc: x.inserted_at, desc: x.id])

      rows = Repo.all(from(x in bounded, limit: ^limit))
      rows = if direction == "before", do: Enum.reverse(rows), else: rows
      first = List.first(rows)
      last = List.last(rows)

      before? =
        first &&
          Repo.exists?(
            from(x in query,
              where:
                x.inserted_at < ^first.inserted_at or
                  (x.inserted_at == ^first.inserted_at and x.id < ^first.id)
            )
          )

      after? =
        last &&
          Repo.exists?(
            from(x in query,
              where:
                x.inserted_at > ^last.inserted_at or
                  (x.inserted_at == ^last.inserted_at and x.id > ^last.id)
            )
          )

      {:ok, rows, if(before?, do: first.id), if(after?, do: last.id)}
    end
  end
end
