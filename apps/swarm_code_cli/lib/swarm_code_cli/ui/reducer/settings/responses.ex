defmodule SwarmCodeCLI.UI.Reducer.Settings.Responses do
  @moduledoc """
  The service's answers to the settings layer (spec §3.4.2, §3.4.4, §3.7.4):

    * a `settings.query` answer fills the layer's data (values, record pages,
      records, files, views, task results) and settles the cursor and the
      deep link;
    * a `settings.command` answer finishes its write (a value write goes to
      `Commit`), runs the section's `after:` ops, keeps the task it started,
      puts `field_errors` into the draft, and says what happened;
    * `settings_update` (another write, here or elsewhere) re-reads what the
      page shows; `settings_task` moves a task row and fetches its result
      when it ends;
    * a watch that resynced (reconnect) re-sends what the page needs.

  Answers are matched by the layer's generation and the request's reference
  (`Settings.Wire`); anything else is dropped as stale.
  """

  alias SwarmCodeCLI.UI.DataSource.DTO

  alias SwarmCodeCLI.UI.DataSource.DTO.{
    SettingsFile,
    SettingsOpen,
    SettingsRecord,
    SettingsRecordPage,
    SettingsResult,
    SettingsSnapshot,
    SettingsTaskView,
    SettingsValues
  }

  alias SwarmCodeCLI.UI.Reducer.Settings.{Commit, Ops}
  alias SwarmCodeCLI.UI.Reducer.Settings.Paste, as: PasteTarget

  alias SwarmCodeCLI.UI.Settings.{
    Data,
    DeepLink,
    IntegrationRows,
    Layer,
    Nav,
    Page,
    Sections,
    Wire
  }

  @refresh_words "Couldn't tell whether that was saved; reloading."

  # ---------------------------------------------------------- responses

  @doc "A settings answer for `request` (its entry already matched scope and generation)."
  @spec response(map(), map(), term()) :: {map(), list()}
  def response(state, request, body) do
    state = %{state | requests: Map.delete(state.requests, request.request_id)}

    with {:settings, generation, {_kind, ref}} <- request.origin,
         %Layer{generation: ^generation} = layer <- state.settings,
         %{request_id: id} = meta when id == request.request_id <- Map.get(layer.requests, ref) do
      state = %{state | settings: %{layer | requests: Map.delete(layer.requests, ref)}}
      {state, effects} = handle(state, meta, body)
      {state, more} = settle(state)
      {state, effects ++ more}
    else
      _ -> {state, []}
    end
  end

  # -- loads
  defp handle(state, %{kind: :load, load: load}, {:settings_failed, _id, words}),
    do: {load_failed(state, load, words), []}

  defp handle(state, %{kind: :load, load: load}, %SettingsSnapshot{available: false} = snapshot) do
    words = snapshot.message || Wire.unavailable_words()
    {load_failed(state, load, words), []}
  end

  defp handle(
         %{settings: layer} = state,
         %{kind: :load, load: load},
         %SettingsSnapshot{} = snapshot
       ) do
    data = %{layer.data | revision: max(layer.data.revision, snapshot.revision)}
    data = put(data, load, snapshot.view, snapshot.body, state.now)
    state = %{state | settings: %{layer | data: data, available: true, message: nil}}
    {state, effects} = follow_desktop(state)
    {state, more} = more_pages(state, load, snapshot.body)
    {state, effects ++ more}
  end

  # -- value writes
  defp handle(state, %{kind: :write, write_ref: ref}, {:settings_failed, _id, words}),
    do: Commit.daemon_result(state, ref, {:failed, words})

  defp handle(state, %{kind: :write, write_ref: ref}, %SettingsResult{} = result) do
    {state, effects} = Commit.daemon_result(state, ref, result)
    {state, more} = refresh_on_unknown(state, result)
    {state, effects ++ more}
  end

  # -- section commands and tasks
  defp handle(state, %{kind: kind} = meta, {:settings_failed, _id, words})
       when kind in [:command, :task] do
    state = restore_command_step(state, Map.get(meta, :opts, %{}))
    state = if kind == :task, do: ask_ended(state, meta), else: state
    {Commit.status(state, Commit.couldnt_save(words), :error), []}
  end

  defp handle(state, %{kind: :command} = meta, %SettingsResult{} = result),
    do: command_result(state, meta, result)

  defp handle(state, %{kind: :task} = meta, %SettingsResult{} = result) do
    case result do
      %{task: %{task_id: task_id} = task} when is_binary(task_id) ->
        {state |> track(task_id, meta, task) |> bind_page(meta, task_id), []}

      %{status: status} when status in [:accepted, :unchanged] ->
        {ask_ended(state, meta), []}

      _ ->
        state = ask_ended(state, meta)

        {Commit.status(state, "Couldn't start that: " <> (result.message || "refused"), :error),
         []}
    end
  end

  defp handle(state, _meta, _body), do: {state, []}

  defp load_failed(%{settings: layer} = state, load, words) when load in [:open] do
    %{state | settings: %{layer | available: false, message: words}}
  end

  defp load_failed(%{settings: layer} = state, {:values, _}, words),
    do: %{state | settings: %{layer | available: false, message: words}}

  # cli74 F21: a load the page on screen no longer needs (the record a
  # delete just removed, answered after the delete took the page back) fails
  # quietly; it said "that provider no longer exists" over "Deleted DeepSeek".
  defp load_failed(%{settings: layer} = state, load, words) do
    state = %{state | settings: Wire.failed(layer, load)}

    if load in Sections.loads(Layer.section(state.settings), Nav.ctx(state)),
      do: Commit.status(state, words, :error),
      else: state
  end

  # What a snapshot's body puts into the layer's data.
  defp put(data, :open, :open, %SettingsOpen{} = open, now) do
    data =
      data
      |> put_values(open.values, Sections.ids())
      |> Map.merge(%{overview: open.overview, facts: open.facts, loaded_at: now})

    case open.projects do
      %SettingsRecordPage{} = page ->
        data = %{data | projects: page_map(page)}
        Data.put_records(data, {"projects", %{}}, page_map(page), now)

      _ ->
        data
    end
  end

  defp put(data, {:values, sections}, :values, %SettingsValues{} = values, _now),
    do: put_values(data, values, sections)

  defp put(data, {:records, kind, options}, :records, %SettingsRecordPage{} = page, now),
    do: Data.put_records(data, {kind, options}, page_map(page), now)

  defp put(
         data,
         {:records_more, kind, options, cursor},
         :records,
         %SettingsRecordPage{} = page,
         _now
       ),
       do: Data.append_records(data, {kind, options}, cursor, page_map(page))

  defp put(data, {:record, kind, id}, :record, %SettingsRecord{} = record, now),
    do: Data.put_record(data, {kind, id}, record.fields, now)

  defp put(data, {:file, ref}, :file, %SettingsFile{} = file, now),
    do: Data.put_file(data, ref, %{fields: file.fields, content: file.content}, now)

  defp put(data, :overview, :overview, overview, _now), do: %{data | overview: overview}
  defp put(data, :facts, :facts, facts, _now), do: %{data | facts: facts}
  defp put(data, :usage, :usage, usage, _now), do: %{data | usage: usage}

  # cli74 F41: the view keeps the task's own summary, as every page reads it
  # (`%{summary, pages}`, Data's moduledoc). It kept a wrapper around it, so
  # against the service Storage said `— on disk`, a fetch `0 → 0 after this
  # fetch`, and the wizard, the imports and the LSP check read nothing (the
  # fake-built contexts held the summary itself; found in the sandbox).
  defp put(data, {:task, task_id}, :task, %SettingsTaskView{} = view, now),
    do: Data.put_task_page(data, task_id, view.summary, nil, view.rows, now)

  defp put(data, _load, _view, _body, _now), do: data

  defp put_values(data, %SettingsValues{} = values, sections) do
    by_key = Map.new(values.values, &{&1.key, Map.from_struct(&1)})

    %{
      data
      | values: Map.merge(data.values, by_key),
        values_loaded: Enum.reduce(sections, data.values_loaded, &MapSet.put(&2, &1)),
        project_id: values.project_id || data.project_id,
        conversation_id: values.conversation_id || data.conversation_id
    }
  end

  defp put_values(data, _values, _sections), do: data

  defp page_map(%SettingsRecordPage{} = page),
    do: %{kind: page.kind, items: page.items, next_cursor: page.next_cursor, total: page.total}

  # ---------------------------------------------------------- commands

  # The page that handed the file out asks (its `confirm_external/3`), else
  # the status line says what the service wants.
  defp needs_confirmation(state, %{confirm_with: {section, spec}}, %SettingsResult{} = result)
       when is_atom(section) do
    items = (result.confirm && Map.get(result.confirm, :items)) || []

    case Sections.confirm_external(section, Nav.ctx(state), spec, items) do
      nil -> needs_confirmation(state, %{}, result)
      ops -> Ops.run(state, List.wrap(ops))
    end
  end

  defp needs_confirmation(state, _opts, result),
    do: {Commit.status(state, result.message || "That needs a confirmation", :warning), []}

  defp command_result(state, meta, %SettingsResult{} = result) do
    opts = Map.get(meta, :opts, %{})

    # A key replacement that did not start its check stops waiting for it.
    state =
      if Map.get(opts, :paste) == :keep and result.status not in [:accepted, :unchanged],
        do: PasteTarget.replacement_failed(state),
        else: state

    case result.status do
      status when status in [:accepted, :unchanged] ->
        state = put_record(state, result.record)

        state =
          if result.task, do: track(state, result.task.task_id, meta, result.task), else: state

        state =
          cond do
            Map.get(opts, :paste) != :keep ->
              state

            status == :unchanged and is_binary(result.message) ->
              state
              |> PasteTarget.replacement_started(result.task && result.task.task_id)
              |> Commit.status(result.message, :text_muted)

            true ->
              PasteTarget.replacement_started(state, result.task && result.task.task_id)
          end

        text = accepted_words(Map.get(opts, :toast), result)

        state =
          if is_binary(text) and status == :accepted, do: toast(state, text, opts), else: state

        state =
          if status == :accepted, do: command_step(state, meta, opts, text, result), else: state

        Ops.run(state, after_ops(Map.get(opts, :after), result))

      :rejected ->
        state = state |> field_errors(opts, result) |> restore_command_step(opts)

        {Commit.status(
           state,
           Commit.couldnt_save(result.message || first_error(result)),
           :error
         ), []}

      :needs_confirmation ->
        needs_confirmation(restore_command_step(state, opts), opts, result)

      :conflict ->
        state = restore_command_step(state, opts)

        case record_conflict(state, meta, opts, result) do
          nil ->
            {state, effects} = reload(state)

            {Commit.status(state, "That changed elsewhere; showing the new version", :warning),
             effects}

          {row_id, conflict} ->
            layer = state.settings
            conflicts = Map.put(layer.conflicts, {:row, row_id}, conflict)
            {state, effects} = reload(%{state | settings: %{layer | conflicts: conflicts}})
            words = "That changed elsewhere · Enter keeps yours · Esc takes theirs"
            {Commit.status(state, words, :warning), effects}
        end

      _other ->
        {state, effects} = state |> restore_command_step(opts) |> refresh_on_unknown(result)

        words =
          if result.corrective_action == :refresh,
            do: @refresh_words,
            else: result.message || "Couldn't save that"

        {Commit.status(state, words, :error), effects}
    end
  end

  # QA #2 P1-3 (§3.7.9): a record field written with `expected.fields` that
  # changed elsewhere keeps *mine* (the command's value) and *theirs* (the
  # result's current) on its row: Enter re-sends mine expecting theirs, Esc
  # takes theirs. It dropped mine and only reloaded.
  defp record_conflict(state, meta, opts, %SettingsResult{results: results}) do
    fields = opts |> Map.get(:expected) |> expected_fields()
    attributes = Map.get(meta, :attributes) || %{}

    moved =
      for row <- results || [],
          Map.get(row, :status) == :conflict,
          target = to_string(Map.get(row, :target)),
          Map.has_key?(fields, target) and Map.has_key?(attributes, target),
          do: {target, Map.get(row, :current)}

    if moved == [] do
      nil
    else
      keys = Enum.map(moved, &elem(&1, 0))

      conflict = %{
        command: {meta.action, meta.target, attributes, Map.drop(opts, [:undo_step])},
        mine: Map.take(attributes, keys),
        theirs: Map.new(moved),
        origin: "elsewhere in this session"
      }

      {conflict_row(state, Map.get(opts, :write_key), keys), conflict}
    end
  end

  defp expected_fields(%{"fields" => fields}) when is_map(fields), do: fields
  defp expected_fields(%{fields: fields}) when is_map(fields), do: fields
  defp expected_fields(_expected), do: %{}

  # The field's row (`fld:<kind>:<id>:<field>`), else the row the cursor is on.
  defp conflict_row(state, {:record, kind, id, field}, _keys) when is_binary(field) do
    row_id = "fld:#{kind}:#{id}:#{field}"

    if Enum.any?(Nav.rows(state), &(&1.id == row_id)),
      do: row_id,
      else: cursor_row(state)
  end

  defp conflict_row(state, _write_key, _keys), do: cursor_row(state)

  defp cursor_row(state) do
    case Nav.current(state) do
      %{id: id} -> id
      _ -> "none"
    end
  end

  @doc "Enter on a row with a record conflict: *mine* again, expecting *theirs* (§3.7.9)."
  @spec keep_mine(map(), String.t()) :: {map(), list()}
  def keep_mine(%{settings: %Layer{} = layer} = state, row_id) do
    case Map.pop(layer.conflicts, {:row, row_id}) do
      {nil, _} ->
        {state, []}

      {%{command: {action, target, attributes, opts}, theirs: theirs}, conflicts} ->
        state = %{state | settings: %{layer | conflicts: conflicts}}
        expected = Map.get(opts, :expected) || %{}
        fields = Map.merge(expected_fields(expected), theirs)
        opts = Map.put(opts, :expected, %{"fields" => fields})
        Ops.run(state, [{:command, action, target, attributes, opts}])
    end
  end

  # QA F-2 (§3.7.10): a section command with an inverse op (a toggle, a move,
  # a price) is one undo step; the redo re-sends the command as it was sent.
  # An undo or redo of a step moves the step and pushes none.
  # What was saved, and why a part of it was not (a profile's model that no
  # provider lists, while its effort applied).
  defp accepted_words(toast, %SettingsResult{message: why, results: results})
       when is_binary(toast) and is_binary(why) do
    if Enum.any?(results || [], &(Map.get(&1, :status) == :rejected)),
      do: toast <> " · " <> why,
      else: toast
  end

  defp accepted_words(toast, result), do: toast || result.message

  defp command_step(state, _meta, %{undo_step: _}, _text, _result), do: state

  defp command_step(
         %{settings_history: history} = state,
         meta,
         %{undo: {:command, _, _, _, _} = inverse} = opts,
         text,
         result
       ) do
    step = %{
      write_key: Map.get(opts, :write_key),
      label: if(is_binary(text), do: text, else: meta.action),
      old: nil,
      new: nil,
      inverse: fill_expected(inverse, result),
      redo:
        {:command, meta.action, meta.target, meta.attributes,
         Map.take(opts, [:expected, :write_key])}
    }

    %{state | settings_history: SwarmCodeCLI.UI.Settings.Undo.push(history, step)}
  end

  defp command_step(state, _meta, _opts, _text, _result), do: state

  # QA #2: an inverse is a CAS write expecting what the step wrote. Where the
  # page cannot know it before the answer (an MCP server's masked env, the
  # saved effort levels, a provider's applied models), the inverse names the
  # record fields to read (`expected_from`) and the answer's record fills
  # them in; an undo without them was refused (expected is missing).
  defp fill_expected(
         {:command, action, target, attributes, %{expected_from: spec} = opts},
         %SettingsResult{record: %SettingsRecord{fields: fields}}
       )
       when is_map(fields) do
    opts = opts |> Map.delete(:expected_from) |> Map.put(:expected, from_record(spec, fields))
    {:command, action, target, attributes, opts}
  end

  defp fill_expected(inverse, _result), do: inverse

  defp from_record({:fields, keys}, fields),
    do: %{"fields" => Map.new(keys, &{&1, IntegrationRows.field(fields, &1)})}

  defp from_record({:path, path, as}, fields),
    do: %{as => Enum.reduce(path, fields, &IntegrationRows.field(&2, &1))}

  # A failed undo or redo of a command puts its step back where it was.
  defp restore_command_step(%{settings_history: history} = state, %{undo_step: {how, step}}),
    do: %{state | settings_history: SwarmCodeCLI.UI.Settings.Undo.restore(history, step, how)}

  defp restore_command_step(state, _opts), do: state

  defp toast(state, text, opts) do
    undo? = Map.get(opts, :undo, true) != false

    history =
      SwarmCodeCLI.UI.Settings.Undo.log(
        state.settings_history,
        state.now,
        text <> if(undo?, do: "", else: " · no undo"),
        undo?: undo?
      )

    Commit.status(%{state | settings_history: history}, text, :success)
  end

  defp put_record(%{settings: layer} = state, %SettingsRecord{kind: kind, id: id, fields: fields})
       when is_binary(id) do
    data = Data.put_record(layer.data, {kind, id}, fields, state.now)
    %{state | settings: %{layer | data: data}}
  end

  defp put_record(state, _record), do: state

  # `after:` of a section command (U2's options), as ops.
  defp after_ops(nil, _result), do: []
  defp after_ops(:back, _result), do: [:back]
  defp after_ops({:discard_draft, kind}, _result), do: [{:draft_discard, kind}]

  defp after_ops({:discard_draft, kind, then: then}, result),
    do: [{:draft_discard, kind} | after_ops(then, result)]

  defp after_ops({:unstage, target, fields}, _result), do: [{:unstage, target, fields}]

  defp after_ops({:task, action, target, attributes}, _result),
    do: [{:task, action, target, attributes}]

  defp after_ops({:open_record, section, kind, then: ops}, result) do
    id = result.record && result.record.id
    page = %Page{section: section, record: {kind, id}}
    ops = Enum.map(List.wrap(ops), &replace_record_id(&1, id))
    if is_binary(id), do: [{:open, page} | ops], else: ops
  end

  # QA F-22: a renamed record's page (a pricing row) replaces the old name's.
  defp after_ops({:open_record, section, kind, id}, _result) when is_binary(id),
    do: [:back, {:open, %Page{section: section, record: {kind, id}}}]

  # A list of ops runs as it is; an `open_record` in it opens the created record.
  defp after_ops(ops, result) when is_list(ops) do
    Enum.flat_map(ops, fn
      {:open_record, _section, _kind, _then} = op -> after_ops(op, result)
      op -> [op]
    end)
  end

  defp after_ops(_other, _result), do: []

  defp replace_record_id(:record_id, id), do: id

  defp replace_record_id(term, id) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.map(&replace_record_id(&1, id)) |> List.to_tuple()

  defp replace_record_id(term, id) when is_list(term),
    do: Enum.map(term, &replace_record_id(&1, id))

  defp replace_record_id(term, id) when is_map(term) and not is_struct(term),
    do: Map.new(term, fn {key, value} -> {key, replace_record_id(value, id)} end)

  defp replace_record_id(term, _id), do: term

  defp field_errors(%{settings: layer} = state, opts, %SettingsResult{
         field_errors: [_ | _] = errors
       }) do
    case Map.get(opts, :errors_to) do
      {:draft, kind} ->
        messages = Map.new(errors, &{Map.get(&1, :target), Map.get(&1, :message)})

        drafts =
          Map.update(layer.drafts, kind, %{errors: messages}, &Map.put(&1, :errors, messages))

        %{state | settings: %{layer | drafts: drafts}}

      _ ->
        state
    end
  end

  defp field_errors(state, _opts, _result), do: state

  defp first_error(%SettingsResult{field_errors: [first | _]}),
    do: Map.get(first, :message) || "is invalid"

  defp first_error(%SettingsResult{results: results}) do
    Enum.find_value(results || [], "is invalid", &Map.get(&1, :message))
  end

  defp refresh_on_unknown(state, %SettingsResult{corrective_action: :refresh}) do
    {state, effects} = reload(state)
    {Commit.status(state, @refresh_words, :warning), effects}
  end

  defp refresh_on_unknown(state, _result), do: {state, []}

  # --------------------------------------------------------------- tasks

  # cli74 F40: a fast task's deltas can arrive before the command's answer (a
  # loopback test ends in milliseconds); what they said is kept, not reset to
  # `running` (the Test connection row said `testing · 46 s` for good, found in
  # the sandbox).
  @delta_fields ~w(state elapsed_ms progress summary message received_at_ms)

  defp track(%{settings: layer} = state, task_id, meta, task) do
    entry = %{
      "task_id" => task_id,
      "action" => Map.get(meta, :action) || Map.get(task, :action),
      "target" => Map.get(meta, :target),
      "attributes" => Map.get(meta, :attributes) || %{},
      "state" => "running",
      "received_at_ms" => state.now,
      "mine" => true
    }

    early = layer.tasks |> Map.get(task_id, %{}) |> Map.take(@delta_fields)
    entry = Map.merge(entry, early)

    %{state | settings: %{layer | tasks: Map.put(layer.tasks, task_id, entry)}}
  end

  # pass 89a (B13): a page whose sub state is `awaiting` this task's
  # `{action, target}` (the import page after a file is typed) takes the task
  # id its answer names, the newest page first, so it reads that task and no
  # other. While another request for the same `{action, target}` is still on
  # its way (the file asked again), the page keeps the id in `answered` and
  # waits for that one. The answered request is already out of
  # `layer.requests`.
  #
  # Round 4: the answers can reach the terminal in any order (each request
  # runs in its own process on the service, `Connection.start_request/3`), so
  # the last one does not name the task started last. What does: the service
  # runs one task per target and a start stops the one running
  # (`Tasks.start/2`, its `cancelled` delta before the new task's `running`),
  # so of the answered tasks one still running is the newest, and one stopped
  # was replaced. The page binds one running, else one not stopped, else the
  # last answer; `follow_newer/2` moves it when it ends while another one of
  # its answers still runs.
  defp bind_page(%{settings: %Layer{stack: stack} = layer} = state, meta, task_id) do
    wanted = {Map.get(meta, :action), Map.get(meta, :target)}
    again? = asked_again?(layer, wanted)

    {stack, _bound?} =
      Enum.map_reduce(stack, false, fn
        %Page{sub: {kind, %{awaiting: ^wanted} = sub}} = page, false ->
          answered = [task_id | Map.get(sub, :answered) || []]

          sub =
            if again?,
              do: Map.put(sub, :answered, answered),
              else:
                Map.merge(sub, %{
                  awaiting: nil,
                  answered: answered,
                  task_id: kept(layer.tasks, answered)
                })

          {%{page | sub: {kind, sub}}, true}

        page, bound? ->
          {page, bound?}
      end)

    %{state | settings: %{layer | stack: stack}}
  end

  # pass 89a (B13 round 5): an ask that started no task (refused: the settings
  # pool or the task set full, a refusal, a ledger outcome or a deadline;
  # failed in the data source; or answered without a task) ends its part of
  # the page's wait as an answer does. When no other ask of that
  # `{action, target}` is on its way, a page that holds answers binds the one
  # `kept/2` picks, as `bind_page/3` does after the last answer; it waited for
  # this ask and kept its own answers apart (the preview of the first ask of
  # the file never showed). A page with no answer stays as it is: its file
  # row, and the status says why. This ask is already out of `layer.requests`.
  defp ask_ended(%{settings: %Layer{stack: stack} = layer} = state, meta) do
    wanted = {Map.get(meta, :action), Map.get(meta, :target)}

    if asked_again?(layer, wanted) do
      state
    else
      stack =
        Enum.map(stack, fn
          %Page{sub: {kind, %{awaiting: ^wanted, answered: [_ | _] = answered} = sub}} = page ->
            sub = Map.merge(sub, %{awaiting: nil, task_id: kept(layer.tasks, answered)})
            %{page | sub: {kind, sub}}

          page ->
            page
        end)

      %{state | settings: %{layer | stack: stack}}
    end
  end

  # `answered` is newest answer first.
  defp kept(tasks, [last | _] = answered) do
    Enum.find(answered, &(task_state(tasks, &1) == "running")) ||
      Enum.find(answered, last, &(task_state(tasks, &1) != "cancelled"))
  end

  # A page's bound task ended while another task of its answers still runs:
  # that one started after it (one task runs per target), so the page follows
  # it. A stop of the only one, or of the newest after the other had ended
  # (the user's own `c`), keeps its line.
  defp follow_newer(%{settings: %Layer{stack: stack, tasks: tasks} = layer} = state, id) do
    stack =
      Enum.map(stack, fn
        %Page{sub: {kind, %{task_id: ^id, answered: [_, _ | _] = answered} = sub}} = page ->
          case Enum.find(answered, &(&1 != id and task_state(tasks, &1) == "running")) do
            nil ->
              page

            newer ->
              %{page | sub: {kind, sub |> Map.put(:task_id, newer) |> Map.replace(:ticks, nil)}}
          end

        page ->
          page
      end)

    %{state | settings: %{layer | stack: stack}}
  end

  defp task_state(tasks, id), do: tasks |> Map.get(id, %{}) |> Map.get("state") |> wire_state()

  defp asked_again?(%Layer{requests: requests}, {action, target}) do
    Enum.any?(requests, fn
      {_ref, %{kind: :task} = other} ->
        Map.get(other, :action) == action and Map.get(other, :target) == target

      _ ->
        false
    end)
  end

  # ---------------------------------------------------------------- deltas

  @doc "A global settings delta on the shell watch."
  @spec delta(map(), term()) :: {map(), list()}
  def delta(%{settings: %Layer{} = layer} = state, %DTO.SettingsUpdate{} = update) do
    if update.revision > layer.data.revision do
      data = layer.data

      data = %{
        data
        | revision: update.revision,
          values_loaded: Enum.reduce(update.sections, data.values_loaded, &MapSet.delete(&2, &1)),
          records: %{},
          record: %{},
          overview: nil
      }

      elsewhere =
        if update.origin == :elsewhere,
          do: Enum.reduce(update.sections, layer.changed_elsewhere, &Map.put(&2, &1, state.now)),
          else: layer.changed_elsewhere

      layer = Wire.forget_failures(layer)
      state = %{state | settings: %{layer | data: data, changed_elsewhere: elsewhere}}
      Wire.sync(state)
    else
      {state, []}
    end
  end

  def delta(%{settings: %Layer{} = layer} = state, %DTO.SettingsTask{task_id: id} = task) do
    current =
      Map.get(layer.tasks, id, %{
        "task_id" => id,
        "action" => task.action,
        "target" => task.target
      })

    entry =
      Map.merge(current, %{
        "state" => wire_state(task.state),
        "elapsed_ms" => task.elapsed_ms,
        "progress" => task.progress,
        "summary" => task.summary,
        "message" => task.message,
        "received_at_ms" => state.now
      })

    state = %{state | settings: %{layer | tasks: Map.put(layer.tasks, id, entry)}}
    ended? = task.state in [:done, :failed, :timeout, :cancelled]

    state =
      if ended?,
        do:
          state
          |> PasteTarget.task_ended(id, task.state, task.summary || task.message)
          |> follow_newer(id),
        else: state

    if ended?,
      do: Wire.load(state, {:task, id}),
      else: {state, []}
  end

  def delta(state, _body), do: {state, []}

  @doc "Any data delivery while the layer is open: its deltas, then a resynced watch."
  @spec data(map(), term()) :: {map(), list()}
  def data(state, %{kind: :delta, body: %{kind: kind, body: body}})
      when kind in [:settings_update, :settings_task] do
    {state, effects} = delta(state, body)
    {state, more} = after_data(state)
    {state, effects ++ more}
  end

  def data(state, _delivery), do: after_data(state)

  @doc """
  After any data delivery: a shell watch that resynced (a reconnect) drops
  the loads in flight and asks again for what the page needs.
  """
  @spec after_data(map()) :: {map(), list()}
  def after_data(%{settings: %Layer{} = layer} = state) do
    case Map.get(state.watches, :shell) do
      %{status: :ready, generation: generation} when generation != layer.watch_generation ->
        requests =
          Map.reject(layer.requests, fn {_ref, meta} ->
            is_map(meta) and Map.get(meta, :kind) == :load
          end)

        state = %{state | settings: %{layer | requests: requests, watch_generation: generation}}
        Wire.sync(state)

      _ ->
        {state, []}
    end
  end

  def after_data(state), do: {state, []}

  # Re-reads the page's data (Ctrl-R, an unknown outcome, a conflict).
  @doc "Drops what the page shows and asks for it again."
  @spec reload(map()) :: {map(), list()}
  def reload(%{settings: %Layer{} = layer} = state) do
    data = %{
      layer.data
      | values_loaded: MapSet.new(),
        records: %{},
        record: %{},
        files: %{},
        overview: nil
    }

    Wire.sync(%{state | settings: %{Wire.forget_failures(layer) | data: data}})
  end

  def reload(state), do: {state, []}

  # ----------------------------------------------------------- settling

  # The cursor stays on a row that exists; a deep link to a record opens it
  # once its list has arrived; a name the search could not place opens the
  # provider or server of exactly that name.
  defp settle(%{settings: %Layer{}} = state) do
    state = state |> deep_record() |> search_again() |> Nav.settle()
    Wire.sync(state)
  end

  defp settle(state), do: {state, []}

  # QA #2 P2-4: records that arrive while a query is typed join its results.
  defp search_again(%{settings: %Layer{search: %{query: query}}} = state) when query != "",
    do: SwarmCodeCLI.UI.Reducer.Settings.Find.refresh(state)

  defp search_again(state), do: state

  defp deep_record(%{settings: %Layer{deep_link: {:record, kind, id}} = layer} = state) do
    if Enum.any?(layer.data.records, fn {{_kind, _}, page} ->
         Enum.any?(page.items, &match?(%{id: ^id}, &1))
       end) or
         Map.has_key?(layer.data.record, {kind, id}) do
      section = DeepLink.record_section(kind) || Layer.section(layer)
      page = %Page{section: section, record: {kind, id}}
      %{state | settings: %{Layer.push(layer, page) | deep_link: nil}}
    else
      state
    end
  end

  defp deep_record(%{settings: %Layer{deep_link: {:name, name}} = layer} = state) do
    found =
      Enum.find_value(layer.data.records, fn {{kind, _}, page} ->
        Enum.find_value(page.items, fn item ->
          fields = Map.get(item, :fields) || %{}
          item_name = Map.get(fields, "name")
          if is_binary(item_name) and String.downcase(item_name) == name, do: {kind, item}
        end)
      end)

    case found do
      {_kind, %{kind: record_kind, id: id}} when is_binary(id) ->
        section = DeepLink.record_section(record_kind) || Layer.section(layer)

        layer = %{
          layer
          | stack: [%Page{section: section, record: {record_kind, id}}, Page.section(section)],
            deep_link: nil,
            mode: :browse,
            search: nil,
            region: :page
        }

        %{state | settings: layer}

      _ ->
        state
    end
  end

  defp deep_record(state), do: state

  # QA #2 P0-2: the model picker's options are read whole, page after page (a
  # provider's 142 models filled the first page of 100, and a provider named
  # after it was never offered), up to @option_pages pages.
  @option_pages 50

  defp more_pages(state, load, %SettingsRecordPage{next_cursor: cursor})
       when is_binary(cursor) do
    case load do
      {:records, "model_options", options} ->
        Wire.load(state, {:records_more, "model_options", options, cursor})

      {:records_more, "model_options", options, _} ->
        if length(page_items(state, options)) < @option_pages * 100,
          do: Wire.load(state, {:records_more, "model_options", options, cursor}),
          else: {state, []}

      _ ->
        {state, []}
    end
  end

  defp more_pages(state, _load, _body), do: {state, []}

  defp page_items(%{settings: %Layer{data: data}}, options) do
    case Map.get(data.records, {"model_options", options}) do
      %{items: items} -> items
      _ -> []
    end
  end

  # D18: the terminal follows the desktop's mode when cli.json names none.
  defp follow_desktop(%{settings: %Layer{data: data}, theme_env: nil} = state) do
    case {Map.get(state.prefs, "theme"), Map.get(data.values, "desktop.mode")} do
      {theme, %{value: mode}} when theme in [nil, "follow"] and mode in ["dark", "light"] ->
        mode = if mode == "light", do: :light, else: :dark

        if mode == state.theme_mode,
          do: {state, []},
          else: {%{state | theme_mode: mode}, [{:terminal_preferences, %{theme: mode}}]}

      _ ->
        {state, []}
    end
  end

  defp follow_desktop(state), do: {state, []}

  # A task entry is wire-shaped like the rest of its fields: the state is the
  # wire's word (`"running"`, `"done"`, …), which the sections compare against.
  defp wire_state(state) when is_atom(state) and not is_nil(state), do: Atom.to_string(state)
  defp wire_state(state), do: state
end
