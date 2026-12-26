defmodule SwarmCode.Domain.Engine.CliKeepAwakeTest do
  @moduledoc """
  The synced `Engine.KeepAwake` inside this app: it starts only where the platform and the
  configuration allow it, hears of the runs through this app's own events, and holds one command
  exactly as long as something makes progress. The command here is a stand-in, never the real one.
  """
  use ExUnit.Case, async: false

  import SwarmCode.Domain.Fixtures, only: [eventually: 1, tmp_dir: 0]
  alias SwarmCode.Domain.Engine.{Events, KeepAwake}

  setup do
    dir = tmp_dir()
    on_exit(fn -> File.rm_rf!(dir) end)
    command = Path.join(dir, "stay-awake")
    log = Path.join(dir, "log")
    File.write!(command, ~s(#!/bin/sh\necho "$@" >> #{log}\nexec sleep 60\n))
    File.chmod!(command, 0o755)
    %{command: command, log: log}
  end

  defp start(c, opts) do
    defaults = [
      enabled: true,
      os: {:unix, :darwin},
      path: c.command,
      settle_ms: 10,
      name: nil,
      progress: fn _runs -> {false, []} end
    ]

    KeepAwake.start_link(Keyword.merge(defaults, opts))
  end

  test "it starts on macOS with the command only, and not when it is switched off", c do
    assert :ignore = start(c, os: {:unix, :linux})
    assert :ignore = start(c, path: c.command <> "-missing")
    assert :ignore = start(c, enabled: false)
    # The configuration of the test suite.
    assert :ignore = KeepAwake.start_link(os: {:unix, :darwin}, path: c.command)
    assert {:ok, _pid} = start(c, [])
  end

  test "it holds the command from the first progress to the end of the last", c do
    progress = start_supervised!({Agent, fn -> false end})
    {:ok, pid} = start(c, progress: fn _runs -> {Agent.get(progress, & &1), []} end)
    assert eventually(fn -> match?(%{timer: nil, check: nil}, :sys.get_state(pid)) end)
    assert :sys.get_state(pid).held == nil

    Agent.update(progress, fn _ -> true end)
    Events.ui_broadcast({:waiting_changed})
    assert eventually(fn -> :sys.get_state(pid).held != nil end)
    assert eventually(fn -> File.read(c.log) == {:ok, "-i -w #{System.pid()}\n"} end)
    os_pid = SwarmCode.Domain.OSProcess.port_pid(:sys.get_state(pid).held.port)

    Agent.update(progress, fn _ -> false end)
    Events.ui_broadcast({:waiting_changed})
    assert eventually(fn -> :sys.get_state(pid).held == nil end)

    assert eventually(fn ->
             match?({_, 1}, System.cmd("kill", ["-0", "#{os_pid}"], stderr_to_stdout: true))
           end)
  end

  test "with no run there is no progress, also before a database is open" do
    assert KeepAwake.progress() == {false, []}
  end
end
