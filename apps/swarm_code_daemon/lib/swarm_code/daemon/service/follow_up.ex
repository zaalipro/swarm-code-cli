defmodule SwarmCode.Daemon.Service.FollowUp do
  @moduledoc """
  Whom a message is for, when the client says (`dispatch`'s `target`): the
  assistant alone (`"assistant"`), or the assistant about one run (`"reply"`).
  """
  import Ecto.Query, only: [from: 2]

  alias SwarmCode.Domain.Conversations.Run
  alias SwarmCode.Domain.Engine.RunServer
  alias SwarmCode.Domain.{Repo, Workflows}

  @kinds ["chat", "swarm", "workflow"]
  @live ["running", "paused", "waiting_user"]

  @doc """
  Of `runs` (`{run_id, pid}`) those a message for `target` may join or wait
  for: for the assistant not a turn that writes a workflow or works for a goal,
  which read what is said to them.
  """
  @spec open_to([{binary(), pid()}], map()) :: [{binary(), pid()}]
  def open_to([_ | _] = runs, %{"kind" => "assistant"}) do
    ids = Enum.map(runs, &elem(&1, 0))

    others =
      Repo.all(
        from(r in Run,
          where: r.id in ^ids,
          where: not is_nil(r.goal_id) or like(r.prompt, "/create-workflow%"),
          select: r.id
        )
      )

    Enum.reject(runs, &(elem(&1, 0) in others))
  end

  def open_to(runs, _target), do: runs

  @doc """
  The launch options of a turn that asks about the run `target` names, or
  `:none` for a message about no run: its user message names the run, and a
  workflow's result goes in as context (the other kinds have theirs in the
  conversation).
  """
  @spec options(binary(), map()) :: :none | {:ok, keyword()} | {:error, :run_not_found}
  def options(conversation_id, %{"kind" => "reply", "id" => run_id}) do
    run =
      Repo.one(
        from(r in Run,
          where: r.id == ^run_id and r.conversation_id == ^conversation_id,
          where: r.kind in @kinds and is_nil(r.superseded_at)
        )
      )

    if run,
      do: {:ok, [reply_to_run_id: run.id, context: context(run)]},
      else: {:error, :run_not_found}
  end

  def options(_conversation_id, _target), do: :none

  defp context(%{kind: "workflow", id: id, status: status}) do
    with %{display_name: name} = workflow <- Workflows.get_run(id) do
      if status in @live,
        do: "[workflow #{name} is still running]",
        else: "[workflow #{name} finished]\n" <> RunServer.workflow_summary(workflow)
    end
  end

  defp context(_run), do: nil
end
