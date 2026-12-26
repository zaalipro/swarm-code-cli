defmodule SwarmCode.Domain.Engine do
  @moduledoc "Entry points used by the UI: start chat turns and swarms, stop runs/agents, resolve approvals."

  require Logger
  alias SwarmCode.Domain.{Conversations, Providers, Repo, Settings}
  alias SwarmCode.Domain.Engine.{CrashReport, Prompts, QueueDrain, RunServer, RunSupervisor}

  # Spec 50 §2.4: commands whose turn is defined by the command itself, so a
  # judge would have nothing to judge — the workflow author's turn produces a
  # workflow, a compaction produces a summary. Spec 50 §2.3 moves the mode pill
  # when the chip appears; this is what makes the *run* right even when the pill
  # did not move (a queued message, a scheduled task, a direct engine call).
  @unjudged [:create_workflow, :compact]

  @doc """
  The framing a goal run adds to the goal itself (spec 07 §15).
  """
  def goal_framing,
    do: "Pursue this goal until it is achieved; report progress; stop when done."

  @doc "The framing an approved plan's implementation run reads (spec 50 §7.4)."
  @spec implement_prompt(String.t()) :: String.t()
  def implement_prompt(plan) do
    """
    Carry out this approved plan. It was produced in plan mode and the user has approved it.

    #{plan}

    Rules:
    - Follow the plan's steps in order; do not re-plan and do not ask whether to start.
    - If a step turns out to be wrong or impossible, say so in one line, do the right thing instead, and carry on.
    - Verify your work the way the plan says (tests, a build, a command) before you report.
    - Finish with what changed, file by file, and how you verified it.
    """
  end

  @doc """
  Starts the turn `/goal <text>` produces: the stored user message is
  `/goal <text>` (so the transcript shows the `◎ goal` chip) while the model is
  asked to pursue it (spec 07 §15).
  """
  @spec start_goal_turn(SwarmCode.Domain.Conversations.Conversation.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :not_configured | {:start_failed, term()}}
  def start_goal_turn(conversation, goal, opts \\ []) do
    # The stored message is the user's text with its command markers; the
    # framing lives only in the prompt the model reads (spec 10 §7.3).
    message = opts[:message] || "/goal " <> goal

    start_chat_turn(conversation, message, [],
      prompt: opts[:prompt] || goal <> "\n\n" <> goal_framing(),
      goal_id: opts[:goal_id],
      # Spec 17 §2.2: a goal resumed from the side chat is a follow-up of the
      # sub-session that resumed it.
      reply_to_run_id: opts[:reply_to_run_id]
    )
  end

  @doc """
  Starts a chat turn (an assistant run) in `conversation` with the user's `text`.

  `opts` are the turn's launch options (`:prompt`, `:goal_id`, `:reply_to_run_id`,
  `:launched_by_run_id`, `:approval_mode`, `:store_user`, ...). One is only for callers that
  hold in-memory overrides the database does not (the CLI's `--model` / `NCODE_EFFORT` session
  overlay): `:conversation_overlay`, a 1-arity function applied to the conversation reloaded
  for a turn chained behind an automatic compaction, so the continuation keeps the overrides
  the compactor ran with. The desktop never passes it.
  """
  @spec start_chat_turn(
          SwarmCode.Domain.Conversations.Conversation.t(),
          String.t(),
          [map()],
          keyword()
        ) ::
          {:ok, String.t()}
          | {:error,
             :not_configured
             | :no_project
             | :database_busy
             | {:invalid_message, Ecto.Changeset.t()}
             | :invalid_approval_mode
             | :untrusted_project
             | {:hook_blocked, String.t()}
             | {:start_failed, term()}}
  def start_chat_turn(conversation, text, attachments \\ [], opts \\ []) do
    # pass 72 F8: a per-run approval override is checked before anything runs
    # or is written.
    # pass 72 F9: and the project's `user_prompt_submit` hook may refuse it.
    with :ok <- check_approval_override(conversation, opts[:approval_mode]),
         :ok <- user_prompt_submit(conversation, text) do
      start_checked_chat_turn(conversation, text, attachments, opts)
    end
  end

  # pass 72 F9: exit 2 refuses the send, the hook's stderr is the reason. The
  # hook runs in a supervised task (`Hooks.run_supervised/3`), so the caller's
  # mailbox never sees its port; an untrusted project runs no hook.
  defp user_prompt_submit(conversation, text) do
    root =
      case SwarmCode.Domain.Projects.get_cached(conversation.project_id) do
        %{root_path: root} when is_binary(root) -> root
        _none -> nil
      end

    case SwarmCode.Domain.Hooks.run_supervised(:user_prompt_submit, %{prompt: text}, root) do
      {:block, reason} ->
        reason = String.trim(reason)

        {:error,
         {:hook_blocked,
          if(reason == "", do: "blocked by the user_prompt_submit hook", else: reason)}}

      _ok ->
        :ok
    end
  end

  defp start_checked_chat_turn(conversation, text, attachments, opts) do
    # spec 67 T9 (B34): an automatic compaction asked for by the previous turn
    # runs *before* this turn reserves its own two rows — a summary written from
    # inside a running turn lands above that turn's answer and buries it under
    # the compaction floor for ever. The caller is not held while it runs (this
    # is the LiveView's send handler): it gets the compaction's own run back and
    # the chat turn is chained onto it.
    #
    # spec 74 BUGS-10: the flag is claimed from the row, never read from the
    # caller's struct — a window's copy is stale by design (the flag is set
    # without a broadcast). The claim clears it atomically, so a second send
    # during the wait, or a second window, does not queue a second compaction.
    if Conversations.claim_compact_due(conversation.id) do
      compact_then_turn(%{conversation | compact_due: false}, text, attachments, opts)
    else
      do_start_chat_turn(
        conversation,
        text,
        attachments,
        Keyword.delete(opts, :conversation_overlay)
      )
    end
  end

  defp do_start_chat_turn(conversation, text, attachments, opts) do
    # Spec 25 §3.3: the attached reports go into the *model's* context, never
    # into the stored message — the transcript keeps what the user typed.
    research_ids = List.wrap(opts[:research_ids])

    # A running chat turn never blocks a new one: the UI steers the running agent
    # (see `steer/2`) and only falls back here when that agent has already finished.
    #
    # Spec 50 §2.4: a mode-bearing command owns its turn.
    # Spec 51 §5.7: a resumed run brings its own config (`opts[:consensus]`)
    # and is judged whatever the pill says now.
    judged? =
      is_nil(opts[:run_profile]) and (opts[:consensus] != nil or conversation.consensus == true) and
        opts[:command] not in @unjudged

    # spec 68 T4: bind once so consensus_config is not computed twice.
    cc =
      if judged?,
        do: opts[:consensus] || consensus_config(conversation, opts[:prompt] || text)

    # Spec 51 §1.2: every write that can come back `{:error, :database_busy}` is
    # a `with` clause — a contended write is a flash for the user, never a crash
    # of the LiveView and never a user message without a run.
    #
    # Spec 54 §1.1 (54a A1): the run row and the two message/run pairings were
    # bang matches, and each of them raised `Database busy` into the LiveView
    # under load (one lost goal launch in 54a's fast scenario came from the
    # assistant pairing). They are `with` clauses on a retried write now.
    #
    # spec 55 T7 (55a A5): one transaction per turn start.
    with {:ok, chat} <- chat_model(conversation, opts),
         # spec 67 T12 (B14): *before* `create_turn/4`. A project deleted in
         # another window used to raise `Ecto.NoResultsError` out of
         # `Projects.get!/1` — after the three rows were committed and outside
         # every rescue — and the run row stayed `running` until the next boot.
         {:ok, project} <- fetch_project(conversation),
         {:ok, conversation} <- Conversations.set_title_from(conversation, text),
         # Spec 17 §2.6: the message that launched this run points at it, so the
         # pairing never has to guess from timestamps.
         {:ok, %{user: user, assistant: assistant, run: run}} <-
           open_turn(
             conversation.id,
             # spec 67 T9 (B34): the row the compaction chain already stored, or
             # the attrs to insert now.
             opts[:user_message] ||
               user_attrs(conversation, text, attachments, research_ids, opts),
             %{conversation_id: conversation.id, role: "assistant", content: ""},
             chat_run_attrs(conversation, text, chat, judged?, cc, opts)
           ) do
      link_goal(opts[:goal_id], run)
      labeller = if opts[:goal_id], do: label_run(run, chat)

      # `opts[:prompt]` is what the model reads instead of the stored message —
      # a goal run shows `/goal ship it` and asks for `ship it` + the framing.
      # Spec 17 §2.2: `:context` is the block a side-chat follow-up puts in
      # front of the turn (the goal and its latest report, or the summary of
      # the workflow that just finished). The *stored* message stays the
      # user's own text.
      #
      # spec 74 BUGS-76: the attached reports are not read here (the
      # LiveView's send handler) any more: the stored message carries their
      # ids, the history marks the rebuilt message with them, and the root
      # agent expands them — on this turn and on every later one.
      prompt = with_context(opts[:context], opts[:prompt] || text)

      # Spec 50 §1.2: `list_history_window/2` is `list_messages_window/2` with a
      # floor — it never reaches back past the newest `/compact` summary.
      settings = Settings.get_cached()

      # spec 66 T13: four bytes to the token of the chat model's own trim
      # budget, instead of the literal `8 * 120_000` — on a 1 M model the read
      # window used to be ~4× smaller than the budget the trimmer is sized for,
      # and on a 128 k gateway model it was ~8× larger.
      # pass76 fix-m2-inflight-backfill: the same note for the rows a completed
      # compaction reloads verbatim from behind its summary.
      in_flight = in_flight_beside(conversation.id, run.id)

      history =
        Conversations.list_history_window(
          conversation.id,
          4 * SwarmCode.Domain.Engine.Context.budget(chat.model, settings)
        )
        # The empty row this turn's own answer goes into is not history yet.
        |> Enum.reject(&(&1.id == assistant.id))
        |> ask_last(user, prompt, opts[:launched_by_run_id])
        |> note_in_flight(in_flight)
        |> Prompts.history_to_messages(&note_in_flight(&1, in_flight))

      # spec 70 D3: the session_start hook's output joins the instructions —
      # spec 73 T8: in the RunServer's boot, as owned work, never in the
      # LiveView's send handler or the Scheduler's tick this runs in.
      # spec 74 UI-SPEED-13: and so does `ProjectContext.build/2` itself.
      start_run(%{
        run: run,
        labeller: labeller,
        conversation: conversation,
        project: project,
        settings: settings,
        chat_model: chat,
        swarm_model: swarm_model(conversation, opts),
        run_profile: opts[:run_profile],
        history: history,
        prompt: prompt,
        mode: conversation.mode || "build",
        # Spec 12 §5: the command the user invoked gates the tool list and the
        # system prompt of this turn.
        command: opts[:command],
        # Spec 37 §4.1: nil unless consensus is on for this conversation.
        # Spec 50 §2.4: and never for a command that defines its own turn.
        # spec 68 T4: cc bound once above.
        consensus: cc,
        # Spec 45 §5.2: the rounds the resumed run had already been through,
        # so the RunServer counts on from there.
        consensus_rounds: opts[:consensus_rounds],
        # Spec 51 §5.6: and the last verdict per stage, for the next judge.
        consensus_verdicts: opts[:consensus_verdicts],
        assistant_message: assistant,
        # pass 72 F8: nil, or the mode every op of this run is decided in.
        approval_override: opts[:approval_mode],
        # pass 77 C-FEAT-12: extra directories the file-reading tools may read
        # (never written, never persisted); the CLI's `--add-dir`.
        extra_read_roots: read_roots(opts[:extra_read_roots]),
        # pass 90: this turn's own system addendum (voice), nil unless a short binary.
        system_addendum: addendum(opts[:system_addendum])
      })
    else
      {:error, :database_busy} = busy -> busy
      {:error, :not_configured} = error -> error
      # spec 67 T12 (B14): the conversation's project is gone; nothing was written.
      {:error, :no_project} = error -> error
      # spec 74 BUGS-56: the run this one would resume already has a continuation.
      {:error, :already_resumed} = error -> error
      {:error, %Ecto.Changeset{} = changeset} -> {:error, {:invalid_message, changeset}}
      # spec 55 T7: `create_turn/4` already wraps a message changeset.
      {:error, {:invalid_message, _}} = error -> error
    end
  end

  # pass 72 F8 (CLI 0.2.0 B23, `ncode -p --approval <mode>`): `opts[:approval_mode]`
  # overrides the project's mode for one run, in memory — the project row is
  # never written. An untrusted project (`Projects.trusted?/1`) refuses `auto`
  # and `full_access`: trusting a folder is the user's consent to writes in it,
  # and the override must not be a way around that. The desktop UI does not
  # use it.
  @approval_modes ~w(read_only auto full_access)

  # pass 77 C-FEAT-12: `opts[:extra_read_roots]` — absolute directories that
  # exist, real-pathed, not "/", at most eight; anything else is dropped.
  @max_read_roots 8

  @doc false
  @spec read_roots(term()) :: [String.t()]
  def read_roots(list) when is_list(list) do
    list
    |> Enum.flat_map(&read_root/1)
    |> Enum.uniq()
    |> Enum.take(@max_read_roots)
  end

  def read_roots(_other), do: []

  # pass 90: `opts[:system_addendum]` is appended to one chat turn's system prompt.
  defp addendum(text) when is_binary(text) and text != "" and byte_size(text) <= 2_000, do: text
  defp addendum(_other), do: nil

  defp read_root(dir) when is_binary(dir) do
    with :absolute <- Elixir.Path.type(dir),
         expanded = Elixir.Path.expand(dir),
         true <- File.dir?(expanded),
         {:ok, real} <- SwarmCode.Domain.Tools.Path.real_path(expanded),
         true <- real != "/" do
      [real]
    else
      _ -> []
    end
  end

  defp read_root(_other), do: []

  # The project is read only for a mode that needs its trust.
  defp check_approval_override(conversation, mode) when mode in ["auto", "full_access"],
    do: check_approval_mode(SwarmCode.Domain.Projects.get(conversation.project_id), mode)

  defp check_approval_override(_conversation, mode), do: check_approval_mode(nil, mode)

  @doc """
  pass 74 K3: the pass 72 F8 check of a per-run approval override, for every
  launch that takes one (`start_chat_turn/4`, `start_swarm/3`,
  `SwarmCode.Domain.Workflows.launch/1`). `nil` (no override) and `"read_only"` are
  always allowed; `"auto"` and `"full_access"` are refused in a project the
  user has not trusted (`Projects.trusted?/1`); any other value is invalid.
  A nil project (gone, or "No project") refuses nothing.
  """
  @spec check_approval_mode(%SwarmCode.Domain.Projects.Project{} | nil, term()) ::
          :ok | {:error, :invalid_approval_mode | :untrusted_project}
  def check_approval_mode(_project, nil), do: :ok
  def check_approval_mode(_project, "read_only"), do: :ok

  def check_approval_mode(project, mode) when mode in @approval_modes do
    if is_struct(project) and not SwarmCode.Domain.Projects.trusted?(project),
      do: {:error, :untrusted_project},
      else: :ok
  end

  def check_approval_mode(_project, _mode), do: {:error, :invalid_approval_mode}

  # spec 67 T12 (B14): every turn start reads the project through this, in a
  # `with` clause, before it writes anything.
  defp fetch_project(%{project_id: project_id}) do
    case SwarmCode.Domain.Projects.get(project_id) do
      nil -> {:error, :no_project}
      project -> {:ok, project}
    end
  end

  # Spec 54 §1.1: the run row of a chat turn. spec 55 T7: the attrs only — the
  # write is `Writes.create_turn/4`'s one transaction.
  defp chat_run_attrs(conversation, text, chat, judged?, cc, opts) do
    %{
      conversation_id: conversation.id,
      kind: "chat",
      prompt: text,
      model: chat.model,
      goal_id: opts[:goal_id],
      # Spec 13 §4: a label is present from the first render — the model's
      # label replaces this one when (and if) it arrives.
      label: opts[:goal_id] && fallback_label(text),
      # Spec 37 §6.4: the card says this turn was judged. Spec 40 §2.2:
      # and with what. Spec 50 §2.4: never for a `/create-workflow` or
      # `/compact` turn, whatever the pill said a moment ago.
      consensus: judged?,
      # spec 68 T4: cc bound once in do_start_chat_turn.
      consensus_config:
        if(judged?,
          do: SwarmCode.Domain.Engine.Consensus.persistable(cc, text)
        ),
      # Spec 45 §5.2: a resumed turn names the run it continues.
      resumed_from_run_id: opts[:resume_of],
      # CLI: the workflow whose result this turn continues, so `ncode -p`
      # keeps following what a launched run leads to (`RunServer.continue_assistant/2`).
      launched_by_run_id: opts[:launched_by_run_id],
      # Spec 50 §4: the run remembers the mode it ran in; the conversation's
      # flag is free to change afterwards, and §7's gate asks the run.
      mode: run_mode(conversation, judged?),
      # Spec 50 §7: the planner run this one implements.
      implements_run_id: opts[:implements_run_id],
      started_at: now()
    }
  end

  # Pass 87 N6: an Ultra turn says so on its row (`Run.persona/3` names it from there). A
  # judged turn is a consensus whatever the Ultra flag says (`RunServer.ultra?/1`'s rule).
  defp run_mode(conversation, judged?) do
    if Map.get(conversation, :ultra) == true and judged? != true,
      do: "ultra",
      else: conversation.mode || "build"
  end

  # Spec 51 §1.2: `nil` when the caller stores no user message — a
  # model-launched swarm (the `start_swarm` tool, spec 12 §1) or a run resumed
  # from a card writes none; the assistant's own message introduces it.
  # spec 55 T7: the attrs map only; `Writes.create_turn/4` inserts it.
  defp user_attrs(conversation, text, attachments, research_ids, opts) do
    if Keyword.get(opts, :store_user, true) do
      %{
        conversation_id: conversation.id,
        role: "user",
        content: text,
        attachments: attachments,
        research_ids: research_ids,
        # Spec 13 §3.3: a follow-up sent from the side chat continues that
        # run's thread, so its message says which run it answers.
        reply_to_run_id: opts[:reply_to_run_id]
      }
    else
      nil
    end
  end

  @doc """
  Compacts the conversation (spec 50 §1): a one-agent, tool-less run on the chat
  model that reads the history the next turn would have read and replaces it
  with a structured summary. The summary is stored as a message with role
  `compact`; from then on `Conversations.list_history_window/2` starts there.
  Nothing is deleted — the older messages stay in the database and in the
  transcript, only the model's window moves.

  `focus` is the free text after `/compact` and steers the summary; it may be "".
  """
  @spec start_compact(SwarmCode.Domain.Conversations.Conversation.t(), String.t(), keyword()) ::
          {:ok, String.t()}
          | {:error,
             :not_configured
             | :nothing_to_compact
             | :no_project
             | :database_busy
             | {:invalid_message, Ecto.Changeset.t()}
             | {:start_failed, term()}}
  def start_compact(conversation, focus \\ "", opts \\ []) do
    focus = String.trim(to_string(focus))
    message = String.trim("/compact " <> focus)
    # spec 67 T9 (B35): an automatic compaction is the harness talking to
    # itself. It used to store `/compact` as a user message, which showed up as
    # a bubble nobody typed and came back in T17's "Your earlier requests,
    # verbatim" block as an order to the model.
    auto? = opts[:auto] == true
    settings = Settings.get_cached()

    # Spec 51 §6.6: read exactly what the compactor may send. The old window was
    # `8 × budget` bytes — twice what `Context.trim/1` lets through — so
    # `drop_oldest/2` cut whole exchanges from the front *before* the compactor
    # saw them, and the summary that became the floor for every later read was
    # written from a truncated history without saying so.
    #
    # spec 55 T18 (55a A12): the window is the chat model's own budget.
    chat_model =
      case chat_model(conversation, opts) do
        {:ok, c} -> c.model
        _ -> nil
      end

    rows =
      Conversations.list_history_window(
        conversation.id,
        compact_window_bytes(chat_model, settings)
      )

    # Counted before this turn's own two rows exist.
    omitted = Conversations.count_history_since_floor(conversation.id) - length(rows)

    # spec 55 T7 (55a A5): one transaction per turn start.
    with {:ok, chat} <- chat_model(conversation, opts),
         # spec 67 T12 (B14): before `create_turn/4`, as in `start_chat_turn/4`.
         {:ok, project} <- fetch_project(conversation),
         history when history != [] <- Prompts.history_to_messages(rows),
         {:ok, %{user: _user, assistant: summary, run: run}} <-
           SwarmCode.Domain.Conversations.Writes.create_turn(
             conversation.id,
             if(auto?,
               do: nil,
               else: %{conversation_id: conversation.id, role: "user", content: message}
             ),
             %{conversation_id: conversation.id, role: "compact", content: ""},
             %{
               conversation_id: conversation.id,
               kind: "compact",
               prompt: message,
               model: chat.model,
               # CLI: the run whose continuation this compaction precedes
               # (`compact_then_turn/4`), so `ncode -p` follows it as it follows the turn.
               launched_by_run_id: opts[:launched_by_run_id],
               # Spec 50 §4 (merge): a compactor is never a planner — it reads the
               # history and writes one summary — so the run says `build` outright
               # rather than leaving the column nil for `Run.agent_name/1` to guess.
               mode: "build",
               started_at: now()
             }
           ) do
      prompt = Prompts.compact(focus, omitted: omitted)

      # pass 72 F9: informational, owned by the hooks' task supervisor.
      SwarmCode.Domain.Hooks.run_async(:pre_compact, %{run_id: run.id}, project.root_path)

      start_run(%{
        run: run,
        conversation: conversation,
        project: project,
        settings: settings,
        chat_model: chat,
        swarm_model: swarm_model(conversation, opts),
        run_profile: opts[:run_profile],
        history: history ++ [%{role: "user", content: prompt}],
        prompt: prompt,
        mode: "build",
        command: :compact,
        assistant_message: summary
      })
    else
      [] -> {:error, :nothing_to_compact}
      {:error, :not_configured} -> {:error, :not_configured}
      {:error, :no_project} = error -> error
      {:error, :database_busy} = busy -> busy
      {:error, %Ecto.Changeset{} = changeset} -> {:error, {:invalid_message, changeset}}
      # spec 55 T7: `create_turn/4` already wraps a message changeset.
      {:error, {:invalid_message, _}} = error -> error
    end
  end

  # Spec 51 §6.6: four bytes to the token, less the room the system prompt and
  # `Prompts.compact/2` take out of the same budget. Not raised past the trim
  # budget: the chat model behind an OpenAI-compatible gateway may have a 128 k
  # context, and a bigger window would only 400.
  @compact_margin 40_000
  # spec 55 T18 (55a A12): the window follows the model's own budget.
  #
  # spec 67 T9 (B38): with the settings, as every other caller of `budget/2`
  # does. Without them a pinned `context_window` in Settings -> Pricing was
  # invisible here alone, so the compactor read a window `start_llm/1` then
  # trimmed the front off — the summary was written from a history that had
  # already lost its beginning, silently (spec 51 §6.6's own regression).
  #
  # The notes about what the turns did (`Engine.TurnDigest`) take no room here:
  # the compactor reads as many of them as fit beside the messages.
  defp compact_window_bytes(model, settings),
    do: 4 * SwarmCode.Domain.Engine.Context.budget(model, settings) - @compact_margin

  # spec 67 T9 (B34): how long the chain waits for the compaction the previous
  # turn asked for. The compactor is one LLM call with `max_turns: 1`; past this
  # the chat turn starts anyway rather than leaving the message without a run.
  @auto_compact_wait_ms 60_000

  # The order is not the obvious one. `start_compact/3` reserves its empty
  # `role: "compact"` row *now* and fills it in when the summary arrives, so the
  # floor's position is fixed here — and the user row has to come after it, or
  # the turn's own prompt would sit below its own compaction floor and
  # `list_history_window/2` would hand the agent a history with no user turn in
  # it. Both rows are written in this call either way, so the typed text still
  # appears in the transcript at once.
  defp compact_then_turn(conversation, text, attachments, opts) do
    # Cleared when the compaction *starts* (spec 74 BUGS-10: by the claim in
    # `start_chat_turn/4`): a second send during the wait must not queue a
    # second compaction, and a compaction that fails must not make every later
    # turn pay for the same failure. The next turn over the threshold raises
    # the flag again.
    case start_compact(conversation, "",
           auto: true,
           run_profile: opts[:run_profile],
           launched_by_run_id: opts[:launched_by_run_id]
         ) do
      {:ok, compact_run_id} ->
        user = store_user_now(conversation, text, attachments, opts)
        chain_turn(conversation, text, attachments, opts, user, compact_run_id)
        {:ok, compact_run_id}

      other ->
        Logger.warning(
          "swarm_code: automatic compaction did not start: " <> CrashReport.format(:exit, other)
        )

        do_start_chat_turn(
          conversation,
          text,
          attachments,
          Keyword.delete(opts, :conversation_overlay)
        )
    end
  end

  # The transcript shows what the user typed while the compaction runs; the row
  # is linked to its run by `Writes.resume_turn/4` when the chain gets there.
  defp store_user_now(conversation, text, attachments, opts) do
    attrs = user_attrs(conversation, text, attachments, List.wrap(opts[:research_ids]), opts)

    with true <- is_map(attrs),
         {:ok, message} <- Conversations.insert_message(attrs, conversation.id) do
      Conversations.broadcast(conversation.id, {:message_created, message})
      message
    else
      _other -> nil
    end
  end

  # spec 74 ARCHITECTURE-17: the chain has an owner and a name. It registers
  # as `{:chain, conversation_id, compact_run_id}` before the caller goes on,
  # so `cancel_chains/0,1` — the first thing `stop_all/0,1` does — finds it:
  # a quit or a delete used to stop the compaction, which woke the chain, which
  # started a new chat run through the still-live RunSupervisor. A user stop of
  # the compaction alone still starts the turn, by design.
  defp chain_turn(conversation, text, attachments, opts, user, compact_run_id) do
    caller = self()
    ref = make_ref()

    started =
      Task.Supervisor.start_child(SwarmCode.Domain.TaskSupervisor, fn ->
        key = {:chain, conversation.id, compact_run_id}
        # CLI: the value names the run this turn continues, so `ncode -p` can
        # ask whether a followed run still has a launch pending
        # (`Daemon.Service.RunProcesses.pending?/1`); nil for a user's own send.
        {:ok, _owner} =
          Registry.register(SwarmCode.Domain.Registry, key, opts[:launched_by_run_id])

        send(caller, {ref, :chained})

        # A compaction that failed, timed out or was stopped still leaves the
        # message needing a run: the turn starts either way, against whatever
        # history there is — unless the chain itself was cancelled.
        case await_chain(compact_run_id, @auto_compact_wait_ms) do
          :cancelled -> chain_stopped(conversation, text, user, opts[:goal_id])
          _done_or_timeout -> run_chained_turn(conversation, text, attachments, opts, user)
        end
      end)

    case started do
      {:ok, pid} ->
        monitor = Process.monitor(pid)

        receive do
          {^ref, :chained} -> Process.demonitor(monitor, [:flush])
          {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
        end

      {:error, reason} ->
        chain_failed(conversation, text, user, {:error, reason})
        opts[:goal_id] |> goal_without_run() |> withdraw_goal()
    end

    :ok
  end

  defp run_chained_turn(conversation, text, attachments, opts, user) do
    case Conversations.get(conversation.id) do
      nil ->
        Logger.warning("swarm_code: the conversation went away before its chat turn started")

      fresh ->
        fresh = apply_overlay(fresh, opts)
        opts = opts |> Keyword.delete(:conversation_overlay) |> Keyword.put(:user_message, user)
        added = goal_without_run(opts[:goal_id])

        case do_start_chat_turn(fresh, text, attachments, opts) do
          {:ok, _run_id} ->
            :ok

          # `start_run/1` already paired a failed run and said why.
          {:error, {:start_failed, _reason}} ->
            withdraw_goal(added)

          other ->
            chain_failed(fresh, text, user, other)
            withdraw_goal(added)
        end
    end
  end

  # A goal no run has worked on yet was added for this launch. An open goal is told to every
  # later turn, so it goes with a turn that could not start, as the caller clears it when the
  # turn is not behind a compaction. One that was there before stays open.
  defp goal_without_run(goal_id) do
    case Conversations.get_goal(goal_id) do
      %{run_id: nil} = goal -> goal
      _none_or_older -> nil
    end
  end

  defp withdraw_goal(nil), do: :ok

  defp withdraw_goal(%{id: id}),
    do: settle_goal(id, ["active", "paused"], &Conversations.clear_goal/1)

  # `settle` for the goal as it is now, when it is still in one of these states.
  defp settle_goal(goal_id, statuses, settle) do
    settled =
      Conversations.with_busy_retry(fn ->
        goal = Conversations.get_goal(goal_id)
        if goal && goal.status in statuses, do: settle.(goal), else: {:ok, goal}
      end)

    with {:error, reason} <- settled,
         do:
           Logger.warning(
             "swarm_code: a goal is still open: " <> CrashReport.format(:exit, reason)
           )

    :ok
  end

  # pass 77 C-BUG-12: a caller that launched with in-memory overrides (the CLI's --model /
  # NCODE_EFFORT session overlay) gets them on the chained turn too, not just the compactor.
  # The continuation reloads the conversation from the database, which knows nothing of them.
  defp apply_overlay(conversation, opts) do
    case opts[:conversation_overlay] do
      fun when is_function(fun, 1) -> fun.(conversation)
      _none -> conversation
    end
  end

  # spec 74 ARCHITECTURE-17: AGENTS.md's atomic launch — the stored message
  # gets a `failed` chat run and an assistant row that says why, the shape
  # `compensate_start_failure/2` writes, so the transcript shows the failure
  # under it (and offers Resume). Only when that write fails too does the
  # window hear a typed `{:chain_failed, conversation_id, user_message_id}`.
  defp chain_failed(conversation, text, user, reason) do
    why = reason |> chain_reason() |> SwarmCode.Domain.LLM.HTTP.redact()
    Logger.warning("swarm_code: the chat turn after an automatic compaction failed: " <> why)

    case end_chain(conversation, text, user, "failed", start_failure_message("chat", why)) do
      {:ok, _turn} ->
        :ok

      _not_written ->
        Conversations.broadcast(
          conversation.id,
          {:chain_failed, conversation.id, user && user.id}
        )
    end
  end

  @chain_stopped_text "Stopped before the turn after the automatic compaction started."

  # A cancelled chain (a quit, a delete, `/stop`) leaves the message with a
  # `stopped` run, not with none. Its goal waits for ▶, like that of a stopped turn.
  defp chain_stopped(conversation, text, user, goal_id) do
    if Conversations.get(conversation.id) do
      ended = end_chain(conversation, text, user, "stopped", @chain_stopped_text, goal_id)
      link = with {:ok, %{run: run}} <- ended, do: %{run_id: run.id}, else: (_ -> %{})
      paused = Map.put(link, :status, "paused")
      settle_goal(goal_id, ["active"], &Conversations.update_goal(&1, paused))
    end

    :ok
  end

  defp end_chain(conversation, text, user, status, content, goal_id \\ nil)

  defp end_chain(conversation, text, %Conversations.Message{} = user, status, content, goal_id) do
    now = now()

    SwarmCode.Domain.Conversations.Writes.resume_turn(
      conversation.id,
      user,
      %{conversation_id: conversation.id, role: "assistant", content: content},
      %{
        conversation_id: conversation.id,
        kind: "chat",
        status: status,
        prompt: text,
        mode: conversation.mode || "build",
        goal_id: goal_id,
        started_at: now,
        finished_at: now
      }
    )
  rescue
    error -> {:error, error}
  end

  defp end_chain(_conversation, _text, _no_user, _status, _content, _goal_id),
    do: {:error, :no_message}

  defp chain_reason({:error, :not_configured}),
    do: "no model is configured — add a provider in Settings"

  defp chain_reason({:error, :no_project}), do: "the conversation's project is gone"
  defp chain_reason({:error, :database_busy}), do: "the database was busy"

  defp chain_reason(other),
    do: other |> CrashReport.outline() |> inspect() |> String.slice(0, 200)

  @doc """
  spec 74 ARCHITECTURE-17: cancels the chat turns chained onto an automatic
  compaction — one conversation's, or every one — so that stopping the
  compaction does not wake them into a new run. Each chain is told first and
  writes its `stopped` pairing; one that does not end within the deadline is
  killed.
  """
  @spec cancel_chains(String.t()) :: :ok
  def cancel_chains(conversation_id),
    do: cancel_chain_pids([{{{:chain, conversation_id, :_}, :"$1", :_}, [], [:"$1"]}])

  @spec cancel_chains() :: :ok
  def cancel_chains, do: cancel_chain_pids([{{{:chain, :_, :_}, :"$1", :_}, [], [:"$1"]}])

  # pass 77 RD-6: the chains of `conversation_id` that belong to `run_ids` — the compaction a
  # chain waits on is one of those runs, or the run that launched its turn is.
  defp cancel_chains_of(conversation_id, run_ids) do
    ids = MapSet.new(run_ids)

    pids =
      for {compact_run_id, pid, launched_by} <-
            Registry.select(SwarmCode.Domain.Registry, [
              {{{:chain, conversation_id, :"$1"}, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}
            ]),
          MapSet.member?(ids, compact_run_id) or MapSet.member?(ids, launched_by),
          do: pid

    cancel_chain_list(pids)
  end

  @chain_cancel_ms 5_000

  defp cancel_chain_pids(spec),
    do: cancel_chain_list(Registry.select(SwarmCode.Domain.Registry, spec))

  defp cancel_chain_list(pids) do
    monitors =
      for pid <- pids do
        monitor = Process.monitor(pid)
        send(pid, :cancel_chain)
        {pid, monitor}
      end

    deadline = System.monotonic_time(:millisecond) + @chain_cancel_ms

    Enum.each(monitors, fn {pid, monitor} ->
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
      after
        remaining ->
          Process.demonitor(monitor, [:flush])
          Task.Supervisor.terminate_child(SwarmCode.Domain.TaskSupervisor, pid)
      end
    end)
  end

  defp open_turn(
         conversation_id,
         %SwarmCode.Domain.Conversations.Message{} = user,
         assistant,
         run_attrs
       ),
       do:
         SwarmCode.Domain.Conversations.Writes.resume_turn(
           conversation_id,
           user,
           assistant,
           run_attrs
         )

  defp open_turn(conversation_id, user_attrs, assistant, run_attrs),
    do:
      SwarmCode.Domain.Conversations.Writes.create_turn(
        conversation_id,
        user_attrs,
        assistant,
        run_attrs
      )

  # spec 73 T40 (and T55): a monitor on the compaction's RunServer instead of
  # a `Registry.select` over every run each 25 ms for up to a minute — one
  # message, no lag. A run that exits between `whereis` and `monitor` delivers
  # a `:noproc` DOWN at once, so the race is covered. spec 74 ARCHITECTURE-17:
  # `:cancel_chain` (from `cancel_chains/0,1`) ends the wait too, and wins
  # over a DOWN that arrived with it.
  defp await_chain(run_id, timeout) do
    case GenServer.whereis(SwarmCode.Domain.Engine.RunServer.via(run_id)) do
      nil ->
        cancelled_or(:ok)

      pid ->
        ref = Process.monitor(pid)

        receive do
          :cancel_chain ->
            Process.demonitor(ref, [:flush])
            :cancelled

          {:DOWN, ^ref, _kind, _pid, _reason} ->
            cancelled_or(:ok)
        after
          timeout ->
            Process.demonitor(ref, [:flush])
            cancelled_or(:timeout)
        end
    end
  end

  defp cancelled_or(result) do
    receive do
      :cancel_chain -> :cancelled
    after
      0 -> result
    end
  end

  # Spec 37 §4.1: the judge needs the user's request, so the config carries it.
  defp consensus_config(conversation, request) do
    case SwarmCode.Domain.Engine.Consensus.config(conversation) do
      nil -> nil
      config -> Map.put(config, :request, request)
    end
  end

  defp with_context(context, prompt) when is_binary(context) and context != "",
    do: context <> "\n\n" <> prompt

  defp with_context(_context, prompt), do: prompt

  # pass73 G2 (CLI QA Q2-02): the runs of this conversation still in flight
  # beside the turn starting now, by id, with their kind. A `/plan` started
  # seconds after a `/swarm` and a `/create-workflow` used to read their two
  # launch messages as unanswered asks and planned "all three asks".
  defp in_flight_beside(conversation_id, run_id) do
    SwarmCode.Domain.Registry
    |> Registry.select([
      {{{:run, :"$1"}, :_, {:"$2", :"$3"}}, [{:==, :"$2", conversation_id}], [{{:"$1", :"$3"}}]}
    ])
    |> Map.new()
    |> Map.delete(run_id)
  end

  # A user message that launched (or steered) one of those runs is read as a
  # note that the run is handling it, not as an ask of this turn. Its text
  # stays in the note, on one line and cut to 160 characters, so the model
  # knows what runs beside it. The stored message is untouched.
  defp note_in_flight(messages, in_flight) when map_size(in_flight) == 0, do: messages

  defp note_in_flight(messages, in_flight) do
    Enum.map(messages, fn
      %{role: "user", run_id: run_id} = message when is_map_key(in_flight, run_id) ->
        %{message | content: in_flight_note(message.content, in_flight[run_id]), attachments: []}

      message ->
        message
    end)
  end

  @in_flight_words %{
    "chat" => "turn",
    "swarm" => "swarm run",
    "workflow" => "workflow run",
    "compact" => "compaction"
  }

  defp in_flight_note(content, kind) do
    words = Map.get(@in_flight_words, kind, "run")

    quoted =
      content
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()
      |> then(&if(String.length(&1) > 160, do: String.slice(&1, 0, 159) <> "…", else: &1))

    "[An earlier message, handled by a separate #{words} that is still running on its " <>
      "own. It is not part of the current request; do not plan, answer or act on it here: \"" <>
      quoted <> "\"]"
  end

  # The rows a turn reads end with the message that launched it, once, with what the model is
  # asked as its words. It is not always the last one stored: while a turn waited for a
  # compaction, another one can have been asked and answered.
  #
  # The turn after a finished workflow has no message of its own. Its prompt has what the
  # workflow reported, so that row is left out.
  defp ask_last(rows, nil, prompt, launched_by) do
    Enum.reject(rows, &(&1.role == "workflow" and &1.run_id == launched_by)) ++
      [%Conversations.Message{role: "user", content: prompt}]
  end

  defp ask_last(rows, user, prompt, _launched_by),
    do: Enum.reject(rows, &(&1.id == user.id)) ++ [%{user | content: prompt}]

  @doc """
  Steers the running chat run of `conversation_id`: persists `text` as a user
  message and hands it to the running root agent, which appends it to its message
  list before its next LLM call.

  Returns `{:error, :not_running}` when nothing is running (or the root agent has
  already finished) — the caller then starts a normal turn instead.
  """
  @spec steer(String.t(), String.t(), [map()], keyword()) ::
          :ok | {:error, :not_running}
  def steer(conversation_id, text, attachments \\ [], opts \\ []) do
    images = SwarmCode.Domain.Attachments.images(attachments)
    # spec 74 BUGS-76: a steer's attached reports reach the agent (which reads
    # them) and the stored row (so every later turn rebuilds them).
    research_ids = List.wrap(opts[:research_ids])

    # Spec 12 §3: a reply mark steers exactly ONE run; without it the caller
    # still means "the chat run of this conversation".
    with [run_id | _] <- steer_targets(conversation_id, opts[:run_id]),
         :ok <-
           RunServer.steer(run_id, text, images,
             node_id: opts[:node_id],
             research_ids: research_ids
           ),
         conversation when not is_nil(conversation) <- Conversations.get(conversation_id),
         {:ok, _} <-
           Conversations.create_message(%{
             conversation_id: conversation_id,
             role: "user",
             content: text,
             attachments: attachments,
             research_ids: research_ids,
             # Spec 17 §2.2: a steer belongs to the run it steers, so the pane and
             # the side chat both show it against that run.
             run_id: run_id,
             reply_to_run_id: opts[:run_id] || run_id
           }) do
      Conversations.touch(conversation)
      :ok
    else
      # Nothing to steer: the caller starts a normal turn instead.
      [] ->
        {:error, :not_running}

      {:error, reason} when reason in [:not_running, :finished] ->
        {:error, :not_running}

      # Spec 51 §1.2 + spec 67 T12 (B13): the steer reached the agent; only the
      # transcript row is missing (a busy database, a rejected changeset, a
      # conversation deleted under us). Reporting an error here made the
      # composer keep the draft and say "The message was not sent", so the user
      # sent the same text a second time — to an agent that already had it.
      _delivered ->
        :ok
    end
  end

  defp steer_targets(conversation_id, nil), do: chat_run_ids(conversation_id)

  defp steer_targets(conversation_id, run_id) do
    if run_id in running_runs(conversation_id), do: [run_id], else: []
  end

  @doc """
  Starts a swarm run. `opts` accepts `:message` (what the transcript stores —
  by default `/swarm <task>`), `:prompt` (what the Lead reads — by default the
  task) and `:goal_id` (spec 10 §7 + §16).
  """
  @spec start_swarm(SwarmCode.Domain.Conversations.Conversation.t(), String.t(), keyword()) ::
          {:ok, String.t()}
          | {:error,
             :not_configured
             | :database_busy
             | {:invalid_message, Ecto.Changeset.t()}
             | :invalid_approval_mode
             | :untrusted_project
             | {:start_failed, term()}}
  def start_swarm(conversation, task, opts \\ []) do
    case check_approval_override(conversation, opts[:approval_mode]) do
      :ok -> start_checked_swarm(conversation, task, opts)
      {:error, _reason} = error -> error
    end
  end

  defp start_checked_swarm(conversation, task, opts) do
    # A model-launched swarm (the `start_swarm` tool, spec 12 §1) writes no
    # user message: the assistant's own message introduces it (`store_user: false`).
    prompt = opts[:prompt] || task

    # Spec 54 §1.1 (54a A1): the same two bang matches `start_chat_turn/4`
    # had. Two of 54a's three lost launches in the slow scenario were a swarm
    # whose `INSERT INTO runs` came back `Database busy`.
    #
    # spec 55 T7 (55a A5): one transaction per turn start.
    # spec 68 T1: fetch the project before creating the turn, matching
    # start_chat_turn's fetch_project pattern.
    with {:ok, chat} <- chat_model(conversation, opts),
         {:ok, project} <- fetch_project(conversation),
         {:ok, conversation} <- Conversations.set_title_from(conversation, task),
         {:ok, %{run: run}} <-
           SwarmCode.Domain.Conversations.Writes.create_turn(
             conversation.id,
             user_attrs(conversation, opts[:message] || "/swarm " <> task, [], [], opts),
             nil,
             swarm_run_attrs(conversation, prompt, chat, opts)
           ) do
      link_goal(opts[:goal_id], run)

      # A caller that already knows the label (start_swarm) does not pay for one.
      labeller = if is_nil(opts[:label]), do: label_run(run, chat)

      start_run(%{
        run: run,
        labeller: labeller,
        conversation: conversation,
        project: project,
        settings: Settings.get_cached(),
        chat_model: chat,
        swarm_model: swarm_model(conversation, opts),
        run_profile: opts[:run_profile],
        history: [],
        prompt: prompt,
        mode: conversation.mode || "build",
        command: :swarm,
        assistant_message: nil,
        # pass 72 F8
        approval_override: opts[:approval_mode]
      })
    else
      {:error, :no_project} = error -> error
      {:error, :not_configured} = error -> error
      {:error, :database_busy} = busy -> busy
      # spec 74 BUGS-56
      {:error, :already_resumed} = error -> error
      {:error, %Ecto.Changeset{} = changeset} -> {:error, {:invalid_message, changeset}}
      # spec 55 T7: `create_turn/4` already wraps a message changeset.
      {:error, {:invalid_message, _}} = error -> error
    end
  end

  # Spec 54 §1.1: the run row of a swarm. spec 55 T7: the attrs only — the
  # write is `Writes.create_turn/4`'s one transaction.
  defp swarm_run_attrs(conversation, prompt, chat, opts) do
    %{
      conversation_id: conversation.id,
      kind: "swarm",
      prompt: prompt,
      model: chat.model,
      goal_id: opts[:goal_id],
      # Spec 13 §4: never nil — the Lead card must have something to show
      # from the very first patch (the AI label replaces it later).
      label: opts[:label] || fallback_label(prompt),
      # Spec 17 §2.6: a swarm the model started through `start_swarm`
      # names the run it came from instead of claiming a user message.
      launched_by_run_id: opts[:launched_by_run_id],
      # Spec 45 §5.2: a resumed swarm names the run it continues.
      resumed_from_run_id: opts[:resume_of],
      # Spec 50 §4: the run remembers the mode it ran in.
      mode: conversation.mode || "build",
      # Spec 50 §7: the planner run this one implements.
      implements_run_id: opts[:implements_run_id],
      started_at: now()
    }
  end

  # A goal remembers the run that pursues it right now (spec 10 §16).
  defp link_goal(nil, _run), do: :ok

  defp link_goal(goal_id, run) do
    case Conversations.get_goal(goal_id) do
      nil -> :ok
      goal -> Conversations.set_goal_run(goal, run.id)
    end

    :ok
  end

  @label_prompt "Give a 2-4 word lowercase label for this task, no punctuation, no quotes: "

  @doc """
  Asks the conversation's chat model for a short label for a swarm or goal run
  (spec 10 §13) in a Task and stores it on the run. Answers the Task's process, nil when no
  label is asked for. It goes to the run's server (`labeller:`): a stop of the run ends the
  request.
  """
  @spec label_run(SwarmCode.Domain.Conversations.Run.t(), map()) :: pid() | nil
  def label_run(run, chat_model) do
    if Application.get_env(:swarm_code_daemon, :label_runs, true),
      do: do_label_run(run, chat_model)
  end

  defp do_label_run(run, chat_model) do
    {:ok, pid} =
      Task.Supervisor.start_child(SwarmCode.Domain.TaskSupervisor, fn ->
        {label, usage} = ask_for_label(run, chat_model)

        # A stop ends the request, not what is written after it: a process that is killed in a
        # query takes its connection along.
        Process.flag(:trap_exit, true)

        # spec 74 BUGS-33: the label first — it must reach a run that is about
        # to finish — then its bill.
        write_label(run, label)
        report_label_usage(run, chat_model, usage)
      end)

    pid
  end

  defp write_label(run, label) do
    case label do
      nil ->
        :ok

      label ->
        # Spec 13 §11 A-3: the struct this Task captured is the one from
        # creation (running, no tokens). Broadcasting it would resurrect a
        # run that has long finished — reload it first.
        # Spec 54 §1.5 (54a C6): a run that finished before its label came
        # back is settled — nothing is left to relabel, and the write used to
        # be a bang match that took this Task down on `Database busy`
        # (observed once in 54a's fast scenario). Retried, never raised.
        case Conversations.get_run(run.id) do
          nil ->
            :ok

          %{status: status} when status in ["done", "failed", "stopped"] ->
            :ok

          fresh ->
            # Spec 13 §4: the RunServer caches the `runs` row and re-broadcasts
            # it on every flush — tell it, or its next token update puts the
            # fallback label back on the card.
            #
            # spec 67 T12 (B18): the cast goes *first*. With the row written
            # first, a run that finished in the window between the two wrote
            # its own cached (fallback) label over the fresh one and
            # broadcast it — the card kept "chat" for ever, while the row in
            # the database said something else again.
            SwarmCode.Domain.Engine.RunServer.set_label(run.id, label)

            Conversations.with_busy_retry(fn ->
              Conversations.update_run(fresh, %{label: label})
            end)
        end
    end
  end

  # spec 74 BUGS-33: the label request is billed to its run. The RunServer
  # owns the totals while it runs; once it is gone the row takes an increment.
  # A run whose server has not registered yet (the label came back before
  # `start_run/1` did — a fake provider can) is retried briefly first, or its
  # first flush would write totals without the label's.
  @label_usage_attempts 5

  defp report_label_usage(run, %{model: model}, %{input: input, output: output} = usage)
       when input + output > 0 do
    cost =
      SwarmCode.Domain.Pricing.cost(Settings.get_cached().pricing, model, input, output, %{
        read: Map.get(usage, :cache_read, 0),
        write: Map.get(usage, :cache_write, 0)
      })

    add_label_usage(run, usage, cost, @label_usage_attempts)
  end

  defp report_label_usage(_run, _model, _usage), do: :ok

  defp add_label_usage(run, usage, cost, attempts) do
    with :not_running <- RunServer.add_usage(run.id, usage, cost) do
      case Conversations.get_run(run.id) do
        %{status: "running"} when attempts > 1 ->
          Process.sleep(100)
          add_label_usage(run, usage, cost, attempts - 1)

        %{} ->
          charge_run(run.id, usage, cost)

        nil ->
          :ok
      end
    end
  end

  @doc """
  Adds the usage of a request that belongs to no agent to its run: through the run's server,
  which owns the totals, or to the row of a run without one. Whether it has one is asked again
  once the write has the database: the server of a run that is being resumed reads the row as it
  starts, and what is added behind its back is lost with its next totals.
  """
  @spec charge_run(String.t(), map(), float() | nil) :: :ok | {:error, :database_busy}
  def charge_run(run_id, %{input: input, output: output} = usage, cost) do
    with :not_running <- RunServer.add_usage(run_id, usage, cost) do
      add = fn ->
        if is_pid(GenServer.whereis(RunServer.via(run_id))),
          do: :started,
          else: SwarmCode.Domain.Conversations.Writes.add_run_usage(run_id, input, output, cost)
      end

      case Repo.retry(:charge_run, fn -> Repo.transaction(add, mode: :immediate) end) do
        {:ok, :started} -> charge_run(run_id, usage, cost)
        {:ok, answer} -> answer
        {:error, _busy} = error -> error
      end
    end
  end

  defp ask_for_label(run, %{provider: provider, model: model}) do
    request = %SwarmCode.Domain.LLM.Request{
      provider: provider,
      model: model,
      system: "You label tasks in 2-4 lowercase words.",
      messages: [
        %{role: "user", content: @label_prompt <> String.slice(run.prompt || "", 0, 500)}
      ],
      # Spec 53b §6: `max_tokens` caps thinking *plus* the answer on every
      # current Claude model, and a request that carries no `thinking` field
      # thinks by default from Claude Opus 5 on — so the old ceiling of 16
      # truncated before a word of the label was written. The label is still
      # 2-4 words; `sanitize_label/2` trims whatever comes back.
      max_tokens: 2048,
      # Only the OpenAI-compatible path still reads this — `temperature` is a
      # 400 on the current Anthropic wire and `LLM.Anthropic.put_sampling/2`
      # keeps it off (§1).
      temperature: 0.0,
      # …and only the Anthropic path takes an effort here: `low` is the cheap
      # rung and it replaces the API's `high` default, which is what a request
      # with no `output_config` gets. Sending `reasoning_effort` to an
      # OpenAI-compatible server for a label would be a change of behaviour.
      effort: label_effort(provider),
      # The usual limit, but its own: such a call does not wait for the network, or it could be
      # sent long after its run has ended.
      deadline_ms: SwarmCode.Domain.LLM.HTTP.default_deadline_ms()
    }

    # spec 74 EFFICIENCY-42: a label prompt is never sent again, so it writes
    # nothing to the prompt cache (`Request.cache`, the provider side's field).
    request = %{request | cache: :none}

    case SwarmCode.Domain.LLM.stream(request, fn _ -> :ok end) do
      {:ok, %{text: text} = result} ->
        {sanitize_label(text, run.prompt), Map.get(result, :usage)}

      other ->
        # Spec 13 §4: a label request that fails used to fail in silence, which
        # is why a Lead card could stay unlabelled forever. Spec 53b §6: and
        # then it failed in silence about *why*, which is how a wire shape the
        # model rejects can go unnoticed for a whole pass.
        Logger.warning("swarm_code label request failed: " <> label_reason(other))

        {sanitize_label("", run.prompt), nil}
    end
  rescue
    _error ->
      Logger.warning("swarm_code label request raised")

      {nil, nil}
  catch
    kind, _reason ->
      Logger.warning("swarm_code label request exited (#{kind})")

      {nil, nil}
  end

  defp ask_for_label(_run, _model), do: {nil, nil}

  defp label_effort(%{kind: "anthropic"}), do: "low"
  defp label_effort(_provider), do: nil

  # spec 67 T30 (G42): the structured shape names the kind first.
  defp label_reason({:error, kind, message}) when is_atom(kind),
    do: String.slice("#{kind}: " <> to_string(message), 0, 300)

  defp label_reason({:error, message}), do: String.slice(to_string(message), 0, 300)
  defp label_reason(other), do: inspect(other, limit: 5) |> String.slice(0, 300)

  @doc false
  # First line, no quotes, no trailing period, ≤ 32 chars; falls back to the
  # first four words of the prompt.
  def sanitize_label(text, fallback_prompt) do
    cleaned =
      text
      |> to_string()
      |> String.split("\n", parts: 2)
      |> List.first()
      |> to_string()
      |> String.trim()
      |> String.trim("\"")
      |> String.trim("'")
      |> String.trim_trailing(".")
      |> String.trim()
      |> String.slice(0, 32)
      |> String.downcase()

    if cleaned == "", do: fallback_label(fallback_prompt), else: cleaned
  end

  defp fallback_label(prompt) do
    case prompt |> to_string() |> String.split(~r/\s+/, trim: true) |> Enum.take(4) do
      [] -> nil
      words -> words |> Enum.join(" ") |> String.slice(0, 32) |> String.downcase()
    end
  end

  @doc """
  Starts a run's supervision tree, compensating and logging if it will not boot.

  Public because a deep research (spec 24 §3.1) starts its run the same way and
  wants the same `:engine_run_starter` test hook and the same compensation.
  """
  @spec start_run(map()) :: {:ok, String.t()} | {:error, {:start_failed, term()}}
  def start_run(args) do
    starter =
      Application.get_env(:swarm_code_daemon, :engine_run_starter, &RunSupervisor.start_run/1)

    result =
      try do
        starter.(args)
      rescue
        error -> {:error, error}
      catch
        kind, reason -> {:error, {kind, reason}}
      end

    case result do
      {:ok, _pid} ->
        Conversations.touch(args.conversation)
        {:ok, args.run.id}

      {:error, reason} ->
        # The reason can hold the whole start: the prompt and the history.
        why = SwarmCode.Domain.LLM.HTTP.redact(CrashReport.format(:exit, reason))
        Logger.error("swarm_code could not start run #{args.run.id}: #{why}")
        compensate_start_failure(args, SwarmCode.Domain.LLM.HTTP.redact(inspect(reason)))
        {:error, {:start_failed, reason}}
    end
  end

  # pass 77 D-BUG-9: the compensation is the only thing that turns a run that never booted
  # into an inspectable terminal state, so a busy database must not swallow it. The whole
  # transaction is retried (`Repo.retry/2` wraps it, never a statement inside it); when even
  # that is busy, ONE owned task keeps trying with growing pauses (outside any transaction),
  # and the boot sweep marks the row interrupted if the database never frees up.
  @compensation_delays_ms [1_000, 2_000, 4_000]

  defp compensate_start_failure(args, reason) do
    case attempt_compensation(args, reason) do
      :ok ->
        :ok

      {:error, :database_busy} ->
        Logger.error(
          "swarm_code could not compensate failed run #{args.run.id}: database busy; " <>
            "retrying in the background"
        )

        Task.Supervisor.start_child(SwarmCode.Domain.TaskSupervisor, fn ->
          retry_compensation(args, reason, @compensation_delays_ms)
        end)

        :ok

      {:error, error} ->
        Logger.error(
          "swarm_code could not compensate failed run #{args.run.id}: " <>
            CrashReport.format(:exit, error)
        )

        :ok
    end
  end

  defp retry_compensation(args, reason, [delay | rest]) do
    Process.sleep(delay)

    case attempt_compensation(args, reason) do
      {:error, :database_busy} when rest != [] ->
        retry_compensation(args, reason, rest)

      {:error, :database_busy} ->
        Logger.error(
          "swarm_code gave up compensating failed run #{args.run.id}: database busy; " <>
            "the next boot sweep marks the row interrupted"
        )

      {:error, error} ->
        Logger.error(
          "swarm_code could not compensate failed run #{args.run.id}: " <>
            CrashReport.format(:exit, error)
        )

      :ok ->
        :ok
    end
  end

  defp attempt_compensation(args, reason) do
    content = start_failure_message(args.run.kind, reason)

    result =
      Repo.retry(:compensate_start, fn ->
        Repo.transaction(
          fn ->
            run = Conversations.get_run(args.run.id) || args.run

            {:ok, _} =
              rollback_on_error(
                Conversations.update_run(run, %{
                  status: "failed",
                  finished_at: DateTime.utc_now()
                })
              )

            created = write_failure_message(args, run, content)

            case Conversations.get_goal(run.goal_id) do
              %{status: "active"} = goal ->
                {:ok, _} = rollback_on_error(Conversations.update_goal(goal, %{status: "paused"}))

              _ ->
                :ok
            end

            created
          end,
          mode: :immediate
        )
      end)

    case result do
      {:ok, created} ->
        # The raw insert inside the transaction announces nothing; the message appears once
        # the transaction has committed.
        if created,
          do: Conversations.broadcast(created.conversation_id, {:message_created, created})

        :ok

      {:error, error} ->
        {:error, error}
    end
  end

  # The failure text on the run's assistant row: the one the turn pre-created, an existing
  # one, or a new one. Returns the newly inserted message (to announce after the commit) or nil.
  defp write_failure_message(args, run, content) do
    case args[:assistant_message] do
      %{} = message ->
        {:ok, _} = rollback_on_error(Conversations.update_message(message, %{content: content}))
        nil

      nil ->
        # spec 68 T5: targeted query instead of unbounded list_messages.
        if Conversations.assistant_message_for_run(args.conversation.id, run.id) do
          nil
        else
          # Raw insert: `create_message/1` carries its own `Repo.retry`, which must not run
          # inside this transaction.
          {:ok, message} =
            rollback_on_error(
              Conversations.insert_message(
                %{
                  conversation_id: args.conversation.id,
                  role: "assistant",
                  content: content,
                  run_id: run.id
                },
                args.conversation.id
              )
            )

          message
        end
    end
  end

  defp rollback_on_error({:ok, value}), do: {:ok, value}
  defp rollback_on_error({:error, reason}), do: Repo.rollback(reason)

  # Spec 51 §1.2 (R9): every `Run` kind and a catch-all — a `/compact` turn or a
  # research whose supervisor would not boot used to crash the caller here,
  # outside `start_run/1`'s `try`, so the compensation never ran.
  defp start_failure_message(kind, reason) do
    reason = reason |> to_string() |> String.slice(0, 200)

    case kind do
      "chat" -> "Could not start the assistant: " <> reason
      "compact" -> "Could not compact the conversation: " <> reason
      "swarm" -> "Swarm failed to start: " <> reason
      "workflow" -> "Workflow failed to start: " <> reason
      "research" -> "Research failed to start: " <> reason
      _other -> "Run failed to start: " <> reason
    end
  end

  # A managed launch holds an opaque snapshot across the compactor, the
  # chained turn and any swarm, even when its service profile changes.
  defp chat_model(conversation, opts) do
    case opts[:run_profile] do
      nil -> Providers.effective_model(conversation, :chat)
      snapshot -> {:ok, snapshot.().chat}
    end
  end

  defp swarm_model(conversation, opts) do
    case opts[:run_profile] do
      nil -> swarm_model(conversation)
      snapshot -> snapshot.().worker
    end
  end

  defp swarm_model(conversation) do
    case Providers.effective_model(conversation, :swarm) do
      {:ok, model} -> model
      _ -> nil
    end
  end

  @doc """
  pass 77 D-BUG-4: stops an edited turn's run and every run it launched, and folds them.

  Edit & resend superseded only the turn's own run: a swarm or workflow it had started kept
  running (and kept counting as "a swarm is running", so the resent `start_swarm` was
  refused). The family is read after the launcher is stopped, so nothing it starts later
  escapes. `RunServer.stop/1` replies before the process is gone, so each stopped run is
  awaited (bounded) until it has left the registry.
  """
  @family_rounds 3

  @spec stop_superseded_family(String.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, :database_busy}
  def stop_superseded_family(conversation_id, run_id) do
    if run_id in running_runs(conversation_id), do: stop_and_await([run_id])
    settle_family(conversation_id, run_id, @family_rounds)
  end

  # RD-6: one round folds the family as it is now, cancels the compaction chains that would
  # wake into a new turn when their compactor is stopped, and stops the live members. A run
  # that a stopped one launched in the meantime is in the next round's family; a round that
  # stopped something is followed by another fold, which takes in the rows the stops wrote —
  # the "stopped by user" message of a swarm is created after its run is stopped.
  defp settle_family(conversation_id, run_id, rounds) do
    with {:ok, family} <- Conversations.supersede_launched(conversation_id, run_id) do
      cancel_chains_of(conversation_id, [run_id | family])
      running = running_runs(conversation_id)
      live = Enum.filter(family, &(&1 in running))
      stop_and_await(live)

      cond do
        live == [] -> {:ok, family}
        rounds > 1 -> settle_family(conversation_id, run_id, rounds - 1)
        true -> Conversations.supersede_launched(conversation_id, run_id)
      end
    end
  end

  @stop_await_ms 5_000

  # pass 78 fix R4: the live members of a family get their stop at once and share one wait.
  # They were stopped one after the other, each for up to `:stop_wait_ms` plus this wait, while
  # the later ones kept streaming. The queue is not held here (as before): the edited turn's
  # own finish is what starts the next queued message.
  defp stop_and_await(run_ids) do
    monitors =
      for run_id <- run_ids,
          {pid, _value} <- Registry.lookup(SwarmCode.Domain.Registry, {:run, run_id}) do
        monitor = Process.monitor(pid)
        RunServer.stop_async(run_id)
        {pid, monitor}
      end

    await_down(monitors, @stop_await_ms)
  end

  # One shared deadline for every monitored run; a run that is still up at the deadline is left
  # to finish its terminal write on its own.
  defp await_down(monitors, wait_ms) do
    deadline = System.monotonic_time(:millisecond) + wait_ms

    Enum.each(monitors, fn {pid, monitor} ->
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
      after
        remaining -> Process.demonitor(monitor, [:flush])
      end
    end)

    :ok
  end

  @spec stop_run(String.t()) :: :ok
  def stop_run(run_id) do
    RunServer.stop(run_id)
    :ok
  end

  @doc """
  Spec 45 §5.2: pauses a run of any kind. A chat/goal/swarm/consensus run holds
  every agent before its next think step (nothing is killed); a workflow run
  goes through `Workflows.control/3`.
  """
  @spec pause_run(String.t()) :: :ok | {:error, term()}
  def pause_run(run_id) do
    case Conversations.get_run(run_id) do
      %{kind: "workflow"} -> SwarmCode.Domain.Workflows.control(run_id, :pause, [])
      _other -> RunServer.pause(run_id)
    end
  end

  @doc "Spec 45 §5.2: the held agents of a paused run take their next step."
  @spec continue_run(String.t()) :: :ok | {:error, term()}
  def continue_run(run_id) do
    case Conversations.get_run(run_id) do
      %{kind: "workflow"} -> SwarmCode.Domain.Workflows.control(run_id, :resume, [])
      _other -> RunServer.continue(run_id)
    end
  end

  @resumable ~w(stopped failed interrupted)

  @doc """
  Spec 45 §5.2: a run that is stopped, failed or interrupted gets a NEW run
  that continues from the persisted state — `resumed_from_run_id` links them,
  a consensus run carries its rounds on (`R1 R2 | R3`), a swarm tells the new
  Lead what the old workers finished. Workflows resume their own journal;
  a research cannot be resumed.
  """
  @spec resume_run(SwarmCode.Domain.Conversations.Run.t() | String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def resume_run(run_id) when is_binary(run_id) do
    case Conversations.get_run(run_id) do
      nil -> {:error, :not_found}
      run -> resume_run(run)
    end
  end

  def resume_run(%{status: status} = run) when status in @resumable do
    if Map.get(run, :interrupted), do: Conversations.clear_interrupted(run)

    case run.kind do
      "chat" -> resume_chat(run)
      "swarm" -> resume_swarm(run)
      "workflow" -> resume_workflow(run)
      _other -> {:error, :unsupported}
    end
  end

  def resume_run(%{}), do: {:error, :not_resumable}

  defp resume_chat(run) do
    conv = Conversations.get!(run.conversation_id)

    # pass76 eng-resume-latest: a consensus run reads plans, verdicts and gate
    # answers out of `prompt`/`result`/`input`, so only it loads whole rows.
    {prompt, nodes} =
      if run.consensus == true do
        nodes = Conversations.list_nodes(run.id)
        {resume_prompt(run, nodes), nodes}
      else
        {nodes, earlier} = Conversations.list_resume_nodes(run.id, :chat)
        {resume_prompt(run, nodes, earlier), nodes}
      end

    start_chat_turn(conv, "/resume", [],
      prompt: prompt,
      resume_of: run.id,
      goal_id: run.goal_id,
      consensus_rounds: consensus_rounds_seed(run, nodes),
      consensus_verdicts: consensus_verdicts_seed(run, nodes),
      consensus: resume_config(run)
    )
  end

  # Spec 51 §5.7: the resumed run's own config — the stored checks, rounds and
  # mode with the judge and implementer rows re-resolved to live model maps,
  # judged against the user's original request.
  defp resume_config(%{consensus: true} = run) do
    config = SwarmCode.Domain.Engine.Consensus.config_of(run)
    conversation = Conversations.get!(run.conversation_id)

    config
    |> Map.put(:request, get_in(run.consensus_config || %{}, ["request"]) || run.prompt)
    |> Map.put(:judge, live_model(config.judge) || fallback_judge(conversation))
    |> Map.put(:implementer, live_model(config.implementer))
  end

  defp resume_config(_run), do: nil

  defp live_model(%{"provider_id" => id, "model" => model}) when is_binary(id) do
    case Providers.get(id) do
      nil -> nil
      provider -> %{provider: provider, model: model}
    end
  end

  defp live_model(_none), do: nil

  defp fallback_judge(conversation) do
    case Providers.effective_model(conversation, :judge) do
      {:ok, model} -> model
      _other -> nil
    end
  end

  # Spec 51 §5.6: the last decoded verdict of each stage, over the chain.
  defp consensus_verdicts_seed(%{consensus: true} = run, nodes) do
    SwarmCode.Domain.Engine.Consensus.rounds(run, Map.new(nodes, &{&1.id, &1}))
    |> Enum.reduce(%{}, fn round, acc ->
      if is_map(round.verdict),
        do: Map.put(acc, round.stage, Map.put(round.verdict, "round", round.index)),
        else: acc
    end)
  end

  defp consensus_verdicts_seed(_run, _nodes), do: nil

  defp resume_swarm(run) do
    conv = Conversations.get!(run.conversation_id)
    {nodes, earlier} = Conversations.list_resume_nodes(run.id, :swarm)

    start_swarm(conv, run.prompt || "",
      message: "/resume",
      prompt: resume_prompt(run, nodes, earlier),
      resume_of: run.id,
      goal_id: run.goal_id,
      launched_by_run_id: run.launched_by_run_id
    )
  end

  defp resume_workflow(run) do
    case SwarmCode.Domain.Workflows.control(run.id, :resume, []) do
      :ok -> {:ok, run.id}
      other -> other
    end
  end

  # Spec 51 §5.2: the old attempt's branches, so the new Lead integrates them
  # instead of redoing the work (the note used to sit at the end of a 400-char
  # slice that had already cut it off).
  defp branch_note(%{branch: branch, integrated: false} = n)
       when is_binary(branch) and branch != "",
       do: " [changes on branch #{branch} (#{n.changes_stat}); integrate with integrate_agent]"

  defp branch_note(_node), do: ""

  @doc """
  The prompt the resumed run reads (spec 45 §5.2): what was done before the
  interruption, and — for a consensus run — where the rounds stood, so the
  planner carries on from the latest verdict instead of starting over.
  """
  @spec resume_prompt(map(), [map()], non_neg_integer()) :: String.t()
  def resume_prompt(run, nodes, earlier \\ 0)

  def resume_prompt(%{kind: "swarm"} = run, nodes, earlier) do
    reports =
      for n <- nodes,
          n.kind == "agent",
          n.status == "done",
          is_binary(n.result) and n.result != "",
          do: "#{n.name}: #{String.slice(n.result, 0, 400)}" <> branch_note(n)

    omitted =
      if earlier > 0, do: "(#{earlier} earlier finished workers omitted)\n", else: ""

    to_string(run.prompt) <>
      "\n\nALREADY DONE by the previous attempt (worker reports):\n" <>
      omitted <>
      if(reports == [], do: "(nothing finished)", else: Enum.join(reports, "\n")) <>
      "\nContinue; do not redo finished work."
  end

  # pass76 eng-resume-latest: the NEWEST finished ops (newest last), with the
  # count of the earlier ones that are not listed.
  def resume_prompt(run, nodes, earlier) do
    finished =
      nodes
      |> Enum.filter(&(&1.kind == "op" and &1.status == "done" and &1.op_type != "llm"))
      |> Enum.sort_by(& &1.position)

    shown = Enum.take(finished, -20)
    earlier = earlier + length(finished) - length(shown)
    titles = Enum.map(shown, & &1.title)

    base =
      if titles == [],
        do: "Continue the interrupted turn. Pick up where you left off.",
        else:
          "Continue the interrupted turn. Ops completed before the interruption" <>
            if(earlier > 0,
              do: " (the latest #{length(shown)}; #{earlier} earlier omitted)",
              else: ""
            ) <>
            ": " <> Enum.join(titles, ", ") <> ". Pick up where you left off."

    case consensus_state_block(run, nodes) do
      nil -> base
      block -> base <> "\n\n" <> block
    end
  end

  # The rounds the resumed run (and the chain before it) had been through, per
  # stage — the RunServer's counter starts there (spec 45 §5.2).
  defp consensus_rounds_seed(%{consensus: true} = run, nodes) do
    rounds = SwarmCode.Domain.Engine.Consensus.rounds(run, Map.new(nodes, &{&1.id, &1}))

    %{
      "plan" => Enum.count(rounds, &(&1.stage == "plan")),
      "changes" => Enum.count(rounds, &(&1.stage == "changes"))
    }
  end

  defp consensus_rounds_seed(_run, _nodes), do: nil

  defp consensus_state_block(%{consensus: true} = run, nodes) do
    config = SwarmCode.Domain.Engine.Consensus.config_of(run)
    rounds = SwarmCode.Domain.Engine.Consensus.rounds(run, Map.new(nodes, &{&1.id, &1}))

    case List.last(rounds) do
      nil ->
        "CONSENSUS STATE: no plan was submitted yet. " <>
          "Continue from there: call submit_plan with your plan."

      latest ->
        verdict = latest.verdict
        approved? = verdict != nil and verdict["verdict"] == "approve"

        word =
          cond do
            is_nil(verdict) -> "none"
            approved? -> "APPROVED"
            true -> "REVISE"
          end

        findings =
          (verdict && verdict["findings"])
          |> List.wrap()
          |> Enum.with_index(1)
          |> Enum.map(fn {f, i} ->
            "#{i}. [#{f["severity"]}] #{f["concern"]} Requested change: #{f["requested_change"]}"
          end)

        next = consensus_next(latest, config, nodes)

        # Spec 51 §5.7: the count is per stage, the stage is named, and the
        # rounds being used up is said so the planner does not try a round
        # the RunServer will refuse.
        stage = latest.stage
        n = Enum.count(rounds, &(&1.stage == stage))

        exhausted =
          if n >= config.rounds,
            do:
              " The rounds are used up: proceed with your best plan; state which findings " <>
                "you reject and why.",
            else: ""

        "CONSENSUS STATE: round #{n} of #{config.rounds} was reached (stage #{stage})." <>
          exhausted <>
          " Latest plan:\n" <>
          String.slice(to_string(latest.plan), 0, 6_000) <>
          "\nLatest verdict: #{word} — #{(verdict && verdict["summary"]) || "the judge did not answer"}" <>
          "\nFindings:\n" <>
          if(findings == [], do: "(none)", else: Enum.join(findings, "\n")) <>
          "\nContinue from there: #{next}."
    end
  end

  defp consensus_state_block(_run, _nodes), do: nil

  # spec 74 BUGS-55: the next step read from the latest round's stage, the
  # gate setting and the gate's answer (the `USER:` line `submit_plan` puts in
  # its result once the user answered), not from the verdict alone. Resuming
  # used to skip an unanswered gate — "implement the plan" — and restarted the
  # implementation after an approved CHANGES round.
  defp consensus_next(%{stage: "changes", verdict: verdict}, _config, _nodes) do
    if approved_verdict?(verdict),
      do: "finish with your summary",
      else: "fix the findings, then finish"
  end

  defp consensus_next(latest, config, nodes) do
    gate? = config.mode == "build" and "gate" in List.wrap(config.checks)
    approved? = approved_verdict?(latest.verdict)

    case gate_answer(latest.op) do
      "Implement" <> _ ->
        implement_next(config, nodes)

      # `submit_plan` answers a lost question (a stop) as "Plan only (…)":
      # the user never chose, so the gate asks again.
      "Plan only (" <> _ ->
        "call submit_plan again with the approved plan — the user is asked before " <>
          "anything is implemented"

      "Plan only" <> _ ->
        "present the final plan as your answer; do not implement or call write_spec"

      "Revise" <> _ ->
        "revise the plan and call submit_plan again"

      answer when is_binary(answer) ->
        "the user answered the gate: #{String.slice(answer, 0, 500)} — follow that answer " <>
          "and call submit_plan again"

      nil ->
        cond do
          approved? and gate? ->
            "call submit_plan again with the approved plan — the user is asked before " <>
              "anything is implemented"

          approved? and config.mode == "plan" ->
            "present the final plan as your answer; do not implement"

          approved? ->
            implement_next(config, nodes)

          is_nil(latest.verdict) ->
            "call submit_plan with your plan"

          true ->
            "address the findings and call submit_plan again"
        end
    end
  end

  defp implement_next(config, nodes) do
    cond do
      Map.get(config, :implementer) == nil ->
        "implement the plan"

      Enum.any?(nodes, &(&1.kind == "op" and &1.op_type == "write_spec")) ->
        "the spec is already written — hand it to the implementer (call write_spec again " <>
          "with that spec), then verify its work"

      true ->
        "write the spec now (call write_spec with the complete spec) and hand it to the implementer"
    end
  end

  defp approved_verdict?(verdict), do: is_map(verdict) and verdict["verdict"] == "approve"

  # The gate's answer as `submit_plan` wrote it into its result, or nil.
  defp gate_answer(%{result: result}) when is_binary(result) do
    case Regex.run(~r/^USER: (.+)$/m, result, capture: :all_but_first) do
      [answer] -> String.trim(answer)
      nil -> nil
    end
  end

  defp gate_answer(_op), do: nil

  # spec 74 ARCHITECTURE-17: the chained turns go first — stopping a
  # compaction is what would wake them.
  #
  # pass 77 RD-3: the queue is held while the runs are stopped (`QueueDrain.with_hold/2`): the
  # finish of a stopped chat does not start the next queued message, a drain that is active is
  # ended first, and the stop waits for the stopped runs to be gone so no finish is left to
  # arrive after the hold. The queue itself is untouched.
  @spec stop_all(String.t()) :: :ok
  def stop_all(conversation_id) do
    QueueDrain.with_hold(conversation_id, fn ->
      cancel_chains(conversation_id)
      stop_runs_and_await(Enum.filter(live_runs(), &(&1.conversation_id == conversation_id)))
    end)
  end

  @doc "Stops every run of every conversation (the quit path, spec 11 §11)."
  @spec stop_all() :: :ok
  def stop_all do
    QueueDrain.with_hold(:all, fn ->
      cancel_chains()
      stop_runs_and_await(live_runs())
    end)
  end

  @stopped_runs_ms 3_000

  # pass 78 ENG-01: every run gets its stop at once (`RunServer.stop_async/2`, a cast): one run
  # whose terminal write waits on the writer lock no longer holds the stop of the next for 5 s,
  # its agents still streaming. `drain: false` carries the hold with the stop, so a chat whose
  # terminal write lands after this returns still does not start the next queued message.
  defp stop_runs_and_await(runs) do
    monitors =
      for %{run_id: run_id, pid: pid} <- runs do
        monitor = Process.monitor(pid)
        RunServer.stop_async(run_id, drain: false)
        {pid, monitor}
      end

    await_down(monitors, @stopped_runs_ms)
  end

  @spec stop_agent(String.t(), String.t()) :: :ok
  def stop_agent(run_id, node_id) do
    RunServer.stop_agent_bounded(run_id, node_id)
    :ok
  end

  @doc "Answers the questions an `ask_user` call is waiting on (spec 10 §1)."
  @spec answer(String.t(), String.t(), [map()]) :: :ok
  def answer(run_id, node_id, answers), do: RunServer.answer(run_id, node_id, answers)

  @spec resolve_approval(String.t(), String.t(), :approve | :deny | :always | :deny_stop) :: :ok
  def resolve_approval(run_id, node_id, decision)
      when decision in [:approve, :deny, :always, :deny_stop] do
    RunServer.resolve_approval(run_id, node_id, decision)
  end

  @doc """
  Approves this call and remembers its command family for the project
  (spec 66 T5). Any other decision is `resolve_approval/3`.
  """
  @spec resolve_approval(String.t(), String.t(), atom(), String.t() | nil) :: :ok
  def resolve_approval(run_id, node_id, :always_prefix, prefix)
      when is_binary(prefix) and prefix != "" do
    RunServer.resolve_approval(run_id, node_id, {:always_prefix, prefix})
  end

  def resolve_approval(run_id, node_id, :always_prefix, _prefix),
    do: resolve_approval(run_id, node_id, :approve)

  def resolve_approval(run_id, node_id, decision, _prefix),
    do: resolve_approval(run_id, node_id, decision)

  @doc "Ids of the runs of this conversation that are currently running."
  @spec running_runs(String.t()) :: [String.t()]
  def running_runs(conversation_id) do
    Registry.select(SwarmCode.Domain.Registry, [
      {{{:run, :"$1"}, :_, {:"$2", :_}}, [{:==, :"$2", conversation_id}], [:"$1"]}
    ])
  end

  @doc "Ids of every running run (all conversations)."
  @spec running_run_ids() :: [String.t()]
  def running_run_ids do
    Registry.select(SwarmCode.Domain.Registry, [{{{:run, :"$1"}, :_, :_}, [], [:"$1"]}])
  end

  @doc """
  Every running run with its `RunServer` pid, conversation and kind (one registry read).
  pass 77 C-ARCH-11: a caller that monitors runs needs the pids, and this keeps the
  registry's key/value shape private to the engine.
  """
  @spec live_runs() :: [
          %{run_id: String.t(), pid: pid(), conversation_id: String.t(), kind: String.t()}
        ]
  def live_runs do
    SwarmCode.Domain.Registry
    |> Registry.select([
      {{{:run, :"$1"}, :"$2", {:"$3", :"$4"}}, [], [{{:"$1", :"$2", :"$3", :"$4"}}]}
    ])
    |> Enum.map(fn {run_id, pid, conversation_id, kind} ->
      %{run_id: run_id, pid: pid, conversation_id: conversation_id, kind: kind}
    end)
  end

  @doc "Ids of the conversations that have any run going right now (one registry read)."
  @spec running_conversation_ids() :: MapSet.t(String.t())
  def running_conversation_ids do
    SwarmCode.Domain.Registry
    |> Registry.select([{{{:run, :_}, :_, {:"$1", :_}}, [], [:"$1"]}])
    |> MapSet.new()
  end

  @spec chat_running?(String.t()) :: boolean()
  def chat_running?(conversation_id), do: chat_run_ids(conversation_id) != []

  @doc "Ids of the running chat runs of this conversation."
  @spec chat_run_ids(String.t()) :: [String.t()]
  def chat_run_ids(conversation_id) do
    Registry.select(SwarmCode.Domain.Registry, [
      {{{:run, :"$1"}, :_, {:"$2", :"$3"}}, [{:==, :"$2", conversation_id}, {:==, :"$3", "chat"}],
       [:"$1"]}
    ])
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)
end
