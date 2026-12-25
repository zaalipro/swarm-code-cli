defmodule SwarmCode.Domain.Engine.Operation do
  @moduledoc """
  Runs one unit of work (an LLM call or a tool call) in its own Task under the agent's
  Task.Supervisor, with its own node, progress reporting, approval gate and result delivery.
  """

  alias SwarmCode.Domain.Engine.{PendingInteractions, Policy, Rules, RunServer, Telemetry}
  alias SwarmCode.Domain.Hooks
  alias SwarmCode.Domain.LLM
  alias SwarmCode.Domain.LLM.Speed
  alias SwarmCode.Domain.Tools
  alias SwarmCode.Domain.Tools.Ref

  @type work ::
          {:llm, LLM.Request.t()}
          # spec 74 ARCHITECTURE-4: an agent's in-place summary — no stream to
          # the transcript, and the owner writes the node's outcome.
          | {:summary, LLM.Request.t()}
          | {:tool, Ref.t() | nil, map(), map()}
          | {:invalid_args, String.t(), String.t(), String.t() | nil}

  @doc """
  Registers the op node and starts the task. `owner` receives
  `{:op_event, node_id, event}` while streaming and `{:op_done, node_id, result}` at the end.
  """
  @spec start(GenServer.name(), pid(), %{
          run_id: String.t(),
          parent_id: String.t(),
          op_type: String.t(),
          title: String.t(),
          work: work
        }) :: {:ok, String.t(), pid()} | {:error, :not_running}
  def start(ops_sup, owner, %{
        run_id: run_id,
        parent_id: parent_id,
        op_type: op_type,
        title: title,
        work: work
      }) do
    progress0 = if Tools.determinate?(op_type), do: 0, else: nil

    case RunServer.register_node(run_id, %{
           kind: "op",
           op_type: op_type,
           title: title,
           parent_id: parent_id,
           progress: progress0,
           status: "running",
           input: input_of(work)
         }) do
      {:ok, node} ->
        # spec 73 T52: the agent node id is `parent_id` — it rides along for the
        # op's Logger metadata instead of being guessed (as nil) from the owner pid.
        {:ok, pid} =
          Task.Supervisor.start_child(ops_sup, fn ->
            run(owner, run_id, parent_id, node.id, op_type, work)
          end)

        {:ok, node.id, pid}

      {:error, :not_running} = error ->
        error
    end
  end

  # Spec 45 §8.3: the tool arguments travel with the op node (JSON, at most
  # 8 KB) so the Inspector's Input tab survives the run. An `llm` step stores
  # nothing — its request is the whole history.
  @input_bytes 8_192

  # spec 74 BUGS-53: the reason `Anthropic.stream/2` gives its one retry
  # without thinking after the server refused the history's continuation state.
  @thinking_retry "continuation state"

  defp input_of({:tool, _ref, args, _ctx}) when is_map(args) do
    case Jason.encode(args) do
      {:ok, json} -> window(json, @input_bytes)
      {:error, _} -> nil
    end
  end

  defp input_of(_work), do: nil

  # A UTF-8-safe byte prefix — the same cut `SwarmCode.Domain.Format.window/2`
  # makes; the engine does not depend on the web layer.
  defp window(text, bytes) when byte_size(text) <= bytes, do: text
  defp window(text, bytes), do: valid_prefix(text, bytes, 0)

  # Spec 51 §2.1: the prefix is copied — a sub-binary of a 200 KB `write_file`
  # argument would keep the whole file alive in the node for the run's life.
  defp valid_prefix(text, bytes, dropped) when dropped <= 3 do
    prefix = binary_part(text, 0, bytes - dropped)

    if String.valid?(prefix),
      do: :binary.copy(prefix),
      else: valid_prefix(text, bytes, dropped + 1)
  end

  @doc false
  def run(owner, run_id, agent_id, id, op_type, work) do
    # spec 74 EFFICIENCY-36: no `%{pid: self()}` update — nothing reads the
    # virtual field, and it was one RunServer cast per op.
    # spec 70 E2: structured telemetry — Logger metadata + op span start.
    Telemetry.put_op_metadata(run_id, agent_id, id)

    tel_start =
      Telemetry.span_start(Telemetry.op_span(), %{run_id: run_id, op_id: id, op_type: op_type})

    # Spec 43 §1.6 (C7): a build printing ten thousand lines used to send ten
    # thousand casts through the RunServer's normaliser; the flush coalesced
    # the broadcasts, not that work. One cast per 50 ms per op; the last one
    # (`pct == 100`, or whatever `finalize/1` writes) always lands.
    #
    # spec 74 BUGS-5: the first update always lands too. The stamp used to
    # default to 0, and under multi_time_warp the monotonic clock is a large
    # negative number, so `now - 0 >= 50` was never true and every update but
    # the last was dropped.
    progress = fn pct, detail ->
      now = System.monotonic_time(:millisecond)
      last = Process.get(:sc_progress_at)

      if pct == 100 or is_nil(last) or now - last >= 50 do
        Process.put(:sc_progress_at, now)
        RunServer.update_node(run_id, id, %{progress: pct, detail: detail})
      end

      :ok
    end

    result =
      try do
        do_work(owner, run_id, id, op_type, work, progress)
      rescue
        e ->
          Telemetry.span_exception(Telemetry.op_span(), tel_start, :error, e, %{
            run_id: run_id,
            op_id: id,
            op_type: op_type
          })

          {:error, :bug, "crashed: " <> Exception.message(e)}
      catch
        # Spec 36 §A4 / spec 51 §7.6: a shutdown is the supervisor ending this
        # task, not a failure — the AgentServer that owned it is already gone
        # (AgentSup is one_for_all) and the stop path persisted `stopped`. Die
        # with the reason; write nothing; send nothing.
        :exit, reason
        when reason == :shutdown or (is_tuple(reason) and elem(reason, 0) == :shutdown) ->
          exit(reason)

        kind, value ->
          Telemetry.span_exception(Telemetry.op_span(), tel_start, kind, value, %{
            run_id: run_id,
            op_id: id,
            op_type: op_type
          })

          {:error, :bug, "crashed: #{inspect({kind, value})}"}
      end

    # pass76 eng-op-watch: nothing between the try and the `op_done` may skip
    # the send — a raise here left the owner waiting for an op that was over.
    try do
      # spec 70 E2: close the op telemetry span on normal completion.
      Telemetry.span_stop(Telemetry.op_span(), tel_start, %{
        run_id: run_id,
        op_id: id,
        op_type: op_type
      })

      # spec 74 ARCHITECTURE-4: a summary's outcome (a cut-off one fails, and the
      # note says how far it compacted) is its owner's to write.
      if not match?({:summary, _request}, work),
        do: RunServer.update_node(run_id, id, safe_finalize(result))
    rescue
      _ -> :ok
    catch
      _kind, _value -> :ok
    end

    send(owner, {:op_done, id, safe_owner_view(result)})
    result
  end

  # An unexpected result shape makes `finalize/1` / `owner_view/1` raise
  # FunctionClauseError; the node and the owner then get a failed result.
  defp safe_finalize(result) do
    finalize(result)
  rescue
    _ -> finalize({:error, :bug, "crashed: unexpected result " <> bounded(result)})
  end

  defp safe_owner_view(result) do
    case result do
      {:ok, _} -> owner_view(result)
      {:ok, _, _} -> result
      {:error, _} -> result
      {:error, _, _} -> result
      other -> {:error, :bug, "crashed: unexpected result " <> bounded(other)}
    end
  end

  defp bounded(term), do: term |> inspect(limit: 20, printable_limit: 200) |> window(300)

  # Spec 43 §1.1: the agent never reads the reasoning text (the RunServer got
  # its preview above; the signed thinking travels in `provider_blocks`), so it
  # is not copied into the agent's mailbox and history.
  defp owner_view({:ok, %LLM.Result{} = r}), do: {:ok, %{r | reasoning: ""}}
  defp owner_view(result), do: result

  # A transport retry is not a failure: the op node says so (warn colour) and
  # the agent's turn is not consumed (spec 11 §7.3).
  #
  # Spec 43 §1.1: streamed text goes straight to the RunServer — the agent never
  # read it, it only forwarded it, and that hop copied every token once more.
  # Spec 51 §6.3: nothing at all goes to the owner while the stream runs.
  defp do_work(owner, run_id, id, _op_type, {:llm, request}, _progress) do
    # Spec 75: the speed monitor's sample of this call (nil = not measured).
    speed = Speed.begin(request.speed, request.model)

    result =
      LLM.stream(request, fn
        {:gate_wait, detail} ->
          RunServer.update_node(run_id, id, %{status: "retrying", detail: detail})

        {:gate_acquired} ->
          RunServer.update_node(run_id, id, %{status: "running", detail: nil})

        {:retry, attempt, of, reason} ->
          # spec 74 BUGS-53: the provider refused the history's signed
          # thinking and asked again without it (`Anthropic.stream/2`).
          if reason == @thinking_retry, do: Process.put(:sc_thinking_stripped, true)

          RunServer.update_node(run_id, id, %{
            status: "retrying",
            detail: LLM.retry_detail(attempt, of, reason)
          })

        {:text_delta, text} ->
          Speed.delta(speed, byte_size(text))
          RunServer.text_delta(run_id, id, text)

        {:reasoning_delta, text} ->
          Speed.delta(speed, byte_size(text))
          RunServer.reasoning_delta(run_id, id, text)

        {:text_reset} ->
          # Spec 75 §11.3: a retry starts the call's byte count and first-token
          # time over (one ETS write; no message).
          Speed.retry(speed)
          RunServer.text_reset(run_id, id)

        {:reasoning_reset} ->
          RunServer.reasoning_reset(run_id, id)

        # Spec 51 §6.3: nothing is left for the agent to act on — the `{:usage, …}`
        # hop is gone and `Result.usage` is read at `op_done`. The clause stays
        # tolerant so a provider module (or a fake) that emits one more event kind
        # cannot crash the op.
        _other ->
          :ok
      end)

    Speed.finish(speed, result)

    # spec 74 BUGS-53: the owner drops the refused blocks from its history
    # before this op's `op_done` (sent after this, from this process) appends
    # the retried answer — so the next step does not send them again.
    if Process.delete(:sc_thinking_stripped) == true and match?({:ok, _}, result),
      do: send(owner, {:thinking_stripped, id})

    result
  end

  # spec 74 ARCHITECTURE-4: the summary's text is not the answer — nothing is
  # streamed (under a chat's root agent it would land in the assistant
  # message). A retry still shows on the node.
  defp do_work(_owner, run_id, id, _op_type, {:summary, request}, _progress) do
    LLM.stream(request, fn
      {:gate_wait, detail} ->
        RunServer.update_node(run_id, id, %{status: "retrying", detail: detail})

      {:gate_acquired} ->
        RunServer.update_node(run_id, id, %{status: "running", detail: nil})

      {:retry, attempt, of, reason} ->
        RunServer.update_node(run_id, id, %{
          status: "retrying",
          detail: LLM.retry_detail(attempt, of, reason)
        })

      _other ->
        :ok
    end)
  end

  defp do_work(_owner, _run_id, _id, op_type, {:tool, nil, _args, _ctx}, _progress) do
    {:error, "unknown tool #{op_type}"}
  end

  # pass74 (spec 74) BUGS-29 (O3's task, O1's clause): a call cut off at the
  # output limit is not a JSON mistake — resending it whole is cut off again.
  # Tell the model to split it. The provider sets exactly this reason prefix
  # (`LLM.Result.mark_truncated/2`).
  defp do_work(
         _owner,
         _run_id,
         _id,
         _op_type,
         {:invalid_args, name, "cut off at the output limit" <> _ = reason, _raw},
         _progress
       ) do
    {:error,
     "your call to #{name} was #{reason} — split the content: write the first part " <>
       "with write_file, then add the rest with edit_file or edit_files"}
  end

  # The provider streamed `arguments` that are not a JSON object. Say so, and
  # show the model the head of what it actually sent, so the next call is fixed
  # instead of identical (spec 20 review, 2026-08-23).
  defp do_work(_owner, _run_id, _id, _op_type, {:invalid_args, name, reason, raw}, _progress) do
    {:error,
     "the arguments of #{name} were not valid JSON (#{reason}) — resend the call with a " <>
       "single well-formed JSON object, escaping every newline and quote inside string values" <>
       raw_hint(raw)}
  end

  defp do_work(_owner, run_id, id, _op_type, {:tool, %Ref{} = ref, args, ctx}, progress) do
    ctx = Map.put(ctx, :node_id, id)
    permission = Ref.permission(ref, args)
    safety = safety(ref, args)

    # pass 72 F1: the mode is read once per op and travels with the approval,
    # so a card raised in read-only keeps its read-only answers.
    mode = current_mode(ctx)
    # pass 77 C-FEAT-4: the sandbox opens the network only in Full access, so the
    # tool sees the mode this op was decided in.
    ctx = Map.put(ctx, :live_mode, mode)

    # pass 72 F10: the project's permission rules come first (trusted projects
    # only, `Rules.for_root/1`). Deny beats ask beats allow; an ask asks in
    # every mode and is never remembered (`safety: :rule`); an allow skips the
    # ask except for a dangerous command and a private-network fetch.
    root = ctx[:project_root]

    decision =
      case Rules.decide(Rules.for_root(root), ref.name, args, root: root) do
        {:deny, rule} -> {:deny, rule}
        :ask -> {:ask, :rule}
        :allow -> rule_allow(mode, permission, safety)
        # spec 68 T6: removed the vestigial `always` MapSet.new() argument.
        :none -> Policy.decide(mode, permission, safety)
      end

    case decision do
      {:deny, rule} ->
        {:error, "blocked by rule " <> rule}

      :allow ->
        # spec 70 D3: pre_tool_use hook. spec 73 T6: the ctx `dispatch_tools/2`
        # builds carries the root as `:project_root`; this read `:root_path`,
        # which no caller ever set, so `Hooks.run/3` took its nil clause and
        # neither hook fired from a real run.
        hooked_run(ref, args, ctx, progress)

      :ask ->
        ask_then_run(run_id, id, {permission, safety, mode}, ref, args, ctx, progress)

      {:ask, :rule} ->
        ask_then_run(run_id, id, {permission, :rule, mode}, ref, args, ctx, progress)
    end
  end

  defp rule_allow("full_access", _permission, _safety), do: :allow

  defp rule_allow(_mode, _permission, :dangerous), do: :ask

  defp rule_allow(mode, :private_network, safety),
    do: Policy.decide(mode, :private_network, safety)

  defp rule_allow(_mode, _permission, _safety), do: :allow

  defp ask_then_run(run_id, id, {permission, safety, mode}, ref, args, ctx, progress) do
    # The arguments the tool will really get, not the 8 KB of them on the node.
    text = PendingInteractions.approval_text(ref, args)

    case RunServer.request_approval(run_id, id, permission, safety, mode, text) do
      # spec 70 D3: pre_tool_use hook (spec 73 T6: `:project_root`).
      :approved -> hooked_run(ref, args, ctx, progress)
      :denied -> {:error, "denied by user"}
    end
  end

  defp hooked_run(ref, args, ctx, progress) do
    case Hooks.run(:pre_tool_use, %{tool_name: ref.name, args: args}, ctx[:project_root]) do
      {:block, reason} -> {:error, "hook blocked: " <> reason}
      _ -> run_tool(ref, args, ctx, progress)
    end
  end

  # spec 67 T34 (G35): an MCP result's `image` blocks are left in this task's
  # process dictionary by `MCP.call/4` — `Tools.run/4` hands results back as a
  # string — and are picked up here so they can ride on the `role: "tool"`
  # message the agent appends.
  defp run_tool(ref, args, ctx, progress) do
    SwarmCode.Domain.MCP.take_images()

    result =
      case Tools.run(ref, args, ctx, progress) do
        {:ok, text} ->
          case SwarmCode.Domain.MCP.take_images() do
            [] -> {:ok, text}
            images -> {:ok, text, images}
          end

        other ->
          SwarmCode.Domain.MCP.take_images()
          other
      end

    # spec 70 D3: post_tool_use hook (fire-and-forget, non-blocking).
    # spec 70 F1: runs under SwarmCode.Domain.Hooks.TaskSupervisor so it is owned
    # work, not a detached task. The hook has its own timeout (Hooks.run_one/3
    # yields + shuts down its inner task) and the operation task is about to
    # exit anyway, so the supervisor child is short-lived and does not need
    # linking to the operation.
    # spec 73 T6: `:project_root`, the key the ctx actually carries.
    if root = ctx[:project_root] do
      tool_name = ref.name
      # pass 77 D-FEAT-3: the hook sees the call and how it ended (a refused
      # or failed call used to report `:ok`).
      context = %{
        tool_name: tool_name,
        args: args,
        result: post_status(result),
        output: post_output(result)
      }

      Task.Supervisor.start_child(SwarmCode.Domain.Hooks.TaskSupervisor, fn ->
        Hooks.run(:post_tool_use, context, root)
      end)
    end

    result
  end

  defp post_status({:ok, _text}), do: :ok
  defp post_status({:ok, _text, _images}), do: :ok
  defp post_status(_error), do: :error

  defp post_output({:ok, text}) when is_binary(text), do: text
  defp post_output({:ok, text, _images}) when is_binary(text), do: text
  defp post_output({:error, reason}) when is_binary(reason), do: reason
  defp post_output(_other), do: ""

  # spec 66 T4: only a shell command has a class; every other tool is `:normal`,
  # which is the behaviour every mode had before the task.
  defp safety(%Ref{name: "run_command"}, args),
    do: SwarmCode.Domain.Tools.CommandSafety.classify(args["command"])

  defp safety(_ref, _args), do: :normal

  # spec 74 BUGS-15: the head is cut on a UTF-8 boundary. A byte slice could
  # split a character; the hint became the tool message verbatim and every
  # later request of the agent failed to encode ("invalid byte 0xE2").
  defp raw_hint(raw) when is_binary(raw) and raw != "" do
    head = if byte_size(raw) > 200, do: window(raw, 200) <> "…", else: raw
    ". Received: " <> String.replace_invalid(head)
  end

  defp raw_hint(_raw), do: ""

  # The project's approval mode can be changed from the composer while a run is
  # going; read the current value per op so the change applies to the next op
  # immediately. Spec 39 §1.1: a research run is the exception — it runs
  # against a scratch %Project{} whose mode was set in memory (spec 24 §3.1),
  # and the row it borrows belongs to the user's "No project" chats.
  defp current_mode(%{run_kind: "research"} = ctx), do: ctx.approval_mode

  # pass 72 F8: a run started with `opts[:approval_mode]` (the CLI's
  # `-p --approval`) is decided in that mode, before the project's.
  defp current_mode(%{approval_override: mode}) when is_binary(mode), do: mode

  defp current_mode(ctx) do
    with id when is_binary(id) <- Map.get(ctx, :project_id),
         %{approval_mode: mode} when is_binary(mode) <- SwarmCode.Domain.Projects.get_cached(id) do
      mode
    else
      _ -> ctx.approval_mode
    end
  end

  # `detail` keeps the model's thinking whenever it produced any: an llm op that
  # only called tools has no text at all, and overwriting `detail` with it left
  # the expanded step empty (spec 06 §11).
  defp finalize({:ok, %LLM.Result{} = r}) do
    %{
      status: "done",
      progress: 100,
      result: r.text,
      detail: llm_detail(r),
      tokens_in: r.usage.input,
      tokens_out: r.usage.output,
      finished_at: now()
    }
  end

  # Spec 51 §2.2 (c): the RunServer's `normalize/1` used to receive — and the
  # cast used to copy — the whole tool output twice; it is cut and owned here.
  # The agent still gets the full text through `owner_view/1`: its history needs
  # it (`Tools` bounds it at 100 000 chars and `Context.compress` folds it later).
  @result_chars 20_000
  # The RunServer's `@detail_scan_bytes`; it re-cuts to 160 chars.
  @detail_scan 1_280

  # spec 67 T34 (G35): an MCP result with images. The node row shows the text —
  # the pixels are the model's, not the transcript's — with a count beside it.
  defp finalize({:ok, text, images}) when is_list(images) do
    suffix = if images == [], do: "", else: "\n[#{length(images)} image(s)]"
    finalize({:ok, to_string(text) <> suffix})
  end

  defp finalize({:ok, text}) do
    text = to_string(text)

    %{
      status: "done",
      progress: 100,
      result: own(String.slice(text, 0, @result_chars), text),
      detail: own(String.slice(text, 0, @detail_scan), text),
      finished_at: now()
    }
  end

  # spec 67 T30 (G42): the kind the provider (or the classifier) named is a
  # column of its own, so the retry, the pane and any later policy branch on an
  # atom instead of matching English.
  defp finalize({:error, kind, msg}) when is_atom(kind) do
    {:error, msg} |> finalize() |> Map.put(:error_kind, to_string(kind))
  end

  defp finalize({:error, msg}) do
    msg = to_string(msg)

    %{
      status: "failed",
      progress: 100,
      error: own(String.slice(msg, 0, @result_chars), msg),
      detail: own(String.slice(msg, 0, @detail_scan), msg),
      error_kind: to_string(LLM.Error.classify(nil, nil, msg)),
      finished_at: now()
    }
  end

  # Spec 51 §2.1: a slice shorter than its parent is a sub-binary pinning the
  # parent; copy it so the node owns its bytes.
  defp own(slice, parent) when byte_size(slice) < byte_size(parent), do: :binary.copy(slice)
  defp own(slice, _parent), do: slice

  defp llm_detail(%LLM.Result{reasoning: reasoning})
       when is_binary(reasoning) and reasoning != "",
       do: reasoning

  defp llm_detail(%LLM.Result{text: text}), do: text

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)
end
