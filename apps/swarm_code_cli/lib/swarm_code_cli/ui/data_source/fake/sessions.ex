defmodule SwarmCodeCLI.UI.DataSource.Fake.Sessions do
  @moduledoc """
  The synthetic twin of `conversations.page`, `conversations.preview` and
  `conversations.act` (the /sessions page). It answers from the fake session's
  own conversations, whose rows may carry `archived_at`, `pinned_at`,
  `scheduled`, `held`, `queued`, `unread` and `messages`, and from
  `session.others`, the sessions of other projects (the same rows with their
  `project_id`, `project` and `root_path`).

  Order, cursor and refusals are the service's; nothing is written to a file.
  """
  alias SwarmCodeCLI.UI.DataSource.{AdmissionError, DTO}
  alias SwarmCodeCLI.UI.DataSource.Fake.{Script, Session}

  @live_states [:running, :streaming, :retrying, :waiting_approval]
  @root "/Users/dev/dev/swarm-code"

  def page(script, %{
        kind: {:conversations_page, tab, query, cursor, size, bytes},
        request_id: request_id
      }) do
    session = script.session
    rows = script |> tab_rows(tab) |> Enum.filter(&matches?(script, &1, query))

    with {:ok, rows} <- after_cursor(rows, tab, cursor) do
      items = rows |> Enum.take(size) |> Enum.map(&row(script, &1))

      page = %DTO.ConversationsPage{
        request_id: request_id,
        state: :ready,
        tab: tab,
        project: "swarm-code",
        project_id: Session.project_id(),
        current_id: session.current,
        project_count: length(tab_rows(script, :project)),
        archived_count: length(tab_rows(script, :archived)),
        all_count: length(tab_rows(script, :all)),
        items: items,
        next_cursor:
          if(length(rows) > size and items != [],
            do: rows |> Enum.at(size - 1) |> cursor(tab)
          )
      }

      if :erlang.external_size(page) > bytes,
        do: {:error, AdmissionError.new(:capacity_exceeded)},
        else: DTO.ConversationsPage.validate(page)
    end
  end

  def preview(script, %{kind: {:conversations_preview, id, _bytes}, request_id: request_id}) do
    case find(script, id) do
      nil ->
        DTO.ConversationPreview.validate(%DTO.ConversationPreview{
          request_id: request_id,
          state: :error,
          error: AdmissionError.new(:invalid_origin)
        })

      conversation ->
        runs = runs(script, id)
        items = Map.get(conversation, :messages) || prompts(conversation, runs)

        DTO.ConversationPreview.validate(%DTO.ConversationPreview{
          request_id: request_id,
          state: :ready,
          id: id,
          title: conversation.title,
          project: Map.get(conversation, :project, "swarm-code"),
          created_at: conversation.created_at,
          updated_at: conversation.updated_at,
          runs: Map.get(conversation, :runs, length(runs)),
          messages: Map.get(conversation, :message_count, length(items)),
          tokens: Map.get(conversation, :tokens, 0),
          cost_usd: Map.get(conversation, :cost_usd),
          branches: Map.get(conversation, :branches, 0),
          items: Enum.take(items, -12)
        })
    end
  end

  @doc "`conversations.act` over the script: every id is done or refused on its own."
  def prepare(script, %{kind: {:conversations_act, action, ids, title}, request_id: request_id}) do
    {script, done, refused, made} =
      Enum.reduce(ids, {script, 0, [], []}, fn id, {script, done, refused, made} ->
        case act(script, action, id, title, request_id) do
          {:ok, next} ->
            {next, done + 1, refused, made}

          {:ok, next, new_id} ->
            {next, done + 1, refused, [new_id | made]}

          {:refused, reason} ->
            {script, done, [%DTO.ActRefusal{id: id, reason: reason} | refused], made}
        end
      end)

    result = %DTO.CommandResult{
      kind: :conversations,
      done: done,
      refused: Enum.reverse(refused),
      path: if(action == :export and done > 0, do: "/Users/dev/Downloads/session.md")
    }

    {:ok, script, [], Enum.reverse(made), nil, result}
  end

  defp act(script, action, id, title, request_id) do
    case find(script, id) do
      nil -> {:refused, :gone}
      row -> change(script, action, row, title, request_id)
    end
  end

  defp change(script, :rename, row, title, _),
    do: {:ok, put(script, Map.put(row, :title, String.trim(title)))}

  defp change(script, :pin, row, _, _), do: {:ok, put(script, Map.put(row, :pinned_at, now()))}
  defp change(script, :unpin, row, _, _), do: {:ok, put(script, Map.put(row, :pinned_at, nil))}

  defp change(script, :archive, row, _, _) do
    case busy(script, row) do
      nil -> {:ok, put(script, Map.put(row, :archived_at, now()))}
      reason -> {:refused, reason}
    end
  end

  defp change(script, :unarchive, row, _, _),
    do: {:ok, put(script, Map.put(row, :archived_at, nil))}

  defp change(script, :export, _row, _, _), do: {:ok, script}

  defp change(script, :fork, row, _, request_id) do
    id = Session.uuid(request_id)

    fork =
      row
      |> Map.drop([:archived_at, :pinned_at, :runs])
      |> Map.merge(%{
        id: id,
        title: String.slice("Fork: " <> row.title, 0, 120),
        created_at: now(),
        updated_at: now()
      })

    {:ok, put(script, fork), id}
  end

  defp change(script, :delete, row, _, _) do
    cond do
      row.id == script.session.current -> {:refused, :open}
      reason = busy(script, row) -> {:refused, reason}
      Map.get(row, :held, false) -> {:refused, :held}
      true -> {:ok, drop(script, row)}
    end
  end

  defp busy(script, row) do
    cond do
      live?(script, row) or waiting(script, row.id) > 0 -> :running
      Map.get(row, :queued, 0) > 0 -> :queued
      true -> nil
    end
  end

  # -- rows ----------------------------------------------------------------------

  defp tab_rows(script, tab) do
    here = Map.values(script.session.conversations)
    others = Map.values(script.session.others)

    rows =
      case tab do
        :project -> Enum.reject(here, &Map.get(&1, :archived_at))
        :archived -> Enum.filter(here, &Map.get(&1, :archived_at))
        :all -> Enum.reject(here ++ others, &Map.get(&1, :archived_at))
      end

    Enum.sort_by(rows, &sort_key(&1, tab), :desc)
  end

  # Newest first, pinned before the others; the id settles equal instants.
  defp sort_key(row, :archived), do: {0, Map.get(row, :archived_at) || 0, row.id}

  defp sort_key(row, _),
    do: {if(Map.get(row, :pinned_at), do: 1, else: 0), row.updated_at, row.id}

  defp cursor(row, tab), do: row |> sort_key(tab) |> Tuple.to_list() |> Enum.join("|")

  defp after_cursor(rows, _tab, nil), do: {:ok, rows}

  defp after_cursor(rows, tab, text) do
    with [pinned, at, id] <- String.split(text, "|"),
         {pinned, ""} <- Integer.parse(pinned),
         {at, ""} <- Integer.parse(at) do
      {:ok, Enum.filter(rows, &(sort_key(&1, tab) < {pinned, at, id}))}
    else
      _ -> {:error, AdmissionError.new(:invalid_request)}
    end
  end

  defp matches?(_script, _row, nil), do: true

  defp matches?(script, row, query) do
    needle = String.downcase(query)

    Enum.any?([row.title, last_prompt(script, row) || ""], fn text ->
      String.contains?(String.downcase(text), needle)
    end)
  end

  defp row(script, row) do
    %DTO.ConversationRow{
      id: row.id,
      title: row.title,
      project_id: Map.get(row, :project_id, Session.project_id()),
      project: Map.get(row, :project, "swarm-code"),
      root_path: Map.get(row, :root_path, @root),
      created_at: row.created_at,
      updated_at: row.updated_at,
      archived_at: Map.get(row, :archived_at),
      pinned: Map.get(row, :pinned_at) != nil,
      scheduled: Map.get(row, :scheduled, false),
      runs: Map.get(row, :runs) || length(runs(script, row.id)),
      live: live?(script, row),
      waiting: waiting(script, row.id),
      unread: Map.get(row, :unread, false),
      current: row.id == script.session.current,
      held: Map.get(row, :held, false),
      last_prompt: last_prompt(script, row)
    }
  end

  defp live?(script, row),
    do: Map.get(row, :live, false) or Enum.any?(runs(script, row.id), &(&1.state in @live_states))

  defp waiting(script, id) do
    Enum.count(script.interactions, fn {_, q} ->
      q.conversation_id == id and q.state == :pending
    end)
  end

  defp runs(script, id) do
    script.runs
    |> Map.values()
    |> Enum.filter(&(&1.conversation_id == id))
    |> Enum.sort_by(&{&1.created_sequence, &1.id})
  end

  defp last_prompt(script, row) do
    case List.last(runs(script, row.id)) do
      %{title: title} when is_binary(title) and title != "" -> String.slice(title, 0, 80)
      _ -> nil
    end
  end

  # A row without messages of its own shows its runs' prompts.
  defp prompts(row, runs) do
    for run <- runs, is_binary(run.title) and run.title != "" do
      %DTO.PreviewMessage{
        role: :user,
        text: run.title,
        cut: false,
        at: run.started_at || row.updated_at
      }
    end
  end

  defp find(%{session: session}, id),
    do: Map.get(session.conversations, id) || Map.get(session.others, id)

  defp put(%{session: session} = script, row) do
    session =
      if Map.has_key?(row, :project_id),
        do: %{session | others: Map.put(session.others, row.id, row)},
        else: %{session | conversations: Map.put(session.conversations, row.id, row)}

    %{script | session: session}
  end

  defp drop(%{session: session} = script, row) do
    %{
      script
      | session: %{
          session
          | conversations: Map.delete(session.conversations, row.id),
            others: Map.delete(session.others, row.id)
        }
    }
  end

  defp now, do: Script.clock_ms()
end
