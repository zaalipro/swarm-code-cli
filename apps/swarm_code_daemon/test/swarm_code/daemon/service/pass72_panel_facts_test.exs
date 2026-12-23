defmodule SwarmCode.Daemon.Service.Pass72PanelFactsTest do
  @moduledoc """
  pass72 S: the side panel's derivations from seeded agent rows and
  operations — the P3 state, the one plain sentence, the rolling lane, the
  finding and its `path:line` refs, the needs-you band and workflow phases.
  None of them may carry an id, a branch or a worktree path.
  """
  use ExUnit.Case, async: true
  alias SwarmCode.Daemon.Service.PanelFacts, as: Facts

  @t0 ~U[2026-09-24 10:00:00.000000Z]
  @root "/Users/me/dev/app"
  @worktree "/Users/me/dev/app/.swarm_code/worktrees/2404157a/engine-review-bd868c6f"

  defp at(s), do: DateTime.add(@t0, round(s * 1000), :millisecond)
  defp t0_ms, do: DateTime.to_unix(@t0, :millisecond)

  defp agent(attrs \\ %{}),
    do:
      Map.merge(
        %{
          id: "a1",
          status: "running",
          name: "engine-review",
          error: nil,
          tokens_in: 1200,
          tokens_out: 300,
          started_at: @t0,
          finished_at: nil,
          result_head: nil,
          detail: "isolated in swarm/2404157a/engine-review-bd868c6f",
          workspace_path: @worktree
        },
        attrs
      )

  defp op(type, title, from, to, attrs \\ %{}),
    do:
      Map.merge(
        %{
          id: "op-#{type}-#{from}",
          parent_id: "a1",
          op_type: type,
          status: if(to, do: "done", else: "running"),
          title: title,
          detail: "",
          started_at: at(from),
          finished_at: to && at(to)
        },
        attrs
      )

  defp facts(n, ops, opts \\ []),
    do: Facts.agent(n, ops, Keyword.merge([roots: [@root, n[:workspace_path]]], opts))

  describe "state and sentence" do
    test "an open tool is working, and the sentence names what it does" do
      f = facts(agent(), [op("read_file", "read lib/app/engine.ex", 50, nil)])
      assert f["panel_state"] == "working"
      assert f["now"] == "reading lib/app/engine.ex"

      assert facts(agent(), [op("grep", "grep Escape|esc", 50, nil)])["now"] ==
               ~s(searching "Escape|esc")

      assert facts(agent(), [op("run_command", "run: mix test test/app_test.exs", 50, nil)])[
               "now"
             ] == "running mix test test/app_test.exs"

      assert facts(agent(), [op("edit_file", "edit lib/y.ex", 50, nil)])["now"] ==
               "editing lib/y.ex"

      assert facts(agent(), [op("web_fetch", "fetch https://hexdocs.pm/x", 5, nil)])["now"] ==
               "fetching hexdocs.pm"
    end

    test "a worktree path in a title is shown relative to the worktree" do
      f = facts(agent(), [op("read_file", "read #{@worktree}/lib/app/run.ex", 5, nil)])
      assert f["now"] == "reading lib/app/run.ex"

      f = facts(agent(), [op("run_command", "run: mix test (in #{@worktree})", 5, nil)])
      assert f["now"] == "running mix test"
    end

    test "an open think quotes the freshest complete sentence of its reasoning" do
      llm =
        op("llm", "thinking", 40, nil, %{
          detail: "I read the stop path. Now tracing how RunServer stops agents. It then"
        })

      f = facts(agent(), [llm])
      assert f["panel_state"] == "thinking"
      assert f["now"] == "Now tracing how RunServer stops agents."
    end

    test "a finished think gives its opening sentence; no reasoning at all says thinking" do
      llm = op("llm", "thinking", 10, 20, %{detail: "Weighing flush safety first. Then more."})
      open = op("llm", "thinking", 21, nil, %{detail: ""})
      # An open think with no sentence yet: the one before it.
      assert facts(agent(), [open, llm])["now"] == "Weighing flush safety first."
      assert facts(agent(), [open])["now"] == "thinking"
      # With only the finished one, the state is working between steps.
      assert facts(agent(), [llm])["now"] == "working"
    end

    test "regression (QA Q13): narration is not the sentence" do
      think = fn text -> op("llm", "thinking", 40, nil, %{detail: text}) end

      assert facts(agent(), [think.("Let me start by exploring the repository structure.")])[
               "now"
             ] ==
               "exploring the repository structure."

      assert facts(agent(), [think.("Now let me read the router. ")])["now"] ==
               "reading the router."

      assert facts(agent(), [think.("I'll check the plug tests.")])["now"] ==
               "checking the plug tests."

      # Nothing said: the newest tool within 30 s, else "thinking".
      read = op("read_file", "read lib/app/router.ex", 30, 31)

      assert facts(agent(), [think.("I have enough information."), read])["now"] ==
               "reading lib/app/router.ex"

      assert facts(agent(), [think.("I have enough information.")])["now"] == "thinking"

      # A list after a colon is not a sentence that ends at "1.".
      done =
        op("llm", "thinking", 10, 20, %{
          detail: "Two parts matter here: 1. The plug. 2. The router."
        })

      open = op("llm", "thinking", 21, nil, %{detail: ""})
      refute facts(agent(), [open, done])["now"] =~ ": 1."
    end

    test "of the text of an open call its whole sentences are kept, once one says something" do
      assert Facts.live_text("I read the stop pa", nil) == nil
      # Whole only once a word follows it: "lib/app." can go on as "lib/app.ex".
      assert Facts.live_text("I read the stop path in lib/app.", nil) == nil

      kept = Facts.live_text("I read the stop path. Now I tra", nil)
      assert kept == "I read the stop path."
      assert Facts.live_text("I read the stop path. Ok. Now I tra", "x") =~ kept

      # A new text, the answer after the reasoning, says nothing yet.
      assert Facts.live_text("", kept) == kept
      assert Facts.live_text("Good. I have enough information. The", kept) == kept
    end

    test "a text that slides past gives each of its sentences once, whole" do
      sentences = [
        "The first driver keeps one connection per process.",
        "The second one shares a pool, and a caller waits in a queue until a connection is free, " <>
          "which is the reason for the long tail in the numbers.",
        "Both retry a lost connection.",
        "Neither says so in its log."
      ]

      text = Enum.join(sentences, " ") <> " So"

      kept =
        for n <- 1..String.length(text), reduce: [nil] do
          # What the engine sends: the last 160 characters.
          [held | _] = kept ->
            [Facts.live_text(String.slice(text, max(n - 160, 0), min(n, 160)), held) | kept]
        end

      think = &op("llm", "thinking", 40, nil, %{detail: &1 || ""})

      assert kept
             |> Enum.reverse()
             |> Enum.map(&facts(agent(), [think.(&1)])["now"])
             |> Enum.dedup() ==
               ["thinking" | Enum.map(sentences, &Facts.clip(&1, 80))]
    end

    test "a lead blocked on spawned agents waits, and counts them" do
      spawns =
        for {n, i} <- Enum.with_index(~w(data llm web)),
            do: op("spawn_agent", "agent #{n}", i, nil, %{id: "s#{i}"})

      f = facts(agent(%{name: "Lead"}), spawns)
      assert f["panel_state"] == "waiting"
      assert f["now"] == "waiting on 3 agents"

      one = facts(agent(), [op("spawn_agent", "agent data-review", 1, nil)])
      assert one["now"] == "waiting on data-review"
    end

    test "needs you: the state and a short sentence; the band carries the text" do
      waiting = op("run_command", "run: mix test", 50, nil, %{status: "awaiting_approval"})
      f = facts(agent(), [waiting])
      assert f["panel_state"] == "needs_you"
      assert f["now"] == "wants to run a command"
      assert f["lane_now"] == "wait_you"

      approval = %{
        "kind" => "approval",
        "node_id" => "op1",
        "approval" => %{"tool" => "edit_file", "arguments_preview" => ~s({"path":"lib/y.ex"})}
      }

      assert facts(agent(), [], interactions: [approval])["now"] == "wants to edit lib/y.ex"

      question = %{"kind" => "question", "node_id" => "op2"}
      assert facts(agent(), [], interactions: [question])["now"] == "has a question for you"
    end

    test "done states the finding; failed states the error; nothing leaks the branch" do
      done =
        agent(%{
          status: "done",
          finished_at: at(97),
          result_head:
            "## Findings\n\n1. **Stream retries may repeat a tool call** in `lib/llm/stream.ex:118`. More.\n" <>
              "2. See lib/llm/parser.ex:42 and #{@worktree}/lib/tools/run.ex:7, again lib/llm/stream.ex:118."
        })

      f = facts(done, [])
      assert f["panel_state"] == "done"
      assert f["finding"] == "Stream retries may repeat a tool call in lib/llm/stream.ex:118."
      assert f["now"] == f["finding"]

      assert f["finding_refs"] == [
               "lib/llm/stream.ex:118",
               "lib/llm/parser.ex:42",
               "lib/tools/run.ex:7"
             ]

      assert f["elapsed_ms"] == 97_000
      assert f["lane"] == [] and f["lane_at"] == nil

      failed = agent(%{status: "failed", error: "rate limited by the provider. Retrying later."})
      assert facts(failed, [])["now"] == "failed: rate limited by the provider."

      for f <- [facts(agent(), []), f, facts(failed, [])],
          value <- Map.values(f),
          is_binary(value) do
        refute value =~ "swarm/"
        refute value =~ "worktrees"
        refute value =~ "isolated"
      end
    end

    test "a finding drops a leading severity label" do
      done =
        agent(%{
          status: "done",
          result_head: "1. medium lib/a.ex:51 — casts :role from attrs. Then."
        })

      # pass72 G4 (QA Q4): the leading path:line moves to the refs (D2's
      # `» sentence · fake.ex:88`).
      assert facts(done, [])["finding"] == "casts :role from attrs."
      assert facts(done, [])["finding_refs"] == ["lib/a.ex:51"]
    end

    test "regression (QA Q4): a leading path with line ranges is not the sentence" do
      done =
        agent(%{
          status: "done",
          result_head:
            "lib/ailogic_web/plugs/body_size_limit.ex :20-22 + :31,37: security plug is broken. More."
        })

      assert facts(done, [])["finding"] == "security plug is broken."
      assert facts(done, [])["finding_refs"] == []
    end

    test "regression (QA Q4): a workflow step's structured findings read as a finding" do
      json =
        Jason.encode!(%{
          "findings" => [
            %{
              "detail" =>
                "The section asserts that a React SPA lives at web/. But every file is deleted.",
              "file" => "docs/angular-migration-plan.md",
              "line" => 7,
              "severity" => "high",
              "title" => "The plan describes a tree the change deletes"
            },
            %{"detail" => "Second thing is off. More.", "file" => "lib/b.ex", "line" => 3}
          ]
        })

      done = agent(%{status: "done", result_head: json})
      facts = facts(done, [])
      assert facts["finding"] == "The plan describes a tree the change deletes"
      assert facts["finding_refs"] == ["docs/angular-migration-plan.md:7", "lib/b.ex:3"]

      empty = agent(%{status: "done", result_head: ~s({"findings":[]})})
      assert facts(empty, [])["finding"] == "No findings."

      # The 4 KB head cut inside the second item keeps the first.
      cut = agent(%{status: "done", result_head: binary_part(json, 0, byte_size(json) - 30)})
      assert facts(cut, [])["finding"] == "The plan describes a tree the change deletes"
      refute facts(cut, [])["finding"] =~ "{"

      alias SwarmCode.Daemon.Service.AgentDetail

      assert [
               %{"n" => 1, "severity" => "high", "ref" => "docs/angular-migration-plan.md:7"},
               %{"n" => 2, "text" => "Second thing is off.", "ref" => "lib/b.ex:3"}
             ] = AgentDetail.findings(json, [])
    end

    # pass72 F (P's request 2): the engine's notes on a worker's report are
    # not its finding.
    test "a finding skips the engine's branch and patch notes" do
      done =
        agent(%{
          status: "done",
          result_head:
            "Done.\n\n[Changes on branch swarm/2404157a/web-review (2 files changed). " <>
              "Integrate them with the integrate_agent tool when they are good.]\n" <>
              "Delta patch captured: 812 bytes, 2 files changed"
        })

      assert facts(done, [])["finding"] == nil
      refute facts(done, [])["now"] =~ "swarm/"

      found =
        agent(%{
          status: "done",
          result_head: "[No file changes.]\nThe flush can race the stop in lib/a.ex:9."
        })

      assert facts(found, [])["finding"] == "The flush can race the stop in lib/a.ex:9."
    end

    # pass72 F (live): the real reports opened with narration; the panel said
    # "I've reviewed the core business logic modules." for every reviewer.
    test "a narrated opening gives way to the first numbered finding" do
      done =
        agent(%{
          status: "done",
          result_head:
            "I've reviewed the core business logic modules.\n\n## Findings\n\n" <>
              "1. **High:** the runner retries forever on a 500 (lib/ailogic/automations/runner.ex:127).\n" <>
              "2. Low: a TODO in lib/ailogic/audit.ex:12.\n"
        })

      assert facts(done, [])["finding"] == "the runner retries forever on a 500."
      assert "lib/ailogic/automations/runner.ex:127" in facts(done, [])["finding_refs"]

      cited =
        agent(%{
          status: "done",
          result_head: "The flush races the stop in lib/a.ex:9.\n\n1. Other."
        })

      assert facts(cited, [])["finding"] == "The flush races the stop in lib/a.ex:9."
    end

    test "queued, paused and stopped say so; tokens add up" do
      assert facts(agent(%{status: "queued"}), [])["now"] == "queued"
      assert facts(agent(%{status: "paused"}), [])["panel_state"] == "paused"
      assert facts(agent(%{status: "stopped"}), [])["panel_state"] == "stopped"
      assert facts(agent(), [])["tokens"] == 1500
    end

    test "every sentence fits 80 bytes and a finding 160, cut on a character" do
      long = String.duplicate("ü", 200)
      f = facts(agent(), [op("read_file", "read " <> long, 1, nil)])
      assert byte_size(f["now"]) <= 80 and String.valid?(f["now"]) and f["now"] =~ "…"

      done = agent(%{status: "done", result_head: String.duplicate("word ", 100) <> "."})
      assert byte_size(facts(done, [])["finding"]) <= 160
    end

    test "ids never reach a sentence" do
      id = "3f2a9c1e-1b2c-4d5e-8f90-123456789abc"
      f = facts(agent(), [op("read_file", "read notes/#{id}.md", 1, nil)])
      refute f["now"] =~ id
    end
  end

  describe "lane" do
    test "12 five-second cells anchored at the last event, the dominant kind per cell" do
      ops = [
        op("llm", "thinking", 0, 4),
        op("read_file", "read a", 5, 6),
        op("llm", "thinking", 6, 9.5),
        op("edit_file", "edit b", 10, 14),
        op("run_command", "run: mix test", 15, 30)
      ]

      f = facts(agent(), ops)
      # The last event is at 30 s: the window is [-30 s, 30 s).
      assert f["lane_at"] == t0_ms() + 30_000
      assert length(f["lane"]) == 12

      assert f["lane"] ==
               ~w(idle idle idle idle idle idle think think write tools tools tools)

      assert f["lane_now"] == "idle"
    end

    test "an open op runs to the anchor and is the kind still going on" do
      ops = [op("run_command", "run: mix test", 2, nil), op("read_file", "read a", 0, 1)]
      f = facts(agent(), ops)
      assert f["lane_at"] == t0_ms() + 5_000
      assert List.last(f["lane"]) == "tools"
      assert f["lane_now"] == "tools"
    end

    test "waiting on other agents is idle in the lane; waiting on you is ▒" do
      assert Facts.kind(%{op_type: "spawn_agent", status: "running"}) == :idle
      assert Facts.kind(%{op_type: "run_command", status: "awaiting_approval"}) == :wait_you
      assert Facts.kind(%{op_type: "write_file", status: "done"}) == :write
      assert Facts.kind(%{op_type: "llm", status: "done"}) == :think
    end

    test "ties go to the kind that matters most" do
      ops = [op("llm", "thinking", 0, 2.5), op("edit_file", "edit b", 2.5, 5)]
      assert List.last(Facts.lane(ops, t0_ms() + 5_000, 12, 5_000)) == :write
    end

    test "no ops: no lane" do
      f = facts(agent(), [])
      assert f["lane"] == [] and f["lane_at"] == nil
    end
  end

  describe "run facts" do
    test "the needs-you band is oldest first with the literal request and its agent" do
      agents = %{
        "a1" => %{"id" => "a1", "name" => "web-review"},
        "a2" => %{"id" => "a2", "name" => "data"}
      }

      interactions = [
        %{
          "kind" => "approval",
          "node_id" => "op2",
          "created_at" => 9,
          "approval" => %{
            "tool" => "edit_file",
            "command" => nil,
            "arguments_preview" => ~s({"path":"#{@root}/lib/y.ex"}),
            "reason" => "auto mode asks before edits",
            "agent_id" => nil,
            "requested_at" => 200
          }
        },
        %{
          "kind" => "approval",
          "node_id" => "op1",
          "approval" => %{
            "tool" => "run_command",
            "command" => "mix test test/swarm_code_web --only ui",
            "reason" => "read-only run, so commands ask",
            "agent_id" => "a1",
            "agent_name" => "web-review",
            "requested_at" => 100
          }
        },
        %{
          "kind" => "question",
          "node_id" => "op3",
          # pass75: a row's created_at is a microsecond stamp; the band's
          # requested_at is unix ms (300 here), so the order is unchanged.
          "created_at" => 300_000,
          "question" => %{"prompt" => "Which branch?"}
        }
      ]

      band = Facts.needs_you(interactions, agents, %{"op2" => "a2", "op3" => "a2"}, [@root])

      assert [
               %{
                 "kind" => "approval",
                 "agent_id" => "a1",
                 "agent_name" => "web-review",
                 "text" => "mix test test/swarm_code_web --only ui",
                 "reason" => "read-only run, so commands ask",
                 "requested_at" => 100,
                 "node_id" => "op1"
               },
               %{
                 "kind" => "approval",
                 "agent_id" => "a2",
                 "agent_name" => "data",
                 "text" => "edit lib/y.ex"
               },
               %{
                 "kind" => "question",
                 "agent_id" => "a2",
                 "text" => "Which branch?",
                 "reason" => ""
               }
             ] = band
    end

    # pass75 interview (task 205): one item per ask, its headers in index order.
    test "an ask's question rows are one item with its headers, options and ms" do
      question = fn index, header, extra ->
        %{
          "kind" => "question",
          "node_id" => "op9",
          "created_at" => 5_000_000,
          "question" =>
            Map.merge(
              %{
                "prompt" => "Question #{index}?",
                "index" => index,
                "header" => header,
                "options" => [%{"id" => "x#{index}", "label" => "X"}],
                "requested_at" => 4_000
              },
              extra
            )
        }
      end

      rows = [
        question.(2, "Delivery", %{}),
        question.(0, "Format", %{"options" => Enum.map(1..4, &%{"id" => "o#{&1}"})}),
        question.(1, "Fields", %{})
      ]

      assert [item] = Facts.needs_you(rows, %{}, %{})
      assert item["questions"] == ["Format", "Fields", "Delivery"]
      assert item["options"] == 4
      assert item["requested_at"] == 4_000
      assert item["text"] == "Question 0?"
      assert item["node_id"] == "op9"

      unnamed = [
        question.(0, "Format", %{"requested_at" => nil}),
        question.(1, nil, %{"requested_at" => nil})
      ]

      assert [item] = Facts.needs_you(unnamed, %{}, %{})
      assert item["questions"] == ["Format", "Question 2"]
      assert item["requested_at"] == div(5_000_000, 1000)
    end

    test "an approval item names no questions and no options" do
      approval = %{
        "kind" => "approval",
        "node_id" => "op1",
        "created_at" => 9,
        "approval" => %{"tool" => "run_command", "command" => "ls", "requested_at" => 1}
      }

      assert [%{"questions" => [], "options" => 0}] = Facts.needs_you([approval], %{}, %{})
    end

    test "workflow phases come from the declared list and the current phase" do
      wf = %{phases: ~w(scan plan implement verify report), phase: "implement"}

      agents = [
        %{phase: "scan", status: "done"},
        %{phase: "implement", status: "running"},
        %{phase: "implement", status: "done"}
      ]

      assert [
               %{"name" => "scan", "state" => "done", "agent_count" => 1, "done" => 1},
               %{"name" => "plan", "state" => "done", "agent_count" => 0},
               %{
                 "name" => "implement",
                 "state" => "running",
                 "agent_count" => 2,
                 "live" => 1,
                 "done" => 1
               },
               %{"name" => "verify", "state" => "queued"},
               %{"name" => "report", "state" => "queued"}
             ] = Facts.phases(wf, agents, "running")

      assert [_, _, %{"state" => "waiting"} | _] = Facts.phases(wf, agents, "waiting_user")
      assert Facts.phases(%{phases: [], phase: nil}, agents, "running") == []
    end

    test "a finished phase whose agents all failed is failed; a mixed or running one is not" do
      wf = %{phases: ~w(scan plan implement), phase: "implement"}

      agents = [
        %{phase: "scan", status: "failed"},
        %{phase: "scan", status: "failed"},
        %{phase: "plan", status: "failed"},
        %{phase: "plan", status: "done"},
        %{phase: "implement", status: "failed"}
      ]

      states = fn phases -> Enum.map(phases, & &1["state"]) end

      assert states.(Facts.phases(wf, agents, "running")) == ~w(failed done running)
      assert states.(Facts.phases(wf, agents, "done")) == ~w(failed done failed)
      # Agents that were not read may have worked: nothing is concluded.
      assert states.(Facts.phases(wf, agents, "done", false)) == ~w(done done done)
      # A phase without agents did not fail.
      assert states.(Facts.phases(wf, [], "done")) == ~w(done done done)
    end
  end

  describe "tool calls" do
    @slot 200_000_000

    test "one slot is one digit that ends at calls_at" do
      assert Facts.calls(%{}) == %{}
      assert Facts.calls(%{@slot => 3}) == %{"calls" => "3", "calls_at" => (@slot + 1) * 5_000}
    end

    test "a gap is zeros, and a slot holds at most 35 calls" do
      assert %{"calls" => "302"} = Facts.calls(%{@slot => 3, (@slot + 2) => 2})
      assert %{"calls" => "az"} = Facts.calls(%{@slot => 10, (@slot + 1) => 40})
    end

    test "only the last 64 slots are sent, the newest last" do
      facts = Facts.calls(Map.new(0..69, &{@slot + &1, if(&1 == 6, do: 2, else: 1)}))
      assert facts["calls"] == "2" <> String.duplicate("1", 63)
      assert facts["calls_at"] == (@slot + 70) * 5_000

      assert %{"calls" => "1"} = Facts.calls(%{@slot => 9, (@slot + 64) => 1})
    end

    # `ops` are newest first; four of an agent are read.
    defp follow(ops, held, oldest \\ nil), do: Facts.follow_calls(ops, held, 4, oldest)
    defp slot(s), do: div(DateTime.to_unix(at(s)), 5)
    defp greps(seconds, attrs \\ %{}), do: for(s <- seconds, do: op("grep", "", s, s, attrs))

    test "a young run's calls are all among its newest operations" do
      ops = [op("llm", "", 12, nil), op("grep", "", 11, 12), op("grep", "", 10, 11)]
      assert follow(ops, nil) == {%{"a1" => %{slot(10) => 2}}, slot(12)}
      assert follow([], nil) == {%{}, 0}
    end

    test "what the newest operations leave out was counted before" do
      {_, _} = held = follow(greps([20, 10, 0]), nil)
      assert {%{"a1" => slots}, newest} = follow(greps([41, 40, 20, 10]), held)
      assert slots == %{slot(0) => 1, slot(10) => 1, slot(20) => 1, slot(40) => 2}
      assert newest == slot(40)
    end

    test "a gap asks for the history, and the history closes it" do
      assert follow(greps([40, 30, 20, 10]), nil) == nil
      held = follow(greps([10, 0]), nil)
      # The call at 15 s can be one of several that nobody counted.
      assert follow(greps([40, 30, 20, 15]), held) == nil

      history = %{"a1" => %{slot(0) => 1, slot(10) => 3, slot(15) => 2}}
      assert {%{"a1" => slots}, _} = follow(greps([40, 30, 20, 15]), {history, :all})
      assert slots[slot(15)] == 2 and slots[slot(10)] == 3 and slots[slot(40)] == 1
    end

    test "an agent that a cut list leaves out keeps its calls" do
      [oldest] = greps([30])
      held = {%{"a2" => %{slot(5) => 2}}, slot(35)}
      ops = greps([50, 40, 30])
      assert {%{"a1" => _, "a2" => own}, _} = follow(ops, held, oldest)
      assert own == %{slot(5) => 2}
      # Nobody knows what it did between the two lists.
      assert follow(ops, {%{}, slot(30)}, oldest) == nil
      assert follow(ops, nil, oldest) == nil
    end

    test "followed calls are the counted ones, whatever the pace" do
      :rand.seed(:exsss, {1, 2, 3})

      # Runs of 40 reloads each; the lists of the second half are cut.
      histories_read =
        for limit <- [1_000, 14], _run <- 1..40 do
          {_, _, read} = Enum.reduce(1..40, {[], nil, 0}, fn _, seen -> reload(seen, limit) end)
          read
        end

      assert Enum.sum(histories_read) in 1..(80 * 40 - 1)
    end

    defp reload({all, held, read}, limit) do
      all = Enum.reduce(1..:rand.uniform(14), all, fn _, all -> [any_op(all) | all] end)

      ops =
        all
        |> Enum.group_by(& &1.parent_id)
        |> Enum.flat_map(fn {_, own} -> Enum.take(own, 4) end)
        |> Enum.sort_by(& &1.n, :desc)
        |> Enum.take(limit)

      oldest = if length(ops) == limit, do: List.last(ops)
      counted = all_calls(all)
      followed = follow(ops, held, oldest)
      {calls, _} = held = followed || follow(ops, {counted, :all}, oldest)
      for {id, slots} <- counted, do: assert(Facts.calls(calls[id]) == Facts.calls(slots))

      {all, held, if(followed, do: read, else: read + 1)}
    end

    # The next operation of a run: one of five agents, up to 8 s after the last.
    defp any_op(all) do
      {n, s} = if all == [], do: {0, 0}, else: {hd(all).n, hd(all).s}
      s = s + :rand.uniform() * 8
      agent = "a#{:rand.uniform(5)}"
      op(Enum.random(~w(grep read_file llm)), "", s, s, %{parent_id: agent, n: n + 1, s: s})
    end

    defp all_calls(ops) do
      ops
      |> Enum.group_by(& &1.parent_id)
      |> Map.new(fn {id, own} ->
        {id, Enum.frequencies(for(o <- own, o.op_type != "llm", do: slot(o.s)))}
      end)
    end
  end

  describe "said" do
    test "the newest thing the agent said, on one line and without paths of its worktree" do
      ops = [
        op("llm", "thinking", 50, nil, %{said: nil}),
        op("llm", "thinking", 40, 41, %{said: " \n "}),
        op("llm", "thinking", 30, 31, %{
          said: "I read\n\n  #{@worktree}/lib/app.ex,\tnow the tests."
        }),
        op("llm", "thinking", 10, 11, %{said: "I start with the domain."})
      ]

      assert facts(agent(), ops)["said"] == "I read lib/app.ex, now the tests."
      assert facts(agent(), Enum.reverse(ops))["said"] == "I read lib/app.ex, now the tests."
    end

    test "it is cut to 200 bytes on a character boundary" do
      said = facts(agent(), [op("llm", "", 1, 2, %{said: String.duplicate("é", 300)})])["said"]
      assert byte_size(said) <= 200 and String.valid?(said)
      assert String.starts_with?(said, String.duplicate("é", 90))
    end

    test "without operations it is the finding, else the last words, else absent" do
      done = agent(%{status: "done", result_head: "The queue drops a job. More text."})
      assert facts(done, [])["said"] == "The queue drops a job."

      limited =
        agent(%{
          status: "done",
          error_kind: "turn_budget",
          max_turns: 30,
          result_head: "Two of four are read. More text."
        })

      assert facts(limited, [])["finding"] == nil
      assert facts(limited, [])["said"] == "Two of four are read."

      refute Map.has_key?(facts(agent(%{status: "failed"}), []), "said")
      refute Map.has_key?(facts(done, [op("grep", "grep a", 1, 2)]), "said")
    end
  end

  describe "detail life" do
    alias SwarmCode.Daemon.Service.AgentDetail

    defp detail(n, ops, opts) do
      n =
        Map.merge(
          %{
            run_id: "r1",
            role: "worker",
            title: "",
            parent_id: nil,
            depth: 1,
            cost_usd: nil,
            turn: nil,
            max_turns: nil,
            changes_stat: nil,
            prompt: "Review it.",
            result: nil,
            result_bytes: 0
          },
          n
        )

      AgentDetail.build(%{agent: n, ops: ops, siblings: [], changed: []}, opts)
    end

    test "regression (QA Q5): a wait on you is drawn to the clock while it lasts" do
      ops = [
        op("llm", "think", 0, 10),
        op("run_command", "run: mix test", 10, nil, %{status: "awaiting_approval", tail: ""})
      ]

      life = detail(agent(), ops, now: t0_ms() + 40_000)["life"]
      assert length(life) >= 38
      assert life |> Enum.drop(12) |> Enum.all?(&(&1 == "wait_you")), inspect(life)
    end

    test "regression (QA Q8): a command says asked, blocked, denied or ran, once" do
      ops = [
        op("run_command", "run: mix test", 0, 1, %{tail: "3 tests, 0 failures\n"}),
        op("run_command", "run: echo hi", 2, 3, %{
          status: "failed",
          error: "blocked by Read-only approval mode",
          tail: ""
        }),
        op("run_command", "run: rm -rf tmp", 4, 5, %{
          status: "failed",
          error: "denied by user",
          tail: ""
        }),
        op("run_command", "run: mix compile", 6, nil, %{status: "awaiting_approval", tail: ""})
      ]

      activity = detail(agent(), ops, now: t0_ms() + 10_000)["activity"]

      assert Enum.map(activity, &{&1["title"], &1["quote"]}) == [
               {"ran mix test", "3 tests, 0 failures"},
               {"blocked: echo hi", "blocked by Read-only approval mode"},
               {"you denied rm -rf tmp", nil},
               {"asked to run mix compile", "waiting for your answer"}
             ]
    end

    test "regression (QA Q5): a workflow step's thinking fills its life" do
      ops =
        for {from, to} <- [{0, 16}, {17, 29}, {30, 36}, {37, 58}, {59, 104}], reduce: [] do
          acc ->
            [
              op("llm", "think", from, to, %{result: nil}),
              op("read_file", "read lib/a.ex", to, to + 0.05) | acc
            ]
        end

      done = agent(%{status: "done", finished_at: at(105)})
      life = detail(done, ops, now: t0_ms() + 500_000)["life"]
      think = Enum.count(life, &(&1 == "think"))
      assert think >= div(length(life) * 9, 10), inspect(life)
    end
  end

  describe "detail findings" do
    alias SwarmCode.Daemon.Service.AgentDetail

    test "numbered items with a leading severity label; bullets are not findings" do
      result = """
      ## Findings

      1. medium lib/ailogic/accounts/user.ex:51 — registration_changeset casts :role. More text.
      2. **High:** the vault falls back to a fixed salt (lib/ailogic/vault.ex:8).
      3. The cache is never warmed on a high traffic path.

      ## Open issues

      - Finding 2 needs a second look.
      """

      assert [
               %{"n" => 1, "severity" => "medium", "ref" => "lib/ailogic/accounts/user.ex:51"} =
                 a,
               %{"n" => 2, "severity" => "high", "ref" => "lib/ailogic/vault.ex:8"} = b,
               %{"n" => 3, "severity" => nil, "ref" => nil}
             ] = AgentDetail.findings(result, [])

      assert a["text"] == "lib/ailogic/accounts/user.ex:51 — registration_changeset casts :role."
      assert b["text"] == "the vault falls back to a fixed salt (lib/ailogic/vault.ex:8)."
    end

    test "a findings table: the number, the severity cell, the last cell and the ref" do
      result = """
      | # | Severity | Location | Finding |
      |---|---|---|---|
      | 1 | critical | lib/web/registration_controller.ex:39 | Public POST /register passes raw params. |
      | 2 | medium | test/tickets_test.exs:352 | The empty-list test never runs empty. |
      """

      assert [
               %{
                 "n" => 1,
                 "severity" => "high",
                 "text" => "Public POST /register passes raw params.",
                 "ref" => "lib/web/registration_controller.ex:39"
               },
               %{"n" => 2, "severity" => "medium", "ref" => "test/tickets_test.exs:352"}
             ] = AgentDetail.findings(result, [])
    end
  end
end
