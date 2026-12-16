defmodule SwarmCodeCLI.Release.Attach do
  @moduledoc """
  pass 89a: a local `ncode` (full screen or `-p`) attaches to an
  `ncode serve` that runs on this machine, instead of being refused by the
  lease it holds. `--plain` never attaches; a running serve gets `plain_refusal/0`.

  `detect/2` reads `<runtime>/daemon.json` (the canonical runtime folder, as
  serve's own boot resolves it) and answers:

  - `{:attach, probe}`: a serve of this protocol body version greeted with
    the manifest's nonce and epoch;
  - `{:error, version_failure(version)}`: the manifest names another body
    version and its socket accepts or cannot be checked (`live/2`, another
    body version: `:none` when the dial proves nobody listens, otherwise
    `{:mismatch, foreign_probe}`); such a serve is never greeted, attached
    to or stopped through its pid;
  - `{:error, unavailable()}`: a serve of this body version that answered
    with another epoch, or did not greet while its socket still accepts or
    cannot be ruled out;
  - `:own`: no manifest, one that cannot be read, or a manifest (of any body
    version) whose socket nobody accepts on. The session then opens its own
    storage as before.

  A non-nil test boot never attaches. In the test environment attach is
  disabled by default; an explicit `enabled: true` with a nil boot permits
  it.
  """
  @compile {:no_warn_undefined,
            [SwarmCode.Daemon.Platform.Paths, SwarmCode.Daemon.Serve.Manifest]}
  alias SwarmCodeCLI.Release.{PersistedSession, ServeClient, Words}

  # The local `--resume`'s exact-id test (`Ecto.UUID.cast/1` giving the
  # value back) is a lowercase 8-4-4-4-12 hex id (B29).
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  @typedoc "A serve this ncode may attach to: a validated manifest of this protocol body version."
  @type probe :: %{
          socket: Path.t(),
          nonce: String.t(),
          source_epoch: String.t(),
          version: String.t(),
          pid: pos_integer(),
          body_version: pos_integer(),
          started_at: String.t()
        }

  @typedoc """
  A serve named by a manifest of another protocol body version (the
  manifest's `other_version`): only its body version, and its version and pid
  when the manifest holds them, are known. It is for the words only: never
  greeted, attached to, or stopped through its pid.
  """
  @type foreign_probe :: %{
          socket: Path.t(),
          body_version: integer(),
          version: String.t() | nil,
          pid: pos_integer() | nil,
          nonce: nil,
          source_epoch: nil,
          started_at: nil
        }

  @doc "The canonical `daemon.sock` and `daemon.json` of this user; `:error` without a home."
  @spec paths() :: {:ok, %{socket: Path.t(), manifest: Path.t()}} | :error
  def paths do
    case System.user_home() do
      home when is_binary(home) and home != "" -> paths(home)
      _no_home -> :error
    end
  end

  @doc false
  # The same for an explicit home (tests; serve's `BootConfig.canonical/3`
  # resolves with `env: %{}` too).
  @spec paths(Path.t()) :: {:ok, %{socket: Path.t(), manifest: Path.t()}} | :error
  def paths(home) do
    platform = if match?({:unix, :darwin}, :os.type()), do: :macos, else: :linux

    case SwarmCode.Daemon.Platform.Paths.resolve(
           platform: platform,
           mode: :production,
           home: home,
           env: %{}
         ) do
      {:ok, paths} -> {:ok, %{socket: paths.socket, manifest: paths.socket_metadata}}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  @doc """
  The serve at `paths`. A manifest of another protocol body version is never
  greeted (such a serve may refuse the hello); only the dial is asked
  (another body version: `:none` when the dial proves nobody listens,
  otherwise `{:mismatch, foreign_probe}`, a listener or a dial that cannot
  decide). A manifest of this body version is greeted with its nonce:
  `{:ok, probe}` when the serve answers with the manifest's epoch;
  `{:busy, probe}` when it answers with another epoch, or does not greet and
  the dial does not find it gone; `:none` when it does not greet and the dial
  finds it gone. No manifest, or one that cannot be read, is `:none`. A
  foreign probe appears only in `:mismatch` (a consumer tells it by
  `nonce: nil`); it is for words only, never signalled.

  `dial:` (default: a bare connect bounded at 1 s) answers `{:ok, handle}`
  (somebody accepts; the handle is closed at once), `{:error, :enoent}` or
  `{:error, :econnrefused}` (nobody: the only answers taken as absence), or
  anything else (cannot tell). `timeout:` bounds the greeting (default
  2_000): a number of ms, or a function asked for it right before the
  greeting (what is left of a caller's own deadline once the manifest was
  read; pass 89a updates lane round 8, R3-14.9). With nothing left nobody
  is greeted, and the dial decides as for a greeting that failed.
  """
  @spec live(%{socket: Path.t(), manifest: Path.t()}, keyword()) ::
          {:ok, probe()} | {:busy, probe()} | {:mismatch, probe() | foreign_probe()} | :none
  def live(%{socket: socket, manifest: manifest}, opts \\ []) do
    case File.lstat(manifest) do
      {:error, :enoent} -> :none
      _ -> live_manifest(socket, manifest, opts)
    end
  end

  defp live_manifest(socket, manifest, opts) do
    read = Keyword.get(opts, :read_manifest, &SwarmCode.Daemon.Serve.Manifest.read/1)
    timeout = Keyword.get(opts, :timeout, 2_000)
    dial = Keyword.get(opts, :dial, &bare_connect/1)

    case read.(manifest) do
      {:ok, fields} ->
        probe = Map.put(fields, :socket, socket)

        if probe.body_version != SwarmCode.Daemon.Serve.Manifest.body_version(),
          do: other_version(probe, dial),
          else: greet(probe, timeout, dial)

      {:error, {:other_version, %{body_version: body_version, version: version, pid: pid}}} ->
        other_version(
          %{
            socket: socket,
            body_version: body_version,
            version: version,
            pid: pid,
            nonce: nil,
            source_epoch: nil,
            started_at: nil
          },
          dial
        )

      _ ->
        :none
    end
  end

  # Another body version is never greeted, and its pid only ever reaches the
  # words: only a dial that proves nobody listens is :none (CQ-7.1, C).
  defp other_version(probe, dial) do
    case listener(probe.socket, dial) do
      :absent -> :none
      _listening_or_unknown -> {:mismatch, probe}
    end
  end

  defp greet(probe, timeout, dial) do
    case greeting(probe, greeting_ms(timeout)) do
      {:ok, client, hello} ->
        ServeClient.close(client)
        if hello.source_epoch == probe.source_epoch, do: {:ok, probe}, else: {:busy, probe}

      {:error, _} ->
        case listener(probe.socket, dial) do
          :absent -> :none
          _listening_or_unknown -> {:busy, probe}
        end
    end
  end

  defp greeting_ms(timeout) when is_function(timeout, 0), do: timeout.()
  defp greeting_ms(timeout), do: timeout

  defp greeting(probe, ms) when is_integer(ms) and ms > 0,
    do: ServeClient.connect(probe.socket, probe.nonce, timeout: ms)

  defp greeting(_probe, _spent), do: {:error, :expired}

  # B31: only a definite answer is absence; a timeout or a local error is not.
  # A handle the dial returns is closed here, at once.
  defp listener(socket, dial) do
    case dial.(socket) do
      {:ok, handle} ->
        :gen_tcp.close(handle)
        :listening

      {:error, reason} when reason in [:enoent, :econnrefused] ->
        :absent

      _other ->
        :unknown
    end
  end

  # The default dial: a bare connect bounded at 1 s; `listener/2` closes the
  # handle. A path longer than a socket address holds is `:badarg`: OTP 28
  # exits the caller with it (pass 89a updates lane round 12), an older one
  # may raise ArgumentError; both are caught, and neither is absence.
  defp bare_connect(socket) do
    :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], 1_000)
  rescue
    ArgumentError -> {:error, :badarg}
  catch
    :exit, :badarg -> {:error, :badarg}
  end

  @spec detect(term(), keyword()) :: :own | {:attach, probe()} | {:error, map()}
  def detect(test_boot, opts \\ [])
  def detect(test_boot, _opts) when test_boot != nil, do: :own

  def detect(nil, opts) do
    enabled? =
      Keyword.get_lazy(opts, :enabled, fn ->
        Application.get_env(:swarm_code_cli, :serve_attach, true)
      end)

    with true <- enabled?,
         {:ok, paths} <- Keyword.get_lazy(opts, :paths, &paths/0) |> ok() do
      # Client connections may each start a fresh bridge. Control probes use live/2's shorter limit.
      probe_opts =
        opts
        |> Keyword.take([:timeout, :dial])
        |> Keyword.put_new(:timeout, ServeClient.connect_timeout_ms())

      case live(paths, probe_opts) do
        {:ok, probe} -> {:attach, probe}
        {:busy, _probe} -> {:error, unavailable()}
        {:mismatch, probe} -> {:error, version_failure(probe.version)}
        :none -> :own
      end
    else
      _ -> :own
    end
  end

  defp ok({:ok, paths}), do: {:ok, paths}
  defp ok(%{socket: _, manifest: _} = paths), do: {:ok, paths}
  defp ok(_other), do: :error

  @spec open_params(Path.t(), :latest | :new | String.t(), keyword()) :: map()
  def open_params(root, selection, opts \\ []) do
    %{
      "project_root" => Path.expand(root),
      "conversation" => conversation(selection),
      "approval_mode" => Keyword.get(opts, :approval_mode),
      "extra_read_roots" => Keyword.get(opts, :extra_read_roots, []),
      "interactive" => Keyword.get(opts, :interactive, false),
      "effort" => Keyword.get(opts, :effort),
      "skip_held" => Keyword.get(opts, :skip_held, false) == true
    }
  end

  @doc """
  The effort env of this process (`NCODE_EFFORT`, else `SWARM_EFFORT`), sent
  as `session.open`'s `effort`: one serve has one effort env (Open question 1).
  """
  @spec client_effort(map()) :: String.t() | nil
  def client_effort(env \\ System.get_env()) do
    value =
      Enum.find_value(~w(NCODE_EFFORT SWARM_EFFORT), fn name ->
        case Map.get(env, name) do
          nil -> nil
          raw -> if String.trim(raw) == "", do: nil, else: raw
        end
      end)

    if is_binary(value) and Regex.match?(~r/\A[a-z0-9][a-z0-9_-]{0,23}\z/, value), do: value
  end

  @doc """
  The `launch_pending?` of an attached `ncode -p`: each check opens a fresh
  lobby connection (the one-shot holds none between checks), refuses a serve
  with another epoch, asks `run.pending` and closes. `:unavailable` after one
  retry ends the one-shot's wait with a failure instead of waiting forever.
  """
  @spec pending_checker(probe()) :: (String.t() -> boolean() | :unavailable)
  def pending_checker(probe), do: fn run_id -> check_pending(probe, run_id, 2) end

  defp check_pending(_probe, _run_id, 0), do: :unavailable

  defp check_pending(probe, run_id, tries) do
    answer =
      case ServeClient.connect(probe.socket, probe.nonce) do
        {:ok, client, %{source_epoch: epoch}} when epoch == probe.source_epoch ->
          try do
            ServeClient.run_pending?(client, run_id)
          after
            ServeClient.close(client)
          end

        {:ok, client, _other_epoch} ->
          ServeClient.close(client)
          :unavailable

        {:error, _} ->
          :unavailable
      end

    if answer == :unavailable, do: check_pending(probe, run_id, tries - 1), else: answer
  end

  defp conversation(:latest), do: "latest"
  defp conversation(:new), do: "new"
  defp conversation(value) when is_binary(value), do: value

  @doc """
  The session map `PersistedSession.run_ui` and `Headless` read, built from
  the serve's answer. Only `trusted?` checks read `trusted_at`, so a trusted
  project carries the time of this call.
  """
  @spec session(ServeClient.opened()) :: map()
  def session(opened) do
    %{
      project: %{
        id: opened.project_id,
        root_path: opened.project_root,
        approval_mode: opened.approval_mode,
        trusted_at: if(opened.trusted, do: DateTime.utc_now())
      },
      conversation: %{id: opened.conversation_id},
      notice: opened.notice,
      open_settings: opened.open_settings,
      settings_mode: Map.get(opened, :settings_mode)
    }
  end

  @doc """
  The words of a typed `session.open` refusal: the serve answered. A failed
  connection or greeting, or a request that got no reply, is `unavailable/0`
  instead, never one of these.
  """
  @spec refusal(atom(), map() | nil, :latest | :new | String.t()) :: map()
  def refusal(:conversation_ambiguous, %{count: count, matches: rows}, value)
      when is_binary(value),
      do: PersistedSession.resume_failure(value, {:ambiguous, count, rows})

  def refusal(:conversation_not_found, _detail, value) when is_binary(value) do
    if Regex.match?(@uuid, value),
      do: Words.session_failure(:conversation_not_found, value),
      else: PersistedSession.resume_failure(value, :none)
  end

  def refusal(:capacity_exceeded, _detail, _selection),
    do:
      Words.failure(
        1,
        "ncode serve is at capacity for opening sessions.",
        "Try again once a running turn or another open ncode session has ended.",
        :session_unavailable
      )

  def refusal(:untrusted_approval, _detail, _selection),
    do:
      Words.failure(
        3,
        "--approval auto and full need a trusted project.",
        "Run /trust in ncode first, or use --approval read-only.",
        :untrusted_approval
      )

  def refusal(:conversation_busy, %{why: :queued}, _selection),
    do:
      Words.failure(
        1,
        "That conversation has queued prompts that would run under this --approval.",
        "Open it without --approval first, or pick another conversation.",
        :session_unavailable
      )

  def refusal(:conversation_busy, _detail, _selection),
    do:
      Words.failure(
        1,
        "That conversation is open in another ncode session.",
        "Open it there, or pick another one (ncode --new, ncode --resume).",
        :session_unavailable
      )

  def refusal(:effort_conflict, detail, _selection) do
    effort = if is_map(detail), do: detail[:effort]
    running = if effort, do: "effort #{effort}", else: "no effort env"

    Words.failure(
      2,
      "ncode serve runs with #{running}; this ncode asks for another one.",
      "Unset NCODE_EFFORT (and SWARM_EFFORT), or restart ncode serve with it.",
      :usage
    )
  end

  def refusal(:session_unavailable, _detail, _selection),
    do:
      Words.failure(
        1,
        "ncode serve could not open this session.",
        "Try again or check ncode serve status.",
        :session_unavailable
      )

  def refusal(reason, _detail, selection)
      when reason in [
             :provider_required,
             :endpoint_required,
             :model_required,
             :unknown_model,
             :invalid_project
           ],
      do: Words.session_failure(reason, selection)

  # A typed refusal these words do not name, or a detail they cannot read:
  # the serve answered, so it is not `unavailable/0`.
  def refusal(_reason, _detail, selection), do: refusal(:session_unavailable, nil, selection)

  @doc "A serve that did not answer: no connection, no greeting, or no reply."
  @spec unavailable() :: map()
  def unavailable,
    do:
      Words.failure(
        1,
        "ncode serve on this machine did not answer.",
        "Check it with ncode serve status; if it still does not answer, run ncode serve stop.",
        :session_unavailable
      )

  @doc "r3-contracts R3: `session.open`'s options failed the protocol's limits (never sent)."
  @spec invalid_request() :: map()
  def invalid_request,
    do:
      Words.failure(
        2,
        "These session options are not valid for ncode serve.",
        "Check the project path, the --add-dir folders and the --resume selection (an ID, or a title of at most 120 characters without control characters).",
        :usage
      )

  @spec plain_refusal() :: map()
  def plain_refusal,
    do:
      Words.failure(
        2,
        "ncode --plain cannot attach to the ncode serve running on this machine.",
        "Use ncode -p, or stop ncode serve (ncode serve stop) first.",
        :usage
      )

  @doc """
  pass 89a (B6): `--max-turns` and `--max-budget-usd` are enforced by the
  `ncode -p` process itself, and an attached one's runs outlive it in the
  serve, which knows no limit; such a `-p` is refused before it connects.
  """
  @spec limits_refusal() :: map()
  def limits_refusal,
    do:
      Words.failure(
        2,
        "--max-turns and --max-budget-usd cannot limit runs in the ncode serve running on this machine.",
        "Leave them out, or stop ncode serve (ncode serve stop) first.",
        :usage
      )

  @spec model_refusal() :: map()
  def model_refusal,
    do:
      Words.failure(
        2,
        "--model cannot change the model of the ncode serve running on this machine.",
        "Pick the model with /model inside ncode, or stop ncode serve (ncode serve stop) first.",
        :usage
      )

  @spec version_failure(String.t() | nil) :: map()
  def version_failure(version),
    do:
      Words.failure(
        3,
        "ncode serve on this machine (version #{version || "unknown"}) speaks another protocol.",
        "Stop it with the ncode that started it, then start ncode serve again with this version.",
        :serve_version_mismatch
      )
end
