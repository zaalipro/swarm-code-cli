defmodule SwarmCodeCLI.UI.Reducer.Watch do
  @moduledoc false
  alias SwarmCode.Protocol.Scope
  alias SwarmCodeCLI.UI.{State, WatchState, ReadModel, Scroll, PageState}
  alias SwarmCodeCLI.UI.DataSource.{Watch, Request}

  def open(state, slot, kind, id) do
    old = Map.fetch!(state.watches, slot)
    generation = old.generation + 1
    {ref, state} = State.next_id(state, "#{state.source_epoch}:watch")
    scope = %Scope{kind: kind, id: id, generation: generation}

    watch = %Watch{
      watch_ref: ref,
      slot: slot,
      scope: scope,
      generation: generation,
      page_size: 200,
      byte_limit: 1_048_576
    }

    next = %WatchState{
      watch_ref: ref,
      scope: scope,
      generation: generation,
      source_epoch: state.source_epoch,
      status: :frozen
    }

    requests =
      state.requests
      |> Enum.filter(fn {_, request} ->
        request.expected_response != :outcome and request.scope == old.scope
      end)
      |> Enum.sort_by(&elem(&1, 0))

    effects =
      Enum.map(requests, fn {id, _} -> {:cancel_request, id} end) ++
        if(old.watch_ref, do: [{:unwatch, old.watch_ref}], else: []) ++ [{:watch, watch}]

    state = %{
      state
      | watches: Map.put(state.watches, slot, next),
        requests: Map.drop(state.requests, Enum.map(requests, &elem(&1, 0))),
        pages: Map.delete(state.pages, slot)
    }

    {state, effects}
  end

  def close(state, slot) do
    old = state.watches[slot]
    next = %{old | watch_ref: nil, scope: nil, generation: old.generation + 1, status: :closed}

    requests =
      Enum.filter(state.requests, fn {_, request} ->
        request.expected_response != :outcome and request.scope == old.scope
      end)

    effects =
      Enum.map(requests, fn {id, _} -> {:cancel_request, id} end) ++
        if(old.watch_ref, do: [{:unwatch, old.watch_ref}], else: [])

    {%{
       state
       | watches: Map.put(state.watches, slot, next),
         requests: Map.drop(state.requests, Enum.map(requests, &elem(&1, 0)))
     }, effects}
  end

  @doc "Closes `slot`'s watch, when it is open, and forgets its page and the rows only it covered."
  def release(state, slot) do
    {state, effects} = if state.watches[slot].scope, do: close(state, slot), else: {state, []}

    {%{
       state
       | read_model: ReadModel.release(state.read_model, slot),
         pages: Map.delete(state.pages, slot)
     }, effects}
  end

  @doc "Whether a page of details or a run's inspector is open: the inspector's watch is theirs."
  def paged?(state),
    do:
      Enum.any?(
        state.layers,
        &(match?({:detail, _, _}, &1) or match?({:run_inspector, _, _}, &1))
      )

  def deliver(state, delivery) do
    slot =
      Enum.find([:shell, :workspace, :activity, :inspector], fn slot ->
        watch = state.watches[slot]

        watch.watch_ref == delivery.watch_ref and watch.scope == delivery.scope and
          watch.generation == delivery.generation and watch.source_epoch == state.source_epoch
      end)

    if slot, do: matching(state, slot, delivery), else: {state, []}
  end

  @doc """
  Asks for a fresh snapshot of `slot`'s watch, unless one is on its way.
  pass73 G2 (QA Q2-05): `reason` rides on the watch until the snapshot
  lands, so the session's cli.log says why (`SessionRuntime`).
  """
  def resync(state, slot, reason \\ :retry) do
    watch = state.watches[slot]

    if watch.resync_request_id || watch.status == :closed do
      {state, []}
    else
      {id, state} = State.next_id(state, :resync)

      request = %Request{
        request_id: id,
        kind: {:resync_watch, watch.watch_ref},
        scope: watch.scope,
        generation: watch.generation,
        origin: {:watch, watch.watch_ref},
        deadline: state.now + state.deadline_ms,
        expected_response: :watch_snapshot
      }

      watch = %{watch | status: :resyncing, resync_request_id: id, resync_reason: reason}

      state = %{
        state
        | watches: Map.put(state.watches, slot, watch),
          requests: Map.put(state.requests, id, request),
          pages:
            Map.update(
              state.pages,
              slot,
              %PageState{status: :resyncing},
              &%{&1 | status: :resyncing}
            )
      }

      {state, [{:query, request}]}
    end
  end

  def retry(state, slot) do
    case state.watches[slot] do
      %{status: :error, retry: :watch, scope: scope} -> open(state, slot, scope.kind, scope.id)
      %{status: :error} -> resync(state, slot)
      _ -> {state, []}
    end
  end

  defp matching(state, slot, %{kind: :watch_ready} = delivery) do
    watch = state.watches[slot]

    if not expected_snapshot?(slot, delivery.body, watch.scope) or
         delivery.revision < watch.revision or
         (delivery.revision == watch.revision and watch.status == :ready) or
         delivery.body.through_sequence < watch.sequence do
      {state, []}
    else
      watch = %{
        watch
        | status: :ready,
          revision: delivery.revision,
          sequence: delivery.body.through_sequence,
          resync_request_id: nil,
          resync_reason: nil,
          retry: nil
      }

      old = state.watches[slot]
      old_model = state.read_model
      candidate = state |> step_back(slot, delivery.body) |> install_snapshot(slot, delivery.body)

      if ReadModel.bounded?(candidate.read_model) do
        superseded_page =
          case Map.get(state.pages, slot) do
            %PageState{request_id: id} when is_binary(id) -> id
            _ -> nil
          end

        effects =
          if superseded_page && Map.has_key?(state.requests, superseded_page),
            do: [{:cancel_request, superseded_page}],
            else: []

        {state, asked} =
          ask_waiting(
            %{
              candidate
              | watches: Map.put(candidate.watches, slot, watch),
                requests: Map.drop(candidate.requests, [old.resync_request_id, superseded_page])
            },
            slot
          )

        {state, caught_up} =
          if slot == :inspector and ahead?(old_model, delivery.body),
            do: refresh(state, :snapshot_required),
            else: {state, []}

        {state, effects ++ asked ++ caught_up}
      else
        crowded(state, slot, delivery)
      end
    end
  end

  defp matching(state, slot, %{kind: :delta} = delivery) do
    watch = state.watches[slot]

    cond do
      # Sequence is the watch's ordering watermark. Revisions belong to the
      # individual entity and may legitimately be older than another entity's
      # latest update; ReadModel.delta performs the per-entity stale check.
      delivery.sequence <= watch.sequence ->
        {state, []}

      watch.status in [:resyncing, :closed, :frozen] ->
        {state, []}

      delivery.sequence != watch.sequence + 1 ->
        resync(state, slot, :gap)

      true ->
        case delta(state, slot, delivery.body) do
          {:error, :snapshot_required} ->
            if slot in [:workspace, :inspector] and state.watches.inspector.scope != nil and
                 ReadModel.full?(state.read_model) and not paged?(state) do
              {state, closed} = release(state, :inspector)
              {state, asked} = refresh(state, :snapshot_required)
              {state, closed ++ asked}
            else
              resync(state, slot, :snapshot_required)
            end

          {:ok, model, changed, removed} ->
            old_ids = Map.get(state.read_model.order, slot, [])

            watch = %{
              watch
              | revision: max(watch.revision, delivery.revision),
                sequence: delivery.sequence
            }

            state = %{state | read_model: model, watches: Map.put(state.watches, slot, watch)}
            {state, overflow} = update_scrolls(state, slot, changed, removed, old_ids)
            if overflow, do: resync(state, slot, :overflow), else: {state, []}
        end
    end
  end

  defp matching(state, slot, %{kind: kind, body: body})
       when kind in [:closed, :resyncing, :error] do
    status = if kind == :error, do: :error, else: kind
    previous = state.watches[slot]
    recovery = previous.resync_request_id

    watch =
      if kind == :error do
        %{
          previous
          | status: status,
            resync_request_id: nil,
            retry: previous.retry || if(previous.status == :frozen, do: :watch, else: :resync)
        }
      else
        %{previous | status: status}
      end

    state =
      if kind == :error,
        do: %{state | requests: Map.delete(state.requests, recovery)},
        else: state

    page = Map.get(state.pages, slot, %PageState{})

    {%{
       state
       | watches: Map.put(state.watches, slot, watch),
         pages:
           Map.put(state.pages, slot, %{
             page
             | status: status,
               request_id: if(kind == :error, do: nil, else: page.request_id),
               error: if(kind == :error, do: body, else: page.error)
           })
     }, []}
  end

  defp matching(state, _, _), do: {state, []}

  # An opened run's words come over both watches, and the service joins the
  # chunks that wait in each one's queue: the conversation's watch alone
  # writes them into a row it covers, or they would stand there twice.
  defp delta(state, :inspector, %{kind: :stream_append, entity_id: id} = body) do
    model = state.read_model

    if state.watches.workspace.status == :ready and
         id in get_in(model.coverage, [Access.key(:workspace, %{}), Access.key(:transcript, [])]),
       do: {:ok, model, [], []},
       else: ReadModel.delta(model, :inspector, body)
  end

  defp delta(state, slot, body), do: ReadModel.delta(state.read_model, slot, body)

  # Whether a run's snapshot has brought a message further than the
  # conversation's watch is, which writes its words (`delta/3`). The next chunk
  # there may be joined from words the message has now and words it has not:
  # only a fresh snapshot tells them apart. Nothing streams into a node's row.
  defp ahead?(model, %{transcript: %{items: rows}}) do
    covered = get_in(model.coverage, [Access.key(:workspace, %{}), Access.key(:transcript, [])])

    Enum.any?(rows, fn %{id: id, revision: revision} = row ->
      id != row.node_id and
        match?(%{^id => %{revision: held}} when held < revision, model.transcript) and
        id in covered
    end)
  end

  defp ahead?(_model, _body), do: false

  # The same the other way round: while the conversation's watch waited, the
  # run's wrote the words of a message. The conversation's queue brings them
  # again, from its snapshot on, so the message starts from the snapshot's row.
  defp step_back(state, :workspace, %{transcript: %{items: rows}}) do
    further =
      for %{id: id, revision: revision} = row <- rows,
          id != row.node_id,
          match?(%{^id => %{revision: held}} when held > revision, state.read_model.transcript),
          do: id

    update_in(state.read_model.transcript, &Map.drop(&1, further))
  end

  defp step_back(state, _slot, _body), do: state

  # Runs in frames: an opened run is watched beside its conversation. Each
  # snapshot keeps the rows the other slot covers, so a full table would never
  # shrink again and both watches would stay `:resyncing`. The inspector's rows
  # give way: the conversation's snapshot is then installed at once, and an
  # inspector's one waits for a fresh one of the conversation
  # (`Reducer.MainView` opens the run's watch again when that is ready). Two
  # snapshots of 200 rows always fit, so only new rows, or older ones that were
  # paged in, can bring us back here.
  defp crowded(state, :workspace, delivery) do
    if Map.has_key?(state.read_model.coverage, :inspector) do
      {state, closed} = give_way(state)
      {state, effects} = matching(state, :workspace, delivery)
      {state, closed ++ effects}
    else
      resync(state, :workspace, :unbounded)
    end
  end

  defp crowded(state, :inspector, delivery) do
    if state.watches.workspace.scope == nil and
         Map.has_key?(state.read_model.coverage, :workspace) do
      # No conversation is watched, so no snapshot of one is to come: it is the
      # rows it left that give way.
      {state, []} = release(state, :workspace)
      matching(state, :inspector, delivery)
    else
      {state, closed} = give_way(state)
      {state, asked} = refresh(state, :unbounded)
      {state, closed ++ asked}
    end
  end

  defp crowded(state, slot, _delivery), do: resync(state, slot, :unbounded)

  # A page of details keeps its watch, which asks again after the conversation.
  defp give_way(state) do
    if paged?(state) do
      watch = state.watches.inspector

      waiting = %{
        watch
        | status: :resyncing,
          resync_request_id: nil,
          resync_reason: :unbounded
      }

      {%{
         state
         | read_model: ReadModel.release(state.read_model, :inspector),
           watches: Map.put(state.watches, :inspector, waiting),
           requests: Map.delete(state.requests, watch.resync_request_id)
       }, []}
    else
      release(state, :inspector)
    end
  end

  defp ask_waiting(state, :workspace) do
    case state.watches.inspector do
      %{status: :resyncing, resync_request_id: nil, resync_reason: :unbounded} ->
        resync(state, :inspector, :unbounded)

      _ ->
        {state, []}
    end
  end

  defp ask_waiting(state, _slot), do: {state, []}

  # A fresh snapshot of the conversation, unless one is on its way.
  defp refresh(state, reason) do
    if state.watches.workspace.status == :ready,
      do: resync(state, :workspace, reason),
      else: {state, []}
  end

  def install_snapshot(state, slot, body) do
    old_ids = Map.get(state.read_model.order, slot, [])
    model = ReadModel.snapshot(state.read_model, slot, body)

    page_body =
      if match?(%{transcript: %{}}, body) and slot in [:workspace, :inspector],
        do: body.transcript,
        else: body

    state = %{
      state
      | read_model: model,
        pages: Map.put(state.pages, slot, PageState.from_snapshot(page_body))
    }

    state =
      if Map.get(body, :presence) == :removed,
        do:
          elem(
            update_scrolls(state, slot, [], old_ids -- Map.get(model.order, slot, []), old_ids),
            0
          ),
        else: state

    region = region(slot)

    if region do
      scroll = Map.get(state.scrolls, region, %Scroll{})

      %{
        state
        | scrolls:
            Map.put(state.scrolls, region, %{
              scroll
              | before_cursor: Map.get(page_body, :before_cursor),
                after_cursor: Map.get(page_body, :after_cursor)
            })
      }
    else
      state
    end
  end

  defp update_scrolls(state, slot, changed, removed, old_ids) do
    region = region(slot)

    if region do
      ids = Map.get(state.read_model.order, slot, [])

      scroll =
        Enum.reduce(
          removed,
          Map.get(state.scrolls, region, %Scroll{}),
          &Scroll.repair(&2, &1, old_ids, ids)
        )

      {scroll, overflow} =
        Enum.reduce(changed, {scroll, false}, fn id, {acc, overflow} ->
          case Scroll.change(acc, id) do
            {:ok, next} -> {next, overflow}
            {:error, _, _} -> {acc, true}
          end
        end)

      selection = Map.get(state.selection, Atom.to_string(region))

      selection =
        if selection in removed,
          do: Enum.at(ids, Enum.find_index(old_ids, &(&1 == selection)) || 0) || List.last(ids),
          else: selection

      {%{
         state
         | scrolls: Map.put(state.scrolls, region, scroll),
           selection: Map.put(state.selection, Atom.to_string(region), selection)
       }, overflow}
    else
      {state, false}
    end
  end

  defp expected_snapshot?(:shell, %SwarmCodeCLI.UI.DataSource.DTO.ShellSnapshot{}, _), do: true

  defp expected_snapshot?(:activity, %SwarmCodeCLI.UI.DataSource.DTO.ActivitySnapshot{}, _),
    do: true

  defp expected_snapshot?(
         :workspace,
         %SwarmCodeCLI.UI.DataSource.DTO.WorkspaceSnapshot{conversation_id: id},
         %{kind: :conversation, id: id}
       ),
       do: true

  defp expected_snapshot?(:workspace, %SwarmCodeCLI.UI.DataSource.DTO.WorkspaceSnapshot{}, %{
         kind: :run
       }),
       do: true

  defp expected_snapshot?(slot, %SwarmCodeCLI.UI.DataSource.DTO.RunDetailSnapshot{run: run}, %{
         kind: :run,
         id: id
       })
       when slot in [:workspace, :inspector],
       do: is_nil(run) or run.id == id

  defp expected_snapshot?(_, _, _), do: false
  def region(:shell), do: :navigator
  def region(:inspector), do: :inspector
  def region(slot) when slot in [:workspace, :activity], do: :main
  def region(_), do: nil
end
