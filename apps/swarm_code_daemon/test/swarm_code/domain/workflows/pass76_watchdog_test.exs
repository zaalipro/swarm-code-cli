defmodule SwarmCode.Domain.Workflows.Pass76WatchdogTest do
  # pass76 llm-watchdog: the probe runs in owned work, so a hanging or exiting
  # probe cannot stall or crash the watchdog, and parked runs of one model
  # resume one after another.
  use ExUnit.Case, async: false

  alias SwarmCode.Domain.LLM.Gate
  alias SwarmCode.Domain.Workflows.Runner.Watchdog

  @model %{provider: %{id: "wd-provider-pass76"}, model: "m"}

  defp wfs(n), do: for(i <- 1..n//1, do: %{run_id: "run-#{i}", display_name: "wf#{i}"})

  defp start_watchdog(test_pid, opts) do
    group = %{
      key: {"wd-provider-pass76", "m"},
      model: @model,
      wfs: opts[:wfs] || wfs(1),
      journal: %{}
    }

    defaults = [
      interval: 3_600_000,
      list_fun: fn -> [group] end,
      probe_fun: fn _model -> :ok end,
      resume_fun: fn wf ->
        send(test_pid, {:resumed, wf.run_id, System.monotonic_time(:millisecond)})
        :ok
      end
    ]

    start_supervised!({Watchdog, Keyword.merge(defaults, Keyword.delete(opts, :wfs))})
  end

  defp jobs(pid), do: :sys.get_state(pid).jobs

  defp wait_idle(pid, tries \\ 200) do
    cond do
      map_size(jobs(pid)) == 0 -> :ok
      tries == 0 -> flunk("watchdog still has jobs: #{inspect(jobs(pid))}")
      true -> Process.sleep(10) && wait_idle(pid, tries - 1)
    end
  end

  test "a hanging probe is cut off at its timeout and the next tick probes again" do
    test_pid = self()

    pid =
      start_watchdog(test_pid,
        probe_timeout: 100,
        probe_fun: fn _model ->
          send(test_pid, {:probing, self()})
          Process.sleep(:infinity)
        end
      )

    send(pid, :tick)
    assert_receive {:probing, probe_pid}, 2_000
    ref = Process.monitor(probe_pid)

    # the watchdog answers while the probe hangs
    assert map_size(jobs(pid)) == 1

    assert_receive {:DOWN, ^ref, :process, ^probe_pid, _}, 2_000
    wait_idle(pid)

    send(pid, :tick)
    assert_receive {:probing, second}, 2_000
    assert second != probe_pid
    assert Process.alive?(pid)
  end

  test "a probe that exits does not crash the watchdog and resumes nothing" do
    test_pid = self()

    pid =
      start_watchdog(test_pid,
        wfs: wfs(2),
        probe_fun: fn _model -> exit(:gate_down) end
      )

    send(pid, :tick)
    wait_idle(pid)
    refute_received {:resumed, _, _}
    assert Process.alive?(pid)

    # the next round still works
    :sys.replace_state(pid, fn state ->
      %{state | funs: %{state.funs | probe: fn _ -> :ok end}}
    end)

    send(pid, :tick)
    assert_receive {:resumed, "run-1", _}, 2_000
  end

  test "parked runs on one model resume spread over the stagger interval" do
    test_pid = self()
    pid = start_watchdog(test_pid, wfs: wfs(3), stagger: 80)

    send(pid, :tick)
    assert_receive {:resumed, "run-1", t1}, 2_000
    assert_receive {:resumed, "run-2", t2}, 2_000
    assert_receive {:resumed, "run-3", t3}, 2_000

    assert t2 - t1 >= 70
    assert t3 - t2 >= 70
  end

  test "killing the watchdog takes a hanging probe and a delayed resume batch with it" do
    test_pid = self()
    Process.flag(:trap_exit, true)

    {:ok, pid} =
      Watchdog.start_link(
        interval: 3_600_000,
        stagger: 400,
        list_fun: fn ->
          [
            %{key: :a, model: @model, wfs: wfs(3), journal: %{}},
            %{key: :b, model: %{@model | model: "n"}, wfs: wfs(1), journal: %{}}
          ]
        end,
        probe_fun: fn
          %{model: "n"} ->
            send(test_pid, {:probing, self()})
            Process.sleep(:infinity)

          _ ->
            :ok
        end,
        resume_fun: fn wf ->
          send(test_pid, {:resumed, wf.run_id, self()})
          :ok
        end
      )

    send(pid, :tick)
    assert_receive {:probing, probe_pid}, 2_000
    assert_receive {:resumed, "run-1", resumer}, 2_000

    refs = for p <- [probe_pid, resumer], do: {p, Process.monitor(p)}
    Process.exit(pid, :kill)

    for {p, ref} <- refs, do: assert_receive({:DOWN, ^ref, :process, ^p, _}, 2_000)
    refute_receive {:resumed, _, _}, 900
  end

  test "a resume waits for the provider's rate-limit cooldown" do
    test_pid = self()
    key = "wd-provider-pass76"
    until = System.monotonic_time(:millisecond) + 150
    Gate.cool_down(key, until)
    on_exit(fn -> :ets.delete(:swarm_code_llm_cooldown, key) end)

    pid = start_watchdog(test_pid, wfs: wfs(1), stagger: 0)
    send(pid, :tick)
    assert_receive {:resumed, "run-1", at}, 2_000
    assert at >= until - 5
  end

  # One parked run in a world of the test's own: its clock, how long the run's journal is and
  # whether the run is parked, runs or has ended. A resumed run parks again at once.
  defp start_parked(opts \\ []) do
    me = self()
    start = ~U[2026-01-01 08:00:00.000000Z]

    world =
      start_supervised!(
        {Agent, fn -> %{now: start, parked_at: start, journal: 3, state: :parked} end}
      )

    list = fn
      %{state: :parked} = w ->
        wf = %{run_id: "run-1", display_name: "wf1", updated_at: w.parked_at}
        [%{key: :k, model: @model, wfs: [wf], journal: %{"run-1" => w.journal}}]

      _w ->
        []
    end

    pid =
      start_supervised!(
        {Watchdog,
         Keyword.merge(
           [
             interval: 3_600_000,
             stagger: 0,
             now_fun: fn -> Agent.get(world, & &1.now) end,
             list_fun: fn -> Agent.get(world, list) end,
             running_fun: fn ids ->
               if Agent.get(world, & &1.state) == :running, do: ids, else: []
             end,
             probe_fun: fn _model ->
               send(me, :probed)
               :ok
             end,
             resume_fun: fn _wf ->
               Agent.update(world, &%{&1 | parked_at: &1.now})
               send(me, :resumed)
               :ok
             end,
             give_up_fun: fn wf, tries ->
               Agent.update(world, &%{&1 | state: :gave_up})
               send(me, {:gave_up, wf.run_id, tries})
               :ok
             end
           ],
           opts
         )}
      )

    %{pid: pid, world: world}
  end

  defp set(%{world: world}, changes), do: Agent.update(world, &Map.merge(&1, changes))

  defp pass(%{world: world}, seconds),
    do: Agent.update(world, &%{&1 | now: DateTime.add(&1.now, seconds, :second)})

  # One whole round: what it did, in order.
  defp one_round(%{pid: pid}) do
    send(pid, :tick)
    wait_idle(pid)
    drain()
  end

  defp drain do
    receive do
      message when message in [:probed, :resumed] -> [message | drain()]
      {:gave_up, _run_id, _tries} = message -> [message | drain()]
    after
      0 -> []
    end
  end

  defp remembered(%{pid: pid}), do: Map.keys(:sys.get_state(pid).resumed)

  test "a run that gets no further is resumed five times, later each time, then left alone" do
    parked = start_parked()
    assert one_round(parked) == [:probed, :resumed]

    for seconds <- [30, 2 * 60, 5 * 60, 15 * 60] do
      pass(parked, seconds - 1)
      # Not even a probe: that costs a request.
      assert one_round(parked) == []
      pass(parked, 1)
      assert one_round(parked) == [:probed, :resumed]
    end

    assert one_round(parked) == [{:gave_up, "run-1", 5}]
    pass(parked, 24 * 3600)
    assert one_round(parked) == []
    assert remembered(parked) == []
  end

  test "the wait counts from the park, not from the resume before it" do
    parked = start_parked()
    assert one_round(parked) == [:probed, :resumed]

    # It ran for an hour before it parked again.
    pass(parked, 3600)
    Agent.update(parked.world, &%{&1 | parked_at: &1.now})
    assert one_round(parked) == []
    pass(parked, 30)
    assert one_round(parked) == [:probed, :resumed]
  end

  test "a new journal entry starts the count over" do
    parked = start_parked()
    assert one_round(parked) == [:probed, :resumed]

    for seconds <- [30, 2 * 60, 5 * 60] do
      pass(parked, seconds)
      assert one_round(parked) == [:probed, :resumed]
    end

    set(parked, %{journal: 4})
    assert one_round(parked) == [:probed, :resumed]
    # The second one waits 30 s again.
    pass(parked, 30)
    assert one_round(parked) == [:probed, :resumed]
  end

  test "a resume by hand starts the count over" do
    parked = start_parked()
    assert one_round(parked) == [:probed, :resumed]
    assert one_round(parked) == []

    Watchdog.forget("run-1")
    assert one_round(parked) == [:probed, :resumed]
  end

  test "a run is remembered while it runs and forgotten once it is stopped or deleted" do
    parked = start_parked()
    assert one_round(parked) == [:probed, :resumed]

    set(parked, %{state: :running})
    assert one_round(parked) == []
    assert remembered(parked) == ["run-1"]

    set(parked, %{state: :gone})
    assert one_round(parked) == []
    assert remembered(parked) == []
  end

  test "a resume that cannot start got no further either, one the user took first does not count" do
    me = self()

    fails = fn reason ->
      fn _wf ->
        send(me, :resumed)
        {:error, reason}
      end
    end

    parked = start_parked(resume_fun: fails.({:start_failed, :boom}))
    assert one_round(parked) == [:probed, :resumed]
    # The park is as old as it was; the wait counts from the try.
    assert one_round(parked) == []
    pass(parked, 30)
    assert one_round(parked) == [:probed, :resumed]

    for reason <- [:not_paused, :database_busy] do
      Watchdog.forget("run-1")
      :sys.replace_state(parked.pid, &put_in(&1.funs.resume, fails.(reason)))
      assert one_round(parked) == [:probed, :resumed]
      assert remembered(parked) == []
    end
  end
end
