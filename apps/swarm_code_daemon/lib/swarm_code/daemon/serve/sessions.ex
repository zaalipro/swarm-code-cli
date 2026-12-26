defmodule SwarmCode.Daemon.Serve.Sessions do
  @moduledoc """
  pass 89a: `ncode serve`'s sessions table and its lobby backend.

  The master nonce of `daemon.json` admits a *lobby* connection whose only
  capability is `session`. On the lobby:

  - `session.open` opens the project and conversation it names and starts one
    `PersistedBackend` for them (claiming the conversation, `Serve.Claim`). It
    answers that session's own nonce and source epoch, and the client connects
    again with them. A fresh epoch per session keeps the clients' wire request
    ids apart.
  - `run.pending` answers `RunProcesses.pending?/1`, which an attached
    `ncode -p` asks while a finished workflow may still be starting its
    continuation.
  - `profile.v1` also carries the managed service status and the epoch-bound
    `if_idle` update. Only a foreground owner accepts an update. The table
    fences admission before the reply, then notifies that owner at EOF or
    after a bounded wait; the owner performs the normal ordered close.

  Opens, the rollback of an open nobody waits for any more, and the stop of a
  retiring backend run one at a time, in order, in one lane of owned tasks:
  an open never meets a half-stopped backend of its conversation. Each open
  has a deadline a little before its request's `timeout_ms` (the Service's
  call gives up then): a caller still waiting at it hears
  `session_unavailable` once. If the caller left or the deadline passed, a
  successful open that created its conversation is rolled back before the
  next job (backend stopped, unused conversation or project discarded).
  For an existing conversation the backend stays as a session without a
  client so it can drain the queue. The default opener `open_session/3` may
  return `{:held, pid, id, session}`; `discard:` defaults to
  `discard_unadopted/1` (the F1 guard). See `start_link/1`.

  A stop or rollback that fails is tried
  once more, then the table stops the backend itself (a lane job too, so no
  callback of the table waits for a backend's shutdown), and again every
  `idle_check_ms` while that fails: a backend the table decided to stop stays
  in its care until it is gone, and a rollback's discard runs once it is.

  An answered open reserves its session for its own client until that
  client's first hello (pass 89a admission lane, A2; owner decision Q3: the
  newest opener is refused). Until then the session is *awaiting*: it is
  not reattachable, so a later open of its conversation is
  `conversation_busy` and an open that names none (`skip_held`) passes it
  over. The reservation ends with the first admission, or with the grace
  (G5: a client that never comes), and then that open's nonce admits
  nobody any more: the session is like any other nobody is connected to
  (reusable with a later open's own nonce, or retired). A client that was
  admitted once keeps its nonce (it may reconnect) until the backend ends or
  a later open reuses it: that open's nonce then takes its place (F117,
  `attach/5`).

  An open of a conversation held by a backend of this table that no client is
  connected to (a client that left while its runs go on, an `ncode -p` run
  again within the grace) reattaches:

  - When that backend shows the conversation and was opened with the same
    approval mode and extra read folders (`PersistedBackend.reusable?/4`), it
    is reused: the open answers a fresh nonce and source epoch bound to it,
    and nothing it owns stops (a `!cmd`, a settings job or task, a drain of
    any conversation). The new nonce replaces the one the backend admitted
    (F117): one session at a time drives a backend, so two opens of a
    conversation never share its conversation switches; the reuse is
    reserved for its opener like a new session. A reuse is decided
    on what the backend said while nobody was admitted to it; an admission
    in between (a client that came, maybe switched, and left) voids it, and
    the open looks again (F118). A session with its own approval mode is
    refused a queued conversation here too (F119).
  - Otherwise it is retired and the same conversation opened again: the
    claim passes, and the new backend drains the conversation's queue. Only
    a holder that still holds that conversation and owns nothing a stop
    would end or lose hands over (`PersistedBackend.handoff?/3`: no `!cmd`,
    no settings job or task, no queue work of another conversation).
    A failed journal and put-back leaves the only copy here, so even that
    conversation must wait; so does a prompt held in memory whose put-back is
    still being retried (gate C, E30).
    The open's task asks first; a lane job asks again once the holder admits
    nobody, and only its yes queues the holder's stop (an ordinary stop job:
    tried again, then forced). A holder that says no there, or whose answer
    never came, was not stopped: it keeps its nonces and its grace, and the
    open runs again. The handoff is the open's (phase gate A, G2): an open
    that left before the decision (its caller gone, its deadline passed)
    makes it a no; once the stop is decided the open runs even if nobody
    waits for it any more.

  A late open (its caller gone or its deadline passed) whose backend took
  over a conversation that existed before it (`created.conversation`
  false) keeps that backend as a session nobody is connected to, which
  drains the conversation's queue and is reused or retired after its grace;
  one that created its conversation is rolled back as above (G2).

  Capacity (G1): `max_sessions` (`default_max_sessions/0` when absent) bounds the
  backends, counted as the sessions plus the backends of rollbacks still to
  stop, and only an open that would start a new backend is refused
  `capacity_exceeded` (a reuse or a handoff takes no slot). At the limit an
  open whose wait saw a session's retirement decided (its grace check said
  yes, its stop queued behind the open) runs again right behind that stop,
  asking nobody. Otherwise it first asks `retirable?` (in its task) of the
  sessions nobody is connected to and no open has reserved, oldest
  client-less first, while its deadline allows; the first that says yes (no
  live run, chain, held or queued work, nothing it owns) is stopped like a
  retirement and the open runs again right behind it, once (pass 89a
  capacity sweep). A session still in its grace is taken that way too: the
  grace only keeps it for a client that might come back. Opens queued or
  running are bounded apart, at twice `max_sessions`; past that an open is
  refused `capacity_exceeded` at once. The backends supervisor's own
  `{:error, :max_children}` is the same refusal.

  An in-session switch (`conversation.open`, `/resume`) never goes through
  the table: the backend asks `idle_holder?/2` (a table this process owns
  and writes) only to choose its refusal (A1): for an idle holder, a job of
  the backend asks that holder's own facts and the words name what opens
  the conversation (`PersistedBackend.resume_words/2`).

  An open that names no conversation (`skip_held`, E35) never answers busy
  for one it did not name: a pick lost before its backend starts makes the
  scan go on after it, in the open's task; a pick lost in the table (a
  client came to its holder, or the holder declined the handoff at the
  commit) makes the open run again as it came. Both are bounded by the
  scan's page budget (`@skip_pages`) and the open's deadline. Only a
  committed handoff pins the conversation the scan picked (F107).

  A holder with a connected client, or one outside this table, is
  `conversation_busy`, before the open's configuration is checked (F120:
  the default opener is told which holders could be reattached).

  The table admits each hello (`admit/2`, called from the connection's
  process). It monitors the connections of each session. A session whose last
  connection has gone, or that nobody joined, retires once its grace has
  passed and `retirable?` (asked of the backend, from an owned task) says
  yes. Runs belong to the domain's `RunSupervisor`: a client leaving, and a
  backend retiring, stop nothing.

  The environment kept is only `SWARM_*`, `NCODE_*`, `OPENAI_*` and
  `ANTHROPIC_*` (what the session configuration reads); it and every queued
  job are redacted from the process status. Logs name a category, never a
  nonce, a path or a reason's text.
  """
  use GenServer
  require Logger

  alias SwarmCode.Daemon.Serve.{Claim, Profile}
  alias SwarmCode.Daemon.Service
  alias SwarmCode.Daemon.Service.{LiveRuns, PersistedBackend, QueueRecovery, RunProcesses}
  alias SwarmCode.Daemon.Service.{SessionConfiguration, SessionSelection}
  alias SwarmCode.Domain
  alias SwarmCode.Domain.Conversations.{Conversation, Message}
  alias SwarmCode.Domain.Projects.Project
  alias SwarmCode.Domain.Tools.BackgroundProcs
  alias SwarmCode.Domain.Tools.Path, as: ProjectPath
  alias SwarmCode.Protocol.{Envelope, ServiceRequest}

  import Ecto.Query, only: [from: 2]

  @max_sessions 32
  @grace_ms 30_000
  @idle_check_ms 5_000
  @retire_call_ms 5_000
  @admit_call_ms 1_000
  @activity_ms 250
  @update_ack_ms 2_000
  # An open answers this long before its request's own timeout at most.
  @deadline_margin_ms 250
  # GB4/E35: an open that names no conversation scans the project's
  # conversations this many rows a page, at most this many pages (a lost
  # pick, or a look again from the table, costs a page too).
  @skip_page 50
  @skip_pages 20
  @env_prefixes ~w(SWARM_ NCODE_ OPENAI_ ANTHROPIC_)
  @setup_reasons [:provider_required, :model_required, :endpoint_required]
  @refusals [
    :conversation_not_found,
    :conversation_ambiguous,
    :conversation_busy,
    :effort_conflict,
    :invalid_project,
    :provider_required,
    :endpoint_required,
    :model_required,
    :unknown_model,
    :untrusted_approval,
    :capacity_exceeded,
    :session_unavailable
  ]

  @doc """
  Starts the table. `opts`: `tasks:` (a `Task.Supervisor`), `backends:` (a
  `DynamicSupervisor`), `nonce:` (the lobby's) and `source_epoch:`, required;
  `max_sessions:`, `grace_ms:`, `idle_check_ms:` and `env:` (the provider env
  kept, `System.get_env/0` when absent); and, for tests, `opener:`,
  `backend_spec:`, `discard:`, `setup_words:`, `retirable?:`, `handoff?:`,
  `reuse?:`, `pending?:` and `stop_fence:` (`(backend, kind)` answering `:ok`
  or `:kept`; `PersistedBackend.fence_stop/3` by default, so a test whose
  backends stand in for it passes its own).

  The opener defaults to `open_session/3`: `(params, env, reattachable)`
  answering `{:ok, session}`, `{:held, pid, conversation_id, session}` (a
  conversation a holder of `reattachable` has, configured for this open, so
  the table may reuse or retire that holder), `{:held, pid, conversation_id}`,
  `{:held, pid}` or `{:error, reason, detail}`; a 2-arity opener
  `(params, env)` is called without the holders. `discard:` defaults to
  `discard_unadopted/1`, which discards what an open created only while no
  other session holds it and it has no messages; passing
  `SessionSelection.discard/1` instead would drop that guard (F1), so tests
  inject only a recorder.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, hibernate_after: 15_000)

  @doc """
  Admits a hello's nonce: the lobby, one session, or `:error`.

  The nonce is the hello's own, unchecked: anything but a wire nonce (43
  base64url characters, 32 bytes) is `:error` without asking the table. The
  table answers within #{@admit_call_ms} ms or the answer is `:error` (the
  Service gives `admit` that long).
  """
  @spec admit(pid(), term()) :: {:ok, map()} | :error
  def admit(server, nonce) when is_pid(server) do
    if Envelope.nonce?(nonce),
      do: GenServer.call(server, {:admit, nonce}, @admit_call_ms),
      else: :error
  catch
    :exit, _reason -> :error
  end

  def admit(_server, _nonce), do: :error

  @doc false
  def profile_status(server, epoch) do
    # Advisory inventories run in the connection's request worker. A set of
    # slow probes must not spend successive hello deadlines in the lobby.
    case GenServer.call(server, {:profile_status, epoch}) do
      {:inventory, info, tasks, backends} ->
        activity = if runtime_idle?(tasks, backends), do: "idle", else: "busy"
        {:ok, Map.put(info, "update", activity)}

      result ->
        result
    end
  end

  @doc "How many sessions have a backend (retiring ones included)."
  @spec count(pid()) :: non_neg_integer()
  def count(server), do: GenServer.call(server, :count, 5_000)

  @doc """
  pass 89a (A1): whether `holder` is a backend of the table whose idle set
  is `table` (`serve_idle:` in the backend's options) that no client is
  connected to and no open has reserved: a lobby open of its conversation
  (`ncode --resume ID`) reattaches it. A read of the table's own ETS, never
  a call, so a backend's callback may ask it. `false` for anything else,
  a table that is gone included.
  """
  @spec idle_holder?(:ets.tid() | nil, pid() | nil) :: boolean()
  def idle_holder?(table, holder) when is_pid(holder) and table != nil do
    match?([{^holder, true}], :ets.lookup(table, holder))
  rescue
    ArgumentError -> false
  end

  def idle_holder?(_table, _holder), do: false

  @doc """
  pass 89a (T8-F1): `ncode serve`'s close, before it stops the runs. Asks
  every live backend under the backends supervisor to stop draining its
  queue (`PersistedBackend.quiesce/2`), all at once, within one overall
  bound of `timeout` ms. A backend that is gone or does not answer is
  counted; one warning names the count only. `{:error, :timeout}` when any
  did not answer (or the table or the supervisor did not), else `:ok`. The
  table's callback only names the supervisor: the calls run in the caller.

  The table first sets its closing flag (T8-F1 round 2; under `ncode serve`
  the close has already set it, gate C GCS4), which every
  backend it starts afterwards reads in its `init/1` (`serve_closing:`), so
  an open already in the lane (a handoff whose caller left, among them)
  starts a backend that never drains either. The flag is set before the
  backends are listed, and the supervisor starts a child (its `init/1`
  included) inside its own callback, so a backend is either listed here or
  reads the flag set.
  """
  @spec quiesce(pid(), pos_integer()) :: :ok | {:error, :timeout}
  def quiesce(server, timeout) when is_integer(timeout) and timeout > 0 do
    deadline = System.monotonic_time(:millisecond) + timeout

    task =
      Task.async(fn ->
        try do
          backends = GenServer.call(server, :quiesce, left(deadline))

          pids =
            for {_id, pid, _type, _modules} <- DynamicSupervisor.which_children(backends),
                is_pid(pid),
                do: pid

          {:ok, pids}
        catch
          # Gate C (OOS05): any kind, so a raise ends this linked worker
          # with an answer, never the caller (the serve's close) through
          # the link.
          _kind, _reason -> :failed
        end
      end)

    # A task the bound cut short is killed (unlinked first), never left behind.
    case Task.yield(task, left(deadline)) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, pids}} -> quiesce_all(pids, deadline)
      _failed -> quiesce_failed("its sessions could not be listed")
    end
  end

  defp quiesce_all(pids, deadline) do
    tasks =
      Enum.map(pids, fn pid ->
        Task.async(fn ->
          try do
            PersistedBackend.quiesce(pid, left(deadline))
          catch
            :exit, {:timeout, _} -> :timeout
            :exit, _gone -> :gone
            # Gate C (OOS05): not confirmed, and never the caller's end.
            _kind, _reason -> :timeout
          end
        end)
      end)

    results =
      tasks
      |> Task.yield_many(left(deadline))
      |> Enum.map(fn {task, result} -> result || Task.shutdown(task, :brutal_kill) end)
      |> Enum.map(fn
        {:ok, :ok} -> :ok
        {:ok, :gone} -> :gone
        _other -> :timeout
      end)

    missed = Enum.count(results, &(&1 != :ok))
    timeouts = Enum.count(results, &(&1 == :timeout))

    if missed > 0,
      do:
        Logger.warning(
          "ncode serve: #{missed} session(s) did not confirm they stopped taking queued prompts"
        )

    if timeouts > 0, do: {:error, :timeout}, else: :ok
  end

  defp quiesce_failed(words) do
    Logger.warning("ncode serve: #{words} to stop taking queued prompts")
    {:error, :timeout}
  end

  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  @doc "The `max_connections` a Service needs for `max_sessions` sessions."
  @spec max_connections(pos_integer()) :: pos_integer()
  def max_connections(max_sessions), do: 2 * max_sessions + 16

  @doc false
  @spec default_max_sessions() :: pos_integer()
  def default_max_sessions, do: @max_sessions

  @impl true
  def init(opts) do
    nonce = Keyword.fetch!(opts, :nonce)

    {:ok,
     %{
       profiles: %{},
       version: opts[:version],
       update_owner: opts[:update_owner],
       installation: opts[:installation],
       update_ack: nil,
       tasks: Keyword.fetch!(opts, :tasks),
       backends: Keyword.fetch!(opts, :backends),
       lobby: %{digest: digest(nonce), source_epoch: Keyword.fetch!(opts, :source_epoch)},
       opener: Keyword.get(opts, :opener, &open_session/3),
       backend_spec: Keyword.get(opts, :backend_spec, &backend_spec/4),
       discard: Keyword.get(opts, :discard, &discard_unadopted/1),
       env: opts |> Keyword.get_lazy(:env, &System.get_env/0) |> session_env(),
       setup_words: Keyword.get(opts, :setup_words, fn _reason -> nil end),
       retirable?:
         Keyword.get(opts, :retirable?, &PersistedBackend.retirable?(&1, @retire_call_ms)),
       handoff?:
         Keyword.get(opts, :handoff?, &PersistedBackend.handoff?(&1, &2, @retire_call_ms)),
       reuse?:
         Keyword.get(opts, :reuse?, &PersistedBackend.reusable?(&1, &2, &3, @retire_call_ms)),
       pending?: Keyword.get(opts, :pending?, &RunProcesses.pending?/1),
       # Gate C round 3 (E30): a stop decided on `handoff?`/`retirable?` asks
       # the backend again in its own callback, which fences its drains when
       # it still may stop (`job_work/2`).
       stop_fence:
         Keyword.get(opts, :stop_fence, &PersistedBackend.fence_stop(&1, &2, @retire_call_ms)),
       grace_ms: Keyword.get(opts, :grace_ms, @grace_ms),
       idle_check_ms: Keyword.get(opts, :idle_check_ms, @idle_check_ms),
       max: Keyword.get(opts, :max_sessions, @max_sessions),
       # pass 89a (T8-F1 round 2): set once by `quiesce/2`; a backend started
       # after that reads it in its init and never drains its queue. Gate C
       # (GCS4): the stack makes it (`closing:`) and the serve's close sets
       # it first (`Stack.quiesce/1`), without this table's answer.
       closing: Keyword.get_lazy(opts, :closing, fn -> :atomics.new(1, []) end),
       # pass 89a (A1): backend pid => whether it is idle (no client, no
       # open's reservation), for `idle_holder?/2`; written only here.
       idle_table: :ets.new(__MODULE__, [:set, :protected, read_concurrency: true]),
       # backend pid => %{monitor, key, conversation_id, clients, admitted,
       # awaiting, since, timer}, where `key` is the `{sha256(nonce),
       # source_epoch}` it admits (the newest open's, F117), `admitted` counts
       # its admissions (F118), `awaiting` is an answered open's reservation
       # until its client's first hello (A2) and `since` when it last had no
       # client (monotonic ms; the capacity sweep takes the oldest first)
       sessions: %{},
       # sha256(nonce) => backend pid (a retiring backend has none)
       digests: %{},
       # monitor ref => {:client, backend} | {:backend, backend} | :profile
       watchers: %{},
       # the lane: job ids waiting, the job table, the one job running
       jobs: :queue.new(),
       job_table: %{},
       lane: nil,
       # caller monitor ref => job id (opens only)
       callers: %{},
       # retire check task ref => {backend, token}
       checks: %{}
     }}
  end

  @impl true
  def handle_call({:admit, nonce}, {client, _tag}, state) do
    digest = digest(nonce)
    # Constant time: every known digest is compared, none by `==` or a map key.
    lobby? = :crypto.hash_equals(digest, state.lobby.digest)

    backend =
      Enum.reduce(state.digests, nil, fn {known, backend}, found ->
        if :crypto.hash_equals(known, digest), do: backend, else: found
      end)

    cond do
      :atomics.get(state.closing, 1) != 0 ->
        {:reply, :error, state}

      lobby? ->
        {:reply,
         {:ok,
          %{
            nonce: nonce,
            backend: self(),
            capabilities: [:session],
            source_epoch: state.lobby.source_epoch
          }}, state}

      is_pid(backend) ->
        session = state.sessions |> Map.fetch!(backend) |> cancel()
        ref = Process.monitor(client)
        {_key, epoch} = session.key

        # F118: every admission is counted, so a reuse decided while nobody
        # was admitted is not committed after one came (and maybe left).
        # A2: the first one ends the open's reservation.
        session = %{
          session
          | clients: session.clients + 1,
            admitted: session.admitted + 1,
            awaiting: false
        }

        state =
          %{
            state
            | sessions: Map.put(state.sessions, backend, session),
              watchers: Map.put(state.watchers, ref, {:client, backend})
          }
          |> publish(backend)

        {:reply,
         {:ok,
          %{
            nonce: nonce,
            backend: backend,
            capabilities: Service.default_capabilities(),
            source_epoch: epoch
          }}, state}

      true ->
        {:reply, :error, state}
    end
  end

  def handle_call({:profile_read, epoch, id}, {worker, _}, state) do
    if state.lobby.source_epoch == epoch and :atomics.get(state.closing, 1) == 0 do
      # A profile may still be verifying a provider outside this callback.
      watchers = Map.put(state.watchers, Process.monitor(worker), :profile)
      {:reply, {:ok, state.profiles[id]}, %{state | watchers: watchers}}
    else
      {:reply, {:error, "stale"}, state}
    end
  end

  def handle_call({:profile_status, epoch}, _from, state) do
    if state.lobby.source_epoch == epoch and :atomics.get(state.closing, 1) == 0 do
      info = if state.version, do: %{"version" => state.version}, else: %{}

      if update_owner?(state) do
        info = Map.put(info, "installation", state.installation)

        if lobby_idle?(state),
          do: {:reply, {:inventory, info, state.tasks, state.backends}, state},
          else: {:reply, {:ok, Map.put(info, "update", "busy")}, state}
      else
        {:reply, {:ok, info}, state}
      end
    else
      {:reply, {:error, "stale"}, state}
    end
  end

  def handle_call({:update_if_idle, epoch, installation, connection}, {worker, _}, state) do
    cond do
      not update_owner?(state) ->
        {:reply, {:error, "busy"}, state}

      state.lobby.source_epoch != epoch or state.installation != installation ->
        {:reply, {:error, "stale"}, state}

      idle_for_update?(state) and is_pid(connection) and
        Process.alive?(connection) and Process.alive?(worker) and
          :atomics.compare_exchange(state.closing, 1, 0, 1) == :ok ->
        # The fence is set in the same callback that admits opens. The
        # request worker exits *before* the reply is written; wait instead
        # for its connection (managed-v1 closes after receiving the reply).
        ref = Process.monitor(connection)
        timer = Process.send_after(self(), {:update_ack_deadline, ref}, @update_ack_ms)

        {:reply, {:ok, %{"epoch" => epoch, "update" => "closing"}},
         %{state | update_ack: {ref, timer}}}

      true ->
        {:reply, {:error, "busy"}, state}
    end
  end

  def handle_call({:profile_publish, next}, _from, state) do
    if :atomics.get(state.closing, 1) == 0 and state.lobby.source_epoch == next.ref["epoch"] and
         not opening_profile?(state, next.ref) do
      protected = fn profile ->
        opening_profile?(state, profile.ref) or
          Enum.any?(state.sessions, fn {_, s} -> s.conversation_id == profile.conversation end)
      end

      case Profile.publish(state.profiles, next, protected) do
        {:ok, receipt, profiles} -> {:reply, {:ok, receipt}, %{state | profiles: profiles}}
        error -> {:reply, error, state}
      end
    else
      {:reply, {:error, "busy"}, state}
    end
  end

  def handle_call(:count, _from, state), do: {:reply, map_size(state.sessions), state}

  # pass 89a (T8-F1): `quiesce/2` asks the backends itself, in its caller;
  # the table only sets its closing flag (read by every backend started from
  # now on) and names the supervisor.
  def handle_call(:quiesce, _from, state) do
    :ok = :atomics.put(state.closing, 1, 1)
    {:reply, state.backends, state}
  end

  def handle_call(
        {:service_request, _id, _scope,
         %ServiceRequest{operation: :run_pending, params: %{"run_id" => run_id}}},
        _from,
        state
      ) do
    pending = state.pending?.(run_id) == true
    {:reply, {:ok, result("run_pending", %{"pending" => pending})}, state}
  end

  def handle_call(
        {:service_request, _id, _scope,
         %ServiceRequest{operation: :session_open, params: params, timeout_ms: timeout_ms}},
        {caller, _tag} = from,
        state
      ) do
    # Phase gate A (G1): the opens waiting or running are bounded on their
    # own; the session limit applies in the open's task, and only where it
    # would start a new backend (`hand_over/4`).
    cond do
      :atomics.get(state.closing, 1) != 0 ->
        {:reply, {:ok, refused(:session_unavailable, nil)}, state}

      open_jobs(state) >= 2 * state.max ->
        {:reply, {:ok, refused(:capacity_exceeded, nil)}, state}

      Profile.lookup(state.profiles, params) == :error or
          opening_profile?(state, params["profile"]) ->
        {:reply, {:ok, refused(:session_unavailable, nil)}, state}

      true ->
        id = make_ref()
        monitor = Process.monitor(caller)
        within = answer_within(timeout_ms)

        job = %{
          kind: :open,
          from: from,
          caller: monitor,
          gone: false,
          # answered `session_unavailable` at the deadline, before the job ended
          settled: false,
          # already retired an idle holder once (`reattach/4`)
          reattached: false,
          # The idle holder frees its slot only once the handoff is committed (G1, GA3-S1).
          replaces: nil,
          # its holder's stop is decided: it runs even when nobody waits (G2)
          committed: false,
          # capacity sweep: nil; the session stopped for this open's slot; or
          # :tried (it ran again once, it does not ask again)
          reclaim: nil,
          # E35: whether it names no conversation (`skip_held`, `latest`), kept
          # while a reattach names the one it picked, and how often it looked
          # again after its pick was lost in the table (bounded by `@skip_pages`)
          implicit: params["skip_held"] == true and params["conversation"] == "latest",
          rescans: 0,
          deadline: now() + within,
          timer: Process.send_after(self(), {:open_deadline, id}, within),
          epoch: Ecto.UUID.generate(),
          nonce: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false),
          params: params
        }

        state = %{state | callers: Map.put(state.callers, monitor, id)}
        {:noreply, state |> enqueue(id, job) |> run_lane()}
    end
  end

  def handle_call(_request, _from, state) do
    {:reply,
     {:error,
      %{
        "op" => "error",
        "code" => "unsupported",
        "message" => "ncode serve answers only session.open and run.pending here"
      }}, state}
  end

  @impl true
  # The lane's job finished.
  def handle_info({ref, outcome}, %{lane: %{ref: ref, id: id}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | lane: nil} |> finish(id, outcome) |> run_lane()}
  end

  # A retire check answered.
  def handle_info({ref, retirable}, state) when is_map_key(state.checks, ref) do
    Process.demonitor(ref, [:flush])
    {{backend, token}, checks} = Map.pop(state.checks, ref)
    {:noreply, checked(%{state | checks: checks}, backend, token, retirable == true)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{lane: %{ref: ref, id: id}} = state) do
    kind = with %{kind: kind} <- state.job_table[id], do: kind
    Logger.error("ncode serve: a session job ended (#{kind}, #{category(reason)})")
    state = %{state | lane: nil}
    {:noreply, state |> finish(id, {:refused, :session_unavailable, nil}) |> run_lane()}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.checks, ref) do
    {{backend, token}, checks} = Map.pop(state.checks, ref)
    {:noreply, checked(%{state | checks: checks}, backend, token, false)}
  end

  # The caller of an open left: a queued open leaves the lane now, a running
  # one (or one whose handoff is committed) ends as a late open.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.callers, ref) do
    {id, callers} = Map.pop(state.callers, ref)
    state = %{state | callers: callers}

    case state.job_table[id] do
      %{kind: :open} = job ->
        # G2: an open whose holder's stop is decided runs anyway: its backend
        # is the conversation's next drain owner.
        if match?(%{id: ^id}, state.lane) or job.committed,
          do: {:noreply, %{state | job_table: Map.put(state.job_table, id, %{job | gone: true})}},
          else: {:noreply, state |> forget(id, %{job | gone: true}) |> unqueue(id)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{update_ack: {ref, _}} = state),
    do: finish_update(state)

  def handle_info({:update_ack_deadline, ref}, %{update_ack: {ref, _}} = state),
    do: finish_update(state)

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.watchers, ref) do
      {:profile, watchers} ->
        {:noreply, %{state | watchers: watchers}}

      {{:client, backend}, watchers} ->
        {:noreply, client_left(%{state | watchers: watchers}, backend)}

      {{:backend, backend}, watchers} ->
        {:noreply, drop(%{state | watchers: watchers}, backend)}

      {nil, _watchers} ->
        {:noreply, state}
    end
  end

  # An open's deadline: a caller still waiting hears `session_unavailable`
  # once; an open still queued leaves the lane (its table entry and its place
  # in the queue). A running open rolls back only a new conversation;
  # an existing conversation keeps its backend without a client.
  def handle_info({:open_deadline, id}, state) do
    case state.job_table[id] do
      %{kind: :open} = job ->
        state = settle(state, id, job)

        if match?(%{id: ^id}, state.lane) or job.committed,
          do: {:noreply, state},
          else: {:noreply, state |> forget(id, job) |> unqueue(id)}

      _gone ->
        {:noreply, state}
    end
  end

  # A forced stop that failed joins the lane again (F8).
  def handle_info({:lane_again, id}, state) do
    if is_map_key(state.job_table, id),
      do: {:noreply, run_lane(%{state | jobs: :queue.in(id, state.jobs)})},
      else: {:noreply, state}
  end

  def handle_info({:retire, backend, token}, state) do
    case state.sessions[backend] do
      %{timer: {_timer, ^token}, clients: 0} = session ->
        # G5: an open's reservation ends with its grace (its client never
        # came), and so does its nonce: the session is like any other nobody
        # is connected to (reusable, or retired below).
        state = state |> expire(backend, session) |> publish(backend)

        retirable? = state.retirable?
        # A check that raises answers a refusal, which is not `true`: not yet.
        check = guarded(:retire_check, fn -> retirable?.(backend) end)
        task = Task.Supervisor.async_nolink(state.tasks, check)
        {:noreply, %{state | checks: Map.put(state.checks, task.ref, {backend, token})}}

      _stale ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def format_status(status) do
    status
    |> Map.update(:state, nil, fn
      %{env: _} = state ->
        %{state | env: :redacted, jobs: :redacted, job_table: :redacted, profiles: :redacted}

      other ->
        other
    end)
    |> Map.new(fn
      {key, _value} when key in [:message, :log] -> {key, :redacted}
      pair -> pair
    end)
  end

  # -- conditional update ---------------------------------------------------

  defp update_owner?(state) do
    is_binary(state.installation) and byte_size(state.installation) == 64 and
      is_pid(state.update_owner) and Process.alive?(state.update_owner) and System.pid() != "1"
  end

  defp idle_for_update?(state) do
    # Only this authoritative scan runs inside the admission fence.
    lobby_idle?(state) and runtime_idle?(state.tasks, state.backends)
  end

  defp lobby_idle?(state) do
    :atomics.get(state.closing, 1) == 0 and state.sessions == %{} and state.watchers == %{} and
      state.job_table == %{} and state.lane == nil and :queue.is_empty(state.jobs) and
      state.checks == %{} and state.callers == %{}
  end

  # Bound the entire inventory (including a
  # supervisor stuck starting a child) well inside the hello deadline. A
  # missing or silent owner is never an empty one. Count the launch owners
  # too: a task handing off to a run can exist before its registry entry.
  defp runtime_idle?(tasks, backends) do
    check =
      Task.async(fn ->
        try do
          # A retiring research starts its design task before disappearing; the
          # task in turn starts a report before exiting. Bracket the handoff so
          # neither it nor the analogous run/continuation can cross the scan.
          supervisors = [
            tasks,
            backends,
            Domain.Engine.RunSupervisor,
            Domain.Research.Supervisor,
            Domain.TaskSupervisor,
            Domain.Research.Supervisor,
            Domain.Engine.RunSupervisor,
            Domain.Engine.CleanupSupervisor,
            Domain.Hooks.TaskSupervisor,
            BackgroundProcs.Supervisor
          ]

          is_pid(Process.whereis(Domain.Runtime)) and is_pid(Process.whereis(Domain.Repo)) and
            Enum.all?(
              supervisors,
              &match?(%{specs: 0, active: 0}, DynamicSupervisor.count_children(&1))
            ) and
            LiveRuns.registry_idle?() and Registry.lookup(Domain.OSProcess.Guards, :guard) == [] and
            is_pid(Process.whereis(BackgroundProcs)) and :ets.info(BackgroundProcs, :size) == 0
        catch
          _, _ -> false
        end
      end)

    case Task.yield(check, @activity_ms) do
      {:ok, idle} ->
        idle

      _ ->
        _ = Task.shutdown(check, :brutal_kill)
        false
    end
  end

  defp finish_update(state) do
    cancel_update(state.update_ack)
    send(state.update_owner, {:serve_update, state.closing})
    {:noreply, %{state | update_ack: nil}}
  end

  defp cancel_update(nil), do: :ok

  defp cancel_update({ref, timer}) do
    Process.cancel_timer(timer)
    Process.demonitor(ref, [:flush])
    :ok
  end

  @impl true
  def terminate(_reason, state), do: cancel_update(state.update_ack)

  # -- the lane --------------------------------------------------------------

  defp enqueue(state, id, job),
    do: %{state | jobs: :queue.in(id, state.jobs), job_table: Map.put(state.job_table, id, job)}

  defp opening_profile?(_state, nil), do: false

  defp opening_profile?(state, ref),
    do:
      Enum.any?(state.job_table, fn {_, j} ->
        get_in(j, [:params, "profile", "id"]) == ref["id"]
      end)

  defp open_jobs(state), do: Enum.count(state.job_table, fn {_id, job} -> job.kind == :open end)

  # G1: the backends that hold a slot: the sessions (retiring ones until
  # their DOWN) and the backends of rollbacks still to stop (no longer
  # sessions). Only a committed handoff frees the holder's slot: a declined
  # handoff leaves the holder running while the open retries.
  # The capacity sweep's session, whose stop is decided for this open, frees
  # its slot the same way.
  defp slots(state, job) do
    sessions =
      if job.committed, do: Map.delete(state.sessions, job.replaces), else: state.sessions

    sessions = if is_pid(job.reclaim), do: Map.delete(sessions, job.reclaim), else: sessions

    map_size(sessions) + Enum.count(state.job_table, fn {_id, other} -> rollback?(other) end)
  end

  defp rollback?(%{kind: :rollback}), do: true
  defp rollback?(%{kind: :force, of: :rollback}), do: true
  defp rollback?(_job), do: false

  # G2: an open still waiting for its answer (or whose handoff is committed).
  defp waiting?(state, id) do
    case state.job_table[id] do
      %{kind: :open, committed: true} -> true
      %{kind: :open, gone: false, settled: false} = job -> now() < job.deadline
      _other -> false
    end
  end

  defp run_lane(%{lane: nil} = state) do
    case :queue.out(state.jobs) do
      {:empty, _jobs} ->
        state

      {{:value, id}, jobs} ->
        state = %{state | jobs: jobs}

        case Map.fetch(state.job_table, id) do
          {:ok, %{kind: :open} = job} ->
            cond do
              job.committed ->
                start_job(state, id, job)

              job.gone or job.settled ->
                run_lane(forget(state, id, job))

              now() >= job.deadline ->
                state |> settle(id, job) |> forget(id, job) |> run_lane()

              true ->
                start_job(state, id, job)
            end

          # G2: a handoff whose open no longer waits is not asked: the holder stays.
          {:ok, %{kind: :handoff, open: open} = job} ->
            if waiting?(state, open),
              do: start_job(state, id, job),
              else: state |> finish(id, :declined) |> run_lane()

          {:ok, job} ->
            start_job(state, id, job)

          :error ->
            run_lane(state)
        end
    end
  end

  defp run_lane(state), do: state

  defp forget(state, id, job),
    do: %{release_caller(state, job) | job_table: Map.delete(state.job_table, id)}

  # A queued job that left before its turn (deadline, caller gone): the lane's
  # queue holds only jobs the table still knows.
  defp unqueue(state, id), do: %{state | jobs: :queue.delete(id, state.jobs)}

  # An open's caller monitor and deadline timer end with the open.
  defp release_caller(state, %{kind: :open} = job) do
    Process.demonitor(job.caller, [:flush])
    Process.cancel_timer(job.timer)
    %{state | callers: Map.delete(state.callers, job.caller)}
  end

  defp release_caller(state, _job), do: state

  # The one answer of an open: none to a caller that left or already heard
  # `session_unavailable` at its deadline.
  defp answer(job, reply) do
    unless job.gone or job.settled, do: GenServer.reply(job.from, {:ok, reply})
    :ok
  end

  defp settle(state, id, job) do
    answer(job, refused(:session_unavailable, nil))
    %{state | job_table: Map.put(state.job_table, id, %{job | settled: true})}
  end

  # A job that must run next: a late open's rollback (before the lane's next
  # open of the same conversation), a reattach's stop, a retried cleanup.
  defp push_front(state, id, job),
    do: %{
      state
      | jobs: :queue.in_r(id, state.jobs),
        job_table: Map.put(state.job_table, id, job)
    }

  @doc false
  # The request's own timeout, less a margin (a quarter of it, at most
  # #{@deadline_margin_ms} ms, at least 1 ms: G6/T4-F6) so the answer
  # reaches the Service's call first.
  @spec answer_within(term()) :: non_neg_integer()
  def answer_within(timeout_ms) when is_integer(timeout_ms) and timeout_ms > 0,
    do: max(timeout_ms - max(min(@deadline_margin_ms, div(timeout_ms, 4)), 1), 0)

  def answer_within(_timeout_ms), do: 0

  # An open notes the sessions nobody is connected to and no other open has
  # reserved (A2) as it starts, with their admission counts: only those may
  # be reused or handed over, and a reuse is committed only if no admission
  # came since (F118). Those still admitting are the capacity sweep's
  # candidates, oldest client-less first; those whose stop is already
  # decided and waiting in the lane (`retiring`: a grace check said yes
  # while this open waited) free a slot without asking anybody.
  defp start_job(state, id, %{kind: :open} = job) do
    free =
      for {backend, %{clients: 0, awaiting: false} = session} <- state.sessions,
          do: {backend, session}

    idle = Map.new(free, fn {backend, session} -> {backend, session.admitted} end)
    oldest = Enum.sort_by(free, fn {_backend, session} -> session.since end)

    reclaimable = for {backend, session} <- oldest, admitting?(state, session), do: backend

    retiring =
      for {backend, session} <- oldest,
          not admitting?(state, session),
          queued_stop(state, backend) != nil,
          do: backend

    job =
      job
      |> Map.put(:idle, idle)
      |> Map.put(:reclaimable, reclaimable)
      |> Map.put(:retiring, retiring)

    run_job(%{state | job_table: Map.put(state.job_table, id, job)}, id, job)
  end

  defp start_job(state, id, job), do: run_job(state, id, job)

  defp run_job(state, id, job) do
    work = guarded(job.kind, job_work(state, job))
    task = Task.Supervisor.async_nolink(state.tasks, work)
    %{state | lane: %{ref: task.ref, id: id}}
  end

  # A job that raises answers a refusal instead of crashing its task: the
  # task's crash report would print the error's text (a path, a prompt, an
  # environment value), and the log names a category only.
  defp guarded(kind, work) do
    fn ->
      try do
        work.()
      rescue
        error -> failed(kind, error)
      catch
        _class, reason -> failed(kind, reason)
      end
    end
  end

  defp failed(kind, reason) do
    Logger.error("ncode serve: a session job failed (#{kind}, #{category(reason)})")
    {:refused, :session_unavailable, nil}
  end

  defp job_work(state, %{kind: :open} = job) do
    context = %{
      opener: state.opener,
      spec: state.backend_spec,
      discard: state.discard,
      words: state.setup_words,
      backends: state.backends,
      closing: state.closing,
      idle_table: state.idle_table,
      env: state.env,
      handoff?: state.handoff?,
      reuse?: state.reuse?,
      # G1: the slots taken when the open starts (the lane runs one job at a
      # time, so only a DOWN can free one meanwhile) and the limit.
      slots: slots(state, job),
      max: state.max,
      # The sessions nobody is connected to now (the table checks again when
      # the open ends): only one of them may be reused or hand its
      # conversation over.
      idle: job.idle,
      # Capacity sweep: whom to ask, how, until when, and whether it already
      # ran again for a slot; first, the sessions whose stop is decided.
      reclaimable: job.reclaimable,
      retiring: job.retiring,
      retirable?: state.retirable?,
      reclaim: job.reclaim,
      deadline: job.deadline
    }

    case Profile.lookup(state.profiles, job.params) do
      {:ok, nil} ->
        fn -> start_session(context, job.params, job.epoch) end

      {:ok, profile} ->
        fn ->
          start_session(
            context,
            Map.put(job.params, :managed, {profile.valid, profile.snapshot}),
            job.epoch
          )
        end

      :error ->
        fn -> {:refused, :session_unavailable, nil} end
    end
  end

  # Gate C round 3 (E30, GA3-L1): a stop decided on `handoff?` or
  # `retirable?` (`fence:`) asks the backend again in its own callback first
  # (`stop_fence`): its answer was read before this job, and a drain step
  # since (a turn's end, a retry) may hold a prompt only it has. `:ok` fences
  # its drains and it is stopped; `:kept` stops nothing (`finished/4`).
  defp job_work(state, %{kind: :stop, backend: backend} = job) do
    backends = state.backends
    fence = state.stop_fence
    kind = Map.get(job, :fence)

    fn ->
      if kind == nil or fence.(backend, kind) == :ok,
        do: stopped(DynamicSupervisor.terminate_child(backends, backend)),
        else: :kept
    end
  end

  # F112/F103: a reattach's decision. The holder admits nobody by now; it is
  # asked again whether it still holds the conversation and owns nothing a
  # stop would end. This job stops nothing (F114): its `:handoff` queues the
  # stop as the lane's next job, so only an answer that was surely a no (or
  # never came) gives the holder its admission back.
  defp job_work(state, %{kind: :handoff, backend: backend, conversation_id: conversation_id}) do
    handoff? = state.handoff?
    fn -> if handoff?.(backend, conversation_id) == true, do: :handoff, else: :declined end
  end

  defp job_work(state, %{kind: :rollback, backend: backend, session: session}) do
    %{backends: backends, discard: discard} = state

    fn ->
      :ok = stopped(DynamicSupervisor.terminate_child(backends, backend))
      _ = discard.(session)
      :ok
    end
  end

  # The table's own stop after two failed ones (F8): still a lane job, so the
  # table's callbacks never wait for a backend's shutdown and the next job
  # waits for it (F106); a rollback's discard follows the stop.
  defp job_work(state, %{kind: :force, of: of, backend: backend} = job) do
    %{backends: backends, discard: discard} = state

    fn ->
      result = stopped(DynamicSupervisor.terminate_child(backends, backend))
      if result == :ok and of == :rollback, do: discard_once(discard, job.session)
      result
    end
  end

  # pass 89a (T8-F1 round 2): a persisted backend's child spec carries the
  # table's closing flag (`quiesce/2`) and (A1) its idle set
  # (`idle_holder?/2`); any other spec (a test's) is as given.
  defp serve_options(%{start: {PersistedBackend, :start_link, [opts]}} = child, context)
       when is_list(opts) do
    opts =
      opts
      |> Keyword.put(:serve_closing, context.closing)
      |> Keyword.put(:serve_idle, context.idle_table)

    %{child | start: {PersistedBackend, :start_link, [opts]}}
  end

  defp serve_options(child, _context), do: child

  # A backend already gone is stopped.
  defp stopped(:ok), do: :ok
  defp stopped({:error, :not_found}), do: :ok
  defp stopped(_other), do: {:error, :stop}

  defp finish(state, id, outcome) do
    case Map.pop(state.job_table, id) do
      {nil, _table} -> state
      {job, table} -> finished(%{state | job_table: table}, id, job, outcome)
    end
  end

  defp finished(state, id, %{kind: :open} = job, outcome) do
    late? = job.gone or job.settled or now() >= job.deadline

    case outcome do
      {:reuse, holder, info} when not late? ->
        reused(state, id, job, holder, info)

      {:held, holder, conversation_id} when not late? and not job.reattached ->
        # F107: the open runs again for the conversation whose holder it
        # stops, whatever `latest` names by then or `new` would create.
        cond do
          match?(%{clients: 0, awaiting: false}, state.sessions[holder]) ->
            reattach(
              state,
              id,
              %{job | params: Map.put(job.params, "conversation", conversation_id)},
              holder
            )

          # E35: an open that names no conversation lost its pick (a client
          # came to its holder meanwhile): it looks again.
          rescan?(job) ->
            rescan(state, id, job)

          true ->
            state |> release_caller(job) |> opened(job, outcome, late?)
        end

      {:reclaim, backend} when not late? and is_nil(job.reclaim) ->
        reclaim(state, id, job, backend)

      _ ->
        state |> release_caller(job) |> opened(job, outcome, late?)
    end
  end

  # A stop or rollback that failed (raised, ended abnormally, or could not
  # stop its backend) runs once more, before anything else; failing again, the
  # table stops the backend itself, as the next lane job, and again later for
  # as long as that fails. Its log names the stage only.
  defp finished(state, _id, %{kind: kind}, :ok) when kind in [:stop, :rollback, :force],
    do: state

  # Gate C round 3 (E30): the backend asked again had work a stop would end:
  # it stays, admits again (unless it was not admitting before the stop was
  # decided: another stop of it waits) and its grace runs again. An open
  # whose handoff this stop committed is no longer committed (it hears busy,
  # or an implicit one looks again), and one counting the slot it would free
  # counts it no more.
  defp finished(state, _id, %{kind: :stop, backend: backend} = job, :kept) do
    Logger.info("ncode serve: a session's backend had work again; it stays")
    state |> keep(job) |> spared(backend)
  end

  # F114: the handoff is decided; its stop is the next job, a stop like a
  # retirement's (tried again, then forced, until the backend is gone). The
  # holder never admits again.
  # G2: only while its open still waits; an open that left (caller gone,
  # deadline) makes it a no, and the holder stays. Once the stop is decided
  # the open runs whether or not anybody waits for it (`committed`): its
  # backend is the conversation's next drain owner (`opened/4`).
  defp finished(state, _id, %{kind: :handoff, backend: backend, open: open} = job, :handoff) do
    if waiting?(state, open) do
      state
      |> Map.update!(:job_table, &Map.update!(&1, open, fn job -> %{job | committed: true} end))
      |> push_front(make_ref(), %{
        kind: :stop,
        backend: backend,
        attempt: 1,
        fence: {:handoff, job.conversation_id},
        admitting: job.admitting
      })
    else
      keep(state, job)
    end
  end

  # Declined, or no answer (the decision's task raised or was killed, before
  # any stop began): the holder stays; it admits again and its grace runs
  # again. An implicit open waiting on it looks again (E35).
  defp finished(state, _id, %{kind: :handoff, open: open} = job, outcome) do
    unless outcome == :declined,
      do: Logger.warning("ncode serve: a session handoff failed; its backend stays")

    state |> keep(job) |> look_again(open)
  end

  defp finished(state, _id, %{kind: kind, attempt: 1} = job, _failed)
       when kind in [:stop, :rollback] do
    Logger.warning("ncode serve: a session #{kind} failed; it runs again")
    push_front(state, make_ref(), %{job | attempt: 2})
  end

  defp finished(state, _id, %{kind: kind} = job, _failed) when kind in [:stop, :rollback] do
    Logger.error("ncode serve: a session #{kind} failed twice; its backend is stopped")
    push_front(state, make_ref(), job |> Map.put(:of, kind) |> Map.put(:kind, :force))
  end

  # F8: the table's own stop failed too. The backend admits nobody and was
  # decided to stop, so the table keeps trying, every `idle_check_ms`, until
  # the stop answers (a backend already gone counts as stopped); a rollback's
  # discard follows that stop.
  defp finished(state, _id, %{kind: :force} = job, _failed) do
    Logger.error(
      "ncode serve: a session's backend could not be stopped; it is stopped again later"
    )

    id = make_ref()
    Process.send_after(self(), {:lane_again, id}, state.idle_check_ms)
    %{state | job_table: Map.put(state.job_table, id, job)}
  end

  defp finished(state, _id, _job, _outcome), do: state

  # Capacity sweep: the open found every slot taken and a session nobody is
  # connected to that said, in the open's task, it may retire now. It is
  # stopped like a retirement, as the next job (it admits nobody from here
  # on), and the open runs again right behind it, once. Committed only on
  # what the table saw when the open started (F118: no admission since,
  # still no open's reservation, still admitting); otherwise the open runs
  # again once without it.
  defp reclaim(state, id, job, backend) do
    stamp = Map.get(job.idle, backend)

    case state.sessions[backend] do
      %{clients: 0, awaiting: false, admitted: ^stamp} = session ->
        cond do
          admitting?(state, session) ->
            session = cancel(session)

            %{
              state
              | digests: unadmit(state.digests, session),
                sessions: Map.put(state.sessions, backend, session)
            }
            |> push_front(id, %{job | reclaim: backend})
            |> push_front(make_ref(), %{kind: :stop, backend: backend, attempt: 1, fence: :retire})

          # Its own grace check said yes while this open asked or waited
          # (`retiring`), and queued its stop behind this open: the open runs
          # again right behind that stop (moved to the front), counting the
          # slot it frees, instead of running first and finding the slot
          # still taken.
          stop = queued_stop(state, backend) ->
            %{state | jobs: :queue.delete(stop, state.jobs)}
            |> push_front(id, %{job | reclaim: backend})
            |> then(&%{&1 | jobs: :queue.in_r(stop, &1.jobs)})

          true ->
            push_front(state, id, %{job | reclaim: :tried})
        end

      _other ->
        push_front(state, id, %{job | reclaim: :tried})
    end
  end

  # The id of a stop of `backend` waiting in the lane's queue (a retirement's,
  # or the table's own forced one), else nil.
  defp queued_stop(state, backend) do
    state.jobs
    |> :queue.to_list()
    |> Enum.find(fn id ->
      match?(%{kind: kind, backend: ^backend} when kind in [:stop, :force], state.job_table[id])
    end)
  end

  # G2: a late open whose backend took over a conversation that existed
  # before it (`created.conversation` false: a handoff's reopen, or an open
  # of a named or latest conversation) keeps it as a session nobody is
  # connected to, which drains the conversation's queue and is reused or
  # retired after its grace like any other. A caller still waiting hears a
  # refusal.
  defp opened(state, job, {:ok, backend, info, %{created: %{conversation: false}}}, true) do
    answer(job, refused(:session_unavailable, nil))
    # Nobody holds its nonce: no reservation (A2).
    adopt(state, job, backend, info, false)
  end

  defp opened(state, job, {:ok, backend, _info, session}, true = _late?) do
    # Nobody will connect with this nonce: stop the backend, then discard
    # what the open created, before the lane's next job (an open of the same
    # conversation must not meet this claim). A caller still waiting hears a
    # refusal.
    answer(job, refused(:session_unavailable, nil))

    push_front(state, make_ref(), %{
      kind: :rollback,
      backend: backend,
      session: session,
      attempt: 1
    })
  end

  defp opened(state, job, {:ok, backend, info, _session}, false) do
    # A2: reserved for this open's client until its first hello.
    state = adopt(state, job, backend, info, true)

    value =
      Map.merge(info, %{
        "status" => "opened",
        "nonce" => job.nonce,
        "source_epoch" => job.epoch
      })

    answer(job, result("session", value))
    %{state | profiles: Profile.bind(state.profiles, job.params, info["conversation_id"])}
  end

  defp opened(state, job, _outcome, true) do
    answer(job, refused(:session_unavailable, nil))
    state
  end

  defp opened(state, job, {:held, _holder, _conversation_id}, false) do
    answer(job, refused(:conversation_busy, %{"why" => "open"}))
    state
  end

  defp opened(state, job, {:refused, reason, detail}, false) do
    answer(job, refused(reason, detail))
    state
  end

  # The capacity sweep ran once already (`hand_over/4` does not ask again).
  defp opened(state, job, {:reclaim, _backend}, false) do
    answer(job, refused(:capacity_exceeded, nil))
    state
  end

  # A new backend joins the table with the open's nonce and epoch. A caller
  # that gave up after this never connects; the grace ends its reservation
  # (`awaiting`, A2) and retires it.
  defp adopt(state, job, backend, info, awaiting) do
    monitor = Process.monitor(backend)

    key = digest(job.nonce)

    session = %{
      monitor: monitor,
      key: {key, job.epoch},
      conversation_id: info["conversation_id"],
      clients: 0,
      admitted: 0,
      awaiting: awaiting,
      since: now(),
      timer: nil
    }

    state =
      %{
        state
        | sessions: Map.put(state.sessions, backend, session),
          digests: Map.put(state.digests, key, backend),
          watchers: Map.put(state.watchers, monitor, {:backend, backend})
      }
      |> publish(backend)

    arm(state, backend, state.grace_ms)
  end

  # G5: the grace of an answered open whose client never came (a new
  # backend's or a reuse's). Its reservation ends, and its nonce admits
  # nobody from now on: the session is rekeyed to a digest no nonce was ever
  # given for, so it stays admitting (not retiring: a later open may reuse
  # it, binding its own nonce, `attach/5`, or the capacity sweep may take
  # it) while the abandoned nonce is released. A session a client joined
  # keeps its nonce (`awaiting` is false): that client may come back.
  defp expire(state, backend, %{awaiting: true, key: {_key, epoch}} = session) do
    if admitting?(state, session) do
      key = :crypto.strong_rand_bytes(32)

      %{
        state
        | digests: state.digests |> unadmit(session) |> Map.put(key, backend),
          sessions:
            Map.put(state.sessions, backend, %{session | key: {key, epoch}, awaiting: false})
      }
    else
      %{state | sessions: Map.put(state.sessions, backend, %{session | awaiting: false})}
    end
  end

  defp expire(state, _backend, _session), do: state

  # The conversation is held by a backend of this table no client is
  # connected to and that owned nothing a stop would end when the open asked
  # (`handoff?`): it admits nobody from here on, the handoff is committed by
  # the next lane job (asked again, then stopped), and the open runs again
  # for that conversation right after, once.
  defp reattach(state, id, job, holder) do
    session = state.sessions |> Map.fetch!(holder) |> cancel()

    %{
      state
      | digests: unadmit(state.digests, session),
        sessions: Map.put(state.sessions, holder, session)
    }
    |> push_front(id, %{job | reattached: true, replaces: holder})
    |> push_front(make_ref(), %{
      kind: :handoff,
      backend: holder,
      # G2: the open it is for; it hands over only while that open waits.
      open: id,
      conversation_id: job.params["conversation"],
      # A holder already retiring (its stop decided) is not admitted again.
      admitting: admitting?(state, session)
    })
  end

  # F103: the conversation is held by a backend of this table nobody is
  # connected to that shows it and was opened like this open: it is reused,
  # with this open's nonce and epoch in place of the one it had (F117), and
  # keeps all it owns. The decision rests on what the holder said while it
  # had as many admissions as when the open started (F118): one more (a
  # client that came, maybe switched it, and left) voids it, and the open
  # looks again, once. A holder that began retiring meanwhile (its stop
  # queued) is waited for once too: the open runs again behind that stop.
  defp reused(state, id, job, holder, info) do
    stamp = Map.get(job.idle, holder)

    case state.sessions[holder] do
      %{clients: 0, awaiting: false, admitted: ^stamp} = session ->
        if admitting?(state, session),
          do: state |> release_caller(job) |> attach(job, holder, session, info),
          else: again(state, id, job, info)

      %{clients: 0} ->
        again(state, id, job, info)

      %{} ->
        if rescan?(job),
          do: rescan(state, id, job),
          else: state |> release_caller(job) |> opened(job, {:held, holder, nil}, false)

      nil ->
        again(state, id, job, info)
    end
  end

  # E35: an open that names no conversation never pins the one it picked:
  # it looks again from the newest (that conversation included, under what
  # holds now), so an older free one is still found.
  defp again(state, id, job, info) do
    cond do
      rescan?(job) ->
        rescan(state, id, job)

      not job.reattached ->
        params = Map.put(job.params, "conversation", info["conversation_id"])
        enqueue(state, id, %{job | reattached: true, params: params})

      true ->
        state |> release_caller(job) |> opened(job, {:held, nil, nil}, false)
    end
  end

  # E35: an open that names no conversation (Home, the bare `--resume`
  # picker, `ncode settings`: `skip_held`) and whose pick was lost in the
  # table (a client came to its holder, a reuse's look went stale, or the
  # holder declined the handoff at the commit) runs again as it came
  # (`latest`, no reattach): its scan decides anew. At most `@skip_pages`
  # times, and never past its deadline (`run_lane/1`). A named conversation
  # (`--resume ID`, Q3) or a committed handoff (F107: the open is the
  # conversation's next drain owner) never comes here.
  defp rescan?(job),
    do: job.implicit and not job.committed and job.rescans < @skip_pages

  defp rescan(state, id, job), do: enqueue(state, id, rescanned(job))

  defp rescanned(job),
    do: %{
      job
      | rescans: job.rescans + 1,
        params: Map.put(job.params, "conversation", "latest"),
        reattached: false,
        replaces: nil
    }

  # E35: the holder an implicit open picked declined the handoff at the
  # commit (its client came back with work, and left): that open, already
  # in the lane right behind this decision, looks again instead of running
  # for the conversation it never named (where it could only hear busy).
  defp look_again(state, open) do
    case state.job_table[open] do
      %{kind: :open} = job ->
        if rescan?(job),
          do: %{state | job_table: Map.put(state.job_table, open, rescanned(job))},
          else: state

      _gone ->
        state
    end
  end

  # F117: one session drives a backend. The nonce it admitted goes and this
  # open's takes its place (a switch by two clients would move each other's
  # conversation and watches). Nobody is connected at this point, and no
  # open had reserved it (A2); this open reserves it now, until its client's
  # first hello or the grace, so a later open never revokes this nonce
  # (F122: the newest opener is refused, Q3).
  defp attach(state, job, holder, session, info) do
    key = digest(job.nonce)
    reserved = %{session | key: {key, job.epoch}, awaiting: true, since: now()}

    state =
      %{
        state
        | sessions: Map.put(state.sessions, holder, reserved),
          digests: state.digests |> unadmit(session) |> Map.put(key, holder)
      }
      |> publish(holder)

    value =
      Map.merge(info, %{"status" => "opened", "nonce" => job.nonce, "source_epoch" => job.epoch})

    # Before its client can connect.
    :ok = PersistedBackend.agent_lines(holder, agent_lines?(job.params))
    answer(job, result("session", value))
    # Nobody is connected yet: the grace starts again.
    arm(state, holder, state.grace_ms)
  end

  # The full screen opens its sessions `interactive`; nothing else draws the
  # status lines of a run's agents.
  defp agent_lines?(params), do: params["interactive"] == true

  # Whether a session admits its nonce (not retiring, not being handed over).
  defp admitting?(state, %{key: {key, _epoch}}), do: is_map_key(state.digests, key)

  defp unadmit(digests, %{key: {key, _epoch}}), do: Map.delete(digests, key)

  # Gate C round 3 (E30): a stop that was kept (`finished/4`). The open
  # whose handoff it committed is an open like any other again (its holder
  # stays), and one whose capacity sweep counted its slot has tried.
  defp spared(state, backend) do
    Enum.reduce(state.job_table, state, fn
      {id, %{kind: :open, committed: true, replaces: ^backend} = job}, acc ->
        acc
        |> Map.update!(:job_table, &Map.put(&1, id, %{job | committed: false}))
        |> look_again(id)

      {id, %{kind: :open, reclaim: ^backend} = job}, acc ->
        Map.update!(acc, :job_table, &Map.put(&1, id, %{job | reclaim: :tried}))

      _other, acc ->
        acc
    end)
  end

  # A holder that did not hand over and was admitting: it admits its clients
  # again, and its grace starts again (nobody is connected to it).
  defp keep(state, %{admitting: false}), do: state

  defp keep(state, %{backend: backend}) do
    case state.sessions[backend] do
      nil ->
        state

      %{key: {key, _epoch}} = session ->
        state = %{state | digests: Map.put(state.digests, key, backend)}
        if session.clients == 0, do: arm(state, backend, state.grace_ms), else: state
    end
  end

  # -- the work of one session.open (in an owned task) -------------------------

  defp start_session(context, params, epoch) do
    opener = context.opener

    # F120: an opener that takes them is told which holders could be
    # reattached (the default opener answers busy for any other holder
    # before it checks the open's configuration).
    opening =
      if is_function(opener, 3),
        do: opener.(params, context.env, context.idle |> Map.keys() |> MapSet.new()),
        else: opener.(params, context.env)

    case opening do
      {:ok, session} ->
        case hand_over(session, context, params, epoch) do
          {:ok, backend, info} ->
            {:ok, backend, info, session}

          {:failed, outcome} ->
            # The open is not handed on: what it created goes, exactly once.
            discard_once(context.discard, session)
            context |> held(outcome) |> skip_on(context, params, epoch, session)
        end

      {:held, holder, conversation_id, session}
      when is_pid(holder) and is_binary(conversation_id) ->
        context
        |> reuse_or_held(holder, conversation_id, session, params)
        |> skip_on(context, params, epoch, session)

      {:held, holder, conversation_id} = outcome
      when is_pid(holder) and is_binary(conversation_id) ->
        held(context, outcome)

      {:held, holder} when is_pid(holder) ->
        {:refused, :conversation_busy, %{"why" => "open"}}

      {:error, reason, detail} when reason in @refusals ->
        {:refused, reason, detail}

      {:error, _reason, _detail} ->
        {:refused, :session_unavailable, nil}
    end
  end

  # E35: the conversation an open that names none picked was lost between
  # the scan and the handover (a session switched into it, or took its
  # claim, before this backend's start): the open goes on scanning after it,
  # in this task (the scan's page budget bounds it), instead of answering
  # busy for a conversation it never named. Only the default opener's picks
  # carry a cursor (`:skip`).
  defp skip_on({:refused, :conversation_busy, _detail} = busy, context, params, epoch, session) do
    case session do
      %{skip: cursor} -> start_session(context, Map.put(params, :skip_from, cursor), epoch)
      _named -> busy
    end
  end

  defp skip_on(outcome, _context, _params, _epoch, _session), do: outcome

  # F103: a holder hands its conversation over only when it is a session of
  # this table nobody is connected to, it still holds that conversation (F112:
  # not a claim it took for a moment and let go), and it owns nothing a stop
  # would end or lose (a `!cmd`, a settings job or task, another
  # conversation's queue work); its queue work for this conversation passes to
  # the next backend (stored again at its stop, drained at the next start),
  # unless a prompt of it is held in memory (gate C, E30: the only copy).
  # Otherwise it stays, busy. The `:handoff` lane job asks again before the
  # stop: this answer is only the first look.
  defp held(context, {:held, holder, conversation_id} = outcome) do
    if is_map_key(context.idle, holder) and
         context.handoff?.(holder, conversation_id) == true,
       do: outcome,
       else: {:refused, :conversation_busy, %{"why" => "open"}}
  end

  defp held(_context, outcome), do: outcome

  # F103: an opener that got as far as a configured session for a held
  # conversation: an idle holder that shows it and was opened like this open
  # is reused (`reuse?`, asked of the holder); else the handoff or busy, as
  # `held/2` says.
  defp reuse_or_held(context, holder, conversation_id, session, params) do
    if is_map_key(context.idle, holder) and
         context.reuse?.(holder, conversation_id, params) == true,
       do: {:reuse, holder, info(session)},
       else: held(context, {:held, holder, conversation_id})
  end

  # Everything after the opener's success. A backend started is always
  # answered, so it is never left unowned; a raise or exit before that answers
  # a refusal (its category logged) and the caller discards the open. G1: the
  # only path that starts a backend, so the only one the session limit
  # refuses (`slots` counted when the open started); the backends
  # supervisor's own limit is the same refusal. At the limit the capacity
  # sweep asks, here in the open's task, the sessions nobody is connected to
  # and no open has reserved, oldest client-less first and while the open's
  # deadline allows, whether one may retire now; the table stops the first
  # that says yes and runs the open again behind it (`reclaim/4`), once.
  defp hand_over(_session, %{slots: slots, max: max} = context, _params, _epoch)
       when slots >= max do
    case reclaimable(context) do
      nil -> {:failed, {:refused, :capacity_exceeded, nil}}
      backend -> {:failed, {:reclaim, backend}}
    end
  end

  defp hand_over(session, context, params, epoch) do
    info = info(session)
    child = context.spec.(session, params, epoch, context.words) |> serve_options(context)

    case DynamicSupervisor.start_child(context.backends, child) do
      {:ok, backend} ->
        {:ok, backend, info}

      {:ok, backend, _extra} ->
        {:ok, backend, info}

      {:error, :max_children} ->
        {:failed, {:refused, :capacity_exceeded, nil}}

      {:error, {:conversation_busy, :queued}} ->
        {:failed, {:refused, :conversation_busy, %{"why" => "queued"}}}

      {:error, {:conversation_busy, _busy}} ->
        id = session.conversation.id

        case Claim.holder(id) do
          holder when is_pid(holder) -> {:failed, {:held, holder, id}}
          nil -> {:failed, {:refused, :conversation_busy, %{"why" => "open"}}}
        end

      other ->
        Logger.error("ncode serve: a session's backend did not start (#{category(other)})")
        {:failed, {:refused, :session_unavailable, nil}}
    end
  rescue
    error -> {:failed, failed(:open, error)}
  catch
    _class, reason -> {:failed, failed(:open, reason)}
  end

  # Capacity sweep: only an open that has not run again for a slot asks; a
  # check that raises or exits is a no. A session whose stop was decided
  # while this open waited (its own grace check said yes; the stop is queued
  # behind the open) is taken first, without asking anybody: the open runs
  # again right behind that stop (`reclaim/4`), so its slot counts as free
  # (`slots/2`) only after the stop job ran, never while it waits.
  defp reclaimable(%{reclaim: nil, retiring: [backend | _]}), do: backend

  defp reclaimable(%{reclaim: nil, reclaimable: candidates} = context) do
    Enum.find(candidates, fn backend ->
      now() < context.deadline and retirable_now?(context.retirable?, backend)
    end)
  end

  defp reclaimable(_context), do: nil

  defp retirable_now?(retirable?, backend) do
    retirable?.(backend) == true
  rescue
    _error -> false
  catch
    _class, _reason -> false
  end

  defp discard_once(discard, session) do
    _ = discard.(session)
    :ok
  rescue
    error ->
      Logger.error("ncode serve: a session discard failed (#{category(error)})")
      :ok
  catch
    _class, reason ->
      Logger.error("ncode serve: a session discard failed (#{category(reason)})")
      :ok
  end

  @doc false
  # F1: what an open created goes only while nobody else uses it. The
  # conversation is held for the discard (a backend switching into it meanwhile
  # is refused), and kept when another process holds it or it has messages: a
  # session that adopted it keeps it and its data. A project goes only when no
  # conversation is left in it (`SessionSelection.discard/1`).
  @spec discard_unadopted(map()) :: :ok | :kept
  def discard_unadopted(%{created: %{conversation: true}, conversation: %{id: id}} = session)
      when is_binary(id) do
    case Claim.take(id) do
      :ok ->
        try do
          if messages?(id), do: :kept, else: SessionSelection.discard(session)
        after
          Claim.release(id)
        end

      {:error, _held} ->
        :kept
    end
  rescue
    _error -> :kept
  catch
    :exit, _reason -> :kept
  end

  def discard_unadopted(session), do: SessionSelection.discard(session)

  defp messages?(conversation_id),
    do:
      SwarmCode.Domain.Repo.exists?(
        from(m in Message, where: m.conversation_id == ^conversation_id, select: 1)
      )

  @doc false
  # The default opener: the desktop's session selection and configuration,
  # as `ncode` does in its own process (`PersistedSession.open_session/3`),
  # with the shared configuration of a serve (`prepare_shared/2`).
  # `reattachable` are the holders the table could reuse or retire for this
  # open (its sessions nobody is connected to); any other holder is busy.
  @spec open_session(map(), map(), MapSet.t()) ::
          {:ok, map()} | {:held, pid(), String.t(), map()} | {:error, atom(), map() | nil}
  def open_session(params, env, reattachable \\ MapSet.new()) do
    root = params["project_root"]

    with {:ok, selection} <- selection(root, params["conversation"]) do
      selection
      |> skip_held(root, params, reattachable)
      |> open_selected(root, params, env, reattachable)
    end
  end

  # E35: a conversation the scan picked carries its cursor in the session
  # (`:skip`), so the open's task can go on after it if the pick is lost
  # at the handover (`start_session/3`). Lost already here (held, or gone,
  # since the scan looked), the scan goes on at once.
  defp open_selected({:skipped, id, cursor}, root, params, env, reattachable) do
    case open_selected(id, root, params, env, reattachable) do
      {:ok, session} ->
        {:ok, Map.put(session, :skip, cursor)}

      {:held, holder, held_id, session} ->
        {:held, holder, held_id, Map.put(session, :skip, cursor)}

      {:error, reason, _detail} when reason in [:conversation_busy, :conversation_not_found] ->
        params = Map.put(params, :skip_from, cursor)

        :latest
        |> skip_held(root, params, reattachable)
        |> open_selected(root, params, env, reattachable)

      other ->
        other
    end
  end

  defp open_selected(selection, root, params, env, reattachable) do
    with {:ok, opened} <- opened(SessionSelection.open(root, conversation: selection)) do
      configured(opened, fn -> configure(opened, params, env, reattachable) end)
    end
  end

  # A conversation held by a backend the table could reattach is configured
  # too (F103): the table may reuse that holder for this open, and answers
  # with this session. One held by anyone else is busy first (F120).
  defp configure(opened, params, env, reattachable) do
    with :ok <- approval_allowed(opened, params["approval_mode"]),
         {:ok, holder} <- claim_available(opened, params["approval_mode"], reattachable),
         {:ok, session} <- prepare_session(opened, env, params),
         :ok <- same_effort(params["effort"]) do
      session = Map.put(session, :settings_mode, settings_mode())

      case holder do
        nil -> {:ok, session}
        {pid, conversation_id} -> {:held, pid, conversation_id, session}
      end
    end
  end

  # F7: what `SessionSelection.open/2` created goes exactly once when the open
  # does not hand it on: a refusal, a holder elsewhere, or a raise (raised
  # again, so the lane's guard logs its category and answers a refusal).
  defp configured(opened, configure) do
    case configure.() do
      {:ok, _session} = ok ->
        ok

      refusal ->
        _ = discard_unadopted(opened)
        refusal
    end
  rescue
    error ->
      _ = discard_unadopted(opened)
      reraise error, __STACKTRACE__
  catch
    kind, reason ->
      _ = discard_unadopted(opened)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # GB4 (B07): Home, the bare `--resume` picker and `ncode settings` name no
  # conversation; they ask for the newest one of the project whose claim
  # would be available (`skip_free?/3`), else a new one. The configure
  # path re-checks the claim inside the open lane. An unknown project keeps
  # the plain `:latest` path, which creates it.
  #
  # E35: a pick is `{:skipped, id, cursor}`, where the cursor is the row's
  # keyset position and the pages left: when the pick is lost before the
  # session is handed over (held since the scan looked), the scan goes on
  # after it (`params[:skip_from]`, an atom key no wire request can carry),
  # each go on costing a page, rather than answering busy for a
  # conversation the open never named.
  defp skip_held(:latest, root, %{"skip_held" => true} = params, reattachable) do
    with {:ok, real} <- ProjectPath.real_path(root),
         %Project{id: project_id} <-
           SwarmCode.Domain.Repo.one(from(p in Project, where: p.root_path == ^real, limit: 1)) do
      :ok = QueueRecovery.restore()
      {after_key, pages} = skip_start(params[:skip_from])
      free_conversation(project_id, &skip_free?(&1, params, reattachable), after_key, pages)
    else
      _ -> :latest
    end
  end

  defp skip_held(selection, _root, _params, _reattachable), do: selection

  defp skip_start(%{after: after_key, pages: pages}), do: {after_key, pages - 1}
  defp skip_start(_none), do: {nil, @skip_pages}

  defp free_conversation(_project_id, _free?, _after, pages) when pages <= 0, do: :new

  defp free_conversation(project_id, free?, after_key, pages) do
    rows = SwarmCode.Domain.Repo.all(conversation_page(project_id, after_key))

    case Enum.find(rows, fn {id, _updated_at} -> free?.(id) end) do
      {id, updated_at} ->
        {:skipped, id, %{after: {id, updated_at}, pages: pages}}

      nil when length(rows) < @skip_page ->
        :new

      nil ->
        free_conversation(project_id, free?, List.last(rows), pages - 1)
    end
  end

  # pass 89a (E35): for an open that names no conversation, one is free when
  # nobody holds it, or when its holder is a session of the table nobody is
  # connected to (and no open has reserved, A2) that this open could reuse
  # (`PersistedBackend.reusable?/4`) or take over without ending anything it
  # owns (`PersistedBackend.handoff?/3`). Both are asked of the holder here,
  # in the open's task (the default opener runs there), never in the table's
  # callback. Any other holder is passed over and the scan goes on: such an
  # open never meets `conversation_busy` for a conversation it did not name,
  # and never ends another session's work. A named one (`--resume`) stays
  # busy (Q3).
  defp skip_free?(id, params, reattachable) do
    case claim_state(id, params["approval_mode"] != nil, reattachable) do
      {:ok, nil} ->
        true

      {:ok, {holder, ^id}} ->
        PersistedBackend.reusable?(holder, id, params, @retire_call_ms) or
          PersistedBackend.handoff?(holder, id, @retire_call_ms)

      _busy ->
        false
    end
  end

  # The filters and order of `SessionSelection`'s `:latest`, a page at a time.
  defp conversation_page(project_id, nil) do
    from(c in Conversation,
      where:
        c.project_id == ^project_id and is_nil(c.research_id) and is_nil(c.scheduled_task_id) and
          is_nil(c.archived_at),
      order_by: [desc: c.updated_at, desc: c.id],
      limit: @skip_page,
      select: {c.id, c.updated_at}
    )
  end

  defp conversation_page(project_id, {last_id, last_updated_at}) do
    from(c in Conversation,
      where:
        c.project_id == ^project_id and is_nil(c.research_id) and is_nil(c.scheduled_task_id) and
          is_nil(c.archived_at) and
          (c.updated_at < ^last_updated_at or
             (c.updated_at == ^last_updated_at and c.id < ^last_id)),
      order_by: [desc: c.updated_at, desc: c.id],
      limit: @skip_page,
      select: {c.id, c.updated_at}
    )
  end

  defp selection(_root, "latest"), do: {:ok, :latest}
  defp selection(_root, "new"), do: {:ok, :new}

  defp selection(root, value) do
    case Ecto.UUID.cast(value) do
      {:ok, ^value} ->
        {:ok, value}

      _ ->
        case SessionSelection.resolve(root, value) do
          {:ok, id} ->
            {:ok, id}

          {:error, :none} ->
            {:error, :conversation_not_found, nil}

          {:error, {:ambiguous, count, rows}} ->
            matches =
              Enum.map(rows, fn {id, title} -> %{"id" => id, "title" => wire_title(title)} end)

            {:error, :conversation_ambiguous, %{"count" => count, "matches" => matches}}
        end
    end
  end

  # Match the lobby client's display limits without changing stored titles.
  defp wire_title(title) do
    clean = title |> String.replace_invalid() |> String.replace(~r/[\x00-\x1F\x7F-\x9F]/u, " ")

    case title_bytes(clean, 120, 0) do
      0 -> "(untitled)"
      size -> binary_part(clean, 0, size)
    end
  end

  defp title_bytes(_, 0, size), do: size

  defp title_bytes(text, left, size) do
    case String.next_grapheme(text) do
      {cluster, rest} when size + byte_size(cluster) <= 4_096 ->
        title_bytes(rest, left - 1, size + byte_size(cluster))

      _ ->
        size
    end
  end

  defp opened({:ok, opened}), do: {:ok, opened}

  defp opened({:error, reason}),
    do: {:error, if(reason in @refusals, do: reason, else: :session_unavailable), nil}

  # Checked before the provider, so a queued conversation is said first; the
  # backend's own claim at its start is the one that decides. Journaled
  # prompts are stored first, so an own-policy open sees them as queued. A
  # holder the table could reattach is named (`{:ok, {pid, id}}`) and the
  # open is configured on, so the table can reuse or retire it; any other
  # holder (a connected client, outside the table) is busy before the
  # provider and effort are looked at (F120). An own policy is refused a
  # queued conversation even when its holder could be reused (F119): the
  # reused drain would start those prompts under this session's mode, as a
  # replacement's claim (`Claim.take/2`) refuses.
  defp claim_available(opened, approval, reattachable) do
    :ok = QueueRecovery.restore()
    claim_state(opened.conversation.id, approval != nil, reattachable)
  end

  # Whether conversation `id`'s claim is available to an open: `{:ok, nil}`
  # free, `{:ok, {holder, id}}` held by a holder the table could reattach,
  # else `{:error, :conversation_busy, why}`. The caller restores the queue
  # journal first.
  defp claim_state(id, own_policy?, reattachable) do
    case Claim.check(id, own_policy?: own_policy?) do
      :ok ->
        {:ok, nil}

      {:error, :queued} ->
        {:error, :conversation_busy, %{"why" => "queued"}}

      {:error, :busy} ->
        holder = Claim.holder(id)

        cond do
          not (is_pid(holder) and MapSet.member?(reattachable, holder)) ->
            {:error, :conversation_busy, %{"why" => "open"}}

          own_policy? and Claim.queued?(id) ->
            {:error, :conversation_busy, %{"why" => "queued"}}

          true ->
            {:ok, {holder, id}}
        end
    end
  end

  defp prepare_session(opened, _env, %{:managed => _, "profile" => _, "project_root" => root}) do
    if opened.project.root_path == root and File.dir?(root) and
         ProjectPath.real_path(root) == {:ok, root},
       do: {:ok, opened},
       else: {:error, :session_unavailable, nil}
  end

  defp prepare_session(_opened, _env, %{"profile" => _}), do: {:error, :session_unavailable, nil}

  defp prepare_session(opened, env, params),
    do: prepared(opened, env, params["interactive"] == true)

  defp prepared(opened, env, interactive?) do
    case SessionConfiguration.prepare_shared(opened, env) do
      {:ok, session} ->
        {:ok, session}

      {:error, reason} when reason in @setup_reasons and interactive? ->
        # cli020 B12: a person at a terminal opens Providers instead.
        {:ok, opened |> Map.put(:open_settings, "providers") |> Map.put(:setup, reason)}

      {:error, reason} ->
        {:error, if(reason in @refusals, do: reason, else: :session_unavailable), nil}
    end
  end

  # Open question 1: one effort env per serve; a client asking for another
  # one is refused (the serve's is named, so the sentence can say it).
  defp same_effort(nil), do: :ok

  defp same_effort(asked) do
    case SessionConfiguration.env_effort() do
      %{value: ^asked} -> :ok
      other -> {:error, :effort_conflict, %{"effort" => if(is_map(other), do: other.value)}}
    end
  end

  # cli020 B23 + F8: `auto` and `full_access` for one session need trust;
  # checked before the provider, so an untrusted project hears that first.
  defp approval_allowed(opened, approval) when approval in ["auto", "full_access"] do
    if match?(%DateTime{}, opened.project.trusted_at),
      do: :ok,
      else: {:error, :untrusted_approval, nil}
  end

  defp approval_allowed(_opened, _approval), do: :ok

  # pass71 F4's read (`PersistedSession.settings_mode/0`), here because an
  # attached client has no database: the desktop's light/dark choice.
  defp settings_mode do
    case SwarmCode.Domain.Repo.query("SELECT mode FROM settings ORDER BY inserted_at LIMIT 1", []) do
      {:ok, %{rows: [[mode]]}} when is_binary(mode) and byte_size(mode) <= 16 -> mode
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp info(session) do
    %{
      "project_id" => session.project.id,
      "project_root" => session.project.root_path,
      "conversation_id" => session.conversation.id,
      "trusted" => match?(%DateTime{}, Map.get(session.project, :trusted_at)),
      "approval_mode" => Map.get(session.project, :approval_mode),
      "notice" => session[:notice],
      "setup" => if(reason = session[:setup], do: Atom.to_string(reason)),
      "open_settings" => session[:open_settings],
      "settings_mode" => session[:settings_mode]
    }
  end

  @doc false
  # The backend of one session, as `PersistedSession.backend_options/4` builds
  # the TUI's (plus the session's approval mode, as `Headless` does, and the
  # conversation claim of a serve).
  @spec backend_spec(map(), map(), String.t(), (atom() -> String.t() | nil)) ::
          Supervisor.child_spec()
  def backend_spec(session, params, epoch, setup_words) do
    notice = session[:notice] || if(reason = session[:setup], do: setup_words.(reason))

    options = [
      mode: :persisted,
      repo: SwarmCode.Domain.Repo,
      project_root: session.project.root_path,
      project_id: session.project.id,
      conversation_id: session.conversation.id,
      source_epoch: epoch,
      approval_mode: params["approval_mode"],
      profile_ref: params["profile"],
      managed: params[:managed],
      first_run_notice: notice,
      extra_read_roots: params["extra_read_roots"],
      agent_lines: agent_lines?(params),
      claim_conversation: true
    ]

    %{
      id: make_ref(),
      start: {PersistedBackend, :start_link, [options]},
      restart: :temporary,
      shutdown: 10_000
    }
  end

  # -- bookkeeping ---------------------------------------------------------------

  defp checked(state, backend, token, retirable?) do
    case state.sessions[backend] do
      %{timer: {_timer, ^token}, clients: 0} = session when retirable? ->
        # A retiring backend admits nobody; it leaves the table at its DOWN.
        state = %{
          state
          | digests: unadmit(state.digests, session),
            sessions: Map.put(state.sessions, backend, %{session | timer: nil})
        }

        state
        |> enqueue(make_ref(), %{kind: :stop, backend: backend, attempt: 1, fence: :retire})
        |> run_lane()

      %{timer: {_timer, ^token}, clients: 0} ->
        arm(state, backend, state.idle_check_ms)

      _stale ->
        state
    end
  end

  defp client_left(state, backend) do
    case state.sessions[backend] do
      nil ->
        state

      session ->
        clients = max(session.clients - 1, 0)
        since = if clients == 0, do: now(), else: session.since

        state =
          %{
            state
            | sessions:
                Map.put(state.sessions, backend, %{session | clients: clients, since: since})
          }
          |> publish(backend)

        if clients == 0, do: arm(state, backend, state.grace_ms), else: state
    end
  end

  defp drop(state, backend) do
    case Map.pop(state.sessions, backend) do
      {nil, _sessions} ->
        state

      {session, sessions} ->
        _ = cancel(session)
        publish(%{state | sessions: sessions, digests: unadmit(state.digests, session)}, backend)
    end
  end

  # A1: what `idle_holder?/2` reads, kept in step with the session: idle is
  # no client and no open's reservation (a retiring backend included: the
  # lobby's open waits behind its stop).
  defp publish(state, backend) do
    case state.sessions[backend] do
      nil ->
        :ets.delete(state.idle_table, backend)

      session ->
        :ets.insert(state.idle_table, {backend, session.clients == 0 and not session.awaiting})
    end

    state
  end

  defp arm(state, backend, ms) do
    session = state.sessions |> Map.fetch!(backend) |> cancel()
    token = make_ref()
    timer = Process.send_after(self(), {:retire, backend, token}, ms)
    %{state | sessions: Map.put(state.sessions, backend, %{session | timer: {timer, token}})}
  end

  defp cancel(%{timer: {timer, _token}} = session) do
    Process.cancel_timer(timer)
    %{session | timer: nil}
  end

  defp cancel(session), do: session

  defp session_env(env) when is_map(env),
    do:
      Map.filter(env, fn {key, _value} ->
        is_binary(key) and String.starts_with?(key, @env_prefixes)
      end)

  # A log line names a category, never a reason's text (it may carry a path,
  # a prompt or an environment value).
  defp category(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp category({:error, reason}), do: category(reason)
  defp category({%{__exception__: true} = error, _stack}), do: inspect(error.__struct__)
  defp category(%{__exception__: true} = error), do: inspect(error.__struct__)
  defp category({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp category(_reason), do: "unknown"

  defp now, do: System.monotonic_time(:millisecond)

  defp digest(nonce), do: :crypto.hash(:sha256, nonce)

  defp result(kind, value), do: %{"op" => "result", "response_kind" => kind, "value" => value}

  defp refused(reason, detail),
    do:
      result("session", %{
        "status" => "refused",
        "reason" => Atom.to_string(reason),
        "detail" => detail
      })
end
