defmodule SwarmCode.Daemon.Service.ConversationPagesTest do
  @moduledoc """
  The /sessions page's reads through the persisted backend: which sessions a tab holds,
  their order, pages that survive a change of the list, the search and the preview.
  """
  use ExUnit.Case, async: false
  import Ecto.Query
  import SwarmCode.Test.C020Backend, only: [setup_world: 1, start_backend: 2]

  alias SwarmCode.Domain.{Conversations, Projects, Repo}
  alias SwarmCode.Domain.Conversations.{Conversation, Node, Run}
  alias SwarmCode.Domain.Engine.Questions
  alias SwarmCode.Domain.Projects.Project
  alias SwarmCode.Protocol.{Scope, ServiceRequest}

  @global %Scope{kind: :global, id: nil, generation: 0}

  setup do
    world = setup_world("Pages")
    open = conversation!(world.project, "Open session", 1)
    %{world: world, project: world.project, open: open, backend: start_backend(world, open)}
  end

  # A session of `project`, used `minute` minutes into a made-up day.
  defp conversation!(project, title, minute, changes \\ []) do
    {:ok, conversation} = Conversations.create(project.id)
    at = DateTime.add(~U[2026-10-01 10:00:00.000000Z], minute, :minute)

    # The research and the task the row may name need not exist.
    Repo.query!("PRAGMA foreign_keys = OFF")

    Repo.update_all(from(c in Conversation, where: c.id == ^conversation.id),
      set: [title: title, updated_at: at] ++ changes
    )

    Repo.query!("PRAGMA foreign_keys = ON")

    Repo.get!(Conversation, conversation.id)
  end

  defp project!(world, name) do
    root = Path.join(world.path, name)
    File.mkdir_p!(root)
    {:ok, project} = Projects.create(%{name: name, root_path: root})
    project
  end

  defp say!(conversation, text, attrs \\ %{}) do
    {:ok, message} =
      Conversations.create_message(
        Map.merge(%{conversation_id: conversation.id, role: "user", content: text}, attrs)
      )

    message
  end

  defp call(backend, operation, params) do
    GenServer.call(
      backend,
      {:service_request, "pages-#{System.unique_integer([:positive])}", @global,
       %ServiceRequest{operation: operation, params: params, timeout_ms: 5_000}},
      10_000
    )
  end

  defp page(backend, changes \\ %{}) do
    params =
      Map.merge(
        %{
          "tab" => "project",
          "query" => nil,
          "cursor" => nil,
          "page_size" => 50,
          "byte_limit" => 524_288
        },
        changes
      )

    assert {:ok, %{"response_kind" => "conversations_page", "value" => value}} =
             call(backend, :conversations_page, params)

    value
  end

  defp preview(backend, id, bytes \\ 65_536) do
    assert {:ok, %{"response_kind" => "conversation_preview", "value" => value}} =
             call(backend, :conversations_preview, %{
               "conversation_id" => id,
               "byte_limit" => bytes
             })

    value
  end

  defp titles(page), do: Enum.map(page["items"], & &1["title"])
  defp row(page, title), do: Enum.find(page["items"], &(&1["title"] == title))
  defp at(minute), do: DateTime.add(~U[2026-10-02 10:00:00.000000Z], minute, :minute)

  test "each tab holds its sessions, pinned first, then the newest", c do
    other = project!(c.world, "notes")
    conversation!(c.project, "Old and pinned", 0, pinned_at: at(0))
    conversation!(c.project, "Newest", 9)
    conversation!(c.project, "Put away first", 8, archived_at: at(1))
    conversation!(c.project, "Put away last", 2, archived_at: at(5), pinned_at: at(0))
    conversation!(c.project, "A research's own", 10, research_id: 7)
    conversation!(other, "Elsewhere", 5)
    conversation!(other, "Elsewhere, put away", 5, archived_at: at(2))

    project = page(c.backend)
    assert titles(project) == ["Old and pinned", "Newest", "Open session"]
    assert titles(page(c.backend, %{"tab" => "archived"})) == ["Put away last", "Put away first"]

    all = page(c.backend, %{"tab" => "all"})
    assert titles(all) == ["Old and pinned", "Newest", "Elsewhere", "Open session"]

    for tab <- [project, all] do
      assert {tab["project_count"], tab["archived_count"], tab["all_count"]} == {3, 2, 4}
      assert tab["project"] == "Pages"
      assert tab["project_id"] == c.project.id
      assert tab["current_id"] == c.open.id
      assert tab["next_cursor"] == nil
    end

    assert %{"project" => "notes", "root_path" => root} = row(all, "Elsewhere")
    assert root == other.root_path
    assert row(project, "Open session")["current"]
    refute row(project, "Newest")["current"]
    assert row(project, "Old and pinned")["pinned"]
  end

  test "a session without a project has no project to name", c do
    scratch = project!(c.world, "scratch-1")
    Repo.update_all(from(p in Project, where: p.id == ^scratch.id), set: [scratch: true])
    conversation!(scratch, "Just a question", 3)
    row = c.backend |> page(%{"tab" => "all"}) |> row("Just a question")
    assert {row["project_id"], row["root_path"]} == {nil, nil}
  end

  test "a row says what its session holds and what waits in it", c do
    busy = conversation!(c.project, "Busy", 5, scheduled_task_id: Ecto.UUID.generate())
    say!(busy, "first words")
    say!(busy, "\n  the last thing asked\nand more")

    run =
      Repo.insert!(%Run{
        conversation_id: busy.id,
        kind: "chat",
        status: "done",
        started_at: at(0),
        finished_at: at(0)
      })

    Questions.put(busy.id, run.id, "node-1")
    on_exit(fn -> Questions.delete_run(run.id) end)

    row = c.backend |> page() |> row("Busy")
    assert row["runs"] == 1
    assert row["unread"]
    assert row["waiting"] == 1
    assert row["scheduled"]
    refute row["live"]
    refute row["held"]
    assert row["last_prompt"] == "the last thing asked"
  end

  test "pages go on after their last row was archived, deleted or used again", c do
    rows = for n <- 1..9, do: conversation!(c.project, "Session #{n}", 10 + n)
    first = page(c.backend, %{"page_size" => 3})
    assert titles(first) == ["Session 9", "Session 8", "Session 7"]

    last = Enum.at(rows, 6)
    assert {:ok, _} = Conversations.set_archived(last.id, true)

    assert titles(page(c.backend, %{"page_size" => 3, "cursor" => first["next_cursor"]})) ==
             ["Session 6", "Session 5", "Session 4"]

    Repo.delete!(Repo.get!(Conversation, last.id))
    second = page(c.backend, %{"page_size" => 3, "cursor" => first["next_cursor"]})
    assert titles(second) == ["Session 6", "Session 5", "Session 4"]

    third = page(c.backend, %{"page_size" => 3, "cursor" => second["next_cursor"]})
    assert titles(third) == ["Session 3", "Session 2", "Session 1"]
    fourth = page(c.backend, %{"page_size" => 3, "cursor" => third["next_cursor"]})
    assert titles(fourth) == ["Open session"]
    assert fourth["next_cursor"] == nil
  end

  test "pages cross from the pinned sessions to the others, and equal instants are kept", c do
    for n <- 1..4, do: conversation!(c.project, "Pinned #{n}", 3, pinned_at: at(n))
    for n <- 1..4, do: conversation!(c.project, "Plain #{n}", 3)

    pages =
      Stream.unfold({nil, true}, fn
        {_cursor, false} ->
          nil

        {cursor, true} ->
          page = page(c.backend, %{"page_size" => 3, "cursor" => cursor})
          {titles(page), {page["next_cursor"], page["next_cursor"] != nil}}
      end)
      |> Enum.to_list()

    all = List.flatten(pages)
    assert length(all) == 9
    assert Enum.uniq(all) == all
    assert Enum.all?(Enum.take(all, 4), &String.starts_with?(&1, "Pinned"))

    archived = for n <- 1..4, do: conversation!(c.project, "Away #{n}", n, archived_at: at(9))
    one = page(c.backend, %{"tab" => "archived", "page_size" => 2})

    two =
      page(c.backend, %{"tab" => "archived", "page_size" => 2, "cursor" => one["next_cursor"]})

    assert Enum.sort(titles(one) ++ titles(two)) == Enum.sort(Enum.map(archived, & &1.title))
  end

  test "a cursor that is not one of ours is refused", c do
    for cursor <- ["x", "1.2", "2.5.#{Ecto.UUID.generate()}", "0.1.not-an-id"] do
      assert {:error, %{"code" => "invalid_request"}} =
               call(c.backend, :conversations_page, %{
                 "tab" => "project",
                 "query" => nil,
                 "cursor" => cursor,
                 "page_size" => 5,
                 "byte_limit" => 1_000
               })
    end
  end

  test "a page too large for its limit ends early, and the next one goes on from there", c do
    for n <- 1..12,
        do: conversation!(c.project, "Row #{n} " <> String.duplicate("é", 100), 10 + n)

    first = page(c.backend, %{"byte_limit" => 4_000})
    shown = length(first["items"])
    assert shown in 1..11
    assert byte_size(Jason.encode!(first)) <= 4_000

    rest = page(c.backend, %{"cursor" => first["next_cursor"]})
    assert length(rest["items"]) + shown == 13

    assert {:error, %{"code" => "capacity_exceeded"}} =
             call(c.backend, :conversations_page, %{
               "tab" => "project",
               "query" => nil,
               "cursor" => nil,
               "page_size" => 5,
               "byte_limit" => 300
             })
  end

  test "the search reads titles and what the user asked, and nothing else", c do
    conversation!(c.project, "Fix the 100% login bug", 5)
    asked = conversation!(c.project, "Untitled", 6)
    said = conversation!(c.project, "Answer", 7)
    away = conversation!(c.project, "Login, put away", 8, archived_at: at(0))
    say!(asked, "why does LOGIN fail?")
    say!(said, "login works now", %{role: "assistant"})

    assert titles(page(c.backend, %{"query" => "login"})) == [
             "Untitled",
             "Fix the 100% login bug"
           ]

    assert titles(page(c.backend, %{"query" => "0% l"})) == ["Fix the 100% login bug"]
    assert titles(page(c.backend, %{"query" => "%"})) == ["Fix the 100% login bug"]
    archived = page(c.backend, %{"tab" => "archived", "query" => "login"})
    assert Enum.map(archived["items"], & &1["id"]) == [away.id]
    # The counts are of the whole tabs, whatever the search.
    assert archived["project_count"] == 4
  end

  test "a preview shows the newest messages, the oldest of them first, and the totals", c do
    session = conversation!(c.project, "Long one", 4)
    for n <- 1..14, do: say!(session, "message #{n}")
    say!(session, "taken back", %{superseded_at: DateTime.utc_now()})
    say!(session, "", %{role: "assistant"})
    say!(session, String.duplicate("é", 3_000), %{role: "assistant"})

    for {status, cost} <- [{"done", 0.25}, {"failed", nil}] do
      Repo.insert!(%Run{
        conversation_id: session.id,
        kind: "swarm",
        status: status,
        started_at: at(0),
        tokens_in: 100,
        tokens_out: 10,
        cost_usd: cost
      })
    end

    run = Repo.one!(from(r in Run, where: r.status == "failed"))

    Repo.insert!(%Node{
      run_id: run.id,
      kind: "agent",
      role: "worker",
      name: "w",
      status: "done",
      branch: "agent/one",
      integrated: false
    })

    preview = preview(c.backend, session.id)
    assert preview["title"] == "Long one"
    assert preview["runs"] == 2
    assert preview["messages"] == 16
    assert preview["tokens"] == 220
    assert preview["cost_usd"] == 0.25
    assert preview["branches"] == 1

    assert length(preview["items"]) == 12
    assert hd(preview["items"])["text"] == "message 4"
    assert %{"role" => "assistant", "cut" => true, "text" => text} = List.last(preview["items"])
    assert byte_size(text) == 2_048
    assert String.valid?(text)

    small = preview(c.backend, session.id, 2_900)
    assert length(small["items"]) < 12
    assert List.last(small["items"])["cut"]
  end

  test "a preview without a priced run has no cost, and a session that is gone no preview", c do
    assert %{"cost_usd" => nil, "tokens" => 0, "items" => []} = preview(c.backend, c.open.id)
    research = conversation!(c.project, "Research's", 3, research_id: 9)

    for id <- [Ecto.UUID.generate(), research.id] do
      assert {:error, %{"op" => "error", "code" => "not_allowed"}} =
               call(c.backend, :conversations_preview, %{
                 "conversation_id" => id,
                 "byte_limit" => 9_000
               })
    end
  end
end
