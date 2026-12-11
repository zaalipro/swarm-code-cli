defmodule SwarmCode.Daemon.Serve.Claim do
  @moduledoc """
  pass 89a: one backend of `ncode serve` per conversation (Open question 3).

  A backend started with `claim_conversation: true` registers
  `{:serve_conversation, id}` in `SwarmCode.Domain.Registry` (unique keys) for
  the conversation it holds. A second backend of that conversation, and a
  switch into it, is refused. The registry drops a claim when its holder ends,
  so a crashed or stopped backend frees its conversation.

  A session with its own approval mode (`-p --approval`) is also refused a
  conversation with stored queued prompts, or with prompts a stopped backend
  journaled and could not store yet (`QueueRecovery.pending?/1`): its drain
  would start them under that mode. Callers run `QueueRecovery.restore/0`
  first, so a journal the database can take is stored and counted as queued.
  The journal is read before the database (a restore stores a journal's
  prompts before it removes the journal, so one moving between the two reads
  is seen in one of them), and `take/2` asks under the claim it has just
  registered: no other serve backend can start or journal that queue then.

  A backend keeps the claim of a conversation it switched away from while it
  still drains that conversation's queue (`PersistedBackend`), so one backend
  can hold several claims for a while.
  """
  alias SwarmCode.Daemon.Service.QueueRecovery
  alias SwarmCode.Domain.Conversations

  @registry SwarmCode.Domain.Registry

  @doc "Whether the calling process could claim `conversation_id` now (no write)."
  @spec check(String.t(), keyword()) :: :ok | {:error, :busy | :queued}
  def check(conversation_id, opts \\ []) when is_binary(conversation_id) do
    holder = holder(conversation_id)

    cond do
      holder == self() ->
        :ok

      is_pid(holder) ->
        {:error, :busy}

      queued?(conversation_id, opts) ->
        {:error, :queued}

      true ->
        :ok
    end
  end

  @doc "`check/2` as a boolean."
  @spec available?(String.t(), keyword()) :: boolean()
  def available?(conversation_id, opts \\ []), do: check(conversation_id, opts) == :ok

  @doc """
  Claims `conversation_id` for the calling process. An own policy's queue
  check runs once the claim is registered (it is let go again when the
  conversation is queued), so a prompt cannot be stored or journaled for it
  by another serve backend between the check and the claim.
  """
  @spec take(String.t(), keyword()) :: :ok | {:error, :busy | :queued}
  def take(conversation_id, opts \\ []) when is_binary(conversation_id) do
    if holder(conversation_id) == self() do
      :ok
    else
      case Registry.register(@registry, {:serve_conversation, conversation_id}, nil) do
        {:ok, _owner} ->
          if queued?(conversation_id, opts) do
            :ok = release(conversation_id)
            {:error, :queued}
          else
            :ok
          end

        {:error, {:already_registered, _pid}} ->
          {:error, :busy}
      end
    end
  end

  defp queued?(conversation_id, opts),
    do: Keyword.get(opts, :own_policy?, false) and queued?(conversation_id)

  @doc """
  Whether `conversation_id` has prompts waiting: stored, or journaled and not
  stored yet. The journal is read first, then the database:
  `QueueRecovery.hand_over/2` stores a journal's prompts before it removes
  the journal.
  """
  @spec queued?(String.t()) :: boolean()
  def queued?(conversation_id) when is_binary(conversation_id),
    do: QueueRecovery.pending?(conversation_id) or Conversations.queued?(conversation_id)

  @doc "Lets `conversation_id` go (the calling process's claim only)."
  @spec release(String.t()) :: :ok
  def release(conversation_id) when is_binary(conversation_id),
    do: Registry.unregister(@registry, {:serve_conversation, conversation_id})

  @doc """
  The live process holding `conversation_id`, or nil. The registry forgets a
  dead holder a moment after it ends (its partition hears the exit), so a
  holder that is gone already counts as none: a stop that has returned frees
  the conversation for the next open at once.
  """
  @spec holder(String.t()) :: pid() | nil
  def holder(conversation_id) when is_binary(conversation_id) do
    case Registry.lookup(@registry, {:serve_conversation, conversation_id}) do
      [{pid, _value}] -> if Process.alive?(pid), do: pid
      [] -> nil
    end
  end
end
