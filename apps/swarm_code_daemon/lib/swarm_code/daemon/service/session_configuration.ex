defmodule SwarmCode.Daemon.Service.SessionConfiguration do
  @moduledoc """
  Resolves which provider and model a saved session uses (pass70 B4, decision D3).

  The database decides, exactly like the desktop: the conversation's own choice,
  then the settings default, then the first usable provider
  (`Providers.effective_model/2`). Environment variables never create provider
  rows and never rewrite a conversation. Two exceptions, both in memory only:

  - `SWARM_MODEL_OVERRIDE` (`model` or `provider/model`, set only by
    `ncode --model`) is a session override resolved against the providers
    in the database. It is never persisted; `overlay/1` applies it to a
    conversation struct right before a turn starts.
  - First run: when the database has no usable provider at all and `SWARM_*`
    names an endpoint and a model, one provider row is created from them (or a
    matching row without a key gets the key), the session uses it, and the
    session carries a `:notice` saying so. A default model chosen in Settings
    takes over from it (`release_default/1`).

  cli022 F4: `NCODE_EFFORT` (`SWARM_EFFORT`) is this session's chat effort
  while the conversation stores none, in memory only, like the `--model`
  override: `overlay/1` puts it on the conversation a turn starts from and the
  workspace names it as the source (`effective_effort/2`). The conversation's
  own value (`/effort`) wins; the worker slot keeps Settings' worker default.
  """
  alias SwarmCode.Daemon.Runtime.Configuration
  alias SwarmCode.Domain.LLM.Efforts
  alias SwarmCode.Domain.{Providers, Settings}

  @override_key :session_model_override
  # pass 89a: the conversation a `release/1` of this process is on behalf of
  # (a session of `ncode serve`, `on_behalf/2`).
  @behalf_key {__MODULE__, :on_behalf}
  @notice_key :session_provider_notice
  @effort_key :session_effort_env
  @follow_fields %{
    chat: :effort,
    swarm: :swarm_effort,
    judge: :judge_effort,
    implementer: :implementer_effort,
    validator: :validator_effort
  }
  @first_run_keys ~w(SWARM_MODEL SWARM_BASE_URL OPENAI_MODEL ANTHROPIC_MODEL
                     OPENAI_API_KEY ANTHROPIC_API_KEY)

  @type override :: %{
          required(:provider_id) => String.t(),
          required(:model) => String.t(),
          optional(:source) => :flag | :first_run_env,
          optional(:roles) => [:chat | :swarm],
          optional(:shared) => true,
          optional(:released) => %{optional(String.t()) => [:chat | :swarm]}
        }

  @doc """
  Prepares `session` (`%{project: _, conversation: _}`) for `env`. Returns the
  session, with the conversation overlaid by a session override when there is
  one and a `:notice` string when the first-run fallback wrote a provider.
  """
  @spec prepare(map(), map()) :: {:ok, map()} | {:error, atom()}
  def prepare(%{conversation: conversation, project: project} = session, env) when is_map(env) do
    clear_override()
    Application.delete_env(:swarm_code_daemon, @notice_key)
    put_env_effort(env)

    result =
      case blank_to_nil(env["SWARM_MODEL_OVERRIDE"]) do
        nil -> from_database(session, conversation, project, env)
        override -> with_override(session, conversation, override)
      end

    with {:ok, session} <- result,
         do: {:ok, %{session | conversation: overlay(session.conversation)}}
  rescue
    _ -> {:error, :provider_configuration_failed}
  end

  def prepare(_, _), do: {:error, :invalid_session}

  @doc """
  pass 89a: `prepare/2` for a session of `ncode serve`, where every session
  shares this VM's application env (Open question 1). It never clears the
  override: a first-run provider override stays for the serve's life, and a
  flag override cannot exist (an attached `--model` is refused by the client).
  It sets the effort env only while none is set, so the first session fixes
  the serve's effort from the serve's own environment. `SWARM_MODEL_OVERRIDE`
  in the serve's environment is not read.

  The override it keeps is marked shared: an explicit model choice of one
  conversation (`release/1` under `on_behalf/2`, `release/2`) ends it for that
  conversation only, never for the serve.
  """
  @spec prepare_shared(map(), map()) :: {:ok, map()} | {:error, atom()}
  def prepare_shared(%{conversation: conversation, project: project} = session, env)
      when is_map(env) do
    Application.delete_env(:swarm_code_daemon, @notice_key)
    if env_effort() == nil, do: put_env_effort(env)

    result =
      case override() do
        nil -> from_database(session, conversation, project, env)
        %{} -> {:ok, session}
      end

    with {:ok, session} <- result do
      share_override()
      {:ok, %{session | conversation: overlay(session.conversation)}}
    end
  rescue
    _ -> {:error, :provider_configuration_failed}
  end

  def prepare_shared(_, _), do: {:error, :invalid_session}

  @doc """
  The conversation as this session runs it: the session override (if any)
  replaces the chat and swarm provider/model in memory. Callers that start a
  turn from a freshly loaded conversation (the backend, the dispatcher) pass
  it through here; nothing is written.
  """
  @spec overlay(struct() | map()) :: struct() | map()
  def overlay(%{} = conversation),
    do: conversation |> overlay(override_for(conversation)) |> overlay_effort(env_effort())

  @doc """
  pass 89a: the override as `conversation` (a struct or map with an `:id`, or
  an id) sees it: the serve-wide override without the slots that conversation
  released (`release/2`), nil when it released both. Outside a serve this is
  `override/0`.
  """
  @spec override_for(map() | String.t() | nil) :: override() | nil
  def override_for(conversation) do
    id =
      case conversation do
        %{id: id} -> id
        id when is_binary(id) -> id
        _ -> nil
      end

    case override() do
      %{shared: true, released: %{} = released} = override when is_map_key(released, id) ->
        case roles(override) -- Map.fetch!(released, id) do
          [] -> nil
          left -> Map.put(override, :roles, left)
        end

      override ->
        override
    end
  end

  # cli022 F4: the session's NCODE_EFFORT fills only an unset chat effort.
  defp overlay_effort(%{effort: nil} = conversation, %{value: value}),
    do: %{conversation | effort: value}

  defp overlay_effort(conversation, _env_effort), do: conversation

  @doc """
  cli022 F4: the level a slot of `conversation` (as stored, not overlaid) runs
  at and where it comes from: `{level, :conversation | :env | :default}`. The
  chain is the engine's (`RunServer`'s `effective_effort`, `Providers`'
  `role_effort`): the conversation's value, else (chat only) this session's
  `NCODE_EFFORT`, else Settings' default, else `"medium"`.
  """
  @spec effective_effort(map(), :chat | :swarm) :: {String.t(), :conversation | :env | :default}
  def effective_effort(%{} = conversation, slot) when slot in [:chat, :swarm] do
    {own, default} =
      case slot do
        :chat -> {Map.get(conversation, :effort), :default_effort}
        :swarm -> {Map.get(conversation, :swarm_effort), :default_swarm_effort}
      end

    env = if slot == :chat, do: env_effort()

    cond do
      present?(own) ->
        {own, :conversation}

      env ->
        {env.value, :env}

      true ->
        settings = Settings.get_cached()
        value = Map.get(settings, default)
        {if(present?(value), do: value, else: "medium"), :default}
    end
  end

  defp present?(value), do: is_binary(value) and value != ""

  @doc """
  Effort review C2: the level a slot of `conversation` (as stored) is sent at, and
  the level asked for when the model in force lacks it: `{sent, not_offered | nil}`.
  The asked level is `effective_effort/2`'s; the model is the overlaid
  conversation's (`--model`); the engine's `Efforts.normalise_key/3` decides. Without
  a model that resolves, the asked level is returned as it is.
  """
  @spec sent_effort(map(), :chat | :swarm) :: {String.t(), String.t() | nil}
  def sent_effort(%{} = conversation, slot) when slot in [:chat, :swarm] do
    {asked, _source} = effective_effort(conversation, slot)

    case Providers.effective_model(overlay(conversation), slot) do
      {:ok, %{provider: provider, model: model}} ->
        sent = Efforts.normalise_key(asked, provider, model)
        {sent, if(sent == asked, do: nil, else: asked)}

      _ ->
        {asked, nil}
    end
  end

  @doc """
  Effort review C3, the desktop's `follow_effort/4` (spec 45 §3.6): when `attrs`
  give the `kind` slot a model whose levels lack the slot's stored effort, the effort
  moves to that list's default in the same write. A nil effort, an effort `attrs`
  set themselves and a model that does not resolve stay as they are.
  """
  @spec follow_effort(struct(), map(), :chat | :swarm | :judge | :implementer | :validator) ::
          map()
  def follow_effort(%{} = conversation, attrs, kind) when is_map_key(@follow_fields, kind) do
    field = Map.fetch!(@follow_fields, kind)
    current = Map.get(conversation, field)

    with false <- Map.has_key?(attrs, field),
         true <- is_binary(current),
         {:ok, %{provider: provider, model: model}} <-
           Providers.effective_model(struct(conversation, attrs), kind),
         false <- current in Efforts.keys(provider, model) do
      Map.put(attrs, field, Efforts.default_key(provider, model))
    else
      _ -> attrs
    end
  end

  @doc """
  cli022 F4: this session's `NCODE_EFFORT`/`SWARM_EFFORT` (`%{value:, name:}`,
  the name the user set), or nil when unset, blank or not an effort key.
  """
  @spec env_effort() :: %{value: String.t(), name: String.t()} | nil
  def env_effort, do: Application.get_env(:swarm_code_daemon, @effort_key)

  @doc "Forgets the session's `NCODE_EFFORT` (tests; `prepare/2` sets it again)."
  @spec clear_env_effort() :: :ok
  def clear_env_effort do
    Application.delete_env(:swarm_code_daemon, @effort_key)
    :ok
  end

  defp put_env_effort(env) do
    Application.delete_env(:swarm_code_daemon, @effort_key)
    # The launcher copies NCODE_EFFORT over SWARM_EFFORT; the name shown is the
    # one the user exported.
    {value, name} =
      case blank_to_nil(env["NCODE_EFFORT"]) do
        nil -> {blank_to_nil(env["SWARM_EFFORT"]), "SWARM_EFFORT"}
        value -> {value, "NCODE_EFFORT"}
      end

    # `$` also matches before a final newline, so line breaks are refused here.
    if is_binary(value) and String.valid?(value) and not String.contains?(value, ["\r", "\n"]) and
         Regex.match?(SwarmCode.Domain.LLM.Efforts.key_format(), value) do
      Application.put_env(:swarm_code_daemon, @effort_key, %{value: value, name: name})
    end

    :ok
  end

  @doc """
  `overlay/1` for a given override (the settings values read it from their
  context). cli021 qa: an override whose worker half was released by an
  explicit worker choice (`release/1`) replaces only the chat fields.
  """
  @spec overlay(struct() | map(), override() | nil) :: struct() | map()
  def overlay(%{} = conversation, %{provider_id: id, model: model} = override) do
    roles = roles(override)

    conversation =
      if :chat in roles,
        do: %{conversation | chat_provider_id: id, chat_model: model},
        else: conversation

    if :swarm in roles,
      do: %{conversation | swarm_provider_id: id, swarm_model: model},
      else: conversation
  end

  def overlay(%{} = conversation, _override), do: conversation

  @doc "The model slots an override still covers (`:chat`, `:swarm`; both unless released)."
  @spec roles(map() | nil) :: [:chat | :swarm]
  def roles(%{roles: roles}) when is_list(roles), do: roles
  def roles(%{provider_id: _, model: _}), do: [:chat, :swarm]
  def roles(_override), do: []

  @doc """
  cli021 qa: an explicit choice for one slot ends the override for that slot
  only. A worker choice (`/worker_model`, the settings row, a profile naming
  only the worker model) used to drop the whole override, and a session whose
  conversation stores no chat model of its own (a first run from `NCODE_*`)
  then had no chat model at all. `release(:chat)` ends everything, as
  `/model` always did.

  pass 89a: under a serve (a shared override, `prepare_shared/2`) the choice
  ends the override only for the conversation it is made on behalf of
  (`on_behalf/2`); with none named it changes nothing.
  """
  @spec release(:chat | :swarm) :: :ok
  def release(slot) when slot in [:chat, :swarm] do
    case override() do
      %{shared: true} -> release(slot, Process.get(@behalf_key))
      _ -> release_all(slot)
    end
  end

  @doc """
  pass 89a: `release/1` for the conversation `conversation_id` (the settings
  rows name theirs). Under a serve it records that conversation's release and
  leaves the serve's override alone; outside one it is `release/1`.
  """
  @spec release(:chat | :swarm, String.t() | nil) :: :ok
  def release(slot, conversation_id) when slot in [:chat, :swarm] do
    case override() do
      %{shared: true} when is_binary(conversation_id) ->
        released = if slot == :chat, do: [:chat, :swarm], else: [:swarm]
        update_override(&release_for(&1, conversation_id, released))

      %{shared: true} ->
        :ok

      _ ->
        release_all(slot)
    end
  end

  @doc """
  A default chat or worker model was chosen in Settings: the matching half of
  an override the first run made from the environment ends, so the choice is in
  force at once. The default is everyone's, so under a serve the half ends for
  every session. An override of `ncode --model` stays: it was asked for in this
  session. True when something ended (the workspace has to be told).
  """
  @spec release_default(:chat | :swarm) :: boolean()
  def release_default(slot) when slot in [:chat, :swarm] do
    ends? = first_run_half?(override(), slot)
    if ends?, do: update_override(&end_first_run_half(&1, slot))
    ends?
  end

  defp first_run_half?(override, slot),
    do: override_source(override) == :first_run_env and slot in roles(override)

  # Asked again here: another session may have ended it, or replaced the override.
  defp end_first_run_half(override, slot) do
    case first_run_half?(override, slot) && roles(override) -- [slot] do
      false -> override
      [] -> nil
      left -> Map.put(override, :roles, left)
    end
  end

  @doc """
  pass 89a: runs `fun` with `conversation_id` named as the conversation a
  `release/1` inside it is for (the dispatcher's `/model` and `/profile` end
  the override with `release/1`, and know no session).
  """
  @spec on_behalf(String.t(), (-> result)) :: result when result: term()
  def on_behalf(conversation_id, fun) when is_function(fun, 0) do
    previous = Process.put(@behalf_key, conversation_id)

    try do
      fun.()
    after
      if previous == nil,
        do: Process.delete(@behalf_key),
        else: Process.put(@behalf_key, previous)
    end
  end

  # Released entries are kept for the serve's lifetime on purpose: a reopened
  # conversation and a compaction chain read them after the backend is gone,
  # and pruning on claim release or terminate would undo the user's model choice.
  defp release_for(%{shared: true} = override, conversation_id, slots) do
    released = Map.get(override, :released, %{})
    slots = Enum.uniq(Map.get(released, conversation_id, []) ++ slots)
    Map.put(override, :released, Map.put(released, conversation_id, slots))
  end

  defp release_for(override, _conversation_id, _slots), do: override

  # The override is one application env value every session of a serve reads;
  # its read-modify-writes are serialized so two releases never lose one. `fun`
  # answers the new override, nil to end it.
  defp update_override(fun) do
    :global.trans(
      {{__MODULE__, :override}, self()},
      fn ->
        with %{} = override <- override() do
          case fun.(override) do
            %{} = changed -> Application.put_env(:swarm_code_daemon, @override_key, changed)
            nil -> clear_override()
          end
        end
      end,
      [node()]
    )

    :ok
  end

  defp share_override do
    case override() do
      %{shared: true} -> :ok
      %{} -> update_override(&Map.merge(%{released: %{}}, Map.put(&1, :shared, true)))
      nil -> :ok
    end
  end

  defp release_all(:chat), do: clear_override()

  defp release_all(:swarm) do
    case override() do
      %{} = override ->
        case roles(override) -- [:swarm] do
          [] ->
            clear_override()

          left ->
            Application.put_env(
              :swarm_code_daemon,
              @override_key,
              Map.put(override, :roles, left)
            )
        end

      _ ->
        :ok
    end

    :ok
  end

  @doc "The active session override, or nil."
  @spec override() :: override() | nil
  def override, do: Application.get_env(:swarm_code_daemon, @override_key)

  @doc """
  The first-run sentence of this session ("First run: added the provider …"),
  or nil. The TUI shows it once as a toast; the exit summary repeats it.
  """
  @spec notice() :: String.t() | nil
  def notice, do: Application.get_env(:swarm_code_daemon, @notice_key)

  @doc """
  cli020 B13 (ux-live-11): where a session override came from: `:flag` for
  `ncode --model`, `:first_run_env` for the provider the first run made from
  `NCODE_*`/`SWARM_*`, nil without an override (Settings labels it, C13).
  """
  @spec override_source(map() | nil) :: :flag | :first_run_env | nil
  def override_source(nil), do: nil
  def override_source(%{source: source}) when source in [:flag, :first_run_env], do: source
  def override_source(%{}), do: :flag
  def override_source(_), do: nil

  @doc "Drops the session override (an explicit `/model` choice wins from then on)."
  @spec clear_override() :: :ok
  def clear_override do
    Application.delete_env(:swarm_code_daemon, @override_key)
    :ok
  end

  ## Database default

  defp from_database(session, conversation, project, env) do
    case Providers.effective_model(conversation, :chat) do
      {:ok, %{provider: provider}} ->
        if usable?(provider) or Enum.any?(Providers.list(), &usable?/1),
          do: {:ok, session},
          else: first_run(session, project, env, {:ok, session})

      _ ->
        first_run(session, project, env, {:error, :provider_required})
    end
  end

  @doc """
  pass74 D11: the one "usable" predicate of launch, dispatch and the settings
  attention: a provider can serve a turn when it has a non-blank key, or when its
  base URL is a private host (loopback, RFC 1918, link-local, `.local`,
  `.internal`, `.home.arpa` — `WebFetch.private_host?/1`) that needs none.
  """
  @spec usable?(map() | nil) :: boolean()
  def usable?(%{} = provider) do
    key = Map.get(provider, :api_key)
    url = Map.get(provider, :base_url)

    (is_binary(key) and String.trim(key) != "") or
      (is_binary(url) and String.trim(url) != "" and
         SwarmCode.Domain.Tools.WebFetch.private_host?(url))
  end

  def usable?(_provider), do: false

  ## Session override

  defp with_override(session, conversation, value) do
    case resolve_override(conversation, value) do
      {:ok, provider, model} ->
        put_override(provider.id, model, :flag)
        {:ok, session}

      :error ->
        {:error, :unknown_model}
    end
  end

  # `provider/model` (provider by name, case-insensitive, longest name first,
  # or by id), `provider_id|model`, or a bare model id listed by a provider:
  # the conversation's own provider first, then the settings default, then the
  # first by name. Like `/model`, an id no provider lists is refused.
  defp resolve_override(conversation, value) do
    providers = Providers.list()
    lists? = fn provider, model -> model in (provider.models || []) end

    prefixed =
      providers
      |> Enum.sort_by(&(-String.length(&1.name || "")))
      |> Enum.find_value(fn provider ->
        Enum.find_value([provider.name, provider.id], fn prefix ->
          if is_binary(prefix) and prefix != "" and
               String.starts_with?(String.downcase(value), String.downcase(prefix) <> "/") do
            model =
              binary_part(value, byte_size(prefix) + 1, byte_size(value) - byte_size(prefix) - 1)

            if model != "", do: {provider, model}
          end
        end)
      end)

    piped =
      case Providers.parse_option(value) do
        {id, model} -> Enum.find_value(providers, &(&1.id == id && {&1, model}))
        nil -> nil
      end

    case prefixed || piped do
      {provider, model} ->
        {:ok, provider, model}

      nil ->
        case Enum.filter(providers, &lists?.(&1, value)) do
          [] -> :error
          candidates -> {:ok, preferred(conversation, candidates), value}
        end
    end
  end

  defp preferred(conversation, candidates) do
    settings = Settings.get_cached()

    Enum.find(candidates, &(&1.id == conversation.chat_provider_id)) ||
      Enum.find(candidates, &(&1.id == settings.default_chat_provider_id)) ||
      hd(candidates)
  end

  defp put_override(provider_id, model, source),
    do:
      Application.put_env(:swarm_code_daemon, @override_key, %{
        provider_id: provider_id,
        model: model,
        source: source
      })

  ## First run

  defp first_run(session, project, env, otherwise) do
    if Enum.any?(@first_run_keys, &(blank_to_nil(env[&1]) != nil)) do
      env = standard_endpoint(env)

      with {:ok, config} <- Configuration.from_env(env, project.root_path),
           :ok <- explicit_endpoint(env),
           {:ok, provider, notice} <- onboard(config) do
        put_override(provider.id, config[:model], :first_run_env)
        if notice, do: Application.put_env(:swarm_code_daemon, @notice_key, notice)
        {:ok, Map.put(session, :notice, notice)}
      end
    else
      otherwise
    end
  end

  # cli020 B13 (onboarding-4): a provider's own key names its endpoint. With
  # no base URL given, a bare ANTHROPIC_API_KEY means Anthropic at
  # api.anthropic.com and a bare OPENAI_API_KEY OpenAI at api.openai.com/v1;
  # a generic NCODE_API_KEY/SWARM_API_KEY names none (`:endpoint_required`).
  defp standard_endpoint(env) do
    given? = fn name -> blank_to_nil(env[name]) != nil end
    provider = blank_to_nil(env["SWARM_PROVIDER"])

    cond do
      given?.("SWARM_BASE_URL") or given?.("OPENAI_BASE_URL") or given?.("ANTHROPIC_BASE_URL") ->
        env

      given?.("SWARM_API_KEY") ->
        env

      provider in [nil, "anthropic"] and given?.("ANTHROPIC_API_KEY") and
          (provider == "anthropic" or not given?.("OPENAI_API_KEY")) ->
        env
        |> Map.put("SWARM_PROVIDER", "anthropic")
        |> Map.put("SWARM_BASE_URL", "https://api.anthropic.com")

      provider in [nil, "openai"] and given?.("OPENAI_API_KEY") ->
        Map.put(env, "SWARM_BASE_URL", "https://api.openai.com/v1")

      true ->
        env
    end
  end

  defp explicit_endpoint(env) do
    key =
      if env["SWARM_PROVIDER"] == "anthropic", do: "ANTHROPIC_BASE_URL", else: "OPENAI_BASE_URL"

    case Map.get(env, "SWARM_BASE_URL", Map.get(env, key)) do
      value when is_binary(value) and byte_size(value) > 0 -> :ok
      _ -> {:error, :endpoint_required}
    end
  end

  # One row at most: reuse a row for the same endpoint (giving it the key only
  # when it has none), else create one.
  defp onboard(config) do
    endpoint = config[:provider]
    kind = if endpoint.kind == "anthropic", do: "anthropic", else: "openai_compatible"
    key = endpoint.api_key || ""

    case Enum.find(Providers.list(), &(&1.kind == kind and &1.base_url == endpoint.base_url)) do
      nil ->
        # cli020 B13 (onboarding-21): a preset's endpoint gets the preset's name.
        name =
          available_name(
            preset_name(endpoint.base_url) || URI.parse(endpoint.base_url).host || "provider"
          )

        with {:ok, provider} <-
               Providers.create(%{
                 name: name,
                 kind: kind,
                 base_url: endpoint.base_url,
                 api_key: key,
                 models: [config[:model]],
                 default_model: config[:model]
               }) do
          {:ok, provider,
           "First run: added the provider #{name} from your NCODE_*/SWARM_* settings; change it in ncode Settings."}
        end

      provider ->
        if String.trim(provider.api_key || "") == "" and key != "" do
          with {:ok, provider} <- Providers.update(provider, %{api_key: key}) do
            {:ok, provider,
             "First run: gave the provider #{provider.name} the key from your SWARM_* settings."}
          end
        else
          {:ok, provider, nil}
        end
    end
    |> case do
      {:ok, provider, nil} -> {:ok, provider, nil}
      {:ok, _provider, _notice} = ok -> ok
      _ -> {:error, :provider_configuration_failed}
    end
  end

  defp preset_name(base_url) do
    normalize = fn url ->
      url |> String.trim() |> String.trim_trailing("/") |> String.downcase()
    end

    wanted = normalize.(base_url || "")

    Enum.find_value(SwarmCode.Settings.Registry.Actions.provider_presets(), fn preset ->
      if is_binary(preset[:base_url]) and normalize.(preset.base_url) == wanted, do: preset.name
    end)
  rescue
    _ -> nil
  end

  defp available_name(base) do
    taken = MapSet.new(Providers.list(), & &1.name)

    Enum.find(
      [base | Enum.map(2..20, &"#{base} (#{&1})")],
      "#{base} #{System.unique_integer([:positive])}",
      &(not MapSet.member?(taken, &1))
    )
  end

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(_), do: nil
end
