defmodule SwarmCode.Daemon.Service.RunsFramesLiveTextTest do
  @moduledoc """
  Runs in frames, stage 9: an agent that writes its answer for a minute says in
  its row what it writes. The engine sends the end of an open model call's text
  ten times a second (`{:nodes_patch, …}`) and stores it only when the call ends;
  the persisted service holds the newest whole sentences until then.
  """
  use ExUnit.Case, async: false
  alias SwarmCode.Daemon.Service.PanelFacts
  alias SwarmCode.Daemon.Service.PersistedBackend, as: Backend
  alias SwarmCode.Domain.Conversations
  alias SwarmCode.Protocol.ServiceRequest
  alias SwarmCode.Test.C020Backend, as: World

  setup_all do
    World.setup_world("LiveText")
  end

  setup c do
    {:ok, conversation} = Conversations.create(c.project.id)

    {:ok, run} =
      Conversations.create_run(%{
        conversation_id: conversation.id,
        kind: "swarm",
        prompt: "Compare two drivers",
        status: "running",
        started_at: DateTime.utc_now()
      })

    lead = node!(run, %{kind: "agent", role: "lead", name: "Lead"})
    {:ok, run} = Conversations.update_run(run, %{root_node_id: lead.id})

    writer =
      node!(run, %{kind: "agent", role: "worker", name: "writer", parent_id: lead.id, depth: 1})

    call = call!(run, writer)
    backend = World.start_backend(c, conversation)
    full!(backend)

    %{backend: backend, conversation: conversation, run: run, writer: writer, call: call}
  end

  test "a stream of patches publishes a sentence when it is whole, and nothing between", c do
    watch!(c.backend, World.scope(c.conversation))

    sentences = [
      "The first driver keeps one connection per process.",
      # The one before it leaves the 160 characters while this one is written.
      "The second one shares a pool, and a caller waits in a queue until a connection is free, " <>
        "which is the reason for the long tail in the numbers.",
      "Both retry a lost connection without a word in the log.",
      "Neither has a limit for it."
    ]

    text = Enum.join(sentences, " ") <> " So I take"

    published =
      for n <- 7..String.length(text)//7 do
        patch!(c, String.slice(text, max(n - 160, 0), min(n, 160)))
        deltas(c.backend)
      end

    said = for deltas <- published, deltas != [], do: agent(deltas)["now"]
    assert said == Enum.map(sentences, &PanelFacts.clip(&1, 80))
    assert Enum.count(published, &(&1 == [])) == length(published) - length(sentences)
  end

  test "a call that is asked again, and one that ended, leave nothing behind", c do
    patch!(c, "The first driver is slow. The se")
    assert now(c) == "The first driver is slow."
    assert map_size(held(c)) == 1

    # Asked again: what it wrote so far does not count. The words of the wait
    # stay in the column while the next try writes.
    waiting = %{status: "retrying", detail: "retrying 2/5 · HTTP 500"}
    {:ok, call} = Conversations.update_node(c.call, waiting)
    full!(c.backend)
    assert held(c) == %{}
    assert now(c) == "thinking"

    {:ok, call} = Conversations.update_node(call, %{status: "running"})
    full!(c.backend)
    patch!(c, "Both drivers are fine. I")
    assert now(c) == "Both drivers are fine."

    {:ok, _} =
      Conversations.update_node(call, %{
        status: "done",
        detail: "",
        result: "Take the pool.",
        finished_at: DateTime.utc_now()
      })

    full!(c.backend)
    assert held(c) == %{}
    refute now(c) =~ "fine"
  end

  test "a run that ended leaves nothing behind", c do
    patch!(c, "The first driver is slow. The se")
    assert map_size(held(c)) == 1
    {:ok, _} = Conversations.update_run_row(c.run, %{status: "stopped"})
    full!(c.backend)
    assert held(c) == %{}
  end

  test "only open model calls are held, at most 512 of them and of 1,280 bytes each", c do
    # An agent and a call nobody knows are gone with the next projection.
    patch!(c, "The first driver is slow. The se", [c.writer.id, Ecto.UUID.generate()])
    assert held(c) == %{}

    patch!(c, "The first driver is slow. " <> String.duplicate("a", 1_300))
    assert held(c) == %{}

    # Counted before the projection that forgets the ones it does not know.
    many = for n <- 1..600, do: {"call-#{n}", %{detail: "The first driver is slow. The"}}
    state = :sys.get_state(c.backend)
    assert {:noreply, state} = Backend.handle_info({:nodes_patch, c.run.id, many}, state)
    assert map_size(state.live_text) == 512
  end

  # ---------------------------------------------------------------- helpers

  defp node!(run, attrs) do
    {:ok, node} =
      Conversations.insert_node(
        Map.merge(%{run_id: run.id, status: "running", started_at: DateTime.utc_now()}, attrs)
      )

    node
  end

  defp call!(run, agent),
    do: node!(run, %{kind: "op", op_type: "llm", title: "thinking", parent_id: agent.id})

  defp patch!(c, text, ids \\ nil) do
    patches = for id <- ids || [c.call.id], do: {id, %{detail: text}}
    send(c.backend, {:nodes_patch, c.run.id, patches})
    assert World.eventually(fn -> not :sys.get_state(c.backend).refresh_pending end)
  end

  defp held(c), do: :sys.get_state(c.backend).live_text

  defp now(c) do
    body = :sys.get_state(c.backend).runs[c.run.id].agents
    Enum.find(body, &(&1["id"] == c.writer.id))["now"]
  end

  # A refresh nobody armed is a full reload.
  defp full!(backend) do
    assert World.eventually(fn -> not :sys.get_state(backend).refresh_pending end)
    send(backend, :refresh_projection)
    :sys.get_state(backend)
  end

  defp watch!(backend, scope) do
    request = %ServiceRequest{
      operation: :watch,
      timeout_ms: 1000,
      params: %{
        "watch_ref" => "workspace",
        "slot" => "workspace",
        "page_size" => 50,
        "byte_limit" => 1_048_576
      }
    }

    assert {:watch, 0, _, _kind, _body} =
             GenServer.call(backend, {:service_watch, self(), "watch", scope, request})

    send(backend, {:service_ready, self(), "workspace"})
    deltas(backend)
  end

  defp deltas(backend, seen \\ []) do
    :sys.get_state(backend)

    receive do
      {:service_delta, ^backend, "workspace", delta} ->
        send(backend, {:service_credit, self(), "workspace", delta["sequence"]})
        deltas(backend, [delta | seen])
    after
      0 -> Enum.reverse(seen)
    end
  end

  defp agent(deltas) do
    assert [%{"body" => body}] = Enum.filter(deltas, &(&1["kind"] == "agent_update"))
    body
  end
end
