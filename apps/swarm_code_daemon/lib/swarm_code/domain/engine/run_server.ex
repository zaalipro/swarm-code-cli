defmodule SwarmCode.Domain.Engine.RunServer do
  @moduledoc """
  The single owner of one run's node tree.

  Every node change goes through this process; changes are persisted (SQLite) when
  meaningful and broadcast on the conversation topic at most every 100 ms
  (`{:nodes_upsert, run_id, nodes}`, `{:assistant_delta, message_id, text}`, `{:run_updated, run}`,
  `{:run_totals, run_id, totals}`).

  Spec 74 EFFICIENCY-4: `{:run_updated, run}` means the run row really
  changed (status, error, label, finish…). A flush whose only run change is the
  token totals sends `{:run_totals, run_id, %{tokens_in: integer, tokens_out:
  integer, cost_usd: float | nil}}` instead — the three columns, nothing else.
  A `{:run_updated}` always carries the current totals, so a flush that has
  both sends only the `{:run_updated}`.
  It also starts/queues agents within `max_concurrent_agents`, gates operations on user
  approval, stops subtrees, detects agent crashes and finishes the run by writing the
  assistant / swarm / error message.
  """
  use GenServer, restart: :temporary
  require Logger

  alias SwarmCode.Domain.Conversations
  alias SwarmCode.Domain.Conversations.Node
  alias SwarmCode.Domain.Engine.{AgentsSup, ApprovalText, Context, CrashReport, Events, Isolation}
  alias SwarmCode.Domain.Engine.{ProjectContext, Prompts, Telemetry}
  alias SwarmCode.Domain.LLM.Chunks
  alias SwarmCode.Domain.{Pricing, Providers, Tools}
  alias SwarmCode.Domain.Tools.IntegrateAgent
  alias SwarmCode.Domain.Projects.Workspace

  @flush_ms 100
  @terminate_flush_attempts 5
  @terminate_flush_backoff_ms 200
  @empty_sig {0, :erlang.phash2("")}
  # spec 72 C1: per-agent mailbox cap — sender gets a tool error, never a silent drop.
  @mailbox_cap 100
  # The one-line preview a node carries. It is pushed to every open LiveView on
  # every flush, so 8 streaming agents at 500 chars were ~40 KB/s of text the UI
  # truncates anyway (spec 12 §11.2).
  @detail_chars 160
  @detail_scan_bytes 1_280
  # spec 66 T3: a node parked on an approval is the one place the preview is not
  # a preview — the user has to read the whole command before pressing Approve.
  @approval_detail_chars 2_000
  # Spec 51 §2.4: the per-node stream buffer is a byte-bounded tail; the one-line
  # preview is derived from it once per flush, not once per delta.
  @stream_tail_bytes 3_200
  # Spec 51 §2.5: the columns a node can change after it was registered. Everything
  # else (kind, op_type, name, role, depth, position, parent_id, prompt, input) is
  # written once, at register. `title` is here for `write_spec`, which names its op
  # after the file it wrote; `started_at` for a queued agent that starts; `max_turns`
  # because an agent's first turn is what writes it.
  # Spec 53b §5: `cache_read`/`cache_write` ride with the token counters — they
  # are the two parts of `tokens_in` that were not billed at the input rate.
  # spec 67 T30 (G42): `error_kind` rides with `error` — the same write, one
  # more column, so a failed node says what kind of failure it was.
  @persisted ~w(status progress detail result error error_kind tokens_in tokens_out cache_read
                cache_write cost_usd turn max_turns title started_at finished_at workspace_path
                branch base_sha changes_stat integrated phase group effort)a
  # Clock model (spec 51 §4.12, verified on OTP 28 defaults `multi_time_warp` +
  # `CLOCK_UPTIME_RAW`): every deadline here and in `run_command`/`program` is
  # monotonic and pauses while the machine sleeps; every timestamp is wall-clock
  # and jumps at wake. Keep it that way; do not add `+C no_time_warp`.
  @finished ~w(done failed stopped)

  # ------------------------------------------------------------------ client API

  def start_link(args) do
    GenServer.start_link(__MODULE__, args,
      name: via(args.run.id, {args.conversation.id, args.run.kind}),
      # Spec 43 §1.4: a run parked in an approval or a question compacts its
      # heap; one that streams is woken ten times a second and never gets here.
      hibernate_after: 15_000
    )
  end

  def via(run_id), do: {:via, Registry, {SwarmCode.Domain.Registry, {:run, run_id}}}
  def via(run_id, value), do: {:via, Registry, {SwarmCode.Domain.Registry, {:run, run_id}, value}}

  @background_slice_ms 250

  @doc "Registers a node; `attrs` must contain `:kind`. id/position/started_at are assigned here."
  @spec register_node(String.t(), map()) :: {:ok, Node.t()} | {:error, :not_running}
  # Spec 13 §11 A-5: the default 5 s call timed out on a slow repo (the server
  # runs `git worktree add` inside it) and took the whole workflow down with it.
  #
  # pass76 eng-patient-calls: no deadline either. The node INSERT retries a busy
  # database for minutes in the worst case; a 30 s limit crashed the agent (and
  # the run, for the root). The caller's monitor ends the wait when the server
  # dies, so a stalled server is waited for and a gone one is an exit.
  def register_node(run_id, attrs),
    do: patient_call(run_id, {:register_node, attrs})

  # pass76 fix-m1-agent-waits (M1-R3-001): settles what a dead op task left
  # parked in the server — its approval/question (keyed by the op id) and its
  # `wait_for_message` waiter (keyed by the agent id, matched by the op's pid).
  # Sibling ops' waits are untouched.
  @spec cancel_op_waits(String.t(), String.t(), String.t(), pid()) :: :ok | {:error, :not_running}
  def cancel_op_waits(run_id, agent_id, op_id, op_pid),
    do: patient_call(run_id, {:cancel_op_waits, agent_id, op_id, op_pid})

  @spec update_node(String.t(), String.t(), map()) :: :ok
  def update_node(run_id, node_id, attrs),
    do: GenServer.cast(via(run_id), {:update_node, node_id, attrs})

  @spec text_delta(String.t(), String.t(), String.t()) :: :ok
  def text_delta(run_id, node_id, text),
    do: GenServer.cast(via(run_id), {:text_delta, node_id, text})

  @spec reasoning_delta(String.t(), String.t(), String.t()) :: :ok
  def reasoning_delta(run_id, node_id, text),
    do: GenServer.cast(via(run_id), {:reasoning_delta, node_id, text})

  @doc """
  Drops the text an op streamed before a transport retry (spec 11 §7.3), so the
  retried answer replaces the half-streamed one instead of appending to it.
  """
  @spec text_reset(String.t(), String.t()) :: :ok
  def text_reset(run_id, node_id), do: GenServer.cast(via(run_id), {:text_reset, node_id})

  @spec reasoning_reset(String.t(), String.t()) :: :ok
  def reasoning_reset(run_id, node_id),
    do: GenServer.cast(via(run_id), {:reasoning_reset, node_id})

  @doc """
  Spec 74 BUGS-71: a window that subscribed mid-stream asks for what it
  missed. The pending delta goes to every subscriber first; then `pid` alone
  gets the whole text so far as a reset, which replaces what its deltas built.
  It also gets any question still waiting, under `{:question_pending, ...}`.
  A cast — the LiveView never blocks on the run.
  """
  @spec resync_stream(String.t(), pid()) :: :ok
  def resync_stream(run_id, pid) when is_pid(pid),
    do: GenServer.cast(via(run_id), {:resync_stream, pid})

  @doc """
  Tells a live run about the AI label that landed after it started (spec 13 §4
  + §11 A-3). The server keeps its own copy of the `runs` row and broadcasts it
  on every flush, so without this the next token update would push the creation
  time fallback label back into the UI — the label only appeared after a
  reload.
  """
  @spec set_label(String.t(), String.t()) :: :ok
  def set_label(run_id, label) when is_binary(label) do
    GenServer.cast(via(run_id), {:set_label, label})
  catch
    :exit, _ -> :ok
  end

  @doc """
  spec 74 BUGS-33: adds the usage of a one-shot request made for this run
  outside its agents (the run label) to the run's token and cost totals.
  `:not_running` when the run has already ended — the caller then adds it to
  the row itself (`Writes.add_run_usage/4`).

  pass 77 D-BUG-5: the call waits for its own server (`:infinity`), like
  `steer/4`. With the 5 000 ms default a RunServer stalled on a busy database
  turned into `:not_running`, the caller added the same usage to the row, and
  the server then processed the call it still had queued — the label's tokens
  were counted twice. Only a server that is gone is `:not_running`.
  """
  @spec add_usage(String.t(), map(), float() | nil) :: :ok | :not_running
  def add_usage(run_id, usage, cost) do
    GenServer.call(via(run_id), {:add_usage, usage, cost}, :infinity)
  catch
    :exit, _ -> :not_running
  end

  @doc """
  Whether the run has a process that works on it. One that has written the end of its run and is
  about to go does not. Waits for a process that is busy or starting.
  """
  @spec goes_on?(String.t()) :: boolean()
  def goes_on?(run_id) do
    GenServer.call(via(run_id), :goes_on?, :infinity)
  catch
    :exit, _ -> false
  end

  @doc "Appends a user message to the root agent's next LLM call (see item 5, steering)."
  @spec steer(String.t(), String.t(), [map()]) :: :ok | {:error, :not_running | :finished}
  def steer(run_id, text, images \\ [], opts \\ [])

  def steer(run_id, text, images, opts) do
    # Spec 13 §3.6: with `node_id:` the message is delivered to that sub-agent
    # exactly as the root's steer is delivered to the Lead.
    #
    # spec 67 T12 (B13): not `safe_call/2`. Its 5 000 ms `GenServer.call/2`
    # default turned a RunServer stalled on a busy database into "not running",
    # the composer started a fresh turn with the same text, and the `{:steer,
    # …}` still in the mailbox was processed afterwards — the agent read the
    # message twice. A steer waits for its own server; only a server that is
    # gone is `:not_running`.
    #
    # spec 74 BUGS-76: `research_ids:` — the reports the steer attached; the
    # message keeps its old shape when there are none.
    message =
      case List.wrap(opts[:research_ids]) do
        [] -> {:steer, text, images, opts[:node_id]}
        ids -> {:steer, text, images, opts[:node_id], ids}
      end

    GenServer.call(via(run_id), message, :infinity)
  catch
    :exit, {:noproc, _} -> {:error, :not_running}
    :exit, {:shutdown, _} -> {:error, :not_running}
    :exit, {{:shutdown, _}, _} -> {:error, :not_running}
    :exit, {:normal, _} -> {:error, :not_running}
    # A server that crashed under the call is no more running than one that is
    # gone; the LiveView must never take an exit from a steer.
    :exit, _other -> {:error, :not_running}
  end

  # spec 66 T4/T5: `safety` is the command's class; `request_approval/3` keeps
  # working and means `:normal`.
  # pass 72 F1: `mode` is the approval mode the op was decided in. In
  # `"read_only"` nothing remembered (a run-wide "always", a command family, a
  # mission's plan) skips the ask, and the answer is never remembered.
  # `text` is what the user reads (`ApprovalText.build/2`), made by the caller
  # from the whole call; without it the node's stored input has to do.
  @spec request_approval(
          String.t(),
          String.t(),
          :read | :write | :execute | :private_network,
          atom(),
          String.t() | nil,
          ApprovalText.t() | nil
        ) ::
          :approved | :denied
  def request_approval(run_id, node_id, permission, safety, mode, text \\ nil),
    do:
      GenServer.call(
        via(run_id),
        {:request_approval, node_id, permission, safety, mode, text},
        :infinity
      )

  @spec request_approval(
          String.t(),
          String.t(),
          :read | :write | :execute | :private_network,
          atom()
        ) ::
          :approved | :denied
  def request_approval(run_id, node_id, permission, safety),
    do: request_approval(run_id, node_id, permission, safety, nil)

  @spec request_approval(String.t(), String.t(), :read | :write | :execute | :private_network) ::
          :approved | :denied
  def request_approval(run_id, node_id, permission),
    do: request_approval(run_id, node_id, permission, :normal)

  # spec 66 T5/T21: `:always_prefix` carries the command family to remember,
  # `:deny_stop` denies this call and stops the run.
  @spec resolve_approval(
          String.t(),
          String.t(),
          :approve | :deny | :always | :deny_stop | {:always_prefix, String.t()}
        ) :: :ok
  def resolve_approval(run_id, node_id, decision),
    do: GenServer.cast(via(run_id), {:resolve_approval, node_id, decision})

  @doc """
  The whole text of a call that waits for approval (`ApprovalText`'s `:full`).
  It is held only until the call is answered; then, or once its agent was
  stopped, the answer is `:not_waiting`.
  """
  @spec approval_text(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, :not_waiting | :not_running}
  def approval_text(run_id, node_id), do: patient_call(run_id, {:approval_text, node_id})

  @doc """
  Interview mode (spec 10 §1): blocks the calling tool until the user answers
  the questions or the run stops. Without an explicit `:timeout` option there
  is no clock (pass76 eng-no-expiry).
  """
  @spec ask_user(String.t(), String.t(), [map()]) :: {:ok, [map()]} | {:error, String.t()}
  def ask_user(run_id, node_id, questions, opts \\ []),
    do:
      GenServer.call(
        via(run_id),
        {:ask_user, node_id, questions, opts[:timeout] || :infinity},
        :infinity
      )

  @doc "Spec 37: the run's consensus config and the next 1-based round of `stage`, or `{nil, 0}`."
  @spec consensus_round(String.t(), String.t()) :: {map() | nil, non_neg_integer()}
  def consensus_round(run_id, stage),
    do: GenServer.call(via(run_id), {:consensus_round, stage}, :infinity)

  @doc "Answers one indexed pending question, completing the ask when all are answered."
  @spec answer_question(
          String.t(),
          String.t(),
          non_neg_integer(),
          [non_neg_integer()],
          String.t()
        ) :: :ok | {:error, :not_running | :stale_question | :invalid_answer}
  def answer_question(run_id, node_id, index, option_indices, custom \\ "") do
    try do
      GenServer.call(
        via(run_id),
        {:answer_question, node_id, index, option_indices, custom},
        30_000
      )
    catch
      :exit, _ -> {:error, :not_running}
    end
  end

  @doc "Answers the pending questions of `node_id` (one entry per question)."
  @spec answer(String.t(), String.t(), [map()]) :: :ok
  def answer(run_id, node_id, answers),
    do: GenServer.cast(via(run_id), {:answer, node_id, answers})

  @doc """
  Returns a bounded, transport-safe projection of interactions waiting in this run.
  A stopped or unknown run returns an empty projection; process internals (pids,
  callers, timers and credentials) are never included.
  """
  @spec pending_interactions(String.t()) :: [map()] | :busy
  def pending_interactions(run_id) when is_binary(run_id) do
    case GenServer.call(via(run_id), :pending_interactions, 250) do
      rows when is_list(rows) -> rows
      _ -> []
    end
  catch
    :exit, {:timeout, _call} -> :busy
    :exit, _ -> []
  end

  def pending_interactions(_), do: []

  @doc "The questions waiting for an answer in this run, or `[]`."
  @spec pending_questions(String.t()) :: [{String.t(), [map()]}]
  # Spec 43 §1.4: its own call — `get_state/1` copied the whole run (nodes,
  # previews, project context) to the caller for a list of two-tuples.
  def pending_questions(run_id) do
    case safe_call(run_id, :pending_questions) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  @spec start_agent(String.t(), %{
          optional(:title) => String.t(),
          parent_id: String.t(),
          name: String.t(),
          task: String.t(),
          context: String.t() | nil,
          depth: non_neg_integer()
        }) :: {:ok, String.t()} | {:error, String.t()}
  def start_agent(run_id, attrs),
    do: GenServer.call(via(run_id), {:start_agent, attrs}, :infinity)

  @spec await_agent(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def await_agent(run_id, node_id), do: await_agent(run_id, node_id, awaiting: nil)

  @doc """
  Two forms. With a keyword list (spec 51 §5.1), `awaiting: parent_node_id`
  names the agent that parks here — its slot goes to the queue while it waits;
  nothing is re-acquired. With a timeout (spec 40 §1.6), `await_agent/2` with a
  wall clock: `{:error, :timeout}` after `timeout` ms. Every other exit keeps
  propagating — a caller that awaits a run which went away still sees the
  original reason.
  """
  @spec await_agent(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  def await_agent(run_id, node_id, opts) when is_list(opts),
    do: GenServer.call(via(run_id), {:await_agent, node_id, opts[:awaiting]}, :infinity)

  @spec await_agent(String.t(), String.t(), timeout()) ::
          {:ok, String.t()} | {:error, String.t() | :timeout}
  def await_agent(run_id, node_id, timeout) do
    GenServer.call(via(run_id), {:await_agent, node_id, nil}, timeout)
  catch
    :exit, {:timeout, {GenServer, :call, _args}} -> {:error, :timeout}
  end

  @spec agent_finished(String.t(), String.t(), {:ok, String.t()} | {:error, String.t()}) :: :ok
  def agent_finished(run_id, node_id, result),
    do: GenServer.cast(via(run_id), {:agent_finished, node_id, result})

  @doc "Stops every live worker of a workflow run (pause) without ending the run."
  @spec stop_workers(String.t()) :: :ok
  def stop_workers(run_id) do
    GenServer.call(via(run_id), :stop_workers, :infinity)
  catch
    :exit, _ -> :ok
  end

  @doc "The `Research.Server` reports the terminal state of its program (spec 24 §3.4)."
  @spec research_finished(String.t(), String.t(), map()) :: :ok
  def research_finished(run_id, status, attrs \\ %{}) do
    GenServer.cast(via(run_id), {:research_finished, status, attrs})
  catch
    :exit, _ -> :ok
  end

  @doc "The Runner reports the terminal state of the program (spec 09 §4.1)."
  @spec workflow_finished(String.t(), String.t(), map()) :: :ok
  def workflow_finished(run_id, status, attrs) do
    GenServer.cast(via(run_id), {:workflow_finished, status, attrs})
  end

  @doc """
  Stops the run. pass 78 ENG-01: the server signals its agents (and a workflow's Runner) and
  answers before any database wait; the terminal rows are written after that answer. This
  call then waits for the server to end, which with a free database is right after those rows,
  but never longer than `:stop_wait_ms` (2.5 s): a contended writer delays the rows, never the
  stop. `drain: false` (a bulk stop that holds the queue) keeps this chat's finish from
  starting the next queued message.
  """
  @spec stop(String.t(), keyword()) :: :ok | {:error, :not_running}
  def stop(run_id, opts \\ []), do: stop_call(run_id, {:stop, opts}, 5_000)

  @doc """
  pass 78 ENG-01: `stop/2` without the wait, for a caller that stops several runs and
  monitors them itself (`Engine.stop_all`): every run gets its stop at once.
  """
  @spec stop_async(String.t(), keyword()) :: :ok
  def stop_async(run_id, opts \\ []), do: GenServer.cast(via(run_id), {:stop, opts})

  @doc """
  Spec 45 §5.2: the run stays alive; every agent finishes the step it is on
  and holds before its next think step; queued workers are not admitted. The
  run row says `paused`. A no-op on a paused run.
  """
  @spec pause(String.t()) :: :ok | {:error, :not_running}
  def pause(run_id), do: safe_call(run_id, :pause)

  @doc "Spec 45 §5.2: the held agents take their next step; the queue drains. A no-op on a running run."
  @spec continue(String.t()) :: :ok | {:error, :not_running}
  def continue(run_id), do: safe_call(run_id, :continue)

  @doc "Spec 45 §6.2: the run's consensus config map (`Consensus.config/1` + `:request`), or nil."
  @spec consensus_config(String.t()) :: map() | nil | {:error, :not_running}
  def consensus_config(run_id), do: safe_call(run_id, :consensus_config)

  @doc "Spec 51 §5.6: the judge's decoded verdict for `stage`, for the next round's judge."
  @spec consensus_verdict(String.t(), String.t(), map()) :: :ok
  def consensus_verdict(run_id, stage, verdict) when is_map(verdict),
    do: GenServer.cast(via(run_id), {:consensus_verdict, stage, verdict})

  @doc "Spec 51 §5.8: the round's outcome, stored on the run row when it is produced."
  @spec consensus_round_done(String.t(), map()) :: :ok
  def consensus_round_done(run_id, entry) when is_map(entry),
    do: GenServer.cast(via(run_id), {:consensus_round_done, entry})

  @spec stop_agent(String.t(), String.t()) :: :ok | {:error, :not_running}
  def stop_agent(run_id, node_id), do: stop_call(run_id, {:stop_agent, node_id}, :infinity)

  @doc "`stop_agent/2` for the LiveView: bounded, it never blocks the socket."
  @spec stop_agent_bounded(String.t(), String.t()) :: :ok | {:error, :not_running}
  def stop_agent_bounded(run_id, node_id),
    do: stop_call(run_id, {:stop_agent, node_id}, 5_000)

  # spec 72 B7: a timed-out sub-agent gets :spawn_timeout, not :user_stopped.
  @spec stop_agent_timeout(String.t(), String.t()) :: :ok | {:error, :not_running}
  def stop_agent_timeout(run_id, node_id),
    do: stop_call(run_id, {:stop_agent_timeout, node_id}, :infinity)

  # pass 78 ENG-01: a stop of the whole run answers `{:ok, :stopping}` once its agents are
  # signalled; the caller then waits (bounded) for the server to end, so a free database still
  # has the terminal rows written when the stop returns. Any other answer is returned as is.
  defp stop_call(run_id, msg, timeout) do
    case GenServer.whereis(via(run_id)) do
      pid when is_pid(pid) ->
        ref = Process.monitor(pid)

        reply =
          try do
            GenServer.call(pid, msg, timeout)
          catch
            :exit, _ -> {:error, :not_running}
          end

        case reply do
          {:ok, :stopping} ->
            receive do
              {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
            after
              stop_wait_ms() -> Process.demonitor(ref, [:flush])
            end

            :ok

          other ->
            Process.demonitor(ref, [:flush])
            other
        end

      nil ->
        {:error, :not_running}
    end
  end

  defp stop_wait_ms, do: Application.get_env(:swarm_code_daemon, :stop_wait_ms, 2_500)

  # spec 72 R7: the stop reason as the state owner has it. The row is written
  # up to a flush later, so a parent that reads the DB the moment
  # await_agent/3 returns may still see the previous value.
  # spec 73 T58: the narrow reads for the tools that used to copy the whole
  # state through `get_state/1` (which stays test-only): the live agents by
  # name (`message_agent`), one field of one node (`node_field/3`, spawn_agent)
  # and one agent's result (`agent_result/2`). F2: `get_node/2` had no caller
  # once the tools were routed through these.
  @doc "`[{node_id, name}]` of every agent of the run that has not settled, `{:error, :not_running}` when the run is gone."
  @spec live_agent_names(String.t()) :: [{String.t(), String.t()}] | {:error, :not_running}
  def live_agent_names(run_id), do: patient_call(run_id, :live_agent_names)

  # pass76 eng-no-expiry: whether the node or anything below it waits for the
  # user's approval or answer (the sub-agent watchdog pauses while it does).
  @spec waiting_in_subtree?(String.t(), String.t()) :: boolean() | {:error, :not_running}
  def waiting_in_subtree?(run_id, node_id),
    do: patient_call(run_id, {:waiting_in_subtree, node_id})

  @spec node_error_kind(String.t(), String.t()) :: String.t() | nil
  def node_error_kind(run_id, node_id) do
    case patient_call(run_id, {:node_error_kind, node_id}) do
      kind when is_binary(kind) -> kind
      _none -> nil
    end
  end

  # spec 73 T17: the result as `settle/3` kept it — `{:ok, text}` untouched
  # by `normalize/1`'s 20 000-character node cap, so `agent_result` returns
  # what its description promises. `:running` while the agent has no result,
  # `:unknown` for an id that is not an agent of this run.
  @spec agent_result(String.t(), String.t()) ::
          {:done, {:ok, String.t()} | {:error, String.t()}}
          | :running
          | :unknown
          | {:error, :not_running}
  def agent_result(run_id, node_id), do: patient_call(run_id, {:agent_result, node_id})

  # spec 73 T100: one field of one node, for the tools that read a branch or
  # a name — `get_state/1` copied every node of the run to read one entry.
  @spec node_field(String.t(), String.t(), atom()) :: term() | {:error, :not_running}
  def node_field(run_id, node_id, field) when is_atom(field),
    do: patient_call(run_id, {:node_field, node_id, field})

  # spec 70 C6: register a background agent so its result is injected into the
  # parent's message queue when it finishes.
  @spec register_background(String.t(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  def register_background(run_id, agent_node_id, parent_node_id),
    do: patient_call(run_id, {:register_background, agent_node_id, parent_node_id})

  @spec get_state(String.t()) :: map() | {:error, :not_running}
  def get_state(run_id), do: safe_call(run_id, :get_state)

  @doc """
  The run's `tokens_in`, `tokens_out` and `cost_usd` as they stand now, after
  a flush (spec 74 BUGS-34): a research closing reads its totals here instead
  of from SQLite before the 100 ms flush, and without copying the whole state.
  `{:error, :not_running}` once the run has stopped.
  """
  @spec finish_totals(String.t()) :: map() | {:error, :not_running}
  def finish_totals(run_id), do: patient_call(run_id, :finish_totals)

  # spec 72 C1: deliver a message to an agent's mailbox.
  @spec deliver_message(String.t(), String.t(), String.t(), String.t()) ::
          :ok | {:error, term()}
  def deliver_message(run_id, from_node_id, to_node_id, text),
    do: patient_call(run_id, {:deliver_message, from_node_id, to_node_id, text})

  # spec 72 C1: drain all pending messages from an agent's mailbox.
  @spec drain_inbox(String.t(), String.t()) :: [map()]
  def drain_inbox(run_id, node_id),
    do: patient_call(run_id, {:drain_inbox, node_id})

  # spec 72 C2: block until a message arrives in the agent's mailbox, with timeout.
  @spec wait_for_message(String.t(), String.t(), pos_integer(), String.t() | nil) ::
          {:ok, map()} | {:error, :timeout}
  def wait_for_message(run_id, node_id, timeout_ms, awaiting \\ nil) do
    # The server's own waiter timer answers `{:error, :timeout}`; a call
    # deadline on top of it only fired when the server was stalled.
    patient_call(run_id, {:wait_for_message, node_id, timeout_ms, awaiting})
  end

  # spec 72 C3: broadcast a message to all live agents in the run except the sender.
  @spec broadcast(String.t(), String.t(), String.t()) :: :ok
  def broadcast(run_id, from_node_id, text),
    do: patient_call(run_id, {:broadcast, from_node_id, text})

  # pass76 eng-patient-calls: for agents, ops and tools talking to their own
  # server. A stalled RunServer (busy database) is waited for; only a server
  # that is gone is `:not_running`. UI-facing calls stay on `safe_call/2`.
  defp patient_call(run_id, msg) do
    GenServer.call(via(run_id), msg, :infinity)
  catch
    :exit, _ -> {:error, :not_running}
  end

  defp safe_call(run_id, msg) do
    GenServer.call(via(run_id), msg, 5_000)
  catch
    :exit, _ -> {:error, :not_running}
  end

  # ------------------------------------------------------------------ callbacks

  # Spec 13 §11 A-10: a RunServer that crashes or is stopped leaves no pending
  # question behind — the ETS row outlived the process and the amber dot stayed
  # on the conversation for ever.
  @impl true
  def terminate(reason, state) do
    Enum.each(state.pending_isolation, fn {_node_id, %{task: task}} ->
      Task.shutdown(task, 100)
    end)

    Enum.each(state.pending_finalization, fn {_node_id, %{task: task}} ->
      Task.shutdown(task, 100)
    end)

    # spec 73 T8
    if prepare = state.pending_prepare, do: Task.shutdown(prepare.task, 100)

    # spec 73 T56 (F1): a background agent's clock goes with its owner.
    Enum.each(state.agents, fn
      {_node_id, %{background_timer: timer}} when is_reference(timer) ->
        Process.cancel_timer(timer)

      _agent ->
        :ok
    end)

    Enum.each(state.approvals, fn {_node_id, %{from: from}} ->
      GenServer.reply(from, :denied)
    end)

    Enum.each(state.questions, fn {_node_id, %{from: from, timer: timer}} ->
      cancel_timer(timer)
      GenServer.reply(from, {:error, "stopped"})
    end)

    # spec 72 C2: settle blocked message waiters on shutdown.
    Enum.each(state.message_waiters, fn waiter ->
      GenServer.reply(waiter.from, {:error, :timeout})
    end)

    SwarmCode.Domain.Engine.Questions.delete_run(state.run.id)
    state = cancel_checkpoint_timer(state)
    # Spec 54 §1.1: the columns of the last 100 ms are still in `unsaved` —
    # write them before the terminal row, so a crashed or quit run leaves the
    # node statuses the boot sweep would otherwise have to guess.
    started = System.monotonic_time(:millisecond)

    # pass 77 D-ARCH-2 (step 2): the periodic batch in flight is joined first (an older batch must
    # not land after the terminal one), inside the same budget as the flush attempts below.
    # pass 78 ENG-02: the join may use half of that budget, never all of it: a parked batch left
    # the flush attempts 0 ms, so the last columns were never written.
    flush_budget = terminal_flush_ms()
    state = settle_flush_task(state, div(flush_budget, 2))
    state = flush_for_terminate(state, 1, started + flush_budget)

    # spec 55 T11: the terminal row is written even when the flush could not be.
    # pass76 fix-m5-engine (M5-DB-001): bounded inside the supervisor's budget too, so this process
    # ends by itself instead of being killed while a SQLite busy wait holds it.
    case bounded(fn -> write_terminal(reason, state) end, started + terminal_write_ms()) do
      {:raised, error} ->
        log_terminate_failure(state, "terminal write", error)

      :timeout ->
        Logger.error(
          "swarm_code: run #{state.run.id} terminal write did not finish within " <>
            "#{terminal_write_ms()} ms of the shutdown budget; the boot sweep settles the row"
        )

      {:ok, _} ->
        :ok
    end

    # spec 70 E2: close the run telemetry span.
    if start = state[:telemetry_start] do
      Telemetry.span_stop(Telemetry.run_span(), start, %{
        run_id: state.run.id,
        status: state.run.status
      })
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # pass76 db-writer-stall (M4-UT-002): `flush_writes/1` swallows a refused flush (the columns stay
  # in `unsaved`, a timer would retry), but a terminating run has no next timer. Retry in place so a
  # lock that lifts within the budget still lands the final node columns; whatever is still owed is
  # logged at error level with its ids, never dropped quietly.
  # pass76 fix-m5-engine (M5-DB-001): one attempt can sit on `busy_timeout` (15 s) and `Repo.retry`
  # repeats it, so every attempt runs in a monitored process that is abandoned at `deadline`. The
  # deadline is a third of the supervisor's shutdown budget: the rest is for the terminal row and
  # the identified final log, which must be written before the supervisor kills this process.
  # pass 78 fix (ENG-01, the gate): a stop now ends the producers before its terminal writes, and
  # under the test sandbox a producer killed inside a query takes the test's one connection with
  # it. Every write then raises `DBConnection.OwnershipError` (which only the sandbox pool
  # raises), no wait brings that owner back, and the 2 s of retries below outlived the test's
  # drain. As in `QueueDrain` and `Research.Server`: nothing is left to do for a gone sandbox.
  defp flush_for_terminate(state, attempt, deadline) do
    {outcome, state} =
      case bounded(fn -> flush_writes_answer(state) end, deadline) do
        {:ok, {flushed, {:raised, %DBConnection.OwnershipError{}}}} -> {:no_owner, flushed}
        {:ok, {flushed, _answer}} -> {:ok, flushed}
        other -> {other, state}
      end

    case outcome do
      {:raised, error} -> log_terminate_failure(state, "node flush", error)
      _ -> :ok
    end

    now = System.monotonic_time(:millisecond)
    backoff = @terminate_flush_backoff_ms * attempt

    cond do
      not flush_owed?(state) ->
        state

      outcome != :no_owner and attempt < @terminate_flush_attempts and now + backoff < deadline ->
        Process.sleep(backoff)
        flush_for_terminate(state, attempt + 1, deadline)

      true ->
        ids = state.persist_pending |> MapSet.union(state.uninserted) |> MapSet.to_list()

        Logger.error(
          "swarm_code: run #{state.run.id} terminated with unsaved node columns after " <>
            "#{attempt} flush attempts (nodes #{Enum.join(ids, ", ")}; " <>
            "totals pending: #{pending_totals(state) != nil}; " <>
            "#{if outcome == :timeout, do: "last attempt timed out at", else: "terminal flush budget"} " <>
            "#{terminal_flush_ms()} ms)"
        )

        state
    end
  end

  defp terminal_flush_ms, do: div(SwarmCode.Domain.Engine.RunSup.run_server_shutdown_ms(), 3)

  defp terminal_write_ms, do: div(SwarmCode.Domain.Engine.RunSup.run_server_shutdown_ms() * 5, 6)

  # `{:ok, value} | {:raised, error} | :timeout`: `fun` runs in a monitored process that is
  # abandoned at `deadline`.
  defp bounded(fun, deadline) do
    parent = self()
    callers = [parent | Process.get(:"$callers", [])]

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)

        result =
          try do
            {:ok, fun.()}
          rescue
            error -> {:raised, error}
          catch
            kind, error -> {:raised, {kind, error}}
          end

        send(parent, {:bounded_result, self(), result})
      end)

    receive do
      {:bounded_result, ^pid, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:raised, {:exit, reason}}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        # A process inside a SQLite busy wait dies only when the NIF returns, so it is not awaited.
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        :timeout
    end
  end

  defp flush_owed?(state) do
    MapSet.size(state.persist_pending) > 0 or MapSet.size(state.uninserted) > 0 or
      pending_totals(state) != nil
  end

  # pass76 fix-m1-answer-lifecycle (M1-R3-004): never raises, never prints the
  # answer itself — only the stage, the run and a redacted reason.
  defp log_terminate_failure(state, stage, error) do
    reason =
      try do
        error |> inspect(limit: 20, printable_limit: 200) |> SwarmCode.Domain.LLM.HTTP.redact()
      rescue
        _ -> "unprintable"
      end

    Logger.error("swarm_code: run #{state.run.id} #{stage} failed during terminate: #{reason}")
  rescue
    _ -> :ok
  end

  # Spec 51 §4.3: an abnormal end writes the row the boot sweep would have
  # written — `stopped` for a supervisor shutdown (a quit), `failed` for a crash
  # — so the run is resumable now, not after the next restart.
  # pass 78 fix R7: the terminal row the database refused while the run was finishing.
  defp write_terminal(_reason, %{run_row_owed: {%{} = row, attrs}} = state) do
    case Conversations.with_busy_retry(fn -> Conversations.update_run_row(row, attrs) end) do
      {:ok, _run} ->
        :ok

      {:error, error} ->
        Logger.error(
          "swarm_code: run #{state.run.id} ended #{attrs[:status]} but its row could not be " <>
            "written (#{CrashReport.format(:exit, error)}); the boot sweep settles it"
        )
    end
  end

  defp write_terminal(reason, state) do
    unless reason == :normal or terminal?(state.run) do
      status = if shutdown?(reason), do: "stopped", else: "failed"

      # spec 55 T8: one transaction through `Writes.finish_turn/3`; the plain
      # `update_run/2` only when that transaction is refused.
      attrs = %{status: status, finished_at: now(), interrupted: shutdown?(reason)}

      creates =
        if status == "failed" and state.run.kind in ["chat", "compact"],
          do: [
            %{
              conversation_id: state.conversation.id,
              role: "error",
              content:
                "The run crashed: " <>
                  (reason
                   |> inspect()
                   |> SwarmCode.Domain.LLM.HTTP.redact()
                   |> String.slice(0, 200)),
              run_id: state.run.id
            }
          ],
          else: []

      opts =
        [create_messages: creates] ++
          partial_answer_update(state) ++
          case goal_settlement(state.run, status) do
            nil -> []
            pair -> [goal: pair]
          end

      state =
        case SwarmCode.Domain.Conversations.Writes.finish_turn(state.run, attrs, opts) do
          {:ok, %{run: run}} ->
            %{state | run: run, run_dirty: true}

          {:error, error} ->
            log_answer_write_failure(state, opts, error)
            update_run(state, attrs)
        end

      if status == "failed", do: notify_run_end(state, state.run)
      announce_run(state)
    end
  end

  defp log_answer_write_failure(state, opts, error) do
    bytes =
      case opts[:update_message] do
        {_message, %{content: content}} when is_binary(content) -> byte_size(content)
        _ -> 0
      end

    reason =
      case error do
        %Ecto.Changeset{errors: errors} -> inspect(errors, limit: 20, printable_limit: 200)
        other -> inspect(other, limit: 20, printable_limit: 200)
      end

    Logger.error(
      "swarm_code: run #{state.run.id} terminal answer write failed (#{SwarmCode.Domain.LLM.HTTP.redact(reason)}); " <>
        "#{bytes} answer bytes were not stored, only the run row was updated"
    )
  end

  # pass76 eng-answer-persist: the streamed text lives only in memory until
  # `finish_run`; an abnormal end writes what was accumulated, byte for byte
  # (no suffix), into the reserved assistant row in the same transaction.
  defp partial_answer_update(%{run: %{kind: kind}, assistant_message: message} = state)
       when kind in ["chat", "compact"] and not is_nil(message) do
    # pass76 fix-m1-answer-lifecycle (M1-R3-003): byte-authoritative, blank and
    # reset-to-empty included. `message` tracks what the row holds (see
    # `answer_checkpoint/1`), so an unchanged answer is a no-op changeset.
    text = Chunks.to_string(state.assistant_text)
    reasoning = nil_if_blank(Chunks.to_string(state.assistant_reasoning))
    [update_message: {message, %{content: text, reasoning: reasoning}}]
  end

  defp partial_answer_update(_state), do: []

  # Spec 51 §5.4: a gate question has no timer.
  defp cancel_timer(timer) when is_reference(timer), do: Process.cancel_timer(timer)
  defp cancel_timer(_none), do: :ok

  defp shutdown?(:shutdown), do: true
  defp shutdown?({:shutdown, _}), do: true
  defp shutdown?(_), do: false
  defp terminal?(%{status: s}), do: s in ~w(done failed stopped interrupted)

  @impl true
  def init(args) do
    # Spec 51 §4.3: a supervisor shutdown reaches `terminate/2` too. Nothing
    # links here but the supervisor; every Task is `async_nolink`; the catch-all
    # `handle_info/2` swallows a stray `{:EXIT, _, _}`.
    Process.flag(:trap_exit, true)

    state =
      Map.merge(args, %{
        nodes: %{},
        children: %{},
        # Spec 51 §2.5: per node, the persisted columns changed since its last
        # write — carried into the next UPDATE, so a state-only change (a
        # title, a progress) still reaches the row when the status does.
        # Spec 54 §1.1: `%{node_id => %{column => value}}`, the value as it was
        # when it changed (a finished op's `result` is lit right after).
        unsaved: %{},
        # Spec 54 §1.1: the nodes whose `unsaved` columns include a change that
        # triggers a write, and the nodes whose INSERT a busy database refused.
        # Both are settled by `flush_writes/1`, in one transaction.
        persist_pending: MapSet.new(),
        uninserted: MapSet.new(),
        # Spec 54 §1.5 (54a C1): the finished ops whose text this server has
        # already broadcast and dropped.
        stripped: MapSet.new(),
        busy_warned?: false,
        # spec 55 T8: a busy terminal write waits here for :finish_retry
        # pass 78 ENG-01: or, with `flush_ref:`, a stop waits here for that flush batch to land
        finish_pending: nil,
        # pass 78 ENG-01: a stop has signalled the agents and the Runner; nothing new is admitted
        # and a late finish of the program does not overrule the stop.
        stopping: false,
        # pass 78 fix R7: `{row, attrs}` of a terminal run-row write the database refused
        # (`update_run/2`); `terminate/2` tries it once more.
        run_row_owed: nil,
        # pass 78 ENG-01 (RD-3): false once a bulk stop (`Engine.stop_all`) holds the queue, so
        # this chat's finish does not start the next queued message, however late it lands.
        queue_drain: true,
        # spec 74 BUGS-4: the RunSup this server runs under — the run-end
        # cleanup waits for it (and so for every agent) to be gone.
        run_sup: run_sup(),
        # spec 74 BUGS-19: the names of the agents the finish stopped, kept
        # across a `:finish_retry` so the note survives the second attempt.
        stopped_at_end: [],
        position: 0,
        agents: %{},
        queue: [],
        active_sub: 0,
        approvals: %{},
        questions: %{},
        waiting_notified: MapSet.new(),
        always: MapSet.new(),
        dirty: MapSet.new(),
        # Spec 54 §2.1: per dirty node, the columns that changed since the last
        # flush — `:all` for a register or any column outside `Node.patch_cols/0`.
        dirty_cols: %{},
        flush_ref: nil,
        # pass 77 D-ARCH-2 (step 2): the one periodic write batch in flight, `%{task:, plan:}`;
        # nil when none. A timer flush starts it, its result (or its DOWN) lands it, and every
        # synchronous writer joins it first so two batches can never reach SQLite out of order.
        flush_task: nil,
        # pass76 fix-db-flush-backoff: current re-arm delay after raised flushes; 0 = healthy.
        flush_backoff: 0,
        # pass76 fix-m5-engine (M5-DB-002): monotonic ms before which no non-terminal flush
        # attempts while a failure series is active, and before which no further failure is logged.
        flush_next_at: nil,
        flush_log_until: nil,
        # pass76 eng-answer-checkpoint: `{monotonic ms of the last attempt,
        # signature of the text last written | nil}`; nil until text streams.
        answer_checkpoint: nil,
        # Monotonic revision bumped on `:text_delta` / `:text_reset`; `saved_rev`
        # catches up when a checkpoint writes or matches the saved signature.
        answer_rev: 0,
        saved_rev: 0,
        checkpoint_ref: nil,
        checkpoint_timer: nil,
        assistant_text: Chunks.new(),
        pending_delta: Chunks.new(),
        assistant_reasoning: Chunks.new(),
        pending_reasoning: Chunks.new(),
        stream: %{},
        run_dirty: false,
        # spec 74 EFFICIENCY-4: the totals moved since the last announcement;
        # `flush/1` sends `{:run_totals}` for it unless `run_dirty` is set too.
        totals_dirty: false,
        totals: %{},
        tokens_in: 0,
        tokens_out: 0,
        totals_cost: nil,
        totals_written: nil,
        root_node_id: nil,
        # Spec 30 §5: one marker per channel. Text and reasoning stream
        # independently, so a shared marker made every reasoning fragment of a
        # new operation look like the start of a new operation.
        last_text_node: nil,
        last_reasoning_node: nil,
        isolation_generation: 0,
        pending_isolation: %{},
        # pass 77 D-ARCH-6: per node_id, the pid of its early (no-change) cleanup job.
        early_cleanups: %{},
        # spec 72 D1: per node_id, the backend used (:clone | :worktree).
        isolation_backends: %{},
        # spec 72 D2: per node_id, the baseline captured before the agent started.
        baselines: %{},
        finalization_generation: 0,
        pending_finalization: %{},
        # spec 73 T8, spec 74 UI-SPEED-13: the root's prepare task (project
        # context, then a chat run's `session_start` hook), while it runs.
        pending_prepare: nil,
        # spec 70 C6: maps background agent node_id to parent agent node_id.
        background_agents: %{},
        # spec 72 C1: per-agent bounded mailboxes for peer messaging.
        mailboxes: %{},
        # spec 72 C2: agents waiting for a message (wait_for_message tool).
        message_waiters: [],
        # Repository detection belongs to the owned isolation task below: even
        # `git rev-parse` can block and init is the run's state owner.
        worktrees?: args.settings.worktrees_enabled,
        effort: effective_effort(args),
        runner: nil,
        runner_ref: nil,
        # Spec 37 §4.2: how many times the planner has been to the judge.
        # Spec 45 §5.2: a resumed run starts counting where the old one
        # stopped, so its first round is R<n+1>.
        consensus_rounds:
          Map.merge(%{"plan" => 0, "changes" => 0}, Map.get(args, :consensus_rounds) || %{}),
        # Spec 51 §5.6: `%{stage => verdict}` — the latest decoded verdict per
        # stage; a resumed run is seeded from the chain's last round.
        consensus_verdicts: Map.get(args, :consensus_verdicts) || %{},
        # Spec 45 §5.2: pause holds every agent before its next step.
        paused?: false,
        # Spec 51 §6.11: which Settings are the run's and which are live.
        # `max_live` below, `max_agent_turns`, `max_agent_depth`, the effort
        # levels and the pricing table are read once, here, and stay the run's
        # for its whole life — changing them mid-run would make a run's own
        # accounting disagree with itself. Everything a *tool* reads
        # (`command_timeout_ms`, `tool_timeout_ms`) is re-read per tool batch in
        # `AgentServer.dispatch_tools/2`, and the approval mode per op in
        # `Operation.current_mode/1`.
        max_live: max_live(args)
      })

    # spec 70 E2: structured telemetry — Logger metadata + run span start.
    Telemetry.put_run_metadata(args.run.id)

    telemetry_start =
      Telemetry.span_start(Telemetry.run_span(), %{
        run_id: args.run.id,
        kind: args.run.kind
      })

    {:ok, Map.put(state, :telemetry_start, telemetry_start), {:continue, :boot}}
  end

  defp run_sup do
    case Process.get(:"$ancestors") do
      [pid | _] when is_pid(pid) -> pid
      _other -> nil
    end
  end

  defp max_live(%{workflow: %{wf: %{max_live: n}}}) when is_integer(n), do: n
  # Spec 24 §3.4: a research brings its own cap, so an `ultra` step can plan ten
  # subagents without ten of them being in flight at once.
  defp max_live(%{research: %{max_live: n}}) when is_integer(n), do: n
  defp max_live(args), do: args.settings.max_concurrent_agents

  # The conversation's own reasoning effort wins over the global default. A swarm
  # run has its own level, so a cheap chat model can sit next to a deep-thinking
  # swarm (spec 06 §9). A swarm run's workers use the worker level; its Lead runs
  # on the main model, so it takes the main level (pass 80 E1, `root_spec/1`).
  # Spec 45 §3.3: any well-formed key passes here; `AgentServer` normalises it
  # against the list of the model each agent actually calls.
  defp effective_effort(%{run: %{kind: "swarm"}} = args), do: swarm_effort(args)
  defp effective_effort(args), do: main_effort(args)

  defp swarm_effort(%{run_profile: snapshot}) when is_function(snapshot, 0),
    do: snapshot.().worker.effort

  defp swarm_effort(%{conversation: %{swarm_effort: e}}) when is_binary(e),
    do: SwarmCode.Domain.LLM.Request.effort(e)

  defp swarm_effort(%{settings: %{default_swarm_effort: e}}),
    do: SwarmCode.Domain.LLM.Request.effort(e)

  defp swarm_effort(_args), do: "medium"

  defp main_effort(%{run_profile: snapshot}) when is_function(snapshot, 0),
    do: snapshot.().chat.effort

  defp main_effort(%{conversation: %{effort: e}}) when is_binary(e),
    do: SwarmCode.Domain.LLM.Request.effort(e)

  defp main_effort(%{settings: %{default_effort: e}}), do: SwarmCode.Domain.LLM.Request.effort(e)
  defp main_effort(_args), do: "medium"

  @impl true
  # pass 78 ENG-01: the terminal half of a stop, right after its answer. spec 55 T8: a busy
  # terminal write keeps the process for `:finish_retry`; a flush batch that is still out keeps
  # it until that batch lands (`finish_pending.flush_ref`).
  def handle_continue(:finish_stop, state), do: state |> finish_stop() |> stop_or_retry()

  # Spec 13 §11 A-5: `isolate/3` (a `git worktree add` that can take a minute)
  # runs here, after the caller already has its `{:ok, node_id}`.
  def handle_continue({:start_agent_process, node_id}, state),
    do: {:noreply, start_agent_process(state, node_id)}

  # Between the claim of a resume and this process, a stop, a pause or a rewind finds nobody to
  # tell and a charge goes to the row. Now that the process can be found, its row is read once: a
  # run that is not to go on ends here, before anything has begun, and the totals are the row's.
  def handle_continue(:boot, %{run: %{kind: "workflow"}} = state) do
    row = Conversations.get_run(state.run.id)
    run = row || state.run
    folded? = run.superseded_at != state.run.superseded_at
    state = %{state | run: run, totals_written: {run.tokens_in, run.tokens_out, run.cost_usd}}

    cond do
      is_nil(row) or run.status != "running" ->
        {:stop, :normal, state}

      # Without a message about the end: its turn is folded, so it would stand alone.
      folded? ->
        state = update_run(state, %{status: "stopped", finished_at: now()})
        {:stop, :normal, announce_run(state)}

      true ->
        boot_workflow(state)
    end
  end

  # Spec 24 §3.4: a research run's root node has no agent of its own — the
  # `Research.Server` drives every step — so nothing here starts one, and the
  # run stays open until `research_finished/3` says otherwise.
  def handle_continue(:boot, %{run: %{kind: "research"}} = state) do
    state = load_nodes(state)

    {node, state} =
      do_register_node(state, %{
        kind: "research",
        parent_id: nil,
        name: "Research",
        role: "research",
        title: "Research",
        depth: 0,
        prompt: state.run.prompt,
        status: "running"
      })

    state =
      %{state | root_node_id: node.id}
      |> update_run(%{root_node_id: node.id})

    SwarmCode.Domain.Research.Server.root_ready(state.research.id, node.id)
    {:noreply, state}
  end

  def handle_continue(:boot, state) do
    spec = root_spec(state)

    {node, state} =
      do_register_node(state, %{
        kind: "agent",
        parent_id: nil,
        name: spec.name,
        role: spec.role,
        title: spec.name,
        depth: 0,
        # Spec 22 §5.1: the `Prompt` panel of a card reads this.
        prompt: state.run.prompt,
        status: "running"
      })

    state =
      %{state | root_node_id: node.id}
      |> put_agent(node.id, new_agent(spec))
      |> update_run(%{root_node_id: node.id})

    # Spec 43 §1.4: the transcript window was only ever read by `root_spec/1`
    # above; the root agent now holds its own copy, and this one would have
    # stayed for the life of the run (and travelled with every `get_state/1`).
    state = %{state | history: []}

    # spec 73 T8: a chat run's `session_start` hook (spec 70 D3) used to run
    # inside `Engine.start_chat_turn` — the LiveView's send handler and the
    # Scheduler's tick — for up to its 30 s cap, on every turn. It is the run's
    # own work now: an owned task started here, its output merged into the
    # project instructions before the root agent starts, cancelled with the
    # run's other background work. Still once per turn, as hooks.ex documents.
    #
    # spec 74 UI-SPEED-13: `ProjectContext.build/2` (config, a depth-3 walk
    # with `git ls-files --ignored`, up to 12 instruction files, the memory)
    # joined it — it ran in the same send handler, 31–95 ms per turn. The
    # compactor's system prompt is `Prompts.base_only/1` and reads none of it.
    if state.run.kind == "compact",
      do: {:noreply, start_agent_process(state, node.id)},
      else: {:noreply, start_prepare(state)}
  end

  defp boot_workflow(state) do
    state = load_nodes(state)
    wf = state.workflow.wf

    {node_id, state} =
      case state.run.root_node_id && state.nodes[state.run.root_node_id] do
        nil ->
          {node, state} =
            do_register_node(state, %{
              kind: "workflow",
              parent_id: nil,
              name: wf.display_name,
              role: "workflow",
              title: wf.display_name,
              depth: 0,
              status: "running"
            })

          {node.id, update_run(state, %{root_node_id: node.id})}

        node ->
          {node.id, put_node(state, node.id, %{status: "running", finished_at: nil})}
      end

    runner_args = %{
      run_id: state.run.id,
      conversation_id: state.conversation.id,
      project: state.project,
      settings: state.settings,
      root_node_id: node_id,
      wf: wf,
      ast: state.workflow.ast,
      meta: state.workflow.meta,
      args: state.workflow.args,
      answer: state.workflow[:answer],
      phase: wf.phase
    }

    child = %{
      id: :workflow_runner,
      start: {SwarmCode.Domain.Workflows.Runner, :start_link, [runner_args]},
      restart: :temporary
    }

    case DynamicSupervisor.start_child(AgentsSup.via(state.run.id), child) do
      {:ok, pid} ->
        {:noreply,
         %{state | root_node_id: node_id, runner: pid, runner_ref: Process.monitor(pid)}}

      other ->
        workflow_finished(state.run.id, "failed", %{
          pause_message:
            "could not start the workflow runner: " <>
              SwarmCode.Domain.LLM.HTTP.redact(inspect(other))
        })

        {:noreply, %{state | root_node_id: node_id}}
    end
  end

  # spec 73 T8: the hook runs off the state owner; `ProjectConfig.load/1` reads
  # the file there too. The generation is the isolation one — a stop bumps it,
  # so a result that lands after `cancel_background_work(:all)` is ignored.
  #
  # spec 74 UI-SPEED-13: one owned task prepares the root — the project
  # context first (its ignore-set cache lives and dies in this task's process
  # dictionary), then, for a chat run, the session hook. A context that cannot
  # be built fails the run; a failing hook only logs, as before.
  defp start_prepare(state) do
    generation = state.isolation_generation
    project = state.project
    conversation = state.conversation
    given = Map.get(state, :project_context)
    hook? = state.run.kind == "chat"

    task =
      Task.Supervisor.async_nolink(SwarmCode.Domain.TaskSupervisor, fn ->
        context =
          guarded(fn -> {:ok, given || ProjectContext.build(project, conversation)} end)

        hook =
          if hook? and match?({:ok, _}, context),
            do:
              guarded(fn ->
                SwarmCode.Domain.Hooks.run(:session_start, %{}, project.root_path)
              end),
            else: :ok

        {:prepared, generation, context, hook}
      end)

    %{state | pending_prepare: %{task: task, generation: generation}}
  end

  defp guarded(fun) do
    fun.()
  rescue
    error -> {:error, SwarmCode.Domain.LLM.HTTP.redact(Exception.message(error))}
  catch
    kind, reason ->
      {:error, SwarmCode.Domain.LLM.HTTP.redact(Exception.format_banner(kind, reason))}
  end

  # spec 73 T8: the root agent starts from here. `{:inject, text}` is appended
  # to the instructions. spec 74 UI-SPEED-13: the root's system prompt is
  # rebuilt from the prepared context; the rest of the spec built at boot is
  # kept (its `messages` may already carry a steer that arrived meanwhile).
  defp start_root_after_prepare(state, {:error, reason}, _hook) do
    Logger.warning("swarm_code: could not prepare run #{state.run.id}: #{reason}")

    agent_finished(
      state.run.id,
      state.root_node_id,
      {:error, "could not prepare the run: " <> reason}
    )

    state
  end

  defp start_root_after_prepare(state, {:ok, ctx}, hook) do
    root_id = state.root_node_id

    ctx =
      case hook do
        {:inject, text} when is_binary(text) and text != "" ->
          Map.update(ctx || %{}, :instructions, text, fn
            existing when is_binary(existing) and existing != "" ->
              existing <> "\n\n" <> text

            _empty ->
              text
          end)

        {:error, reason} ->
          Logger.warning("swarm_code: session_start hook failed: #{task_reason(reason)}")
          ctx

        _ok ->
          ctx
      end

    state = Map.put(state, :project_context, ctx)

    case state.agents[root_id] do
      %{server: nil, result: nil} = agent ->
        state
        |> put_agent(root_id, %{agent | spec: %{agent.spec | system: root_spec(state).system}})
        |> start_agent_process(root_id)

      _started_or_gone ->
        state
    end
  end

  @impl true
  # pass 78 fix R5: a run that is being stopped registers nothing. Its agents have their exit
  # signal already (it is delivered before this answer), so no caller is left to start the
  # operation; the answer is the one a gone run gives, which `Operation.start/3` takes as
  # "do not start", and no op row is written for work that never began.
  def handle_call({:register_node, _attrs}, _from, %{stopping: true} = state),
    do: {:reply, {:error, :not_running}, state}

  def handle_call({:register_node, attrs}, _from, state) do
    # spec 74 BUGS-48: a register queued behind the stop of its owner's
    # subtree used to insert a `running` op that nothing would ever settle.
    # It is inserted settled, and still answered `{:ok, node}` —
    # `Operation.start/3` matches on it.
    attrs =
      if owner_live?(state, attrs[:parent_id]),
        do: attrs,
        else:
          Map.merge(attrs, %{
            status: "stopped",
            progress: 100,
            finished_at: now(),
            error_kind: "parent_stopped"
          })

    {node, state} = do_register_node(state, attrs)
    {:reply, {:ok, node}, state}
  end

  def handle_call({:cancel_op_waits, agent_id, op_id, op_pid}, _from, state) do
    state = settle_pending_interactions(state, [op_id])

    {dead, kept} =
      Enum.split_with(state.message_waiters, fn %{node_id: id, from: {pid, _tag}} ->
        id == agent_id and pid == op_pid
      end)

    Enum.each(dead, fn waiter ->
      release_waiter(waiter)
      GenServer.reply(waiter.from, {:error, :timeout})
    end)

    {:reply, :ok, %{state | message_waiters: kept}}
  end

  def handle_call({:approval_text, node_id}, _from, state) do
    case state.approvals do
      %{^node_id => %{full: full}} -> {:reply, {:ok, full}, state}
      _answered -> {:reply, {:error, :not_waiting}, state}
    end
  end

  def handle_call({:request_approval, node_id, permission, safety, mode, text}, from, state) do
    cond do
      # spec 74 BUGS-48: an approval queued behind a stop revived the stopped
      # op (`awaiting_approval`), left a Questions row and pinged the user.
      not op_live?(state, node_id) ->
        {:reply, :denied, state}

      # spec 66 T4: a dangerous command is asked about even when the class was
      # "always allow"ed. T5: a command whose family the project already
      # approved never gets here a second time.
      # pass 72 F1: and never in read-only, where every write and command asks.
      # pass 72 F10: nor for a call a permission rule asks about (`:rule`).
      safety not in [:dangerous, :rule] and mode != "read_only" and
          (MapSet.member?(state.always, always_key(state, node_id, permission)) or
             auto_approved?(state, node_id) or
             mission_commands_allowed?(state, node_id, permission)) ->
        {:reply, :approved, state}

      true ->
        # `card`, `full`, `path` and `bytes` (`ApprovalText`) go with the answer.
        text = text || approval_text_of(state, node_id)

        state =
          state
          |> put_in(
            [:approvals, node_id],
            Map.merge(text, %{
              from: from,
              permission: permission,
              safety: safety,
              mode: mode,
              requested_at: DateTime.utc_now()
            })
          )
          # spec 66 T3: the card used to render the node title alone — "run: " and
          # 60 characters of the command — and `detail` said "awaiting approval".
          |> put_node(node_id, %{
            status: "awaiting_approval",
            detail: text.card,
            approval_prefix: approval_prefix(state, node_id, safety),
            approval_mode: mode
          })

        SwarmCode.Domain.Engine.Questions.put(
          state.conversation.id,
          state.run.id,
          node_id,
          :approval
        )

        state = notify_waiting(state, node_id, "approval")

        {:noreply, state}
    end
  end

  def handle_call({:ask_user, node_id, questions, timeout}, from, state) do
    # spec 74 BUGS-48: a question queued behind a stop would wait for an
    # answer nobody can give (the panel of a stopped agent).
    if op_live?(state, node_id),
      do: ask_user_call(state, node_id, questions, timeout, from),
      else: {:reply, {:error, "stopped"}, state}
  end

  # Spec 37 §4.2: `submit_plan` asks for the config and claims a round in one
  # call, so the rounds can never run away even if the planner loops.
  def handle_call({:consensus_round, stage}, _from, state) do
    case Map.get(state, :consensus) do
      nil ->
        {:reply, {nil, 0, nil}, state}

      config ->
        round = Map.get(state.consensus_rounds, stage, 0) + 1
        state = %{state | consensus_rounds: Map.put(state.consensus_rounds, stage, round)}
        # Spec 51 §5.6: the previous verdict of this stage rides along.
        {:reply, {config, round, Map.get(state.consensus_verdicts, stage)}, state}
    end
  end

  def handle_call(:consensus_config, _from, state),
    do: {:reply, Map.get(state, :consensus), state}

  # pass 78 fix R3: a run that is being stopped is neither paused nor continued. Both wrote the
  # run row from this process (a busy writer then held the mailbox the stop's flush batch lands
  # in) and put `paused`/`running` over a run whose `stopped` row is still to come.
  def handle_call(action, _from, %{stopping: true} = state) when action in [:pause, :continue],
    do: {:reply, {:error, :not_running}, state}

  # Spec 45 §5.2: nothing is killed — every live agent is told to hold before
  # its next think step, the queue stops admitting, the run row says so.
  def handle_call(:pause, _from, %{paused?: true} = state), do: {:reply, :ok, state}

  def handle_call(:pause, _from, state) do
    Enum.each(live_agent_servers(state), &SwarmCode.Domain.Engine.AgentServer.pause/1)

    state =
      %{state | paused?: true}
      |> update_run(%{status: "paused"})
      |> announce_run()

    {:reply, :ok, state}
  end

  def handle_call(:continue, _from, %{paused?: false} = state), do: {:reply, :ok, state}

  def handle_call(:continue, _from, state) do
    Enum.each(live_agent_servers(state), &SwarmCode.Domain.Engine.AgentServer.continue/1)

    state =
      %{state | paused?: false}
      |> update_run(%{status: "running"})
      |> announce_run()
      |> drain_queue()

    {:reply, :ok, state}
  end

  # spec 74 BUGS-48: a spawn queued behind the stop of its parent's subtree
  # started a live orphan — nobody awaited it and no stop reached it. The
  # checks and the start below answer `{:start_agent_live, attrs}`, which
  # only this clause sends.
  def handle_call({:start_agent, attrs}, from, state) do
    cond do
      # pass 78 ENG-01: nothing is admitted once a stop has signalled the run.
      state.stopping ->
        {:reply, {:error, "run stopped"}, state}

      owner_live?(state, attrs[:parent_id]) ->
        handle_call({:start_agent_live, attrs}, from, state)

      true ->
        {:reply, {:error, "parent stopped"}, state}
    end
  end

  def handle_call({:start_agent_live, %{role: "worker"} = attrs}, _from, state) do
    name = String.slice(to_string(attrs.name), 0, 24)
    opts = attrs.opts || []
    capability = opts[:capability] || :read_only
    schema = opts[:schema]

    # Spec 25 §1.3: a skill's instructions, appended verbatim.
    system_extra =
      case opts[:system_extra] do
        text when is_binary(text) and text != "" -> text
        _other -> nil
      end

    system = worker_system(state, state.project, name, capability, schema, system_extra)

    tools =
      Tools.for_worker(capability, state.project.id) ++
        if(schema, do: [Tools.structured_output_ref(schema)], else: [])

    # Spec 75 (pass 71): a mission agent names its slot (orchestrator, worker,
    # validator) and runs on that slot's model and effort. `model_map` (a
    # research tier, the consensus judge or implementer) still wins, an explicit
    # `model:`/`effort:` still wins, and an agent without `role:` resolves
    # exactly as before.
    {role_model, role_effort} = SwarmCode.Domain.Providers.role_model(opts, state.conversation)

    spec = %{
      name: name,
      role: "worker",
      system: system,
      # spec 74 ARCHITECTURE-8 (under EFFICIENCY-39): what the system prompt
      # is built from, so an isolated worker's is rebuilt for its worktree.
      capability: capability,
      schema: schema,
      system_extra: system_extra,
      messages: [
        %{role: "user", content: Prompts.worker_user(attrs.prompt, opts[:context])}
        |> maybe_images(opts[:images])
      ],
      # Spec 24 §3.3: a research resolves its own per-tier model and hands the
      # pair over already resolved, so it never falls into the workflow defaults.
      model:
        opts[:model_map] || role_model ||
          SwarmCode.Domain.Workflows.resolve_model(opts, state.settings, state.conversation) ||
          state.chat_model,
      depth: 1,
      project_root: state.project.root_path,
      tools: tools,
      max_turns: opts[:max_turns] || state.settings.max_agent_turns,
      effort:
        role_effort || SwarmCode.Domain.Workflows.effort(opts, state.settings, state.conversation),
      require_tool: if(schema, do: "structured_output"),
      isolation: opts[:isolation] || :shared,
      # Spec 75 §5.2: the model slot the speed monitor files this agent under.
      speed_role: worker_speed_role(opts, state),
      # Spec 75 §11.1: only the builtin mission reads it (`mission_commands_allowed?/3`).
      allow_commands: opts[:allow_commands] == true,
      # Spec 26 §5.3: an agent whose whole answer is one huge tool call can ask
      # for a bigger output budget; everything else takes the Request default.
      max_tokens: opts[:max_tokens]
    }

    # Spec 45 §5.2: a paused run admits nothing — the worker waits in the queue.
    queued? = state.active_sub >= state.max_live or state.paused?

    {node, state} =
      do_register_node(state, %{
        kind: "agent",
        parent_id: attrs.parent_id,
        name: name,
        role: "worker",
        title: name,
        depth: 1,
        prompt: attrs.prompt,
        phase: attrs[:phase],
        group: attrs[:group],
        status: if(queued?, do: "queued", else: "running")
      })

    state = put_agent(state, node.id, new_agent(spec))

    # Spec 13 §11 A-5: the caller is answered before the git worktree is set
    # up, so a slow repo can never fail the workflow that asked for the agent.
    if queued? do
      {:reply, {:ok, node.id}, %{state | queue: state.queue ++ [node.id]}}
    else
      {:reply, {:ok, node.id}, reserve_slot(state, node.id),
       {:continue, {:start_agent_process, node.id}}}
    end
  end

  # spec 67 T11 (G39): the spawn queue is unbounded — forty `spawn_agent`
  # calls in one response are forty billed children, and a lead that keeps
  # delegating never meets a wall. Codex caps a tree at six live agents; this
  # is a cap on the whole run, high enough that no honest swarm reaches it, and
  # the refusal is a normal tool error the model can read and work around.
  @max_agents_per_run 24

  # spec 74 BUGS-12: defence in depth behind `SpawnAgent.run/3`'s checks — a
  # model-typed task, context or schema used to crash this process later
  # (`Prompts.sub_agent_user/2`, `Schema.to_json_schema/1` in
  # `handle_continue`), and RunSup is one_for_all, so the whole run died. The
  # checked attrs carry the `structured_output` ref, built inside this call.
  def handle_call({:start_agent_live, attrs}, from, state)
      when not is_map_key(attrs, :structured_ref) do
    case checked_sub_agent(attrs) do
      {:ok, attrs} -> handle_call({:start_agent_live, attrs}, from, state)
      {:error, problem} -> {:reply, {:error, problem}, state}
    end
  end

  def handle_call({:start_agent_live, attrs}, _from, state) do
    if sub_agents(state) >= @max_agents_per_run do
      {:reply,
       {:error,
        "agent limit reached (#{@max_agents_per_run} per run) — do the rest of this work yourself"},
       state}
    else
      name = String.slice(attrs.name, 0, 24)

      # Nested agents branch from their parent's worktree, so the isolation base is
      # the root of the agent that owns the spawn_agent op.
      parent_root = agent_root(state, attrs.parent_id)

      # spec 72 A3: resolve model, effort, max_turns and system prompt from
      # the agent definition and per-spawn overrides.
      agent_def = Map.get(attrs, :agent_def)

      # Model resolution order: the explicit per-spawn override, the agent
      # definition's model (looked up against the configured providers), the
      # run's swarm_model || chat_model.
      default_model = state.swarm_model || state.chat_model

      def_model =
        if agent_def != nil and is_binary(agent_def.model) and agent_def.model != "",
          do: resolve_model_name(agent_def.model, state)

      override_model =
        case Map.get(attrs, :model_override) do
          name when is_binary(name) and name != "" -> resolve_model_name(name, state)
          _none -> nil
        end

      managed? = is_function(state[:run_profile], 0)

      resolved_model =
        if managed?, do: default_model, else: override_model || def_model || default_model

      resolved_effort =
        if managed?,
          do: swarm_effort(state),
          else:
            resolve_agent_effort(
              Map.get(attrs, :effort_override),
              agent_def,
              state
            )

      resolved_max_turns =
        if agent_def, do: agent_def.max_turns, else: nil

      # spec 72 C5: structured output schema for sub-agents.
      output_schema = if is_map(attrs[:output_schema]), do: attrs[:output_schema]

      # spec 72 A3: append the agent definition's system_prompt_addition;
      # spec 72 C5: the structured-output note when a schema was given.
      # spec 73 T7: kept apart from the base as `system_extra` — the isolated
      # clause of `agent_system/4` rebuilds the base for the worktree root and
      # used to drop both, so every isolated `implementer` ran without its
      # definition and every isolated schema worker without the note.
      system_extra =
        if(agent_def && agent_def.system_prompt_addition,
          do: "\n" <> agent_def.system_prompt_addition <> "\n",
          else: ""
        ) <>
          if(output_schema, do: Prompts.structured_output_note(), else: "")

      # spec 72 A4: tool allow-list from agent definition
      kind = %{role: "sub", depth: attrs.depth, tool_allow_list: agent_def && agent_def.tools}
      system = Prompts.sub_agent(state.project, name, prompt_opts(state, kind)) <> system_extra

      # spec 72 A5: prewalk state — start on the strong model, switch to the
      # cheap model at first edit. Only when the definition declares prewalk: true
      # and there is no explicit model_override (which would mean the caller
      # chose exactly which model they want).
      prewalk? =
        not managed? and agent_def != nil and agent_def.prewalk and
          Map.get(attrs, :model_override) == nil

      # spec 72 R8: with no model in the definition the hand-off was
      # swarm -> swarm, a no-op; the spec's cheap side is the chat model.
      prewalk_model = if prewalk?, do: def_model || state.chat_model || default_model
      start_model = if prewalk?, do: default_model, else: resolved_model

      spec = %{
        name: name,
        role: "sub",
        # Spec 75 §5.2: a spawned child runs on the worker slot.
        speed_role: :worker,
        system: system,
        # spec 73 T7: what `agent_system/4` appends again after the base.
        system_extra: system_extra,
        messages: [%{role: "user", content: Prompts.sub_agent_user(attrs.task, attrs.context)}],
        model: start_model,
        depth: attrs.depth,
        project_root: parent_root,
        effort: resolved_effort,
        max_turns: resolved_max_turns,
        tool_allow_list: kind.tool_allow_list,
        # spec 72 A5: prewalk state
        prewalk: prewalk?,
        prewalk_model: prewalk_model,
        # spec 72 C5: tools and require_tool for structured output.
        output_schema: output_schema,
        # spec 74 BUGS-12: built (and checked) in the `start_agent` call.
        structured_ref: attrs.structured_ref,
        require_tool: if(output_schema, do: "structured_output")
      }

      queued? = state.active_sub >= state.max_live or state.paused?

      {node, state} =
        do_register_node(state, %{
          kind: "agent",
          parent_id: attrs.parent_id,
          name: name,
          role: "sub",
          title: Map.get(attrs, :title) || name,
          depth: attrs.depth,
          prompt: attrs.task,
          status: if(queued?, do: "queued", else: "running")
        })

      state = put_agent(state, node.id, new_agent(spec))

      if queued? do
        {:reply, {:ok, node.id}, %{state | queue: state.queue ++ [node.id]}}
      else
        {:reply, {:ok, node.id}, reserve_slot(state, node.id),
         {:continue, {:start_agent_process, node.id}}}
      end
    end
  end

  def handle_call({:await_agent, node_id, awaiting}, from, state) do
    case state.agents[node_id] do
      nil ->
        {:reply, {:error, "unknown agent"}, state}

      %{result: nil} ->
        # Spec 51 §5.1: a parent that waits for its child does no work; its
        # slot goes to the queue (the child, usually). Nothing is re-acquired:
        # complete_agent/kill_agent take the `slot: false` branch of
        # release_slot/2 when this parent ends.
        state =
          if is_binary(awaiting) and match?(%{slot: true}, state.agents[awaiting]),
            do: release_slot(state, awaiting),
            else: state

        # Spec 51 §2.8: one pending reply per caller pid — a caller that timed
        # out and asks again must not collect a second entry every 5 s.
        agent = state.agents[node_id]
        waiting = [from | Enum.reject(agent.waiting, &(elem(&1, 0) == elem(from, 0)))]
        {:noreply, put_agent(state, node_id, %{agent | waiting: waiting})}

      %{result: result} ->
        {:reply, result, state}
    end
  end

  # spec 70 C6: register a background agent for result injection.
  #
  # spec 73 T56: the registration lands after `start_agent` replied, and a
  # start failure casts `agent_finished` to this process first — so the entry
  # used to be added after the result had already passed through
  # `inject_background_result/3`, and the parent waited for a notification
  # that never came. An agent that has already settled is reported now. The
  # watchdog is the RunServer's own timer (`sub_agent_timeout_s`), cancelled
  # when the agent completes or is killed, instead of a bare `spawn` sleeping
  # for thirty minutes after the run.
  def handle_call({:register_background, agent_id, parent_id}, _from, state) do
    state = %{state | background_agents: Map.put(state.background_agents, agent_id, parent_id)}

    case state.agents[agent_id] do
      %{result: nil} = agent ->
        {timer, remaining} = arm_background_timeout(state, agent_id)

        {:reply, :ok,
         put_agent(state, agent_id, %{
           agent
           | background_timer: timer,
             background_remaining_ms: remaining
         })}

      %{result: result} ->
        {:reply, :ok, inject_background_result(state, agent_id, result)}

      nil ->
        {:reply, :ok, state}
    end
  end

  # spec 72 C1: deliver a message to an agent's mailbox.
  #
  # spec 73 T9: one delivery path. `message_agent` used to go through `steer`
  # (a `user_message` cast, never the mailbox) while this clause both queued
  # and cast — so a `wait_for_message` waiter could only wake on a broadcast,
  # and a broadcast was read twice (steer + inbox). Now a message is handed to
  # a blocked waiter or queued, and the AgentServer drains its mailbox before
  # each think step (`start_llm/1`): the model still sees it in the next step,
  # `inbox` still returns what arrived since the last one, and a full mailbox
  # still answers the sender with an error.
  def handle_call({:deliver_message, from_id, to_id, text}, _from, state) do
    from_name = get_in(state.nodes, [from_id, Access.key(:name)]) || "agent"

    case enqueue_message(state, to_id, %{from: from_name, text: text}) do
      {:ok, state} ->
        {:reply, :ok, state}

      :full ->
        {:reply,
         {:error,
          "recipient mailbox is full (#{@mailbox_cap} messages) — wait for it to drain its inbox"},
         state}
    end
  end

  # spec 74 BUGS-33: kept under its own key in `totals`, beside the agents',
  # so `bump_totals/3` sums it with them; the next flush writes the row.
  def handle_call({:add_usage, usage, cost}, _from, state) do
    {input, output, total} = Map.get(state.totals, :one_shot, {0, 0, nil})

    entry = %{
      tokens_in: input + (Map.get(usage, :input) || 0),
      tokens_out: output + (Map.get(usage, :output) || 0),
      cost_usd: Pricing.add(total, cost)
    }

    state = bump_totals(state, :one_shot, entry)

    state =
      if state.flush_ref == nil,
        do: %{state | flush_ref: Process.send_after(self(), :flush, @flush_ms)},
        else: state

    {:reply, :ok, state}
  end

  # spec 72 R7
  def handle_call({:node_error_kind, node_id}, _from, state),
    do: {:reply, get_in(state.nodes, [node_id, Access.key(:error_kind)]), state}

  # spec 73 T58
  def handle_call(:live_agent_names, _from, state) do
    names =
      for {id, %{result: nil}} <- state.agents,
          name = get_in(state.nodes, [id, Access.key(:name)]),
          is_binary(name),
          do: {id, name}

    {:reply, names, state}
  end

  # spec 73 T100
  def handle_call({:waiting_in_subtree, node_id}, _from, state) do
    {:reply, clock_held?(state, node_id), state}
  end

  def handle_call({:node_field, node_id, field}, _from, state),
    do: {:reply, get_in(state.nodes, [node_id, Access.key(field)]), state}

  # spec 73 T17
  def handle_call({:agent_result, node_id}, _from, state) do
    reply =
      case state.agents[node_id] do
        nil -> :unknown
        %{result: nil} -> :running
        %{result: result} -> {:done, result}
      end

    {:reply, reply, state}
  end

  # spec 72 C1: drain all pending messages from an agent's mailbox.
  def handle_call({:drain_inbox, node_id}, _from, state) do
    {messages, mailboxes} = Map.pop(state.mailboxes, node_id, [])
    {:reply, messages, %{state | mailboxes: mailboxes}}
  end

  # spec 72 C2: block until a message arrives in the agent's mailbox, with timeout.
  def handle_call({:wait_for_message, node_id, timeout_ms, awaiting}, from, state) do
    mailbox = Map.get(state.mailboxes, node_id, [])

    cond do
      # spec 74 BUGS-48: a wait queued behind the stop of its agent would hold
      # a waiter (and its timer) for an agent that no longer reads anything.
      not owner_live?(state, node_id) ->
        {:reply, {:error, :timeout}, state}

      # pass76 fix-m1-residual-races (M1-R3-001): a call queued by an op that
      # died meanwhile must not pop a message (the reply would go nowhere) nor
      # park a waiter nobody cleans up.
      not caller_alive?(from) ->
        {:reply, {:error, :timeout}, state}

      mailbox != [] ->
        # Immediate: return the first message, leave the rest
        [message | rest] = mailbox
        state = %{state | mailboxes: Map.put(state.mailboxes, node_id, rest)}
        {:reply, {:ok, message}, state}

      true ->
        # Block: register a waiter, release slot like spawn_agent await
        state =
          if is_binary(awaiting) and match?(%{slot: true}, state.agents[awaiting]),
            do: release_slot(state, awaiting),
            else: state

        # spec 72 R6: the deadline used to be checked on the flush tick, which
        # only `mark_dirty/3` arms — in an idle run nobody swept it, the tool's
        # own call timed out and the stale waiter later swallowed a real
        # message. Every waiter owns a timer; a wake cancels it.
        ref = make_ref()
        timer = Process.send_after(self(), {:message_wait_timeout, ref}, timeout_ms)
        {caller, _tag} = from
        mon = Process.monitor(caller)

        waiter = %{
          ref: ref,
          timer: timer,
          mon: mon,
          from: from,
          node_id: node_id,
          awaiting: awaiting
        }

        state = %{state | message_waiters: [waiter | state.message_waiters]}
        {:noreply, state}
    end
  end

  # spec 72 C3: broadcast a message to all live agents in the run except the sender.
  def handle_call({:broadcast, from_id, text}, _from, state) do
    from_name = get_in(state.nodes, [from_id, Access.key(:name)]) || "agent"

    targets =
      for {id, %{result: nil, server: server}} <- state.agents,
          id != from_id,
          is_pid(server),
          Process.alive?(server),
          do: id

    # spec 73 T9: the same path as a direct message (a waiter wakes, or the
    # mailbox queues); full mailboxes are still skipped silently on broadcast.
    state =
      Enum.reduce(targets, state, fn to_id, acc ->
        case enqueue_message(acc, to_id, %{from: from_name, text: text, broadcast?: true}) do
          {:ok, acc} -> acc
          :full -> acc
        end
      end)

    {:reply, :ok, state}
  end

  def handle_call(:stop_workers, _from, state) do
    ids =
      for {id, node} <- state.nodes,
          node.role == "worker",
          node.status not in @finished,
          do: id

    # Spec 36 §A9: the ids being stopped leave the queue BEFORE anything is
    # killed. Each `kill_agent` releases a slot, and `start_queued/1` would
    # happily pop a queued worker (or a queued child of the next worker) and
    # start it — the reduce then reached an agent it had just brought to life.
    stopped_ids =
      ids
      |> Enum.flat_map(&subtree(state, &1))
      |> MapSet.new()

    # spec 74 ARCHITECTURE-7: every worker takes the stop every other subtree
    # takes (`stop_subtree/4`). Its sub-agents used to be marked `stopped`
    # while they ran on, and a background one among them kept its entry and
    # its 30-minute timer.
    state =
      Enum.reduce(ids, drop_from_queue(state, stopped_ids), fn id, acc ->
        stop_subtree(acc, id, "user_stopped", {:error, "stopped"})
      end)

    {:reply, :ok, %{state | queue: []}}
  end

  def handle_call(:stop, from, state), do: handle_call({:stop, []}, from, state)

  # pass 78 ENG-01: the stop reaches the agents (and the Runner) first and is answered before
  # any database wait: a contended writer lock held the answer for 5 s while the agents kept
  # streaming. The terminal rows follow in `handle_continue(:finish_stop, …)`, before any other
  # message, exactly as they did inside this call. A second stop finds it under way.
  def handle_call({:stop, opts}, _from, %{stopping: true} = state),
    do: {:reply, {:ok, :stopping}, stop_opts(state, opts)}

  def handle_call({:stop, opts}, _from, state) do
    state = state |> stop_opts(opts) |> stop_producers()
    {:reply, {:ok, :stopping}, state, {:continue, :finish_stop}}
  end

  def handle_call({:stop_agent, node_id}, from, state) do
    if node_id == state.root_node_id,
      do: handle_call(:stop, from, state),
      else: {:reply, :ok, stop_subtree(state, node_id, "user_stopped", "was stopped by the user")}
  end

  # pass 78 refix ENG-01: nothing is left to time out in a run that is being stopped. The
  # `spawn_agent` op of a stopped parent can still ask (it outlives the exit signal by a
  # moment), and the clause below wrote `spawn_timeout` over the stop's `user_stopped`.
  def handle_call({:stop_agent_timeout, _node_id}, _from, %{stopping: true} = state),
    do: {:reply, :ok, state}

  # spec 72 B7: a timed-out sub-agent gets :spawn_timeout, not :user_stopped.
  def handle_call({:stop_agent_timeout, node_id}, from, state) do
    case state.agents[node_id] do
      %{result: nil} ->
        if node_id == state.root_node_id,
          do: handle_call(:stop, from, state),
          else: {:reply, :ok, stop_subtree(state, node_id, "spawn_timeout", "timed out")}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:steer, text, images, node_id}, from, state),
    do: handle_call({:steer, text, images, node_id, []}, from, state)

  # pass 78 refix ENG-01: a run that is being stopped takes no steer. Its started agents are gone
  # (`{:error, :finished}` below), but a worker still in the queue has no server by design, and
  # its clause answered `:ok`: the message was stored as sent to an agent that never starts.
  def handle_call(
        {:steer, _text, _images, _node_id, _research_ids},
        _from,
        %{stopping: true} = s
      ),
      do: {:reply, {:error, :finished}, s}

  def handle_call({:steer, text, images, node_id, research_ids}, _from, state) do
    target = node_id || state.root_node_id

    case state.agents[target] do
      # Spec 51 §5.9 (b): a queued worker has no server yet; the text joins
      # its opening messages (§2.2 drops them from this map only at start).
      # spec 74 BUGS-76: the agent expands the research mark when it starts.
      %{server: nil, result: nil, spec: %{messages: messages} = spec} = agent ->
        message = %{role: "user", content: to_string(text)}
        message = if images == [], do: message, else: Map.put(message, :images, images)

        message =
          if research_ids == [], do: message, else: Map.put(message, :research_ids, research_ids)

        spec = %{spec | messages: messages ++ [message]}
        {:reply, :ok, put_agent(state, target, %{agent | spec: spec})}

      # Spec 43 §1.5 (B6): a cast to a pid that has already exited is silently
      # lost, and the caller would then persist a message nobody read.
      %{server: server, result: nil} when is_pid(server) ->
        if Process.alive?(server) do
          if research_ids == [],
            do: SwarmCode.Domain.Engine.AgentServer.user_message(server, text, images),
            else:
              SwarmCode.Domain.Engine.AgentServer.user_message(server, text, images, research_ids)

          {:reply, :ok, state}
        else
          {:reply, {:error, :finished}, state}
        end

      _ ->
        {:reply, {:error, :finished}, state}
    end
  end

  def handle_call(:get_state, _from, state), do: {:reply, state, state}

  def handle_call(:pending_interactions, _from, state) do
    rows =
      SwarmCode.Domain.Engine.PendingInteractions.rows(
        state.approvals,
        state.questions,
        state.nodes,
        # the fixture states of the unit tests carry no project
        Map.get(Map.get(state, :project) || %{}, :root_path)
      )

    {:reply, rows, state}
  end

  def handle_call({:answer_question, node_id, index, option_indices, custom}, _from, state) do
    with {:ok, entry} <-
           SwarmCode.Domain.Engine.PendingInteractions.pending_question_entry(
             state.questions,
             node_id,
             index
           ),
         {:ok, answer} <-
           SwarmCode.Domain.Engine.PendingInteractions.validated_answer(
             entry.questions,
             index,
             option_indices,
             custom
           ) do
      answers = Map.put(Map.get(entry, :answers, %{}), index, answer)
      entry = Map.put(entry, :answers, answers)

      if map_size(answers) == length(entry.questions) do
        ordered = Enum.map(0..(length(entry.questions) - 1), &Map.fetch!(answers, &1))
        # Keep the same reply, timer, node, ETS, event and flush behavior as the
        # existing answer cast. That path owns final interaction settlement.
        {:noreply, next} = handle_cast({:answer, node_id, ordered}, state)
        {:reply, :ok, next}
      else
        next = put_in(state.questions[node_id], entry)
        Events.broadcast(state.conversation.id, {:waiting_changed})
        {:reply, :ok, next}
      end
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call(:goes_on?, _from, state),
    do: {:reply, state.run.status == "running" and state[:stopping] != true, state}

  # pass 78 fix R1: a stop told the research server to close, and its close asks for the totals
  # while the stop may be waiting for its flush batch (`finish_pending.flush_ref`). The sync
  # flush joined that batch with no timeout and took its result out of the mailbox, so the stop
  # never continued: the run stayed `running` for ever. The totals in memory are exact
  # (`bump_totals/3`), and the stop's own finish flushes them.
  def handle_call(:finish_totals, _from, %{stopping: true} = state),
    do: {:reply, Map.take(state.run, [:tokens_in, :tokens_out, :cost_usd]), state}

  def handle_call(:finish_totals, _from, state) do
    state = flush(state)
    {:reply, Map.take(state.run, [:tokens_in, :tokens_out, :cost_usd]), state}
  end

  def handle_call(:pending_questions, _from, state) do
    {:reply, Enum.map(state.questions, fn {node_id, %{questions: qs}} -> {node_id, qs} end),
     state}
  end

  # spec 74 BUGS-12: what `handle_call({:start_agent, …})` refuses, and the
  # `structured_output` ref it builds inside the call.
  defp checked_sub_agent(attrs) do
    with nil <- sub_agent_problem(attrs),
         {:ok, structured_ref} <- structured_ref(attrs[:output_schema]) do
      {:ok, Map.put(attrs, :structured_ref, structured_ref)}
    else
      problem -> {:error, problem}
    end
  end

  defp sub_agent_problem(attrs) do
    cond do
      not (is_binary(attrs[:task]) and String.trim(attrs[:task]) != "") ->
        "task must be a non-empty string"

      not (is_nil(attrs[:context]) or is_binary(attrs[:context])) ->
        "context must be a string"

      problem =
          SwarmCode.Domain.Tools.SpawnAgent.schema_problem(attrs[:output_schema], "output_schema") ->
        problem

      true ->
        nil
    end
  end

  defp structured_ref(schema) when is_map(schema) do
    {:ok, Tools.structured_output_ref(schema)}
  rescue
    e -> "output_schema is not a usable JSON schema: " <> Exception.message(e)
  end

  defp structured_ref(_schema), do: {:ok, nil}

  @impl true
  # spec 74 BUGS-5: now that an op's intermediate progress reaches this
  # process, one can arrive after a stop or a crash cleanup settled the node
  # (`progress: 100`, `stopped`) — it would put the bar back to 37 % and write
  # it with the next flush. A settled node keeps what settled it.
  def handle_cast({:update_node, node_id, attrs}, state) do
    node = state.nodes[node_id]

    cond do
      progress_only?(attrs) and match?(%{status: s} when s in @finished, node) ->
        {:noreply, state}

      # pass76 fix-m3-rate-limit (M3-R1-004): a gate-wait / retry event queued
      # before a stop reaches this mailbox after it. It would put a settled op
      # back to retrying/running with no owner left to settle it again.
      Map.get(attrs, :status) in ["running", "retrying"] and
          (node == nil or node.status in ~w(done failed stopped interrupted)) ->
        {:noreply, state}

      # pass 78 refix ENG-01: a stop answers the op that waits for an approval or a question
      # (`:denied`, `{:error, "stopped"}`), and that op, or a tool that ends at that moment,
      # casts its result before its exit signal reaches it. A stop that waits (for its flush
      # batch, for `:finish_retry`) reads the cast, and so does a run whose sub-agent was
      # stopped: `failed · denied by user` or `done` went over `stopped` and into the row.
      # The stop's status stands. A cast without a status (an agent's last usage) still counts.
      Map.has_key?(attrs, :status) and match?(%{status: "stopped"}, node) ->
        {:noreply, state}

      true ->
        {:noreply, put_node(state, node_id, attrs)}
    end
  end

  # pass 78 fix R6: the stopped answer is what had streamed when the stop arrived. An op task
  # outlives its agent's exit signal by a moment, and the stop may wait (for its flush batch, or
  # for `:finish_retry`) before the answer is written, so a delta or a reset still in flight
  # would otherwise be written into that answer.
  def handle_cast({kind, _node_id, _text}, %{stopping: true} = state)
      when kind in [:reasoning_delta, :text_delta],
      do: {:noreply, state}

  def handle_cast({kind, _node_id}, %{stopping: true} = state)
      when kind in [:text_reset, :reasoning_reset],
      do: {:noreply, state}

  def handle_cast({:reasoning_delta, node_id, text}, state) do
    case state.nodes[node_id] do
      nil ->
        {:noreply, state}

      node ->
        state = put_stream(state, node_id, :reasoning, text)

        state =
          if assistant_channel?(state, node) do
            delta =
              separator(state.last_reasoning_node, node_id, state.assistant_reasoning) <> text

            %{
              state
              | assistant_reasoning: Chunks.append(state.assistant_reasoning, delta),
                pending_reasoning: Chunks.append(state.pending_reasoning, delta),
                last_reasoning_node: node_id
            }
            |> count_assistant(node_id, :a_reasoning, delta)
          else
            state
          end

        {:noreply, state}
    end
  end

  def handle_cast({:text_delta, node_id, text}, state) do
    case state.nodes[node_id] do
      nil ->
        {:noreply, state}

      node ->
        state = put_stream(state, node_id, :text, text)

        state =
          if assistant_channel?(state, node) do
            # A new llm op of the root agent = a new turn: separate turns with a blank line.
            delta = separator(state.last_text_node, node_id, state.assistant_text) <> text

            %{
              state
              | assistant_text: Chunks.append(state.assistant_text, delta),
                pending_delta: Chunks.append(state.pending_delta, delta),
                last_text_node: node_id,
                answer_rev: if(delta == "", do: state.answer_rev, else: state.answer_rev + 1)
            }
            |> count_assistant(node_id, :a_text, delta)
            |> arm_checkpoint()
          else
            state
          end

        {:noreply, state}
    end
  end

  # Spec 74 BUGS-71: see `resync_stream/2`.
  def handle_cast({:resync_stream, pid}, state) do
    # pass 77 D-ARCH-2 (step 2): it is the pending deltas that must go out before the reset;
    # a window being mounted does not wait for the database.
    state = flush(state, :async)

    case state.assistant_message do
      %{id: message_id} ->
        text = Chunks.to_string(state.assistant_text)
        reasoning = Chunks.to_string(state.assistant_reasoning)
        if text != "", do: send(pid, {:assistant_reset, message_id, text})
        if reasoning != "", do: send(pid, {:reasoning_reset, message_id, reasoning})

      _none ->
        :ok
    end

    # pass 87 N7: PubSub has no replay, so a window that opened the conversation after a question
    # was raised never saw `{:question, ...}`. It gets the questions still waiting, under their own
    # tag: the receiver adopts one only while it holds none, so an interview in progress keeps its
    # place and its partial answers.
    Enum.each(state.questions, fn {node_id, %{questions: questions}} ->
      send(pid, {:question_pending, state.run.id, node_id, questions})
    end)

    {:noreply, state}
  end

  def handle_cast({:set_label, label}, state) do
    {:noreply, %{state | run: %{state.run | label: label}}}
  end

  def handle_cast({:text_reset, node_id}, state) do
    stream = Map.get(state.stream, node_id, %{})
    dropped = Map.get(stream, :a_text, 0)

    state = %{
      state
      | stream: Map.put(state.stream, node_id, reset_stream_channel(stream, :text)),
        # Whatever is left at the tail belongs to an earlier operation, so the
        # retry starts its own paragraph again.
        last_text_node: previous_marker(state.last_text_node, node_id)
    }

    state = put_node(state, node_id, %{detail: "retrying…"})

    assistant_text = Chunks.to_string(state.assistant_text)

    # pass 77 D-BUG-11: `dropped` is a byte count and every delta was appended
    # verbatim, so the byte suffix is exact — a grapheme split across two
    # deltas (a combining mark, a ZWJ sequence) no longer eats earlier text.
    kept =
      if dropped > 0,
        do: binary_part(assistant_text, 0, max(byte_size(assistant_text) - dropped, 0)),
        else: assistant_text

    if state.assistant_message do
      Events.broadcast(
        state.conversation.id,
        {:assistant_reset, state.assistant_message.id, kept}
      )
    end

    {:noreply,
     arm_checkpoint(%{
       state
       | assistant_text: Chunks.new(kept),
         pending_delta: Chunks.new(),
         answer_rev: state.answer_rev + 1
     })}
  end

  def handle_cast({:reasoning_reset, node_id}, state) do
    stream = Map.get(state.stream, node_id, new_stream())
    dropped = Map.get(stream, :a_reasoning, 0)

    state = %{
      state
      | stream: Map.put(state.stream, node_id, reset_stream_channel(stream, :reasoning)),
        last_reasoning_node: previous_marker(state.last_reasoning_node, node_id)
    }

    reasoning = Chunks.to_string(state.assistant_reasoning)

    kept =
      if dropped > 0,
        do: binary_part(reasoning, 0, max(byte_size(reasoning) - dropped, 0)),
        else: reasoning

    if state.assistant_message do
      Events.broadcast(
        state.conversation.id,
        {:reasoning_reset, state.assistant_message.id, kept}
      )
    end

    {:noreply,
     %{
       state
       | assistant_reasoning: Chunks.new(kept),
         pending_reasoning: Chunks.new()
     }}
  end

  def handle_cast({:resolve_approval, node_id, decision}, state) do
    case Map.pop(state.approvals, node_id) do
      {nil, _} ->
        {:noreply, state}

      {%{from: from, permission: permission} = approval, approvals} ->
        # pass 72 F1: a read-only approval is answered once. "Always" and a
        # family pill (a stale card, a crafted event) approve this call only.
        # pass 72 F10: so is a call a permission rule asks about (`:rule`).
        decision =
          case {Map.get(approval, :mode), Map.get(approval, :safety), decision} do
            {"read_only", _safety, :always} -> :approve
            {"read_only", _safety, {:always_prefix, _}} -> :approve
            {_mode, :rule, :always} -> :approve
            {_mode, _safety, decision} -> decision
          end

        {reply, state} =
          case decision do
            :approve ->
              {:approved, state}

            :deny ->
              {:denied, state}

            # spec 66 T21: deny *and* stop, for "no, and stop trying" — a plain
            # Deny still lets the agent pick something else, which is often what
            # the user means.
            :deny_stop ->
              {:denied, state}

            # spec 67 T11 (B22): the class pill is keyed by the tool as well as
            # the permission. "Always allow" on a `run_command` used to put
            # `:execute` in the set — and `:execute` is also every writing MCP
            # tool and `workflow_run`, so one yes to one shell command approved
            # a class of calls the user was never shown.
            :always ->
              {:approved,
               %{state | always: MapSet.put(state.always, always_key(state, node_id, permission))}}

            # spec 66 T5: one command family, remembered on the project. A
            # dangerous command is approved this once and never remembered.
            # spec 67 T11 (B9): the family is the one the *server* computed for
            # this node (`approval_prefix`, written when the approval was
            # raised), never the one the browser sent back. A stale card or a
            # crafted event used to remember any family it liked, on the
            # project, for every later run.
            {:always_prefix, _client_prefix} ->
              prefix = node_prefix(state, node_id)

              if Map.get(approval, :safety) in [:dangerous, :rule] or prefix in [nil, ""] do
                {:approved, state}
              else
                {:approved, remember_prefix(state, prefix)}
              end
          end

        GenServer.reply(from, reply)

        # A stop can settle the call before that says itself that it was refused.
        refused = if reply == :denied, do: %{error: "denied by user"}, else: %{}

        state =
          %{state | approvals: approvals}
          |> put_node(
            node_id,
            Map.merge(refused, %{
              status: "running",
              detail: nil,
              approval_prefix: nil,
              approval_mode: nil
            })
          )

        SwarmCode.Domain.Engine.Questions.delete(state.run.id, node_id)

        if decision == :deny_stop, do: stop_after_deny(state), else: {:noreply, state}
    end
  end

  def handle_cast({:answer, node_id, answers}, state) do
    case Map.pop(state.questions, node_id) do
      {nil, _} ->
        {:noreply, state}

      {%{from: from, timer: timer}, questions} ->
        cancel_timer(timer)
        GenServer.reply(from, {:ok, answers})

        state =
          %{state | questions: questions}
          |> put_node(node_id, %{status: "running", detail: nil})

        SwarmCode.Domain.Engine.Questions.delete(state.run.id, node_id)
        Events.broadcast(state.conversation.id, {:question_cleared, state.run.id, node_id})
        # pass 77 D-ARCH-2 (step 2): an answer must not wait for a contended writer lock.
        {:noreply, flush(state, :async)}
    end
  end

  # Spec 51 §5.6
  def handle_cast({:consensus_verdict, stage, verdict}, state),
    do:
      {:noreply, %{state | consensus_verdicts: Map.put(state.consensus_verdicts, stage, verdict)}}

  # Spec 51 §5.8: the round's outcome lives on the run row from the moment it
  # is produced — the prune may null the judge's text later, the card still
  # reads the verdict. No migration: `runs.consensus_config` is a map column.
  # pass 78 fix R3: not written while a stop is under way (it is a run-row write in this process).
  def handle_cast({:consensus_round_done, _entry}, %{stopping: true} = state),
    do: {:noreply, state}

  def handle_cast({:consensus_round_done, entry}, state) do
    config = state.run.consensus_config || %{}
    rounds = List.wrap(config["rounds_done"]) ++ [entry]
    {:noreply, update_run(state, %{consensus_config: Map.put(config, "rounds_done", rounds)})}
  end

  # pass 78 ENG-01: `stop_async/2`.
  def handle_cast({:stop, opts}, %{stopping: true} = state),
    do: {:noreply, stop_opts(state, opts)}

  def handle_cast({:stop, opts}, state) do
    state = state |> stop_opts(opts) |> stop_producers()
    {:noreply, state, {:continue, :finish_stop}}
  end

  # pass 78 ENG-01: once a stop has won, a late finish of the program does not overrule it (nor
  # re-enter a flush join while the stop waits for its batch).
  def handle_cast({:research_finished, _status, _attrs}, %{stopping: true} = state),
    do: {:noreply, state}

  def handle_cast({:research_finished, status, attrs}, state) do
    {:stop, :normal, finish_research(state, status, attrs)}
  end

  def handle_cast({:workflow_finished, _status, _attrs}, %{stopping: true} = state),
    do: {:noreply, state}

  def handle_cast({:workflow_finished, status, attrs}, state) do
    {:stop, :normal, finish_workflow(state, status, attrs)}
  end

  # Spec 43 §1.2 (B1): an agent the user just stopped may still get its last
  # cast in; a settled node keeps what the stop wrote.
  def handle_cast({:agent_finished, node_id, result}, state) do
    if live_node?(state, node_id),
      do: begin_agent_completion(state, node_id, result),
      else: {:noreply, state}
  end

  @impl true
  # pass 77 D-ARCH-2 (step 2): the two periodic writers (the 100 ms flush timer and the answer
  # checkpoint) hand their database write to the one in-flight task and go on serving calls; the
  # broadcasts of `flush/2` go out at once.
  def handle_info(:flush, state), do: {:noreply, flush(%{state | flush_ref: nil}, :async)}

  def handle_info({:answer_checkpoint, tag}, %{checkpoint_ref: tag} = state) do
    state = flush(%{state | checkpoint_ref: nil, checkpoint_timer: nil}, :async)
    {:noreply, if(answer_unsaved?(state), do: arm_checkpoint(state), else: state)}
  end

  # The in-flight batch landed (or its task died): acknowledge exactly what it sent.
  def handle_info({ref, result}, %{flush_task: %{task: %Task{ref: ref}} = flight} = state)
      when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    state = apply_flush_result(%{state | flush_task: nil}, flight.plan, result, :task)
    after_flush_landed(state, ref)
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{flush_task: %{task: %Task{ref: ref}} = flight} = state
      ) do
    result = {:raised, {:exit, reason}}
    state = apply_flush_result(%{state | flush_task: nil}, flight.plan, result, :task)
    after_flush_landed(state, ref)
  end

  def handle_info({:answer_checkpoint, _stale}, state), do: {:noreply, state}

  # spec 72 R6: a wait_for_message waiter's own deadline.
  def handle_info({:message_wait_timeout, ref}, state) do
    case Enum.split_with(state.message_waiters, &(&1.ref == ref)) do
      {[waiter], rest} ->
        release_waiter(waiter)
        GenServer.reply(waiter.from, {:error, :timeout})
        {:noreply, %{state | message_waiters: rest}}

      {[], _all} ->
        {:noreply, state}
    end
  end

  # pass 78 ENG-01: a retry timer armed before a stop that now waits for its flush batch is stale;
  # the batch's landing continues the stop (`after_flush_landed/2`).
  def handle_info(:finish_retry, %{finish_pending: %{flush_ref: ref}} = state)
      when is_reference(ref),
      do: {:noreply, state}

  # spec 55 T8 (55a A2): the bounded retry of a busy terminal write.
  def handle_info(:finish_retry, %{finish_pending: %{status: s, result: r} = fp} = state),
    do: finish_run(state, s, r, Map.get(fp, :error_kind)) |> stop_or_retry()

  def handle_info(:finish_retry, state), do: {:noreply, state}

  def handle_info({ref, {:isolated, generation, node_id, result}}, state)
      when is_reference(ref) do
    case Map.get(state.pending_isolation, node_id) do
      %{task: %Task{ref: ^ref}} ->
        Process.demonitor(ref, [:flush])
        state = %{state | pending_isolation: Map.delete(state.pending_isolation, node_id)}

        if generation == state.isolation_generation and live_node?(state, node_id) do
          {:noreply, apply_isolation(state, node_id, result)}
        else
          {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  # spec 73 T56: the background agent's clock ran out — the same stop the
  # foreground watchdog asks for (spec 72 B7), and the parent hears of it.
  def handle_info({:background_timeout, node_id}, state) do
    case state.agents[node_id] do
      %{result: nil} -> {:noreply, stop_subtree(state, node_id, "spawn_timeout", "timed out")}
      _settled -> {:noreply, state}
    end
  end

  # pass76 fix-m1-agent-waits (M1-R3-005): one slice of the background clock.
  # A slice during which the worker or a descendant waits for the user is not
  # charged; the budget left rides on the agent entry until it is spent.
  def handle_info({:background_tick, node_id}, state) do
    case state.agents[node_id] do
      %{result: nil, background_remaining_ms: remaining} = agent when is_integer(remaining) ->
        left =
          if clock_held?(state, node_id),
            do: remaining,
            else: remaining - min(@background_slice_ms, remaining)

        if left > 0 do
          timer = arm_background_slice(node_id, left)

          {:noreply,
           put_agent(state, node_id, %{
             agent
             | background_timer: timer,
               background_remaining_ms: left
           })}
        else
          handle_info({:background_timeout, node_id}, state)
        end

      _settled_or_unarmed ->
        {:noreply, state}
    end
  end

  # spec 73 T8, spec 74 UI-SPEED-13
  def handle_info(
        {ref, {:prepared, generation, context, hook}},
        %{pending_prepare: %{task: %Task{ref: ref}}} = state
      )
      when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    state = %{state | pending_prepare: nil}

    if generation == state.isolation_generation and live_node?(state, state.root_node_id),
      do: {:noreply, start_root_after_prepare(state, context, hook)},
      else: {:noreply, state}
  end

  def handle_info({ref, {:finalized, generation, node_id, result}}, state)
      when is_reference(ref) do
    case Map.get(state.pending_finalization, node_id) do
      %{task: %Task{ref: ^ref}, original: original} ->
        Process.demonitor(ref, [:flush])

        state = %{
          state
          | pending_finalization: Map.delete(state.pending_finalization, node_id)
        }

        if generation == state.finalization_generation and live_node?(state, node_id) do
          {state, completed} = finalized_result(state, node_id, original, result)
          complete_agent(state, node_id, completed)
        else
          {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  # pass76 eng-no-expiry: approvals never expire; a stray message from an
  # older timer changes nothing.
  def handle_info({:approval_timeout, _node_id}, state), do: {:noreply, state}

  def handle_info({:question_timeout, node_id}, state) do
    case Map.pop(state.questions, node_id) do
      {nil, _} ->
        {:noreply, state}

      # Spec 51 §5.4: a question asked with `timeout: :infinity` has no clock;
      # a stray timeout message for it changes nothing.
      {%{timer: nil}, _} ->
        {:noreply, state}

      {%{from: from}, questions} ->
        GenServer.reply(from, {:error, "no answer"})
        SwarmCode.Domain.Engine.Questions.delete(state.run.id, node_id)
        Events.broadcast(state.conversation.id, {:question_cleared, state.run.id, node_id})
        {:noreply, %{state | questions: questions}}
    end
  end

  # Spec 33 §2: every terminal path in the Runner casts `workflow_finished`
  # first, and that cast stops *this* process — so a DOWN that gets here at all
  # means the program is gone with nothing reported, whatever its exit reason.
  # A `:normal` loss used to just clear the ref: the run stayed `running` with
  # no runner, unresumable and unstoppable until the app restarted.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{runner_ref: ref} = state) do
    message =
      if reason in [:normal, :shutdown] do
        "the workflow runner stopped before reporting a result"
      else
        "the workflow runner crashed: " <>
          (reason |> inspect() |> SwarmCode.Domain.LLM.HTTP.redact() |> String.slice(0, 200))
      end

    state = %{state | runner: nil, runner_ref: nil}
    {:stop, :normal, finish_workflow(state, "failed", %{pause_message: message})}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Enum.split_with(state.message_waiters, &(&1.mon == ref)) do
      {[waiter], rest} ->
        Process.cancel_timer(waiter.timer)
        {:noreply, %{state | message_waiters: rest}}

      {[], _all} ->
        handle_task_down(ref, reason, state)
    end
  end

  # Spec 51 §4.3: an exit signal from anything but the parent (which GenServer
  # answers itself) still ends the run — through `terminate/2`, which writes the
  # row — instead of being swallowed as a message.
  def handle_info({:EXIT, _from, reason}, state) when reason != :normal,
    do: {:stop, reason, state}

  def handle_info(_other, state), do: {:noreply, state}

  # The state holds the run's nodes and the answer so far, a message the text of a stream.
  @impl true
  def format_status(status), do: CrashReport.format_status(status, [:root_node_id])

  defp handle_task_down(ref, reason, state) do
    case pending_task(state.pending_isolation, ref) do
      {node_id, %{generation: generation}} ->
        state = %{state | pending_isolation: Map.delete(state.pending_isolation, node_id)}

        if generation == state.isolation_generation and live_node?(state, node_id) do
          {:noreply, apply_isolation(state, node_id, {:error, task_reason(reason)})}
        else
          {:noreply, state}
        end

      nil ->
        handle_non_isolation_down(ref, reason, state)
    end
  end

  # spec 73 T8: a crashed prepare task never blocks the turn. spec 74
  # UI-SPEED-13: without its context the root cannot start — the run fails
  # with the reason on its card, never hangs.
  defp handle_non_isolation_down(
         ref,
         reason,
         %{pending_prepare: %{task: %Task{ref: ref}, generation: generation}} = state
       ) do
    state = %{state | pending_prepare: nil}

    if generation == state.isolation_generation and live_node?(state, state.root_node_id),
      do: {:noreply, start_root_after_prepare(state, {:error, task_reason(reason)}, :ok)},
      else: {:noreply, state}
  end

  defp handle_non_isolation_down(ref, reason, state) do
    case pending_task(state.pending_finalization, ref) do
      {node_id, %{generation: generation, original: original}} ->
        state = %{
          state
          | pending_finalization: Map.delete(state.pending_finalization, node_id)
        }

        if generation == state.finalization_generation and live_node?(state, node_id) do
          {state, completed} =
            finalized_result(state, node_id, original, {:error, task_reason(reason)})

          complete_agent(state, node_id, completed)
        else
          {:noreply, state}
        end

      nil ->
        handle_agent_down(ref, reason, state)
    end
  end

  defp handle_agent_down(ref, reason, state) do
    case Enum.find(state.agents, fn {_id, agent} -> agent.ref == ref end) do
      nil ->
        {:noreply, state}

      {node_id, _agent} ->
        node = state.nodes[node_id]

        if node == nil or node.status in @finished do
          {:noreply, state}
        else
          # Spec 51 §6.9: an exit reason carries the agent's state, and that
          # state carries the provider row — redact before it reaches the node.
          reason_text =
            reason |> inspect() |> SwarmCode.Domain.LLM.HTTP.redact() |> String.slice(0, 200)

          msg = "agent crashed: " <> reason_text

          # spec 74 ARCHITECTURE-7: the completion path's transition — a
          # crashed background agent used to leave its parent uninformed, its
          # `background_agents` entry and 30-minute timer alive, and its
          # monitor ref set.
          state =
            state
            |> crash_cleanup(node_id)
            |> settle_agent(
              node_id,
              %{
                status: "failed",
                progress: 100,
                error: msg,
                detail: msg,
                # spec 67 T30 (G42): a crashed agent is SwarmCode's own fault.
                error_kind: "bug",
                finished_at: now()
              },
              {:error, "Agent #{node.name || "agent"} crashed: " <> reason_text}
            )
            # spec 74 BUGS-59
            |> then(&%{&1 | baselines: Map.delete(&1.baselines, node_id)})

          if node_id == state.root_node_id do
            crash_msg =
              if state.run.kind == "chat",
                do: "The assistant process crashed: " <> reason_text,
                else: reason_text

            finish_run(state, "failed", {:error, crash_msg}, :bug) |> stop_or_retry()
          else
            {:noreply, state}
          end
        end
    end
  end

  # ------------------------------------------------------------------ nodes

  defp do_register_node(state, attrs) do
    position = state.position + 1

    defaults = %{
      id: Ecto.UUID.generate(),
      run_id: state.run.id,
      status: "running",
      started_at: now(),
      position: position,
      title: "",
      depth: 0
    }

    node = struct(Node, Map.merge(defaults, normalize(attrs)))

    # Spec 54 §1.1 (54a A1): the INSERT stays synchronous — `child_nodes/2`, the
    # Inspector and the message/run pairing read the row — but it can no longer
    # kill the run's sole state owner. A busy database is retried, and if it is
    # still busy the id waits in `uninserted` for the next flush's transaction.
    state =
      case Conversations.with_busy_retry(fn -> Conversations.insert_node(node_attrs(node)) end) do
        {:ok, _} ->
          state

        {:error, :database_busy} ->
          state = warn_busy(state, "insert node #{node.id}")
          %{state | uninserted: MapSet.put(state.uninserted, node.id)}

        # spec 67 T12 (B15): treated like a busy database. The node was put in
        # `state.nodes`, broadcast and returned `{:ok, node}` whatever happened
        # here, so a refused INSERT used to be a log line and then a row that
        # every later flush could not update ("node <id> is not in the table")
        # and that vanished on the next remount. The id waits in `uninserted`
        # and the flush's transaction tries the INSERT again.
        {:error, %Ecto.Changeset{} = cs} ->
          Logger.error("swarm_code db write failed: #{inspect(cs.errors)}")
          %{state | uninserted: MapSet.put(state.uninserted, node.id)}
      end

    # Spec 51 §2.3: prepend — the only reader (`subtree/2`) is order-insensitive.
    children = Map.update(state.children, node.parent_id, [node.id], &[node.id | &1])

    state =
      %{
        state
        | nodes: Map.put(state.nodes, node.id, node),
          children: children,
          position: position
      }
      |> mark_dirty(node.id)

    {node, state}
  end

  # `normalized?: true` — the caller already cut `detail` to one line of
  # `@detail_chars` (the streaming path, spec 43 §1.1); running `normalize/1`
  # again was a second unicode regex pass per token.
  defp put_node(state, node_id, attrs, opts \\ []) do
    case state.nodes[node_id] do
      nil ->
        state

      node ->
        attrs = if opts[:normalized?], do: Map.new(attrs), else: normalize(attrs)

        # spec 74 EFFICIENCY-36: an attribute that already holds its value is
        # no change — the per-turn `%{turn: n, max_turns: m}` used to mark
        # `max_turns` dirty every turn, and a column outside `Node.patch_cols/0`
        # shipped the whole agent struct (its prompt included) as an upsert.
        case Map.reject(attrs, fn {k, v} -> Map.get(node, k) == v end) do
          attrs when attrs == %{} -> state
          attrs -> put_changed(state, node_id, node, attrs)
        end
    end
  end

  defp put_changed(state, node_id, node, attrs) do
    new = struct(node, attrs)

    persist? =
      new.status != node.status or Map.has_key?(attrs, :finished_at) or
        Enum.any?([:tokens_in, :tokens_out, :cost_usd], &Map.has_key?(attrs, &1)) or
        Map.has_key?(attrs, :result) or
        Map.has_key?(attrs, :turn) or Map.has_key?(attrs, :branch) or
        Map.has_key?(attrs, :changes_stat) or Map.has_key?(attrs, :integrated) or
        Map.has_key?(attrs, :effort)

    # Spec 51 §2.5: register was the one full INSERT; everything after is
    # an UPDATE of the changed persisted columns — an agent's 20 KB prompt
    # is never rewritten on a status, turn or token change. A change that
    # did not trigger a write waits in `unsaved` for the next one that does.
    #
    # Spec 54 §1.1 (54a A1): and the write itself no longer happens here.
    # One autocommit UPDATE per node change was 322 write statements per
    # second under eight lanes, each its own acquisition of SQLite's single
    # writer lock — 7 ms for a 0.3 ms statement, and past `busy_timeout` a
    # raise that took the whole swarm down with the RunServer. The columns
    # accumulate in `unsaved`; `flush_writes/1` writes every node that has a
    # triggering change waiting in one IMMEDIATE transaction, 100 ms later
    # at the latest. What the UI shows comes from PubSub, not the row.
    # The *values* are captured here, not read back at flush time: a
    # finished op's `result` is replaced by its light projection a few lines
    # below, and the row must keep the whole text (spec 51 §2.2).
    changed = Map.new(attrs, fn {k, _} -> {k, Map.get(new, k)} end) |> Map.take(@persisted)
    pending = Map.merge(Map.get(state.unsaved, node_id, %{}), changed)

    state =
      cond do
        pending == %{} ->
          state

        persist? ->
          %{
            state
            | unsaved: Map.put(state.unsaved, node_id, pending),
              persist_pending: MapSet.put(state.persist_pending, node_id)
          }

        true ->
          %{state | unsaved: Map.put(state.unsaved, node_id, pending)}
      end

    # Spec 51 §2.2: once a tool op is finished its full text lives in the
    # row (written just above); the state, the flush and every LiveView
    # keep the light shape (§1.10). The persisted fields of a finished op
    # never change again (mark_stopped/2 skips @finished), so the light
    # struct is never written back.
    {new, state} =
      if new.kind == "op" and new.status in @finished do
        light = Node.light(new)
        {light, keep_owed_insert(state, node_id, new, light)}
      else
        {new, state}
      end

    state = %{state | nodes: Map.put(state.nodes, node_id, new)}

    # Spec 43 §1.4: a finished op's preview buffer has nothing left to feed.
    state =
      if new.kind == "op" and new.status in @finished and
           Map.has_key?(state.stream, node_id),
         do: %{state | stream: Map.delete(state.stream, node_id)},
         else: state

    state =
      if new.kind == "agent" and
           Enum.any?([:tokens_in, :tokens_out, :cost_usd], &Map.has_key?(attrs, &1)),
         do: bump_totals(state, node_id, new),
         else: state

    mark_dirty(state, node_id, MapSet.new(Map.keys(attrs)))
  end

  # pass 78 ENG-V1: an op whose INSERT is still owed is written from `nodes` merged with
  # `unsaved` (`Nodes.pending_writes/1`). What the light projection cuts away (the register's
  # `input`, a long `result`) stays in `unsaved` until that INSERT is acknowledged, or the
  # replayed row would carry nil (or the cut text) over what the table holds or should hold.
  defp keep_owed_insert(state, node_id, full, light) do
    kept =
      if MapSet.member?(state.uninserted, node_id),
        do:
          for(
            k <- [:input, :result],
            Map.get(full, k) != Map.get(light, k),
            into: %{},
            do: {k, Map.get(full, k)}
          ),
        else: %{}

    if kept == %{},
      do: state,
      else: %{state | unsaved: Map.update(state.unsaved, node_id, kept, &Map.merge(&1, kept))}
  end

  defp progress_only?(attrs) when is_map(attrs) and map_size(attrs) > 0,
    do: Enum.all?(Map.keys(attrs), &(&1 in [:progress, :detail]))

  defp progress_only?(_attrs), do: false

  defp normalize(attrs) do
    attrs = Map.new(attrs)

    # spec 66 T3: an approval keeps 2 000 characters and its line breaks — the
    # card renders it in a `<pre>`; every other detail is the 160-character
    # one-liner the collapsed rows have always shown.
    approval? = attrs[:status] == "awaiting_approval"
    chars = if approval?, do: @approval_detail_chars, else: @detail_chars
    scan = if approval?, do: 4 * @approval_detail_chars, else: @detail_scan_bytes

    attrs =
      if is_binary(attrs[:detail]),
        do:
          Map.put(
            attrs,
            :detail,
            attrs[:detail]
            |> head(scan)
            |> then(&if approval?, do: &1, else: one_line(&1))
            |> String.slice(0, chars)
            |> :binary.copy()
          ),
        else: attrs

    # `prompt` and `error` get the same 20 000-char cap `Node.changeset/2`
    # applies at the database (spec 51 §2.1).
    attrs
    |> cap(:result)
    |> cap(:prompt)
    |> cap(:error)
  end

  defp cap(attrs, key) do
    case attrs do
      %{^key => text} when is_binary(text) ->
        Map.put(attrs, key, own(String.slice(text, 0, 20_000), text))

      _ ->
        attrs
    end
  end

  # Spec 51 §2.1: a slice of a 100 KB tool output is a sub-binary that keeps the
  # 100 KB alive for the run's life and in every LiveView that holds the node;
  # copy when the slice is shorter than its parent — or when the text handed in
  # is itself a slice of something bigger (`referenced_byte_size/1` knows).
  defp own(slice, parent) when byte_size(slice) < byte_size(parent), do: :binary.copy(slice)

  defp own(slice, _parent) do
    if :binary.referenced_byte_size(slice) > byte_size(slice),
      do: :binary.copy(slice),
      else: slice
  end

  defp head(text, bytes) when byte_size(text) <= bytes, do: text

  defp head(text, bytes) do
    valid_head(binary_part(text, 0, bytes), 0)
  end

  defp valid_head(text, dropped) when dropped <= 3 do
    if String.valid?(text) do
      text
    else
      valid_head(binary_part(text, 0, byte_size(text) - 1), dropped + 1)
    end
  end

  # A grapheme split by the cut costs at most three bytes. Anything still
  # invalid after that is invalid *inside* the head — binary or latin-1 command
  # output — and must not take the run's state owner down with it: keep only the
  # valid prefix, which is what a preview wants anyway.
  defp valid_head(text, _dropped), do: valid_prefix(text, "")

  defp valid_prefix(<<>>, acc), do: acc

  defp valid_prefix(<<codepoint::utf8, rest::binary>>, acc),
    do: valid_prefix(rest, acc <> <<codepoint::utf8>>)

  defp valid_prefix(<<_byte, rest::binary>>, acc), do: valid_prefix(rest, acc)

  # Spec 51 §2.4: a byte walk that collapses runs of ASCII whitespace into one
  # space — the unicode regex it replaces cost ~85 µs per 800 chars and ran on
  # every streamed delta; this runs once per flush on ≤ 1 280 bytes.
  defp one_line(text), do: collapse_ws(text, <<>>, false)

  defp collapse_ws(<<>>, acc, _ws?), do: acc

  defp collapse_ws(<<c, rest::binary>>, acc, ws?) when c in [?\s, ?\t, ?\n, ?\r, ?\f, ?\v] do
    if ws?,
      do: collapse_ws(rest, acc, true),
      else: collapse_ws(rest, <<acc::binary, ?\s>>, true)
  end

  defp collapse_ws(<<c, rest::binary>>, acc, _ws?),
    do: collapse_ws(rest, <<acc::binary, c>>, false)

  defp last_chars(text, n) do
    if String.length(text) > n, do: String.slice(text, -n, n), else: text
  end

  # Live preview of an llm op: its answer text if it has any, otherwise its
  # reasoning. Both are accumulated per node so one never appends to the other.
  #
  # Spec 51 §2.4: O(1) per delta — a byte-bounded tail, no grapheme walk, no
  # regex. The one-line `detail` is derived once per flush from the dirty
  # entries (`flush_previews/1`).
  defp put_stream(state, node_id, key, text) do
    current = Map.get(state.stream, node_id, new_stream())

    current =
      current
      |> Map.put(key, tail_bytes(Map.fetch!(current, key) <> text, @stream_tail_bytes))
      |> Map.put(:dirty?, true)

    state = %{state | stream: Map.put(state.stream, node_id, current)}

    # A first delta after a retry means the transport is healthy again.
    state =
      if match?(%{status: "retrying"}, state.nodes[node_id]),
        do: put_node(state, node_id, %{status: "running"}, normalized?: true),
        else: state

    # `flush_previews/1` turns the accumulated stream into `detail` at the top
    # of the next flush — that, and nothing else, is what this tick changes.
    mark_dirty(state, node_id, MapSet.new([:detail]))
  end

  defp tail_bytes(bin, n) when byte_size(bin) <= n, do: bin
  defp tail_bytes(bin, n), do: binary_part(bin, byte_size(bin) - n, n)

  # Spec 51 §2.4: the preview of every stream that changed since the last
  # flush, written straight into `state.nodes` — `detail` is not a persist
  # trigger, and the node is already dirty from `put_stream/4`. An empty
  # preview (both channels reset by a retry) leaves the "retrying…" detail alone.
  defp flush_previews(state) do
    Enum.reduce(state.stream, state, fn
      {node_id, %{dirty?: true} = entry}, acc ->
        preview = if entry.text != "", do: entry.text, else: entry.reasoning
        acc = %{acc | stream: Map.put(acc.stream, node_id, %{entry | dirty?: false})}

        case acc.nodes[node_id] do
          node when preview != "" and node != nil ->
            detail =
              preview
              |> tail_bytes(@detail_scan_bytes)
              |> drop_partial_lead()
              |> one_line()
              |> tail_bytes(4 * @detail_chars)
              |> drop_partial_lead()
              |> last_chars(@detail_chars)
              |> :binary.copy()

            %{acc | nodes: Map.put(acc.nodes, node_id, %{node | detail: detail})}

          _ ->
            acc
        end

      _entry, acc ->
        acc
    end)
  end

  # A byte tail can start inside a grapheme: drop up to three continuation bytes.
  defp drop_partial_lead(<<b, rest::binary>>) when b in 0x80..0xBF, do: drop_partial_lead(rest)
  defp drop_partial_lead(bin), do: bin

  # `text`/`reasoning` are the node's own preview; `a_text`/`a_reasoning` count
  # (in bytes, pass 77 D-BUG-11) what this node contributed to the *assistant*
  # message, separators included, so a retry takes back exactly what it put
  # there (spec 30 §5). `dirty?` says
  # the preview has to be derived again at the next flush (spec 51 §2.4).
  defp new_stream, do: %{text: "", reasoning: "", a_text: 0, a_reasoning: 0, dirty?: false}

  defp reset_stream_channel(stream, :text),
    do: Map.merge(new_stream(), stream) |> Map.merge(%{text: "", a_text: 0, dirty?: true})

  defp reset_stream_channel(stream, :reasoning),
    do:
      Map.merge(new_stream(), stream) |> Map.merge(%{reasoning: "", a_reasoning: 0, dirty?: true})

  # Only the root agent of a chat run writes the assistant message.
  defp assistant_channel?(state, node),
    do: state.run.kind == "chat" and node.parent_id == state.root_node_id

  defp separator(last, node_id, chunks) do
    if last not in [nil, node_id] and not Chunks.empty?(chunks), do: "\n\n", else: ""
  end

  defp count_assistant(state, node_id, key, delta) do
    stream = Map.get(state.stream, node_id, new_stream())
    stream = Map.update(stream, key, byte_size(delta), &(&1 + byte_size(delta)))
    %{state | stream: Map.put(state.stream, node_id, stream)}
  end

  # After a reset this node owns nothing at the tail any more; `:previous` says
  # "someone else does", which is what makes the retry re-open a paragraph.
  defp previous_marker(nil, _node_id), do: nil
  defp previous_marker(_marker, _node_id), do: :previous

  defp bump_totals(state, node_id, node) do
    {old_in, old_out, old_cost} = Map.get(state.totals, node_id, {0, 0, nil})
    new_in = node.tokens_in || 0
    new_out = node.tokens_out || 0
    new_cost = node.cost_usd
    totals = Map.put(state.totals, node_id, {new_in, new_out, new_cost})

    tokens_in = state.tokens_in - old_in + new_in
    tokens_out = state.tokens_out - old_out + new_out

    cost_usd =
      cond do
        new_cost == old_cost ->
          state.totals_cost

        is_nil(old_cost) ->
          Pricing.add(state.totals_cost, new_cost)

        true ->
          Enum.reduce(totals, nil, fn {_id, {_input, _output, cost}}, total_cost ->
            Pricing.add(total_cost, cost)
          end)
      end

    run = struct(state.run, %{tokens_in: tokens_in, tokens_out: tokens_out, cost_usd: cost_usd})
    # spec 74 EFFICIENCY-4: a token bump is not a run change. Persistence is
    # unaffected — `pending_totals/1` compares against `totals_written`.
    %{
      state
      | totals: totals,
        tokens_in: tokens_in,
        tokens_out: tokens_out,
        totals_cost: cost_usd,
        run: run,
        totals_dirty: true
    }
  end

  # spec 74 EFFICIENCY-4: the payload of `{:run_totals, run_id, totals}`.
  defp totals_payload(run),
    do: %{tokens_in: run.tokens_in || 0, tokens_out: run.tokens_out || 0, cost_usd: run.cost_usd}

  # Spec 54 §2.1: `cols` is what changed — `:all` (a register, or anything the
  # patch shape cannot carry) or the attribute keys of this change. They
  # accumulate until the flush that ships them.
  defp mark_dirty(state, node_id, cols \\ :all) do
    state = %{
      state
      | dirty: MapSet.put(state.dirty, node_id),
        dirty_cols: Map.update(state.dirty_cols, node_id, cols, &merge_cols(&1, cols))
    }

    if state.flush_ref == nil,
      do: %{state | flush_ref: Process.send_after(self(), :flush, @flush_ms)},
      else: state
  end

  defp merge_cols(:all, _cols), do: :all
  defp merge_cols(_prev, :all), do: :all
  defp merge_cols(prev, cols), do: MapSet.union(prev, cols)

  # `:sync` (every caller but the two periodic timers) writes in this process, after joining the
  # periodic batch in flight; `:async` (pass 77 D-ARCH-2 step 2) hands the write to that one task.
  # pass 78 ENG-02: every `:sync` caller is a terminal one (a finish, `:finish_totals`), so it
  # writes even while a failure backoff is active; the backoff gates the `:async` entry only.
  defp flush(state, mode \\ :sync) do
    state = flush_previews(state)

    state =
      case mode do
        :sync -> state |> settle_flush_task() |> flush_writes()
        :async -> flush_writes_async(state)
      end

    conv_id = state.conversation.id

    # Spec 54 §2.1 (54a B1): a streaming tick changed `detail`/`progress`/
    # tokens and nothing else — it travels as a column patch. A register or a
    # finish ships the whole light node, so a subscriber that holds no copy of
    # it still gets the row. Both go out from this process, on one topic, in
    # this order, so a patch can never overtake the struct it patches.
    {upserts, patches} = split_dirty(state)
    if upserts != [], do: Events.broadcast(conv_id, {:nodes_upsert, state.run.id, upserts})
    if patches != [], do: Events.broadcast(conv_id, {:nodes_patch, state.run.id, patches})

    if not Chunks.empty?(state.pending_delta) and state.assistant_message != nil do
      Events.broadcast(
        conv_id,
        {:assistant_delta, state.assistant_message.id, Chunks.to_string(state.pending_delta)}
      )
    end

    if not Chunks.empty?(state.pending_reasoning) and state.assistant_message != nil do
      Events.broadcast(
        conv_id,
        {:reasoning_delta, state.assistant_message.id, Chunks.to_string(state.pending_reasoning)}
      )
    end

    # spec 74 EFFICIENCY-4: `{:run_updated}` carries the totals too, so it
    # alone goes out when the row changed; a token-only flush is `{:run_totals}`.
    cond do
      state.run_dirty ->
        Events.broadcast(conv_id, {:run_updated, state.run})

      state.totals_dirty ->
        Events.broadcast(conv_id, {:run_totals, state.run.id, totals_payload(state.run)})

      true ->
        :ok
    end

    state = drop_finished_text(state, upserts)

    %{
      state
      | dirty: MapSet.new(),
        dirty_cols: %{},
        pending_delta: Chunks.new(),
        pending_reasoning: Chunks.new(),
        run_dirty: false,
        totals_dirty: false
    }
  end

  # {full light nodes, {id, changed columns} pairs} for this flush.
  defp split_dirty(state) do
    {upserts, patches} =
      Enum.reduce(state.dirty, {[], []}, fn id, {ups, pats} = acc ->
        case state.nodes[id] do
          nil ->
            acc

          node ->
            cols = Map.get(state.dirty_cols, id, :all)

            cond do
              # Spec 54 §1.5: a finished op whose text this server dropped. It
              # went out whole in the flush that finished it and it never
              # changes again, so there is nothing left to say — and saying it
              # would overwrite every subscriber's copy with the stripped one.
              MapSet.member?(state.stripped, id) ->
                acc

              cols != :all and Node.patchable?(cols, node) ->
                {ups, [{id, Node.patch(node, cols)} | pats]}

              true ->
                {[node | ups], pats}
            end
        end
      end)

    {Enum.reverse(upserts), Enum.reverse(patches)}
  end

  # Spec 54 §1.5 (54a C1): a finished op's text is in the row and in every
  # subscriber's copy, and this process never reads it again — `subtree/2`,
  # `mark_stopped/2` and `cleanup_worktrees/1` read ids, statuses and the agent
  # columns only, and `get_state/1` is test-only. Dropping it after the flush
  # that broadcast it is ~70 % of an op-heavy run's server heap (a 1+6 swarm sat
  # at 690 KB, a 500-op workflow run at ≈ 2 MB). A node whose INSERT is still
  # pending keeps its text — `flush_writes/1` writes the whole struct.
  defp drop_finished_text(state, broadcast) do
    Enum.reduce(broadcast, state, fn node, acc ->
      if node.kind == "op" and node.status in @finished and
           not MapSet.member?(acc.uninserted, node.id) do
        stripped = %{node | result: nil, detail: nil, input: nil, error: nil}

        %{
          acc
          | nodes: Map.put(acc.nodes, node.id, stripped),
            stripped: MapSet.put(acc.stripped, node.id)
        }
      else
        acc
      end
    end)
  end

  # Spec 54 §1.1 (54a A1): everything this flush owes the database, in one
  # IMMEDIATE transaction — the nodes whose persisted columns moved, the rows
  # a busy database refused to insert, and the run's token totals. On
  # `{:error, :database_busy}` nothing was written and nothing is dropped: the
  # columns stay in `unsaved` and the next flush tries again. The run never dies
  # for a contended write.
  #
  # pass 78 ENG-02: only the synchronous writers (`flush(state, :sync)`, `flush_for_terminate/3`)
  # come here, and a terminal write is never skipped for the backoff. The pass76 M5-DB-002 gate
  # (an immediate caller attempts at most once per backoff interval) is `flush_writes_async/1`'s.
  defp flush_writes(state), do: state |> flush_writes_answer() |> elem(0)

  # The same write, with what the database answered (`:idle` when nothing was owed) for the one
  # caller that decides on it, `flush_for_terminate/3`.
  defp flush_writes_answer(state) do
    case prepare_flush(state) do
      {:idle, state} ->
        {state, :idle}

      {:write, state, plan} ->
        answer = write_plan(plan)
        {apply_flush_result(state, plan, answer, :inline), answer}
    end
  end

  # pass 77 D-ARCH-2 (step 2): the timer flush. The database write goes to the one owned,
  # monitored task (`flush_task`); this process keeps serving approvals, stop, mailbox calls and
  # streaming events while a contended writer lock is waited for. One batch at a time: a timer
  # that fires while it is out only broadcasts, and the result re-arms whatever moved meanwhile.
  # pass76 fix-m5-engine (M5-DB-002): while a failure series is active, a caller (the timer,
  # resync, question, answer checkpoint) attempts at most once per backoff interval. Only the
  # database write waits; the broadcasts of `flush/2` go out regardless.
  defp flush_writes_async(%{flush_task: %{}} = state), do: state

  defp flush_writes_async(%{flush_backoff: backoff, flush_next_at: next_at} = state)
       when backoff > 0 and is_integer(next_at) do
    now = System.monotonic_time(:millisecond)

    if now < next_at,
      do: rearm_flush(state, next_at - now),
      else: start_flush(state)
  end

  defp flush_writes_async(state), do: start_flush(state)

  defp start_flush(state) do
    case prepare_flush(state) do
      {:idle, state} ->
        state

      {:write, state, plan} ->
        # Only the write itself is captured: the task never sees the state, nor the
        # acknowledgment half of the plan.
        write = %{
          batch: Map.take(plan.batch, [:inserts, :updates]),
          totals: plan.totals,
          checkpoint: plan.checkpoint
        }

        task =
          Task.Supervisor.async_nolink(SwarmCode.Domain.TaskSupervisor, fn ->
            write_plan(write)
          end)

        %{state | flush_task: %{task: task, plan: write_only(plan)}}
    end
  end

  # What the acknowledgment needs, without the writes themselves (they can be large).
  defp write_only(plan), do: %{plan | batch: %{plan.batch | inserts: [], updates: []}}

  # spec 55 T12 (55a A8); pass 77 D-ARCH-2: what one flush sends is an immutable plan, built here
  # in the state owner and acknowledged by value in `apply_flush_result/4`
  # (`Nodes.ack_batch/2`), so the write can be done by another process.
  defp prepare_flush(state) do
    batch = SwarmCode.Domain.Engine.RunServer.Nodes.build_batch(state)
    %{inserts: inserts, updates: updates} = batch

    {totals, triple} =
      case pending_totals(state) do
        nil -> {nil, nil}
        {run, attrs, triple} -> {{run, attrs}, triple}
      end

    {state, checkpoint} = answer_checkpoint(state)

    if updates == [] and inserts == [] and totals == nil and checkpoint == nil do
      {:idle, state}
    else
      {:write, state,
       %{
         batch: batch,
         updates_count: length(updates),
         totals: totals,
         triple: triple,
         checkpoint: checkpoint
       }}
    end
  end

  # The database part only: no state, in this process (`:sync`) or in the flush task. A raise is
  # an answer (`{:raised, error}`), never the end of the caller.
  defp write_plan(%{batch: batch, totals: totals, checkpoint: checkpoint}) do
    opts = if checkpoint, do: [answer_checkpoint: elem(checkpoint, 0)], else: []
    Conversations.flush_run_writes(batch.inserts, batch.updates, totals, opts)
  rescue
    error -> {:raised, error}
  end

  # What the write answered, applied to the state as it is NOW. `:inline` ran in this process with
  # nothing changed in between; `:task` ran in the flush task and may find newer dirty columns
  # (which `ack_batch/2` leaves in place), a newer run row, or a retired answer checkpoint.
  defp apply_flush_result(state, plan, result, source) do
    %{batch: batch, triple: triple, checkpoint: checkpoint} = plan

    case result do
      {:ok, run, failed_inserts} ->
        state =
          cond do
            run == nil -> state
            source == :inline -> %{state | run: run, totals_written: triple}
            # The live row may have moved on (more tokens, a pause): only what was sent is noted.
            true -> %{state | totals_written: triple}
          end

        state =
          case {checkpoint, state} do
            {{{id, text}, sig, rev},
             %{assistant_message: %{id: id} = message, answer_checkpoint: current}}
            when current != :retired ->
              %{
                state
                | answer_checkpoint: {System.monotonic_time(:millisecond), sig},
                  assistant_message: %{message | content: text},
                  saved_rev: max(state.saved_rev, rev)
              }

            _none_or_replaced ->
              state
          end

        state = SwarmCode.Domain.Engine.RunServer.Nodes.ack_batch(state, batch, failed_inserts)

        # Finished ops whose INSERT was deferred during SQLite contention were skipped
        # by `drop_finished_text/2` until the INSERT landed; strip them now once broadcast.
        inserted = MapSet.difference(batch.uninserted, failed_inserts)

        state =
          if MapSet.size(inserted) > 0 do
            settled =
              for id <- inserted,
                  not MapSet.member?(state.dirty, id),
                  node = state.nodes[id],
                  node != nil,
                  do: node

            drop_finished_text(state, settled)
          else
            state
          end

        cond do
          # pass 78 ENG-02: a refused INSERT stays owed (`ack_batch/3`); like a raise, it is
          # retried on the backoff, not every 100 ms, so one bad row cannot spin the writer.
          MapSet.size(failed_inserts) > 0 ->
            back_off_flush(state)

          source == :task ->
            rearm_if_owed(%{state | flush_backoff: 0, flush_next_at: nil, flush_log_until: nil})

          true ->
            %{state | flush_backoff: 0, flush_next_at: nil, flush_log_until: nil}
        end

      {:error, :database_busy} ->
        state |> warn_busy("flush of #{plan.updates_count} node writes") |> rearm_flush()

      # spec 67 T12 (B16): `flush_ref` was nil'd before this call, so
      # returning the state unchanged left the columns in `unsaved` with
      # nothing armed to write them — on a finishing run the next writer is
      # `terminate/2`, and the run's last progress was simply lost.
      {:error, _reason} ->
        rearm_flush(state)

      # spec 55 T11 (55a A4): no write error may end the run's sole state owner.
      {:raised, error} ->
        # pass76 fix-db-flush-backoff: a persistent non-busy error (one bad node row) must not
        # re-arm every 100 ms and log every time. Back off exponentially up to a cap; log the
        # first failure and then only the attempts that run at the cap.
        {delay, now} = next_backoff(state)

        state =
          if state.flush_log_until == nil or now >= state.flush_log_until do
            Logger.error(
              "swarm_code: run #{state.run.id} flush raised #{flush_error_message(error)}; " <>
                "nodes #{Enum.join(MapSet.union(state.persist_pending, state.uninserted), ", ")} stay " <>
                "unsaved and the flush is re-armed in #{delay} ms"
            )

            %{state | flush_log_until: now + flush_backoff_cap()}
          else
            state
          end

        # pass76 db-writer-stall: re-arm the flush itself, not only the checkpoint — a raised
        # flush left the columns in `unsaved` with nothing scheduled to write them.
        back_off_flush(state, {delay, now})

      # A bounded join (terminate) gave up on the task: nothing was acknowledged, so the
      # terminal flush owes the same columns again.
      :timeout ->
        state
    end
  end

  defp next_backoff(state) do
    previous = state.flush_backoff
    delay = if previous == 0, do: @flush_ms, else: min(previous * 2, flush_backoff_cap())
    {delay, System.monotonic_time(:millisecond)}
  end

  defp back_off_flush(state), do: back_off_flush(state, next_backoff(state))

  defp back_off_flush(state, {delay, now}),
    do: rearm_flush(%{state | flush_backoff: delay, flush_next_at: now + delay}, delay)

  defp flush_error_message(error) when is_exception(error), do: Exception.message(error)

  defp flush_error_message(error),
    do: error |> inspect(limit: 20, printable_limit: 200) |> SwarmCode.Domain.LLM.HTTP.redact()

  # After an async batch landed: whatever moved while it was out is still owed, and so is a
  # checkpoint of answer text that grew (`arm_checkpoint/1` stays silent while a batch is out).
  defp rearm_if_owed(state) do
    state =
      if state.flush_ref == nil and flush_owed?(state),
        do: %{state | flush_ref: Process.send_after(self(), :flush, @flush_ms)},
        else: state

    if answer_unsaved?(state), do: arm_checkpoint(state), else: state
  end

  # Joins the in-flight periodic batch, if any, and applies its result. Every synchronous writer
  # calls this before building its own batch, so two batches can never reach SQLite out of order
  # (a column written twice, an INSERT twice); `terminate/2` calls it with the remaining
  # terminal-flush budget. A task that is not done at `timeout` is killed and the batch counts as
  # not written.
  defp settle_flush_task(state, timeout \\ :infinity) do
    case await_flush_task(state, timeout) do
      {:settled, state} ->
        state

      {:pending, ref, %{flush_task: %{task: %Task{pid: pid}, plan: plan}} = state} ->
        # A process inside a SQLite busy wait dies only when the NIF returns, so it is not
        # awaited (as in `bounded/2`).
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        apply_flush_result(%{state | flush_task: nil}, plan, :timeout, :task)
    end
  end

  # pass 78 ENG-01: waits up to `timeout` for the batch in flight and applies its result
  # (`{:settled, state}`), or leaves it running (`{:pending, task_ref, state}`).
  defp await_flush_task(%{flush_task: nil} = state, _timeout), do: {:settled, state}

  defp await_flush_task(
         %{flush_task: %{task: %Task{ref: ref, pid: pid}, plan: plan}} = state,
         timeout
       ) do
    receive do
      {^ref, reply} ->
        Process.demonitor(ref, [:flush])
        {:settled, apply_flush_result(%{state | flush_task: nil}, plan, reply, :task)}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        result = {:raised, {:exit, reason}}
        {:settled, apply_flush_result(%{state | flush_task: nil}, plan, result, :task)}
    after
      timeout -> {:pending, ref, state}
    end
  end

  # pass76 eng-answer-checkpoint: a brutal kill runs no `terminate/2`, so the
  # streamed answer is also written into the reserved assistant row, riding on
  # a flush at most once per interval and only when the text changed. The
  # first sighting of text starts the interval instead of writing. A failed
  # attempt backs off a whole interval (the sig is kept, so it is retried).
  defp answer_checkpoint(
         %{run: %{kind: kind} = run, assistant_message: %{id: id}, assistant_text: chunks} = state
       )
       when kind in ["chat", "compact"] do
    if state.answer_checkpoint == :retired or terminal?(run) do
      {state, nil}
    else
      now = System.monotonic_time(:millisecond)
      interval = checkpoint_interval()

      case state.answer_checkpoint do
        nil ->
          if Chunks.empty?(chunks),
            do: {state, nil},
            else: {%{state | answer_checkpoint: {now, nil}}, nil}

        {at, sig} when now - at >= interval ->
          text = Chunks.to_string(chunks)
          new_sig = {byte_size(text), :erlang.phash2(text)}

          # `nil` = the row still holds its launch content, the empty string.
          if new_sig == (sig || @empty_sig),
            do: {%{state | answer_checkpoint: {now, sig}, saved_rev: state.answer_rev}, nil},
            else:
              {%{state | answer_checkpoint: {now, sig}}, {{id, text}, new_sig, state.answer_rev}}

        _within_interval ->
          {state, nil}
      end
    end
  end

  defp answer_checkpoint(state), do: {state, nil}

  defp checkpoint_interval,
    do: Application.get_env(:swarm_code_daemon, :answer_checkpoint_ms, 10_000)

  # pass76 fix-m1-answer-lifecycle (M1-R3-010): changed text owes a checkpoint
  # even if nothing else ever happens (provider stall, tool/user wait, busy
  # database). Invariant (M1-R3-010 residual): while changed text is unsaved and
  # the run is not finalized, exactly one timer is armed and it is due no later
  # than the current deadline. A flush may push the deadline forward under a
  # pending timer, so a timer that fires early re-arms for the remaining time
  # (`answer_unsaved?/1`); each timer carries a tag, and a stale one is ignored.
  # pass 77 D-ARCH-2 (step 2): no timer while a periodic batch is out — its deadline may already be
  # past, and a zero-delay timer would spin until the batch lands; the landing re-arms
  # (`rearm_if_owed/1`).
  defp arm_checkpoint(%{flush_task: %{}} = state), do: state

  defp arm_checkpoint(%{run: %{kind: kind} = run} = state) when kind in ["chat", "compact"] do
    if state.assistant_message == nil or state.answer_checkpoint == :retired or terminal?(run) do
      state
    else
      now = System.monotonic_time(:millisecond)
      interval = checkpoint_interval()

      {state, deadline} =
        case state.answer_checkpoint do
          nil -> {%{state | answer_checkpoint: {now, nil}}, now + interval}
          {at, _sig} -> {state, at + interval}
        end

      # pass76 fix-m5-r2-async-flush: the flush gate would refuse an earlier wake-up and the
      # unchanged expired timestamp would rearm it at zero delay, spinning until the gate opens.
      deadline =
        case state do
          %{flush_backoff: backoff, flush_next_at: next_at}
          when backoff > 0 and is_integer(next_at) ->
            max(deadline, next_at)

          _ ->
            deadline
        end

      case state.checkpoint_timer do
        {_timer, due} when due <= deadline ->
          state

        _none_or_too_late ->
          tag = make_ref()
          timer = Process.send_after(self(), {:answer_checkpoint, tag}, max(deadline - now, 0))

          %{
            cancel_checkpoint_timer(state)
            | checkpoint_ref: tag,
              checkpoint_timer: {timer, deadline}
          }
      end
    end
  end

  defp arm_checkpoint(state), do: state

  defp cancel_checkpoint_timer(%{checkpoint_timer: {timer, _due}} = state) do
    Process.cancel_timer(timer)
    %{state | checkpoint_ref: nil, checkpoint_timer: nil}
  end

  defp cancel_checkpoint_timer(state), do: %{state | checkpoint_ref: nil}

  defp answer_unsaved?(%{run: %{kind: kind} = run, assistant_message: %{}} = state)
       when kind in ["chat", "compact"] do
    if state.answer_checkpoint == :retired or terminal?(run),
      do: false,
      else: state.answer_rev != state.saved_rev
  end

  defp answer_unsaved?(_state), do: false

  # pass76 fix-m1-answer-lifecycle (M1-R3-011): after the final write nothing may
  # checkpoint over it, not even `terminate(:normal)`'s last flush.
  defp retire_checkpoint(state),
    do: %{cancel_checkpoint_timer(state) | answer_checkpoint: :retired}

  # spec 60 T7: a busy flush re-arms itself; `mark_dirty/3` only arms on new events.
  # pass 78 ENG-02: totals alone are owed too (`flush_owed?/1`): a refused totals-only flush
  # (a label's usage, the last token tick) was otherwise never tried again.
  defp rearm_flush(state, delay \\ @flush_ms)

  defp rearm_flush(%{flush_ref: nil} = state, delay) do
    state =
      if flush_owed?(state),
        do: %{state | flush_ref: Process.send_after(self(), :flush, delay)},
        else: state

    arm_checkpoint(state)
  end

  defp rearm_flush(state, _delay), do: arm_checkpoint(state)

  defp flush_backoff_cap,
    do: Application.get_env(:swarm_code_daemon, :flush_backoff_cap_ms, 30_000)

  # `{run as the row has it, the token attrs, the triple that will be written}`
  # — or nil when the totals have not moved since the last flush.
  defp pending_totals(state) do
    triple = {state.run.tokens_in, state.run.tokens_out, state.run.cost_usd}

    if triple == state.totals_written do
      nil
    else
      attrs = %{
        tokens_in: state.run.tokens_in,
        tokens_out: state.run.tokens_out,
        cost_usd: state.run.cost_usd
      }

      persisted_run =
        case state.totals_written do
          {tokens_in, tokens_out, cost_usd} ->
            struct(state.run, tokens_in: tokens_in, tokens_out: tokens_out, cost_usd: cost_usd)

          nil ->
            struct(state.run, tokens_in: nil, tokens_out: nil, cost_usd: nil)
        end

      # spec 36 §A2: the silent write. `flush/1` broadcasts `{:run_updated, …}`
      # itself right below, so announcing from inside the write too sent every
      # open LiveView the same event twice per 100 ms token flush.
      {persisted_run, attrs, triple}
    end
  end

  # One warning per run, not one per attempt (spec 54 §1.1): under load the
  # same run retries every 100 ms and the log was the next bottleneck.
  defp warn_busy(%{busy_warned?: true} = state, _what), do: state

  defp warn_busy(state, what) do
    Logger.warning(
      "swarm_code: database busy, run #{state.run.id} kept its unsaved columns (#{what})"
    )

    %{state | busy_warned?: true}
  end

  defp node_attrs(node), do: SwarmCode.Domain.Engine.RunServer.Nodes.node_attrs(node)

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)

  # ------------------------------------------------------------------ agents

  # The conversation goal and the plan-mode instruction go into EVERY agent of the
  # conversation (assistant, lead and sub-agents).
  defp prompt_opts(state) do
    ctx = Map.get(state, :project_context) || %{}

    [
      goal: state.conversation.goal,
      mode: mode(state),
      instructions: Map.get(ctx, :instructions),
      memory: Map.get(ctx, :memory),
      skills: Map.get(ctx, :skills),
      worktrees: state.worktrees?,
      # Spec 38 §4: one mode at a time — a row that still has both flags on
      # runs as consensus, the precedence the composer shows.
      ultra: ultra?(state),
      # Spec 50 §6.1: `authoring:` used to come from
      # `conversation.authoring_workflow`, a flag only a successful
      # `workflow_save` ever cleared. A plan-mode turn after an abandoned
      # /create-workflow therefore got the authoring instructions with none of
      # the authoring tools (tools.ex:116 gates them on the run's `command`,
      # tools.ex:129 strips them again in plan mode) — "unknown tool
      # workflow_save". The command of *this run* is now the only authoring
      # switch, and `Prompts.assistant/2` already derives it from `:command`
      # and `:ultra`, so the prompt and the tool list cannot disagree again.
      command: command(state),
      consensus: Map.get(state, :consensus)
    ]
  end

  defp context_parts(state, %{role: "assistant"}) do
    ctx = Map.get(state, :project_context) || %{}

    %{
      instructions: text_bytes(Map.get(ctx, :instructions)),
      memory: text_bytes(Map.get(ctx, :memory))
    }
  end

  defp context_parts(_state, _spec), do: nil

  defp text_bytes(text) when is_binary(text), do: byte_size(text)
  defp text_bytes(_none), do: 0

  # The command the user invoked for this run (spec 12 §5).
  # Spec 54 §5 (54c H7): the names `do_start_agent_process/3` will put in the
  # request, computed here so the prompt and the tool array cannot disagree.
  defp prompt_opts(state, spec) do
    names = state |> agent_tools(spec) |> Enum.map(& &1.name) |> Enum.sort()
    Keyword.put(prompt_opts(state), :tools, names)
  end

  defp agent_tools(state, spec) do
    (Tools.for_agent(spec.role, spec.depth, state.settings.max_agent_depth, mode(state),
       project_id: state.project.id,
       command: command(state),
       ultra: ultra?(state)
     ) ++ consensus_tools(state, spec))
    # spec 72 A4: apply the agent definition's tool allow-list
    |> profile_tools(state)
    |> Tools.filter_tools(Map.get(spec, :tool_allow_list))
  end

  # Separate workflow launches cannot inherit a managed session's profile.
  defp profile_tools(tools, %{run_profile: snapshot}) when is_function(snapshot, 0),
    do: Enum.reject(tools, &String.starts_with?(&1.name, ["workflow_", "mission_"]))

  defp profile_tools(tools, _), do: tools

  defp command(state), do: Map.get(state, :command)

  # Spec 38 §4 / spec 75: one mode at a time — a row that still has both flags
  # on runs as consensus. The prompt and the tool list read the same answer.
  defp ultra?(state),
    do: Map.get(state.conversation, :ultra, false) == true and is_nil(Map.get(state, :consensus))

  defp mode(state), do: Map.get(state, :mode) || state.conversation.mode || "build"

  # Spec 50 §1.4: the compactor reads and writes nothing — one turn, no tools,
  # on the chat model. `tools: []` wins over `Tools.for_agent/5` below because
  # an empty list is truthy in Elixir, and both providers omit the `tools` key
  # entirely when the list is empty (anthropic.ex:67, openai.ex:33), so this is
  # a plain completion.
  defp root_spec(%{run: %{kind: "compact"}} = state) do
    %{
      name: "Compactor",
      role: "assistant",
      speed_role: :main,
      system: Prompts.base_only(state.project),
      messages: state.history,
      model: state.chat_model,
      tools: [],
      max_turns: 1,
      depth: 0,
      project_root: state.project.root_path,
      # spec 74 EFFICIENCY-42: its one request is never sent again.
      cache: :none
    }
  end

  defp root_spec(%{run: %{kind: "chat"}} = state) do
    %{
      name: chat_agent_name(state),
      role: "assistant",
      speed_role: :main,
      # Spec 54 §5 (54c H7): the system prompt names the tools this request will
      # actually carry, never a hand-written list.
      system:
        Prompts.assistant(state.project, prompt_opts(state, %{role: "assistant", depth: 0}))
        |> with_addendum(Map.get(state, :system_addendum)),
      messages: state.history,
      model: state.chat_model,
      depth: 0,
      project_root: state.project.root_path
    }
  end

  defp root_spec(state) do
    %{
      name: "Lead",
      role: "lead",
      speed_role: :main,
      system:
        Prompts.lead(
          state.project,
          state.settings.max_concurrent_agents,
          prompt_opts(state, %{role: "lead", depth: 0})
        ),
      messages: [%{role: "user", content: state.prompt}],
      model: state.chat_model,
      # pass 80 E1: the Lead runs on the main model, at the main level.
      effort: main_effort(state),
      depth: 0,
      project_root: state.project.root_path
    }
  end

  # pass 90: a chat turn's own `system_addendum:` (voice) ends its system prompt.
  defp with_addendum(system, addendum) when is_binary(addendum), do: system <> "\n\n" <> addendum
  defp with_addendum(system, _none), do: system

  # Spec 23 §4: a `/create-workflow` turn is not "the Assistant" — the agents
  # pane said `Assistant` while the card next to it showed the authoring
  # stepper. Only this turn is renamed; `conversation.authoring_workflow` stays
  # on for later turns, and those are ordinary assistant turns again.
  # Spec 50 §4: neither is a plan-mode turn — it is the Planner, and §7's
  # approve gate hangs off exactly that. `Run.agent_name/1` is the one list, so
  # the node, the pane row and the transcript card cannot disagree;
  # `mode(state)` is the value `runs.mode` was written from, except for an Ultra turn (pass 87
  # N6): its row is written as "ultra" by `Engine.run_mode/2`, while `mode(state)` stays the
  # conversation's mode.
  defp chat_agent_name(state) do
    if command(state) == :create_workflow do
      "Workflow author"
    else
      SwarmCode.Domain.Conversations.Run.agent_name(%{
        consensus: Map.get(state.run, :consensus),
        prompt: Map.get(state.run, :prompt),
        # Pass 87 N6: the root agent of an Ultra turn is the Orchestrator.
        mode: if(ultra?(state), do: "ultra", else: mode(state))
      })
    end
  end

  # The task is marked here (`Context.pin/1`), before a steer can join the opening messages of an
  # agent that has not started yet and be taken for it.
  defp new_agent(spec),
    do: %{
      spec: %{spec | messages: Context.pin(spec.messages)},
      sup: nil,
      server: nil,
      ref: nil,
      slot: false,
      waiting: [],
      result: nil,
      # spec 73 T56: the background watchdog, when this agent has one.
      background_timer: nil,
      background_remaining_ms: nil
    }

  defp put_agent(state, node_id, agent),
    do: %{state | agents: Map.put(state.agents, node_id, agent)}

  # Spec 37 §3.1: the planner — and only the planner — can submit to the judge.
  # Spec 45 §6.2: and, with an implementer configured, hand over a spec.
  # spec 60 T2: plan mode is read-only — no `write_spec` even with an implementer.
  defp consensus_tools(%{consensus: %{} = config} = state, %{role: "assistant"}) do
    [Tools.builtin_ref(SwarmCode.Domain.Tools.SubmitPlan)] ++
      if(Map.get(config, :implementer) && mode(state) != "plan",
        do: [Tools.builtin_ref(SwarmCode.Domain.Tools.WriteSpec)],
        else: []
      )
  end

  defp consensus_tools(_state, _spec), do: []

  defp start_agent_process(state, node_id) do
    agent = state.agents[node_id]
    spec = agent.spec

    case isolation_spec(state, node_id, spec) do
      {:async, work} -> start_isolation(state, node_id, work)
      {:ready, root, branch} -> do_start_agent_process(state, node_id, root, branch)
      {:error, reason} -> fail_agent_start(state, node_id, reason)
    end
  end

  # An isolated agent that cannot get its own tree ends through the same path
  # as any other start failure, and whoever awaits it is told why.
  defp fail_agent_start(state, node_id, reason) do
    state = put_node(state, node_id, %{detail: reason})
    agent_finished(state.run.id, node_id, {:error, reason})
    state
  end

  defp do_start_agent_process(state, node_id, root, branch) do
    agent = state.agents[node_id]
    spec = agent.spec
    settings = state.settings
    spec = %{spec | project_root: root}
    state = put_agent(state, node_id, %{agent | spec: spec})
    agent = state.agents[node_id]

    args = %{
      run_id: state.run.id,
      node_id: node_id,
      name: spec.name,
      role: spec.role,
      system: agent_system(state, spec, root, branch),
      # Pass 87 N5: the byte sizes of the two project texts inside the root chat agent's system
      # prompt, for the context meter's breakdown. nil unless the agent's role is "assistant";
      # `AgentServer` keeps it only for the root chat agent.
      context_parts: context_parts(state, spec),
      messages: spec.messages,
      model: spec.model,
      # spec 72 C5: append structured_output ref when output_schema is present.
      tools:
        (Map.get(spec, :tools) || agent_tools(state, spec)) ++
          List.wrap(Map.get(spec, :structured_ref)),
      depth: spec.depth,
      max_turns: Map.get(spec, :max_turns) || settings.max_agent_turns,
      project_root: root,
      approval_mode: state.project.approval_mode,
      # pass 72 F8: the run's approval override (`Engine.start_chat_turn/4`
      # `opts[:approval_mode]`), read by `Operation.current_mode/1` first.
      approval_override: Map.get(state, :approval_override),
      # pass 77 C-FEAT-12: every agent of the run (workers too) reads the same
      # extra roots; the run args carry them, nothing persists them.
      extra_read_roots: Map.get(state, :extra_read_roots, []),
      run_profile: state[:run_profile],
      project_id: state.project.id,
      # spec 67 T26 (G29): the `<environment>` block this agent's system prompt
      # carries, so its first think step has nothing to compare and nothing to
      # read — the refresh starts from the second one.
      env: Prompts.environment_cached(%{state.project | root_path: root}),
      # Spec 39 §1.1: a research borrows the scratch project in memory only;
      # its ops must never read that project's row for the approval mode.
      run_kind: state.run.kind,
      conversation_id: state.conversation.id,
      # Spec 75 §5.2: read by AgentServer.start_llm/1 into LLM.Request.speed.
      speed_tag: %{
        conversation_id: state.conversation.id,
        role: Map.get(spec, :speed_role, :main)
      },
      effort: Map.get(spec, :effort) || state.effort,
      require_tool: Map.get(spec, :require_tool),
      # Spec 26 §5.3: nil for every agent but the one whose whole answer is a
      # 40 000-character tool call; `AgentServer` then keeps the Request default.
      max_tokens: Map.get(spec, :max_tokens),
      # spec 74 EFFICIENCY-42: `:none` for the compactor, whose one request
      # writes nothing to the prompt cache.
      cache: Map.get(spec, :cache, :default),
      # Spec 45 §5.2: an agent whose isolation finished while the run was
      # paused starts held, before its first think step.
      paused?: state.paused?,
      settings: settings,
      # spec 72 A5: prewalk state passed to agent_server
      prewalk: Map.get(spec, :prewalk, false),
      prewalk_model: Map.get(spec, :prewalk_model)
    }

    with {:ok, sup} <- AgentsSup.start_agent(state.run.id, args),
         [{server, _}] <- Registry.lookup(SwarmCode.Domain.Registry, {:agent, node_id}) do
      ref = Process.monitor(server)

      # spec 73 T9 (F6): messages queued while this agent waited to start are
      # drained at its first think step.
      if Map.get(state.mailboxes, node_id, []) != [],
        do: send(server, {:mailbox_pending, node_id})

      slot? = agent.slot or spec.role in ["sub", "worker"]
      newly_reserved? = slot? and not agent.slot

      state =
        state
        |> put_agent(node_id, %{
          agent
          | sup: sup,
            server: server,
            ref: ref,
            slot: slot?,
            # Spec 51 §2.2: the AgentServer owns these now; only project_root
            # and require_tool are read here afterwards (agent_root/2,
            # structured?/2). 2.5 MB per 50 workers, more with images.
            spec: Map.drop(spec, [:system, :messages, :tools])
        })
        |> then(fn s -> if newly_reserved?, do: %{s | active_sub: s.active_sub + 1}, else: s end)

      state =
        if state.nodes[node_id].status == "queued",
          do: put_node(state, node_id, %{status: "running", started_at: now()}),
          else: state

      # spec 72 F5: carry the agent's model on the node so the inspector's
      # model_chip can render it, and a prewalk switch is visible.
      model_name = if is_map(spec.model), do: spec.model[:model] || spec.model["model"]

      if model_name,
        do: put_node(state, node_id, %{model: model_name}),
        else: state
    else
      other ->
        msg = "could not start agent: " <> String.slice(inspect(other), 0, 200)
        # Handle it exactly like a normal failure (cast to ourselves; processed next).
        agent_finished(state.run.id, node_id, {:error, msg})
        state
    end
  end

  # ------------------------------------------------------------ worktrees (§1)

  defp agent_root(state, op_node_id) do
    with %{parent_id: agent_id} <- state.nodes[op_node_id],
         %{spec: %{project_root: root}} when is_binary(root) <- state.agents[agent_id] do
      root
    else
      _ -> state.project.root_path
    end
  end

  # Sub-agents get their own git worktree + branch so parallel agents never fight
  # over the same files. Anything that goes wrong falls back to the parent root.
  defp isolation_spec(state, node_id, %{role: "sub"} = spec) do
    parent_root = spec.project_root || state.project.root_path

    if state.worktrees? do
      path =
        Path.join(
          Workspace.worktrees_dir(state.project.root_path),
          Isolation.short_id(state.run.id) <> "-" <> Isolation.short_id(node_id)
        )

      branch =
        "swarm/#{Isolation.short_id(state.run.id)}/#{slug(spec.name)}-#{Isolation.short_id(node_id)}"

      # spec 72 D1: choose isolation backend from settings.
      backend = isolation_backend(state)
      {:async, %{parent_root: parent_root, path: path, branch: branch, backend: backend}}
    else
      {:ready, parent_root, nil}
    end
  end

  # Spec 75 review G3: an isolated worker (a mission's parallel writer) never
  # shares the tree. Worktrees switched off after the run was launched (the plan
  # gate can wait for hours) would otherwise put several writers on the project
  # root, so every worker after the first fails with the reason.
  defp isolation_spec(state, _node_id, %{role: "worker", isolation: :worktree})
       when not state.worktrees? and map_size(state.agents) > 1 do
    {:error, "worktrees are off — isolated workers would share the working tree"}
  end

  defp isolation_spec(state, node_id, %{role: "worker", isolation: :worktree} = spec) do
    isolation_spec(state, node_id, %{spec | role: "sub"})
  end

  defp isolation_spec(_state, _node_id, spec), do: {:ready, spec.project_root, nil}

  defp start_isolation(state, node_id, work) do
    generation = state.isolation_generation
    project_root = state.project.root_path
    run_id = state.run.id

    task =
      Task.Supervisor.async_nolink(SwarmCode.Domain.TaskSupervisor, fn ->
        result =
          try do
            git = git_adapter()

            if git.repo?(work.parent_root) do
              Workspace.ensure!(project_root)

              # spec 72 D1: dispatch to the chosen backend (R12: `auto` is
              # probed here, in the task, not in the state owner).
              backend = settle_isolation_backend(work.backend, work.parent_root)
              backend_mod = isolation_backend_mod(backend)

              # spec 72 D5: the ownership marker goes in before a clone is
              # materialised (a copy takes seconds and a boot sweep must never
              # see an owner-less directory). spec 72 R5: not before a worktree
              # — `git worktree add` refuses a non-empty directory, so the
              # worktree backend had failed every agent since D5.
              if backend == :clone do
                File.mkdir_p!(work.path)
                SwarmCode.Domain.Engine.Isolation.Ownership.write(work.path, node_id)
              end

              case backend_mod.create(work.parent_root, work.path,
                     branch: work.branch,
                     parent_root: work.parent_root,
                     git: git
                   ) do
                {:ok, attrs} ->
                  SwarmCode.Domain.Engine.Isolation.Ownership.write(work.path, node_id)

                  # The copy starts at the last commit. What this run merged since and
                  # nobody has committed goes in as a commit below the worker's own work.
                  missing =
                    Isolation.Merged.replay(project_root, run_id, work.parent_root, work.path)

                  # spec 72 D2: capture the baseline of the isolation directory.
                  # spec 74 BUGS-59: its HEAD — the directory starts clean.
                  {:ok, baseline} = SwarmCode.Domain.Engine.Isolation.Baseline.capture(work.path)

                  # The worker's own work is what comes after that, and is all that its diff
                  # stat, its patch and the check for commits of its own look at.
                  base_sha =
                    if baseline.head_sha == "", do: attrs.base_sha, else: baseline.head_sha

                  # After a crash the start of the app tells the worker's own work by it.
                  SwarmCode.Domain.Engine.Isolation.Ownership.write(work.path, node_id, base_sha)

                  {:ok,
                   Map.merge(attrs, %{
                     backend: backend,
                     baseline: baseline,
                     base_sha: base_sha,
                     missing: missing
                   })}

                {:error, reason} ->
                  {:error, normalize_worktree_reason(reason)}
              end
            else
              {:shared, work.parent_root}
            end
          rescue
            error -> {:error, Exception.message(error)}
          catch
            kind, reason -> {:error, Exception.format_banner(kind, reason)}
          end

        {:isolated, generation, node_id, result}
      end)

    pending = %{task: task, generation: generation}
    %{state | pending_isolation: Map.put(state.pending_isolation, node_id, pending)}
  end

  defp apply_isolation(state, node_id, {:ok, attrs}) do
    state =
      put_node(state, node_id, %{
        workspace_path: attrs.root,
        branch: attrs.branch,
        base_sha: attrs.base_sha,
        detail: "isolated in " <> (attrs.branch || "clone")
      })

    # spec 72 D1: remember which backend was used for cleanup.
    backend = Map.get(attrs, :backend, :worktree)
    state = %{state | isolation_backends: Map.put(state.isolation_backends, node_id, backend)}

    # spec 72 D2: store the baseline for delta capture later.
    baseline = Map.get(attrs, :baseline)

    state =
      if baseline,
        do: %{state | baselines: Map.put(state.baselines, node_id, baseline)},
        else: state

    state
    |> tell_missing(node_id, Map.get(attrs, :missing, []))
    |> do_start_agent_process(node_id, attrs.root, attrs.branch)
  end

  defp apply_isolation(state, node_id, {:shared, root}) do
    do_start_agent_process(state, node_id, root, nil)
  end

  # spec 67 T11 (G40): the fallback into `root_path` is only safe while the
  # agent is alone in the tree. With worktrees on and siblings already running,
  # it puts two agents on one working tree — T20 serialises writes per agent,
  # not per path, so they interleave `edit_file` on the same files and each
  # one's `git_commit` carries the other's half-work. The agent fails instead,
  # through the same path as any other start failure, and whoever awaits it is
  # told why.
  defp apply_isolation(state, node_id, {:error, reason}) do
    reason = normalize_worktree_reason(reason)
    Logger.warning("swarm_code could not create a worktree: #{reason}")
    agent = state.agents[node_id]
    root = agent.spec.project_root || state.project.root_path
    state = put_node(state, node_id, %{detail: "no worktree: " <> reason})

    if state.settings.worktrees_enabled and map_size(state.agents) > 1 do
      agent_finished(
        state.run.id,
        node_id,
        {:error,
         "could not create a worktree: #{reason} — sub-agents would share the working tree"}
      )

      state
    else
      do_start_agent_process(state, node_id, root, nil)
    end
  end

  # Merged work that could not be put into the worker's copy is named in its first message: it
  # would write those files again, and the two versions would then conflict.
  defp tell_missing(state, _node_id, []), do: state

  defp tell_missing(state, node_id, missing) do
    %{spec: spec} = agent = state.agents[node_id]
    note = Isolation.Merged.missing_note(missing)

    case spec.messages do
      [%{role: "user", content: content} = first | rest] when is_binary(content) ->
        messages = [%{first | content: content <> note} | rest]
        put_agent(state, node_id, %{agent | spec: %{spec | messages: messages}})

      _other ->
        state
    end
  end

  # spec 72 R5: git ends its message with a newline, so the "last line" was "".
  defp normalize_worktree_reason(reason),
    do: reason |> to_string() |> String.split("\n", trim: true) |> List.last() |> to_string()

  defp maybe_images(message, images) when is_list(images) and images != [],
    do: Map.put(message, :images, images)

  defp maybe_images(message, _images), do: message

  defp slug(name) do
    name
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "agent"
      s -> String.slice(s, 0, 24)
    end
  end

  # spec 73 T7: the definition body and the structured-output note ride along
  # (`system_extra`); only the base is rebuilt for the isolated root.
  defp agent_system(state, %{role: "sub"} = spec, root, branch) when is_binary(branch) do
    Prompts.sub_agent(%{state.project | root_path: root}, spec.name, prompt_opts(state, spec)) <>
      Map.get(spec, :system_extra, "") <>
      "\nYou work in an isolated git worktree of the project at #{root} (branch #{branch}). " <>
      "Every path is relative to that directory; do not touch files outside it. " <>
      "It starts from the project's last commit and the work merged earlier in this run. " <>
      "The lead merges your branch when your work is good.\n"
  end

  # spec 74 ARCHITECTURE-8 (under EFFICIENCY-39): the worker's system prompt is
  # rebuilt for its worktree, as spec 73 T7 did for a sub-agent. It used to
  # keep the `<environment>` of the main checkout (its `<cwd>` and
  # `<git_branch>`) under a note naming the worktree, and `environment_notice/1`
  # compares the worktree with the worktree, so nothing ever corrected it.
  defp agent_system(state, %{role: "worker"} = spec, root, branch) when is_binary(branch) do
    worker_system(
      state,
      %{state.project | root_path: root},
      spec.name,
      Map.get(spec, :capability, :read_only),
      Map.get(spec, :schema),
      Map.get(spec, :system_extra)
    ) <>
      "\nYou work in an isolated git worktree of the project at #{root} (branch #{branch}). " <>
      "Every path is relative to that directory; do not touch files outside it.\n"
  end

  defp agent_system(_state, spec, _root, _branch), do: spec.system

  # Spec 75 §5.2: which model slot a workflow worker runs on, for the speed
  # monitor. The consensus judge and implementer arrive as `model_map`; on the
  # worker slot exactly when that map is the run's swarm model (the judge's
  # fallback, providers.ex `effective_model(_, :judge)`).
  @doc false
  def worker_speed_role(opts, state) do
    case opts[:role] do
      role when role in [:orchestrator, "orchestrator"] ->
        :main

      role when role in [:validator, "validator"] ->
        :validator

      role when role in [:worker, "worker"] ->
        :worker

      _none ->
        case opts[:model_map] do
          nil ->
            :worker

          model_map ->
            if same_model?(model_map, Map.get(state, :swarm_model)), do: :worker, else: :other
        end
    end
  end

  defp same_model?(%{provider: %{id: id}, model: model}, %{provider: %{id: id}, model: model})
       when is_binary(model),
       do: true

  defp same_model?(_a, _b), do: false

  defp worker_system(state, project, name, capability, schema, system_extra) do
    tools = for tool <- Tools.for_worker(capability, state.project.id), do: tool.name
    opts = Keyword.merge(prompt_opts(state), capability: capability, tools: tools)

    Prompts.worker(project, name, opts) <>
      if(schema, do: Prompts.structured_output_note(), else: "") <>
      if(system_extra, do: "\n\n" <> system_extra, else: "")
  end

  # When an isolated agent finishes we commit its worktree so the branch can be
  # merged, and report the diff stat back to the lead's spawn_agent call.
  # Agents hitting `:turn_budget` still produced real edits and must finalize too.
  defp begin_agent_completion(state, node_id, result)
       when (tuple_size(result) == 2 and elem(result, 0) == :ok) or
              (tuple_size(result) == 3 and elem(result, 0) == :ok and
                 elem(result, 1) == :turn_budget) do
    case state.nodes[node_id] do
      %{branch: branch, workspace_path: path} = node
      when is_binary(branch) and is_binary(path) ->
        generation = state.finalization_generation
        # spec 72 D3: pass baseline so the task can capture the delta.
        # spec 74 BUGS-59: and forget it — nothing reads it after this.
        {baseline, baselines} = Map.pop(state.baselines, node_id)
        state = %{state | baselines: baselines}
        # spec 72 F2: pass project root so the task can persist the delta patch.
        project_root = state.project.root_path
        backend = Map.get(state.isolation_backends, node_id, :worktree)

        task =
          Task.Supervisor.async_nolink(SwarmCode.Domain.TaskSupervisor, fn ->
            finalized =
              try do
                stat = commit_and_stat(path, node)

                # spec 72 R2: the note below tells the lead to integrate the
                # branch, so a clone's branch reaches the project here — not
                # at the run's end, after the lead has read the note.
                if backend == :clone and is_binary(branch),
                  do:
                    SwarmCode.Domain.Engine.Isolation.Clone.export_branch(
                      project_root,
                      path,
                      branch
                    )

                # spec 72 D3: capture delta patch after commit.
                delta_info = capture_delta(path, baseline)

                # spec 72 F2: persist delta patch to disk so integrate_agent can apply it.
                persist_delta_patch(delta_info, project_root, node_id)

                {:ok, {stat, delta_info}}
              rescue
                error -> {:error, Exception.message(error)}
              catch
                kind, reason -> {:error, Exception.format_banner(kind, reason)}
              end

            {:finalized, generation, node_id, finalized}
          end)

        pending = %{task: task, generation: generation, original: result}

        {:noreply,
         state
         |> demonitor(node_id)
         |> then(
           &%{
             &1
             | pending_finalization: Map.put(&1.pending_finalization, node_id, pending)
           }
         )}

      _ ->
        complete_agent(state, node_id, result)
    end
  end

  defp begin_agent_completion(state, node_id, result), do: complete_agent(state, node_id, result)

  # spec 73 T59: the finalization task (`begin_agent_completion/3`) is the
  # only producer of `{:finalized, …}` and always returns
  # `{:ok, {stat, delta_info}}` or `{:error, reason}`; the bare-stat clause
  # that used to follow had no producer.
  defp finalized_result(state, node_id, result, {:ok, {stat, delta_info}})
       when (tuple_size(result) == 2 and elem(result, 0) == :ok) or
              (tuple_size(result) == 3 and elem(result, 0) == :ok and
                 elem(result, 1) == :turn_budget) do
    # spec 72 D3: append delta info to the report.
    # pass 72 F4 (CLI review ux-live-2): only when the patch has content — an
    # empty delta ("0 bytes, 0 files changed") under "[No file changes.]" read
    # as if the worker had captured changes.
    delta_note =
      case delta_info do
        {:ok, %{patch_bytes: bytes, files: n}} when bytes > 0 ->
          "\nDelta patch captured: #{bytes} bytes, #{n} files changed"

        _ ->
          ""
      end

    if structured?(state, node_id) do
      {put_node(state, node_id, %{changes_stat: stat}), result}
    else
      text =
        case result do
          {:ok, t} -> t
          {:ok, :turn_budget, t} -> t
        end

      branch = state.nodes[node_id].branch
      {state, {:ok, note}} = report_with_note(state, node_id, text, branch, stat)

      wrapped =
        case result do
          {:ok, _} -> {:ok, note <> delta_note}
          {:ok, :turn_budget, _} -> {:ok, :turn_budget, note <> delta_note}
        end

      {state, wrapped}
    end
  end

  defp finalized_result(state, _node_id, {:ok, text}, {:error, reason}) do
    reason = task_reason(reason)
    Logger.warning("swarm_code could not finalize agent changes: #{reason}")
    result = {:ok, text <> "\n\n[Could not finalize agent changes: " <> reason <> "]"}
    {state, result}
  end

  defp finalized_result(state, _node_id, {:ok, :turn_budget, text}, {:error, reason}) do
    reason = task_reason(reason)
    Logger.warning("swarm_code could not finalize agent changes: #{reason}")

    result =
      {:ok, :turn_budget, text <> "\n\n[Could not finalize agent changes: " <> reason <> "]"}

    {state, result}
  end

  defp complete_agent(state, node_id, result) do
    # spec 72 B2: extract orchestration stop reason from {:ok, reason, text}
    # or {:error, reason, msg} before the existing kind/strip_error_kind path.
    # When the stop reason is an orchestration atom (B6: :doom_loop), it takes
    # priority over LLM.Error.of which would classify the text as :provider.
    {stop_reason, result} =
      case result do
        {:ok, reason, text} when is_atom(reason) -> {reason, {:ok, text}}
        {:error, reason, msg} when is_atom(reason) -> {reason, {:error, msg}}
        other -> {nil, other}
      end

    # spec 67 T30 (G42): the agent may report `{:error, kind, msg}`; the kind is
    # a column of its own and everything downstream keeps the two-tuple.
    kind = stop_reason || SwarmCode.Domain.LLM.Error.of(result)
    result = strip_error_kind(result)

    attrs =
      case result do
        {:ok, text} ->
          # spec 72 B2: a successful agent gets error_kind "done" (or the
          # orchestration stop reason, e.g. "turn_budget").
          %{
            status: "done",
            progress: 100,
            result: text,
            detail: text,
            finished_at: now(),
            error_kind: to_string(kind || :done)
          }

        {:error, msg} ->
          %{
            status: "failed",
            progress: 100,
            error: msg,
            detail: msg,
            error_kind: to_string(kind),
            finished_at: now()
          }
      end

    state = settle_agent(state, node_id, attrs, result)

    if node_id == state.root_node_id do
      status = if match?({:ok, _}, result), do: "done", else: "failed"
      finish_run(state, status, result, kind) |> stop_or_retry()
    else
      {:noreply, state}
    end
  end

  defp structured?(state, node_id) do
    match?(%{spec: %{require_tool: tool}} when is_binary(tool), state.agents[node_id])
  end

  defp report_with_note(state, node_id, text, branch, stat) do
    note =
      if stat == "",
        do: "[No file changes.]",
        else:
          "[Changes on branch #{branch} (#{stat}). " <>
            "Integrate them with the integrate_agent tool when they are good.]"

    state = put_node(state, node_id, %{changes_stat: stat})
    # Spec 51 §5.3: nothing to integrate — the worktree and the branch go now.
    state = if stat == "", do: schedule_cleanup(state, node_id), else: state
    {state, {:ok, text <> "\n\n" <> note}}
  end

  # pass 77 D-ARCH-6: owned by the cleanup supervisor (a quit waits for it, as for the run-end
  # sweep) and recorded per node, so the sweep waits for it instead of cleaning the same tree
  # at the same time, and a node is never scheduled twice.
  defp schedule_cleanup(state, node_id) do
    case state.nodes[node_id] do
      %{workspace_path: path} = node when is_binary(path) and path != "" ->
        if Map.has_key?(state.early_cleanups, node_id) do
          state
        else
          root = state.project.root_path

          started =
            Task.Supervisor.start_child(SwarmCode.Domain.Engine.CleanupSupervisor, fn ->
              IntegrateAgent.cleanup(root, node)
            end)

          case started do
            {:ok, pid} ->
              %{state | early_cleanups: Map.put(state.early_cleanups, node_id, pid)}

            _not_started ->
              state
          end
        end

      _other ->
        state
    end
  end

  # spec 74 BUGS-4: how long the run-end cleanup waits for the run's
  # supervisor (and so every agent) to be gone before its first git command.
  @cleanup_wait_ms 10_000

  # Spec 51 §5.3 (3): every worktree of the run goes when the run ends; a
  # branch with commits over its base stays for the UI's integrate path
  # (`workspace_live.ex`), an empty one is noise and goes with its worktree.
  defp cleanup_worktrees(state) do
    root = state.project.root_path

    nodes =
      for {_id, %{workspace_path: p, integrated: false} = n} <- state.nodes,
          is_binary(p),
          p != "",
          do: n

    # A swarm merges as well what an earlier attempt left, before it has a worker of its own.
    if nodes != [] or map_size(state.isolation_backends) > 0 or state.run.kind == "swarm" do
      run_id = state.run.id
      run_sup = Map.get(state, :run_sup)
      early = state.early_cleanups

      # spec 74 ARCHITECTURE-6: owned by the cleanup supervisor, which a quit
      # waits for — it used to die with the halt, half-way through the nodes.
      Task.Supervisor.start_child(SwarmCode.Domain.Engine.CleanupSupervisor, fn ->
        # spec 74 BUGS-4: not one git command while an agent of the run can
        # still write — the RunSup goes down after its agents (spec 43 §1.2
        # keeps the stop path free of synchronous kills, so the wait is here).
        await_down(run_sup, @cleanup_wait_ms)
        git = git_adapter()
        deadline = System.monotonic_time(:millisecond) + @cleanup_wait_ms

        for node <- nodes,
            not early_cleanup_owns?(early, node, deadline),
            not stored_integrated?(node),
            :ok == IntegrateAgent.validate_node(root, node) do
          # spec 60 T9 (spec 55 A16): keep the work on the branch; a failed commit never fails the finish.
          # spec 74 BUGS-4: a safety commit (no hooks, no signing); when even
          # that fails, `require_clean` keeps the tree, its branch and delta.
          name = node.name || "agent"

          case safe_commit(node.workspace_path, "swarm: #{name} (stopped)") do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.warning(
                "swarm_code could not commit the work of #{name}: #{task_reason(reason)}"
              )
          end

          # spec 72 D1: the right cleanup per backend (spec 73 T72: decided by
          # the directory itself, in Isolation.cleanup/3). spec 73 T73: a
          # clone whose branch could not be fetched into the project is kept
          # — it holds the only copy of the work — and its branch row is left
          # alone rather than deleted on a stale count.
          with :ok <- cleanup_isolation_dir(git, root, node, require_clean: true),
               {:ok, 0} <- git.commits_ahead(root, node.base_sha || "HEAD", node.branch) do
            git.branch_delete(root, node.branch)
            # spec 72 R5: the delta patch goes with its branch — a branch kept
            # for the UI's integrate path keeps the patch that applies it.
            cleanup_delta_dir(root, node)
            Conversations.mark_node_integrated(node.id)
            update_node(run_id, node.id, %{integrated: true})
          else
            _kept_or_unknown -> :ok
          end
        end

        # No worker of this run starts any more.
        Isolation.Merged.forget(root, run_id)
      end)
    end

    state
  end

  # pass 77 D-ARCH-6: a node whose early cleanup job is still running is not touched by the
  # sweep until that job is down (one owner per tree). When the job finished the work, the row
  # says so (`stored_integrated?/1`); a job that failed leaves the node for the sweep, as before;
  # one that is still running at the deadline keeps its tree.
  defp early_cleanup_owns?(early, node, deadline) do
    case Map.get(early, node.id) do
      nil ->
        false

      pid ->
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)

        await_down(pid, remaining) == :timeout
    end
  end

  # The list of nodes is the run's own, made when it ended: its agents had to end first, and a
  # branch can be merged or thrown away on the Changes page until now. `IntegrateAgent.cleanup/2`
  # marks the row before it returns, and there is nothing left to save then. A row that cannot be
  # read counts as not integrated: work that is missing is reported.
  defp stored_integrated?(node) do
    match?(%{integrated: true}, Conversations.get_node(node.id))
  rescue
    _error -> false
  end

  defp commit_and_stat(path, node) do
    git = git_adapter()

    # spec 74 BUGS-4: the safety commit — a commit-msg hook or a signing
    # setup of the user's repo no longer leaves the work uncommitted.
    if git.status(path) != [] do
      case Isolation.safety_commit(path, "swarm: #{node.name || "agent"}") do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "swarm_code could not commit the work of #{node.name || "agent"}: " <>
              task_reason(reason)
          )
      end
    end

    {summary, _files} = git.diff_stat(path, base: node.base_sha || "HEAD")
    summary
  end

  defp await_down(pid, timeout) when is_pid(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        :timeout
    end
  end

  defp await_down(_pid, _timeout), do: :ok

  defp safe_commit(path, message) do
    Isolation.commit_dirty(path, message)
  rescue
    error -> {:error, Exception.message(error)}
  end

  # spec 72 D3: capture delta patch after an agent finishes.
  defp capture_delta(_path, nil), do: nil

  defp capture_delta(path, %SwarmCode.Domain.Engine.Isolation.Baseline{} = baseline) do
    case SwarmCode.Domain.Engine.Isolation.Delta.capture(path, baseline) do
      {:ok, delta} ->
        # spec 72 R4: the note counted untracked files — always 0 after
        # commit_and_stat — instead of the files the patch touches.
        {:ok,
         %{
           patch: delta.patch,
           patch_bytes: byte_size(delta.patch),
           files: SwarmCode.Domain.Engine.Isolation.Delta.files_changed(delta.patch)
         }}

      {:error, reason} ->
        Logger.warning("swarm_code could not capture delta: #{reason}")
        {:error, reason}
    end
  end

  # spec 72 F2: persist the delta patch to .swarm_code/isolation/<short_id>/delta.patch
  # so integrate_agent's D4 path can find and apply it. Runs inside the owned
  # finalization task, never in a GenServer callback.
  defp persist_delta_patch({:ok, %{patch: patch}}, project_root, node_id)
       when is_binary(patch) and patch != "" and is_binary(project_root) do
    # spec 73 T60: the layout `integrate_agent` reads, from the one place.
    dir = SwarmCode.Domain.Engine.Isolation.delta_dir(project_root, node_id)
    path = Path.join(dir, "delta.patch")
    File.mkdir_p!(dir)

    tmp = path <> ".tmp"

    try do
      File.write!(tmp, patch)
      File.rename!(tmp, path)
    rescue
      _ -> File.rm(tmp)
    end
  end

  defp persist_delta_patch(_, _, _), do: :ok

  # The configured adapter is a deterministic test seam for proving that the
  # state owner stays responsive while an OS git command is blocked. Production
  # always uses SwarmCode.Domain.Git.
  defp git_adapter,
    do: Application.get_env(:swarm_code_daemon, :run_server_git_adapter, SwarmCode.Domain.Git)

  # spec 72 D1: resolve the isolation backend setting to an atom. spec 72 R12:
  # `auto` stays `:auto` here — its probe copies a file (`cp -c`), and this
  # runs inside the state owner's start_agent call; the isolation task
  # settles it.
  defp isolation_backend(state) do
    case Map.get(state.settings, :isolation_backend, "auto") do
      "clone" -> :clone
      "worktree" -> :worktree
      _auto -> :auto
    end
  end

  # spec 73 T11: a linked worktree settles to `:worktree` — its `.git` file
  # cannot be cloned.
  defp settle_isolation_backend(:auto, parent_root) do
    if SwarmCode.Domain.Engine.Isolation.Clone.main_checkout?(parent_root) and
         SwarmCode.Domain.Engine.Isolation.Clone.supported?(parent_root),
       do: :clone,
       else: :worktree
  end

  defp settle_isolation_backend(backend, _parent_root), do: backend

  # spec 72 D1: map backend atom to module.
  defp isolation_backend_mod(:clone), do: SwarmCode.Domain.Engine.Isolation.Clone
  defp isolation_backend_mod(:worktree), do: SwarmCode.Domain.Engine.Isolation.Worktree
  defp isolation_backend_mod(_), do: SwarmCode.Domain.Engine.Isolation.Worktree

  # spec 72 D1 / spec 73 T72: one cleanup path for both backends, shared with
  # `IntegrateAgent.cleanup/2`. Returns `:ok`, or `{:error, reason}` when a
  # clone had to be kept because its branch could not be exported (T73) — the
  # warning names the directory the user can still integrate by hand.
  defp cleanup_isolation_dir(git, root, node, opts) do
    case Isolation.cleanup(root, node, git, opts) do
      :ok ->
        :ok

      # spec 74 BUGS-4
      {:error, :dirty} ->
        Logger.warning(
          "swarm_code kept the isolated tree of #{node.name || "agent"} at " <>
            "#{node.workspace_path}: it still holds uncommitted work"
        )

        {:error, :dirty}

      {:error, reason} ->
        Logger.warning("swarm_code kept clone #{node.workspace_path}: #{task_reason(reason)}")
        {:error, reason}
    end
  end

  # spec 72 F2: remove the .swarm_code/isolation/<short_id>/ directory.
  defp cleanup_delta_dir(root, %{id: id}) when is_binary(id) do
    dir = SwarmCode.Domain.Engine.Isolation.delta_dir(root, id)
    if File.dir?(dir), do: File.rm_rf(dir)
  end

  defp cleanup_delta_dir(_, _), do: :ok

  # spec 74 ARCHITECTURE-7: the one terminal transition of an agent that ends
  # by itself — a report, a failure (`complete_agent/3`) or a crash
  # (`handle_agent_down/3`): the node's final attrs, its awaiting callers
  # answered, a background agent's parent told, the monitor and the slot let go.
  # A pending approval, question or `wait_for_message` of the node is settled
  # too (a no-op when there is none: nothing is broadcast).
  defp settle_agent(state, node_id, attrs, result) do
    state
    |> put_node(node_id, attrs)
    |> settle_and_report(node_id, result)
    |> settle_pending_interactions([node_id])
    |> demonitor(node_id)
    |> release_slot(node_id)
  end

  # spec 74 ARCHITECTURE-7: every settle of an agent that did not finish by
  # itself (the stop paths: `stop_subtree/4`, `settle_descendants/2`) also
  # reports a background agent — its parent is told when it is still alive,
  # and the `background_agents` entry and its timer go. Its mailbox goes as
  # well: `message_agent` only reaches live agents, so nothing reads it again.
  defp settle_and_report(state, node_id, result) do
    state
    |> settle(node_id, result)
    |> inject_background_result(node_id, result)
    |> then(&%{&1 | mailboxes: Map.delete(&1.mailboxes, node_id)})
  end

  defp settle(state, node_id, result) do
    case state.agents[node_id] do
      nil ->
        state

      agent ->
        Enum.each(agent.waiting, &GenServer.reply(&1, result))
        put_agent(state, node_id, %{agent | result: agent.result || result, waiting: []})
    end
  end

  # spec 70 C6: when a background agent finishes, inject its result into the
  # parent agent's steer queue so the parent sees it on its next LLM turn.
  defp inject_background_result(state, node_id, result) do
    case Map.pop(state.background_agents, node_id) do
      {nil, _} ->
        # Not a background agent — normal path.
        state

      {parent_id, bg} ->
        state = %{state | background_agents: bg} |> cancel_background_timer(node_id)
        name = get_in(state.nodes, [node_id, Access.key(:name)]) || "agent"

        text =
          case result do
            {:ok, text} ->
              # spec 72 C4: cap background agent result at preview_cap.
              preview = SwarmCode.Domain.Tools.SpawnAgent.preview_bg(text, node_id)
              "Background agent #{name} finished:\n#{preview}"

            {:error, text} ->
              "Background agent #{name} failed:\n#{text}"
          end

        # Send to the parent AgentServer process via its server pid.
        case state.agents[parent_id] do
          %{server: server} when is_pid(server) ->
            send(server, {:background_result, text})

          _ ->
            # Parent already finished — result is visible in the node's detail.
            :ok
        end

        state
    end
  end

  defp demonitor(state, node_id) do
    case state.agents[node_id] do
      %{ref: ref} = agent when is_reference(ref) ->
        Process.demonitor(ref, [:flush])
        put_agent(state, node_id, %{agent | ref: nil})

      _ ->
        state
    end
  end

  defp release_slot(state, node_id) do
    case state.agents[node_id] do
      %{slot: true} = agent ->
        state = put_agent(state, node_id, %{agent | slot: false})
        start_queued(%{state | active_sub: max(state.active_sub - 1, 0)})

      _ ->
        %{state | queue: List.delete(state.queue, node_id)}
    end
  end

  # Reserve concurrency before asynchronous repository isolation starts. If
  # the slot were counted only after git returned, several simultaneous spawn
  # calls could all pass the limit and start together.
  defp reserve_slot(state, node_id) do
    case state.agents[node_id] do
      %{slot: false} = agent ->
        state
        |> put_agent(node_id, %{agent | slot: true})
        |> then(&%{&1 | active_sub: &1.active_sub + 1})

      _ ->
        state
    end
  end

  # spec 73 T9: hands `message` to the first `wait_for_message` waiter of
  # `to_id` (spec 72 C2) or appends it to the mailbox, FIFO: a waiter only
  # exists while the mailbox is empty, and the head is what a waiter gets.
  defp enqueue_message(state, to_id, message) do
    mailbox = Map.get(state.mailboxes, to_id, [])

    if length(mailbox) >= @mailbox_cap do
      :full
    else
      message = Map.put(message, :at, System.monotonic_time(:millisecond))

      {live_waiter, waiters} = pop_message_waiter(state.message_waiters, to_id)
      state = %{state | message_waiters: waiters}

      case live_waiter do
        %{} = waiter ->
          [head | queued] = mailbox ++ [message]
          release_waiter(waiter)
          GenServer.reply(waiter.from, {:ok, head})

          {:ok, %{state | mailboxes: Map.put(state.mailboxes, to_id, queued)}}

        nil ->
          # spec 73 T9 (F6): the recipient learns there is something to drain
          # at its next think step; an agent without a server yet is told
          # when it starts (`do_start_agent_process/4`).
          notify_mailbox(state, to_id)
          {:ok, %{state | mailboxes: Map.put(state.mailboxes, to_id, mailbox ++ [message])}}
      end
    end
  end

  # spec 73 T9 (F6)
  defp notify_mailbox(state, node_id) do
    case state.agents[node_id] do
      %{server: server} when is_pid(server) -> send(server, {:mailbox_pending, node_id})
      _queued_or_gone -> :ok
    end

    :ok
  end

  # spec 72 C2: find and remove the first waiter for a given node_id.
  #
  # pass76 fix-m1-residual-races (M1-R3-001): a waiter whose caller already died
  # (its DOWN may still be queued behind this very call) is dropped, never
  # handed the message — that would reply to nobody and lose it. Returns
  # `{live waiter | nil, remaining waiters}`.
  defp pop_message_waiter(waiters, node_id), do: pop_message_waiter(waiters, node_id, [])

  defp pop_message_waiter([], _node_id, acc), do: {nil, Enum.reverse(acc)}

  defp pop_message_waiter([%{node_id: node_id} = waiter | rest], node_id, acc) do
    if caller_alive?(waiter.from) do
      {waiter, Enum.reverse(acc, rest)}
    else
      release_waiter(waiter)
      pop_message_waiter(rest, node_id, acc)
    end
  end

  defp pop_message_waiter([waiter | rest], node_id, acc),
    do: pop_message_waiter(rest, node_id, [waiter | acc])

  defp caller_alive?({pid, _tag}) when is_pid(pid), do: Process.alive?(pid)
  defp caller_alive?(_from), do: true

  defp release_waiter(waiter) do
    Process.cancel_timer(waiter.timer)
    Process.demonitor(waiter.mon, [:flush])
    :ok
  end

  defp start_queued(%{queue: []} = state), do: state
  # Spec 45 §5.2: a released slot admits nobody while the run is paused.
  defp start_queued(%{paused?: true} = state), do: state

  defp start_queued(%{queue: [next | rest]} = state) do
    if state.active_sub < state.max_live,
      do: state |> Map.put(:queue, rest) |> reserve_slot(next) |> start_agent_process(next),
      else: state
  end

  # Spec 45 §5.2: on continue every free slot takes a queued agent, not one.
  defp drain_queue(state) do
    next = start_queued(state)
    if next.queue == state.queue, do: next, else: drain_queue(next)
  end

  # The pids of the agents that are still running (spec 45 §5.2).
  defp live_agent_servers(state) do
    for {_id, %{server: server, result: nil}} <- state.agents,
        is_pid(server),
        Process.alive?(server),
        do: server
  end

  defp subtree_waiting?(state, node_id) do
    state
    |> subtree(node_id)
    |> Enum.any?(&(Map.has_key?(state.approvals, &1) or Map.has_key?(state.questions, &1)))
  end

  # pass 77 D-BUG-1: a paused run holds every agent (spec 45 §5.2), so its sub-agent clocks hold too
  defp clock_held?(state, node_id), do: state.paused? or subtree_waiting?(state, node_id)

  # spec 73 T56
  # pass76 fix-m1-agent-waits (M1-R3-005): like the foreground watchdog, only
  # time not spent waiting for the user is charged; the timer ticks in slices
  # and the remaining budget rides on the agent entry.
  defp arm_background_timeout(state, node_id) do
    case Map.get(state.settings, :sub_agent_timeout_s) do
      n when is_integer(n) and n > 0 -> {arm_background_slice(node_id, n * 1_000), n * 1_000}
      _none_or_zero -> {nil, nil}
    end
  end

  defp arm_background_slice(node_id, remaining_ms) do
    Process.send_after(
      self(),
      {:background_tick, node_id},
      min(@background_slice_ms, remaining_ms)
    )
  end

  defp cancel_background_timer(state, node_id) do
    case state.agents[node_id] do
      %{background_timer: timer} = agent when is_reference(timer) ->
        Process.cancel_timer(timer)
        put_agent(state, node_id, %{agent | background_timer: nil, background_remaining_ms: nil})

      _none ->
        state
    end
  end

  defp kill_agent(state, node_id) do
    # spec 74 BUGS-59: a killed agent's baseline is never read again.
    state =
      %{state | baselines: Map.delete(state.baselines, node_id)}
      |> demonitor(node_id)
      |> cancel_background_timer(node_id)

    case state.agents[node_id] do
      %{sup: sup} = agent when is_pid(sup) ->
        stop_agent_async(state.run.id, agent)

        state
        |> put_agent(node_id, %{agent | sup: nil, server: nil})
        |> release_slot(node_id)

      _ ->
        release_slot(state, node_id)
    end
  end

  # Spec 43 §1.2: the RunServer never waits for an agent to die. The AgentServer
  # is the significant child of its `AgentSup` (one_for_all, auto_shutdown on
  # any significant), so one exit signal takes the whole subtree down — the
  # op Task.Supervisor included, with its shutdown timeouts — in the
  # supervisor's own time. `DynamicSupervisor.terminate_child/2` did the same
  # work synchronously from inside this process: with `run_command` ops in
  # flight (each traps exits and kills its process tree, ~1 s) a stop blocked
  # the run, its caller's 5 s `safe_call` and the LiveView behind the button.
  defp stop_agent_async(run_id, %{server: server, sup: sup}) do
    cond do
      is_pid(server) and Process.alive?(server) ->
        Process.exit(server, :shutdown)

      is_pid(sup) ->
        Task.Supervisor.start_child(SwarmCode.Domain.TaskSupervisor, fn ->
          AgentsSup.stop_agent(run_id, sup)
        end)

      true ->
        :ok
    end

    :ok
  end

  # spec 73 T57: the one body behind `{:stop_agent, …}` and
  # `{:stop_agent_timeout, …}` (which used to repeat these thirty lines and
  # then override the kind). Kills the subtree, settles what it was waiting
  # on, clears its question rows and answers whoever awaited it with an error
  # — never a report (spec 51 §5.9 (a)). `error_kind` lands on the stopped
  # node itself; its descendants stay `user_stopped` as before.
  # spec 74 ARCHITECTURE-7: `:stop_workers` and the background timeout take
  # it too; what happens below the node is `stop_descendants/3`, shared with
  # a crash.
  defp stop_subtree(state, node_id, error_kind, message) when is_binary(message) do
    name = (state.nodes[node_id] && state.nodes[node_id].name) || "agent"
    stop_subtree(state, node_id, error_kind, {:error, "Agent #{name} #{message}"})
  end

  defp stop_subtree(state, node_id, error_kind, {:error, _} = error) do
    state =
      state
      # spec 74 BUGS-18: out of the queue before the node's slot is released.
      |> drop_from_queue(MapSet.new(subtree(state, node_id)))
      # The node dies before anything below it is settled, so a background
      # child's report is never sent to a parent that is being stopped.
      |> kill_agent(node_id)
      |> stop_descendants(node_id, "user_stopped")
      |> mark_stopped(node_id)

    state =
      if error_kind == "user_stopped",
        do: state,
        else: put_node(state, node_id, %{error_kind: error_kind})

    # spec 73 T56: a stopped background agent used to vanish without a word
    # to its parent — the injection only ran on the completion path.
    settle_and_report(state, node_id, error)
  end

  # spec 36 §A1: a settled node's bar is full, whatever it was mid-flight.
  # spec 72 B2: user_stopped / parent_stopped stop reason — spec 73 T57: the
  # kind is the argument; the by-parent copy was this with a literal.
  defp mark_stopped(state, node_id, error_kind \\ "user_stopped") do
    case state.nodes[node_id] do
      %{status: status} when status in @finished ->
        state

      nil ->
        state

      %{status: status} ->
        stopped = %{
          status: "stopped",
          progress: 100,
          finished_at: now(),
          error_kind: error_kind
        }

        put_node(state, node_id, Map.merge(stopped, unanswered(status)))
    end
  end

  # A call that waited to be allowed never ran: the text of its approval is no result of it, and
  # its row says so. Of any other call that is not certain, whatever its row has or lacks.
  # `TurnDigest` reads these words.
  defp unanswered("awaiting_approval"),
    do: %{
      detail: nil,
      error: "stopped before it was allowed",
      approval_prefix: nil,
      approval_mode: nil
    }

  defp unanswered(_status), do: %{}

  # Spec 36 §A1: a crash has to clean up like a stop does. Without this an
  # agent that died left (a) its op nodes `running` in state and in the DB
  # until the next boot's `mark_interrupted`, (b) a pending approval /
  # `ask_user` row in `Engine.Questions` waiting out its 10/30-minute timeout,
  # and (c) every sub-agent it had spawned still alive and spending tokens with
  # nobody awaiting it. The crashed node itself is left alone — the caller
  # writes `"failed"` and the error text over it straight after, and its
  # process is already gone. spec 72 B2: children inherit parent_stopped.
  defp crash_cleanup(state, node_id), do: stop_descendants(state, node_id, "parent_stopped")

  # spec 74 ARCHITECTURE-7: what a stop (`stop_subtree/4`) or a crash
  # (`crash_cleanup/2`) of `node_id` does below it — the body the two used to
  # repeat. The subtree leaves the queue before anything is killed (BUGS-18);
  # its pending approvals, questions and waits and its isolation work are
  # settled; every agent below is killed (deepest first), settled — a
  # background one reports and loses its entry and its timer — and every node
  # below is marked stopped with `kind`. The question rows of the whole
  # subtree go, the node's own included: it may itself have been inside an
  # `ask_user`, and nothing will ever answer that question now.
  defp stop_descendants(state, node_id, kind) do
    stopped_ids = MapSet.new(subtree(state, node_id))
    below = descendants(state, node_id)

    state =
      state
      |> drop_from_queue(stopped_ids)
      |> settle_pending_interactions(stopped_ids)
      |> cancel_background_work(stopped_ids)
      |> then(fn state ->
        below
        |> Enum.reverse()
        |> Enum.reduce(state, &kill_agent(&2, &1))
      end)
      |> settle_descendants(below)
      |> then(fn state ->
        state
        |> subtree(node_id)
        |> Enum.drop(1)
        |> Enum.reduce(state, &mark_stopped(&2, &1, kind))
      end)

    Enum.each(subtree(state, node_id), fn id ->
      SwarmCode.Domain.Engine.Questions.delete(state.run.id, id)
      Events.broadcast(state.conversation.id, {:question_cleared, state.run.id, id})
    end)

    state
  end

  # spec 74 BUGS-18: a subtree being stopped leaves the queue before anything
  # is killed. Each `kill_agent` releases a slot and `start_queued/1` popped the
  # queue head — a queued child of the very agent being stopped — and started
  # it after `cancel_background_work` had run, so its worktree or clone and its
  # branch outlived the run (`:stop_workers` has done this since spec 36 §A9).
  defp drop_from_queue(state, stopped_ids),
    do: %{state | queue: Enum.reject(state.queue, &MapSet.member?(stopped_ids, &1))}

  # spec 74 BUGS-18: every agent below a stopped or crashed one is settled, so
  # nobody awaits it and it no longer counts as live (`result: nil`). The
  # stopped node itself is settled by its caller, with its own message.
  defp settle_descendants(state, ids) do
    Enum.reduce(ids, state, fn id, acc ->
      name = (acc.nodes[id] && acc.nodes[id].name) || "agent"
      settle_and_report(acc, id, {:error, "Agent #{name} was stopped (parent stopped)"})
    end)
  end

  # Pre-order list of node ids: the node itself, then its descendants.
  defp subtree(state, node_id) do
    [node_id | Enum.flat_map(state.children[node_id] || [], &subtree(state, &1))]
  end

  # Agent ids below `node_id` (agent → op → agent …), nearest first.
  defp descendants(state, node_id) do
    state
    |> subtree(node_id)
    |> Enum.drop(1)
    |> Enum.filter(fn id -> match?(%{kind: "agent"}, state.nodes[id]) end)
  end

  defp ask_user_call(state, node_id, questions, timeout, from) do
    # Spec 51 §5.4: `:infinity` installs no timer — the consensus gate waits
    # for the user's answer or their Stop, never for a clock.
    timer =
      if timeout == :infinity,
        do: nil,
        else: Process.send_after(self(), {:question_timeout, node_id}, timeout)

    first = questions |> List.first() |> then(&(&1 && &1["question"]))

    state =
      state
      |> put_in([:questions, node_id], %{
        from: from,
        timer: timer,
        questions: questions,
        answers: %{},
        requested_at: DateTime.utc_now()
      })
      |> put_node(node_id, %{status: "awaiting_answer", detail: first})

    SwarmCode.Domain.Engine.Questions.put(state.conversation.id, state.run.id, node_id)
    state = notify_waiting(state, node_id, "question")

    Events.broadcast(
      state.conversation.id,
      {:question, state.run.id, node_id, questions}
    )

    # pass 77 D-ARCH-2 (step 2): as the answer above, a raised question is not held by the writer.
    {:noreply, flush(state, :async)}
  end

  # spec 74 BUGS-48: false when an agent on the way up from `node_id` was
  # stopped or crashed — a call queued behind the stop of that subtree. The
  # walk ends at the top, or at a workflow/research root. An agent that
  # finished normally does not count: a research round's workers hang under
  # their round's lead after it is done, and a background agent's own spawn
  # passes its parent's finished `spawn_agent` op.
  defp owner_live?(_state, nil), do: true

  defp owner_live?(state, node_id) do
    case state.nodes[node_id] do
      nil -> true
      %{kind: kind} when kind in ["workflow", "research"] -> true
      %{kind: "agent", status: status} when status in ["stopped", "failed"] -> false
      node -> owner_live?(state, node.parent_id)
    end
  end

  # spec 74 BUGS-48: an op may still ask (approval, question) only while it is
  # itself unsettled and its owner is live.
  defp op_live?(state, node_id) do
    case state.nodes[node_id] do
      %{status: status} when status in @finished -> false
      _unsettled_or_unknown -> owner_live?(state, node_id)
    end
  end

  defp live_node?(state, node_id) do
    match?(%{status: status} when status not in @finished, state.nodes[node_id]) and
      Map.has_key?(state.agents, node_id)
  end

  defp pending_task(pending, ref) do
    Enum.find(pending, fn {_node_id, entry} -> entry.task.ref == ref end)
  end

  defp task_reason(reason) when is_binary(reason), do: reason
  defp task_reason(reason), do: String.slice(inspect(reason), 0, 500)

  defp cancel_background_work(state, :all) do
    # spec 73 T8
    if prepare = state.pending_prepare, do: Task.shutdown(prepare.task, 100)

    state
    |> cancel_background_work(Map.keys(state.pending_isolation))
    |> cancel_background_work(Map.keys(state.pending_finalization))
    |> then(fn state ->
      %{
        state
        | pending_prepare: nil,
          isolation_generation: state.isolation_generation + 1,
          finalization_generation: state.finalization_generation + 1
      }
    end)
  end

  defp cancel_background_work(state, ids) do
    ids = MapSet.new(ids)

    {isolation, kept_isolation} =
      Map.split(
        state.pending_isolation,
        ids
        |> MapSet.intersection(MapSet.new(Map.keys(state.pending_isolation)))
        |> MapSet.to_list()
      )

    {finalization, kept_finalization} =
      Map.split(
        state.pending_finalization,
        ids
        |> MapSet.intersection(MapSet.new(Map.keys(state.pending_finalization)))
        |> MapSet.to_list()
      )

    Enum.each(isolation, fn {_node_id, %{task: task}} -> Task.shutdown(task, 100) end)
    Enum.each(finalization, fn {_node_id, %{task: task}} -> Task.shutdown(task, 100) end)

    %{
      state
      | pending_isolation: kept_isolation,
        pending_finalization: kept_finalization
    }
  end

  defp settle_pending_interactions(state, ids) do
    ids = Enum.to_list(ids)
    {approvals, kept_approvals} = Map.split(state.approvals, ids)

    Enum.each(approvals, fn {node_id, %{from: from}} ->
      GenServer.reply(from, :denied)
      SwarmCode.Domain.Engine.Questions.delete(state.run.id, node_id)
    end)

    {questions, kept_questions} = Map.split(state.questions, ids)

    Enum.each(questions, fn {node_id, %{from: from, timer: timer}} ->
      cancel_timer(timer)
      GenServer.reply(from, {:error, "stopped"})
      SwarmCode.Domain.Engine.Questions.delete(state.run.id, node_id)
      Events.broadcast(state.conversation.id, {:question_cleared, state.run.id, node_id})
    end)

    # spec 73 T61: a stopped or crashed agent's `wait_for_message` waiter
    # (spec 72 C2) went with it only in terminate/2; until its timer fired
    # (up to 300 s) it sat in the list, and a message for that id would have
    # been dequeued for a caller that died with its AgentSup.
    stopped = MapSet.new(ids)
    {waiters, kept_waiters} = Enum.split_with(state.message_waiters, &(&1.node_id in stopped))

    Enum.each(waiters, fn waiter ->
      release_waiter(waiter)
      GenServer.reply(waiter.from, {:error, :timeout})
    end)

    %{
      state
      | approvals: kept_approvals,
        questions: kept_questions,
        message_waiters: kept_waiters
    }
  end

  defp stop_everything(state), do: state |> stop_producers() |> finish_stop()

  defp stop_opts(state, opts) do
    if Keyword.get(opts, :drain, true), do: state, else: %{state | queue_drain: false}
  end

  # pass 78 ENG-01: everything a stop does before any wait — no database, no join. Idempotent.
  defp stop_producers(state) do
    # Spec 51 §2.7: out of the queue first, so a released slot admits nobody.
    state = %{state | queue: [], stopping: true}

    # pass 78 ENG-01: the agents are signalled first, before the shutdown waits below, the flush
    # join and SQLite: a stop used to wait for all three while they kept streaming and spending.
    # `kill_agent/2` drops the monitor before the exit signal (spec 43 §1.2: the RunServer never
    # waits for an agent to die), so nothing that dies now is read as a crash. `RunSup`
    # (one_for_all, auto_shutdown on the RunServer) still ends the run tree exactly once when
    # this process ends.
    state = Enum.reduce(Map.keys(state.agents), state, &kill_agent(&2, &1))
    state = stop_runner(state)
    # The request for the run's label (`Engine.label_run/2`) is no agent of it.
    if labeller = Map.get(state, :labeller), do: Process.exit(labeller, :shutdown)

    # spec 73 T41: the two settle loops were a byte-for-byte copy of
    # `settle_pending_interactions/2`; every pending approval and question of
    # the run is settled through the one function the stop paths share.
    state =
      settle_pending_interactions(state, Map.keys(state.approvals) ++ Map.keys(state.questions))

    # spec 67 G30 (pass 62 T1 left this call site to pass 63): the commands a
    # run left running in the background are its own. Stop means stop — three
    # "start the server" turns no longer leave three servers on 4000–4002.
    # Spec 74 UI-SPEED-17: the rows go now, the TERM/KILL runs outside this
    # process, so a survivor that ignores TERM no longer holds the stop for
    # 500 ms each. Quit keeps the synchronous `kill_all/1`.
    SwarmCode.Domain.Tools.BackgroundProcs.kill_all_async(state.run.id)

    state = %{state | approvals: %{}, questions: %{}} |> cancel_background_work(:all)
    Enum.reduce(Map.keys(state.nodes), state, fn id, acc -> mark_stopped(acc, id) end)
  end

  # pass 78 ENG-01: the workflow program is a producer too (it admits workers and reports the
  # end); its monitor goes first so its exit is not read as "the runner crashed".
  defp stop_runner(%{runner: pid, runner_ref: ref} = state) when is_pid(pid) do
    if is_reference(ref), do: Process.demonitor(ref, [:flush])
    Process.exit(pid, :shutdown)
    %{state | runner: nil, runner_ref: nil}
  end

  # Spec 39 §1.2: the research closes as stopped; told now, its program admits no more agents
  # while the terminal rows wait (`finish_research/3` says it again; the server is gone then).
  defp stop_runner(%{run: %{kind: "research"}, research: %{id: id}} = state) do
    SwarmCode.Domain.Research.Server.run_finished(id, "stopped")
    state
  end

  defp stop_runner(state), do: state

  # pass 78 ENG-01: the terminal rows of a stop. The flush batch in flight is joined for at most
  # `:stop_flush_join_ms`; one that is still out then is not killed (it may be committing) — the
  # stop waits for it in `finish_pending` and finishes when it lands (`after_flush_landed/2`).
  defp finish_stop(state) do
    case await_flush_task(state, stop_flush_join_ms()) do
      {:settled, state} ->
        finish_stopped(state)

      {:pending, ref, state} ->
        %{
          state
          | finish_pending: %{status: "stopped", result: :stopped, attempts: 0, flush_ref: ref}
        }
    end
  end

  defp finish_stopped(state) do
    case state.run.kind do
      "workflow" -> finish_workflow(state, "stopped", %{})
      "research" -> finish_research(state, "stopped", %{})
      _other -> finish_run(state, "stopped", :stopped)
    end
  end

  # The batch a stop was waiting for landed: the stop finishes now. Any other landing (a timer
  # batch while a busy terminal write waits for `:finish_retry`) changes nothing.
  defp after_flush_landed(%{finish_pending: %{flush_ref: ref}} = state, ref),
    do: %{state | finish_pending: nil} |> finish_stopped() |> stop_or_retry()

  defp after_flush_landed(state, _ref), do: {:noreply, state}

  defp stop_flush_join_ms, do: Application.get_env(:swarm_code_daemon, :stop_flush_join_ms, 2_000)

  defp notify_waiting(state, node_id, kind) do
    if MapSet.member?(state.waiting_notified, node_id) do
      state
    else
      name = SwarmCode.Domain.Conversations.Run.display_name(state.run)
      notify_async(fn -> SwarmCode.Domain.Engine.Notifier.waiting(name) end)

      # pass 72 F9: the project's `notification` hook, as owned work.
      SwarmCode.Domain.Hooks.run_async(
        :notification,
        %{kind: kind, run_id: state.run.id},
        state.project.root_path
      )

      %{state | waiting_notified: MapSet.put(state.waiting_notified, node_id)}
    end
  end

  # Spec 36 §A7: `SwarmCode.Domain.Desktop` asks wx whether the window is active, which
  # is a synchronous round trip into the GUI loop. Run from here that made a
  # stalled wx stall the run's sole state owner — and with it every agent of the
  # run — for as long as it took. It is a notification: it can happen elsewhere.
  defp notify_async(fun) do
    Task.Supervisor.start_child(SwarmCode.Domain.TaskSupervisor, fun)
    :ok
  end

  # pass76 att-notice-parity: one place that turns a finished or failed run of
  # any kind into the OS notice plus the typed in-app notice.
  defp notify_end(state, run_id, status, name, detail, extra \\ %{}) do
    verb = if status == "done", do: "finished", else: "failed"
    text = if detail in [nil, ""], do: "#{name} #{verb}", else: "#{name} #{verb}: #{detail}"

    notify_async(fn -> SwarmCode.Domain.Engine.Notifier.finished(text) end)

    SwarmCode.Domain.Engine.Events.ui_broadcast(
      {:run_notice,
       Map.merge(
         %{
           conversation_id: state.conversation.id,
           run_id: run_id,
           status: if(status == "done", do: :done, else: :failed),
           title: state.conversation.title
         },
         extra
       )}
    )

    :ok
  end

  # pass76 att-run-notices: chat and swarm runs announce a finish or a failure; a
  # run the user stopped says nothing. The OS notice goes out off the run
  # process; the typed event lets the web layer toast a conversation that is
  # not on screen.
  defp notify_run_end(state, %{kind: kind, status: status} = written)
       when kind in ["chat", "swarm"] and status in ["done", "failed"] do
    if written.error_kind != "user_stopped" do
      prompt = String.slice(to_string(state.prompt), 0, 60)

      name =
        if kind == "swarm",
          do: "Swarm",
          else: SwarmCode.Domain.Conversations.Run.display_name(written)

      notify_end(state, written.id, status, name, prompt)
    end

    :ok
  end

  defp notify_run_end(_state, _written), do: :ok

  # ------------------------------------------------------------------ completion

  defp strip_error_kind({:error, kind, msg}) when is_atom(kind), do: {:error, msg}
  defp strip_error_kind(result), do: result

  defp finish_run(state, status, result, error_kind \\ nil) do
    # spec 74 BUGS-19: the turn is over, so is every agent still running or
    # queued under it (a background agent the Lead did not wait for, spec 70
    # C6). They were left `running`/`queued` until the next boot, kept
    # spending, and `cleanup_worktrees/1` removed their trees under them.
    # Idempotent: the `:finish_retry` re-entry finds nothing left to stop.
    state = state |> stop_leftover_agents() |> flush()
    run = state.run
    totals = %{tokens_in: run.tokens_in, tokens_out: run.tokens_out, cost_usd: run.cost_usd}
    conv_id = state.conversation.id

    error_msg =
      case result do
        {:error, msg} -> to_string(msg)
        _ -> ""
      end

    {update, creates} =
      case run.kind do
        # Spec 50 §1.4: a compact run finishes exactly like a chat turn — the text
        # the model produced becomes its one message, with the run's token totals.
        # `tokens_in` is then the history the model was shown and `tokens_out` the
        # summary, which is the `84.2k → 6.1k` the card prints (spec 50 §1.6).
        kind when kind in ["chat", "compact"] ->
          assistant_text = Chunks.to_string(state.assistant_text)
          assistant_reasoning = Chunks.to_string(state.assistant_reasoning)

          text =
            cond do
              String.trim(assistant_text) != "" -> assistant_text
              turn_limit?(run, error_kind) -> ""
              match?({:ok, _}, result) -> elem(result, 1)
              true -> ""
            end

          text = if status == "stopped", do: text <> "\n\n_(stopped)_", else: text
          text = with_stopped_note(text, state.stopped_at_end)

          text =
            if turn_limit?(run, error_kind), do: with_turn_limit_note(text, state), else: text

          update =
            if state.assistant_message do
              attrs =
                totals
                |> Map.put(:content, text)
                |> Map.put(:reasoning, nil_if_blank(assistant_reasoning))

              {state.assistant_message, attrs}
            end

          creates =
            if status == "failed",
              do: [%{conversation_id: conv_id, role: "error", content: error_msg, run_id: run.id}],
              else: []

          {update, creates}

        "swarm" ->
          {role, content} =
            case {status, result} do
              {"done", {:ok, text}} -> {"swarm", text}
              {"failed", _} -> {"error", "Swarm failed: " <> error_msg}
              {"stopped", _} -> {"swarm", "Swarm stopped by user."}
              _ -> {"swarm", ""}
            end

          content = with_stopped_note(content, state.stopped_at_end)

          {nil,
           [
             Map.merge(totals, %{
               conversation_id: conv_id,
               role: role,
               content: content,
               run_id: run.id
             })
           ]}

        # A research run finishes through `finish_research/3`; anything else that
        # ever reaches here must not blow up the run on a missing clause.
        _other ->
          {nil, []}
      end

    # spec 36 §A2: the `flush/1` at the top of this function has already
    # persisted the three totals columns, so repeating them here is a second
    # UPDATE of identical values. The status still has to be written and
    # announced, so the write stays — only the totals drop out of it when
    # `flush_totals/1` has them.
    # spec 67 T30 (G42): why the run failed, as something upstream can branch on.
    # spec 72 B2: all terminal statuses get an error_kind for uniform querying.
    terminal =
      case status do
        "failed" ->
          kind = error_kind || SwarmCode.Domain.LLM.Error.classify(nil, nil, error_msg)
          %{status: status, finished_at: now(), error_kind: to_string(kind)}

        "done" ->
          kind = error_kind || :done
          %{status: status, finished_at: now(), error_kind: to_string(kind)}

        _other ->
          %{status: status, finished_at: now()}
      end

    current_totals = {run.tokens_in, run.tokens_out, run.cost_usd}

    run_attrs =
      if state.totals_written == current_totals,
        do: terminal,
        else: Map.merge(totals, terminal)

    opts =
      [create_messages: creates, touch: conv_id] ++
        if(update, do: [update_message: update], else: []) ++
        case goal_settlement(run, status, error_kind) do
          nil -> []
          pair -> [goal: pair]
        end

    # spec 55 T8 (55a A2): one transaction; the run is marked finished in the same commit
    # as the answer, and announced last (`announce_run/1`).
    case SwarmCode.Domain.Conversations.Writes.finish_turn(run, run_attrs, opts) do
      {:ok, %{run: written}} ->
        state =
          %{state | run: written, run_dirty: true, finish_pending: nil}
          |> retire_checkpoint()
          |> note_totals_written(run_attrs)
          |> cleanup_worktrees()

        notify_run_end(state, written)

        stop_hook(state, written.status)
        state |> announce_run() |> tap(&queue_after_finish/1)

      {:error, :database_busy} ->
        rounds = if state.finish_pending, do: state.finish_pending.attempts, else: 0

        if rounds + 1 >= 4 do
          bytes =
            case update do
              {_m, a} -> byte_size(a.content)
              nil -> 0
            end

          Logger.error(
            "swarm_code: the answer of run #{run.id} could not be written (database busy) — #{bytes} bytes lost"
          )

          state = update_run(state, %{status: "failed", finished_at: now()})

          write_message(%{
            conversation_id: conv_id,
            role: "error",
            content: "The answer could not be stored: database busy",
            run_id: run.id
          })

          # pass76 fix-m4-r2-stop-interrupted (M4-R2-004): the row falls back to
          # `failed`, but a stop the user asked for stays silent.
          if status != "stopped", do: notify_run_end(state, state.run)
          stop_hook(state, "failed")
          %{state | finish_pending: nil} |> announce_run() |> tap(&queue_after_finish/1)
        else
          Process.send_after(self(), :finish_retry, 250)

          %{
            state
            | finish_pending: %{
                status: status,
                result: result,
                error_kind: error_kind,
                attempts: rounds + 1
              }
          }
        end

      {:error, changeset} ->
        Logger.error("swarm_code db write failed: #{inspect(changeset.errors)}")
        state = update_run(state, run_attrs)
        stop_hook(state, status)
        %{state | finish_pending: nil} |> announce_run() |> tap(&queue_after_finish/1)
    end
  end

  # pass 77 D-BUG-2 / D-VER-2: the end of a chat turn asks the queue's one owner to start the
  # next queued message — with no window open as well (`QueueDrain` never runs in this process).
  defp queue_after_finish(%{run: %{kind: "chat"}, queue_drain: true} = state),
    do: SwarmCode.Domain.Engine.QueueDrain.after_finish(state.conversation.id, state.run.id)

  defp queue_after_finish(_state), do: :ok

  # pass 72 F9: the project's `stop` hook — informational, owned by the hooks'
  # task supervisor, never run in this callback.
  defp stop_hook(state, status) do
    SwarmCode.Domain.Hooks.run_async(
      :stop,
      %{status: to_string(status), run_id: state.run.id},
      state.project.root_path
    )
  end

  # Spec 13 §10: nothing used to set a goal to `done`, so the composer kept a
  # goal bar for a goal that had long been reached. A run that finished cleanly
  # closes its goal; a failed or stopped run only pauses it, so ▶ resumes, and so
  # does one that ran out of turns: it is stored as done, but was still working.
  #
  # spec 55 T8: what to write for the goal, decided here, written by `Writes.finish_turn/3`.
  defp goal_settlement(run, status, error_kind \\ nil)

  defp goal_settlement(%{goal_id: goal_id} = run, status, error_kind)
       when is_binary(goal_id) and status in ["done", "failed", "stopped"] do
    case Conversations.get_goal(goal_id) do
      # Only the run that is currently pursuing the goal may close it — a
      # stale run finishing late never touches a goal someone re-started.
      %{status: "active", run_id: rid} = goal when rid in [nil, run.id] ->
        if status == "done" and error_kind != :turn_budget,
          do: {goal, %{status: "done", finished_at: now()}},
          else: {goal, %{status: "paused"}}

      _other ->
        nil
    end
  end

  defp goal_settlement(_run, _status, _error_kind), do: nil

  # spec 74 BUGS-19: every agent that is neither finished nor the root is
  # stopped (`parent_stopped`) and settled; the names, in tree order, are kept
  # for the note on the final message.
  defp stop_leftover_agents(state) do
    leftover =
      for {id, %{kind: "agent", status: status} = node} <- state.nodes,
          id != state.root_node_id,
          status not in @finished do
        node
      end
      |> Enum.sort_by(&(&1.position || 0))

    if leftover == [] do
      state
    else
      state = stop_workers_now(state, "parent_stopped")

      state =
        Enum.reduce(leftover, state, fn node, acc ->
          settle(
            acc,
            node.id,
            {:error, "Agent #{node.name || "agent"} was stopped (the turn ended)"}
          )
        end)

      %{state | stopped_at_end: state.stopped_at_end ++ Enum.map(leftover, &(&1.name || "agent"))}
    end
  end

  # spec 74 BUGS-19: the answer is kept exactly; a marker line is appended, as
  # `_(stopped)_` is.
  defp with_stopped_note(text, []), do: text

  defp with_stopped_note(text, names) do
    note =
      "_(stopped #{length(names)} agent(s) still running when the turn ended: " <>
        Enum.join(names, ", ") <> ")_"

    if String.trim(text) == "", do: note, else: text <> "\n\n" <> note
  end

  # A chat turn, judged or not, that ran out of turns is stored as done. Its answer
  # says that it stopped there: the user reads it, and so does the next turn.
  defp turn_limit?(run, error_kind), do: run.kind == "chat" and error_kind == :turn_budget

  defp with_turn_limit_note(text, state) do
    turns = state.nodes[state.root_node_id].turn

    if String.trim(text) == "",
      do:
        "_(Stopped after #{turns} turns, before an answer was written; send a message to go on.)_",
      else: text <> "\n\n_(Stopped after #{turns} turns; send a message to go on.)_"
  end

  # spec 55 T8: a finish that is waiting for `:finish_retry` keeps the process.
  defp stop_or_retry(%{finish_pending: nil} = state), do: {:stop, :normal, state}
  defp stop_or_retry(state), do: {:noreply, state}

  defp nil_if_blank(text) when is_binary(text) do
    if String.trim(text) == "", do: nil, else: text
  end

  defp nil_if_blank(_), do: nil

  # ------------------------------------------------------------------ workflows

  defp finish_workflow(state, status, attrs) do
    state = flush(state)
    wf = state.workflow.wf
    run = state.run
    totals = %{tokens_in: run.tokens_in, tokens_out: run.tokens_out, cost_usd: run.cost_usd}
    run_attrs = Map.merge(totals, %{status: status, finished_at: now()})

    # spec 55 T9 (55a A3/A9): one transaction, never a bang; totals from the state.
    {wf, state} =
      case SwarmCode.Domain.Conversations.Writes.finish_workflow_run(wf, attrs, run, run_attrs) do
        {:ok, {wf, written}} ->
          {wf, %{state | run: written, run_dirty: true} |> note_totals_written(run_attrs)}

        {:error, :database_busy} ->
          # spec 60 T7: spec 55 5.4 — the run row gets its own retry (`update_run/2` never raises).
          state = warn_busy(update_run(%{state | run: run}, run_attrs), "workflow row")
          {struct(fresh_wf(wf), attrs), state}

        {:error, changeset} ->
          Logger.error("swarm_code db write failed: #{inspect(changeset.errors)}")
          {struct(fresh_wf(wf), attrs), %{state | run: struct(run, run_attrs), run_dirty: true}}
      end

    state = put_in(state.workflow.wf, wf)

    state =
      put_node(state, state.root_node_id, %{
        status: root_status(status),
        detail: wf.pause_message || wf.gate_question,
        finished_at: now()
      })

    state = if status in ["done", "failed", "stopped"], do: stop_workers_now(state), else: state

    post_workflow_message(state, wf, status, totals)

    state = cleanup_worktrees(state)
    SwarmCode.Domain.Workflows.broadcast(state.conversation.id, wf)
    # spec 74 BUGS-20: a flush, not a bare `{:run_updated}`: the root's
    # terminal status and the stopped workers were put after the only flush and
    # never broadcast (the caller stops this process, and `terminate/2` only
    # writes). `run_dirty` is set on every branch above, so the flush sends
    # the node upserts first and then `{:run_updated}` — once.
    state = flush(state)

    if status in ["done", "failed"] do
      notify_end(state, state.run.id, status, "Workflow #{wf.display_name}", nil)
    end

    if status == "done" and wf.auto_continue, do: continue_assistant(state, wf)

    state
  end

  # Spec 24 §3.4: the research twin of `finish_workflow/3`. It never writes a
  # transcript message — the research's own page is where the result lives.
  defp finish_research(state, status, attrs) do
    # Spec 39 §1.2: whoever stops the run — ⌘Q, Engine.stop_all/1, the pane —
    # the research closes with the same status instead of "crashing" when its
    # awaits come back dead.
    SwarmCode.Domain.Research.Server.run_finished(state.research.id, status)
    state = flush(state)
    run = state.run
    totals = %{tokens_in: run.tokens_in, tokens_out: run.tokens_out, cost_usd: run.cost_usd}
    run_attrs = Map.merge(totals, %{status: status, finished_at: now()})

    # spec 55 T9 (55a A3/A9): the retried transaction; totals from the state.
    state =
      case SwarmCode.Domain.Conversations.Writes.finish_turn(state.run, run_attrs,
             touch: state.conversation.id
           ) do
        {:ok, %{run: run}} ->
          %{state | run: run, run_dirty: true} |> note_totals_written(run_attrs)

        {:error, _} ->
          update_run(state, run_attrs)
      end

    state =
      state
      |> put_node(state.root_node_id, %{
        status: root_status(status),
        detail: attrs[:detail],
        finished_at: now()
      })
      |> stop_workers_now()
      |> cleanup_worktrees()

    # spec 74 BUGS-20: as in `finish_workflow/3` — the root's terminal status
    # and the stopped workers go out before `{:run_updated}`.
    state = flush(state)

    if status in ["done", "failed"] do
      prompt = String.slice(to_string(state.run.prompt), 0, 60)

      # A research owns a hidden conversation, so the toast opens its page instead.
      notify_end(state, state.run.id, status, "Deep research", prompt, %{
        title: "Deep research",
        path: "/research/#{state.research.id}"
      })
    end

    state
  end

  defp stop_workers_now(state, error_kind \\ "user_stopped") do
    # Spec 51 §2.7: a released slot must not admit the next queued worker of a
    # run that is ending — `kill_agent/2` → `release_slot/2` → `start_queued/1`
    # used to start an AgentServer (and a `git worktree add`) that terminate/2
    # shut down 100 ms later.
    state = %{state | queue: []}

    Enum.reduce(Map.keys(state.nodes), state, fn id, acc ->
      case acc.nodes[id] do
        %{status: s} when s in @finished -> acc
        %{kind: "agent"} -> acc |> kill_agent(id) |> mark_stopped(id, error_kind)
        _ -> mark_stopped(acc, id, error_kind)
      end
    end)
  end

  # spec 74 BUGS-20: the fallback struct of a finish whose row write failed is
  # built on the newest row there is, not on the boot-time copy.
  defp fresh_wf(wf) do
    SwarmCode.Domain.Workflows.get_run(wf.run_id) || wf
  rescue
    _ -> wf
  end

  defp root_status("done"), do: "done"
  defp root_status("failed"), do: "failed"
  defp root_status(_other), do: "stopped"

  # Spec 51 §1.2: `create_message/1` no longer raises when a writer holds the
  # lock past `busy_timeout`; a lost final message is at least in the log.
  defp write_message(attrs) do
    case Conversations.create_message(attrs) do
      {:ok, _message} = ok ->
        ok

      {:error, :database_busy} = busy ->
        Logger.warning("swarm_code: message not written: database busy")
        busy

      {:error, _reason} = error ->
        error
    end
  end

  defp post_workflow_message(state, wf, status, totals) do
    conv_id = state.conversation.id

    case status do
      "done" ->
        write_message(
          Map.merge(totals, %{
            conversation_id: conv_id,
            role: "workflow",
            content: workflow_summary(wf),
            run_id: state.run.id
          })
        )

      "failed" ->
        write_message(%{
          conversation_id: conv_id,
          role: "error",
          content: "Workflow #{wf.display_name} failed: " <> to_string(wf.pause_message),
          run_id: state.run.id
        })

      "stopped" ->
        write_message(%{
          conversation_id: conv_id,
          role: "workflow",
          content: "Workflow #{wf.display_name} stopped.",
          run_id: state.run.id
        })

      _ ->
        :ok
    end
  end

  @doc false
  def workflow_summary(wf) do
    case wf.result && Jason.decode(wf.result) do
      {:ok, %{"summary" => summary}} when is_binary(summary) ->
        summary

      {:ok, value} ->
        "```json\n" <> Jason.encode!(value, pretty: true) <> "\n```"

      _ ->
        "Workflow #{wf.display_name} finished."
    end
  end

  defp continue_assistant(state, wf) do
    # pass 80 E2: the row as it is now, as the compaction chain and every resume read it;
    # `state.conversation` is the struct of the last launch or resume.
    case Conversations.get(state.conversation.id) do
      nil ->
        :ok

      conversation ->
        if SwarmCode.Domain.Engine.chat_run_ids(conversation.id) == [] do
          text = "[workflow #{wf.display_name} finished]\n" <> workflow_summary(wf)

          # CLI: the turn records the workflow as its launcher, as `start_swarm`
          # does for a swarm, so a headless `-p` follows it.
          SwarmCode.Domain.Engine.start_chat_turn(conversation, text, [],
            store_user: false,
            launched_by_run_id: state.run.id,
            approval_mode: Map.get(state, :approval_override)
          )
        end
    end
  end

  # A resumed workflow run keeps the nodes of its earlier attempts.
  defp load_nodes(state) do
    # spec 60 T4: finished ops boot light, as a fresh run keeps them after its flush.
    # pass 77 D-ARCH-3: the blob columns of those ops are not read at all (`boot_light/1`
    # still makes the same rows light, so the outcome is identical).
    nodes =
      state.run.id
      |> Conversations.list_nodes_for_boot(@finished, Node.whole_ops())
      |> Enum.map(&boot_light/1)

    children =
      Enum.reduce(nodes, %{}, fn node, acc ->
        Map.update(acc, node.parent_id, [node.id], &[node.id | &1])
      end)

    position = nodes |> Enum.map(& &1.position) |> Enum.max(fn -> 0 end)

    {totals, tokens_in, tokens_out, totals_cost} =
      Enum.reduce(nodes, {%{}, 0, 0, nil}, fn node, {acc, sum_in, sum_out, sum_cost} ->
        if node.kind == "agent" do
          node_in = node.tokens_in || 0
          node_out = node.tokens_out || 0
          cost = node.cost_usd

          {Map.put(acc, node.id, {node_in, node_out, cost}), sum_in + node_in, sum_out + node_out,
           Pricing.add(sum_cost, cost)}
        else
          {acc, sum_in, sum_out, sum_cost}
        end
      end)

    %{
      state
      | nodes: Map.new(nodes, &{&1.id, &1}),
        children: children,
        position: position,
        totals: totals,
        tokens_in: tokens_in,
        tokens_out: tokens_out,
        totals_cost: totals_cost,
        totals_written: {state.run.tokens_in || 0, state.run.tokens_out || 0, state.run.cost_usd},
        stripped: MapSet.union(state.stripped, MapSet.new(for n <- nodes, light?(n), do: n.id))
    }
    |> restore_one_shot()
  end

  # What was charged to the run outside its agents (`add_usage/3`, or `Writes.add_run_usage/4`
  # while it was parked) is in no node: it is what the row has over the sum of its agents. Without
  # it the next totals write would take it off the row again. A row that is behind its agents
  # gives nothing, so a figure is never lower than either of the two and nothing counts twice.
  defp restore_one_shot(%{totals_written: {row_in, row_out, row_cost}} = state) do
    entry = %{
      tokens_in: max(row_in - state.tokens_in, 0),
      tokens_out: max(row_out - state.tokens_out, 0),
      cost_usd: cost_over(row_cost, state.totals_cost)
    }

    if entry == %{tokens_in: 0, tokens_out: 0, cost_usd: nil},
      do: state,
      else: bump_totals(state, :one_shot, entry)
  end

  defp cost_over(row, nil), do: row
  defp cost_over(nil, _agents), do: nil

  # Rounded as `Pricing.add/2` does: a difference that is only the float's is no charge.
  defp cost_over(row, agents) do
    rest = Float.round(row - agents, 6)
    if rest > 0, do: rest
  end

  # spec 60 T4: a resumed run holds finished ops in the shape a fresh run keeps after its flush
  # (`drop_finished_text/2`); the rows are untouched.
  defp light?(%{kind: "op", status: s, op_type: t}),
    do: s in @finished and t not in Node.whole_ops()

  defp light?(_node), do: false

  defp boot_light(node) do
    if light?(node),
      do: %{Node.light(node) | result: nil, detail: nil, input: nil, error: nil},
      else: node
  end

  # The single announcement of a terminal run write: it is broadcast here, in
  # order, and the dirty flag is cleared so the next flush does not repeat it.
  defp announce_run(state) do
    Events.broadcast(state.conversation.id, {:run_updated, state.run})
    # spec 74 EFFICIENCY-4: the row it carries has the current totals.
    %{state | run_dirty: false, totals_dirty: false}
  end

  # Spec 33 §4: the silent writer. This process announces the run itself, from
  # the flush, after the node and delta events of the same slice.
  defp update_run(state, attrs) do
    # Spec 54 §1.1 (54a A1): retried, never raised. A terminal run row that the
    # database refuses is the one the boot sweep settles; the process must not
    # die here and take its agents with it.
    case Conversations.with_busy_retry(fn -> Conversations.update_run_row(state.run, attrs) end) do
      {:ok, run} ->
        %{state | run: run, run_dirty: true} |> note_totals_written(attrs)

      {:error, :database_busy} ->
        state = state |> warn_busy("run row") |> owe_run_row(attrs)
        %{state | run: struct(state.run, attrs), run_dirty: true}

      {:error, cs} ->
        Logger.error("swarm_code db write failed: #{inspect(cs.errors)}")
        %{state | run: struct(state.run, attrs), run_dirty: true}
    end
  end

  # pass 78 fix R7: a workflow or research finish (and a chat's last-resort `failed`) falls back
  # to this writer when its transaction is refused. When this is refused too, the status lived
  # only in memory: the process then ended `:normal`, `terminate/2` saw a terminal run and
  # wrote nothing, and the row said `running` until the next boot. The row as it is stored and
  # the terminal columns are kept, and `write_terminal/2` writes them inside its own budget.
  defp owe_run_row(state, attrs) do
    attrs = Map.new(attrs)

    if terminal?(%{status: attrs[:status]}) do
      # The first refusal has the row as it is stored; a later one only adds columns.
      {row, owed} = state.run_row_owed || {state.run, %{}}
      %{state | run_row_owed: {row, Map.merge(owed, attrs)}}
    else
      state
    end
  end

  # `run_finished` and the workflow paths persist the totals themselves; without
  # this the next flush wrote the same three columns again (spec 20 review).
  defp note_totals_written(state, attrs) do
    if Enum.any?([:tokens_in, :tokens_out, :cost_usd], &Map.has_key?(Map.new(attrs), &1)) do
      %{
        state
        | totals_written: {state.run.tokens_in, state.run.tokens_out, state.run.cost_usd}
      }
    else
      state
    end
  end

  # ------------------------------------------------------------------ approvals (spec 66)

  # T21: the same teardown `handle_call(:stop, …)` does, from a cast.
  defp stop_after_deny(state), do: state |> stop_everything() |> stop_or_retry()

  # What an approval asked for without its text shows: the node's stored input,
  # which is whole only up to 8 KB. The operations send the text of the whole call.
  defp approval_text_of(state, node_id) do
    case Jason.decode(node_input(state, node_id)) do
      {:ok, %{} = args} ->
        SwarmCode.Domain.Engine.PendingInteractions.approval_text(
          state.nodes[node_id].op_type || "",
          args
        )

      _other ->
        words = "awaiting approval"
        %{card: words, full: words, path: nil, bytes: byte_size(words)}
    end
  end

  # T5: the family the fourth pill would remember, or nil when there is nothing
  # safe to remember — a dangerous command is never offered the pill.
  defp approval_prefix(state, node_id, safety) do
    with false <- safety in [:dangerous, :rule],
         %{op_type: "run_command"} <- state.nodes[node_id],
         command when is_binary(command) and command != "" <- node_command(state, node_id),
         prefix when prefix != "" <- SwarmCode.Domain.Tools.CommandSafety.prefix(command) do
      prefix
    else
      _other -> nil
    end
  end

  # T5: the project already said yes to this family of commands.
  #
  # spec 67 T11 (B4): and to running it where the family was approved. The
  # remembered prefix is the command's first segment; `run_command`'s `workdir`
  # moves that same command into any directory under the project root, which
  # the pill never showed and the user never agreed to.
  defp auto_approved?(state, node_id) do
    with %{op_type: "run_command"} <- state.nodes[node_id],
         command when is_binary(command) and command != "" <- node_command(state, node_id),
         true <- node_workdir(state, node_id) in [nil, ""],
         [_ | _] = prefixes <- project_prefixes(state) do
      SwarmCode.Domain.Tools.CommandSafety.prefix(command) in prefixes
    else
      _other -> false
    end
  end

  # Spec 75 §11.1: approving a mission's plan pre-approves its commands. True
  # only for an `:execute` request of a `run_command` op (an MCP tool's
  # `:execute` call keeps asking) whose owning agent was launched
  # with `allow_commands: true` by the BUILTIN mission workflow. The workflow
  # row is the one this RunServer already holds (`state.workflow.wf`), so a
  # user or model-authored workflow — even one named "mission" — gets nothing.
  # The caller keeps `safety != :dangerous` in front of this.
  defp mission_commands_allowed?(state, node_id, :execute) do
    with %{definition_name: "mission", scope: "builtin"} <-
           get_in(Map.get(state, :workflow) || %{}, [:wf]),
         %{op_type: "run_command", parent_id: agent_id} when is_binary(agent_id) <-
           state.nodes[node_id],
         %{spec: %{allow_commands: true}} <- state.agents[agent_id] do
      true
    else
      _other -> false
    end
  end

  defp mission_commands_allowed?(_state, _node_id, _permission), do: false

  # spec 67 T11 (B22): the set `:always` holds `{permission, op_type}` pairs —
  # "every call of *this tool* in this run", which is what the pill says.
  defp always_key(state, node_id, permission) do
    case state.nodes[node_id] do
      %{op_type: op_type} when is_binary(op_type) -> {permission, op_type}
      _other -> {permission, nil}
    end
  end

  # spec 67 T11 (G39): how many sub-agents this run has opened, finished ones
  # included — the cap is on what a run may spend, not on what it runs at once
  # (`max_live` is that).
  defp sub_agents(state) do
    Enum.count(state.agents, fn {_id, agent} -> Map.get(agent.spec, :role) == "sub" end)
  end

  # spec 72 A3: look up a model name against the configured providers.
  defp resolve_model_name(name, state) do
    # First try as a "provider_id|model" option string
    case Providers.parse_option(name) do
      {provider_id, model} ->
        case Providers.get_cached(provider_id) do
          nil -> nil
          provider -> %{provider: provider, model: model}
        end

      nil ->
        # Try matching just the model name against known provider models
        settings = state.settings

        # spec 72 R12: the cached list (invalidated by Providers.broadcast/0),
        # not a Repo.all inside the state owner's start_agent call.
        Enum.find_value(
          SwarmCode.Domain.Cache.fetch({:providers, :all}, &Providers.list/0),
          fn provider ->
            if name in (provider.models || []) do
              %{provider: provider, model: name}
            end
          end
        ) ||
          case Providers.parse_option(Providers.option(settings.default_chat_provider_id, name)) do
            {provider_id, ^name} ->
              case Providers.get_cached(provider_id) do
                nil -> nil
                provider -> %{provider: provider, model: name}
              end

            _ ->
              nil
          end
    end
  end

  # spec 72 A3: effort resolution order:
  # 1. explicit per-spawn override
  # 2. agent definition's effort
  # 3. the run's effort
  defp resolve_agent_effort(override, agent_def, state) do
    cond do
      is_binary(override) and override in ~w(low medium high xhigh max) ->
        override

      agent_def != nil and is_binary(agent_def.effort) ->
        agent_def.effort

      true ->
        state.effort
    end
  end

  # spec 67 T11 (B9): what the server itself offered on the card.
  defp node_prefix(state, node_id) do
    case state.nodes[node_id] do
      %{approval_prefix: prefix} when is_binary(prefix) -> prefix
      _other -> nil
    end
  end

  defp node_input(state, node_id) do
    case state.nodes[node_id] do
      %{input: input} when is_binary(input) -> input
      _other -> ""
    end
  end

  # spec 68 T7: decode once instead of separately for command and workdir.
  defp node_decoded_input(state, node_id) do
    case Jason.decode(node_input(state, node_id)) do
      {:ok, map} when is_map(map) -> map
      _other -> %{}
    end
  end

  defp node_command(state, node_id) do
    Map.get(node_decoded_input(state, node_id), "command")
  end

  defp node_workdir(state, node_id) do
    Map.get(node_decoded_input(state, node_id), "workdir")
  end

  # Read live: a prefix approved in this run applies to the next op of the same
  # run, and `Projects.update/2` drops the cached copy for every other window.
  defp project_prefixes(state) do
    project = SwarmCode.Domain.Projects.get_cached(state.project.id) || state.project
    Map.get(project, :auto_approve_prefixes) || []
  end

  # spec 67 T11 (B23): a conversation without a project runs on
  # `Projects.scratch!/0`, and Settings lists only `scratch == false` — a family
  # remembered there could never be seen, reviewed or forgotten, and it applied
  # to every project-less conversation for ever. It is approved this once.
  defp remember_prefix(%{project: %{scratch: true}} = state, _prefix), do: state

  defp remember_prefix(state, prefix) do
    project = SwarmCode.Domain.Projects.get_cached(state.project.id) || state.project
    known = Map.get(project, :auto_approve_prefixes) || []

    if prefix in known do
      state
    else
      case SwarmCode.Domain.Projects.update(project, %{auto_approve_prefixes: known ++ [prefix]}) do
        {:ok, updated} -> %{state | project: updated}
        {:error, _changeset} -> state
      end
    end
  end
end
