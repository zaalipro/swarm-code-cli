defmodule SwarmCode.Daemon.Service.ConversationActs do
  @moduledoc """
  The changes behind the /sessions page (`conversations.act`): rename, pin, archive,
  fork, export and delete, for one session or for up to a hundred.

  `run/4` runs in a job of the backend. Each session is done or refused on its own,
  one after the other, and doing it twice changes nothing more, so a job that was cut
  short can be asked again (a fork and an export make another copy).

  `blocked/2` says why a session cannot be deleted now; `/delete` asks it too.
  """
  require Logger

  import Ecto.Query

  alias SwarmCode.Daemon.Serve.Claim
  alias SwarmCode.Daemon.Service.{ConversationExport, ConversationPages, LiveRuns}
  alias SwarmCode.Domain.Conversations.{Message, Run}
  alias SwarmCode.Domain.{Conversations, Repo}

  # As the desktop's `Conversations.set_archived/2`: work that is not over.
  @unfinished ~w(running paused waiting_user)

  @type reason :: :running | :queued | :held | :open | :gone | :failed

  @typedoc """
  What only the backend knows, read before the job starts: the session it shows
  (`current_id`), those whose queued prompts it holds (`queued`), the one its `!cmd`
  runs in (`shell`), and whether sessions are claimed (`ncode serve`).
  """
  @type facts :: %{
          current_id: String.t(),
          queued: MapSet.t(String.t()),
          shell: String.t() | nil,
          claims?: boolean()
        }

  @type result :: %{
          done: non_neg_integer(),
          refused: [{String.t(), reason()}],
          made: [String.t()],
          deleted: [String.t()],
          # Of an export: the file, or the folder all its files are in.
          path: String.t() | nil
        }

  @spec run(String.t(), [String.t()], String.t() | nil, facts()) :: result()
  def run(action, ids, title, facts) do
    outcomes = Enum.map(ids, &{&1, safely(action, &1, title, facts)})
    done = for {id, {:ok, value}} <- outcomes, do: {id, value}

    %{
      done: length(done),
      refused: for({id, {:error, reason}} <- outcomes, do: {id, reason}),
      made: if(action == "fork", do: Enum.map(done, &elem(&1, 1)), else: []),
      deleted: if(action == "delete", do: Enum.map(done, &elem(&1, 0)), else: []),
      path: if(action == "export", do: done |> Enum.map(&elem(&1, 1)) |> place())
    }
  end

  @doc "What the outcome of `conversations.act` says of `result`."
  @spec body(result()) :: map()
  def body(result),
    do: %{
      "kind" => "conversations",
      "done" => result.done,
      "refused" =>
        for({id, reason} <- result.refused, do: %{"id" => id, "reason" => "#{reason}"}),
      "path" => result.path
    }

  defp place([file]), do: file

  defp place(files) do
    case files |> Enum.map(&Path.dirname/1) |> Enum.uniq() do
      [folder] -> folder
      _none_or_several -> nil
    end
  end

  # A database that refuses a write raises; the other sessions still have their turn.
  defp safely(action, id, title, facts) do
    act(action, id, title, facts)
  rescue
    error -> failed(action, inspect(error.__struct__))
  catch
    :exit, _reason -> failed(action, "exit")
  end

  defp failed(action, why) do
    Logger.warning("conversations.act: #{action} failed for one session (#{why})")
    {:error, :failed}
  end

  defp act(action, id, title, facts) do
    with {:ok, conversation} <- ConversationPages.fetch(id),
         {:ok, value} <- change(action, conversation, title, facts) do
      {:ok, value}
    else
      {:error, :not_found} -> {:error, :gone}
      {:error, reason} when reason in [:running, :queued, :held, :open] -> {:error, reason}
      {:error, %Ecto.Changeset{}} -> failed(action, "Ecto.Changeset")
      {:error, reason} when is_atom(reason) -> failed(action, inspect(reason))
      {:error, _reason} -> failed(action, "error")
    end
  end

  defp change("rename", conversation, title, _facts),
    do: Conversations.arrange(conversation.id, %{title: title})

  defp change("pin", conversation, _title, _facts),
    do: Conversations.set_pinned(conversation.id, true)

  defp change("unpin", conversation, _title, _facts),
    do: Conversations.set_pinned(conversation.id, false)

  defp change("archive", conversation, _title, _facts),
    do: Conversations.set_archived(conversation.id, true)

  defp change("unarchive", conversation, _title, _facts),
    do: Conversations.set_archived(conversation.id, false)

  # Every message, as `/fork`.
  defp change("fork", conversation, _title, _facts) do
    newest =
      Repo.one(
        from(m in Message, where: m.conversation_id == ^conversation.id, select: max(m.position))
      )

    with {:ok, fork} <- Conversations.fork(conversation, (newest || 0) + 1), do: {:ok, fork.id}
  end

  defp change("export", conversation, _title, _facts), do: ConversationExport.write(conversation)

  defp change("delete", conversation, _title, facts) do
    cond do
      conversation.id == facts.current_id -> {:error, :open}
      reason = blocked(conversation.id, facts) -> {:error, reason}
      facts.claims? -> delete_claimed(conversation)
      true -> Conversations.delete(conversation)
    end
  end

  # Under `ncode serve` no other session may open it, or start work there, while it
  # goes: this process holds it. What waits there is asked again under the claim.
  defp delete_claimed(conversation) do
    case Claim.take(conversation.id) do
      :ok ->
        try do
          if reason = unfinished(conversation.id),
            do: {:error, reason},
            else: Conversations.delete(conversation)
        after
          Claim.release(conversation.id)
        end

      {:error, _held} ->
        {:error, :held}
    end
  end

  @doc """
  Why session `id` is not deleted now: work that is running, paused or waiting for you
  (a pending compaction and this session's `!cmd` too), or messages in its queue.
  """
  @spec blocked(String.t(), facts()) :: :running | :queued | nil
  def blocked(id, facts) do
    cond do
      facts.shell == id -> :running
      reason = unfinished(id) -> reason
      MapSet.member?(facts.queued, id) -> :queued
      true -> nil
    end
  end

  defp unfinished(id) do
    # A paused run of a folded turn waits for nobody: no screen shows it any more.
    unfinished =
      from(r in Run,
        where: r.conversation_id == ^id and r.status in @unfinished,
        where: r.status == "running" or is_nil(r.superseded_at)
      )

    cond do
      # A workflow's row ends before its process, which may still start the next turn.
      Enum.any?(LiveRuns.all(), &(&1.conversation_id == id and Process.alive?(&1.pid))) ->
        :running

      LiveRuns.chains(id) != [] ->
        :running

      Repo.exists?(unfinished) ->
        :running

      Claim.queued?(id) ->
        :queued

      true ->
        nil
    end
  end
end
