defmodule SwarmCodeCLI.UI.MotionTest do
  @moduledoc """
  Runs in frames, stage 7: when the light in the bars moves, how often the
  session repaints for it and what it changes on screen. No test waits: the
  clock is a number.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers, only: [plan: 1]
  import SwarmCodeCLI.UI.MainViewHelpers
  import SwarmCodeCLI.UI.Pass73Helpers, only: [ctrl: 1, press!: 2]

  alias SwarmCodeCLI.Test.Cli020Runtime
  alias SwarmCodeCLI.UI.{Motion, Reducer, SessionRuntime, State}

  @bar "\u{1FB0B}"
  @ascii [ascii?: true, color_mode: :monochrome]

  defp rich(state), do: tier(state, glyph_tier: :rich, color_mode: :truecolor)
  defp tier(state, caps), do: %{state | capabilities: struct!(state.capabilities, caps)}
  defp update!(state, action), do: elem(Reducer.update(state, action), 0)
  defp one, do: open([run("a", :chat, 1)]) |> Map.put(:now, now())
  defp all_ended(state), do: update_in(state.read_model.runs, &Map.new(&1, fn r -> stop(r) end))
  defp stop({id, run}), do: {id, ended(run)}

  # The cells that differ between two frames, as `{glyph before, glyph after}`.
  defp changed(before, later) do
    [before, later]
    |> Enum.map(fn state ->
      plan = plan(state)
      for i <- 0..(tuple_size(plan.cells) - 1), do: drawn(elem(plan.cells, i), plan)
    end)
    |> Enum.zip_with(fn [old, new] -> if old != new, do: {elem(old, 0), elem(new, 0)} end)
    |> Enum.reject(&is_nil/1)
  end

  defp drawn({:glyph, glyph, _width, style}, plan), do: {glyph, elem(plan.palette, style)}
  defp drawn(cell, _plan), do: {cell, nil}

  # The clock's own message, as many times as the light has steps.
  defp steps(runtime, count) do
    for _ <- 1..count do
      %{clock_timer: {id, _timer}} = :sys.get_state(runtime)
      send(runtime, {:clock, id})
    end
  end

  defp wait(check, attempts \\ 2_000)
  defp wait(_check, 0), do: flunk("condition never held")

  defp wait(check, attempts),
    do: if(check.(), do: :ok, else: receive(after: (10 -> wait(check, attempts - 1))))

  describe "light?/1" do
    test "with two entries of which one works, while the terminal has the focus" do
      assert Motion.light?(example())
      assert Motion.tick(example()) == div(now(), Motion.step_ms())
    end

    test "never with one entry, nor once nothing works" do
      refute Motion.light?(one())
      refute Motion.light?(put_researches(one(), [research("7")]))
      refute Motion.light?(all_ended(example()))
      assert Motion.tick(one()) == 0
    end

    test "never without the focus or with reduced motion" do
      refute Motion.light?(update!(example(), {:terminal_focus, :lost, 0}))
      refute Motion.light?(tier(example(), reduced_motion?: true))
    end

    test "never under Settings, Home, an agent's page or a layer" do
      state = example()

      covered = %{
        settings: update!(state, {:settings_open, nil}),
        home: update!(state, :open_home),
        overlay: update!(state, {:overlay_open, "s", "exq"}),
        layer: update!(state, {:open_layer, :help})
      }

      for {surface, state} <- covered do
        refute State.surface(state) == :shell, "#{surface} did not open"
        refute Motion.light?(state), "the light moves under #{surface}"
      end

      # The hint letters cover nothing.
      assert %{hint: %{}} = hinted = press!(state, ctrl("f"))
      assert Motion.light?(hinted)
    end
  end

  describe "the session's clock" do
    test "is the light's step only while it moves" do
      state = example()
      assert SessionRuntime.clock_ms(state) == Motion.step_ms()

      for still <- [
            one(),
            all_ended(state),
            update!(state, {:terminal_focus, :lost, 0}),
            tier(state, reduced_motion?: true),
            update!(state, {:settings_open, nil})
          ],
          do: assert(SessionRuntime.clock_ms(still) == 1_000)
    end

    # What is left of the timer the runtime has just armed.
    defp armed(runtime) do
      steps(runtime, 1)
      %{clock_timer: {_id, timer}} = :sys.get_state(runtime)
      Process.read_timer(timer)
    end

    test "is what the runtime arms its timer with" do
      runtime = Cli020Runtime.start(wall_clock: true, clock: &now/0)
      wait(fn -> :sys.get_state(runtime).clock_timer != nil end)
      # Every read is of a timer armed for it, so a slow one is only read again.
      :sys.replace_state(runtime, &%{&1 | ui: example()})
      wait(fn -> armed(runtime) in 0..Motion.step_ms() end, 20)

      SessionRuntime.action(runtime, {:terminal_focus, :lost, 0})
      refute Motion.light?(SessionRuntime.snapshot(runtime))
      wait(fn -> armed(runtime) in (Motion.step_ms() + 1)..1_000 end, 20)
    end
  end

  describe "one step of the light" do
    test "changes cells of the bars and nothing else" do
      # In colours a piece keeps its character, in ASCII it moves by itself.
      for {tier, glyphs} <- [{[], [@bar]}, {@ascii, ["#", "-"]}],
          view <- [:runs, {:entry, :assistant}, {:entry, {:run, "s"}}] do
        state = example() |> rich() |> tier(tier) |> Map.put(:main_view, view)
        step = %{state | now: state.now + Motion.step_ms()}

        cells = changed(state, step)
        assert cells != [], "nothing moved in #{inspect(view)}"
        assert Enum.all?(cells, fn {old, new} -> old in glyphs and new in glyphs end)
      end
    end

    test "is no step without the focus" do
      state = example() |> rich() |> update!({:terminal_focus, :lost, 0})
      assert changed(state, %{state | now: state.now + Motion.step_ms()}) == []
    end
  end

  describe "the companion" do
    # What the page got, once the runtime has seen everything sent before.
    defp pushed(runtime) do
      :sys.get_state(runtime)
      pushed()
    end

    defp pushed do
      receive do
        {:companion_state, ui} -> [ui.now | pushed()]
      after
        0 -> []
      end
    end

    test "gets at most one state a second from the clock" do
      {:ok, clock} = Agent.start_link(fn -> 1_800_000_000_100 end)
      time = fn -> Agent.get(clock, & &1) end
      runtime = Cli020Runtime.start(wall_clock: true, clock: time, companion: self())

      # Until the snapshot is in, no run is live and the clock stands.
      wait(fn -> :sys.get_state(runtime).clock_timer != nil end)
      pushed(runtime)

      steps(runtime, 3)
      assert pushed(runtime) == []

      Agent.update(clock, fn _ -> 1_800_000_001_050 end)
      steps(runtime, 4)
      assert pushed(runtime) == [1_800_000_001_050]
    end
  end
end
