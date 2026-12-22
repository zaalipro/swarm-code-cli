defmodule SwarmCodeCLI.UI.MainViewHelpers do
  @moduledoc false
  # Runs in frames: made-up runs and agents of the conversation "c" that
  # `SwarmCodeCLI.UI.Pass73Helpers` opens.

  alias SwarmCodeCLI.UI.DataSource.DTO
  alias SwarmCodeCLI.UI.Pass73Helpers

  @doc "A live run of `kind`, the `sequence`-th of the conversation."
  def run(id, kind, sequence, fields \\ []) do
    struct!(
      %DTO.RunSummary{
        id: id,
        conversation_id: "c",
        kind: kind,
        title: "work on #{id}",
        created_sequence: sequence,
        started_at: sequence * 1_000,
        revision: 3,
        state: :running,
        allowed_actions: [:stop, :pause, :steer]
      },
      fields
    )
    |> then(&if(&1.state == :superseded, do: %{&1 | allowed_actions: []}, else: &1))
  end

  @doc "The same run once it has ended."
  def ended(run, state \\ :done, finished_at \\ nil),
    do: %{
      run
      | state: state,
        finished_at: finished_at || run.started_at + 500,
        allowed_actions: if(state in [:failed, :stopped], do: [:retry], else: [])
    }

  @doc "A working sub-agent of `run_id`, the `n`-th to start."
  def agent(id, run_id, n, fields \\ []) do
    struct!(
      %DTO.AgentSummary{
        id: id,
        run_id: run_id,
        name: id,
        role: :worker,
        depth: 1,
        started_at: n * 1_000,
        revision: 1,
        state: :running,
        panel_state: :working
      },
      fields
    )
  end

  @doc "The conversation open on `runs`; `opts` are `Pass73Helpers.ready/2`'s, and `agents:`."
  def open(runs, opts \\ []) do
    {agents, opts} = Keyword.pop(opts, :agents, [])
    opts = Keyword.put_new(opts, :columns, 170)
    put_agents(Pass73Helpers.ready(runs, opts), agents)
  end

  def put_agents(state, agents),
    do: %{state | read_model: %{state.read_model | agents: Map.new(agents, &{&1.id, &1})}}

  def put_runs(state, runs),
    do: %{state | read_model: %{state.read_model | runs: Map.new(runs, &{&1.id, &1})}}
end
