defmodule SwarmCode.Commands do
  @moduledoc "Pure slash-command registry and parser for the CLI. Parsing never executes a command."

  @modes [
    {"build", "Build", "🛠", "the assistant reads, writes and runs", "hero-wrench-screwdriver"},
    {"plan", "Plan", "▤", "read-only tools, a step-by-step plan", "hero-clipboard-document-list"},
    {"goal", "Goal", "◎", "the next message sets a goal to pursue", nil},
    {"ultra", "Ultra", "⧉", "big tasks run as workflows (missions are in the ncode app)", nil},
    {"workflow", "Workflow", "⧉", "the next message authors and launches a workflow", nil},
    {"consensus", "Consensus", "⚖", "a second model judges the plan first", nil}
  ]

  @builtins [
    {"swarm", "<task>", "Start a swarm of agents on a task"},
    {"goal", "<text>", "Set the conversation goal every agent keeps in mind"},
    {"plan", "[task]",
     "Toggle plan mode; with a task, plan it now as a read-only run beside the others"},
    {"review", "[branch|commit|#PR]",
     "Review the uncommitted changes, this branch or what you name, and report problems"},
    {"effort", "[default|<level>]", "Reasoning effort of this conversation's chat model"},
    {"worker_effort", "[default|<level>]",
     "Reasoning effort of this conversation's worker model"},
    {"model", "<model | provider_id|model>", "Switch this conversation's chat model"},
    {"worker_model", "<model | provider_id|model>", "Switch the model the workers use"},
    {"rewind", "", "Rewind the conversation and files to before an earlier turn"},
    # cli020 E3 (decision 4h): the last turn, its messages and its files.
    {"undo", "", "Rewind the last turn: its messages and its files"},
    {"stop", "", "Stop everything running in this conversation"},
    {"workflow", "<name> [key=value…] | pause|resume|stop|save <run>",
     "Launch or control a workflow run"},
    {"workflows", "", "Open the workflow dashboard"},
    {"create-workflow", "[what it should do]", "Author a new workflow with the assistant"},
    {"ultra", "",
     "Toggle Ultra — big tasks run as workflows here; missions are in the ncode app for now"},
    {"consensus", "[task]", "Consensus mode; with a task, judge this one turn only"},
    {"deep_research", "[id]", "Attach a finished deep research to this message"},
    {"attach", "<image-path>", "Stage an image file for the next message"},
    # pass 77 C-FEAT-12: a read-only extra folder for this session.
    {"add-dir", "<folder>", "Let agents read another folder (read-only, this session)"},
    # pass 77 C-FEAT-7: a follow-up threaded under the last finished run.
    {"btw", "<question>",
     "Ask about the last finished run (threaded under it, with its result in context)"},
    {"compact", "[focus]", "Summarise the conversation so far and continue from the summary"},
    # pass70 C7: the session basics.
    {"new", "", "Start a new conversation; this one stays saved"},
    {"clear", "", "Clear the screen: start a new conversation, this one stays saved"},
    {"resume", "[conversation]", "Open a saved conversation (no argument: pick one)"},
    # Was `/resume` before pass 70; `/resume` opens a conversation now.
    {"resume-run", "", "Resume the last stopped run of this conversation"},
    # cli020 E3 (tui-code-14): rename, delete and fork from the TUI.
    {"rename", "<title>", "Rename this conversation"},
    {"delete", "", "Delete this conversation (asks first)"},
    {"fork", "", "Copy this conversation into a new one and open it"},
    {"approval", "[read-only|auto|full]", "How much agents may do without asking"},
    # cli021 P1 (desktop spec 70 D4): a named profile of .swarm_code/config.json.
    {"profile", "[name]",
     "Apply a profile from .swarm_code/config.json (its efforts and models); no name lists them"},
    {"trust", "", "Trust this project: read its AGENTS.md and allow edits"},
    {"diff", "", "The files this conversation changed, with their diffs"},
    {"cost", "", "Tokens and cost of this conversation, by model"},
    {"search", "<words>", "Search the messages of every conversation"},
    {"export", "[file]", "Write this conversation as Markdown"},
    {"agents", "", "The agent definitions a swarm can use"},
    {"help", "", "List the commands and the keys"},
    {"quit", "", "Leave ncode; running work of this session stops"}
  ]

  # pass70 C7: commands the terminal client performs itself (its reducer
  # handles them without a round trip; the service answers them too, for a
  # client that sends them anyway). `resume` is the client's only without an
  # argument (the conversation picker).
  @client ~w(new clear resume diff help quit)
  @approval_modes %{
    "read-only" => :read_only,
    "read_only" => :read_only,
    "readonly" => :read_only,
    "auto" => :auto,
    "full" => :full_access,
    "full-access" => :full_access,
    "full_access" => :full_access
  }

  # cli021 B2: the worker slot's commands were `/swarm_effort` and
  # `/swarm_model`. Those names are hidden aliases: not listed, still parsed
  # (as the worker command, so a result names `worker_effort`), and a custom
  # command or workflow that really has the old name keeps it.
  @aliases %{"swarm_effort" => "worker_effort", "swarm_model" => "worker_model"}

  @max_text 262_144
  @placeholder ~r/\$ARGUMENTS|\$([1-9])(?![0-9])/
  @positional ~r/\$[1-9]/
  @max_label 256
  @max_entries 1_024
  # Effort review C1: a level is the model's own key, kept as a string. It has the
  # domain's key format (`SwarmCode.Domain.LLM.Efforts.key_format/0`; a daemon test
  # pins the two equal) and is in the model's list (`:efforts` / `:swarm_efforts`;
  # atoms there compare by name). No input becomes an atom.
  @effort_key ~r/^[a-z0-9][a-z0-9_-]{0,23}$/
  @default_efforts ~w(low medium high max)

  @doc false
  def effort_key_format, do: @effort_key

  @mode_atoms %{
    "build" => :build,
    "plan" => :plan,
    "goal" => :goal,
    "ultra" => :ultra,
    "workflow" => :workflow,
    "consensus" => :consensus
  }
  @controls %{"pause" => :pause, "resume" => :resume, "stop" => :stop}
  @no_args %{
    "rewind" => :select_rewind,
    "stop" => :stop_all,
    "resume-run" => :resume_last,
    "workflows" => :open_workflows,
    "new" => :new_conversation,
    "clear" => :new_conversation,
    "trust" => :trust_project,
    "diff" => :show_changes,
    "cost" => :show_cost,
    "agents" => :list_agents,
    "help" => :help,
    "quit" => :quit,
    "undo" => :undo_turn,
    "delete" => :delete_conversation,
    "fork" => :fork_conversation
  }

  @type error :: %{required(:type) => atom()}
  @type command :: %{
          required(:name) => String.t(),
          required(:kind) => atom(),
          required(:action) => atom()
        }

  @doc """
  True for a builtin the terminal client performs itself (pass70 C7): its
  catalogue entry and its parse result carry `client: true`.
  """
  def client?(name), do: name in @client

  @doc "The six composer modes in web menu order, with label, glyph, hint and icon."
  def modes, do: @modes
  def mode_values, do: Enum.map(@modes, &elem(&1, 0))

  @doc """
  Ranked command metadata. Options are `:workflows` and `:custom` lists of maps
  (atom or string keys). Invalid entries are omitted. Project definitions beat
  global/user duplicates. Builtins beat workflows, which beat custom commands.
  Names match by prefix, then at a hyphen, underscore or dot boundary.
  """
  def catalogue(query \\ "/", opts \\ []) do
    with true <- valid_text?(query, @max_label + 1),
         true <- valid_options?(opts) do
      rank(registry(opts), query |> String.trim_leading("/") |> String.downcase())
      |> Enum.map(&Map.drop(&1, [:definition]))
    else
      _ -> []
    end
  end

  @doc """
  Parses a slash command into an explicit intent without executing it. Text is
  limited to 262144 bytes and names to 256 bytes. Errors contain only fixed atoms.
  Options accept `:custom`, `:workflows`, and model effort lists `:efforts` and
  `:swarm_efforts` (level keys as strings; atoms compare by name). Dynamic identifiers
  stay strings; no input becomes an atom.
  """
  @spec parse(term(), keyword()) :: {:ok, command()} | {:error, error()}
  def parse(text, opts \\ []) do
    cond do
      not valid_options?(opts) -> error(:invalid_options)
      not is_binary(text) -> error(:invalid_command)
      byte_size(text) > @max_text -> error(:input_too_large)
      not String.valid?(text) -> error(:invalid_command)
      true -> parse_text(String.trim(text), opts)
    end
  end

  defp parse_text("/" <> rest, opts) do
    {raw, args} = split_first(rest)
    name = String.downcase(raw)

    if valid_name?(name) do
      registry = registry(opts)

      case Enum.find(registry, &(&1.name == name)) || aliased(registry, name) do
        nil -> error(:unknown_command)
        item -> parse_known(item, args, opts)
      end
    else
      error(:invalid_command)
    end
  end

  defp parse_text(_, _), do: error(:invalid_command)

  defp aliased(registry, name) do
    with target when is_binary(target) <- Map.get(@aliases, name),
         %{kind: :builtin} = item <- Enum.find(registry, &(&1.name == target)) do
      item
    else
      _ -> nil
    end
  end

  @doc "The hidden old names of the worker slot's commands and what they mean now."
  @spec aliases() :: %{String.t() => String.t()}
  def aliases, do: @aliases

  defp parse_known(%{kind: :custom} = item, args, _opts) do
    custom = item.definition
    body = value(custom, :body)
    mode = value(custom, :mode)
    swarm = value(custom, :swarm)

    cond do
      mode not in [nil, "build", "plan", :build, :plan] ->
        error(:invalid_metadata)

      swarm not in [nil, false, true] ->
        error(:invalid_metadata)

      expanded_size(body, args) > @max_text ->
        error(:expansion_too_large)

      true ->
        ok(item, if(swarm == true, do: :start_swarm, else: :start_turn), %{
          arguments: args,
          prompt: String.trim(expand_template(body, args)),
          mode: mode_atom(mode),
          swarm: swarm == true,
          scope: item.scope
        })
    end
  end

  defp parse_known(%{kind: :workflow} = item, args, _opts),
    do: workflow_launch(item, item.name, args)

  defp parse_known(%{name: name} = item, args, opts) when name in ["effort", "worker_effort"] do
    key = String.downcase(args)
    target = if name == "effort", do: :chat, else: :swarm
    option = if name == "effort", do: :efforts, else: :swarm_efforts
    allowed = Keyword.get(opts, option, @default_efforts)

    cond do
      # cli020 E3 (decision 4f): bare, it reports the effort and its levels
      # (the TUI opens its picker locally instead, D20).
      args == "" ->
        ok(item, :show_effort, %{target: target})

      not is_list(allowed) ->
        error(:invalid_options)

      # cli022 F2: `default` clears the conversation's effort (nil follows the
      # global default), whatever levels the model offers.
      key == "default" ->
        ok(item, :set_effort, %{effort: nil, target: target})

      not Regex.match?(@effort_key, key) ->
        error(:invalid_effort)

      key not in Enum.map(allowed, &effort_name/1) ->
        error(:invalid_effort)

      true ->
        ok(item, :set_effort, %{effort: key, target: target})
    end
  end

  # A model id is one token: a bare model name, or `<provider_id>|<model>` as
  # `SwarmCode.Domain.Providers.option/2` spells it. It stays a string; the
  # daemon resolves it against the configured providers.
  defp parse_known(%{name: name}, "", _) when name in ["model", "worker_model"],
    do: error(:missing_argument)

  defp parse_known(%{name: name} = item, args, _) when name in ["model", "worker_model"] do
    if valid_text?(args, @max_label) and not Regex.match?(~r/[\s\p{Cc}]/u, args),
      do:
        ok(item, :set_model, %{
          model: args,
          target: if(name == "model", do: :chat, else: :swarm)
        }),
      else: error(:invalid_argument)
  end

  defp parse_known(%{name: "swarm"}, "", _), do: error(:missing_argument)

  defp parse_known(%{name: "swarm"} = item, args, _) do
    case split_first(args) do
      {"/goal", ""} ->
        error(:missing_argument)

      {"/goal", text} ->
        nested = %{
          name: "goal",
          kind: :builtin,
          action: :pursue_goal,
          mode: :goal,
          text: text,
          execution: :swarm
        }

        ok(item, :pursue_goal, %{
          mode: :goal,
          text: text,
          execution: :swarm,
          task: args,
          nested: nested
        })

      _ ->
        ok(item, :start_swarm, %{task: args})
    end
  end

  defp parse_known(%{name: "goal"} = item, "", _), do: ok(item, :show_goal)

  defp parse_known(%{name: "goal"} = item, text, _),
    do: ok(item, :pursue_goal, %{mode: :goal, text: text, execution: :chat})

  defp parse_known(%{name: "plan"} = item, "", _), do: ok(item, :toggle_mode, %{mode: :plan})
  # pass73 T3/T8: `/plan <task>` is a run of its own (a planner turn), started
  # at once like `/consensus <task>`; it used to be refused as an argument.
  defp parse_known(%{name: "plan"} = item, task, _),
    do: ok(item, :start_turn, %{mode: :plan, task: task})

  defp parse_known(%{name: "ultra"} = item, args, _) do
    case String.downcase(args) do
      "" -> ok(item, :toggle_mode, %{mode: :ultra})
      "on" -> ok(item, :set_mode, %{mode: :ultra})
      "off" -> ok(item, :set_mode, %{mode: :build})
      _ -> error(:invalid_argument)
    end
  end

  defp parse_known(%{name: "consensus"} = item, "", _),
    do: ok(item, :set_mode, %{mode: :consensus})

  defp parse_known(%{name: "consensus"} = item, task, _),
    do: ok(item, :start_turn, %{mode: :consensus, task: task})

  defp parse_known(%{name: "create-workflow"} = item, args, _) do
    if String.downcase(args) == "off",
      do: ok(item, :disable_workflow_authoring),
      else: author_workflow(item, args)
  end

  defp parse_known(%{name: "workflow"}, "", _), do: error(:missing_argument)
  defp parse_known(%{name: "workflow"} = item, args, opts), do: workflow_command(item, args, opts)
  defp parse_known(%{name: "deep_research"} = item, "", _), do: ok(item, :select_research)

  defp parse_known(%{name: "deep_research"} = item, id, _) do
    if valid_text?(id, @max_label) and not Regex.match?(~r/\s/, id),
      do: ok(item, :attach_research, %{research: id}),
      else: error(:invalid_argument)
  end

  defp parse_known(%{name: "attach"}, "", _), do: error(:missing_argument)

  defp parse_known(%{name: "attach"} = item, path, _) do
    if valid_text?(path, 4096) and not String.contains?(path, ["\0", "\r", "\n"]),
      do: ok(item, :attach_file, %{path: path}),
      else: error(:invalid_argument)
  end

  defp parse_known(%{name: "btw"}, "", _), do: error(:missing_argument)

  defp parse_known(%{name: "btw"} = item, text, _) do
    if valid_text?(text, @max_text),
      do: ok(item, :reply_run, %{text: text}),
      else: error(:invalid_argument)
  end

  defp parse_known(%{name: "add-dir"}, "", _), do: error(:missing_argument)

  defp parse_known(%{name: "add-dir"} = item, path, _) do
    if valid_text?(path, 4096) and not String.contains?(path, ["\0", "\r", "\n"]),
      do: ok(item, :add_read_root, %{path: path}),
      else: error(:invalid_argument)
  end

  # A branch, a commit or a pull request as it was typed: only the model reads it.
  defp parse_known(%{name: "review"} = item, target, _),
    do: ok(item, :review_changes, %{target: target})

  defp parse_known(%{name: "compact"} = item, focus, _), do: ok(item, :compact, %{focus: focus})

  defp parse_known(%{name: "resume"} = item, "", _),
    do: ok(item, :select_conversation, %{client: true})

  # A conversation id, an id prefix or words of its title; the service
  # resolves it within the open project. Named, it needs the service.
  defp parse_known(%{name: "resume"} = item, target, _) do
    if valid_text?(target, @max_label) and not Regex.match?(~r/\p{Cc}/u, target),
      do: ok(item, :open_conversation, %{conversation: target, client: false}),
      else: error(:invalid_argument)
  end

  defp parse_known(%{name: "rename"}, "", _), do: error(:missing_argument)

  defp parse_known(%{name: "rename"} = item, title, _) do
    if SwarmCode.Protocol.ServiceRequest.session_title?(title),
      do: ok(item, :rename_conversation, %{title: title}),
      else: error(:invalid_argument)
  end

  defp parse_known(%{name: "profile"} = item, "", _),
    do: ok(item, :apply_profile, %{profile: nil})

  # A profile name is what the project file allows: word characters and `-`,
  # 1 to 32 bytes (`SwarmCode.Domain.ProjectConfig`); anything else names none.
  defp parse_known(%{name: "profile"} = item, name, _) do
    if Regex.match?(~r/\A[\w-]{1,32}\z/, name),
      do: ok(item, :apply_profile, %{profile: name}),
      else: error(:invalid_argument)
  end

  defp parse_known(%{name: "approval"} = item, "", _), do: ok(item, :show_approval)

  defp parse_known(%{name: "approval"} = item, mode, _) do
    case Map.get(@approval_modes, String.downcase(mode)) do
      nil -> error(:invalid_argument)
      atom -> ok(item, :set_approval, %{approval_mode: atom})
    end
  end

  defp parse_known(%{name: "search"}, "", _), do: error(:missing_argument)

  defp parse_known(%{name: "search"} = item, query, _) do
    if valid_text?(query, 1_024),
      do: ok(item, :search, %{query: query}),
      else: error(:invalid_argument)
  end

  defp parse_known(%{name: "export"} = item, "", _), do: ok(item, :export, %{path: nil})

  defp parse_known(%{name: "export"} = item, path, _) do
    if valid_text?(path, 4096) and not Regex.match?(~r/\p{Cc}/u, path),
      do: ok(item, :export, %{path: path}),
      else: error(:invalid_argument)
  end

  defp parse_known(%{name: name} = item, args, _) when is_map_key(@no_args, name) do
    if args == "", do: ok(item, Map.fetch!(@no_args, name)), else: error(:unexpected_argument)
  end

  defp workflow_command(item, args, opts) do
    {head, tail} = split_first(args)

    cond do
      head == "run" ->
        {name, rest} = split_first(tail)

        cond do
          name == "" -> error(:missing_argument)
          workflow_definition(opts, name) == nil -> error(:unknown_workflow)
          true -> workflow_launch(item, name, rest)
        end

      head in ["pause", "resume", "stop"] ->
        workflow_control(item, head, tail)

      head == "save" ->
        workflow_save(item, tail)

      workflow_definition(opts, head) != nil ->
        workflow_launch(item, head, tail)

      true ->
        author_workflow(item, args)
    end
  end

  defp workflow_control(_item, _control, ""), do: error(:missing_argument)

  defp workflow_control(item, "resume", tail) do
    {run, args} = split_first(tail)
    {inputs, rest} = workflow_args(args)

    with true <- valid_text?(run, @max_label),
         true <- rest == "" and Enum.all?(Map.keys(inputs), &(&1 == "budget")),
         {:ok, budget} <- budget(inputs["budget"]) do
      ok(item, :control_workflow, %{control: :resume, run: run, budget: budget})
    else
      {:error, _} = error -> error
      _ -> error(:invalid_argument)
    end
  end

  defp workflow_control(item, control, run) do
    if valid_text?(run, @max_label),
      do: ok(item, :control_workflow, %{control: Map.fetch!(@controls, control), run: run}),
      else: error(:invalid_argument)
  end

  defp workflow_save(item, tail) do
    case Regex.run(~r/^(\S+)\s+as\s+([A-Za-z0-9_.-]+)(?:\s+scope=(project|user))?$/, tail) do
      [_, run, name | scope] ->
        if valid_text?(run, @max_label) and valid_name?(name) do
          scope = if List.first(scope) == "user", do: :user, else: :project
          ok(item, :save_workflow, %{run: run, workflow: name, scope: scope})
        else
          error(:invalid_argument)
        end

      _ ->
        error(:invalid_argument)
    end
  end

  defp workflow_launch(item, name, args) do
    {inputs, input} = workflow_args(args)

    if Enum.all?(Map.keys(inputs), &valid_text?(&1, @max_label)) do
      ok(%{item | kind: :workflow}, :launch_workflow, %{
        workflow: name,
        arguments: args,
        inputs: inputs,
        input: input
      })
    else
      error(:invalid_argument)
    end
  end

  # Web Args.parse grammar: quoted key=value pairs, last duplicate wins, all
  # other tokens become the free-text input. Keys remain strings in the CLI.
  defp workflow_args(text) do
    matches = Regex.scan(~r/([a-zA-Z_][a-zA-Z0-9_-]*)=(?:"([^"]*)"|(\S+))|(\S+)/, text)

    {pairs, rest} =
      Enum.reduce(matches, {%{}, []}, fn match, {pairs, rest} ->
        case match ++ List.duplicate("", 5 - length(match)) do
          [_all, "", "", "", word] -> {pairs, [word | rest]}
          [_all, key, "", value, _] -> {Map.put(pairs, key, value), rest}
          [_all, key, quoted, _, _] -> {Map.put(pairs, key, quoted), rest}
        end
      end)

    {pairs, rest |> Enum.reverse() |> Enum.join(" ")}
  end

  defp budget(nil), do: {:ok, nil}

  defp budget(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> error(:invalid_budget)
    end
  end

  defp author_workflow(item, prompt) do
    prompt =
      if prompt == "",
        do: "I want to create a new workflow. Ask me what it should do.",
        else: prompt

    ok(item, :author_workflow, %{mode: :workflow, prompt: prompt})
  end

  defp registry(opts) do
    builtins =
      Enum.map(@builtins, fn {name, args, desc} ->
        %{name: name, args: args, desc: desc, scope: nil, kind: :builtin, client: client?(name)}
      end)

    workflows = dynamic(Keyword.get(opts, :workflows, []), :workflow)
    custom = dynamic(Keyword.get(opts, :custom, []), :custom)
    Enum.uniq_by(builtins ++ workflows ++ custom, & &1.name)
  end

  defp workflow_definition(opts, name) do
    Enum.find(dynamic(Keyword.get(opts, :workflows, []), :workflow), &(&1.name == name))
  end

  defp dynamic(entries, kind) do
    entries
    |> Enum.take(@max_entries)
    |> Enum.filter(fn entry ->
      valid_name?(value(entry, :name)) and
        (kind != :custom or valid_text?(value(entry, :body), @max_text))
    end)
    |> Enum.sort_by(fn entry ->
      if value(entry, :scope) in [:project, "project"], do: 0, else: 1
    end)
    |> Enum.uniq_by(&(value(&1, :name) |> String.downcase()))
    |> Enum.map(fn entry ->
      meta = value(entry, :meta)
      desc = value(entry, :description) || value(meta, :description) || ""

      %{
        name: entry |> value(:name) |> String.downcase(),
        kind: kind,
        definition: entry,
        desc: if(valid_text?(desc, @max_label), do: desc, else: ""),
        scope: scope_atom(value(entry, :scope)),
        args: args_hint(entry, kind),
        client: false
      }
    end)
  end

  defp args_hint(entry, :custom) do
    body = value(entry, :body)

    if String.contains?(body, "$ARGUMENTS") or Regex.match?(@positional, body),
      do: "<args>",
      else: ""
  end

  defp args_hint(entry, :workflow) do
    explicit = value(entry, :args)
    declared = entry |> value(:meta) |> value(:args)

    cond do
      valid_text?(explicit, @max_label) ->
        explicit

      is_map(declared) ->
        declared
        |> Enum.take(32)
        |> Enum.sort_by(fn {key, _} -> label(key) end)
        |> Enum.map_join(" ", fn {key, spec} ->
          "#{label(key)}=<#{label(value(spec, :type) || :string)}>"
        end)
        |> truncate_label()

      true ->
        ""
    end
  end

  defp valid_options?(opts) do
    Keyword.keyword?(opts) and
      Enum.all?([:workflows, :custom], fn key -> is_list(Keyword.get(opts, key, [])) end)
  end

  defp valid_text?(text, max),
    do: is_binary(text) and byte_size(text) <= max and String.valid?(text)

  defp valid_name?(name),
    do: valid_text?(name, @max_label) and Regex.match?(~r/^[A-Za-z0-9_.-]+$/, name)

  defp value(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp value(_, _), do: nil
  defp label(value) when is_atom(value), do: value |> Atom.to_string() |> truncate_label()

  defp label(value) when is_binary(value),
    do: if(String.valid?(value), do: truncate_label(value), else: "")

  defp label(_), do: ""

  defp truncate_label(text) do
    if byte_size(text) <= @max_label,
      do: text,
      else:
        text
        |> String.graphemes()
        |> Enum.reduce_while("", fn char, acc ->
          if byte_size(acc) + byte_size(char) <= @max_label,
            do: {:cont, acc <> char},
            else: {:halt, acc}
        end)
  end

  defp scope_atom(value) when value in [:project, "project"], do: :project
  defp scope_atom(value) when value in [:global, "global"], do: :global
  defp scope_atom(value) when value in [:user, "user"], do: :user
  defp scope_atom(_), do: nil
  defp mode_atom(value) when is_atom(value), do: Map.get(@mode_atoms, Atom.to_string(value))
  defp mode_atom(value), do: Map.get(@mode_atoms, value)
  defp effort_name(value) when is_atom(value), do: Atom.to_string(value)
  defp effort_name(value), do: value

  # pass 77 C-FEAT-8 (desktop D3-3, `SwarmCode.Domain.Commands.expand/2`): one
  # pass fills `$ARGUMENTS` with everything typed after the command and `$1`-`$9`
  # with its words (`split_args/1`), so typed text is never expanded again.
  defp expand_template(body, args) do
    words = split_args(args)

    Regex.replace(@placeholder, body, fn
      "$ARGUMENTS", _ -> args
      _whole, n -> Enum.at(words, String.to_integer(n) - 1, "")
    end)
  end

  defp expanded_size(body, args) do
    words = split_args(args)

    @placeholder
    |> Regex.scan(body)
    |> Enum.reduce(byte_size(body), fn
      ["$ARGUMENTS" | _], size ->
        size + byte_size(args) - byte_size("$ARGUMENTS")

      [whole, n], size ->
        size + byte_size(Enum.at(words, String.to_integer(n) - 1, "")) - byte_size(whole)
    end)
  end

  # The desktop's `Commands.split_args/1`: words on whitespace; "double" and
  # 'single' quotes group a phrase (quotes removed, `\"` inside double quotes is
  # a literal `"`); an unterminated quote runs to the end.
  defp split_args(text), do: scan_args(to_string(text), [], "", false, nil)

  defp scan_args(<<>>, args, cur, started?, _quote),
    do: Enum.reverse(push_arg(args, cur, started?))

  defp scan_args(<<?\\, ?", rest::binary>>, args, cur, _started?, ?"),
    do: scan_args(rest, args, cur <> "\"", true, ?")

  defp scan_args(<<q, rest::binary>>, args, cur, _started?, q) when q in [?", ?'],
    do: scan_args(rest, args, cur, true, nil)

  defp scan_args(<<q, rest::binary>>, args, cur, _started?, nil) when q in [?", ?'],
    do: scan_args(rest, args, cur, true, q)

  defp scan_args(<<c, rest::binary>>, args, cur, started?, nil) when c in [?\s, ?\t, ?\n, ?\r],
    do: scan_args(rest, push_arg(args, cur, started?), "", false, nil)

  defp scan_args(<<c, rest::binary>>, args, cur, _started?, quote),
    do: scan_args(rest, args, cur <> <<c>>, true, quote)

  defp push_arg(args, cur, true), do: [cur | args]
  defp push_arg(args, _cur, false), do: args

  defp split_first(text) do
    case String.split(String.trim(text), ~r/\s+/, parts: 2, trim: true) do
      [] -> {"", ""}
      [head] -> {head, ""}
      [head, tail] -> {head, String.trim(tail)}
    end
  end

  defp ok(item, action, fields \\ %{}) do
    base = %{name: item.name, kind: item.kind, action: action}

    base =
      if client?(item.name) and item.kind == :builtin,
        do: Map.put(base, :client, true),
        else: base

    {:ok, Map.merge(base, fields)}
  end

  defp error(type), do: {:error, %{type: type}}
  defp rank(items, ""), do: items

  defp rank(items, query) do
    items
    |> Enum.with_index()
    |> Enum.filter(fn {item, _} -> score(item.name, query) != nil end)
    |> Enum.sort_by(fn {item, index} -> {score(item.name, query), index} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp score(name, query) do
    cond do
      String.starts_with?(name, query) -> 0
      Enum.any?(String.split(name, ["-", "_", "."]), &String.starts_with?(&1, query)) -> 1
      true -> nil
    end
  end
end
