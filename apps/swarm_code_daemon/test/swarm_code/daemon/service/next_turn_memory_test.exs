defmodule SwarmCode.Daemon.Service.NextTurnMemoryTest do
  @moduledoc """
  The second turn of a saved conversation tells the model what the first one did: its commands
  with their exit codes, behind the answer and in front of the new question, in one message with
  it. What the command printed is not repeated.
  """
  use ExUnit.Case, async: false
  import SwarmCode.Test.C020Backend
  alias SwarmCode.Domain.{Conversations, Engine}

  test "the request of the second turn has a note about the first" do
    world = setup_world("next-turn", mode: "full_access")
    {:ok, conv} = Conversations.create(world.project.id)
    on_exit(fn -> Engine.stop_all(conv.id) end)

    reply = fn
      1 ->
        args = %{"command" => "printf quiet-output; exit 3", "justification" => "A test marker."}
        {:tool, "run_command", args}

      2 ->
        {:text, "It ended with an error."}

      _ ->
        {:text, "As before."}
    end

    {conv, _provider, _server} = provider!(world, conv, reply)
    backend = start_backend(world, conv)

    run = fn text ->
      assert {:ok, %{"value" => %{"disposition" => "started", "identifiers" => [id]}}} =
               send_text(backend, scope(conv), text)

      assert eventually(fn -> Conversations.get_run(id).status == "done" end)
      assert eventually(fn -> id not in Engine.running_run_ids() end)
    end

    run.("Run the marker")
    run.("And now?")

    assert_received {:http_request, 3, request}

    said =
      for %{"role" => role, "content" => text} when role != "system" <-
            Jason.decode!(request.body)["messages"],
          do: {role, text}

    assert [{"user", "Run the marker"}, {"assistant", answer}, {"user", last}] = said
    assert answer == "It ended with an error."
    assert last =~ "what was done in the turn before this note"
    assert last =~ "Commands: printf quiet-output; exit 3 (exit 3)"
    assert String.ends_with?(last, "\n\nAnd now?")
    assert request.body |> String.split("quiet-output") |> length() == 2
  end
end
