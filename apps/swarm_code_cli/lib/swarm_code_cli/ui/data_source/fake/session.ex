defmodule SwarmCodeCLI.UI.DataSource.Fake.Session do
  @moduledoc """
  pass70 C1: the fake daemon's session-level facts, the synthetic twin of what
  the persisted backend serves beside the transcript: the project's
  conversations (list, new, open), its approval mode and trust, unified diffs
  of edits and changes (`"<id>:diff"` detail refs), background commands, a
  provider rate-limit window, and the toasts commands raise.

  Pure and deterministic like the rest of the fake: identifiers derive from
  request ids, clocks from the script's virtual clock.
  """
  alias SwarmCodeCLI.UI.DataSource.{AdmissionError, Delta, DTO}
  alias DTO.Schema

  @provider "00000000-0000-4000-8000-00000000f001"
  @background "00000000-0000-4000-8000-00000000f0b1"
  @modes [:read_only, :auto, :full_access]

  @repo_diff """
  --- a/lib/swarm_code/repo.ex
  +++ b/lib/swarm_code/repo.ex
  @@ -44,9 +44,12 @@ defmodule SwarmCode.Repo do
     def refresh(token) do
  -    if token.refreshed?, do: {:ok, token}, else: renew(token)
  +    cond do
  +      expired?(token) -> renew(token)
  +      token.refreshed? -> {:ok, token}
  +      true -> renew(token)
  +    end
     end
  +
  +  defp expired?(token), do: DateTime.compare(token.expires_at, DateTime.utc_now()) != :gt
  """

  @test_diff """
  --- a/test/swarm_code/repo_test.exs
  +++ b/test/swarm_code/repo_test.exs
  @@ -9,3 +9,8 @@ defmodule SwarmCode.RepoTest do
     test "refresh keeps a fresh token" do
       assert {:ok, _} = Repo.refresh(fresh())
     end
  +
  +  test "refresh renews an expired token" do
  +    assert {:ok, token} = Repo.refresh(expired())
  +    assert token.refreshed?
  +  end
  """

  @enforce_keys [:conversations, :current, :approval_mode, :trusted, :background, :rate_limits]
  # cli021 B1: the effort the demo's `/effort` and `/worker_effort` set.
  # orbit: `home` is the optional scripted extra of Home's overview: nil, or a map
  # with any of `:projects` (other projects' `DTO.HomeProject`, at most 7),
  # `:month`, `:next_scheduled`, `:live_runs`, `:live_overflow`, `:waiting_total`.
  # `others`: sessions of other projects, for the /sessions page (`Fake.Sessions`).
  defstruct @enforce_keys ++
              [toasts: 0, effort: nil, swarm_effort: nil, vitals: nil, home: nil, others: %{}]

  @type t :: %__MODULE__{
          conversations: %{binary() => map()},
          current: binary(),
          approval_mode: :read_only | :auto | :full_access,
          trusted: boolean(),
          background: %{binary() => DTO.BackgroundCommand.t()},
          rate_limits: %{binary() => DTO.RateLimit.t()},
          toasts: non_neg_integer(),
          vitals: DTO.Vitals.t() | nil,
          home: map() | nil,
          others: %{binary() => map()}
        }

  @doc "The provider id of the synthetic rate-limit window."
  def provider_id, do: @provider

  def initial(clock_ms, ids) do
    background = %DTO.BackgroundCommand{
      id: @background,
      run_id: ids.a2,
      agent_id: ids.builder_4,
      pid: 48_213,
      command: "mix test --trace test/swarm_code/repo_test.exs",
      cwd: ".",
      state: :running,
      started_at: clock_ms - 38_000,
      output_bytes: 2_048,
      revision: 1
    }

    limit = %DTO.RateLimit{
      provider_id: @provider,
      provider: "openrouter",
      scope: "requests",
      used_percent: 62.0,
      resets_at: clock_ms + 42_000,
      retry_at: nil,
      revision: 1
    }

    # cli021 C2: the side panel's vitals, synthetic and steady: two model slots
    # (one streaming), a few MiB of memory and a bar's scale.
    vitals = %DTO.Vitals{
      conversation_id: ids.a,
      models: [
        %DTO.ModelSpeed{
          slot: :main,
          model: "claude-sonnet-4-6",
          tps: 62,
          live: false,
          ttft_ms: 410,
          at: clock_ms - 20_000,
          history: [58, 61, 64, 59, 62]
        },
        %DTO.ModelSpeed{
          slot: :worker,
          model: "deepseek-v4-flash",
          tps: 118,
          live: true,
          ttft_ms: 260,
          at: nil,
          history: [96, 104, 111, 109, 118]
        }
      ],
      beam_bytes: 268 * 1_048_576,
      os_rss_bytes: 412 * 1_048_576,
      children_rss_bytes: 61 * 1_048_576,
      machine_bytes: 32 * 1_073_741_824,
      sampled_at: clock_ms
    }

    %__MODULE__{
      conversations: %{
        ids.a => %{
          id: ids.a,
          title: "Authentication review",
          created_at: clock_ms - 3_600_000,
          updated_at: clock_ms - 60_000
        },
        ids.b => %{
          id: ids.b,
          title: "Session storage research",
          created_at: clock_ms - 7_200_000,
          updated_at: clock_ms - 600_000
        }
      },
      current: ids.a,
      approval_mode: :auto,
      trusted: true,
      background: %{background.id => background},
      rate_limits: %{limit.provider_id => limit},
      vitals: vitals
    }
  end

  def valid?(%__MODULE__{} = session) do
    is_map(session.conversations) and map_size(session.conversations) in 1..200 and
      Map.has_key?(session.conversations, session.current) and
      Enum.all?(session.conversations, fn {id, row} ->
        Schema.valid?(:id, id) and row.id == id and Schema.valid?({:text, 480}, row.title) and
          Schema.valid?(:count, row.created_at) and Schema.valid?(:count, row.updated_at)
      end) and session.approval_mode in @modes and is_boolean(session.trusted) and
      map_size(session.background) <= 200 and
      Enum.all?(session.background, fn {id, command} ->
        command.id == id and Schema.valid?({:dto, DTO.BackgroundCommand}, command)
      end) and map_size(session.rate_limits) <= 32 and
      Enum.all?(session.rate_limits, fn {id, limit} ->
        limit.provider_id == id and Schema.valid?({:dto, DTO.RateLimit}, limit)
      end) and Schema.valid?(:count, session.toasts) and
      Schema.valid?({:optional, {:dto, DTO.Vitals}}, session.vitals) and
      valid_home?(session.home)
  end

  def valid?(_), do: false

  @home_keys [:projects, :month, :next_scheduled, :live_runs, :live_overflow, :waiting_total]

  defp valid_home?(nil), do: true

  defp valid_home?(home) when is_map(home) and not is_struct(home) do
    Enum.all?(Map.keys(home), &(&1 in @home_keys)) and
      Schema.valid?({:list, {:dto, DTO.HomeProject}, 7}, Map.get(home, :projects, [])) and
      Schema.valid?({:optional, {:dto, DTO.HomeMonth}}, Map.get(home, :month)) and
      Schema.valid?({:optional, {:dto, DTO.HomeScheduled}}, Map.get(home, :next_scheduled)) and
      Schema.valid?({:list, {:dto, DTO.HomeRun}, 5}, Map.get(home, :live_runs, [])) and
      Schema.valid?(:count, Map.get(home, :live_overflow, 0)) and
      Schema.valid?(:count, Map.get(home, :waiting_total, 0))
  end

  defp valid_home?(_), do: false

  @doc "True when `id` is a conversation of the synthetic project."
  def conversation?(%{session: %__MODULE__{conversations: rows}}, id), do: Map.has_key?(rows, id)
  def conversation?(_, _), do: false

  # -- approval card -------------------------------------------------------

  def approval(clock_ms),
    do: %DTO.Approval{
      tool: "run_command",
      permission: :execute,
      arguments_preview:
        ~s({"command":"mix test test/swarm_code/repo_test.exs","justification":"Run the repository tests after the refresh change."}),
      command: "mix test test/swarm_code/repo_test.exs",
      cwd: ".",
      reason: "Run the repository tests after the refresh change.",
      command_family: "mix test",
      classification: :normal,
      agent_id: nil,
      agent_name: "assistant",
      requested_at: clock_ms - 5_000,
      allowed_decisions: [:approve, :approve_run, :always_prefix, :deny, :deny_stop]
    }

  # -- diffs -----------------------------------------------------------------

  @doc "The `detail` reference of an edit's or a change's unified diff."
  def diff_ref(id), do: %DTO.DetailRef{id: id <> ":diff", total_bytes: byte_size(diff(id))}

  @doc "The facts a synthetic checkpoint carries beside its path."
  def change_facts(id, "lib/swarm_code/repo.ex"),
    do: [
      op_id: "00000000-0000-4000-8000-00000000a2e3",
      file_state: :modified,
      added: 42,
      removed: 7,
      diff_ref: diff_ref(id)
    ]

  def change_facts(id, "test/swarm_code/repo_test.exs"),
    do: [file_state: :modified, added: 5, removed: 0, diff_ref: diff_ref(id)]

  def change_facts(_id, _path), do: [file_state: :created, added: 18, removed: 0]

  defp diff("00000000-0000-4000-8000-00000000a2c2"), do: @test_diff
  defp diff(_id), do: @repo_diff

  @diff_owners %{
    "00000000-0000-4000-8000-00000000a2e3" => :tool,
    "00000000-0000-4000-8000-00000000a2c1" => :change,
    "00000000-0000-4000-8000-00000000a2c2" => :change
  }

  @doc "A window of a `\"<id>:diff\"` detail, or nil when `ref` names no diff."
  def detail(script, %{kind: {:query_detail, ref, offset, limit}, scope: scope, request_id: id}) do
    with [owner, "diff"] <- String.split(ref, ":", parts: 2),
         true <- Map.has_key?(@diff_owners, owner),
         true <- in_scope?(script, scope),
         text = diff(owner),
         true <- offset < byte_size(text) do
      chunk =
        SwarmCodeCLI.UI.DataSource.Fake.Details.prefix(
          binary_part(text, offset, byte_size(text) - offset),
          limit
        )

      next = offset + byte_size(chunk)

      DTO.DetailWindow.validate(%DTO.DetailWindow{
        detail_ref: diff_ref(owner),
        offset: offset,
        text: chunk,
        next_offset: if(next == byte_size(text), do: nil, else: next),
        through_sequence: script.sequence,
        request_id: id
      })
    else
      false -> {:error, AdmissionError.new(:invalid_origin)}
      _ -> nil
    end
  end

  # Every synthetic diff belongs to run a2 of conversation a.
  defp in_scope?(_script, %{kind: :global}), do: true

  defp in_scope?(_script, %{kind: :conversation, id: "00000000-0000-4000-8000-00000000000a"}),
    do: true

  defp in_scope?(_script, %{kind: :run, id: "00000000-0000-4000-8000-0000000000a2"}), do: true
  defp in_scope?(_, _), do: false

  # -- conversations -----------------------------------------------------------

  @doc "The keyset page `{:conversation_list, cursor, size, bytes}` asks for."
  def conversation_list(script, %{
        kind: {:conversation_list, cursor, size, bytes},
        request_id: request_id
      }) do
    session = script.session

    rows =
      session
      |> listed()
      |> Enum.map(&summary(script, &1))

    start =
      case cursor do
        nil -> 0
        id -> (Enum.find_index(rows, &(&1.id == id)) || -1) + 1
      end

    if cursor != nil and start == 0 do
      {:error, AdmissionError.new(:invalid_request)}
    else
      selected = Enum.slice(rows, start, size)
      more? = start + length(selected) < length(rows)

      page = %DTO.ConversationList{
        project: "swarm-code",
        current_id: session.current,
        items: selected,
        before_cursor: if(start > 0 and selected != [], do: hd(selected).id),
        after_cursor: if(more? and selected != [], do: List.last(selected).id),
        request_id: request_id,
        presence: if(start > 0 or more?, do: :off_window, else: :covered),
        covered_ids: Enum.map(selected, & &1.id),
        through_sequence: script.sequence
      }

      cond do
        :erlang.external_size(page) > bytes -> {:error, AdmissionError.new(:capacity_exceeded)}
        true -> DTO.ConversationList.validate(page)
      end
    end
  end

  # Newest first, without the archived ones, as every list of the service.
  defp listed(session) do
    session.conversations
    |> Map.values()
    |> Enum.reject(&Map.get(&1, :archived_at))
    |> Enum.sort_by(&{-&1.updated_at, &1.id})
  end

  @project "00000000-0000-4000-8000-00000000f0a0"
  @live_states [:running, :streaming, :retrying, :waiting_approval]

  @doc "The id of the synthetic project Home's overview starts with."
  def project_id, do: @project

  @doc """
  orbit §3.1.2: `{:conversation_search, query, limit, bytes}`: the synthetic
  project's conversations whose title or newest prompt holds the query
  (case-insensitive substring), newest first, as one `conversation_list` page.
  """
  def conversation_search(script, %{
        kind: {:conversation_search, query, limit, bytes},
        request_id: request_id
      }) do
    session = script.session
    needle = String.downcase(query)

    rows =
      session
      |> listed()
      |> Enum.map(&summary(script, &1))
      |> Enum.filter(fn row ->
        String.contains?(String.downcase(row.title), needle) or
          String.contains?(String.downcase(row.last_prompt || ""), needle)
      end)
      |> Enum.take(limit)

    page = %DTO.ConversationList{
      project: "swarm-code",
      current_id: session.current,
      items: rows,
      before_cursor: nil,
      after_cursor: nil,
      request_id: request_id,
      presence: :covered,
      covered_ids: Enum.map(rows, & &1.id),
      through_sequence: script.sequence
    }

    if :erlang.external_size(page) > bytes,
      do: {:error, AdmissionError.new(:capacity_exceeded)},
      else: DTO.ConversationList.validate(page)
  end

  @doc """
  orbit §3.1.1: `{:home_overview, projects, per_project, bytes}`: the synthetic
  project first (its conversations, its running runs), then the scripted
  `home.projects`. `revision` is the home revision the source holds.
  """
  def home_overview(script, request, revision \\ 0)

  def home_overview(
        script,
        %{kind: {:home_overview, projects, per_project, bytes}, request_id: request_id},
        revision
      ) do
    session = script.session
    extra = session.home || %{}

    live = live_runs(script)

    conversations = listed(session)

    here =
      %DTO.HomeProject{
        id: @project,
        name: "swarm-code",
        root_path: "/Users/dev/dev/swarm-code",
        current: true,
        last_opened_at: script.session.conversations |> Map.values() |> newest_update(),
        conversation_count: length(conversations),
        live: Enum.count(live, &(&1.project_id == @project)),
        waiting: Enum.sum(Enum.map(conversations, &waiting_count(script, &1.id))),
        conversations: conversations |> Enum.take(per_project) |> Enum.map(&bead(script, &1))
      }

    others =
      extra
      |> Map.get(:projects, [])
      |> Enum.map(fn project ->
        %{project | current: false, conversations: Enum.take(project.conversations, per_project)}
      end)

    runs = Map.get(extra, :live_runs) || live

    body = %DTO.HomeOverview{
      request_id: request_id,
      state: :ready,
      revision: revision,
      project_id: @project,
      projects: Enum.take([here | others], projects),
      live_runs: Enum.take(runs, 5),
      live_overflow: Map.get(extra, :live_overflow, max(length(runs) - 5, 0)),
      waiting_total:
        Map.get(
          extra,
          :waiting_total,
          Enum.sum(Enum.map(conversations, &waiting_count(script, &1.id)))
        ),
      month: Map.get(extra, :month, %DTO.HomeMonth{spend_usd: 0.0, budget_usd: nil}),
      next_scheduled: Map.get(extra, :next_scheduled)
    }

    cond do
      :erlang.external_size(body) > bytes -> {:error, AdmissionError.new(:capacity_exceeded)}
      true -> DTO.HomeOverview.validate(body)
    end
  end

  defp newest_update([]), do: nil
  defp newest_update(rows), do: rows |> Enum.map(& &1.updated_at) |> Enum.max()

  defp waiting_count(script, conversation_id) do
    Enum.count(script.interactions, fn {_, q} ->
      q.conversation_id == conversation_id and q.state == :pending
    end)
  end

  # The newest running run of the conversation names its bead's kind.
  defp bead(script, row) do
    running =
      script.runs
      |> Map.values()
      |> Enum.filter(&(&1.conversation_id == row.id and &1.state in @live_states))
      |> Enum.sort_by(&{-&1.created_sequence, &1.id})

    %DTO.HomeConversation{
      id: row.id,
      title: row.title,
      updated_at: row.updated_at,
      live: running != [],
      live_kind: with([run | _] <- running, do: run.kind, else: (_ -> nil)),
      waiting: waiting_count(script, row.id),
      unread: false
    }
  end

  # Every running run of the synthetic project, oldest first.
  defp live_runs(script) do
    script.runs
    |> Map.values()
    |> Enum.filter(
      &(&1.state in @live_states and
          Map.has_key?(script.session.conversations, &1.conversation_id))
    )
    |> Enum.sort_by(&{&1.created_sequence, &1.id})
    |> Enum.map(fn run ->
      %DTO.HomeRun{
        id: run.id,
        project_id: @project,
        conversation_id: run.conversation_id,
        kind: run.kind,
        progress: run.progress,
        started_at: run.started_at || 0
      }
    end)
  end

  defp summary(script, row) do
    runs = Enum.filter(Map.values(script.runs), &(&1.conversation_id == row.id))

    waiting =
      Enum.count(script.interactions, fn {_, q} ->
        q.conversation_id == row.id and q.state == :pending
      end)

    %DTO.ConversationSummary{
      id: row.id,
      title: row.title,
      created_at: row.created_at,
      updated_at: row.updated_at,
      run_count: length(runs),
      live: Enum.any?(runs, &(&1.state in [:running, :streaming, :retrying, :waiting_approval])),
      waiting: waiting,
      unread: false,
      current: row.id == script.session.current,
      # cli020 C19: the demo's newest prompt is its run's.
      last_prompt:
        case Enum.max_by(runs, & &1.created_sequence, fn -> nil end) do
          %{title: title} when is_binary(title) and title != "" -> String.slice(title, 0, 80)
          _ -> nil
        end
    }
  end

  # -- commands ------------------------------------------------------------------

  def prepare(script, %{kind: {:conversation_new}, request_id: request_id}) do
    id = uuid(request_id)
    session = script.session

    if Map.has_key?(session.conversations, id) do
      {:error, :request_conflict}
    else
      clock = SwarmCodeCLI.UI.DataSource.Fake.Script.clock_ms()

      row = %{
        id: id,
        title: "New conversation",
        created_at: clock + map_size(session.conversations),
        updated_at: clock + map_size(session.conversations)
      }

      session = %{
        session
        | conversations: Map.put(session.conversations, id, row),
          current: id
      }

      {:ok, %{script | session: session}, [], [id]}
    end
  end

  def prepare(script, %{kind: {:conversation_open, id}}) do
    if Map.has_key?(script.session.conversations, id),
      do: {:ok, %{script | session: %{script.session | current: id}}, [], [id]},
      else: {:error, :invalid_origin}
  end

  def prepare(script, %{kind: {:project_update, mode, trusted}, request_id: request_id}) do
    session = script.session
    # Trusting a read-only project lifts it to `auto`, like `Projects.trust/1`.
    mode = mode || if(trusted == true and session.approval_mode == :read_only, do: :auto)

    # cli020 fix S3, like the service (`ApprovalPick`): a mode picked by hand
    # marks the project trusted, and the notice says so.
    next = %{
      session
      | approval_mode: mode || session.approval_mode,
        trusted: trusted == true or session.trusted or mode != nil
    }

    text =
      case {mode, trusted} do
        {nil, true} -> "Project trusted; edits are allowed."
        {mode, _} when session.trusted -> "Approval mode: " <> mode_label(mode)
        {mode, _} -> untrusted_pick_words(session.approval_mode, mode)
      end

    deltas =
      next.conversations
      |> Map.keys()
      |> Enum.sort()
      |> Enum.map(&metadata_fact(script, next, &1))

    {:ok, %{script | session: next},
     deltas ++ [toast(request_id, :success, "Project", text, nil, nil)], [session.current]}
  end

  defp untrusted_pick_words(mode, mode),
    do: "Approvals: " <> mode_label(mode) <> " · this project is now trusted"

  defp untrusted_pick_words(from, to),
    do:
      "Approvals: " <>
        mode_label(from) <> " → " <> mode_label(to) <> " · this project is now trusted"

  @files ~w(README.md mix.exs lib/swarm_code/repo.ex lib/swarm_code/accounts/user.ex
             lib/swarm_code/accounts/session.ex test/swarm_code/repo_test.exs
             test/swarm_code/accounts/user_test.exs config/runtime.exs)

  @doc """
  pass70 C8: `@path` completion over a synthetic project: the paths that
  contain the query's characters in order, fewest skipped first, with the
  grapheme indices they matched (the service ranks with `FuzzyMatch`).
  """
  def files(script, %{kind: {:feature_query, :files, query, _, size, _}, request_id: id}) do
    ranked =
      case query do
        nil ->
          Enum.map(Enum.sort_by(@files, &{length(Path.split(&1)), &1}), &{&1, []})

        query ->
          for path <- @files, matches = subsequence(path, query), matches != nil do
            {path, matches}
          end
          |> Enum.sort_by(fn {path, m} -> {List.last(m) - hd(m), byte_size(path), path} end)
      end
      |> Enum.take(size)

    items =
      Enum.map(ranked, fn {path, matches} ->
        %DTO.LibraryItem{
          id: path,
          title: path,
          subtitle: Path.dirname(path),
          status: "file",
          detail: "",
          matches: matches,
          actions: []
        }
      end)

    {:ok,
     %DTO.LibrarySnapshot{
       feature: :files,
       title: "Files",
       description: "Files of the project",
       items: items,
       request_id: id,
       covered_ids: Enum.map(items, & &1.id),
       through_sequence: script.sequence
     }}
  end

  defp subsequence(path, query) do
    wanted = query |> String.downcase() |> String.graphemes()

    {left, found} =
      path
      |> String.graphemes()
      |> Enum.with_index()
      |> Enum.reduce({wanted, []}, fn
        _, {[], acc} ->
          {[], acc}

        {g, i}, {[q | rest], acc} ->
          if String.downcase(g) == q, do: {rest, [i | acc]}, else: {[q | rest], acc}
      end)

    if left == [] and found != [], do: highlight(path, wanted, Enum.reverse(found))
  end

  # The query as one piece when the path has it (file name first), like the
  # service.
  defp highlight(path, wanted, leftmost) do
    graphemes = path |> String.downcase() |> String.graphemes()
    base = length(graphemes) - length(String.graphemes(Path.basename(path)))

    case piece(graphemes, wanted, base) || piece(graphemes, wanted, 0) do
      nil -> leftmost
      start -> Enum.to_list(start..(start + length(wanted) - 1))
    end
  end

  defp piece(graphemes, wanted, from) do
    graphemes
    |> Enum.drop(from)
    |> Enum.chunk_every(length(wanted), 1, :discard)
    |> Enum.find_index(&(&1 == wanted))
    |> case do
      nil -> nil
      i -> from + i
    end
  end

  @doc """
  pass70 C7: the session slash commands the demo answers the way the
  persisted service does (`CommandDispatcher`): `{:ok, script, deltas,
  identifiers, feedback}`, an error, or nil for text that is not one of them
  (it stays a prompt, as every other slash command does in the demo).
  """
  def slash(%{session: %__MODULE__{}} = script, %{kind: {:dispatch, :send, text, _, _}} = request) do
    case SwarmCode.Commands.parse(text) do
      {:ok, %{action: action} = command} -> slash_command(script, request, action, command)
      _ -> nil
    end
  end

  def slash(_script, _request), do: nil

  defp slash_command(script, request, :new_conversation, _),
    do:
      with_feedback(
        prepare(script, %{request | kind: {:conversation_new}}),
        navigate(:conversations)
      )

  defp slash_command(script, _request, :select_conversation, _),
    do: {:ok, script, [], [], navigate(:conversations)}

  defp slash_command(script, request, :open_conversation, %{conversation: target}) do
    needle = String.downcase(target)

    matches =
      script.session.conversations
      |> Map.values()
      |> Enum.filter(fn row ->
        String.starts_with?(row.id, needle) or
          String.contains?(String.downcase(row.title), needle)
      end)

    case matches do
      [row] ->
        with_feedback(
          prepare(script, %{request | kind: {:conversation_open, row.id}}),
          navigate(:conversations)
        )

      _ ->
        {:error, :not_allowed}
    end
  end

  defp slash_command(script, _request, :show_changes, _),
    do: {:ok, script, [], [], navigate(:changes)}

  defp slash_command(script, _request, :show_approval, _) do
    session = script.session

    report(
      script,
      "Approvals",
      "Approval mode: #{mode_label(session.approval_mode)}\nTrusted: " <>
        if(session.trusted, do: "yes", else: "no")
    )
  end

  defp slash_command(script, request, :set_approval, %{approval_mode: mode}),
    do: project_command(script, request, {:project_update, mode, nil})

  # cli021 B1: `/effort <level>` and `/worker_effort <level>` set the demo's
  # effort, so the status line shows it (the picker's PTY test).
  defp slash_command(script, _request, :set_effort, %{effort: effort, target: target}) do
    field = if target == :chat, do: :effort, else: :swarm_effort
    # cli022 F2/F4: `/effort default` arrives with a nil effort and clears the
    # value, so the slot follows the demo's default level again (`effective_effort/2`).
    level = if is_binary(effort), do: effort
    next = Map.put(script.session, field, level)

    deltas =
      next.conversations
      |> Map.keys()
      |> Enum.sort()
      |> Enum.map(&metadata_fact(script, next, &1))

    {:ok, %{script | session: next}, deltas, [script.session.current],
     %DTO.Feedback{
       kind: :notice,
       title: "Effort",
       text: if(level, do: "Effort set to " <> level, else: "Effort follows the default")
     }}
  end

  defp slash_command(script, request, :trust_project, _),
    do: project_command(script, request, {:project_update, nil, true})

  defp slash_command(script, _request, :show_cost, _) do
    total = cost(script, script.session.current)

    {:ok, script, deltas, ids, feedback} =
      report(
        script,
        "Cost of this conversation",
        "$#{:erlang.float_to_binary(total, decimals: 2)}"
      )

    # cli020 C18: per-model rows and the total, as the service answers.
    rows = [
      %DTO.FeedbackRow{
        model: "demo-model",
        runs: 1,
        tokens_in: 0,
        tokens_out: 0,
        cost_usd: total
      },
      %DTO.FeedbackRow{name: "Total", runs: 1, tokens_in: 0, tokens_out: 0, cost_usd: total}
    ]

    {:ok, script, deltas, ids, %{feedback | subject: :cost, rows: rows}}
  end

  defp slash_command(script, _request, :search, %{query: query}) do
    needle = String.downcase(query)

    rows =
      for row <- Enum.sort_by(Map.values(script.session.conversations), & &1.title),
          String.contains?(String.downcase(row.title), needle),
          do: row

    text =
      if rows == [],
        do: "Nothing in this project's conversations matches “#{query}”.",
        else:
          Enum.map_join(rows, "\n\n", fn row ->
            "**#{row.title}**\n/resume " <> String.slice(row.id, 0, 8)
          end)

    # cli020 C8: rows beside the text, as the service answers.
    with {:ok, script, deltas, ids, feedback} <- report(script, "Search: " <> query, text) do
      rows =
        for row <- Enum.take(rows, 50),
            do: %DTO.FeedbackRow{
              conversation_id: row.id,
              title: row.title,
              snippet: "",
              at: Map.get(row, :updated_at)
            }

      {:ok, script, deltas, ids, %{feedback | subject: :search, rows: rows}}
    end
  end

  defp slash_command(script, _request, :export, _),
    do:
      report(script, "Exported", "The demo keeps its transcript in memory; nothing was written.")

  # cli020 C9: rows beside the text, as the service answers.
  defp slash_command(script, _request, :list_agents, _) do
    {:ok, script, deltas, ids, feedback} =
      report(script, "Agents", "- reviewer (bundled) — reads a diff and reports problems")

    row = %DTO.FeedbackRow{
      name: "reviewer",
      source: "bundled",
      description: "reads a diff and reports problems"
    }

    {:ok, script, deltas, ids, %{feedback | subject: :agents, rows: [row]}}
  end

  defp slash_command(script, _request, :help, _) do
    text =
      Enum.map_join(SwarmCode.Commands.catalogue(), "\n", fn entry ->
        "/#{entry.name}#{if entry.args == "", do: "", else: " " <> entry.args} — #{entry.desc}"
      end)

    report(script, "Commands", text)
  end

  defp slash_command(_script, _request, :quit, _), do: {:error, :not_allowed}
  defp slash_command(_script, _request, _action, _command), do: nil

  defp project_command(script, request, kind) do
    with {:ok, next, deltas, ids} <- prepare(script, %{request | kind: kind}) do
      text =
        Enum.find_value(deltas, fn
          %Delta{kind: :toast, body: %{text: text}} -> text
          _ -> nil
        end)

      {:ok, next, deltas, ids,
       %DTO.Feedback{kind: :notice, title: "Project", text: text || "Project updated"}}
    end
  end

  defp with_feedback({:ok, script, deltas, ids}, feedback),
    do: {:ok, script, deltas, ids, feedback}

  defp with_feedback(error, _feedback), do: error

  defp navigate(feature), do: %DTO.Feedback{kind: :navigate, feature: feature}

  defp report(script, title, text),
    do: {:ok, script, [], [], %DTO.Feedback{kind: :report, title: title, text: text}}

  defp mode_label(:read_only), do: "read-only"
  defp mode_label(:auto), do: "auto"
  defp mode_label(:full_access), do: "full access"

  defp metadata_fact(script, session, conversation_id),
    do: %Delta{
      kind: :workspace_metadata,
      conversation_id: conversation_id,
      body:
        %DTO.WorkspaceMetadata{
          conversation_id: conversation_id,
          mode: :build,
          approval_mode: session.approval_mode,
          trusted: session.trusted,
          chat_provider: "openrouter",
          title: session.conversations[conversation_id].title,
          cost_usd: cost(script, conversation_id),
          queued: queued(script, conversation_id),
          # cli020 C17: the levels the demo model accepts.
          effort_levels: ~w(low medium high max),
          swarm_effort_levels: ~w(low medium high max),
          effort: session.effort,
          swarm_effort: session.swarm_effort
        }
        |> struct(effective_efforts(session))
    }

  # cli022 F4: the demo's Settings defaults are `low` (chat) and `medium`
  # (worker), so a status line that shows the default is told apart from one
  # that shows a picked `medium`.
  @demo_default_effort %{chat: "low", swarm: "medium"}

  @doc false
  def effective_efforts(session) do
    {effort, effort_source} = effective_effort(Map.get(session, :effort), :chat)
    {swarm, swarm_source} = effective_effort(Map.get(session, :swarm_effort), :swarm)

    [
      effort_effective: effort,
      effort_source: effort_source,
      swarm_effort_effective: swarm,
      swarm_effort_source: swarm_source
    ]
  end

  defp effective_effort(level, _slot) when is_binary(level) and level != "",
    do: {level, :conversation}

  defp effective_effort(_level, slot), do: {Map.fetch!(@demo_default_effort, slot), :default}

  @doc """
  pass71 S5: the metadata fact after a prompt of `conversation_id` was queued
  (`extra` more than the runs already queued: the one being added).
  """
  def queued_fact(%{session: %__MODULE__{} = session} = script, conversation_id, extra) do
    fact = metadata_fact(script, session, conversation_id)
    %{fact | body: %{fact.body | queued: fact.body.queued + extra}}
  end

  def queued_fact(_script, _conversation_id, _extra), do: nil

  # The fake's queue: its conversation's runs still in the `:queued` state.
  defp queued(script, conversation_id),
    do:
      Enum.count(
        script.runs,
        fn {_, run} -> run.conversation_id == conversation_id and run.state == :queued end
      )

  @doc "Facts a widened approval decision adds after the interaction resolves."
  def decision_facts(script, q, :deny_stop) do
    run = script.runs[q.run_id]

    [
      %Delta{
        kind: :run_update,
        entity_id: run.id,
        run_id: run.id,
        conversation_id: run.conversation_id,
        body: %{
          run
          | state: :stopped,
            revision: run.revision + 2,
            allowed_actions: [],
            needs: 0,
            stop_reason: "user_stopped",
            stop_label: "stopped"
        }
      }
    ]
  end

  def decision_facts(
        _script,
        %{approval: %DTO.Approval{command_family: family}} = q,
        :always_prefix
      )
      when is_binary(family),
      do: [
        toast(
          q.id,
          :success,
          "Always allowed",
          ~s(Commands starting with "#{family}" run without asking in this project.),
          q.run_id,
          q.conversation_id
        )
      ]

  def decision_facts(_script, _q, _decision), do: []

  defp toast(seed, level, title, text, run_id, conversation_id),
    do: %Delta{
      kind: :toast,
      entity_id: uuid("toast:" <> seed),
      run_id: run_id,
      conversation_id: conversation_id,
      body: %DTO.Toast{
        id: uuid("toast:" <> seed),
        level: level,
        title: title,
        text: text,
        run_id: run_id,
        conversation_id: conversation_id,
        at: SwarmCodeCLI.UI.DataSource.Fake.Script.clock_ms()
      }
    }

  # -- canonical state -------------------------------------------------------------

  def apply_delta(%Delta{kind: :background_upsert, body: command}, %{session: s} = script),
    do: %{script | session: %{s | background: Map.put(s.background, command.id, command)}}

  def apply_delta(%Delta{kind: :background_remove, entity_id: id}, %{session: s} = script),
    do: %{script | session: %{s | background: Map.delete(s.background, id)}}

  def apply_delta(%Delta{kind: :rate_limit, body: limit}, %{session: s} = script),
    do: %{script | session: %{s | rate_limits: Map.put(s.rate_limits, limit.provider_id, limit)}}

  def apply_delta(%Delta{kind: :vitals, body: vitals}, %{session: s} = script),
    do: %{script | session: %{s | vitals: vitals}}

  def apply_delta(%Delta{kind: :toast}, %{session: s} = script),
    do: %{script | session: %{s | toasts: s.toasts + 1}}

  def apply_delta(%Delta{}, script), do: script

  # -- snapshot fields ---------------------------------------------------------------

  @doc "The pass70 fields of a workspace snapshot for `scope`."
  def workspace_fields(%{session: nil}, _scope), do: []

  def workspace_fields(script, scope) do
    s = script.session

    conversation_id =
      case scope do
        %{kind: :conversation, id: id} -> id
        _ -> nil
      end

    run_ids =
      script.runs
      |> Map.values()
      |> Enum.filter(&scoped?(&1, scope))
      |> MapSet.new(& &1.id)

    [
      approval_mode: s.approval_mode,
      trusted: s.trusted,
      chat_provider: "openrouter",
      context_used: 18_640,
      context_window: 131_072,
      cost_usd: if(conversation_id, do: cost(script, conversation_id)),
      queued: if(conversation_id, do: queued(script, conversation_id), else: 0),
      effort_levels: ~w(low medium high max),
      swarm_effort_levels: ~w(low medium high max),
      effort: s.effort,
      swarm_effort: s.swarm_effort,
      title:
        case s.conversations[conversation_id] do
          %{title: title} -> title
          _ -> nil
        end,
      background:
        s.background
        |> Map.values()
        |> Enum.filter(&MapSet.member?(run_ids, &1.run_id))
        |> Enum.sort_by(& &1.id)
    ] ++ effective_efforts(s)
  end

  @doc "The pass70 fields of a shell snapshot."
  def shell_fields(%{session: nil}), do: []

  def shell_fields(script),
    do: [
      rate_limits: script.session.rate_limits |> Map.values() |> Enum.sort_by(& &1.provider_id),
      vitals: script.session.vitals
    ]

  defp scoped?(_run, %{kind: :global}), do: true
  defp scoped?(run, %{kind: :conversation, id: id}), do: run.conversation_id == id
  defp scoped?(run, %{kind: :run, id: id}), do: run.id == id
  defp scoped?(_, _), do: false

  defp cost(script, conversation_id) do
    script.runs
    |> Map.values()
    |> Enum.filter(&(&1.conversation_id == conversation_id))
    |> Enum.map(&(&1.cost_usd || 0.0))
    |> Enum.sum()
    |> Kernel.*(1.0)
    |> Float.round(4)
  end

  @doc false
  def uuid(seed) do
    <<a::32, b::16, _::4, c::12, _::2, d::14, e::48, _::binary>> = :crypto.hash(:sha256, seed)

    [hex(a, 8), hex(b, 4), "4" <> hex(c, 3), hex(Bitwise.bor(d, 0x8000), 4), hex(e, 12)]
    |> Enum.join("-")
  end

  defp hex(value, size),
    do: value |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(size, "0")
end
