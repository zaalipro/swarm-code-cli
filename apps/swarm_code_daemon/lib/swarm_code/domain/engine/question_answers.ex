defmodule SwarmCode.Domain.Engine.QuestionAnswers do
  @moduledoc """
  pass 90: the one path that answers an `ask_user` wait, shared by the workspace's
  interview panel and by voice.

  The answers are kept in the transcript as a user message, then delivered to the waiting
  agent. A wait that is no longer pending (answered elsewhere, or cancelled) is refused,
  not recorded.
  """

  require Logger

  alias SwarmCode.Domain.{Conversations, Engine}
  alias SwarmCode.Domain.Engine.{CrashReport, Questions}
  alias SwarmCode.Domain.Tools.AskUser

  @type answer :: %{labels: [String.t()], custom: String.t() | nil}

  @doc """
  Answers the questions of `run_id`/`node_id`. `answers` maps a question's index to its
  answer; a missing index is sent as no answer. With a nil `conversation_id` nothing is
  written to the transcript.
  """
  @spec submit(
          String.t() | nil,
          %{run_id: String.t(), node_id: String.t(), questions: [map()]},
          %{non_neg_integer() => answer}
        ) :: :ok | {:error, :gone}
  def submit(conversation_id, %{run_id: run_id, node_id: node_id, questions: questions}, answers) do
    # spec 55 T1 (55b B1): an answer for a question that is gone is refused, not recorded.
    if Questions.pending?(run_id, node_id) do
      wire =
        for i <- 0..(length(questions) - 1)//1 do
          case Map.get(answers, i) do
            nil -> %{"labels" => [], "custom" => nil}
            %{} = a -> %{"labels" => a[:labels] || [], "custom" => a[:custom]}
          end
        end

      content = AskUser.format(questions, wire)

      # Spec 41 §3.4 (browser check 2): the transcript row goes in BEFORE the
      # answer is delivered. `Engine.answer/3` wakes the agent, which upserts its
      # `ask_user` node on another pooled connection within a millisecond or two;
      # `create_message/1` reads `max(position)` and then inserts, and SQLite
      # refuses that deferred read→write upgrade outright rather than waiting, so
      # the LiveView died on `{:ok, _} =` and the whole message was rolled back —
      # the interview looked answered (the panel went with the remount) and
      # nothing was recorded. Writing first removes the race for the common case;
      # `with_busy_retry/2` covers the rest, and a failure is a warning, never a
      # crash: the run still gets its answer either way.
      if conversation_id, do: record(conversation_id, run_id, node_id, content)

      Engine.answer(run_id, node_id, wire)
      :ok
    else
      {:error, :gone}
    end
  end

  defp record(conversation_id, run_id, node_id, content) do
    answered_run_id = if Conversations.get_run(run_id), do: run_id

    attrs = %{
      conversation_id: conversation_id,
      role: "user",
      content: content,
      run_id: answered_run_id,
      reply_to_run_id: answered_run_id,
      attachments: [%{"kind" => "answers", "node_id" => node_id}]
    }

    case Conversations.with_busy_retry(fn -> Conversations.create_message(attrs) end) do
      {:ok, _message} ->
        :ok

      other ->
        Logger.warning(
          "could not record the answers for run #{run_id}: #{inspect(CrashReport.outline(other))} — " <>
            "the answer was still delivered to the agent"
        )
    end
  end
end
