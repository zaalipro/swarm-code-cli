defmodule SwarmCode.Domain.Pass90SyncedTest do
  @moduledoc """
  CLI-local tests for behaviours brought by the desktop pass 90 re-sync
  (desktop commit `befc3d93`):

    * The keybindings map takes the `voice` action, `space` and F1-F12 as key
      names and a bare F-key; a bare `space` and unknown actions are still
      refused, and the default map binds `voice` to `alt+space`.
    * A chat turn's `system_addendum:` ends that turn's system prompt; an
      oversized one (over 2,000 bytes) is ignored.
    * `Engine.QuestionAnswers.submit/3` answers a waiting `ask_user`, records
      the answers as a user message, and refuses the same wait once it is gone.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import SwarmCode.Test.C020Backend

  alias SwarmCode.Domain.{Conversations, Engine, Settings}
  alias SwarmCode.Domain.Engine.{QuestionAnswers, Questions}
  alias SwarmCode.Domain.Settings.Setting

  setup_all do
    setup_world("pass90-synced")
  end

  setup c do
    {:ok, conv} = Conversations.create(c.project.id)
    on_exit(fn -> Engine.stop_all(conv.id) end)
    %{conversation: conv}
  end

  defp keybinding_errors(bindings) do
    %Setting{}
    |> Setting.changeset(%{keybindings: bindings})
    |> Map.fetch!(:errors)
    |> Keyword.get_values(:keybindings)
    |> Enum.map(fn {message, _opts} -> message end)
  end

  # The chat request that carries `prompt`; other requests (none expected) are skipped.
  defp chat_request!(prompt) do
    receive do
      {:http_request, _index, %{body: body}} ->
        request = Jason.decode!(body)

        if Enum.any?(request["messages"] || [], &(text(&1["content"]) =~ prompt)),
          do: request,
          else: chat_request!(prompt)
    after
      5_000 -> flunk("no chat request carried #{inspect(prompt)}")
    end
  end

  defp system_prompt!(prompt) do
    chat_request!(prompt)["messages"]
    |> Enum.find(&(&1["role"] == "system"))
    |> Map.fetch!("content")
    |> text()
  end

  defp text(content) when is_binary(content), do: content

  defp text(parts) when is_list(parts),
    do: Enum.map_join(parts, "", fn part -> (is_map(part) && part["text"]) || "" end)

  defp text(_other), do: ""

  test "the keybindings map takes the voice action, space and F-keys" do
    assert Settings.default_keybindings()["voice"] == "alt+space"

    assert keybinding_errors(%{"voice" => "alt+space"}) == []
    assert keybinding_errors(%{"voice" => "f5"}) == []
    assert keybinding_errors(%{"voice" => "shift+f12"}) == []

    assert keybinding_errors(%{"voice" => "space"}) == ["invalid key combo"]
    assert keybinding_errors(%{"voice" => "alt+f13"}) == ["invalid key combo"]
    assert keybinding_errors(%{"dictate" => "alt+d"}) == ["unknown action: dictate"]
  end

  test "a chat turn's system_addendum ends its system prompt", c do
    {conv, _, _} = provider!(c, c.conversation, fn _turn -> {:text, "Two sentences."} end)
    addendum = "Answer in two short spoken sentences."

    assert {:ok, run_id} =
             Engine.start_chat_turn(conv, "what changed today?", [], system_addendum: addendum)

    assert eventually(fn -> Conversations.get_run(run_id).status == "done" end)
    assert String.ends_with?(system_prompt!("what changed today?"), "\n\n" <> addendum)
  end

  test "an oversized system_addendum is ignored", c do
    {conv, _, _} = provider!(c, c.conversation, fn _turn -> {:text, "ok"} end)
    oversized = String.duplicate("x", 2_001)

    assert {:ok, run_id} =
             Engine.start_chat_turn(conv, "list the files", [], system_addendum: oversized)

    assert eventually(fn -> Conversations.get_run(run_id).status == "done" end)
    system = system_prompt!("list the files")
    refute system =~ oversized
    # Ignored, not cut to 2,000 bytes and appended: no run of x's reaches the prompt.
    refute String.contains?(system, String.duplicate("x", 64))
  end

  test "QuestionAnswers answers a waiting ask_user once and records the answers", c do
    questions = [
      %{
        "question" => "Which color?",
        "options" => [%{"label" => "Red"}, %{"label" => "Blue"}],
        "multi_select" => false
      }
    ]

    {conv, _, _} =
      provider!(c, c.conversation, fn
        1 -> {:tool, "ask_user", %{"questions" => questions}}
        _ -> {:text, "Blue it is."}
      end)

    assert {:ok, run_id} = Engine.start_chat_turn(conv, "paint the button")

    assert eventually(fn ->
             Enum.any?(Questions.list(conv.id), &(&1.run_id == run_id and &1.kind == :question))
           end)

    [%{node_id: node_id}] = Enum.filter(Questions.list(conv.id), &(&1.run_id == run_id))
    wait = %{run_id: run_id, node_id: node_id, questions: questions}

    assert :ok = QuestionAnswers.submit(conv.id, wait, %{0 => %{labels: ["Blue"], custom: nil}})
    assert eventually(fn -> Conversations.get_run(run_id).status == "done" end)

    answers =
      Enum.filter(
        Conversations.list_messages(conv.id),
        &(&1.attachments == [%{"kind" => "answers", "node_id" => node_id}])
      )

    assert [%{role: "user", run_id: ^run_id, reply_to_run_id: ^run_id, content: content}] =
             answers

    assert content =~ "Which color?"
    assert content =~ "Blue"

    # The wait is gone: the same answer is refused and nothing more is recorded.
    assert {:error, :gone} =
             QuestionAnswers.submit(conv.id, wait, %{0 => %{labels: ["Red"], custom: nil}})

    assert length(
             Enum.filter(
               Conversations.list_messages(conv.id),
               &(&1.attachments == [%{"kind" => "answers", "node_id" => node_id}])
             )
           ) == 1
  end
end
