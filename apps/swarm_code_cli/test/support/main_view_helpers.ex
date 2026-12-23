defmodule SwarmCodeCLI.UI.MainViewHelpers do
  @moduledoc false
  # Runs in frames: made-up runs and agents of the conversation "c" that
  # `SwarmCodeCLI.UI.Pass73Helpers` opens, and `example/1`, the conversation
  # the spec's drawings show.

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

  @doc "A deep research of the project, in the second of its three rounds."
  def research(id, fields \\ []) do
    struct!(
      %DTO.ResearchFact{
        id: id,
        title: "which markdown editors work offline",
        state: :running,
        round: 2,
        rounds: 3,
        planned: 9,
        reported: 5,
        started_at: now() - 120_000
      },
      fields
    )
  end

  @doc """
  The project's researches, the newest first as the service has them; those
  with an id of `own` were started from the conversation "c".
  """
  def put_researches(state, researches, own \\ []) do
    %{
      state
      | read_model: %{state.read_model | researches: researches},
        own_researches: Map.new(own, &{&1, "c"})
    }
  end

  # ------------------------------------------------- the spec's conversation

  # The end of a 20-second column, so that columns of every length end here.
  @edge 1_800_000_000_000
  @now @edge - 1_000

  def now, do: @now

  @doc "Tool calls as `Lane.calls_window/4` reads them: `count` per ten seconds, the last ones now."
  def calls(counts),
    do: [calls: Enum.map_join(counts, &"#{Integer.to_string(&1, 36)}0"), calls_at: @edge]

  @doc "A transcript item of `run_id`, `seconds` ago."
  def item(id, run_id, seconds, fields) do
    struct!(
      %DTO.TranscriptItem{
        id: id,
        run_id: run_id,
        conversation_id: "c",
        node_id: "lead",
        revision: 1,
        role: :assistant,
        state: :done,
        text: "",
        reasoning: "",
        attempt_id: "a",
        allowed_actions: [],
        at: @now - seconds * 1_000
      },
      fields
    )
  end

  @doc "The transcript of the conversation on screen, in the given order."
  def put_items(state, items) do
    model = state.read_model

    %{
      state
      | read_model: %{
          model
          | transcript: Map.new(items, &{&1.id, &1}),
            order: Map.put(model.order, :workspace, Enum.map(items, & &1.id))
        }
    }
  end

  @doc """
  One chat turn with a plan, one swarm of three agents and one failed
  workflow of four phases, as the README of the spec draws them, in All runs.
  """
  def example(opts \\ []) do
    opts = Keyword.put_new(opts, :columns, 170)

    open(example_runs(), [agents: example_agents()] ++ opts)
    |> put_items(example_items())
    |> Map.merge(%{main_view: :runs, runs_cursor: {:run, "s"}, now: @now})
    |> then(fn state ->
      change = %DTO.Change{
        id: "change",
        run_id: "s",
        agent_id: "broadway",
        path: "docs/broadway.md",
        file_state: :created,
        at: @now
      }

      %{state | read_model: %{state.read_model | changes: %{change.id => change}}}
    end)
  end

  @doc """
  `count` entries in All runs: the assistant with a plan and earlier finished
  turns, the swarm and the failed workflow of `example/1`, a waiting swarm, a
  goal, and swarms and goals that have ended.
  """
  def crowd(count, opts \\ []) do
    earlier =
      for n <- 1..3, do: ended(run("chat-#{n}", :chat, n - 10, started_at: @now - 900_000))

    waiting =
      run("ask", :swarm, 4,
        title: "/swarm 比較 three ways to store a schedule in the database",
        started_at: @now - 90_000,
        state: :waiting_question,
        needs_you: [
          %{
            kind: :question,
            node_id: "ask-1",
            text: "Which one first?",
            requested_at: @now - 41_000
          }
        ]
      )

    goal =
      run("goal", :goal, 5,
        title: "/goal keep the tests green",
        started_at: @now - 60_000,
        goal_iteration: 2,
        goal_iterations: 5
      )

    ended =
      for n <- 6..20 do
        kind = if rem(n, 2) == 0, do: :swarm, else: :goal
        fields = [title: "piece of work number #{n}", started_at: @now - 80_000 + n * 1_000]
        ended(run("e#{n}", kind, n, fields), :done, @now - 50_000 + n)
      end

    agents =
      example_agents() ++
        [agent("ask-1", "ask", 1, title: "Schedule reader", started_at: @now - 80_000)]

    entries = example_runs() ++ [waiting, goal | ended]
    state = example(opts)
    state |> put_runs(earlier ++ Enum.take(entries, count)) |> put_agents(agents)
  end

  def example_runs do
    steps = [
      "Read the domain layer",
      "Read the payment module",
      "Check the retry path",
      "Run the tests",
      "Write the review"
    ]

    phases =
      for {name, state, count} <- [
            {"Baseline", :failed, 2},
            {"Hunt", :failed, 4},
            {"Verify", :queued, 0},
            {"Report", :failed, 2}
          ],
          do: %DTO.Phase{name: name, state: state, agent_count: count, done: count}

    plan = for step <- steps, do: %DTO.PlanItem{text: step, status: :pending}
    plan = List.update_at(plan, 0, &%{&1 | status: :in_progress})

    [
      run(
        "a",
        :chat,
        1,
        [title: "review the checkout code", started_at: @now - 319_000, plan: plan] ++
          calls(
            [2, 3, 4, 2, 1, 5, 7, 4, 2, 1, 3, 4, 2, 1, 0, 2, 4, 5, 3, 2, 1, 3, 4, 2, 1] ++
              [2, 3, 4, 2, 1, 3, 2]
          )
      ),
      run(
        "s",
        :swarm,
        2,
        [title: "compare three queue libraries", started_at: @now - 246_000] ++
          calls([1, 2, 1, 3, 4, 2, 1, 0, 2, 4, 5, 3, 2, 1, 3, 4, 2, 1, 2, 3, 4, 2, 1, 3, 2])
      ),
      ended(
        run(
          "w",
          :workflow,
          3,
          [
            title: "/outdated-packages",
            request: "find outdated packages",
            started_at: @now - 225_000,
            phases: phases,
            all_failed: true
          ] ++ calls([2, 1, 0, 2, 4, 5, 3, 2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        ),
        :done,
        @now - 100_000
      )
    ]
  end

  def example_agents do
    failed =
      for n <- 1..8 do
        agent("w#{n}", "w", n,
          state: :failed,
          panel_state: :failed,
          error: "unknown provider for model x/y",
          started_at: @now - 225_000 + n * 1_000,
          finished_at: @now - 100_000 - n * 1_000
        )
      end

    [
      agent("lead-a", "a", 1,
        role: :assistant,
        name: "assistant",
        depth: 0,
        now: "running a command",
        started_at: @now - 319_000
      ),
      agent("lead-s", "s", 1,
        role: :lead,
        name: "lead",
        depth: 0,
        panel_state: :waiting,
        now: "waiting on exq-report",
        started_at: @now - 246_000
      ),
      agent(
        "oban",
        "s",
        2,
        [
          title: "Oban report",
          state: :done,
          panel_state: :done,
          changes_stat: "",
          said: "Now I will write the report.",
          started_at: @now - 240_000,
          finished_at: @now - 79_000
        ] ++ calls([1, 5, 1, 1, 1, 1, 2, 2, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
      ),
      agent(
        "broadway",
        "s",
        3,
        [
          title: "Broadway report",
          state: :done,
          panel_state: :done,
          changes_stat: "1 file changed, 40 insertions(+)",
          started_at: @now - 230_000,
          finished_at: @now - 48_000
        ] ++ calls([4, 3, 1, 1, 2, 2, 1, 1, 1, 1, 2, 2, 1, 1, 0, 0, 1, 1, 0, 0, 0, 0, 0])
      ),
      agent(
        "exq",
        "s",
        4,
        [
          title: "Exq report",
          now: "searching the web",
          said: "Two of the four benchmarks are too old to use.",
          started_at: @now - 218_000
        ] ++ calls([4, 4, 1, 1, 1, 1, 2, 2, 1, 1, 1, 1, 2, 2, 1, 1, 1, 1, 2, 2, 1, 1])
      )
    ] ++ failed
  end

  def example_items do
    first = "I will start with the payment module."
    second = "The retry path looks wrong, I am checking it."

    [
      item("a-0", "a", 319, role: :user, text: "review the checkout code"),
      item("a-1", "a", 318, state: :streaming, text: first <> "\n\n" <> second),
      item("a-2", "a", 200, kind: :thinking, text: first),
      item("a-3", "a", 190,
        kind: :tool,
        tool: %DTO.ToolCall{name: "read_file", title: "read lib/payment.ex", status: :done}
      ),
      item("a-4", "a", 100, kind: :thinking, text: second),
      item("s-0", "s", 246, role: :user, text: "/swarm compare three queue libraries"),
      item("s-1", "s", 245,
        kind: :tool,
        tool: %DTO.ToolCall{name: "web_search", title: "search queue benchmarks", status: :done}
      ),
      item("w-0", "w", 225, role: :user, text: "/outdated-packages")
    ]
  end

  # ------------------------------------------------------- an opened run

  @doc "A tool call of `agent`, `seconds` ago."
  def call(id, run_id, agent, seconds, title, fields \\ []) do
    tool = %DTO.ToolCall{name: "run_command", title: title, status: :done, duration_ms: 1_200}

    item(id, run_id, seconds,
      kind: :tool,
      role: :tool,
      agent_id: agent,
      tool: struct!(tool, fields)
    )
  end

  @doc "What `agent` said in one of its steps, `seconds` ago."
  def words(id, run_id, agent, seconds, text, fields \\ []),
    do: item(id, run_id, seconds, [kind: :thinking, agent_id: agent, text: text] ++ fields)

  @doc "The swarm of `example/1`, opened, with the rows of its lead and its agents."
  def open_swarm(opts \\ []) do
    state = example(opts)
    hunk = "@@ -0,0 +1,2 @@\n+# Broadway\n+Back-pressure is built in."

    items = [
      # The service makes an agent's item when the agent starts: the lead's has
      # its last words once it is done, and its steps have what it says until then.
      item("s-2", "s", 246, agent_id: "lead-s", state: :running),
      words("s-4", "s", "lead-s", 240, "One agent for each library."),
      words("s-5", "s", "lead-s", 78, "Oban is done, I wait for the other two."),
      item("oban-0", "s", 240,
        agent_id: "oban",
        text: "Now I will write the report.\n\n[No file changes.]"
      ),
      words("oban-1", "s", "oban", 236, "Which pages are there at all?", thought: true),
      call("oban-2", "s", "oban", 230, "fetch the Oban guides", name: "web_fetch"),
      words("oban-3", "s", "oban", 90, "Now I will write the report."),
      item("broadway-0", "s", 230,
        agent_id: "broadway",
        text: "## Broadway\n\nBack-pressure is built in."
      ),
      call("broadway-1", "s", "broadway", 120, "write docs/broadway.md",
        name: "write_file",
        added: 2,
        removed: 0,
        hunk: hunk
      ),
      item("exq-0", "s", 218, agent_id: "exq", state: :running),
      words("exq-1", "s", "exq", 200, "I compare the four benchmarks first."),
      call("exq-2", "s", "exq", 150, "read bench/exq.exs", name: "read_file"),
      item("s-3", "s", 60, role: :user, text: "also compare the licences", target_kind: :steer),
      words("exq-3", "s", "exq", 40, "Two of the four benchmarks are too old to use."),
      call("exq-4", "s", "exq", 5, "search exq benchmark",
        name: "web_search",
        status: :running,
        started_at: @now - 5_000,
        duration_ms: nil
      )
    ]

    state
    |> put_items(Enum.sort_by(example_items() ++ items, & &1.at))
    |> Map.put(:main_view, {:entry, {:run, "s"}})
  end

  @doc "A workflow at the second of its three phases, opened."
  def open_workflow(opts \\ []) do
    phases = [
      %DTO.Phase{name: "Baseline", state: :done, agent_count: 1, done: 1},
      %DTO.Phase{name: "Hunt", state: :running, agent_count: 2, live: 2},
      %DTO.Phase{name: "Report", state: :queued}
    ]

    calls = calls([2, 1, 0, 2, 4, 5, 3, 2, 1, 3, 4, 2])

    runs = [
      hd(example_runs()),
      run(
        "f",
        :workflow,
        4,
        [
          title: "/outdated-packages",
          request: "find outdated packages",
          started_at: @now - 130_000,
          phases: phases
        ] ++ calls
      )
    ]

    agents = [
      hd(example_agents()),
      agent(
        "base",
        "f",
        1,
        [
          title: "Baseline build",
          state: :done,
          panel_state: :done,
          finding: "The build is green.",
          started_at: @now - 128_000,
          finished_at: @now - 60_000
        ] ++ calls
      ),
      agent(
        "runtime",
        "f",
        2,
        [
          title: "Runtime packages",
          now: "running mix hex.outdated",
          started_at: @now - 55_000
        ] ++ calls([1, 2, 3, 1])
      ),
      agent("dev", "f", 3,
        title: "Development packages",
        now: "thinking",
        panel_state: :thinking,
        said: "Two linters are a major version behind.",
        started_at: @now - 54_000
      )
    ]

    items = [
      item("f-0", "f", 130, role: :user, text: "/outdated-packages"),
      item("base-0", "f", 128, agent_id: "base", text: "The build is green."),
      call("base-1", "f", "base", 100, "run: mix compile"),
      words("runtime-1", "f", "runtime", 50, "I list what is outdated."),
      call("runtime-2", "f", "runtime", 12, "run: mix hex.outdated",
        status: :running,
        started_at: @now - 12_000,
        duration_ms: nil
      )
    ]

    open(runs, [agents: agents] ++ Keyword.put_new(opts, :columns, 170))
    |> put_items(Enum.filter(example_items(), &(&1.run_id == "a")) ++ items)
    |> Map.merge(%{main_view: {:entry, {:run, "f"}}, now: @now})
  end
end
