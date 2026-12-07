defmodule SwarmCode.Domain.Pass87SyncedTest do
  @moduledoc """
  CLI-local tests for behaviours brought by the desktop pass 87 re-sync
  (desktop commit `b2982d0f`):

    * `Conversations.delete_turn/3` removes a finished turn along with the runs
      it launched, its side-chat follow-ups, their messages, nodes and
      checkpoints, while refusing live turns, compactions and runs belonging to
      another conversation.
    * An Ultra conversation turn writes `runs.mode == "ultra"` and names its
      root agent node `"Orchestrator"`, while a turn without the flag writes
      `"build"` and `"Assistant"`.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import SwarmCode.Test.C020Backend

  alias SwarmCode.Domain.Checkpoints.Checkpoint
  alias SwarmCode.Domain.{Conversations, Engine, Repo}
  alias SwarmCode.Domain.Conversations.{Message, Node, Run}

  setup_all do
    setup_world("pass87-synced")
  end

  setup c do
    {:ok, conv} = Conversations.create(c.project.id)
    on_exit(fn -> Engine.stop_all(conv.id) end)
    %{conversation: conv}
  end

  defp run!(conv, attrs \\ %{}) do
    {:ok, run} =
      Conversations.create_run(
        Map.merge(
          %{
            conversation_id: conv.id,
            kind: "chat",
            status: "done",
            prompt: "do it",
            started_at: DateTime.utc_now()
          },
          attrs
        )
      )

    run
  end

  defp message!(conv, attrs) do
    {:ok, m} =
      Conversations.create_message(Map.merge(%{conversation_id: conv.id, role: "user"}, attrs))

    m
  end

  defp node!(run, attrs \\ %{}) do
    at = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    Repo.insert!(
      struct(
        Node,
        Map.merge(
          %{
            run_id: run.id,
            kind: "op",
            op_type: "read_file",
            status: "done",
            title: "read",
            started_at: at,
            finished_at: at,
            inserted_at: at,
            updated_at: at
          },
          attrs
        )
      )
    )
  end

  defp checkpoint!(conv, run, attrs \\ %{}) do
    at = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    %Checkpoint{
      conversation_id: conv.id,
      run_id: run.id,
      previous_content: Map.get(attrs, :previous_content, "before")
    }
    |> Checkpoint.changeset(
      Map.merge(
        %{path: "/tmp/a.txt", restorable: true, inserted_at: at},
        Map.delete(attrs, :previous_content)
      )
    )
    |> Checkpoint.validate()
    |> Repo.insert!()
  end

  test "delete_turn removes a finished turn with what it launched and its follow-ups", c do
    conv = c.conversation

    root = run!(conv)
    u_root = message!(conv, %{role: "user", content: "hi", run_id: root.id})
    a_root = message!(conv, %{role: "assistant", content: "hello", run_id: root.id})
    node = node!(root)
    cp = checkpoint!(conv, root)

    launched = run!(conv, %{kind: "swarm", launched_by_run_id: root.id})
    m_launched = message!(conv, %{role: "swarm", content: "swarm done", run_id: launched.id})

    followup = run!(conv)

    u_follow =
      message!(conv, %{
        role: "user",
        content: "follow q",
        run_id: followup.id,
        reply_to_run_id: root.id
      })

    a_follow =
      message!(conv, %{
        role: "assistant",
        content: "follow a",
        run_id: followup.id,
        reply_to_run_id: root.id
      })

    bystander = run!(conv)
    u_bystander = message!(conv, %{role: "user", content: "other", run_id: bystander.id})

    assert {:ok, %{runs: runs, messages: messages}} = Conversations.delete_turn(conv.id, root.id)
    assert Enum.sort(runs) == Enum.sort([root.id, launched.id, followup.id])

    assert Enum.sort(messages) ==
             Enum.sort([u_root.id, a_root.id, m_launched.id, u_follow.id, a_follow.id])

    for id <- [root.id, launched.id, followup.id] do
      assert Conversations.get_run(id) == nil
    end

    for id <- [u_root.id, a_root.id, m_launched.id, u_follow.id, a_follow.id] do
      assert Conversations.get_message(id) == nil
    end

    assert Repo.get(Node, node.id) == nil
    assert Repo.get(Checkpoint, cp.id) == nil

    assert %Run{} = Conversations.get_run(bystander.id)
    assert %Message{} = Conversations.get_message(u_bystander.id)
  end

  test "delete_turn refuses a compaction and a run of another conversation", c do
    conv1 = c.conversation
    {:ok, conv2} = Conversations.create(c.project.id)

    compact = run!(conv1, %{kind: "compact"})
    m_compact = message!(conv1, %{role: "compact", content: "summary", run_id: compact.id})

    run2 = run!(conv2)
    m_run2 = message!(conv2, %{role: "user", content: "other conv", run_id: run2.id})

    assert {:error, :compact} = Conversations.delete_turn(conv1.id, compact.id)
    assert %Run{} = Conversations.get_run(compact.id)
    assert %Message{} = Conversations.get_message(m_compact.id)

    assert {:error, :not_found} = Conversations.delete_turn(conv1.id, run2.id)
    assert %Run{} = Conversations.get_run(run2.id)
    assert %Message{} = Conversations.get_message(m_run2.id)
  end

  test "delete_turn refuses a live turn", c do
    conv = c.conversation
    run = run!(conv, %{status: "running"})
    user = message!(conv, %{role: "user", content: "live", run_id: run.id})
    node = node!(run)
    cp = checkpoint!(conv, run)

    {:ok, _} = Registry.register(SwarmCode.Domain.Registry, {:run, run.id}, {conv.id, "chat"})

    assert run.id in Engine.running_runs(conv.id)
    assert {:error, :running} = Conversations.delete_turn(conv.id, run.id)

    assert %Run{} = Conversations.get_run(run.id)
    assert %Message{} = Conversations.get_message(user.id)
    assert %Node{} = Repo.get(Node, node.id)
    assert %Checkpoint{} = Repo.get(Checkpoint, cp.id)
  end

  test "an Ultra turn is written as ultra and its agent is the Orchestrator", c do
    {conv, _, _} = provider!(c, c.conversation, fn _turn -> {:text, "orchestrating"} end)
    {:ok, conv} = Conversations.update(conv, %{ultra: true})

    assert {:ok, run_id} = Engine.start_chat_turn(conv, "coordinate the mission")
    assert eventually(fn -> Conversations.get_run(run_id).status == "done" end)

    run = Conversations.get_run!(run_id)
    assert run.mode == "ultra"
    assert Conversations.get_node(run.root_node_id).name == "Orchestrator"
  end

  test "a turn without the flag is still build", c do
    {conv, _, _} = provider!(c, c.conversation, fn _turn -> {:text, "done"} end)

    assert {:ok, run_id} = Engine.start_chat_turn(conv, "rename it")
    assert eventually(fn -> Conversations.get_run(run_id).status == "done" end)

    run = Conversations.get_run!(run_id)
    assert run.mode == "build"
    assert Conversations.get_node(run.root_node_id).name == "Assistant"
  end
end
