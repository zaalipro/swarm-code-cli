defmodule SwarmCodeCLI.UI.ReadModel do
  @moduledoc "Bounded normalized facts. Snapshots replace slot coverage; streams materialize on demand."
  alias SwarmCodeCLI.UI.{ChunkDeque, Intent}
  alias SwarmCodeCLI.UI.DataSource.{DTO, Delta}
  @derive {Inspect, only: []}
  defstruct snapshots: %{},
            runs: %{},
            transcript: %{},
            agents: %{},
            interactions: %{},
            activity: %{},
            changes: %{},
            verdicts: %{},
            # pass70: background commands (per run, with their snapshots),
            # provider rate limits (by provider id, from the shell) and the
            # newest toasts (transient, no snapshot).
            background: %{},
            shells: %{},
            rate_limits: %{},
            toasts: [],
            # cli020 C4: the ncode app is open on the same database (the shell
            # watch's `desktop_running` delta).
            desktop_running: false,
            # cli021 C2: the side panel's vitals (`DTO.Vitals`) of the shown
            # conversation: model speeds and memory, nil before the first.
            vitals: nil,
            # pass76: the live runs and waits of the session's other
            # conversations (`DTO.Elsewhere`, from the shell watch), nil
            # before the first.
            elsewhere: nil,
            # Runs in frames: the project's deep researches, newest first
            # (`DTO.ResearchFact`, from the shell watch).
            researches: [],
            # orbit §3.2: the newest home revision a `home_stale` delta named
            # (the max; Home re-asks its overview while it is open).
            home_revision: 0,
            order: %{},
            coverage: %{},
            chunks: %ChunkDeque{}

  @type t :: %__MODULE__{}
  @tables [
    :runs,
    :transcript,
    :agents,
    :interactions,
    :activity,
    :changes,
    :verdicts,
    :background,
    # cli020 C15: the conversation's `!` shell commands (`DTO.ShellItem`).
    :shells
  ]
  @toast_limit 16
  @rate_limit_limit 32

  def snapshot(model, slot, body) do
    incoming = install(%__MODULE__{}, slot, body)
    old_coverage = Map.get(model.coverage, slot, %{})
    previous = model

    model =
      Enum.reduce(@tables, model, fn field, acc ->
        shared =
          previous.coverage
          |> Map.delete(slot)
          |> Map.values()
          |> Enum.flat_map(&Map.get(&1, field, []))

        incoming_ids = Map.keys(Map.fetch!(incoming, field))

        removed =
          Enum.reject(Map.get(old_coverage, field, []), &(&1 in shared or &1 in incoming_ids))

        Map.update!(acc, field, &Map.drop(&1, removed))
      end)

    replaced =
      Enum.flat_map(incoming.transcript, fn {id, row} ->
        case Map.get(previous.transcript, id) do
          nil -> [id]
          old -> if entity_revision(row) >= entity_revision(old), do: [id], else: []
        end
      end)

    removed = Map.keys(previous.transcript) -- Map.keys(model.transcript)
    chunks = Enum.reduce(Enum.uniq(replaced ++ removed), model.chunks, &ChunkDeque.delete(&2, &1))
    model = %{model | snapshots: Map.put(model.snapshots, slot, body), chunks: chunks}
    install(model, slot, body)
  end

  @doc """
  Forgets a closed slot: the rows no other slot covers and what was streamed
  into them. They would count toward the tables' limit until its next snapshot.
  """
  def release(model, slot) do
    case Map.pop(model.coverage, slot) do
      {nil, _coverage} ->
        model

      {fields, coverage} ->
        dropped =
          Map.new(@tables, fn field ->
            kept = coverage |> Map.values() |> Enum.flat_map(&Map.get(&1, field, []))
            {field, MapSet.difference(MapSet.new(Map.get(fields, field, [])), MapSet.new(kept))}
          end)

        model =
          Enum.reduce(dropped, model, fn {field, ids}, acc ->
            Map.update!(acc, field, &Map.drop(&1, MapSet.to_list(ids)))
          end)

        %{
          model
          | coverage: coverage,
            snapshots: Map.delete(model.snapshots, slot),
            order: Map.put(model.order, slot, []),
            chunks: Enum.reduce(dropped.transcript, model.chunks, &ChunkDeque.delete(&2, &1))
        }
    end
  end

  def items(model, slot) do
    table =
      if slot == :activity,
        do: model.activity,
        else: if(slot == :shell, do: model.runs, else: model.transcript)

    Enum.flat_map(Map.get(model.order, slot, []), fn id ->
      case Map.fetch(table, id) do
        {:ok, item} -> [item]
        :error -> []
      end
    end)
  end

  @doc """
  Whether `item` belongs to no run the client knows: a message a fork copied, or one of
  a run older than the runs on hand. Nothing about a run can be asked for it.
  """
  def runless?(model, item),
    do: item.kind != :shell and not Map.has_key?(model.runs, item.run_id)

  def transcript_item(model, id) do
    case Map.get(model.transcript, id) do
      nil ->
        nil

      item ->
        %{
          item
          | text: materialize(model, item, :text),
            reasoning: materialize(model, item, :reasoning)
        }
    end
  end

  def delta(model, _slot, %Delta{kind: kind} = delta)
      when kind in [:stream_append, :stream_reset] do
    item = Map.get(model.transcript, delta.entity_id)

    cond do
      is_nil(item) ->
        {:error, :snapshot_required}

      delta.revision <= item.revision ->
        {:ok, model, [item.id], []}

      kind == :stream_append and item.attempt_id != delta.attempt_id ->
        {:error, :snapshot_required}

      true ->
        key = {delta.entity_id, delta.channel, delta.attempt_id}
        chunks = model.chunks

        chunks =
          if kind == :stream_append and not Map.has_key?(chunks.entries, key),
            do: elem(ChunkDeque.append(chunks, key, Map.fetch!(item, delta.channel)), 1),
            else: chunks

        result =
          if kind == :stream_reset,
            do: ChunkDeque.reset(chunks, key, delta.text),
            else: ChunkDeque.append(chunks, key, delta.text)

        case result do
          {:ok, next} ->
            item =
              if kind == :stream_reset and item.attempt_id != delta.attempt_id,
                do: %{item | text: "", reasoning: ""},
                else: item

            item = %{item | attempt_id: delta.attempt_id, revision: delta.revision}

            item =
              if kind == :stream_reset, do: Map.put(item, delta.channel, delta.text), else: item

            {:ok, %{model | chunks: next, transcript: Map.put(model.transcript, item.id, item)},
             [item.id], []}

          {:error, _, _} ->
            {:error, :snapshot_required}
        end
    end
  end

  def delta(model, slot, %Delta{kind: kind, entity_id: id, body: body})
      when kind in [
             :node_upsert,
             :run_update,
             :agent_update,
             :interaction_upsert,
             :activity_upsert,
             :change_upsert,
             :verdict_upsert,
             :background_upsert,
             :shell_upsert
           ] do
    field =
      case kind do
        :node_upsert -> :transcript
        :run_update -> :runs
        :agent_update -> :agents
        :interaction_upsert -> :interactions
        :activity_upsert -> :activity
        :change_upsert -> :changes
        :verdict_upsert -> :verdicts
        :background_upsert -> :background
        :shell_upsert -> :shells
      end

    table = Map.fetch!(model, field)
    held = Map.get(table, id)
    newer_held? = held != nil and entity_revision(held) > entity_revision(body)

    cond do
      not Intent.valid_id?(id) or (held == nil and map_size(table) >= 512) ->
        {:error, :snapshot_required}

      # What another slot has brought already may still be new to this one.
      newer_held? and id in get_in(model.coverage, [Access.key(slot, %{}), Access.key(field, [])]) ->
        {:ok, model, [], []}

      true ->
        model = Map.put(model, field, Map.put(table, id, if(newer_held?, do: held, else: body)))
        model = track(model, slot, field, [id])
        order = Map.get(model.order, slot, [])

        visible? =
          field == :transcript or (slot == :shell and field == :runs) or
            (slot == :activity and field == :activity)

        order = if visible? and id not in order, do: order ++ [id], else: order

        chunks =
          if kind == :node_upsert and not newer_held?,
            do: ChunkDeque.delete(model.chunks, id),
            else: model.chunks

        {:ok, %{model | order: Map.put(model.order, slot, order), chunks: chunks},
         if(visible?, do: [id], else: []), []}
    end
  end

  def delta(model, slot, %Delta{kind: kind, entity_id: id})
      when kind in [
             :transcript_remove,
             :interaction_remove,
             :activity_remove,
             :change_remove,
             :background_remove,
             :shell_remove
           ] do
    field =
      case kind do
        :transcript_remove -> :transcript
        :interaction_remove -> :interactions
        :activity_remove -> :activity
        :change_remove -> :changes
        :background_remove -> :background
        :shell_remove -> :shells
      end

    model = Map.update!(model, field, &Map.delete(&1, id))

    model = %{
      model
      | coverage:
          Map.new(model.coverage, fn {slot, fields} ->
            {slot, Map.update(fields, field, [], &List.delete(&1, id))}
          end)
    }

    # pass71 F17 (review R5): an approval's interaction and its op's
    # transcript item share an id, so settling the approval removed the op
    # from the transcript's order and a denied command vanished until the
    # conversation was reopened. Only a field the slot's order lists removes
    # from it.
    listed? = field == :transcript or (slot == :activity and field == :activity)

    order =
      if listed?,
        do: Map.update(model.order, slot, [], &List.delete(&1, id)),
        else: model.order

    chunks =
      if field == :transcript, do: ChunkDeque.delete(model.chunks, id), else: model.chunks

    {:ok, %{model | order: order, chunks: chunks}, [], [id]}
  end

  def delta(_model, _slot, %Delta{kind: :snapshot_required}), do: {:error, :snapshot_required}

  def delta(model, slot, %Delta{kind: kind, body: body})
      when kind in [:counts_update, :connection] do
    field = if kind == :counts_update, do: :counts, else: :connection

    snapshots =
      Map.update(model.snapshots, slot, nil, fn snapshot ->
        if Map.has_key?(snapshot, field), do: Map.put(snapshot, field, body), else: snapshot
      end)

    {:ok, %{model | snapshots: snapshots}, [], []}
  end

  def delta(model, :workspace, %Delta{kind: :workspace_metadata, body: body, revision: revision}) do
    case model.snapshots[:workspace] do
      %DTO.WorkspaceSnapshot{conversation_id: id} = snapshot when id == body.conversation_id ->
        if revision <= snapshot.revision do
          {:ok, model, [], []}
        else
          fields =
            Map.drop(Map.from_struct(body), [:conversation_id]) |> Map.put(:revision, revision)

          snapshots = Map.put(model.snapshots, :workspace, struct(snapshot, fields))
          {:ok, %{model | snapshots: snapshots}, [], []}
        end

      _ ->
        {:error, :snapshot_required}
    end
  end

  # A toast has no snapshot: the newest few are kept, newest first, one per id.
  def delta(model, _slot, %Delta{kind: :toast, body: %DTO.Toast{} = toast}) do
    toasts =
      [toast | Enum.reject(model.toasts, &(&1.id == toast.id))]
      |> Enum.take(@toast_limit)

    {:ok, %{model | toasts: toasts}, [], []}
  end

  def delta(model, _slot, %Delta{kind: :rate_limit, body: %DTO.RateLimit{} = limit}) do
    limits = model.rate_limits

    cond do
      not Map.has_key?(limits, limit.provider_id) and map_size(limits) >= @rate_limit_limit ->
        {:error, :snapshot_required}

      Map.has_key?(limits, limit.provider_id) and
          limits[limit.provider_id].revision > limit.revision ->
        {:ok, model, [], []}

      true ->
        {:ok, %{model | rate_limits: Map.put(limits, limit.provider_id, limit)}, [], []}
    end
  end

  def delta(model, _slot, %Delta{kind: :desktop_running, body: %DTO.DesktopPresence{} = body}),
    do: {:ok, %{model | desktop_running: body.running}, [], []}

  # cli021 C2: the newest reading replaces the last; the daemon sends them in
  # order, and a reading older than the one held (by its instant) is dropped.
  def delta(model, _slot, %Delta{kind: :vitals, body: %DTO.Vitals{} = body}) do
    case model.vitals do
      %DTO.Vitals{conversation_id: same, sampled_at: held}
      when same == body.conversation_id and held > body.sampled_at ->
        {:ok, model, [], []}

      _ ->
        {:ok, %{model | vitals: body}, [], []}
    end
  end

  # pass76: the daemon sends the whole fact whenever it changes, in order.
  def delta(model, _slot, %Delta{kind: :elsewhere, body: %DTO.Elsewhere{} = body}),
    do: {:ok, %{model | elsewhere: body}, [], []}

  # Runs in frames: the whole list, whenever it changed, in order.
  def delta(model, _slot, %Delta{kind: :researches, body: %DTO.Researches{list: list}}),
    do: {:ok, %{model | researches: list}, [], []}

  # orbit §3.2: an invalidation, not a payload; only the newest revision is kept.
  def delta(model, _slot, %Delta{kind: :home_stale, body: %DTO.HomeStale{revision: revision}}),
    do: {:ok, %{model | home_revision: max(model.home_revision, revision)}, [], []}

  # Metadata only ever describes the workspace's conversation; anywhere else
  # there is nothing it could update.
  def delta(model, _slot, %Delta{kind: :workspace_metadata}), do: {:ok, model, [], []}

  # A newer daemon's delta this client does not know is not a crash.
  def delta(model, _slot, %Delta{}), do: {:ok, model, [], []}

  defp install(model, slot, body) do
    runs =
      case body do
        %DTO.RunDetailSnapshot{run: run} -> if run, do: [run], else: []
        _ -> Map.get(body, :runs, [])
      end

    transcript =
      case body do
        %DTO.TranscriptWindow{items: rows} -> rows
        %{transcript: %{items: rows}} -> rows
        _ -> []
      end

    activity = if match?(%DTO.ActivitySnapshot{}, body), do: body.items, else: []

    rows =
      case slot do
        :shell -> runs
        :activity -> activity
        _ -> transcript
      end

    interactions =
      Map.get(body, :interactions, []) ++
        Enum.flat_map(activity, fn item ->
          if item.interaction, do: [item.interaction], else: []
        end)

    changes = Map.get(body, :changes, [])
    verdicts = Map.get(body, :verdicts, [])
    background = Map.get(body, :background, []) || []
    shells = Map.get(body, :shells, []) || []

    model =
      case Map.get(body, :rate_limits) do
        limits when is_list(limits) and slot == :shell ->
          %{
            model
            | rate_limits:
                limits |> Enum.take(@rate_limit_limit) |> Map.new(&{&1.provider_id, &1})
          }

        _ ->
          model
      end

    model =
      case Map.get(body, :vitals) do
        %DTO.Vitals{} = vitals when slot == :shell -> %{model | vitals: vitals}
        _ -> model
      end

    model =
      case Map.get(body, :elsewhere) do
        %DTO.Elsewhere{} = elsewhere when slot == :shell -> %{model | elsewhere: elsewhere}
        _ -> model
      end

    # Runs in frames: a snapshot leaves the key out when there are none, so
    # what is held from before goes with it.
    model =
      case body do
        %DTO.ShellSnapshot{researches: %DTO.Researches{list: list}} -> %{model | researches: list}
        %DTO.ShellSnapshot{} -> %{model | researches: []}
        _ -> model
      end

    coverage = %{
      runs: Enum.map(runs, & &1.id),
      transcript: Enum.map(transcript, & &1.id),
      activity: Enum.map(activity, & &1.id),
      agents: Enum.map(Map.get(body, :agents, []), & &1.id),
      interactions: Enum.map(interactions, & &1.id),
      changes: Enum.map(changes, & &1.id),
      verdicts: Enum.map(verdicts, & &1.id),
      background: Enum.map(background, & &1.id),
      shells: Enum.map(shells, & &1.id)
    }

    model = %{model | coverage: Map.put(model.coverage, slot, coverage)}

    model
    |> put_rows(:runs, runs)
    |> put_rows(:transcript, transcript)
    |> put_rows(:activity, activity)
    |> put_rows(:agents, Map.get(body, :agents, []))
    |> put_rows(:interactions, interactions)
    |> put_rows(:changes, changes)
    |> put_rows(:verdicts, verdicts)
    |> put_rows(:background, background)
    |> put_rows(:shells, shells)
    |> Map.update!(:order, &Map.put(&1, slot, Enum.map(rows, fn row -> row.id end)))
  end

  defp track(model, slot, field, ids) do
    fields = Map.get(model.coverage, slot, %{})
    fields = Map.update(fields, field, ids, &Enum.uniq(&1 ++ ids))
    %{model | coverage: Map.put(model.coverage, slot, fields)}
  end

  def bounded?(model), do: Enum.all?(@tables, &(map_size(Map.fetch!(model, &1)) <= 512))

  @doc "Whether the transcript can take `count` more rows and stay `bounded?/1`."
  def room?(model, count), do: map_size(model.transcript) + count <= 512

  @doc "Whether a table is full: `delta/3` refuses its next new row."
  def full?(model), do: Enum.any?(@tables, &(map_size(Map.fetch!(model, &1)) >= 512))

  defp entity_revision(row), do: Map.get(row, :revision, Map.get(row, :expected_revision, 0))

  defp put_rows(model, field, rows),
    do:
      Map.update!(model, field, fn table ->
        Enum.reduce(rows, table, fn row, acc ->
          existing = Map.get(acc, row.id)

          if existing &&
               Map.get(existing, :revision, Map.get(existing, :expected_revision, 0)) >
                 Map.get(row, :revision, Map.get(row, :expected_revision, 0)),
             do: acc,
             else: Map.put(acc, row.id, row)
        end)
      end)

  defp materialize(model, item, channel) do
    key = {item.id, channel, item.attempt_id}

    if Map.has_key?(model.chunks.entries, key),
      do: ChunkDeque.materialize(model.chunks, key),
      else: Map.fetch!(item, channel)
  end
end
