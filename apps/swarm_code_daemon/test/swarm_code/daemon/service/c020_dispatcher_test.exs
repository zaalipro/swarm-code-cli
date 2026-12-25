defmodule SwarmCode.Daemon.Service.C020DispatcherTest do
  @moduledoc """
  cli020 lane C: the slash commands the dispatcher answers differently in
  0.2.0 (one-shot /consensus, /search rows, structured /agents and /cost,
  /rename, /delete, /fork, bare /effort).
  """
  use ExUnit.Case, async: false
  import SwarmCode.Test.C020Backend
  alias SwarmCode.Daemon.Service.CommandDispatcher, as: Dispatcher
  alias SwarmCode.Daemon.Service.CommandLedger
  alias SwarmCode.Domain.{Attachments, Conversations, Engine, Providers, Research, Workflows}

  setup_all do
    setup_world("dispatcher")
  end

  setup c do
    {:ok, conv} = Conversations.create(c.project.id)
    on_exit(fn -> Engine.stop_all(conv.id) end)
    %{conversation: conv}
  end

  describe "C7 /consensus <task>" do
    test "is one-shot: the run is judged, the conversation keeps its mode", c do
      {conv, _, _} = provider!(c, c.conversation, fn _ -> {:text, "Done."} end)

      assert {:ok, %{type: :started, run_id: run_id}} =
               Dispatcher.dispatch(conv.id, "/consensus fix the flaky test")

      assert Conversations.get(conv.id).consensus == false
      assert Conversations.get(conv.id).mode == "build"
      assert Conversations.get_run(run_id).consensus == true
    end

    test "bare /consensus stays sticky", c do
      assert {:ok, %{type: :updated}} = Dispatcher.dispatch(c.conversation.id, "/consensus")
      assert Conversations.get(c.conversation.id).consensus == true
    end
  end

  # Images (`/attach`) and research reports (`/deep_research`) wait for the next
  # message. A command that starts a chat turn sends them with it; a command that
  # takes no message, or text only, never drops them.
  describe "staged images and reports" do
    @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0::64>>

    defp report!(c) do
      {:ok, row} = Research.create(%{"question" => "fixture", "project_id" => c.project.id})
      {:ok, row} = Research.update(row, %{status: "done"})
      File.write!(Research.result_path(row), "What the report found.")
      row.id
    end

    defp stage!(c, backend, conv) do
      File.write!(Path.join(c.root, "shot.png"), @png)
      report = report!(c)

      assert {:ok, %{"value" => %{"status" => "accepted", "identifiers" => [image]}}} =
               send_text(backend, scope(conv), "/attach shot.png")

      assert {:ok, %{"value" => %{"status" => "accepted"}}} =
               send_text(backend, scope(conv), "/deep_research #{report}")

      assert staged(c, backend, conv) == {[image], [image], [report]}
      {image, report}
    end

    defp staged(c, backend, conv) do
      state = :sys.get_state(backend)

      {state.attachment_ids, CommandLedger.staged_attachments(c.project.id, conv.id),
       state.research_ids}
    end

    # The image and report ids of the user message `text` started.
    defp sent_with(conv, text) do
      [message] = Enum.filter(Conversations.list_messages(conv.id), &(&1.content == text))
      {Enum.map(message.attachments, & &1["id"]), message.research_ids}
    end

    test "go with a chat goal and with /btw", c do
      {conv, _, _} = provider!(c, c.conversation, fn _ -> {:text, "Done."} end)
      backend = start_backend(c, conv)

      for text <- ["/goal match the picture", "/btw is it like this?"] do
        {image, report} = stage!(c, backend, conv)

        assert {:ok, %{"value" => %{"status" => "accepted", "disposition" => "started"} = value}} =
                 send_text(backend, scope(conv), text)

        [run_id] = value["identifiers"]
        assert sent_with(conv, String.replace_prefix(text, "/btw ", "")) == {[image], [report]}
        assert staged(c, backend, conv) == {[], [], []}
        assert eventually(fn -> Conversations.get_run(run_id).status in ["done", "failed"] end)
      end
    end

    test "a swarm, a swarm goal, a swarm command and a workflow are refused; they stay", c do
      {conv, _, _} = provider!(c, c.conversation, fn _ -> {:text, "Done."} end)
      commands = Path.join(c.root, ".swarm_code/commands")
      File.mkdir_p!(commands)
      File.write!(Path.join(commands, "team.md"), "---\nswarm: true\nmode: plan\n---\nDo it")
      on_exit(fn -> File.rm_rf!(commands) end)
      workflow = hd(Workflows.list(c.project))

      backend = start_backend(c, conv)
      {image, report} = stage!(c, backend, conv)
      before = Conversations.get!(conv.id)

      for {text, what} <- [
            {"/swarm match the picture", "A swarm"},
            {"/swarm /goal match the picture", "A swarm"},
            {"/team", "A swarm"},
            {"/" <> workflow.name <> " x", "A workflow"}
          ] do
        assert {:ok, %{"value" => %{"status" => "rejected", "reason" => reason}}} =
                 send_text(backend, scope(conv), text)

        assert reason["code"] == "text_only", text
        assert reason["text"] =~ what <> " takes text only", text
        assert reason["text"] =~ "Send them with a message to the assistant first", text
        assert staged(c, backend, conv) == {[image], [image], [report]}
      end

      # Nothing was written: no run, no message, no goal, no other mode or title.
      assert Conversations.list_runs(conv.id) == []
      assert Conversations.list_messages(conv.id) == []
      assert Conversations.open_goals(conv.id) == []
      now = Conversations.get!(conv.id)
      assert {now.mode, now.title} == {before.mode, before.title}

      # Without them the same command starts.
      :ok = CommandLedger.consume_attachments(c.project.id, conv.id, [image])
      assert {:ok, %{type: :started}} = Dispatcher.dispatch(conv.id, "/swarm go")
    end

    test "/compact leaves them for the next message", c do
      {conv, _, _} = provider!(c, c.conversation, fn _ -> {:text, "A summary."} end)
      backend = start_backend(c, conv)

      {:ok, %{"value" => %{"identifiers" => [first]}}} =
        send_text(backend, scope(conv), "Something to summarise")

      assert eventually(fn -> Conversations.get_run(first).status == "done" end)
      assert eventually(fn -> Engine.running_runs(conv.id) == [] end)
      {image, report} = stage!(c, backend, conv)

      assert {:ok, %{"value" => %{"status" => "accepted", "disposition" => "started"}}} =
               send_text(backend, scope(conv), "/compact")

      assert staged(c, backend, conv) == {[image], [image], [report]}
      assert {:ok, _path, _mime} = Attachments.path(image)
    end

    test "go with a message to the running turn, and a swarm can start then", c do
      {conv, _, server} =
        provider!(c, c.conversation, fn
          1 -> receive(do: (:answer -> {:text, "First."}))
          _ -> :hang
        end)

      backend = start_backend(c, conv)

      {:ok, %{"value" => %{"identifiers" => [live]}}} =
        send_text(backend, scope(conv), "Something long")

      {image, report} = stage!(c, backend, conv)

      assert {:ok, %{"value" => %{"status" => "rejected", "reason" => %{"text" => words}}}} =
               send_text(backend, scope(conv), "/swarm build it")

      assert words =~ "Send them with a message to the assistant first"

      assert {:ok, %{"value" => %{"disposition" => "steered", "identifiers" => [^live]}}} =
               send_text(backend, scope(conv), "Please use them")

      assert sent_with(conv, "Please use them") == {[image], [report]}
      assert staged(c, backend, conv) == {[], [], []}

      # The model reads it with the turn's next call.
      send(server.pid, :answer)
      assert_receive {:http_request, 2, next_call}, 10_000
      assert next_call.body =~ "Please use them"
      assert next_call.body =~ "What the report found."

      assert {:ok, %{"value" => %{"status" => "accepted", "disposition" => "started"}}} =
               send_text(backend, scope(conv), "/swarm build it")
    end

    # Beside a goal a message can be for the goal's own agent, which gets its text
    # alone: the refusal names the one that takes what is staged.
    test "the refusal beside a live goal names the message that takes the report", c do
      {conv, _, _} = provider!(c, c.conversation, fn _ -> :hang end)
      backend = start_backend(c, conv)

      {:ok, %{"value" => %{"identifiers" => [goal]}}} =
        send_text(backend, scope(conv), "/goal ship it")

      report = report!(c)
      {:ok, _} = send_text(backend, scope(conv), "/deep_research #{report}")

      assert {:ok, %{"value" => %{"status" => "rejected", "reason" => %{"text" => words}}}} =
               send_text(backend, scope(conv), "/swarm build it")

      assert words =~ "Send them with a message to the assistant first"

      assert {:ok, %{"value" => %{"status" => "accepted"}}} =
               command(backend, "steer", scope(conv), :run_steer, %{
                 "run_id" => goal,
                 "node_id" => nil,
                 "text" => "For the goal",
                 "attachment_refs" => []
               })

      assert sent_with(conv, "For the goal") == {[], []}
      assert staged(c, backend, conv) == {[], [], [report]}

      assert {:ok, %{"value" => %{"status" => "accepted", "disposition" => "started"}}} =
               command(backend, "assistant", scope(conv), :dispatch_send, %{
                 "action" => "send",
                 "text" => "For the assistant",
                 "target" => %{"kind" => "assistant", "id" => nil},
                 "attachment_refs" => []
               })

      assert sent_with(conv, "For the assistant") == {[], [report]}
      assert staged(c, backend, conv) == {[], [], []}

      assert {:ok, %{"value" => %{"status" => "accepted", "disposition" => "started"}}} =
               send_text(backend, scope(conv), "/swarm build it")
    end

    # The queue keeps text alone, so what is sent with a report is not put there
    # without it (an image is refused the same way).
    test "a queued command is refused while a report is staged, and the report stays", c do
      {conv, _, _} =
        provider!(c, c.conversation, fn
          1 -> :hang
          _ -> {:text, "Done."}
        end)

      backend = start_backend(c, conv)

      {:ok, %{"value" => %{"identifiers" => [live]}}} =
        send_text(backend, scope(conv), "Something long")

      report = report!(c)
      {:ok, _} = send_text(backend, scope(conv), "/deep_research #{report}")

      for text <- ["/goal use this", "/swarm use this", "use this"] do
        assert {:ok, %{"value" => %{"status" => "rejected", "reason" => reason}}} =
                 send_text(backend, scope(conv), text, "queue")

        assert reason["code"] == "reports_not_queued"

        assert reason["text"] =~
                 "A message to the assistant sent without Tab takes it along at once"
      end

      assert Conversations.get!(conv.id).queued in [nil, []]
      assert staged(c, backend, conv) == {[], [], [report]}

      # With the turn over the same command goes out at once, with its report.
      Engine.stop_run(live)
      assert eventually(fn -> Engine.running_runs(conv.id) == [] end)

      assert {:ok, %{"value" => %{"status" => "accepted", "disposition" => "started"}}} =
               send_text(backend, scope(conv), "/goal use this", "queue")

      assert sent_with(conv, "/goal use this") == {[], [report]}
      assert staged(c, backend, conv) == {[], [], []}
    end

    # It takes no report, so nothing is lost while it waits.
    test "/compact is queued beside a staged report, which stays", c do
      {conv, _, _} = provider!(c, c.conversation, fn _ -> :hang end)
      backend = start_backend(c, conv)
      {:ok, _} = send_text(backend, scope(conv), "Something long")
      report = report!(c)
      {:ok, _} = send_text(backend, scope(conv), "/deep_research #{report}")

      for text <- ["/compact", "/compact the tests"] do
        assert {:ok, %{"value" => %{"status" => "accepted", "disposition" => "queued"}}} =
                 send_text(backend, scope(conv), text, "queue")
      end

      assert Conversations.get!(conv.id).queued == ["/compact", "/compact the tests"]
      assert staged(c, backend, conv) == {[], [], [report]}
    end

    test "a message with a report does not wait behind a compaction without it", c do
      {conv, _, _} =
        provider!(c, c.conversation, fn
          1 -> {:text, "An answer."}
          _ -> :hang
        end)

      backend = start_backend(c, conv)
      {:ok, _} = send_text(backend, scope(conv), "Something to summarise")
      assert eventually(fn -> Engine.running_runs(conv.id) == [] end)

      {:ok, %{"value" => %{"disposition" => "started"}}} =
        send_text(backend, scope(conv), "/compact")

      report = report!(c)
      {:ok, _} = send_text(backend, scope(conv), "/deep_research #{report}")

      assert {:ok, %{"value" => %{"status" => "accepted", "disposition" => "started"}}} =
               send_text(backend, scope(conv), "use this")

      assert sent_with(conv, "use this") == {[], [report]}
      assert Conversations.get!(conv.id).queued in [nil, []]
      assert staged(c, backend, conv) == {[], [], []}
    end
  end

  test "a goal whose run did not start is not left open", c do
    Enum.each(Providers.list(), &Providers.delete/1)
    conv = c.conversation

    for text <- ["/goal ship it", "/swarm /goal ship it"] do
      assert {:error, :not_configured} = Dispatcher.dispatch(conv.id, text)
      assert Conversations.open_goals(conv.id) == []
      assert Conversations.get!(conv.id).goal == nil
    end
  end

  describe "C8 /search" do
    test "returns this project's hits as rows even when another project has more", c do
      File.mkdir_p!(c.root <> "-other")

      {:ok, other} =
        SwarmCode.Domain.Projects.create(%{name: "Other", root_path: c.root <> "-other"})

      for n <- 1..30 do
        {:ok, conv} = Conversations.create(other.id)

        {:ok, _} =
          Conversations.create_message(%{
            conversation_id: conv.id,
            role: "user",
            content: "zebrafish migration #{n}"
          })
      end

      here =
        for n <- 1..2 do
          {:ok, conv} = Conversations.create(c.project.id)

          {:ok, _} =
            Conversations.create_message(%{
              conversation_id: conv.id,
              role: "user",
              content: "zebrafish tank #{n}"
            })

          conv.id
        end

      assert {:ok, %{type: :select, subject: :search, options: rows}} =
               Dispatcher.dispatch(c.conversation.id, "/search zebrafish")

      assert Enum.sort(Enum.map(rows, & &1.conversation_id)) == Enum.sort(here)
      assert Enum.all?(rows, &(is_binary(&1.title) and is_binary(&1.snippet)))
      assert Enum.all?(rows, &is_integer(&1.at))
    end

    test "the service answers /search with rows the client decodes", c do
      {:ok, conv} = Conversations.create(c.project.id)

      {:ok, _} =
        Conversations.create_message(%{
          conversation_id: conv.id,
          role: "user",
          content: "okapi sighting"
        })

      backend = start_backend(c, c.conversation)

      assert {:ok, %{"value" => value}} =
               send_text(backend, scope(c.conversation), "/search okapi")

      assert {:ok, outcome} = SwarmCodeCLI.UI.DataSource.DTO.Outcome.decode(value)
      assert outcome.feedback.subject == :search
      assert [%{conversation_id: id, title: title}] = outcome.feedback.rows
      assert id == conv.id and is_binary(title)
      assert outcome.feedback.text =~ "/resume " <> String.slice(conv.id, 0, 8)
    end
  end

  describe "C9 /agents" do
    test "answers rows, never Markdown", c do
      dir = Path.join([c.root, ".swarm_code", "agents"])
      File.mkdir_p!(dir)

      File.write!(Path.join(dir, "checker.md"), """
      ---
      name: checker
      description: Reads a diff and reports problems
      model: fixture
      ---
      Check the diff.
      """)

      assert {:ok, %{type: :report, subject: :agents, rows: rows, text: text}} =
               Dispatcher.dispatch(c.conversation.id, "/agents")

      assert %{name: "checker", model: "fixture", description: description, source: source} =
               Enum.find(rows, &(&1.name == "checker"))

      assert description =~ "Reads a diff" and is_binary(source)
      refute text =~ "**"
      refute inspect(rows) =~ "**"
    end
  end

  # E3 parses /rename, /delete and /fork; until it lands these tests hand the
  # dispatcher the command map the parser returns (`execute_parsed/3`).
  defp parsed(conv, name, action, fields \\ %{}),
    do:
      Dispatcher.execute_parsed(
        conv.id,
        Map.merge(%{name: name, kind: :builtin, action: action}, fields)
      )

  defp message!(conv, role, content) do
    {:ok, m} =
      Conversations.create_message(%{conversation_id: conv.id, role: role, content: content})

    m
  end

  describe "C11 /rename, /delete, /fork" do
    test "/rename trims and bounds the title", c do
      conv = c.conversation

      assert {:ok, %{type: :renamed, title: "Build fix"}} =
               parsed(conv, "rename", :rename_conversation, %{title: "  Build fix  "})

      assert Conversations.get(conv.id).title == "Build fix"

      for bad <- ["   ", String.duplicate("x", 201)] do
        assert {:error, :invalid_argument} =
                 parsed(conv, "rename", :rename_conversation, %{title: bad})
      end

      assert Conversations.get(conv.id).title == "Build fix"
    end

    test "/delete removes this conversation and opens the newest other one", c do
      {:ok, older} = Conversations.create(c.project.id)
      {:ok, newer} = Conversations.create(c.project.id)
      {:ok, _} = Conversations.update(newer, %{title: "Newest other"})
      message!(newer, "user", "hello")

      assert {:ok, %{type: :conversation, conversation_id: target}} =
               parsed(older, "delete", :delete_conversation)

      assert Conversations.get(older.id) == nil
      assert target == newer.id
    end

    test "/delete of the last conversation opens a new one", c do
      root = c.root <> "-delete-last"
      File.mkdir_p!(root)
      {:ok, project} = SwarmCode.Domain.Projects.create(%{name: "Alone", root_path: root})
      {:ok, only} = Conversations.create(project.id)

      assert {:ok, %{type: :conversation, conversation_id: target, created: true}} =
               parsed(only, "delete", :delete_conversation)

      assert target != only.id
      assert Conversations.get(target).project_id == project.id
    end

    test "/delete is refused while a run of the conversation is live", c do
      conv = c.conversation
      run_id = Ecto.UUID.generate()
      {:ok, _} = Registry.register(SwarmCode.Domain.Registry, {:run, run_id}, {conv.id, nil})

      assert {:error, {:busy, words}} = parsed(conv, "delete", :delete_conversation)
      assert words =~ "Stop"
      assert Conversations.get(conv.id) != nil
      Registry.unregister(SwarmCode.Domain.Registry, {:run, run_id})
    end

    test "/fork copies the whole conversation and opens the copy", c do
      conv = c.conversation
      {:ok, conv} = Conversations.update(conv, %{title: "Original"})
      message!(conv, "user", "first")
      message!(conv, "assistant", "reply")
      message!(conv, "user", "second")

      assert {:ok, %{type: :conversation, conversation_id: fork_id, created: true}} =
               parsed(conv, "fork", :fork_conversation)

      assert fork_id != conv.id
      assert Conversations.get(fork_id).title == "Fork: Original"

      assert Enum.map(Conversations.list_messages(fork_id), & &1.content) ==
               ["first", "reply", "second"]
    end
  end

  describe "C17 bare /effort" do
    test "reports the effort and the levels", c do
      {:ok, conv} = Conversations.update(c.conversation, %{effort: "medium"})
      levels = Dispatcher.efforts(conv, :chat)

      assert {:ok, %{type: :report, title: "Effort", text: text}} =
               parsed(conv, "effort", :show_effort, %{target: :chat})

      assert text ==
               "Effort: medium (chat model). Levels: #{Enum.join(levels, ", ")}. /effort <level> sets it."

      assert {:ok, %{type: :report, text: worker}} =
               parsed(conv, "worker_effort", :show_effort, %{target: :swarm})

      # cli021 B2: the worker slot's command is /worker_effort (/swarm_effort
      # stays a hidden alias, so the report names the new word).
      assert worker =~ "(worker model)" and worker =~ "/worker_effort <level> sets it."
      refute worker =~ "swarm_effort"
    end
  end

  describe "C18 /cost" do
    test "rows per model, an unknown price stays unknown, then the total", c do
      conv = c.conversation

      for {model, cost, tin} <- [{"alpha", 0.5, 100}, {"alpha", 0.25, 50}, {"beta", nil, 10}] do
        {:ok, _} =
          Conversations.create_run(%{
            conversation_id: conv.id,
            kind: "chat",
            prompt: "x",
            status: "done",
            model: model,
            tokens_in: tin,
            tokens_out: 5,
            cost_usd: cost,
            started_at: DateTime.utc_now()
          })
      end

      assert {:ok, %{type: :report, subject: :cost, rows: rows, text: text}} =
               Dispatcher.dispatch(conv.id, "/cost")

      assert [
               %{model: "alpha", runs: 2, tokens_in: 150, tokens_out: 10, cost_usd: 0.75},
               %{model: "beta", runs: 1, tokens_in: 10, cost_usd: nil},
               %{name: "Total", runs: 3, tokens_in: 160, tokens_out: 15}
             ] = rows

      assert text =~ "beta: 1 run, 10 in, 5 out, price unknown"
    end
  end
end
