defmodule SwarmCodeCLI.Test.OneShotHarness do
  @moduledoc """
  cli020 lane B: drives `Plain.OneShot` against a source that answers every
  call at once and tells the test what was asked (the helpers of
  `plain/one_shot_test.exs`, shared by the lane's new one-shot tests).
  """
  import ExUnit.Assertions

  alias SwarmCodeCLI.Plain.OneShot
  alias SwarmCodeCLI.UI.DataSource.{Delivery, Delta, DTO, Request, Watch}

  @epoch "one-shot-epoch"
  @conversation "22222222-2222-4222-8222-222222222222"
  @run "33333333-3333-4333-8333-333333333333"
  @root "44444444-4444-4444-8444-444444444444"
  @message "55555555-5555-4555-8555-555555555555"

  def epoch, do: @epoch
  def conversation, do: @conversation
  def run_id, do: @run
  def root, do: @root
  def message_id, do: @message

  defmodule Source do
    @moduledoc """
    Answers every call at once and tells the test what was asked.

    A run whose answer is not on the final page has its own page read: the source answers
    that itself, with an answer that was stored empty, unless the test says it does
    (`{test, :test_answers_run_pages}`).
    """
    use GenServer
    alias SwarmCodeCLI.Test.OneShotHarness

    def start_link({_test, _run_pages} = options), do: GenServer.start_link(__MODULE__, options)
    def start_link(test), do: start_link({test, :answered})

    @impl true
    def init({test, run_pages}), do: {:ok, %{test: test, owner: nil, run_pages: run_pages}}

    @impl true
    def handle_call({:bind, owner, ref}, _, state) do
      send(state.test, {:bound, owner})
      {:reply, {:ok, ref}, %{state | owner: owner}}
    end

    def handle_call(
          {:request, :query, %Request{kind: {:query, :inspector, _, _, _, _}} = query},
          _,
          %{run_pages: :answered} = state
        ) do
      OneShotHarness.respond(%{owner: state.owner}, query, OneShotHarness.empty_answer(query))
      {:reply, :ok, state}
    end

    def handle_call(message, _, state) do
      send(state.test, {:source, message})
      {:reply, :ok, state}
    end
  end

  @doc "The page of the run `query` asks for, whose answer was stored empty."
  def empty_answer(%Request{scope: %{kind: :run, id: run_id}}) do
    answer = message("", id: "answer-" <> run_id, run_id: run_id, node_id: "root-" <> run_id)
    %DTO.RunDetailSnapshot{transcript: %DTO.TranscriptWindow{items: [answer]}}
  end

  @doc "Starts a one-shot and answers its two watches; returns the session map."
  def start(context, options \\ [], workspace_extra \\ []) do
    session = open(context, options, workspace_extra)
    assert_receive {:source, {:request, :command, %Request{} = dispatch}}, 5_000
    Map.put(session, :dispatch, dispatch)
  end

  @doc """
  As `start/3`, up to the answers of its two watches: the test reads what the
  one-shot sends next, if anything. `prompt:` replaces the default prompt.
  """
  def open(context, options \\ [], workspace_extra \\ []) do
    parent = self()
    {prompt, options} = Keyword.pop(options, :prompt, "list the notes")

    task =
      Task.async(fn ->
        OneShot.run(
          [
            data_source: context.source,
            source_epoch: @epoch,
            conversation_id: @conversation,
            prompt: prompt,
            output: context.output,
            error: context.error,
            clock: fn -> 1_000 end
          ] ++ options
        )
        |> tap(&send(parent, {:code, &1}))
      end)

    assert_receive {:bound, owner}, 5_000
    assert_receive {:source, {:watch, %Watch{slot: :shell} = shell}}, 5_000
    assert_receive {:source, {:watch, %Watch{slot: :workspace} = workspace}}, 5_000

    session = %{task: task, owner: owner, workspace: workspace, shell: shell, sequence: 0}

    ready(owner, shell, %DTO.ShellSnapshot{
      counts: %DTO.Counts{},
      connection: %DTO.Connection{source_epoch: @epoch}
    })

    ready(
      owner,
      workspace,
      struct!(
        %DTO.WorkspaceSnapshot{
          conversation_id: @conversation,
          allowed_actions: [:send, :queue],
          transcript: %DTO.TranscriptWindow{},
          runs_page: %DTO.PageInfo{},
          interactions_page: %DTO.PageInfo{}
        },
        workspace_extra
      )
    )

    session
  end

  def ready(owner, watch, body) do
    send(
      owner,
      {:swarm_code_ui_data, @epoch,
       %Delivery{
         kind: :watch_ready,
         watch_ref: watch.watch_ref,
         request_id: nil,
         scope: watch.scope,
         generation: watch.generation,
         revision: 0,
         sequence: nil,
         body: body
       }}
    )
  end

  def respond(session, %Request{} = request, body) do
    body =
      if Map.has_key?(body, :request_id), do: %{body | request_id: request.request_id}, else: body

    send(
      session.owner,
      {:swarm_code_ui_data, @epoch,
       %Delivery{
         kind: :response,
         request_id: request.request_id,
         watch_ref: nil,
         scope: request.scope,
         generation: request.generation,
         revision: nil,
         sequence: nil,
         body: body
       }}
    )

    session
  end

  def accept(session),
    do:
      respond(session, session.dispatch, %DTO.Outcome{
        status: :accepted,
        identifiers: [@run],
        disposition: :started
      })

  def delta(session, %Delta{} = delta) do
    session = %{session | sequence: session.sequence + 1}
    send_delta(session, session.workspace, session.sequence, delta)
  end

  defp send_delta(session, watch, sequence, delta) do
    delta = %{delta | sequence: sequence, revision: sequence}

    send(
      session.owner,
      {:swarm_code_ui_data, @epoch,
       %Delivery{
         kind: :delta,
         watch_ref: watch.watch_ref,
         request_id: nil,
         scope: watch.scope,
         generation: watch.generation,
         revision: sequence,
         sequence: sequence,
         body: delta
       }}
    )

    session
  end

  @doc """
  Delivers `runs`, as they ended, on the shell's watch (once a session). The two watches are
  served apart: this can come before what the workspace's has to say of them, or without it.
  """
  def shell_runs(session, runs) do
    for {run, sequence} <- Enum.with_index(runs, 1) do
      send_delta(session, session.shell, sequence, %Delta{
        kind: :run_update,
        entity_id: run.id,
        run_id: run.id,
        conversation_id: @conversation,
        body: run
      })
    end

    session
  end

  @doc "Words of an answer (`message/2`'s without `extra`) as the model wrote them."
  def stream(session, text, extra \\ []) do
    delta(
      session,
      struct!(
        %Delta{
          kind: :stream_append,
          entity_id: @message,
          run_id: @run,
          conversation_id: @conversation,
          channel: :text,
          attempt_id: "attempt-1",
          text: text
        },
        extra
      )
    )
  end

  def run(state, extra \\ []),
    do:
      struct!(
        %DTO.RunSummary{
          id: @run,
          conversation_id: @conversation,
          state: state,
          title: "list the notes",
          allowed_actions: [:stop]
        },
        extra
      )

  def run_update(session, state, extra \\ []) do
    body = %{run(state, extra) | revision: session.sequence + 1}

    delta(session, %Delta{
      kind: :run_update,
      entity_id: @run,
      run_id: @run,
      conversation_id: @conversation,
      body: body
    })
  end

  @doc "A run another run of the conversation launched (`parent_run_id`)."
  def child(id, kind, state, parent, extra \\ []) do
    struct!(
      %DTO.RunSummary{
        id: id,
        conversation_id: @conversation,
        kind: kind,
        state: state,
        title: "use 4 agents to review",
        parent_run_id: parent,
        created_sequence: 2,
        allowed_actions: [:stop]
      },
      extra
    )
  end

  @doc "Delivers `run` (a `child/5`) as a run update."
  def child_update(session, %DTO.RunSummary{} = run) do
    body = %{run | revision: session.sequence + 1}

    delta(session, %Delta{
      kind: :run_update,
      entity_id: run.id,
      run_id: run.id,
      conversation_id: @conversation,
      body: body
    })
  end

  def message(text, extra \\ []),
    do:
      struct!(
        %DTO.TranscriptItem{
          id: @message,
          run_id: @run,
          conversation_id: @conversation,
          node_id: @root,
          role: :assistant,
          kind: :text,
          text: text,
          attempt_id: "attempt-1"
        },
        extra
      )

  def upsert(session, %DTO.TranscriptItem{} = item) do
    item = %{item | revision: session.sequence + 1}

    delta(session, %Delta{
      kind: :node_upsert,
      entity_id: item.id,
      run_id: item.run_id,
      conversation_id: @conversation,
      body: item
    })
  end

  @doc "cli020 B23: the run's lead agent at `turn`."
  def agent_update(session, turn, extra \\ []) do
    body =
      struct!(
        %DTO.AgentSummary{
          id: "agent-lead",
          run_id: @run,
          name: "lead",
          role: :lead,
          state: :running,
          turn: turn,
          revision: session.sequence + 1
        },
        extra
      )

    delta(session, %Delta{
      kind: :agent_update,
      entity_id: body.id,
      run_id: @run,
      conversation_id: @conversation,
      body: body
    })
  end

  def interaction(session, %DTO.PendingInteraction{} = item) do
    delta(session, %Delta{
      kind: :interaction_upsert,
      entity_id: item.id,
      run_id: item.run_id,
      conversation_id: @conversation,
      body: item
    })
  end

  @doc "Answers the one-shot's completion query with the final snapshot."
  def complete(session, runs, items) do
    assert_receive {:source,
                    {:request, :query, %Request{kind: {:query, :workspace, _, _, _, _}} = query}},
                   5_000

    respond(session, query, %DTO.WorkspaceSnapshot{
      conversation_id: @conversation,
      allowed_actions: [:send, :queue],
      runs: runs,
      transcript: %DTO.TranscriptWindow{items: items},
      runs_page: %DTO.PageInfo{},
      interactions_page: %DTO.PageInfo{}
    })
  end

  def code(session) do
    assert_receive {:code, code}, 5_000
    Task.await(session.task)
    code
  end

  def text(device), do: device |> StringIO.contents() |> elem(1)
end
