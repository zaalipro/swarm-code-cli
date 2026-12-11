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

  Opens, the rollback of an open nobody waits for any more, and the stop of a
  retiring backend run one at a time, in order, in one lane of owned tasks:
  an open never meets a half-stopped backend of its conversation. An open
  whose caller left, or whose deadline (the request's `timeout_ms`) passed,
  is rolled back when its result arrives (backend stopped, a conversation or
  project it created discarded).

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

  alias SwarmCode.Daemon.Serve.Claim
  alias SwarmCode.Daemon.Service
  alias SwarmCode.Daemon.Service.{PersistedBackend, RunProcesses}
  alias SwarmCode.Daemon.Service.{SessionConfiguration, SessionSelection}
  alias SwarmCode.Protocol.ServiceRequest

  @max_sessions 32
  @grace_ms 30_000
  @idle_check_ms 5_000
  @retire_call_ms 5_000
  @admit_call_ms 1_000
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

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Admits a hello's nonce: the lobby, one session, or `:error`.

  The nonce is the hello's own, unchecked: anything but a wire nonce (43
  base64url characters, 32 bytes) is `:error` without asking the table. The
  table answers within #{@admit_call_ms} ms or the answer is `:error` (the
  Service gives `admit` that long).
  """
  @spec admit(pid(), term()) :: {:ok, map()} | :error
  def admit(server, nonce) when is_pid(server) do
    if nonce?(nonce), do: GenServer.call(server, {:admit, nonce}, @admit_call_ms), else: :error
  catch
    :exit, _reason -> :error
  end

  def admit(_server, _nonce), do: :error

  @doc "How many sessions have a backend (retiring ones included)."
  @spec count(pid()) :: non_neg_integer()
  def count(server), do: GenServer.call(server, :count, 5_000)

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
       tasks: Keyword.fetch!(opts, :tasks),
       backends: Keyword.fetch!(opts, :backends),
       lobby: %{digest: digest(nonce), source_epoch: Keyword.fetch!(opts, :source_epoch)},
       opener: Keyword.get(opts, :opener, &open_session/2),
       backend_spec: Keyword.get(opts, :backend_spec, &backend_spec/4),
       discard: Keyword.get(opts, :discard, &SessionSelection.discard/1),
       env: opts |> Keyword.get_lazy(:env, &System.get_env/0) |> session_env(),
       setup_words: Keyword.get(opts, :setup_words, fn _reason -> nil end),
       retirable?:
         Keyword.get(opts, :retirable?, &PersistedBackend.retirable?(&1, @retire_call_ms)),
       pending?: Keyword.get(opts, :pending?, &RunProcesses.pending?/1),
       grace_ms: Keyword.get(opts, :grace_ms, @grace_ms),
       idle_check_ms: Keyword.get(opts, :idle_check_ms, @idle_check_ms),
       max: Keyword.get(opts, :max_sessions, @max_sessions),
       # backend pid => %{monitor, digest, source_epoch, conversation_id, clients, timer}
       sessions: %{},
       # sha256(nonce) => backend pid (a retiring backend has none)
       digests: %{},
       # monitor ref => {:client, backend} | {:backend, backend}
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

        state = %{
          state
          | sessions: Map.put(state.sessions, backend, %{session | clients: session.clients + 1}),
            watchers: Map.put(state.watchers, ref, {:client, backend})
        }

        {:reply,
         {:ok,
          %{
            nonce: nonce,
            backend: backend,
            capabilities: Service.default_capabilities(),
            source_epoch: session.source_epoch
          }}, state}

      true ->
        {:reply, :error, state}
    end
  end

  def handle_call(:count, _from, state), do: {:reply, map_size(state.sessions), state}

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
    if map_size(state.sessions) + open_jobs(state) >= state.max do
      {:reply, {:ok, refused(:capacity_exceeded, nil)}, state}
    else
      id = make_ref()
      monitor = Process.monitor(caller)

      job = %{
        kind: :open,
        from: from,
        caller: monitor,
        gone: false,
        deadline: now() + timeout_ms,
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
    {job, table} = Map.pop(state.job_table, id)
    state = %{state | lane: nil, job_table: table}
    {:noreply, state |> finish(job, outcome) |> run_lane()}
  end

  # A retire check answered.
  def handle_info({ref, retirable}, state) when is_map_key(state.checks, ref) do
    Process.demonitor(ref, [:flush])
    {{backend, token}, checks} = Map.pop(state.checks, ref)
    {:noreply, checked(%{state | checks: checks}, backend, token, retirable == true)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{lane: %{ref: ref, id: id}} = state) do
    {job, table} = Map.pop(state.job_table, id)
    Logger.error("ncode serve: a session job ended (#{job.kind}, #{category(reason)})")
    state = %{state | lane: nil, job_table: table}
    {:noreply, state |> finish(job, {:refused, :session_unavailable, nil}) |> run_lane()}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.checks, ref) do
    {{backend, token}, checks} = Map.pop(state.checks, ref)
    {:noreply, checked(%{state | checks: checks}, backend, token, false)}
  end

  # The caller of an open left: its job is skipped, or rolled back at its end.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.callers, ref) do
    {id, callers} = Map.pop(state.callers, ref)
    state = %{state | callers: callers}

    case state.job_table[id] do
      %{kind: :open} = job ->
        {:noreply, %{state | job_table: Map.put(state.job_table, id, %{job | gone: true})}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.watchers, ref) do
      {{:client, backend}, watchers} ->
        {:noreply, client_left(%{state | watchers: watchers}, backend)}

      {{:backend, backend}, watchers} ->
        {:noreply, drop(%{state | watchers: watchers}, backend)}

      {nil, _watchers} ->
        {:noreply, state}
    end
  end

  def handle_info({:retire, backend, token}, state) do
    case state.sessions[backend] do
      %{timer: {_timer, ^token}, clients: 0} ->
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
      %{env: _} = state -> %{state | env: :redacted, jobs: :redacted, job_table: :redacted}
      other -> other
    end)
    |> Map.new(fn
      {key, _value} when key in [:message, :log] -> {key, :redacted}
      pair -> pair
    end)
  end

  # -- the lane --------------------------------------------------------------

  defp enqueue(state, id, job),
    do: %{state | jobs: :queue.in(id, state.jobs), job_table: Map.put(state.job_table, id, job)}

  defp open_jobs(state), do: Enum.count(state.job_table, fn {_id, job} -> job.kind == :open end)

  defp run_lane(%{lane: nil} = state) do
    case :queue.out(state.jobs) do
      {:empty, _jobs} ->
        state

      {{:value, id}, jobs} ->
        state = %{state | jobs: jobs}

        case Map.fetch(state.job_table, id) do
          {:ok, %{kind: :open} = job} ->
            cond do
              job.gone ->
                run_lane(forget(state, id, job))

              now() >= job.deadline ->
                GenServer.reply(job.from, {:ok, refused(:session_unavailable, nil)})
                run_lane(forget(state, id, job))

              true ->
                start_job(state, id, job)
            end

          {:ok, job} ->
            start_job(state, id, job)

          :error ->
            run_lane(state)
        end
    end
  end

  defp run_lane(state), do: state

  defp forget(state, id, job) do
    if job[:caller], do: Process.demonitor(job.caller, [:flush])

    %{
      state
      | job_table: Map.delete(state.job_table, id),
        callers: Map.delete(state.callers, job[:caller])
    }
  end

  defp start_job(state, id, job) do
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
    %{
      opener: opener,
      backend_spec: spec,
      setup_words: words,
      backends: backends,
      env: env,
      discard: discard
    } = state

    fn -> start_session({opener, spec, discard}, words, backends, env, job.params, job.epoch) end
  end

  defp job_work(state, %{kind: :stop, backend: backend}) do
    backends = state.backends
    fn -> DynamicSupervisor.terminate_child(backends, backend) end
  end

  defp job_work(state, %{kind: :rollback, backend: backend, session: session}) do
    %{backends: backends, discard: discard} = state

    fn ->
      _ = DynamicSupervisor.terminate_child(backends, backend)
      discard.(session)
    end
  end

  defp finish(state, %{kind: :open} = job, outcome) do
    state = %{state | callers: Map.delete(state.callers, job.caller)}
    Process.demonitor(job.caller, [:flush])
    late? = job.gone or now() >= job.deadline

    case outcome do
      {:ok, backend, _info, session} when late? ->
        # Nobody will connect with this nonce: stop the backend, then discard
        # what the open created. A caller still waiting hears a refusal.
        unless job.gone, do: GenServer.reply(job.from, {:ok, refused(:session_unavailable, nil)})
        enqueue(state, make_ref(), %{kind: :rollback, backend: backend, session: session})

      {:ok, backend, info, _session} ->
        monitor = Process.monitor(backend)

        session = %{
          monitor: monitor,
          digest: digest(job.nonce),
          source_epoch: job.epoch,
          conversation_id: info["conversation_id"],
          clients: 0,
          timer: nil
        }

        state = %{
          state
          | sessions: Map.put(state.sessions, backend, session),
            digests: Map.put(state.digests, session.digest, backend),
            watchers: Map.put(state.watchers, monitor, {:backend, backend})
        }

        value =
          Map.merge(info, %{
            "status" => "opened",
            "nonce" => job.nonce,
            "source_epoch" => job.epoch
          })

        GenServer.reply(job.from, {:ok, result("session", value)})
        # A caller that gave up after this never connects; the grace retires it.
        arm(state, backend, state.grace_ms)

      {:refused, reason, detail} ->
        unless job.gone, do: GenServer.reply(job.from, {:ok, refused(reason, detail)})
        state
    end
  end

  defp finish(state, _job, _outcome), do: state

  # -- the work of one session.open (in an owned task) -------------------------

  defp start_session({opener, spec, discard}, words, backends, env, params, epoch) do
    case opener.(params, env) do
      {:ok, session} ->
        # Everything that could raise runs before the backend starts: a
        # backend started is always answered, so it is never left unowned.
        info = info(session)
        child = spec.(session, params, epoch, words)

        case DynamicSupervisor.start_child(backends, child) do
          {:ok, backend} ->
            {:ok, backend, info, session}

          {:ok, backend, _extra} ->
            {:ok, backend, info, session}

          {:error, {:conversation_busy, why}} ->
            _ = discard.(session)
            {:refused, :conversation_busy, %{"why" => busy_word(why)}}

          other ->
            Logger.error("ncode serve: a session's backend did not start (#{category(other)})")
            _ = discard.(session)
            {:refused, :session_unavailable, nil}
        end

      {:error, reason, detail} when reason in @refusals ->
        {:refused, reason, detail}

      {:error, _reason, _detail} ->
        {:refused, :session_unavailable, nil}
    end
  end

  @doc false
  # The default opener: the desktop's session selection and configuration,
  # as `ncode` does in its own process (`PersistedSession.open_session/3`),
  # with the shared configuration of a serve (`prepare_shared/2`).
  @spec open_session(map(), map()) :: {:ok, map()} | {:error, atom(), map() | nil}
  def open_session(params, env) do
    root = params["project_root"]

    with {:ok, selection} <- selection(root, params["conversation"]),
         {:ok, opened} <- opened(SessionSelection.open(root, conversation: selection)),
         :ok <- approval_allowed(opened, params["approval_mode"]),
         :ok <- claim_available(opened, params["approval_mode"]),
         {:ok, session} <- prepared(opened, env, params["interactive"] == true),
         :ok <- same_effort(session, params["effort"]) do
      {:ok, Map.put(session, :settings_mode, settings_mode())}
    end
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
            matches = Enum.map(rows, fn {id, title} -> %{"id" => id, "title" => title} end)
            {:error, :conversation_ambiguous, %{"count" => count, "matches" => matches}}
        end
    end
  end

  defp opened({:ok, opened}), do: {:ok, opened}

  defp opened({:error, reason}),
    do: {:error, if(reason in @refusals, do: reason, else: :session_unavailable), nil}

  # Checked before the provider, so a busy conversation is said first; the
  # backend's own claim at its start is the one that decides.
  defp claim_available(opened, approval) do
    case Claim.check(opened.conversation.id, own_policy?: approval != nil) do
      :ok ->
        :ok

      {:error, why} ->
        _ = SessionSelection.discard(opened)
        {:error, :conversation_busy, %{"why" => busy_word(why)}}
    end
  end

  defp prepared(opened, env, interactive?) do
    case SessionConfiguration.prepare_shared(opened, env) do
      {:ok, session} ->
        {:ok, session}

      {:error, reason} when reason in @setup_reasons and interactive? ->
        # cli020 B12: a person at a terminal opens Providers instead.
        {:ok, opened |> Map.put(:open_settings, "providers") |> Map.put(:setup, reason)}

      {:error, reason} ->
        _ = SessionSelection.discard(opened)
        {:error, if(reason in @refusals, do: reason, else: :session_unavailable), nil}
    end
  end

  # Open question 1: one effort env per serve; a client asking for another
  # one is refused (the serve's is named, so the sentence can say it).
  defp same_effort(_session, nil), do: :ok

  defp same_effort(session, asked) do
    case SessionConfiguration.env_effort() do
      %{value: ^asked} ->
        :ok

      other ->
        _ = SessionSelection.discard(session)
        {:error, :effort_conflict, %{"effort" => if(is_map(other), do: other.value)}}
    end
  end

  # cli020 B23 + F8: `auto` and `full_access` for one session need trust;
  # checked before the provider, so an untrusted project hears that first.
  defp approval_allowed(opened, approval) when approval in ["auto", "full_access"] do
    if match?(%DateTime{}, opened.project.trusted_at) do
      :ok
    else
      _ = SessionSelection.discard(opened)
      {:error, :untrusted_approval, nil}
    end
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
      first_run_notice: notice,
      extra_read_roots: params["extra_read_roots"],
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
          | digests: Map.delete(state.digests, session.digest),
            sessions: Map.put(state.sessions, backend, %{session | timer: nil})
        }

        state |> enqueue(make_ref(), %{kind: :stop, backend: backend}) |> run_lane()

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

        state = %{
          state
          | sessions: Map.put(state.sessions, backend, %{session | clients: clients})
        }

        if clients == 0, do: arm(state, backend, state.grace_ms), else: state
    end
  end

  defp drop(state, backend) do
    case Map.pop(state.sessions, backend) do
      {nil, _sessions} ->
        state

      {session, sessions} ->
        _ = cancel(session)
        %{state | sessions: sessions, digests: Map.delete(state.digests, session.digest)}
    end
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

  defp busy_word(:queued), do: "queued"
  defp busy_word(_busy), do: "open"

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

  # A wire nonce (the envelope's and the manifest's check).
  defp nonce?(value) when is_binary(value) and byte_size(value) == 43,
    do: match?({:ok, <<_::binary-size(32)>>}, Base.url_decode64(value, padding: false))

  defp nonce?(_value), do: false

  defp result(kind, value), do: %{"op" => "result", "response_kind" => kind, "value" => value}

  defp refused(reason, detail),
    do:
      result("session", %{
        "status" => "refused",
        "reason" => Atom.to_string(reason),
        "detail" => detail
      })
end
