defmodule SwarmCode.Daemon.Service.Elsewhere do
  @moduledoc """
  What the conversations a saved session is not showing are doing, for the
  shell watch (`elsewhere` delta and `ShellSnapshot.elsewhere`).

  A quit stops every live run of the VM and a person can be waited for in any
  conversation, but a client's read model is a normalized cache of what its
  watches loaded: it keeps the rows of an inspector that was closed, and its
  runs page holds the newest 200 only. Neither is a count of what is live, so
  exact session liveness comes from this shell fact: `facts/1` reads the
  engine's own books (the run registry, the waits table); `body/1` is the wire
  form.

    * `total`: every live run of the session, in every conversation. The quit
      confirmation counts exactly this (it is what `Shutdown` stops).
    * `live`: those outside the shown conversation, exact.
    * `waiting`: the approvals and questions waiting outside it, newest 32,
      each named by its node, carrying the conversation's title and `since`
      (when it began to wait, unix microseconds), which orders waits for
      whoever must tell a new one from one that left and came back into the
      32.

  pass 89a (B11): one VM of `ncode serve` runs the sessions of several
  projects. An attached session names its project (`facts/2`, `of_project/2`)
  and then hears only that project's conversations: its counts and waits, and
  the notices built from them; gate C-1: also the end of a run
  (`finished_words/2`). Outside serve (no project) they stay the whole VM's,
  which is what an own session's quit stops.
  """
  import Ecto.Query, only: [from: 2]

  alias SwarmCode.Daemon.Service.LiveRuns
  alias SwarmCode.Domain.Conversations.{Conversation, Run}
  alias SwarmCode.Domain.Engine.Questions
  alias SwarmCode.Domain.Research.Research
  alias SwarmCode.Domain.Workflows.Run, as: WorkflowRun

  @waits 32
  @title_bytes 256

  @type wait :: %{
          id: binary(),
          run_id: binary(),
          conversation_id: binary(),
          kind: :approval | :question,
          since: non_neg_integer()
        }
  @type facts :: %{total: non_neg_integer(), live: non_neg_integer(), waiting: [wait()]}

  @doc """
  The facts of the session; `live` and `waiting` leave out `current`'s
  conversation. With `project_id`, only that project's conversations count.
  """
  @spec facts(binary() | nil, binary() | nil) :: facts()
  def facts(current, project_id \\ nil) do
    runs = LiveRuns.all()
    waits = Questions.list()

    ours =
      owned(
        Enum.map(runs, & &1.conversation_id) ++ Enum.map(waits, & &1.conversation_id),
        project_id
      )

    runs = for run <- runs, ours?(ours, run.conversation_id), do: {run.conversation_id, run.kind}

    live = Enum.count(runs, &match?({id, _kind} when is_binary(id) and id != current, &1))

    waiting =
      for wait <- waits,
          ours?(ours, wait.conversation_id),
          is_binary(wait.conversation_id) and wait.conversation_id != current,
          is_binary(wait.run_id) and is_binary(wait.node_id) do
        %{
          id: wait.node_id,
          run_id: wait.run_id,
          conversation_id: wait.conversation_id,
          kind: if(wait.kind == :approval, do: :approval, else: :question),
          since: since(wait.since)
        }
      end

    %{total: length(runs), live: live, waiting: Enum.take(waiting, -@waits)}
  rescue
    ArgumentError -> %{total: 0, live: 0, waiting: []}
  end

  @doc """
  The items (maps with a `conversation_id`, such as `Questions.list/0`'s) of
  `project_id`'s conversations; with no project, all of them.
  """
  @spec of_project([map()], binary() | nil) :: [map()]
  def of_project(items, nil), do: items

  def of_project(items, project_id) do
    ours = owned(Enum.map(items, & &1.conversation_id), project_id)
    Enum.filter(items, &ours?(ours, &1.conversation_id))
  end

  @doc """
  pass 89a gate C-1 (B11 class): the words of a run's end for a session of
  `project_id`, from the engine's typed notice (`{:run_notice, notice}`,
  `RunServer.notify_end/6`): the sentence of its VM-wide notice ("Swarm
  finished: <prompt>"), or `:none` when the run is not one of the project's
  (a research's hidden conversation counts for the project its research
  names). One read; a failed read is `:none`, so another project's run is
  never told as this one's.
  """
  @spec finished_words(map(), binary()) :: {:ok, String.t()} | :none
  def finished_words(
        %{run_id: run_id, conversation_id: conversation_id, status: status},
        project_id
      )
      when is_binary(run_id) and is_binary(conversation_id) and is_binary(project_id) and
             status in [:done, :failed] do
    from(r in Run,
      join: c in Conversation,
      on: c.id == r.conversation_id,
      left_join: q in Research,
      on: q.id == c.research_id,
      left_join: w in WorkflowRun,
      on: w.run_id == r.id,
      where:
        r.id == ^run_id and c.id == ^conversation_id and
          (c.project_id == ^project_id or q.project_id == ^project_id),
      select: {r, w.display_name}
    )
    |> SwarmCode.Domain.Repo.one()
    |> case do
      {run, workflow} -> {:ok, run_words(run, workflow, status)}
      nil -> :none
    end
  rescue
    _ -> :none
  end

  def finished_words(_notice, _project_id), do: :none

  # `RunServer.notify_end/6`'s sentence, read back from the run's row: the
  # name its callers give (`notify_run_end/2`, the workflow's and the
  # research's ends), the verb, and the prompt's first 60 characters (none
  # for a workflow).
  defp run_words(run, workflow, status) do
    verb = if status == :done, do: "finished", else: "failed"

    {name, detail} =
      case run.kind do
        "swarm" -> {"Swarm", run.prompt}
        "workflow" -> {"Workflow #{workflow}", nil}
        "research" -> {"Deep research", run.prompt}
        _chat -> {Run.display_name(run), run.prompt}
      end

    case String.slice(to_string(detail || ""), 0, 60) do
      "" -> "#{name} #{verb}"
      detail -> "#{name} #{verb}: #{detail}"
    end
  end

  # The ids among `ids` whose conversation belongs to `project_id`, read in
  # one query; `:all` without a project. A failed read counts none: another
  # project's work is never told as this one's.
  defp owned(_ids, nil), do: :all

  defp owned(ids, project_id) do
    case ids |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] ->
        MapSet.new()

      ids ->
        from(c in Conversation,
          where: c.id in ^ids and c.project_id == ^project_id,
          select: c.id
        )
        |> SwarmCode.Domain.Repo.all()
        |> MapSet.new()
    end
  rescue
    _ -> MapSet.new()
  end

  defp ours?(:all, _conversation_id), do: true
  defp ours?(ours, conversation_id), do: MapSet.member?(ours, conversation_id)

  defp since(%DateTime{} = at), do: max(DateTime.to_unix(at, :microsecond), 0)
  defp since(_other), do: 0

  @doc "The wire body of `facts`; a conversation without a title reads `Untitled`."
  @spec body(facts()) :: map()
  def body(%{total: total, live: live, waiting: waiting}) do
    titles = titles(waiting |> Enum.map(& &1.conversation_id) |> Enum.uniq())

    %{
      "total" => total,
      "live" => live,
      "waiting" =>
        for wait <- waiting do
          %{
            "id" => wait.id,
            "run_id" => wait.run_id,
            "conversation_id" => wait.conversation_id,
            "kind" => Atom.to_string(wait.kind),
            "title" => Map.get(titles, wait.conversation_id, "Untitled"),
            "since" => wait.since
          }
        end
    }
  end

  defp titles([]), do: %{}

  defp titles(ids) do
    from(c in Conversation, where: c.id in ^ids, select: {c.id, c.title})
    |> SwarmCode.Domain.Repo.all()
    |> Map.new(fn {id, title} -> {id, clip(title)} end)
  rescue
    _ -> %{}
  end

  defp clip(title) when is_binary(title) and title != "",
    do: title |> binary_part(0, min(byte_size(title), @title_bytes)) |> utf8_prefix()

  defp clip(_), do: "Untitled"

  defp utf8_prefix(text),
    do:
      if(String.valid?(text),
        do: text,
        else: utf8_prefix(binary_part(text, 0, byte_size(text) - 1))
      )
end
