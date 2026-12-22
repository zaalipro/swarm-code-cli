defmodule SwarmCode.Daemon.Wave2DaemonPerfTest do
  use ExUnit.Case, async: false

  import SwarmCode.Test.C020Backend

  alias SwarmCode.Daemon.Platform.MacOS
  alias SwarmCode.Daemon.Service.PersistedProjection
  alias SwarmCode.Domain.{Conversations, Repo}
  alias SwarmCode.Domain.Conversations.{Message, Node, Run}
  alias SwarmCode.Tools

  setup_all do
    setup_world("wave2-perf")
  end

  setup %{project: project} do
    root = Path.join(System.tmp_dir!(), "w2-daemon-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    {:ok, conv} = Conversations.create(project.id)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, project: project, conv: conv}
  end

  describe "#20 PersistedProjection octet_length, key-only paging, ROW_NUMBER, search" do
    test "octet_length matches byte lengths for ASCII, multibyte UTF-8, empty and NULL", %{
      conv: conv
    } do
      now = DateTime.utc_now()
      content = "hello ქართული 界 👩‍💻"

      {:ok, run} =
        Conversations.create_run(%{
          conversation_id: conv.id,
          kind: "chat",
          status: "done",
          prompt: "p",
          started_at: now
        })

      msg =
        %Message{
          conversation_id: conv.id,
          run_id: run.id,
          role: "user",
          content: content,
          reasoning: nil,
          position: 1,
          inserted_at: now,
          updated_at: now
        }
        |> Repo.insert!()

      {:ok, node} =
        Conversations.insert_node(%{
          run_id: run.id,
          kind: "agent",
          role: "lead",
          name: "lead",
          status: "done",
          result: "ok 界",
          detail: nil,
          error: nil
        })

      {:ok, rows, nil, nil} = PersistedProjection.records(conv.id, nil, nil, "before", 50)
      msg_row = Enum.find(rows, &(&1.id == msg.id))
      node_row = Enum.find(rows, &(&1.id == node.id))

      assert msg_row.text_bytes == byte_size(content)
      assert msg_row.reasoning_bytes == 0
      assert node_row.result_bytes == byte_size("ok 界")
      assert node_row.text_bytes == byte_size("ok 界")

      assert %{total: total} =
               PersistedProjection.detail(
                 conv.id,
                 %{kind: :conversation},
                 msg.id,
                 "content",
                 0,
                 100
               )

      assert total == byte_size(content)

      assert %{total: 0} =
               PersistedProjection.detail(
                 conv.id,
                 %{kind: :conversation},
                 msg.id,
                 "reasoning",
                 0,
                 100
               )

      assert {:ok, detail} = PersistedProjection.agent_detail(conv.id, run.id, node.id)
      assert detail.agent.result_bytes == byte_size("ok 界")
    end

    test "key-only records/5 pagination preserves ordering and cursors", %{conv: conv} do
      base = ~U[2026-01-01 00:00:00.000000Z]

      {:ok, run} =
        Conversations.create_run(%{
          conversation_id: conv.id,
          kind: "chat",
          status: "done",
          prompt: "p",
          started_at: base
        })

      msgs =
        for i <- 1..5 do
          %Message{
            conversation_id: conv.id,
            run_id: run.id,
            role: "user",
            content: "msg-#{i}",
            position: i,
            inserted_at: DateTime.add(base, i, :second),
            updated_at: DateTime.add(base, i, :second)
          }
          |> Repo.insert!()
        end

      {:ok, page1, before_cur, after_cur} =
        PersistedProjection.records(conv.id, nil, nil, "before", 2)

      assert Enum.map(page1, & &1.text) == ["msg-4", "msg-5"]
      assert before_cur == Enum.at(msgs, 3).id
      assert after_cur == nil

      {:ok, page2, before2, after2} =
        PersistedProjection.records(conv.id, nil, before_cur, "before", 2)

      assert Enum.map(page2, & &1.text) == ["msg-2", "msg-3"]
      assert before2 == Enum.at(msgs, 1).id
      assert after2 == Enum.at(msgs, 2).id

      {:ok, fwd, _, _} = PersistedProjection.records(conv.id, nil, after2, "after", 2)
      assert Enum.map(fwd, & &1.text) == ["msg-4", "msg-5"]

      assert {:error, :invalid_request} =
               PersistedProjection.records(conv.id, nil, "missing-id", "before", 2)
    end

    test "plans/2 ROW_NUMBER returns newest lead/root update_plan per run", %{conv: conv} do
      base = ~U[2026-01-01 00:00:00.000000Z]

      r1 =
        %Run{
          conversation_id: conv.id,
          kind: "swarm",
          status: "running",
          prompt: "1",
          started_at: base,
          inserted_at: base,
          updated_at: base
        }
        |> Repo.insert!()

      lead1 =
        %Node{
          run_id: r1.id,
          kind: "agent",
          role: "lead",
          name: "lead",
          status: "running",
          inserted_at: base,
          updated_at: base
        }
        |> Repo.insert!()

      worker1 =
        %Node{
          run_id: r1.id,
          kind: "agent",
          role: "worker",
          name: "w1",
          status: "running",
          parent_id: lead1.id,
          inserted_at: base,
          updated_at: base
        }
        |> Repo.insert!()

      %Node{
        run_id: r1.id,
        kind: "op",
        op_type: "update_plan",
        parent_id: lead1.id,
        status: "done",
        input: ~s({"step":"old"}),
        inserted_at: DateTime.add(base, 1, :second),
        updated_at: base
      }
      |> Repo.insert!()

      %Node{
        run_id: r1.id,
        kind: "op",
        op_type: "update_plan",
        parent_id: lead1.id,
        status: "done",
        input: ~s({"step":"new"}),
        inserted_at: DateTime.add(base, 2, :second),
        updated_at: base
      }
      |> Repo.insert!()

      %Node{
        run_id: r1.id,
        kind: "op",
        op_type: "update_plan",
        parent_id: worker1.id,
        status: "done",
        input: ~s({"step":"worker"}),
        inserted_at: DateTime.add(base, 3, :second),
        updated_at: base
      }
      |> Repo.insert!()

      assert PersistedProjection.plans(conv.id, [r1.id]) == %{r1.id => ~s({"step":"new"})}
    end

    test "conversation_search/3 keeps literal substring escaping for %, _, and backslash", %{
      project: project,
      conv: conv
    } do
      now = DateTime.utc_now()
      {:ok, other} = Conversations.create(project.id)

      %Message{
        conversation_id: conv.id,
        role: "user",
        content: ~s(100%_a\\b done),
        position: 1,
        inserted_at: now,
        updated_at: now
      }
      |> Repo.insert!()

      %Message{
        conversation_id: other.id,
        role: "user",
        content: ~s(100XYaZb done),
        position: 1,
        inserted_at: now,
        updated_at: now
      }
      |> Repo.insert!()

      assert {:ok, [found], false} =
               PersistedProjection.conversation_search(project.id, ~s(%_a\\b), 10)

      assert found.id == conv.id
    end
  end

  describe "#22 tool_command clean-exit fast path and grandchild reaping" do
    test "fast clean command exits without the old 100ms unconditional stall", %{root: root} do
      ctx = %{project_root: root, settings: %{command_timeout_ms: 2_000}}

      assert {:ok, _} =
               Tools.run("run_command", %{"command" => "printf warm"}, ctx, fn _, _ -> :ok end)

      t0 = System.monotonic_time(:millisecond)

      assert {:ok, out} =
               Tools.run("run_command", %{"command" => "printf fast"}, ctx, fn _, _ -> :ok end)

      elapsed = System.monotonic_time(:millisecond) - t0

      assert out =~ "fast"
      assert elapsed < 80
    end

    test "background grandchild ignoring SIGTERM is still killed after exit", %{root: root} do
      ctx = %{project_root: root, settings: %{command_timeout_ms: 2_000}}

      assert {:ok, out} =
               Tools.run(
                 "run_command",
                 %{
                   "command" => "(trap '' TERM; sleep 0.6; touch leaked) >/dev/null 2>&1 & exit 0"
                 },
                 ctx,
                 fn _, _ -> :ok end
               )

      assert out =~ "exit code 0"
      Process.sleep(800)
      refute File.exists?(Path.join(root, "leaked"))
    end
  end

  describe "#23 Platform.MacOS parse_detect" do
    test "parses active and none detect payloads and rejects malformed input" do
      assert {:ok, :none} =
               MacOS.parse_detect(
                 ~s({"version":1,"kind":"detect","uid":501,"desktop":{"active":false}}\n)
               )

      assert {:ok, {:active, %{pid: 42, uid: 501, application: "com.zaali.swarmcode"}}} =
               MacOS.parse_detect(
                 ~s({"version":1,"kind":"detect","uid":501,"desktop":{"active":true,"pid":42,"uid":501,"application":"com.zaali.swarmcode"}}\n)
               )

      assert {:error, :macos_platform_helper_unavailable} =
               MacOS.parse_detect(
                 ~s({"version":1,"kind":"detect","uid":501,"desktop":{"active":true,"pid":42,"uid":502,"application":"com.zaali.swarmcode"}}\n)
               )

      assert {:error, :macos_platform_helper_unavailable} =
               MacOS.parse_detect(
                 ~s({"version":1,"kind":"detect","uid":501,"desktop":{"active":false,"extra":1}}\n)
               )
    end
  end
end
