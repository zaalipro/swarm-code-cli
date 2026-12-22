defmodule SwarmCodeCLI.UI.Projector.MarkdownRows do
  @moduledoc """
  cli020 E31 (tui-code-17): the transcript's Markdown rows, cached across
  frames. A message's rows depend only on its text, the width they wrap to,
  the ambiguous-width policy and the glyph tier, so the key is
  `{sha256(text), inner, ambiguous, glyph tier, ascii?}` (collision-safe:
  the whole text is hashed, every input of `Markdown.rows/4` is in it).

  The projector stays a function of the state: it reads
  `state.markdown_cache` (D21: `%{entries: map, bytes: n}`, owned, bounded
  and evicted by the runtime) and reports each entry it computed this frame
  through `Projector.project_reporting/1`; the runtime merges them. A
  missing or evicted entry is computed again, to the same rows.

  Within one projection the computed entries are collected in the
  projecting process's dictionary by `collect/1` and removed on every exit
  path; nothing else is kept there.
  """
  alias SwarmCodeCLI.UI.Projector.Markdown

  @frame __MODULE__
  @stream_frame {__MODULE__, :streaming}

  @doc "The cache key of `text` wrapped to `inner` cells under `state`'s capabilities."
  @spec key(String.t(), pos_integer(), map()) :: tuple()
  def key(text, inner, state) do
    caps = state.capabilities
    {:crypto.hash(:sha256, text), inner, caps.ambiguous_width, caps.glyph_tier, caps.ascii?}
  end

  @doc """
  `Markdown.rows/4` of `text` at `inner`, from the cache when it holds the
  key, else computed and reported. When `stream_slot` is non-nil, misses are
  reported to the dedicated streaming slot map so streaming deltas never evict
  finished turns from the 4 MiB cache.
  """
  @spec rows(String.t(), pos_integer(), map(), term()) :: list()
  def rows(text, inner, state, stream_slot \\ nil) do
    key = key(text, inner, state)

    case lookup(state, key) do
      {:ok, rows} ->
        rows

      :error ->
        rows =
          Markdown.rows(text, inner, state.capabilities.ambiguous_width,
            ascii?: state.capabilities.ascii?
          )

        report(key, rows, stream_slot)
        rows
    end
  end

  defp lookup(state, key) do
    case cached(Map.get(state, :markdown_cache), key) do
      {:ok, rows} ->
        {:ok, rows}

      :error ->
        case Process.get(@frame) do
          %{} = computed -> Map.fetch(computed, key)
          _ -> :error
        end
    end
  end

  # cli020 M2: the runtime's cache is a `UI.MarkdownCache` (D21), whose
  # entries carry their byte and recency accounting; a plain
  # `%{entries: key => rows}` map is read as is.
  defp cached(%SwarmCodeCLI.UI.MarkdownCache{} = cache, key) do
    case SwarmCodeCLI.UI.MarkdownCache.get(cache, key) do
      nil -> :error
      rows -> {:ok, rows}
    end
  end

  defp cached(%{entries: %{} = entries}, key), do: Map.fetch(entries, key)
  defp cached(_none, _key), do: :error

  defp report(key, rows, nil) do
    case Process.get(@frame) do
      %{} = computed -> Process.put(@frame, Map.put(computed, key, rows))
      _ -> :ok
    end
  end

  defp report(key, rows, slot) do
    case Process.get(@stream_frame) do
      %{} = streaming -> Process.put(@stream_frame, Map.put(streaming, slot, {key, rows}))
      _ -> report(key, rows, nil)
    end
  end

  @doc """
  Runs `fun` (one projection) collecting the entries it computes; returns
  `{fun's result, computed}`. The collection is removed on every exit path.
  """
  @spec collect((-> result)) :: {result, map()} when result: term()
  def collect(fun) do
    {result, computed, _streaming} = collect_with_streaming(fun)
    {result, computed}
  end

  @doc """
  Runs `fun` (one projection) collecting both finished (`%{key => rows}`) and
  streaming-slot (`%{slot => {key, rows}}`) entries. Both collections are
  removed on every exit path.
  """
  @spec collect_with_streaming((-> result)) :: {result, map(), map()} when result: term()
  def collect_with_streaming(fun) do
    case Process.get(@frame) do
      # A projection inside a projection: the outer one collects.
      %{} ->
        {fun.(), %{}, %{}}

      _ ->
        Process.put(@frame, %{})
        Process.put(@stream_frame, %{})

        try do
          result = fun.()
          {result, Process.get(@frame) || %{}, Process.get(@stream_frame) || %{}}
        after
          Process.delete(@frame)
          Process.delete(@stream_frame)
        end
    end
  end
end
