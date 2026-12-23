defmodule SwarmCode.Daemon.Service.ArchivedListsTest do
  @moduledoc """
  An archived session stays out of every list and of every "newest", also when it is the
  newest; looking for it by its id or its words finds it.
  """
  use ExUnit.Case, async: false
  import Ecto.Query
  import SwarmCode.Test.C020Backend

  alias SwarmCode.Daemon.Serve.Sessions
  alias SwarmCode.Daemon.Service.{HomeOverview, MessageSearch, PersistedProjection}
  alias SwarmCode.Daemon.Service.SessionSelection
  alias SwarmCode.Daemon.Service.Settings.Headless
  alias SwarmCode.Domain.{Conversations, Repo}
  alias SwarmCode.Domain.Conversations.Conversation

  setup do
    world = setup_world("Archived")
    {:ok, opened} = SessionSelection.open(world.root, conversation: :new)
    # The selection opens the folder by its real path (macOS: /private/var), its own project.
    if opened.project.id != world.project.id, do: Repo.delete!(world.project)
    world = %{world | project: opened.project, root: opened.project.root_path}
    shown = opened.conversation
    away = conversation!(opened.project, "Put away parser", 9)
    say!(away, "rewrite the parser")

    Repo.update_all(from(c in Conversation, where: c.id == ^shown.id),
      set: [title: "Kept parser"]
    )

    say!(shown, "test the parser")
    {:ok, away} = Conversations.set_archived(away.id, true)
    %{world: world, project: opened.project, shown: shown, away: away}
  end

  defp conversation!(project, title, minutes) do
    {:ok, conversation} = Conversations.create(project.id)

    Repo.update_all(from(c in Conversation, where: c.id == ^conversation.id),
      set: [title: title, updated_at: DateTime.add(DateTime.utc_now(), minutes, :minute)]
    )

    conversation
  end

  defp say!(conversation, text) do
    {:ok, _} =
      Conversations.create_message(%{
        conversation_id: conversation.id,
        role: "user",
        content: text
      })
  end

  test "the newest session is the newest that is not archived: alone, attached and headless", c do
    assert {:ok, %{conversation: %{id: id}}} =
             SessionSelection.open(c.world.root, conversation: :latest)

    assert id == c.shown.id

    for extra <- [%{}, %{"skip_held" => true}] do
      params =
        Map.merge(
          %{
            "project_root" => c.world.root,
            "conversation" => "latest",
            "approval_mode" => nil,
            "extra_read_roots" => [],
            "interactive" => true,
            "effort" => nil
          },
          extra
        )

      assert {:ok, %{conversation: %{id: id}}} = Sessions.open_session(params, %{})
      assert id == c.shown.id
    end

    assert {:ok, %{id: id}} = Headless.conversation(c.project, "latest")
    assert id == c.shown.id
  end

  test "with every session archived, the newest is a new one", c do
    {:ok, _} = Conversations.set_archived(c.shown.id, true)
    assert {:ok, opened} = SessionSelection.open(c.world.root, conversation: :latest)
    refute opened.conversation.id in [c.shown.id, c.away.id]
    assert {:error, :no_conversation} != Headless.conversation(c.project, "latest")
  end

  test "the resume list, its search and Home leave it out", c do
    assert {:ok, [%{id: id}], false} = PersistedProjection.conversations(c.project.id, nil, 50)
    assert id == c.shown.id

    assert {:ok, [%{id: ^id}], false} =
             PersistedProjection.conversation_search(c.project.id, "parser", 50)

    home = HomeOverview.build(c.project.id, %{projects: 3, per_project: 9}, nil, 0)
    assert [%{"conversation_count" => 1, "conversations" => [%{"id" => ^id}]}] = home["projects"]
  end

  test "its id opens it, and its words find it", c do
    assert {:ok, %{conversation: %{id: id}}} =
             SessionSelection.open(c.world.root, conversation: c.away.id)

    assert id == c.away.id
    assert {:ok, %{id: ^id}} = Headless.conversation(c.project, id)

    hits = MessageSearch.conversations(c.project.id, "rewrite", 10)
    assert Enum.map(hits, &{&1.conversation_id, &1.archived?}) == [{id, true}]
    assert Enum.any?(MessageSearch.prompts(c.project.id, ""), &(&1.conversation_id == id))

    backend = start_backend(c.world, c.shown)

    # `/search` says which of its hits are archived.
    assert {:ok, %{"value" => %{"status" => "accepted"} = value}} =
             send_text(backend, scope(c.shown), "/search parser")

    rows = Map.new(value["feedback"]["rows"], &{&1["conversation_id"], &1["snippet"]})
    assert map_size(rows) == 2
    assert rows[id] =~ ~r/^archived · /
    refute rows[c.shown.id] =~ "archived"

    assert {:ok, %{"value" => %{"status" => "accepted", "identifiers" => [^id]}}} =
             send_text(backend, scope(c.shown), "/resume put away")

    assert Repo.get(Conversation, id).archived_at
  end
end
