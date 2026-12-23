defmodule SwarmCode.Protocol.ServiceRequest do
  @moduledoc """
  Closed request bodies for the first live service bridge.

  Operations are compile-time atoms; params retain wire string keys and enum
  values. A valid body does not establish authorization or persisted entity
  membership. The service must resolve those against its admitted context.
  The envelope/frame codecs separately enforce encoded JSON admission limits.
  """

  alias SwarmCode.Protocol.{Error, Scope}
  alias SwarmCode.Settings.WireBounds

  @enforce_keys [:operation, :params, :timeout_ms]
  defstruct @enforce_keys

  @type operation ::
          :query
          | :detail
          | :watch
          | :unwatch
          | :ack
          | :resync
          | :cancel
          | :conversation_open
          | :conversation_list
          | :conversation_new
          | :mark_seen
          | :project_update
          | :dispatch_send
          | :run_control
          | :run_steer
          | :approval_resolve
          | :feature_query
          | :feature_command
          | :question_answer
          | :agent_detail
          | :settings_query
          | :settings_command
          | :queue_resume
          | :queue_edit
          | :run_retry
          | :history_search
          | :rewind_apply
          | :rewind_turns
          | :shell_stop
          | :shell_run
          | :attachment_attach
          | :attachment_slot
          | :home_overview
          | :conversation_search
          # the /sessions page: any session, by id.
          | :conversations_page
          | :conversations_preview
          | :conversations_act
          # pass 89a: `ncode serve`'s lobby.
          | :session_open
          | :profile
          | :run_pending

  @type t :: %__MODULE__{
          operation: operation(),
          params: %{optional(binary()) => term()},
          timeout_ms: 1..600_000
        }

  @max_counter 9_007_199_254_740_991
  # pass70 C1: `approve` once, `approve_run` every call of this tool in this
  # run, `always_prefix` the command family the service computed (never one
  # the client names), `deny`, and `deny_stop` (deny and stop the run).
  @decisions ~w(approve approve_run always_prefix deny deny_stop)
  @features ~w(workflows research schedules settings usage changes checkpoints mcp memory files)
  @request_keys [:__struct__, :operation, :params, :timeout_ms]
  @scope_keys [:__struct__, :kind, :id, :generation]
  @title_characters 120
  @title_bytes 480

  # C-ARCH-9: the capability each operation needs, in one place. The daemon's
  # connection checks it against the grants of the connection; the terminal
  # client checks the same table before it writes a request, so the two sides
  # cannot drift apart. `run_control` depends on its action.
  @capabilities %{
    query: :query,
    feature_query: :query,
    agent_detail: :query,
    detail: :detail,
    feature_command: :feature_command,
    question_answer: :question_answer,
    dispatch_send: :dispatch_send,
    run_steer: :run_steer,
    approval_resolve: :approval_resolve,
    # pass74 S1-5: both settings operations ride the `settings` capability.
    settings_query: :settings,
    settings_command: :settings,
    # cli020 C1: the conversation's queue.
    queue_resume: :queue,
    queue_edit: :queue,
    run_retry: :run_retry,
    history_search: :history,
    # orbit S4: Home's overview and the conversation search.
    home_overview: :home,
    conversation_search: :home,
    # the /sessions page; an older serve does not know them.
    conversations_page: :home,
    conversations_preview: :home,
    conversations_act: :home,
    # pass 89a: `ncode serve`'s lobby (the only capability a lobby has).
    session_open: :session,
    profile: :session,
    run_pending: :session,
    rewind_apply: :rewind,
    rewind_turns: :rewind,
    shell_stop: :shell,
    shell_run: :shell,
    attachment_attach: :attachment,
    attachment_slot: :attachment,
    watch: :watch,
    ack: :watch,
    unwatch: :watch,
    resync: :watch,
    conversation_open: :conversation_open,
    conversation_list: :conversation_list,
    conversation_new: :conversation_new,
    mark_seen: :mark_seen,
    project_update: :project_update
  }
  @run_control_capabilities %{
    "pause" => :run_pause,
    "continue" => :run_continue,
    "stop" => :run_stop
  }

  @doc """
  The capability `operation` needs, given its `params` (`run_control` depends
  on its `"action"`), or nil for an operation that needs none this table knows
  (`cancel`, an unknown action): a connection grants nothing for nil.
  """
  @spec capability(atom(), map()) :: atom() | nil
  def capability(:run_control, params) when is_map(params),
    do: Map.get(@run_control_capabilities, params["action"])

  def capability(operation, _params) when is_atom(operation),
    do: Map.get(@capabilities, operation)

  @doc """
  `capability/2` for a request as it goes on the wire (`"op"` and the params
  beside it).
  """
  @spec capability_for_wire(term()) :: atom() | nil
  def capability_for_wire(%{"op" => op} = wire) when is_binary(op),
    do: op |> decode_operation() |> capability(wire)

  def capability_for_wire(_wire), do: nil

  @doc "Validate a parsed service request body in its typed envelope scope."
  @spec decode(term(), Scope.t() | nil) :: {:ok, t()} | {:error, Error.t()}
  def decode(body, scope) when is_map(body) do
    operation = decode_operation(Map.get(body, "op"))
    keys = param_keys(operation)

    if operation != nil and
         exact_keys?(body, ["op", "timeout_ms" | keys], optional_param_keys(operation)) and
         valid_scope?(scope) and bounded_integer?(body["timeout_ms"], 1, 600_000) do
      params = Map.drop(body, ["op", "timeout_ms"])

      if valid_params?(operation, params, scope) do
        {:ok, %__MODULE__{operation: operation, params: params, timeout_ms: body["timeout_ms"]}}
      else
        invalid()
      end
    else
      invalid()
    end
  end

  def decode(_body, _scope), do: invalid()

  @doc "Encode a typed request, revalidating all fields including forged structs."
  @spec encode(t(), Scope.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def encode(%__MODULE__{} = request, scope) do
    if exact_keys?(request, @request_keys) do
      op = encode_operation(request.operation)

      if op != nil and
           exact_keys?(
             request.params,
             param_keys(request.operation),
             optional_param_keys(request.operation)
           ) do
        body = Map.merge(request.params, %{"op" => op, "timeout_ms" => request.timeout_ms})

        case decode(body, scope) do
          {:ok, _validated} -> {:ok, body}
          {:error, _error} = error -> error
        end
      else
        invalid()
      end
    else
      invalid()
    end
  end

  def encode(_request, _scope), do: invalid()

  defp decode_operation("query"), do: :query
  defp decode_operation("detail"), do: :detail
  defp decode_operation("watch"), do: :watch
  defp decode_operation("unwatch"), do: :unwatch
  defp decode_operation("ack"), do: :ack
  defp decode_operation("resync"), do: :resync
  defp decode_operation("cancel"), do: :cancel
  defp decode_operation("conversation.open"), do: :conversation_open
  defp decode_operation("conversation.list"), do: :conversation_list
  defp decode_operation("conversation.new"), do: :conversation_new
  defp decode_operation("mark_seen"), do: :mark_seen
  defp decode_operation("project.update"), do: :project_update
  defp decode_operation("dispatch"), do: :dispatch_send
  defp decode_operation("run.control"), do: :run_control
  defp decode_operation("run.steer"), do: :run_steer
  defp decode_operation("approval.resolve"), do: :approval_resolve
  defp decode_operation("feature.query"), do: :feature_query
  defp decode_operation("feature.command"), do: :feature_command
  defp decode_operation("question.answer"), do: :question_answer
  defp decode_operation("agent.detail"), do: :agent_detail
  defp decode_operation("settings.query"), do: :settings_query
  defp decode_operation("settings.command"), do: :settings_command
  # cli020 C1: the conversation's queue (resume after a stop, clear, drop one).
  defp decode_operation("queue.resume"), do: :queue_resume
  defp decode_operation("queue.edit"), do: :queue_edit
  # cli020 C6: retry a failed or stopped run (the desktop's ↻ Retry).
  defp decode_operation("run.retry"), do: :run_retry
  # cli020 C14: a clipboard image slot.
  defp decode_operation("attachment.slot"), do: :attachment_slot
  # cli020 C14: stage the image written into a slot.
  defp decode_operation("attachment.attach_slot"), do: :attachment_attach
  # cli020 C15: the ! shell escape.
  defp decode_operation("shell.run"), do: :shell_run
  # cli020 C15: stop the running shell command.
  defp decode_operation("shell.stop"), do: :shell_stop
  # cli020 C16: the turns the conversation can be rewound to.
  defp decode_operation("rewind.turns"), do: :rewind_turns
  # cli020 C16: rewind to before a turn.
  defp decode_operation("rewind.apply"), do: :rewind_apply
  # cli020 C20: the prompt history (Ctrl-R).
  defp decode_operation("history.search"), do: :history_search
  # orbit S1: Home's bounded cross-project overview and the project-filtered
  # conversation search (both reads, capability `home`).
  defp decode_operation("home.overview"), do: :home_overview
  defp decode_operation("conversation.search"), do: :conversation_search
  defp decode_operation("conversations.page"), do: :conversations_page
  defp decode_operation("conversations.preview"), do: :conversations_preview
  defp decode_operation("conversations.act"), do: :conversations_act
  # pass 89a: `ncode serve`'s lobby (capability `session`).
  defp decode_operation("session.open"), do: :session_open
  defp decode_operation("profile.v1"), do: :profile
  defp decode_operation("run.pending"), do: :run_pending
  defp decode_operation(_operation), do: nil

  defp encode_operation(:query), do: "query"
  defp encode_operation(:detail), do: "detail"
  defp encode_operation(:watch), do: "watch"
  defp encode_operation(:unwatch), do: "unwatch"
  defp encode_operation(:ack), do: "ack"
  defp encode_operation(:resync), do: "resync"
  defp encode_operation(:cancel), do: "cancel"
  defp encode_operation(:conversation_open), do: "conversation.open"
  defp encode_operation(:conversation_list), do: "conversation.list"
  defp encode_operation(:conversation_new), do: "conversation.new"
  defp encode_operation(:mark_seen), do: "mark_seen"
  defp encode_operation(:project_update), do: "project.update"
  defp encode_operation(:dispatch_send), do: "dispatch"
  defp encode_operation(:run_control), do: "run.control"
  defp encode_operation(:run_steer), do: "run.steer"
  defp encode_operation(:approval_resolve), do: "approval.resolve"
  defp encode_operation(:feature_query), do: "feature.query"
  defp encode_operation(:feature_command), do: "feature.command"
  defp encode_operation(:question_answer), do: "question.answer"
  defp encode_operation(:agent_detail), do: "agent.detail"
  defp encode_operation(:settings_query), do: "settings.query"
  defp encode_operation(:settings_command), do: "settings.command"
  defp encode_operation(:queue_resume), do: "queue.resume"
  defp encode_operation(:queue_edit), do: "queue.edit"
  defp encode_operation(:run_retry), do: "run.retry"
  defp encode_operation(:attachment_slot), do: "attachment.slot"
  defp encode_operation(:attachment_attach), do: "attachment.attach_slot"
  defp encode_operation(:shell_run), do: "shell.run"
  defp encode_operation(:shell_stop), do: "shell.stop"
  defp encode_operation(:rewind_turns), do: "rewind.turns"
  defp encode_operation(:rewind_apply), do: "rewind.apply"
  defp encode_operation(:history_search), do: "history.search"
  defp encode_operation(:home_overview), do: "home.overview"
  defp encode_operation(:conversation_search), do: "conversation.search"
  defp encode_operation(:conversations_page), do: "conversations.page"
  defp encode_operation(:conversations_preview), do: "conversations.preview"
  defp encode_operation(:conversations_act), do: "conversations.act"
  defp encode_operation(:session_open), do: "session.open"
  defp encode_operation(:profile), do: "profile.v1"
  defp encode_operation(:run_pending), do: "run.pending"
  defp encode_operation(_operation), do: nil

  defp param_keys(:query), do: ~w(slot cursor direction page_size byte_limit)
  defp param_keys(:detail), do: ~w(detail_ref offset bytes)
  defp param_keys(:watch), do: ~w(watch_ref slot page_size byte_limit)
  defp param_keys(:unwatch), do: ~w(watch_ref)
  defp param_keys(:ack), do: ~w(watch_ref sequence)
  defp param_keys(:resync), do: ~w(watch_ref)
  defp param_keys(:cancel), do: ~w(target_request_id)
  defp param_keys(:conversation_open), do: ~w(conversation_id)
  defp param_keys(:conversation_list), do: ~w(cursor page_size byte_limit)
  defp param_keys(:conversation_new), do: []
  defp param_keys(:mark_seen), do: ~w(kind id revision)
  defp param_keys(:project_update), do: ~w(approval_mode trusted)
  defp param_keys(:dispatch_send), do: ~w(action text target attachment_refs)
  defp param_keys(:run_control), do: ~w(run_id action)
  defp param_keys(:run_steer), do: ~w(run_id node_id text attachment_refs)

  defp param_keys(:approval_resolve),
    do: ~w(run_id node_id interaction_id expected_revision decision)

  defp param_keys(:feature_query), do: ~w(feature id cursor page_size byte_limit)
  defp param_keys(:feature_command), do: ~w(feature action id attributes)

  defp param_keys(:question_answer),
    do: ~w(run_id node_id interaction_id expected_revision answers custom_text)

  # pass72 S: one agent's detail for the overlay (a read).
  defp param_keys(:agent_detail), do: ~w(run_id node_id)

  # pass74 S1-5: the settings wire (§3.4.1); the key sets and bounds are
  # `SwarmCode.Settings.WireBounds`, shared with the client.
  defp param_keys(op) when op in [:settings_query, :settings_command],
    do: WireBounds.param_keys(op)

  # cli020 C1: `revision` is the queue's `queue_revision` the client saw.
  defp param_keys(:queue_resume), do: []
  defp param_keys(:queue_edit), do: ~w(revision action position)

  defp param_keys(:run_retry), do: ~w(run_id revision)
  defp param_keys(:attachment_slot), do: []
  defp param_keys(:attachment_attach), do: ~w(token)
  defp param_keys(:shell_run), do: ~w(command)
  defp param_keys(:shell_stop), do: []
  defp param_keys(:rewind_turns), do: []
  defp param_keys(:rewind_apply), do: ~w(message_id scope)
  defp param_keys(:history_search), do: ~w(query)
  defp param_keys(:home_overview), do: ~w(projects per_project byte_limit)
  defp param_keys(:conversation_search), do: ~w(query limit byte_limit)
  defp param_keys(:conversations_page), do: ~w(tab query cursor page_size byte_limit)
  defp param_keys(:conversations_preview), do: ~w(conversation_id byte_limit)
  defp param_keys(:conversations_act), do: ~w(action ids title)

  defp param_keys(:session_open),
    do: ~w(project_root conversation approval_mode extra_read_roots interactive effort)

  defp param_keys(:profile), do: ~w(epoch)
  defp param_keys(:run_pending), do: ~w(run_id)
  defp param_keys(_operation), do: []

  # GB4 (B07): keys a request may leave out (absent = the default).
  defp optional_param_keys(:profile),
    do:
      ~w(id root change revision providers chat worker variables remove secrets resume update installation)

  defp optional_param_keys(:session_open), do: ~w(skip_held profile)
  # pass 89a (E33): `queue` false asks that a send never wait on the
  # conversation's queue (`ncode -p`, which follows only what it starts): one
  # that would is refused instead. Absent, nil or true: the queue may take it.
  defp optional_param_keys(:dispatch_send), do: ~w(queue)
  defp optional_param_keys(_operation), do: []

  defp valid_params?(:query, params, scope) do
    slot_scope?(params["slot"], scope) and
      (params["cursor"] == nil or reference?(params["cursor"])) and
      params["direction"] in ["before", "after"] and page_bounds?(params)
  end

  defp valid_params?(:detail, params, _scope) do
    reference?(params["detail_ref"]) and counter?(params["offset"]) and
      bounded_integer?(params["bytes"], 4, 65_536)
  end

  defp valid_params?(:watch, params, scope) do
    reference?(params["watch_ref"]) and
      params["slot"] in ["shell", "workspace", "activity", "inspector"] and
      slot_scope?(params["slot"], scope) and page_bounds?(params)
  end

  defp valid_params?(operation, params, _scope) when operation in [:unwatch, :resync],
    do: reference?(params["watch_ref"])

  defp valid_params?(:ack, params, _scope),
    do: reference?(params["watch_ref"]) and counter?(params["sequence"])

  defp valid_params?(:cancel, params, _scope), do: uuid?(params["target_request_id"])

  # pass70 C1: a conversation is opened, listed or created from any scope the
  # client holds (its shell is global, its workspace is a conversation); the
  # service resolves the project from its admitted context.
  defp valid_params?(:conversation_open, params, scope) do
    scope.kind in [:global, :project, :conversation] and
      (params["conversation_id"] == nil or uuid?(params["conversation_id"]))
  end

  defp valid_params?(:conversation_list, params, scope) do
    scope.kind in [:global, :project, :conversation] and
      (params["cursor"] == nil or reference?(params["cursor"])) and page_bounds?(params)
  end

  defp valid_params?(:conversation_new, _params, scope),
    do: scope.kind in [:global, :project, :conversation]

  defp valid_params?(:mark_seen, params, scope) do
    scope.kind in [:global, :project, :conversation, :run] and
      params["kind"] in ["conversation", "run", "activity"] and uuid?(params["id"]) and
      counter?(params["revision"])
  end

  defp valid_params?(:project_update, params, scope) do
    scope.kind in [:global, :project, :conversation] and
      params["approval_mode"] in [nil, "read_only", "auto", "full_access"] and
      params["trusted"] in [nil, true] and
      (params["approval_mode"] != nil or params["trusted"] != nil)
  end

  defp valid_params?(:dispatch_send, params, scope) do
    # An explicit queue request that also refuses the queue says nothing.
    scope.kind == :conversation and params["action"] in ["send", "queue"] and
      text?(params["text"], 262_144) and
      dispatch_target?(params["target"], params["action"]) and
      attachment_refs?(params["attachment_refs"]) and
      params["queue"] in [nil, true, false] and
      not (params["action"] == "queue" and params["queue"] == false)
  end

  defp valid_params?(:run_control, params, scope) do
    run_scope?(params["run_id"], scope) and params["action"] in ["pause", "continue", "stop"]
  end

  defp valid_params?(:run_steer, params, scope) do
    run_scope?(params["run_id"], scope) and optional_uuid?(params["node_id"]) and
      text?(params["text"], 65_000) and attachment_refs?(params["attachment_refs"])
  end

  defp valid_params?(:approval_resolve, params, scope) do
    run_scope?(params["run_id"], scope) and optional_uuid?(params["node_id"]) and
      uuid?(params["interaction_id"]) and counter?(params["expected_revision"]) and
      params["decision"] in @decisions
  end

  defp valid_params?(:feature_query, params, scope) do
    params["feature"] in @features and
      optional_reference?(params["id"]) and
      (params["cursor"] == nil or reference?(params["cursor"])) and
      page_bounds?(params) and
      scope.kind in [:global, :project, :conversation]
  end

  defp valid_params?(:feature_command, params, scope) do
    actions = %{
      "workflows" => ~w(start pause resume stop),
      "research" => ~w(start stop retry report pin),
      "schedules" => ~w(save toggle run_now delete),
      "settings" => ~w(update),
      "checkpoints" => ~w(restore),
      "mcp" => ~w(save toggle delete),
      "memory" => ~w(update clear)
    }

    scope.kind in [:global, :project, :conversation] and
      params["action"] in Map.get(actions, params["feature"], []) and
      (reference?(params["id"]) or
         (is_nil(params["id"]) and
            {params["feature"], params["action"]} in [
              {"research", "start"},
              {"schedules", "save"},
              {"settings", "update"},
              {"mcp", "save"}
            ])) and
      is_map(params["attributes"]) and json_attributes?(params["attributes"], 0)
  end

  defp valid_params?(:question_answer, params, scope) do
    run_scope?(params["run_id"], scope) and uuid?(params["node_id"]) and
      uuid?(params["interaction_id"]) and counter?(params["expected_revision"]) and
      is_list(params["answers"]) and length(params["answers"]) <= 64 and
      Enum.all?(params["answers"], &reference?/1) and
      Enum.uniq(params["answers"]) == params["answers"] and
      is_binary(params["custom_text"]) and byte_size(params["custom_text"]) <= 4_000 and
      String.valid?(params["custom_text"]) and
      (params["answers"] != [] or String.trim(params["custom_text"]) != "")
  end

  defp valid_params?(:agent_detail, params, scope),
    do: run_scope?(params["run_id"], scope) and uuid?(params["node_id"])

  # pass74 S1-5: settings requests are global-scope only; every bound is the
  # one `WireBounds.valid?/2` the client checks before sending.
  defp valid_params?(op, params, scope) when op in [:settings_query, :settings_command],
    do: scope.kind == :global and scope.id == nil and WireBounds.valid?(op, params) == :ok

  defp valid_params?(:run_retry, params, scope),
    do: run_scope?(params["run_id"], scope) and counter?(params["revision"])

  defp valid_params?(:attachment_slot, _params, scope), do: scope.kind == :conversation

  defp valid_params?(:attachment_attach, params, scope),
    do:
      scope.kind == :conversation and
        (is_binary(params["token"]) and Regex.match?(~r/\A[0-9a-f]{32}\z/, params["token"]))

  defp valid_params?(:shell_run, params, scope),
    do:
      scope.kind == :conversation and
        (is_binary(params["command"]) and byte_size(params["command"]) in 1..4096 and
           String.valid?(params["command"]) and not String.contains?(params["command"], <<0>>))

  defp valid_params?(:shell_stop, _params, scope), do: scope.kind == :conversation

  defp valid_params?(:rewind_turns, _params, scope), do: scope.kind == :conversation

  defp valid_params?(:rewind_apply, params, scope),
    do:
      scope.kind == :conversation and
        (uuid?(params["message_id"]) and params["scope"] in ["both", "conversation", "files"])

  defp valid_params?(:history_search, params, scope),
    do:
      scope.kind == :conversation and
        (is_binary(params["query"]) and byte_size(params["query"]) <= 200 and
           String.valid?(params["query"]))

  # orbit S1: both are reads in the shell watch's scope (like conversation.list);
  # neither names a project: the service uses its admitted one.
  defp valid_params?(:home_overview, params, scope) do
    scope.kind in [:global, :project, :conversation] and
      bounded_integer?(params["projects"], 1, 8) and
      bounded_integer?(params["per_project"], 1, 24) and
      bounded_integer?(params["byte_limit"], 1, 1_048_576)
  end

  defp valid_params?(:conversation_search, params, scope) do
    scope.kind in [:global, :project, :conversation] and search_query?(params["query"]) and
      bounded_integer?(params["limit"], 1, 50) and
      bounded_integer?(params["byte_limit"], 1, 1_048_576)
  end

  # The /sessions page reads and changes any session, so the target travels in
  # the params: the conversation scope admits only the shown one.
  defp valid_params?(:conversations_page, params, scope) do
    scope.kind in [:global, :project, :conversation] and
      params["tab"] in ["project", "archived", "all"] and
      (params["query"] == nil or search_query?(params["query"])) and
      optional_reference?(params["cursor"]) and page_bounds?(params)
  end

  defp valid_params?(:conversations_preview, params, scope) do
    scope.kind in [:global, :project, :conversation] and uuid?(params["conversation_id"]) and
      bounded_integer?(params["byte_limit"], 1, 1_048_576)
  end

  defp valid_params?(:conversations_act, params, scope) do
    scope.kind in [:global, :project, :conversation] and act_ids?(params["action"], params["ids"]) and
      if(params["action"] == "rename",
        do: session_title?(params["title"]),
        else: params["title"] == nil
      )
  end

  # pass 89a: `session.open` names the project folder (absolute), the
  # conversation (`latest`, `new`, an id, a title or an id prefix; a title is
  # at most 120 graphemes, any number of bytes up to 4 KiB), the approval mode
  # of the runs it starts (nil = the project's), at most 8 read-only folders,
  # whether a person is at a terminal, the client's effort env (nil = none) and
  # an optional `skip_held` (absent = false): with `latest`, open the newest
  # conversation no connected session holds (a new one when every one is
  # held), for the openings that named no conversation (Home, the bare
  # `--resume` picker, `ncode settings`).
  defp valid_params?(:session_open, params, scope) do
    scope.kind == :global and absolute_path?(params["project_root"]) and
      text?(params["conversation"], 4_096) and String.length(params["conversation"]) <= 120 and
      control_free?(params["conversation"]) and
      params["approval_mode"] in [nil, "read_only", "auto", "full_access"] and
      read_roots?(params["extra_read_roots"]) and is_boolean(params["interactive"]) and
      effort_key?(params["effort"]) and params["skip_held"] in [nil, true, false] and
      valid_binding?(params)
  end

  defp valid_params?(:profile, p, scope),
    do:
      scope.kind == :global and uuid?(p["epoch"]) and
        (map_size(p) == 1 or
           (exact_keys?(p, ~w(epoch update installation)) and p["update"] == "if_idle" and
              is_binary(p["installation"]) and byte_size(p["installation"]) == 64 and
              Regex.match?(~r/\A[0-9a-f]{64}\z/, p["installation"])) or
           (exact_keys?(p, ~w(epoch id root)) and uuid?(p["id"]) and absolute_path?(p["root"])) or
           (exact_keys?(p, ~w(epoch id root revision)) and uuid?(p["id"]) and
              absolute_path?(p["root"]) and counter?(p["revision"])) or profile?(p))

  defp valid_params?(:run_pending, params, scope),
    do: scope.kind == :global and uuid?(params["run_id"])

  defp valid_params?(:queue_resume, _params, scope), do: scope.kind == :conversation

  defp valid_params?(:queue_edit, params, scope) do
    scope.kind == :conversation and hex16?(params["revision"]) and
      case params["action"] do
        "clear" -> is_nil(params["position"])
        "drop" -> bounded_integer?(params["position"], 1, 10_000)
        _ -> false
      end
  end

  defp valid_binding?(%{"profile" => ref} = p) do
    exact_keys?(ref, ~w(id epoch revision)) and uuid?(ref["id"]) and uuid?(ref["epoch"]) and
      bounded_integer?(ref["revision"], 1, @max_counter) and p["approval_mode"] == "read_only" and
      p["extra_read_roots"] == [] and p["interactive"] == false and p["effort"] == nil and
      p["skip_held"] != true and (p["conversation"] == "new" or uuid?(p["conversation"]))
  end

  defp valid_binding?(_), do: true

  defp profile?(p) do
    exact_keys?(
      p,
      ~w(epoch id root change revision providers chat worker variables remove secrets),
      ["resume"]
    ) and
      (not Map.has_key?(p, "resume") or (p["revision"] == 0 and uuid?(p["resume"]))) and
      uuid?(p["id"]) and uuid?(p["change"]) and absolute_path?(p["root"]) and
      counter?(p["revision"]) and WireBounds.secrets?(p["secrets"]) and
      is_binary(p["variables"]) and byte_size(p["variables"]) <= 32_768 and
      String.valid?(p["variables"]) and
      is_list(p["remove"]) and length(p["remove"]) <= 64 and
      Enum.all?(p["remove"], &text?(&1, 64)) and
      is_list(p["providers"]) and length(p["providers"]) in 1..2 and
      Enum.all?(p["providers"], fn row ->
        exact_keys?(row, ~w(id source name kind base_url levels)) and uuid?(row["id"]) and
          row["source"] in ["existing", "share", "local"] and
          row["kind"] in ["openai_compatible", "anthropic"] and
          text?(row["name"], 128) and control_free?(row["name"]) and text?(row["base_url"], 2048) and
          is_map(row["levels"]) and map_size(row["levels"]) <= 2 and
          :erlang.external_size(row["levels"]) <= 65_536
      end) and
      Enum.all?([p["chat"], p["worker"]], fn s ->
        exact_keys?(s, ~w(provider model effort)) and uuid?(s["provider"]) and
          text?(s["model"], 512) and
          control_free?(s["model"]) and is_binary(s["effort"]) and effort_key?(s["effort"])
      end)
  end

  @one_act ~w(rename fork)
  @many_acts ~w(pin unpin archive unarchive export delete)

  defp act_ids?(action, ids) when is_list(ids) do
    most = if action in @one_act, do: 1, else: 100

    (action in @one_act or action in @many_acts) and length(ids) in 1..most and
      Enum.all?(ids, &uuid?/1) and Enum.uniq(ids) == ids
  end

  defp act_ids?(_action, _ids), do: false

  @doc """
  A session's title as every side takes it: one line of 1 to 120 characters, the
  database's own limit, and at most 480 bytes.
  """
  @spec session_title?(term()) :: boolean()
  def session_title?(title),
    do:
      text?(title, @title_bytes) and String.length(title) <= @title_characters and
        control_free?(title)

  defp search_query?(query),
    do:
      is_binary(query) and byte_size(query) in 1..200 and String.valid?(query) and
        not String.match?(query, ~r/[\x00-\x1F\x7F]/)

  defp json_attributes?(_, depth) when depth > 6, do: false

  defp json_attributes?(value, _) when is_binary(value),
    do: byte_size(value) <= 32_000 and String.valid?(value)

  defp json_attributes?(value, _) when is_boolean(value) or is_nil(value) or is_number(value),
    do: true

  defp json_attributes?(value, depth) when is_map(value) and map_size(value) <= 64,
    do:
      Enum.all?(value, fn {key, item} ->
        is_binary(key) and byte_size(key) in 1..64 and String.valid?(key) and
          json_attributes?(item, depth + 1)
      end)

  defp json_attributes?(value, depth) when is_list(value),
    do: length(value) <= 64 and Enum.all?(value, &json_attributes?(&1, depth + 1))

  defp json_attributes?(_, _), do: false

  defp valid_scope?(%Scope{} = scope) do
    exact_keys?(scope, @scope_keys) and counter?(scope.generation) and
      case scope.kind do
        :global -> scope.id == nil
        kind when kind in [:project, :conversation, :run] -> uuid?(scope.id)
        _unsupported -> false
      end
  end

  defp valid_scope?(_scope), do: false

  defp slot_scope?(slot, _scope) when slot in ["shell", "activity"], do: true

  defp slot_scope?(slot, %Scope{kind: :conversation})
       when slot in ["workspace", "transcript", "pending"],
       do: true

  defp slot_scope?("inspector", %Scope{kind: :run}), do: true
  defp slot_scope?(_slot, _scope), do: false

  # Whom a message is for: the conversation (its newest live chat turn, else a
  # new one), the assistant alone (never a turn that writes a workflow or works
  # for a goal), or the assistant about one run. The queue keeps only the words.
  defp dispatch_target?(%{"kind" => "main", "id" => nil} = target, _action),
    do: map_size(target) == 2

  defp dispatch_target?(%{"kind" => "assistant", "id" => nil} = target, "send"),
    do: map_size(target) == 2

  defp dispatch_target?(%{"kind" => "reply", "id" => id} = target, "send"),
    do: map_size(target) == 2 and uuid?(id)

  defp dispatch_target?(_target, _action), do: false

  defp run_scope?(run_id, %Scope{kind: :conversation}), do: uuid?(run_id)
  defp run_scope?(run_id, %Scope{kind: :run, id: id}), do: uuid?(run_id) and run_id == id
  defp run_scope?(_run_id, _scope), do: false

  defp page_bounds?(params) do
    bounded_integer?(params["page_size"], 1, 200) and
      bounded_integer?(params["byte_limit"], 1, 1_048_576)
  end

  defp exact_keys?(map, keys) when is_map(map),
    do: map_size(map) == length(keys) and Enum.all?(keys, &Map.has_key?(map, &1))

  defp exact_keys?(_map, _keys), do: false

  # `keys` all present, plus any of `optional`, and nothing else.
  defp exact_keys?(map, keys, []), do: exact_keys?(map, keys)

  defp exact_keys?(map, keys, optional) when is_map(map),
    do: exact_keys?(Map.drop(map, optional), keys)

  defp exact_keys?(_map, _keys, _optional), do: false

  defp bounded_integer?(value, minimum, maximum),
    do: is_integer(value) and value >= minimum and value <= maximum

  defp counter?(value), do: bounded_integer?(value, 0, @max_counter)

  defp uuid?(value) when is_binary(value) and byte_size(value) == 36,
    do: Regex.match?(~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/, value)

  defp uuid?(_value), do: false

  defp hex16?(value) when is_binary(value) and byte_size(value) == 16,
    do: Regex.match?(~r/\A[0-9a-f]{16}\z/, value)

  defp hex16?(_value), do: false

  defp optional_uuid?(nil), do: true
  defp optional_uuid?(value), do: uuid?(value)

  defp optional_reference?(nil), do: true
  defp optional_reference?(value), do: reference?(value)

  defp reference?(value) when is_binary(value) and byte_size(value) in 1..256,
    do: String.valid?(value) and control_free?(value)

  defp reference?(_value), do: false

  defp text?(value, limit) when is_binary(value) and byte_size(value) <= limit,
    do: String.valid?(value) and String.trim(value) != ""

  defp text?(_value, _limit), do: false

  defp attachment_refs?(refs) when is_list(refs) and length(refs) <= 4 do
    Enum.uniq(refs) == refs and Enum.all?(refs, &uuid?/1)
  end

  defp attachment_refs?(_), do: false

  defp control_free?(<<>>), do: true

  defp control_free?(<<point::utf8, _rest::binary>>)
       when point in 0x00..0x1F or point in 0x7F..0x9F,
       do: false

  defp control_free?(<<_point::utf8, rest::binary>>), do: control_free?(rest)

  defp absolute_path?(path),
    do:
      is_binary(path) and byte_size(path) in 1..4_096 and String.valid?(path) and
        String.starts_with?(path, "/") and control_free?(path)

  defp read_roots?(roots) when is_list(roots) and length(roots) <= 8,
    do: Enum.uniq(roots) == roots and Enum.all?(roots, &absolute_path?/1)

  defp read_roots?(_roots), do: false

  # pass 89a: the shape of `SwarmCode.Domain.Efforts.key_format/0` (core cannot
  # call the daemon); nil means the client has no effort env.
  defp effort_key?(nil), do: true

  defp effort_key?(key) when is_binary(key),
    do: Regex.match?(~r/\A[a-z0-9][a-z0-9_-]{0,23}\z/, key)

  defp effort_key?(_key), do: false

  defp invalid, do: {:error, Error.new(:invalid_envelope)}

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%{operation: :profile}, _opts),
      do: "#SwarmCode.Protocol.ServiceRequest<profile.v1 redacted>"

    # pass74 S1-5 (§3.11): a settings command's pasted secrets never reach a
    # crash report or a log line: only their count is shown.
    def inspect(%{params: %{"secrets" => secrets} = params} = request, opts)
        when is_list(secrets) do
      shown = %{request | params: Map.put(params, "secrets", "[#{length(secrets)} redacted]")}
      concat(["#SwarmCode.Protocol.ServiceRequest<", to_doc(Map.from_struct(shown), opts), ">"])
    end

    def inspect(request, opts),
      do:
        concat([
          "#SwarmCode.Protocol.ServiceRequest<",
          to_doc(Map.from_struct(request), opts),
          ">"
        ])
  end
end
