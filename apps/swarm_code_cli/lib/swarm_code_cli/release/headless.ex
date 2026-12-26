defmodule SwarmCodeCLI.Release.Headless do
  @moduledoc """
  The saved session without the full-screen view: `ncode -p PROMPT` (one
  turn, then exit) and `ncode --plain` (the line presenter, for pipes, CI
  and SSH).

  Startup and close are the saved session's own
  (`Release.PersistedSession.with_saved_session/2`: log file, lease, verified
  migrations, session selection, provider resolution, boot recovery, then the
  desktop's quit). This module only adds the service, its client and the
  presenter.

  `run/2` returns the exit code: 0 done, 1 the run failed (or the session
  broke), 2 usage, 3 startup refused. Nothing here prints a stack trace:
  every failure is one line on stderr, and the answer owns stdout, so Logger
  output goes to the private log file, never to stdout.
  """
  @compile {:no_warn_undefined,
            [
              SwarmCode.Daemon.Service,
              SwarmCode.Daemon.Service.PersistedBackend,
              SwarmCode.Daemon.Service.RunProcesses,
              Ecto.UUID
            ]}

  alias SwarmCode.Daemon.Service.{PersistedBackend, RunProcesses}
  alias SwarmCodeCLI.Plain.{OneShot, Options}
  alias SwarmCodeCLI.Release.{Attach, PersistedSession, Reasons, ServeClient, Signals}
  alias SwarmCodeCLI.UI.DataSource.Daemon

  @type mode :: {:prompt, binary(), :text | :json} | {:plain, :text | :ndjson}

  # cli020 B23 + F8: `auto`/`full_access` for one run still need the user's
  # trust in the project (the engine refuses them as `:untrusted_project`).
  @untrusted_approval "--approval auto and full need a trusted project. " <>
                        "Run /trust in ncode first, or use --approval read-only."

  @doc """
  Opens the saved session and runs `mode` in it.

  Options: `project_root` (default `SWARM_PROJECT_ROOT`, else the current
  directory), `conversation` (`"latest"`, `"new"` or a conversation id;
  default `SWARM_CONVERSATION`, else latest), `model` (a session override,
  exported as `SWARM_MODEL_OVERRIDE` for the provider configuration) and `sink`,
  an arity-1 function that hears the prompt's assistant text and reasoning as
  typed events (`Plain.OneShot`, review 1019 RC-1).

  pass 89a: when an `ncode serve` runs on this machine, the session runs in
  it (attached) instead of opening its own storage. `attach` (default
  `&Attach.detect/1`) answers `:own`, `{:attach, probe}` or
  `{:error, failure}`; attached, `--plain`, `--model`, `--max-turns` and
  `--max-budget-usd` are usage errors, refused before any connection.
  `route_logs` (default true; tests pass false) routes Logger to cli.log on
  the attached path. `serve_refusal` (a failure map; default nil) turns a
  detected serve into that failure instead of attaching (`ncode acp`, which
  does not attach in 89a). `lobby_on_start` (tests only: an arity-1 function
  given the open's lobby client pid before it connects; default nil) and
  `tracked_hook` (tests only: given to `Plain.OneShot`; default nil).
  """
  @spec run(mode(), keyword()) :: 0 | 1 | 2 | 3 | 129 | 143
  def run(mode, options \\ []) do
    root = Keyword.get(options, :project_root) || System.get_env("SWARM_PROJECT_ROOT")
    root = if root in [nil, ""], do: File.cwd!(), else: root
    conversation = Keyword.get(options, :conversation) || System.get_env("SWARM_CONVERSATION")
    detect = Keyword.get(options, :attach, &Attach.detect/1)

    # pass 89a: an `ncode serve` on this machine holds the data; attach to it.
    case detect.(nil) do
      {:attach, probe} ->
        cond do
          # pass 89a (r3-contracts R2): `ncode acp` does not attach in 89a.
          refusal = Keyword.get(options, :serve_refusal) ->
            failed(mode, refusal)

          match?({:plain, _}, mode) ->
            failed(mode, Attach.plain_refusal())

          model_override?(options) ->
            failed(mode, Attach.model_refusal())

          # pass 89a (B6): a limit only this process enforces would end with it,
          # while the runs go on in the serve; refused before any connection.
          limits?(options) ->
            failed(mode, Attach.limits_refusal())

          true ->
            run_attached(probe, mode, root, conversation, options)
        end

      {:error, failure} ->
        failed(mode, failure)

      :own ->
        run_own(mode, root, conversation, options)
    end
  rescue
    error ->
      fail_json(
        mode,
        "ncode stopped unexpectedly (#{inspect(error.__struct__)}).",
        Reasons.get(:unexpected_error)
      )
  catch
    kind, _ ->
      fail_json(mode, "ncode stopped unexpectedly (#{kind}).", Reasons.get(:unexpected_error))
  end

  # pass 89a (T11-F9): a model asked for by the option or the launcher's env;
  # an empty value is none, from either source.
  defp model_override?(options),
    do:
      Keyword.get(options, :model) not in [nil, ""] or
        System.get_env("SWARM_MODEL_OVERRIDE") not in [nil, ""]

  defp limits?(options),
    do: Keyword.get(options, :max_turns) != nil or Keyword.get(options, :max_budget_usd) != nil

  defp run_own(mode, root, conversation, options) do
    if model = Keyword.get(options, :model), do: System.put_env("SWARM_MODEL_OVERRIDE", model)
    open = Keyword.get(options, :with_saved_session, &PersistedSession.with_saved_session/2)

    with {:ok, selection} <- selection(conversation),
         {:ok, code} <-
           open.(
             [project_root: root, conversation: selection],
             &run_session(&1, mode, options)
           ) do
      code
    else
      {:error, failure} -> failed(mode, failure)
    end
  end

  defp failed(mode, failure),
    do:
      json_failure(
        mode,
        failure.message,
        PersistedSession.report(failure),
        Reasons.for_failure(failure)
      )

  @doc "The management channel opens the exact attached session before requesting any prompt bytes."
  def managed(probe, root, conversation, ref, read_prompt, options \\ []) do
    run_attached(
      probe,
      {:prompt, "", :json},
      root,
      conversation,
      [profile: ref, approval_mode: "read_only", fail_on_denied: true, read_prompt: read_prompt] ++
        options
    )
  end

  # pass 89a: the session runs in the serve. Its own socket carries the
  # turn; the lobby client is closed as soon as the session is open (the
  # `run.pending` checks open their own, `Attach.pending_checker/1`).
  defp run_attached(probe, mode, root, conversation, options) do
    if Keyword.get(options, :route_logs, true), do: PersistedSession.route_logs()
    {:ok, selection} = selection(conversation)
    approval = Keyword.get(options, :approval_mode)

    params =
      Attach.open_params(root, selection,
        approval_mode: approval,
        extra_read_roots: Keyword.get(options, :extra_read_roots, []),
        interactive: false,
        effort: if(options[:profile], do: nil, else: Attach.client_effort())
      )

    params = if ref = options[:profile], do: Map.put(params, "profile", ref), else: params

    # Tests only (R3-11.3): `lobby_on_start` sees the lobby client of this open,
    # never the pending checks' clients.
    connect_opts =
      case Keyword.get(options, :lobby_on_start) do
        fun when is_function(fun, 1) -> [on_start: fun]
        _ -> []
      end

    answer =
      case ServeClient.connect(probe.socket, probe.nonce, connect_opts) do
        # U07: the lobby that greets must be the serve detection found.
        {:ok, client, %{source_epoch: epoch}} when epoch == probe.source_epoch ->
          try do
            ServeClient.open_session(client, params)
          after
            ServeClient.close(client)
          end

        {:ok, client, _other_epoch} ->
          ServeClient.close(client)
          {:error, :unavailable}

        {:error, _} ->
          {:error, :unavailable}
      end

    case answer do
      {:ok, opened} ->
        if options[:profile] do
          with true <-
                 opened.project_root == root and conversation in ["new", opened.conversation_id],
               text when is_binary(text) and byte_size(text) in 1..262_144 <-
                 options[:read_prompt].(opened.conversation_id) do
            attached_session(probe, opened, {:prompt, text, :json}, approval, options)
          else
            _ -> failed(mode, Attach.unavailable())
          end
        else
          attached_session(probe, opened, mode, approval, options)
        end

      # pass 89a gate C (GCS3): a SIGTERM or SIGHUP that came while the open
      # waited is the exit's cause when the open then failed, as on the own
      # path (an open that worked leaves it to the one-shot, which ends with
      # it). Nothing is stopped: the open failed, and runs in the serve are
      # never this one's.
      {:error, failure} ->
        receive do
          {:shutdown_signal, signal} when signal in [:sigterm, :sighup] ->
            opening_signal(mode, signal)
        after
          0 -> open_failed(mode, failure, selection)
        end
    end
  end

  defp open_failed(mode, {:refused, :untrusted_approval, _detail}, _selection) do
    IO.puts(:stderr, "ncode: " <> @untrusted_approval)
    json_failure(mode, @untrusted_approval, 3, Reasons.get(:untrusted_approval))
  end

  defp open_failed(mode, {:refused, reason, detail}, selection),
    do: failed(mode, Attach.refusal(reason, detail, selection))

  # r3-contracts R3: bad session options are a usage error, not a dead serve.
  defp open_failed(mode, :invalid_request, _selection), do: failed(mode, Attach.invalid_request())
  defp open_failed(mode, _failure, _selection), do: failed(mode, Attach.unavailable())

  # The words and the code of a signal that ended the attempt to open.
  defp opening_signal(mode, signal) do
    name = if signal == :sigterm, do: "SIGTERM", else: "SIGHUP"
    sentence = "closed by #{name} while opening the session in ncode serve."
    IO.puts(:stderr, "ncode: " <> sentence)
    json_failure(mode, sentence, Signals.exit_code(signal), Reasons.get(signal))
  end

  defp attached_session(probe, opened, mode, approval, options) do
    session = Attach.session(opened)
    if notice = opened.notice, do: IO.puts(:stderr, "ncode: " <> notice)
    warn_full_access(session, mode, approval)
    {:ok, supervisor} = Supervisor.start_link([], strategy: :one_for_all, max_restarts: 0)
    # C19: the attached client tree ends with its caller, even when a :kill
    # skips the `after` below. Serve-owned runs are untouched: the source
    # closes, the one-shot finishes as :session_closed and its check job
    # ends with it. The guard ends with the supervisor.
    caller = self()
    spawn(fn -> guard_client(caller, supervisor) end)
    # T11-F3: unlinked only once the guard exists, so no moment leaves the
    # supervisor both unlinked and unguarded (a caller that dies before this
    # line takes the linked supervisor with it; the guard's stop then meets a
    # dead supervisor, which it tolerates).
    Process.unlink(supervisor)

    try do
      case child(
             supervisor,
             Daemon,
             [
               socket_path: probe.socket,
               nonce: opened.nonce,
               source_epoch: opened.source_epoch
             ] ++ source_options(mode)
           ) do
        {:ok, source} ->
          present(
            mode,
            source,
            opened.source_epoch,
            opened.conversation_id,
            one_shot_options({:attached, probe}, opened.project_root, options)
          )

        _ ->
          fail_json(
            mode,
            "ncode serve did not take the session.",
            Reasons.get(:session_unavailable)
          )
      end
    after
      if Process.alive?(supervisor), do: Supervisor.stop(supervisor, :normal, 15_000)
    end
  end

  @doc false
  # pass 89a (E33): a one-shot follows only the runs its prompt starts, so its
  # sends never wait on the conversation's queue (the service refuses one that
  # would, `"queue" => false`); `--plain` keeps the queue, like the screen.
  @spec source_options(mode()) :: keyword()
  def source_options({:prompt, _prompt, _format}), do: [dispatch_queue: false]
  def source_options(_mode), do: []

  # pass 89a (C19, T11-OOS): stops a session's client supervisor (attached or
  # own) when its caller dies; ends as soon as either is gone.
  defp guard_client(caller, supervisor) do
    caller_ref = Process.monitor(caller)
    supervisor_ref = Process.monitor(supervisor)

    receive do
      {:DOWN, ^caller_ref, :process, _, _} ->
        try do
          Supervisor.stop(supervisor, :shutdown, 15_000)
        catch
          :exit, _ -> :ok
        end

      {:DOWN, ^supervisor_ref, :process, _, _} ->
        :ok
    end
  end

  @doc """
  cli020 B4: a `-p … --json` that ends before the run prints the summary
  object anyway (stdout is the script's), beside the stderr line. Returns
  `code`. Other modes print nothing.

  pass76: the object carries a stable `reason` word (`Release.Reasons`);
  without one it is `usage` for exit 2 and `startup_failed` otherwise.
  """
  @spec json_failure(mode() | :json | term(), String.t(), non_neg_integer(), String.t() | nil) ::
          non_neg_integer()
  def json_failure(mode, sentence, code, reason \\ nil)

  def json_failure(:json, sentence, code, reason), do: print_failure(sentence, code, reason)

  def json_failure({:prompt, _prompt, :json}, sentence, code, reason),
    do: print_failure(sentence, code, reason)

  # cli020 B23: a stream ends with the summary object whatever stopped it.
  def json_failure(:stream_json, sentence, code, reason),
    do: print_failure(sentence, code, reason, %{"type" => "summary"})

  def json_failure({:prompt, _prompt, :stream_json}, sentence, code, reason),
    do: print_failure(sentence, code, reason, %{"type" => "summary"})

  def json_failure(_mode, _sentence, code, _reason), do: code

  defp print_failure(sentence, code, reason, extra \\ %{}) do
    if code != 0 do
      object =
        Map.merge(extra, %{
          "state" => "not_started",
          "reason" => reason || Reasons.for_failure(%{status: code}),
          "conversation_id" => nil,
          "run_id" => nil,
          "text" => "",
          "error" => sentence,
          "question" => nil,
          "denied" => [],
          "exit_code" => code
        })

      IO.puts(Jason.encode!(object))
    end

    code
  end

  defp fail_json(mode, text, reason), do: json_failure(mode, text, fail(text), reason)

  # -- startup ----------------------------------------------------------------

  defp selection(value) when value in [nil, "", "latest"], do: {:ok, :latest}
  defp selection("new"), do: {:ok, :new}

  # cli020 B19: an id, an id prefix or a title; the session resolves it.
  defp selection(value) when is_binary(value), do: {:ok, value}

  defp run_session(session, mode, options) do
    approval = Keyword.get(options, :approval_mode)

    if approval in ["auto", "full_access"] and not trusted?(session.project) do
      IO.puts(:stderr, "ncode: " <> @untrusted_approval)
      json_failure(mode, @untrusted_approval, 3, Reasons.get(:untrusted_approval))
    else
      start_session(session, mode, approval, options)
    end
  end

  # `-o FILE` is written from a session that may have another working folder.
  defp expand_output_file(file) when is_binary(file) and file != "", do: Path.expand(file)
  defp expand_output_file(file), do: file

  defp trusted?(%{trusted_at: %DateTime{}}), do: true
  defp trusted?(_project), do: false

  defp start_session(session, mode, approval, options) do
    # First-run onboarding (D3) says on stderr that it wrote the provider row.
    if notice = session[:notice], do: IO.puts(:stderr, "ncode: " <> notice)
    warn_full_access(session, mode, approval)
    # cli020 B10: folders a hard exit left behind go first.
    _ = SwarmCodeCLI.Release.SocketSweep.sweep()
    {dir, stat} = private_directory()
    {:ok, supervisor} = Supervisor.start_link([], strategy: :one_for_all, max_restarts: 0)
    # pass 89a (T11-OOS): the same guard as the attached path. `ncode acp` runs
    # one prompt per worker in a long-lived VM, and a worker killed by a cancel
    # skips the `after` below; the guard still stops this session's tree.
    caller = self()
    spawn(fn -> guard_client(caller, supervisor) end)
    Process.unlink(supervisor)

    try do
      source_epoch = Ecto.UUID.generate()
      nonce = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      socket = Path.join(dir, "s")

      with {:ok, backend} <-
             child(
               supervisor,
               PersistedBackend,
               backend_options(session, source_epoch, options)
             ),
           {:ok, _service} <-
             child(supervisor, SwarmCode.Daemon.Service,
               socket_path: socket,
               nonce: nonce,
               source_epoch: source_epoch,
               backend: backend
             ),
           {:ok, source} <-
             child(
               supervisor,
               Daemon,
               [socket_path: socket, nonce: nonce, source_epoch: source_epoch] ++
                 source_options(mode)
             ) do
        present(
          mode,
          source,
          source_epoch,
          session.conversation.id,
          one_shot_options(:own, session.project.root_path, options)
        )
      else
        _ ->
          fail_json(
            mode,
            "The saved session could not start its service.",
            Reasons.get(:session_unavailable)
          )
      end
    after
      if Process.alive?(supervisor), do: Supervisor.stop(supervisor, :normal, 15_000)
      remove_private_directory(dir, stat)
    end
  end

  @doc false
  # The backend of a session without the full screen, as
  # `PersistedSession.backend_options/4` builds the screen's.
  @spec backend_options(map(), String.t(), keyword()) :: keyword()
  def backend_options(session, source_epoch, options) do
    [
      mode: :persisted,
      repo: SwarmCode.Domain.Repo,
      project_root: session.project.root_path,
      project_id: session.project.id,
      conversation_id: session.conversation.id,
      source_epoch: source_epoch,
      approval_mode: Keyword.get(options, :approval_mode),
      # pass 77 C-FEAT-12: `--add-dir` folders, read-only for this run.
      extra_read_roots: Keyword.get(options, :extra_read_roots, []),
      # No panel draws the lines a model writes about a run's agents.
      agent_lines: false
    ]
  end

  @doc false
  # pass 89a (GB5c-B16): the one-shot's options of each path, public so a test
  # takes the exact ones `present/5` is given. The own path asks its own
  # process registry whether a finished workflow still starts its next turn;
  # the attached one asks the serve (`run.pending` through the probe).
  @spec one_shot_options(:own | {:attached, map()}, String.t(), keyword()) :: keyword()
  # A finished workflow starts its continuation before its process ends,
  # and may hand it to a task that waits for a compaction.
  def one_shot_options(:own, project_root, options),
    do: present_options(project_root, options) ++ [launch_pending?: &RunProcesses.pending?/1]

  def one_shot_options({:attached, probe}, project_root, options),
    do:
      present_options(project_root, options) ++
        [
          launch_pending?: Attach.pending_checker(probe),
          recheck_ms: 250,
          attached?: true
        ]

  # The one-shot's options from the launcher's (both the own and the attached path).
  defp present_options(project_root, options) do
    [
      fail_on_denied: Keyword.get(options, :fail_on_denied, false),
      project_root: project_root,
      # cli020 B23
      max_turns: Keyword.get(options, :max_turns),
      max_budget_usd: Keyword.get(options, :max_budget_usd),
      # pass 77 C-FEAT-10: `--image` files and `-o`, the answer's file.
      images: Keyword.get(options, :images, []),
      output_file: expand_output_file(Keyword.get(options, :output_file)),
      output: Keyword.get(options, :output, :standard_io),
      # review 1019 RC-1: the typed events of the turn (`ncode acp`).
      sink: Keyword.get(options, :sink),
      # pass 89a (R3-11.4): tests hear which runs the one-shot tracks.
      tracked_hook: Keyword.get(options, :tracked_hook)
    ]
  end

  # pass71 F9 (review R6): `-p` runs with the project's approval mode, and in
  # full access nothing asks; say so once, before the turn, on stderr.
  @doc false
  def warn_full_access(session, mode, approval \\ nil)

  def warn_full_access(%{project: project}, {:prompt, _, _} = mode, approval)
      when is_binary(approval),
      do: warn_full_access(%{project: %{project | approval_mode: approval}}, mode, nil)

  def warn_full_access(%{project: %{approval_mode: "full_access"}}, {:prompt, _, _}, nil) do
    IO.puts(
      :stderr,
      "ncode: this project is in full access: commands and edits run without asking " <>
        "(/approval auto in ncode to change it)."
    )
  end

  def warn_full_access(_session, _mode, _approval), do: :ok

  defp present({:prompt, prompt, format}, source, epoch, conversation, extra) do
    OneShot.run(
      Keyword.merge(
        [
          data_source: source,
          source_epoch: epoch,
          conversation_id: conversation,
          prompt: prompt,
          format: format,
          progress: tty?(:stderr)
        ],
        extra
      )
    )
  end

  defp present({:plain, format}, source, epoch, conversation, extra) do
    {:ok, plain} =
      SwarmCodeCLI.Plain.Session.start_link(
        data_source: source,
        source_epoch: epoch,
        conversation_id: conversation,
        now: System.system_time(:millisecond),
        clock: fn -> System.system_time(:millisecond) end,
        input: :standard_io,
        output: :standard_io,
        error: :standard_error,
        # At the end of the input the session waits for the runs it started.
        eof: :wait,
        options: %Options{format: format, banner: :saved, detached_runs?: false},
        observer: self()
      )

    Process.unlink(plain)
    monitor = Process.monitor(plain)

    receive do
      {:plain_session, ^plain, {:closed, reason}} ->
        Process.demonitor(monitor, [:flush])

        summary =
          receive do
            {:plain_session, ^plain, {:summary, summary}} -> summary
          after
            0 -> %{refused: 0, denied: 0}
          end

        plain_exit(reason, summary, Keyword.get(extra, :fail_on_denied, false))

      # cli020 B9: SIGTERM/SIGHUP detach the presenter; the session's close
      # (with_saved_session) stops the live runs.
      {:shutdown_signal, signal} when signal in [:sigterm, :sighup] ->
        _ = SwarmCodeCLI.Plain.Session.close(plain, :interrupt)
        Process.demonitor(monitor, [:flush])
        IO.puts(:stderr, "ncode: " <> SwarmCodeCLI.Release.Signals.words(signal))
        SwarmCodeCLI.Release.Signals.exit_code(signal)

      {:DOWN, ^monitor, :process, ^plain, _} ->
        fail("The plain session stopped unexpectedly.")
    end
  end

  @doc """
  cli020 B6/B3: the exit code of a `--plain` session from how it closed and
  its summary: a refused send fails a clean close, and so does a denied
  approval with `--fail-on-denied`.
  """
  @spec plain_exit(atom(), map(), boolean()) :: 0 | 1
  def plain_exit(reason, summary, fail_on_denied?) do
    code = plain_code(reason)

    cond do
      code != 0 -> code
      Map.get(summary, :refused, 0) > 0 -> 1
      fail_on_denied? and Map.get(summary, :denied, 0) > 0 -> 1
      true -> 0
    end
  end

  defp plain_code(reason) when reason in [:eof, :detach, :interrupt], do: 0
  defp plain_code(:run_failed), do: 1

  defp plain_code(:needs_input) do
    IO.puts(
      :stderr,
      "ncode: the run was waiting for an approval and was stopped when input ended. " <>
        "Answer it before closing stdin (approve or deny), or allow it with /approval auto, then rerun."
    )

    1
  end

  defp plain_code(:eof_timeout) do
    IO.puts(
      :stderr,
      "ncode: input ended and the runs were still going after 10 minutes, so they were stopped."
    )

    1
  end

  defp plain_code(reason),
    do:
      fail("The plain session closed: #{reason |> Atom.to_string() |> String.replace("_", " ")}.")

  # -- plumbing ---------------------------------------------------------------

  defp child(supervisor, module, options) do
    Supervisor.start_child(
      supervisor,
      Supervisor.child_spec({module, options}, restart: :temporary, shutdown: 10_000)
    )
  end

  defp private_directory do
    dir =
      Path.join(
        "/tmp",
        "scl-h-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    case File.mkdir(dir) do
      :ok ->
        File.chmod!(dir, 0o700)
        {dir, File.lstat!(dir)}

      {:error, :eexist} ->
        private_directory()
    end
  end

  defp remove_private_directory(dir, stat) do
    case File.lstat(dir) do
      {:ok, current}
      when current.inode == stat.inode and current.major_device == stat.major_device and
             current.type == :directory ->
        File.rm(Path.join(dir, "s"))
        File.rmdir(dir)

      _ ->
        :ok
    end
  end

  defp tty?(device) do
    :prim_tty.isatty(device) == true
  catch
    _, _ -> false
  end

  defp fail(text) do
    IO.puts(:stderr, "ncode: " <> text)
    1
  end
end
