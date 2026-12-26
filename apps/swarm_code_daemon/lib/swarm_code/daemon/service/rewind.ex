defmodule SwarmCode.Daemon.Service.Rewind do
  @moduledoc """
  cli020 C16 (competitors-8, decision 4h): rewind the conversation, its files,
  or both, to before one of its turns.

  `turns/1` lists what can be rewound to: every user message of the
  conversation that is not superseded and not a steer (a steer carries the run
  it steers in both `run_id` and `reply_to_run_id`), newest first, at most 200,
  each with the turn number `Checkpoints.for_conversation/2` gives its run
  (every run of the conversation, superseded ones included, by start, from 1)
  and how many files that turn changed.

  `run/4` rewinds to before a message, in this order: (1) stop the live runs
  of the conversation launched at or after it, all at once, and wait for them
  together, 10 s at most, until each has written its last rows and changes no
  file any more, and so for a run that was stopped before and can still change
  one, or whose background commands are still being ended; a run launched
  meanwhile is stopped within the same time, and whatever does not end in time
  refuses the rewind; (2) for `:both`/`:conversation`, supersede the message and
  everything after it (`Conversations.supersede_from/2`); (3) for `:both`/`:files`,
  `Checkpoints.restore_run_report/2` for the message's run (or the first later
  run with checkpoints), which takes every file of that turn or a later one back
  to its earliest snapshot and records the "Rewound N file(s)…" message. The
  answer carries the message's text and images so they can go back into the
  composer (nil text for `:files`).

  Everything here reads and writes the Repo. `turns/1` is read by a job; `run/4`
  runs inside the backend, which answers nothing else until it is over.
  """
  import Ecto.Query, only: [from: 2]
  alias SwarmCode.Daemon.Service.RunProcesses
  alias SwarmCode.Domain.{Checkpoints, Conversations, Engine, Repo}
  alias SwarmCode.Domain.Conversations.{Message, Run}
  alias SwarmCode.Domain.Engine.RunServer
  alias SwarmCode.Domain.Tools.BackgroundProcs

  @limit 200
  @stop_wait_ms 10_000

  @doc "The turns of `conversation_id` that can be rewound to, newest first."
  @spec turns(String.t()) :: [map()]
  def turns(conversation_id) do
    runs = Conversations.list_runs(conversation_id)
    numbers = turn_numbers(runs)

    files =
      conversation_id
      |> Checkpoints.for_conversation(runs)
      |> Map.new(&{&1.run_id, length(&1.files)})

    conversation_id
    |> user_messages()
    |> Enum.map(fn m ->
      %{
        message_id: m.id,
        position: m.position,
        turn: m.run_id && numbers[m.run_id],
        prompt: prompt_line(m.prompt),
        at: m.inserted_at && DateTime.to_unix(m.inserted_at, :millisecond),
        run_id: m.run_id,
        files: (m.run_id && Map.get(files, m.run_id)) || 0
      }
    end)
  end

  # `Checkpoints.for_conversation/2`'s numbering: every run, by start, from 1.
  defp turn_numbers(runs) do
    runs
    |> Enum.sort_by(&(&1.started_at || &1.inserted_at), DateTime)
    |> Enum.with_index(1)
    |> Map.new(fn {run, n} -> {run.id, n} end)
  end

  defp user_messages(conversation_id) do
    Repo.all(
      from(m in Message,
        where:
          m.conversation_id == ^conversation_id and m.role == "user" and
            is_nil(m.superseded_at) and
            not (not is_nil(m.reply_to_run_id) and m.run_id == m.reply_to_run_id),
        order_by: [desc: m.position],
        limit: @limit,
        select: %{
          id: m.id,
          position: m.position,
          run_id: m.run_id,
          inserted_at: m.inserted_at,
          prompt: fragment("substr(coalesce(?, ''), 1, 512)", m.content)
        }
      )
    )
  end

  defp prompt_line(text) do
    text |> to_string() |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 120)
  end

  @doc "The newest user message that can be rewound to (`/undo`), or nil."
  @spec newest(String.t()) :: String.t() | nil
  def newest(conversation_id) do
    case user_messages(conversation_id) do
      [m | _] -> m.id
      [] -> nil
    end
  end

  @doc """
  Rewinds `conversation` to before `message_id` (`scope` `:both`,
  `:conversation` or `:files`): `{:ok, %{text, attachments, restored,
  skipped, superseded}}` or `{:error, reason}` (`:not_found`, `:busy` while a
  compaction runs, `:database_busy`, or a restore sentence when the files
  could not be put back; `superseded` says whether the conversation part was
  already done). `stop_wait_ms:` is how long the runs may take to end.
  """
  @spec run(struct(), String.t(), :both | :conversation | :files, keyword()) ::
          {:ok, map()} | {:error, term()}
  def run(conversation, message_id, scope, opts \\ [])
      when scope in [:both, :conversation, :files] do
    wait = Keyword.get(opts, :stop_wait_ms, @stop_wait_ms)

    with %Message{} = message <- target(conversation.id, message_id),
         :ok <- stop_later_runs(conversation.id, message, deadline(wait)) do
      superseded? = scope in [:both, :conversation]

      with :ok <- if(superseded?, do: supersede(conversation, message, wait), else: :ok),
           {:ok, restored, skipped} <- restore(conversation.id, message, scope) do
        {:ok,
         %{
           text: if(superseded?, do: message.content),
           attachments: if(superseded?, do: message.attachments || [], else: []),
           restored: restored,
           skipped: skipped,
           superseded: superseded?
         }}
      else
        {:error, reason} when superseded? -> {:error, {:restore_failed, reason, :superseded}}
        {:error, reason} -> {:error, reason}
      end
    else
      nil -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  @doc "Whether `message_id`, one a fork copied (those have no run), was rewound away."
  @spec copy_gone?(String.t(), String.t()) :: boolean()
  def copy_gone?(conversation_id, message_id) do
    Repo.exists?(
      from(m in Message,
        where: m.id == ^message_id and m.conversation_id == ^conversation_id,
        where: is_nil(m.run_id) and not is_nil(m.superseded_at)
      )
    )
  end

  defp target(conversation_id, message_id) do
    Repo.one(
      from(m in Message,
        where:
          m.id == ^message_id and m.conversation_id == ^conversation_id and m.role == "user" and
            is_nil(m.superseded_at)
      )
    )
  rescue
    Ecto.Query.CastError -> nil
  end

  defp live_runs(conversation_id) do
    case Engine.running_runs(conversation_id) do
      [] -> []
      ids -> Repo.all(from(r in Run, where: r.id in ^ids))
    end
  end

  # (1) Every live run launched at or after the message stops first, and one that
  # is over but still writes is waited for. A run can launch another one before its
  # stop reaches it, so they are looked for again until none is left. A compaction
  # is never cut short.
  defp stop_later_runs(conversation_id, message, deadline) do
    live = live_runs(conversation_id)
    live_ids = Enum.map(live, & &1.id)

    runs =
      Repo.all(
        from(r in Run,
          where: r.conversation_id == ^conversation_id,
          select: {r.id, r.inserted_at}
        )
      )

    later =
      for {id, at} <- runs,
          id == message.run_id or DateTime.compare(at, message.inserted_at) != :lt,
          id in live_ids or RunProcesses.writing?(id),
          do: id

    cond do
      Enum.any?(live, &(&1.kind == "compact")) ->
        {:error, :busy}

      later == [] ->
        await_background(deadline)

      true ->
        with :ok <- stop(conversation_id, later, deadline),
             do: stop_later_runs(conversation_id, message, deadline)
    end
  end

  # All of them are asked before any is waited for: one that is slow to end does
  # not let the others go on writing meanwhile. One whose server is
  # gone takes no notice.
  defp stop(conversation_id, ids, deadline) do
    Enum.each(ids, &RunServer.stop_async/1)
    wait_stopped(conversation_id, ids, deadline)
  end

  # A run's server ends after its last rows are written, and what the run was doing
  # in the project can end after that: the files are put back only then.
  defp wait_stopped(conversation_id, ids, deadline) do
    live = Engine.running_runs(conversation_id)

    cond do
      not Enum.any?(ids, &(&1 in live or RunProcesses.writing?(&1))) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :busy}

      true ->
        receive do
        after
          50 -> wait_stopped(conversation_id, ids, deadline)
        end
    end
  end

  # A stop ends what the run left in the background in processes of their own. They
  # are waited for all together, those of other runs too.
  defp await_background(deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)
    with {:error, :timeout} <- BackgroundProcs.await_reapers(left), do: {:error, :busy}
  end

  defp deadline(wait), do: System.monotonic_time(:millisecond) + wait

  # (2) F2's `Conversations.supersede_from/2` (synced at desktop 7b8f379f):
  # this message, every later one and the runs they launched. A paused workflow
  # among them can have come back by itself since (1) read the live runs; one
  # that comes back from now on sees the mark (`Daemon.WorkflowWatchdog`).
  defp supersede(conversation, message, wait) do
    with {:ok, runs} <- Conversations.supersede_from(conversation, message) do
      live = Engine.running_runs(conversation.id)
      again = for run <- runs, run.id in live, do: run.id
      until = deadline(wait)

      with :ok <- stop(conversation.id, again, until),
           :ok <- await_background(until) do
        :ok
      else
        {:error, :busy} -> {:error, "A workflow of that turn is still stopping."}
      end
    end
  end

  # (3) The files: the message's run, or the first later run with checkpoints.
  defp restore(_conversation_id, _message, :conversation), do: {:ok, 0, []}

  defp restore(conversation_id, message, _scope) do
    runs = Conversations.list_runs(conversation_id)
    numbers = turn_numbers(runs)
    with_files = Checkpoints.for_conversation(conversation_id, runs)
    from_turn = (message.run_id && numbers[message.run_id]) || turn_after(runs, numbers, message)

    candidate =
      with_files
      |> Enum.filter(&(is_binary(&1.run_id) and from_turn != nil and &1.turn >= from_turn))
      |> Enum.min_by(& &1.turn, fn -> nil end)

    case candidate do
      nil ->
        {:ok, 0, []}

      %{run_id: run_id} ->
        case Checkpoints.restore_run_report(conversation_id, run_id) do
          {:ok, %{restored: n, skipped: skipped}} ->
            {:ok, n, Enum.map(skipped, fn {path, reason} -> "#{path} (#{reason})" end)}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  # A message that launched no run: the first run started after it.
  defp turn_after(runs, numbers, message) do
    runs
    |> Enum.filter(&(DateTime.compare(&1.inserted_at, message.inserted_at) != :lt))
    |> Enum.map(&numbers[&1.id])
    |> Enum.min(fn -> nil end)
  end
end
