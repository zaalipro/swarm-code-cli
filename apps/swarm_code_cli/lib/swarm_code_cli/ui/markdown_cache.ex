defmodule SwarmCodeCLI.UI.MarkdownCache do
  @moduledoc """
  cli020 D21 (tui-code-17, for E31): the rendered-markdown row cache that
  lives in `State.markdown_cache`, owned by the session runtime.

  After each projection the runtime merges the rows the projector reports
  as computed (`table.markdown_rows`, `key => rows`) with `merge/3`. Every
  entry is byte-accounted (`:erlang.external_size/1` of its key and value);
  past 4 MiB the least recently merged keys go first, one at a time, so an
  eviction only ever costs an exact recomputation, never data. A switch to
  another conversation empties it.
  """

  @max_bytes 4 * 1024 * 1024
  @max_streaming_slots 8

  defstruct entries: %{}, streaming: %{}, order: :gb_trees.empty(), bytes: 0, tick: 0, scope: nil

  @type t :: %__MODULE__{
          entries: %{term() => {term(), non_neg_integer(), non_neg_integer()}},
          streaming: %{term() => {term(), term()}},
          order: :gb_trees.tree(),
          bytes: non_neg_integer(),
          tick: non_neg_integer(),
          scope: term()
        }

  @doc "The byte bound."
  def max_bytes, do: @max_bytes

  @doc "An empty cache for `scope` (the conversation in view)."
  def new(scope \\ nil), do: %__MODULE__{scope: scope}

  @doc "The cached rows of `key`, checking finished entries then the dedicated streaming slots."
  def get(%__MODULE__{entries: entries, streaming: streaming}, key) do
    case Map.get(entries, key) do
      {value, _bytes, _tick} ->
        value

      nil ->
        Enum.find_value(streaming, fn
          {_slot, {^key, value}} -> value
          _ -> nil
        end)
    end
  end

  def get(_cache, _key), do: nil

  @doc """
  Merges `rows` (`key => value`) into the bounded finished LRU and
  `streaming_rows` (`slot => {key, value}`) into the dedicated streaming slots
  for `scope`; a different scope starts over. Streaming updates replace their
  own slot in place and never evict finished entries from the 4 MiB LRU.
  """
  @spec merge(t() | nil, map(), term(), map()) :: t()
  def merge(cache, rows, scope, streaming_rows \\ %{})

  def merge(%__MODULE__{scope: scope} = cache, rows, scope, streaming_rows)
      when rows == %{} and streaming_rows == %{},
      do: cache

  def merge(%__MODULE__{scope: scope} = cache, rows, scope, streaming_rows) do
    cache
    |> then(&Enum.reduce(rows, &1, fn entry, acc -> put(entry, acc) end))
    |> put_streaming(streaming_rows, rows)
  end

  def merge(_cache, rows, scope, streaming_rows),
    do: merge(new(scope), rows, scope, streaming_rows)

  defp put_streaming(cache, streaming_rows, finished_rows) when streaming_rows == %{} do
    if finished_rows == %{} or cache.streaming == %{} do
      cache
    else
      pruned =
        Map.reject(cache.streaming, fn {_slot, {key, _value}} ->
          Map.has_key?(finished_rows, key)
        end)

      %{cache | streaming: pruned}
    end
  end

  defp put_streaming(cache, streaming_rows, finished_rows) do
    merged =
      cache.streaming
      |> Map.reject(fn {_slot, {key, _value}} -> Map.has_key?(finished_rows, key) end)
      |> Map.merge(streaming_rows)

    bounded =
      if map_size(merged) <= @max_streaming_slots do
        merged
      else
        merged
        |> Enum.filter(fn {slot, _} -> Map.has_key?(streaming_rows, slot) end)
        |> Enum.take(@max_streaming_slots)
        |> Map.new()
      end

    %{cache | streaming: bounded}
  end

  defp put({key, value}, cache) do
    bytes = :erlang.external_size(key) + :erlang.external_size(value)
    cache = delete(cache, key)

    if bytes > @max_bytes do
      cache
    else
      tick = cache.tick + 1

      %{
        cache
        | entries: Map.put(cache.entries, key, {value, bytes, tick}),
          order: :gb_trees.insert(tick, key, cache.order),
          bytes: cache.bytes + bytes,
          tick: tick
      }
      |> evict()
    end
  end

  defp delete(cache, key) do
    case Map.pop(cache.entries, key) do
      {nil, _} ->
        cache

      {{_value, bytes, tick}, entries} ->
        %{
          cache
          | entries: entries,
            order: :gb_trees.delete(tick, cache.order),
            bytes: cache.bytes - bytes
        }
    end
  end

  defp evict(%{bytes: bytes} = cache) when bytes <= @max_bytes, do: cache

  defp evict(cache) do
    {_tick, key} = :gb_trees.smallest(cache.order)
    cache |> delete(key) |> evict()
  end
end
