defmodule SwarmCode.Domain.Engine.RunServerPendingInteractionsTest do
  use ExUnit.Case, async: true
  alias SwarmCode.Domain.Engine.RunServer

  # pass 70 contract (docs/superpowers/plans/pass70-notes/A.md): every row has
  # exactly these keys, approvals and questions alike.
  @row_keys [
    :node_id,
    :agent_id,
    :kind,
    :permission,
    :tool,
    :args,
    # The text of the whole call as the engine made it, and that call's size.
    :card,
    :bytes,
    :command,
    :cwd,
    :path,
    :reason,
    :command_family,
    :classification,
    :allowed_decisions,
    # cli020 A'2: the approval mode the RunServer asked under (F1), nil for a question.
    :approval_mode,
    :deadline_at,
    :requested_at,
    :questions
  ]

  test "unknown and invalid run handles return no interactions" do
    assert [] = RunServer.pending_interactions(Ecto.UUID.generate())
    assert [] = RunServer.pending_interactions(nil)
  end

  test "approval output is redacted, byte-bounded and excludes runtime state" do
    id = Ecto.UUID.generate()

    input =
      Jason.encode!(%{
        "command" => "echo hello",
        "nested" => %{"api_key" => "SECRET"},
        "authorization" => "credential"
      })

    state =
      state(
        %{id => %{permission: :execute, from: {self(), make_ref()}, timer: make_ref()}},
        %{},
        %{id => %{op_type: "run_command", input: input, pid: self()}}
      )

    assert {:reply, [row], ^state} = RunServer.handle_call(:pending_interactions, nil, state)

    assert %{
             node_id: ^id,
             kind: :approval,
             permission: :execute,
             tool: "run_command",
             questions: []
           } = row

    assert row.args =~ "echo hello"
    refute row.args =~ "SECRET"
    refute row.args =~ "credential"
    assert byte_size(row.args) <= 8192

    assert Map.keys(row) |> Enum.sort() == Enum.sort(@row_keys)
  end

  test "an approval row carries the command, where it runs, why, its family and class" do
    id = Ecto.UUID.generate()
    agent = Ecto.UUID.generate()
    asked = ~U[2026-09-23 10:00:00.000000Z]

    input =
      Jason.encode!(%{
        "command" => "mix test --only focus",
        "workdir" => "apps/core",
        "justification" => "run the focused test"
      })

    state =
      state(
        %{id => %{permission: :execute, safety: :normal, requested_at: asked}},
        %{},
        %{
          id => %{
            op_type: "run_command",
            input: input,
            parent_id: agent,
            approval_prefix: "mix test"
          }
        }
      )

    assert {:reply, [row], ^state} = RunServer.handle_call(:pending_interactions, nil, state)

    assert %{
             node_id: ^id,
             agent_id: ^agent,
             tool: "run_command",
             command: "mix test --only focus",
             cwd: "/work/project/apps/core",
             path: nil,
             reason: "run the focused test",
             command_family: "mix test",
             classification: :normal,
             permission: :execute,
             requested_at: ^asked,
             allowed_decisions: [:approve, :approve_run, :always_prefix, :deny, :deny_stop],
             approval_mode: nil
           } = row

    assert Map.keys(row) |> Enum.sort() == Enum.sort(@row_keys)
    assert Jason.encode!(row)
  end

  # cli020 A'2 (ux-live-5): a read-only ask (F1 stores `mode: "read_only"`)
  # offers y once and d deny only; nothing is remembered.
  test "a read-only approval offers approve, deny and deny_stop only" do
    write = Ecto.UUID.generate()
    shell = Ecto.UUID.generate()

    state =
      state(
        %{
          write => %{permission: :write, safety: :normal, mode: "read_only"},
          shell => %{permission: :execute, safety: :normal, mode: "read_only"}
        },
        %{},
        %{
          write => %{op_type: "write_file", input: Jason.encode!(%{"path" => "a.txt"})},
          shell => %{
            op_type: "run_command",
            input: Jason.encode!(%{"command" => "mix test"}),
            approval_prefix: "mix test"
          }
        }
      )

    assert {:reply, rows, ^state} = RunServer.handle_call(:pending_interactions, nil, state)

    for row <- rows do
      assert row.allowed_decisions == [:approve, :deny, :deny_stop]
      assert row.approval_mode == "read_only"
      assert Map.keys(row) |> Enum.sort() == Enum.sort(@row_keys)
    end
  end

  test "an auto approval keeps approve_run and, for a family, always_prefix" do
    id = Ecto.UUID.generate()

    state =
      state(
        %{id => %{permission: :execute, safety: :normal, mode: "auto"}},
        %{},
        %{
          id => %{
            op_type: "run_command",
            input: Jason.encode!(%{"command" => "mix test"}),
            approval_prefix: "mix test"
          }
        }
      )

    assert {:reply, [row], ^state} = RunServer.handle_call(:pending_interactions, nil, state)
    assert row.allowed_decisions == [:approve, :approve_run, :always_prefix, :deny, :deny_stop]
    assert row.approval_mode == "auto"
  end

  test "a dangerous command offers no family; a file tool names its path and the root" do
    shell = Ecto.UUID.generate()
    edit = Ecto.UUID.generate()

    state =
      state(
        %{
          shell => %{permission: :execute, safety: :dangerous},
          edit => %{permission: :write}
        },
        %{},
        %{
          shell => %{op_type: "run_command", input: Jason.encode!(%{"command" => "rm -rf build"})},
          edit => %{op_type: "edit_file", input: Jason.encode!(%{"path" => "lib/a.ex"})}
        }
      )

    assert {:reply, rows, ^state} = RunServer.handle_call(:pending_interactions, nil, state)
    by_id = Map.new(rows, &{&1.node_id, &1})

    assert %{
             classification: :dangerous,
             command_family: nil,
             cwd: "/work/project",
             allowed_decisions: [:approve, :approve_run, :deny, :deny_stop]
           } = by_id[shell]

    assert %{
             tool: "edit_file",
             command: nil,
             path: "lib/a.ex",
             cwd: "/work/project",
             classification: :normal,
             command_family: nil
           } = by_id[edit]
  end

  test "a command raised without a stored class is classified from its text" do
    id = Ecto.UUID.generate()

    state =
      state(%{id => %{permission: :execute}}, %{}, %{
        id => %{op_type: "run_command", input: Jason.encode!(%{"command" => "ls -la"})}
      })

    assert {:reply, [row], ^state} = RunServer.handle_call(:pending_interactions, nil, state)

    assert row.classification ==
             SwarmCode.Domain.Tools.CommandSafety.classify("ls -la")
  end

  test "questions and options use byte limits and one row per interaction" do
    id = Ecto.UUID.generate()
    huge = String.duplicate("🦊", 5000)

    question = %{
      "question" => huge,
      "options" => List.duplicate(%{"label" => huge, "description" => huge}, 20),
      "multi_select" => true,
      "pid" => self()
    }

    state =
      state(
        %{},
        %{id => %{questions: List.duplicate(question, 8), from: self(), timer: make_ref()}},
        %{}
      )

    assert {:reply, [%{kind: :question, questions: questions} = row], ^state} =
             RunServer.handle_call(:pending_interactions, nil, state)

    assert Map.keys(row) |> Enum.sort() == Enum.sort(@row_keys)
    assert %{allowed_decisions: [], command: nil, cwd: nil, classification: nil} = row

    assert length(questions) == 4

    for q <- questions do
      assert byte_size(q.question) <= 4000 and String.valid?(q.question)
      assert q.multiple == true
      assert length(q.options) == 12

      for option <- q.options do
        assert byte_size(option.label) <= 500 and String.valid?(option.label)
        assert byte_size(option.description) <= 500 and String.valid?(option.description)
      end
    end
  end

  test "combined interactions never exceed 64 and malformed inputs are safe" do
    approvals = Map.new(1..80, fn _ -> {Ecto.UUID.generate(), %{permission: :write}} end)

    questions = %{
      Ecto.UUID.generate() => %{
        questions: [self(), %{"options" => self(), "multi_select" => self()}]
      }
    }

    state = state(approvals, questions, %{})
    assert {:reply, rows, ^state} = RunServer.handle_call(:pending_interactions, nil, state)
    assert length(rows) == 64
    state = state(%{}, questions, %{})
    assert {:reply, rows, ^state} = RunServer.handle_call(:pending_interactions, nil, state)
    assert Jason.encode!(rows)
  end

  # The node stores the first 8 KiB of a call's arguments: a part of them is not
  # the call, so the row says it does not know them and carries the engine's text.
  test "arguments that are not all there are not passed on; the engine's text is" do
    id = Ecto.UUID.generate()
    approval = %{permission: :write, card: "a.txt\n⋯", bytes: 300_000, path: "a.txt"}

    for input <- [
          String.duplicate("x", 50_000),
          binary_part(Jason.encode!(%{"command" => String.duplicate("a", 9_000)}), 0, 8_192),
          "not JSON SECRET",
          nil
        ],
        tool <- ["write_file", "run_command"] do
      state = state(%{id => approval}, %{}, %{id => %{input: input, op_type: tool}})
      assert {:reply, [row], ^state} = RunServer.handle_call(:pending_interactions, nil, state)
      assert %{args: nil, command: nil, reason: nil, path: "a.txt"} = row
      assert %{card: "a.txt\n⋯", bytes: 300_000} = row
      # Where the command runs is in its arguments too.
      assert row.cwd == if(tool == "run_command", do: nil, else: "/work/project")
      assert Map.keys(row) |> Enum.sort() == Enum.sort(@row_keys)
    end
  end

  test "arguments that are all there stay whole and valid, however they are nested" do
    id = Ecto.UUID.generate()
    deep = Enum.reduce(1..40, "the bottom", &%{"level-#{&1}" => &2})

    args = %{
      "list" => Enum.to_list(1..300),
      "deep" => deep,
      "text" => String.duplicate("é", 2_000),
      "quoted" => ~s(say password="open sesame"),
      "max_tokens" => 4096,
      "token" => nil
    }

    state =
      state(%{id => %{permission: :write}}, %{}, %{
        id => %{input: Jason.encode!(args), op_type: "mcp__a__b"}
      })

    assert {:reply, [row], ^state} = RunServer.handle_call(:pending_interactions, nil, state)
    shown = Jason.decode!(row.args)
    assert Map.drop(shown, ["quoted"]) == Map.drop(args, ["quoted"])
    refute row.args =~ "open"
  end

  # pass76: only an ask with its own explicit timeout has a clock; its deadline
  # is when that timer fires.
  test "a question row's deadline is when the ask's own timer fires" do
    id = Ecto.UUID.generate()
    timer = Process.send_after(self(), :ask_timeout_never_awaited, 1_800_000)

    entry = %{
      questions: [%{"question" => "Which?"}],
      timer: timer,
      requested_at: DateTime.utc_now()
    }

    state = state(%{}, %{id => entry}, %{})

    assert {:reply, [row], ^state} = RunServer.handle_call(:pending_interactions, nil, state)
    remaining = DateTime.diff(row.deadline_at, DateTime.utc_now(), :millisecond)
    assert remaining in 1_700_000..1_800_000
    assert Map.keys(row) |> Enum.sort() == Enum.sort(@row_keys)
    Process.cancel_timer(timer)
  end

  test "an ask without a timer has no deadline" do
    id = Ecto.UUID.generate()

    entry = %{
      questions: [%{"question" => "Which?"}],
      timer: nil,
      requested_at: DateTime.utc_now()
    }

    state = state(%{}, %{id => entry}, %{})

    assert {:reply, [row], ^state} = RunServer.handle_call(:pending_interactions, nil, state)
    assert row.deadline_at == nil
  end

  test "each question carries its header and the asked total" do
    id = Ecto.UUID.generate()

    entry = %{
      questions: [
        %{"question" => "Which format?", "header" => "Format"},
        %{"question" => "Which fields?", "header" => "Fields"},
        %{"question" => "How delivered?"}
      ],
      answers: %{1 => ["x"]},
      timer: make_ref(),
      requested_at: DateTime.utc_now()
    }

    state = state(%{}, %{id => entry}, %{})
    assert {:reply, [row], ^state} = RunServer.handle_call(:pending_interactions, nil, state)
    assert [%{index: 0, header: "Format"}, %{index: 2, header: nil}] = row.questions

    for q <- row.questions do
      assert Map.has_key?(q, :header)
      assert q.total == length(entry.questions)
    end
  end

  defp state(approvals, questions, nodes),
    do: %{
      approvals: approvals,
      questions: questions,
      nodes: nodes,
      project: %{root_path: "/work/project"},
      providers: %{secret: "DO NOT COPY"}
    }
end
