defmodule SwarmCode.Daemon.Serve.Claim do
  @moduledoc """
  pass 89a: one backend of `ncode serve` per conversation (Open question 3).

  A backend started with `claim_conversation: true` registers
  `{:serve_conversation, id}` in `SwarmCode.Domain.Registry` (unique keys) for
  the conversation it holds. A second backend of that conversation, and a
  switch into it, is refused. The registry drops a claim when its holder ends,
  so a crashed or stopped backend frees its conversation.

  A session with its own approval mode (`-p --approval`) is also refused a
  conversation with stored queued prompts: its drain would start them under
  that mode.
  """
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

      Keyword.get(opts, :own_policy?, false) and Conversations.queued?(conversation_id) ->
        {:error, :queued}

      true ->
        :ok
    end
  end

  @doc "`check/2` as a boolean."
  @spec available?(String.t(), keyword()) :: boolean()
  def available?(conversation_id, opts \\ []), do: check(conversation_id, opts) == :ok

  @doc "Claims `conversation_id` for the calling process."
  @spec take(String.t(), keyword()) :: :ok | {:error, :busy | :queued}
  def take(conversation_id, opts \\ []) when is_binary(conversation_id) do
    with :ok <- check(conversation_id, opts) do
      if holder(conversation_id) == self() do
        :ok
      else
        case Registry.register(@registry, {:serve_conversation, conversation_id}, nil) do
          {:ok, _owner} -> :ok
          {:error, {:already_registered, _pid}} -> {:error, :busy}
        end
      end
    end
  end

  @doc "Lets `conversation_id` go (the calling process's claim only)."
  @spec release(String.t()) :: :ok
  def release(conversation_id) when is_binary(conversation_id),
    do: Registry.unregister(@registry, {:serve_conversation, conversation_id})

  @doc "The process holding `conversation_id`, or nil."
  @spec holder(String.t()) :: pid() | nil
  def holder(conversation_id) when is_binary(conversation_id) do
    case Registry.lookup(@registry, {:serve_conversation, conversation_id}) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end
end
