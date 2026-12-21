defmodule SwarmCode.Daemon.Service.PersistedProjectionIndexTest do
  @moduledoc """
  Verifies that PersistedProjection's record queries scope `represented_answer_query`
  by `conversation_id` (using SQLite's `messages` conversation index instead of a
  full-table `SCAN`) while preserving exact output equivalence across root agents,
  answering llm ops, non-matching llm ops, running ops, and tool ops.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias SwarmCode.Daemon.Service.PersistedProjection, as: Projection
  alias SwarmCode.Domain.{Cache, Conversations, Projects, Repo}
  alias SwarmCode.Domain.Conversations.{Message, Node, Run}

  setup_all do
    path =
      Path.join(System.tmp_dir!(), "proj-index-#{System.unique_integer([:positive])}")

    File.mkdir_p!(path)
    prior = Application.get_env(:swarm_code_daemon, :domain_config_dir)
    Application.put_env(:swarm_code_daemon, :domain_config_dir, Path.join(path, "config"))

    on_exit(fn ->
      Cache.clear()

      if prior,
        do: Application.put_env(:swarm_code_daemon, :domain_config_dir, prior),
        else: Application.delete_env(:swarm_code_daemon, :domain_config_dir)

      File.rm_rf!(path)
    end)

    start_supervised!(
      {Repo,
       database: Path.join(path, "fixture.db"),
       domain_fixture: true,
       pool_size: 2,
       journal_mode: :wal,
       log: false}
    )

    Ecto.Migrator.run(
      Repo,
      Application.app_dir(:swarm_code_daemon, "priv/domain_repo/migrations"),
      :up,
      all: true,
      log: false
    )

    %{path: path}
  end

  setup c do
    Cache.clear()
    root = Path.join(c.path, "proj-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    {:ok, project} = Projects.create(%{name: "ProjIndex", root_path: root})
    {:ok, conv} = Conversations.create(project.id)
    {:ok, other_conv} = Conversations.create(project.id)
    %{project: project, conv: conv, other_conv: other_conv}
  end

  test "represented_node_ids/2, records/5, and records_by_ids/2 match baseline semantics", %{
    conv: conv,
    other_conv: other_conv
  } do
    now = DateTime.utc_now()

    # Seed noise in another conversation to verify conversation isolation.
    {:ok, other_run} =
      Conversations.create_run(%{
        conversation_id: other_conv.id,
        kind: "chat",
        prompt: "other",
        status: "done",
        started_at: now
      })

    {:ok, _} =
      Conversations.insert_message(
        %{
          conversation_id: other_conv.id,
          run_id: other_run.id,
          role: "assistant",
          content: "Final answer"
        },
        other_conv.id
      )

    # Target conversation: run with root agent, matching done root llm op,
    # non-matching done root llm op, running root llm op, and a tool op.
    {:ok, run} =
      Conversations.create_run(%{
        conversation_id: conv.id,
        kind: "chat",
        prompt: "hello",
        status: "done",
        started_at: now
      })

    {:ok, root_agent} =
      Conversations.insert_node(%{
        run_id: run.id,
        kind: "agent",
        role: "lead",
        name: "assistant",
        status: "done",
        started_at: now
      })

    {:ok, run} = Conversations.update_run(run, %{root_node_id: root_agent.id})

    {:ok, _user_msg} =
      Conversations.insert_message(
        %{
          conversation_id: conv.id,
          run_id: run.id,
          role: "user",
          content: "hello"
        },
        conv.id
      )

    {:ok, assistant_msg} =
      Conversations.insert_message(
        %{
          conversation_id: conv.id,
          run_id: run.id,
          role: "assistant",
          content: "Final answer"
        },
        conv.id
      )

    {:ok, matching_llm_op} =
      Conversations.insert_node(%{
        run_id: run.id,
        parent_id: root_agent.id,
        kind: "op",
        op_type: "llm",
        name: "llm",
        status: "done",
        result: "Final answer",
        started_at: now
      })

    {:ok, different_llm_op} =
      Conversations.insert_node(%{
        run_id: run.id,
        parent_id: root_agent.id,
        kind: "op",
        op_type: "llm",
        name: "llm",
        status: "done",
        result: "Intermediate thought",
        started_at: now
      })

    {:ok, running_llm_op} =
      Conversations.insert_node(%{
        run_id: run.id,
        parent_id: root_agent.id,
        kind: "op",
        op_type: "llm",
        name: "llm",
        status: "running",
        result: "Final answer",
        started_at: now
      })

    {:ok, tool_op} =
      Conversations.insert_node(%{
        run_id: run.id,
        parent_id: root_agent.id,
        kind: "op",
        op_type: "read_file",
        name: "read_file",
        status: "done",
        result: "Final answer",
        started_at: now
      })

    all_node_ids = [
      root_agent.id,
      matching_llm_op.id,
      different_llm_op.id,
      running_llm_op.id,
      tool_op.id
    ]

    # Only the root agent and the done root llm op whose result equals the assistant message
    # are represented by the assistant message.
    represented = Projection.represented_node_ids(conv.id, all_node_ids) |> MapSet.new()
    assert represented == MapSet.new([root_agent.id, matching_llm_op.id])

    # `records/5` excludes the represented nodes and includes messages + remaining nodes.
    {:ok, rows, _before_cursor, _after_cursor} =
      Projection.records(conv.id, nil, nil, "before", 50)

    ids = MapSet.new(rows, & &1.id)

    assert MapSet.member?(ids, assistant_msg.id)
    assert MapSet.member?(ids, different_llm_op.id)
    assert MapSet.member?(ids, running_llm_op.id)
    assert MapSet.member?(ids, tool_op.id)
    refute MapSet.member?(ids, root_agent.id)
    refute MapSet.member?(ids, matching_llm_op.id)

    # `records_by_ids/2` returns the exact same filtered subset as `records/5`.
    subset = Projection.records_by_ids(conv.id, [assistant_msg.id, root_agent.id, tool_op.id])
    assert Enum.map(subset, & &1.id) |> MapSet.new() == MapSet.new([assistant_msg.id, tool_op.id])
  end

  test "EXPLAIN QUERY PLAN uses conversation_id index on messages and never full-scans messages",
       %{conv: conv} do
    # Build the exact query shape used by PersistedProjection.records/5 and verify its SQLite plan.
    represented_answer =
      from(m in Message,
        where:
          m.conversation_id == ^conv.id and
            m.run_id == parent_as(:record_run).id and m.role == "assistant" and
            (parent_as(:record_node).id == parent_as(:record_run).root_node_id or
               (m.content != "" and parent_as(:record_node).status == "done" and
                  parent_as(:record_node).parent_id == parent_as(:record_run).root_node_id and
                  parent_as(:record_node).kind == "op" and
                  parent_as(:record_node).op_type == "llm" and
                  parent_as(:record_node).result == m.content)),
        select: 1
      )

    node_query =
      from(n in Node,
        as: :record_node,
        join: r in Run,
        as: :record_run,
        on: r.id == n.run_id,
        where: r.conversation_id == ^conv.id,
        where:
          not ((n.id == r.root_node_id or
                  (n.status == "done" and n.parent_id == r.root_node_id and n.kind == "op" and
                     n.op_type == "llm")) and exists(subquery(represented_answer))),
        select: n.id
      )

    {sql, params} = Ecto.Adapters.SQL.to_sql(:all, Repo, node_query)
    %{rows: plan_rows} = Ecto.Adapters.SQL.query!(Repo, "EXPLAIN QUERY PLAN " <> sql, params)
    details = Enum.map(plan_rows, &List.last/1)

    assert Enum.any?(details, &String.contains?(&1, "messages_conversation_id")),
           "expected SQLite to use a messages conversation_id index, got:\n#{Enum.join(details, "\n")}"

    refute Enum.any?(details, &Regex.match?(~r/\bSCAN\b.*messages/i, &1)),
           "unexpected full-table SCAN on messages:\n#{Enum.join(details, "\n")}"
  end
end
