defmodule SwarmCode.Daemon.Service.ConversationPages do
  @moduledoc """
  The reads behind the /sessions page: `conversations.page` and
  `conversations.preview`. Both run in a job of the backend, never in its callbacks.

  A tab is this project's sessions (`project`), its archived ones (`archived`) or the
  sessions of every project (`all`, archived ones left out). Pinned sessions come
  first, then the newest; the Archived tab has the last archived first. Sessions that
  belong to a deep research are the research's and are in none.

  The cursor holds the sort values and the id of the last row, not only its id, so
  the next page is the right one after that row was archived, deleted or used again.
  """
  import Ecto.Query

  alias SwarmCode.Daemon.Serve.{Claim, Sessions}
  alias SwarmCode.Daemon.Service.{LiveRuns, PersistedProjection}
  alias SwarmCode.Domain.Conversations.{Conversation, Message, Run}
  alias SwarmCode.Domain.Engine.Questions
  alias SwarmCode.Domain.Projects.Project
  alias SwarmCode.Domain.{Conversations, Repo}

  @title_bytes 480
  @preview_messages 12
  @message_bytes 2_048

  @typedoc """
  Whose page it is: the backend asking (`backend`), its project, the session it shows
  and, under `ncode serve`, the table of sessions no client is connected to.
  """
  @type reader :: %{
          backend: pid(),
          project_id: String.t(),
          current_id: String.t(),
          idle: :ets.tid() | nil
        }

  @doc """
  The body of a `conversations_page`, without its `request_id`, `state` and `error`.
  Rows that would not fit in the byte limit are left for the next page.
  """
  @spec page(reader(), map()) :: {:ok, map()} | {:error, :invalid_request | :capacity_exceeded}
  def page(reader, %{"tab" => tab, "query" => query, "page_size" => size} = params) do
    with {:ok, after_row} <- decode_cursor(params["cursor"]) do
      rows =
        from(c in Conversation, as: :c, join: p in Project, as: :p, on: p.id == c.project_id)
        |> in_tab(tab, reader.project_id)
        |> matching(query)
        |> after_row(tab, after_row)
        |> in_order(tab)
        |> limit(^(size + 1))
        |> select([c, p], %{
          id: c.id,
          title: c.title,
          inserted_at: c.inserted_at,
          updated_at: c.updated_at,
          archived_at: c.archived_at,
          pinned_at: c.pinned_at,
          scheduled_task_id: c.scheduled_task_id,
          last_seen_at: c.last_seen_at,
          project: %{id: p.id, name: p.name, root_path: p.root_path, scratch: p.scratch}
        })
        |> Repo.all()

      {shown, rest} = Enum.split(rows, size)
      items = shown |> PersistedProjection.decorate() |> Enum.zip(bodies(shown, reader))

      reader
      |> head(tab)
      |> fit(items, rest != [], tab, params["byte_limit"])
    end
  end

  defp head(reader, tab) do
    project = Repo.get(Project, reader.project_id)

    %{
      "tab" => tab,
      "project" => project_name(project),
      "project_id" => reader.project_id,
      "current_id" => reader.current_id,
      "project_count" => count("project", reader.project_id),
      "archived_count" => count("archived", reader.project_id),
      "all_count" => count("all", reader.project_id)
    }
  end

  defp count(tab, project_id),
    do: from(c in Conversation, as: :c) |> in_tab(tab, project_id) |> Repo.aggregate(:count)

  defp in_tab(query, tab, project_id) do
    query = where(query, [c], is_nil(c.research_id))

    case tab do
      "project" -> where(query, [c], c.project_id == ^project_id and is_nil(c.archived_at))
      "archived" -> where(query, [c], c.project_id == ^project_id and not is_nil(c.archived_at))
      "all" -> where(query, [c], is_nil(c.archived_at))
    end
  end

  # The title, or a message the user sent: the words of `conversation.search`.
  defp matching(query, nil), do: query

  defp matching(query, text) do
    pattern = "%" <> PersistedProjection.escape_like(String.downcase(text, :ascii)) <> "%"

    said =
      from(m in Message,
        where:
          m.conversation_id == parent_as(:c).id and m.role == "user" and
            is_nil(m.superseded_at) and
            fragment("lower(?) LIKE ? ESCAPE '\\'", m.content, ^pattern),
        select: 1
      )

    where(
      query,
      [c],
      fragment("lower(coalesce(?, '')) LIKE ? ESCAPE '\\'", c.title, ^pattern) or exists(said)
    )
  end

  defp in_order(query, "archived"), do: order_by(query, [c], desc: c.archived_at, desc: c.id)

  defp in_order(query, _tab) do
    order_by(query, [c],
      desc: fragment("(? IS NOT NULL)", c.pinned_at),
      desc: c.updated_at,
      desc: c.id
    )
  end

  defp after_row(query, _tab, nil), do: query

  defp after_row(query, "archived", {_pinned, at, id}),
    do: where(query, [c], c.archived_at < ^at or (c.archived_at == ^at and c.id < ^id))

  defp after_row(query, _tab, {pinned, at, id}) do
    where(
      query,
      [c],
      fragment("(? IS NOT NULL)", c.pinned_at) < ^pinned or
        (fragment("(? IS NOT NULL)", c.pinned_at) == ^pinned and
           (c.updated_at < ^at or (c.updated_at == ^at and c.id < ^id)))
    )
  end

  defp cursor(row, tab) do
    {pinned, at} =
      if tab == "archived",
        do: {0, row.archived_at},
        else: {if(row.pinned_at, do: 1, else: 0), row.updated_at}

    "#{pinned}.#{DateTime.to_unix(at, :microsecond)}.#{row.id}"
  end

  defp decode_cursor(nil), do: {:ok, nil}

  defp decode_cursor(text) do
    with [pinned, at, id] when pinned in ["0", "1"] <- String.split(text, ".", parts: 3),
         {at, ""} <- Integer.parse(at),
         {:ok, at} <- DateTime.from_unix(at, :microsecond),
         {:ok, id} <- Ecto.UUID.cast(id) do
      {:ok, {String.to_integer(pinned), at, id}}
    else
      _ -> {:error, :invalid_request}
    end
  end

  # -- rows ----------------------------------------------------------------------

  # Whether each row works, waits or is held is one read of this VM's tables.
  defp bodies(rows, reader) do
    live = MapSet.new(LiveRuns.conversation_ids())
    waiting = Questions.list() |> Enum.frequencies_by(& &1.conversation_id)

    Enum.map(rows, fn row ->
      %{
        "id" => row.id,
        "title" => clip(row.title, @title_bytes),
        "project_id" => if(row.project.scratch, do: nil, else: row.project.id),
        "project" => project_name(row.project),
        "root_path" => if(row.project.scratch, do: nil, else: clip(row.project.root_path, 4_096)),
        "created_at" => ms(row.inserted_at) || 0,
        "updated_at" => ms(row.updated_at) || 0,
        "archived_at" => ms(row.archived_at),
        "pinned" => row.pinned_at != nil,
        "scheduled" => row.scheduled_task_id != nil,
        "live" => MapSet.member?(live, row.id),
        "waiting" => Map.get(waiting, row.id, 0),
        "current" => row.id == reader.current_id,
        "held" => held?(row.id, reader)
      }
    end)
  end

  @doc "Whether a session another connected terminal has open holds `id` (`ncode serve`)."
  @spec held?(String.t(), reader()) :: boolean()
  def held?(id, reader) do
    case Claim.holder(id) do
      nil -> false
      holder -> holder != reader.backend and not Sessions.idle_holder?(reader.idle, holder)
    end
  end

  # The rows that fit, in order. The last one shown is the cursor, whether the page
  # ended there or the next row was too large.
  defp fit(head, items, more?, tab, limit) do
    empty = Map.merge(head, %{"items" => [], "next_cursor" => String.duplicate("0", 64)})
    # What the backend wraps around the page is at most this large.
    room = limit - byte_size(Jason.encode!(empty)) - 256

    {kept, _room} =
      Enum.reduce_while(items, {[], room}, fn {row, body}, {kept, room} ->
        body = decorated(body, row)
        room = room - byte_size(Jason.encode!(body)) - 1
        if room < 0, do: {:halt, {kept, room}}, else: {:cont, {[{row, body} | kept], room}}
      end)

    cut? = length(kept) < length(items)

    cond do
      room < 0 or (kept == [] and items != []) ->
        {:error, :capacity_exceeded}

      true ->
        next = if (cut? or more?) and kept != [], do: cursor(elem(hd(kept), 0), tab)

        {:ok,
         Map.merge(head, %{
           "items" => kept |> Enum.reverse() |> Enum.map(&elem(&1, 1)),
           "next_cursor" => next
         })}
    end
  end

  defp decorated(body, row) do
    {runs, finished} = row.stats

    Map.merge(body, %{
      "runs" => runs,
      "unread" => unread?(row.last_seen_at, finished),
      "last_prompt" => row.last_prompt && clip(row.last_prompt, 400)
    })
  end

  defp unread?(_seen, nil), do: false
  defp unread?(nil, _finished), do: true
  defp unread?(seen, finished), do: DateTime.compare(finished, seen) == :gt

  # -- the preview ---------------------------------------------------------------

  @doc """
  The body of a `conversation_preview`: what the session holds and its newest messages,
  the oldest of them first and dropped first when the answer would be too large.
  """
  @spec preview(String.t(), pos_integer()) ::
          {:ok, map()} | {:error, :not_allowed | :capacity_exceeded}
  def preview(id, limit) do
    with {:ok, conversation} <- fetch(id) do
      totals =
        Repo.one(
          from(r in Run,
            where: r.conversation_id == ^id,
            select: %{
              runs: count(r.id),
              tokens: coalesce(sum(r.tokens_in), 0) + coalesce(sum(r.tokens_out), 0),
              cost: sum(r.cost_usd)
            }
          )
        )

      fit_preview(
        %{
          "id" => id,
          "title" => clip(conversation.title, @title_bytes),
          "project" => project_name(conversation.project),
          "created_at" => ms(conversation.inserted_at) || 0,
          "updated_at" => ms(conversation.updated_at) || 0,
          "runs" => totals.runs,
          "messages" => Repo.aggregate(messages(id), :count),
          "tokens" => totals.tokens,
          "cost_usd" => totals.cost,
          "branches" => Conversations.agent_branch_count(id),
          "items" => newest_messages(id)
        },
        limit - 256
      )
    else
      # One of the wire's own codes: there is no session of that id to show.
      {:error, :not_found} -> {:error, :not_allowed}
    end
  end

  @doc "A session of the lists, its project loaded: not one a deep research keeps."
  @spec fetch(String.t()) :: {:ok, Conversation.t()} | {:error, :not_found}
  def fetch(id) do
    case Conversations.get(id) do
      %Conversation{research_id: nil} = conversation -> {:ok, conversation}
      _ -> {:error, :not_found}
    end
  end

  defp messages(id),
    do: from(m in Message, where: m.conversation_id == ^id and is_nil(m.superseded_at))

  defp newest_messages(id) do
    from(m in messages(id),
      where: m.content != "",
      order_by: [desc: m.position],
      limit: @preview_messages,
      select: %{
        role: m.role,
        text: fragment("substr(?, 1, ?)", m.content, @message_bytes),
        bytes: fragment("length(cast(? as blob))", m.content),
        at: m.inserted_at
      }
    )
    |> Repo.all()
    |> Enum.reverse()
    |> Enum.map(fn message ->
      text = clip(message.text, @message_bytes)

      %{
        "role" => message.role,
        "text" => text,
        "cut" => byte_size(text) < message.bytes,
        "at" => ms(message.at) || 0
      }
    end)
  end

  defp fit_preview(body, limit) do
    cond do
      byte_size(Jason.encode!(body)) <= limit -> {:ok, body}
      body["items"] == [] -> {:error, :capacity_exceeded}
      true -> fit_preview(%{body | "items" => tl(body["items"])}, limit)
    end
  end

  # -- values --------------------------------------------------------------------

  defp project_name(%{name: name}) when is_binary(name) and name != "", do: clip(name, 256)
  defp project_name(%{root_path: root}) when is_binary(root), do: clip(Path.basename(root), 256)
  defp project_name(_), do: ""

  defp ms(nil), do: nil
  defp ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)

  defp clip(nil, _most), do: ""
  defp clip(text, most) when byte_size(text) <= most, do: text
  defp clip(text, most), do: text |> binary_part(0, most) |> whole()

  # A cut character leaves at most three bytes to drop.
  defp whole(text),
    do: if(String.valid?(text), do: text, else: whole(binary_part(text, 0, byte_size(text) - 1)))
end
