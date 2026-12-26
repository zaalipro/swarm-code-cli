defmodule SwarmCodeCLI.UI.DataSource.Daemon.Codec do
  @moduledoc "Pure translation of typed requests, replies and watch events; owns no transport or credit."
  require Logger
  alias SwarmCode.Protocol.{Frame, Message, ServiceRequest}
  alias SwarmCodeCLI.UI.DataSource.{AdmissionError, Delta, Delivery, DTO, Request, Watch}

  @responses %{
    "outcome" => {:outcome, DTO.Outcome},
    "shell_snapshot" => {:shell_snapshot, DTO.ShellSnapshot},
    "workspace_snapshot" => {:workspace_snapshot, DTO.WorkspaceSnapshot},
    "transcript_window" => {:transcript_window, DTO.TranscriptWindow},
    "activity_snapshot" => {:activity_snapshot, DTO.ActivitySnapshot},
    "run_detail_snapshot" => {:run_detail_snapshot, DTO.RunDetailSnapshot},
    "pending_interactions" => {:pending_interactions, DTO.PendingInteractionWindow},
    "detail_window" => {:detail_window, DTO.DetailWindow},
    "library_snapshot" => {:library_snapshot, DTO.LibrarySnapshot},
    "conversation_list" => {:conversation_list, DTO.ConversationList},
    # orbit §3.1.1: Home's overview.
    "home_overview" => {:home_overview, DTO.HomeOverview},
    # the /sessions page.
    "conversations_page" => {:conversations_page, DTO.ConversationsPage},
    "conversation_preview" => {:conversation_preview, DTO.ConversationPreview},
    "agent_detail" => {:agent_detail, DTO.AgentDetail}
  }

  @watch_bodies %{
    shell: "shell_snapshot",
    workspace: "workspace_snapshot",
    activity: "activity_snapshot",
    inspector: "run_detail_snapshot"
  }

  # Keys a daemon may omit on the v1 wire: fields added after the body was
  # frozen, filled from each DTO's wire defaults. Legacy fixture-only defaults
  # (`allowed_actions`, `created_sequence`, ...) stay mandatory on the wire.
  @optional_wire_keys %{
    # pass73 T3/T8: outcomes the durable ledger saved before these existed.
    DTO.Outcome => [:disposition, :reason, :result],
    DTO.ConversationSummary => [:last_prompt],
    # cli020 C14/C16/C20: a command's answer names only the fields of its
    # `kind` (the DTOs' `wire_defaults`); without these the exact-shape check
    # refused every `rewind.turns`/`history.search`/`attachment.*` answer and
    # closed the connection (finisher, saved-session PTY `/rewind`).
    DTO.CommandResult => [
      :token,
      :path,
      :attachment,
      :text,
      :attachments,
      :restored,
      :skipped,
      :turns,
      :rows,
      :done,
      :refused
    ],
    DTO.HistoryRow => [:detail_ref],
    DTO.StagedAttachment => [:bytes],
    DTO.WorkspaceSnapshot => [
      :mode,
      :chat_model,
      :swarm_model,
      :effort,
      :swarm_effort,
      :changes,
      :verdicts,
      :agents,
      :project,
      :models,
      :approval_mode,
      :trusted,
      :chat_provider,
      :chat_provider_usable,
      :context_used,
      :context_window,
      :cost_usd,
      :title,
      :background,
      :shells,
      :queued,
      :queued_texts,
      :git_branch,
      :git_dirty,
      :effort_levels,
      :swarm_effort_levels,
      :validator_model,
      :desktop_running,
      :queued_count,
      :queue_paused,
      :queue_revision,
      :staged_images,
      :effort_effective,
      :effort_source,
      :effort_not_offered,
      :swarm_effort_effective,
      :swarm_effort_source,
      :swarm_effort_not_offered,
      :scheduled_effort_default,
      :scheduled_effort_levels,
      :local_zone,
      :slash_extras
    ],
    DTO.WorkspaceMetadata => [
      :project,
      :models,
      :approval_mode,
      :trusted,
      :chat_provider,
      :chat_provider_usable,
      :context_used,
      :context_window,
      :cost_usd,
      :title,
      :queued,
      :queued_texts,
      :git_branch,
      :git_dirty,
      :effort_levels,
      :swarm_effort_levels,
      :validator_model,
      :desktop_running,
      :queued_count,
      :queue_paused,
      :queue_revision,
      :staged_images,
      :effort_effective,
      :effort_source,
      :effort_not_offered,
      :swarm_effort_effective,
      :swarm_effort_source,
      :swarm_effort_not_offered,
      :scheduled_effort_default,
      :scheduled_effort_levels,
      :local_zone,
      :slash_extras
    ],
    DTO.ShellSnapshot => [:rate_limits, :vitals, :elsewhere, :researches],
    # cli020 C8/C9/C18: structured command answers.
    DTO.Feedback => [:subject, :rows],
    DTO.Approval => [
      :command,
      :cwd,
      :reason,
      :command_family,
      :classification,
      :agent_id,
      :agent_name,
      :requested_at,
      :allowed_decisions,
      :approval_mode
    ],
    DTO.LibraryItem => [:matches],
    DTO.TranscriptItem => [
      :kind,
      :tool,
      :agent_id,
      :tokens_in,
      :tokens_out,
      :at,
      # Runs in frames: sent only when set.
      :thought
    ],
    DTO.AgentSummary => [
      :name,
      :role,
      :title,
      :step,
      :progress,
      :tokens_in,
      :tokens_out,
      :cost_usd,
      :started_at,
      :finished_at,
      :parent_id,
      :depth,
      :changes_stat,
      :error,
      :model,
      :provider_name,
      :stop_reason,
      :error_kind,
      :stop_label,
      :retry_at,
      # pass72 S: the side panel's agent facts.
      :panel_state,
      :now,
      :lane,
      :lane_at,
      :lane_now,
      :finding,
      :finding_refs,
      :files_changed,
      :elapsed_ms,
      :tokens,
      :turn,
      :max_turns,
      :summary,
      :summary_rev,
      :last_words,
      # Runs in frames: sent only when set.
      :calls,
      :calls_at,
      :said
    ],
    DTO.RunSummary => [
      :tokens_in,
      :tokens_out,
      :cost_usd,
      :model,
      :agents_total,
      :agents_running,
      :needs,
      :changes,
      :started_at,
      :finished_at,
      :consensus,
      :error,
      :stop_reason,
      :error_kind,
      :stop_label,
      :provider_name,
      :retry_at,
      # pass72 S: the side panel's run facts.
      :needs_you,
      :reported,
      :total,
      :phases,
      :phase,
      :goal_iteration,
      :goal_iterations,
      :goal_status,
      :round,
      :rounds,
      :verdict,
      :retry_detail,
      :plan,
      # pass 89a (E36): sent only when set (an automatic compaction a send's
      # turn was chained onto, and that turn).
      :continues_run_id,
      :chained,
      # Runs in frames: sent only when set.
      :calls,
      :calls_at,
      :request,
      :all_failed,
      :pause_kind
    ],
    DTO.ToolCall => [
      :title,
      :detail,
      :status,
      :started_at,
      :finished_at,
      :duration_ms,
      :result_bytes,
      :files,
      :added,
      :removed,
      :diff_ref,
      :exit_code,
      :background,
      :hunk,
      :diff_lines,
      :background_state
    ],
    DTO.Change => [
      :agent_id,
      :restorable,
      :at,
      :op_id,
      :file_state,
      :added,
      :removed,
      :diff_ref
    ],
    DTO.Verdict => [:round, :status, :checks, :summary],
    DTO.VerdictCheck => [:ok, :note],
    # pass72 G19: `tool`, the approval's tool (absent from older bodies).
    DTO.NeedsYou => [
      :agent_id,
      :node_id,
      :agent_name,
      :reason,
      :requested_at,
      :tool,
      :questions,
      :options
    ],
    # pass75 interview: the ask's facts and the option's own description.
    DTO.Question => [:index, :header, :total, :agent_id, :requested_at],
    DTO.QuestionOption => [:description],
    DTO.Phase => [:agent_count, :live, :done]
  }

  def watch_request(watch, wire_id, nonce, timeout_ms) do
    case watch_request_frame(watch, wire_id, nonce, timeout_ms) do
      {:ok, message, _frame} -> {:ok, message}
      error -> error
    end
  end

  @doc "Validate and encode a watch request once, returning `{:ok, message, frame_iodata}`."
  def watch_request_frame(watch, wire_id, nonce, timeout_ms) do
    with {:ok, watch} <- Watch.validate(watch),
         body = watch_body(watch, timeout_ms),
         {:ok, _} <- ServiceRequest.decode(body, watch.scope),
         message = %Message{
           version: 1,
           type: :request,
           request_id: wire_id,
           nonce: nonce,
           scope: watch.scope,
           sequence: nil,
           occurred_at: nil,
           body: body
         },
         {:ok, frame} <- Frame.encode(message) do
      {:ok, message, frame}
    else
      _ -> invalid()
    end
  end

  @doc "Validate event correlation and content. The adapter owns sequence/epoch transitions and ACKs."
  def event(message, watch, nonce), do: validate_event(message, watch, nonce, true)

  @doc "Validate an event already decoded from the wire without re-encoding its envelope."
  def event_decoded(message, watch, nonce), do: validate_event(message, watch, nonce, false)

  defp validate_event(message, watch, nonce, check_frame?) do
    with {:watch, {:ok, watch}} <- {:watch, Watch.validate(watch)},
         {:watch_body, {:ok, _}} <-
           {:watch_body, ServiceRequest.decode(watch_body(watch, 1), watch.scope)},
         {:frame, {:ok, _}} <-
           {:frame, if(check_frame?, do: Frame.encode(message), else: {:ok, :decoded})},
         {:envelope, true} <-
           {:envelope,
            message.request_id == nil and message.nonce == nonce and
              message.scope == watch.scope},
         {:sequence, true} <- {:sequence, is_integer(message.sequence)},
         {:watch_ref, true} <- {:watch_ref, message.body["watch_ref"] == watch.watch_ref} do
      event_body(message, watch)
    else
      # pass72 F: which envelope check failed, never the payload.
      {step, _} ->
        Logger.warning("SwarmCode: event rejected: #{step}")
        invalid()
    end
  end

  defp wire_slot(%{slot: :workspace, scope: %{kind: :run}}), do: :inspector
  defp wire_slot(%{slot: slot}), do: slot

  defp watch_body(watch, timeout_ms),
    do: %{
      "op" => "watch",
      "watch_ref" => watch.watch_ref,
      "slot" => Atom.to_string(wire_slot(watch)),
      "page_size" => watch.page_size,
      "byte_limit" => watch.byte_limit,
      "timeout_ms" => timeout_ms
    }

  defp event_body(
         %Message{
           type: :event,
           body:
             %{
               "op" => "watch_ready",
               "revision" => revision,
               "body_kind" => kind,
               "value" => value
             } = body
         } = message,
         watch
       )
       when map_size(body) == 5 do
    with true <- @watch_bodies[wire_slot(watch)] == kind,
         {_expected, module} <- @responses[kind],
         {:ok, dto} <- module.decode(value),
         true <- exact_wire_shape?(dto, value),
         {:ok, ^dto} <- restore_identities(dto, nil, nil),
         true <- scoped_body?(watch.scope, dto),
         true <- watermark_matches?(dto, message.sequence),
         true <- body_revision?(dto, revision),
         {:ok, bytes} <- Jason.encode(value),
         true <- byte_size(bytes) <= watch.byte_limit,
         true <- page_sizes?(dto, watch.page_size) do
      watch_delivery(watch, :watch_ready, dto, revision, nil)
    else
      _ ->
        # pass72 F: a rejected snapshot closes the session; the log names the
        # check it failed (never the payload), so the close can be fixed.
        Logger.warning(
          "SwarmCode: watch_ready rejected: " <>
            rejected_step(message, watch, kind, value, revision)
        )

        invalid()
    end
  end

  defp event_body(
         %Message{type: :event, body: %{"op" => "delta", "value" => value} = body} = message,
         watch
       )
       when map_size(body) == 3 do
    with {:ok, delta} <- Delta.decode(value),
         true <- exact_wire_shape?(delta, value),
         true <- delta.sequence == message.sequence,
         true <- body_revision?(delta.body, delta.revision),
         true <- scoped_delta?(watch.scope, delta),
         true <- delta.kind != :snapshot_required do
      watch_delivery(watch, :delta, delta, delta.revision, delta.sequence)
    else
      _ -> invalid()
    end
  end

  defp event_body(
         %Message{
           type: :snapshot_required,
           body: %{"op" => "snapshot_required", "reason" => reason} = body
         },
         watch
       )
       when map_size(body) == 3 and reason in ["overflow", "gap", "epoch_changed"],
       do: watch_delivery(watch, :resyncing, nil, nil, nil)

  defp event_body(_, _), do: invalid()

  defp watch_delivery(watch, kind, body, revision, sequence) do
    case Delivery.validate(%Delivery{
           kind: kind,
           watch_ref: watch.watch_ref,
           request_id: nil,
           scope: watch.scope,
           generation: watch.generation,
           revision: revision,
           sequence: sequence,
           body: body
         }) do
      {:ok, delivery} -> {:ok, delivery}
      _ -> invalid()
    end
  end

  # pass74 §3.4.4: a settings update carries the settings revision, not the watch's.
  defp body_revision?(%DTO.SettingsUpdate{}, _expected), do: true

  # orbit §3.2: a `home_stale` body names the backend's home revision, which is
  # not the delta's own watch revision (the body is an invalidation, not a fact
  # of the watch's sequence), so the two need not agree.
  defp body_revision?(%DTO.HomeStale{}, _expected), do: true
  defp body_revision?(%{revision: revision}, expected), do: revision == expected
  defp body_revision?(_, _), do: true

  defp watermark_matches?(%{__struct__: _} = dto, sequence) do
    Map.get(dto, :through_sequence, sequence) == sequence and
      Enum.all?(Map.from_struct(dto), fn {_, value} -> watermark_matches?(value, sequence) end)
  end

  defp watermark_matches?(values, sequence) when is_list(values),
    do: Enum.all?(values, &watermark_matches?(&1, sequence))

  defp watermark_matches?(_, _), do: true

  defp page_sizes?(%{__struct__: _} = dto, limit) do
    Enum.all?(Map.from_struct(dto), fn {key, value} ->
      (key not in [:runs, :items, :agents, :interactions] or length(value) <= limit) and
        page_sizes?(value, limit)
    end)
  end

  defp page_sizes?(values, limit) when is_list(values),
    do: Enum.all?(values, &page_sizes?(&1, limit))

  defp page_sizes?(_, _), do: true

  defp scoped_delta?(_, %Delta{kind: kind})
       when kind in [
              :counts_update,
              :connection,
              :toast,
              :rate_limit,
              :settings_update,
              :settings_task,
              :desktop_running,
              :vitals,
              :elsewhere,
              :researches,
              :home_stale
            ],
       do: true

  defp scoped_delta?(%{kind: :global}, %Delta{kind: :workspace_metadata}), do: false
  defp scoped_delta?(%{kind: :project}, %Delta{kind: :workspace_metadata}), do: false
  defp scoped_delta?(%{kind: kind}, _) when kind in [:global, :project], do: true
  defp scoped_delta?(%{kind: :conversation, id: id}, delta), do: delta.conversation_id == id
  defp scoped_delta?(%{kind: :run, id: id}, delta), do: delta.run_id == id

  # pass 89a (E33): `dispatch_queue: false` (a source opened for `ncode -p`)
  # marks every send it encodes `"queue" => false`: the service refuses one
  # that would wait on the conversation's queue instead of queueing it.
  def request(request, wire_id, nonce, now, opts \\ []) do
    case request_frame(request, wire_id, nonce, now, opts) do
      {:ok, message, _frame} -> {:ok, message}
      error -> error
    end
  end

  @doc "Validate and encode a request once, returning `{:ok, message, frame_iodata}`."
  def request_frame(request, wire_id, nonce, now, opts \\ []) do
    with {:ok, request} <- Request.validate(request),
         true <- is_integer(now),
         :ok <- not_expired(request.deadline, now),
         {:ok, body} <- request_body(request.kind),
         body =
           body
           |> wire_request_slot(request.scope)
           |> no_queue(Keyword.get(opts, :dispatch_queue, true))
           |> Map.put("timeout_ms", min(request.deadline - now, 600_000)),
         {:ok, _} <- ServiceRequest.decode(body, request.scope),
         message = %Message{
           version: 1,
           type: :request,
           request_id: wire_id,
           nonce: nonce,
           scope: request.scope,
           sequence: nil,
           occurred_at: nil,
           body: body
         },
         {:ok, frame} <- Frame.encode(message) do
      {:ok, message, frame}
    else
      {:error, %AdmissionError{}} = error -> error
      _ -> invalid()
    end
  end

  def response(message, request, wire_id, nonce),
    do: validate_response(message, request, wire_id, nonce, true)

  @doc "Validate a response already decoded from the wire without re-encoding its envelope."
  def response_decoded(message, request, wire_id, nonce),
    do: validate_response(message, request, wire_id, nonce, false)

  defp validate_response(message, request, wire_id, nonce, check_frame?) do
    with {:ok, request} <- Request.validate(request),
         {:ok, _} <- if(check_frame?, do: Frame.encode(message), else: {:ok, :decoded}),
         true <- message.request_id == wire_id and message.nonce == nonce,
         true <- message.scope == request.scope do
      response_body(message, request)
    else
      _ -> invalid()
    end
  end

  # Run destinations occupy the UI workspace, but the service exposes their
  # snapshots and transcript pages through the inspector slot.
  defp wire_request_slot(%{"op" => "query", "slot" => slot} = body, %{kind: :run})
       when slot in ["workspace", "transcript"],
       do: Map.put(body, "slot", "inspector")

  defp wire_request_slot(body, _), do: body

  defp no_queue(%{"op" => "dispatch", "action" => "send"} = body, false),
    do: Map.put(body, "queue", false)

  defp no_queue(body, _dispatch_queue), do: body

  defp request_body({:query, slot, cursor, direction, size, bytes}) do
    {:ok,
     %{
       "op" => "query",
       "slot" => Atom.to_string(slot),
       "cursor" => cursor,
       "direction" => Atom.to_string(direction),
       "page_size" => size,
       "byte_limit" => bytes
     }}
  end

  defp request_body({:query_detail, ref, offset, bytes}),
    do: {:ok, %{"op" => "detail", "detail_ref" => ref, "offset" => offset, "bytes" => bytes}}

  defp request_body({:feature_query, feature, id, cursor, size, bytes}),
    do:
      {:ok,
       %{
         "op" => "feature.query",
         "feature" => Atom.to_string(feature),
         "id" => id,
         "cursor" => cursor,
         "page_size" => size,
         "byte_limit" => bytes
       }}

  defp request_body({:resync_watch, ref}), do: {:ok, %{"op" => "resync", "watch_ref" => ref}}

  # pass74 §3.4.1: the exact parameter sets (`Request.validate/1` checked them).
  defp request_body({:settings_query, params}),
    do: {:ok, Map.put(params, "op", "settings.query")}

  defp request_body({:settings_command, params}),
    do: {:ok, Map.put(params, "op", "settings.command")}

  defp request_body({:agent_detail, run_id, node_id}),
    do: {:ok, %{"op" => "agent.detail", "run_id" => run_id, "node_id" => node_id}}

  defp request_body({:conversation_list, cursor, size, bytes}),
    do:
      {:ok,
       %{
         "op" => "conversation.list",
         "cursor" => cursor,
         "page_size" => size,
         "byte_limit" => bytes
       }}

  # orbit §3.1.1: Home's overview; the daemon takes the project from its own context.
  defp request_body({:home_overview, projects, per_project, bytes}),
    do:
      {:ok,
       %{
         "op" => "home.overview",
         "projects" => projects,
         "per_project" => per_project,
         "byte_limit" => bytes
       }}

  # orbit §3.1.2: the project's conversations whose title or prompts hold the query.
  defp request_body({:conversation_search, query, limit, bytes}),
    do:
      {:ok,
       %{
         "op" => "conversation.search",
         "query" => query,
         "limit" => limit,
         "byte_limit" => bytes
       }}

  # The /sessions page: a session is named by id, whatever the one shown.
  defp request_body({:conversations_page, tab, query, cursor, size, bytes}),
    do:
      {:ok,
       %{
         "op" => "conversations.page",
         "tab" => Atom.to_string(tab),
         "query" => query,
         "cursor" => cursor,
         "page_size" => size,
         "byte_limit" => bytes
       }}

  defp request_body({:conversations_preview, id, bytes}),
    do: {:ok, %{"op" => "conversations.preview", "conversation_id" => id, "byte_limit" => bytes}}

  defp request_body({:conversations_act, action, ids, title}),
    do:
      {:ok,
       %{
         "op" => "conversations.act",
         "action" => Atom.to_string(action),
         "ids" => ids,
         "title" => title
       }}

  defp request_body({:conversation_new}), do: {:ok, %{"op" => "conversation.new"}}

  defp request_body({:conversation_open, id}),
    do: {:ok, %{"op" => "conversation.open", "conversation_id" => id}}

  defp request_body({:project_update, mode, trusted}),
    do:
      {:ok,
       %{
         "op" => "project.update",
         "approval_mode" => if(mode, do: Atom.to_string(mode)),
         "trusted" => trusted
       }}

  defp request_body({:mark_seen, kind, id, revision}),
    do:
      {:ok,
       %{
         "op" => "mark_seen",
         "kind" => Atom.to_string(kind),
         "id" => id,
         "revision" => revision
       }}

  defp request_body({:feature_command, feature, action, id, attrs}),
    do:
      {:ok,
       %{
         "op" => "feature.command",
         "feature" => Atom.to_string(feature),
         "action" => Atom.to_string(action),
         "id" => id,
         "attributes" => attrs
       }}

  defp request_body({:answer_question, run, node, interaction, revision, answers})
       when is_list(answers),
       do:
         request_body(
           {:answer_question, run, node, interaction, revision,
            %{option_ids: answers, custom_text: ""}}
         )

  defp request_body(
         {:answer_question, run, node, interaction, revision,
          %{option_ids: answers, custom_text: custom}}
       ),
       do:
         {:ok,
          %{
            "op" => "question.answer",
            "run_id" => run,
            "node_id" => node,
            "interaction_id" => interaction,
            "expected_revision" => revision,
            "answers" => answers,
            "custom_text" => custom
          }}

  defp request_body({:dispatch, action, text, target, attachments})
       when action in [:send, :queue] and is_list(attachments) do
    with {:ok, target} <- dispatch_target(target) do
      {:ok,
       %{
         "op" => "dispatch",
         "action" => Atom.to_string(action),
         "text" => text,
         "target" => target,
         "attachment_refs" => attachments
       }}
    end
  end

  defp request_body({:run_control, action, run}) when action in [:pause, :continue, :stop],
    do: {:ok, %{"op" => "run.control", "action" => Atom.to_string(action), "run_id" => run}}

  defp request_body({:steer, run, node, text, attachments}) when is_list(attachments),
    do:
      {:ok,
       %{
         "op" => "run.steer",
         "run_id" => run,
         "node_id" => node,
         "text" => text,
         "attachment_refs" => attachments
       }}

  # `:always_allow` is the legacy name of `:approve_run` (this tool, this run).
  defp request_body({:resolve_approval, run, node, interaction, revision, :always_allow}),
    do: request_body({:resolve_approval, run, node, interaction, revision, :approve_run})

  defp request_body({:resolve_approval, run, node, interaction, revision, decision})
       when decision in [:approve, :approve_run, :always_prefix, :deny, :deny_stop],
       do:
         {:ok,
          %{
            "op" => "approval.resolve",
            "run_id" => run,
            "node_id" => node,
            "interaction_id" => interaction,
            "expected_revision" => revision,
            "decision" => Atom.to_string(decision)
          }}

  # cli020 C6: the desktop's ↻ Retry; the service re-sends the run's message.
  defp request_body({:retry_run, run, revision}),
    do: {:ok, %{"op" => "run.retry", "run_id" => run, "revision" => revision}}

  # cli020 C14: a clipboard image slot.
  defp request_body({:attachment_slot, _conversation}),
    do: {:ok, %{"op" => "attachment.slot"}}

  # cli020 C14: stage the image written into a slot.
  defp request_body({:attach_slot, _conversation, token}),
    do: {:ok, %{"op" => "attachment.attach_slot", "token" => token}}

  # cli020 C15: the ! shell escape.
  defp request_body({:shell_run, _conversation, text}),
    do: {:ok, %{"op" => "shell.run", "command" => text}}

  # cli020 C15: stop the running shell command.
  defp request_body({:shell_stop, _conversation}),
    do: {:ok, %{"op" => "shell.stop"}}

  # cli020 C16: the turns the conversation can be rewound to.
  defp request_body({:rewind_turns, _conversation}),
    do: {:ok, %{"op" => "rewind.turns"}}

  # cli020 C16: rewind to before a turn.
  defp request_body({:rewind_apply, _conversation, message, scope}),
    do:
      {:ok, %{"op" => "rewind.apply", "message_id" => message, "scope" => Atom.to_string(scope)}}

  # cli020 C20: the prompt history (Ctrl-R).
  defp request_body({:history_search, _conversation, query}),
    do: {:ok, %{"op" => "history.search", "query" => query}}

  # cli020 C1: the queue (the conversation is the request's scope).
  defp request_body({:queue_resume, _conversation}), do: {:ok, %{"op" => "queue.resume"}}

  defp request_body({:queue_edit, _conversation, revision, edit}),
    do:
      {:ok,
       %{
         "op" => "queue.edit",
         "revision" => revision,
         "action" => if(edit == :clear, do: "clear", else: "drop"),
         "position" => with({:drop, n} <- edit, do: n, else: (_ -> nil))
       }}

  defp request_body(_), do: {:error, AdmissionError.new(:not_allowed)}

  defp dispatch_target(target) when target in [:main, :assistant],
    do: {:ok, %{"kind" => Atom.to_string(target), "id" => nil}}

  defp dispatch_target({:reply, run_id}), do: {:ok, %{"kind" => "reply", "id" => run_id}}
  defp dispatch_target(_target), do: {:error, AdmissionError.new(:not_allowed)}

  defp response_body(%Message{type: :error, body: %{"op" => "error"} = body}, _request)
       when map_size(body) == 3 do
    case AdmissionError.decode(Map.delete(body, "op")) do
      {:ok, error} -> {:error, error}
      _ -> invalid()
    end
  end

  # pass74 §3.4.2 (B3b): a settings answer never closes the connection for its
  # content. A snapshot or result the §3.4.6 rules refuse becomes
  # `{:settings_failed, request_id, words}`; an `outcome` reply to a command is a
  # `SettingsResult` whose outcome is unknown. Only a reply of another kind (a
  # daemon bug) closes it, as for every request.
  defp response_body(
         %Message{
           type: :response,
           body: %{"op" => "result", "response_kind" => kind, "value" => value} = body
         } = message,
         %Request{expected_response: expected} = request
       )
       when map_size(body) == 3 and expected in [:settings_snapshot, :settings_result] do
    case settings_body(kind, expected, value, message.request_id, request.request_id) do
      {:ok, dto} ->
        settings_delivery(request, dto)

      {:error, :kind} ->
        invalid()

      {:error, reason} ->
        Logger.warning("a settings answer was refused: #{refusal(reason)}")
        settings_delivery(request, settings_failed(request))
    end
  end

  defp response_body(
         %Message{
           type: :response,
           body: %{"op" => "result", "response_kind" => kind, "value" => value} = body
         } = message,
         request
       )
       when map_size(body) == 3 do
    with {expected, module} <- Map.get(@responses, kind),
         true <- response_kind_matches?(expected, request),
         {:ok, dto} <- module.decode(value),
         true <- exact_wire_shape?(dto, value),
         :ok <- body_identity(dto, message.request_id),
         true <- scoped_body?(request.scope, dto),
         true <- response_matches?(request, dto),
         {:ok, dto} <- restore_identities(dto, message.request_id, request.request_id),
         dto = ui_response(dto, request),
         delivery = %Delivery{
           kind: :response,
           request_id: request.request_id,
           watch_ref: nil,
           scope: request.scope,
           generation: request.generation,
           revision: nil,
           sequence: nil,
           body: dto
         },
         {:ok, delivery} <- Delivery.validate(delivery) do
      {:ok, delivery}
    else
      _ -> invalid()
    end
  end

  defp response_body(_, _), do: invalid()

  defp settings_body("settings_snapshot", :settings_snapshot, value, wire_id, local_id),
    do: settings_identity(DTO.SettingsSnapshot.decode(value), wire_id, local_id)

  defp settings_body("settings_result", :settings_result, value, wire_id, local_id),
    do: settings_identity(DTO.SettingsResult.decode(value), wire_id, local_id)

  defp settings_body("outcome", :settings_result, value, _wire_id, local_id),
    do: {:ok, DTO.SettingsResult.from_outcome(value, local_id)}

  defp settings_body(_kind, _expected, _value, _wire_id, _local_id), do: {:error, :kind}

  defp settings_identity({:ok, %{request_id: id} = dto}, wire_id, local_id)
       when id in [nil, wire_id],
       do: {:ok, %{dto | request_id: local_id}}

  defp settings_identity({:ok, _dto}, _wire_id, _local_id), do: {:error, :request_id}
  defp settings_identity({:error, reason}, _wire_id, _local_id), do: {:error, reason}

  @doc """
  pass74 §3.4.6 rule 5: the typed body of a settings request the client refused
  or could not complete: `{:settings_failed, request_id, words}`.
  """
  def settings_failed(%Request{request_id: id}, words \\ "Couldn't read settings right now."),
    do: {:settings_failed, id, words}

  defp settings_delivery(request, body) do
    case Delivery.validate(%Delivery{
           kind: :response,
           request_id: request.request_id,
           watch_ref: nil,
           scope: request.scope,
           generation: request.generation,
           revision: nil,
           sequence: nil,
           body: body
         }) do
      {:ok, delivery} -> {:ok, delivery}
      _ -> invalid()
    end
  end

  defp body_identity(%{request_id: id}, id), do: :ok
  defp body_identity(%{request_id: _}, _), do: :error
  defp body_identity(_, _), do: :ok
  # Durable ledger outcomes written before command feedback remain readable.
  # No other omitted fields, including nested nullable fields, are accepted.
  defp exact_wire_shape?(%DTO.Outcome{feedback: nil} = dto, wire)
       when is_map(wire) and not is_map_key(wire, "feedback"),
       do: exact_wire_shape?(dto, Map.put(wire, "feedback", nil))

  defp exact_wire_shape?(%DTO.LibraryItem{form: nil} = dto, wire)
       when is_map(wire) and not is_map_key(wire, "form"),
       do: exact_wire_shape?(dto, Map.put(wire, "form", nil))

  # pass74 §3.4.6: the settings DTOs check their own shape while decoding (they
  # drop what this client does not know); here only their key sets must match.
  defp exact_wire_shape?(%module{} = dto, wire)
       when module in [DTO.SettingsUpdate, DTO.SettingsTask] and is_map(wire),
       do:
         Enum.sort(Map.keys(wire)) ==
           dto |> Map.from_struct() |> Map.keys() |> Enum.map(&Atom.to_string/1) |> Enum.sort()

  defp exact_wire_shape?(%{__struct__: module} = dto, wire) when is_map(wire) do
    fields = Map.from_struct(dto)
    wire = with_optional_wire_keys(module, wire)

    map_size(fields) == map_size(wire) and
      Enum.all?(fields, fn {key, value} ->
        case Map.fetch(wire, Atom.to_string(key)) do
          {:ok, raw} -> exact_wire_shape?(value, raw)
          :error -> false
        end
      end)
  end

  defp exact_wire_shape?(values, wires) when is_list(values) and is_list(wires),
    do:
      length(values) == length(wires) and
        Enum.all?(Enum.zip(values, wires), fn {a, b} -> exact_wire_shape?(a, b) end)

  defp exact_wire_shape?(_, _), do: true

  defp with_optional_wire_keys(module, wire) do
    case Map.get(@optional_wire_keys, module) do
      nil ->
        wire

      keys ->
        defaults = module.__wire_defaults__()

        Enum.reduce(keys, wire, fn key, acc ->
          Map.put_new(acc, Atom.to_string(key), Keyword.fetch!(defaults, key))
        end)
    end
  end

  defp restore_identities(%{__struct__: _} = dto, wire, local) do
    Enum.reduce_while(Map.from_struct(dto), {:ok, dto}, fn {key, value}, {:ok, acc} ->
      result =
        if key == :request_id do
          cond do
            value == nil -> {:ok, nil}
            value == wire -> {:ok, local}
            true -> :error
          end
        else
          restore_identities(value, wire, local)
        end

      case result do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
        _ -> {:halt, :error}
      end
    end)
  end

  defp restore_identities(values, wire, local) when is_list(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case restore_identities(value, wire, local) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      _ -> :error
    end
  end

  defp restore_identities(value, _, _), do: {:ok, value}

  defp scoped_body?(scope, %DTO.WorkspaceSnapshot{} = page) do
    page.conversation_id == if(scope.kind == :conversation, do: scope.id, else: nil) and
      Enum.all?(page.runs ++ page.interactions ++ page.transcript.items, &scoped_item?(scope, &1))
  end

  defp scoped_body?(%{kind: :conversation, id: id}, %DTO.Outcome{feedback: feedback}),
    do: is_nil(feedback) or feedback.conversation_id in [nil, id]

  defp scoped_body?(_, %DTO.Outcome{}), do: true

  defp scoped_body?(scope, %DTO.ShellSnapshot{} = page),
    do: Enum.all?(page.runs, &scoped_item?(scope, &1))

  defp scoped_body?(scope, %DTO.RunDetailSnapshot{} = page),
    do:
      (is_nil(page.run) or scoped_item?(scope, page.run)) and
        Enum.all?(page.agents ++ page.transcript.items, &scoped_item?(scope, &1))

  defp scoped_body?(%{kind: :run, id: id}, %DTO.AgentDetail{run_id: run_id}), do: run_id == id
  defp scoped_body?(_scope, %DTO.AgentDetail{}), do: true
  defp scoped_body?(_scope, %DTO.LibrarySnapshot{}), do: true
  # The project's conversations: membership is the service's to resolve.
  defp scoped_body?(_scope, %DTO.ConversationList{}), do: true
  defp scoped_body?(_scope, %DTO.ConversationsPage{}), do: true
  defp scoped_body?(_scope, %DTO.ConversationPreview{}), do: true
  defp scoped_body?(scope, %{items: items}), do: Enum.all?(items, &scoped_item?(scope, &1))
  defp scoped_body?(_, _), do: true
  defp scoped_item?(%{kind: :global}, _), do: true

  # These DTOs contain run/conversation identities, not project membership.
  # The daemon resolves membership; this codec verifies the exact outer scope.
  defp scoped_item?(%{kind: :project}, _), do: true

  defp scoped_item?(%{kind: :conversation, id: id}, item),
    do: Map.get(item, :conversation_id) == id

  defp scoped_item?(%{kind: :run, id: id}, item), do: Map.get(item, :run_id, item.id) == id
  defp scoped_item?(_, _), do: false

  defp ui_response(%DTO.RunDetailSnapshot{transcript: transcript}, %Request{
         kind: {:query, :transcript, _, _, _, _},
         scope: %{kind: :run}
       }),
       do: transcript

  defp ui_response(dto, _), do: dto

  defp response_kind_matches?(:run_detail_snapshot, %Request{
         scope: %{kind: :run},
         expected_response: expected
       })
       when expected in [:workspace_snapshot, :transcript_window],
       do: true

  defp response_kind_matches?(expected, %Request{expected_response: expected}), do: true
  defp response_kind_matches?(_, _), do: false

  defp response_matches?(%Request{kind: {:query_detail, id, offset, bytes}}, body),
    do:
      body.offset == offset and byte_size(body.text) <= bytes and
        (body.state == :error or body.detail_ref.id == id)

  defp response_matches?(
         %Request{kind: {:feature_query, feature, _, _, size, bytes}},
         %DTO.LibrarySnapshot{} = body
       ),
       do:
         body.feature == feature and length(body.items) <= size and
           byte_size(Jason.encode!(wire_value(body))) <= bytes

  defp response_matches?(
         %Request{kind: {:agent_detail, run_id, node_id}},
         %DTO.AgentDetail{} = b
       ),
       do: b.state == :error or (b.run_id == run_id and b.agent_id == node_id)

  defp response_matches?(_, _), do: true

  defp wire_value(%_{} = value), do: value |> Map.from_struct() |> wire_value()

  defp wire_value(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {k, wire_value(v)} end)

  defp wire_value(value) when is_list(value), do: Enum.map(value, &wire_value/1)
  defp wire_value(value), do: value
  defp not_expired(deadline, now) when deadline > now, do: :ok
  defp not_expired(_, _), do: {:error, AdmissionError.new(:deadline_expired)}
  defp invalid, do: {:error, AdmissionError.new(:invalid_request)}

  @doc false
  def rejected_step(message, watch, kind, value, revision) do
    with {:kind, true} <- {:kind, @watch_bodies[wire_slot(watch)] == kind},
         {:module, {_expected, module}} <- {:module, @responses[kind]},
         {:decode, {:ok, dto}} <- {:decode, module.decode(value)},
         {:shape, true} <- {:shape, exact_wire_shape?(dto, value)},
         {:identities, {:ok, ^dto}} <- {:identities, restore_identities(dto, nil, nil)},
         {:scope, true} <- {:scope, scoped_body?(watch.scope, dto)},
         {:watermark, true} <- {:watermark, watermark_matches?(dto, message.sequence)},
         {:revision, true} <- {:revision, body_revision?(dto, revision)},
         {:encode, {:ok, bytes}} <- {:encode, Jason.encode(value)},
         {:bytes, true} <- {:bytes, byte_size(bytes) <= watch.byte_limit},
         {:pages, true} <- {:pages, page_sizes?(dto, watch.page_size)} do
      "none"
    else
      {:shape, false} -> "shape " <> shape_miss(value, kind)
      {step, _} -> Atom.to_string(step)
    end
  end

  # The first struct whose wire keys differ, by key name only.
  defp shape_miss(value, kind) do
    case @responses[kind] do
      {_expected, module} ->
        case module.decode(value) do
          {:ok, dto} -> first_shape_miss(dto, value) || "?"
          _ -> "?"
        end

      _ ->
        "?"
    end
  end

  defp first_shape_miss(%{__struct__: module} = dto, wire) when is_map(wire) do
    fields = Map.from_struct(dto)
    wire = with_optional_wire_keys(module, wire)
    names = MapSet.new(Map.keys(fields), &Atom.to_string/1)
    extra = wire |> Map.keys() |> Enum.reject(&MapSet.member?(names, &1))
    missing = names |> Enum.reject(&Map.has_key?(wire, &1))

    if extra != [] or missing != [] do
      "#{inspect(module)} extra #{inspect(extra)} missing #{inspect(missing)}"
    else
      Enum.find_value(fields, fn {key, value} ->
        first_shape_miss(value, Map.get(wire, Atom.to_string(key)))
      end)
    end
  end

  defp first_shape_miss(values, wires) when is_list(values) and is_list(wires) do
    if length(values) != length(wires),
      do: "list length",
      else: Enum.find_value(Enum.zip(values, wires), fn {a, b} -> first_shape_miss(a, b) end)
  end

  defp first_shape_miss(_, _), do: nil

  # The shape of a refusal for the log: atoms and field names only, never a
  # value from the answer (it may hold a secret the rules refused).
  defp refusal(reason) when is_tuple(reason),
    do: reason |> Tuple.to_list() |> Enum.map_join(" ", &refusal/1)

  defp refusal(reason) when is_atom(reason), do: Atom.to_string(reason)

  defp refusal(reason) when is_binary(reason) do
    if reason =~ ~r/\A[a-z_.]{1,40}\z/, do: reason, else: "_"
  end

  defp refusal(_reason), do: "_"
end
