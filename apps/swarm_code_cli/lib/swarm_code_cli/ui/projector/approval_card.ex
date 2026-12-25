defmodule SwarmCodeCLI.UI.Projector.ApprovalCard do
  @moduledoc """
  The approval waiting on the user, drawn where they type (plan D4/D5, ux M1):

      ▐ ! scout-1 wants to run a command                              1 of 2 waiting
      ▐   $ mix test --failed
      ▐   in lib/ · “re-run only what failed”
      ▐   y once   Y this run   A always “mix test”   d deny   D deny & stop   n next

  The keys sit on the row right above the composer and the rest of the card
  grows up into the bottom of main (by at most half of it), so the draft stays
  in view underneath: letters still type there during E's grace. A long body
  (a script, a file change, long arguments) scrolls with PgUp/PgDn through
  `selection["dialog_scroll"]`, the same selection the modal used, so the
  reducer's paging reaches every line. Only a layout with no composer falls
  back to the modal card.

  The card is data here (`layout/2`: rows of `{left, right}` styled segments
  and how many rows it takes from main); `Workspace` paints the rows it grew
  into main and `Composer.edge/2` the keys.
  """
  alias SwarmCodeCLI.UI.{ActionTarget, Layout, SafeText, Width}
  alias SwarmCodeCLI.UI.Projector.{RunRow, Support}
  alias SwarmCodeCLI.UI.Projector.Panel.{Draw, Name}

  # Decisions in the order the keys are read, with the key that makes each.
  # `:always_allow` is the legacy name the service reads as "for this run"
  # (C1), so it says so rather than promising to remember anything.
  @decisions [
    {:approve, "y", "once"},
    {:approve_run, "Y", "this run"},
    {:always_prefix, "A", "always"},
    {:always_allow, "A", "for this run"},
    {:deny, "d", "deny"},
    {:deny_stop, "D", "deny & stop"}
  ]

  @scroll_key "dialog_scroll"
  @one_file ~w(edit_file write_file delete_file)
  @path_keys ~w(path file_path file filename)
  @subjects ~w(command path url query)

  # --- decisions --------------------------------------------------------------------

  @doc """
  The decisions the card offers for `item`: `{decision, key, words, target}`
  for each one the daemon allows and the client can express, in key order.
  A decision already accepted stays off until the interaction moves to a new
  revision.
  """
  def decisions(state, item) do
    allowed = allowed(item)

    accepted? =
      match?(
        {:settled, _, :accepted},
        Map.get(state.mutations, {:interaction, item.id, item.expected_revision})
      )

    @decisions
    |> Enum.filter(fn {decision, _, _} -> decision in allowed end)
    |> Enum.uniq_by(fn {_, key, _} -> key end)
    |> Enum.flat_map(fn {decision, key, words} ->
      target =
        {:intent,
         {:resolve_approval, item.run_id, item.node_id, item.id, item.expected_revision, decision}}

      if not accepted? and not Support.pending?(state, item) and
           match?({:ok, _}, ActionTarget.validate(target)),
         do: [{decision, key, words, target}],
         else: []
    end)
  end

  # The service's closed list when it sends one; an older daemon's empty list
  # falls back to the interaction's permissions.
  defp allowed(item) do
    from_item = Map.get(item, :allowed_decisions)
    from_approval = if is_map(item.approval), do: Map.get(item.approval, :allowed_decisions)

    cond do
      is_list(from_item) and from_item != [] -> from_item
      is_list(from_approval) and from_approval != [] -> from_approval
      true -> item.allowed_actions || []
    end
  end

  # --- facts ------------------------------------------------------------------------

  @doc """
  What the approval would do, where and why, from the daemon's facts and the
  arguments. `text` is the call as the service wrote it out, for one too long to
  send its arguments: the command or the file first, then the rest, with a line
  `⋯ N bytes not shown ⋯` where it leaves something out. A short call has its
  `arguments`, whole, and no `text`.
  """
  def facts(item) do
    approval = item.approval || %{}
    preview = Map.get(approval, :arguments_preview) || ""
    arguments = decode(preview)
    tool = Map.get(approval, :tool) || ""
    text = text(approval)

    # An older service cut the arguments themselves: what is there of them is
    # shown as it is.
    command =
      first_present([
        Map.get(approval, :command),
        string(arguments["command"]),
        string(arguments["cmd"]),
        if(tool == "run_command" and arguments == %{} and preview != "{}", do: preview)
      ])

    path =
      first_present([
        if(text && tool in @one_file, do: text |> call_lines(tool) |> hd())
        | Enum.map(@path_keys, &string(arguments[&1]))
      ])

    %{
      tool: tool,
      permission: Map.get(approval, :permission),
      command: command,
      path: path,
      arguments: arguments,
      text: text,
      preview: preview,
      subject: command || path || compact(preview),
      # A server runs its tools where it likes; its `workdir` is one more argument.
      cwd:
        if(not server?(tool),
          do: first_present([Map.get(approval, :cwd), string(arguments["workdir"])])
        ),
      # The arguments have all of it.
      reason: first_present([string(arguments["justification"]), Map.get(approval, :reason)]),
      family: first_present([Map.get(approval, :command_family)]),
      classification: Map.get(approval, :classification),
      agent: first_present([Map.get(approval, :agent_name)]),
      # cli020 E14: the mode the ask was raised in (§8.2, stored at request
      # time by the engine; nil from an older daemon).
      read_only?: Map.get(approval, :approval_mode) in ["read_only", :read_only]
    }
  end

  # Arguments are a JSON object, whole or cut by an older service; the service's
  # own text never starts like one.
  defp text(approval) do
    preview = Map.get(approval, :arguments_preview) || ""
    start = String.trim_leading(preview)

    if start != "" and not String.starts_with?(start, "{") and
         first_present([Map.get(approval, :command)]) == nil,
       do: preview
  end

  defp server?(tool), do: String.starts_with?(tool, "mcp__")

  # A text that starts like JSON has the tool's name on a line before it.
  defp call_lines(text, tool) do
    with [^tool, rest] <- String.split(text, "\n", parts: 2),
         "{" <> _ <- String.trim_leading(rest) do
      lines(rest)
    else
      _ -> lines(text)
    end
  end

  defp decode(preview) do
    case Jason.decode(preview) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp string(value) when is_binary(value), do: value
  defp string(_), do: nil

  defp compact(text), do: text |> String.replace(~r/\s+/, " ") |> String.trim()

  defp first_present(values), do: Enum.find(values, &(is_binary(&1) and String.trim(&1) != ""))

  # pass75 interview: a question names its asking agent on `question.agent_id`
  # (an approval on `approval.agent_id`).
  defp asker(%{kind: :question, question: %{agent_id: id}}) when is_binary(id), do: id
  defp asker(%{approval: %{} = approval}), do: Map.get(approval, :agent_id)
  defp asker(_item), do: nil

  @doc "\"scout-1 wants to run a command\": the asking agent by name, else the plainest true thing."
  def title(item, state) do
    case facts(item) do
      %{read_only?: true, tool: tool} when tool != "" -> "Ask · " <> tool
      facts -> who(item, state) <> " wants to " <> verb(facts)
    end
  end

  @doc """
  Who asks, by the one name the panel, the band and the overlay use
  (`Panel.Name`, pass73 T10): the approval's own agent, else the agent of
  the waiting op, else the plainest true thing.
  """
  def who(item, state) do
    approval = item.approval || %{}
    agent_id = asker(item)
    fallback = first_present([Map.get(approval, :agent_name)])

    Name.for_node(state, item.run_id, agent_id, fallback) ||
      Name.for_node(state, item.run_id, item.node_id) ||
      agent_of_node(state, item) || default_speaker(state, item)
  end

  defp default_speaker(state, item) do
    case Map.get(state.read_model.runs, item.run_id) do
      %{kind: :chat} -> "The assistant"
      _ -> "An agent"
    end
  end

  # An approval sits on the op node; its agent is the transcript item's.
  defp agent_of_node(state, item) do
    state.read_model.transcript
    |> Map.values()
    |> Enum.find(&(&1.node_id == item.node_id))
    |> case do
      %{agent_id: id} when is_binary(id) ->
        case Map.get(state.read_model.agents, id) do
          %{} = agent -> Name.of(state, agent)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @doc "What the tool would do, in words: \"run a command\", \"change a file\"."
  def verb(%{tool: "run_command"}), do: "run a command"

  def verb(%{tool: tool}) when tool in ["edit_file", "write_file", "edit_files"],
    do: "change a file"

  def verb(%{tool: "delete_file"}), do: "delete a file"

  # pass73 G1 (QA Q1-07): "run the workflow /format-check", not "run
  # workflow run".
  def verb(%{tool: "workflow_run", arguments: arguments} = facts) do
    case {string(arguments["name"]), Map.get(facts, :text)} do
      {name, _} when is_binary(name) and name != "" -> "run the workflow /" <> String.trim(name)
      {_, "name: " <> rest} -> "run the workflow /" <> (rest |> lines() |> hd())
      {_, text} when is_binary(text) -> "run a workflow"
      _ -> "run a one-off workflow"
    end
  end

  def verb(%{tool: tool, permission: :execute}) when tool != "", do: "run " <> words(tool)
  def verb(%{tool: tool}) when tool != "", do: "use " <> words(tool)
  def verb(_), do: "do something that needs your permission"

  defp words(tool), do: String.replace(tool, "_", " ")

  # --- the body -----------------------------------------------------------------------

  @doc """
  The call in lines of text, as the card shows it before wrapping: all of it, or
  with a line that says how much is left out. For the surfaces that quote a request;
  one that does not say in which folder it runs passes `folder?: true`.
  """
  def call_text(item, opts \\ []) do
    facts = facts(item)
    folder = if opts[:folder?] && facts.cwd not in [nil, "."], do: [folder_line(facts)], else: []
    Enum.map_join(body(facts) ++ folder, "\n", &elem(&1, 0))
  end

  @doc "How long the whole call is when the card leaves some of it out, in words, else nil."
  def size_words(%{approval: %{arguments_detail_ref: %{total_bytes: total}}}), do: bytes(total)
  def size_words(_item), do: nil

  # The source lines the card shows about the call, before wrapping, each with
  # its kind: the command (shell-coloured on the code surface), the file and
  # the change as a small diff, or the arguments one per line. Whatever else the
  # call says comes after it: an argument that is not drawn is one the user does
  # not know of.
  defp body(facts) do
    cond do
      facts.text ->
        text_lines(facts)

      facts.arguments == %{} and facts.command == nil and facts.preview not in ["", "{}"] ->
        [{compact(facts.preview), :plain}]

      # What a server does with an argument nobody here knows: each has its name, what
      # says most about the call first, as in the engine's text.
      server?(facts.tool) ->
        {subjects, rest} = Map.split(facts.arguments, @subjects)

        subjects =
          Enum.sort_by(subjects, fn {key, _} -> Enum.find_index(@subjects, &(&1 == key)) end)

        Enum.flat_map(subjects, fn {key, value} -> argument_lines(key, value, facts) end) ++
          others(rest, facts)

      # Which workflow comes first. `continue` is how the agent hears back and not
      # the user's decision; what is left (its args, a one-off's source and budget)
      # is.
      # pass73 G2 (QA Q2-04): nor are empty args, which read "args: {}".
      facts.tool == "workflow_run" ->
        {name, rest} =
          facts.arguments
          |> Map.delete("continue")
          |> Map.reject(fn {_key, value} -> value in [%{}, [], nil, ""] end)
          |> Map.split(["name"])

        others(name, facts) ++ others(rest, facts)

      facts.command ->
        command =
          facts.command
          |> String.trim_trailing()
          |> lines()
          |> Enum.map(&{&1, :command})

        # Where it runs and why have their own rows on the card.
        command ++
          (facts.arguments
           |> without("command", facts.command)
           |> without("cmd", facts.command)
           |> without("workdir", facts.cwd)
           |> without("justification", facts.reason)
           |> others(facts))

      facts.path ->
        key = Enum.find(@path_keys, &(facts.arguments[&1] == facts.path))
        {edits, rest} = edits(Map.delete(facts.arguments, key))

        [{one_line(facts.path), :path}] ++
          Enum.flat_map(edits, &edit(&1, facts)) ++ others(rest, facts)

      true ->
        others(facts.arguments, facts)
    end
  end

  # The service's text: the command and then the reason, or a first line that names
  # the file or the tool. Its line about a cut is no part of the call.
  defp text_lines(facts) do
    [first | rest] = call_lines(facts.text, facts.tool)

    {command, others} =
      if facts.tool == "run_command",
        do: Enum.split_while(rest, &(not String.starts_with?(&1, "— "))),
        else: {[], rest}

    [{first, if(facts.tool == "run_command", do: :command, else: :path)}] ++
      Enum.map(command, &{&1, text_kind(&1, :command)}) ++
      Enum.map(others, &{&1, text_kind(&1, :plain)})
  end

  defp text_kind("⋯ " <> _, _kind), do: :omitted
  defp text_kind(_line, kind), do: kind

  defp lines(text), do: String.split(text, ["\r\n", "\n"])

  # `arguments` without `key` when its value is drawn elsewhere, as it is there.
  defp without(arguments, key, value),
    do: if(arguments[key] == value, do: Map.delete(arguments, key), else: arguments)

  defp one_line(text), do: if(text =~ ~r/[\r\n]/, do: Jason.encode!(text), else: text)

  # The edits of one call, and the arguments that belong to none of them.
  defp edits(%{"edits" => [_ | _] = edits} = arguments) do
    if Enum.all?(edits, &is_map/1),
      do: {edits, Map.delete(arguments, "edits")},
      else: {[], arguments}
  end

  defp edits(arguments), do: {[arguments], %{}}

  # One edit: its old and its new text as a small diff (`List.myers_difference/2`
  # in a read-only ask, as `UI.UnifiedDiff` only reads git's text; the first lines
  # of the content for `write_file`), then what else it says.
  defp edit(edit, facts) do
    old = Enum.find(~w(old_string old), &is_binary(edit[&1]))
    new = Enum.find(~w(new_string new content), &is_binary(edit[&1]))
    rest = Map.drop(edit, [old, new])

    change =
      cond do
        not facts.read_only? ->
          marked(edit[old], "- ", :del) ++ marked(edit[new], "+ ", :add)

        facts.tool == "write_file" and old == nil ->
          Enum.map(lines(edit[new] || ""), &{&1, :plain})

        true ->
          line_diff(edit[old] || "", edit[new] || "")
      end

    # An empty text has no line of its own, and it can empty the file.
    if Enum.all?([edit[old], edit[new]], &(&1 in [nil, ""])),
      do: others(edit, facts),
      else: change ++ others(rest, facts)
  end

  defp line_diff(old, new) do
    split = fn
      "" -> []
      text -> lines(text)
    end

    split.(old)
    |> List.myers_difference(split.(new))
    |> Enum.flat_map(fn
      {:eq, lines} -> Enum.map(lines, &{"  " <> &1, :plain})
      {:del, lines} -> Enum.map(lines, &{"- " <> &1, :del})
      {:ins, lines} -> Enum.map(lines, &{"+ " <> &1, :add})
    end)
  end

  defp marked(nil, _mark, _kind), do: []
  defp marked(text, mark, kind), do: text |> lines() |> Enum.map(&{mark <> &1, kind})

  # Arguments one per line, each with its name.
  defp others(arguments, facts) do
    arguments
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {key, value} -> argument_lines(name(key), value, facts) end)
  end

  # `a: b` as a name would read as the name `a` with a value.
  defp name(key), do: if(key =~ ~r/\A[\w.-]+\z/, do: key, else: Jason.encode!(key))

  defp argument_lines(name, value, facts) when is_binary(value) do
    case lines(value) do
      [""] ->
        [{name <> ~s(: ""), :plain}]

      # A server is sent the text "false" or the value false: not the same call.
      [one] ->
        [{name <> ": " <> if(quoted?(one, facts), do: Jason.encode!(one), else: one), :plain}]

      many ->
        [{name <> ":", :plain} | Enum.map(many, &{"  " <> &1, :plain})]
    end
  end

  defp argument_lines(name, value, _facts), do: [{name <> ": " <> Jason.encode!(value), :plain}]

  defp quoted?(text, %{tool: "mcp__" <> _}), do: match?({:ok, _value}, Jason.decode(text))
  defp quoted?(_text, _facts), do: false

  # The card redraws on every frame, so a body past a few KiB keeps its start
  # and its end and says, in the card, how much of the middle it leaves out.
  # What the service sends is under the budget, even as a diff of empty lines.
  @head_bytes 12_288
  @tail_bytes 4_096

  defp bounded(lines) do
    size = Enum.reduce(lines, 0, fn {line, _}, sum -> sum + byte_size(line) + 1 end)

    if size <= @head_bytes + @tail_bytes do
      lines
    else
      head = take_lines(lines, @head_bytes, :head)
      tail = lines |> Enum.reverse() |> take_lines(@tail_bytes, :tail) |> Enum.reverse()
      kept = Enum.reduce(head ++ tail, 0, fn {line, _}, sum -> sum + byte_size(line) + 1 end)
      head ++ [{"… #{bytes(size - kept)} more", :omitted}] ++ tail
    end
  end

  defp take_lines(lines, budget, side) do
    {kept, _} =
      Enum.reduce_while(lines, {[], budget}, fn {line, kind}, {acc, left} ->
        cond do
          left <= 0 ->
            {:halt, {acc, left}}

          byte_size(line) + 1 <= left ->
            {:cont, {[{line, kind} | acc], left - byte_size(line) - 1}}

          true ->
            {:halt, {[{cut(line, left, side), kind} | acc], 0}}
        end
      end)

    Enum.reverse(kept)
  end

  # At most `bytes` of `line` from its start or its end, on a grapheme boundary.
  defp cut(line, bytes, :head) do
    line |> String.graphemes() |> take_bytes(bytes) |> Enum.join()
  end

  defp cut(line, bytes, :tail) do
    line
    |> String.graphemes()
    |> Enum.reverse()
    |> take_bytes(bytes)
    |> Enum.reverse()
    |> Enum.join()
  end

  defp take_bytes(graphemes, bytes) do
    graphemes
    |> Enum.reduce_while({[], 0}, fn g, {acc, used} ->
      if used + byte_size(g) <= bytes,
        do: {:cont, {[g | acc], used + byte_size(g)}},
        else: {:halt, {acc, used}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp bytes(n) when n >= 1_024, do: "#{Float.round(n / 1_024, 1)} KB"
  defp bytes(n), do: "#{n} bytes"

  # --- wrapping ----------------------------------------------------------------------

  # The body as display lines `{prefix, text, kind}` for `room` cells. A
  # command is a shell prompt: `$ ` before its first line, its other lines
  # under the command, and a line too long for the card breaks between shell
  # words (a quoted string stays whole when it fits) and goes on four cells in.
  defp display_lines(lines, room, policy) do
    lines
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {{line, :command}, index} ->
        prefix = if index == 0, do: "$ ", else: "  "

        line
        |> shell_wrap(max(1, room - 2), max(1, room - 4), policy)
        |> Enum.with_index()
        |> Enum.map(fn {piece, i} -> {if(i == 0, do: prefix, else: "    "), piece, :command} end)

      {{"", kind}, _index} ->
        [{"", "", kind}]

      {{line, kind}, _index} ->
        line |> Width.wrap(max(1, room), policy) |> Enum.map(&{"", &1, kind})
    end)
  end

  @doc """
  `line` in rows of at most `first` cells, then `rest` cells, broken between
  shell words: at blanks outside quotes, and a word longer than a row is cut
  by cells. A quote left open at the end of the line (a `python3 -c "` that
  continues on the next line) does not hold the rest of the line together.
  """
  def shell_wrap(line, first, rest, policy) do
    words = shell_words(line)

    {rows, current} =
      Enum.reduce(words, {[], ""}, fn word, {rows, current} ->
        room = if rows == [], do: first, else: rest
        candidate = current <> word

        cond do
          Width.cells(candidate, policy) <= room ->
            {rows, candidate}

          String.trim(current) == "" ->
            hard(rows, candidate, room, rest, policy)

          true ->
            rows = [String.trim_trailing(current) | rows]
            word = String.trim_leading(word)

            if Width.cells(word, policy) <= rest,
              do: {rows, word},
              else: hard(rows, word, rest, rest, policy)
        end
      end)

    rows = if current == "" and rows != [], do: rows, else: [current | rows]
    Enum.reverse(rows)
  end

  # A word wider than its row, cut by cells; the last piece stays open.
  defp hard(rows, text, room, rest, policy) do
    {head, tail, _} = Width.take_cells(text, max(1, room), policy)

    {head, tail} =
      if head == "" do
        case String.next_grapheme(text) do
          {g, rest_text} -> {g, rest_text}
          nil -> {"", ""}
        end
      else
        {head, tail}
      end

    if tail == "" do
      {rows, head}
    else
      hard([head | rows], tail, rest, rest, policy)
    end
  end

  # The line cut before each blank that is outside quotes; each word keeps
  # its leading blanks, so the words join back to the line. A quote with no
  # partner later on the line (a `python3 -c "` whose script follows on the
  # next lines) is an ordinary character.
  defp shell_words(line), do: split_words(String.graphemes(line), "", [])

  defp split_words([], current, words),
    do: Enum.reverse(if current == "", do: words, else: [current | words])

  defp split_words([g | rest], current, words) when g in [" ", "\t"] do
    if String.trim(current) == "",
      do: split_words(rest, current <> g, words),
      else: split_words(rest, g, [current | words])
  end

  defp split_words([g | rest], current, words) when g in ["\"", "'"] do
    case Enum.find_index(rest, &(&1 == g)) do
      nil ->
        split_words(rest, current <> g, words)

      i ->
        {quoted, after_quote} = Enum.split(rest, i + 1)
        split_words(after_quote, current <> g <> Enum.join(quoted), words)
    end
  end

  defp split_words([g | rest], current, words), do: split_words(rest, current <> g, words)

  # --- layout -------------------------------------------------------------------------

  @command_rows 6
  # A read-only ask: the file, and about a dozen lines of the change.
  @ask_rows 13

  @doc """
  The card for the approval waiting in the composer slot, at `width` cells
  of main, or nil when there is none or no composer. pass73 T7 (the owner:
  "super ugly"): a framed card in the D2 language,

      ╭─ ! angular-plan wants to run a command ─────────────── dangerous ─╮
      │  “check the plan payload's shape before the angular client changes” │
      │                                                                      │
      │   $ cd apps/ailogic_web && curl -s http://localhost:4000/api/plans…  │
      │       | python3 -c "                                                 │
      │     import json,sys                                                  │
      │  … 5 more lines · Enter shows all                                    │
      │                                                                      │
      │   y  once    Y  this run    A  always “curl”    d  deny    D  deny …  │
      ╰─ in the project · read-only asks ───────────────── 1 of 2 · n next ─╯

  a header with the glyph, the agent, the verb and the risk word in its
  colour; the reason on its own line; the command in a code block wrapped
  between shell words, at most six lines until Enter shows all (K's
  `selection["approval_all"]`, paged with PgUp/PgDn in either form); of a call
  the service sent only a part of, as many as there is room for, until Enter
  opens the whole call; the
  decisions as key chips with even spacing; and one blank row under it, so
  the card never touches the composer. Every row of it is drawn in main:

    * `rows` — `{left, right}` segment lists, top to bottom; the first
      `growth` rows (the card and the blank row) are drawn at the bottom of
      main, the last one is the composer's edge row (a hairline);
    * `growth` — rows the card takes from the bottom of main;
    * `window` — `{first, shown, total}` command lines, for paging;
    * `edge: :composer` — the edge row belongs to the composer.
  """
  def layout(state, width) do
    layout = Layout.for_state(state)

    with %{} <- Map.get(layout.rects, :composer),
         [item | rest] <- waiting(state) do
      build(item, rest, state, width, layout.rects.main.height)
    else
      _ -> nil
    end
  end

  @doc "Whether the card shows every line of `item` (Enter on the card, K's `approval_all`)."
  def expanded?(state, item), do: Map.get(state.selection, "approval_all") == item.id

  @doc """
  How many command lines the open card leaves out (0 when it shows them
  all), so a hint can say "Enter shows all" only when that is true.
  """
  def hidden_lines(state, width) do
    case layout(state, width) do
      %{window: {_first, shown, total}} -> max(0, total - shown)
      nil -> 0
    end
  end

  defp waiting(state), do: SwarmCodeCLI.UI.Projector.Composer.waiting_approvals(state)

  # The reason has rows of its own, up to three. One that is longer, or for which
  # the rows are missing, is there with its start, and with the call's own lines
  # whole, where all of them can be read.
  @reason_rows 3

  defp build(item, rest, state, width, main_rows, reason_below? \\ false) do
    policy = state.capabilities.ambiguous_width
    facts = facts(item)
    frame = frame(state)

    # Two cells of margin on the left, one on the right; inside the frame a
    # blank each side, and the code block pads its text by one more.
    card = max(12, width - 3)
    inner = card - 4
    room = max(1, inner - 2)

    limits = %{SafeText.Limits.content() | ambiguous_width: policy}

    lines =
      item
      |> untitled(facts, card, state)
      |> body()
      |> Kernel.++(elsewhere(facts, reason_below?, inner, policy))
      |> bounded()
      |> Enum.map(fn {line, kind} ->
        {line |> SwarmCodeCLI.UI.Projector.Density.external(limits) |> SafeText.value(), kind}
      end)
      |> display_lines(room, policy)

    total = length(lines)
    whole? = size_words(item) != nil
    expanded? = expanded?(state, item) and not whole?
    keys = key_rows(keys(item, facts, state), inner - 1, state)
    reason = reason_text(facts, state)
    wrapped = Draw.wrap(reason, max(1, inner - 1), @reason_rows + 1, state)
    reason = if reason_below?, do: [reason], else: wrapped

    # Rows the card may take from main: most of it, never all of it.
    budget = max(6, div(main_rows * 2, 3))
    fixed = 1 + length(keys) + 1 + length(reason)

    limit =
      cond do
        expanded? -> total
        whole? or (facts.read_only? and facts.path != nil) -> min(total, @ask_rows)
        true -> min(total, @command_rows)
      end

    {spacer?, gaps?, reason?, shown} = fit(fixed, limit, total, budget, whole?)

    fits? =
      reason? and length(reason) <= @reason_rows and (length(reason) == 1 or shown == limit)

    {lines, total} = if whole?, do: {ends(lines, shown), shown}, else: {lines, total}

    if facts.reason && not reason_below? && not fits?,
      do: build(item, rest, state, width, main_rows, true),
      else:
        rows(item, rest, facts, state, width, %{
          card: card,
          frame: frame,
          lines: lines,
          keys: keys,
          reason: if(reason?, do: reason, else: []),
          gaps?: gaps?,
          spacer?: spacer?,
          expanded?: expanded?,
          shown: shown,
          total: total
        })
  end

  # Of a call that can be opened whole the card shows how it begins and how it
  # ends, in the rows there are. A long reason cannot take the rows the end of the
  # command is in.
  defp ends(lines, shown) do
    {command, others} =
      Enum.split_while(lines, fn {_, _, kind} -> kind in [:command, :omitted] end)

    rows = if command == [], do: shown, else: min(length(others), div(shown, 4))
    middle_out(command, shown - rows) ++ middle_out(others, rows)
  end

  defp middle_out(lines, rows) when length(lines) <= rows, do: lines
  defp middle_out(lines, rows) when rows < 2, do: Enum.take(lines, rows)

  defp middle_out(lines, rows) do
    tail = div(rows - 1, 2)
    middle = {"", "⋯ the middle is not shown here ⋯", :omitted}
    Enum.take(lines, rows - 1 - tail) ++ [middle] ++ Enum.take(lines, -tail)
  end

  # The facts without the workflow's name when the card's first row has all of it.
  defp untitled(item, %{tool: "workflow_run", arguments: %{"name" => name}} = facts, card, state)
       when is_binary(name) do
    {title, room} = heading(item, facts, card, state)

    if not facts.read_only? and name == String.trim(name) and not (name =~ ~r/[\r\n]/) and
         segments_cells(title, state.capabilities.ambiguous_width) <= room,
       do: %{facts | arguments: Map.delete(facts.arguments, "name")},
       else: facts
  end

  defp untitled(_item, facts, _card, _state), do: facts

  # What the card's own rows may not have room for.
  defp elsewhere(facts, reason_below?, inner, policy) do
    where = facts.cwd && facts.arguments["workdir"] && where_words(facts)

    if(reason_below?, do: [{"— " <> compact(facts.reason), :plain}], else: []) ++
      if(where && Width.cells(where, policy) > div(inner, 3),
        do: [folder_line(facts)],
        else: []
      )
  end

  defp folder_line(facts), do: {"workdir: " <> one_line(facts.cwd), :plain}

  defp rows(item, rest, facts, state, width, drawn) do
    %{card: card, frame: frame, shown: shown, total: total, expanded?: expanded?} = drawn
    first = scroll(state, item, total, shown)
    more = more_words(first, shown, total, expanded?, item, state)
    visible = drawn.lines |> Enum.drop(first) |> Enum.take(shown)

    gap = if drawn.gaps?, do: [blank_row(frame, card, state)], else: []

    # A call with nothing to show (a saved workflow without args) keeps one
    # gap between the header and the keys, not two.
    code =
      case Enum.map(visible, &code_row(&1, frame, card, state)) ++
             if(more, do: [text_row(more, :text_faint, frame, card, state)], else: []) do
        [] -> []
        code -> code ++ gap
      end

    # A blank row above the card, when there is room, keeps the transcript
    # off its top border; the one under it is never given up.
    rows =
      if(drawn.spacer?, do: [separator()], else: []) ++
        [top_row(item, facts, frame, card, state)] ++
        Enum.map(drawn.reason, &text_row(&1, :text_muted, frame, card, state)) ++
        gap ++
        code ++
        Enum.map(drawn.keys, &keys_row(&1, frame, card, state)) ++
        [bottom_row(item, rest, facts, frame, card, state), separator()]

    growth = length(rows)

    %{
      item: item,
      rows: rows ++ [edge_row(state, width)],
      growth: growth,
      window: {first, shown, total},
      edge: :composer
    }
  end

  # What fits `budget` rows, as `{spacer?, gaps?, reason?, shown}`: the
  # blank row above the card goes first, then the gaps inside it, then
  # command lines down to one (with its "more" line), then the reason. A call to
  # open whole has that line however much of it the card shows.
  defp fit(fixed, limit, total, budget, whole?) do
    more = fn shown -> if whole? or shown < total, do: 1, else: 0 end
    need = fn spacer, gaps, shown -> fixed + spacer + gaps + 1 + shown + more.(shown) end

    cond do
      need.(1, 2, limit) <= budget -> {true, true, true, limit}
      need.(0, 2, limit) <= budget -> {false, true, true, limit}
      need.(0, 0, limit) <= budget -> {false, false, true, limit}
      (shown = budget - fixed - 2) >= 1 -> {false, false, true, min(shown, limit)}
      true -> {false, false, false, max(1, min(limit, budget - fixed - 1))}
    end
  end

  # The command's first visible line: the page the user scrolled to while
  # the card is the open layer, else the top.
  defp scroll(state, item, total, shown) do
    first =
      case state.layers do
        [{:approval, id} | _] when id == item.id ->
          case Map.get(state.selection, @scroll_key, 0) do
            n when is_integer(n) -> n
            _ -> 0
          end

        _ ->
          0
      end

    first |> min(max(0, total - shown)) |> max(0)
  end

  # What is not on the card, and what Enter does about it now.
  defp more_words(first, shown, total, expanded?, item, state) do
    size = size_words(item)
    typing? = String.trim(SwarmCodeCLI.UI.Keymap.draft_text(state)) != ""

    hidden =
      cond do
        shown >= total ->
          nil

        first == 0 and not expanded? ->
          n = total - shown
          "#{ellipsis(state)} #{n} more #{if n == 1, do: "line", else: "lines"}"

        true ->
          dash = if state.capabilities.ascii?, do: "-", else: "–"
          "lines #{first + 1}#{dash}#{first + shown} of #{total} · PgUp PgDn"
      end

    enter =
      cond do
        SwarmCodeCLI.UI.Keymap.whole_call(state, item.id) ->
          "Enter opens the whole call · " <> size

        size ->
          "the whole call is " <> size

        # Enter sends a message that is being typed.
        hidden == nil or expanded? or typing? ->
          nil

        true ->
          "Enter shows all"
      end

    case Enum.reject([hidden, enter], &is_nil/1) do
      [] -> nil
      words -> Enum.join(words, " · ")
    end
  end

  # --- rows ---------------------------------------------------------------------------

  @doc "The dialog frame glyphs for the terminal's capabilities (pass75: shared with the interview note)."
  def frame(%{capabilities: %{ascii?: true}}),
    do: %{tl: "+", tr: "+", bl: "+", br: "+", h: "-", v: "|"}

  def frame(state) do
    if Width.cells("╭", state.capabilities.ambiguous_width) == 1,
      do: %{tl: "╭", tr: "╮", bl: "╰", br: "╯", h: "─", v: "│"},
      else: %{tl: "⎡", tr: "⎤", bl: "⎣", br: "⎦", h: "⎯", v: "⎜"}
  end

  # `╭─ ! angular-plan wants to run a command ───── dangerous ─╮`
  defp top_row(item, facts, frame, card, state) do
    policy = state.capabilities.ambiguous_width
    border = tint(:warning, state)
    risk = risk(facts, state)
    {title, room} = heading(item, facts, card, state)
    title = clip(title, room, state)
    fill = max(1, card - 3 - segments_cells(title, policy) - 1 - risk_tail(risk, policy))

    left =
      [{margin(), plain(state)}, {frame.tl <> frame.h <> " ", border}] ++
        title ++
        [{" " <> String.duplicate(frame.h, fill), border}] ++
        if(risk == [],
          do: [{frame.tr, border}],
          else: [{" ", border}] ++ risk ++ [{" " <> frame.h <> frame.tr, border}]
        )

    {pad(left, card + 2, state), []}
  end

  # The title of the first row, whole, and the cells there are for it. The row is
  # `╭─ ` title ` ─…─` then ` risk ─╮` or `╮`; the title gives way (from its end)
  # before the risk word does, and the rule keeps one cell.
  defp heading(item, facts, card, state) do
    mark = SafeText.value(Support.glyph(:waiting, state))

    # cli020 E14: a read-only ask names the tool it would run.
    words =
      if facts.read_only? and facts.tool != "",
        do: [{"Ask · " <> facts.tool, tint(:text_primary, state, [:bold])}],
        else: [
          {who(item, state), tint(name_role(item, state), state, [:bold])},
          {" wants to " <> verb(facts), tint(:text_primary, state, [:bold])}
        ]

    tail = facts |> risk(state) |> risk_tail(state.capabilities.ambiguous_width)

    {[{mark <> " ", tint(:warning, state, [:bold])} | words], max(1, card - 3 - 1 - 1 - tail)}
  end

  defp risk_tail([], _policy), do: 1
  defp risk_tail(risk, policy), do: segments_cells(risk, policy) + 4

  # The risk word in its colour, as a chip: "dangerous" in red, "read-only"
  # in green; nothing for an ordinary call.
  defp risk(%{classification: :dangerous}, state), do: [{" dangerous ", chip(:chip_err, state)}]
  defp risk(%{classification: :safe}, state), do: [{" read-only ", chip(:chip_ok, state)}]
  defp risk(_facts, _state), do: []

  defp text_row(text, role, frame, card, state) do
    policy = state.capabilities.ambiguous_width
    border = tint(:warning, state)
    inner = card - 4
    text = if Width.cells(text, policy) > inner - 1, do: elide(text, inner - 1, state), else: text

    left = [
      {margin(), plain(state)},
      {frame.v <> "  ", border},
      {text, tint(role, state)}
    ]

    {close(left, frame, card, state), []}
  end

  defp blank_row(frame, card, state) do
    border = tint(:warning, state)
    {close([{margin(), plain(state)}, {frame.v, border}], frame, card, state), []}
  end

  # A command line on the code block's surface: the prompt faint, the shell
  # coloured by `Syntax`, the command's first word bold.
  defp code_row({prefix, text, kind}, frame, card, state) do
    policy = state.capabilities.ambiguous_width
    border = tint(:warning, state)
    inner = card - 4
    surface = surface(state)

    body =
      case kind do
        :command -> shell_segments(prefix, text, state)
        :path -> [{text, tint(:text_primary, state, [:bold])}]
        :add -> [{text, tint(:success, state)}]
        :del -> [{text, tint(:error, state)}]
        :omitted -> [{dots(text, state), tint(:text_faint, state)}]
        _ -> [{text, tint(:text_muted, state)}]
      end
      |> clip(inner - 2, state)
      |> Enum.map(fn {t, style} -> {t, %{style | background: surface}} end)

    used = segments_cells(body, policy)

    left =
      [
        {margin(), plain(state)},
        {frame.v <> " ", border},
        {" ", %{plain(state) | background: surface}}
      ] ++
        body ++
        [{String.duplicate(" ", max(0, inner - 1 - used)), %{plain(state) | background: surface}}]

    {close(left, frame, card, state), []}
  end

  @syntax %{
    keyword: :agent_lane_2,
    string: :agent_lane_1,
    number: :agent_lane_3,
    atom: :agent_lane_3,
    type: :agent_lane_5,
    function: :text_primary,
    variable: :agent_lane_4,
    comment: :text_faint,
    punct: :text_muted,
    plain: :text_primary
  }

  defp shell_segments(prefix, text, state) do
    prompt = if prefix == "", do: [], else: [{prefix, tint(:text_faint, state)}]

    tokens =
      case SwarmCodeCLI.UI.Projector.Syntax.line(text, :shell) do
        [] -> if text == "", do: [], else: [{text, :plain}]
        tokens -> tokens
      end

    # The program the line runs reads first: its first word in bold.
    {segments, _} =
      Enum.map_reduce(tokens, prefix == "$ ", fn {piece, kind}, lead? ->
        role = Map.get(@syntax, kind, :text_primary)
        word? = lead? and String.trim(piece) != ""
        mods = if word? and kind in [:plain, :keyword, :function], do: [:bold], else: []
        {{piece, tint(role, state, mods)}, lead? and not word?}
      end)

    prompt ++ segments
  end

  defp keys_row(chips, frame, card, state) do
    border = tint(:warning, state)
    left = [{margin(), plain(state)}, {frame.v <> "  ", border}] ++ chips
    {close(left, frame, card, state), []}
  end

  # `╰─ in the project · read-only asks ──────── 1 of 2 waiting · n next ─╯`
  defp bottom_row(item, rest, facts, frame, card, state) do
    policy = state.capabilities.ambiguous_width
    border = tint(:warning, state)
    faint = tint(:text_faint, state)
    dot = {" · ", tint(:text_ghost, state)}

    info =
      [where_words(facts), policy_words(facts, state)]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&{&1, faint})
      |> Enum.intersperse(dot)

    # pass73 G1 (QA Q1-04): one count everywhere: every request waiting on
    # the user, as the status row and the band count them and as `n` walks
    # them, the ones set aside with Esc included.
    total = max(length(rest) + 1, SwarmCodeCLI.UI.Projector.Status.waiting_count(state))

    # pass73 G2 (QA Q2-06): this card's place in the walk `n` takes (the
    # tab row's order), not always "1 of N".
    place =
      state
      |> SwarmCodeCLI.UI.Keymap.Special.waiting_ids()
      |> Enum.find_index(&(&1 == item.id))

    counted =
      if place,
        do: "#{min(place + 1, total)} of #{total} waiting",
        else: "#{total} waiting"

    next =
      if total <= 1,
        do: [],
        else: [
          {counted, tint(:warning, state)},
          dot,
          {"n", tint(:text_primary, state, [:bold])},
          {" next", tint(:text_muted, state)}
        ]

    # `╰─` then ` info ` then the rule, then ` next ─╯` or `╯`.
    tail = if next == [], do: 1, else: segments_cells(next, policy) + 4
    info = if info == [], do: [], else: clip(info, max(0, card - 5 - tail), state)

    head =
      if info == [],
        do: [{margin(), plain(state)}, {frame.bl <> frame.h, border}],
        else:
          [{margin(), plain(state)}, {frame.bl <> frame.h <> " ", border}] ++
            info ++ [{" ", border}]

    fill = max(1, card - (segments_cells(head, policy) - 2) - tail)

    left =
      head ++
        [{String.duplicate(frame.h, fill), border}] ++
        if(next == [],
          do: [{frame.br, border}],
          else: [{" ", border}] ++ next ++ [{" " <> frame.h <> frame.br, border}]
        )

    {pad(left, card + 2, state), []}
  end

  defp separator, do: {[], []}

  # The composer's own row under the card: its hairline, as when no card is
  # up (drawn by `Composer.edge/2`, which owner V2 lets fall through to its
  # hairline for `edge: :composer`).
  defp edge_row(state, width) do
    hairline =
      SwarmCodeCLI.UI.Projector.Markdown.hairline(%{
        ascii?: state.capabilities.ascii?,
        policy: state.capabilities.ambiguous_width
      })

    {[{String.duplicate(hairline, max(1, width)), tint(:text_ghost, state)}], []}
  end

  # The frame's right side after `left`, padded to the card's width.
  defp close(left, frame, card, state) do
    policy = state.capabilities.ambiguous_width
    border = tint(:warning, state)
    used = segments_cells(left, policy) - 2
    left ++ [{String.duplicate(" ", max(0, card - used - 1)), plain(state)}, {frame.v, border}]
  end

  defp pad(left, cells, state) do
    used = segments_cells(left, state.capabilities.ambiguous_width)
    if used < cells, do: left ++ [{String.duplicate(" ", cells - used), plain(state)}], else: left
  end

  defp margin, do: "  "

  # Why it asks, on its own line: the model's own reason in quotes, else the
  # rule that made it ask.
  defp reason_text(facts, state) do
    case facts.reason do
      nil -> rule_words(facts, state)
      reason -> quoted(compact(reason), state)
    end
  end

  # pass73 G2 (QA Q2-04): a workflow run is not a command, "safe" or not.
  defp rule_words(%{tool: "workflow_run"} = facts, state) do
    case approval_mode(state) do
      :read_only -> "read-only run, so every workflow run asks first"
      :auto -> "auto asks before a workflow runs"
      _ -> permission_words(facts.permission)
    end
  end

  defp rule_words(facts, state) do
    what = if facts.permission == :execute, do: "command", else: "change"

    case approval_mode(state) do
      :read_only -> "read-only run, so every #{what} asks first"
      :auto when what == "command" -> "auto runs safe commands; this one asks first"
      :auto -> "auto asks before this change"
      _ -> permission_words(facts.permission)
    end
  end

  # The bottom border's short form of the rule, when the reason line holds
  # the model's own words.
  defp policy_words(%{reason: nil}, _state), do: nil

  defp policy_words(_facts, state) do
    case approval_mode(state) do
      :read_only -> "read-only asks"
      :auto -> "auto asks"
      _ -> nil
    end
  end

  defp where_words(%{cwd: nil}), do: nil
  defp where_words(%{cwd: cwd}), do: "in " <> cwd_words(cwd)

  defp approval_mode(state) do
    case Map.get(state.read_model.snapshots, :workspace) do
      %{} = workspace -> Map.get(workspace, :approval_mode)
      _ -> nil
    end
  end

  defp cwd_words("."), do: "the project"
  defp cwd_words(cwd), do: home(cwd)

  defp permission_words(:execute), do: "runs on your machine, in the project"
  defp permission_words(:write), do: "changes files in the project"
  defp permission_words(:read), do: "reads the project"
  defp permission_words(_), do: "needs your permission"

  # The asking agent's lane colour, as its panel row draws the name (R11).
  @doc "The role the asking agent's name is drawn in: its lane hue, else `:text_primary`."
  def name_role(item, state) do
    agent_id = asker(item) || item.node_id

    siblings =
      state
      |> SwarmCodeCLI.UI.Projector.Inspector.Hive.agents(item.run_id)
      |> Enum.reject(&(&1.role in [:lead, :assistant]))

    case Enum.find_index(siblings, &(&1.id == agent_id)) do
      nil -> :text_primary
      index -> :"agent_lane_#{rem(index, 5) + 1}"
    end
  end

  # --- keys ---------------------------------------------------------------------------

  # The decisions as `{key, words, focused?}`, in key order.
  defp keys(item, facts, state) do
    state
    |> decisions(item)
    |> Enum.map(fn {decision, key, words, _target} ->
      words =
        cond do
          decision == :always_prefix and facts.family ->
            words <> " " <> quoted(facts.family, state)

          decision == :deny_stop and facts.read_only? ->
            "deny and stop"

          true ->
            words
        end

      {key, words, focused?(state, decision)}
    end)
  end

  # Key chips with even spacing: the letter on a warm keycap, its words
  # beside it; the focused one lit whole. Keycaps with a blank each side of
  # the letter when the row holds them all, else snug keycaps, else the
  # chips wrap onto a second row.
  defp key_rows(keys, room, state) do
    policy = state.capabilities.ambiguous_width
    roomy = keys |> Enum.map(&key_chip(&1, true, state)) |> joined("    ", state)
    snug = Enum.map(keys, &key_chip(&1, false, state))

    cond do
      keys == [] -> [[]]
      segments_cells(roomy, policy) <= room -> [roomy]
      segments_cells(joined(snug, "   ", state), policy) <= room -> [joined(snug, "   ", state)]
      true -> snug |> wrap_chips(room, state) |> Enum.map(&clip(&1, room, state))
    end
  end

  defp joined(chips, gap, state),
    do: chips |> Enum.intersperse([{gap, plain(state)}]) |> List.flatten()

  defp wrap_chips(chips, room, state) do
    policy = state.capabilities.ambiguous_width

    {rows, current} =
      Enum.reduce(chips, {[], []}, fn chip, {rows, current} ->
        candidate = if current == [], do: chip, else: current ++ [{"   ", plain(state)}] ++ chip

        if current != [] and segments_cells(candidate, policy) > room,
          do: {[current | rows], chip},
          else: {rows, candidate}
      end)

    Enum.reverse(if current == [], do: rows, else: [current | rows])
  end

  defp key_chip({key, words, true}, _roomy?, state) do
    on = SwarmCodeCLI.UI.Theme.style(:on_warn, state.capabilities)

    chip = %{
      tint(:text_primary, state, [:bold])
      | foreground: on.foreground,
        background: on.background
    }

    # Monochrome has no chip colour, so the focus is spelled in brackets.
    if state.capabilities.color_mode == :monochrome,
      do: [{"[" <> key <> " " <> words <> "]", chip}],
      else: [{" " <> key <> " " <> words <> " ", chip}]
  end

  defp key_chip({key, words, false}, roomy?, state) do
    cond do
      state.capabilities.color_mode == :monochrome ->
        [
          {"[" <> key <> "]", tint(:text_primary, state, [:bold])},
          {" " <> words, tint(:text_muted, state)}
        ]

      roomy? ->
        [{" " <> key <> " ", chip(:chip_warn, state)}, {" " <> words, tint(:text_muted, state)}]

      true ->
        [{key, chip(:chip_warn, state)}, {" " <> words, tint(:text_muted, state)}]
    end
  end

  # The focus ids E's keymap gives the card's decisions (`Keymap.approval_key/3`).
  defp focused?(state, decision),
    do: state.layers != [] and state.focus == Atom.to_string(decision)

  # --- drawing the rows ----------------------------------------------------------------

  @doc """
  One row of the card as a block for main, on the canvas (the card is a
  frame, not a filled surface; only its code block carries one).
  """
  def block({left, right}, state, width) do
    policy = state.capabilities.ambiguous_width
    used = segments_cells(left, policy) + segments_cells(right, policy)

    segments =
      left ++
        if(right == [] or used + 1 > width,
          do: [],
          else: [{String.duplicate(" ", max(0, width - used - 1)), plain(state)}] ++ right
        )

    segments = clip(segments, width, state)

    %SwarmCodeCLI.UI.Scene.Block.RichText{
      spans:
        case segments do
          [] -> [span(" ", plain(state), state, width)]
          segments -> Enum.map(segments, fn {text, style} -> span(text, style, state, width) end)
        end
    }
  end

  defp span(text, style, state, width),
    do: %SwarmCodeCLI.UI.Scene.Span{
      text: SwarmCodeCLI.UI.Projector.Density.safe(text, state, max(1, width)),
      style: style
    }

  # --- helpers ------------------------------------------------------------------------

  defp segments_cells(segments, policy),
    do: Enum.reduce(segments, 0, fn {text, _}, sum -> sum + Width.cells(text, policy) end)

  # The segments cut to `cells`, the last one ending in `…` when anything
  # was cut.
  defp clip(segments, cells, state) do
    policy = state.capabilities.ambiguous_width

    if segments_cells(segments, policy) <= cells do
      segments
    else
      mark = ellipsis(state)
      room = max(0, cells - Width.cells(mark, policy))

      {kept, _} =
        Enum.reduce_while(segments, {[], 0}, fn {text, style}, {acc, used} ->
          c = Width.cells(text, policy)

          cond do
            used + c <= room ->
              {:cont, {[{text, style} | acc], used + c}}

            true ->
              {taken, _, taken_cells} = Width.take_cells(text, max(0, room - used), policy)
              {:halt, {[{taken, style} | acc], used + taken_cells}}
          end
        end)

      case kept do
        [{text, style} | rest] -> Enum.reverse([{text <> mark, style} | rest])
        [] -> [{mark, plain(state)}]
      end
    end
  end

  defp elide(text, cells, state),
    do: Width.elide(text, cells, :end, state.capabilities.ambiguous_width)

  defp home(path) do
    case System.user_home() do
      home when is_binary(home) and home != "" ->
        if String.starts_with?(path, home),
          do: "~" <> String.replace_prefix(path, home, ""),
          else: path

      _ ->
        path
    end
  end

  defp quoted(text, %{capabilities: %{ascii?: true}}), do: "\"" <> text <> "\""
  defp quoted(text, _state), do: "“" <> text <> "”"

  defp ellipsis(%{capabilities: %{ascii?: true}}), do: "..."
  defp ellipsis(_state), do: "…"

  defp dots(text, %{capabilities: %{ascii?: true}}), do: String.replace(text, "⋯", "...")
  defp dots(text, _state), do: text

  defp plain(state), do: tint(:text_primary, state)

  defp surface(state), do: SwarmCodeCLI.UI.Theme.style(:card, state.capabilities).background

  defp chip(role, state) do
    style = SwarmCodeCLI.UI.Theme.style(role, state.capabilities)
    %{RunRow.tinted(role, state) | background: style.background, modifiers: [:bold]}
  end

  defp tint(role, state, modifiers \\ []),
    do: %{RunRow.tinted(role, state) | background: nil, modifiers: modifiers}

  @doc "The geometry the reducer pages with while the card is the open layer."
  def scroll_key, do: @scroll_key
end
