defmodule SwarmCode.Daemon.Service.RewindTest do
  @moduledoc """
  cli020 C16 (competitors-8, decision 4h): rewind the conversation, its
  files, or both, to before a turn (loopback model, fixture project).
  """
  use ExUnit.Case, async: false
  import SwarmCode.Test.C020Backend
  alias SwarmCode.Daemon.Service.Rewind
  alias SwarmCode.Domain.{Checkpoints, Conversations, Engine}
  alias SwarmCode.Domain.Engine.RunServer
  alias SwarmCode.Domain.Tools.BackgroundProcs

  setup_all do
    setup_world("rewind")
  end

  # Three turns; the second writes notes.txt (v1 before it, v2 after).
  defp three_turns(c) do
    {:ok, conv} = Conversations.create(c.project.id)
    on_exit(fn -> Engine.stop_all(conv.id) end)
    file = Path.join(c.root, "notes-#{System.unique_integer([:positive])}.txt")
    File.write!(file, "v1")

    {conv, _, _} =
      provider!(c, conv, fn
        1 -> {:text, "one"}
        2 -> {:tool, "write_file", %{"path" => Path.basename(file), "content" => "v2"}}
        3 -> {:text, "wrote"}
        4 -> {:text, "three"}
        _ -> :hang
      end)

    backend = start_backend(c, conv)

    for text <- ["first", "second", "third"] do
      assert {:ok, %{"value" => %{"status" => "accepted"}}} =
               send_text(backend, scope(conv), text)

      assert eventually(fn -> Engine.running_runs(conv.id) == [] and settled?(conv, text) end)
    end

    assert File.read!(file) == "v2"
    %{conv: conv, backend: backend, file: file}
  end

  defp settled?(conv, text) do
    Enum.any?(Conversations.list_runs(conv.id), &(&1.prompt == text and &1.status == "done"))
  end

  defp turns(t) do
    assert {:ok, %{"value" => %{"status" => "accepted", "result" => result}}} =
             command(t.backend, id("turns"), scope(t.conv), :rewind_turns, %{})

    result["turns"]
  end

  defp rewind(t, message_id, scope) do
    command(t.backend, id("rewind"), scope(t.conv), :rewind_apply, %{
      "message_id" => message_id,
      "scope" => scope
    })
  end

  defp live_prompts(conv),
    do:
      for(
        m <- Conversations.list_messages(conv.id),
        m.role == "user",
        is_nil(m.superseded_at),
        do: m.content
      )

  test "rewind.turns lists the turns newest first with their file counts", c do
    t = three_turns(c)
    assert [third, second, first] = turns(t)
    assert {third["prompt"], second["prompt"], first["prompt"]} == {"third", "second", "first"}
    assert {third["turn"], second["turn"], first["turn"]} == {3, 2, 1}
    assert {second["files"], first["files"]} == {1, 0}
  end

  test "both: turns 2 and 3 fold, the file comes back, the prompt returns", c do
    t = three_turns(c)
    [_, second, _] = turns(t)

    assert {:ok, %{"value" => %{"status" => "accepted", "result" => result}}} =
             rewind(t, second["message_id"], "both")

    assert %{"kind" => "rewound", "text" => "second", "restored" => 1} = result
    assert live_prompts(t.conv) == ["first"]
    assert File.read!(t.file) == "v1"
    assert Enum.any?(Conversations.list_messages(t.conv.id), &(&1.content =~ "Rewound 1 file"))
  end

  # cli020 qa: live QA saw the rewound turn still drawn in full after the
  # rewind; the client hides runs whose summary state is `superseded`.
  test "both: the rewound runs read as superseded in the workspace", c do
    t = three_turns(c)
    [_, second, _] = turns(t)

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             rewind(t, second["message_id"], "both")

    states =
      t.backend
      |> workspace(scope(t.conv))
      |> Map.fetch!("runs")
      |> Map.new(&{&1["title"], {&1["state"], &1["allowed_actions"]}})

    assert states["first"] == {"done", []}
    assert states["second"] == {"superseded", []}
    assert states["third"] == {"superseded", []}
  end

  test "both: a run a rewound turn launched folds with it (supersede_from/2)", c do
    t = three_turns(c)
    [_, second, _] = turns(t)
    parent = Enum.find(Conversations.list_runs(t.conv.id), &(&1.prompt == "second"))

    {:ok, child} =
      Conversations.create_run(%{
        conversation_id: t.conv.id,
        kind: "swarm",
        prompt: "launched by the second turn",
        status: "done",
        launched_by_run_id: parent.id,
        started_at: DateTime.utc_now()
      })

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             rewind(t, second["message_id"], "both")

    folded = Enum.find(Conversations.list_runs(t.conv.id), &(&1.id == child.id))
    assert folded.superseded_at
  end

  test "conversation leaves the file; files leaves the messages", c do
    t = three_turns(c)
    [_, second, _] = turns(t)

    assert {:ok, %{"value" => %{"result" => %{"restored" => 0, "text" => "second"}}}} =
             rewind(t, second["message_id"], "conversation")

    assert File.read!(t.file) == "v2"
    assert live_prompts(t.conv) == ["first"]

    t2 = three_turns(c)
    [_, second2, _] = turns(t2)

    assert {:ok, %{"value" => %{"result" => %{"restored" => 1, "text" => nil}}}} =
             rewind(t2, second2["message_id"], "files")

    assert File.read!(t2.file) == "v1"
    assert live_prompts(t2.conv) == ["first", "second", "third"]
  end

  test "an unknown message is refused", c do
    t = three_turns(c)

    assert {:ok, %{"value" => %{"status" => "rejected"}}} =
             rewind(t, Ecto.UUID.generate(), "both")
  end

  test "a live run of a later turn is stopped first", c do
    t = three_turns(c)

    assert {:ok, %{"value" => %{"status" => "accepted"}}} =
             send_text(t.backend, scope(t.conv), "fourth")

    assert eventually(fn -> Engine.running_runs(t.conv.id) != [] end)
    [fourth | _] = turns(t)
    assert fourth["prompt"] == "fourth"

    assert {:ok, %{"value" => %{"status" => "accepted", "result" => %{"text" => "fourth"}}}} =
             rewind(t, fourth["message_id"], "both")

    assert Engine.running_runs(t.conv.id) == []
    assert live_prompts(t.conv) == ["first", "second", "third"]
  end

  test "/undo rewinds the newest turn, messages and files", c do
    t = three_turns(c)
    [third | _] = turns(t)

    assert {:ok, %{type: :undo, message_id: id}} =
             SwarmCode.Daemon.Service.CommandDispatcher.execute_parsed(t.conv.id, %{
               name: "undo",
               kind: :builtin,
               action: :undo_turn
             })

    assert id == third["message_id"]

    assert {:ok, %{type: :select, subject: :rewind, options: [%{message_id: ^id} | _]}} =
             SwarmCode.Daemon.Service.CommandDispatcher.execute_parsed(t.conv.id, %{
               name: "rewind",
               kind: :builtin,
               action: :select_rewind
             })
  end

  # A conversation whose one message launched a run, and that run's fake server.
  defp live_turn(c) do
    {:ok, conv} = Conversations.create(c.project.id)
    {:ok, run} = Conversations.create_run(run_attrs(conv))

    {:ok, message} =
      Conversations.create_message(%{
        conversation_id: conv.id,
        role: "user",
        content: "ship",
        run_id: run.id
      })

    %{conv: conv, message: message, run: serve!(run)}
  end

  defp run_attrs(conv, attrs \\ %{}) do
    Map.merge(
      %{
        conversation_id: conv.id,
        kind: "chat",
        prompt: "ship",
        status: "running",
        started_at: DateTime.utc_now()
      },
      attrs
    )
  end

  defp launch!(turn, kind) do
    attrs = %{kind: kind, launched_by_run_id: turn.run.id}
    {:ok, run} = Conversations.create_run(run_attrs(turn.conv, attrs))
    serve!(run)
  end

  # Stands in for a run's server: registered like one, it says when it was asked
  # to stop, whichever way, and ends when the test says so.
  defp serve!(run) do
    test = self()

    server = fn ->
      {:ok, _} =
        Registry.register(
          SwarmCode.Domain.Registry,
          {:run, run.id},
          {run.conversation_id, run.kind}
        )

      send(test, {:up, run.id})

      receive do
        {:"$gen_cast", {:stop, _opts}} -> :ok
        {:"$gen_call", from, {:stop, _opts}} -> GenServer.reply(from, {:ok, :stopping})
      end

      send(test, {:asked, run.id})
      receive(do: (:end -> :ok))
    end

    start_supervised!({Task, server}, id: run.id, restart: :temporary)
    id = run.id
    assert_receive {:up, ^id}, 1_000
    run
  end

  defp end_run(run) do
    [{pid, _}] = Registry.lookup(SwarmCode.Domain.Registry, {:run, run.id})
    send(pid, :end)
  end

  defp assert_asked(run, wait \\ 1_500) do
    id = run.id
    assert_receive {:asked, ^id}, wait
  end

  test "the later runs are asked to stop together and waited for once", c do
    turn = live_turn(c)
    runs = [turn.run, launch!(turn, "swarm"), launch!(turn, "workflow")]
    rewind = Task.async(fn -> Rewind.run(turn.conv, turn.message.id, :both) end)

    # None of them has ended yet.
    Enum.each(runs, &assert_asked/1)
    assert Task.yield(rewind, 200) == nil
    assert live_prompts(turn.conv) == ["ship"]

    Enum.each(runs, &end_run/1)
    assert {:ok, %{superseded: true, text: "ship"}} = Task.await(rewind)
    assert live_prompts(turn.conv) == []
  end

  test "a run that one of them launches in the meantime is stopped too", c do
    turn = live_turn(c)
    rewind = Task.async(fn -> Rewind.run(turn.conv, turn.message.id, :files) end)
    assert_asked(turn.run)
    late = launch!(turn, "swarm")
    end_run(turn.run)

    assert_asked(late)
    assert Task.yield(rewind, 200) == nil
    end_run(late)
    assert {:ok, %{superseded: false}} = Task.await(rewind)
  end

  test "a run that does not end in time leaves the conversation as it is", c do
    turn = live_turn(c)
    other = launch!(turn, "swarm")

    assert {:error, :busy} = Rewind.run(turn.conv, turn.message.id, :both, stop_wait_ms: 300)
    for run <- [turn.run, other], do: assert_asked(run, 0)
    assert live_prompts(turn.conv) == ["ship"]
  end

  # An edit is finished by a process of its own, which can outlive the run's server.
  # This one writes its file when the test says so.
  defp edit!(c, turn) do
    file = Path.join(c.root, "edited-#{System.unique_integer([:positive])}.txt")
    File.write!(file, "before")
    test = self()
    ctx = %{run_id: turn.run.id, conversation_id: turn.conv.id, node_id: nil}

    task =
      Task.async(fn ->
        Checkpoints.with_edit_snapshots(ctx, [file], fn ->
          send(test, :editing)
          receive(do: (:write -> :ok))
          File.write!(file, "after")
        end)
      end)

    assert_receive :editing, 5_000
    %{task: task, file: file}
  end

  defp finish_edit(edit) do
    send(edit.task.pid, :write)
    assert Task.await(edit.task) == :ok
  end

  # The user stopped the run, and its server is gone.
  defp stop_run!(turn) do
    RunServer.stop_async(turn.run.id)
    assert_asked(turn.run)
    end_run(turn.run)
    assert eventually(fn -> Engine.running_runs(turn.conv.id) == [] end)
  end

  test "the files come back after a stopped run's last edit is over", c do
    turn = live_turn(c)
    edit = edit!(c, turn)
    rewind = Task.async(fn -> Rewind.run(turn.conv, turn.message.id, :both) end)
    assert_asked(turn.run)
    end_run(turn.run)
    assert Task.yield(rewind, 300) == nil

    finish_edit(edit)
    assert {:ok, %{restored: 1}} = Task.await(rewind)
    assert File.read!(edit.file) == "before"
  end

  test "a run stopped before the rewind is waited for too while it can still write", c do
    turn = live_turn(c)
    edit = edit!(c, turn)
    stop_run!(turn)
    rewind = Task.async(fn -> Rewind.run(turn.conv, turn.message.id, :both) end)
    early = Task.yield(rewind, 300)

    finish_edit(edit)
    assert early == nil
    assert {:ok, %{restored: 1}} = Task.await(rewind)
    assert File.read!(edit.file) == "before"
  end

  test "a rewind asked again is refused again while the same edit goes on", c do
    turn = live_turn(c)
    edit = edit!(c, turn)
    rewind = fn -> Rewind.run(turn.conv, turn.message.id, :both, stop_wait_ms: 200) end
    first = rewind.()
    assert_asked(turn.run)
    end_run(turn.run)
    assert eventually(fn -> Engine.running_runs(turn.conv.id) == [] end)
    second = rewind.()
    kept = live_prompts(turn.conv)

    finish_edit(edit)
    assert {first, second, kept} == {{:error, :busy}, {:error, :busy}, ["ship"]}
    assert {:ok, %{restored: 1}} = rewind.()
    assert File.read!(edit.file) == "before"
  end

  # What a run left in the background is ended by a process of its own as well.
  test "a background command of the run that is being ended is waited for", c do
    turn = live_turn(c)
    test = self()

    janitor =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:stop, _os_pid, from, ref} ->
               send(test, :ending)
               receive(do: (:ended -> send(from, {ref, []})))
           end
         end},
        restart: :temporary
      )

    # No process has this pid; the janitor names none to signal.
    os_pid = 4_000_000 + System.unique_integer([:positive])
    BackgroundProcs.put(turn.run.id, [os_pid], "watch", janitor)
    BackgroundProcs.kill_all_async(turn.run.id)
    assert_receive :ending, 1_000
    stop_run!(turn)

    refused = Rewind.run(turn.conv, turn.message.id, :both, stop_wait_ms: 200)
    rewind = Task.async(fn -> Rewind.run(turn.conv, turn.message.id, :both) end)
    early = Task.yield(rewind, 300)
    send(janitor, :ended)
    assert {refused, early} == {{:error, :busy}, nil}
    assert {:ok, %{superseded: true}} = Task.await(rewind)
  end
end
