defmodule SwarmCode.Domain.Storage do
  @moduledoc """
  What SwarmCode's own data costs, and how to get rid of the part that is spent
  (spec 49).

  Measured on the owner's production database (spec 49 §1): `nodes.result` — the
  text every tool call returned — was **59.5 %** of the whole file, and
  `messages.content`, the thing the user actually reads, was **0.6 %**. Almost
  all of a SwarmCode database is agent exhaust, which is why the headline
  operation here is not "delete sessions" but the payload prune: keep every
  transcript, every node row, every token and cost figure, and drop the four
  columns that carry the exhaust.

  Everything in this module is confined to the app's own storage: the SQLite
  file at `Repo.config()[:database]` and the research directories under
  `SwarmCode.Domain.Research.root_dir/0`. It never reads or writes a project file,
  `.swarm_code/`, a worktree, or another harness's folder.

  Measurement is asynchronous by design. A grouped scan of `nodes` costs about
  1 s warm and 5 s cold on a 1.5 GB database (spec 49 §1), so callers run
  `overview/0` and `sessions/1` in a task and take the result over PubSub.
  """

  import Ecto.Query, warn: false

  alias SwarmCode.Domain.Checkpoints.Checkpoint
  alias SwarmCode.Domain.Conversations
  alias SwarmCode.Domain.Conversations.{Conversation, Message, Node, Run}
  alias SwarmCode.Domain.Engine
  alias SwarmCode.Domain.Engine.CrashReport
  alias SwarmCode.Domain.Repo
  alias SwarmCode.Domain.Research
  alias SwarmCode.Domain.Settings
  alias SwarmCode.Domain.Workflows.JournalEntry
  alias SwarmCode.Domain.Workflows.Run, as: WorkflowRun

  require Logger

  @topic "storage"
  @finished ~w(done failed stopped)
  # pass 77 X-3: a stopped workflow run can still be resumed, and a resume replays its
  # journal, so only the journals of runs that ended for good are offered for cleanup.
  @journal_finished ~w(done failed)
  # Spec 49 §1.5: one transaction per batch, so a cleanup of a million rows
  # never holds the write lock long enough to make a live agent wait.
  @batch 500
  @run_batch 200
  # Spec 49 §1.7: VACUUM writes a second copy of the file before it swaps.
  @vacuum_headroom 2

  @type selection :: map()
  @type plan :: map()

  # ------------------------------------------------------- the byte fragments

  # spec 74 EFFICIENCY-17: `octet_length(col)` reads the byte length from the
  # record header for TEXT and BLOB; `length(CAST(COALESCE(col,'') AS BLOB))`
  # materialised every overflow chain. The bare column is the direct argument
  # (a COALESCE around it loses the header-only path). SQLite >= 3.43.
  #
  # `Node`'s four payload columns (spec 49 §1.5). `error` and `changes_stat`
  # are deliberately not here — 40 KB and 405 B in the measured database, and
  # they are what a failed run is read for.
  defmacrop node_bytes(n) do
    quote do
      fragment(
        "coalesce(octet_length(?), 0) + coalesce(octet_length(?), 0) + coalesce(octet_length(?), 0) + coalesce(octet_length(?), 0)",
        unquote(n).result,
        unquote(n).input,
        unquote(n).prompt,
        unquote(n).detail
      )
    end
  end

  defmacrop msg_bytes(m) do
    quote do
      fragment(
        "coalesce(octet_length(?), 0) + coalesce(octet_length(?), 0)",
        unquote(m).content,
        unquote(m).reasoning
      )
    end
  end

  defmacrop col_bytes(c) do
    quote do: fragment("coalesce(octet_length(?), 0)", unquote(c))
  end

  # ------------------------------------------------------------------- topic

  @doc "The progress topic of a running cleanup (spec 49 §1.5)."
  @spec topic() :: String.t()
  def topic, do: @topic

  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: SwarmCode.Domain.PubSub.subscribe(SwarmCode.Domain.PubSub, @topic)

  defp broadcast(message),
    do: SwarmCode.Domain.PubSub.broadcast(SwarmCode.Domain.PubSub, @topic, message)

  # ------------------------------------------------------------ sizes on disk

  @db_key {__MODULE__, :database}

  @doc """
  The SQLite file this repo has open: `PRAGMA database_list`'s `main` when it
  is a file (a repo started on a path), else the file the guarded repo's
  launcher recorded (its connections open a VFS name, `/swarm-binding`), else
  the configured path.

  cli74 F42: it read `Repo.config()[:database]`, which the guarded repo never
  carries, so Storage said `0 B on disk` and `df` measured the working
  directory (found in the sandbox).
  """
  @spec db_path() :: String.t()
  def db_path do
    main = main_file()

    cond do
      is_binary(main) and File.regular?(main) -> main
      is_binary(path = :persistent_term.get(@db_key, nil)) -> path
      true -> Repo.config()[:database] |> to_string()
    end
  end

  defp main_file do
    case Repo.query("PRAGMA database_list", [], log: false) do
      {:ok, %{rows: rows}} ->
        Enum.find_value(rows, fn
          [_seq, "main", file | _] when is_binary(file) -> file
          _ -> nil
        end)

      _ ->
        nil
    end
  rescue
    # No repo is running (a launcher that stopped): nothing is open.
    _ -> nil
  end

  @doc false
  # The guarded repo's launcher: the file its pool opens (nil when it stops).
  @spec put_db_path(String.t() | nil) :: :ok
  def put_db_path(path) when is_binary(path), do: :persistent_term.put(@db_key, path)

  def put_db_path(nil) do
    _ = :persistent_term.erase(@db_key)
    :ok
  end

  @doc "The bytes the database occupies: the file, its write-ahead log and its shared index."
  @spec file_bytes() :: %{db: non_neg_integer(), wal: non_neg_integer(), shm: non_neg_integer()}
  def file_bytes do
    path = db_path()
    %{db: size_of(path), wal: size_of(path <> "-wal"), shm: size_of(path <> "-shm")}
  end

  defp size_of(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      _ -> 0
    end
  end

  @doc """
  Bytes SQLite is holding for reuse: `freelist_count × page_size`.

  A **floor**, and the UI says so: pruning also frees space *inside* pages, and
  a measured VACUUM returned 614 MB where the freelist claimed 348 (spec 49 §1).
  """
  @spec reclaimable_bytes() :: non_neg_integer()
  def reclaimable_bytes, do: pragma("freelist_count") * pragma("page_size")

  defp pragma(name) do
    case Ecto.Adapters.SQL.query(Repo, "PRAGMA #{name}", []) do
      {:ok, %{rows: [[n]]}} when is_integer(n) -> n
      _ -> 0
    end
  rescue
    _ -> 0
  end

  @doc "Free bytes on the volume the database lives on, or nil when `df` cannot say."
  @spec free_disk_bytes() :: non_neg_integer() | nil
  def free_disk_bytes do
    # spec 74 ARCHITECTURE-19: bounded — a hung network volume cannot hold the caller.
    case SwarmCode.Domain.OSProcess.run("df", ["-k", Path.dirname(db_path())],
           timeout: 5_000,
           max_bytes: 64 * 1024
         ) do
      {:ok, 0, out, _cut?} ->
        out |> String.split("\n", trim: true) |> Enum.at(1) |> available_kb()

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp available_kb(line) when is_binary(line) do
    with kb when is_binary(kb) <- line |> String.split(~r/\s+/, trim: true) |> Enum.at(3),
         {n, _} <- Integer.parse(kb) do
      n * 1024
    else
      _ -> nil
    end
  end

  defp available_kb(_), do: nil

  @doc "The research directories under `Research.root_dir/0`: how many and how big."
  @spec research_dir_bytes() :: %{count: non_neg_integer(), bytes: non_neg_integer()}
  def research_dir_bytes do
    root = Research.root_dir()

    case File.ls(root) do
      {:ok, entries} ->
        Enum.reduce(entries, %{count: 0, bytes: 0}, fn entry, acc ->
          %{acc | count: acc.count + 1, bytes: acc.bytes + dir_bytes(Path.join(root, entry))}
        end)

      _ ->
        %{count: 0, bytes: 0}
    end
  end

  # spec 60 T28: `lstat`, and a symlink weighs nothing — a link to `/` in the
  # research dir used to walk the disk on every Settings mount.
  @doc false
  def dir_bytes(path) do
    case File.lstat(path) do
      {:ok, %{type: :symlink}} ->
        0

      {:ok, %{type: :regular, size: size}} ->
        size

      {:ok, %{type: :directory}} ->
        case File.ls(path) do
          {:ok, entries} -> Enum.reduce(entries, 0, &(&2 + dir_bytes(Path.join(path, &1))))
          _ -> 0
        end

      _ ->
        0
    end
  end

  # -------------------------------------------------------------- the overview

  @doc """
  Everything the Storage section shows (spec 49 §1.2).

  `kinds` sums the columns each kind owns, so the segments add up to what the
  tables hold — deliberately less than the file, because indexes, page overhead
  and the freelist belong to no kind.
  """
  @spec overview() :: map()
  def overview do
    files = file_bytes()
    dirs = research_dir_bytes()

    messages = agg(from(m in Message, select: {count(m.id), sum(msg_bytes(m))}))
    payloads = agg(from(n in Node, select: {count(n.id), sum(node_bytes(n))}))

    checkpoints =
      agg(from(c in Checkpoint, select: {count(c.id), sum(col_bytes(c.previous_content))}))

    journals = agg(from(j in JournalEntry, select: {count(j.id), sum(col_bytes(j.result))}))

    {research_count, research_bytes} =
      agg(
        from(r in Research.Research,
          select: {count(r.id), sum(col_bytes(r.summary) + col_bytes(r.interpretation))}
        )
      )

    {isolation_dirs, isolation_bytes} = isolation_stats()

    %{
      db_bytes: files.db,
      wal_bytes: files.wal,
      total_bytes: files.db + files.wal + files.shm,
      reclaimable_bytes: reclaimable_bytes(),
      free_disk_bytes: free_disk_bytes(),
      # spec 72 D6: isolation directory stats.
      isolation_dirs: isolation_dirs,
      isolation_bytes: isolation_bytes,
      sessions: Repo.aggregate(visible_conversations(), :count, :id),
      kinds: [
        kind(:sessions, "Sessions", messages),
        kind(:agents, "Agent details", payloads),
        kind(:checkpoints, "Rewind snapshots", checkpoints),
        kind(:workflows, "Workflow journals", journals),
        kind(:research, "Research", {research_count, research_bytes + dirs.bytes})
      ],
      measured_at: DateTime.utc_now()
    }
  end

  defp agg(query) do
    case Repo.one(query) do
      {count, bytes} -> {count || 0, bytes || 0}
      _ -> {0, 0}
    end
  end

  defp kind(key, label, {count, bytes}), do: %{key: key, label: label, count: count, bytes: bytes}

  # -------------------------------------------------------------- the sessions

  @doc """
  Every visible session with what it weighs (spec 49 §1.3).

  Four grouped scans, joined in Elixir — never one query per session. Sessions a
  research owns (`research_id`) are absent: they are hidden from every sidebar
  and are accounted under the `:research` kind instead.

  Options: `:sort` — `:bytes` (default, heaviest first), `:date`, `:title`.
  """
  @spec sessions(keyword()) :: [map()]
  def sessions(opts \\ []) do
    conversations = Repo.all(from(c in visible_conversations(), preload: [:project]))

    runs =
      Repo.all(
        from(r in Run,
          left_join: n in Node,
          on: n.run_id == r.id,
          group_by: r.conversation_id,
          select: {r.conversation_id, count(r.id, :distinct), sum(node_bytes(n))}
        )
      )
      |> Map.new(fn {id, runs, bytes} -> {id, {runs || 0, bytes || 0}} end)

    messages =
      Repo.all(
        from(m in Message,
          group_by: m.conversation_id,
          select: {m.conversation_id, count(m.id), sum(msg_bytes(m))}
        )
      )
      |> Map.new(fn {id, count, bytes} -> {id, {count || 0, bytes || 0}} end)

    checkpoints =
      Repo.all(
        from(c in Checkpoint,
          group_by: c.conversation_id,
          select: {c.conversation_id, sum(col_bytes(c.previous_content))}
        )
      )
      |> Map.new(fn {id, bytes} -> {id, bytes || 0} end)

    journals =
      Repo.all(
        from(j in JournalEntry,
          join: r in Run,
          on: r.id == j.run_id,
          group_by: r.conversation_id,
          select: {r.conversation_id, sum(col_bytes(j.result))}
        )
      )
      |> Map.new(fn {id, bytes} -> {id, bytes || 0} end)

    running = MapSet.new(running_conversation_ids())
    open = MapSet.new(open_conversation_ids())

    conversations
    |> Enum.map(fn c ->
      {run_count, run_bytes} = Map.get(runs, c.id, {0, 0})
      {message_count, message_bytes} = Map.get(messages, c.id, {0, 0})
      running? = MapSet.member?(running, c.id)
      open? = MapSet.member?(open, c.id)
      pinned? = c.pinned_at != nil
      archived? = c.archived_at != nil

      %{
        id: c.id,
        title: c.title,
        project: (c.project && c.project.name) || "No project",
        project_id: c.project_id,
        updated_at: c.updated_at,
        last_seen_at: c.last_seen_at,
        messages: message_count,
        runs: run_count,
        bytes:
          run_bytes + message_bytes + Map.get(checkpoints, c.id, 0) + Map.get(journals, c.id, 0),
        running?: running?,
        open?: open?,
        pinned?: pinned?,
        archived?: archived?,
        deletable?: not running? and not open?,
        reason: reason(running?, open?, archived?, pinned?)
      }
    end)
    |> sort_sessions(opts[:sort] || :bytes)
  end

  defp reason(true, _open, _archived, _pinned), do: :running
  defp reason(_running, true, _archived, _pinned), do: :open
  defp reason(_running, _open, true, _pinned), do: :archived
  defp reason(_running, _open, _archived, true), do: :pinned
  defp reason(_running, _open, _archived, _pinned), do: nil

  defp sort_sessions(sessions, :date),
    do: Enum.sort_by(sessions, & &1.updated_at, {:desc, DateTime})

  defp sort_sessions(sessions, :title),
    do: Enum.sort_by(sessions, &String.downcase(&1.title || ""))

  defp sort_sessions(sessions, _bytes), do: Enum.sort_by(sessions, & &1.bytes, :desc)

  defp visible_conversations, do: from(c in Conversation, where: is_nil(c.research_id))

  @doc "Ids of the conversations that have a run live right now (the Registry, not a column)."
  @spec running_conversation_ids() :: [String.t()]
  def running_conversation_ids do
    case Engine.running_run_ids() do
      [] ->
        []

      ids ->
        Repo.all(from(r in Run, where: r.id in ^ids, distinct: true, select: r.conversation_id))
    end
  end

  @doc "Ids of the conversations open in a window right now (spec 49 §4.2)."
  @spec open_conversation_ids() :: [String.t()]
  def open_conversation_ids, do: SwarmCode.Domain.UIState.open_conversation_ids()

  # --------------------------------------------------------------- the presets

  @presets [
    %{
      key: "older_30",
      title: "Delete sessions older than 30 days",
      note: "everything they hold goes with them",
      icon: "hero-calendar-days",
      selection: %{older_than_days: 30}
    },
    %{
      key: "keep_14",
      title: "Keep only the last 2 weeks",
      note: "the same cut, drawn tighter",
      icon: "hero-scissors",
      selection: %{older_than_days: 14}
    },
    %{
      key: "prune_14",
      title: "Prune agent details older than 14 days",
      note: "keeps every transcript, token and cost",
      icon: "hero-sparkles",
      selection: %{prune_days: 14}
    },
    %{
      key: "checkpoints_30",
      title: "Delete rewind snapshots older than 30 days",
      note: "you can no longer rewind those runs",
      icon: "hero-arrow-uturn-left",
      selection: %{checkpoint_days: 30}
    },
    %{
      key: "vacuum",
      title: "Reclaim disk space",
      note: "compacts the file; deletes nothing",
      icon: "hero-arrows-pointing-in",
      selection: %{vacuum: true}
    }
  ]

  @doc "The one-click cleanups of the Quick tab (spec 49 §3)."
  @spec presets() :: [map()]
  def presets, do: @presets

  @doc "Every preset with the plan it would run (spec 49 §3), measured once."
  @spec previews([map()] | nil) :: [map()]
  def previews(sessions \\ nil) do
    sessions = sessions || sessions()

    for preset <- @presets do
      Map.put(preset, :plan, plan(preset.selection, sessions))
    end
  end

  # ------------------------------------------------------------------ the plan

  @doc """
  What a selection would delete (spec 49 §1.4): counts, bytes, and what is
  skipped and why.

  The resolved **session ids** are carried — they are the user's explicit
  choice, and there are tens of them. The checkpoint, journal and node sets are
  not: they can be hundreds of thousands of rows, so the plan carries their
  cutoff and the execution re-resolves them in batches.
  """
  @spec plan(selection(), [map()] | nil) :: plan()
  def plan(selection, sessions \\ nil) do
    sessions = sessions || sessions()
    now = DateTime.utc_now()

    {ids, skipped} = resolve_sessions(selection, sessions, now)
    by_id = Map.new(sessions, &{&1.id, &1})
    session_bytes = Enum.reduce(ids, 0, &(&2 + Map.fetch!(by_id, &1).bytes))

    prune_days = day_opt(selection[:prune_days])
    checkpoint_days = day_opt(selection[:checkpoint_days])
    journal_days = day_opt(selection[:journal_days])
    {research_ids, research_bytes} = resolve_research(selection, now)

    {prune_runs, prune_bytes} = measure(prunable_runs(prune_days, ids, now), :runs)

    {checkpoints, checkpoint_bytes} =
      measure(prunable_checkpoints(checkpoint_days, ids, now), :cp)

    {journals, journal_bytes} = measure(prunable_journals(journal_days, ids, now), :journal)

    items =
      [
        item(:sessions, "Sessions", length(ids), session_bytes),
        item(:payloads, "Runs with their details pruned", prune_runs, prune_bytes),
        item(:checkpoints, "Rewind snapshots", checkpoints, checkpoint_bytes),
        item(:journals, "Workflow journal rows", journals, journal_bytes),
        item(:research, "Research reports", length(research_ids), research_bytes)
      ]
      |> Enum.reject(&(&1.count == 0))

    %{
      items: items,
      skipped: skipped,
      session_ids: ids,
      # Pass 91: the sessions the user picked one by one. Only these may be archived ones, and
      # the execution checks that again.
      picked_ids: picked_ids(selection),
      prune_days: prune_days,
      checkpoint_days: checkpoint_days,
      journal_days: journal_days,
      research_ids: research_ids,
      total_count: Enum.reduce(items, 0, &(&2 + &1.count)),
      total_bytes: Enum.reduce(items, 0, &(&2 + &1.bytes)),
      vacuum: selection[:vacuum] == true,
      # spec 60 T21: the execution re-checks "pinned" with the same answer.
      include_pinned: selection[:include_pinned] == true,
      planned_at: now
    }
  end

  defp item(key, label, count, bytes), do: %{key: key, label: label, count: count, bytes: bytes}

  defp day_opt(n) when is_integer(n) and n >= 0, do: n

  defp day_opt(n) when is_binary(n) do
    case Integer.parse(n) do
      {days, _} when days >= 0 -> days
      _ -> nil
    end
  end

  defp day_opt(_), do: nil

  defp cutoff(days, now), do: DateTime.add(now, -days * 86_400, :second)

  defp picked_ids(selection), do: selection[:session_ids] |> List.wrap() |> Enum.uniq()

  # Spec 49 §4: running, open and (unless explicitly ticked) pinned sessions are
  # never in a plan. The reason travels with the row so the review can say it.
  # Pass 91: an archived one is in it only when the user picked that very session.
  defp resolve_sessions(selection, sessions, now) do
    include_pinned? = selection[:include_pinned] == true
    picked = MapSet.new(picked_ids(selection))

    selection
    |> candidates(sessions, now)
    |> Enum.reduce({[], []}, fn session, {ids, skipped} ->
      cond do
        session.running? ->
          {ids, [skip(session, :running) | skipped]}

        session.open? ->
          {ids, [skip(session, :open) | skipped]}

        session.archived? and session.id not in picked ->
          {ids, [skip(session, :archived) | skipped]}

        session.pinned? and not include_pinned? ->
          {ids, [skip(session, :pinned) | skipped]}

        true ->
          {[session.id | ids], skipped}
      end
    end)
    |> then(fn {ids, skipped} -> {Enum.reverse(ids), Enum.reverse(skipped)} end)
  end

  defp skip(session, reason),
    do: %{id: session.id, title: session.title, bytes: session.bytes, reason: reason}

  defp candidates(selection, sessions, now) do
    explicit = MapSet.new(picked_ids(selection))
    older = day_opt(selection[:older_than_days])
    empty? = selection[:empty_sessions] == true

    Enum.filter(sessions, fn s ->
      MapSet.member?(explicit, s.id) or
        (older != nil and DateTime.compare(s.updated_at, cutoff(older, now)) == :lt) or
        (empty? and s.messages == 0 and s.runs == 0)
    end)
  end

  defp resolve_research(selection, now) do
    explicit = List.wrap(selection[:research_ids])
    days = day_opt(selection[:research_days])

    query =
      cond do
        explicit != [] and days != nil ->
          from(r in Research.Research,
            where:
              r.id in ^explicit or
                (r.status in @finished and r.inserted_at < ^cutoff(days, now))
          )

        explicit != [] ->
          from(r in Research.Research, where: r.id in ^explicit)

        days != nil ->
          from(r in Research.Research,
            where: r.status in @finished and r.inserted_at < ^cutoff(days, now)
          )

        true ->
          nil
      end

    if query do
      # spec 74 EFFICIENCY-17: the sizes, not the texts, cross into the BEAM.
      rows =
        Repo.all(
          from(r in query, select: {r.id, col_bytes(r.summary) + col_bytes(r.interpretation)})
        )

      bytes =
        Enum.reduce(rows, 0, fn {id, text_bytes}, acc ->
          acc + text_bytes + dir_bytes(Research.dir(id))
        end)

      {Enum.map(rows, &elem(&1, 0)), bytes}
    else
      {[], 0}
    end
  end

  # ------------------------------------------------- what each operation covers

  # A prune never touches a run of a session that is about to go whole: its
  # bytes would be counted twice.
  defp prunable_runs(nil, _session_ids, _now), do: nil

  defp prunable_runs(days, session_ids, now) do
    from(r in Run,
      where:
        r.status in @finished and not is_nil(r.finished_at) and
          r.finished_at < ^cutoff(days, now) and r.pruned == false
    )
    |> exclude_conversations(session_ids)
  end

  defp prunable_checkpoints(nil, _session_ids, _now), do: nil

  defp prunable_checkpoints(days, session_ids, now) do
    from(c in Checkpoint, where: c.inserted_at < ^cutoff(days, now))
    |> exclude_live_runs(Engine.running_run_ids())
    |> exclude_conversations(session_ids)
  end

  defp prunable_journals(nil, _session_ids, _now), do: nil

  defp prunable_journals(days, session_ids, now) do
    from(j in JournalEntry,
      join: r in Run,
      on: r.id == j.run_id,
      join: w in WorkflowRun,
      on: w.run_id == r.id,
      where:
        r.status in @journal_finished and not is_nil(r.finished_at) and
          r.finished_at < ^cutoff(days, now)
    )
    |> exclude_run_conversations(session_ids)
  end

  # `not in ^[]` is not a safe no-op in SQL, so an empty exclusion adds no
  # clause at all.
  defp exclude_conversations(query, []), do: query

  defp exclude_conversations(query, ids),
    do: from(q in query, where: q.conversation_id not in ^ids)

  defp exclude_run_conversations(query, []), do: query

  defp exclude_run_conversations(query, ids),
    do: from([_j, r] in query, where: r.conversation_id not in ^ids)

  defp exclude_live_runs(query, []), do: query

  defp exclude_live_runs(query, run_ids),
    do: from(c in query, where: is_nil(c.run_id) or c.run_id not in ^run_ids)

  defp measure(nil, _what), do: {0, 0}

  defp measure(query, :runs) do
    agg(
      from(r in query,
        left_join: n in Node,
        on: n.run_id == r.id,
        select: {count(r.id, :distinct), sum(node_bytes(n))}
      )
    )
  end

  defp measure(query, :cp),
    do: agg(from(c in query, select: {count(c.id), sum(col_bytes(c.previous_content))}))

  defp measure(query, :journal),
    do: agg(from(j in query, select: {count(j.id), sum(col_bytes(j.result))}))

  # ------------------------------------------------------------- the execution

  @doc "Whether a cleanup is running right now."
  @spec running?() :: boolean()
  def running?, do: Registry.lookup(SwarmCode.Domain.Registry, :storage_cleanup) != []

  @doc """
  Executes a plan in a supervised task, reporting progress on `topic/0`
  (spec 49 §1.5).

  One at a time: a second call while one runs is `{:error, :busy}`.

  It ends with one of two messages: `{:storage_done, result}`, or `{:storage_failed, reason}`
  where the reason is `:busy`, the map of `failed/4` for a step that failed, or whatever else
  ended the task.
  """
  @spec run(plan()) :: {:ok, pid()} | {:error, :busy | term()}
  def run(plan) do
    if running?() do
      {:error, :busy}
    else
      Task.Supervisor.start_child(SwarmCode.Domain.TaskSupervisor, fn ->
        case Registry.register(SwarmCode.Domain.Registry, :storage_cleanup, nil) do
          {:ok, _} -> execute_or_tell(plan)
          _ -> broadcast({:storage_failed, :busy})
        end
      end)
    end
  end

  # Whoever waits for this task hears of its end, whatever it is.
  defp execute_or_tell(plan) do
    execute(plan, &broadcast/1)
  catch
    kind, reason ->
      broadcast({:storage_failed, Exception.normalize(kind, reason, __STACKTRACE__)})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @doc """
  Runs a plan in the calling process — the retention sweep's path (spec 49 §2),
  and what the tests drive. `notify` gets the messages that `run/1` broadcasts.

  A step that fails is the last one: `errors` of the result holds it, and `count` and
  `bytes_freed` are what was removed before.
  """
  @spec run_sync(plan(), (tuple() -> term())) :: map()
  def run_sync(plan, notify \\ fn _ -> :ok end), do: execute(plan, notify)

  defp execute(plan, notify) do
    before = file_bytes()

    state = %{
      done: 0,
      total: plan.total_count,
      bytes: 0,
      step: "",
      errors: [],
      vacuum: nil,
      notify: notify
    }

    state =
      state
      |> step("Workflow journals", &delete_journals(&1, plan))
      |> step("Rewind snapshots", &delete_checkpoints(&1, plan))
      |> step("Agent details", &prune_payloads(&1, plan))
      |> step("Research reports", &delete_research(&1, plan))
      |> step("Sessions", &delete_sessions(&1, plan))
      |> reclaim(plan)

    result = %{
      count: state.done,
      bytes_freed: state.bytes,
      before: before.db,
      after: file_bytes().db,
      reclaimable: reclaimable_bytes(),
      vacuum: state.vacuum,
      errors: state.errors
    }

    case state.errors do
      [] ->
        notify.({:storage_done, result})

      [error | _] ->
        removed = %{count: state.done, bytes_freed: state.bytes}
        notify.({:storage_failed, Map.merge(error, removed)})
    end

    result
  end

  defp step(%{errors: [_ | _]} = state, _label, _fun), do: state

  defp step(state, label, fun) do
    state = %{state | step: label}
    emit(state)
    # For what a step reads before its first piece.
    attempt(state, fun)
  end

  defp reclaim(state, %{vacuum: true}) do
    step(state, "Reclaiming disk space", fn state ->
      emit(%{state | done: state.total})
      %{state | vacuum: vacuum()}
    end)
  end

  defp reclaim(state, _plan), do: state

  # One piece of a step: `work` gives the state after it. When the database refuses the piece,
  # the state stays that of the pieces before it, which are gone for good, and the clean-up ends
  # here: a full or a busy database would refuse the rest as well.
  defp attempt(%{errors: [_ | _]} = state, _work), do: state

  defp attempt(state, work) do
    case work.(state) do
      {:error, reason} -> failed(state, :exit, reason, [])
      state -> state
    end
  catch
    kind, reason ->
      failed(state, kind, Exception.normalize(kind, reason, __STACKTRACE__), __STACKTRACE__)
  end

  defp failed(state, kind, reason, stack) do
    Logger.warning(
      "swarm_code storage: #{state.step} failed after #{state.done} items, " <>
        "#{mb(state.bytes)}: " <> CrashReport.format(kind, reason, stack)
    )

    %{state | errors: [%{step: state.step, reason: reason}]}
  end

  defp emit(state) do
    state.notify.(
      {:storage_progress,
       %{done: state.done, total: state.total, bytes_freed: state.bytes, step: state.step}}
    )

    state
  end

  defp advance(state, count, bytes),
    do: emit(%{state | done: state.done + count, bytes: state.bytes + bytes})

  # 1. journals ------------------------------------------------------------

  defp delete_journals(state, %{journal_days: nil}), do: state

  defp delete_journals(state, plan) do
    query = prunable_journals(plan.journal_days, plan.session_ids, plan.planned_at)

    state
    |> batch_delete(JournalEntry, from(j in query, select: j.id), fn ids ->
      Repo.one(from(j in JournalEntry, where: j.id in ^ids, select: sum(col_bytes(j.result)))) ||
        0
    end)
    |> log("workflow journal rows")
  end

  # 2. checkpoints ---------------------------------------------------------

  defp delete_checkpoints(state, %{checkpoint_days: nil}), do: state

  defp delete_checkpoints(state, plan) do
    query = prunable_checkpoints(plan.checkpoint_days, plan.session_ids, plan.planned_at)

    state
    |> batch_delete(Checkpoint, from(c in query, select: c.id), fn ids ->
      Repo.one(
        from(c in Checkpoint, where: c.id in ^ids, select: sum(col_bytes(c.previous_content)))
      ) || 0
    end)
    |> log("rewind snapshots")
  end

  defp batch_delete(state, schema, id_query, measure) do
    next =
      attempt(state, fn state ->
        case Repo.all(from(q in id_query, limit: @batch)) do
          [] ->
            state

          ids ->
            bytes = measure.(ids)

            with {:ok, {count, _}} <-
                   Repo.transaction(fn ->
                     Repo.delete_all(from(s in schema, where: s.id in ^ids))
                   end),
                 do: advance(state, count, bytes)
        end
      end)

    # The same count as before: nothing was left, or the batch was refused.
    if next.done == state.done, do: next, else: batch_delete(next, schema, id_query, measure)
  end

  # 3. payload prune -------------------------------------------------------

  defp prune_payloads(state, %{prune_days: nil}), do: state

  defp prune_payloads(state, plan) do
    query = prunable_runs(plan.prune_days, plan.session_ids, plan.planned_at)

    from(r in query, select: r.id)
    |> Repo.all()
    |> Enum.chunk_every(@run_batch)
    |> Enum.reduce(state, fn ids, state -> attempt(state, &prune_batch(&1, ids)) end)
    |> log("runs pruned")
  end

  defp prune_batch(state, ids) do
    # Spec 51 §1.9: consensus is reconstructed from the judge's prompt/result
    # and the submit_plan / write_spec op results (spec 37 §3); those rows
    # keep their text, and the reclaimed figure leaves them out the same way.
    keep_ops =
      Repo.all(
        from(o in Node,
          where: o.run_id in ^ids and o.op_type in ~w(submit_plan write_spec),
          select: o.id
        )
      )

    # Spec 51 §5.8: a run whose rounds were stored as they were produced
    # (`consensus_config["rounds_done"]`) reads its card from those entries,
    # so its judge rows are pruned like any worker; a run from before that
    # keeps the judge's text (the §1.9 interim).
    legacy =
      Repo.all(from(r in Run, where: r.id in ^ids, select: {r.id, r.consensus_config}))
      |> Enum.filter(fn {_id, cfg} -> List.wrap(Map.get(cfg || %{}, "rounds_done")) == [] end)
      |> Enum.map(&elem(&1, 0))

    keep_agents =
      Repo.all(
        from(a in Node,
          where: a.parent_id in ^keep_ops and a.run_id in ^legacy,
          select: a.id
        )
      )

    keep = keep_ops ++ keep_agents

    bytes =
      Repo.one(
        from(n in Node,
          where: n.run_id in ^ids and n.id not in ^keep,
          select: sum(node_bytes(n))
        )
      ) || 0

    pruned =
      Repo.transaction(fn ->
        # Spec 49 §4.4: the node rows stay. Status, tokens, cost, timings,
        # titles and the tree all keep working; only the exhaust goes.
        Repo.update_all(from(n in Node, where: n.run_id in ^ids and n.id not in ^keep),
          set: [result: nil, input: nil, prompt: nil, detail: nil]
        )

        Repo.update_all(from(r in Run, where: r.id in ^ids), set: [pruned: true])
      end)

    with {:ok, _} <- pruned, do: advance(state, length(ids), bytes)
  end

  # 4. research ------------------------------------------------------------

  defp delete_research(state, %{research_ids: []}), do: state

  defp delete_research(state, plan) do
    plan.research_ids
    |> Enum.reduce(state, fn id, state ->
      attempt(state, fn state ->
        bytes = research_bytes(id)
        Research.delete(id)
        advance(state, 1, bytes)
      end)
    end)
    |> log("researches")
  end

  defp research_bytes(id) do
    row =
      Repo.one(
        from(r in Research.Research,
          where: r.id == ^id,
          select: col_bytes(r.summary) + col_bytes(r.interpretation)
        )
      )

    case row do
      text_bytes when is_integer(text_bytes) -> text_bytes + dir_bytes(Research.dir(id))
      _ -> 0
    end
  end

  # 5. sessions ------------------------------------------------------------

  defp delete_sessions(state, %{session_ids: []}), do: state

  defp delete_sessions(state, plan) do
    # Spec 49 §4.1: "running" is re-checked here, not only at plan time — a run
    # can start between the preview and the Delete button.
    live = MapSet.new(running_conversation_ids())
    # spec 60 T21: so are "open" and "pinned" — a session opened or pinned after
    # the preview stays.
    open = MapSet.new(open_conversation_ids())
    include_pinned? = Map.get(plan, :include_pinned, false)
    # Pass 91: and "archived", unless the user picked it.
    picked = MapSet.new(Map.get(plan, :picked_ids, []))

    targets =
      Enum.filter(plan.session_ids, fn id ->
        not MapSet.member?(live, id) and not MapSet.member?(open, id) and
          deletable(id, picked, include_pinned?) != nil
      end)

    bytes_by_id = sessions_bytes(targets)

    plan.session_ids
    |> Enum.reduce(state, fn id, state ->
      attempt(state, fn state ->
        # Pass 91: the row is read again at its own turn. The ones before it take time, and one
        # that was archived, pinned or deleted meanwhile is no longer this clean-up's to delete.
        with {:ok, bytes} <- Map.fetch(bytes_by_id, id),
             %{} = conversation <- deletable(id, picked, include_pinned?) do
          delete_one(state, conversation, bytes)
        else
          _ ->
            Logger.info(
              "swarm_code storage: skipped session #{id} (live, open, archived, pinned or gone)"
            )

            state
        end
      end)
    end)
    |> log("sessions")
  end

  # The session's row as it is now, or nil when a clean-up must leave it.
  defp deletable(id, picked, include_pinned?) do
    with %{} = conversation <- Conversations.get(id),
         false <- conversation.archived_at != nil and id not in picked,
         false <- conversation.pinned_at != nil and not include_pinned? do
      conversation
    else
      _ -> nil
    end
  end

  defp delete_one(state, conversation, bytes) do
    case Conversations.delete(conversation) do
      {:ok, _} ->
        advance(state, 1, bytes)

      other ->
        Logger.warning(
          "swarm_code storage: #{conversation.id} not deleted: #{CrashReport.format(:exit, other)}"
        )

        state
    end
  end

  defp sessions_bytes([]), do: %{}

  defp sessions_bytes(ids) do
    runs =
      Repo.all(
        from(r in Run,
          left_join: n in Node,
          on: n.run_id == r.id,
          where: r.conversation_id in ^ids,
          group_by: r.conversation_id,
          select: {r.conversation_id, sum(node_bytes(n))}
        )
      )
      |> Map.new(fn {id, bytes} -> {id, bytes || 0} end)

    messages =
      Repo.all(
        from(m in Message,
          where: m.conversation_id in ^ids,
          group_by: m.conversation_id,
          select: {m.conversation_id, sum(msg_bytes(m))}
        )
      )
      |> Map.new(fn {id, bytes} -> {id, bytes || 0} end)

    checkpoints =
      Repo.all(
        from(c in Checkpoint,
          where: c.conversation_id in ^ids,
          group_by: c.conversation_id,
          select: {c.conversation_id, sum(col_bytes(c.previous_content))}
        )
      )
      |> Map.new(fn {id, bytes} -> {id, bytes || 0} end)

    journals =
      Repo.all(
        from(j in JournalEntry,
          join: r in Run,
          on: r.id == j.run_id,
          where: r.conversation_id in ^ids,
          group_by: r.conversation_id,
          select: {r.conversation_id, sum(col_bytes(j.result))}
        )
      )
      |> Map.new(fn {id, bytes} -> {id, bytes || 0} end)

    Map.new(ids, fn id ->
      {id,
       Map.get(runs, id, 0) + Map.get(messages, id, 0) +
         Map.get(checkpoints, id, 0) + Map.get(journals, id, 0)}
    end)
  end

  # Spec 49 §1.5: one line per destructive step, with counts and bytes.
  defp log(state, what) do
    Logger.info("swarm_code storage: #{state.step} — #{state.done} #{what}, #{mb(state.bytes)}")
    state
  end

  defp mb(bytes), do: :erlang.float_to_binary(bytes / 1_048_576, decimals: 1) <> " MB"

  # ---------------------------------------------------------------- the vacuum

  @doc """
  `PRAGMA wal_checkpoint(TRUNCATE)` then `VACUUM` (spec 49 §1.7).

  Refuses while anything runs — VACUUM takes an exclusive lock and a live agent
  would meet `SQLITE_BUSY` — and when the volume cannot hold a second copy of
  the file, which is what VACUUM writes before it swaps. It holds the
  Scheduler's tick for the duration.
  """
  @spec vacuum() ::
          {:ok, map()} | {:error, :runs_active | {:disk, non_neg_integer(), non_neg_integer()}}
  def vacuum do
    before = file_bytes()
    free = free_disk_bytes()
    needed = before.db * @vacuum_headroom

    cond do
      Engine.running_run_ids() != [] ->
        {:error, :runs_active}

      is_integer(free) and free < needed ->
        {:error, {:disk, needed, free}}

      true ->
        do_vacuum(before)
    end
  end

  defp do_vacuum(before) do
    pause_scheduler()

    try do
      Ecto.Adapters.SQL.query!(Repo, "PRAGMA wal_checkpoint(TRUNCATE)", [], timeout: :infinity)
      Ecto.Adapters.SQL.query!(Repo, "VACUUM", [], timeout: :infinity)
      # And again afterwards (spec 49 §5, browser check): in WAL mode the whole
      # rewritten database lands in the write-ahead log, so without this second
      # checkpoint the file shrinks by 11 MB while a 24 MB `-wal` sits next to
      # it and "freed" reads as zero.
      Ecto.Adapters.SQL.query!(Repo, "PRAGMA wal_checkpoint(TRUNCATE)", [], timeout: :infinity)
    after
      resume_scheduler()
    end

    now = file_bytes()
    freed = max(before.db + before.wal - (now.db + now.wal), 0)
    Logger.info("swarm_code storage: vacuum freed #{mb(freed)}")
    {:ok, %{before: before.db, after: now.db, freed: freed}}
  end

  @doc "Whether the Scheduler should skip this tick (a VACUUM holds it, spec 49 §2)."
  @spec paused?() :: boolean()
  def paused?, do: :persistent_term.get({__MODULE__, :paused}, false)

  defp pause_scheduler, do: :persistent_term.put({__MODULE__, :paused}, true)
  defp resume_scheduler, do: :persistent_term.put({__MODULE__, :paused}, false)

  # ------------------------------------------------------------- the retention

  @doc """
  The daily retention sweep (spec 49 §2), called by the Scheduler's tick.

  Returns `:skipped` unless a policy is set and the last sweep is more than a
  day old. It never vacuums — reclaiming disk is always the user's explicit act
  — and it never deletes a pinned, archived, open or running session.
  """
  @spec apply_retention(DateTime.t()) :: :ok | :skipped
  def apply_retention(now \\ DateTime.utc_now()) do
    settings = Settings.get()

    selection =
      %{}
      |> put_days(:older_than_days, settings.storage_retention_days)
      |> put_days(:prune_days, settings.storage_prune_days)

    cond do
      selection == %{} -> :skipped
      not due?(settings.storage_last_cleanup_at, now) -> :skipped
      running?() -> :skipped
      true -> sweep(selection, now)
    end
  end

  defp sweep(selection, now) do
    plan = plan(selection)
    Settings.update_quiet(%{storage_last_cleanup_at: now})

    if plan.total_count > 0 do
      Logger.info(
        "swarm_code storage: retention sweep — #{plan.total_count} items, #{mb(plan.total_bytes)}"
      )

      run_sync(plan)
    end

    :ok
  end

  @doc """
  pass74 (spec 74) ARCHITECTURE-9: the Scheduler's retention entry point.

  The sweep used to run inside the Scheduler's tick — due scheduled tasks
  started late behind it, a `catch_up: false` one could be recorded as
  `skipped` — and it never registered `:storage_cleanup`, so `running?/0` was
  false and a manual `run/1` (maybe with VACUUM) could start alongside it. It
  also stamped `storage_last_cleanup_at` before executing, so a sweep that
  raised waited a whole day.

  Now it reads the policy from the cached settings and, when a sweep is due
  and no cleanup runs, starts one in a supervised task that registers
  `:storage_cleanup` first, reports progress on `topic/0` like `run/1`, and
  stamps the day only after the plan executed. A raise or a step that failed
  logs a warning and leaves the stamp unset: the next tick tries again.
  """
  @spec maybe_start_retention(DateTime.t()) :: {:ok, pid()} | :skipped | {:error, term()}
  def maybe_start_retention(now \\ DateTime.utc_now()) do
    settings = Settings.get_cached()

    selection =
      %{}
      |> put_days(:older_than_days, settings.storage_retention_days)
      |> put_days(:prune_days, settings.storage_prune_days)

    cond do
      selection == %{} -> :skipped
      not due?(settings.storage_last_cleanup_at, now) -> :skipped
      running?() -> :skipped
      true -> start_retention(selection, now)
    end
  end

  defp start_retention(selection, now) do
    Task.Supervisor.start_child(SwarmCode.Domain.TaskSupervisor, fn ->
      case Registry.register(SwarmCode.Domain.Registry, :storage_cleanup, nil) do
        {:ok, _} -> retention_task(selection, now)
        # A cleanup started in between: it has the database.
        _taken -> :ok
      end
    end)
  end

  defp retention_task(selection, now) do
    plan = plan(selection)
    retention_seam(plan)

    result =
      if plan.total_count > 0 do
        Logger.info(
          "swarm_code storage: retention sweep — #{plan.total_count} items, #{mb(plan.total_bytes)}"
        )

        # The progress goes out as it happens; `:storage_done` waits for the
        # stamp, so whoever hears it reads the day as swept. A failure is in the
        # log only: nobody waits for this sweep, and the next tick tries again.
        execute(plan, fn
          {:storage_progress, _} = message -> broadcast(message)
          _end -> :ok
        end)
      end

    if result == nil or result.errors == [] do
      {:ok, _} = Settings.update_quiet(%{storage_last_cleanup_at: now})
      if result, do: broadcast({:storage_done, result})
      :ok
    else
      :error
    end
  rescue
    error ->
      message = error |> Exception.message() |> SwarmCode.Domain.LLM.HTTP.redact()
      Logger.warning("swarm_code storage: retention sweep failed, retried next tick — #{message}")
      :error
  end

  # Tests make a sweep raise through this seam; production never sets it.
  defp retention_seam(plan) do
    case Application.get_env(:swarm_code_daemon, :storage_retention_seam) do
      fun when is_function(fun, 1) -> fun.(plan)
      _ -> :ok
    end
  end

  defp put_days(selection, _key, nil), do: selection
  defp put_days(selection, key, days) when is_integer(days), do: Map.put(selection, key, days)

  defp due?(nil, _now), do: true
  defp due?(last, now), do: DateTime.diff(now, last, :second) >= 86_400

  # spec 72 D6: count and total disk usage of isolation directories in one pass.
  defp isolation_stats do
    for project <- SwarmCode.Domain.Projects.list(),
        dir = SwarmCode.Domain.Projects.Workspace.worktrees_dir(project.root_path),
        File.dir?(dir),
        reduce: {0, 0} do
      {dirs, bytes} ->
        count =
          case File.ls(dir) do
            {:ok, entries} -> length(entries)
            _ -> 0
          end

        # spec 74 ARCHITECTURE-19: a deadline and a byte bound on `du`.
        usage =
          case SwarmCode.Domain.OSProcess.run("du", ["-sk", dir],
                 timeout: 30_000,
                 max_bytes: 64 * 1024
               ) do
            {:ok, 0, out, _cut?} ->
              case Integer.parse(out) do
                {kb, _} -> kb * 1024
                _ -> 0
              end

            _ ->
              0
          end

        {dirs + count, bytes + usage}
    end
  rescue
    _ -> {0, 0}
  end
end
