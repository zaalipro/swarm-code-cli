defmodule SwarmCode.Daemon.Service.PersistedBackend do
  require Logger

  @moduledoc """
  Typed service over an already admitted, running Domain Repo. This module never
  starts storage or opens a database pathname. Engine runs outlive this view;
  reconnect rebuilds projections from persisted messages, runs and nodes.

  Commands reserve a durable CLI metadata identity before execution. Completed
  outcomes replay after restart; unfinished reservations return outcome_unknown.
  The in-memory response cache is capped at 4096 identities.

  Slow reads (pass71 S2): feature queries (the `@path` file index, the Git tree
  of Changes, the libraries) and diffs not yet cached run as supervised,
  monitored jobs (`Task.Supervisor.async_nolink` under
  `SwarmCode.Domain.TaskSupervisor`), correlated by task reference. The caller's
  reply is deferred until its job ends, so a slow walk or Git call never stalls
  other requests. A newer `@path` query replaces an older one (answered
  `stale_revision`); a conversation switch cancels every job (`not_allowed`);
  a job past its request's `timeout_ms` is killed (`source_unavailable`); and
  so is every job when the service stops. At most 8 jobs run at once.
  """
  use GenServer
  import Ecto.Query, only: [from: 2]
  alias SwarmCode.Domain.{Attachments, Conversations, Engine, Projects, Repo}
  alias SwarmCode.Protocol.{Frame, ServiceRequest}
  alias SwarmCode.Domain.Engine.{CrashReport, Events, Questions, RunServer}
  @max_models 400
  # pass70 C8: finished-run checkpoints whose change facts a reload computes.
  @facts_per_reload 50
  # Operations that read: never ledgered, answered with a typed error.
  # cli020 C16/C20: the rewind list and the prompt history are reads too (run
  # as jobs; never ledgered).
  @reads [
    :query,
    :detail,
    :feature_query,
    :conversation_list,
    :agent_detail,
    :rewind_turns,
    :history_search,
    # orbit S4: Home's overview and the conversation search are reads (jobs).
    :home_overview,
    :conversation_search,
    # The /sessions page: a tab of sessions and what one of them holds (jobs).
    :conversations_page,
    :conversations_preview
  ]
  # pass71 S2: slow reads run as jobs; this many at once, the rest are refused.
  @max_jobs 8
  # cli020 qa: `:superseded` is a rewound turn's run (C16), as final as done.
  @terminal [:completed, :failed, :cancelled, :interrupted, :superseded]
  @stream_events [:assistant_delta, :assistant_reset, :reasoning_delta, :reasoning_reset]
  alias SwarmCode.Daemon.Service.AgentStatus
  alias SwarmCode.Daemon.Service.ApprovalCall
  alias SwarmCode.Daemon.Service.ContextWindow
  alias SwarmCode.Daemon.Service.{ConversationActs, ConversationPages}
  alias SwarmCode.Daemon.Service.Elsewhere
  alias SwarmCode.Daemon.Service.Vitals
  alias SwarmCode.Daemon.Service.PanelFacts
  alias SwarmCode.Daemon.Service.Researches
  alias SwarmCode.Daemon.Service.Settings.Deltas, as: SettingsDeltas
  alias SwarmCode.Daemon.Service.Settings.Jobs, as: SettingsJobs
  alias SwarmCode.Daemon.Service.Settings.Tasks, as: SettingsTasks
  alias SwarmCode.Daemon.Serve.{Claim, Sessions}

  alias SwarmCode.Daemon.Service.{
    ApprovalPick,
    ClipboardInbox,
    CommandDispatcher,
    ShellEscape,
    CommandLedger,
    FollowUp,
    HomeOverview,
    LiveRuns,
    PersistedProjection,
    QueueRecovery,
    QueueState,
    Rewind,
    SessionConfiguration
  }

  # pass 77 C-ARCH-1: the backend's state is a struct, so a misspelled key is a
  # compile error in `init/1` and an access to a missing one cannot hide behind
  # `Map.get/3`. Every key is set by `init/1` (`slash_extras` by the slash
  # catalog, pass 77 C-FEAT-5).
  defstruct [
    :opts,
    :roots,
    :runs,
    :copied,
    :order,
    :watches,
    :requests,
    :request_order,
    :revision,
    :metadata,
    :research_ids,
    :attachment_ids,
    :extra_read_roots,
    :staged_removed,
    :refresh_pending,
    :full_pending,
    :partial,
    :inputs,
    :projections,
    :repo_monitor,
    :streams,
    :changes,
    :verdicts,
    :waiting_seen,
    :first_run_notice,
    :moved,
    :rate_limits,
    :mcp_failed,
    :agent_models,
    :agent_status,
    :agent_lines,
    :live_text,
    :background,
    :background_tick,
    :background_exits,
    :diff_cache,
    :diff_order,
    :change_facts,
    :facts_missing,
    :facts_job,
    :facts_failed,
    :file_index,
    :queues,
    :queue_paused,
    :closing,
    :fence,
    :stranded,
    :queue_exhausted,
    :queue_unsaved,
    :queue_journals,
    :desktop_running,
    :vitals,
    :elsewhere,
    :elsewhere_timer,
    :waiting_timer,
    :researches,
    :clipboard_slots,
    :shell,
    :shells,
    :git,
    :ledger_prune,
    :ledger_started_at,
    :ledger_prune_ms,
    :ledger_timer,
    :ledger_settles,
    :jobs,
    :task_supervisor,
    :work,
    :settings_jobs,
    :settings_tasks,
    :settings_revision,
    :settings_seen,
    :settings_pending,
    :settings_timer,
    :settings_own_at,
    :settings_session,
    :home_month,
    :home_revision,
    :home_timer,
    :home_monitors,
    :slash_extras,
    :started_runs,
    :chain_links,
    :one_shot_staged,
    :clients
  ]

  @errors %{
    invalid_request: "invalid data source request",
    not_allowed: "request is not allowed",
    request_conflict: "request reference is already admitted",
    capacity_exceeded: "data source admission capacity exceeded",
    stale_revision: "request revision is stale",
    source_unavailable: "data source is unavailable",
    unknown_outcome: "previous command outcome is unknown; refresh before retrying"
  }

  # pass 89a (A1): how long a switch's refusal job waits for an idle
  # holder's facts before it answers the words that hold without them.
  @resume_facts_ms 1_000

  # pass 89a (B9): a `!cmd` typed in another conversation of this session still runs.
  @shell_elsewhere "A shell command from another conversation of this session is still " <>
                     "running; open that one to stop it."

  # pass 89a (E29): a /delete whose replacement another session holds.
  @deleted_words %{
    new:
      "Deleted. The conversation it would open is open in another ncode session, " <>
        "so this one is new.",
    free:
      "Deleted. The conversation it would open is open in another ncode session, " <>
        "so this is the newest one free here."
  }
  @deleted_next_too "Deleted. The conversation it would open is being deleted too, " <>
                      "so this is another one."
  @deleted_moved "Deleted; this session moved to another conversation."
  @deleted_queued "Deleted by a queued /delete; this session moved to another conversation."
  @deleted_closing "Deleted, but no other conversation could be opened here, so this session " <>
                     "ends. Run ncode again to start a new one."

  # pass 89a (gate C round 3, T8-F1): a request that would launch a run met
  # `ncode serve`'s close (it waited in this backend's mailbox behind a slow
  # callback while the close began); the close stops the runs, so it is
  # refused rather than started after them.
  @serve_closing "ncode serve is closing, so this was not sent and nothing started. " <>
                   "Send it again once ncode serve is back."

  # pass 89a: `ncode serve` holds a conversation in one backend at a time.
  @claim_words %{
    busy:
      "That conversation is open in another ncode session; open it there or pick another one.",
    queued:
      "That conversation has queued prompts that would run under this session's --approval; open it without --approval first."
  }

  @being_deleted "That conversation is being deleted."

  # pass 89a (E31, E33): the two refusals an `ncode -p` send meets
  # (`foreign_turn?/2`, `enqueue_or_refuse/3`).
  @approval_mismatch "A turn another ncode session started is running in this conversation, " <>
                       "and --approval does not apply to it. Wait for it to end, leave " <>
                       "--approval out to add to it, or use --new."
  @would_queue "A turn or a compaction is still running in this conversation, and " <>
                 "ncode -p does not wait on the queue. Send it again once it ends, or use --new."
  # pass 89a gate C (integrated): resuming under a session's own `--approval`.
  @resume_run_mismatch "/resume-run resumes the run under the project's approval mode, and " <>
                         "--approval does not apply to it. Leave --approval out to resume it."
  @workflow_resume_mismatch "That workflow resumes under the approval mode it was launched with " <>
                              "(the project's current mode when it was launched without " <>
                              "--approval), and " <>
                              "this --approval is not that mode. Leave --approval out to resume it."

  def start_link(opts) do
    if Keyword.keyword?(opts) and opts[:mode] == :persisted and opts[:repo] == Repo and
         is_pid(Process.whereis(Repo)),
       do: normalize_start(GenServer.start_link(__MODULE__, opts, hibernate_after: 15_000)),
       else: {:error, :admitted_repo_required}
  end

  defp normalize_start(:ignore), do: {:error, :invalid_backend_configuration}
  defp normalize_start(result), do: result

  @doc false
  # pass 89a: whether `ncode serve` may retire this backend now that no client
  # is connected. Called from an owned task of the serve, never from a
  # callback: the backend answers its memory (prompts held, a running `!cmd`,
  # settings jobs), and the caller reads the run registry and the stored
  # queue of the conversation the backend holds *now* (a switch is followed).
  # Phase gate A (K0): a stored queue that cannot go on without a user (paused
  # by a stop with nothing held, or let go past its retry budget) does not
  # keep the backend, as quitting ended the own path's backend; the next
  # backend of the conversation drains it at its start. A journal still
  # waiting does keep it.
  @spec retirable?(pid(), timeout()) :: boolean()
  def retirable?(backend, timeout) do
    case GenServer.call(backend, :retire_facts, timeout) do
      %{conversation_id: id, busy?: false} = facts ->
        id not in LiveRuns.conversation_ids() and LiveRuns.chains(id) == [] and
          queue_settled?(id, facts)

      _busy ->
        false
    end
  catch
    :exit, _ -> false
  end

  defp queue_settled?(id, %{stuck?: true}), do: not QueueRecovery.pending?(id)
  defp queue_settled?(id, _facts), do: not Conversations.queued?(id)

  @doc false
  # pass 89a (T8-F1): `ncode serve`'s close, before it stops the runs. From
  # the answer on, no queue drain of this backend pops a prompt or starts a
  # turn (a stopped turn's end, a retry timer): the stored queue stays in the
  # database and held prompts stay for `terminate/2`'s hand-over and journal.
  @spec quiesce(pid(), timeout()) :: :ok
  def quiesce(backend, timeout), do: GenServer.call(backend, :quiesce, timeout)

  # pass 89a (T8-F1 round 2): the sessions table's closing flag (an
  # `:atomics` cell the serve's close sets to 1, `Stack.quiesce/1` (gate C
  # GCS4), and `Sessions.quiesce/2` again), read at init and again at every
  # drain step and launch (`closing?/1`, `serve_closed?/1`).
  defp serve_closing?(nil), do: false
  defp serve_closing?(flag) when is_reference(flag), do: :atomics.get(flag, 1) == 1

  @doc false
  # pass 89a: whether `ncode serve` may stop this backend (no client connected)
  # so that a new session of `conversation_id` takes its place. It must hold
  # that conversation's claim when it answers (F112: a claim a switch took for
  # a moment and let go again is not one), and nothing it owns may end with
  # it: no `!cmd`, no settings job or task, no command still being answered
  # or ledgered (A1), and no queue work but that
  # conversation's (stored again and journaled by `terminate/2`, drained by
  # the next backend's start). A failed journal and put-back leaves the only
  # copy here, so even that conversation must wait. Gate C (E30, GA3-L1, S2):
  # so does a prompt held in memory whose put-back is still being retried
  # (`QueueState.held/1`): a stop would leave it to a hand-over that can fail
  # in the same way. Gate C (F38): a journal hand-over still under way is the
  # backend's own work too (`retire_facts/1`). `false` on any exit.
  #
  # Gate C (F38 round 2): so is a journal of that conversation still waiting
  # to be stored (`QueueRecovery.pending?/1`, read here in the caller, after
  # the holder's facts): its drain hands it over (`start_journal/3`) at its
  # next step, which may already sit in its mailbox ahead of the stop, and a
  # stop would cut that hand-over short (`terminate/2`'s join), so the next
  # start would store its stored prompts again. Only the holder writes its
  # conversation's journal (at its own stop, `keep_held_prompts/1`), so after
  # a `true` no hand-over of it can start before the stop.
  @spec handoff?(pid(), String.t(), timeout()) :: boolean()
  def handoff?(backend, conversation_id, timeout) when is_binary(conversation_id) do
    backend
    |> GenServer.call({:handoff_facts, conversation_id}, timeout)
    |> handoff_ready?(conversation_id)
  catch
    :exit, _ -> false
  end

  defp handoff_ready?(facts, id), do: handoff_clear?(facts, id) and not QueueRecovery.pending?(id)

  # The part of the decision this process's memory answers.
  defp handoff_clear?(%{holds?: true, owned?: false, retained?: false, queues: queues}, id),
    do: Enum.all?(queues, &(&1 == id))

  defp handoff_clear?(_facts, _id), do: false

  @doc false
  # pass 89a (gate C round 3, E30/GA3-L1): the sessions table's stop of this
  # backend, decided on `handoff?/3` (`{:handoff, conversation_id}`) or
  # `retirable?/2` (`:retire`), whose answers are read before the stop: a
  # drain step between that answer and the stop (a turn's end, a retry, a
  # restore's `{:queue_stored, id}`) may pop a prompt whose start and
  # put-back the database refuses, and the stop would leave that only copy
  # to `terminate/2`'s hand-over, which can fail the same way. So the stop
  # asks again inside this process's own callback, from its memory: if it
  # still owns nothing a stop would end (`retire_facts/1`, and for a handoff
  # `handoff?/3`'s memory part), it sets its fence (`closing?/1`: no drain
  # pops or starts anything from then on) and answers `:ok`, and the table
  # stops it; otherwise `:kept`, and the table keeps it. A call that gives
  # up (its timeout) is `:kept` too, and lifts the fence its late answer
  # may have set (`{:unfence, ref}`, sent after the call, so handled after
  # it). A backend already gone is `:ok` (its stop finds it gone).
  @spec fence_stop(pid(), :retire | {:handoff, String.t()}, timeout()) :: :ok | :kept
  def fence_stop(backend, kind, timeout), do: fence_stop(backend, kind, timeout, make_ref())

  defp fence_stop(backend, kind, timeout, ref) do
    case GenServer.call(backend, {:fence_stop, kind, ref}, timeout) do
      :ok -> :ok
      _kept -> :kept
    end
  catch
    :exit, {:timeout, _} ->
      send(backend, {:unfence, ref})
      :kept

    :exit, _gone ->
      :ok
  end

  defp stop_clear?(state, :retire), do: not retire_facts(state).busy?

  defp stop_clear?(state, {:handoff, id}) when is_binary(id),
    do: handoff_clear?(handoff_facts(state, id), id)

  defp stop_clear?(_state, _kind), do: false

  @doc false
  # pass 89a (A1): what a lobby open of `conversation_id` as `ncode --resume
  # ID` sends it (no --approval, no --add-dir) meets at this idle holder, read
  # from the holder's own facts in the caller's process (a job's task, never
  # a backend callback), the same facts `handoff?/3` and `reusable?/4`
  # decide on:
  #
  # - `:plain`: it opens now (the holder hands over, or is reused as it is,
  #   or no longer holds it);
  # - `{:folders, roots}`: it opens now only with the holder's own --add-dir
  #   folders (a reuse), else once the holder's own work has ended;
  # - `:wait`: it opens once the holder's own work (a `!cmd`, settings work,
  #   queued prompts) has ended (then the holder hands over);
  # - `:unknown`: the holder did not answer.
  @spec resume_route(pid(), String.t(), timeout()) ::
          :plain | {:folders, [String.t()]} | :wait | :unknown
  def resume_route(holder, conversation_id, timeout) when is_binary(conversation_id) do
    case GenServer.call(holder, {:handoff_facts, conversation_id}, timeout) do
      %{holds?: true} = facts ->
        cond do
          handoff_ready?(facts, conversation_id) -> :plain
          not (facts.shows? and facts.approval_mode == nil) -> :wait
          facts.extra_read_roots == [] -> :plain
          true -> {:folders, facts.extra_read_roots}
        end

      %{} ->
        :plain
    end
  catch
    :exit, _ -> :unknown
  end

  @doc false
  # pass 89a (F103): whether `ncode serve` may bind a new session of
  # `conversation_id` to this backend (no client connected) instead of
  # stopping it, so that nothing it owns ends: it holds that conversation's
  # claim and shows it, and it was opened with the session's approval mode and
  # extra read folders (`params`, a `session.open`'s; the folders compared as
  # real paths, read here in the caller, never in the backend's callback).
  # `false` on any exit.
  @spec reusable?(pid(), String.t(), map(), timeout()) :: boolean()
  def reusable?(backend, conversation_id, params, timeout)
      when is_binary(conversation_id) and is_map(params) do
    case GenServer.call(backend, {:handoff_facts, conversation_id}, timeout) do
      %{holds?: true, shows?: true, approval_mode: approval_mode, extra_read_roots: roots} = facts ->
        case asked_roots(params["extra_read_roots"], facts.root) do
          asked when is_list(asked) ->
            facts[:profile_ref] == params["profile"] and approval_mode == params["approval_mode"] and
              MapSet.new(roots) == MapSet.new(asked)

          :unknown ->
            false
        end

      _other ->
        false
    end
  catch
    :exit, _ -> false
  end

  def reusable?(_backend, _conversation_id, _params, _timeout), do: false

  @doc false
  # Whether the next client of this session draws the agents' status lines, each
  # a model call: `ncode serve` gives a session an `ncode -p` opened to a full
  # screen, and back.
  @spec agent_lines(pid(), boolean()) :: :ok
  def agent_lines(backend, drawn?) when is_pid(backend) and is_boolean(drawn?) do
    send(backend, {:agent_lines, drawn?})
    :ok
  end

  defp asked_roots(paths, root) when is_list(paths) and is_binary(root) do
    case SwarmCode.Domain.Tools.Path.real_path(root) do
      {:ok, real} -> validate_roots(paths, real)
      _ -> :unknown
    end
  end

  defp asked_roots(nil, _root), do: []
  defp asked_roots(_paths, _root), do: :unknown

  # pass 89a: only a backend of `ncode serve` claims (`claim_conversation: true`).
  # Journaled prompts are stored first, so the own-policy check sees them
  # (`Claim.check/2` also refuses one still journaled).
  defp claim(opts) do
    if opts[:claim_conversation] == true do
      :ok = QueueRecovery.restore()
      Claim.take(opts[:conversation_id], own_policy?: opts[:approval_mode] != nil)
    else
      :ok
    end
  end

  # pass 89a: a switch takes the new conversation first; the old one is let go
  # by `settle_claim/2` once the switch is done.
  defp claim_switch(state, target) do
    cond do
      # The /sessions page is deleting it: nothing moves into it any more.
      being_deleted?(state, target) ->
        {:busy, @being_deleted}

      not claims?(state) ->
        :ok

      target == state.opts[:conversation_id] ->
        :ok

      true ->
        case Claim.take(target, own_policy?: state.opts[:approval_mode] != nil) do
          :ok -> :ok
          {:error, :busy} -> busy(state, target)
          {:error, why} -> {:busy, Map.fetch!(@claim_words, why)}
        end
    end
  end

  # pass 89a (A1): a switch never stops another backend, so a conversation a
  # serve session holds stays refused here. When that holder has no client
  # (a session that left; its runs may go on; read from the sessions table's
  # own idle set, never by a call), the lobby's open (`ncode --resume ID`)
  # may reattach it: whether it does now depends on the holder's own work
  # and folders, so the refusal is answered by a job that asks the holder
  # (`resume_job/4`), and its words name what opens it.
  defp busy(state, target) do
    holder = Claim.holder(target)

    if Sessions.idle_holder?(state.opts[:serve_idle], holder),
      do: {:ask, holder, target},
      else: {:busy, @claim_words.busy}
  end

  # A switch's refusal: words now, or (A1) a job that asks the idle holder.
  defp switch_refused(_state, id, {:busy, words}, op), do: refuse(id, {:busy, words}, "", op)

  defp switch_refused(state, id, {:ask, holder, target}, op),
    do: {:job, resume_job(state.work.resume_route, id, holder, target, op)}

  # pass 89a (A1): the refusal's words, from the holder's facts read in the
  # job's task within `@resume_facts_ms` (`route` is `resume_route/3`, a
  # test's gate otherwise). A command answered by a job is ledgered and
  # remembered when it is answered (`admit_request/5`); a job cut short (its
  # request's timeout, a crash, a cancel, capacity) answers the words that
  # hold whatever the holder's facts (`:unknown`).
  defp resume_job(route, id, holder, target, op) do
    %{
      key: nil,
      replace: false,
      work: fn -> route.(holder, target, @resume_facts_ms) end,
      finish: fn route, state ->
        {refuse(id, {:busy, resume_words(target, route)}, "", op), state}
      end,
      fallback: fn -> refuse(id, {:busy, resume_words(target, :unknown)}, "", op) end
    }
  end

  # The client's bound on a refusal's words (`DTO.Refusal`'s `text`): its
  # decoder refuses a longer reply and closes the session's data source.
  @refusal_text_bytes 500

  # How the words of every route end (what holds the conversation).
  @held_until "An earlier ncode session that left holds it until its !cmd, settings work and " <>
                "queued prompts end; its runs go on."

  @doc false
  # pass 89a (A1): the words of a switch into a conversation an idle serve
  # session holds. A one-line notice shows them clipped at the terminal's
  # width, so when it opens and the whole command come first (both inside
  # 80 columns for a conversation id): now (`:plain`), or once that
  # session's own work has ended (`:wait`, and `:unknown` when it did not
  # answer: handed over then, whatever its folders), and with its --add-dir
  # folders also now (`{:folders, roots}`, a reuse; that way inside 120
  # columns). The folders are listed only while the words stay inside the
  # client's bound (`@refusal_text_bytes`); there are up to 8 of up to
  # 4,096 bytes each.
  @spec resume_words(String.t(), :plain | {:folders, [String.t()]} | :wait | :unknown) ::
          String.t()
  def resume_words(target, :plain),
    do:
      "Open it now: ncode --resume #{target} in this project. An earlier ncode session " <>
        "that left still holds it; its runs go on."

  def resume_words(target, {:folders, roots}) do
    head = "After pending work ends: ncode --resume #{target}, or now with its --add-dir folders"
    tail = ", in this project. " <> @held_until
    listed = head <> " (" <> Enum.join(roots, ", ") <> ")" <> tail

    if byte_size(listed) <= @refusal_text_bytes, do: listed, else: head <> tail
  end

  def resume_words(target, _wait),
    do: "After pending work ends: ncode --resume #{target} in this project. " <> @held_until

  defp claims?(state), do: state.opts[:claim_conversation] == true

  # pass 89a: a conversation this backend switched away from keeps its claim
  # while its queue still has work here (a queue entry: a turn watched, a retry
  # timer, a held prompt), so no other session drains it meanwhile; the claim
  # goes with the entry (`remove_queue/2`). A paused queue has nothing left to
  # do here once its conversation is not shown, so it goes now; the prompts it
  # still holds (the only copies) are stored again first (`remove_queue/2`).
  # B9: a `!cmd` typed there keeps the claim too, until it ends
  # (`finish_shell/3` settles it again).
  defp settle_claim(state, conversation_id) do
    cond do
      not claims?(state) or conversation_id == state.opts[:conversation_id] ->
        state

      shell_in?(state, conversation_id) ->
        state

      QueueState.entry(state.queues, conversation_id) == nil ->
        Claim.release(conversation_id)
        state

      MapSet.member?(state.queue_paused, conversation_id) ->
        remove_queue(state, conversation_id)

      true ->
        state
    end
  end

  # pass 89a (E29): after a switch away, `old` keeps its claim while work of
  # it still runs here (`settle_claim/2`); a deleted one keeps nothing, in a
  # serve backend or not (B9: its `!cmd` stops with it).
  defp settle_switched_from(state, old) do
    if Conversations.get(old) == nil,
      do: forget_deleted(state, old),
      else: settle_claim(state, old)
  end

  # pass 89a (E29): the deleted conversation's claim and queue entry go. Its
  # stored queue went with its row (the dispatcher's delete), so prompts this
  # process still held for it go with it too: a hand-over would have no row
  # to store them in and would retry forever. B9: a `!cmd` typed there stops
  # (`stop_deleted_shell/2`).
  defp forget_deleted(state, conversation_id) do
    with %{} = entry <- QueueState.entry(state.queues, conversation_id),
         do: cancel_queue_effects(entry)

    if claims?(state), do: :ok = Claim.release(conversation_id)

    %{
      state
      | queues: QueueState.remove(state.queues, conversation_id),
        queue_paused: MapSet.delete(state.queue_paused, conversation_id),
        queue_exhausted: MapSet.delete(state.queue_exhausted, conversation_id),
        queue_unsaved: MapSet.delete(state.queue_unsaved, conversation_id)
    }
    |> stop_deleted_shell(conversation_id)
  end

  # pass 89a (B9, E29): a `!cmd` of a deleted conversation could save its
  # output nowhere, and only its own conversation shows or stops a command,
  # so it would hold this session's one command slot, unseen and unstoppable,
  # until it ended by itself. It stops with its conversation instead, as the
  # dispatcher's delete stops the conversation's runs.
  defp stop_deleted_shell(%{shell: %{conversation_id: id, task: task}} = state, id) do
    ShellEscape.stop(state.task_supervisor, task)
    %{state | shell: nil}
  end

  defp stop_deleted_shell(state, _conversation_id), do: state

  # pass 89a (E29): the dispatcher deleted the shown conversation and named
  # one another session holds (or answered an error after the delete). The
  # deletion cannot be undone, so this session never stays on the deleted
  # row: it moves to a replacement (`replacement/2`) and says why, or, with
  # none, it ends in words (`strand/2`).
  defp switch_from_deleted(state, id, old, target) do
    case deleted_target(state, old, target) do
      {:ok, to, kind} ->
        # The one notice of this title that names another conversation: the screen
        # follows the service there, as after any `/delete`, and says why (a
        # `navigate` answer has no words on the wire).
        words = deleted_words(state, kind, target, @deleted_moved)
        {accepted(id, [to], notice("Conversation", words)), move_off_deleted(state, old, to)}

      :none ->
        {refuse(id, {:busy, @deleted_closing}, "", "dispatch"), strand(state, old)}
    end
  end

  # pass 89a (E29): where a session whose shown conversation `old` was
  # deleted goes: `target` (the dispatcher's pick, nil when it answered
  # none) when it can hold it (`:target`), else a replacement (`:new` or
  # `:free`), taken; `:none` when there is none. Never back to `old`.
  defp deleted_target(state, old, target) do
    if is_binary(target) and target != old and claim_switch(state, target) == :ok,
      do: {:ok, target, :target},
      else: replacement(state, old)
  end

  defp move_off_deleted(state, old, to),
    do: state |> switch_conversation(to) |> forget_deleted(old)

  # The words of a move off a deleted conversation: why it is not the
  # dispatcher's pick when another session holds that one, or the /sessions page
  # is deleting it, else `default`.
  defp deleted_words(state, kind, target, _default)
       when kind in [:new, :free] and is_binary(target) do
    if being_deleted?(state, target),
      do: @deleted_next_too,
      else: Map.fetch!(@deleted_words, kind)
  end

  defp deleted_words(_state, _kind, _target, default), do: default

  # A running `conversations.act` deletes it, or is about to.
  defp being_deleted?(state, id),
    do: Enum.any?(state.jobs, fn {_ref, job} -> id in job.deleting end)

  # A new conversation of the project, which no other session can hold yet
  # (a few tries: another session may take a new row it has just listed);
  # when none can be created, the newest one of the project it can hold
  # (`claimable/3`, a bounded keyset scan).
  @replacement_tries 3

  defp replacement(state, old, tries \\ @replacement_tries)

  defp replacement(state, old, 0) do
    case claimable(state, old, nil) do
      nil -> :none
      found -> {:ok, found, :free}
    end
  end

  defp replacement(state, old, tries) do
    case create_conversation(state.opts[:project_id]) do
      {:ok, %{id: fresh}} ->
        if claim_switch(state, fresh) == :ok,
          do: {:ok, fresh, :new},
          else: replacement(state, old, tries - 1)

      _failed ->
        replacement(state, old, 0)
    end
  end

  # A database that refuses the write raises here; that is a failed create.
  defp create_conversation(project_id) do
    Conversations.create(project_id)
  rescue
    error ->
      Logger.warning("persisted backend: no conversation could be created (#{error_kind(error)})")
      {:error, :create_failed}
  end

  defp error_kind(%{__struct__: module}), do: inspect(module)

  # pass 89a (E29): nothing to move to. The session lets the deleted row go,
  # says why on its watches (a client hears it even if the command's answer
  # is lost with the connection), and ends once this callback has answered
  # (`stranded`, read by `admit_request/5` and `continue/1`), before
  # anything could project the deleted row.
  defp strand(state, old) do
    Logger.warning(
      "persisted backend: the conversation shown was deleted and no other could be opened; " <>
        "the session ends"
    )

    %{
      toast(forget_deleted(state, old), "error", "Conversation", @deleted_closing, nil)
      | stranded: true
    }
  end

  # A callback's end: a stranded session (`strand/2`) stops here.
  defp continue(%{stranded: true} = state), do: {:stop, {:shutdown, :conversation_deleted}, state}
  defp continue(state), do: {:noreply, state}

  @claimable_page 50
  @claimable_pages 4

  defp claimable(state, old, cursor, pages \\ @claimable_pages)
  defp claimable(_state, _old, _cursor, 0), do: nil

  # The first that `claim_switch/2` takes (outside serve, the newest).
  defp claimable(state, old, cursor, pages) do
    case PersistedProjection.conversations(state.opts[:project_id], cursor, @claimable_page) do
      {:ok, rows, more?} ->
        case Enum.find(rows, &(&1.id != old and claim_switch(state, &1.id) == :ok)) do
          %{id: found} -> found
          nil when more? and rows != [] -> claimable(state, old, List.last(rows).id, pages - 1)
          nil -> nil
        end

      {:error, _} ->
        nil
    end
  rescue
    error ->
      Logger.warning("persisted backend: no conversation could be listed (#{error_kind(error)})")
      nil
  end

  # pass 89a (B9): whether the running `!cmd` was typed in `conversation_id`.
  defp shell_in?(%{shell: %{conversation_id: id}}, id), do: true
  defp shell_in?(_state, _conversation_id), do: false

  # pass 89a: a serve backend drains only a conversation it holds.
  defp drains?(state, conversation_id),
    do: not claims?(state) or Claim.holder(conversation_id) == self()

  # pass 89a: what `retirable?/2` and `handoff?/3` read from this process's
  # memory (`:retire_facts`, `{:handoff_facts, id}`). A1: a command a job
  # answers is owned from its admission (the job, which carries its settle)
  # until its ledger row is written (`ledger_settles`); a stop meanwhile
  # would cut the write short and the row would replay as an unknown outcome.
  # Read jobs settle nothing, so they keep nothing. Gate C (F38): so is a
  # journal hand-over under way (`queue_journals`), whatever became of its
  # entry: it stores one prompt per commit and removes the journal only
  # after the last, so a stop meanwhile (`terminate/2`'s short join) would
  # leave the journal whole and the next start would store its stored
  # prompts again.
  defp retire_facts(state) do
    owned? =
      state.shell != nil or map_size(state.settings_jobs) > 0 or
        SettingsTasks.running_count(state.settings_tasks) > 0 or
        map_size(state.ledger_settles) > 0 or settling_job?(state.jobs) or
        map_size(state.queue_journals) > 0

    shown = state.opts[:conversation_id]
    queues = Map.keys(state.queues.entries)
    # Phase gate A (K0): the shown conversation's queue waits for a user: an
    # idle paused entry (nothing held, no timer, no turn watched), or no
    # entry once its retry budget was used up. Every other entry is work.
    paused? = idle_paused?(state, shown)

    exhausted? =
      MapSet.member?(state.queue_exhausted, shown) and
        QueueState.entry(state.queues, shown) == nil

    working = if paused?, do: List.delete(queues, shown), else: queues

    # Gate C (E30, GA3-L1, S2): a prompt held in memory (its start and its
    # put-back failed) is the only copy until a put-back stores it, whether
    # or not a hand-over already failed for it (`queue_unsaved`).
    held? = Enum.any?(state.queues.entries, fn {_id, entry} -> QueueState.held(entry) != [] end)

    %{
      conversation_id: shown,
      busy?: owned? or working != [],
      owned?: owned?,
      retained?: held? or MapSet.size(state.queue_unsaved) > 0,
      queues: queues,
      stuck?: paused? or exhausted?
    }
  end

  defp settling_job?(jobs), do: Enum.any?(jobs, fn {_ref, job} -> is_function(job.settle, 2) end)

  # `handoff?/3`'s facts, with whether this process holds the conversation's
  # claim now, read inside its callback: a switch that took the claim and let
  # it go again (an own policy's queued refusal) has finished by then.
  defp handoff_facts(state, conversation_id) do
    holds? = claims?(state) and Claim.holder(conversation_id) == self()

    Map.merge(retire_facts(state), %{
      holds?: holds?,
      shows?: state.opts[:conversation_id] == conversation_id,
      approval_mode: state.opts[:approval_mode],
      profile_ref: state.opts[:profile_ref],
      extra_read_roots: state.extra_read_roots,
      root: state.opts[:project_root]
    })
  end

  # Gate C round 3 (E30): the stop the fence was set for did not happen (its
  # call gave up, or a later try found work): the drains go on. A drain step
  # the fence skipped left its entry with no timer or monitor to wake it, and
  # a `{:queue_stored, id}` it skipped left none: each entry, and the shown
  # conversation, drains again (a step not due yet, such as an armed retry,
  # ignores the message).
  defp unfence(%{fence: nil} = state), do: state

  defp unfence(state) do
    for {conversation_id, entry} <- state.queues.entries,
        do: send(self(), {:drain_queue, conversation_id, entry.generation})

    send(self(), {:drain_queue, state.opts[:conversation_id]})
    %{state | fence: nil}
  end

  defp idle_paused?(state, conversation_id) do
    MapSet.member?(state.queue_paused, conversation_id) and
      match?(
        %{held: [], timer: nil, journal: nil, monitors: monitors} when map_size(monitors) == 0,
        QueueState.entry(state.queues, conversation_id)
      )
  end

  # pass 89a: a serve backend pops nothing of a conversation while a journal
  # of it waits to be stored (a switch away whose put-back met a busy
  # database): those prompts were ahead of the stored ones (F101). It hands
  # the journal over first and tries again later if it is still there.
  #
  # Gate C (F38): the hand-over takes the conversation's journal lock, writes
  # the file and stores the prompts, so it runs as owned work (a task under
  # the backend's task supervisor), never in this callback: the backend still
  # answers `quiesce/2` meanwhile. Its entry waits on it (`journal:`, no
  # other drain step runs), and its result re-enters the drain of the same
  # generation (`journal_done/2`).
  defp start_journal(state, conversation_id, generation) do
    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        QueueRecovery.hand_over(conversation_id, [])
      end)

    %{
      state
      | queues: QueueState.put_journal(state.queues, conversation_id, task.ref),
        queue_journals:
          Map.put(state.queue_journals, task.ref, {conversation_id, generation, task})
    }
  end

  # The journal task ended (its answer, or its exit): a journal still waiting
  # is tried again later; otherwise the drain goes on, unless the serve is
  # closing. An entry gone or replaced meanwhile keeps nothing of it.
  defp journal_done(state, ref) do
    {{conversation_id, generation, _task}, journals} = Map.pop(state.queue_journals, ref)
    state = %{state | queue_journals: journals}

    case QueueState.entry(state.queues, conversation_id) do
      %{generation: ^generation, journal: ^ref} ->
        state = %{state | queues: QueueState.put_journal(state.queues, conversation_id, nil)}

        cond do
          closing?(state) ->
            state

          journal_waits?(state, conversation_id) ->
            retry_queue(state, conversation_id, generation)

          true ->
            drain_queue(state, conversation_id, generation)
        end

      _other ->
        state
    end
  end

  # pass 89a (F38): at `terminate/2` a journal task gets a short join, then
  # stops with its owner. A hand-over cut short is the journal's crash case
  # (`QueueRecovery`): the next start stores what is still on disk, so a
  # prompt it had stored already is stored again (at-least-once). A handoff
  # or a retirement never stops a backend with one in flight or due
  # (`handoff?/3`, `retirable?/2`); only the serve's close or a crash can.
  @queue_journal_join_ms 1_000

  defp join_queue_journals(%{queue_journals: journals}) when map_size(journals) == 0, do: :ok

  defp join_queue_journals(%{queue_journals: journals}) do
    journals
    |> Enum.map(fn {_ref, {_id, _generation, task}} -> task end)
    |> Task.yield_many(@queue_journal_join_ms)
    |> Enum.each(fn
      {task, nil} -> Task.shutdown(task, :brutal_kill)
      _done -> :ok
    end)
  end

  # pass 89a (T8-F1, gate C F38): closing, by this backend's own `quiesce/2`
  # answer or by the sessions table's flag. The flag is read again at every
  # drain step: a drain still inside a slow step (a pop that waited on the
  # database) when the serve's close set the flag sees it before it starts
  # anything, though the `:quiesce` call itself waits in the mailbox.
  # Gate C round 3 (E30): so does a stop the sessions table decided
  # (`fence_stop/3`).
  defp closing?(%{closing: true}), do: true
  defp closing?(%{fence: fence}) when is_reference(fence), do: true
  defp closing?(state), do: serve_closing?(state.opts[:serve_closing])

  # Gate C round 3 (T8-F1): the serve's own close only (not a stop fence):
  # a request that would launch a run is refused from then on.
  defp serve_closed?(%{closing: true}), do: true
  defp serve_closed?(state), do: serve_closing?(state.opts[:serve_closing])

  @impl true
  def init(opts) do
    with true <- Enum.all?([:project_id, :conversation_id, :source_epoch], &uuid?(opts[&1])),
         %{project_id: project_id} = conversation <- Conversations.get(opts[:conversation_id]),
         true <- project_id == opts[:project_id],
         # cli020 B23 + F8: `ncode -p --approval <mode>` (trusted launcher input).
         true <- opts[:approval_mode] in [nil, "read_only", "auto", "full_access"],
         %{root_path: project_root} <- Projects.get!(project_id),
         {:ok, root} <- SwarmCode.Domain.Tools.Path.real_path(opts[:project_root]),
         {:ok, ^root} <- SwarmCode.Domain.Tools.Path.real_path(project_root),
         true <- File.dir?(root),
         :ok <- claim(opts) do
      :ok = CommandLedger.ensure!()
      # Review 1019 RC-3: prompts a stopped backend held and could not store are stored now.
      :ok = QueueRecovery.restore()
      # pass71 S2: `terminate/2` must run on a supervisor shutdown so it can
      # kill the running jobs and settle their callers.
      Process.flag(:trap_exit, true)

      staged_attachments =
        CommandLedger.staged_attachments(opts[:project_id], opts[:conversation_id])

      Events.subscribe(opts[:conversation_id])
      Events.ui_subscribe()
      # pass76: a run of any conversation changing status moves the
      # `elsewhere` fact (live runs and waits of the other conversations).
      Conversations.subscribe_runs()
      # cli021 C2: the side panel's vitals, measured only while a shell watch
      # exists (`sync_vitals/1`); it stops with this process.
      {:ok, vitals} =
        Vitals.start_link(
          subscriber: self(),
          conversation_id: opts[:conversation_id],
          task_supervisor: Keyword.get(opts, :task_supervisor, SwarmCode.Domain.TaskSupervisor)
        )

      # pass70 C5 (arch F10): what happens outside this conversation.
      SwarmCode.Domain.PubSub.subscribe(SwarmCode.Domain.PubSub, "notifications")
      SwarmCode.Domain.MCP.subscribe()
      :ok = SwarmCode.Domain.LLM.subscribe_rate_limits()
      # pass74 S1-10 (§3.3.9): what the settings layer shows changes here.
      SwarmCode.Domain.Settings.subscribe()
      SwarmCode.Domain.Providers.subscribe()
      SwarmCode.Domain.Search.subscribe()
      Projects.subscribe()
      SwarmCode.Domain.Storage.subscribe()
      # pass74 S1-10 (M3): cleanups keep back the conversation shown here.
      SwarmCode.Domain.UIState.opened(opts[:conversation_id])
      ledger_started_at = DateTime.utc_now()
      ledger_prune_ms = ledger_prune_ms(opts)

      state = %__MODULE__{
        opts: Keyword.put(opts, :project_root, root),
        # The realized root and the roots as configured: checkpoint paths are
        # recorded under whichever form the engine resolved against.
        roots: Enum.uniq([root, opts[:project_root], project_root]),
        runs: %{},
        copied: [],
        order: [],
        watches: %{},
        requests: %{},
        request_order: :queue.new(),
        revision: 0,
        metadata: nil,
        research_ids: [],
        attachment_ids: staged_attachments,
        # pass 77 C-FEAT-12: extra read-only folders of this session (`--add-dir`,
        # `/add-dir`): real paths, in memory only, passed to every chat turn.
        extra_read_roots: validate_roots(List.wrap(opts[:extra_read_roots]), root),
        # cli020 C2: a staged image's file was gone at this send.
        staged_removed: false,
        refresh_pending: false,
        # pass71 S6: what the armed refresh has to do — a full reload, or only
        # the runs and nodes a streaming tick touched — the inputs of the last
        # projection (the rows the targeted refetch replaces), and how many
        # projections of each kind ran.
        full_pending: false,
        partial: nil,
        inputs: nil,
        projections: %{full: 0, partial: 0},
        repo_monitor: Process.monitor(Process.whereis(Repo)),
        streams: %{},
        changes: %{},
        verdicts: %{},
        # pass70 C5: the waits already told about (so a toast fires once per
        # new wait elsewhere), the providers' last rate-limit windows, and the
        # MCP servers that failed (so their recovery is told too).
        waiting_seen: MapSet.new(Questions.list(), & &1.conversation_id),
        # pass70 D3: the first-run onboarding sentence the launcher passes in,
        # told once as a toast when the shell watch is ready.
        first_run_notice: first_run_notice(opts[:first_run_notice]),
        rate_limits: %{},
        mcp_failed: MapSet.new(),
        # pass70 C6: an agent's model is a virtual node field the RunServer
        # broadcasts and never stores; kept for the agents projected. And what
        # the projected runs left running in the background.
        agent_models: %{},
        # pass75: the Summarizer's per-agent status lines (AgentStatus).
        agent_status: %AgentStatus{},
        # Whether this session's client draws them (`agent_lines/2`): the full
        # screen does; `-p`, `--plain` and `ncode acp` have no panel.
        agent_lines: opts[:agent_lines] != false,
        # Runs in frames: `%{op_id => text}`, the whole sentences an open model
        # call wrote last (`hold_live_text/2`); its row has them once it ended.
        live_text: %{},
        background: %{},
        background_tick: nil,
        # cli020 C10: the last exit seen per backgrounded run_command item
        # (the book forgets a finished survivor after five minutes).
        background_exits: %{},
        # pass70 C8: unified diffs being paged, and what each finished run
        # changed per file (line counts, created/modified/deleted).
        diff_cache: %{},
        diff_order: [],
        change_facts: %{},
        # pass71 S2: finished-run checkpoints still without facts, the job
        # computing some of them, and the ones whose diff failed (not retried).
        facts_missing: [],
        facts_job: nil,
        # C-FEAT-1/8: the project's custom commands and workflows, listed by one
        # owned task at launch for the terminal's `/` popup and /help.
        slash_extras: %{task: nil, items: nil, pending: false, timer: nil},
        facts_failed: MapSet.new(),
        file_index: nil,
        # Queue ownership follows the conversation, not the selected view.
        queues: QueueState.new(),
        # cli020 C1 (bugs-17): conversations whose queue a stop the user asked
        # for paused; `queue.resume` (or the next turn the user starts) lifts it.
        queue_paused: MapSet.new(),
        # pass 89a (T8-F1): `ncode serve` is closing (`quiesce/2`): no queue
        # drain pops or starts anything from here on; the stored queue stays
        # in the database and held prompts go to `terminate/2`'s hand-over.
        # Round 2: a backend the sessions table starts after its `quiesce/2`
        # set the flag (`serve_closing:`) starts closing.
        closing: serve_closing?(opts[:serve_closing]),
        # pass 89a (gate C round 3, E30): the sessions table decided to stop
        # this backend (`fence_stop/3`): from then on no queue drain pops or
        # starts anything, so nothing is held in memory that the stop would
        # leave to `terminate/2`. The reference of the call that set it
        # (`{:unfence, ref}` lifts it when that call gave up), else nil.
        fence: nil,
        # pass 89a (E29): the conversation shown was deleted and no other
        # could be opened (`strand/2`): the callback that set it ends this
        # process once it has answered.
        stranded: false,
        # pass 89a (phase gate A, K0): conversations whose queue used up its
        # retry budget and was let go with prompts still stored; a new drain
        # (`activate_queue/2`) clears the mark.
        queue_exhausted: MapSet.new(),
        queue_unsaved: MapSet.new(),
        # pass 89a (F38): the owned tasks storing a conversation's journal for
        # its drain (`start_journal/3`), task ref => {conversation id,
        # generation, task}; joined, then stopped, at `terminate/2`.
        queue_journals: %{},
        # cli020 C4 (bugs-6): whether the ncode app is open on this database
        # (`DesktopWatch` tells; the launcher refused to start while it was).
        desktop_running: false,
        # cli021 C2: the vitals process (model speeds and memory of the shown
        # conversation).
        vitals: vitals,
        # pass76: the `elsewhere` facts last sent on the shell watch and the
        # timer (`:erlang.start_timer` ref) that recomputes them.
        elsewhere: nil,
        elsewhere_timer: nil,
        # The next time a busy run is asked for a call that was never shown.
        waiting_timer: nil,
        # Runs in frames: the project's deep researches as the shell watch was
        # last told them, the task reading them, the timer of the next read and
        # when the last one began. Those that ended before `since` are not news.
        researches: %{
          facts: [],
          since: ledger_started_at,
          task: nil,
          timer: nil,
          read_at: nil,
          again?: false
        },
        # cli020 C3 (bugs-19): the ledger prune this backend started (owned
        # work under the job supervisor, never the init callback itself),
        # pass76: and the timer (`:erlang.start_timer` ref) of the next one.
        # cli020 C14: the clipboard image slots this session opened.
        clipboard_slots: %{},
        # cli020 C15: the running `!` command (one per conversation) and the
        # projected shell items (`id => body`, newest 50).
        shell: nil,
        shells: %{},
        # cli020 C22: the project's Git branch and changed-path count, read by
        # one owned task at a time (2 s bound).
        git: %{
          branch: nil,
          dirty: nil,
          task: nil,
          timer: nil,
          due: nil,
          last_at: nil,
          pending: false
        },
        ledger_prune:
          start_ledger_prune(
            Keyword.get(opts, :task_supervisor, SwarmCode.Domain.TaskSupervisor),
            ledger_started_at,
            :start
          ),
        ledger_started_at: ledger_started_at,
        ledger_prune_ms: ledger_prune_ms,
        ledger_timer: ledger_timer(ledger_prune_ms),
        # pass 89a (A1): the ledger rows of commands answered by a job, being
        # written by owned work (task ref => task), never in a callback.
        ledger_settles: %{},
        # pass71 S2: running read jobs (task ref => job), where they run, and
        # the functions that do the slow work (tests inject blocking fakes).
        jobs: %{},
        task_supervisor: Keyword.get(opts, :task_supervisor, SwarmCode.Domain.TaskSupervisor),
        work: work(opts[:work]),
        # pass74 S1-9/S1-10 (§3.3.8, §3.3.10): settings jobs (their own pool
        # of 4), the tasks this session started with their result cache, the
        # settings revision and the cache-hygiene marks the last values read.
        settings_jobs: %{},
        settings_tasks:
          SettingsTasks.new(self(),
            supervisor: Keyword.get(opts, :task_supervisor, SwarmCode.Domain.TaskSupervisor)
          ),
        settings_revision: 0,
        settings_seen: nil,
        # pass74 S1-10 (§3.3.9): the sections touched since the last
        # `settings_update`, its 100 ms timer, when a settings command of this
        # session last completed, and the session values last projected.
        settings_pending: [],
        settings_timer: nil,
        settings_own_at: nil,
        settings_session: SettingsDeltas.session_values(conversation),
        # orbit S4/S5: Home's month spend cached for 10 s (`{monotonic ms,
        # month}`), the revision of the last `home_stale` push and the timer
        # that debounces the next one (500 ms, owned by this process).
        home_month: nil,
        home_revision: 0,
        home_timer: nil,
        # orbit int (DAEMON-F3): `%{monitor ref => {run id, pid}}` of the live
        # runs the last overview listed (at most 64).
        home_monitors: %{},
        # pass 89a (E31): the runs this backend started (newest first, at most
        # @started_runs): a session with its own `--approval` adds only to those.
        started_runs: [],
        # pass 89a (E36): the automatic compactions a send of this backend
        # started, each with the user message the engine stored for the turn it
        # chained onto it and, once that turn exists, its run (newest first, at
        # most @chain_links).
        chain_links: [],
        # pass 89a gate C (GCS2): the images an `ncode -p` (`"queue" => false`)
        # staged with its `--image` `/attach`es for its own prompt, and only
        # those (an id staged before is the screen's draft): what is left of
        # them once that prompt is answered or refused is unstaged. Gate C-1:
        # each as `{conversation id, attachment id}`, the conversation it was
        # staged in, so a prompt that switches conversation (`/new`, `/clear`,
        # `/resume <id>`) leaves nothing staged in the one it left.
        one_shot_staged: [],
        # pass 89a gate C (GCS2, round 2): the connections that ever watched
        # here, each with one monitor of its own (a watch's monitor goes with
        # its unwatch, which a closing connection sends first), until they end.
        clients: %{}
      }

      # cli020 C1 (bugs-7): a prompt queued before a restart drains now (after
      # init returns, from the mailbox).
      send(self(), {:drain_queue, opts[:conversation_id]})
      send(self(), {:git_facts, :start})
      send(self(), {:slash_extras, :start})
      {:ok, reload(state)}
    else
      # pass 89a: the conversation is held by another serve backend.
      {:error, why} when why in [:busy, :queued] ->
        {:stop, {:conversation_busy, why}}

      # The refusal is the shape of the failed check (`false`, `nil`, a tagged
      # error): never the opts, which may hold prompts or paths.
      other ->
        Logger.error("persisted backend: init refused: " <> inspect(other, limit: 20))
        :ignore
    end
  rescue
    e ->
      Logger.error(
        "persisted backend: init failed\n" <> CrashReport.format(:error, e, __STACKTRACE__)
      )

      :ignore
  end

  @impl true
  # pass 89a (T8-F1): see `quiesce/2`.
  def handle_call(:quiesce, _from, state), do: {:reply, :ok, %{state | closing: true}}

  # Whether a status line of the run's agents has somebody to see it (`start_summary/4`).
  def handle_call({:lines_seen, run_id}, _from, state),
    do: {:reply, lines_seen?(state, run_id), state}

  # pass 89a: what `retirable?/2` needs from this process's memory.
  # Any queue entry (a drain of this or a conversation switched away from, a
  # held prompt among them), a running `!cmd`, a settings job, a settings
  # task (which `terminate/2` would stop, non-cancellable ones too), or a
  # command whose job or ledger write has not settled (A1) keeps it.
  def handle_call(:retire_facts, _from, state), do: {:reply, retire_facts(state), state}

  # pass 89a: `handoff?/3`'s facts, with whether this process holds the
  # conversation's claim now, read inside this callback: a switch that took
  # the claim and let it go again (an own policy's queued refusal) has
  # finished by the time this runs.
  def handle_call({:handoff_facts, conversation_id}, _from, state)
      when is_binary(conversation_id),
      do: {:reply, handoff_facts(state, conversation_id), state}

  # Gate C round 3 (E30): see `fence_stop/3`. A stop tried again finds its
  # fence set and sets it again; one that is no longer clear is kept, and a
  # fence an earlier try set is lifted (`unfence/1`).
  def handle_call({:fence_stop, kind, ref}, _from, state) when is_reference(ref) do
    if stop_clear?(state, kind),
      do: {:reply, :ok, %{state | fence: ref}},
      else: {:reply, :kept, unfence(state)}
  end

  def handle_call({:service_request, id, scope, request}, from, state) do
    with {:ok, _} <- ServiceRequest.encode(request, scope),
         true <- member?(state, scope),
         true <- allowed_profile_request?(state.opts[:managed], request) do
      admit_request(id, scope, request, from, state)
    else
      _ ->
        response =
          if Map.get(request, :operation) in @reads,
            do: wire_error(:not_allowed),
            else: reject(id, :not_allowed)

        {:reply, response, state}
    end
  end

  def handle_call({:service_watch, connection, _id, scope, request}, _, state) do
    key = {connection, request.params["watch_ref"]}

    with {:ok, _} <- ServiceRequest.encode(request, scope),
         true <- is_pid(connection) and member?(state, scope),
         false <- Map.has_key?(state.watches, key),
         true <- map_size(state.watches) < 128,
         state <- refresh(state),
         state <- baseline_elsewhere(state, request.params["slot"]),
         {:ok, kind, body} <- snapshot(request.params, scope, nil, state) do
      entry = %{
        scope: scope,
        slot: request.params["slot"],
        ready: false,
        sequence: 0,
        acked: 0,
        queue: :queue.new(),
        bytes: 0,
        monitor: Process.monitor(connection)
      }

      # pass72 F: the snapshot's own revision is the one its `watch_ready`
      # names. The body comes from a page projection whose revision can trail
      # the live one (broadcasts bump it); the client rejects the pair when they
      # differ, and a rewatch mid-run (a resync after overflow) closed the
      # session on "the daemon connection closed". Later deltas never name a
      # revision below the snapshot's.
      revision =
        case body do
          %{"revision" => revision} when is_integer(revision) -> revision
          _ -> state.revision
        end

      state = %{state | revision: max(state.revision, revision)}

      state =
        state
        |> put_in([Access.key(:watches), key], entry)
        |> sync_vitals()
        |> track_client(connection)
        |> summarize_agents()

      state = if entry.slot == "shell", do: read_researches(state), else: state
      {:reply, {:watch, 0, revision, kind, body}, state}
    else
      _ -> {:reply, wire_error(:invalid_request), state}
    end
  end

  @impl true
  def handle_info({:service_ready, connection, ref}, state) do
    key = {connection, ref}

    case state.watches[key] do
      nil ->
        {:noreply, state}

      entry ->
        state = flush(put_in(state.watches[key], %{entry | ready: true}), key)
        {:noreply, state |> first_run_toast(entry.slot) |> moved_toast(entry.slot)}
    end
  end

  def handle_info({:service_credit, connection, ref, sequence}, state) do
    key = {connection, ref}

    case state.watches[key] do
      %{sequence: sent, acked: acked} = entry
      when is_integer(sequence) and sequence > acked and sequence <= sent ->
        {:noreply, flush(put_in(state.watches[key], %{entry | acked: sequence}), key)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:service_unwatch, connection, ref}, state),
    do: {:noreply, unwatch(state, {connection, ref})}

  # The call had to wait, and when its turn came nobody saw the line any more:
  # it did not go out. Whoever watches by now gets it.
  def handle_info(
        {ref, {:agent_summary, {run_id, agent_id}, _seq, {:error, :unseen}}},
        %{agent_status: %{refs: refs}} = state
      )
      when is_reference(ref) and is_map_key(refs, ref) do
    Process.demonitor(ref, [:flush])
    status = AgentStatus.withdraw(state.agent_status, ref, agent_id, run_id)
    {:noreply, summarize_due(%{state | agent_status: status}, agent_id)}
  end

  # pass75: a status line's outcome re-projects only its agent; a crashed
  # call frees the agent; a timer (debounce or quiet) re-runs the decision.
  def handle_info(
        {ref, {:agent_summary, {_run_id, agent_id}, seq, outcome}},
        %{agent_status: %{refs: refs}} = state
      )
      when is_reference(ref) and is_map_key(refs, ref) do
    Process.demonitor(ref, [:flush])

    case AgentStatus.settle(state.agent_status, ref, agent_id, seq, outcome) do
      {:changed, status} ->
        {:noreply, schedule_partial(%{state | agent_status: status}, [], [agent_id])}

      {:unchanged, status} ->
        {:noreply, %{state | agent_status: status}}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{agent_status: %{refs: refs}} = state)
      when is_map_key(refs, ref) do
    {_agent_id, status} = AgentStatus.down(state.agent_status, ref)
    {:noreply, %{state | agent_status: status}}
  end

  # The next client of this session (`agent_lines/2`).
  def handle_info({:agent_lines, drawn?}, state) when is_boolean(drawn?),
    do: {:noreply, summarize_agents(%{state | agent_lines: drawn?})}

  # The timer message names its own ref: a replaced or cancelled timer that
  # still delivers is not the agent's timer and is ignored.
  def handle_info({:timeout, ref, {:agent_status_due, agent_id}}, state) do
    case state.agent_status.timers do
      %{^agent_id => ^ref} ->
        state = %{state | agent_status: AgentStatus.clear_timer(state.agent_status, agent_id)}
        {:noreply, summarize_due(state, agent_id)}

      _stale ->
        {:noreply, state}
    end
  end

  # pass74 S1-10 (§3.3.10): a settings job's answer, crash and timer.
  def handle_info({ref, answer}, %{settings_jobs: jobs} = state)
      when is_reference(ref) and is_map_key(jobs, ref) do
    Process.demonitor(ref, [:flush])
    job = jobs[ref]
    Process.cancel_timer(job.timer)
    {response, next} = job.finish.(answer, %{state | settings_jobs: Map.delete(jobs, ref)})
    GenServer.reply(job.from, response)
    {:noreply, next}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{settings_jobs: jobs} = state)
      when is_map_key(jobs, ref),
      do: {:noreply, settle_settings_job(state, ref, false)}

  def handle_info({:settings_job_timeout, ref}, %{settings_jobs: jobs} = state)
      when is_map_key(jobs, ref),
      do: {:noreply, settle_settings_job(state, ref, true)}

  # pass74 S1-9 (§3.3.8): the settings tasks' own messages.
  def handle_info({ref, _} = message, %{settings_tasks: %{refs: refs}} = state)
      when is_reference(ref) and is_map_key(refs, ref),
      do: {:noreply, settings_task_message(state, message)}

  def handle_info(
        {:DOWN, ref, :process, _, _} = message,
        %{settings_tasks: %{refs: refs}} = state
      )
      when is_map_key(refs, ref),
      do: {:noreply, settings_task_message(state, message)}

  def handle_info(message, state)
      when elem(message, 0) in [
             :settings_task_progress,
             :settings_task_emit,
             :settings_task_timeout,
             :settings_task_purge
           ],
      do: {:noreply, settings_task_message(state, message)}

  def handle_info({:DOWN, monitor, :process, _, _}, %{repo_monitor: monitor} = state),
    do: {:stop, :admitted_repo_lost, state}

  # cli020 C4 (bugs-6): the ncode app opened or quit on the same database. The
  # shell watch hears it as a `desktop_running` delta; the workspace metadata
  # carries it too.
  def handle_info({:desktop_running, running}, state) when is_boolean(running) do
    if running == state.desktop_running do
      {:noreply, state}
    else
      state = %{state | desktop_running: running, revision: state.revision + 1}

      state =
        broadcast(state, %{
          "kind" => "desktop_running",
          "entity_id" => nil,
          "run_id" => nil,
          "conversation_id" => nil,
          "channel" => nil,
          "attempt_id" => nil,
          "text" => nil,
          "body" => %{"running" => running},
          "sequence" => 0,
          "revision" => state.revision
        })

      {:noreply, refresh(state)}
    end
  end

  # cli021 C2: a reading of the vitals process, for the shell watch. One of a
  # conversation this session left behind is dropped.
  def handle_info({:vitals, %{"conversation_id" => id} = body}, state) do
    if id == state.opts[:conversation_id] do
      {:noreply,
       broadcast(state, %{
         "kind" => "vitals",
         "entity_id" => nil,
         "run_id" => nil,
         "conversation_id" => nil,
         "channel" => nil,
         "attempt_id" => nil,
         "text" => nil,
         "body" => body,
         "sequence" => 0,
         "revision" => state.revision
       })}
    else
      {:noreply, state}
    end
  end

  # cli020 C15: the `!` command ended; its message is the transcript row.
  def handle_info({ref, {output, exit}}, %{shell: %{task: %Task{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_shell(state, output, exit)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{shell: %{task: %Task{ref: ref}}} = state),
    do: {:noreply, finish_shell(state, "", "error")}

  # cli020 C22: Git facts are due (start, a run ended, files changed).
  def handle_info({:git_facts, reason}, state), do: {:noreply, git_facts(state, reason)}

  def handle_info({ref, {:git, branch, dirty}}, %{git: %{task: %Task{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, git_done(state, branch, dirty)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{git: %{task: %Task{ref: ref}}} = state),
    do: {:noreply, git_done(state, nil, nil)}

  # C-FEAT-1/8: the project's custom commands and workflows are listed (at
  # launch) by one owned task; a task that dies keeps the previous list.
  def handle_info({:slash_extras, _reason}, state), do: {:noreply, slash_extras_job(state)}

  def handle_info(
        {ref, {:slash_extras, items}},
        %{slash_extras: %{task: %Task{ref: ref}}} = state
      ) do
    Process.demonitor(ref, [:flush])
    {:noreply, slash_extras_done(state, items)}
  end

  def handle_info(
        {:DOWN, ref, :process, _, _},
        %{slash_extras: %{task: %Task{ref: ref}}} = state
      ),
      do: {:noreply, slash_extras_done(state, nil)}

  # Review 1019 RC-11: the listing is bounded like the Git facts are.
  def handle_info(
        {:slash_extras_timeout, ref},
        %{slash_extras: %{task: %Task{ref: ref} = task}} = state
      ) do
    Task.shutdown(task, :brutal_kill)
    {:noreply, slash_extras_done(state, nil)}
  end

  def handle_info({:slash_extras_timeout, _ref}, state), do: {:noreply, state}

  def handle_info({:git_timeout, ref}, %{git: %{task: %Task{ref: ref} = task}} = state) do
    Task.shutdown(task, :brutal_kill)
    {:noreply, git_done(state, nil, nil)}
  end

  def handle_info({:git_timeout, _ref}, state), do: {:noreply, state}

  # Runs in frames: the project's researches were read.
  def handle_info({ref, facts}, %{researches: %{task: %Task{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, researches_read(state, facts)}
  end

  # The read failed: what is held stays, and they are read again even when that
  # is nothing, since a research that runs already may send no event for long.
  def handle_info({:DOWN, ref, :process, _, _}, %{researches: %{task: %Task{ref: ref}}} = state) do
    researches = %{state.researches | task: nil, again?: false}
    {:noreply, read_researches(%{state | researches: researches})}
  end

  # cli020 C3: the ledger prune ended (its count is only logged).
  def handle_info({ref, pruned}, %{ledger_prune: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    if is_integer(pruned) and pruned > 0, do: Logger.info("cli ledger: pruned #{pruned} rows")
    {:noreply, %{state | ledger_prune: nil}}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{ledger_prune: %Task{ref: ref}} = state),
    do: {:noreply, %{state | ledger_prune: nil}}

  # pass 89a (A1): a command's ledger row was written (or the write ended).
  def handle_info({ref, _written}, %{ledger_settles: settles} = state)
      when is_reference(ref) and is_map_key(settles, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | ledger_settles: Map.delete(settles, ref)}}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{ledger_settles: settles} = state)
      when is_map_key(settles, ref),
      do: {:noreply, %{state | ledger_settles: Map.delete(settles, ref)}}

  # pass76: the timer names its own ref, so a cancelled one that still delivers
  # is stale. The next one is armed first: a failed pass is tried again later.
  def handle_info({:timeout, ref, :ledger_prune_due}, %{ledger_timer: ref} = state) do
    state = %{state | ledger_timer: ledger_timer(state.ledger_prune_ms)}
    {:noreply, ledger_prune_due(state)}
  end

  def handle_info({:timeout, _stale, :ledger_prune_due}, state), do: {:noreply, state}

  # pass71 F8: a retry of a queued prompt whose start was refused.
  def handle_info({:drain_queue, conversation_id}, state) do
    if conversation_id == state.opts[:conversation_id],
      do: {:noreply, activate_queue(state, conversation_id)},
      else: {:noreply, state}
  end

  # pass 89a (E29): a drain can pop a queued `/delete` that leaves this
  # session nowhere to go (`continue/1` ends it then).
  def handle_info({:drain_queue, conversation_id, generation}, state),
    do: continue(drain_queue(state, conversation_id, generation))

  def handle_info({:timeout, timer, {:queue_retry, conversation_id, generation}}, state) do
    case QueueState.entry(state.queues, conversation_id) do
      %{generation: ^generation, timer: ^timer} ->
        queues = QueueState.put_timer(state.queues, conversation_id, nil)
        continue(drain_queue(%{state | queues: queues}, conversation_id, generation))

      _ ->
        {:noreply, state}
    end
  end

  # pass 89a (F38): a drain's journal hand-over ended (`start_journal/3`).
  def handle_info({ref, _handed_over}, %{queue_journals: journals} = state)
      when is_reference(ref) and is_map_key(journals, ref) do
    Process.demonitor(ref, [:flush])
    continue(journal_done(state, ref))
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{queue_journals: journals} = state)
      when is_map_key(journals, ref),
      do: continue(journal_done(state, ref))

  # pass 89a (gate C, F115): another process (a restore at another backend's
  # start or at an open, a hand-over of a backend that lets the conversation
  # go) stored prompts of the conversation this backend holds and shows,
  # while its queue had no entry here: its drain takes them now, as at a
  # start, instead of leaving them stored until the next turn or restart. An
  # entry that exists drains (or waits paused) on its own.
  def handle_info({:queue_stored, conversation_id}, state) when is_binary(conversation_id) do
    if not closing?(state) and conversation_id == state.opts[:conversation_id] and
         QueueState.entry(state.queues, conversation_id) == nil and
         drains?(state, conversation_id),
       do: {:noreply, activate_queue(state, conversation_id)},
       else: {:noreply, state}
  end

  # pass 89a (gate C round 3, E30): a `fence_stop/3` call that gave up lifts
  # the fence its late answer set; any other reference is stale.
  def handle_info({:unfence, ref}, %{fence: ref} = state) when is_reference(ref),
    do: {:noreply, unfence(state)}

  def handle_info({:unfence, _stale}, state), do: {:noreply, state}

  # orbit int (DAEMON-F3): a live run Home listed is gone; Home hears about it.
  def handle_info({:DOWN, ref, :process, _, _}, %{home_monitors: monitors} = state)
      when is_map_key(monitors, ref),
      do: {:noreply, %{state | home_monitors: Map.delete(monitors, ref)} |> arm_home_stale()}

  # pass71 S2: a job crashed or was killed without answering.
  def handle_info({:DOWN, ref, :process, _, _}, %{jobs: jobs} = state)
      when is_map_key(jobs, ref),
      do: {:noreply, settle_job(state, ref, wire_error(:source_unavailable))}

  def handle_info({:DOWN, ref, :process, _, _}, %{facts_job: %{ref: ref, ids: ids}} = state),
    do: {:noreply, facts_done(state, Map.new(ids, &{&1, nil}))}

  # pass 89a gate C (GCS2, round 2): a connection that watched here ended.
  def handle_info({:DOWN, ref, :process, pid, _}, %{clients: clients} = state)
      when is_map_key(clients, pid) and :erlang.map_get(pid, clients) == ref,
      do: {:noreply, client_left(%{state | clients: Map.delete(clients, pid)})}

  def handle_info({:DOWN, monitor, :process, _, _}, state) do
    case QueueState.pop_monitor(state.queues, monitor) do
      {queues, {conversation_id, generation}} ->
        continue(drain_queue(%{state | queues: queues}, conversation_id, generation))

      {_, :stale} ->
        {:noreply,
         Enum.reduce(state.watches, state, fn {key, entry}, acc ->
           if entry.monitor == monitor, do: unwatch(acc, key), else: acc
         end)}
    end
  end

  # pass71 S2: the facts job of this conversation finished (a stale one was
  # cancelled and its reference forgotten, so its result falls through).
  def handle_info({ref, {conversation, results}}, %{facts_job: %{ref: ref}} = state)
      when is_map(results) do
    Process.demonitor(ref, [:flush])

    if conversation == state.opts[:conversation_id],
      do: {:noreply, facts_done(state, results)},
      else: {:noreply, %{state | facts_job: nil}}
  end

  # pass71 S2: a job's result, correlated by its task reference.
  def handle_info({ref, result}, %{jobs: jobs} = state)
      when is_reference(ref) and is_map_key(jobs, ref) do
    Process.demonitor(ref, [:flush])
    job = jobs[ref]
    {response, next} = job.finish.(result, %{state | jobs: Map.delete(jobs, ref)})
    cancel_job_timer(job)
    GenServer.reply(job.from, response)
    {:noreply, job_settled(job, response, next)}
  end

  def handle_info({:job_timeout, ref}, %{jobs: jobs} = state) when is_map_key(jobs, ref),
    do: {:noreply, cancel_job(state, ref, wire_error(:source_unavailable))}

  def handle_info({kind, message_id, text}, state)
      when kind in @stream_events and is_binary(message_id) and is_binary(text),
      do: {:noreply, on_stream(state, kind, message_id, text)}

  # pass71 S6: a streaming tick refetches only what it touched; anything
  # else (or a refresh nobody armed) reloads the whole projection.
  def handle_info(:refresh_projection, state) do
    cleared = %{state | refresh_pending: false, full_pending: false, partial: nil}

    next =
      if state.full_pending or state.partial == nil,
        do: reload(cleared),
        else: partial_reload(cleared, state.partial)

    {:noreply, publish_changes(state, next)}
  end

  # pass70 C5 (arch F10): the domain's own notices become toasts on the shell
  # watch. "Waiting" comes from `:waiting_changed` instead, which knows the
  # conversation.
  #
  # orbit int (lane S issue 6): a swarm, workflow or research run that finished
  # in any conversation (the notice is global) is also a Home trigger, so a
  # Home left open sees a background run end.
  #
  # pass 89a gate C-1 (B11 class): the notice names no project, and one
  # `ncode serve` runs the sessions of several. A serve backend toasts a run's
  # end from the typed `{:run_notice, …}` below instead; the notice still
  # moves Home, which lists every project.
  def handle_info({:notification, kind, message}, state) when is_binary(message) do
    case kind do
      :finished ->
        if elsewhere_project(state),
          do: {:noreply, arm_home_stale(state)},
          else:
            {:noreply, state |> toast("success", "Finished", message, nil) |> arm_home_stale()}

      :info ->
        {:noreply, toast(state, "info", "ncode", message, nil)}

      _waiting ->
        {:noreply, state}
    end
  end

  # pass 89a gate C-1 (B11 class): a run's end (`RunServer.notify_end/6`) is
  # toasted in a serve backend for its own project's runs only, in the words
  # of the engine's notice (`Elsewhere.finished_words/2`). Outside serve the
  # notice above toasts it, so this one says nothing.
  def handle_info(
        {:run_notice, %{run_id: run_id, conversation_id: conversation_id} = notice},
        state
      ) do
    with project_id when is_binary(project_id) <- elsewhere_project(state),
         {:ok, text} <- Elsewhere.finished_words(notice, project_id) do
      {:noreply, toast(state, "success", "Finished", text, run_id, conversation_id)}
    else
      _ -> {:noreply, state}
    end
  end

  # A paused workflow of any conversation came back by itself, or was given up
  # (`Daemon.WorkflowWatchdog`): in a serve backend told for its own project only.
  def handle_info({:workflow_notice, %{level: level, text: text} = notice}, state) do
    case Elsewhere.of_project([notice], elsewhere_project(state)) do
      [%{run_id: run_id, conversation_id: conversation_id}] ->
        {:noreply, toast(state, level, "ncode", text, run_id, conversation_id)}

      [] ->
        {:noreply, state}
    end
  end

  def handle_info({:toast, text}, state) when is_binary(text),
    do: {:noreply, toast(state, "info", "ncode", text, nil)}

  def handle_info({:waiting_changed}, state),
    do:
      {:noreply,
       state
       |> waiting_elsewhere()
       |> arm_elsewhere()
       |> arm_home_stale()
       |> schedule_refresh()}

  # pass76: any conversation's run changed status.
  # pass 77 C-ARCH-10: Home also hears it. `arm_home_stale/1` is a debounce, so
  # a burst is one push; the `home_monitors` stay for a run process that dies
  # without a status write.
  def handle_info({:run_status, _conversation_id, _status}, state),
    do: {:noreply, state |> arm_elsewhere() |> arm_home_stale()}

  # The timer names its own ref: a replaced one that still delivers is stale.
  def handle_info({:timeout, ref, :elsewhere_due}, %{elsewhere_timer: {ref, kind}} = state),
    do: {:noreply, publish_elsewhere(%{state | elsewhere_timer: nil}, kind)}

  def handle_info({:timeout, _stale, :elsewhere_due}, state), do: {:noreply, state}

  def handle_info({:timeout, ref, :waiting_due}, %{waiting_timer: ref} = state),
    do: {:noreply, schedule_refresh(%{state | waiting_timer: nil})}

  # Runs in frames: the next read of the project's researches is due.
  def handle_info({:timeout, ref, :researches_due}, %{researches: %{timer: ref}} = state),
    do: {:noreply, state |> put_in([Access.key(:researches), :timer], nil) |> read_researches()}

  def handle_info({:timeout, _stale, :researches_due}, state), do: {:noreply, state}

  # orbit S5: the debounce ended; Home's shell watch hears one `home_stale`
  # with the new revision (an invalidation: the client reads `home.overview`).
  def handle_info(:home_stale_due, state) do
    revision = state.home_revision + 1
    state = %{state | home_timer: nil, home_revision: revision}

    {:noreply,
     broadcast(state, %{
       "kind" => "home_stale",
       "entity_id" => nil,
       "run_id" => nil,
       "conversation_id" => nil,
       "channel" => nil,
       "attempt_id" => nil,
       "text" => nil,
       "body" => %{"revision" => revision},
       "sequence" => 0,
       "revision" => state.revision
     })}
  end

  # Runs of this conversation may be research or workflow runs; the library
  # itself is read on demand, so a changed workflow file needs no delta.
  # orbit int (lane S issue 6): the two run events are global (any
  # conversation's research or workflow run), so they are Home triggers too.
  # Runs in frames: a research of the project may be one of the frames.
  def handle_info({event}, state)
      when event in [:research_runs_changed, :workflow_runs_changed] do
    state = if event == :research_runs_changed, do: read_researches(state), else: state
    {:noreply, state |> arm_home_stale() |> schedule_refresh()}
  end

  def handle_info({:workflows_changed}, state), do: {:noreply, schedule_refresh(state)}

  def handle_info({:rate_limit, provider_id, snapshot}, state)
      when is_binary(provider_id) and is_map(snapshot),
      do: {:noreply, rate_limit(state, provider_id, snapshot)}

  def handle_info({:mcp_status, server_id, status} = message, state),
    do: {:noreply, state |> mcp_status(server_id, status) |> mark_settings(message)}

  # pass74 S1-10 (§3.3.9): a settings, provider, search, project or storage
  # change marks sections for one coalesced `settings_update`. The settings
  # row in `{:settings_updated, _}` is never bound (R19).
  def handle_info({:settings_updated, _}, state),
    do: {:noreply, mark_settings(state, {:settings_updated, nil})}

  # A renamed, pinned, archived or deleted session of any project says so with
  # `:projects_changed` alone: Home and the /sessions page of every terminal follow it.
  def handle_info({:projects_changed} = message, state),
    do: {:noreply, state |> mark_settings(message) |> arm_home_stale()}

  def handle_info({event} = message, state)
      when event in [
             :providers_changed,
             :search_providers_updated,
             :mcp_changed
           ],
      do: {:noreply, mark_settings(state, message)}

  def handle_info({event, _} = message, state) when event in [:storage_done, :storage_failed],
    do: {:noreply, mark_settings(state, message)}

  def handle_info({:storage_progress, _}, state), do: {:noreply, state}

  def handle_info({:conversation_updated, %{id: id} = conversation}, state)
      when is_binary(id) do
    state =
      if id == state.opts[:conversation_id] do
        {changed?, values} =
          SettingsDeltas.conversation_changed(state.settings_session, conversation)

        state = %{state | settings_session: values}
        if changed?, do: add_settings_sections(state, ["models_effort"]), else: state
      else
        state
      end

    {:noreply, schedule_refresh(state)}
  end

  def handle_info(:settings_update_flush, state) do
    now = System.monotonic_time(:millisecond)
    origin = if SettingsDeltas.own?(state.settings_own_at, now), do: "settings", else: "elsewhere"
    settings_revision = state.settings_revision + 1
    revision = state.revision + 1

    delta =
      SettingsDeltas.update_delta(revision, settings_revision, state.settings_pending, origin)

    state = %{
      state
      | settings_timer: nil,
        settings_pending: [],
        settings_revision: settings_revision,
        revision: revision
    }

    {:noreply, broadcast(state, delta)}
  end

  # pass71 S6 (C9): a streaming tick (`Node.patch_cols/0`: status while
  # running, progress, detail, tokens, cost, turn) and the run totals written
  # in the same flush refresh only the rows they name.
  @panel_op_keys MapSet.new([
                   :status,
                   :detail,
                   :title,
                   :started_at,
                   :finished_at,
                   "status",
                   "detail",
                   "title",
                   "started_at",
                   "finished_at"
                 ])

  def handle_info({:nodes_patch, run_id, patches}, state)
      when is_binary(run_id) and is_list(patches) do
    {ids, op_dirty} =
      Enum.reduce(patches, {[], []}, fn
        {id, cols}, {ids, dirty} when is_binary(id) and is_map(cols) ->
          if Enum.any?(Map.keys(cols), &MapSet.member?(@panel_op_keys, &1)),
            do: {[id | ids], [id | dirty]},
            else: {[id | ids], dirty}

        _, acc ->
          acc
      end)

    {:noreply, state |> hold_live_text(patches) |> schedule_partial([run_id], ids, op_dirty)}
  end

  # A token-only flush or a late label usage. The payload is cumulative, so
  # it only names the run: the partial reload reads the row's totals. A run
  # this service does not hold is admitted by its own created/full-snapshot path.
  def handle_info({:run_totals, run_id, totals}, state)
      when is_binary(run_id) and is_map(totals) do
    if Map.has_key?(state.runs, run_id),
      do: {:noreply, schedule_partial(state, [run_id], [])},
      else: {:noreply, state}
  end

  # Only a totals tick (the counters moved, nothing a card keys off did) is
  # partial; any other run update, or one that changed nothing we hold, is a
  # signal to reload everything.
  def handle_info({:run_updated, %{id: run_id} = run}, state) when is_binary(run_id) do
    if totals_tick?(run, state),
      do: {:noreply, schedule_partial(state, [run_id], [])},
      else: {:noreply, schedule_refresh(state)}
  end

  # pass70 C6: the models of the agents a run just registered or switched.
  def handle_info({:nodes_upsert, _run_id, nodes} = event, state) when is_list(nodes) do
    models =
      for %{kind: "agent", id: id, model: model} <- nodes,
          is_binary(id) and is_binary(model) and model != "",
          into: state.agent_models,
          do: {id, model}

    handle_info({:projection_event, event}, %{state | agent_models: models})
  end

  # A background command ends without an event: while any is listed, look
  # again every few seconds.
  def handle_info(:background_tick, state) do
    next = reload(%{state | background_tick: nil})
    {:noreply, publish_changes(state, next)}
  end

  def handle_info({:projection_event, _event}, state), do: {:noreply, schedule_refresh(state)}

  def handle_info(event, state) when is_tuple(event) do
    if elem(event, 0) in [
         :run_created,
         :run_updated,
         :nodes_upsert,
         :nodes_patch,
         :assistant_delta,
         :reasoning_delta,
         :assistant_reset,
         :reasoning_reset,
         :message_created,
         :message_updated,
         :messages_changed,
         :question,
         :question_cleared,
         :waiting_changed,
         :workflow_updated,
         :conversation_updated
       ] do
      {:noreply, schedule_refresh(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    Enum.each(state.queues.entries, fn {_id, entry} -> cancel_queue_effects(entry) end)
    # Gate C (F38): a journal hand-over in flight holds its conversation's
    # journal lock; it ends (or is stopped) before the held prompts' own.
    join_queue_journals(state)
    keep_held_prompts(state)
    # pass 89a gate C (GCS2, round 2): a -p's own images no prompt took go
    # with the backend, so the next backend of the conversation never reads
    # them back as staged. Gate C-1: after the held prompts' journal, which a
    # database wait here (up to its busy timeout) must not delay.
    unstage_on_stop(state)
    # pass 89a (A1): a command a cancelled job answers settles here too; its
    # ledger write (and any still running) gets a short join.
    state = cancel_jobs(state, wire_error(:source_unavailable))
    join_ledger_settles(state)

    with ref when is_reference(ref) <- state.ledger_timer,
         do: Process.cancel_timer(ref)

    with timer when is_reference(timer) <- state.home_timer,
         do: Process.cancel_timer(timer)

    Enum.each(state.home_monitors, fn {ref, _} ->
      Process.demonitor(ref, [:flush])
    end)

    with %Task{} = task <- state.ledger_prune, do: Task.shutdown(task, :brutal_kill)
    ClipboardInbox.close_all(state.clipboard_slots)
    with %{task: %Task{} = task} <- state.git, do: Task.shutdown(task, :brutal_kill)
    # Review 1019 RC-11: the command and workflow listing stops with its owner.
    with %{task: %Task{} = task} <- state.slash_extras, do: Task.shutdown(task, :brutal_kill)

    with %{timer: timer} when is_reference(timer) <- state.slash_extras,
         do: Process.cancel_timer(timer)

    keep_stopped_shell(state.shell)

    # cli020 C15: quitting kills a running `!` command (its task traps exits).
    with %{task: task} <- state.shell,
         do: ShellEscape.stop(state.task_supervisor, task)

    # pass74 S1-9/S1-10: every settings job settles (a command's ledger row
    # completes), every task stops by its kind, every purge timer ends.
    Enum.reduce(Map.keys(state.settings_jobs), state, &settle_settings_job(&2, &1, true))
    SettingsTasks.terminate(state.settings_tasks)
    cancel_facts_job(state.facts_job, state.task_supervisor)
    AgentStatus.cancel_all(state.agent_status, state.task_supervisor)
    cancel_elsewhere(state)
    cancel_researches(state)
    with %{task: %Task{} = task} <- state.researches, do: Task.shutdown(task, :brutal_kill)

    SwarmCode.Domain.PubSub.unsubscribe(
      SwarmCode.Domain.PubSub,
      SwarmCode.Domain.LLM.rate_limit_topic()
    )

    Events.unsubscribe(state.opts[:conversation_id])
  end

  # pass74 S1-10 (M15): a crash report never holds a message or a log entry
  # (a settings command's secrets travel in the message).
  @impl true
  def format_status(status) do
    status
    |> Map.put(:state, %{mode: :persisted, runs: map_size(status.state.runs)})
    |> Map.replace(:message, :redacted)
    |> Map.replace(:log, :redacted)
  end

  defp allowed_profile_request?(nil, _), do: true

  defp allowed_profile_request?(_, %{operation: :dispatch_send, params: p}) do
    p["action"] == "send" and p["queue"] == false and p["attachment_refs"] == [] and
      p["target"] == %{"kind" => "main", "id" => nil} and
      not String.starts_with?(String.trim_leading(p["text"]), ["/", "!"])
  end

  defp allowed_profile_request?(_, %{operation: op}),
    do: op in @reads or op in [:approval_resolve, :question_answer, :run_control, :mark_seen]

  defp admit_request(id, _scope, %{operation: :settings_query} = request, from, state),
    do: settings_query(id, request, from, state)

  defp admit_request(id, scope, %{operation: :settings_command} = request, from, state),
    do: settings_command(id, scope, request, from, state)

  defp admit_request(id, scope, request, from, state) do
    command? = Map.get(request, :operation) not in @reads

    fingerprint =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary(
          {stable_scope(scope), Map.get(request, :operation), Map.get(request, :params)}
        )
      )
      |> Base.encode16(case: :lower)

    cond do
      command? and match?({^fingerprint, _}, state.requests[id]) ->
        {:reply, elem(state.requests[id], 1), state}

      command? and is_tuple(state.requests[id]) ->
        {:reply, reject(id, :request_conflict), state}

      true ->
        # Opening a conversation and marking something seen are idempotent
        # and ledger nothing; creating one or changing the project does.
        durable = command? and request.operation not in [:conversation_open, :mark_seen]

        admission =
          if durable,
            do: CommandLedger.admit(state.opts[:project_id], id, scope, fingerprint),
            else: :new

        case admission do
          {:replay, saved} ->
            {:reply, saved, restore_staged_attachment(saved, state)}

          {:unresolved, _} ->
            {:reply, unknown_outcome(id), state}

          {:conflict, reason} ->
            {:reply, reject(id, reason), state}

          :new ->
            {response, next} =
              with {:ok, _} <- ServiceRequest.encode(request, scope),
                   true <- member?(state, scope) do
                # First, since the serve can begin to close while this waits.
                state = after_stopped_shell(state, request)

                if serve_closed?(state) and launches?(request),
                  do: {refuse(id, {:busy, @serve_closing}, "", op_name(request)), state},
                  else: execute(request, scope, id, state)
              else
                _ ->
                  {if(command?, do: reject(id, :not_allowed), else: wire_error(:not_allowed)),
                   state}
              end

            case response do
              # pass71 S2: a read whose work runs as a job answers later.
              {:job, job} when not command? ->
                start_job(next, from, job, request.timeout_ms)

              # pass 89a (A1): a command whose answer waits for a job (a
              # switch's refusal that asks an idle holder; it changes
              # nothing here) is remembered when it is answered, however
              # that is (`job_settled/3`, once: the job leaves `jobs`
              # there), and its ledger row is written by owned work
              # (`complete_later/3`), never in this backend's callbacks.
              {:job, job} ->
                settle = fn reply, settled ->
                  settled = remember_response(settled, id, fingerprint, reply)
                  if durable, do: complete_later(settled, id, reply), else: settled
                end

                start_job(next, from, Map.put(job, :settle, settle), request.timeout_ms)

              response ->
                if durable, do: CommandLedger.complete(state.opts[:project_id], id, response)

                next =
                  if command?, do: remember_response(next, id, fingerprint, response), else: next

                # pass 89a (E29): a session left nowhere by a `/delete` ends
                # once it has answered (`strand/2`).
                if match?(%{stranded: true}, next),
                  do: {:stop, {:shutdown, :conversation_deleted}, response, next},
                  else: {:reply, response, next}
            end
        end
    end
  end

  # pass 89a (gate C round 3, T8-F1): the requests that can start a run (a
  # turn, a command such as /swarm, /goal or a workflow, a retry, a paused
  # run's continue, a workflow, research or scheduled task launched from its
  # page). Answers, approvals, stops and reads start none.
  @launching_features [
    {"workflows", "start"},
    {"workflows", "resume"},
    {"research", "start"},
    {"research", "retry"},
    {"research", "report"},
    {"schedules", "run_now"}
  ]

  defp launches?(%{operation: operation}) when operation in [:dispatch_send, :run_retry],
    do: true

  defp launches?(%{operation: :run_control, params: %{"action" => "continue"}}), do: true

  defp launches?(%{operation: :feature_command, params: %{"feature" => f, "action" => a}}),
    do: {f, a} in @launching_features

  defp launches?(_request), do: false

  # What starts a turn or rewinds comes after a `!cmd` stopped before it, and so does
  # the next `!cmd`, wherever the stopped one was typed: only one runs at a time.
  defp after_stopped_shell(%{shell: %{conversation_id: id}} = state, %{operation: :shell_run}),
    do: join_stopped_shell(state, id)

  defp after_stopped_shell(state, request) do
    if request.operation == :rewind_apply or launches?(request),
      do: join_stopped_shell(state, state.opts[:conversation_id]),
      else: state
  end

  defp op_name(%{operation: operation}) when is_atom(operation), do: Atom.to_string(operation)

  # Commands that change the conversation's history wait for its running turn
  # (a summary written mid-turn would land above the turn's answer).
  @waits_for_turn ["compact"]

  @first_attempt_gone "The turn this one continued was deleted, so there is nothing to send " <>
                        "again. Write the message again."

  # The in-memory response cache (the durable ledger replays the rest). pass73
  # T3/T8: it refused every command after the 4,096th of a session; the
  # oldest answer now leaves as a new one comes in.
  @cached_responses 4096

  defp remember_response(state, id, fingerprint, response) do
    order =
      if Map.has_key?(state.requests, id),
        do: state.request_order,
        else: :queue.in(id, state.request_order)

    state = %{
      state
      | requests: Map.put(state.requests, id, {fingerprint, response}),
        request_order: order
    }

    if map_size(state.requests) > @cached_responses do
      {{:value, oldest}, order} = :queue.out(state.request_order)
      %{state | requests: Map.delete(state.requests, oldest), request_order: order}
    else
      state
    end
  end

  # pass73 T3/T8: nothing is refused because work runs. A plain message while
  # this conversation's chat turn runs steers that turn (it joins the turn
  # before its next model call); one that cannot steer, one sent while a
  # compaction runs, and `/compact` itself wait on the conversation's queue
  # (the desktop's `conversations.queued`) and start when the turn ends; every
  # run-launching command starts at once beside the live runs. The outcome
  # says which (`disposition`: started | steered | queued), and a refusal that
  # remains carries its reason in words (`reason`).
  #
  # Tab (or Alt-Enter, or /queue) asks for the queue explicitly (pass70 Q3);
  # with nothing running it is an ordinary send.
  defp execute(
         %{operation: :dispatch_send, params: %{"action" => "queue"} = params},
         scope,
         id,
         state
       ) do
    state = prune_staged(state)

    cond do
      params["attachment_refs"] != [] or state.attachment_ids != [] ->
        {refuse(id, :attachments_not_queued), state}

      turn_runs(state.opts[:conversation_id]) == [] or command_name(params["text"]) == "add-dir" ->
        execute(
          %{operation: :dispatch_send, params: %{params | "action" => "send"}},
          scope,
          id,
          state
        )

      # What waits there goes out without the report (`/compact` takes none).
      state.research_ids != [] and command_name(params["text"]) not in @waits_for_turn ->
        {refuse(id, :reports_not_queued), state}

      true ->
        enqueue(state, id, params["text"])
    end
  end

  defp execute(%{operation: :dispatch_send, params: params}, _scope, id, state) do
    if params["queue"] == false,
      do: one_shot_send(state, id, params),
      else: dispatch_send(state, id, params)
  end

  defp execute(%{operation: :query, params: params}, scope, id, state) do
    next = refresh(state)

    case snapshot(params, scope, id, next) do
      {:ok, kind, body} -> {result(kind, body), next}
      {:error, code} -> {wire_error(code), next}
    end
  end

  # pass70 C8: `@path` completion over the project's files (the index is
  # walked at most every 30 s and kept while it is fresh).
  defp execute(%{operation: :feature_query, params: %{"feature" => "files"} = p}, _, id, state) do
    # pass71 S2: the walk and the ranking run as a job; a newer query
    # replaces an older one still running.
    index = fresh_file_index(state)
    root = state.opts[:project_root]
    walk = state.work.file_index

    work = fn ->
      paths = index || walk.(root)
      walked = if index, do: nil, else: paths
      {walked, SwarmCode.Domain.FeatureCatalog.file_matches(paths, p["id"], p["page_size"])}
    end

    finish = fn {walked, items}, state ->
      state = if walked, do: put_file_index(state, walked), else: state
      files_page(items, p, id, state)
    end

    {{:job, %{key: :files, replace: true, work: work, finish: finish}}, state}
  end

  # pass71 S2: a feature query reads the Repo, files and Git (Changes in the
  # project scope lists the working tree): a job. Mutations stay in order here.
  defp execute(%{operation: :feature_query} = request, scope, id, state) do
    scoped = feature_scope(scope, state)
    revision = state.revision
    run = state.work.feature_query
    work = fn -> run.(request, scoped, id, revision) end
    {{:job, %{key: nil, replace: false, work: work, finish: &{&1, &2}}}, state}
  end

  defp execute(%{operation: :feature_command, params: p} = request, scope, id, state) do
    mismatch =
      case {state.opts[:approval_mode], p} do
        {mode, %{"feature" => "workflows", "action" => "resume", "id" => handle}}
        when is_binary(mode) and is_binary(handle) ->
          workflow_resume_mismatch(state, state.opts[:conversation_id], handle, mode)

        _ ->
          nil
      end

    if mismatch do
      {refuse(id, {:approval_mismatch, mismatch}, "", "feature.command"), state}
    else
      scoped = feature_scope(scope, state)

      opts = [
        approval_mode: state.opts[:approval_mode],
        extra_read_roots: state.extra_read_roots
      ]

      {SwarmCode.Daemon.Service.FeatureRequest.execute(
         request,
         scoped,
         id,
         state.revision,
         opts
       ), state}
    end
  end

  # pass72 S: one agent's detail for the overlay. The rows are read by a job
  # (never in this callback); the pending interactions are this projection's.
  defp execute(%{operation: :agent_detail, params: params}, scope, id, state) do
    # A run this service has not projected yet (no watch so far): project once.
    state = if Map.has_key?(state.runs, params["run_id"]), do: state, else: refresh(state)
    run = state.runs[params["run_id"]]

    if run && run_member?(run, scope, state) do
      conversation = state.opts[:conversation_id]
      node_id = params["node_id"]
      interactions = run.interactions
      model = state.agent_models[node_id] || run.model
      roots = state.roots

      work = fn ->
        case PersistedProjection.agent_detail(conversation, run.id, node_id) do
          {:ok, rows} ->
            ops = MapSet.new(rows.ops, & &1.id)

            mine =
              Enum.filter(interactions, fn i ->
                get_in(i, ["approval", "agent_id"]) == node_id or i["node_id"] == node_id or
                  MapSet.member?(ops, i["node_id"])
              end)

            window =
              if is_binary(model),
                do: ContextWindow.window(model, SwarmCode.Domain.Settings.get_cached())

            body =
              SwarmCode.Daemon.Service.AgentDetail.build(rows,
                request_id: id,
                roots: roots,
                interactions: mine,
                model: model,
                context_window: if(is_integer(window) and window > 0, do: window),
                now: System.os_time(:millisecond)
              )

            result("agent_detail", body)

          :error ->
            wire_error(:not_allowed)
        end
      end

      {{:job, %{key: nil, replace: false, work: work, finish: &{&1, &2}}}, state}
    else
      {wire_error(:not_allowed), state}
    end
  end

  defp execute(%{operation: :detail, params: params}, scope, id, state) do
    next = refresh(state)

    case uncached_text(next, params["detail_ref"], scope) do
      # pass71 S2: a diff not in the cache is computed by a job, then paged
      # from the cache like any other. So is the whole call an approval asks
      # about, which its run server may be slow to answer.
      {:ok, key, read} ->
        work = fn -> bounded_diff(read.()) end

        finish = fn
          {:ok, text}, state ->
            state = if wanted_text?(state, key), do: cache_diff(state, key, text), else: state
            {result("detail_window", detail(params, scope, id, state)), state}

          {:error, :too_large}, state ->
            window =
              params
              |> detail(scope, id, state)
              |> Map.put("error", error(:capacity_exceeded))

            {result("detail_window", window), state}

          _, state ->
            {result("detail_window", detail(params, scope, id, state)), state}
        end

        {{:job, %{key: nil, replace: false, work: work, finish: finish}}, next}

      :cached ->
        {result("detail_window", detail(params, scope, id, next)), next}
    end
  end

  # pass70 C3 (arch F7): any conversation of the admitted project opens in
  # place; the service re-subscribes and re-projects, and its global watches
  # re-snapshot. `nil` is the one already open.
  defp execute(%{operation: :conversation_open, params: params}, _scope, id, state) do
    target = params["conversation_id"] || state.opts[:conversation_id]
    project = state.opts[:project_id]

    case Conversations.get(target) do
      %{project_id: ^project} ->
        case claim_switch(state, target) do
          :ok ->
            {accepted(id, [target]),
             state
             |> switch_conversation(target)
             |> settle_switched_from(state.opts[:conversation_id])
             |> arm_home_stale()}

          refusal ->
            {switch_refused(state, id, refusal, "conversation.open"), state}
        end

      _ ->
        {reject(id, :not_allowed), state}
    end
  end

  # Create and open: the new conversation is where the next prompt goes.
  defp execute(%{operation: :conversation_new}, _scope, id, state) do
    case Conversations.create(state.opts[:project_id]) do
      {:ok, conversation} ->
        case claim_switch(state, conversation.id) do
          :ok ->
            {accepted(id, [conversation.id]),
             state
             |> switch_conversation(conversation.id)
             |> settle_switched_from(state.opts[:conversation_id])
             |> arm_home_stale()}

          refusal ->
            {switch_refused(state, id, refusal, "conversation.new"), state}
        end

      {:error, _} ->
        {reject(id, :not_allowed), state}
    end
  end

  defp execute(%{operation: :conversation_list, params: params}, _scope, id, state) do
    case PersistedProjection.conversations(
           state.opts[:project_id],
           params["cursor"],
           params["page_size"]
         ) do
      {:ok, rows, more?} ->
        body = conversation_list(rows, more?, params["cursor"], id, state)

        case fit("conversation_list", body, params["byte_limit"]) do
          {:ok, kind, body} -> {result(kind, body), state}
          {:error, code} -> {wire_error(code), state}
        end

      {:error, code} ->
        {wire_error(code), state}
    end
  end

  # orbit S4 (`home.overview`): the bounded cross-project overview, built by a
  # job (a newer request replaces an older one). The project is the admitted
  # one, never a client field. Fitting the byte limit happens in the job too,
  # so this process only wraps and replies; the 10 s month cache is refreshed
  # only by a reading that was not itself served from it.
  defp execute(%{operation: :home_overview, params: params}, _scope, id, state) do
    project = state.opts[:project_id]
    cached = cached_month(state)
    revision = state.home_revision
    options = %{projects: params["projects"], per_project: params["per_project"]}

    build = state.work.home_overview

    work = fn ->
      {body, entries} = build.(project, options, cached, revision)

      body
      |> Map.merge(%{"request_id" => id, "state" => "ready", "error" => nil})
      |> fit_home(params["byte_limit"])
      |> case do
        {:ok, body} -> {:ok, body, entries}
        {:error, code} -> {:error, code}
      end
    end

    finish = fn
      {:ok, body, entries}, next ->
        next =
          if cached == nil,
            do: %{next | home_month: {System.monotonic_time(:millisecond), body["month"]}},
            else: next

        {result("home_overview", body), watch_live_runs(next, entries)}

      {:error, code}, next ->
        {wire_error(code), next}
    end

    {{:job, %{key: :home_overview, replace: true, work: work, finish: finish}}, state}
  end

  # orbit S4 (`conversation.search`): this project's conversations matching a
  # title or prompt text, in the shape of `conversation.list`.
  defp execute(%{operation: :conversation_search, params: params}, _scope, id, state) do
    project = state.opts[:project_id]

    work = fn ->
      PersistedProjection.conversation_search(project, params["query"], params["limit"])
    end

    finish = fn {:ok, rows, more?}, next ->
      body = conversation_list(rows, more?, nil, id, next)

      case fit("conversation_list", body, params["byte_limit"]) do
        {:ok, kind, body} -> {result(kind, body), next}
        {:error, code} -> {wire_error(code), next}
      end
    end

    {{:job, %{key: :conversation_search, replace: true, work: work, finish: finish}}, state}
  end

  # The /sessions page (`conversations.page`, `conversations.preview`): reads of any
  # session, in a job; a newer request replaces an older one of its kind.
  defp execute(%{operation: :conversations_page, params: params}, _scope, id, state) do
    reader = %{
      backend: self(),
      project_id: state.opts[:project_id],
      current_id: state.opts[:conversation_id],
      idle: state.opts[:serve_idle]
    }

    work = fn -> ConversationPages.page(reader, params) end
    {read_job(:conversations_page, id, work), state}
  end

  defp execute(%{operation: :conversations_preview, params: params}, _scope, id, state) do
    work = fn -> ConversationPages.preview(params["conversation_id"], params["byte_limit"]) end
    {read_job(:conversations_preview, id, work), state}
  end

  # `conversations.act`: one change of up to a hundred sessions. It is not of the shown
  # session, so a switch does not cut it short (`keep`), and no other act replaces it.
  # Cut short all the same (its deadline, this backend's end), what it did is not known:
  # the client reads the list again.
  defp execute(%{operation: :conversations_act, params: params}, _scope, id, state) do
    %{"action" => action, "ids" => ids, "title" => title} = params
    facts = act_facts(state)
    deleting = if action == "delete", do: ids, else: []
    run = state.work.conversations_act

    job = %{
      key: {:conversations_act, id},
      replace: false,
      keep: true,
      work: fn -> run.(action, ids, title, facts) end,
      finish: fn result, next -> {act_answer(id, result), acted(next, result.deleted)} end,
      fallback: fn -> unknown_outcome(id) end,
      deleting: deleting
    }

    {{:job, job}, state}
  end

  # pass70 C2 (arch F12): the project's approval mode and trust, the
  # desktop's own (`Projects.trust/1` stamps `trusted_at` and lifts a
  # read-only project to `auto`).
  defp execute(%{operation: :project_update, params: params}, _scope, id, state) do
    project = Projects.get!(state.opts[:project_id])

    with {:ok, project, picked} <- pick_or_trust(project, params) do
      text = picked || project_notice(project, params)
      state = refresh(state)
      state = toast(state, "success", "Project", text, nil)
      state = arm_home_stale(state)

      {accepted(id, [project.id], %{
         "kind" => "notice",
         "feature" => nil,
         "title" => "Project",
         "text" => text,
         "conversation_id" => nil
       }), state}
    else
      _ -> {reject(id, :invalid_request), state}
    end
  end

  defp execute(%{operation: :mark_seen, params: params}, scope, id, state) do
    target = params["id"]

    result =
      case params["kind"] do
        "conversation" ->
          if target == state.opts[:conversation_id],
            do: Conversations.mark_seen(target),
            else: {:error, :not_allowed}

        _run_or_activity ->
          case state.runs[target] do
            nil -> {:error, :not_allowed}
            run -> if run_member?(run, scope, state), do: Conversations.mark_run_seen(run.id)
          end
      end

    case result do
      {:ok, _} -> {accepted(id, [target]), refresh(state)}
      _ -> {reject(id, :not_allowed), state}
    end
  end

  defp execute(%{operation: :question_answer, params: p}, scope, id, state) do
    alias SwarmCode.Daemon.Service.QuestionProjection
    state = refresh(state)
    run = state.runs[p["run_id"]]

    item =
      run &&
        Enum.find(
          run.interactions,
          &(&1["id"] == p["interaction_id"] and &1["kind"] == "question")
        )

    with true <- not is_nil(run) and run_member?(run, scope, state),
         true <-
           not is_nil(item) and item["node_id"] == p["node_id"] and
             item["expected_revision"] == p["expected_revision"],
         {:ok, indices} <-
           QuestionProjection.selection(item, p["answers"], p["custom_text"] || ""),
         index when is_integer(index) <-
           QuestionProjection.index(p["node_id"], p["expected_revision"], p["interaction_id"]),
         :ok <- answer_question(run, item, p, index, indices) do
      {accepted(id, [run.id]), refresh(state)}
    else
      {:error, :invalid_request} -> {reject(id, :invalid_request), state}
      {:error, :invalid_answer} -> {reject(id, :invalid_request), state}
      _ -> {reject(id, :stale_revision), state}
    end
  end

  # cli020 C6 (ux-live-4): ↻ Retry, as the desktop does it
  # (`workspace_live.ex` `retry_run/2`): a failed or stopped run of this
  # conversation whose revision matches goes out again — the user message that
  # launched it (so `/swarm …` stays a swarm), else a swarm restarts on its
  # prompt, else its prompt starts a chat turn.
  defp execute(%{operation: :run_retry, params: params}, scope, id, state) do
    state = refresh(state)
    run = state.runs[params["run_id"]]

    cond do
      is_nil(run) or not run_member?(run, scope, state) ->
        {refuse(id, :run_not_found, "", "run.retry"), state}

      run.status not in [:failed, :cancelled] ->
        {refuse(id, :not_retryable, "", "run.retry"), state}

      run.revision != params["revision"] ->
        {refuse(id, {:stale, "That run changed · look again."}, "", "run.retry"), state}

      true ->
        retry_run(state, id, run)
    end
  end

  # cli020 C16 (competitors-8): the turns this conversation can be rewound to,
  # read by a job.
  defp execute(%{operation: :rewind_turns}, _scope, id, state) do
    conversation = state.opts[:conversation_id]
    work = fn -> Rewind.turns(conversation) end

    finish = fn turns, next ->
      {accepted_result(id, [], %{
         "kind" => "rewind_turns",
         "turns" => Enum.map(turns, &turn_body/1)
       }), next}
    end

    {{:job, %{key: :rewind_turns, replace: true, work: work, finish: finish}}, state}
  end

  # cli020 C20 (competitors-19): the project's prompt history (Ctrl-R), read
  # by a job; a newer search replaces an older one.
  defp execute(%{operation: :history_search, params: %{"query" => query}}, _scope, id, state) do
    project = state.opts[:project_id]
    conversation = state.opts[:conversation_id]
    work = fn -> SwarmCode.Daemon.Service.MessageSearch.prompts(project, query) end

    finish = fn rows, next ->
      body =
        Enum.map(rows, fn row ->
          %{
            "text" => preview(row.text, 2048),
            "conversation_id" => row.conversation_id,
            "at" => row.at,
            "detail_ref" =>
              if(row.bytes > 2048 and row.conversation_id == conversation,
                do: %{"id" => row.message_id <> ":text", "total_bytes" => row.bytes}
              )
          }
        end)

      {accepted_result(id, [], %{"kind" => "history", "rows" => body}), next}
    end

    {{:job, %{key: :history_search, replace: true, work: work, finish: finish}}, state}
  end

  # Rewind to before a turn: the runs it started stop, the conversation part
  # folds, the files come back (Rewind.run/3); the prompt and its images
  # return to the composer (the images staged again, C2's staging).
  defp execute(%{operation: :rewind_apply, params: params}, _scope, id, state) do
    scope =
      Map.fetch!(
        %{"both" => :both, "conversation" => :conversation, "files" => :files},
        params["scope"]
      )

    rewind(state, id, params["message_id"], scope)
  end

  # cli020 C15 (competitors-9): `!cmd`, in the project, no approval (the user
  # typed it), one at a time per conversation.
  # pass 89a (B9): the command belongs to the conversation it was typed in
  # (`shell.conversation_id`): a switch away keeps that conversation's claim
  # until it ends (`settle_claim/2`), its output is saved there
  # (`finish_shell/3`), and only that conversation shows or stops it. This
  # process runs one at a time, so one started elsewhere refuses another. One that
  # was stopped has ended by now (`after_stopped_shell/2`).
  defp execute(%{operation: :shell_run, params: %{"command" => text}}, _scope, id, state) do
    cond do
      shell_in?(state, state.opts[:conversation_id]) ->
        words = "A shell command is still running · Esc stops it."
        {refuse(id, {:busy, words}, "", "shell.run"), state}

      state.shell != nil ->
        {refuse(id, {:busy, @shell_elsewhere}, "", "shell.run"), state}

      true ->
        conversation_id = state.opts[:conversation_id]

        ctx = %{
          project_root: state.opts[:project_root],
          project_id: state.opts[:project_id],
          conversation_id: conversation_id,
          settings: SwarmCode.Domain.Settings.get(),
          run_id: nil
        }

        task = ShellEscape.start(state.task_supervisor, ctx, text)
        shell_id = Ecto.UUID.generate()

        shell = %{
          task: task,
          id: shell_id,
          command: text,
          at: System.os_time(:millisecond),
          conversation_id: conversation_id,
          stopping?: false
        }

        {accepted(id, [shell_id]), refresh(%{state | shell: shell})}
    end
  end

  # Its task ends the command and answers with what it had printed: the message is
  # stored then, as when a command ends by itself, or before the next turn of the
  # conversation or the next command, whichever comes first (`join_stopped_shell/2`).
  defp execute(%{operation: :shell_stop}, _scope, id, state) do
    if shell_in?(state, state.opts[:conversation_id]) do
      ShellEscape.interrupt(state.shell.task)
      state = %{state | shell: %{state.shell | stopping?: true}}
      {accepted(id, [state.opts[:conversation_id]]), state}
    else
      {refuse(id, :nothing_to_stop, "", "shell.stop"), state}
    end
  end

  # cli020 C14 (competitors-6): a slot for a pasted clipboard image. The
  # terminal writes the PNG to the path; `attachment.attach_slot` stages it.
  defp execute(%{operation: :attachment_slot}, _scope, id, state) do
    case ClipboardInbox.open(state.clipboard_slots, System.monotonic_time(:millisecond)) do
      {:ok, slot, slots} ->
        {accepted_result(id, [], Map.put(slot, "kind", "slot")),
         %{state | clipboard_slots: slots}}

      {:error, reason} ->
        {refuse(id, reason, "", "attachment.slot"), state}
    end
  end

  # The token names an open slot of this session (the path is never the
  # client's); the file is checked, stored as an attachment and staged exactly
  # like `/attach`. The slot file is gone whatever the answer.
  defp execute(%{operation: :attachment_attach, params: %{"token" => token}}, _scope, id, state) do
    now = System.monotonic_time(:millisecond)

    case ClipboardInbox.take(state.clipboard_slots, token, now) do
      {:error, reason, slots} ->
        {refuse(id, clipboard_refusal(reason), "", "attachment.attach_slot"),
         %{state | clipboard_slots: slots}}

      {:ok, _png, slots} when length(state.attachment_ids) >= 4 ->
        {refuse(id, :limit, "", "attachment.attach_slot"), %{state | clipboard_slots: slots}}

      {:ok, png, slots} ->
        state = %{state | clipboard_slots: slots}

        case Attachments.store(ClipboardInbox.name(), "image/png", Base.encode64(png)) do
          {:ok, %{"id" => attachment_id} = stored} ->
            :ok =
              CommandLedger.stage_attachment(
                state.opts[:project_id],
                state.opts[:conversation_id],
                attachment_id
              )

            attachment =
              stored |> Map.take(["id", "name", "mime"]) |> Map.put("bytes", byte_size(png))

            {accepted_result(id, [attachment_id], %{
               "kind" => "attachment",
               "attachment" => attachment
             }), staged(state, Enum.uniq([attachment_id | state.attachment_ids]))}

          {:error, _reason} ->
            {refuse(id, clipboard_refusal(:invalid_argument), "", "attachment.attach_slot"),
             state}
        end
    end
  end

  # cli020 C1: `queue.resume` lifts the pause a stop set and drains now.
  defp execute(%{operation: :queue_resume}, _scope, id, state) do
    state = state |> resume_pause() |> drain_queue() |> refresh()
    {accepted(id, [state.opts[:conversation_id]]), state}
  end

  # cli020 C1: clear the queue or drop one prompt, in one IMMEDIATE
  # transaction that compares the full-text revision the client saw (it holds
  # only 2 KB copies, so it never sends the texts back).
  defp execute(%{operation: :queue_edit, params: params}, _scope, id, state) do
    conversation_id = state.opts[:conversation_id]

    edit =
      case params["action"] do
        "clear" -> :clear
        "drop" -> {:drop, params["position"]}
      end

    case edit_queue(conversation_id, params["revision"], edit) do
      {:ok, conversation} ->
        Events.broadcast(conversation_id, {:conversation_updated, conversation})

        # An emptied queue lifts the pause. pass 89a (serve backends only, F113):
        # its entry goes too (a held prompt keeps it, and drains), so no idle
        # entry keeps the backend from retiring; other backends are as before.
        state =
          cond do
            conversation.queued not in [nil, []] ->
              state

            claims?(state) ->
              state |> resume_pause() |> activate_queue(conversation_id)

            true ->
              resume_pause(state)
          end

        {accepted(id, [conversation_id]), refresh(state)}

      {:error, reason} ->
        {refuse(id, reason, "", "queue.edit"), state}
    end
  end

  defp execute(%{operation: operation, params: params}, scope, id, state)
       when operation in [:run_control, :run_steer, :approval_resolve] do
    state = refresh(state)
    run = state.runs[params["run_id"]]

    run =
      if run && operation == :approval_resolve,
        do: %{
          run
          | approval:
              Enum.find(
                run.interactions,
                &(&1["id"] == params["interaction_id"] and &1["kind"] == "approval")
              )
        },
        else: run

    op = Atom.to_string(operation)

    cond do
      is_nil(run) or not run_member?(run, scope, state) ->
        {refuse(id, :run_not_found, "", op), state}

      # pass 89a (E31): an explicit steer is the same message as a plain send's.
      operation == :run_steer and foreign_turn?(state, run.id) ->
        {refuse(id, {:approval_mismatch, @approval_mismatch}, "", op), state}

      # pass70 C2 (rel F2): an approval waits on the **op** node, never on an
      # agent; the nodes a run is waiting on are admitted beside its agents.
      params["node_id"] != nil and params["node_id"] not in admitted_nodes(run) ->
        {refuse(id, :agent_not_found, "", op), state}

      operation == :approval_resolve and
          (is_nil(run.approval) or run.approval["id"] != params["interaction_id"] or
             run.approval["node_id"] != params["node_id"] or
             run.approval["expected_revision"] != params["expected_revision"]) ->
        {reject(id, :stale_revision), state}

      operation == :approval_resolve and
          params["decision"] not in offered_decisions(run.approval) ->
        {refuse(id, :decision_not_offered, "", op), state}

      # pass73 T3/T8: a second Ctrl-C or Esc reaches a run the first already
      # ended; what it asks for is done, so it is not refused.
      run.status in @terminal and operation == :run_control and params["action"] == "stop" ->
        {accepted(id, [run.id], notice("Stop", "That run had already finished.")), state}

      run.status in @terminal ->
        reason = if operation == :run_steer, do: :steer_finished, else: :run_finished
        {refuse(id, reason, "", op), state}

      true ->
        answer = control(operation, params, run, state)
        # cli020 C1 (bugs-17): a stop the user asked for pauses the queue.
        state =
          if operation == :run_control and params["action"] == "stop" and
               (answer == :ok or match?({:ok, _}, answer)),
             do: pause_queue(state, operation, params),
             else: state

        case answer do
          :ok -> {accepted(id, [run.id]), state}
          {:ok, _} -> {accepted(id, [run.id]), state}
          {:error, reason} when is_atom(reason) -> {refuse(id, reason, "", op), state}
          _ -> {refuse(id, :operation_failed, "", op), state}
        end
    end
  end

  defp execute(_, _, id, state), do: {reject(id, :not_allowed), state}

  defp dispatch_send(state, id, params) do
    state = prune_staged(state)
    text = params["text"]
    conversation_id = state.opts[:conversation_id]
    command = command_name(text)

    cond do
      # pass 77 C-FEAT-12: a session setting, never a turn: it works at once.
      state.opts[:managed] != nil ->
        {valid, _} = state.opts[:managed]

        if :atomics.get(valid, 1) == 0 and turn_runs(conversation_id) == [] and
             state.attachment_ids == [] do
          start_turn(state, id, params)
        else
          {refuse(
             id,
             {:busy, "The session changed or a turn is still running. Reconnect before sending."}
           ), state}
        end

      command == "add-dir" ->
        add_read_root(state, id, text)

      command in @waits_for_turn and turn_runs(conversation_id) != [] ->
        enqueue_or_refuse(state, id, params)

      command != nil ->
        send_command(state, id, params)

      true ->
        send_message(state, id, params)
    end
  end

  # A message about one run starts a turn of its own beside whatever runs; its
  # user message names the run it follows.
  defp send_message(state, id, params) do
    case FollowUp.options(state.opts[:conversation_id], params["target"]) do
      :none -> message_or_steer(state, id, params)
      {:ok, options} -> start_turn(state, id, params, options)
      {:error, reason} -> {refuse(id, reason, params["text"]), state}
    end
  end

  defp message_or_steer(state, id, params) do
    # pass 89a gate C (GCS7): the chat runs are read once, here, and the
    # steer is given what was read; a turn that ends after this read
    # answers the steer `{:error, :not_running}`, which is handled.
    case state.opts[:conversation_id] |> chat_runs() |> FollowUp.open_to(params["target"]) do
      [] -> without_chat(state, id, params)
      runs -> steer_or_queue(state, id, params, runs)
    end
  end

  # The turns a message waits behind when none takes it.
  defp turns_before(state, params),
    do: state.opts[:conversation_id] |> turn_runs() |> FollowUp.open_to(params["target"])

  # A message with no chat turn running: it starts one, unless a compaction
  # (or its chain) runs, where it waits for the summary. With images or reports
  # it starts at once (they cannot wait in the queue), beside the compaction;
  # pass 89a gate C (GCS1): not a send that asked never to wait (`ncode -p`,
  # `"queue" => false`), which is refused there with or without images.
  defp without_chat(state, id, params) do
    if turns_before(state, params) != [] and
         (params["queue"] == false or text_alone?(state, params)),
       do: enqueue_or_refuse(state, id, params),
       else: start_turn(state, id, params)
  end

  # The queue keeps a message's text and nothing else.
  defp text_alone?(state, params),
    do:
      params["attachment_refs"] == [] and state.attachment_ids == [] and state.research_ids == []

  # pass 89a gate C (GCS2): a send of `ncode -p` (`"queue" => false`). Its
  # `--image` files come first, each as an `/attach` whose image is staged
  # for its prompt; the images it staged that way are its own
  # (`one_shot_staged`; an id already staged before is someone else's, such
  # as the screen's draft). Once its prompt (or the `/attach` that failed, after
  # which the prompt is never sent) is answered, whatever of its own images
  # the answer did not take is unstaged: a refused or failed prompt leaves no
  # image staged for the next, unrelated send of this conversation. Gate C-1:
  # nor does a prompt that switched this session to another conversation;
  # its images go from the conversation they were staged in.
  defp one_shot_send(state, id, params) do
    before = state.attachment_ids
    {reply, next} = dispatch_send(state, id, params)

    if command_name(params["text"]) == "attach" and staged_image?(reply) do
      conversation_id = next.opts[:conversation_id]

      own =
        for attachment_id <- next.attachment_ids,
            attachment_id not in before,
            do: {conversation_id, attachment_id}

      {reply, %{next | one_shot_staged: Enum.uniq(next.one_shot_staged ++ own)}}
    else
      {reply, unstage_one_shot(next)}
    end
  end

  defp staged_image?(
         {:ok, %{"value" => %{"status" => "accepted", "result" => %{"kind" => "attachment"}}}}
       ),
       do: true

  defp staged_image?(_reply), do: false

  defp unstage_one_shot(%{one_shot_staged: []} = state), do: state

  # In the conversation shown, what a send already took is no longer staged
  # (only the rest goes); in one the session left, the -p's images are all
  # left over, since its prompt went elsewhere.
  defp unstage_one_shot(state) do
    shown = state.opts[:conversation_id]

    state.one_shot_staged
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce(%{state | one_shot_staged: []}, fn
      {^shown, ids}, acc ->
        left = Enum.filter(ids, &(&1 in acc.attachment_ids))
        consume_staged(acc, shown, left)
        staged(acc, acc.attachment_ids -- left)

      {left_behind, ids}, acc ->
        consume_staged(acc, left_behind, ids)
        acc
    end)
  end

  # pass 89a gate C (GCS2, round 2): each connection that watches here is
  # monitored once, apart from its watches: a closing connection unwatches
  # first (which drops a watch's monitor), so only this monitor sees it end.
  defp track_client(%{clients: clients} = state, connection)
       when is_map_key(clients, connection),
       do: state

  defp track_client(state, connection),
    do: %{state | clients: Map.put(state.clients, connection, Process.monitor(connection))}

  # The last connection that watched here ended. An `ncode -p` sends nothing
  # after it leaves (its source never connects again), so the images its
  # `/attach` staged and no prompt of it took are unstaged now: a -p whose
  # prompt the client refused (a chat provider that cannot answer) or that
  # was killed before its prompt leaves nothing for the next, unrelated
  # send. An unwatch or an overflow is not a leave (the client watches again).
  defp client_left(%{clients: clients} = state) when map_size(clients) == 0,
    do: unstage_one_shot(state)

  defp client_left(state), do: state

  # At `terminate/2` the database may already be gone; nothing else there
  # may be skipped for it.
  defp unstage_on_stop(state) do
    unstage_one_shot(state)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp command_name(text) do
    case command_parts(text) do
      {name, _args} -> name
      nil -> nil
    end
  end

  # A command's name (downcased) and its argument text, read the way the
  # parser reads them (`SwarmCode.Commands.parse/2`: the text trimmed, then
  # what follows the `/` trimmed and split at its first blanks); nil for a
  # text that is not a command. Pass 89a gate C-3: `/ compact` and
  # `/ attach` (blanks after the `/`) are `/compact` and `/attach` here as
  # they are to the dispatcher; their name used to read as "", so a
  # `/ compact` started beside a running turn and the images of a -p's
  # `/ attach` were never its own.
  defp command_parts(text) do
    case String.trim(text) do
      "/" <> rest -> command_split(String.trim(rest))
      _not_a_command -> nil
    end
  end

  defp command_split(rest) do
    case String.split(rest, ~r/\s+/, parts: 2, trim: true) do
      [] -> {"", ""}
      [name] -> {String.downcase(name), ""}
      [name, args] -> {String.downcase(name), String.trim(args)}
    end
  end

  # The running runs of this conversation of the given kinds, from the
  # registry (the truth about what runs): {id, pid}.
  defp runs_of(conversation_id, kinds), do: LiveRuns.of_conversation(conversation_id, kinds)

  defp chat_runs(conversation_id), do: runs_of(conversation_id, ["chat"])
  # A turn is what a queued prompt waits behind: a chat turn or a compaction.
  # pass 77 C-BUG-6: a compaction's chain owner is a turn too, until its chat run registers.
  defp turn_runs(conversation_id),
    do: runs_of(conversation_id, ["chat", "compact"]) ++ LiveRuns.chains(conversation_id)

  # The newest of the running chat runs is the turn a message steers.
  defp newest_run([{id, _}]), do: id

  defp newest_run(runs) do
    ids = Enum.map(runs, &elem(&1, 0))

    Repo.one(
      from(r in SwarmCode.Domain.Conversations.Run,
        where: r.id in ^ids,
        order_by: [desc: r.started_at, desc: r.inserted_at],
        limit: 1,
        select: r.id
      )
    ) || hd(ids)
  end

  defp steer_or_queue(state, id, params, runs) do
    conversation_id = state.opts[:conversation_id]
    text = params["text"]
    {images, reports} = staged_for(state, params, true)

    with {:ok, attachments} <-
           attachment_payloads(Enum.uniq(images ++ params["attachment_refs"])),
         target = newest_run(runs),
         false <- foreign_turn?(state, target) do
      case Engine.steer(conversation_id, text, attachments,
             run_id: target,
             research_ids: reports
           ) do
        :ok ->
          consume_staged(state, images)

          {accepted(
             id,
             [target],
             removed_notice(state) || notice("Steer", "Sent to the running turn."),
             "steered"
           ),
           refresh(%{
             state
             | attachment_ids: state.attachment_ids -- images,
               research_ids: state.research_ids -- reports
           })}

        {:error, _not_running} ->
          # The turn finished between the check and the steer: the message
          # waits for the turn's end, or (with images or reports, which cannot
          # wait) starts its own turn; never `ncode -p`'s behind a compaction.
          without_chat(state, id, params)
      end
    else
      true -> {refuse(id, {:approval_mismatch, @approval_mismatch}, text), state}
      {:error, reason} -> {refuse(id, reason, text), state}
    end
  end

  # pass 89a (E31): a session opened with its own `--approval` (`ncode -p
  # --approval`) adds a message only to a turn it started itself. Any other
  # turn keeps the approval mode it was started with, which this session can
  # neither read nor change, so the message would run under another mode.
  defp foreign_turn?(state, run_id),
    do: state.opts[:approval_mode] != nil and run_id not in state.started_runs

  # pass 89a (E33): a send that asked never to wait (`"queue" => false`, sent
  # by `ncode -p`) is refused where it would have joined the conversation's
  # queue: nothing would follow it there, and it would start after the
  # command had already ended.
  defp enqueue_or_refuse(state, id, %{"queue" => false} = params),
    do: {refuse(id, {:would_queue, @would_queue}, params["text"]), state}

  defp enqueue_or_refuse(state, id, params), do: enqueue(state, id, params["text"])

  # pass 89a (E31): the runs a send of this backend started, newest first.
  @started_runs 64

  defp note_started(state, answer) do
    case started_id(answer) do
      nil -> state
      run_id -> remember_started(state, [run_id])
    end
  end

  defp remember_started(state, ids),
    do: %{state | started_runs: Enum.take(Enum.uniq(ids ++ state.started_runs), @started_runs)}

  defp started_id({:ok, run_id}) when is_binary(run_id), do: run_id

  defp started_id({:ok, %{type: type, run_id: run_id}})
       when type in [:started, :resumed] and is_binary(run_id),
       do: run_id

  defp started_id(_answer), do: nil

  # pass 89a (E36): a send whose turn the engine chained onto an automatic
  # compaction answers the compaction's run; the turn itself starts later,
  # from the chain, with no launcher (`Engine.compact_then_turn/4`). That holds
  # for a plain prompt and for every slash command that starts a chat turn
  # (`/plan`, `/review`, `/goal`, `/consensus`, `/create-workflow`, a custom
  # command), from a send or from the queue. The user message the engine stored
  # for the turn at once (`store_user_now/4`) is linked to the turn's run when
  # the chain starts it, so that link names the turn (`resolve_chain_links/1`).
  # The message is found by its place, never by its text (a slash command's
  # row holds the expanded prompt, and an older row can hold the same words):
  # see `chained_message/2`. A compaction whose message cannot be found is
  # still noted (`message: nil`): `ncode -p` then knows a turn was chained
  # onto it that it cannot follow, and does not report the compaction as the
  # answer.
  #
  # pass 89a gate C (GCS5): a lookup that fails (a busy database, a pool
  # timeout) is not "no chain": the link is noted as `message: :unknown` and
  # asked again at each projection (`recheck_unknown/1`), and until then the
  # run counts as chained when it is a compaction (`build_projection/5`), so
  # `ncode -p` never takes the compaction alone for the answer. A `/compact`
  # the user typed is never chained (its own row is the user's), whatever the
  # lookup does. `opts[:chain_lookup]` (tests only) stands in for
  # `chained_message/2`.
  @chain_links 16

  defp note_chain(state, answer, conversation_id, text) do
    with run_id when is_binary(run_id) <- started_id(answer),
         true <- is_binary(conversation_id),
         false <- command_name(text || "") == "compact" do
      case chain_lookup(state, run_id, conversation_id) do
        {:ok, message} -> put_link(state, %{compact: run_id, message: message, chat: nil})
        :error -> state
        :unknown -> put_link(state, unknown_link(run_id, conversation_id))
      end
    else
      _ -> state
    end
  end

  defp put_link(state, link) do
    others = Enum.reject(state.chain_links, &(&1.compact == link.compact))
    %{state | chain_links: Enum.take([link | others], @chain_links)}
  end

  defp unknown_link(run_id, conversation_id),
    do: %{compact: run_id, message: :unknown, chat: nil, conversation_id: conversation_id}

  @doc false
  # Tests only: the real lookup, for an `opts[:chain_lookup]` that fails first.
  def chained_message_for_test(run_id, conversation_id),
    do: chained_message(run_id, conversation_id)

  # `chained_message/2`, or `:unknown` when it could not be asked.
  defp chain_lookup(state, run_id, conversation_id) do
    lookup = Keyword.get(state.opts, :chain_lookup, &chained_message/2)
    lookup.(run_id, conversation_id)
  rescue
    _ -> :unknown
  catch
    :exit, _ -> :unknown
  end

  # The links whose lookup failed are asked again: found, they become links
  # like any other; a run that turns out not to be an automatic compaction
  # drops out; still failing, they stay unknown.
  defp recheck_unknown(%{chain_links: links} = state) do
    if Enum.any?(links, &(&1.message == :unknown)) do
      links =
        Enum.flat_map(links, fn
          %{message: :unknown, compact: run_id, conversation_id: conversation_id} = link ->
            case chain_lookup(state, run_id, conversation_id) do
              {:ok, message} -> [%{compact: run_id, message: message, chat: nil}]
              :error -> []
              :unknown -> [link]
            end

          link ->
            [link]
        end)

      %{state | chain_links: links}
    else
      state
    end
  end

  # `{:ok, message id | nil}` when `run_id` is an automatic compaction of the
  # conversation, else `:error`. `start_compact/3` with `auto: true` stores no
  # user row of its own (a `/compact` the user typed does) and reserves its
  # `compact` row first; `store_user_now/4` then stores the send's user row with
  # no run. So the turn's row is the first user row after the compact row that
  # was stored before it had a run: its `run_id` is still nil, or names a chat
  # run inserted after it (the chain already got there). A row `create_turn/4`
  # wrote has its run from the same transaction, inserted first.
  defp chained_message(run_id, conversation_id) do
    alias SwarmCode.Domain.Conversations.{Message, Run}

    floor =
      Repo.one(
        from(m in Message,
          join: r in Run,
          on: r.id == m.run_id,
          where:
            m.run_id == ^run_id and m.conversation_id == ^conversation_id and
              m.role == "compact" and r.kind == "compact",
          order_by: [asc: m.position],
          limit: 1,
          select: m.position
        )
      )

    if is_integer(floor) and
         not Repo.exists?(
           from(m in Message,
             where:
               m.conversation_id == ^conversation_id and m.run_id == ^run_id and m.role == "user"
           )
         ) do
      {:ok,
       Repo.one(
         from(m in Message,
           left_join: r in Run,
           on: r.id == m.run_id,
           where:
             m.conversation_id == ^conversation_id and m.role == "user" and
               m.position > ^floor,
           where: is_nil(m.run_id) or (r.kind == "chat" and m.inserted_at < r.inserted_at),
           order_by: [asc: m.position],
           limit: 1,
           select: m.id
         )
       )}
    else
      :error
    end
  end

  # A link whose turn is not known yet asks which run its message belongs to
  # now; one still unlinked is asked again at the next projection. The turn
  # joins `started_runs`: it runs with this backend's options.
  defp resolve_chain_links(state) do
    state = recheck_unknown(state)
    links = state.chain_links

    case for(%{chat: nil, message: id} <- links, is_binary(id), do: id) do
      [] ->
        state

      waiting ->
        alias SwarmCode.Domain.Conversations.Message

        found =
          Repo.all(
            from(m in Message,
              where: m.id in ^waiting and not is_nil(m.run_id),
              select: {m.id, m.run_id}
            )
          )
          |> Map.new()

        links =
          Enum.map(links, fn
            %{chat: nil, message: id} = link -> %{link | chat: Map.get(found, id)}
            link -> link
          end)

        remember_started(%{state | chain_links: links}, Map.values(found))
    end
  rescue
    _ -> state
  end

  # The automatic compactions a send of this backend chained a turn onto.
  defp chained_compactions(links), do: MapSet.new(links, & &1.compact)

  # chat turn id => the compaction it waited for.
  defp chain_continues(links),
    do:
      for(
        %{chat: chat, compact: compact} <- links,
        is_binary(chat),
        into: %{},
        do: {chat, compact}
      )

  # `staged?` false: not the composer's next message, so the images and reports
  # staged for that one stay where they are.
  defp start_turn(state, id, params, options \\ [], staged? \\ true) do
    text = params["text"]
    {images, reports} = taken = staged_for(state, params, staged?)

    answer =
      with :ok <- if(state.opts[:managed], do: :ok, else: usable_chat_provider(state)),
           {:ok, attachments} <-
             attachment_payloads(Enum.uniq(images ++ params["attachment_refs"])) do
        Engine.start_chat_turn(
          turn_overlay(state).(Conversations.get!(state.opts[:conversation_id])),
          text,
          attachments,
          chat_turn_opts(state, options ++ [research_ids: reports])
        )
      end

    state = note_chain(state, answer, state.opts[:conversation_id], text)
    settle_send(answer, id, text, state, taken)
  end

  # The staged images and reports a send takes with it: the composer's next
  # message all of them, `ncode -p` only the images it staged itself (the rest is
  # the screen's draft, not the -p's to send or to drop), a retry none.
  defp staged_for(_state, _params, false), do: {[], []}

  defp staged_for(state, %{"queue" => false}, true) do
    shown = state.opts[:conversation_id]
    {Enum.filter(state.attachment_ids, &({shown, &1} in state.one_shot_staged)), []}
  end

  defp staged_for(state, _params, true), do: {state.attachment_ids, state.research_ids}

  # cli020 B23 + F8: the session's `--approval` mode for the runs it starts
  # (in memory, those runs only); none outside `ncode -p --approval`.
  defp approval_opts(state) do
    case state.opts[:approval_mode] do
      nil -> []
      mode -> [approval_mode: mode]
    end
  end

  # pass 77 C-BUG-12: the options of every chat turn this session starts: the
  # caller's own, the session's approval mode and the session overlay as a
  # function (a turn the engine chains after an automatic compaction applies it
  # to the conversation it reloads).
  defp chat_turn_opts(state, extra),
    do:
      extra ++
        approval_opts(state) ++
        [conversation_overlay: turn_overlay(state)] ++
        profile_opts(state.opts[:managed]) ++ extra_roots_opts(state)

  defp turn_overlay(state) do
    if state.opts[:managed],
      do: fn c -> %{c | ultra: false, consensus: false} end,
      else: &SessionConfiguration.overlay/1
  end

  defp profile_opts(nil), do: []
  defp profile_opts({_, snapshot}), do: [run_profile: snapshot]

  # pass 77 C-FEAT-12: the session's extra read-only folders, when it has any.
  defp extra_roots_opts(%{extra_read_roots: []}), do: []
  defp extra_roots_opts(%{extra_read_roots: roots}), do: [extra_read_roots: roots]

  @max_extra_roots 8

  # The real path of an extra read-only folder, or :error: absolute, an
  # existing directory, not "/" and not the project itself (already readable).
  defp extra_root(path, root) when is_binary(path) do
    with :absolute <- Path.type(path),
         true <- File.dir?(path),
         {:ok, real} <- SwarmCode.Domain.Tools.Path.real_path(path),
         true <- real != "/" and real != root do
      {:ok, real}
    else
      _ -> :error
    end
  end

  defp extra_root(_path, _root), do: :error

  # The unique valid folders, at most @max_extra_roots of them; the others are dropped.
  defp validate_roots(paths, root) do
    paths
    |> Enum.flat_map(fn path ->
      case extra_root(path, root) do
        {:ok, real} -> [real]
        :error -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.take(@max_extra_roots)
  end

  @doc false
  def chat_turn_opts_for_test(state, extra \\ []), do: chat_turn_opts(state, extra)

  defp send_command(state, id, params, staged? \\ true) do
    case resume_mismatch(state, state.opts[:conversation_id], params["text"]) do
      nil -> dispatch_command(state, id, params, staged?)
      words -> {refuse(id, {:approval_mismatch, words}, params["text"]), state}
    end
  end

  # pass 89a gate C (integrated): a session with its own `--approval` starts
  # only runs that run under it (E31), so it resumes none whose mode it
  # cannot set. `/resume-run` resumes a chat or swarm turn under the
  # project's mode (`Engine.resume_run/1` takes none): refused.
  # `/workflow resume` resumes a workflow under the mode it was launched
  # with, checked again against the project (`Workflows.resume_override/2`),
  # and one launched without --approval (nil) under the project's mode now
  # (`Operation.current_mode/1` reads the project when the override is nil):
  # refused unless that is this session's mode (a workflow ncode cannot find
  # is left to the command's own answer). Refused before anything is written
  # or launched; nil when the command may go on. `conversation_id` is the
  # conversation the command runs in: the shown one for a send, the queue's
  # for a drained item (`note_queued/4`).
  defp resume_mismatch(state, conversation_id, text) do
    with mode when is_binary(mode) <- state.opts[:approval_mode],
         {:ok, command} <- SwarmCode.Commands.parse(text, []) do
      case command do
        %{action: :resume_last} ->
          @resume_run_mismatch

        %{action: :control_workflow, control: :resume, run: handle} ->
          workflow_resume_mismatch(state, conversation_id, handle, mode)

        _other ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp workflow_resume_mismatch(state, conversation_id, handle, mode) do
    alias SwarmCode.Domain.Workflows

    direct =
      case Ecto.UUID.cast(handle) do
        {:ok, run_id} -> Workflows.get_run(run_id)
        :error -> nil
      end

    found =
      if direct,
        do: {:ok, direct},
        else: Workflows.resolve_run(handle, state.opts[:project_id])

    case found do
      {:ok, %{conversation_id: ^conversation_id, approval_override: stored}} ->
        project = SwarmCode.Domain.Projects.get(state.opts[:project_id])

        if resumed_mode(Workflows.resume_override(stored, project), project) == mode,
          do: nil,
          else: @workflow_resume_mismatch

      _not_this_conversations ->
        nil
    end
  rescue
    _ -> @workflow_resume_mismatch
  end

  # The mode a resumed workflow's operations are decided in: its override,
  # else the project's (nil when there is no project: refused).
  defp resumed_mode(mode, _project) when is_binary(mode), do: mode
  defp resumed_mode(nil, %{approval_mode: mode}) when is_binary(mode), do: mode
  defp resumed_mode(_mode, _project), do: nil

  # `/delete` is refused for the same reasons as a delete on the /sessions page: it used
  # to end a paused workflow, stop a running `!cmd` and drop the queued messages unasked.
  @delete_blocked %{
    running:
      "This conversation has unfinished work: running, paused or waiting for you. " <>
        "Stop it first, then delete this conversation.",
    queued: "This conversation has queued messages. Send or remove them first."
  }

  defp dispatch_command(state, id, params, staged?) do
    text = params["text"]

    case delete_blocked(state, state.opts[:conversation_id], text) do
      nil -> dispatch_unblocked(state, id, params, staged?)
      words -> {refuse(id, {:busy, words}, text), state}
    end
  end

  # Why `text`, when it is a `/delete` of that conversation, does not run now.
  defp delete_blocked(state, conversation_id, text) do
    if command_name(text) == "delete",
      do: @delete_blocked[ConversationActs.blocked(conversation_id, act_facts(state))]
  end

  defp dispatch_unblocked(state, id, params, staged?) do
    text = params["text"]
    {images, reports} = taken = staged_for(state, params, staged?)

    answer =
      with {:ok, attachments} <-
             attachment_payloads(Enum.uniq(images ++ params["attachment_refs"])) do
        # pass 89a: a `/model` here ends a serve's override for this conversation only.
        SessionConfiguration.on_behalf(state.opts[:conversation_id], fn ->
          CommandDispatcher.dispatch(
            state.opts[:conversation_id],
            text,
            [research_ids: reports, attachments: attachments] ++
              approval_opts(state) ++ extra_roots_opts(state)
          )
        end)
      end

    # pass 89a (E36): a command's chat turn can be chained onto an automatic
    # compaction too (`/plan`, `/review`, `/goal`, a custom command, …).
    state = note_chain(state, answer, state.opts[:conversation_id], text)
    settle_send(answer, id, text, state, taken)
  end

  defp settle_send(answer, id, text, state, taken) do
    state =
      if match?({:ok, run_id} when is_binary(run_id), answer) or
           match?({:ok, %{type: :started}}, answer),
         do: resume_pause(state),
         else: state

    state = note_started(state, answer)

    case answer do
      {:ok, run_id} when is_binary(run_id) ->
        settle_started(state, id, run_id, taken)

      # These two start a run without a new message.
      {:ok, %{type: :started, command: command, run_id: run_id}}
      when command in ["compact", "resume-run"] ->
        settle_started(state, id, run_id, {[], []})

      {:ok, %{type: :started, run_id: run_id}} ->
        settle_started(state, id, run_id, taken)

      {:ok, %{type: :attached, research_id: research_id}} ->
        {accepted(id, []), %{state | research_ids: Enum.uniq([research_id | state.research_ids])}}

      {:ok, %{type: :attachment_staged, attachment: %{"id" => attachment_id} = attachment}} ->
        :ok =
          CommandLedger.stage_attachment(
            state.opts[:project_id],
            state.opts[:conversation_id],
            attachment_id
          )

        # cli020 C14: the answer names the staged image and its size (the
        # chip shows it).
        {accepted_result(id, [attachment_id], %{
           "kind" => "attachment",
           "attachment" => staged_body(attachment)
         }), staged(state, Enum.uniq([attachment_id | state.attachment_ids]))}

      # cli020 C16: /undo rewinds the newest turn here (the backend stages
      # the prompt's images again).
      {:ok, %{type: :undo, message_id: message_id}} ->
        rewind(state, id, message_id, :both)

      # cli020 C11: /rename.
      {:ok, %{type: :renamed, title: title}} ->
        {accepted(
           id,
           [state.opts[:conversation_id]],
           notice("Conversation", "Renamed “#{title}”.")
         ), refresh(state)}

      # cli021 P1: /profile answers a sentence for the notice line.
      {:ok, %{type: :profile, text: text}} ->
        {accepted(id, [state.opts[:conversation_id]], notice("Profile", text)), refresh(state)}

      {:ok, %{type: :updated, mode: mode}} ->
        {accepted(id, [state.opts[:conversation_id]], notice_feedback(mode)), refresh(state)}

      # Effort review C7: a run that is live keeps its level; say when the new one applies.
      {:ok, %{type: :updated, command: command}} when command in ["effort", "worker_effort"] ->
        {accepted(id, [state.opts[:conversation_id]], effort_notice(state, command)),
         refresh(state)}

      {:ok, %{type: :stopped}} ->
        state = pause_queue(state, :run_control, %{"action" => "stop"})
        {accepted(id, [state.opts[:conversation_id]]), refresh(state)}

      # Review 1019 RC-6: a workflow resumed by `/workflow resume` runs again: it is named, with
      # the started disposition, like a launch (staged attachments are not the resume's).
      {:ok, %{type: :resumed, run_id: run_id}} when is_binary(run_id) ->
        {accepted(id, [run_id], nil, "started"), refresh(state)}

      {:ok, %{type: type}} when type in [:updated, :controlled, :saved] ->
        {accepted(id, [state.opts[:conversation_id]]), refresh(state)}

      {:ok, %{type: :select, subject: :goal, goal: goal}} ->
        feedback = goal_feedback(state.opts[:conversation_id], goal)
        {accepted(id, [], feedback), state}

      # cli020 C8: /search answers rows (and the same lines as text for
      # `--plain`); Enter on a row resumes that conversation.
      {:ok, %{type: :select, subject: :search, options: rows} = answer} ->
        {accepted(id, [], search_feedback(answer[:query] || "", rows)), state}

      {:ok, %{type: :select, subject: subject}} when subject in [:rewind, :research] ->
        {accepted(id, [], navigation_feedback(subject)), state}

      {:ok, %{type: :navigate, destination: :workflows}} ->
        {accepted(id, [], navigation_feedback(:workflows)), state}

      # pass70 C7: `/new`, `/clear`, `/resume <which>` switch this service to
      # the conversation (identifiers: [its id]); the client re-scopes.
      # pass 89a (E29): `/delete` has removed the conversation before it
      # answers the one to switch to; this session never stays on the
      # deleted row (`switch_from_deleted/4`).
      {:ok, %{type: :conversation, conversation_id: target}} ->
        old = state.opts[:conversation_id]

        case claim_switch(state, target) do
          :ok ->
            {accepted(id, [target], navigation_feedback(:conversations)),
             state
             |> switch_conversation(target)
             |> settle_switched_from(old)}

          refusal ->
            if Conversations.get(old) == nil,
              do: switch_from_deleted(state, id, old, target),
              else: {switch_refused(state, id, refusal, "dispatch"), state}
        end

      {:ok, %{type: :navigate, destination: destination}}
      when destination in [:conversations, :changes] ->
        {accepted(id, [], navigation_feedback(destination)), state}

      # cli020 C9/C18: a report with rows (/agents, /cost).
      {:ok, %{type: :report, title: title, text: text, subject: subject, rows: rows}} ->
        {accepted(id, [], rows_feedback(title, text, subject, rows)), state}

      {:ok, %{type: :report, title: title, text: text}} ->
        {accepted(id, [], report_feedback(title, text)), state}

      {:ok, %{type: :project, project_id: project_id, text: text}} ->
        state = state |> refresh() |> toast("success", "Project", text, nil)
        {accepted(id, [project_id], notice("Project", text)), state}

      {:ok, _selection} ->
        {refuse(id, :client_only, text), state}

      # pass 89a (E29): the dispatcher's `/delete` removes the row before it
      # creates the conversation it answers; when that create fails, the
      # session still leaves the deleted row instead of staying on it.
      {:error, reason} ->
        if command_name(text || "") != nil and
             Conversations.get(state.opts[:conversation_id]) == nil,
           do: switch_from_deleted(state, id, state.opts[:conversation_id], nil),
           else: {refuse(id, reason, text), state}
    end
  end

  # A run started: what its message took is staged no more, the rest stays for
  # the next message.
  defp settle_started(state, id, run_id, {images, reports}) do
    consume_staged(state, images)

    {accepted(id, [run_id], removed_notice(state), "started"),
     refresh(%{
       state
       | attachment_ids: state.attachment_ids -- images,
         research_ids: state.research_ids -- reports
     })}
  end

  # pass73 T3/T8: a prompt or a conversation-level command waits for the
  # running turn on the conversation's own queue; it starts when that ends.
  # pass 77 C-FEAT-12: `/add-dir <folder>` adds a read-only folder to this
  # session (in memory; the next chat turn can read it with the file tools).
  defp add_read_root(state, id, text) do
    root = state.opts[:project_root]
    # Gate C-3: the folder follows the command's name as the parser reads it
    # (`/ add-dir <folder>` too, not its "add-dir <folder>").
    {_add_dir, arg} = command_parts(text)

    with {:arg, true} <- {:arg, arg != ""},
         {:ok, dir} <- extra_root(Path.expand(arg, root), root),
         {:room, true} <-
           {:room,
            dir in state.extra_read_roots or length(state.extra_read_roots) < @max_extra_roots} do
      roots = Enum.uniq(state.extra_read_roots ++ [dir])
      words = "Read-only folder added for this session: " <> dir
      {accepted(id, [], notice("Folders", words)), %{state | extra_read_roots: roots}}
    else
      {:arg, false} ->
        words = "/add-dir needs a folder, for example /add-dir ../docs."
        {refuse(id, {:missing_argument, words}, text), state}

      {:room, false} ->
        words = "At most #{@max_extra_roots} extra folders can be added to a session."
        {refuse(id, {:invalid_argument, words}, text), state}

      :error ->
        words =
          "That is not a folder this session can add: it must exist, and not be / or the project."

        {refuse(id, {:invalid_argument, words}, text), state}
    end
  end

  defp enqueue(state, id, text) do
    conversation_id = state.opts[:conversation_id]

    # pass 77 C-BUG-5: one retried IMMEDIATE append, not a read-modify-write.
    case Conversations.append_queued(conversation_id, text) do
      {:ok, updated} ->
        count = length(updated.queued)

        words =
          if count == 1,
            do: "Queued · sends after the running turn",
            else: "Queued (#{count} waiting) · sends after the running turn"

        # pass73 S11: a queued send started no run, so it names none. Clients
        # read the first identifier of an accepted send as the run it
        # started: the terminal aimed Ctrl-C at the conversation id, and a
        # one-shot waited for that "run" to finish.
        {accepted(id, [], notice("Queue", words), "queued"),
         state |> activate_queue(conversation_id) |> refresh()}

      {:error, :database_busy} ->
        {refuse(id, :database_busy, text), state}

      _ ->
        {refuse(id, :operation_failed, text), state}
    end
  end

  defp notice(title, text),
    do: %{
      "kind" => "notice",
      "feature" => nil,
      "title" => title,
      "text" => text,
      "conversation_id" => nil
    }

  defp effort_notice(state, command) do
    if state.opts[:conversation_id] in LiveRuns.conversation_ids() do
      if command == "effort",
        do: notice("Effort", "Applies from the next turn."),
        else: notice("Worker effort", "Applies from the next run.")
    end
  end

  # cli020 finisher: the running turns whose processes are alive. The
  # registry drops a run's entry only after its process is gone, so right
  # after a turn's DOWN its dead pid can still be listed; reading the
  # registry once and skipping dead pids keeps drain_queue/1 and the watch
  # agreeing (two reads raced: the first saw the turn, the second did not,
  # nothing was monitored and the queued prompt waited for ever).
  defp live_turns(conversation_id),
    do: conversation_id |> turn_runs() |> Enum.filter(fn {_id, pid} -> Process.alive?(pid) end)

  # The pids of this conversation's running turns (chat turns and
  # compactions, pass73), each monitored once. With none left (the turn
  # ended meanwhile) the queue drains at once.
  defp watch_queue(state, conversation_id, generation, []) do
    send(self(), {:drain_queue, conversation_id, generation})
    state
  end

  defp watch_queue(state, conversation_id, _generation, turns) do
    pids = Enum.map(turns, &elem(&1, 1))

    queues =
      Enum.reduce(pids, state.queues, fn pid, acc ->
        if Enum.any?(
             QueueState.entry(acc, conversation_id).monitors,
             fn {_ref, watched} -> watched == pid end
           ),
           do: acc,
           else: QueueState.put_monitor(acc, conversation_id, Process.monitor(pid), pid)
      end)

    %{state | queues: queues}
  end

  # Takes the queue's head (the desktop's IMMEDIATE pop, so a desktop window
  # on the same conversation cannot start it twice) and starts it: a prompt
  # as a chat turn, a command (pass73: `/compact`, or anything sent with
  # /queue) through the dispatcher. While a turn runs it waits for its end;
  # after a command that runs no turn the next item starts at once.
  defp drain_queue(state) do
    if closing?(state), do: state, else: activate_queue(state, state.opts[:conversation_id])
  end

  defp activate_queue(state, conversation_id) do
    project_id = state.opts[:project_id]
    state = %{state | queue_exhausted: MapSet.delete(state.queue_exhausted, conversation_id)}

    # A held prompt (popped, not yet stored again) keeps the queue alive, and
    # so does, in a serve backend, a journaled one the database refused at
    # this backend's start (pass 89a, F115): the drain stores it first
    # (`start_journal/3`) and keeps trying until it can.
    held? =
      QueueState.held(QueueState.entry(state.queues, conversation_id)) != [] or
        journal_waits?(state, conversation_id)

    case Conversations.get(conversation_id) do
      %{project_id: ^project_id, queued: queued} when held? or queued not in [nil, []] ->
        {queues, generation} = QueueState.activate(state.queues, conversation_id)

        watch_queue(
          %{state | queues: queues},
          conversation_id,
          generation,
          live_turns(conversation_id)
        )

      _ ->
        remove_queue(state, conversation_id)
    end
  end

  # pass 89a: a serve backend that does not hold the conversation (a claim it
  # could not keep) leaves its queue to the session that does.
  defp drain_queue(state, conversation_id, generation) do
    cond do
      closing?(state) -> state
      drains?(state, conversation_id) -> drain_held_queue(state, conversation_id, generation)
      true -> remove_queue(state, conversation_id)
    end
  end

  defp drain_held_queue(state, conversation_id, generation) do
    project_id = state.opts[:project_id]

    with false <- closing?(state),
         %{generation: ^generation, timer: nil, journal: nil} = entry <-
           QueueState.entry(state.queues, conversation_id),
         %{project_id: ^project_id, queued: queued} <- Conversations.get(conversation_id) do
      turns = live_turns(conversation_id)

      cond do
        # pass 89a (serve backends only, F113): a paused queue that has nothing
        # left (emptied meanwhile) has no work here: its entry goes, so it
        # keeps no backend from retiring.
        claims?(state) and MapSet.member?(state.queue_paused, conversation_id) and
          queued in [nil, []] and QueueState.held(entry) == [] ->
          remove_queue(state, conversation_id)

        # Phase gate A (T4 F101): a paused queue switched away from stays
        # only while its held prompts could not be handed over; it tries
        # again here (`settle_claim/2`).
        MapSet.member?(state.queue_paused, conversation_id) and claims?(state) and
            conversation_id != state.opts[:conversation_id] ->
          settle_claim(state, conversation_id)

        # Gate C (Q3): a paused queue (shown, or outside serve) still holding
        # prompts stores them again at the head, starting nothing, and stays
        # paused; while the database refuses, it keeps trying slowly.
        MapSet.member?(state.queue_paused, conversation_id) ->
          put_back_paused(state, conversation_id, generation, entry)

        turns != [] ->
          watch_queue(state, conversation_id, generation, turns)

        true ->
          pop_and_start(state, conversation_id, generation)
      end
    else
      _ ->
        state
    end
  end

  defp put_back_paused(state, conversation_id, generation, entry) do
    if QueueState.held(entry) == [] do
      state
    else
      case put_back_held(state, conversation_id) do
        {:ok, state} -> state
        {:retry, state} -> keep_held_queue(state, conversation_id, generation)
      end
    end
  end

  # Prompts held in memory go back first. Gate C (F38): a journal still
  # waiting is then handed over by owned work (`start_journal/3`), whose end
  # re-enters this drain; only then is anything popped.
  defp pop_and_start(state, conversation_id, generation) do
    case put_back_held(state, conversation_id) do
      {:ok, state} ->
        if journal_waits?(state, conversation_id),
          do: start_journal(state, conversation_id, generation),
          else: pop_head(state, conversation_id, generation)

      {:retry, state} ->
        retry_queue(state, conversation_id, generation)
    end
  end

  # pass 77 C-BUG-5: prompts held in memory (their put-back met a busy
  # database) go back to the head of the stored queue before anything is
  # popped, last first so they keep their order. Nothing is popped while one
  # is still held.
  defp put_back_held(state, conversation_id) do
    case QueueState.held(QueueState.entry(state.queues, conversation_id)) do
      [] ->
        {:ok, state}

      held ->
        case QueueRecovery.store(conversation_id, held) do
          [] ->
            queues =
              state.queues
              |> QueueState.release(conversation_id)
              |> QueueState.reset(conversation_id)

            {:ok,
             %{
               state
               | queues: queues,
                 queue_unsaved: MapSet.delete(state.queue_unsaved, conversation_id)
             }}

          rest ->
            # RC-13: the once-only warning is not spent again by a failed put-back.
            {:retry, %{state | queues: QueueState.keep_held(state.queues, conversation_id, rest)}}
        end
    end
  end

  # Gate C (F38): the serve's close is checked again before the pop and
  # after it, right before the start (a pop can wait on a busy database): a
  # prompt popped once the close began goes back to the head, or is held for
  # `terminate/2`'s hand-over when the database refuses it.
  defp pop_head(state, conversation_id, generation) do
    if closing?(state) do
      state
    else
      state = join_stopped_shell(state, conversation_id)

      case Conversations.pop_queued(conversation_id) do
        {:ok, text, conversation} ->
          if closing?(state),
            do: closed_pop(state, conversation_id, text),
            else: start_popped(state, conversation_id, generation, conversation, text)

        {:error, _busy} ->
          retry_queue(state, conversation_id, generation)

        _empty ->
          remove_queue(state, conversation_id)
      end
    end
  end

  defp start_popped(state, conversation_id, generation, conversation, text) do
    answer = start_queued(conversation, text, state)

    # pass 89a (E29): a queued `/delete` removed the conversation (its
    # answer, whatever it is, is about a row that is gone).
    if command_name(text) != nil and Conversations.get(conversation_id) == nil,
      do: queued_delete(state, conversation_id, answer),
      else: started_queued(state, conversation_id, generation, text, answer)
  end

  defp closed_pop(state, conversation_id, text) do
    state = %{state | closing: true}

    case Conversations.requeue_head(conversation_id, text) do
      {:ok, _} -> state
      {:error, :not_found} -> state
      {:error, _busy} -> %{state | queues: QueueState.hold(state.queues, conversation_id, text)}
    end
  end

  # pass 89a (E29): the queue's conversation was deleted by its own queued
  # `/delete`. Its stored queue went with it; this process keeps nothing of
  # it (`forget_deleted/2`). When it was the shown one, the session moves
  # on as a typed `/delete` does (`deleted_target/3`), saying where in a
  # toast (`moved_toast/2`), or ends with nowhere to go (`strand/2`, the
  # drain's `continue/1`).
  defp queued_delete(state, conversation_id, answer) do
    target =
      case answer do
        {:ok, %{type: :conversation, conversation_id: target}} -> target
        _other -> nil
      end

    if conversation_id == state.opts[:conversation_id] do
      case deleted_target(state, conversation_id, target) do
        {:ok, to, kind} ->
          words = deleted_words(state, kind, target, @deleted_queued)

          # The move ends every shell watch with what it had queued, and a queue also
          # runs before a screen watches: the next shell watch is told (`moved_toast/2`).
          %{move_off_deleted(state, conversation_id, to) | moved: {words, to}}

        :none ->
          strand(state, conversation_id)
      end
    else
      forget_deleted(state, conversation_id)
    end
  end

  defp started_queued(state, conversation_id, generation, text, answer) do
    case answer do
      {:ok, _} = answer ->
        queues = QueueState.reset(state.queues, conversation_id)

        state =
          %{state | queues: queues}
          |> note_queued(answer, conversation_id, text)
          |> refresh_queue(conversation_id)

        drain_queue(state, conversation_id, generation)

      {:error, reason} when reason in [:database_busy, :operation_failed] ->
        # A prompt is never lost: back at the head in one retried IMMEDIATE
        # write, or held in memory until that write can be made.
        case Conversations.requeue_head(conversation_id, text) do
          {:ok, _} ->
            retry_queue(state, conversation_id, generation)

          {:error, :not_found} ->
            remove_queue(state, conversation_id)

          {:error, _busy} ->
            queues = QueueState.hold(state.queues, conversation_id, text)
            retry_queue(%{state | queues: queues}, conversation_id, generation)
        end

      {:error, reason} ->
        # It can never start (nothing to compact, an unknown command):
        # it leaves the queue, and the toast says why.
        {_code, words} = refusal(reason, text)

        state
        |> toast("error", "Queue", "A queued message did not start: " <> words, nil)
        |> refresh_queue(conversation_id)
        |> drain_queue(conversation_id, generation)
    end
  end

  # pass 89a gate C (round 3): a drained item's run is this backend's own
  # (E31: its messages may join it) and its chain is followed (E36) only when
  # it runs under this session's `--approval`. A queued `/resume-run` (left
  # by another session, say the desktop's Option-Enter before it quit)
  # resumes under the project's mode, and a queued `/workflow resume` under
  # the workflow's own (`resume_mismatch/3`): it still starts, as whoever
  # queued it asked, but it is another session's turn, so a message of this
  # session is refused there instead of steered into it. A chained turn joins
  # `started_runs` through its link (`resolve_chain_links/1`), so neither is
  # noted.
  defp note_queued(state, answer, conversation_id, text) do
    if resume_mismatch(state, conversation_id, text) == nil do
      state
      |> note_chain(answer, conversation_id, text)
      |> note_started(answer)
    else
      state
    end
  end

  # A retry is a run of its own: it is never said to a turn that runs (a goal,
  # another chat turn), as a typed message could be, and it takes nothing that is
  # staged for the composer's next message.
  defp retry_run(state, id, run) do
    # What an earlier send said about a staged image is not this one's to say.
    state = %{state | staged_removed: false}

    case first_attempt(run.id) do
      nil -> {refuse(id, {:not_retryable, @first_attempt_gone}, "", "run.retry"), state}
      row -> retry_attempt(state, id, row)
    end
  end

  # A resumed run's own message says only `/resume`: what was asked is what the
  # first of the runs it continues was asked. nil when that one was deleted.
  defp first_attempt(run_id) do
    case Conversations.get_run(run_id) do
      %{resumed_from_run_id: earlier} when is_binary(earlier) -> first_attempt(earlier)
      row -> row
    end
  end

  defp retry_attempt(state, id, row) do
    conversation_id = state.opts[:conversation_id]
    # An automatic compaction has no message, and its prompt is the command it ran.
    text = launch_text(conversation_id, row.id) || if(row.kind == "compact", do: row.prompt)
    command = command_name(text || "")

    cond do
      command in @waits_for_turn and turn_runs(conversation_id) != [] ->
        enqueue(state, id, text)

      command != nil ->
        send_command(state, id, retry_params(text), false)

      text == nil and row.kind == "swarm" ->
        settle_send(
          Engine.start_swarm(
            SessionConfiguration.overlay(Conversations.get!(conversation_id)),
            row.prompt || "",
            approval_opts(state)
          ),
          id,
          row.prompt || "",
          state,
          {[], []}
        )

      # A turn waits for the summary of a compaction, as a typed message does (the
      # queue starts it as a turn of its own too).
      text != nil and compacting?(conversation_id) ->
        enqueue(state, id, text)

      true ->
        start_turn(state, id, retry_params(text || row.prompt || ""), [], false)
    end
  end

  defp retry_params(text), do: %{"text" => text, "attachment_refs" => []}

  defp compacting?(conversation_id),
    do: runs_of(conversation_id, ["compact"]) ++ LiveRuns.chains(conversation_id) != []

  # The user message that launched `run_id` (not a steer, not a side reply).
  defp launch_text(conversation_id, run_id) do
    alias SwarmCode.Domain.Conversations.Message

    Repo.one(
      from(m in Message,
        where:
          m.conversation_id == ^conversation_id and m.run_id == ^run_id and m.role == "user" and
            is_nil(m.reply_to_run_id),
        order_by: [asc: m.position],
        limit: 1,
        select: m.content
      )
    )
    |> case do
      text when is_binary(text) -> if String.trim(text) == "", do: nil, else: text
      _ -> nil
    end
  end

  @doc false
  # cli020 C1: the queue's revision, the first 16 hex of sha256 over its full
  # texts joined by the unit separator.
  def queue_revision(texts) when is_list(texts),
    do:
      :crypto.hash(:sha256, Enum.join(texts, "\x1f"))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

  defp edit_queue(conversation_id, revision, edit) do
    alias SwarmCode.Domain.Conversations.Conversation

    outcome =
      Repo.retry(:queue_edit, fn ->
        Repo.transaction(
          fn ->
            with %Conversation{} = conversation <- Repo.get(Conversation, conversation_id),
                 queued = conversation.queued || [],
                 true <- queue_revision(queued) == revision || :stale,
                 {:ok, rest} <- queue_after(queued, edit) do
              conversation |> Conversation.changeset(%{queued: rest}) |> Repo.update!()
            else
              nil -> Repo.rollback(:not_found)
              :stale -> Repo.rollback({:stale, "The queue changed · look again."})
              {:error, reason} -> Repo.rollback(reason)
            end
          end,
          mode: :immediate
        )
      end)

    case outcome do
      {:ok, conversation} -> {:ok, conversation}
      {:error, {:stale, _} = reason} -> {:error, reason}
      {:error, reason} when reason in [:not_found, :invalid_argument] -> {:error, reason}
      _ -> {:error, :database_busy}
    end
  end

  defp queue_after(_queued, :clear), do: {:ok, []}

  defp queue_after(queued, {:drop, n}) when n <= length(queued),
    do: {:ok, List.delete_at(queued, n - 1)}

  defp queue_after(_queued, _edit), do: {:error, :invalid_argument}

  # A stop of a turn while prompts wait pauses them; with nothing queued
  # there is nothing to hold back.
  defp pause_queue(state, :run_control, %{"action" => "stop"}) do
    conversation_id = state.opts[:conversation_id]

    if Conversations.queued?(conversation_id),
      do: %{state | queue_paused: MapSet.put(state.queue_paused, conversation_id)},
      else: state
  end

  defp pause_queue(state, _operation, _params), do: state

  defp resume_pause(state),
    do: %{state | queue_paused: MapSet.delete(state.queue_paused, state.opts[:conversation_id])}

  # cli020 fix S1: a queued item starts with the session's `--approval` mode
  # like a send does (`approval_opts/1`, [] outside `ncode -p`); a prompt also
  # carries the session overlay (pass 77 C-BUG-12, `chat_turn_opts/2`).
  defp start_queued(conversation, text, state) do
    safe_start(fn ->
      # A queued `/delete` is refused as a typed one is; what waits behind it stays.
      if words = delete_blocked(state, conversation.id, text),
        do: {:error, {:busy, words}},
        else: start_unblocked(conversation, text, state)
    end)
  end

  defp start_unblocked(conversation, text, state) do
    if command_name(text) != nil do
      SessionConfiguration.on_behalf(conversation.id, fn ->
        CommandDispatcher.dispatch(
          conversation.id,
          text,
          [research_ids: [], attachments: []] ++ approval_opts(state) ++ extra_roots_opts(state)
        )
      end)
    else
      # A prompt is never dropped: any failure puts it back to be retried.
      case Engine.start_chat_turn(
             SessionConfiguration.overlay(conversation),
             text,
             [],
             chat_turn_opts(state, [])
           ) do
        {:ok, _} = ok -> ok
        {:error, _} -> {:error, :operation_failed}
      end
    end
  end

  # pass 77 C-BUG-5: a queued item that raises (or exits) is a failed start
  # like any other, so the popped prompt is put back instead of lost. The log
  # line names the failure, never the prompt.
  @doc false
  def safe_start(fun) do
    fun.()
  catch
    kind, reason ->
      Logger.error(
        "queue: a queued item raised: " <> CrashReport.format(kind, reason, __STACKTRACE__)
      )

      {:error, :operation_failed}
  end

  # pass71 F8: a start refused by a passing condition (a busy database under
  # load, the engine still tearing down the turn before) put the prompt back
  # and armed nothing, so it waited for ever; it is retried a few times first.
  @queue_retry_ms 250
  defp retry_queue(state, conversation_id, generation) do
    case QueueState.retry(state.queues, conversation_id) do
      {queues, :retry} ->
        timer =
          :erlang.start_timer(
            @queue_retry_ms,
            self(),
            {:queue_retry, conversation_id, generation}
          )

        %{state | queues: QueueState.put_timer(queues, conversation_id, timer)}

      {_, :exhausted} ->
        if QueueState.held(QueueState.entry(state.queues, conversation_id)) == [] and
             not journal_waits?(state, conversation_id),
           do: exhausted_queue(state, conversation_id),
           else: keep_held_queue(state, conversation_id, generation)
    end
  end

  # pass 89a (F115): a serve backend's journaled head (`start_journal/3`) is
  # the only copy of an accepted prompt, like a held one: past the retry
  # budget its queue stays and tries again slowly, until the journal is stored
  # and the queue drains in order.
  defp journal_waits?(state, conversation_id),
    do: claims?(state) and QueueRecovery.pending?(conversation_id)

  defp exhausted_queue(state, conversation_id) do
    state = remove_queue(state, conversation_id)

    %{state | queue_exhausted: MapSet.put(state.queue_exhausted, conversation_id)}
    |> toast("error", "Queue", "The queued prompt could not start.", nil)
  end

  # pass 77 C-BUG-5: a held prompt is the only copy, so the queue stays and
  # tries again slowly; the user is told once.
  @queue_held_retry_ms 5_000
  defp keep_held_queue(state, conversation_id, generation) do
    {queues, told} = QueueState.warn(state.queues, conversation_id)

    timer =
      :erlang.start_timer(
        @queue_held_retry_ms,
        self(),
        {:queue_retry, conversation_id, generation}
      )

    state = %{state | queues: QueueState.put_timer(queues, conversation_id, timer)}

    if told == :first,
      do:
        toast(
          state,
          "warning",
          "Queue",
          "A queued prompt could not be put back yet; ncode keeps it and tries again.",
          nil
        ),
      else: state
  end

  defp refresh_queue(state, conversation_id) do
    if conversation_id == state.opts[:conversation_id], do: refresh(state), else: state
  end

  # pass 89a (serve backends only, F113): an entry that goes while it holds
  # prompts (their start and put-back failed: the only copies) hands them over
  # first, journaled and stored again at the head of the queue
  # (`QueueRecovery.hand_over/2`, serialized per conversation, F111), as a
  # stopping backend does: a switch away from a paused queue, or a drain this
  # backend may not run, never drops an accepted prompt.
  #
  # Phase gate A (T4 F101): prompts the hand-over could neither journal nor
  # store stay held here with their entry and the claim, and the hand-over is
  # tried again slowly (`keep_unsaved/4`): nothing accepted is dropped.
  defp remove_queue(state, conversation_id) do
    entry = QueueState.entry(state.queues, conversation_id)

    case hand_over_held(state, conversation_id, entry) do
      :ok ->
        if entry, do: cancel_queue_effects(entry)

        state = %{
          state
          | queues: QueueState.remove(state.queues, conversation_id),
            queue_unsaved: MapSet.delete(state.queue_unsaved, conversation_id)
        }

        # pass 89a: the last work for a conversation switched away from: its
        # claim goes (B9: unless a `!cmd` typed there still runs).
        if claims?(state) and conversation_id != state.opts[:conversation_id] and
             not shell_in?(state, conversation_id),
           do: Claim.release(conversation_id)

        state

      {:error, {:unsaved, texts}} ->
        keep_unsaved(state, conversation_id, entry, texts)
    end
  end

  defp hand_over_held(state, conversation_id, entry) do
    case QueueState.held(entry) do
      [_ | _] = texts ->
        if claims?(state), do: QueueRecovery.hand_over(conversation_id, texts), else: :ok

      [] ->
        :ok
    end
  end

  defp keep_unsaved(state, conversation_id, entry, texts) do
    if entry.timer, do: Process.cancel_timer(entry.timer)

    queues =
      state.queues
      |> QueueState.keep_held(conversation_id, texts)
      |> QueueState.put_timer(conversation_id, nil)

    state = %{
      state
      | queues: queues,
        queue_unsaved: MapSet.put(state.queue_unsaved, conversation_id)
    }

    keep_held_queue(state, conversation_id, entry.generation)
  end

  # Review 1019 RC-3: a held prompt is the only copy of an accepted message, so a stopping
  # backend journals it and tries to store it again (`QueueRecovery`); the next start finishes
  # what the database refused.
  defp keep_held_prompts(state) do
    for {conversation_id, entry} <- state.queues.entries,
        texts = QueueState.held(entry),
        texts != [] do
      case QueueRecovery.hand_over(conversation_id, texts) do
        :ok ->
          :ok

        {:error, {:unsaved, unsaved}} ->
          Logger.error(
            "persisted backend: could not save #{length(unsaved)} held prompts at shutdown"
          )
      end
    end

    :ok
  end

  defp cancel_queue_effects(entry) do
    Enum.each(entry.monitors, fn {ref, _} -> Process.demonitor(ref, [:flush]) end)
    if entry.timer, do: Process.cancel_timer(entry.timer)
  end

  defp switch_conversation(state, id) do
    if id == state.opts[:conversation_id] do
      state
    else
      # pass71 S2: reads of the old conversation are answered as queries
      # against it are now: not allowed.
      # An act of the /sessions page is not of the old conversation: it goes on.
      state = cancel_jobs(state, wire_error(:not_allowed), &(not &1.keep))
      Events.unsubscribe(state.opts[:conversation_id])
      Events.subscribe(id)
      # pass74 S1-10 (M3): the conversation shown now is the one kept back.
      SwarmCode.Domain.UIState.opened(id)

      # Watches of the whole project (the shell, the activity list) now show
      # another conversation: they re-snapshot. Watches of the old
      # conversation hear nothing more; their client re-scopes them.
      watches =
        Enum.reduce(state.watches, state.watches, fn {{connection, ref} = key, entry}, acc ->
          if entry.scope.kind in [:global, :project] do
            send(connection, {:service_resync, self(), ref})
            Process.demonitor(entry.monitor, [:flush])
            Map.delete(acc, key)
          else
            acc
          end
        end)

      reload(%{
        release_shell(%{state | watches: watches})
        | opts: Keyword.put(state.opts, :conversation_id, id),
          watches: watches,
          runs: %{},
          copied: [],
          order: [],
          streams: %{},
          changes: %{},
          verdicts: %{},
          metadata: nil,
          research_ids: [],
          attachment_ids: CommandLedger.staged_attachments(state.opts[:project_id], id),
          refresh_pending: false,
          full_pending: false,
          partial: nil,
          inputs: nil,
          diff_cache: %{},
          diff_order: [],
          change_facts: %{},
          facts_missing: [],
          facts_job: cancel_facts_job(state.facts_job, state.task_supervisor),
          facts_failed: MapSet.new(),
          settings_session: SettingsDeltas.session_values(Conversations.get(id))
      })
      # cli020 C1 (bugs-7): its queue waits behind its own live turn, or
      # drains now when none runs.
      |> tap(fn _ -> send(self(), {:drain_queue, id}) end)
      |> tap(fn state -> with pid when is_pid(pid) <- state.vitals, do: Vitals.focus(pid, id) end)
      |> sync_vitals()
    end
  end

  # A read of the /sessions page as a job: its body, or the error it answers.
  defp read_job(kind, id, work) do
    finish = fn
      {:ok, body}, next ->
        answer = Map.merge(body, %{"request_id" => id, "state" => "ready", "error" => nil})
        {result(response_kind(kind), answer), next}

      {:error, code}, next ->
        {wire_error(code), next}
    end

    {:job, %{key: kind, replace: true, work: work, finish: finish}}
  end

  defp response_kind(:conversations_page), do: "conversations_page"
  defp response_kind(:conversations_preview), do: "conversation_preview"

  # What only this process knows of the sessions an act may delete.
  defp act_facts(state) do
    held = for {id, %{held: [_ | _]}} <- state.queues.entries, into: MapSet.new(), do: id

    %{
      current_id: state.opts[:conversation_id],
      queued: held,
      shell: state.shell && state.shell.conversation_id,
      claims?: claims?(state)
    }
  end

  defp act_answer(id, result) do
    accepted_result(id, result.made, ConversationActs.body(result))
  end

  # The rows an act deleted go from this process too, and every /sessions page and Home
  # of this backend reads again.
  defp acted(state, deleted),
    do: deleted |> Enum.reduce(state, &forget_deleted(&2, &1)) |> arm_home_stale()

  defp conversation_list(rows, more?, cursor, id, state) do
    # The conversations with a running run: one registry select.
    live = MapSet.new(LiveRuns.conversation_ids())

    waiting =
      Questions.list()
      |> Enum.frequencies_by(& &1.conversation_id)

    current = state.opts[:conversation_id]

    items =
      Enum.map(rows, fn row ->
        {runs, finished} = row.stats

        %{
          "id" => row.id,
          "title" => preview(row.title || "", 256),
          "created_at" => ms(row.inserted_at) || 0,
          "updated_at" => ms(row.updated_at) || 0,
          "run_count" => runs,
          "live" => MapSet.member?(live, row.id),
          "waiting" => Map.get(waiting, row.id, 0),
          "unread" => unread?(row.last_seen_at, finished),
          "current" => row.id == current,
          # cli020 C19: what the conversation was last asked.
          "last_prompt" => Map.get(row, :last_prompt)
        }
      end)

    %{
      "project" => project_label(state.opts[:project_id]),
      "current_id" => current,
      "items" => items,
      "state" => "idle",
      "before_cursor" => if(cursor && items != [], do: hd(items)["id"]),
      "after_cursor" => if(more? and items != [], do: List.last(items)["id"]),
      "request_id" => id,
      "error" => nil,
      "presence" => if(cursor || more?, do: "off_window", else: "covered"),
      "covered_ids" => Enum.map(items, & &1["id"]),
      "through_sequence" => 0
    }
  end

  defp unread?(_seen, nil), do: false
  defp unread?(nil, _finished), do: true

  defp unread?(seen, finished) do
    case {ms(seen), ms(finished)} do
      {seen, finished} when is_integer(seen) and is_integer(finished) -> finished > seen
      _ -> false
    end
  end

  defp project_label(project_id) do
    case Projects.get(project_id) do
      %{} = project -> project_name(%{project: project})
      _ -> nil
    end
  end

  # cli020 fix S3: `trusted: true` is `/trust`; a picked mode is the consent
  # the desktop takes it for (`ApprovalPick`), and its notice says so.
  defp pick_or_trust(project, %{"trusted" => true} = params) do
    with {:ok, project} <- Projects.trust(project),
         {:ok, project} <- set_mode(project, params["approval_mode"]),
         do: {:ok, project, nil}
  end

  defp pick_or_trust(project, %{"approval_mode" => mode})
       when mode in ["read_only", "auto", "full_access"],
       do: ApprovalPick.pick(project, mode)

  defp pick_or_trust(project, _params), do: {:ok, project, nil}

  defp set_mode(project, mode) when mode in ["read_only", "auto", "full_access"],
    do: Projects.update(project, %{approval_mode: mode})

  defp set_mode(project, _), do: {:ok, project}

  defp project_notice(project, %{"approval_mode" => mode}) when is_binary(mode),
    do: "Approval mode: " <> mode_words(project.approval_mode)

  defp project_notice(project, _),
    do: "Project trusted; approval mode " <> mode_words(project.approval_mode)

  defp mode_words("read_only"), do: "read-only"
  defp mode_words("full_access"), do: "full access"
  defp mode_words(mode), do: to_string(mode)

  defp first_run_notice(text) when is_binary(text) and text != "", do: preview(text, 1024)
  defp first_run_notice(_), do: nil

  defp first_run_toast(%{first_run_notice: text} = state, "shell") when is_binary(text),
    do: toast(%{state | first_run_notice: nil}, "info", "First run", text, nil)

  defp first_run_toast(state, _slot), do: state

  # The move off a session its queued `/delete` deleted (`queued_delete/3`), told
  # once, while the session it went to is still the shown one.
  defp moved_toast(%{moved: {words, to}} = state, "shell") do
    state = %{state | moved: nil}

    if state.opts[:conversation_id] == to,
      do: toast(state, "info", "Conversation", words, nil, to),
      else: state
  end

  defp moved_toast(state, _slot), do: state

  # pass70 C1: a transient notice for the shell watch.
  defp toast(state, level, title, text, run_id, conversation_id \\ nil) do
    toast_id = Ecto.UUID.generate()
    revision = state.revision + 1

    broadcast(%{state | revision: revision}, %{
      "kind" => "toast",
      "entity_id" => toast_id,
      "run_id" => nil,
      "conversation_id" => nil,
      "channel" => nil,
      "attempt_id" => nil,
      "text" => nil,
      "body" => %{
        "id" => toast_id,
        "level" => level,
        "title" => preview(title, 200),
        "text" => preview(text, 1024),
        "run_id" => run_id,
        "conversation_id" => conversation_id,
        "at" => System.system_time(:millisecond),
        "revision" => revision
      },
      "sequence" => 0,
      "revision" => revision
    })
  end

  defp schedule_refresh(state), do: arm_refresh(%{state | full_pending: true, partial: nil})

  # pass71 S6: a partial refresh accumulates the runs and nodes of the ticks
  # coalesced into it; a pending full reload already covers them.
  defp schedule_partial(state, runs, nodes, op_dirty \\ [])

  defp schedule_partial(%{full_pending: true} = state, _runs, _nodes, _op_dirty),
    do: arm_refresh(state)

  defp schedule_partial(state, runs, nodes, op_dirty) do
    partial = state.partial || %{runs: MapSet.new(), nodes: MapSet.new(), op_dirty: MapSet.new()}
    existing_dirty = Map.get(partial, :op_dirty, MapSet.new())

    arm_refresh(%{
      state
      | partial: %{
          runs: MapSet.union(partial.runs, MapSet.new(runs)),
          nodes: MapSet.union(partial.nodes, MapSet.new(nodes)),
          op_dirty: MapSet.union(existing_dirty, MapSet.new(op_dirty))
        }
    })
  end

  @live_texts 512
  @live_text_bytes 1_280

  # Runs in frames: the engine stores what a model call wrote when the call ends,
  # and until then only sends it. Which ids are open model calls is known at the
  # next projection, which forgets the others (`open_live_text/2`).
  defp hold_live_text(state, patches) do
    held =
      Enum.reduce(patches, state.live_text, fn
        {id, %{detail: text}}, held
        when is_binary(id) and is_binary(text) and byte_size(text) <= @live_text_bytes and
               (is_map_key(held, id) or map_size(held) < @live_texts) ->
          # A provider can cut a character in two; the regex would raise on it.
          case String.valid?(text) && PanelFacts.live_text(text, held[id]) do
            kept when is_binary(kept) -> Map.put(held, id, kept)
            _ -> held
          end

        _, held ->
          held
      end)

    %{state | live_text: held}
  end

  defp open_live_text(held, panel) do
    open = for {_agent, ops} <- panel.ops, op <- ops, writes?(op), do: op.id
    Map.take(held, open)
  end

  # Its column may still say what it waited for when it was asked again.
  defp put_live_text(ops, held) do
    Enum.map(ops, fn op ->
      if writes?(op) and is_map_key(held, op.id), do: %{op | detail: held[op.id]}, else: op
    end)
  end

  defp writes?(op), do: op.op_type == "llm" and op.status == "running"

  # pass75: a status timer fired: the decision runs again for its agent when
  # the last projection still holds it and its run.
  defp summarize_due(%{inputs: nil} = state, _agent_id), do: state

  defp summarize_due(state, agent_id) do
    node = Enum.find(state.inputs.agents, &(&1.id == agent_id))
    row = node && Enum.find(state.inputs.rows, &(&1.id == node.run_id))

    if row && lines_seen?(state, row.id),
      do: summarize_one(state, node, row, System.system_time(:millisecond)),
      else: state
  end

  # pass75 (the Summarizer): after every reload, each projected agent of a
  # live run may get one AI status line (AgentStatus decides); the agents of
  # a run that ended lose their call in flight and timer. Never on a page.
  # Each line is a model call, so none is asked for while nobody sees it: the
  # next watch that shows it starts them again.
  defp summarize_agents(%{inputs: nil} = state), do: state

  defp summarize_agents(state) do
    if Application.get_env(:swarm_code_daemon, :summarize_agents, true) do
      now = System.system_time(:millisecond)
      rows = Map.new(state.inputs.rows, &{&1.id, &1})

      # An agent without its run row counts as ended too.
      ended =
        for node <- state.inputs.agents,
            Map.get(rows[node.run_id] || %{}, :status) not in ["running", "waiting_user"],
            do: node.id

      state = %{
        state
        | agent_status: AgentStatus.cancel(state.agent_status, ended, state.task_supervisor)
      }

      seen = for {id, row} <- rows, lines_seen?(state, id), into: %{}, do: {id, row}

      Enum.reduce(state.inputs.agents, state, fn node, acc ->
        case seen[node.run_id] do
          nil -> acc
          row -> summarize_one(acc, node, row, now)
        end
      end)
    else
      state
    end
  end

  # A line goes to the watches that get the updates of its run's agents. A
  # connection whose terminal closed has none, though it stays until its last
  # request is answered.
  defp lines_seen?(state, run_id) do
    state.agent_lines and
      Enum.any?(state.watches, fn {_key, entry} ->
        reaches?(state, entry, "agent_update", run_id)
      end)
  end

  defp summarize_one(state, node, row, now) do
    ops = Map.get(Map.get(state.inputs, :panel_ops) || %{}, node.id, [])

    agent = %{
      id: node.id,
      role: node.role,
      key: AgentStatus.fact_key(node, ops, now),
      stopped?: PanelFacts.turn_limit?(node) or node.status == "failed"
    }

    run = %{id: row.id, status: row.status, kind: presentation_kind(row)}

    state =
      case AgentStatus.decide(state.agent_status, agent, run, now) do
        {:call, status, seq} ->
          Logger.info("agent status: run #{row.id} call #{Map.get(status.calls, row.id)}/120")
          start_summary(%{state | agent_status: status}, node, AgentStatus.notes(node, ops), seq)

        {:wait, status, ms} ->
          arm_status_timer(%{state | agent_status: status}, node.id, ms)

        {:skip, status} ->
          %{state | agent_status: status}
      end

    # Crossing into quiet changes the facts: a timer re-runs the decision then,
    # for an agent that can get a line at all (never a lead or an ended run's).
    anchor = PanelFacts.anchor(ops)

    if node.status in ["running", "retrying"] and is_integer(anchor) and
         now - anchor < 60_000 and not Map.has_key?(state.agent_status.timers, node.id) and
         AgentStatus.eligible?(state.agent_status, agent, run),
       do: arm_status_timer(state, node.id, 60_000 - (now - anchor)),
       else: state
  end

  # One owned, correlated task per call; the model, cli.json and the
  # conversation are read inside it, never in this process.
  defp start_summary(state, node, notes, seq) do
    work = state.work
    conversation_id = state.opts[:conversation_id]
    supervisor = state.task_supervisor
    backend = self()
    %{id: agent_id, run_id: run_id} = node

    # Asked by a call that had to wait: its last watch may be gone by then.
    seen? = fn -> GenServer.call(backend, {:lines_seen, run_id}, :infinity) end

    # What the call used is counted by a task of its own: the end of the run
    # ends this one, and a busy run would hold the line back.
    bill = fn model, usage ->
      Task.Supervisor.start_child(supervisor, fn -> AgentStatus.bill(run_id, model, usage) end)
    end

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        outcome = run_summarize(work, notes, conversation_id, seen?, bill)
        {:agent_summary, {run_id, agent_id}, seq, outcome}
      end)

    %{
      state
      | agent_status: AgentStatus.started(state.agent_status, agent_id, seq, task.ref, task.pid)
    }
  end

  defp run_summarize(work, notes, conversation_id, seen?, bill) do
    with true <- cli_summaries_on?(),
         %SwarmCode.Domain.Conversations.Conversation{} = conversation <-
           Conversations.get(conversation_id),
         # The model this session runs, `--model` included.
         conversation = SessionConfiguration.overlay(conversation),
         {:ok, model} <- SwarmCode.Domain.Providers.effective_model(conversation, :chat),
         {:ok, text, usage} <- work.summarize.(notes, model, seen?) do
      bill.(model.model, usage)
      AgentStatus.accept(text, notes)
    else
      false -> {:error, :off}
      nil -> {:error, :no_conversation}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected, other}}
    end
  end

  # The user's switch (cli.json `agent_summaries`, `/panel summaries`).
  defp cli_summaries_on? do
    path = Path.join(SwarmCode.Domain.Paths.config_dir(), "cli.json")
    SwarmCode.Settings.CliFile.read_all(path).values |> Map.get("agent_summaries", true) != false
  rescue
    _ -> true
  end

  defp arm_status_timer(state, agent_id, ms) do
    ref = :erlang.start_timer(max(ms, 0), self(), {:agent_status_due, agent_id})
    {old, status} = AgentStatus.put_timer(state.agent_status, agent_id, ref)
    if old, do: Process.cancel_timer(old)
    %{state | agent_status: status}
  end

  defp arm_refresh(%{refresh_pending: true} = state), do: state

  defp arm_refresh(state) do
    Process.send_after(self(), :refresh_projection, 20)
    %{state | refresh_pending: true}
  end

  # One toast when another conversation starts waiting (not per request: a
  # conversation already waiting is already told).
  # pass 89a (B11): a serve session is told of its own project's only.
  defp waiting_elsewhere(state) do
    waits = Questions.list() |> Elsewhere.of_project(elsewhere_project(state)) |> Enum.take(200)
    current = state.opts[:conversation_id]

    fresh =
      waits
      |> Enum.reject(fn wait ->
        wait.conversation_id == current or
          MapSet.member?(state.waiting_seen, wait.conversation_id)
      end)
      |> Enum.uniq_by(& &1.conversation_id)

    state = %{state | waiting_seen: MapSet.new(waits, & &1.conversation_id)}

    Enum.reduce(fresh, state, fn wait, acc ->
      what = if wait.kind == :approval, do: "an approval", else: "an answer"

      toast(
        acc,
        "waiting",
        "Waiting for you",
        conversation_title(wait.conversation_id) <> " needs " <> what,
        wait.run_id,
        wait.conversation_id
      )
    end)
  end

  # pass76: the session's live runs (`total`, which the quit confirmation
  # counts) and the live runs and waits of the other conversations. A trigger
  # (a run of any conversation changed status, a wait appeared or went) arms
  # one settle timer; a status event can reach us before the run is registered
  # or before its process is gone, so the settled reading is checked once
  # more, and then every 2 s while a run lives. Nothing is read or armed
  # unless a client is on the shell watch. The timer is this process's own and
  # `terminate/2` cancels it.
  @elsewhere_settle_ms 250
  @elsewhere_recheck_ms 2_000

  defp arm_elsewhere(%{elsewhere_timer: {_ref, :settle}} = state), do: state

  defp arm_elsewhere(state) do
    if shell_watch?(state) do
      cancel_elsewhere(state)
      %{state | elsewhere_timer: elsewhere_timer(@elsewhere_settle_ms, :settle)}
    else
      state
    end
  end

  defp shell_watch?(state), do: Enum.any?(state.watches, fn {_key, e} -> e.slot == "shell" end)

  defp elsewhere_timer(ms, kind), do: {:erlang.start_timer(ms, self(), :elsewhere_due), kind}

  defp cancel_elsewhere(%{elsewhere_timer: {ref, _kind}}), do: Process.cancel_timer(ref)
  defp cancel_elsewhere(_state), do: :ok

  defp publish_elsewhere(state, kind) do
    if shell_watch?(state) do
      facts = elsewhere_facts(state)
      state = if facts == state.elsewhere, do: state, else: send_elsewhere(state, facts)

      if kind == :settle or facts.total > 0,
        do: %{state | elsewhere_timer: elsewhere_timer(@elsewhere_recheck_ms, :recheck)},
        else: state
    else
      state
    end
  end

  # `state.elsewhere` is what every shell watch was last told. The first shell
  # watch takes the facts as they are now (its snapshot says exactly these) and
  # later deltas are measured against them; the last one leaving drops them.
  defp baseline_elsewhere(%{elsewhere: nil} = state, "shell"),
    do: %{state | elsewhere: elsewhere_facts(state)}

  defp baseline_elsewhere(state, _slot), do: state

  defp release_shell(state) do
    if shell_watch?(state) do
      state
    else
      cancel_elsewhere(state)
      cancel_researches(state)

      %{
        state
        | elsewhere: nil,
          elsewhere_timer: nil,
          researches: %{state.researches | timer: nil, again?: false}
      }
    end
  end

  defp elsewhere_body(state),
    do: Elsewhere.body(state.elsewhere || elsewhere_facts(state))

  # pass 89a (B11): one serve VM runs the sessions of several projects; a
  # serve session's facts are its own project's. Outside serve they stay the
  # whole VM's, which is what its quit stops.
  defp elsewhere_facts(state),
    do: Elsewhere.facts(state.opts[:conversation_id], elsewhere_project(state))

  defp elsewhere_project(state), do: if(claims?(state), do: state.opts[:project_id])

  defp send_elsewhere(state, facts) do
    revision = state.revision + 1

    broadcast(%{state | revision: revision, elsewhere: facts}, %{
      "kind" => "elsewhere",
      "entity_id" => nil,
      "run_id" => nil,
      "conversation_id" => nil,
      "channel" => nil,
      "attempt_id" => nil,
      "text" => nil,
      "body" => Elsewhere.body(facts),
      "sequence" => 0,
      "revision" => revision
    })
  end

  # Runs in frames: the project's deep researches (`Researches`), read by one
  # owned task at a time, at most every 2 s and only while a client is on the
  # shell watch: when that watch opens, when a research of the VM changed, and
  # again while one that is listed is live (a round moves without an event).
  # The timer is this process's own; the last shell watch leaving and
  # `terminate/2` cancel it.
  @researches_ms 2_000

  defp read_researches(%{researches: researches} = state) do
    cond do
      not shell_watch?(state) or researches.timer != nil ->
        state

      researches.task != nil ->
        %{state | researches: %{researches | again?: true}}

      true ->
        now = System.monotonic_time(:millisecond)

        case researches.read_at do
          at when is_integer(at) and now - at < @researches_ms ->
            timer = :erlang.start_timer(at + @researches_ms - now, self(), :researches_due)
            %{state | researches: %{researches | timer: timer}}

          _long_ago ->
            read = state.work.researches
            project_id = state.opts[:project_id]
            since = researches.since

            task =
              Task.Supervisor.async_nolink(state.task_supervisor, fn ->
                read.(project_id, since)
              end)

            %{state | researches: %{researches | task: task, read_at: now}}
        end
    end
  end

  defp researches_read(%{researches: %{again?: again?} = researches} = state, facts) do
    state = %{state | researches: %{researches | task: nil, again?: false}}
    state = if facts == researches.facts, do: state, else: send_researches(state, facts)
    if again? or Researches.live?(facts), do: read_researches(state), else: state
  end

  defp send_researches(state, facts) do
    revision = state.revision + 1

    broadcast(
      %{state | revision: revision, researches: %{state.researches | facts: facts}},
      %{
        "kind" => "researches",
        "entity_id" => nil,
        "run_id" => nil,
        "conversation_id" => nil,
        "channel" => nil,
        "attempt_id" => nil,
        "text" => nil,
        "body" => Researches.body(facts),
        "sequence" => 0,
        "revision" => revision
      }
    )
  end

  # Sent only while there are any: a terminal of an earlier version refuses a
  # snapshot with a key it does not know.
  defp put_researches(body, %{researches: %{facts: []}}), do: body

  defp put_researches(body, %{researches: %{facts: facts}}),
    do: Map.put(body, "researches", Researches.body(facts))

  defp cancel_researches(%{researches: %{timer: timer}}) when is_reference(timer),
    do: Process.cancel_timer(timer)

  defp cancel_researches(_state), do: :ok

  defp conversation_title(id) do
    case Conversations.get(id) do
      %{title: title} when is_binary(title) and title != "" -> preview(title, 120)
      _ -> "Another conversation"
    end
  end

  # pass70 C5/C6: a provider's rate-limit window (the synced engine reports
  # one per response). One per provider, on the shell watch and its snapshot.
  defp rate_limit(state, provider_id, snapshot) do
    used = Map.get(snapshot, :used_percent)

    if is_number(used) and
         (Map.has_key?(state.rate_limits, provider_id) or
            map_size(state.rate_limits) < 100) do
      revision = state.revision + 1

      body = %{
        "provider_id" => provider_id,
        "provider" => rate_provider(provider_id),
        "scope" => preview(to_string(Map.get(snapshot, :scope) || ""), 64),
        "used_percent" => min(max(used * 1.0, 0.0), 100.0),
        "resets_at" => ms(Map.get(snapshot, :resets_at)),
        "retry_at" => ms(Map.get(snapshot, :retry_at)),
        "revision" => revision
      }

      same? =
        Map.delete(state.rate_limits[provider_id] || %{}, "revision") ==
          Map.delete(body, "revision")

      if same? do
        state
      else
        state = %{
          state
          | revision: revision,
            rate_limits: Map.put(state.rate_limits, provider_id, body)
        }

        broadcast(state, %{
          "kind" => "rate_limit",
          "entity_id" => provider_id,
          "run_id" => nil,
          "conversation_id" => nil,
          "channel" => nil,
          "attempt_id" => nil,
          "text" => nil,
          "body" => body,
          "sequence" => 0,
          "revision" => revision
        })
      end
    else
      state
    end
  end

  defp rate_provider(id) do
    case SwarmCode.Domain.Providers.get_cached(id) do
      %{name: name} when is_binary(name) -> preview(name, 200)
      _ -> ""
    end
  rescue
    _ -> ""
  end

  # MCP: a failure is told once, and so is the recovery after it.
  defp mcp_status(state, server_id, {:error, reason}) do
    if MapSet.member?(state.mcp_failed, server_id) do
      state
    else
      text = mcp_name(server_id) <> ": " <> preview(to_string_safe(reason), 400)
      state = %{state | mcp_failed: MapSet.put(state.mcp_failed, server_id)}
      toast(state, "warning", "MCP server failed", text, nil)
    end
  end

  defp mcp_status(state, server_id, :ready) do
    if MapSet.member?(state.mcp_failed, server_id) do
      state = %{state | mcp_failed: MapSet.delete(state.mcp_failed, server_id)}
      toast(state, "success", "MCP server ready", mcp_name(server_id), nil)
    else
      state
    end
  end

  defp mcp_status(state, _server_id, _status), do: state

  defp mcp_name(id) do
    case SwarmCode.Domain.MCP.get(id) do
      %{name: name} when is_binary(name) and name != "" -> preview(name, 120)
      _ -> "MCP server"
    end
  rescue
    _ -> "MCP server"
  end

  defp to_string_safe(value) when is_binary(value), do: value
  defp to_string_safe(value) when is_atom(value), do: Atom.to_string(value)
  defp to_string_safe(value), do: inspect(value, limit: 20, printable_limit: 400)

  defp unknown_outcome(id),
    do:
      result("outcome", %{
        "status" => "outcome_unknown",
        "request_id" => id,
        "identifiers" => [],
        "interaction" => nil,
        "error" => error(:source_unavailable),
        "corrective_action" => "refresh"
      })

  defp stable_scope(scope), do: %{kind: scope.kind, id: scope.id}

  defp restore_staged_attachment(
         {:ok, %{"value" => %{"status" => "accepted", "identifiers" => [attachment_id]}}},
         state
       )
       when is_binary(attachment_id),
       do: %{state | attachment_ids: Enum.uniq([attachment_id | state.attachment_ids])}

  defp restore_staged_attachment(_response, state), do: state

  # cli020 C2 (bugs-4): a staged image whose file is gone leaves the staging
  # before a send (the send goes out, and says so) instead of refusing it.
  defp prune_staged(state) do
    {present, gone} =
      Enum.split_with(state.attachment_ids, &match?({:ok, _, _}, Attachments.path(&1)))

    if gone != [], do: consume_staged(state, gone)
    %{staged(state, present) | staged_removed: gone != []}
  end

  defp removed_notice(%{staged_removed: true}),
    do: notice("Attachments", "A staged image was removed before sending.")

  defp removed_notice(_state), do: nil

  defp staged_body(%{"id" => id} = attachment) do
    bytes =
      case Attachments.path(id) do
        {:ok, path, _mime} ->
          case File.stat(path) do
            {:ok, %File.Stat{size: size}} -> size
            _ -> nil
          end

        _ ->
          nil
      end

    %{
      "id" => id,
      "name" => preview(to_string(attachment["name"] || "image"), 256),
      "mime" => to_string(attachment["mime"] || ""),
      "bytes" => bytes
    }
  end

  # cli020 C15: the shell message the next turn reads (F3's role "shell",
  # synced at desktop 7b8f379f).
  defp shell_message_role, do: "shell"

  # pass 89a (B9): the message goes to the conversation the command was typed
  # in, whichever is shown now; one deleted meanwhile gets none. Its claim,
  # kept while the command ran, is settled once it has ended.
  defp finish_shell(%{shell: shell} = state, output, exit) do
    save_shell(shell, output, exit)

    %{state | shell: nil}
    |> settle_claim(shell.conversation_id)
    |> refresh()
  end

  defp save_shell(shell, output, exit) do
    origin = shell.conversation_id
    content = ShellEscape.content(shell.command, output, exit)

    if Conversations.get(origin) != nil do
      case Conversations.create_message(%{
             conversation_id: origin,
             role: shell_message_role(),
             content: content
           }) do
        {:ok, _message} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "cli shell: the shell message was not saved: #{inspect(error_tag(reason))}"
          )
      end
    end

    :ok
  end

  # A stopped command takes a moment to end, and a second or two when something else
  # holds its output open. The next turn reads the message, a rewind folds it and the
  # next command takes its place, so they wait for it here; a command that takes longer
  # than this to answer is given up without its output.
  @stopped_shell_wait_ms 4_000

  defp join_stopped_shell(
         %{shell: %{stopping?: true, conversation_id: id, task: task}} = state,
         id
       ) do
    {output, exit} = stopped_answer(task, @stopped_shell_wait_ms)
    ShellEscape.stop(state.task_supervisor, task)
    finish_shell(state, output, exit)
  end

  defp join_stopped_shell(state, _conversation_id), do: state

  defp stopped_answer(task, wait) do
    case Task.yield(task, wait) do
      {:ok, answer} -> answer
      _none -> {"", :stopped}
    end
  end

  @stopped_shell_join_ms 2_000

  # A command the user stopped right before the session ends: its message is stored
  # as it would have been a moment later. At `terminate/2` the database may already
  # be gone; nothing else there may be skipped for it.
  defp keep_stopped_shell(%{stopping?: true, task: task} = shell) do
    {output, exit} = stopped_answer(task, @stopped_shell_join_ms)
    save_shell(shell, output, exit)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp keep_stopped_shell(_none_or_running), do: :ok

  defp error_tag(%Ecto.Changeset{}), do: :invalid
  defp error_tag(reason) when is_atom(reason), do: reason
  defp error_tag(_), do: :error

  # The projected shell items: the running one, then the newest saved ones.
  defp shell_bodies(state) do
    conversation = state.opts[:conversation_id]

    saved =
      conversation
      |> PersistedProjection.shell_messages(shell_message_role(), 50)
      |> Enum.flat_map(fn row ->
        case ShellEscape.parse(row.head, row.tail, row.bytes) do
          nil ->
            []

          parsed ->
            [
              shell_body(
                conversation,
                row.id,
                parsed,
                ms(row.inserted_at),
                stamp(row.updated_at),
                row.bytes
              )
            ]
        end
      end)

    # pass 89a (B9): only the conversation the command was typed in shows it.
    running =
      case state.shell do
        %{id: id, command: command, at: at, conversation_id: ^conversation} ->
          [
            shell_body(
              conversation,
              id,
              %{command: command, output: "", state: :running, exit_code: nil},
              at,
              state.revision,
              0
            )
          ]

        _none_here ->
          []
      end

    Map.new(running ++ saved, &{&1["id"], &1})
  rescue
    _ -> state.shells
  end

  defp shell_body(conversation, id, parsed, at, revision, bytes) do
    output = preview(parsed.output, 2048)

    %{
      "id" => id,
      "conversation_id" => conversation,
      "command" => preview(parsed.command, 4096),
      "output" => output,
      "state" => Atom.to_string(parsed.state),
      "exit_code" => parsed.exit_code,
      "at" => at || 0,
      "revision" => revision,
      "detail_ref" =>
        if(byte_size(parsed.output) > byte_size(output) or bytes > 8192,
          do: %{"id" => id <> ":text", "total_bytes" => bytes}
        )
    }
  end

  defp rewind(state, id, message_id, scope) do
    conversation = Conversations.get!(state.opts[:conversation_id])
    result = Rewind.run(conversation, message_id, scope)
    state = if Rewind.copy_gone?(conversation.id, message_id), do: read_again(state), else: state

    case result do
      {:ok, rewound} ->
        {staged, state} = restage(state, rewound.attachments)

        result = %{
          "kind" => "rewound",
          "text" => rewound.text,
          "attachments" => staged,
          "restored" => rewound.restored,
          "skipped" => Enum.take(rewound.skipped, 50)
        }

        {accepted_result(id, [conversation.id], result), refresh(state)}

      {:error, reason} ->
        {refuse(id, rewind_refusal(reason), "", "rewind.apply"), refresh(state)}
    end
  end

  # The turns a rewind takes away fold with their runs. What a fork copied has none, and a
  # terminal can hold more of it than the newest page has, so it reads the conversation
  # again, as after another one was opened.
  defp read_again(state) do
    for {{connection, ref} = key, %{scope: %{kind: :conversation}}} <- state.watches,
        reduce: state do
      acc ->
        send(connection, {:service_resync, self(), ref})
        unwatch(acc, key)
    end
  end

  defp rewind_refusal(:busy),
    do: {:busy, "A compaction or a stop is still running · rewind when it ends."}

  defp rewind_refusal(:database_busy),
    do: {:database_busy, "The database is busy — rewind again."}

  defp rewind_refusal({:restore_failed, words, :superseded}) when is_binary(words),
    do: {:restore_failed, words <> " The conversation was rewound; the files were not."}

  defp rewind_refusal(words) when is_binary(words), do: {:restore_failed, words}
  defp rewind_refusal(reason), do: reason

  # The rewound prompt's images, if still on disk, ride with the resend.
  defp restage(state, attachments) do
    present =
      attachments
      |> Enum.filter(&match?(%{"id" => id} when is_binary(id), &1))
      |> Enum.filter(&match?({:ok, _, _}, Attachments.path(&1["id"])))
      |> Enum.take(4 - min(length(state.attachment_ids), 4))

    Enum.each(present, fn %{"id" => attachment_id} ->
      CommandLedger.stage_attachment(
        state.opts[:project_id],
        state.opts[:conversation_id],
        attachment_id
      )
    end)

    ids = Enum.map(present, & &1["id"])

    {Enum.map(present, &staged_body/1),
     %{state | attachment_ids: Enum.uniq(state.attachment_ids ++ ids)}}
  end

  defp turn_body(turn),
    do: %{
      "message_id" => turn.message_id,
      "position" => turn.position || 0,
      "turn" => turn.turn,
      "prompt" => preview(turn.prompt, 512),
      "at" => turn.at || 0,
      "run_id" => turn.run_id,
      "files" => turn.files
    }

  # cli020 C22 (competitors-20): one Git read at a time. A run's end reads at
  # once; file changes at most every 10 s (a later one waits for the gap).
  @git_gap_ms 10_000
  @git_bound_ms 2_000

  defp git_facts(%{git: %{task: %Task{}} = git} = state, _reason),
    do: %{state | git: %{git | pending: true}}

  defp git_facts(%{git: git} = state, reason) do
    now = System.monotonic_time(:millisecond)
    since = if git.last_at, do: now - git.last_at, else: @git_gap_ms

    cond do
      reason == :files and since < @git_gap_ms ->
        if git.due,
          do: state,
          else: %{
            state
            | git: %{
                git
                | due: Process.send_after(self(), {:git_facts, :due}, @git_gap_ms - since)
              }
          }

      true ->
        if git.due, do: Process.cancel_timer(git.due)
        root = state.opts[:project_root]

        task =
          Task.Supervisor.async_nolink(state.task_supervisor, fn ->
            case SwarmCode.Domain.Git.current_branch(root) do
              branch when is_binary(branch) and branch != "" ->
                {:git, branch, length(SwarmCode.Domain.Git.status(root))}

              _ ->
                {:git, nil, nil}
            end
          end)

        timer = Process.send_after(self(), {:git_timeout, task.ref}, @git_bound_ms)
        %{state | git: %{git | task: task, timer: timer, due: nil, pending: false}}
    end
  rescue
    _ -> state
  end

  defp git_done(%{git: git} = state, branch, dirty) do
    if git.timer, do: Process.cancel_timer(git.timer)

    git = %{
      git
      | branch: if(is_binary(branch), do: preview(branch, 80)),
        dirty: dirty,
        task: nil,
        timer: nil,
        last_at: System.monotonic_time(:millisecond)
    }

    state = %{state | git: git}
    state = if git.pending, do: git_facts(state, :run_done), else: state

    # Only the metadata changes: no reload of the projection.
    case state.metadata do
      %{} = meta ->
        facts = %{"git_branch" => git.branch, "git_dirty" => git.dirty}

        if Map.take(meta, Map.keys(facts)) == facts,
          do: state,
          else:
            broadcast_metadata(%{
              state
              | metadata: Map.merge(meta, facts),
                revision: state.revision + 1
            })

      _ ->
        state
    end
  end

  # Runs in frames: a message with images goes to the assistant only, so the
  # terminal has to know how many wait for the next one.
  defp staged(%{metadata: %{} = meta} = state, ids) do
    state = %{state | attachment_ids: ids}

    case staged_images(meta, ids) do
      ^meta -> state
      meta -> broadcast_metadata(%{state | metadata: meta, revision: state.revision + 1})
    end
  end

  defp staged(state, ids), do: %{state | attachment_ids: ids}

  # Sent only while there are any.
  defp staged_images(metadata, []), do: Map.delete(metadata, "staged_images")
  defp staged_images(metadata, ids), do: Map.put(metadata, "staged_images", length(ids))

  defp clipboard_refusal(:invalid_argument),
    do: {:invalid_argument, "That is not a PNG image pasted here; paste it again."}

  defp clipboard_refusal(reason), do: reason

  # pass76: the prune also runs every `@ledger_prune_ms` while the session
  # lives, 5,000 rows at most per pass, as a task of its own (one at a time;
  # a pass still running when the timer fires is left to finish). The timer is
  # this process's and `terminate/2` cancels it.
  @ledger_prune_ms 3_600_000

  defp ledger_prune_ms(opts) do
    case Keyword.get(opts, :ledger_prune_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @ledger_prune_ms
    end
  end

  defp ledger_timer(ms), do: :erlang.start_timer(ms, self(), :ledger_prune_due)

  defp ledger_prune_due(%{ledger_prune: nil} = state) do
    task = start_ledger_prune(state.task_supervisor, state.ledger_started_at, :tick)
    %{state | ledger_prune: task}
  end

  defp ledger_prune_due(state), do: state

  defp start_ledger_prune(supervisor, started_at, pass) do
    Task.Supervisor.async_nolink(supervisor, fn ->
      # cli020 C14: the same owned start-up work removes clipboard inbox files
      # an earlier session left behind (older than an hour).
      if pass == :start, do: ClipboardInbox.sweep(started_at)
      CommandLedger.prune(DateTime.utc_now(), started_at)
    end)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp consume_staged(state, attachment_ids) when is_list(attachment_ids),
    do: consume_staged(state, state.opts[:conversation_id], attachment_ids)

  defp consume_staged(state, conversation_id, attachment_ids) when is_list(attachment_ids) do
    CommandLedger.consume_attachments(state.opts[:project_id], conversation_id, attachment_ids)
  end

  defp feature_scope(%{kind: :global, generation: generation}, state),
    do: %SwarmCode.Protocol.Scope{
      kind: :project,
      id: state.opts[:project_id],
      generation: generation
    }

  defp feature_scope(scope, _state), do: scope

  defp control(:run_control, %{"action" => "pause"}, run, _), do: Engine.pause_run(run.id)
  defp control(:run_control, %{"action" => "continue"}, run, _), do: Engine.continue_run(run.id)

  defp control(:run_control, %{"action" => "stop"}, %{kind: "workflow"} = run, _),
    do: SwarmCode.Domain.Workflows.control(run.id, :stop, [])

  defp control(:run_control, %{"action" => "stop"}, run, _), do: Engine.stop_run(run.id)

  defp control(:run_steer, params, run, state) do
    with {:ok, attachments} <- attachment_payloads(params["attachment_refs"]) do
      Engine.steer(state.opts[:conversation_id], params["text"], attachments,
        run_id: run.id,
        node_id: params["node_id"]
      )
    end
  end

  # pass70 C2: the five decisions (engine 6dd8d82). `approve_run` is the
  # engine's `:always` (this tool, this run); `deny_stop` denies and stops the
  # run. `always_prefix` remembers the family the service computed for this
  # request (the card's), never one a client names; the RunServer uses the
  # node's own prefix anyway.
  defp control(:approval_resolve, %{"decision" => decision}, run, _) do
    node = run.approval["node_id"]

    case decision do
      "approve" ->
        Engine.resolve_approval(run.id, node, :approve)

      "approve_run" ->
        Engine.resolve_approval(run.id, node, :always)

      "deny" ->
        Engine.resolve_approval(run.id, node, :deny)

      "deny_stop" ->
        Engine.resolve_approval(run.id, node, :deny_stop)

      "always_prefix" ->
        family = get_in(run.approval, ["approval", "command_family"])
        result = Engine.resolve_approval(run.id, node, :always_prefix, family)
        settle_family(run, node, family)
        result
    end
  end

  # pass72 G15 (QA Q15): "always" for a command family also answers the
  # requests of that family already waiting in the run; the user pressed A
  # two or three times before. A dangerous command has no family, so it is
  # never answered this way.
  @doc false
  def settle_family(run, node, family, resolve \\ &Engine.resolve_approval/3)

  def settle_family(_run, _node, family, _resolve) when family in [nil, ""], do: :ok

  def settle_family(run, node, family, resolve) do
    run.interactions
    |> Enum.filter(fn item ->
      item["kind"] == "approval" and item["node_id"] != node and
        get_in(item, ["approval", "command_family"]) == family
    end)
    |> Enum.each(&resolve.(run.id, &1["node_id"], :approve))
  end

  defp admitted_nodes(run), do: run.node_ids ++ Enum.map(run.interactions, & &1["node_id"])

  # A legacy client may send `approve`/`deny` to a card that predates the
  # decision list; every other decision must be one the card offered.
  defp offered_decisions(%{"approval" => %{"allowed_decisions" => [_ | _] = offered}}),
    do: offered

  defp offered_decisions(_), do: ["approve", "deny"]

  defp error_code(reason)
       when reason in [
              :invalid_request,
              :not_allowed,
              :request_conflict,
              :capacity_exceeded,
              :stale_revision,
              :source_unavailable
            ],
       do: reason

  defp error_code(:unknown_outcome), do: :unknown_outcome
  defp error_code({:provider_required, _words}), do: :not_allowed
  defp error_code({:stale, _words}), do: :stale_revision
  defp error_code({:busy, _words}), do: :not_allowed

  defp error_code({reason, words}) when is_atom(reason) and is_binary(words),
    do: error_code(reason)

  defp error_code(:not_configured), do: :source_unavailable
  # The client's closed error enum has no "not found": a model no provider
  # lists is an argument the request cannot carry, which is what it says.
  defp error_code(:unknown_model), do: :invalid_request
  defp error_code(reason) when is_atom(reason), do: :not_allowed
  defp error_code(_), do: :source_unavailable

  defp attachment_payloads(refs) when is_list(refs) and length(refs) <= 4 do
    Enum.reduce_while(refs, {:ok, []}, fn id, {:ok, acc} ->
      case Attachments.path(id) do
        {:ok, path, mime} ->
          {:cont,
           {:ok,
            [%{"id" => id, "name" => Path.basename(path), "mime" => mime, "path" => path} | acc]}}

        :error ->
          {:halt, {:error, :not_allowed}}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp attachment_payloads(_), do: {:error, :invalid_request}

  @stream_channels %{
    assistant_delta: {:text, false},
    assistant_reset: {:text, true},
    reasoning_delta: {:reasoning, false},
    reasoning_reset: {:reasoning, true}
  }

  defp on_stream(state, kind, message_id, text) do
    {channel, reset?} = Map.fetch!(@stream_channels, kind)
    {next, run_id} = stream_append(state, message_id, text, reset?, channel)

    if run_id,
      do: publish_stream(state, next, run_id, message_id, text, channel, reset?),
      else: state
  end

  # cli020 qa: `RunServer.flush/1` writes a flush to the database before it
  # broadcasts the flush's delta, so the deltas already in the mailbox are
  # applied before a reload reads the database (bounded: they are messages
  # that were sent before this read).
  defp absorb_streams(state, left \\ 1_000)
  defp absorb_streams(state, 0), do: state

  defp absorb_streams(state, left) do
    receive do
      {kind, message_id, text}
      when kind in @stream_events and is_binary(message_id) and is_binary(text) ->
        state |> on_stream(kind, message_id, text) |> absorb_streams(left - 1)
    after
      0 -> state
    end
  end

  defp stream_text(_old, text, true), do: preview(text, 65_536)
  defp stream_text(old, text, false), do: preview(old <> preview(text, 65_536), 65_536)

  defp stream_append(state, message_id, text, reset?, channel) do
    Enum.reduce(state.runs, {state, nil}, fn {run_id, run}, {acc, found} ->
      if found do
        {acc, found}
      else
        case Enum.find_index(run.records, &(&1.id == message_id)) do
          nil ->
            {acc, nil}

          index ->
            # cli020 qa: a reload can read a flush's text before its delta
            # arrives; the first delta of a message whose read text already
            # ends with it is that same chunk.
            row = Enum.at(run.records, index)

            if not reset? and not Map.has_key?(acc.streams, message_id) and text != "" and
                 String.ends_with?(Map.fetch!(row, channel) || "", text) do
              {%{acc | streams: Map.put(acc.streams, message_id, stream_fields(row))}, :absorbed}
            else
              stream_into(acc, run_id, run, index, message_id, text, reset?, channel)
            end
        end
      end
    end)
    |> case do
      {state, :absorbed} -> {state, nil}
      other -> other
    end
  end

  defp stream_fields(row),
    do: Map.take(row, [:text, :text_bytes, :reasoning, :reasoning_bytes, :revision])

  defp stream_into(acc, run_id, run, index, message_id, text, reset?, channel) do
    records =
      List.update_at(run.records, index, fn row ->
        value = stream_text(Map.fetch!(row, channel), text, reset?)

        row
        |> Map.put(channel, value)
        |> Map.put(
          if(channel == :text, do: :text_bytes, else: :reasoning_bytes),
          byte_size(value)
        )
        |> Map.put(:revision, max(run.revision, acc.revision) + 1)
      end)

    next_run = %{
      run
      | records: records,
        revision: max(run.revision, acc.revision) + 1,
        status: :running
    }

    {%{
       acc
       | runs: Map.put(acc.runs, run_id, next_run),
         revision: acc.revision + 1,
         streams:
           Map.put(
             acc.streams,
             message_id,
             Map.take(Enum.at(records, index), [
               :text,
               :text_bytes,
               :reasoning,
               :reasoning_bytes,
               :revision
             ])
           )
     }, run_id}
  end

  defp publish_stream(_old, state, run_id, message_id, text, channel, reset?) do
    run = state.runs[run_id]
    record = Enum.find(run.records, &(&1.id == message_id))

    if record do
      kind = if reset?, do: "stream_reset", else: "stream_append"

      stream =
        delta(kind, run, message_id, nil)
        |> Map.merge(%{
          "channel" => Atom.to_string(channel),
          "attempt_id" => run.attempt_id,
          "text" => text,
          "revision" => record.revision
        })

      broadcast(state, stream)
    else
      state
    end
  end

  defp refresh(state), do: publish_changes(state, reload(state))

  # `ops` is `%{agent_id => newest open op}`; an agent's step is that op's
  # title (a tool call reads "grep Bootstrap|…", a think reads "thinking"),
  # else its status word.
  defp agent_summary(n, ops, models, agent_status) do
    status = normalize_node_status(n.status)
    stop = stop_facts(n.status, Map.get(n, :error_kind))
    {summary, summary_rev} = AgentStatus.summary(agent_status, n.id)

    step =
      case ops[n.id] do
        %{title: title} when is_binary(title) and title != "" -> PanelFacts.op_title(title)
        %{op_type: type} when is_binary(type) and type != "" -> type
        _ -> status
      end

    %{
      "id" => n.id,
      "run_id" => n.run_id,
      "revision" => stamp(n.updated_at),
      "state" => status,
      "allowed_actions" => [],
      "launched_by_superseded" => false,
      "name" => clip(n.name, 200) || "",
      "role" => agent_role(n),
      "title" => clip(n.title, 200) || "",
      "step" => clip(step, 200),
      "progress" => progress(n.progress),
      "tokens_in" => n.tokens_in || 0,
      "tokens_out" => n.tokens_out || 0,
      "cost_usd" => n.cost_usd,
      "started_at" => ms(n.started_at),
      "finished_at" => ms(n.finished_at),
      "parent_id" => n.parent_id,
      "depth" => n.depth || 0,
      "changes_stat" => clip(n.changes_stat, 200),
      "error" => if(present?(n.error), do: clip(n.error, 200)),
      "model" => clip(models[n.id], 200),
      "turn" => turn_of(n),
      "max_turns" => max_turns_of(n),
      "summary" => summary,
      "summary_rev" => summary_rev,
      "last_words" => if(PanelFacts.turn_limit?(n), do: PanelFacts.last_words(n))
    }
    |> Map.merge(stop)
  end

  # pass75: an agent with a turn budget sends its turn (0 before the first)
  # and the budget; without one (nil or 0) both are nil, as AgentDetail does.
  defp max_turns_of(%{max_turns: m}) when is_integer(m) and m > 0, do: m
  defp max_turns_of(_), do: nil

  defp turn_of(n), do: if(max_turns_of(n), do: n.turn || 0)

  # pass70 C6 (arch F16): why a run or an agent stopped, as the synced domain
  # records it (`error_kind` holds a provider error kind or an orchestration
  # stop reason, `LLM.Error`), with the desktop's chip label. A run the user
  # stopped carries no kind: its reason is `user_stopped`.
  defp stop_facts(status, kind) do
    error = SwarmCode.Domain.LLM.Error

    {reason, error_kind} =
      cond do
        is_binary(kind) and error.stop_reason?(known_atom(kind)) -> {kind, nil}
        is_binary(kind) and error.kind?(known_atom(kind)) -> {nil, kind}
        status == "stopped" -> {"user_stopped", nil}
        true -> {nil, nil}
      end

    %{
      "stop_reason" => reason,
      "error_kind" => error_kind,
      "stop_label" => error.stop_reason_label(reason || error_kind)
    }
  end

  # Only atoms that already exist: a kind written by a newer desktop is text.
  defp known_atom(text) do
    String.to_existing_atom(text)
  rescue
    ArgumentError -> nil
  end

  defp agent_role(%{role: "worker", name: "Judge" <> _}), do: "judge"
  defp agent_role(%{role: role}) when role in ["lead", "sub", "worker", "assistant"], do: role
  defp agent_role(_), do: "unknown"

  # Progress is always a gauge on the wire: an agent that never reported one is at 0.
  defp progress(value) when is_integer(value), do: value |> max(0) |> min(100)
  defp progress(_), do: 0

  # A live agent: not queued, not finished.
  defp live_agent?(%{status: status}),
    do: status in ["running", "retrying", "awaiting_approval", "awaiting_answer", "paused"]

  # The run's error is its root agent's; a run that failed without one borrows
  # the first failed agent's. A worker's failure inside a running run is the
  # agent's error, not the run's.
  defp run_error(row, agents) do
    root = Enum.find(agents, &(&1.id == row.root_node_id))
    failed = Enum.find(agents, &(&1.status == "failed" and present?(&1.error)))

    cond do
      root && present?(root.error) -> clip(root.error, 200)
      failed && row.status in ["failed", "interrupted"] -> clip(failed.error, 200)
      true -> nil
    end
  end

  defp present?(text), do: is_binary(text) and text != ""

  @awaiting "awaiting approval"

  # An op that waits for approval has the engine's text of its call as its detail. Its
  # card shows that: the row only says that it waits.
  defp settle_wait(%{source_kind: "op", status: "awaiting_approval"} = r),
    do: %{r | detail: @awaiting, text: @awaiting, text_bytes: byte_size(@awaiting)}

  # pass70 C2 (rel F11): an op stopped while it waited can keep the words "awaiting
  # approval" on its row; a finished op no longer waits and this one never ran, so they
  # go and the status speaks. (The engine clears the text of the call itself.)
  @waiting_words [@awaiting, "awaiting answer"]

  defp settle_wait(%{source_kind: "op", status: status} = r)
       when status in ["done", "stopped", "failed", "interrupted", "cancelled"] do
    stale? = fn text -> is_binary(text) and String.trim(text) in @waiting_words end

    r
    |> then(&if stale?.(&1.detail), do: %{&1 | detail: ""}, else: &1)
    |> then(&if stale?.(&1.text), do: %{&1 | text: "", text_bytes: 0}, else: &1)
  end

  defp settle_wait(r), do: r

  defp item_kind(%{source_kind: "op", op_type: "llm"}), do: "thinking"
  defp item_kind(%{source_kind: "op"}), do: "tool"
  defp item_kind(%{source_kind: kind}) when kind in ["user", "assistant", "agent"], do: "text"
  defp item_kind(%{source_kind: "error"}), do: "error"
  defp item_kind(_), do: "system"

  defp tool_call(%{source_kind: "op", op_type: type} = r, op_facts)
       when is_binary(type) and type != "llm" do
    started = ms(r.started_at)
    finished = ms(r.finished_at)
    diff = op_facts[r.id]

    %{
      # pass70 C8: an edit of a finished run says what it changed and where
      # its diff is; line counts and the diff wait until the run is over.
      "added" => diff && diff.added,
      "removed" => diff && diff.removed,
      "diff_ref" => diff && %{"id" => r.id <> ":diff", "total_bytes" => diff.total},
      "hunk" => diff && Map.get(diff, :hunk),
      "diff_lines" => (diff && Map.get(diff, :diff_lines)) || 0,
      "name" => clip(type, 200),
      "title" => clip(PanelFacts.op_title(r.title), 200) || "",
      "detail" => clip(r.detail, 200) || "",
      "status" => normalize_node_status(r.status),
      "started_at" => started,
      "finished_at" => finished,
      "duration_ms" => if(started && finished && finished >= started, do: finished - started),
      "result_bytes" => r.result_bytes || 0,
      "files" => op_files(type, r.input)
    }
    |> Map.merge(background_fields(op_facts[:background_states][r.id]))
  end

  defp tool_call(_, _), do: nil

  # An update_plan input read back: at most 30 items of 200 bytes, each a
  # text and a status; anything else is no plan.
  @plan_statuses %{"pending" => "pending", "in_progress" => "in_progress", "done" => "done"}

  defp plan_items(json) when is_binary(json) do
    with {:ok, %{"items" => [_ | _] = items}} <- Jason.decode(json) do
      items
      |> Enum.take(30)
      |> Enum.flat_map(fn
        %{"text" => text, "status" => status} when is_binary(text) and text != "" ->
          case @plan_statuses[status] do
            nil -> []
            status -> [%{"text" => preview(text, 200), "status" => status}]
          end

        _ ->
          []
      end)
      |> case do
        [] -> nil
        items -> items
      end
    else
      _ -> nil
    end
  end

  defp plan_items(_json), do: nil

  defp background_fields(nil), do: %{}

  defp background_fields(text) do
    exit_code =
      case Integer.parse(String.replace_prefix(text, "exit ", "")) do
        {code, ""} when code >= 0 -> code
        _ -> nil
      end

    %{"background" => true, "background_state" => text, "exit_code" => exit_code}
  end

  # cli020 C10 (ux-live-12): a `run_command` that yielded to the background
  # (its op detail is `running in the background (<pid>)`, `run_command.ex`)
  # says how it ended, from the synced `Tools.BackgroundProcs` book: `still
  # running`, `exit N`, or `ended (exit not recorded)` when the shell never
  # reported one or the book has no row (a new service: the process ended or
  # was reaped at quit). An exit once seen is kept while the item is shown.
  @background_detail ~r/\Arunning in the background \((\d+)\)\z/

  defp background_states(records, state) do
    Enum.reduce(records, {%{}, %{}}, fn r, {states, exits} ->
      with "op" <- Map.get(r, :source_kind),
           "run_command" <- Map.get(r, :op_type),
           detail when is_binary(detail) <- r.detail,
           [_, pid] <- Regex.run(@background_detail, detail) do
        text = background_state(r.run_id, String.to_integer(pid), state.background_exits[r.id])
        exits = if String.starts_with?(text, "exit "), do: Map.put(exits, r.id, text), else: exits
        {Map.put(states, r.id, text), exits}
      else
        _ -> {states, exits}
      end
    end)
  end

  defp background_state(run_id, os_pid, seen) do
    case :ets.lookup(SwarmCode.Domain.Tools.BackgroundProcs, {run_id, os_pid}) do
      [{_key, _command, _at, _janitor, nil, _conv}] -> "still running"
      [{_key, _command, _at, _janitor, code, _conv}] when is_integer(code) -> "exit #{code}"
      _ -> seen || "ended (exit not recorded)"
    end
  rescue
    ArgumentError -> seen || "ended (exit not recorded)"
  end

  # pass70 C8: per checkpoint of a finished run, what `FeatureCatalog.change_diff/2`
  # says it changed (counts, file state, the diff's size), kept for the
  # checkpoints shown. pass71 S2: the diffs are computed by a facts job, never
  # here; this returns what is known and the checkpoints still missing.
  defp change_facts(cache, checkpoints, terminal, failed) do
    finished = MapSet.new(terminal)
    shown = Enum.filter(checkpoints, &MapSet.member?(finished, &1.run_id))

    Enum.reduce(shown, {%{}, []}, fn c, {acc, missing} ->
      case Map.fetch(cache, c.id) do
        {:ok, facts} -> {Map.put(acc, c.id, facts), missing}
        :error -> {acc, if(MapSet.member?(failed, c.id), do: missing, else: [c.id | missing])}
      end
    end)
    |> then(fn {facts, missing} -> {facts, Enum.reverse(missing)} end)
  end

  # pass71 S2: at most `@facts_per_reload` missing facts per job, one job at a
  # time; its result lands through `handle_info/2` and refreshes the projection.
  defp start_facts_job(%{facts_job: nil, facts_missing: [_ | _]} = state) do
    ids = Enum.take(state.facts_missing, @facts_per_reload)
    conversation = state.opts[:conversation_id]
    diff = state.work.change_diff

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        {conversation,
         Map.new(ids, fn id ->
           case diff.(conversation, id) do
             {:ok, diff} ->
               {id,
                Map.merge(
                  %{
                    added: diff.added,
                    removed: diff.removed,
                    file_state: diff.file_state,
                    total: byte_size(diff.text)
                  },
                  diff_summary(diff.text)
                )}

             _ ->
               {id, nil}
           end
         end)}
      end)

    %{state | facts_job: %{ref: task.ref, pid: task.pid, ids: ids}}
  end

  defp start_facts_job(state), do: state

  defp facts_done(state, results) do
    {known, failed} = Enum.split_with(results, fn {_, facts} -> facts != nil end)

    %{
      state
      | facts_job: nil,
        change_facts: Map.merge(state.change_facts, Map.new(known)),
        facts_failed: Enum.reduce(failed, state.facts_failed, &MapSet.put(&2, elem(&1, 0)))
    }
    |> schedule_refresh()
  end

  defp cancel_facts_job(nil, _supervisor), do: nil

  defp cancel_facts_job(%{ref: ref, pid: pid}, supervisor) do
    Process.demonitor(ref, [:flush])
    Task.Supervisor.terminate_child(supervisor, pid)
    Process.exit(pid, :kill)
    nil
  end

  # An op's diff is its checkpoints' diffs joined by a newline, oldest first
  # (`FeatureCatalog.op_diff/2`); known when every one of them is.
  defp op_diff_facts(checkpoints, facts) do
    checkpoints
    |> Enum.filter(& &1.node_id)
    |> Enum.group_by(& &1.node_id)
    |> Enum.flat_map(fn {node_id, cs} ->
      cs =
        Enum.sort_by(cs, &{&1.inserted_at, &1.id}, fn {a, x}, {b, y} ->
          case DateTime.compare(a, b) do
            :lt -> true
            :gt -> false
            :eq -> x <= y
          end
        end)

      known = Enum.map(cs, &facts[&1.id])

      if length(cs) <= 20 and Enum.all?(known) do
        [
          {node_id,
           %{
             added: sum_known(known, :added),
             removed: sum_known(known, :removed),
             total: Enum.sum(Enum.map(known, & &1.total)) + length(known) - 1,
             # pass71 F5: the edit's first hunk, and the body lines of all of it.
             hunk: Enum.find_value(known, &Map.get(&1, :hunk)),
             diff_lines: Enum.sum(Enum.map(known, &Map.get(&1, :diff_lines, 0)))
           }}
        ]
      else
        []
      end
    end)
    |> Map.new()
  end

  # pass71 F5 (V's request S-1): what an edit row shows in place, its first
  # hunk (the `@@` line and at most 12 lines, 4 KB), and the body lines of the
  # whole diff (from the first `@@`, file headers excluded) for its count.
  @hunk_lines 13
  @hunk_bytes 4096

  @doc false
  def diff_summary(text) when is_binary(text) do
    lines =
      text
      |> String.trim_trailing("\n")
      |> String.split(["\r\n", "\n"])
      |> Enum.reject(
        &(String.starts_with?(&1, "--- ") or String.starts_with?(&1, "+++ ") or
            String.starts_with?(&1, "diff --git ") or String.starts_with?(&1, "index "))
      )
      |> Enum.drop_while(&(not String.starts_with?(&1, "@@")))

    hunk =
      case lines do
        [head | body] ->
          [head | Enum.take_while(body, &(not String.starts_with?(&1, "@@")))]
          |> Enum.take(@hunk_lines)
          |> Enum.join("\n")
          |> preview(@hunk_bytes)

        [] ->
          nil
      end

    %{hunk: hunk, diff_lines: length(lines)}
  end

  def diff_summary(_), do: %{hunk: nil, diff_lines: 0}

  defp sum_known(known, key) do
    if Enum.all?(known, &is_integer(Map.get(&1, key))),
      do: Enum.sum(Enum.map(known, &Map.get(&1, key)))
  end

  @file_ops ~w(read_file edit_file write_file list_dir)

  defp op_files(type, input) when type in @file_ops and is_binary(input) do
    case Jason.decode(input) do
      {:ok, %{"path" => path}} when is_binary(path) and path != "" ->
        [String.slice(path, 0, 512)]

      _ ->
        []
    end
  end

  defp op_files(_, _), do: []

  defp change_body(c, state) do
    facts = state.change_facts[c.id]

    %{
      "id" => c.id,
      "run_id" => c.run_id,
      "agent_id" => c.agent_id,
      "path" => change_path(c.path, c.workspace_path, state.roots),
      "restorable" => c.restorable == true,
      "at" => ms(c.inserted_at) || 0,
      "revision" => stamp(c.inserted_at) + if(facts, do: 1, else: 0),
      # pass70 C8: the op that made it and, once its run is over, what it
      # changed and where its diff is.
      "op_id" => c.node_id,
      "file_state" => (facts && facts.file_state) || "unknown",
      "added" => facts && facts.added,
      "removed" => facts && facts.removed,
      "diff_ref" => facts && %{"id" => c.id <> ":diff", "total_bytes" => facts.total}
    }
  end

  # Inside the agent's worktree → relative to the worktree; inside the project
  # → relative to the project root; anywhere else stays as recorded.
  defp change_path(path, worktree, roots) when is_binary(path) do
    case Enum.find([worktree | roots], &inside?(path, &1)) do
      nil -> path
      base -> Path.relative_to(path, base)
    end
    |> preview(1024)
  end

  defp change_path(_, _, _), do: ""

  defp inside?(path, base) when is_binary(base) and base != "",
    do: String.starts_with?(path, String.trim_trailing(base, "/") <> "/")

  defp inside?(_, _), do: false

  # A judge node whose result decodes as a JSON object is a verdict; `status` is
  # the judge node's state word (the checks say how it rated each criterion).
  defp verdict_body(%{name: "Judge" <> _ = name, result: result} = n) when is_binary(result) do
    case Jason.decode(result) do
      {:ok, %{} = verdict} ->
        %{
          "id" => n.id,
          "run_id" => n.run_id,
          "round" => judge_round(name),
          "status" => normalize_node_status(n.status),
          "checks" => verdict_checks(verdict["checks"]),
          "summary" => clip(to_text(verdict["summary"]), 400) || "",
          "revision" => stamp(n.updated_at)
        }

      _ ->
        nil
    end
  end

  defp verdict_body(_), do: nil

  defp judge_round(name) do
    case Regex.run(~r/round\s+(\d+)/, name) do
      [_, digits] -> String.to_integer(digits)
      _ -> 0
    end
  end

  defp verdict_checks(checks) when is_list(checks) do
    checks
    |> Enum.filter(&is_map/1)
    |> Enum.take(32)
    |> Enum.map(fn check ->
      %{
        "key" => clip(to_text(check["key"]), 200) || "",
        "ok" => check_ok(check),
        "note" => clip(to_text(check["note"]), 400) || ""
      }
    end)
  end

  defp verdict_checks(_), do: []

  defp check_ok(%{"ok" => ok}) when is_boolean(ok), do: ok
  defp check_ok(%{"status" => "pass"}), do: true
  defp check_ok(%{"status" => "fail"}), do: false
  defp check_ok(_), do: nil

  defp to_text(value) when is_binary(value), do: value
  defp to_text(nil), do: nil
  defp to_text(value), do: inspect(value)

  # A wire text bound is in bytes (the client's `{:text, n}`), cut on a
  # character boundary.
  defp clip(nil, _), do: nil
  defp clip(text, max) when is_binary(text), do: preview(text, max)
  defp clip(_, _), do: nil

  # Wall-clock milliseconds; a raw SQLite datetime string (an untyped union
  # column) is parsed, anything else is unknown.
  defp ms(nil), do: nil
  defp ms(%DateTime{} = value), do: DateTime.to_unix(value, :millisecond)

  defp ms(%NaiveDateTime{} = value),
    do: value |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond)

  defp ms(value) when is_binary(value) do
    case NaiveDateTime.from_iso8601(value) do
      {:ok, naive} -> ms(naive)
      _ -> nil
    end
  end

  defp ms(_), do: nil

  defp presentation_kind(%{goal_id: id}) when is_binary(id), do: "goal"
  defp presentation_kind(%{consensus: true}), do: "consensus"
  defp presentation_kind(%{kind: "compact"}), do: "chat"
  defp presentation_kind(row), do: row.kind

  defp reload(state) do
    state = absorb_streams(state)
    conv = state.opts[:conversation_id]
    {:ok, rows, _, _} = PersistedProjection.runs(conv, nil, nil, "before", 200)
    {:ok, records, _, _} = PersistedProjection.records(conv, nil, nil, "before", 200)
    ids = Enum.map(rows, & &1.id)
    agents = PersistedProjection.agents(conv, ids)

    state
    |> build_projection(rows, records, agents, :reload)
    |> ask_waiting_again()
    |> count_projection(:full)
    |> start_facts_job()
    |> summarize_agents()
  end

  # pass71 S6 (C9): the runs and nodes a streaming tick named are refetched
  # and replace their rows in the last projection's inputs; the rest (running
  # ops, checkpoints, their counts) is reused, then projected as a reload
  # would. It falls back to a full reload when a row is gone, is not in the
  # projection, or changed anything a tick cannot carry: then the change was
  # structural and its own event is on its way. Golden-tested against a reload.
  @run_tick_keys [:tokens_in, :tokens_out, :cost_usd, :model, :updated_at]
  @agent_tick_keys [:status, :progress, :tokens_in, :tokens_out, :cost_usd, :updated_at, :turn]
  @record_tick_keys [:status, :text, :text_bytes, :detail, :tokens_in, :tokens_out, :updated_at]

  defp partial_reload(%{inputs: nil} = state, _partial), do: reload(state)

  defp partial_reload(%{inputs: inputs} = state, %{runs: runs, nodes: nodes} = partial) do
    state = absorb_streams(state)
    conv = state.opts[:conversation_id]
    run_ids = MapSet.to_list(runs)
    agent_ids = for a <- inputs.agents, MapSet.member?(nodes, a.id), do: a.id
    record_ids = for r <- inputs.records, MapSet.member?(nodes, r.id), do: r.id
    fresh_records = PersistedProjection.records_by_ids(conv, record_ids)

    with true <- Enum.all?(run_ids, fn id -> Enum.any?(inputs.rows, &(&1.id == id)) end),
         {:ok, rows, _, _} <-
           PersistedProjection.runs(conv, %{kind: :runs, ids: run_ids}, nil, "before", 201),
         {:ok, rows} <- tick_rows(inputs.rows, rows, @run_tick_keys, length(run_ids)),
         {:ok, agents} <-
           tick_rows(
             inputs.agents,
             PersistedProjection.agents_by_ids(conv, agent_ids),
             @agent_tick_keys,
             length(agent_ids)
           ),
         {:ok, records} <-
           tick_rows(
             inputs.records,
             fresh_records,
             @record_tick_keys,
             length(record_ids)
           ) do
      op_dirty = Map.get(partial, :op_dirty, MapSet.new())
      live_op_changed? = live_op_changed?(rows, inputs, nodes, fresh_records, op_dirty)

      state
      |> build_projection(rows, records, agents, {:partial, inputs, live_op_changed?})
      |> ask_waiting_again()
      |> count_projection(:partial)
      |> start_facts_job()
      |> summarize_agents()
    else
      _ -> reload(state)
    end
  end

  defp live_op_changed?(rows, inputs, nodes, fresh_records, op_dirty) do
    cached_panel = Map.get(inputs, :panel)

    if is_nil(cached_panel) do
      true
    else
      live_ids =
        MapSet.new(
          for row <- rows,
              row.status not in ["done", "stopped", "failed", "interrupted"],
              do: row.id
        )

      panel_parents = cached_panel.parents
      old_by_id = Map.new(inputs.records, &{&1.id, &1})

      Enum.any?(fresh_records, fn r ->
        r.source_kind == "op" and MapSet.member?(live_ids, r.run_id) and
          (MapSet.member?(op_dirty, r.id) or
             case old_by_id[r.id] do
               %{status: s, detail: d} -> r.status != s or r.detail != d
               _ -> true
             end)
      end) or
        Enum.any?(nodes, fn id ->
          Map.has_key?(panel_parents, id) and not Map.has_key?(old_by_id, id)
        end)
    end
  end

  # `fresh` (the `expected` rows asked for, all still there) replaces the rows
  # of `cached` with its ids, in place, when each differs only in `keys`.
  defp tick_rows(_cached, fresh, _keys, expected) when length(fresh) != expected, do: :error

  defp tick_rows(cached, fresh, keys, _expected) do
    by_id = Map.new(fresh, &{&1.id, &1})

    matched =
      Enum.count(cached, fn row ->
        case by_id[row.id] do
          nil -> false
          new -> Map.drop(new, keys) == Map.drop(row, keys)
        end
      end)

    if matched == map_size(by_id),
      do: {:ok, Enum.map(cached, &Map.get(by_id, &1.id, &1))},
      else: :error
  end

  defp totals_tick?(run, %{inputs: %{rows: rows}}) do
    case Enum.find(rows, &(&1.id == run.id)) do
      nil ->
        false

      row ->
        Enum.all?(
          [:status, :finished_at, :error_kind, :root_node_id, :kind],
          &(Map.get(run, &1) == Map.get(row, &1))
        ) and Enum.any?([:tokens_in, :tokens_out, :cost_usd], &(Map.get(run, &1) != row[&1]))
    end
  end

  defp totals_tick?(_run, _state), do: false

  @busy_recheck_ms 1_000

  # A run that waits says nothing more, so a call it was too busy to describe, and that was
  # never shown, is asked for again.
  defp ask_waiting_again(%{waiting_timer: nil} = state) do
    if Enum.any?(state.runs, fn {_id, run} -> run.unheard? end),
      do: %{state | waiting_timer: :erlang.start_timer(@busy_recheck_ms, self(), :waiting_due)},
      else: state
  end

  defp ask_waiting_again(state), do: state

  defp count_projection(state, kind),
    do: %{state | projections: Map.update!(state.projections, kind, &(&1 + 1))}

  # `mode`: `:reload` and `{:partial, inputs}` are the service's own
  # projection (they record which facts are missing, for the facts job, and
  # keep their inputs); `:page` is a query's page, which reuses what it has.
  defp build_projection(state, rows, records, agents, mode \\ :page) do
    conv = state.opts[:conversation_id]
    ids = Enum.map(rows, & &1.id)
    # pass 89a (E36): the turns chained onto a compaction a send of this backend started.
    state = resolve_chain_links(state)
    continues = chain_continues(state.chain_links)
    chained = chained_compactions(state.chain_links)
    pending = Questions.list(conv) |> Enum.take(200)
    {copied, run_records} = Enum.split_with(records, &(&1.copied == 1))
    grouped_records = Enum.group_by(run_records, & &1.run_id)
    grouped_agents = Enum.group_by(agents, & &1.run_id)

    {ops, checkpoints, checkpoint_counts} =
      case mode do
        {:partial, inputs, _live_op_changed?} ->
          {inputs.ops, inputs.checkpoints, inputs.checkpoint_counts}

        _ ->
          {PersistedProjection.running_ops(conv, ids), PersistedProjection.checkpoints(conv, ids),
           PersistedProjection.checkpoint_counts(conv, ids)}
      end

    reload? = mode != :page

    terminal =
      for row <- rows, row.status in ["done", "stopped", "failed", "interrupted"], do: row.id

    {facts, missing} = change_facts(state.change_facts, checkpoints, terminal, state.facts_failed)

    state =
      if reload?,
        do: %{state | change_facts: facts, facts_missing: missing},
        else: %{state | change_facts: facts}

    op_facts = op_diff_facts(checkpoints, facts)

    # cli020 C23: the runs' live plans (a partial reload keeps what it read).
    plans =
      case mode do
        {:partial, inputs, _live_op_changed?} -> Map.get(inputs, :plans, %{})
        _ -> PersistedProjection.plans(conv, ids)
      end

    {background_states, background_exits} = background_states(records, state)
    op_facts = Map.put(op_facts, :background_states, background_states)
    copied = copied_turns(copied, op_facts)

    panel =
      case mode do
        {:partial, %{panel: %{} = cached}, false} ->
          cached

        {:partial, %{panel: %{} = cached}, true} ->
          live =
            for row <- rows,
                row.status not in ["done", "stopped", "failed", "interrupted"],
                do: row.id

          live_ops = PersistedProjection.panel_ops(conv, live)

          %{
            cached
            | ops: Enum.group_by(live_ops, & &1.parent_id),
              parents: Map.new(live_ops, &{&1.id, &1.parent_id})
          }

        _ ->
          panel_inputs(state, rows)
      end

    state =
      if reload?,
        do: %{state | live_text: open_live_text(state.live_text, panel)},
        else: state

    whole_since = whole_since(agents)

    runs =
      Map.new(rows, fn row ->
        rs = Map.get(grouped_records, row.id, [])
        ns = Map.get(grouped_agents, row.id, [])
        revision = Enum.max([stamp(row.updated_at) | Enum.map(rs ++ ns, &stamp(&1.updated_at))])

        run = %{
          id: row.id,
          node_id: row.root_node_id || row.id,
          attempt_id: row.id,
          user_id: row.id,
          kind: presentation_kind(row),
          parent_run_id: row.launched_by_run_id,
          # pass 89a (E36): for `ncode -p` only; `parent_run_id` stays the launcher.
          continues_run_id: Map.get(continues, row.id),
          # An automatic compaction a send's turn was chained onto: that turn,
          # not this run, is the send's answer.
          # (gate C, GCS5: only a compaction; a link whose lookup failed is
          # one until it is known)
          chained: row.kind == "compact" and MapSet.member?(chained, row.id),
          prompt: row.label || row.prompt || "",
          # A label is a short name; the client needs what was asked, too.
          request: if(present?(row.label), do: clip(row.prompt, 512)),
          status: runtime_status(row.status),
          created: stamp(row.inserted_at),
          revision: revision,
          records: [],
          agents: Enum.map(ns, &agent_summary(&1, ops, state.agent_models, state.agent_status)),
          node_ids: Enum.map(ns, & &1.id),
          approval: nil,
          interactions: [],
          tokens_in: row.tokens_in || 0,
          tokens_out: row.tokens_out || 0,
          cost_usd: row.cost_usd,
          model: clip(row.model, 200),
          agents_total: length(ns),
          agents_running: Enum.count(ns, &live_agent?/1),
          changes_count: Map.get(checkpoint_counts, row.id, 0),
          started_at: ms(row.started_at),
          finished_at: ms(row.finished_at),
          consensus: row.consensus == true,
          error: run_error(row, ns),
          stop: stop_facts(row.status, Map.get(row, :error_kind)),
          # cli020 C5 (ux-live-3): the detail of an llm op this run is retrying.
          retry_detail: retry_detail(ns, ops),
          # cli020 C23: the lead's checklist (`update_plan`, F11), or nil.
          plan: plan_items(plans[row.id]),
          panel: %{}
        }

        rs =
          Enum.map(rs, fn r ->
            base = record_item(r, op_facts)

            case state.streams[r.id] do
              stream when is_map(stream) and run.status not in @terminal ->
                Map.merge(base, stream)

              _ ->
                base
            end
          end)

        run = %{run | records: rs}

        {asked, unheard?} =
          pending |> Enum.filter(&(&1.run_id == row.id)) |> pending_interactions(run, state)

        run = Map.put(run, :unheard?, unheard?)
        interactions = asked ++ workflow_gate(row, run, state)

        approval = Enum.find(interactions, &(&1["kind"] == "approval"))

        status =
          cond do
            # cli020 qa (C16): the client folds a superseded run's turn away.
            Map.get(row, :superseded_at) != nil and run.status in @terminal -> :superseded
            approval != nil -> :waiting_approval
            interactions != [] -> :waiting_question
            run.retry_detail != nil and run.status == :running -> :retrying
            true -> run.status
          end

        # `agents/2` reads the newest agents only: were all of this run's read?
        complete? = is_nil(whole_since) or DateTime.after?(row.inserted_at, whole_since)
        run = panel_run(run, row, ns, interactions, panel, state, complete?)
        {row.id, %{run | interactions: interactions, approval: approval, status: status}}
      end)

    live_messages =
      Enum.flat_map(runs, fn {_, run} ->
        if run.status in @terminal, do: [], else: Enum.map(run.records, & &1.id)
      end)

    metadata = workspace_metadata(Conversations.get!(state.opts[:conversation_id]), state)
    revision = Enum.max([state.revision | Enum.map(Map.values(runs), & &1.revision)])
    revision = if metadata != state.metadata, do: revision + 1, else: revision

    verdicts =
      Enum.flat_map(agents, fn n ->
        case verdict_body(n) do
          nil -> []
          body -> [{n.id, body}]
        end
      end)

    background = background_bodies(ids)

    %{
      state
      | runs: runs,
        copied: copied,
        order: Enum.map(rows, & &1.id),
        streams: Map.take(state.streams, live_messages),
        revision: revision,
        metadata: metadata,
        changes: Map.new(checkpoints, &{&1.id, change_body(&1, state)}),
        verdicts: Map.new(verdicts),
        agent_models: Map.take(state.agent_models, Enum.map(agents, & &1.id)),
        # A query's page holds a subset of the agents and is thrown away:
        # only the service's own projection ends calls and timers.
        agent_status:
          if(reload?,
            do:
              AgentStatus.retain(
                state.agent_status,
                Enum.map(agents, & &1.id),
                state.task_supervisor
              ),
            else: state.agent_status
          ),
        background: background,
        background_exits: if(reload?, do: background_exits, else: state.background_exits),
        shells: if(reload?, do: shell_bodies(state), else: state.shells),
        inputs:
          if(reload?,
            do: %{
              rows: rows,
              records: records,
              agents: agents,
              ops: ops,
              checkpoints: checkpoints,
              checkpoint_counts: checkpoint_counts,
              plans: plans,
              panel: panel,
              panel_ops: panel.ops
            },
            else: state.inputs
          )
    }
    |> background_tick()
  end

  defp record_item(r, op_facts) do
    r = settle_wait(r)

    %{
      id: r.id,
      node_id: r.node_id,
      role: message_role(r.role),
      text: r.text,
      reasoning: r.reasoning,
      status: if(r.role == "user", do: "done", else: normalize_node_status(r.status)),
      revision: stamp(r.updated_at),
      created: stamp(r.inserted_at),
      text_bytes: r.text_bytes,
      reasoning_bytes: r.reasoning_bytes,
      attachments: Map.get(r, :attachments, []),
      kind: item_kind(r),
      tool: tool_call(r, op_facts),
      agent_id: r.agent_id,
      tokens_in: r.tokens_in || 0,
      tokens_out: r.tokens_out || 0,
      at: ms(r.started_at) || ms(r.inserted_at) || 0,
      steer: Map.get(r, :steer) in [1, true],
      thought: Map.get(r, :thought) in [1, true]
    }
  end

  # /sessions: the turns a fork copied. They have no run, so they are in no list
  # of runs; `transcript/3` reads them as it reads a run's records.
  defp copied_turns(records, op_facts) do
    records
    |> Enum.chunk_by(& &1.run_id)
    |> Enum.map(fn [first | _] = turn ->
      %{
        id: first.run_id,
        node_id: first.run_id,
        attempt_id: first.run_id,
        created: stamp(first.inserted_at),
        records: Enum.map(turn, fn r -> %{record_item(r, op_facts) | kind: "text"} end)
      }
    end)
  end

  # When as many agents were read as `agents/2` reads at most, only a run that
  # started after the oldest of them surely has them all; nil: every run has.
  defp whole_since(agents) do
    if length(agents) >= PersistedProjection.agents_limit(),
      do: List.last(agents).inserted_at
  end

  # pass70 C6: what the projected runs left running (`Tools.BackgroundProcs`,
  # an ETS table; empty when the runtime has none).
  defp background_bodies([]), do: %{}

  defp background_bodies(run_ids) do
    runs = MapSet.new(run_ids)

    SwarmCode.Domain.Tools.BackgroundProcs.list_all()
    |> Enum.filter(&MapSet.member?(runs, &1.run_id))
    |> Enum.take(200)
    |> Map.new(fn entry ->
      id = "#{entry.run_id}:#{entry.os_pid}"

      {id,
       %{
         "id" => id,
         "run_id" => entry.run_id,
         "agent_id" => nil,
         "pid" => entry.os_pid,
         "command" => preview(to_string(entry.command), 512),
         "cwd" => nil,
         "state" => "running",
         "exit_code" => nil,
         "started_at" => ms(entry.started_at),
         "output_bytes" => 0,
         "revision" => stamp(entry.started_at)
       }}
    end)
  rescue
    _ -> %{}
  end

  defp background_for(runs, state) do
    shown = MapSet.new(runs, & &1.id)

    state.background
    |> Map.values()
    |> Enum.filter(&MapSet.member?(shown, &1["run_id"]))
    |> Enum.sort_by(&{&1["started_at"], &1["id"]})
  end

  defp background_tick(%{background: background, background_tick: nil} = state)
       when map_size(background) > 0,
       do: %{state | background_tick: Process.send_after(self(), :background_tick, 5_000)}

  defp background_tick(state), do: state

  # The changes and verdicts of the runs a snapshot shows, newest first.
  defp changes_for(runs, state) do
    ids = MapSet.new(runs, & &1.id)

    state.changes
    |> Map.values()
    |> Enum.filter(&MapSet.member?(ids, &1["run_id"]))
    |> Enum.sort_by(&{&1["at"], &1["id"]}, :desc)
    |> Enum.take(200)
  end

  defp verdicts_for(runs, state) do
    ids = MapSet.new(runs, & &1.id)

    state.verdicts
    |> Map.values()
    |> Enum.filter(&MapSet.member?(ids, &1["run_id"]))
    |> Enum.sort_by(&{&1["revision"], &1["id"]}, :desc)
    |> Enum.take(200)
  end

  # The page, its cursors and those of its transcript: the same, unless the page is one of
  # the runs (a workspace's), whose transcript is the conversation's newest rows.
  defp query_projection(params, scope, state) do
    conv = state.opts[:conversation_id]
    slot = params["slot"]
    limit = params["page_size"]
    direction = if params["cursor"], do: params["direction"], else: "before"
    transcript_slot? = slot == "transcript" or (slot == "inspector" and scope.kind == :run)

    with {:ok, rows, rb, ra} <-
           PersistedProjection.runs(
             conv,
             scope,
             if(transcript_slot?, do: nil, else: params["cursor"]),
             direction,
             limit
           ),
         {:ok, records, tb, ta} <-
           PersistedProjection.records(
             conv,
             scope,
             if(transcript_slot?, do: params["cursor"]),
             if(transcript_slot?, do: direction, else: "before"),
             limit
           ) do
      metadata =
        if transcript_slot?,
          do:
            PersistedProjection.run_metadata(
              conv,
              Enum.uniq(for r <- records, r.copied == 0, do: r.run_id)
            ),
          else: rows

      agents = PersistedProjection.agents(conv, Enum.map(metadata, & &1.id))
      temp = build_projection(state, metadata, records, agents)

      {:ok, temp, if(transcript_slot?, do: {tb, ta}, else: {rb, ra}), {tb, ta}}
    end
  end

  # pass 77 C-VER-1: the answer of a workflow's `await_user` gate (see
  # `workflow_gate/3`) is the typed text, else the chosen options as the workflow
  # wrote them (a card may show one of them shortened); it resumes the run. Any
  # other question goes to its RunServer.
  defp answer_question(%{kind: "workflow"} = run, %{"node_id" => node_id}, p, _, indices)
       when node_id == run.id do
    custom = String.trim(p["custom_text"] || "")

    with {:ok, answer} <- if(custom != "", do: {:ok, custom}, else: chosen(run.id, indices)),
         {:ok, _} <-
           SwarmCode.Domain.FeatureCatalog.control_workflow(run.id, :resume, answer: answer) do
      :ok
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp answer_question(run, _item, p, index, indices),
    do: RunServer.answer_question(run.id, p["node_id"], index, indices, p["custom_text"] || "")

  defp chosen(run_id, indices) do
    case SwarmCode.Domain.Workflows.get_run(run_id) do
      %{gate_options: options} when is_list(options) ->
        labels = Enum.map(indices, &Enum.at(options, &1))
        if Enum.all?(labels, &is_binary/1), do: {:ok, Enum.join(labels, ", ")}, else: :error

      _ ->
        :error
    end
  end

  # pass 77 C-VER-1: a workflow parked on `await_user` holds its question on the
  # workflow row, not in the engine's question table, so no pending interaction
  # names it. It is projected as a one-question interaction whose id is the run
  # (`node_id` = the run id): `question.answer` resumes the run with the answer
  # (`execute/4`), the way the desktop's gate card does.
  #
  # A script may ask anything: the question is cut to what a card can hold and says
  # so, and it may come without options. The options are shown whole while the card
  # holds them: two may differ in one word only.
  @gate_question_bytes 16_384
  @gate_options 12
  # The terminal reads 64 KB of one text, and a delta 128 KB of JSON; a question past
  # either would end its watch or its connection.
  @gate_label_bytes 65_536
  @gate_card_bytes 122_880

  defp workflow_gate(%{kind: "workflow", status: "waiting_user"} = row, run, state) do
    case SwarmCode.Domain.Workflows.get_run(row.id) do
      %{gate_question: question} = wf when is_binary(question) and question != "" ->
        revision = stamp(wf.updated_at)
        question = shortened(question, @gate_question_bytes)
        labels = Enum.take(wf.gate_options || [], @gate_options)

        base = %{
          "id" => row.id,
          "run_id" => run.id,
          "node_id" => row.id,
          "conversation_id" => state.opts[:conversation_id],
          "kind" => "question",
          "expected_revision" => revision,
          "state" => "pending",
          "question" => nil,
          "approval" => nil,
          "allowed_actions" => [],
          "urgency" => "normal",
          "deadline" => 0,
          "created_at" => revision
        }

        SwarmCode.Daemon.Service.QuestionProjection.rows(
          base,
          [
            %{
              question: question,
              options:
                gate_options(labels, @gate_card_bytes - byte_size(Jason.encode!(question))),
              multiple: false,
              index: 0,
              total: 1
            }
          ],
          %{agent_id: nil, requested_at: nil}
        )

      _no_gate ->
        []
    end
  end

  defp workflow_gate(_row, _run, _state), do: []

  # The longest options are shortened, to half the length again and again, until the
  # card holds them. Each keeps the words that tell it from every other one.
  defp gate_options(labels, room, longest \\ @gate_label_bytes) do
    shown =
      for label <- labels do
        parts = for other <- labels, do: :binary.longest_common_prefix([label, other])
        shortened(label, longest, parts)
      end

    if byte_size(Jason.encode!(shown)) <= room or longest <= 1_024,
      do: Enum.map(shown, &%{label: &1}),
      else: gate_options(labels, room, div(longest, 2))
  end

  # `text` whole when it fits `limit` bytes, else its start, its end (a long question
  # often asks in its last words) and what stands around each of `places` between them,
  # with a mark that says how much there is.
  defp shortened(text, limit, places \\ [])
  defp shortened(text, limit, _places) when byte_size(text) <= limit, do: text

  defp shortened(text, limit, places) do
    size = byte_size(text)
    mark = " … (cut, #{div(size, 1024)} KB in all) … "
    gap = " … "
    places = Enum.uniq([0, size | places])
    piece = div(limit - byte_size(mark), length(places)) - byte_size(gap)

    [first | rest] =
      places
      |> Enum.map(&(&1 |> Kernel.-(div(piece, 4)) |> max(0) |> min(size - piece)))
      |> Enum.sort()
      |> Enum.reduce([], fn
        from, [{start, stop} | done] when from <= stop -> [{start, from + piece} | done]
        from, done -> [{from, from + piece} | done]
      end)
      |> Enum.reverse()
      |> Enum.map(fn {from, to} ->
        text |> binary_part(from, to - from) |> utf8_suffix() |> utf8_prefix()
      end)

    first <> mark <> Enum.join(rest, gap)
  end

  # What waits in a run, and whether something of it could not be asked for.
  defp pending_interactions([], _run, _state), do: {[], false}

  # The run's server is asked once for all that waits in it.
  defp pending_interactions(waiting, run, state) do
    shown = Map.get(state.runs[run.id] || %{}, :interactions, [])

    case RunServer.pending_interactions(run.id) do
      # Its answer is late and nothing says that anything was answered: a call that is
      # still listed as waiting stays as it was shown.
      :busy ->
        since = Map.new(waiting, &{&1.node_id, stamp(&1.since)})
        kept = Enum.filter(shown, &(since[&1["node_id"]] == &1["expected_revision"]))

        {kept, map_size(since) > kept |> Enum.uniq_by(& &1["node_id"]) |> length()}

      rows ->
        details = Map.new(rows, &{&1.node_id, &1})

        {Enum.flat_map(waiting, &pending_interaction(&1, details[&1.node_id], shown, run, state)),
         false}
    end
  end

  defp pending_interaction(p, detail, shown, run, state) do
    since = stamp(p.since)

    base = %{
      "id" => p.node_id,
      "run_id" => run.id,
      "node_id" => p.node_id,
      "conversation_id" => state.opts[:conversation_id],
      "kind" => Atom.to_string(p.kind),
      "expected_revision" => since,
      "state" => "pending",
      "question" => nil,
      "approval" => nil,
      "allowed_actions" => [],
      "urgency" => "normal",
      "deadline" => 0,
      "created_at" => since
    }

    cond do
      is_nil(detail) ->
        []

      p.kind == :approval ->
        [
          %{
            base
            | "approval" => approval_card(detail, p, call_card(detail, p, shown), run, state),
              "allowed_actions" => ["approve", "deny"]
          }
        ]

      # pass75 interview: the ask's clock and who asked when reach the note.
      p.kind == :question ->
        SwarmCode.Daemon.Service.QuestionProjection.rows(
          %{base | "deadline" => unix_ms(detail[:deadline_at]) || 0},
          detail[:questions] || [],
          %{agent_id: detail[:agent_id], requested_at: unix_ms(detail[:requested_at])}
        )

      true ->
        []
    end
  end

  # pass70 C2: the card's facts. The RunServer row (A2's frozen contract)
  # carries `command`, `cwd`, `reason`, `command_family`, `classification`,
  # `allowed_decisions` and `requested_at`; `call` is what `call_card/3` made.
  defp approval_card(detail, p, call, run, state) do
    tool = bound(detail[:tool], 200) || "agent operation"
    classification = classification(detail[:classification])
    family = detail_text(detail, :command_family)
    agent = approval_agent(p.node_id, run)

    %{
      "tool" => tool,
      "permission" => permission(detail[:permission]),
      "cwd" => approval_cwd(detail, state),
      "command_family" => if(classification != "dangerous", do: bound(family, 200)),
      "classification" => classification,
      "agent_id" => agent && agent["id"],
      "agent_name" => agent && bound(agent["name"], 200),
      "requested_at" => unix_ms(detail[:requested_at]) || unix_ms(p.since),
      "allowed_decisions" => decisions(detail[:allowed_decisions], classification, family),
      # cli020 A'2: the mode the RunServer asked under (`"read_only"`: y / d only).
      "approval_mode" => bound(detail[:approval_mode], 32)
    }
    |> Map.merge(call)
  end

  @call_keys ~w(arguments_preview arguments_detail_ref command reason)

  # What the card says of the call does not change while it waits. Every refresh asks
  # for it again, so it is made once and then taken from the projection before.
  defp call_card(detail, p, shown) do
    since = stamp(p.since)

    case Enum.find(shown, &(&1["id"] == p.node_id and &1["expected_revision"] == since)) do
      %{"approval" => %{} = card} ->
        Map.take(card, @call_keys)

      _new ->
        call = ApprovalCall.card(detail)

        %{
          "arguments_preview" => call.preview,
          # Only when the preview leaves something out.
          "arguments_detail_ref" =>
            if(call.total, do: %{"id" => p.node_id <> ":arguments", "total_bytes" => call.total}),
          "command" => call.command,
          "reason" => call.reason && shortened(call.reason, 1024)
        }
    end
  end

  @decisions ~w(approve approve_run always_prefix deny deny_stop)

  # The row's own list when it has one (the RunServer knows what it can do);
  # `always_prefix` only with a family the card shows.
  defp decisions([_ | _] = offered, classification, family) do
    offered = offered |> Enum.map(&to_string/1) |> Enum.filter(&(&1 in @decisions)) |> Enum.uniq()
    remembered? = classification != "dangerous" and family?(family)
    if remembered?, do: offered, else: offered -- ["always_prefix"]
  end

  defp decisions(_none, "dangerous", _family), do: ["approve", "deny", "deny_stop"]

  defp decisions(_none, _classification, family) do
    prefix = if family?(family), do: ["always_prefix"], else: []
    ["approve", "approve_run"] ++ prefix ++ ["deny", "deny_stop"]
  end

  defp family?(text), do: is_binary(text) and String.trim(text) != ""

  defp permission(value) when value in [:read, :write, :execute], do: Atom.to_string(value)
  defp permission(value) when value in ["read", "write", "execute"], do: value
  defp permission(_), do: "write"

  defp classification(value) when value in [:safe, :normal, :dangerous], do: Atom.to_string(value)
  defp classification(value) when value in ["safe", "normal", "dangerous"], do: value
  defp classification(_), do: "unknown"

  defp detail_text(detail, key) do
    case detail[key] do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  # The working directory as the user reads it: relative to the project root,
  # "." for the root itself; nil when the row does not know it.
  defp approval_cwd(detail, state) do
    case detail_text(detail, :cwd) do
      nil ->
        nil

      dir ->
        base = Enum.find(state.roots, &(is_binary(&1) and (dir == &1 or inside?(dir, &1))))

        cond do
          base == dir -> "."
          base -> bound(Path.relative_to(dir, base), 1024)
          true -> bound(dir, 1024)
        end
    end
  end

  defp approval_agent(node_id, run) do
    agent_id =
      Enum.find_value(run.records, fn r -> if r.node_id == node_id, do: r.agent_id end)

    Enum.find(run.agents, &(&1["id"] == agent_id))
  end

  defp unix_ms(value) when is_integer(value) and value > 0, do: value
  defp unix_ms(%DateTime{} = value), do: DateTime.to_unix(value, :millisecond)
  defp unix_ms(%NaiveDateTime{} = value), do: ms(value)
  defp unix_ms(_), do: nil

  defp bound(nil, _), do: nil
  defp bound(false, _), do: nil
  defp bound(text, max) when is_binary(text), do: preview(text, max)
  defp bound(value, max) when is_atom(value), do: bound(Atom.to_string(value), max)
  defp bound(_, _), do: nil

  defp publish_changes(old, state) do
    state = old |> git_triggers(state) |> drop_answered_calls()
    state = if old.metadata != state.metadata, do: broadcast_metadata(state), else: state
    state = publish_entities(old, state)

    Enum.reduce(state.order, state, fn id, acc ->
      run = acc.runs[id]
      previous = old.runs[id]

      if previous == run do
        acc
      else
        acc = broadcast(acc, delta("run_update", run, run.id, summary(run, acc)))

        # Agents move while a run is live: a new lane, a step, a gauge. Each
        # one that differs from the last published body goes out as its own
        # upsert, so the hive and the speaker lines follow without a resync.
        previous_agents = Map.new((previous && previous.agents) || [], &{&1["id"], &1})

        acc =
          Enum.reduce(run.agents, acc, fn agent, a ->
            if previous_agents[agent["id"]] == agent,
              do: a,
              else: broadcast(a, delta("agent_update", run, agent["id"], agent))
          end)

        removed_records =
          ((previous && Enum.map(previous.records, & &1.id)) || []) --
            Enum.map(run.records, & &1.id)

        removed_records =
          PersistedProjection.represented_node_ids(acc.opts[:conversation_id], removed_records)

        acc =
          Enum.reduce(removed_records, acc, fn record_id, a ->
            broadcast(a, delta("transcript_remove", run, record_id, nil))
          end)

        # pass72 F: only the items that changed. Every item of a changed run
        # went out on every tick; a swarm with more than 128 items then
        # overflowed the watch queue at once and the client resynced every few
        # seconds (a 470 KB snapshot each time).
        published =
          if previous,
            do: Map.new(transcript(previous, old), &{&1["id"], &1}),
            else: %{}

        acc =
          Enum.reduce(transcript(run, acc), acc, fn body, a ->
            if published[body["id"]] == body,
              do: a,
              else: broadcast(a, delta("node_upsert", run, body["id"], body))
          end)

        acc = broadcast(acc, delta("activity_upsert", run, run.id, activity(run, acc)))

        old_interactions = if previous, do: previous.interactions, else: []

        acc =
          Enum.reduce(old_interactions, acc, fn item, a ->
            if Enum.any?(run.interactions, &(&1["id"] == item["id"])),
              do: a,
              else: broadcast(a, delta("interaction_remove", run, item["id"], nil))
          end)

        Enum.reduce(run.interactions, acc, fn item, a ->
          broadcast(a, delta("interaction_upsert", run, item["id"], item))
        end)
      end
    end)
  end

  # Changes and verdicts travel like the other entities: an upsert for every
  # body that differs from the last published one, a removal for a checkpoint
  # that left the newest-200 window or was deleted. The body's revision is the
  # delta's, so the client dedupes on it.
  defp publish_entities(old, state) do
    state =
      Enum.reduce(state.changes, state, fn {id, body}, acc ->
        if old.changes[id] == body,
          do: acc,
          else: broadcast(acc, entity_delta("change_upsert", body["run_id"], id, body, acc))
      end)

    state =
      Enum.reduce(Map.keys(old.changes) -- Map.keys(state.changes), state, fn id, acc ->
        gone = old.changes[id]
        broadcast(acc, entity_delta("change_remove", gone["run_id"], id, nil, acc))
      end)

    state =
      Enum.reduce(state.verdicts, state, fn {id, body}, acc ->
        if old.verdicts[id] == body,
          do: acc,
          else: broadcast(acc, entity_delta("verdict_upsert", body["run_id"], id, body, acc))
      end)

    state =
      Enum.reduce(state.background, state, fn {id, body}, acc ->
        if old.background[id] == body,
          do: acc,
          else: broadcast(acc, entity_delta("background_upsert", body["run_id"], id, body, acc))
      end)

    state =
      Enum.reduce(Map.keys(old.background) -- Map.keys(state.background), state, fn id, acc ->
        gone = old.background[id]
        broadcast(acc, entity_delta("background_remove", gone["run_id"], id, nil, acc))
      end)

    # cli020 C15: the conversation's shell items (no run).
    state =
      Enum.reduce(state.shells, state, fn {id, body}, acc ->
        if old.shells[id] == body,
          do: acc,
          else: broadcast(acc, shell_delta("shell_upsert", id, body, acc))
      end)

    Enum.reduce(Map.keys(old.shells) -- Map.keys(state.shells), state, fn id, acc ->
      broadcast(acc, shell_delta("shell_remove", id, nil, acc))
    end)
  end

  # cli020 C22: a run that ended, or files that changed, make the Git facts
  # due (read by the owned task, never here).
  defp git_triggers(old, state) do
    ended? =
      Enum.any?(state.runs, fn {id, run} ->
        run.status in @terminal and match?(%{status: s} when s not in @terminal, old.runs[id])
      end)

    cond do
      ended? -> tap(state, fn _ -> send(self(), {:git_facts, :run_done}) end)
      old.changes != state.changes -> tap(state, fn _ -> send(self(), {:git_facts, :files}) end)
      true -> state
    end
  end

  defp shell_delta(kind, id, body, state),
    do: %{
      "kind" => kind,
      "entity_id" => id,
      "run_id" => nil,
      "conversation_id" => state.opts[:conversation_id],
      "channel" => nil,
      "attempt_id" => nil,
      "text" => nil,
      "body" => body,
      "sequence" => 0,
      "revision" => if(is_map(body), do: body["revision"], else: state.revision)
    }

  defp entity_delta(kind, run_id, entity, body, state) do
    run = state.runs[run_id] || %{id: run_id, revision: state.revision}
    delta(kind, run, entity, body)
  end

  defp broadcast_metadata(state) do
    broadcast(state, %{
      "kind" => "workspace_metadata",
      "entity_id" => nil,
      "run_id" => nil,
      "conversation_id" => state.opts[:conversation_id],
      "channel" => nil,
      "attempt_id" => nil,
      "text" => nil,
      "body" => state.metadata,
      "sequence" => 0,
      "revision" => state.revision
    })
  end

  defp delta(kind, run, entity, body),
    do: %{
      "kind" => kind,
      "entity_id" => entity,
      "run_id" => run.id,
      "conversation_id" => nil,
      "channel" => nil,
      "attempt_id" => nil,
      "text" => nil,
      "body" => body,
      "sequence" => 0,
      "revision" =>
        if(is_map(body), do: Map.get(body, "revision", run.revision), else: run.revision)
    }

  # pass71 F1 (review R1): a reply or prompt travels whole up to
  # `@reply_bytes` (the projection reads that much); a tool's output keeps the
  # 2 KB preview and opens through its detail. A snapshot that would not fit
  # its byte limit falls back to 2 KB for every item, then to less (`snapshot/4`).
  @reply_bytes 8192

  defp transcript(run, state, bound \\ @reply_bytes),
    do:
      Enum.map(run.records, fn row ->
        text_bound = if row.role in ["user", "assistant"], do: bound, else: min(bound, 2048)
        reasoning = preview(row.reasoning, min(bound, 2048))

        node(run, state, row.id, row.role, row.text, row.reasoning, row.status, row.revision)
        |> Map.put("text", preview(row.text, text_bound))
        |> Map.put("reasoning", reasoning)
        |> Map.put("node_id", row.node_id)
        |> Map.put("attachment_refs", attachment_ids(Map.get(row, :attachments, [])))
        |> Map.put("created_sequence", row.created)
        |> Map.merge(%{
          # pass73 T3/T8: a message the running turn took in says so.
          "target_kind" => if(Map.get(row, :steer), do: "steer", else: "main"),
          "target_id" => if(Map.get(row, :steer), do: run.id),
          "kind" => row.kind,
          "tool" => row.tool,
          "agent_id" => row.agent_id,
          "tokens_in" => row.tokens_in,
          "tokens_out" => row.tokens_out,
          "at" => row.at
        })
        # Runs in frames: sent only when set, a text the model did not say.
        |> then(&if(row.thought, do: Map.put(&1, "thought", true), else: &1))
        |> Map.put(
          "detail_ref",
          if(row.text_bytes > byte_size(preview(row.text, text_bound)),
            do: %{"id" => row.id <> ":text", "total_bytes" => row.text_bytes}
          )
        )
        |> Map.put(
          "reasoning_detail_ref",
          if(row.reasoning_bytes > byte_size(reasoning),
            do: %{"id" => row.id <> ":reasoning", "total_bytes" => row.reasoning_bytes}
          )
        )
      end)

  # pass72 S: what the side panel reads beside the rows: the clock, the live
  # runs' recent and open operations (lanes, sentences, whose op waits), the
  # files each agent wrote, workflow phases and goal iterations.
  defp panel_inputs(state, rows) do
    conv = state.opts[:conversation_id]
    ids = Enum.map(rows, & &1.id)

    live =
      for row <- rows, row.status not in ["done", "stopped", "failed", "interrupted"], do: row.id

    ops = PersistedProjection.panel_ops(conv, live)
    workflows = for row <- rows, row.kind == "workflow", do: row.id

    %{
      ops: Enum.group_by(ops, & &1.parent_id),
      parents: Map.new(ops, &{&1.id, &1.parent_id}),
      files: PersistedProjection.files_changed(conv, ids),
      workflows: PersistedProjection.workflow_phases(workflows),
      goals: PersistedProjection.goal_facts(rows),
      calls: panel_calls(state, conv, rows, live, ops)
    }
  end

  # The encoded tool calls of each run and its agents. An ended run's never
  # change, so a reload keeps the ones it read; a live run's are followed from its
  # agents' newest operations. Its history is only read when the two leave a gap
  # (it is seen for the first time, long after it started).
  defp panel_calls(state, conv, rows, live, ops) do
    cached = if state.inputs, do: state.inputs.panel.calls, else: %{}
    ops_by_run = Enum.group_by(ops, & &1.run_id)
    {per_agent, limit} = PersistedProjection.panel_ops_limits()
    oldest = if length(ops) == limit, do: List.last(ops)

    follow = fn id, held ->
      PanelFacts.follow_calls(Map.get(ops_by_run, id, []), held, per_agent, oldest)
    end

    kept =
      for row <- rows,
          calls = kept_calls(row, cached[row.id], row.id in live, follow),
          into: %{} do
        {row.id, calls}
      end

    unread = for row <- rows, not is_map_key(kept, row.id), do: row
    counts = PersistedProjection.tool_calls(conv, Enum.map(unread, & &1.id))
    counts_by_run = Enum.group_by(counts, & &1.run_id)

    for row <- unread, into: kept do
      counted =
        counts_by_run
        |> Map.get(row.id, [])
        |> Enum.group_by(& &1.agent_id, &{&1.slot, &1.count})
        |> Map.new(fn {id, slots} -> {id, Map.new(slots)} end)

      held = if row.id in live, do: follow.(row.id, {counted, :all})
      {row.id, run_calls(row, if(held, do: elem(held, 0), else: counted), held)}
    end
  end

  defp kept_calls(row, cached, true, follow) do
    with {counted, _} = held <- follow.(row.id, cached && cached.held),
         do: run_calls(row, counted, held)
  end

  defp kept_calls(%{finished_at: at}, %{finished_at: at} = cached, false, _) when at != nil,
    do: cached

  defp kept_calls(_row, _cached, _live?, _follow), do: nil

  defp run_calls(row, counted, held) do
    run = Enum.reduce(counted, %{}, fn {_, own}, all -> Map.merge(all, own, &add_calls/3) end)

    %{
      finished_at: row.finished_at,
      held: held,
      run: PanelFacts.calls(run),
      agents: Map.new(counted, fn {id, own} -> {id, PanelFacts.calls(own)} end)
    }
  end

  defp add_calls(_slot, a, b), do: a + b

  # The agents' panel facts (merged into their wire bodies) and the run's.
  # Only they read the live text: `panel.ops`, which AgentStatus decides by, is
  # what the rows say. A chat turn's agents do not: a conversation that has
  # nothing beside its assistant looks as it did before there were frames.
  defp panel_run(run, row, ns, interactions, panel, state, complete?) do
    calls = panel.calls[row.id]

    owner = fn i ->
      get_in(i, ["approval", "agent_id"]) || panel.parents[i["node_id"]] || i["node_id"]
    end

    waiting = Enum.group_by(interactions, owner)
    # Any agent's result may cite a sibling's worktree: strip them all.
    roots = Enum.map(ns, & &1.workspace_path) ++ state.roots
    live_text = if row.kind == "chat", do: %{}, else: state.live_text

    agents =
      Enum.zip_with(ns, run.agents, fn n, body ->
        Map.merge(
          body,
          PanelFacts.agent(n, panel.ops |> Map.get(n.id, []) |> put_live_text(live_text),
            interactions: Map.get(waiting, n.id, []),
            files_changed: Map.get(panel.files, n.id, 0),
            roots: roots
          )
        )
        |> Map.merge(Map.get(calls.agents, n.id, %{}))
      end)

    subs = Enum.filter(ns, &(is_binary(&1.parent_id) and &1.id != row.root_node_id))
    judges = Enum.filter(ns, &match?("Judge" <> _, &1.name || ""))
    goal = panel.goals[row.id]

    verdict =
      judges
      |> Enum.flat_map(&List.wrap(verdict_body(&1)))
      |> Enum.max_by(& &1["round"], fn -> nil end)

    facts = %{
      "needs_you" =>
        PanelFacts.needs_you(interactions, Map.new(agents, &{&1["id"], &1}), panel.parents, roots),
      # Reported = came back with a result; a stopped or failed agent did not.
      "reported" => Enum.count(subs, &PanelFacts.reported?/1),
      "total" => length(subs),
      "phases" => PanelFacts.phases(panel.workflows[row.id] || %{}, ns, row.status, complete?),
      "phase" => panel.workflows[row.id] && clip(panel.workflows[row.id].phase, 120),
      "goal_iteration" => goal && goal.iteration,
      "goal_iterations" => goal && goal.iterations,
      "goal_status" => goal && clip(goal.status, 32),
      "round" => if(row.consensus == true, do: length(judges)),
      "rounds" => if(row.consensus == true, do: positive(Map.get(row, :consensus_rounds))),
      "verdict" => verdict && blank_nil(verdict["summary"])
    }

    facts =
      facts
      |> put_pause_reason(row, panel.workflows[row.id])
      |> put_all_failed(row, ns, complete?)
      |> Map.merge(calls.run)

    %{run | agents: agents, panel: facts}
  end

  # A paused workflow run says why it was parked in the run's `error`, the
  # one sentence a headless `-p` run reports when it cannot resume the run. A
  # script's own reason can be of any length. `pause_kind` (sent only then) says
  # what a resume needs: one that ran out of agents needs a higher budget.
  defp put_pause_reason(facts, %{status: "paused"}, %{pause_kind: kind, pause_message: message}) do
    facts = if present?(kind), do: Map.put(facts, "pause_kind", clip(kind, 32)), else: facts
    why = if is_binary(message), do: pause_reason(message), else: ""
    if why == "", do: facts, else: Map.put(facts, "error", why)
  end

  defp put_pause_reason(facts, _row, _workflow), do: facts

  defp pause_reason(message) do
    why = message |> clip(2_048) |> String.replace(~r/\s+/u, " ") |> String.trim()
    if byte_size(why) > 200, do: clip(why, 197) <> "…", else: why
  end

  # An ended run none of whose agents worked. Its `state` and `error` stay as
  # recorded: they drive retry and the exit codes.
  defp put_all_failed(facts, %{status: status} = row, ns, true)
       when status in ["done", "failed", "stopped", "interrupted"] do
    others = Enum.reject(ns, &(&1.id == row.root_node_id))

    if others != [] and Enum.all?(others, &(&1.status == "failed")),
      do: Map.put(facts, "all_failed", true),
      else: facts
  end

  defp put_all_failed(facts, _row, _ns, _complete?), do: facts

  # cli020 C5: the newest open op of an agent of this run that the provider
  # is being asked again for (`Operation` writes `retrying n/N · reason`).
  defp retry_detail(agents, ops) do
    Enum.find_value(agents, fn agent ->
      case ops[agent.id] do
        %{status: "retrying", detail: detail} when is_binary(detail) and detail != "" -> detail
        %{status: "retrying"} -> "retrying"
        _ -> nil
      end
    end)
  end

  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_), do: nil

  defp blank_nil(""), do: nil
  defp blank_nil(text), do: text

  defp summary(run, state),
    do:
      %{
        "created_sequence" => run.created,
        "parent_run_id" => run.parent_run_id,
        "seen_revision" => 0,
        "id" => run.id,
        "conversation_id" => state.opts[:conversation_id],
        "kind" => run.kind,
        "title" => preview(run.prompt, 256),
        "revision" => run.revision,
        "state" => status(run.status),
        "allowed_actions" => actions(run),
        "progress" => nil,
        "tokens_in" => run.tokens_in,
        "tokens_out" => run.tokens_out,
        "cost_usd" => run.cost_usd,
        "model" => run.model,
        "agents_total" => run.agents_total,
        "agents_running" => run.agents_running,
        "needs" => length(run.interactions),
        "changes" => run.changes_count,
        "started_at" => run.started_at,
        "finished_at" => run.finished_at,
        "consensus" => run.consensus,
        "error" => run.error,
        "retry_detail" => if(run.status == :retrying, do: run.retry_detail),
        "plan" => Map.get(run, :plan)
      }
      |> Map.merge(run.stop)
      |> Map.merge(Map.get(run, :panel, %{}))
      |> Map.merge(chain_facts(run))
      |> put_request(run.request)

  defp put_request(body, request) when is_binary(request) and request != "",
    do: Map.put(body, "request", request)

  defp put_request(body, _none), do: body

  # pass 89a (E36): sent only when set, so every other summary keeps its keys.
  defp chain_facts(run) do
    %{
      "continues_run_id" => Map.get(run, :continues_run_id),
      "chained" => Map.get(run, :chained)
    }
    |> Map.reject(fn {_key, value} -> value in [nil, false] end)
  end

  defp member?(_, %{kind: :global, id: nil}), do: true
  defp member?(state, %{kind: :project, id: id}), do: id == state.opts[:project_id]
  defp member?(state, %{kind: :conversation, id: id}), do: id == state.opts[:conversation_id]

  defp member?(state, %{kind: :run, id: id}) do
    conv = state.opts[:conversation_id]
    match?(%{conversation_id: ^conv}, Conversations.get_run(id))
  end

  defp member?(_, _), do: false
  defp run_member?(run, %{kind: :run, id: id}, _), do: run.id == id
  defp run_member?(_, scope, state), do: member?(state, scope)
  defp stamp(nil), do: 0
  defp stamp(%DateTime{} = value), do: DateTime.to_unix(value, :microsecond)
  defp runtime_status("done"), do: :completed
  defp runtime_status("stopped"), do: :cancelled
  defp runtime_status("failed"), do: :failed
  defp runtime_status("interrupted"), do: :interrupted
  defp runtime_status("paused"), do: :paused
  defp runtime_status("waiting_user"), do: :waiting_question
  defp runtime_status(_), do: :running
  defp normalize_node_status("awaiting_approval"), do: "waiting_approval"
  defp normalize_node_status("awaiting_answer"), do: "waiting_question"
  defp normalize_node_status("waiting_user"), do: "waiting_question"
  defp normalize_node_status("retrying"), do: "running"
  defp normalize_node_status(status), do: status
  defp message_role("error"), do: "system"
  defp message_role(role) when role in ["user", "assistant", "tool"], do: role
  defp message_role(_), do: "assistant"
  defp uuid?(id), do: is_binary(id) and match?({:ok, ^id}, Ecto.UUID.cast(id))

  defp attachment_ids(values) when is_list(values),
    do:
      Enum.flat_map(values, fn value ->
        if is_map(value) and is_binary(value["id"]), do: [value["id"]], else: []
      end)

  defp attachment_ids(_), do: []

  # orbit S5: at most one `home_stale` per 500 ms window. The first trigger
  # arms this process's own timer; the rest do nothing until it fires. The
  # timer dies with the process (and `terminate/2` cancels it).
  @home_stale_ms 500

  # orbit int (DAEMON-F3): a chat or goal run (or a stopped swarm) ending in
  # another conversation sends this backend nothing, yet Home shows it as a live
  # bar and bead. The run processes the overview was read from are monitored (a
  # DOWN arms `home_stale`; one already dead answers at once, so no end is lost
  # between the read and now), monitors of runs a later overview no longer
  # lists are dropped, and the monitors die with this process.
  defp watch_live_runs(state, entries) do
    listed = MapSet.new(entries, fn {_id, pid} -> pid end)

    {kept, monitors} =
      Enum.reduce(state.home_monitors, {MapSet.new(), %{}}, fn {ref, {_id, pid} = entry},
                                                               {kept, monitors} ->
        if MapSet.member?(listed, pid) do
          {MapSet.put(kept, pid), Map.put(monitors, ref, entry)}
        else
          Process.demonitor(ref, [:flush])
          {kept, monitors}
        end
      end)

    monitors =
      for {id, pid} <- entries, not MapSet.member?(kept, pid), into: monitors do
        {Process.monitor(pid), {id, pid}}
      end

    %{state | home_monitors: monitors}
  end

  defp arm_home_stale(%{home_timer: nil} = state),
    do: %{state | home_timer: Process.send_after(self(), :home_stale_due, @home_stale_ms)}

  defp arm_home_stale(state), do: state

  # pass 77 C-ARCH-2: which watch slots a delta kind reaches, in one table. A
  # kind that is not listed is scoped (workspace, inspector and transcript
  # windows, never the shell or the activity feed). The table lists every kind
  # this module and `PersistedProjection` emit, so a new kind is a visible
  # decision (`r1019_delta_routes_test.exs` reads the sources to prove it).
  @scoped ~w(workspace inspector transcript)
  # Scoped delta kinds, then the result/payload kinds the two sources also name
  # (they ride request results, not watches; listed so the source scan holds).
  @scoped_kinds ~w(node_upsert agent_update interaction_upsert interaction_remove
                   transcript_remove change_upsert change_remove verdict_upsert
                   stream_append stream_reset)
  @payload_kinds ~w(report notice attachment rewound rewind_turns question navigate main history)
  @routes Map.merge(
            Map.new(@scoped_kinds ++ @payload_kinds, &{&1, @scoped}),
            %{
              "run_update" => ~w(shell workspace inspector transcript),
              "toast" => ~w(shell),
              "rate_limit" => ~w(shell),
              "settings_update" => ~w(shell),
              "settings_task" => ~w(shell),
              "desktop_running" => ~w(shell),
              "vitals" => ~w(shell),
              "elsewhere" => ~w(shell),
              "researches" => ~w(shell),
              "home_stale" => ~w(shell),
              "activity_upsert" => ~w(activity),
              "workspace_metadata" => ~w(workspace),
              "background_upsert" => ~w(workspace inspector),
              "background_remove" => ~w(workspace inspector),
              "shell_upsert" => ~w(workspace inspector),
              "shell_remove" => ~w(workspace inspector)
            }
          )

  defp slot_class(slot) when slot in ["shell", "activity", "workspace", "inspector"], do: slot
  defp slot_class(_transcript_or_pending), do: "transcript"

  @doc false
  def routed?(slot, kind), do: slot_class(slot) in Map.get(@routes, kind, @scoped)

  @doc false
  def routes, do: @routes

  defp broadcast(state, delta) do
    # A run changing is a Home trigger; `home_stale` itself never is.
    state = if delta["kind"] == "run_update", do: arm_home_stale(state), else: state

    # pass74 S1-10: settings deltas belong to no conversation (§3.4.4).
    delta =
      if delta["kind"] in ["settings_update", "settings_task"],
        do: delta,
        else: Map.put(delta, "conversation_id", state.opts[:conversation_id])

    kind = delta["kind"]

    relevant =
      for {key, entry} <- state.watches,
          reaches?(state, entry, kind, delta["run_id"]),
          do: {key, entry}

    case relevant do
      [] ->
        state

      relevant ->
        size = byte_size(Jason.encode!(delta))

        Enum.reduce(relevant, state, fn {key, entry}, acc ->
          deliver(acc, key, entry, delta, size)
        end)
    end
  end

  # Whether the watch gets a delta of this kind about the run. The cheap checks
  # (route, run scope) come before `hears?/2`, which reads the database for the
  # watch of a run that is not held here.
  defp reaches?(state, entry, kind, run_id) do
    routed?(entry.slot, kind) and (entry.scope.kind != :run or entry.scope.id == run_id) and
      hears?(state, entry.scope)
  end

  # Runs in frames: an opened run is watched as long as it is on screen, and its
  # every chunk comes by here. A run this process holds is its conversation's.
  defp hears?(%{runs: runs}, %{kind: :run, id: id}) when is_map_key(runs, id), do: true
  defp hears?(state, scope), do: member?(state, scope)

  defp deliver(acc, key, entry, delta, size) do
    # Coalesce complete entity replacements only. Stream events must retain
    # their channel and order: dropping an append loses tokens, and moving
    # a reset across an append changes the resulting text.
    pending = :queue.to_list(entry.queue)

    pending =
      Enum.reject(pending, fn {old, _} ->
        delta["kind"] not in ["stream_append", "stream_reset", "settings_update"] and
          old["kind"] == delta["kind"] and old["entity_id"] == delta["entity_id"] and
          not (delta["kind"] == "node_upsert" and
                 Enum.any?(pending, fn {queued, _} ->
                   queued["kind"] in ["stream_append", "stream_reset"] and
                     queued["entity_id"] == delta["entity_id"]
                 end))
      end)

    # pass72 G14 (QA Q7): an append to a stream whose newest queued event
    # is an append of the same channel and attempt joins it (the text in
    # order, the newer revision): a chat stream next to a swarm filled
    # the queue with appends (115 of 128) and forced a resync.
    {pending, merged?} = join_append(pending, delta)

    entry = %{
      entry
      | queue: :queue.from_list(pending),
        bytes: Enum.reduce(pending, 0, fn {_, bytes}, n -> n + bytes end)
    }

    if merged? do
      flush(put_in(acc.watches[key], entry), key)
    else
      enqueue_delta(acc, key, entry, delta, size)
    end
  end

  @join_bytes 16_384

  defp join_append(pending, %{"kind" => "stream_append", "entity_id" => id} = delta) do
    index =
      pending
      |> Enum.with_index()
      |> Enum.filter(fn {{old, _}, _} -> old["entity_id"] == id end)
      |> List.last()

    with {{%{"kind" => "stream_append", "text" => old_text} = old, _}, at}
         when is_binary(old_text) <- index,
         %{"text" => text} when is_binary(text) <- delta,
         true <- old["channel"] == delta["channel"] and old["attempt_id"] == delta["attempt_id"],
         true <- byte_size(old_text) + byte_size(text) <= @join_bytes do
      joined = %{old | "text" => old_text <> text, "revision" => delta["revision"]}
      {List.replace_at(pending, at, {joined, byte_size(Jason.encode!(joined))}), true}
    else
      _ -> {pending, false}
    end
  end

  defp join_append(pending, _delta), do: {pending, false}

  defp enqueue_delta(acc, key, entry, delta, size) do
    if :queue.len(entry.queue) >= 128 or entry.bytes + size > 1_048_576 or size > 131_072 or
         (is_binary(delta["text"]) and byte_size(delta["text"]) > 65_536) do
      {connection, ref} = key
      # pass72 F: what filled the queue, by kind (never a payload).
      kinds =
        entry.queue
        |> :queue.to_list()
        |> Enum.frequencies_by(fn {queued, _} -> queued["kind"] end)

      Logger.info(
        "watch queue overflow: #{:queue.len(entry.queue)} deltas, #{entry.bytes} bytes, " <>
          "next #{size} bytes, #{inspect(kinds)}"
      )

      send(connection, {:service_overflow, self(), ref})
      unwatch(acc, key)
    else
      entry = %{
        entry
        | queue: :queue.in({delta, size}, entry.queue),
          bytes: entry.bytes + size
      }

      flush(put_in(acc.watches[key], entry), key)
    end
  end

  # pass72 F: up to @watch_window deltas ride ahead of the client's credit
  # (the connection allows 16 frames and 512 KiB in flight). One at a time made
  # every delta wait for a whole UI frame, so a busy swarm filled the 128-delta
  # queue in seconds and the watch fell into a loop of overflow resyncs, each a
  # full snapshot. A big delta still goes alone.
  @watch_window 8
  @window_delta_bytes 32_768

  defp flush(state, {connection, ref} = key) do
    case state.watches[key] do
      %{ready: true, sequence: sequence, acked: acked} = entry
      when sequence - acked < @watch_window ->
        case :queue.out(entry.queue) do
          {{:value, {delta, size}}, queue}
          when sequence == acked or size <= @window_delta_bytes ->
            send(
              connection,
              {:service_delta, self(), ref, Map.put(delta, "sequence", sequence + 1)}
            )

            state
            |> put_in([Access.key(:watches), key], %{
              entry
              | sequence: sequence + 1,
                queue: queue,
                bytes: entry.bytes - size
            })
            |> flush(key)

          _ ->
            state
        end

      _ ->
        state
    end
  end

  defp unwatch(state, key) do
    case Map.pop(state.watches, key) do
      {nil, _} ->
        state

      {entry, watches} ->
        Process.demonitor(entry.monitor, [:flush])
        sync_vitals(release_shell(%{state | watches: watches}))
    end
  end

  # cli021 C2: the vitals measure and send only while a client watches the
  # shell (the TUI always does); the process is told after every watch change.
  defp sync_vitals(%{vitals: vitals} = state) when is_pid(vitals) do
    Vitals.demand(vitals, Enum.any?(state.watches, fn {_key, entry} -> entry.slot == "shell" end))
    state
  end

  defp sync_vitals(state), do: state

  # A snapshot over its byte limit gives up in steps: the length of the messages,
  # then what only the frames of the runs read, first that of ended work. With none of
  # it left every text is shown by its start and opens through its detail, so 200 rows
  # of any text (a control character is six bytes in JSON) fit one message.
  @snapshot_steps [
    {@reply_bytes, :all},
    {2_048, :all},
    {2_048, :live},
    {2_048, :none},
    {512, :none},
    {128, :none}
  ]

  defp snapshot(params, scope, request_id, state) do
    projected = query_projection(params, scope, state)

    Enum.reduce_while(@snapshot_steps, nil, fn step, _over ->
      case snapshot(params, scope, request_id, projected, step) do
        {:error, :capacity_exceeded} = over -> {:cont, over}
        other -> {:halt, other}
      end
    end)
  end

  defp snapshot(params, scope, request_id, projected, {bound, facts}) do
    with {:ok, state, {before, after_cursor}, {older, newer}} <- projected do
      runs =
        state.order |> Enum.map(&state.runs[&1]) |> Enum.filter(&run_member?(&1, scope, state))

      limit = params["page_size"]

      items =
        Enum.flat_map(runs ++ state.copied, &transcript(&1, state, bound))
        |> Enum.sort_by(&{&1["created_sequence"], &1["id"]})

      pending = Enum.flat_map(runs, & &1.interactions)
      run_bodies = Enum.map(runs, &(&1 |> summary(state) |> frame_facts(facts)))

      agents =
        Enum.flat_map(runs, & &1.agents) |> Enum.take(limit) |> Enum.map(&frame_facts(&1, facts))

      slot = params["slot"]

      source =
        case slot do
          "transcript" -> items
          "pending" -> pending
          "activity" -> Enum.map(runs, &activity(&1, state))
          _ -> run_bodies
        end

      selected = Enum.take(source, limit)

      with true <- true do
        base = page_info(request_id, selected, before, after_cursor)

        transcript = window(Enum.take(items, -limit), request_id, older, newer)

        kind =
          %{
            "shell" => "shell_snapshot",
            "workspace" => "workspace_snapshot",
            "transcript" => "transcript_window",
            "pending" => "pending_interactions",
            "activity" => "activity_snapshot",
            "inspector" => "run_detail_snapshot"
          }[slot]

        body =
          case slot do
            "shell" ->
              Map.merge(base, %{
                "rate_limits" =>
                  state.rate_limits |> Map.values() |> Enum.sort_by(& &1["provider"]),
                "vitals" => vitals_body(state),
                "elsewhere" => elsewhere_body(state),
                "runs" => selected,
                "connection" => %{
                  "state" => "connected",
                  "source_epoch" => state.opts[:source_epoch]
                },
                "counts" => counts(runs)
              })
              |> put_researches(state)

            "workspace" ->
              Map.merge(base, %{
                "allowed_actions" => ["send", "queue"],
                "revision" => state.revision,
                "seen_revision" => 0,
                "runs_page" => base,
                "interactions_page" => page_info(request_id, Enum.take(pending, limit)),
                "conversation_id" => state.opts[:conversation_id],
                "runs" => selected,
                "transcript" => transcript,
                "interactions" => Enum.take(pending, limit),
                "changes" => changes_for(runs, state),
                "verdicts" => verdicts_for(runs, state),
                "agents" => agents,
                "background" => background_for(runs, state),
                "shells" =>
                  state.shells
                  |> Map.values()
                  |> Enum.sort_by(&{&1["at"], &1["id"]})
                  |> Enum.take(-50)
              })
              |> Map.merge(state.metadata)

            "inspector" ->
              Map.merge(base, %{
                "run" => List.first(selected),
                "agents" => agents,
                "transcript" => transcript,
                "tab" => "thread"
              })

            "activity" ->
              Map.merge(base, %{"items" => selected, "counts" => counts(runs)})

            _ ->
              Map.put(base, "items", selected)
          end

        fit(kind, body, params["byte_limit"])
      end
    end
  end

  defp frame_facts(body, :all), do: body
  defp frame_facts(body, :none), do: Map.drop(body, ~w(request said calls calls_at))
  defp frame_facts(%{"finished_at" => nil} = body, :live), do: body

  # The turns of a goal are told apart by their whole request.
  defp frame_facts(body, :live) do
    body = Map.drop(body, ~w(said calls calls_at))

    if is_binary(body["request"]) and body["kind"] != "goal",
      do: Map.update!(body, "request", &clip(&1, 120)),
      else: body
  end

  # A client may ask for a body as long as a whole frame, but it travels in a message.
  defp fit(kind, body, bytes) do
    if byte_size(Jason.encode!(body)) <= min(bytes, Frame.max_value_bytes()),
      do: {:ok, kind, body},
      else: {:error, :capacity_exceeded}
  end

  # orbit S4: the month spend read within the last 10 s, else nil (the job reads
  # it again).
  @home_month_ms 10_000

  defp cached_month(%{home_month: {at, month}}) do
    if System.monotonic_time(:millisecond) - at < @home_month_ms, do: month
  end

  defp cached_month(_state), do: nil

  # orbit S4: a `home.overview` body within `limit` bytes. Conversations leave
  # from the last project backwards (its oldest first, then the previous
  # project's) until the encoding fits; with none left and still too large the
  # reply is the closed `capacity_exceeded` error (`conversation.list`'s code).
  defp fit_home(body, limit) do
    cond do
      byte_size(Jason.encode!(body)) <= limit ->
        {:ok, body}

      home_conversations?(body) ->
        fit_home(drop_last_home_conversation(body), limit)

      true ->
        {:error, :capacity_exceeded}
    end
  end

  defp home_conversations?(body),
    do: Enum.any?(body["projects"], &(&1["conversations"] != []))

  defp drop_last_home_conversation(body) do
    index = Enum.find_index(Enum.reverse(body["projects"]), &(&1["conversations"] != []))
    last = length(body["projects"]) - 1 - index

    %{
      body
      | "projects" =>
          List.update_at(body["projects"], last, fn project ->
            %{project | "conversations" => Enum.drop(project["conversations"], -1)}
          end)
    }
  end

  # `Next.local_zone/0` reads `/etc/localtime`; once per daemon is enough.
  defp local_zone do
    key = {__MODULE__, :local_zone}

    case :persistent_term.get(key, nil) do
      nil ->
        zone = SwarmCode.Domain.Scheduler.Next.local_zone()
        :persistent_term.put(key, zone)
        zone

      zone ->
        zone
    end
  end

  defp workspace_mode(%{consensus: true}), do: "consensus"
  defp workspace_mode(%{ultra: true}), do: "ultra"
  defp workspace_mode(%{authoring_workflow: true}), do: "workflow"
  defp workspace_mode(%{mode: "plan"}), do: "plan"
  defp workspace_mode(_), do: "build"

  defp workspace_metadata(conversation, state) do
    # cli022 F4 / effort review C2: what each slot is sent at (and any asked key
    # the model in force lacks) and where the asked key came from (the overlay
    # below fills an unset chat effort from NCODE_EFFORT).
    {_asked, effort_source} = SessionConfiguration.effective_effort(conversation, :chat)
    {_asked, swarm_source} = SessionConfiguration.effective_effort(conversation, :swarm)
    {effort, effort_not_offered} = SessionConfiguration.sent_effort(conversation, :chat)
    {swarm_effort, swarm_not_offered} = SessionConfiguration.sent_effort(conversation, :swarm)
    stored = conversation

    # The status line names the model this session runs (a `--model` override).
    conversation = SessionConfiguration.overlay(conversation)
    chat = SwarmCode.Domain.Providers.effective_model(conversation, :chat)
    totals = PersistedProjection.conversation_totals(conversation.id)

    %{
      "conversation_id" => conversation.id,
      "mode" => workspace_mode(conversation),
      "project" => project_name(conversation),
      "chat_model" => effective_model_name(conversation, :chat),
      "swarm_model" => effective_model_name(conversation, :swarm),
      # The conversation's own values (nil: it follows a default) ...
      "effort" => stored.effort,
      "swarm_effort" => stored.swarm_effort,
      # ... and cli022 F4 / effort review C2: what each slot is sent at, and where it came from.
      "effort_effective" => effort,
      "effort_source" => Atom.to_string(effort_source),
      "effort_not_offered" => effort_not_offered,
      "swarm_effort_effective" => swarm_effort,
      "swarm_effort_source" => Atom.to_string(swarm_source),
      "swarm_effort_not_offered" => swarm_not_offered,
      # cli022 int (F1): what a new scheduled task follows, Settings' scheduled
      # effort (nil: medium), and the Mac's zone the desktop's form starts on.
      "scheduled_effort_default" =>
        SwarmCode.Domain.Settings.get_cached().default_scheduled_effort,
      # Effort review C9: the levels a new scheduled task's model offers.
      "scheduled_effort_levels" =>
        %{}
        |> SwarmCode.Domain.FeatureCatalog.schedule_effort_keys()
        |> Enum.take(16)
        |> Enum.map(&preview(&1, 32)),
      "local_zone" => local_zone(),
      "models" => model_options(),
      # pass70 C1/C2: the status line's facts.
      "approval_mode" => approval_mode(conversation),
      "trusted" => trusted(conversation),
      "chat_provider" => provider_name(chat),
      # pass74 S1-11 (D11): whether that provider can answer.
      "chat_provider_usable" => provider_usable?(chat),
      "context_used" => totals.context_used,
      "context_window" => context_window(chat),
      "cost_usd" => totals.cost_usd,
      "title" => if(is_binary(conversation.title), do: preview(conversation.title, 256)),
      # pass71 S5: the prompts waiting behind the live turn (`conversations.queued`).
      "queued" => length(conversation.queued || []),
      # pass73 T3/T8: and what they say, so the terminal can show where each
      # send went (bounded: the oldest 20, 2 KB each).
      "queued_texts" =>
        conversation.queued |> List.wrap() |> Enum.take(20) |> Enum.map(&preview(&1, 2048)),
      # cli020 C1: the count again under its 0.2.0 name, whether a stop paused
      # the queue, and the revision `queue.edit` compares.
      "queued_count" => length(conversation.queued || []),
      "queue_paused" => MapSet.member?(state.queue_paused, conversation.id),
      "queue_revision" => queue_revision(conversation.queued || []),
      # cli020 C4: the ncode app is open on the same database.
      "desktop_running" => state.desktop_running,
      # cli020 C17: the levels the dispatcher accepts for this conversation
      # (`CommandDispatcher.efforts/2`), and who checks mission work.
      "effort_levels" => effort_levels(conversation, :chat),
      "swarm_effort_levels" => effort_levels(conversation, :swarm),
      "validator_model" => effective_model_name(conversation, :validator),
      # cli020 C22: the status line's Git facts.
      "git_branch" => state.git.branch,
      "git_dirty" => state.git.dirty,
      # C-FEAT-1/8: the project's custom commands and workflows (names and
      # descriptions only) for the `/` popup and /help.
      "slash_extras" => slash_extras_items(state)
    }
    |> staged_images(state.attachment_ids)
    |> managed_metadata(state.opts[:managed])
  end

  defp managed_metadata(data, nil), do: data

  defp managed_metadata(data, {_, snapshot}) do
    %{chat: chat, worker: worker} = snapshot.()

    Map.merge(data, %{
      "chat_provider" => provider_name({:ok, chat}),
      "chat_provider_usable" => provider_usable?({:ok, chat}),
      "context_window" => context_window({:ok, chat}),
      "chat_model" => chat.model,
      "swarm_model" => worker.model,
      "effort_effective" => chat.effort,
      "swarm_effort_effective" => worker.effort,
      "effort_not_offered" => nil,
      "swarm_effort_not_offered" => nil,
      "approval_mode" => "read_only"
    })
  end

  @slash_extras_empty %{"custom" => [], "workflows" => []}
  @slash_extras_max 200
  @slash_extras_bound_ms 5_000

  defp slash_extras_items(%{slash_extras: %{items: %{} = items}}), do: items
  defp slash_extras_items(_state), do: @slash_extras_empty

  defp slash_extras_job(%{slash_extras: %{task: %Task{}} = extras} = state),
    do: %{state | slash_extras: %{extras | pending: true}}

  defp slash_extras_job(%{slash_extras: extras} = state) do
    conversation_id = state.opts[:conversation_id]

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        {:slash_extras, slash_extras_for(conversation_id)}
      end)

    timer = Process.send_after(self(), {:slash_extras_timeout, task.ref}, @slash_extras_bound_ms)
    %{state | slash_extras: %{extras | task: task, timer: timer, pending: false}}
  rescue
    _ -> state
  end

  defp slash_extras_job(state), do: state

  # The task ended: keep its list (`nil`: it died, keep the previous one), run
  # once more if another request came in meanwhile, and send the metadata
  # delta when the list changed (no reload of the projection, as for Git).
  defp slash_extras_done(%{slash_extras: extras} = state, items) do
    if extras.timer, do: Process.cancel_timer(extras.timer)

    state = %{
      state
      | slash_extras: %{extras | task: nil, timer: nil, items: items || extras.items}
    }

    state = if extras.pending, do: slash_extras_job(state), else: state

    case state.metadata do
      %{} = meta ->
        facts = %{"slash_extras" => slash_extras_items(state)}

        if Map.take(meta, Map.keys(facts)) == facts,
          do: state,
          else:
            broadcast_metadata(%{
              state
              | metadata: Map.merge(meta, facts),
                revision: state.revision + 1
            })

      _ ->
        state
    end
  end

  defp slash_extras_done(state, _items), do: state

  # What the terminal's popup needs of `Commands.list/1` and `Workflows.list/1`
  # (the sources `CommandDispatcher` parses with): names and one-line
  # descriptions, never bodies; at most 200 entries in all, sorted by name
  # (workflows keep up to 100 of them, the commands the rest).
  defp slash_extras_for(conversation_id) do
    project =
      case Conversations.get(conversation_id) do
        %{project: project} -> project
        _ -> nil
      end

    workflows =
      project
      |> SwarmCode.Domain.Workflows.list()
      |> Enum.flat_map(fn definition ->
        meta = if is_map(definition.meta), do: definition.meta, else: %{}

        if slash_name?(definition.name),
          do: [
            %{
              "name" => definition.name,
              "description" =>
                slash_description(Map.get(meta, :description) || Map.get(meta, "description"))
            }
          ],
          else: []
      end)
      |> Enum.sort_by(& &1["name"])
      |> Enum.take(div(@slash_extras_max, 2))

    custom =
      project
      |> SwarmCode.Domain.Commands.list()
      |> Enum.flat_map(fn command ->
        body = Map.get(command, :body)

        if slash_name?(command.name),
          do: [
            %{
              "name" => command.name,
              "description" => slash_description(Map.get(command, :description)),
              "args" =>
                is_binary(body) and
                  (String.contains?(body, "$ARGUMENTS") or Regex.match?(~r/\$[1-9]/, body))
            }
          ],
          else: []
      end)
      |> Enum.sort_by(& &1["name"])
      |> Enum.take(@slash_extras_max - length(workflows))

    %{"custom" => custom, "workflows" => workflows}
  rescue
    _ -> @slash_extras_empty
  catch
    # The repo went away mid-read (the session is closing): an empty list.
    :exit, _ -> @slash_extras_empty
  end

  defp slash_name?(name),
    do: is_binary(name) and Regex.match?(~r/\A[A-Za-z0-9_.-]{1,64}\z/, name)

  defp slash_description(text) when is_binary(text) do
    text |> String.split(["\r\n", "\n"], parts: 2) |> hd() |> String.trim() |> preview(200)
  end

  defp slash_description(_), do: ""

  defp vitals_body(%{vitals: pid}) when is_pid(pid), do: Vitals.body(pid)
  defp vitals_body(_state), do: nil

  defp approval_mode(%{project: %{approval_mode: mode}})
       when mode in ["read_only", "auto", "full_access"],
       do: mode

  defp approval_mode(_), do: nil

  defp trusted(%{project: %{} = project}), do: Projects.trusted?(project)
  defp trusted(_), do: nil

  defp provider_name({:ok, %{provider: %{name: name}}}) when is_binary(name) and name != "",
    do: preview(name, 200)

  defp provider_name(_), do: nil

  defp provider_usable?({:ok, %{provider: provider}}), do: SessionConfiguration.usable?(provider)
  defp provider_usable?(_), do: false

  # cli021 C3: the model's context window (the configured one, else the
  # default), not the 75 % trim budget the engine spends of it.
  defp context_window({:ok, %{model: model}}) when is_binary(model),
    do: ContextWindow.window(model, SwarmCode.Domain.Settings.get_cached())

  defp context_window(_), do: nil

  defp project_name(%{project: %{name: name}}) when is_binary(name) and name != "",
    do: preview(name, 200)

  defp project_name(%{project: %{root_path: root}}) when is_binary(root) and root != "",
    do: preview(Path.basename(root), 200)

  defp project_name(_), do: nil

  # Every model a `/model` or `/swarm_model` switch may name, provider by
  # provider, bounded so a gateway that lists hundreds of ids cannot flood the
  # wire. The ids are what the dispatcher resolves; the names are for people.
  defp model_options do
    SwarmCode.Domain.Providers.list()
    |> Enum.flat_map(fn provider ->
      Enum.map(provider.models || [], fn model ->
        %{
          "provider_id" => provider.id,
          "provider" => preview(provider.name || "", 200),
          "model" => preview(model, 200)
        }
      end)
    end)
    |> Enum.filter(&(&1["model"] != ""))
    |> Enum.take(@max_models)
  end

  defp effort_levels(conversation, kind) do
    conversation
    |> CommandDispatcher.efforts(kind)
    |> Enum.take(16)
    |> Enum.map(&preview(to_string(&1), 32))
  end

  defp effective_model_name(conversation, role) do
    case SwarmCode.Domain.Providers.effective_model(conversation, role) do
      {:ok, %{model: model}} -> preview(model, 256)
      _ -> nil
    end
  end

  defp page_info(request_id, items, before_cursor \\ nil, after_cursor \\ nil),
    do: %{
      "state" => "idle",
      "before_cursor" => before_cursor,
      "after_cursor" => after_cursor,
      "request_id" => request_id,
      "error" => nil,
      "presence" => "covered",
      "covered_ids" => Enum.map(items, & &1["id"]),
      "through_sequence" => 0
    }

  defp window(items, id, before_cursor, after_cursor),
    do: Map.put(page_info(id, items, before_cursor, after_cursor), "items", items)

  defp node(run, state, id, role, text, reasoning, status, revision),
    do: %{
      "created_sequence" => run.created,
      "attachment_refs" => [],
      "detail_ref" => detail_ref(id <> ":text", text),
      "reasoning_detail_ref" => detail_ref(id <> ":reasoning", reasoning),
      "target_kind" => "main",
      "target_id" => nil,
      "id" => id,
      "run_id" => run.id,
      "conversation_id" => state.opts[:conversation_id],
      "node_id" => run.node_id,
      "revision" => revision,
      "role" => role,
      "state" => status,
      "text" => preview(text),
      "reasoning" => preview(reasoning),
      "attempt_id" => run.attempt_id,
      "allowed_actions" => []
    }

  defp activity(run, state),
    do: %{
      "seen_revision" => 0,
      "id" => run.id,
      "run_id" => run.id,
      "conversation_id" => state.opts[:conversation_id],
      "kind" => activity_kind(run.status),
      "state" => status(run.status),
      "title" => preview(run.prompt, 256),
      "revision" => run.revision,
      "allowed_actions" => actions(run),
      "interaction" => run.approval || List.first(run.interactions),
      "deadline" => nil,
      "created_at" => run.created
    }

  defp activity_kind(:waiting_approval), do: "approval"
  defp activity_kind(:waiting_question), do: "question"
  defp activity_kind(:paused), do: "paused"
  defp activity_kind(:failed), do: "failure"
  defp activity_kind(s) when s in @terminal, do: "completion"
  defp activity_kind(_), do: "running"

  defp counts(runs),
    do: %{
      "running" => Enum.count(runs, &(&1.status == :running)),
      "waiting" => Enum.count(runs, &(&1.status in [:waiting_approval, :waiting_question])),
      "paused" => Enum.count(runs, &(&1.status == :paused)),
      "failed" => Enum.count(runs, &(&1.status in [:failed, :interrupted])),
      "done" => Enum.count(runs, &(&1.status in [:completed, :cancelled])),
      "unseen" => 0
    }

  defp status(:completed), do: "done"
  defp status(:cancelled), do: "stopped"
  defp status(s), do: Atom.to_string(s)
  # cli020 qa (C6, D16): a failed or stopped run offers `retry`; the client
  # admits `run.retry` only for a run that lists it.
  defp actions(%{status: s}) when s in [:failed, :cancelled], do: ["retry"]
  defp actions(%{status: s}) when s in @terminal, do: []
  defp actions(%{status: :paused}), do: ["continue", "stop", "steer"]
  defp actions(_), do: ["pause", "stop", "steer"]

  defp detail(params, scope, id, state) do
    ref = params["detail_ref"]
    offset = params["offset"]

    base = %{
      "detail_ref" => nil,
      "state" => "error",
      "error" => error(:invalid_request),
      "offset" => offset,
      "text" => "",
      "next_offset" => nil,
      "through_sequence" => 0,
      "request_id" => id
    }

    found =
      case String.split(ref, ":", parts: 2) do
        [entity_id, channel] when channel in ["text", "reasoning"] ->
          if uuid?(entity_id),
            do:
              PersistedProjection.detail(
                state.opts[:conversation_id],
                scope,
                entity_id,
                channel,
                offset,
                params["bytes"]
              )

        # pass70 C8: an edit's or a change's unified diff, cut into windows.
        [entity_id, "diff"] ->
          case cached_diff(state, entity_id, scope) do
            {:ok, text} -> text_window(text, offset, params["bytes"])
            _ -> nil
          end

        # The whole call an approval asks about, for as long as it waits.
        [entity_id, "arguments"] ->
          with key when key != nil <- call_key(state, entity_id, scope),
               {:ok, text} <- Map.fetch(state.diff_cache, key),
               do: text_window(text, offset, params["bytes"]),
               else: (_ -> :stale)

        _ ->
          nil
      end

    case found do
      :stale ->
        %{base | "error" => error(:stale_revision)}

      %{text: raw, total: total} when total > offset ->
        text = preview(raw, params["bytes"])

        if text != "",
          do:
            Map.merge(base, %{
              "state" => "idle",
              "error" => nil,
              "detail_ref" => %{"id" => ref, "total_bytes" => total},
              "text" => text,
              "next_offset" => if(offset + byte_size(text) < total, do: offset + byte_size(text))
            }),
          else: base

      _ ->
        base
    end
  end

  defp text_window(text, offset, bytes) do
    from = min(offset, byte_size(text))
    %{text: binary_part(text, from, min(bytes, byte_size(text) - from)), total: byte_size(text)}
  end

  defp files_page(items, p, id, state) do
    body = %{
      "feature" => "files",
      "title" => "Files",
      "description" => "Files of the project",
      "items" =>
        Enum.map(items, fn item ->
          %{
            "id" => item.id,
            "title" => item.title,
            "subtitle" => item.subtitle,
            "status" => item.status,
            "detail" => item.detail,
            "actions" => [],
            "form" => nil,
            "matches" => item.matches
          }
        end),
      "state" => "idle",
      "before_cursor" => nil,
      "after_cursor" => nil,
      "request_id" => id,
      "error" => nil,
      "presence" => "covered",
      "covered_ids" => Enum.map(items, & &1.id),
      "through_sequence" => state.revision
    }

    case fit("library_snapshot", body, p["byte_limit"]) do
      {:ok, kind, body} -> {result(kind, body), state}
      {:error, code} -> {wire_error(code), state}
    end
  end

  @file_index_ms 30_000

  defp fresh_file_index(%{file_index: {at, paths}}) when is_list(paths) do
    if System.monotonic_time(:millisecond) - at < @file_index_ms, do: paths
  end

  defp fresh_file_index(_state), do: nil

  defp put_file_index(state, paths),
    do: %{state | file_index: {System.monotonic_time(:millisecond), paths}}

  # A diff is computed once and paged from memory: at most 8 of them and
  # 4 MB, the oldest dropped first (and computed again when asked again).
  @diff_cache_entries 8
  @diff_cache_bytes 4_000_000

  # The key of a text that is not in the cache yet, and what reads it.
  defp uncached_text(state, ref, scope) when is_binary(ref) do
    case String.split(ref, ":", parts: 2) do
      [id, "diff"] ->
        conversation = state.opts[:conversation_id]
        diff = state.work.diff
        read = fn -> diff_text(id, scope, conversation, diff) end
        uncached_text(state, {id, scope.kind, scope.id}, read, true)

      [id, "arguments"] ->
        run_id = waiting_run(state, id, scope)

        read = fn ->
          with {:ok, full} <- RunServer.approval_text(run_id, id),
               {:ok, full} <- bounded_diff({:ok, full}),
               do: {:ok, ApprovalCall.whole(full)}
        end

        uncached_text(state, call_key(state, id, scope), read, run_id != nil)

      _ ->
        :cached
    end
  end

  defp uncached_text(_state, _ref, _scope), do: :cached

  defp uncached_text(state, key, read, true) when not is_map_key(state.diff_cache, key),
    do: {:ok, key, read}

  defp uncached_text(_state, _key, _read, _known?), do: :cached

  # The whole text of a call can hold the user's files: it is kept under the one
  # approval that asks about it, and only while that waits.
  defp call_key(state, node_id, scope) do
    with %{} = item <- waiting_approval(state, node_id, scope),
         do: {{:call, node_id, item["expected_revision"]}, scope.kind, scope.id}
  end

  defp waiting_run(state, node_id, scope) do
    with %{} = item <- waiting_approval(state, node_id, scope), do: item["run_id"]
  end

  defp waiting_approval(state, node_id, scope) do
    Enum.find_value(state.runs, fn {run_id, run} ->
      if scope.kind != :run or scope.id == run_id,
        do: Enum.find(run.interactions, &(&1["node_id"] == node_id and &1["kind"] == "approval"))
    end)
  end

  defp wanted_text?(state, {{:call, node_id, revision}, _kind, _id}) do
    Enum.any?(state.runs, fn {_run_id, run} ->
      Enum.any?(
        run.interactions,
        &(&1["node_id"] == node_id and &1["expected_revision"] == revision)
      )
    end)
  end

  defp wanted_text?(_state, _diff), do: true

  defp drop_answered_calls(state) do
    case Enum.reject(state.diff_order, &wanted_text?(state, &1)) do
      [] ->
        state

      answered ->
        %{
          state
          | diff_cache: Map.drop(state.diff_cache, answered),
            diff_order: state.diff_order -- answered
        }
    end
  end

  # One diff never takes more than the whole cache: bigger is refused whole.
  defp bounded_diff({:ok, text}) when byte_size(text) > @diff_cache_bytes,
    do: {:error, :too_large}

  defp bounded_diff(other), do: other

  defp cache_diff(state, key, text) do
    order = List.delete(state.diff_order, key) ++ [key]
    cache = Map.put(state.diff_cache, key, text)
    {cache, order} = trim_diffs(cache, order)
    %{state | diff_cache: cache, diff_order: order}
  end

  defp trim_diffs(cache, [oldest | rest] = order) do
    bytes = cache |> Map.values() |> Enum.map(&byte_size/1) |> Enum.sum()

    if length(order) > @diff_cache_entries or (bytes > @diff_cache_bytes and rest != []),
      do: trim_diffs(Map.delete(cache, oldest), rest),
      else: {cache, order}
  end

  defp trim_diffs(cache, []), do: {cache, []}

  defp cached_diff(state, id, scope) do
    case Map.fetch(state.diff_cache, {id, scope.kind, scope.id}) do
      {:ok, text} -> {:ok, text}
      :error -> :error
    end
  end

  # A checkpoint id (a change) or an op id (an edit): its diff, when it belongs
  # to this conversation (and to the run a run-scoped inspector shows).
  defp diff_text(id, scope, conversation, change_or_op_diff) do
    with true <- uuid?(id),
         {:ok, run_id, diff} <- change_or_op_diff.(conversation, id),
         true <- scope.kind != :run or scope.id == run_id do
      {:ok, diff.text}
    else
      _ -> :error
    end
  end

  defp change_or_op_diff(conversation, id) do
    alias SwarmCode.Domain.FeatureCatalog

    case SwarmCode.Domain.Checkpoints.get(id) do
      %{conversation_id: ^conversation, run_id: run_id} ->
        with {:ok, diff} <- FeatureCatalog.change_diff(conversation, id), do: {:ok, run_id, diff}

      nil ->
        with %{run_id: run_id} <- Conversations.get_node(id),
             {:ok, diff} <- FeatureCatalog.op_diff(conversation, id),
             do: {:ok, run_id, diff}

      _ ->
        :error
    end
  end

  defp detail_ref(id, text),
    do: if(byte_size(text) > 2048, do: %{"id" => id, "total_bytes" => byte_size(text)})

  defp preview(text, max \\ 2048) do
    part = binary_part(text, 0, min(byte_size(text), max))
    utf8_prefix(part)
  end

  defp utf8_prefix(text),
    do:
      if(String.valid?(text),
        do: text,
        else: utf8_prefix(binary_part(text, 0, byte_size(text) - 1))
      )

  defp utf8_suffix(<<byte, rest::binary>>) when byte in 0x80..0xBF, do: utf8_suffix(rest)
  defp utf8_suffix(text), do: text

  defp result(kind, body),
    do: {:ok, %{"op" => "result", "response_kind" => kind, "value" => body}}

  defp accepted(id, ids, feedback \\ nil, disposition \\ nil),
    do: outcome(id, "accepted", ids, nil, feedback, disposition, nil)

  defp reject(id, code), do: outcome(id, "rejected", [], error(code))

  # cli020 C14/C16/C20: an accepted conversation command with its answer
  # (`Outcome.result`); the key is absent from every other outcome.
  defp accepted_result(id, ids, result, feedback \\ nil) do
    {:ok, %{"value" => value} = response} = accepted(id, ids, feedback)
    {:ok, %{response | "value" => Map.put(value, "result", result)}}
  end

  # pass73 T3/T8: a refused command says why and what to do, in words. The
  # error keeps the closed wire code; `reason` carries the service's own
  # reason and the sentence the terminal shows. cli.log names the reason.
  defp refuse(id, reason, text \\ "", op \\ "dispatch") do
    {code, words} = refusal(reason, text)
    Logger.info("SwarmCode daemon refused a command (#{op}): #{code}")

    outcome(id, "rejected", [], error(error_code(reason)), nil, nil, %{
      "code" => code,
      "text" => words
    })
  end

  defp outcome(id, status, ids, error, feedback \\ nil, disposition \\ nil, reason \\ nil),
    do:
      result("outcome", %{
        "status" => status,
        "request_id" => id,
        "identifiers" => ids,
        "interaction" => nil,
        "feedback" => feedback,
        "error" => error,
        "corrective_action" => "none",
        "disposition" => disposition,
        "reason" => reason
      })

  @refusals %{
    nothing_to_compact: "Nothing to compact yet: this conversation has no history to summarise.",
    not_configured: "No model is set up for this conversation; choose one with /model.",
    no_project: "This conversation's project is gone; open another with /resume.",
    database_busy: "The database was busy; send it again.",
    nothing_to_stop: "Nothing is running in this conversation.",
    # cli021 P3: the desktop's sentence (also for a run already resumed or rewound away).
    not_resumable: "Nothing to resume.",
    not_running: "That run is not running any more.",
    not_paused: "That run is not paused.",
    not_found: "That was not found.",
    conversation_not_found: "No such conversation; /resume lists them.",
    ambiguous_run: "More than one run matches; name it more precisely.",
    ambiguous_conversation: "More than one conversation matches; name it more precisely.",
    unknown_model: "No provider lists that model; /model with no argument shows the choices.",
    invalid_effort: "That effort level is not offered for this model.",
    invalid_budget: "That budget is not a number this command takes.",
    budget_too_low: "That budget is too low to start.",
    input_too_large: "That message is too long to send.",
    expansion_too_large: "That command's text grows too long once expanded.",
    not_attachable: "That file cannot be attached; images up to 6 MB can.",
    unknown_workflow: "No workflow by that name; /workflows lists them.",
    invalid_workflow_arguments: "The workflow's arguments did not fit; /workflows shows them.",
    attachments_not_queued:
      "An image cannot wait on the queue; send it without Tab and it goes to the running turn.",
    reports_not_queued:
      "A research report cannot wait on the queue. A message to the assistant sent " <>
        "without Tab takes it along at once.",
    client_only: "That command works in the terminal itself; send it there.",
    too_many_attachments: "At most four images go with one message.",
    operation_failed: "That did not work; cli.log has the details.",
    run_not_found: "That run is not in this conversation any more.",
    agent_not_found: "That agent is not part of this run any more.",
    decision_not_offered: "That answer is not offered for this request.",
    run_finished: "That run has already finished.",
    steer_finished: "That run has finished; send the message in the chat to start a new turn.",
    finished: "That run has already finished.",
    # cli020 C6.
    not_retryable: "Only a failed or stopped run can be retried.",
    nothing_to_undo: "Nothing to undo: no turn of this conversation is left to rewind.",
    # cli020 C14: a pasted clipboard image.
    too_large: "The image is over #{div(Attachments.max_bytes(), 1_000_000)} MB.",
    limit: "At most 4 images per message."
  }

  defp refusal(reason, text) when is_atom(reason) do
    name = command_name(text || "")
    words = Map.get(@refusals, reason) || command_words(reason, name)
    {Atom.to_string(reason), words}
  end

  defp refusal({:provider_required, words}, _text) when is_binary(words),
    do: {"provider_required", words}

  # cli020: a compare-and-set lost (the queue, a run's revision), in words.
  defp refusal({:stale, words}, _text) when is_binary(words), do: {"stale", words}
  # cli020 C11/C15: something still running holds the request, in words.
  defp refusal({:busy, words}, _text) when is_binary(words), do: {"busy", words}

  # cli020: any other closed reason with its own sentence.
  defp refusal({reason, words}, _text) when is_atom(reason) and is_binary(words),
    do: {Atom.to_string(reason), words}

  defp refusal(_reason, text), do: refusal(:operation_failed, text)

  defp command_words(:missing_argument, name) when is_binary(name),
    do: "/#{name} needs #{usage(name) || "an argument"}."

  defp command_words(:unexpected_argument, name) when is_binary(name),
    do: "/#{name} takes no argument; send /#{name} alone."

  defp command_words(:invalid_argument, name) when is_binary(name),
    do: "/#{name} does not take that; it takes #{usage(name) || "something else"}."

  defp command_words(:unknown_command, name) when is_binary(name),
    do: "There is no /#{name}; /help lists the commands."

  defp command_words(_, _), do: "That could not be done."

  defp usage(name) do
    case Enum.find(SwarmCode.Commands.catalogue("/" <> name), &(&1.name == name)) do
      %{args: args} when is_binary(args) and args != "" -> args
      _ -> nil
    end
  end

  defp navigation_feedback(:rewind), do: navigation_feedback(:checkpoints)

  defp navigation_feedback(feature),
    do: %{
      "kind" => "navigate",
      "feature" => Atom.to_string(feature),
      "title" => "",
      "text" => "",
      "conversation_id" => nil
    }

  # cli020 C8/C9/C18: a report with rows (`Feedback.rows`, ≤ 50).
  defp rows_feedback(title, text, subject, rows),
    do:
      Map.merge(report_feedback(title, text), %{
        "subject" => Atom.to_string(subject),
        "rows" => rows |> Enum.take(50) |> Enum.map(&feedback_row/1)
      })

  @row_keys ~w(conversation_id title snippet at name source model description runs tokens_in tokens_out cost_usd)a
  @row_text %{title: 256, snippet: 512, name: 200, source: 64, model: 200, description: 512}

  defp feedback_row(row) do
    Map.new(@row_keys, fn key ->
      value = Map.get(row, key)

      value =
        case @row_text[key] do
          nil -> value
          max when is_binary(value) -> preview(value, max)
          _ -> value
        end

      {Atom.to_string(key), value}
    end)
  end

  defp search_feedback(query, []),
    do:
      rows_feedback(
        "Search: " <> query,
        "Nothing in this project's conversations matches “#{query}”.",
        :search,
        []
      )

  defp search_feedback(query, rows) do
    text =
      Enum.map_join(rows, "\n\n", fn row ->
        "**#{row.title}**\n#{row.snippet}\n/resume " <> String.slice(row.conversation_id, 0, 8)
      end)

    rows_feedback("Search: " <> query, text, :search, rows)
  end

  defp report_feedback(title, text),
    do: %{
      "kind" => "report",
      "feature" => nil,
      "title" => preview(title, 200),
      "text" => if(text == "", do: " ", else: preview(text, 60_000)),
      "conversation_id" => nil
    }

  defp notice_feedback(mode),
    do: %{
      "kind" => "notice",
      "feature" => nil,
      "title" => "Mode",
      "text" => mode_text(mode),
      "conversation_id" => nil
    }

  defp mode_text(:plan), do: "Plan mode enabled"
  defp mode_text(:build), do: "Build mode enabled"
  defp mode_text(:ultra), do: "Ultra mode enabled"
  defp mode_text(:consensus), do: "Consensus mode enabled"
  defp mode_text(:workflow), do: "Workflow mode enabled"
  defp mode_text(_), do: "Mode updated"

  defp goal_feedback(conversation_id, nil),
    do: %{
      "kind" => "report",
      "feature" => nil,
      "title" => "Conversation goal",
      "text" => "No goal is set for this conversation.",
      "conversation_id" => conversation_id
    }

  defp goal_feedback(conversation_id, goal),
    do: %{
      "kind" => "report",
      "feature" => nil,
      "title" => "Conversation goal",
      "text" => goal_text(goal),
      "conversation_id" => conversation_id
    }

  defp goal_text(goal),
    do:
      "Status: " <>
        to_string(goal.status) <>
        "\nMode: " <> to_string(goal.mode) <> "\n\n" <> preview(to_string(goal.text), 60_000)

  defp error(code),
    do: %{
      "code" => Atom.to_string(code),
      "message" => Map.get(@errors, code, "domain command could not be completed")
    }

  defp wire_error(code), do: {:error, Map.put(error(code), "op", "error")}

  # pass71 S2: the slow work, overridable for tests (a blocking fake).
  defp work(overrides) do
    defaults = %{
      file_index: fn root -> elem(SwarmCode.Domain.FeatureCatalog.file_index(root), 0) end,
      diff: &change_or_op_diff/2,
      change_diff: &SwarmCode.Domain.FeatureCatalog.change_diff/2,
      feature_query: &SwarmCode.Daemon.Service.FeatureRequest.execute/4,
      summarize: &AgentStatus.summarize/3,
      # orbit S4: `project |> build.(options, month, revision)` answers
      # `{body, [{run_id, pid}]}` (DAEMON-F3: the registry rows it read).
      home_overview: &HomeOverview.build_watched/4,
      # The /sessions page: `action |> run.(ids, title, facts)`.
      conversations_act: &ConversationActs.run/4,
      # Runs in frames: `project_id |> read.(since)` answers the wire items.
      researches: &Researches.facts/2,
      # pass 89a (A1): an idle holder's route (read in a switch refusal's
      # job) and the ledger write of a command a job answers (owned work).
      resume_route: &__MODULE__.resume_route/3,
      ledger_complete: &CommandLedger.complete/3
    }

    if is_map(overrides),
      do: Map.merge(defaults, Map.take(overrides, Map.keys(defaults))),
      else: defaults
  end

  defp start_job(state, from, job, timeout) do
    state = if job.replace, do: replace_jobs(state, job.key), else: state

    if map_size(state.jobs) >= @max_jobs do
      reply = job_reply(job, wire_error(:capacity_exceeded))
      {:reply, reply, job_settled(job, reply, state)}
    else
      task = Task.Supervisor.async_nolink(state.task_supervisor, job.work)
      timer = Process.send_after(self(), {:job_timeout, task.ref}, timeout)

      entry = %{
        pid: task.pid,
        from: from,
        key: job.key,
        finish: job.finish,
        timer: timer,
        settle: Map.get(job, :settle),
        fallback: Map.get(job, :fallback),
        keep: Map.get(job, :keep, false),
        deleting: Map.get(job, :deleting, [])
      }

      {:noreply, %{state | jobs: Map.put(state.jobs, task.ref, entry)}}
    end
  end

  # pass 89a (A1): a job with its own answer for when its work did not
  # finish (a command's refusal in words), else the given one; and what its
  # answer settles (a command's ledger and response cache), else nothing.
  defp job_reply(%{fallback: fallback}, _response) when is_function(fallback, 0),
    do: fallback.()

  defp job_reply(_job, response), do: response

  defp job_settled(%{settle: settle}, reply, state) when is_function(settle, 2),
    do: settle.(reply, state)

  defp job_settled(_job, _reply, state), do: state

  # pass 89a (A1): the ledger row of a command a job answered is written by
  # owned work (a task of this backend's supervisor, monitored, joined at
  # `terminate/2`), so no callback here waits for the database. The answer
  # is already remembered, so the same request replays from memory meanwhile;
  # a row not written (the write failed, the backend ended first) stays
  # `processing`, which the ledger answers as an unknown outcome, never a
  # second run. It also runs from `terminate/2` (a cancelled job settles
  # there), so a task supervisor already gone leaves the row unwritten
  # rather than cutting the rest of the shutdown short.
  defp complete_later(state, id, reply) do
    complete = state.work.ledger_complete
    project_id = state.opts[:project_id]

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        write_ledger(complete, project_id, id, reply)
      end)

    %{state | ledger_settles: Map.put(state.ledger_settles, task.ref, task)}
  catch
    :exit, _reason ->
      Logger.warning("cli ledger: a command's row was not completed (no task supervisor)")
      state
  end

  # A failed write names its category only (the reply holds the words).
  defp write_ledger(complete, project_id, id, reply) do
    complete.(project_id, id, reply)
    :ok
  rescue
    error ->
      Logger.warning(
        "cli ledger: a command's row was not completed (#{inspect(error.__struct__)})"
      )

      :error
  catch
    kind, _reason ->
      Logger.warning("cli ledger: a command's row was not completed (#{kind})")
      :error
  end

  # pass 89a (A1): at `terminate/2`, the ledger writes still running get a
  # short join, then stop with their owner.
  @ledger_settle_join_ms 1_000

  defp join_ledger_settles(%{ledger_settles: settles}) when map_size(settles) == 0, do: :ok

  defp join_ledger_settles(%{ledger_settles: settles}) do
    settles
    |> Map.values()
    |> Task.yield_many(@ledger_settle_join_ms)
    |> Enum.each(fn
      {task, nil} -> Task.shutdown(task, :brutal_kill)
      _done -> :ok
    end)
  end

  defp replace_jobs(state, key) do
    state.jobs
    |> Enum.filter(fn {_, job} -> job.key == key end)
    |> Enum.reduce(state, fn {ref, _}, acc ->
      cancel_job(acc, ref, wire_error(:stale_revision))
    end)
  end

  defp cancel_jobs(state, response, which \\ fn _job -> true end) do
    refs = for {ref, job} <- state.jobs, which.(job), do: ref
    Enum.reduce(refs, state, &cancel_job(&2, &1, response))
  end

  defp cancel_job(state, ref, response) do
    case Map.pop(state.jobs, ref) do
      {nil, _} ->
        state

      {job, jobs} ->
        Process.demonitor(ref, [:flush])
        Task.Supervisor.terminate_child(state.task_supervisor, job.pid)
        Process.exit(job.pid, :kill)
        cancel_job_timer(job)
        reply = job_reply(job, response)
        GenServer.reply(job.from, reply)
        job_settled(job, reply, %{state | jobs: jobs})
    end
  end

  defp settle_job(state, ref, response) do
    case Map.pop(state.jobs, ref) do
      {nil, _} ->
        state

      {job, jobs} ->
        cancel_job_timer(job)
        reply = job_reply(job, response)
        GenServer.reply(job.from, reply)
        job_settled(job, reply, %{state | jobs: jobs})
    end
  end

  defp cancel_job_timer(%{timer: timer}), do: Process.cancel_timer(timer)

  ## pass74 S1-9/S1-10: settings (spec §3.3.8, §3.3.10)

  # A read runs as a settings job; the `task` view reads this session's own
  # task cache here (no job, no Repo). A newer read with the same key (view,
  # kind, id, project, `options.slot`) replaces an older one.
  defp settings_query(id, %{params: %{"view" => "task"} = params}, _from, state) do
    reply =
      case SettingsTasks.view(state.settings_tasks, params) do
        {:ok, body, tasks} ->
          {SettingsJobs.snapshot_reply("task", {:ok, body}, state.settings_revision, id),
           %{state | settings_tasks: tasks}}

        {:error, error} ->
          {SettingsJobs.snapshot_reply("task", {:error, error}, state.settings_revision, id),
           state}
      end

    {response, next} = reply
    {:reply, response, next}
  end

  defp settings_query(id, %{params: params} = request, from, state) do
    key = SettingsJobs.query_key(params)
    state = replace_settings_jobs(state, key)

    if map_size(state.settings_jobs) >= SettingsJobs.pool() do
      {:reply, wire_error(:capacity_exceeded), state}
    else
      inputs = settings_inputs(state, :query, params, id)
      view = params["view"]

      work = fn -> SettingsJobs.query(params, inputs) end

      finish = fn {answer, marks}, state ->
        state = if marks, do: %{state | settings_seen: marks}, else: state
        {SettingsJobs.snapshot_reply(view, answer, state.settings_revision, id), state}
      end

      start_settings_job(state, from, %{
        key: key,
        command: nil,
        work: work,
        finish: finish,
        timeout: request.timeout_ms
      })
    end
  end

  # A command runs as a settings job, never replaceable (M1). The pool is
  # checked before the ledger admits it; a command with pasted secrets is not
  # durable and not remembered, and its fingerprint masks them (§3.3.10).
  defp settings_command(id, _scope, %{params: %{"action" => "task.cancel"} = params}, _, state) do
    task_id = get_in(params, ["target", "task_id"])

    {value, state} =
      case SettingsTasks.cancel(state.settings_tasks, task_id) do
        {:ok, tasks, bodies} ->
          {settings_value(:accepted, nil, id, state),
           emit_settings_tasks(%{state | settings_tasks: tasks}, bodies)}

        :finished ->
          {settings_value(:unchanged, "That already finished.", id, state), state}

        {:error, error} ->
          {SwarmCode.Daemon.Service.Settings.Wire.result(error, id, state.settings_revision),
           state}
      end

    {:reply, SettingsJobs.result_reply(value), state}
  end

  defp settings_command(id, scope, %{params: params} = request, from, state) do
    fingerprint = SettingsJobs.fingerprint(scope, params)
    durable = not SettingsJobs.secrets?(params)

    cond do
      match?({^fingerprint, _}, state.requests[id]) ->
        {:reply, elem(state.requests[id], 1), state}

      is_tuple(state.requests[id]) ->
        {:reply, reject(id, :request_conflict), state}

      map_size(state.settings_jobs) >= SettingsJobs.pool() ->
        {:reply, SettingsJobs.busy_reply(id, state.settings_revision), state}

      true ->
        admission =
          if durable,
            do: CommandLedger.admit(state.opts[:project_id], id, scope, fingerprint),
            else: :new

        case admission do
          {:replay, saved} ->
            {:reply, saved, state}

          {:unresolved, _} ->
            {:reply, unknown_outcome(id), state}

          {:conflict, reason} ->
            {:reply, reject(id, reason), state}

          :new ->
            inputs = settings_inputs(state, :command, params, id)
            work = fn -> SettingsJobs.command(params, id, inputs) end

            finish = fn answer, state ->
              {value, state} = settings_answer(answer, id, state)
              settle_settings_command(state, id, fingerprint, durable, value)
            end

            start_settings_job(state, from, %{
              key: nil,
              command: %{id: id, fingerprint: fingerprint, durable: durable},
              work: work,
              finish: finish,
              timeout: max(request.timeout_ms - 1_000, 1_000)
            })
        end
    end
  end

  defp settings_answer({:ok, result}, id, state),
    do:
      {SwarmCode.Daemon.Service.Settings.Wire.result(result, id, state.settings_revision), state}

  defp settings_answer({:task, spec, result}, id, state) do
    case SettingsTasks.start(state.settings_tasks, spec) do
      {:ok, tasks, task_id, bodies} ->
        result = %{result | task: %{task_id: task_id, action: spec.action}}
        state = emit_settings_tasks(%{state | settings_tasks: tasks}, bodies)

        {SwarmCode.Daemon.Service.Settings.Wire.result(result, id, state.settings_revision),
         state}

      {:error, error} ->
        {SwarmCode.Daemon.Service.Settings.Wire.result(error, id, state.settings_revision), state}
    end
  end

  defp settings_answer({:error, error}, id, state),
    do: {SwarmCode.Daemon.Service.Settings.Wire.result(error, id, state.settings_revision), state}

  defp settings_value(status, message, id, state) do
    SwarmCode.Daemon.Service.Settings.Wire.result(
      %SwarmCode.Daemon.Service.Settings.Result{status: status, message: message},
      id,
      state.settings_revision
    )
  end

  # Every settle path of a command job ends here: the ledger row completes
  # (under the 120 KiB guard) and the answer is remembered, unless the command
  # carried secrets.
  defp settle_settings_command(state, id, fingerprint, durable, value) do
    {:ok, _} = response = SettingsJobs.result_reply(value)
    state = %{state | settings_own_at: System.monotonic_time(:millisecond)}

    if durable do
      CommandLedger.complete(state.opts[:project_id], id, response)
      {response, remember_response(state, id, fingerprint, response)}
    else
      {response, state}
    end
  end

  defp settings_inputs(state, kind, params, id) do
    {results, store} =
      SettingsTasks.task_results(
        state.settings_tasks,
        SettingsJobs.declarations(kind, params),
        params,
        params["target"]
      )

    %{
      project_id: state.opts[:project_id],
      conversation_id: state.opts[:conversation_id],
      task_results: results,
      sessions_store: store,
      seen: state.settings_seen,
      revision: state.settings_revision,
      request_id: id
    }
  end

  defp start_settings_job(state, from, job) do
    task = Task.Supervisor.async_nolink(state.task_supervisor, job.work)
    timer = Process.send_after(self(), {:settings_job_timeout, task.ref}, job.timeout)

    entry = %{
      pid: task.pid,
      from: from,
      key: job.key,
      command: job.command,
      finish: job.finish,
      timer: timer
    }

    {:noreply, %{state | settings_jobs: Map.put(state.settings_jobs, task.ref, entry)}}
  end

  defp replace_settings_jobs(state, key) do
    state.settings_jobs
    |> Enum.filter(fn {_, job} -> job.command == nil and job.key == key end)
    |> Enum.reduce(state, fn {ref, job}, acc ->
      acc = kill_settings_job(acc, ref, job)
      GenServer.reply(job.from, wire_error(:stale_revision))
      acc
    end)
  end

  # A job that crashed (`kill?` false), timed out or is stopped with the
  # service (`kill?` true): a read answers `source_unavailable`, a command the
  # `unavailable` settings_result its ledger row completes with (M1).
  defp settle_settings_job(state, ref, kill?) do
    case state.settings_jobs[ref] do
      nil ->
        state

      job ->
        state =
          if kill?,
            do: kill_settings_job(state, ref, job),
            else: forget_settings_job(state, ref, job)

        case job.command do
          nil ->
            GenServer.reply(job.from, wire_error(:source_unavailable))
            state

          %{id: id, fingerprint: fingerprint, durable: durable} ->
            value =
              SwarmCode.Daemon.Service.Settings.Wire.status(
                "unavailable",
                SettingsJobs.unknown_words(),
                id,
                state.settings_revision
              )

            {response, state} = settle_settings_command(state, id, fingerprint, durable, value)
            GenServer.reply(job.from, response)
            state
        end
    end
  end

  defp kill_settings_job(state, ref, job) do
    Process.demonitor(ref, [:flush])
    Task.Supervisor.terminate_child(state.task_supervisor, job.pid)
    Process.exit(job.pid, :kill)
    forget_settings_job(state, ref, job)
  end

  defp forget_settings_job(state, ref, job) do
    Process.cancel_timer(job.timer)
    %{state | settings_jobs: Map.delete(state.settings_jobs, ref)}
  end

  defp settings_task_message(state, message) do
    case SettingsTasks.handle(state.settings_tasks, message) do
      {:ok, tasks, bodies} -> emit_settings_tasks(%{state | settings_tasks: tasks}, bodies)
      :unknown -> state
    end
  end

  defp emit_settings_tasks(state, bodies) do
    Enum.reduce(bodies, state, fn body, acc ->
      revision = acc.revision + 1
      broadcast(%{acc | revision: revision}, SettingsDeltas.task_delta(revision, body))
    end)
  end

  defp mark_settings(state, message) do
    case SettingsDeltas.sections(message) do
      {sections, refresh?} ->
        state = add_settings_sections(state, sections)
        if refresh?, do: schedule_refresh(state), else: state

      :ignore ->
        state
    end
  end

  defp add_settings_sections(state, sections) do
    state = %{state | settings_pending: Enum.uniq(state.settings_pending ++ sections)}

    if state.settings_timer,
      do: state,
      else: %{
        state
        | settings_timer:
            Process.send_after(self(), :settings_update_flush, SettingsDeltas.coalesce_ms())
      }
  end

  # pass74 S1-10 (D11, M9): a prompt starts a turn only when the effective chat
  # provider (after the `--model` overlay) can answer.
  defp usable_chat_provider(state) do
    conversation = SessionConfiguration.overlay(Conversations.get!(state.opts[:conversation_id]))

    case SwarmCode.Domain.Providers.effective_model(conversation, :chat) do
      {:ok, %{provider: provider}} ->
        if SessionConfiguration.usable?(provider),
          do: :ok,
          else: {:error, {:provider_required, provider_required_words(provider)}}

      _ ->
        {:error, {:provider_required, provider_required_words(nil)}}
    end
  end

  defp provider_required_words(%{name: name}) when is_binary(name) and name != "",
    do:
      "No model provider can answer: #{preview(name, 120)} has no key. Add one in /settings providers."

  defp provider_required_words(_provider),
    do: "No model provider can answer. Add one in /settings providers."
end
