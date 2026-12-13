defmodule SwarmCode.Daemon.Service.QueueRecovery do
  @moduledoc """
  Review 1019 RC-3 (pass 77 C-BUG-5): the queued prompts a backend still holds in
  memory when it stops.

  A prompt popped off the stored queue whose start and put-back both failed is
  the only copy (`QueueState.held/1`). `hand_over/2` writes those prompts to an
  owner-private journal first (`<config dir>/queue-recovery/<conversation id>.json`,
  mode 0600, same-directory atomic replace), then tries to store them at the head
  of the conversation's queue again; the journal is removed when every prompt is
  stored, and rewritten with the ones that are not. `restore/0` runs when a
  backend starts and finishes what a stopped one could not: it hands the journal
  of every conversation over again, so a prompt is stored once the database is
  free and a crash between the two steps loses nothing.

  pass 89a (F116): a journal whose prompts were stored but that could not be
  removed is marked stored in this VM's memory (by the digest of its bytes, or
  how many of its first prompts still wait after a partial store whose rewrite
  failed), so no later hand-over in this VM stores them again; the next
  hand-over removes it. Across a restart the journal is at-least-once, as
  before.

  Phase gate A: a hand-over that could neither journal nor store some of the
  prompts it was given says which (`{:error, {:unsaved, texts}}`), so the
  caller keeps them (T4 F101). A journal folder that is not a folder, or
  cannot be read, holds no journal: it is logged once per folder (its path
  only) and nothing waits on it (T4 F123).

  Gate C: an unreadable journal whose folder refuses to let it be set aside is
  tried a few times, then is no journal either, said once per folder (Q4);
  "once" is an atomic check-and-set (Q5). Whoever stores a conversation's
  prompts tells the `ncode serve` backend holding it (`{:queue_stored, id}`),
  so they do not wait stored until its next turn (F115).
  """
  require Logger

  alias SwarmCode.Daemon.Files.AtomicReplace
  alias SwarmCode.Daemon.Serve.Claim
  alias SwarmCode.Domain.Conversations

  # The bounds of what is read back: a journal holds a handful of prompts.
  @max_bytes 16 * 1_024 * 1_024
  @max_texts 1_024

  @doc "The journal directory."
  @spec dir() :: Path.t()
  def dir, do: Path.join(SwarmCode.Domain.Paths.config_dir(), "queue-recovery")

  @doc """
  Stores `texts` (queue order) at the head of the stored queue of `conversation_id`,
  last first so they keep their order, and returns the ones that could not be stored,
  in queue order. A conversation that is gone has nothing left to wait for.
  """
  @spec store(String.t(), [String.t()]) :: [String.t()]
  def store(conversation_id, texts), do: put_back(Enum.reverse(texts), conversation_id)

  defp put_back([], _conversation_id), do: []

  defp put_back([text | earlier] = reversed, conversation_id) do
    case Conversations.requeue_head(conversation_id, text) do
      {:ok, _} -> put_back(earlier, conversation_id)
      {:error, :not_found} -> []
      {:error, _busy} -> Enum.reverse(reversed)
    end
  end

  @doc """
  Journals `texts` behind whatever the journal of `conversation_id` still holds, stores
  them, and leaves the journal with what could not be stored (no file when all were).

  pass 89a (F111): one hand-over of a conversation at a time. Under `ncode serve`
  several backends and the lobby's opens restore journals at once; without the lock
  a restore could read a journal another hand-over had just written and not yet
  stored, and both would store its prompts (`requeue_head/2` keeps no identity).
  The lock is local, per conversation, and its holder's end frees it.

  Phase gate A (T4 F101): `{:error, {:unsaved, texts}}` names the prompts of
  `texts` that are neither stored nor in the journal on disk (the journal
  could not be written, and the database refused them): the caller still
  holds the only copies. A journal's own prompts are never among them.
  """
  @spec hand_over(String.t(), [String.t()]) :: :ok | {:error, {:unsaved, [String.t()]}}
  def hand_over(conversation_id, texts) when is_binary(conversation_id) and is_list(texts) do
    :global.trans(
      {{__MODULE__, conversation_id}, self()},
      fn -> locked_hand_over(conversation_id, texts) end,
      [node()]
    )
  end

  defp locked_hand_over(conversation_id, texts) do
    {journaled, on_disk} = read(conversation_id)
    pending = journaled ++ texts

    if pending == [] do
      # Nothing left to store: a journal whose prompts are all stored goes now.
      if on_disk, do: remove(conversation_id, on_disk)
      :ok
    else
      # Write-ahead: the journal exists before the database is touched. A
      # failed write leaves the file as it was: `journaled` at its head.
      {file, written?} =
        case write(conversation_id, pending) do
          {:ok, written} -> {written, true}
          {:error, _} -> {on_disk, false}
        end

      unstored_on_disk = if written?, do: &length/1, else: &min(length(&1), length(journaled))

      case store(conversation_id, pending) do
        [] ->
          if file, do: remove(conversation_id, file)
          stored(conversation_id)
          :ok

        ^pending ->
          unsaved(written?, pending, journaled)

        rest ->
          stored(conversation_id)

          case write(conversation_id, rest) do
            {:ok, _written} ->
              :ok

            {:error, _} ->
              if file, do: mark(conversation_id, file, unstored_on_disk.(rest))
              unsaved(written?, rest, journaled)
          end
      end
    end
  end

  # Gate C (F115): prompts of `conversation_id` were stored. The `ncode serve`
  # backend holding that conversation (`Claim`), when it is not the caller,
  # is told (`{:queue_stored, id}`), so its drain takes them now rather than
  # at its next turn or restart. Outside a serve nothing holds a claim.
  defp stored(conversation_id) do
    case Claim.holder(conversation_id) do
      holder when is_pid(holder) and holder != self() ->
        send(holder, {:queue_stored, conversation_id})
        :ok

      _none ->
        :ok
    end
  rescue
    # No domain registry in this VM: no serve backend to tell.
    ArgumentError -> :ok
  end

  # What the journal on disk does not hold of the unstored prompts `rest` (a
  # prefix of the pending ones): with the write failed, the file still holds
  # the journal's own prompts only, at its head.
  defp unsaved(true = _written?, _rest, _journaled), do: :ok

  defp unsaved(false, rest, journaled) do
    case Enum.drop(rest, length(journaled)) do
      [] -> :ok
      texts -> {:error, {:unsaved, texts}}
    end
  end

  @doc """
  pass 89a: whether a journal of `conversation_id` still waits to be stored (a
  `restore/0` that met a busy database leaves it). Its prompts count as queued.
  A journal whose prompts were all stored but which could not be removed is not
  waiting (F116); an unreadable one is, until a hand-over sets it aside.
  """
  @spec pending?(String.t()) :: boolean()
  def pending?(conversation_id) when is_binary(conversation_id) do
    # GA2 (GA-13): the `:pending` seam hook, called before the journal is
    # read so a test can move the journal to the database deterministically
    # inside the read (pinning Claim.queued?/1's journal-first order).
    _ = seam(:pending)

    case Ecto.UUID.cast(conversation_id) do
      {:ok, ^conversation_id} ->
        case peek(conversation_id) do
          {:ok, [_ | _], _file} -> true
          {:ok, [], _file} -> false
          :none -> false
          :unreadable -> true
        end

      _ ->
        false
    end
  end

  @doc "Hands every journal in the directory over again (a backend start)."
  @spec restore() :: :ok
  def restore do
    case File.ls(dir()) do
      {:ok, names} ->
        for name <- names, id <- [conversation_id(name)], id != nil, do: hand_over(id, [])
        :ok

      {:error, :enoent} ->
        :ok

      {:error, _} ->
        folder_failed(dir())
        :ok
    end
  end

  # `<uuid>.json` and nothing else: a journal is found by its canonical name.
  defp conversation_id(name) do
    with ".json" <- Path.extname(name),
         id = Path.basename(name, ".json"),
         {:ok, ^id} <- Ecto.UUID.cast(id) do
      id
    else
      _ -> nil
    end
  end

  defp path(conversation_id), do: Path.join(dir(), conversation_id <> ".json")

  # The journal's file is named by the digest of its bytes (`{:ok, digest}`);
  # every write carries a fresh token, so two writes of the same prompts differ.
  defp write(conversation_id, texts) do
    directory = dir()

    body =
      Jason.encode!(%{
        "version" => 1,
        "conversation_id" => conversation_id,
        "texts" => texts,
        "token" => Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      })

    with :ok <- seam(:write),
         :ok <- File.mkdir_p(directory),
         :ok <- File.chmod(directory, 0o700),
         :ok <- set_aside_refused(conversation_id),
         :ok <- AtomicReplace.write(path(conversation_id), body, mode: 0o600) do
      # What the file holds now is what this write says; no earlier mark applies.
      unmark(conversation_id)
      forget_unreadable(conversation_id)
      {:ok, digest(body)}
    else
      {:error, reason} ->
        # The log line names the failure, never a prompt.
        Logger.error("queue recovery: the journal could not be written: " <> inspect(reason))
        {:error, reason}
    end
  end

  # F116: a journal whose prompts are all stored but that stays on disk (its
  # removal failed) is marked stored in memory by the digest of its bytes, so
  # neither a later hand-over nor `pending?/1` takes its prompts for unstored
  # ones and stores them again. The next hand-over removes it.
  defp remove(conversation_id, file) do
    case rm(path(conversation_id)) do
      {:error, reason} when reason != :enoent ->
        Logger.error("queue recovery: the journal could not be removed: " <> inspect(reason))
        mark(conversation_id, file, 0)

      _ ->
        unmark(conversation_id)
    end
  end

  # The test seam (like `Repo`'s `:busy_write_seam`): an arity-1 function called
  # with `:remove` before a journal is removed, with `:write` before one is
  # written, (GA2) with `:pending` at the start of `pending?/1`, and (gate C,
  # Q5) with `:once` between a once-only flag's read and its write; `{:error,
  # reason}` fails the `:remove`/`:write` steps (a `:pending` or `:once`
  # answer is ignored).
  defp rm(file), do: with(:ok <- seam(:remove), do: File.rm(file))

  defp seam(step) do
    case Application.get_env(:swarm_code_daemon, :queue_recovery_seam) do
      seam when is_function(seam, 1) -> seam.(step)
      _none -> :ok
    end
  end

  # T4 F123: a journal folder that is not a usable folder holds no journal.
  # Said once per folder (a serve has one), by its path only.
  defp folder_failed(directory) do
    if once?({__MODULE__, :folder_failed, directory}) do
      Logger.error(
        "queue recovery: the journal folder is not a folder that can be read " <>
          "(#{directory}); no journal is read from it"
      )
    end

    :ok
  end

  # Gate C (Q5): whether this call is the first in this VM to set `key`. The
  # read and the write of the flag are one step under a local lock (as
  # `hand_over/2` serializes a conversation's journal), so two callers that
  # meet the same failure at once cannot both see it unset. Only failure
  # paths ask, so the lock is rare.
  defp once?(key) do
    :global.trans(
      {{__MODULE__, :once}, self()},
      fn ->
        if :persistent_term.get(key, false) do
          false
        else
          _ = seam(:once)
          :persistent_term.put(key, true)
          true
        end
      end,
      [node()]
    )
  end

  # Whether the journal folder can be listed (`:enoent`: there is none yet).
  defp folder_ok?(directory) do
    case File.ls(directory) do
      {:ok, _names} -> true
      {:error, :enoent} -> true
      {:error, _reason} -> false
    end
  end

  # Only the first `unstored` prompts of the journal whose bytes have digest
  # `file` still wait to be stored (0: none).
  defp mark(conversation_id, file, unstored),
    do: :persistent_term.put({__MODULE__, :stored, conversation_id}, {file, unstored})

  defp unmark(conversation_id) do
    key = {__MODULE__, :stored, conversation_id}
    if :persistent_term.get(key, nil) != nil, do: :persistent_term.erase(key)
    :ok
  end

  defp digest(body), do: :crypto.hash(:sha256, body)

  # The prompts of the journal that still wait to be stored, and the digest of
  # its bytes (`nil` with no file). An unreadable or malformed journal is set
  # aside under another name (nothing is deleted) and counts as empty.
  defp read(conversation_id) do
    case peek(conversation_id) do
      {:ok, texts, file} ->
        {texts, file}

      :none ->
        unmark(conversation_id)
        {[], nil}

      :unreadable ->
        set_aside(conversation_id, path(conversation_id))
        unmark(conversation_id)
        {[], nil}
    end
  end

  # Gate C (Q4): how many hand-overs try to set one unreadable journal aside
  # before a folder that refuses the move (not writable) makes it no journal:
  # it would otherwise keep a drain retrying, and its backend, for ever.
  @set_aside_attempts 3

  defp set_aside(conversation_id, file) do
    case File.rename(file, file <> ".unreadable") do
      :ok ->
        Logger.warning("queue recovery: a journal could not be read and was set aside")
        forget_unreadable(conversation_id)

      {:error, _reason} ->
        refused_set_aside(conversation_id, file)
    end
  end

  # The file is left as it is (nothing is deleted; a later journal of the
  # conversation sets it aside first, `set_aside_refused/1`). Its identity is
  # counted, so a later journal at the same path (another file) is tried
  # again; at the limit one line names the folder, once per folder.
  defp refused_set_aside(conversation_id, file) do
    key = {__MODULE__, :unreadable, conversation_id}
    identity = identity(file)

    failures =
      case :persistent_term.get(key, nil) do
        {^identity, failures} -> failures + 1
        _other -> 1
      end

    :persistent_term.put(key, {identity, failures})
    directory = dir()

    if failures == @set_aside_attempts and once?({__MODULE__, :set_aside, directory}) do
      Logger.error(
        "queue recovery: a journal that could not be read cannot be moved out of its folder " <>
          "(#{directory}); it is left there and no longer read"
      )
    end

    :ok
  end

  # Gate C (Q4): an unreadable journal whose set aside the folder refused
  # (this same file) is set aside before a new journal takes its path, now
  # that `write/2` made the folder the owner's again: a write never replaces
  # it. While it cannot be moved, the write fails (the caller keeps what it
  # could not journal) rather than delete it.
  defp set_aside_refused(conversation_id) do
    with {identity, _failures} <-
           :persistent_term.get({__MODULE__, :unreadable, conversation_id}, nil),
         file = path(conversation_id),
         ^identity <- identity(file) do
      case File.rename(file, file <> ".unreadable") do
        :ok ->
          Logger.warning("queue recovery: a journal could not be read and was set aside")
          :ok

        {:error, :enoent} ->
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    else
      _none -> :ok
    end
  end

  defp forget_unreadable(conversation_id) do
    key = {__MODULE__, :unreadable, conversation_id}
    if :persistent_term.get(key, nil) != nil, do: :persistent_term.erase(key)
    :ok
  end

  # What tells one file at a path from the next (an atomic replace or a set
  # aside makes another); a stat that fails is its own identity.
  defp identity(file) do
    case File.stat(file, time: :posix) do
      {:ok, %File.Stat{inode: inode, size: size, mtime: mtime}} -> {inode, size, mtime}
      {:error, reason} -> {:error, reason}
    end
  end

  # An unreadable journal, unless this same file was refused its set aside
  # @set_aside_attempts times: then it is no journal (Q4).
  defp unreadable(conversation_id, file) do
    case :persistent_term.get({__MODULE__, :unreadable, conversation_id}, nil) do
      {identity, failures} when failures >= @set_aside_attempts ->
        if identity(file) == identity, do: :none, else: :unreadable

      _other ->
        :unreadable
    end
  end

  # `read/1` without a side effect. A file that cannot be looked at because
  # its folder is not a usable one is no journal (T4 F123: an unreadable one
  # would keep every drain and retirement waiting on it).
  defp peek(conversation_id) do
    file = path(conversation_id)

    case File.stat(file) do
      {:error, reason} when reason != :enoent ->
        directory = dir()

        if folder_ok?(directory) do
          unreadable(conversation_id, file)
        else
          folder_failed(directory)
          :none
        end

      _ ->
        case peek_file(conversation_id, file) do
          :unreadable -> unreadable(conversation_id, file)
          peeked -> peeked
        end
    end
  end

  defp peek_file(conversation_id, file) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes <- File.stat(file),
         {:ok, body} <- File.read(file),
         {:ok, %{"conversation_id" => ^conversation_id, "texts" => texts}} <- Jason.decode(body),
         true <- is_list(texts) and length(texts) <= @max_texts and Enum.all?(texts, &is_binary/1) do
      digest = digest(body)

      case :persistent_term.get({__MODULE__, :stored, conversation_id}, nil) do
        {^digest, unstored} -> {:ok, Enum.take(texts, unstored), digest}
        _other -> {:ok, texts, digest}
      end
    else
      {:error, :enoent} -> :none
      _ -> :unreadable
    end
  end
end
