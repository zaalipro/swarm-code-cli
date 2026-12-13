defmodule SwarmCode.Daemon.Service.QueueState do
  @moduledoc "Pure session-owned queue identities. Effects belong to the backend."

  def new, do: %{next_generation: 0, entries: %{}}
  def entry(state, id), do: Map.get(state.entries, id)

  def activate(state, id) do
    case entry(state, id) do
      nil ->
        generation = state.next_generation + 1

        entry = %{
          generation: generation,
          monitors: %{},
          retries: 0,
          timer: nil,
          held: [],
          warned: false,
          # pass 89a (F38): the reference of the owned task storing this
          # conversation's journal (`QueueRecovery.hand_over/2`), while it runs.
          journal: nil
        }

        {%{state | next_generation: generation, entries: Map.put(state.entries, id, entry)},
         generation}

      entry ->
        {state, entry.generation}
    end
  end

  def put_monitor(state, id, ref, pid),
    do: update(state, id, &%{&1 | monitors: Map.put(&1.monitors, ref, pid)})

  def pop_monitor(state, ref) do
    case Enum.find(state.entries, fn {_id, entry} -> Map.has_key?(entry.monitors, ref) end) do
      nil ->
        {state, :stale}

      {id, entry} ->
        {update(state, id, &%{&1 | monitors: Map.delete(&1.monitors, ref)}),
         {id, entry.generation}}
    end
  end

  def retry(state, id) do
    case entry(state, id) do
      %{retries: n} when n < 8 -> {update(state, id, &%{&1 | retries: n + 1}), :retry}
      _ -> {state, :exhausted}
    end
  end

  # pass 77 C-BUG-5: a prompt popped off the stored queue whose put-back failed
  # (a busy database) is kept here, in queue order, until it is stored again.
  def hold(state, id, text), do: update(state, id, &%{&1 | held: &1.held ++ [text]})
  def held(nil), do: []
  def held(entry), do: entry.held
  def release(state, id), do: update(state, id, &%{&1 | held: [], warned: false})

  # Review 1019 RC-13: what is still held after a put-back that stored some of it. The user was
  # told once already, so the warning stays spent until `release/2` (everything stored again).
  def keep_held(state, id, texts), do: update(state, id, &%{&1 | held: texts})

  # Whether the user has been told about a held prompt already (once per hold).
  def warn(state, id) do
    case entry(state, id) do
      %{warned: false} -> {update(state, id, &%{&1 | warned: true}), :first}
      _ -> {state, :again}
    end
  end

  def put_timer(state, id, timer), do: update(state, id, &%{&1 | timer: timer})
  def put_journal(state, id, ref), do: update(state, id, &%{&1 | journal: ref})
  def reset(state, id), do: update(state, id, &%{&1 | retries: 0, timer: nil})
  def remove(state, id), do: %{state | entries: Map.delete(state.entries, id)}

  defp update(state, id, fun),
    do: %{state | entries: Map.update!(state.entries, id, fun)}
end
