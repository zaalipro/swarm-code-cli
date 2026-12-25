defmodule SwarmCode.Domain.Engine.PendingInteractions do
  @moduledoc """
  CLI-local (not synced from the desktop): the bounded, redacted projection of
  what a run is waiting on, and the validation of one indexed question answer.
  `RunServer.pending_interactions/1` and `RunServer.answer_question/5` are the
  only callers; keeping the pure part here keeps the recorded RunServer patch
  (`provenance/patches/…/run_server.ex.diff`) small.

  Every row has the same keys, so the service boundary can decode it without
  guessing (pass 70 contract, frozen; see `docs/superpowers/plans/pass70-notes/A.md`):

    * `node_id` — the node that waits: the **op** node for an approval, the
      `ask_user` op for a question. It is the id `RunServer.resolve_approval/3`
      and `answer_question/5` take.
    * `agent_id` — the agent node that owns that op (its parent), or nil.
    * `kind` — `:approval | :question`.
    * `permission` — `:read | :write | :execute`, nil for a question.
    * `tool` — the op type (`"run_command"`, `"edit_file"`, an MCP tool …), nil
      for a question.
    * `args` — all the call's arguments as JSON (≤ 8 KiB, secrets redacted), or
      nil when they are longer: the node stores only their first 8 KiB, and a
      part of them is never passed on as if it were the call.
    * `card`, `bytes` — the text the engine shows for the whole call
      (`ApprovalText`'s `:card`, which says what it leaves out) and the size of
      that call's full text; nil for a question. The card is not redacted here:
      nothing is formatted inside the RunServer's call.
    * `command` — the shell command of a `run_command` (redacted), else nil; nil
      too, like `reason` and the `cwd` of a command, when `args` is nil.
    * `cwd` — where a `run_command` runs (the project root joined with its
      `workdir`), the project root for any other approval, nil for a question.
    * `path` — the one file the call names, else nil.
    * `reason` — the model's `justification` argument, or nil.
    * `command_family` — the family `"Always allow"` would remember (the
      server-computed `approval_prefix`), nil when nothing may be remembered
      (a dangerous command, any tool other than `run_command`).
    * `classification` — `:safe | :normal | :dangerous` from `CommandSafety`,
      nil for a question.
    * `allowed_decisions` — the wire decisions that mean something here:
      `:approve`, `:approve_run` (→ `resolve_approval(…, :always)`: every call
      of this tool for the rest of the run), `:always_prefix` (only with a
      family; → `{:always_prefix, family}`), `:deny`, `:deny_stop`. `[]` for a
      question.
    * `requested_at` — `DateTime` (UTC) when the run started waiting.
    * `deadline_at` — `DateTime` when the ask's own timer fires; only an
      `ask_user` with an explicit timeout has one, nil for approvals and every
      other ask (they never expire).
    * `questions` — for a question row, the unanswered questions
      (`%{index, question, options: [%{label, description}], multiple,
      header, total}`), `[]` for an approval.
  """

  alias SwarmCode.Domain.MCP.Server
  alias SwarmCode.Domain.Tools.CommandSafety

  @max_rows 64
  @args_bytes 8_192

  @doc "The rows for a run's pending approvals and questions, at most #{@max_rows}."
  @spec rows(map(), map(), map(), String.t() | nil) :: [map()]
  def rows(approvals, questions, nodes, project_root) do
    approval_rows =
      approvals
      |> Enum.take(@max_rows)
      |> Enum.map(fn {node_id, approval} ->
        approval_row(node_id, approval, Map.get(nodes, node_id), project_root)
      end)

    question_rows =
      questions
      |> Enum.take(@max_rows - length(approval_rows))
      |> Enum.map(fn {node_id, entry} ->
        question_row(node_id, entry, Map.get(nodes, node_id))
      end)

    Enum.take(approval_rows ++ question_rows, @max_rows)
  end

  @doc false
  @spec approval_row(String.t(), map(), map() | nil, String.t() | nil) :: map()
  def approval_row(node_id, approval, node, project_root) do
    node = node || %{}
    tool = bound_text(Map.get(node, :op_type), 128)
    input = decoded_input(Map.get(node, :input))
    known = input || %{}
    family = bound_nonempty(Map.get(node, :approval_prefix), 500)
    classification = classification(approval, tool, known)
    mode = bound_nonempty(Map.get(approval, :mode), 32)

    %{
      node_id: node_id,
      agent_id: Map.get(node, :parent_id),
      kind: :approval,
      permission: Map.get(approval, :permission),
      tool: tool,
      args: input && args_json(input),
      card: Map.get(approval, :card),
      bytes: Map.get(approval, :bytes),
      command: if(tool == "run_command", do: string_arg(known, "command")),
      cwd: cwd(tool, input, project_root),
      path: bound_nonempty(Map.get(approval, :path) || known["path"], 1_000),
      reason: string_arg(known, "justification"),
      command_family: family,
      classification: classification,
      allowed_decisions: allowed_decisions(mode, family, classification),
      # cli020 A'2: the approval mode the RunServer asked under (F1's `mode`).
      approval_mode: mode,
      requested_at: Map.get(approval, :requested_at),
      deadline_at: nil,
      questions: []
    }
  end

  @doc false
  @spec question_row(String.t(), map(), map() | nil) :: map()
  def question_row(node_id, entry, node) do
    %{
      node_id: node_id,
      agent_id: Map.get(node || %{}, :parent_id),
      kind: :question,
      permission: nil,
      tool: nil,
      args: "{}",
      card: nil,
      bytes: nil,
      command: nil,
      cwd: nil,
      path: nil,
      reason: nil,
      command_family: nil,
      classification: nil,
      allowed_decisions: [],
      approval_mode: nil,
      requested_at: Map.get(entry, :requested_at),
      deadline_at: deadline_at(entry),
      questions: unanswered_question_data(entry)
    }
  end

  # cli020 A'2 (ux-live-5): read-only asks for each write and command (F1)
  # and remembers nothing, so its card offers y once and d deny only.
  defp allowed_decisions("read_only", _family, _classification),
    do: [:approve, :deny, :deny_stop]

  defp allowed_decisions(_mode, family, classification),
    do:
      [:approve, :approve_run] ++
        if(family && classification != :dangerous, do: [:always_prefix], else: []) ++
        [:deny, :deny_stop]

  # When the ask's own timer fires. Only an explicitly requested `ask_user`
  # timeout installs one; otherwise (and for the consensus gate) the ask waits
  # with no clock and there is no deadline.
  defp deadline_at(%{timer: timer}) when is_reference(timer) do
    case Process.read_timer(timer) do
      ms when is_integer(ms) -> DateTime.add(DateTime.utc_now(), ms, :millisecond)
      _ -> nil
    end
  end

  defp deadline_at(_), do: nil

  @doc "The question entry of `node_id` when question `index` is still unanswered."
  @spec pending_question_entry(map(), String.t(), non_neg_integer()) ::
          {:ok, map()} | {:error, :stale_question}
  def pending_question_entry(questions, node_id, index) do
    case Map.get(questions, node_id) do
      nil ->
        {:error, :stale_question}

      entry ->
        if Map.has_key?(Map.get(entry, :answers, %{}), index),
          do: {:error, :stale_question},
          else: {:ok, entry}
    end
  end

  @doc "Validates one indexed answer against the asked options."
  @spec validated_answer(list(), term(), term(), term()) ::
          {:ok, map()} | {:error, :invalid_answer}
  def validated_answer(questions, index, indices, custom)
      when is_list(questions) and length(questions) in 1..4 and
             is_integer(index) and index >= 0 and index < length(questions) and
             is_list(indices) and length(indices) <= 12 and
             is_binary(custom) and byte_size(custom) <= 4_000 do
    question = Enum.at(questions, index)
    options = if is_map(question), do: question["options"] || question[:options] || [], else: []

    multi =
      is_map(question) and (question["multi_select"] == true or question[:multi_select] == true)

    if is_list(options) and String.valid?(custom) and
         (indices != [] or String.trim(custom) != "") and
         (multi or length(indices) <= 1) and
         length(indices) == length(Enum.uniq(indices)) and
         Enum.all?(indices, &(is_integer(&1) and &1 >= 0 and &1 < min(length(options), 12))) do
      labels = Enum.map(indices, fn i -> original_option_label(Enum.at(options, i)) end)

      if Enum.all?(labels, &is_binary/1),
        do: {:ok, %{"labels" => labels, "custom" => custom}},
        else: {:error, :invalid_answer}
    else
      {:error, :invalid_answer}
    end
  end

  def validated_answer(_questions, _index, _indices, _custom), do: {:error, :invalid_answer}

  # -- approval fields ---------------------------------------------------------

  # The class the server stored when the approval was raised (spec 66 T4); for
  # an approval raised without one, the command's own class.
  defp classification(%{safety: safety}, _tool, _input)
       when safety in [:safe, :normal, :dangerous],
       do: safety

  defp classification(_approval, "run_command", input),
    do: CommandSafety.classify(Map.get(input, "command"))

  defp classification(_approval, _tool, _input), do: :normal

  defp cwd(_tool, _input, root) when not is_binary(root) or root == "", do: nil

  # The `workdir` may be in the part of the call the node does not store.
  defp cwd("run_command", nil, _root), do: nil

  defp cwd("run_command", input, root) do
    case Map.get(input, "workdir") do
      workdir when is_binary(workdir) and workdir != "" ->
        bound_text(Path.expand(workdir, root), 1_000)

      _none ->
        bound_text(root, 1_000)
    end
  end

  defp cwd(_tool, _input, root), do: bound_text(root, 1_000)

  # Whole: it is one of at most #{@args_bytes} bytes of arguments.
  defp string_arg(input, key) do
    case Map.get(input, key) do
      value when is_binary(value) and value != "" -> redact_text(value)
      _other -> nil
    end
  end

  defp bound_nonempty(value, max) when is_binary(value) and value != "",
    do: bound_text(value, max)

  defp bound_nonempty(_value, _max), do: nil

  # The node input is an 8 KiB JSON prefix, so what decodes is the whole call.
  defp decoded_input(input) when is_binary(input) and byte_size(input) <= @args_bytes do
    case Jason.decode(input) do
      {:ok, map} when is_map(map) -> map
      _other -> nil
    end
  end

  defp decoded_input(_input), do: nil

  # -- question fields ---------------------------------------------------------

  defp original_option_label(%{"label" => label}) when is_binary(label), do: label
  defp original_option_label(%{label: label}) when is_binary(label), do: label
  defp original_option_label(label) when is_binary(label), do: label
  defp original_option_label(_), do: nil

  defp unanswered_question_data(entry) do
    # pass75: the asked count, which stays the same as answers arrive.
    total =
      case Map.get(entry, :questions) do
        questions when is_list(questions) -> length(questions)
        _ -> 0
      end

    entry
    |> Map.get(:questions)
    |> bound_list(4)
    |> Enum.with_index()
    |> Enum.reject(fn {_q, index} -> Map.has_key?(Map.get(entry, :answers, %{}), index) end)
    |> Enum.map(fn {q, index} -> bound_question_data(q, index, total) end)
  end

  # This projection crosses a process boundary. Keep it independent of the
  # runtime maps and reject malformed input instead of reflecting it verbatim.
  defp bound_question_data(question, index, total) when is_map(question) do
    %{
      index: index,
      question: bound_text(question["question"] || question[:question], 4_000),
      options:
        bound_list(question["options"] || question[:options], 12) |> Enum.map(&bound_option/1),
      multiple: question["multi_select"] == true or question[:multi_select] == true,
      header: bound_header(question),
      total: total
    }
  end

  defp bound_question_data(_, index, total),
    do: %{index: index, question: "", options: [], multiple: false, header: nil, total: total}

  # pass75: the question's short chip (`ask_user` stores string keys).
  defp bound_header(%{"header" => h}) when is_binary(h) and h != "", do: bound_text(h, 64)
  defp bound_header(%{header: h}) when is_binary(h) and h != "", do: bound_text(h, 64)
  defp bound_header(_), do: nil

  defp bound_option(option) when is_map(option) do
    %{
      label: bound_text(option["label"] || option[:label], 500),
      description: bound_text(option["description"] || option[:description], 500)
    }
  end

  defp bound_option(option), do: %{label: bound_text(option, 500), description: ""}
  defp bound_list(list, count) when is_list(list), do: Enum.take(list, count)
  defp bound_list(_, _), do: []

  # -- bounding and redaction ----------------------------------------------------

  @doc """
  A call's arguments as JSON, secrets redacted, or nil when that is over
  #{@args_bytes} bytes. Nothing is cut: a value is there whole or not at all.
  """
  @spec args_json(map()) :: String.t() | nil
  def args_json(args) do
    with %{} = shown <- redact_args(args),
         {:ok, json} when byte_size(json) <= @args_bytes <- Jason.encode(shown),
         do: json,
         else: (_ -> nil)
  end

  @doc "The same arguments, whole, with every credential in them written `[REDACTED]`."
  @spec redact_args(term()) :: term()
  def redact_args(map) when is_map(map) and not is_struct(map) do
    shown =
      Map.new(map, fn {key, value} ->
        key = redact_text(to_string(key))
        {key, if(secret?(key, value), do: "[REDACTED]", else: redact_args(value))}
      end)

    # Two names that read the same now would be one, and a value gone unsaid.
    if map_size(shown) == map_size(map), do: shown, else: "[REDACTED]"
  end

  def redact_args(list) when is_list(list), do: Enum.map(list, &redact_args/1)
  def redact_args(text) when is_binary(text), do: redact_text(text)
  def redact_args(value), do: value

  @doc """
  Whether the argument `name` holds a credential that is not shown. The names of
  `MCP.Server.secret_name?/1`, and maps of variables or headers, whose own names
  need not say so. An amount (`max_tokens: 4096`) and an empty value are shown.
  """
  @spec secret?(String.t(), term()) :: boolean()
  def secret?(_name, value) when value in [nil, true, false, "", %{}, []], do: false

  def secret?(name, value) when is_number(value),
    do: name |> String.replace(~r/token/i, "") |> secret_name?()

  def secret?(name, _value), do: secret_name?(name)

  defp secret_name?(name) do
    normalized = name |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "")

    Server.secret_name?(name) or
      Enum.any?(~w(apikey privatekey cookie headers env), &String.contains?(normalized, &1))
  end

  @doc false
  @spec bound_text(term(), pos_integer()) :: String.t()
  def bound_text(value, max) when is_binary(value) do
    # Validate only a bounded prefix; copy it so a multi-MB source is not retained.
    prefix = binary_part(value, 0, min(byte_size(value), max))

    case :unicode.characters_to_binary(prefix) do
      result when is_binary(result) -> result |> redact_text() |> byte_prefix(max)
      {:incomplete, valid, _} -> valid |> redact_text() |> byte_prefix(max)
      {:error, valid, _} -> valid |> redact_text() |> byte_prefix(max)
    end
  end

  def bound_text(_, _), do: ""

  @doc "`text` without the credentials it spells out (a bearer token, a key, `password=…`)."
  @spec redact_text(String.t()) :: String.t()
  def redact_text(text) do
    text
    |> SwarmCode.Domain.LLM.HTTP.redact()
    |> String.replace(
      ~r/((?:api[_-]?key|access[_-]?token|password|secret)\s*[=:]\s*)[^\s,;]+/i,
      "\\1[REDACTED]"
    )
  end

  defp byte_prefix(value, max) when byte_size(value) <= max, do: :binary.copy(value)

  defp byte_prefix(value, max) do
    prefix = binary_part(value, 0, max)
    if String.valid?(prefix), do: :binary.copy(prefix), else: byte_prefix(value, max - 1)
  end
end
