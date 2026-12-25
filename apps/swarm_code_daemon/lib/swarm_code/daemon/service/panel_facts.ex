defmodule SwarmCode.Daemon.Service.PanelFacts do
  @moduledoc """
  pass72 S: the side panel's facts about an agent and a run, derived from what
  the domain records (node rows, their operations, pending interactions) and
  nothing else. Pure: the caller passes the clock.

  Every sentence is plain words with a verb, bounded in bytes, and scrubbed of
  ids, branch names and worktree paths (the owner's pass-70 bug: an agent's
  row read "isolated in swarm/2404157a/…"). What the domain does not record
  is omitted, never estimated (plan P5).

  Operations are maps with `:parent_id`, `:op_type`, `:status`, `:title`,
  `:detail`, `:started_at` and `:finished_at` (`DateTime` or nil), and `:said`,
  the head of a finished model call's answer.
  """

  alias SwarmCode.Domain.Engine.Credentials

  @cell_ms 5_000
  @cells 12
  @now_bytes 80
  @finding_bytes 160
  @said_bytes 200
  # Runs in frames: 64 five-second slots, 320 s of tool calls.
  @call_slots 64
  @max_refs 5

  @open ~w(running retrying awaiting_approval awaiting_answer paused)
  @waiting_you ~w(awaiting_approval awaiting_answer)
  # Ops that change files: a lane cell they dominate is a write (`█`).
  @writes ~w(edit_file edit_files write_file move_file delete_file write_spec git_commit)
  # Ops that only wait for other agents: idle in the lane, "waiting" as a state.
  @others ~w(spawn_agent wait_for_message)
  @think ~w(llm compact)
  # A tie between kinds in one cell goes to the one that matters most to the user.
  @priority [:wait_you, :write, :tools, :think]

  @type kind :: :think | :tools | :write | :wait_you | :idle

  def cell_ms, do: @cell_ms
  def cells, do: @cells

  @doc """
  The panel facts of one agent row, as wire keys. `ops` are the agent's own
  newest operations (every open one among them), `opts`: `:interactions` (the
  pending interaction wire maps that belong to this agent), `:files_changed`,
  `:roots` (path prefixes to strip: the project root, the agent's worktree).

  The lane is anchored at the agent's last recorded event (rounded up to a
  cell boundary), never at the clock, so a body only changes when the
  database does; a client rolls it forward to its own clock with `lane_now`
  (`SwarmCodeCLI.UI.DataSource.Lane`).
  """
  def agent(n, ops, opts) do
    roots = roots(opts[:roots])
    interactions = opts[:interactions] || []
    state = state(n, ops, interactions)
    turn_limit? = turn_limit?(n)

    finding =
      if n.status == "done" and not turn_limit?,
        do: finding(Map.get(n, :result_head), Map.get(n, :result_tail), roots)

    lane_at = anchor(ops)
    live? = state not in [:done, :failed, :stopped, :queued] and is_integer(lane_at)

    %{
      "panel_state" => Atom.to_string(state),
      "now" =>
        if(turn_limit?,
          do: turn_limit_now(n),
          else: now(state, n, ops, interactions, finding, roots)
        ),
      "lane" =>
        if(live?, do: Enum.map(lane(ops, lane_at, @cells, @cell_ms), &Atom.to_string/1), else: []),
      "lane_at" => if(live?, do: lane_at),
      "lane_now" => Atom.to_string(if(live?, do: lane_now(ops), else: :idle)),
      "finding" => finding,
      "finding_refs" =>
        if(n.status == "done" and not turn_limit?,
          do: finding_refs(Map.get(n, :result_head), roots),
          else: []
        ),
      "files_changed" => opts[:files_changed] || 0,
      "elapsed_ms" => elapsed_ms(n),
      "tokens" => (n.tokens_in || 0) + (n.tokens_out || 0)
    }
    |> put_said(said(n, ops, finding, roots))
  end

  defp put_said(facts, ""), do: facts
  defp put_said(facts, said), do: Map.put(facts, "said", said)

  # The last thing the agent said, on one line. The operations of an ended run
  # are not read: its agents' findings stand for them.
  defp said(n, [], finding, roots),
    do: (finding || last_words(n)) |> scrub(roots) |> clip(@said_bytes)

  defp said(_n, ops, _finding, roots) do
    ops
    |> newest_first()
    |> Enum.find_value("", fn op ->
      text = scrub(Map.get(op, :said), roots)
      if text != "", do: clip(text, @said_bytes)
    end)
  end

  @doc """
  Tool calls per five seconds as wire keys. `slots` is `%{slot => count}`, a slot
  being unix seconds divided by 5. `calls` holds one base-36 digit per slot,
  oldest first, at most 64, each at most 35 (`z`); its last digit is the slot
  that ends at `calls_at` (unix ms). Both keys are absent without a call.
  """
  @spec calls(%{integer() => pos_integer()}) :: map()
  def calls(slots) when map_size(slots) == 0, do: %{}

  def calls(slots) do
    last = slots |> Map.keys() |> Enum.max()

    text =
      Enum.map_join((last - @call_slots + 1)..last, "", fn slot ->
        slots |> Map.get(slot, 0) |> min(35) |> Integer.to_string(36) |> String.downcase()
      end)

    %{"calls" => String.trim_leading(text, "0"), "calls_at" => (last + 1) * @cell_ms}
  end

  @doc """
  Follows the tool calls of a live run: `{%{agent_id => %{slot => count}}, newest}`,
  `newest` being the slot of its newest operation. `ops` are its newest operations,
  newest first: `per_agent` of each agent (and its older open ones), none older
  than `oldest` when that one ended the list. `held` is the answer of the time
  before, or `{counts, :all}` when the whole history was just counted, or nil.
  A run records its operations as they start, so what `ops` leaves out was
  counted before if it is older than `newest` was then. Otherwise the answer is
  nil, and the history has to be read.
  """
  @spec follow_calls([map()], {map(), integer() | :all} | nil, pos_integer(), map() | nil) ::
          {map(), integer()} | nil
  def follow_calls(ops, held, per_agent, oldest) do
    ops = Enum.filter(ops, & &1.started_at)
    {counted, newest} = held || {%{}, 0}
    floor = if oldest, do: call_slot(oldest), else: 0

    # Up to its `edge` an agent may have more calls than `ops` holds; 0: it has not.
    recent =
      for {id, own} <- Enum.group_by(ops, & &1.parent_id) do
        last = Enum.at(own, per_agent - 1)
        {id, own, if(last, do: call_slot(last), else: floor)}
      end

    edge = Enum.max([floor | Enum.map(recent, &elem(&1, 2))])

    if edge == 0 or newest == :all or edge < newest do
      counted =
        for {id, own, edge} <- recent, into: counted do
          before = counted |> Map.get(id, %{}) |> Map.filter(fn {slot, _} -> slot <= edge end)
          since = for op <- own, op.op_type not in @think, call_slot(op) > edge, do: call_slot(op)
          {id, Map.merge(before, Enum.frequencies(since))}
        end

      {Map.new(counted, fn {id, slots} -> {id, last_slots(slots)} end),
       if(ops == [], do: 0, else: call_slot(hd(ops)))}
    end
  end

  defp last_slots(slots) when map_size(slots) == 0, do: slots

  defp last_slots(slots) do
    last = slots |> Map.keys() |> Enum.max()
    Map.filter(slots, fn {slot, _count} -> slot > last - @call_slots end)
  end

  defp call_slot(%{started_at: nil}), do: 0
  defp call_slot(%{started_at: at}), do: div(DateTime.to_unix(at), 5)

  @doc """
  pass75: an agent the engine stopped at its turn budget. The domain persists
  it as `done` with `error_kind "turn_budget"` (and whatever it had written so
  far as its result); it is a stop, not a report.
  """
  @spec turn_limit?(map()) :: boolean()
  def turn_limit?(n), do: n.status == "done" and Map.get(n, :error_kind) == "turn_budget"

  @doc "pass75: an agent that came back with a report (a turn-limit stop did not)."
  @spec reported?(map()) :: boolean()
  def reported?(n), do: n.status == "done" and not turn_limit?(n)

  @doc "pass75: the rule sentence of a turn-limit stop (≤ 80 bytes)."
  @spec turn_limit_now(map()) :: String.t()
  def turn_limit_now(n) do
    if is_integer(m = Map.get(n, :max_turns)) and m > 0,
      do: "no answer after #{m} turns",
      else: "no answer: turn limit"
  end

  @doc """
  pass75: the first sentence a turn-limit agent had written (≤ 160 bytes), nil
  when it wrote nothing but the engine's own "Stopped after" notice.
  """
  @spec last_words(map()) :: String.t() | nil
  def last_words(n) do
    head = Map.get(n, :result_head)
    sentence = first_sentence(head, [], 200, skip: &narration?/1)

    cond do
      is_nil(sentence) -> nil
      String.starts_with?(sentence, ["Stopped after", "_(Stopped after"]) -> nil
      true -> clip(sentence, 160)
    end
  end

  ## ------------------------------------------------------------------ state

  @doc "The one P3 state of an agent row."
  def state(n, ops, interactions) do
    open = Enum.filter(ops, &(&1.status in @open))

    cond do
      n.status in @waiting_you or interactions != [] or
          Enum.any?(open, &(&1.status in @waiting_you)) ->
        :needs_you

      n.status == "done" ->
        :done

      n.status == "failed" ->
        :failed

      n.status == "stopped" ->
        :stopped

      n.status == "queued" ->
        :queued

      n.status == "paused" ->
        :paused

      Enum.any?(open, &(&1.op_type not in @others and &1.op_type not in @think)) ->
        :working

      Enum.any?(open, &(&1.op_type in @think)) ->
        :thinking

      Enum.any?(open, &(&1.op_type in @others)) ->
        :waiting

      true ->
        :working
    end
  end

  defp elapsed_ms(%{started_at: %DateTime{} = s, finished_at: %DateTime{} = f}),
    do: max(DateTime.diff(f, s, :millisecond), 0)

  defp elapsed_ms(_), do: nil

  ## -------------------------------------------------------------------- now

  @doc "One plain sentence with a verb for the agent's row (R2), at most 80 bytes."
  def now(state, n, ops, interactions, finding, roots) do
    text =
      case state do
        :needs_you -> asks(interactions, ops, roots)
        :failed -> failure(n, roots)
        :stopped -> "stopped"
        :done -> finding || "done"
        :queued -> "queued"
        :paused -> "paused"
        :waiting -> waiting(ops)
        :thinking -> thought(ops, roots)
        :working -> working(ops, roots)
      end

    clip(text, @now_bytes)
  end

  defp asks([%{"kind" => "question"} | _], _ops, _roots), do: "has a question for you"

  defp asks([%{"approval" => %{"tool" => tool} = card} | _], _ops, roots),
    do: wants(tool, named_by(card), roots)

  defp asks(_none, ops, roots) do
    case Enum.find(newest_first(ops), &(&1.status in @waiting_you)) do
      %{status: "awaiting_answer"} -> "has a question for you"
      %{op_type: type} = op -> wants(type, %{}, roots, op)
      nil -> "waiting for you"
    end
  end

  defp wants(tool, args, roots, op \\ nil) do
    path =
      case args do
        %{"path" => p} when is_binary(p) and p != "" -> scrub(p, roots)
        _ -> op && title_rest(op.title, roots)
      end

    case tool do
      "run_command" -> "wants to run a command"
      t when t in ["edit_file", "write_file"] and is_binary(path) -> "wants to edit " <> path
      t when t in @writes -> "wants to change files"
      "ask_user" -> "has a question for you"
      t when is_binary(t) -> "wants to use " <> humanize(t)
      _ -> "waiting for you"
    end
  end

  defp failure(n, roots) do
    case first_sentence(n.error, roots) do
      nil -> "failed"
      text -> "failed: " <> text
    end
  end

  defp waiting(ops) do
    open = Enum.filter(ops, &(&1.status in @open))
    spawned = Enum.filter(open, &(&1.op_type == "spawn_agent"))

    case spawned do
      [op] ->
        case title_rest(op.title, []) do
          name when is_binary(name) and name != "" -> "waiting on " <> name
          _ -> "waiting on 1 agent"
        end

      [_ | _] ->
        "waiting on #{length(spawned)} agents"

      [] ->
        if Enum.any?(open, &(&1.op_type == "wait_for_message")),
          do: "waiting for a message",
          else: "waiting"
    end
  end

  # The newest reasoning: an open think streams its tail (its last complete
  # sentence is the freshest), a finished one keeps its opening. A think that
  # has not said a sentence yet falls back to the one before it.
  #
  # pass72 G12 (QA Q13): the model's narration is not a sentence for the
  # panel. "Let me start by exploring the repository" reads "exploring the
  # repository"; "I have enough information." and "The user wants…" say
  # nothing, so the newest tool the agent used (within 30 s) or "thinking"
  # stands in. Only the newest three thoughts are read, so an old one does not
  # come back.
  @recent_tool_ms 30_000

  defp thought(ops, roots) do
    newest = newest_first(ops)

    thoughts =
      newest
      |> Enum.filter(&(&1.op_type == "llm"))
      |> Enum.take(3)
      |> Enum.find_value(fn op ->
        if op.status in @open,
          do: open_thought(op.detail, roots),
          else: op.detail |> first_sentence(roots) |> plain_now()
      end)

    thoughts || recent_tool(newest, roots) || "thinking"
  end

  # The engine sends this many characters of what an open model call wrote, its last.
  @live_chars 160

  @doc false
  def live_chars, do: @live_chars

  @doc """
  What to keep of an open model call's live `text`, the end of what it wrote so
  far, for `now/6`: its whole sentences, or `held`, what was kept before, while
  none of them says something. A sentence is whole once another word follows it,
  and the first one of a full `text` has lost its beginning. So what the agent
  does now changes when it ends a sentence, not with every word.
  """
  @spec live_text(String.t(), String.t() | nil) :: String.t() | nil
  def live_text(text, held) do
    from = if String.length(text) >= @live_chars, do: 1, else: 0
    whole = text |> sentences() |> Enum.slice(from..-2//1) |> Enum.join(" ")
    if open_thought(whole, []), do: whole, else: held
  end

  defp sentences(text), do: String.split(text, ~r/(?<=[.!?])\s+/u)

  defp open_thought(text, roots) when is_binary(text) do
    text
    |> sentences()
    |> Enum.map(&plain_line/1)
    |> Enum.filter(&(String.length(&1) >= 8 and String.match?(&1, ~r/[.!?]$/u)))
    |> Enum.reverse()
    |> Enum.find_value(fn line ->
      line |> scrub(roots) |> plain_now() |> then(&(&1 && clip(&1, @now_bytes)))
    end)
  end

  defp open_thought(_, _), do: nil

  defp recent_tool([latest | _] = newest, roots) do
    at = ms(latest.finished_at) || ms(latest.started_at) || 0

    Enum.find_value(newest, fn op ->
      finished = ms(op.finished_at) || ms(op.started_at) || 0

      if op.op_type not in @think and op.op_type not in @others and
           at - finished <= @recent_tool_ms,
         do: doing(op, roots)
    end)
  end

  defp recent_tool([], _roots), do: nil

  @narration ~r/^(?:(?:now|ok(?:ay)?|alright|so|great|good|perfect|next)[,!.:]?\s+)*(?:let me|let's|let us|i(?:'ll| will| need to| should| want to| am going to|'m going to| can now| can))\s+(?:(?:start|begin|first|also|now|then|quickly|go ahead and|try to|take a (?:quick |closer )?look (?=at))\s*(?:by|with|and)?\s+)*/iu
  @empty ~r/^(?:(?:now|ok(?:ay)?|alright|so|great|good|perfect)[,!.:]?\s*)*(?:i have\b|i've\b|i now have\b|i got\b|i think\b|i see\b|that's\b|this is\b|the user\b|the task is\b|done\b|good\b|great\b|perfect\b|ok(?:ay)?\b|alright\b|two things\b|here's\b)/iu

  @doc false
  def plain_now(nil), do: nil

  def plain_now(sentence) when is_binary(sentence) do
    cond do
      Regex.match?(@narration, sentence) ->
        rest = Regex.replace(@narration, sentence, "", global: false)

        phrase =
          case String.split(rest, " ", parts: 2) do
            [verb, tail] when verb != "" -> String.trim(gerund(verb) <> " " <> tail)
            _ -> ""
          end

        if String.length(phrase) >= 8, do: phrase

      Regex.match?(@empty, sentence) ->
        nil

      true ->
        sentence
    end
  end

  # "explore" → "exploring", "run" → "running", "look" → "looking".
  defp gerund(word) do
    lower = String.downcase(word)

    cond do
      String.ends_with?(lower, "ing") ->
        lower

      lower in ~w(be see) ->
        lower <> "ing"

      String.ends_with?(lower, "ie") ->
        String.slice(lower, 0..-3//1) <> "ying"

      String.ends_with?(lower, "e") and not String.ends_with?(lower, "ee") ->
        String.slice(lower, 0..-2//1) <> "ing"

      Regex.match?(~r/^[^aeiou]*[aeiou][b-df-hj-np-tvz]$/u, lower) ->
        lower <> String.last(lower) <> "ing"

      true ->
        lower <> "ing"
    end
  end

  defp working(ops, roots) do
    case Enum.find(newest_first(ops), &(&1.status in @open and &1.op_type not in @think)) do
      nil -> "working"
      op -> doing(op, roots)
    end
  end

  @doc """
  An operation's title without the credentials its command spells out. A title made here has
  none (`PendingInteractions.title/2`); one that the desktop wrote can have them, and can end
  in the start of one.
  """
  def op_title("run: " <> command) do
    # Of a longer command it has the first 60 characters, and after them the folder
    # (`RunCommand.title/1`).
    {start, rest} = String.split_at(command, 60)

    if String.length(start) == 60 and (rest == "" or String.starts_with?(rest, " (in ")),
      do: "run: " <> Credentials.hide_start(start) <> Credentials.hide(rest),
      else: "run: " <> Credentials.hide(command)
  end

  def op_title(title) when is_binary(title), do: Credentials.hide(title)
  def op_title(title), do: title

  @doc "What an operation is doing, as a present-participle phrase."
  def doing(%{op_type: type, title: title} = _op, roots) do
    title = op_title(title)
    rest = title_rest(title, roots)

    phrase =
      case type do
        "read_file" -> "reading " <> (rest || "a file")
        "grep" -> ~s(searching ") <> (rest || "") <> ~s(")
        "find_files" -> ~s(finding files ") <> (rest || "") <> ~s(")
        "list_dir" -> "listing " <> (rest || ".")
        "run_command" -> command_phrase(title, roots)
        "edit_file" -> "editing " <> (rest || "a file")
        "edit_files" -> "editing " <> (rest || "files")
        "write_file" -> "writing " <> (rest || "a file")
        "move_file" -> "moving " <> (rest || "a file")
        "delete_file" -> "deleting " <> (rest || "a file")
        "web_search" -> "searching the web for " <> (rest || "")
        "web_fetch" -> "fetching " <> host(rest)
        "git_status" -> "checking git status"
        "git_diff" -> "reading the git diff"
        "git_log" -> "reading the git log"
        "git_commit" -> "committing"
        "lsp" -> "asking the language server"
        "message_agent" -> "messaging " <> (rest || "an agent")
        "inbox" -> "checking its inbox"
        "remember" -> "saving a memory"
        "ask_user" -> "asking you a question"
        "submit_plan" -> "submitting a plan"
        "write_spec" -> "writing a spec"
        "agent_result" -> "reading an agent's result"
        "integrate_agent" -> "integrating an agent's changes"
        "start_swarm" -> "starting a swarm"
        "compact" -> "compacting its context"
        "workflow_" <> _ -> "working on a workflow"
        other when is_binary(other) -> "using " <> humanize(other)
        _ -> "working"
      end

    phrase |> String.trim() |> clip(@now_bytes)
  end

  defp command_phrase(title, roots) do
    case title do
      "poll background process" <> _ ->
        "checking a background command"

      "stop background process" <> _ ->
        "stopping a background command"

      "run: " <> command ->
        "running " <> (command |> String.replace(~r/ \(in [^)]*\)$/, "") |> scrub(roots))

      _ ->
        "running a command"
    end
  end

  # A tool title is "<verb> <object>"; the object is what the sentence needs.
  defp title_rest(title, roots) when is_binary(title) do
    case String.split(title, " ", parts: 2) do
      [_verb, rest] ->
        case scrub(rest, roots) do
          "" -> nil
          text -> text
        end

      _ ->
        nil
    end
  end

  defp title_rest(_, _), do: nil

  defp host(nil), do: "a page"

  defp host(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> host
      _ -> "a page"
    end
  end

  defp humanize(name), do: name |> String.replace(~r/[_.]+|__/, " ") |> String.trim()

  ## ------------------------------------------------------------------- lane

  @doc """
  `cells` activity kinds covering `[end_ms - cells * cell_ms, end_ms)`, oldest
  first. A cell takes the kind that overlaps it longest (ties by `@priority`),
  else `:idle`. An open op runs until `end_ms`; an op waiting on the user is
  `:wait_you`; ops that only wait on other agents are idle.
  """
  def lane(ops, end_ms, cells, cell_ms) do
    start = end_ms - cells * cell_ms

    spans =
      for op <- ops,
          kind = kind(op),
          kind != :idle,
          s = ms(op.started_at),
          is_integer(s),
          f = span_end(op, end_ms),
          f > start and s < end_ms,
          do: {kind, max(s, start), min(f, end_ms)}

    for i <- 0..(cells - 1) do
      a = start + i * cell_ms
      b = a + cell_ms

      spans
      |> Enum.reduce(%{}, fn {kind, s, f}, acc ->
        overlap = min(f, b) - max(s, a)
        if overlap > 0, do: Map.update(acc, kind, overlap, &(&1 + overlap)), else: acc
      end)
      |> dominant()
    end
  end

  defp dominant(map) when map_size(map) == 0, do: :idle

  defp dominant(map) do
    best = map |> Map.values() |> Enum.max()
    Enum.find(@priority, &(Map.get(map, &1) == best))
  end

  @doc "The cell boundary at or after an agent's last recorded op event, nil without ops."
  def anchor(ops) do
    ops
    # An open op is still going on after its start: its cell is in the window.
    |> Enum.flat_map(fn op ->
      open = if op.status in @open and is_integer(ms(op.started_at)), do: ms(op.started_at) + 1
      [ms(op.started_at), ms(op.finished_at), open]
    end)
    |> Enum.filter(&is_integer/1)
    |> Enum.max(fn -> nil end)
    |> case do
      nil -> nil
      last -> div(last + @cell_ms - 1, @cell_ms) * @cell_ms
    end
  end

  @doc "The kind still going on now (what a client rolls the lane forward with)."
  def lane_now(ops) do
    kinds = for op <- ops, op.status in @open, do: kind(op)
    Enum.find(@priority, :idle, &(&1 in kinds))
  end

  @doc "The lane kind of one operation."
  def kind(%{status: status}) when status in @waiting_you, do: :wait_you
  def kind(%{op_type: "ask_user"}), do: :wait_you
  def kind(%{op_type: type}) when type in @think, do: :think
  def kind(%{op_type: type}) when type in @writes, do: :write
  def kind(%{op_type: type}) when type in @others, do: :idle
  def kind(%{op_type: type}) when is_binary(type), do: :tools
  def kind(_), do: :idle

  defp span_end(%{status: status}, end_ms) when status in @open, do: end_ms

  defp span_end(op, end_ms) do
    case ms(op.finished_at) do
      nil -> end_ms
      f -> f
    end
  end

  def ms(%DateTime{} = t), do: DateTime.to_unix(t, :millisecond)
  def ms(%NaiveDateTime{} = t), do: t |> DateTime.from_naive!("Etc/UTC") |> ms()
  def ms(_), do: nil

  ## ---------------------------------------------------------------- finding

  @doc """
  What an agent found (≤ 160 bytes): its first numbered finding when the result
  lists them, else the result's first sentence, else nil.
  """
  def finding(result, roots \\ []), do: finding(result, nil, roots)

  @doc """
  pass75: the finding of a report's `head`, skipping sentences that narrate
  ("I'll start by…"); when the head holds only narration, the last real
  sentence of the report's `tail` (its conclusion), else nil.
  """
  def finding(head, tail, roots) do
    case head_finding(head, roots) do
      nil -> tail_finding(tail, roots)
      finding -> finding
    end
  end

  defp tail_finding(tail, roots) when is_binary(tail) do
    # The engine's notes close a worker's report; they are no conclusion.
    tail
    |> without_engine_notes()
    |> last_sentence()
    |> then(&(&1 && &1 |> scrub(roots(roots)) |> blank_nil()))
    |> then(&(&1 && clip(&1, @finding_bytes)))
  end

  defp tail_finding(_, _), do: nil

  defp head_finding(result, roots) do
    result = result |> without_engine_notes() |> structured_text()

    # pass72 F (live): reports often open with narration ("I've reviewed the
    # web layer.") and list the findings below. An opening sentence that cites
    # no `path:line` gives way to the first numbered finding.
    opening = first_sentence(result, roots(roots), @finding_bytes + 40, skip: &narration?/1)

    first =
      with true <- is_binary(opening) and finding_refs(opening, roots) == [],
           [%{"text" => text} | _] when is_binary(text) and text != "" <-
             SwarmCode.Daemon.Service.AgentDetail.findings(result, roots(roots)) do
        text
      else
        _ -> result
      end

    case first_sentence(first, roots(roots), @finding_bytes + 40, skip: &narration?/1) do
      nil ->
        nil

      sentence ->
        # A leading severity label ("medium", "**High:**") is the overlay's
        # column, not the sentence.
        sentence
        |> String.replace(
          ~r/^\W*(?:severity\W*)?(critical|blocker|severe|high|major|medium|moderate|low|minor|nit|trivial)\b[\s:*\-–—]*/iu,
          ""
        )
        # pass72 G4 (QA Q4): a leading `path:line` is the evidence column
        # (`finding_refs`), not the sentence.
        |> String.replace(
          ~r/^\(?[\w.\/\-]+\.[A-Za-z][A-Za-z0-9]{0,7}\)?[\s:+,\d\-]*?(?:[:—–]|\s-)\s+/u,
          ""
        )
        # …and so is a trailing `(path:line)`.
        |> String.replace(
          ~r/\s*\([\w.\/\-]+\.[A-Za-z][A-Za-z0-9]{0,7}(?::[\d\-,]+)?\)(?=[.!?]?$)/u,
          ""
        )
        |> blank_nil()
        |> then(&(&1 && clip(&1, @finding_bytes)))
    end
  end

  # The engine appends its own notes to a worker's report ("[Changes on branch
  # swarm/… (…). Integrate them …]", "[No file changes.]", "Delta patch
  # captured: …"); they are not what the agent found (pass72 F, P's request 2).
  defp without_engine_notes(result) when is_binary(result) do
    result
    |> String.split(~r/\r?\n/u)
    |> Enum.reject(fn line ->
      line = String.trim(line)

      String.starts_with?(line, ["[Changes on branch ", "[No file changes.]"]) or
        String.starts_with?(line, "Delta patch captured")
    end)
    |> Enum.join("\n")
  end

  defp without_engine_notes(result), do: result

  @doc """
  pass72 G4 (QA Q4): a structured result (a workflow step's
  `{"findings":[…]}`) as the numbered list a written report would give:
  `1. high <title or first sentence> (file:line)`, or "No findings." for an
  empty list. A head cut mid-JSON (`result_head` is 4 KB) keeps the items it
  holds whole strings for. Any other text is returned unchanged.
  """
  def structured_text(result, full? \\ false)

  def structured_text(result, full?) when is_binary(result) do
    trimmed = String.trim(result)

    if String.starts_with?(trimmed, "{") do
      case Jason.decode(trimmed) do
        {:ok, %{"findings" => items}} when is_list(items) -> findings_text(items, full?)
        {:ok, %{} = map} -> summary_text(map) || result
        _ -> partial_findings(trimmed) || result
      end
    else
      result
    end
  end

  def structured_text(result, _full?), do: result

  defp findings_text(items, full? \\ false) do
    items
    |> Enum.filter(&is_map/1)
    |> Enum.map(&finding_item(&1, full?))
    |> Enum.reject(&is_nil/1)
    |> case do
      [] ->
        "No findings."

      lines ->
        lines |> Enum.with_index(1) |> Enum.map_join("\n", fn {line, n} -> "#{n}. " <> line end)
    end
  end

  defp finding_item(item, full?) do
    titled = Enum.find_value(~w(title summary), &string(item[&1]))

    text =
      titled ||
        Enum.find_value(~w(detail description message text), fn key ->
          case string(item[key]) do
            nil -> nil
            detail -> first_sentence(detail, [], @finding_bytes + 40)
          end
        end)

    ref =
      case {string(item["file"]) || string(item["path"]), item["line"] || item["start_line"]} do
        {nil, _} -> nil
        {file, line} when is_integer(line) -> " (#{file}:#{line})"
        {file, _} -> " (#{file})"
      end

    severity = if s = string(item["severity"]), do: s <> " ", else: ""

    detail =
      with true <- full? and titled != nil,
           detail when is_binary(detail) <- string(item["detail"]) do
        "\n   " <> detail
      else
        _ -> ""
      end

    if text, do: severity <> text <> (ref || "") <> detail
  end

  defp summary_text(map),
    do: Enum.find_value(~w(summary result answer text), &string(map[&1]))

  defp string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp string(_), do: nil

  # A head cut inside the JSON: each whole `{…}` item it still holds.
  defp partial_findings(text) do
    cond do
      Regex.match?(~r/^\{\s*"findings"\s*:\s*\[\s*\]/u, text) ->
        "No findings."

      Regex.match?(~r/^\{\s*"findings"\s*:\s*\[/u, text) ->
        text
        |> String.replace(~r/^\{\s*"findings"\s*:\s*\[\s*/u, "")
        |> String.split(~r/\}\s*,\s*\{/u)
        |> Enum.map(&partial_item/1)
        |> Enum.reject(&(&1 == %{}))
        |> case do
          [] -> nil
          items -> findings_text(items)
        end

      true ->
        nil
    end
  end

  defp partial_item(chunk) do
    strings =
      ~r/"(\w+)"\s*:\s*"((?:[^"\\]|\\.)*)"/u
      |> Regex.scan(chunk)
      |> Enum.flat_map(fn [_, key, raw] ->
        case Jason.decode(~s(") <> raw <> ~s(")) do
          {:ok, value} -> [{key, value}]
          _ -> []
        end
      end)

    numbers =
      ~r/"(\w+)"\s*:\s*(\d+)/u
      |> Regex.scan(chunk)
      |> Enum.map(fn [_, key, n] -> {key, String.to_integer(n)} end)

    Map.new(strings ++ numbers)
  end

  @doc "Up to five `path:line` references cited by a result, in order, unique."
  def finding_refs(result, roots \\ [])

  def finding_refs(result, roots) when is_binary(result) do
    result = structured_text(result)

    ~r/(?<![\w\/.\-])((?:[\w.\-]+\/)*[\w\-][\w.\-]*\.[A-Za-z][A-Za-z0-9]{0,7}):(\d{1,6})/u
    |> Regex.scan(scrub(result, roots(roots)))
    |> Enum.map(fn [_, path, line] -> path <> ":" <> line end)
    |> Enum.reject(&String.contains?(&1, "://"))
    |> Enum.uniq()
    |> Enum.take(@max_refs)
    |> Enum.map(&clip(&1, 200))
  end

  def finding_refs(_, _), do: []

  ## ---------------------------------------------------------------- run facts

  @doc """
  What waits on the user in a run, oldest first: the interaction wire maps of
  the run, `agents_by_id` (wire agent maps) and `op_parent` (`%{op_id =>
  agent_id}`) to name the agent.
  """
  def needs_you(interactions, agents_by_id, op_parent, roots \\ []) do
    roots = roots(roots)

    # pass75 interview: one item per ask. An ask's question rows share their
    # node and are read in index order; approvals stay one per node.
    {questions, others} = Enum.split_with(interactions, &(&1["kind"] == "question"))

    asks =
      questions
      |> Enum.group_by(& &1["node_id"])
      |> Enum.map(fn {_node, group} ->
        Enum.sort_by(group, &(get_in(&1, ["question", "index"]) || 0))
      end)

    others
    |> Enum.uniq_by(&{&1["node_id"], &1["kind"]})
    |> Enum.concat(asks)
    |> Enum.map(fn i -> needs_you_item(i, agents_by_id, op_parent, roots) end)
    |> Enum.sort_by(& &1["requested_at"])
    |> Enum.take(20)
  end

  defp needs_you_item(%{"kind" => "approval", "approval" => card} = i, agents, parents, roots) do
    agent_id = card["agent_id"] || parents[i["node_id"]] || i["node_id"]
    agent = agents[agent_id]

    %{
      "agent_id" => agent && agent_id,
      "node_id" => i["node_id"],
      "agent_name" => clip((agent && agent["name"]) || card["agent_name"] || "", 200),
      "kind" => "approval",
      "text" => clip(approval_text(card, roots), 1024),
      "reason" => clip(scrub(card["reason"] || "", roots), 512),
      "requested_at" => card["requested_at"] || i["created_at"] || 0,
      "tool" => (is_binary(card["tool"]) && clip(card["tool"], 64)) || nil,
      "questions" => [],
      "options" => 0
    }
  end

  # pass75 interview: one ask, its question rows in index order; the band
  # names every header and the first question's option count. `requested_at`
  # is unix ms (the row's `created_at` is a microsecond revision stamp).
  defp needs_you_item([%{"kind" => "question"} = first | _] = group, agents, parents, _roots) do
    agent_id = parents[first["node_id"]] || first["node_id"]
    agent = agents[agent_id]
    question = first["question"] || %{}
    prompt = question["prompt"] || ""

    %{
      "agent_id" => agent && agent_id,
      "node_id" => first["node_id"],
      "agent_name" => clip((agent && agent["name"]) || "", 200),
      "kind" => "question",
      "text" => clip(literal(prompt), 1024),
      "reason" => "",
      "requested_at" => question["requested_at"] || div(first["created_at"] || 0, 1000),
      "questions" => group |> Enum.take(4) |> Enum.map(&header_or_fallback/1),
      "options" => length(question["options"] || [])
    }
  end

  defp header_or_fallback(%{"question" => %{} = q}) do
    case q["header"] do
      header when is_binary(header) and header != "" -> clip(header, 64)
      _ -> "Question " <> Integer.to_string((q["index"] || 0) + 1)
    end
  end

  defp header_or_fallback(_), do: "Question 1"

  @one_file ~w(edit_file write_file delete_file)

  # What a request is named by: its arguments, or what the card of a call that is
  # too long for them begins with (`ApprovalCall`).
  defp named_by(%{"arguments_preview" => preview, "tool" => tool}) when is_binary(preview) do
    case {decode(preview), preview, tool} do
      {args, _preview, _tool} when args != %{} ->
        args

      {_none, "{" <> _, _tool} ->
        %{}

      {_none, _preview, "run_command"} ->
        %{"command" => untitled(preview, "run_command")}

      {_none, "name: " <> name, "workflow_run"} ->
        %{"name" => first_line(name)}

      {_none, _preview, t} when t in @one_file ->
        %{"path" => preview |> untitled(t) |> first_line()}

      _other ->
        %{}
    end
  end

  defp named_by(_card), do: %{}

  # A text that starts like JSON has the tool's name on a line before it.
  defp untitled(preview, tool) do
    with [^tool, text] <- String.split(preview, "\n", parts: 2),
         "{" <> _ <- String.trim_leading(text) do
      text
    else
      _ -> preview
    end
  end

  defp first_line(text) do
    case String.split(text, "\n", parts: 3) do
      [line, "⋯ " <> _ | _] -> line <> "…"
      [line | _] -> line
    end
  end

  # The literal request: the command itself, else the tool and its path.
  defp approval_text(card, roots) do
    args = named_by(card)
    command = card["command"] || (card["tool"] == "run_command" && args["command"])

    cond do
      # The command is the literal request the user answers: kept whole,
      # only its control characters and runs of whitespace fold to spaces.
      is_binary(command) and command != "" ->
        literal(command)

      is_binary(args["path"]) ->
        (verb(card["tool"]) <> " " <> scrub(args["path"], roots)) |> String.trim()

      # pass73 G2 (QA Q2-07): the workflow by its command, as the card names
      # it, not "workflow run".
      card["tool"] == "workflow_run" and is_binary(args["name"]) and
          String.trim(args["name"]) != "" ->
        "/" <> (args["name"] |> String.trim() |> String.trim_leading("/") |> literal())

      card["tool"] == "workflow_run" and card["arguments_detail_ref"] == nil ->
        "a one-off workflow"

      true ->
        humanize(card["tool"] || "agent operation")
    end
  end

  defp verb("edit_file"), do: "edit"
  defp verb("write_file"), do: "write"
  defp verb("delete_file"), do: "delete"
  defp verb(tool) when is_binary(tool), do: humanize(tool)
  defp verb(_), do: ""

  @doc """
  A workflow's phases as it records them (`phases`, the current `phase`) with
  the agents that ran in each (their `phase` column), for a run `status`. A
  finished phase whose agents all failed is failed, which only a `complete?`
  list of the run's agents can say.
  """
  def phases(workflow, agents, run_status, complete? \\ true)

  def phases(%{phases: [_ | _] = names, phase: current}, agents, run_status, complete?) do
    index = Enum.find_index(names, &(&1 == current))

    names
    |> Enum.take(20)
    |> Enum.with_index()
    |> Enum.map(fn {name, i} ->
      mine = Enum.filter(agents, &(Map.get(&1, :phase) == name))
      state = phase_state(i, index, run_status)

      %{
        "name" => clip(name, 120),
        "state" => if(complete?, do: agents_state(state, mine), else: state),
        "agent_count" => length(mine),
        "live" => Enum.count(mine, &(&1.status in @open)),
        "done" => Enum.count(mine, &(&1.status == "done"))
      }
    end)
  end

  def phases(_wf, _agents, _status, _complete?), do: []

  # A phase that still runs keeps `running`: it may start more agents.
  defp agents_state("done", [_ | _] = mine),
    do: if(Enum.all?(mine, &(&1.status == "failed")), do: "failed", else: "done")

  defp agents_state(state, _mine), do: state

  defp phase_state(_i, nil, "done"), do: "done"
  defp phase_state(_i, nil, _), do: "queued"
  defp phase_state(i, index, "done") when i <= index, do: "done"
  defp phase_state(i, index, _) when i < index, do: "done"
  defp phase_state(i, i, "waiting_user"), do: "waiting"
  defp phase_state(i, i, "paused"), do: "paused"
  defp phase_state(i, i, status) when status in ["failed", "interrupted", "stopped"], do: "failed"
  defp phase_state(i, i, _), do: "running"
  defp phase_state(_, _, _), do: "queued"

  ## ------------------------------------------------------------------- text

  @doc "Strip roots, worktree paths, branch names and ids; collapse whitespace."
  def scrub(text, roots) when is_binary(text) do
    text =
      Enum.reduce(roots(roots), text, fn root, acc ->
        String.replace(acc, root <> "/", "") |> String.replace(root, ".")
      end)

    text
    |> String.replace(
      ~r/(?:[^\s"'(`]*\/)?\.swarm_code\/worktrees\/(?:[0-9a-f]{8}\/)?[^\/\s`]+\/?/u,
      ""
    )
    |> String.replace(~r/\bisolated in \S+/u, "")
    |> String.replace(~r/\bswarm\/[0-9a-f]{6,}\/[\w.\-]+/u, "")
    |> String.replace(
      ~r/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/iu,
      ""
    )
    |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  def scrub(_, _), do: ""

  @doc """
  `scrub/2` for a multi-line text (a brief, a result): the same removals, but
  newlines and indentation stay; other control characters go.
  """
  def scrub_lines(text, roots) when is_binary(text) do
    text =
      Enum.reduce(roots(roots), text, fn root, acc ->
        String.replace(acc, root <> "/", "") |> String.replace(root, ".")
      end)

    text
    |> String.replace(
      ~r/(?:[^\s"'(`]*\/)?\.swarm_code\/worktrees\/(?:[0-9a-f]{8}\/)?[^\/\s`]+\/?/u,
      ""
    )
    |> String.replace(~r/\bisolated in \S+/u, "")
    |> String.replace(~r/\bswarm\/[0-9a-f]{6,}\/[\w.\-]+/u, "")
    |> String.replace(
      ~r/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/iu,
      ""
    )
    |> String.replace(~r/\r\n?/u, "\n")
    |> String.replace(~r/[\x00-\x08\x0B-\x1F\x7F]/u, "")
    |> String.trim()
  end

  def scrub_lines(_, _), do: ""

  defp literal(text) when is_binary(text),
    do: text |> String.replace(~r/[\x00-\x1F\x7F\s]+/u, " ") |> String.trim()

  defp literal(_), do: ""

  @doc "The first real sentence of a text (headings, rules and bullets skipped)."
  def first_sentence(text, roots, max \\ @now_bytes),
    do: first_sentence(text, roots, max, [])

  @doc """
  pass75: `first_sentence/3` with `opts`: `:skip`, a predicate on a line that
  passes over it (`&narration?/1`).
  """
  def first_sentence(text, roots, max, opts) when is_binary(text) do
    skip = Keyword.get(opts, :skip, fn _ -> false end)

    text
    |> String.slice(0, 4_000)
    |> String.split(~r/\r?\n/u)
    |> Enum.reject(&heading?/1)
    |> Enum.map(&plain_line/1)
    |> Enum.find(&(String.length(&1) >= 8 and not String.ends_with?(&1, ":") and not skip.(&1)))
    |> case do
      nil ->
        nil

      line ->
        line
        |> sentence_head()
        |> scrub(roots(roots))
        |> blank_nil()
        |> then(&(&1 && clip(&1, max)))
    end
  end

  def first_sentence(_, _, _, _), do: nil

  @openers [
    "i'll",
    "i will",
    "let me",
    "i'm going to",
    "i am going to",
    "first,",
    "first i",
    "starting",
    "i need to",
    "i should",
    "looking at",
    "let's",
    "now i",
    "next,",
    "i can see"
  ]

  @doc """
  pass75: a sentence that narrates what the agent is about to do ("I'll start
  by…", "Let me check…"), after any leading markdown marks.
  """
  @spec narration?(String.t()) :: boolean()
  def narration?(s) do
    s =
      s
      |> String.replace(~r/\A[*#>\-\s]+/u, "")
      |> String.replace("’", "'")
      |> String.downcase()

    Enum.any?(@openers, &String.starts_with?(s, &1))
  end

  @doc """
  pass75: the last real sentence of a report's tail (its conclusion): the
  first fragment is dropped (the tail starts mid-sentence), narration and the
  engine's "Stopped after" notice are skipped. ≤ 160 bytes, or nil.
  """
  @spec last_sentence(String.t() | nil) :: String.t() | nil
  def last_sentence(tail) when is_binary(tail) do
    if String.trim(tail) == "" do
      nil
    else
      tail
      |> String.split(~r/(?<=[.!?])\s+|\n+/u)
      |> Enum.drop(1)
      |> Enum.map(&String.trim/1)
      |> Enum.reverse()
      |> Enum.find(fn sentence ->
        String.length(sentence) >= 8 and not String.ends_with?(sentence, ":") and
          not narration?(sentence) and
          not String.starts_with?(sentence, ["_(Stopped after", "Stopped after"])
      end)
      |> then(&(&1 && clip(&1, @finding_bytes)))
    end
  end

  def last_sentence(_), do: nil

  # A heading, a rule or a bold-only label names a section; it is no finding.
  defp heading?(line) do
    line = String.trim(line)

    String.starts_with?(line, "#") or String.match?(line, ~r/^([-*_=]\s*){3,}$/u) or
      String.match?(line, ~r/^\*\*[^*]+\*\*:?$/u)
  end

  defp plain_line(line) do
    line
    |> String.replace(~r/^\s*(?:#+|[-*+>]|\d+[.)])\s+/u, "")
    |> String.replace(~r/\*\*|__|`/u, "")
    |> String.trim()
  end

  # pass72 G12 (QA Q13): "…going on here: 1. The first…" is a list, not a
  # sentence that ends at "1.": the head stops before the colon.
  defp sentence_head(line) do
    case Regex.run(~r/^(.+?)(?<![\s(]\d)(?<![\s(]\d\d)([.!?])(?:\s|$)/u, line) do
      [_, head, mark] -> list_head(head <> mark, line)
      _ -> list_head(line, line)
    end
  end

  defp list_head(head, line) do
    case Regex.run(~r/^(.+?):\s+\d{1,2}[.)]\s/u, line) do
      [_, before] when byte_size(before) < byte_size(head) -> before
      _ -> head
    end
  end

  defp blank_nil(""), do: nil
  defp blank_nil(text), do: text

  @doc "Cut `text` to at most `max` bytes on a character boundary, with `…` when cut."
  def clip(text, max) when is_binary(text) do
    if byte_size(text) <= max do
      text
    else
      text |> take_bytes(max - 3) |> String.trim_trailing() |> Kernel.<>("…")
    end
  end

  def clip(_, _), do: ""

  defp take_bytes(text, max) do
    text
    |> String.codepoints()
    |> Enum.reduce_while({[], 0}, fn cp, {acc, size} ->
      if size + byte_size(cp) <= max,
        do: {:cont, {[cp | acc], size + byte_size(cp)}},
        else: {:halt, {acc, size}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp newest_first(ops),
    do: Enum.sort_by(ops, &(ms(&1.started_at) || 0), :desc)

  defp decode(text) when is_binary(text) and byte_size(text) <= 65_536 do
    case Jason.decode(text) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp decode(_), do: %{}

  defp roots(nil), do: []

  defp roots(roots) when is_list(roots),
    do:
      roots
      |> Enum.filter(&(is_binary(&1) and byte_size(&1) > 1))
      |> Enum.map(&String.trim_trailing(&1, "/"))
      |> Enum.uniq()
      |> Enum.sort_by(&byte_size/1, :desc)
end
