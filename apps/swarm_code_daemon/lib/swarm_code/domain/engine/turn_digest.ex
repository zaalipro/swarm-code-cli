defmodule SwarmCode.Domain.Engine.TurnDigest do
  @moduledoc """
  What an earlier chat turn did, as a short note in the history of later turns.

  Between turns the history is the text of the messages. Which files a turn read
  and changed, what its commands ended with and the error it failed with are in
  its operation rows only. `Prompts.history_to_messages/2` marks the answer of
  every turn with its run (`turn_digest:`), an empty answer too, and the agent
  that receives the history turns the marks into notes in its own process, before
  its first think step (`expand/2`), as `Engine.ResearchContext` does for reports.

  A note is the same text in every later turn, so the provider's prompt cache
  holds. It is made from what the operations of an ended run recorded, in a fixed
  order, and says what was done then, not how the files are now: a rewind, a
  checkpoint that is gone or a dismissed marker changes nothing in it. Only a
  storage cleanup does, once: it empties old operations, and the exit codes and
  the names of a batch edit go with them. For the same reason the oldest notes go
  in blocks of twenty turns and not one with every new turn.

  It names files and commands and gives exit codes. What a tool printed is not in it.
  """
  import Ecto.Query, only: [from: 2]

  alias SwarmCode.Domain.Conversations.{Node, Run}
  alias SwarmCode.Domain.Engine.Context
  alias SwarmCode.Domain.{Repo, Tools}

  # Bytes, so that the characters and the token estimate are bounded with them.
  @max_bytes 1_600
  @changed_bytes 380
  @commands_bytes 330
  @other_bytes 130
  @not_done_bytes 110
  @error_bytes 200
  @item_bytes 100

  @block 20

  @head "[Note from the app, not from the user: what was done in the turn before this note. " <>
          "Its tool results are gone and the files may have changed since, so read again what " <>
          "you need. Do not answer this note and never write one.]"
  @foot "[End of the note from the app]"

  @edits ~w(write_file edit_file edit_files move_file delete_file)
  # The operations that are named by the file in their title.
  @paths ["read_file" | @edits -- ["edit_files"]]

  @doc "The most bytes one note takes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  The messages with a note after each marked answer whose turn has ended and used
  tools. The marks are dropped, and so is a marked answer without text. `root` is
  the project's folder: paths inside it are written relative to it.

  With `{room, block}`, in tokens, only the newest notes are there, `room` of them
  at most. The older ones go `block` tokens at a time, so that what is left is the
  same in the next turns too; a `block` of 1 keeps all that fit.
  """
  @spec expand([map()], String.t() | nil, {integer(), pos_integer()} | :infinity) :: [map()]
  def expand(messages, root, room \\ :infinity) do
    case for(%{turn_digest: id} <- messages, uniq: true, do: id) do
      [] ->
        messages

      ids ->
        runs = ended_runs(ids)
        ids = ids |> Enum.filter(&is_map_key(runs, &1)) |> newest()
        put_notes(messages, ids |> notes(runs, root) |> within(ids, room))
    end
  end

  # 20 to 39 ended turns: the first of them only changes with every twentieth turn. One that is
  # still running does not count, or its start would take twenty notes away.
  defp newest(ids), do: Enum.drop(ids, max(div(length(ids), @block) - 1, 0) * @block)

  defp within(notes, _ids, :infinity), do: notes

  defp within(notes, ids, {room, block}) do
    sizes =
      for id <- ids,
          note = notes[id],
          do: {id, Context.estimate_tokens([%{role: "user", content: note}])}

    over = Enum.sum(for {_id, size} <- sizes, do: size) - room
    goes = if over > 0, do: ceil(over / block) * block, else: 0

    {dropped, _goes} =
      Enum.flat_map_reduce(sizes, goes, fn {id, size}, left ->
        {if(left > 0, do: [id], else: []), left - size}
      end)

    # What the last turn did is the one that is worth the most.
    case List.last(sizes) do
      {newest, size} when size <= room -> Map.drop(notes, dropped -- [newest])
      _too_large_or_none -> Map.drop(notes, dropped)
    end
  end

  # From the back, so that a note stands behind the last message of its run.
  defp put_notes(messages, notes) do
    messages
    |> Enum.reverse()
    |> Enum.flat_map_reduce(notes, fn message, notes ->
      {id, message} = Map.pop(message, :turn_digest)
      {note, notes} = Map.pop(notes, id)
      note = if note, do: [%{role: "user", content: note}], else: []
      message = if id && message.content == "", do: [], else: [message]
      {note ++ message, notes}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # ------------------------------------------------------------------ the rows

  # The turns among `ids` that have ended, with how they did.
  defp ended_runs(ids) do
    query =
      from(r in Run,
        left_join: root in Node,
        on: root.id == r.root_node_id and r.status == "failed",
        where: r.id in ^ids and r.kind == "chat" and r.status in ~w(done failed stopped),
        where: not is_nil(r.root_node_id),
        select:
          {r.id,
           %{
             status: r.status,
             error_kind: r.error_kind,
             error: fragment("substr(?, 1, 400)", root.error)
           }}
      )

    query |> read() |> Map.new()
  end

  # One query for all the turns, by the index on the run. A title can be as long as what the
  # model asked for and a result 20,000 characters: only the start is read, and only of the
  # operations that need it. The others are counted by the database, one row for each kind, so
  # a turn with thousands of searches is no more to read than one with a few.
  # Everything is the main agent's own work but the edits: those of an implementer
  # are changes of the turn too.
  defp notes([], _runs, _root), do: %{}

  defp notes(ids, runs, root) do
    query =
      from(n in Node,
        join: r in Run,
        on: r.id == n.run_id,
        where: n.run_id in ^ids and n.kind == "op",
        where:
          (n.parent_id == r.root_node_id and n.op_type not in ~w(llm compact)) or
            n.op_type in @edits,
        group_by: [
          n.run_id,
          n.op_type,
          n.status,
          selected_as(:own_op),
          selected_as(:named),
          selected_as(:refusal),
          selected_as(:outcome),
          # Each command has its own place in the note, and each batch its own names.
          fragment("CASE WHEN ? IN ('run_command', 'edit_files') THEN ? END", n.op_type, n.id)
        ],
        # By the last time: what became of a file is what was done to it last.
        order_by: [asc: max(n.position), asc: max(n.id)],
        select: %{
          run_id: n.run_id,
          op_type: n.op_type,
          status: n.status,
          count: count(n.id),
          own?: selected_as(n.parent_id == r.root_node_id, :own_op),
          title:
            selected_as(
              fragment(
                """
                CASE
                  WHEN ? = 'mcp' THEN substr(substr(?, 1, instr(? || ' — ', ' — ') - 1), 1, 200)
                  WHEN ? = 'run_command' THEN substr(?, 1, 120)
                  WHEN ? = 'edit_files' THEN substr(?, 1, 40)
                  WHEN ? = 'done' AND ? AND length(?) <= 4200 THEN ?
                  ELSE ''
                END
                """,
                n.op_type,
                n.title,
                n.title,
                n.op_type,
                n.title,
                n.op_type,
                n.title,
                n.status,
                n.op_type in @paths,
                n.title,
                n.title
              ),
              :named
            ),
          error:
            selected_as(
              fragment("CASE ? WHEN 'run_command' THEN substr(?, 1, 32) END", n.op_type, n.error),
              :refusal
            ),
          # Of a move that was done the two names it was asked for: its title does not say where
          # the first one ends when a name has an arrow in it.
          result:
            selected_as(
              fragment(
                """
                CASE
                  WHEN ? = 'run_command' THEN substr(?, 1, 24)
                  WHEN ? = 'edit_files' THEN substr(?, 1, 4000)
                  WHEN ? = 'move_file' AND ? = 'done' AND json_valid(?)
                    THEN json_array(json_extract(?, '$.from'), json_extract(?, '$.to'))
                END
                """,
                n.op_type,
                n.result,
                n.op_type,
                n.result,
                n.op_type,
                n.status,
                n.input,
                n.input,
                n.input
              ),
              :outcome
            )
        }
      )

    for {id, ops} <- query |> read() |> Enum.group_by(& &1.run_id),
        into: %{},
        do: {id, note(runs[id], ops, root)}
  end

  # The notes help, a turn does not depend on them.
  defp read(query) do
    case Repo.retry(:turn_digest, fn -> Repo.all(query) end) do
      {:error, :database_busy} -> []
      rows -> rows
    end
  end

  # ------------------------------------------------------------------ the text

  defp note(run, ops, root) do
    {done, rest} = Enum.split_with(ops, &(&1.status == "done"))
    {files, unnamed} = edited(done, root)
    read = for %{op_type: "read_file"} = op <- done, do: path(op, root)
    read = read |> names() |> Enum.reject(&is_map_key(files, &1))

    other =
      for %{op_type: type} = op <- done, type not in ["read_file", "run_command" | @edits], do: op

    not_done = Enum.filter(rest, &(&1.own? and &1.op_type != "run_command"))

    changed = changed(files, unnamed)
    top = [@head, "Ended: " <> ended(run), list("Files changed with the edit tools: ", changed)]

    bottom = [
      commands(ops),
      list("Other tools: ", counts(other), @other_bytes),
      list("Not done (failed, refused or stopped): ", counts(not_done), @not_done_bytes),
      @foot
    ]

    # What was read comes last to the room there is, and gets all that is left. A changed file
    # whose name is not kept, or not clear, can be among it.
    only? = unnamed == 0 and not is_map_key(files, :unclear)
    label = if only?, do: "Files only read: ", else: "Files read: "
    left = @max_bytes - byte_size(join(top ++ bottom)) - 1
    join(top ++ [list(label, read, left)] ++ bottom)
  end

  defp join(lines), do: lines |> Enum.reject(&is_nil/1) |> Enum.join("\n")

  defp ended(%{status: "failed", error: error}) do
    case line(error) do
      "" -> "failed"
      text -> "failed: " <> front(text, @error_bytes)
    end
  end

  defp ended(%{status: "stopped"}), do: "stopped before it was finished"
  defp ended(%{error_kind: "turn_budget"}), do: "out of turns before it was finished"
  defp ended(_run), do: "finished"

  # What each file is told as: the last thing done to it, nil when a move says it. Every move is
  # told, so it has a key of its own beside those of its two files (`:unclear` where it is not
  # known which those are). And how many files a batch edit changed whose names are not known.
  defp edited(ops, root) do
    Enum.reduce(ops, {%{}, 0}, fn
      %{op_type: type} = op, {files, unnamed} when type in ~w(write_file edit_file) ->
        path = path(op, root)
        {Map.put(files, path, path), unnamed}

      %{op_type: "delete_file"} = op, {files, unnamed} ->
        path = path(op, root)
        {Map.put(files, path, path <> " (deleted)"), unnamed}

      %{op_type: "move_file"} = op, {files, unnamed} ->
        paths = op |> moved() |> Enum.map(&relative(&1, root))
        text = Enum.join(paths, " → ")
        # More than two are parts of two names, and nobody knows of which.
        ends = if match?([_, _], paths), do: Map.new(paths, &{&1, nil}), else: %{unclear: nil}
        {files |> Map.merge(ends) |> Map.put({:move, text}, text), unnamed}

      %{op_type: "edit_files"} = op, {files, unnamed} ->
        {paths, more} = batch(op, root)
        {Map.merge(files, Map.new(paths, &{&1, &1})), unnamed + more}

      _other, edited ->
        edited
    end)
  end

  # The names of a move, from what it was asked for. A cleanup takes that away, and then they are
  # the parts of its title.
  defp moved(op) do
    case Jason.decode(op.result || "") do
      {:ok, [from, to]} when is_binary(from) and is_binary(to) -> [from, to]
      _not_kept -> op |> argument() |> String.split(" → ")
    end
  end

  defp changed(files, unnamed) do
    named = files |> Map.delete("") |> Map.values() |> Enum.reject(&is_nil/1) |> names()

    case {unnamed, named} do
      {0, named} -> named
      {1, []} -> ["1 file (name not kept)"]
      {n, []} -> ["#{n} files (names not kept)"]
      {1, named} -> named ++ ["1 more file (name not kept)"]
      {n, named} -> named ++ ["#{n} more files (names not kept)"]
    end
  end

  # The title of a batch edit has the number of files and its result their names:
  # `edited 2 files (3 replacement(s)): lib/a.ex (2), lib/b.ex (1)`. A name can have a comma and
  # a number of its own, so the names are only taken when there are as many places to divide
  # the list as it has files: then every one of them is a real one.
  defp batch(op, root) do
    count =
      case Integer.parse(argument(op)) do
        {n, _files} -> n
        :error -> 0
      end

    with [_head, listed] <- String.split(op.result || "", ": ", parts: 2),
         [_all, listed] <- Regex.run(~r/\A(.+) \(\d+\)\z/s, listed),
         [first | more] = names when length(names) == count <-
           String.split(listed, ~r/ \(\d+\),(?= )/) do
      {Enum.map([first | Enum.map(more, fn " " <> name -> name end)], &relative(&1, root)), 0}
    else
      _not_certain -> {[], count}
    end
  end

  # The last commands say the most about where a turn got to, so the first ones go.
  defp commands(ops) do
    items = ops |> Enum.filter(&(&1.op_type == "run_command")) |> Enum.flat_map(&command/1)
    {shown, earlier} = fill(Enum.reverse(items), @commands_bytes - 30, "; ")
    shown = shown |> Enum.reverse() |> Enum.join("; ")

    cond do
      items == [] -> nil
      earlier > 0 -> "Commands: (#{earlier} earlier) " <> shown
      true -> "Commands: " <> shown
    end
  end

  # A look at a process that goes on says nothing new.
  defp command(%{title: "poll " <> _, result: "exit code pending" <> _}), do: []

  defp command(op) do
    text = op.title |> String.replace_prefix("run: ", "") |> mark_cut() |> lines()

    case outcome(op) do
      nil -> [front(text, @item_bytes)]
      outcome -> [front(text, @item_bytes) <> " (" <> outcome <> ")"]
    end
  end

  # A title holds the first 60 characters of a command.
  defp mark_cut(text), do: String.replace(text, ~r/\A(.{60})(?=\z| \(in .{1,40}\)\z)/su, "\\1…")

  defp outcome(%{error: "denied by user"}), do: "refused by the user, not run"
  defp outcome(%{status: "failed", error: "blocked by rule " <> _}), do: "blocked, not run"
  defp outcome(%{status: "failed", error: "hook blocked: " <> _}), do: "blocked, not run"
  # Only where `RunServer` has said so: a command can run before its row has anything of it.
  defp outcome(%{status: "stopped", error: "stopped before it was allowed"}),
    do: "stopped before it ran"

  defp outcome(%{status: status}) when status != "done", do: status
  defp outcome(%{result: "exit code pending" <> _}), do: "left running"
  defp outcome(%{result: "exit code unknown" <> _}), do: "exit code unknown"

  defp outcome(%{result: "exit code " <> rest}) do
    case Integer.parse(rest) do
      {code, _output} -> "exit #{code}"
      :error -> nil
    end
  end

  defp outcome(_op), do: nil

  defp counts(ops) do
    ops
    |> Enum.group_by(&tool/1, & &1.count)
    |> Enum.map(fn {name, counts} -> {name, Enum.sum(counts)} end)
    |> Enum.sort_by(fn {name, count} -> {-count, name} end)
    |> Enum.map(fn {name, count} -> "#{name} #{count}" end)
  end

  # The title of an MCP call is `server: tool — "first argument"`; the query left that out.
  defp tool(%{op_type: "mcp", title: title}), do: title |> line() |> front(60)

  defp tool(%{op_type: type}), do: type |> line() |> front(40)

  # ------------------------------------------------------------------- helpers

  defp path(op, root), do: op |> argument() |> relative(root)

  # A title is the tool's word and its argument: `read lib/a.ex`.
  defp argument(%{title: title}) do
    case String.split(title, " ", parts: 2) do
      [_word, argument] -> argument
      _word -> ""
    end
  end

  defp relative(path, root) do
    if is_binary(root) and path != "" and not String.starts_with?(path, "~"),
      do: root |> Tools.Path.relative(Path.expand(path, root)) |> name(),
      else: name(path)
  end

  # A file's name with every space in it: with one less it is another file's. What would end the
  # line or cannot be seen is a question mark, as `ls` writes it.
  defp name(path),
    do: path |> String.replace_invalid("?") |> String.replace(~r/[\p{Cc}\p{Zl}\p{Zp}]/u, "?")

  defp names(paths), do: paths |> Enum.reject(&(&1 == "")) |> Enum.uniq() |> Enum.sort()

  defp list(label, items, bytes \\ @changed_bytes)
  defp list(_label, [], _bytes), do: nil

  defp list(label, items, bytes) do
    # 13 bytes for " (+1234 more)".
    case items |> Enum.map(&back(&1, @item_bytes)) |> fill(bytes - byte_size(label) - 13, ", ") do
      {[], _left_out} -> nil
      {shown, 0} -> label <> Enum.join(shown, ", ")
      {shown, left_out} -> label <> Enum.join(shown, ", ") <> " (+#{left_out} more)"
    end
  end

  # The items that fit from the start, and how many do not.
  defp fill(items, bytes, separator) do
    {shown, _bytes} =
      Enum.reduce_while(items, {[], bytes + byte_size(separator)}, fn item, {shown, left} ->
        left = left - byte_size(item) - byte_size(separator)
        if left < 0, do: {:halt, {shown, left}}, else: {:cont, {[item | shown], left}}
      end)

    {Enum.reverse(shown), length(items) - length(shown)}
  end

  # One line, without control characters.
  defp line(nil), do: ""

  defp line(text) do
    text
    |> String.replace_invalid("")
    |> String.replace(~r/[\s\p{Cc}\p{Zl}\p{Zp}]+/u, " ")
    |> String.trim()
  end

  # A command on one line, with a mark between the lines it has: together they would be another
  # command. The spaces in it stay.
  defp lines(command) do
    command
    |> String.replace_invalid("")
    |> String.trim()
    |> String.replace(~r/\s*\R\s*/u, " ⏎ ")
    |> String.replace(~r/\p{Cc}+/u, " ")
  end

  # Cut to `bytes`, never inside a character: the start of a text, the end of a path.
  defp front(text, bytes) when byte_size(text) <= bytes, do: text

  defp front(text, bytes),
    do: (text |> binary_part(0, bytes - 3) |> String.replace_invalid("")) <> "…"

  defp back(text, bytes) when byte_size(text) <= bytes, do: text

  defp back(text, bytes) do
    kept = binary_part(text, byte_size(text) - (bytes - 3), bytes - 3)
    "…" <> String.replace_invalid(kept, "")
  end
end
