defmodule SwarmCodeCLI.UI.AgentNavigationAndScrollTest do
  use ExUnit.Case, async: true

  alias SwarmCodeCLI.UI.{
    Action,
    Capabilities,
    DataSource.DTO,
    Editor,
    FieldEditors,
    Keymap,
    Projector,
    ReadModel,
    Reducer,
    Scroll,
    ScrollMetrics,
    Size,
    State,
    Switcher
  }

  alias SwarmCodeCLI.UI.Projector.PanelOrder

  defp caps(size) do
    %Capabilities{
      size: size,
      color_mode: :truecolor,
      ascii?: false,
      glyph_tier: :rich,
      ambiguous_width: :narrow
    }
  end

  defp swarm_state(sub_count, rows) do
    size = %Size{columns: 176, rows: rows}
    now = 1_800_000_000_000

    run = %DTO.RunSummary{
      id: "run-swarm",
      conversation_id: "conv-1",
      title: "swarm architecture review",
      kind: :swarm,
      state: :running,
      created_sequence: 1,
      started_at: now - 1_500_000,
      tokens_in: 12_000_000,
      tokens_out: 1_200_000,
      reported: sub_count,
      total: sub_count
    }

    lead = %DTO.AgentSummary{
      id: "agent-lead",
      run_id: run.id,
      name: "Lead",
      role: :lead,
      depth: 0,
      state: :running,
      started_at: now - 1_500_000,
      turn: 23,
      max_turns: 60,
      summary: "Synthesizing findings"
    }

    subs =
      for i <- 1..sub_count do
        %DTO.AgentSummary{
          id: "agent-sub-#{i}",
          run_id: run.id,
          parent_id: lead.id,
          name: "review-part-#{i}",
          title: "Part #{i} review",
          role: :worker,
          depth: 1,
          state: :done,
          started_at: now - (1_400_000 - i * 10_000),
          finished_at: now - (1_000_000 - i * 10_000),
          tokens_in: 1_000_000,
          tokens_out: 100_000,
          finding:
            "Detailed architectural finding number #{i} covering domain boundaries, changesets, and tests."
        }
      end

    model = %ReadModel{
      runs: %{run.id => run},
      agents: Map.new([lead | subs], &{&1.id, &1}),
      order: %{shell: [run.id], workspace: []},
      snapshots: %{
        workspace: %DTO.WorkspaceSnapshot{
          conversation_id: "conv-1",
          project: "ailogic",
          title: "swarm architecture review",
          approval_mode: :full_access,
          trusted: true,
          runs: [run.id]
        }
      }
    }

    %State{
      size: size,
      capabilities: caps(size),
      panel_mode: :full,
      destination: {:run, run.id},
      now: now,
      focus: "composer",
      revision: 1,
      read_model: model
    }
  end

  describe "compact finished sub-agent rows in the side panel" do
    test "all 8 finished sub-agents stay visible and receive Ctrl-F hint badges at 45 rows" do
      state = swarm_state(8, 45)
      entries = PanelOrder.entries(state)

      agent_ids =
        for {:agent, "run-swarm", id, _needs?} <- entries, do: id

      assert "agent-lead" in agent_ids

      for i <- 1..8 do
        assert "agent-sub-#{i}" in agent_ids,
               "expected finished sub-agent agent-sub-#{i} to be visible and hintable in panel"
      end

      {hinted, _effects} = Reducer.update(state, {:hint, :open})
      assert is_map(hinted.hint)
      hinted_nodes = for {:agent, "run-swarm", id} <- Map.values(hinted.hint.labels), do: id
      assert "agent-sub-8" in hinted_nodes
    end
  end

  describe "F3 / >agents: keyboard Agent Picker" do
    test "F3 lists Lead and all sub-agents, filters, opens overlay on Enter, and toggles closed" do
      state = swarm_state(8, 45)

      assert {:ok, :open_agent_picker} =
               Keymap.resolve({:key, :press, {:function, 3}, []}, state, %{})

      assert {:ok, :open_agent_picker} = Action.validate(:open_agent_picker)

      {picked, _effects} = Reducer.update(state, :open_agent_picker)
      assert [{:switcher, _} = layer] = picked.layers

      rows = Switcher.visible(picked)
      assert length(rows) == 9
      assert Enum.any?(rows, &(&1.title == "Lead"))
      assert Enum.any?(rows, &(&1.title =~ "Part 7 review"))

      # Typing filters down to Part 7 review
      key = Switcher.field_key(layer)
      {:ok, ed} = Editor.apply(FieldEditors.fetch(picked.field_editors, key), {:insert, "part 7"})
      filtered = %{picked | field_editors: FieldEditors.put(picked.field_editors, key, ed)}

      assert [%{target: {:local, {:overlay_open, "run-swarm", "agent-sub-7"}}}] =
               Switcher.visible(filtered)

      # Activating opens the agent's full-screen overlay and closes the switcher
      {opened, _effects} =
        Reducer.update(filtered, {:overlay_open, "run-swarm", "agent-sub-7"})

      assert opened.layers == []
      assert %{run_id: "run-swarm", node_id: "agent-sub-7"} = opened.overlay

      # Pressing F3 from inside the overlay re-opens the picker focused on agent-sub-7
      assert {:ok, :open_agent_picker} =
               Keymap.resolve({:key, :press, {:function, 3}, []}, opened, %{})

      {reopened, _effects} = Reducer.update(opened, :open_agent_picker)
      assert [{:switcher, _}] = reopened.layers
      assert reopened.focus == "agent:run-swarm:agent-sub-7"

      # Pressing F3 again while the Agent Picker is on top closes it
      assert {:ok, :close_top_layer} =
               Keymap.resolve({:key, :press, {:function, 3}, []}, reopened, %{})
    end

    test "F3 in a conversation with no agents gives feedback and leaves no open layer" do
      state = %State{
        size: %Size{columns: 120, rows: 40},
        capabilities: caps(%Size{columns: 120, rows: 40})
      }

      {next, _effects} = Reducer.update(state, :open_agent_picker)
      assert next.layers == []
      assert {:command_feedback, "No agents in this conversation yet."} = next.notice
    end
  end

  describe "large-session scrolling performance and coalescing" do
    test "Keymap.coalescable?/2 coalesces scroll wheel and PgUp/PgDn bursts" do
      state = swarm_state(2, 40)
      assert Keymap.coalescable?({:scroll, :up, 3}, state)
      assert Keymap.coalescable?({:scroll, :down, 1}, state)
      assert Keymap.coalescable?({:mouse, :wheel_up, 10, 10, [], :press}, state)
      assert Keymap.coalescable?({:mouse, :wheel_down, 10, 10, [], :press}, state)
      assert Keymap.coalescable?({:key, :press, :page_up, []}, state)
      assert Keymap.coalescable?({:key, :press, :page_down, []}, state)
      refute Keymap.coalescable?({:key, :press, :enter, []}, state)
    end

    test "ScrollMetrics.height_fun/2 matches ScrollMetrics.height/3 across 200 items" do
      state = swarm_state(4, 40)

      items =
        for i <- 1..200 do
          %DTO.TranscriptItem{
            id: "item-#{i}",
            run_id: "run-swarm",
            kind: if(rem(i, 4) == 0, do: "text", else: "tool"),
            role: if(rem(i, 4) == 0, do: :assistant, else: :tool),
            tool: if(rem(i, 4) == 0, do: nil, else: "read_file"),
            text: "Line one of item #{i}\nLine two of item #{i}",
            created_sequence: i
          }
        end

      ids = Enum.map(items, & &1.id)

      state = %{
        state
        | read_model: %{
            state.read_model
            | transcript: Map.new(items, &{&1.id, &1}),
              order: Map.put(state.read_model.order, :workspace, ids)
          }
      }

      height_fn = ScrollMetrics.height_fun(state, :main)

      for item <- items do
        assert height_fn.(item.id) == ScrollMetrics.height(state, :main, item.id)
      end

      # Verify Scroll.apply with precomputed height_fn moves smoothly off the bottom
      scrolled = Scroll.apply(state.scrolls.main, {:line, -6}, ids, 30, height_fn)
      assert scrolled.follow? == false
      assert {anchor_id, _offset, :top} = scrolled.anchor
      assert is_binary(anchor_id)

      # Verify Projector renders cleanly on the scrolled large session
      {scene, _table} =
        Projector.project(%{state | scrolls: Map.put(state.scrolls, :main, scrolled)})

      assert scene.regions != []
    end
  end
end
