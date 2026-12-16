defmodule SwarmCodeCLI.Release.Pass89aServeForegroundTest do
  @moduledoc """
  pass 89a: `ncode serve --foreground` without the real lease. The storage
  stands in for `PersistedSession.with_serve_storage/4`: it hands the serve
  a launcher and returns the serve's exit code, as the real one does after
  the domain's shutdown.
  """
  use ExUnit.Case, async: false
  @moduletag :capture_log
  import ExUnit.CaptureIO
  alias SwarmCodeCLI.Release.{PersistedSession, Serve, Words}
  alias SwarmCodeCLI.Test.ChildVM

  setup do
    # Random, not VM-local: a folder a killed run left behind must not make
    # the next run's `mkdir!` fail (the pass's ruling, as in manifest_test).
    {:ok, _} = Application.ensure_all_started(:crypto)
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    dir = Path.join("/tmp", "scl-p89f-#{:os.getpid()}-#{suffix}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{socket: Path.join(dir, "daemon.sock"), manifest: Path.join(dir, "daemon.json")}
  end

  defp storage(test) do
    fn _boot, _log, fun ->
      send(test, :storage_opened)
      {:ok, fun.(:launcher)}
    end
  end

  defp eventually(fun, n \\ 250) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> receive(after: (20 -> eventually(fun, n - 1)))
    end
  end

  defp gated_runs(test) do
    fn ->
      send(test, {:stopping_runs, self()})
      receive(do: (:go_on -> :ok))
    end
  end

  test "a foreground serve writes its manifest; SIGTERM ends it with 143 and removes it", c do
    test = self()

    serve =
      start_supervised!(
        {Task,
         fn ->
           {code, stderr} =
             with_io(:stderr, fn ->
               Serve.foreground(
                 signals: false,
                 storage: storage(test),
                 socket_path: c.socket,
                 storage_pids: [],
                 stop_runs: fn -> :ok end,
                 stack: [env: %{}]
               )
             end)

           send(test, {:code, code, stderr})
         end}
      )

    assert_receive :storage_opened
    assert eventually(fn -> File.exists?(c.manifest) end)
    send(serve, {:shutdown_signal, :sigterm})
    assert_receive {:code, 143, stderr}, 30_000
    refute File.exists?(c.manifest)
    refute File.exists?(c.socket)

    # the first start's line names the stop for this VM's own pid (the one
    # its manifest publishes): an ordinary pid here
    pid = String.to_integer(System.pid())
    assert pid in 2..2_147_483_647
    assert stderr =~ Serve.listening_words(c.socket, pid) <> "\n"
    assert stderr =~ "; ncode serve stop ends it.\n"
  end

  # R3-14.3 (updates lane round 9): `ncode serve stop` never ends process 1,
  # which a serve that is a container's first process publishes, so the
  # first start's line says to stop it where it runs, as a second start
  # beside it does; any other pid is sent to `ncode serve stop`.
  test "the first start's line never promises ncode serve stop for process 1", c do
    assert Serve.listening_words(c.socket, 4242) ==
             "ncode serve: listening on #{c.socket}; ncode serve stop ends it."

    assert Serve.listening_words(c.socket, 1) ==
             "ncode serve: listening on #{c.socket}; ncode serve stop cannot end process 1: stop it where it runs (if it is a container's first process, stop that container)."
  end

  test "a socket path that is taken is exit 1 with a sentence", c do
    File.write!(c.socket, "not a socket")

    output =
      capture_io(:stderr, fn ->
        send(
          self(),
          {:code,
           Serve.foreground(
             signals: false,
             storage: storage(self()),
             socket_path: c.socket,
             storage_pids: [],
             stop_runs: fn -> :ok end
           )}
        )
      end)

    assert_received {:code, 1}
    assert output =~ "ncode serve could not open its socket"
  end

  # pass 89a updates lane round 11 (C14/D26): another protocol's manifest is
  # never removed by a start, whether its socket answers or there is none,
  # and a socket something answers on is never taken over: the start is
  # refused with exit 3 (the unit's `RestartPreventExitStatus=2` lets
  # systemd start it again, within its start limit) and words with a
  # guarded way out, and everything is left as it was. A start's own stale
  # leftovers (this protocol's manifest, a socket nobody answers on) are
  # still removed (the first test above, and pass89a_serve_close_test B5).
  @tag :r11
  @tag timeout: 30_000
  test "a start never removes another protocol's manifest or a socket something answers on",
       c do
    body = SwarmCode.Protocol.ServiceHandshake.hello()["body_version"]

    foreign =
      Jason.encode!(%{"body_version" => body + 1, "version" => "9.0.0", "pid" => 5151})

    start = fn ->
      test = self()

      output =
        capture_io(:stderr, fn ->
          send(
            test,
            {:code,
             Serve.foreground(
               signals: false,
               storage: storage(test),
               socket_path: c.socket,
               storage_pids: [],
               stop_runs: fn -> :ok end,
               stack: [env: %{}]
             )}
          )
        end)

      assert_received :storage_opened
      assert_received {:code, code}
      {code, output}
    end

    foreign_words =
      "ncode: #{c.manifest} names an ncode serve of another protocol, which this ncode never removes.\n" <>
        "  Stop that serve with the ncode that started it; if none runs, and ps -A -o pid=,command= lists no ncode serve, remove #{c.manifest}, then start ncode serve again.\n"

    # another protocol's manifest with a socket that answers, then alone
    File.write!(c.manifest, foreign)
    File.chmod!(c.manifest, 0o600)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
    assert {3, output} = start.()
    assert output =~ foreign_words
    assert File.read!(c.manifest) == foreign
    assert {:ok, probe} = :gen_tcp.connect({:local, c.socket}, 0, [:binary], 1_000)
    :gen_tcp.close(probe)
    :gen_tcp.close(listener)
    File.rm!(c.socket)

    assert {3, output} = start.()
    assert output =~ foreign_words
    assert File.read!(c.manifest) == foreign
    refute File.exists?(c.socket)

    # this protocol's manifest beside a socket something answers on
    File.rm!(c.manifest)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
    assert {3, output} = start.()

    assert output =~
             "ncode: something answers on #{c.socket}, or ncode could not tell whether it does, so this serve does not take it over.\n" <>
               "  Run ncode serve status, which says what it found; once nothing uses #{c.socket}, start ncode serve again.\n"

    assert {:ok, probe} = :gen_tcp.connect({:local, c.socket}, 0, [:binary], 1_000)
    :gen_tcp.close(probe)
    :gen_tcp.close(listener)
  end

  # The start of one foreground serve with the storage stand-in (a free
  # lease of its own), its socket at `c.socket` and `stack` options.
  defp start_once(c, stack) do
    test = self()

    output =
      capture_io(:stderr, fn ->
        send(
          test,
          {:code,
           Serve.foreground(
             signals: false,
             storage: storage(test),
             socket_path: c.socket,
             storage_pids: [],
             stop_runs: fn -> :ok end,
             stack: [env: %{}] ++ stack
           )}
        )
      end)

    assert_received :storage_opened
    assert_received {:code, code}
    {code, output}
  end

  defp stale_socket!(c) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
    :gen_tcp.close(listener)
    File.lstat!(c.socket)
  end

  # A manifest of this protocol, as a serve's hard exit leaves it (0600).
  defp leftover!(c) do
    File.write!(
      c.manifest,
      Jason.encode!(%{
        "body_version" => SwarmCode.Protocol.ServiceHandshake.hello()["body_version"],
        "version" => "0.9.9",
        "nonce" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false),
        "source_epoch" => "7d01acff-1111-4111-8111-111111111111",
        "pid" => 4242,
        "started_at" => "2026-01-01T00:00:00Z"
      })
    )

    File.chmod!(c.manifest, 0o600)
  end

  defp asides(c),
    do:
      c.socket
      |> Path.dirname()
      |> File.ls!()
      |> Enum.filter(&String.ends_with?(&1, ".removing"))

  # updates lane round 13 (review item 3): the stack's `:manifest_unverified`
  # is exit 3 (the unit's `RestartPreventExitStatus=2` lets systemd start
  # it again, within its start limit) with its two lines, and the manifest
  # it could not verify (a mode it does not keep, or no manifest inside)
  # and a stale socket beside it are left exactly as they were.
  @tag :r13
  @tag timeout: 30_000
  test "a manifest the start cannot verify is exit 3 with its words, and everything stays", c do
    words =
      "ncode: #{c.manifest} is not a manifest this ncode serve can confirm it left, so it is left as it was.\n" <>
        "  Check it with ls -l #{c.manifest}; if ps -A -o pid=,command= lists no ncode serve, remove #{c.manifest}, then start ncode serve again.\n"

    kinds = [
      {"this protocol's fields, mode 0400",
       fn ->
         leftover!(c)
         File.chmod!(c.manifest, 0o400)
       end},
      {"no manifest inside, mode 0600",
       fn ->
         File.write!(c.manifest, "not json")
         File.chmod!(c.manifest, 0o600)
       end}
    ]

    for {name, make} <- kinds, socket? <- [true, false] do
      make.()
      before = File.lstat!(c.manifest)
      bytes = File.read!(c.manifest)
      stale = if socket?, do: stale_socket!(c)

      assert {3, output} = start_once(c, [])
      assert output == words, name

      after_start = File.lstat!(c.manifest)

      assert {after_start.inode, after_start.mode, after_start.type} ==
               {before.inode, before.mode, before.type},
             name

      assert File.read!(c.manifest) == bytes, name

      if socket? do
        now = File.lstat!(c.socket)
        assert {now.inode, now.type, now.mode} == {stale.inode, stale.type, stale.mode}, name
      else
        refute File.exists?(c.socket), name
      end

      assert asides(c) == [], name
      _ = File.rm(c.socket)
      File.chmod!(c.manifest, 0o600)
      File.rm!(c.manifest)
    end
  end

  # Round 13 (review item 4): a verified leftover replaced right after the
  # cleanup read it, and a third entry at the path before the replacement
  # could be put back: nothing at the path is replaced, the replacement
  # stays under the hidden name it was moved to, and the refusal (exit 3)
  # names that name, never its contents.
  @tag :r13
  @tag timeout: 30_000
  test "a replacement the start cannot put back stays aside, and the refusal names it", c do
    leftover!(c)
    replacement = ~s({"another":"program"})

    seam = fn
      :cleanup_read ->
        temp = Path.join(Path.dirname(c.manifest), "foreign.tmp")
        File.write!(temp, replacement)
        File.chmod!(temp, 0o600)
        File.rename!(temp, c.manifest)

      :put_back ->
        File.write!(c.manifest, "a third entry")

      _step ->
        :ok
    end

    assert {3, output} = start_once(c, seam: seam)
    assert [name] = asides(c)
    aside = Path.join(Path.dirname(c.manifest), name)
    assert File.read!(aside) == replacement
    assert File.read!(c.manifest) == "a third entry"

    # Round 14 (judge item 2): the way out never moves the aside over the
    # entry at the path (here a third one): it says to check what the aside
    # is, to leave what is at the path as it is, and to move the aside back
    # only where nothing is.
    assert output ==
             "ncode: #{c.manifest} was replaced while this serve started, and what replaced it could not be put back, so it was moved to #{aside} and left there.\n" <>
               "  Check what it is with ls -la #{aside}; leave whatever is at #{c.manifest} now as it is; once you know, move it back to #{c.manifest} only if nothing is there, or remove it, then start ncode serve again.\n"

    refute output =~ "another"
  end

  # Round 14 (updates judge item 1a): a verified leftover that the start's
  # cleanup moved aside and could not remove there (the folder is read-only
  # right then) is exit 1, not 3 (a start after it finds neither), with its
  # two lines naming only the hidden name; the stale socket beside it is left
  # as it was. Done as those words say (the aside removed), the next start
  # serves, and SIGTERM ends it with 143.
  @tag :r14
  @tag timeout: 60_000
  test "a leftover the start cannot remove is exit 1 naming where it is, and the next start serves",
       c do
    dir = Path.dirname(c.manifest)
    on_exit(fn -> _ = File.chmod(dir, 0o700) end)
    leftover!(c)
    bytes = File.read!(c.manifest)
    stale = stale_socket!(c)
    once = start_supervised!(Supervisor.child_spec({Agent, fn -> false end}, id: make_ref()))

    seam = fn
      :remove ->
        unless Agent.get_and_update(once, &{&1, true}), do: File.chmod!(dir, 0o500)

      _step ->
        :ok
    end

    {code, output} =
      try do
        start_once(c, seam: seam)
      after
        File.chmod!(dir, 0o700)
      end

    assert code == 1
    assert [name] = asides(c)
    aside = Path.join(dir, name)
    kept? = File.read!(aside) == bytes
    assert kept?, "the aside does not hold the leftover"
    refute File.exists?(c.manifest)
    now = File.lstat!(c.socket)
    assert {now.inode, now.type, now.mode} == {stale.inode, stale.type, stale.mode}

    assert output ==
             "ncode: ncode serve could not remove what an earlier serve left; it was moved to #{aside} and left there.\n" <>
               "  Once ps -A -o pid=,command= lists no ncode serve, remove #{aside}, then start ncode serve again.\n"

    # the words' way out: the aside removed, a start serves (the stale
    # socket goes), under the supervised lifecycle of the first test
    File.rm!(aside)
    test = self()

    serve =
      start_supervised!(
        {Task,
         fn ->
           {code, stderr} =
             with_io(:stderr, fn ->
               Serve.foreground(
                 signals: false,
                 storage: storage(test),
                 socket_path: c.socket,
                 storage_pids: [],
                 stop_runs: fn -> :ok end,
                 stack: [env: %{}]
               )
             end)

           send(test, {:code, code, stderr})
         end}
      )

    assert_receive :storage_opened
    assert eventually(fn -> File.exists?(c.manifest) end)
    send(serve, {:shutdown_signal, :sigterm})
    assert_receive {:code, 143, stderr}, 30_000
    pid = String.to_integer(System.pid())
    assert stderr =~ Serve.listening_words(c.socket, pid) <> "\n"
    refute File.exists?(c.manifest)
    refute File.exists?(c.socket)
    assert asides(c) == []
  end

  # Round 11 (C14/D26): a second start that meets another protocol's
  # manifest whose socket answers (or cannot be ruled out) is refused before
  # it opens anything, with exit 3; it was let through to the lease, which
  # only excludes a holder of the same data.
  @tag :r11
  test "a start beside another protocol's serve is refused before the storage opens", c do
    test = self()

    output =
      capture_io(:stderr, fn ->
        send(
          test,
          {:code,
           Serve.foreground(
             signals: false,
             probe: fn -> {:incompatible, %{pid: 5151, version: "9.0.0", socket: c.socket}} end,
             storage: storage(test),
             socket_path: c.socket
           )}
        )
      end)

    assert_received {:code, 3}
    refute_received :storage_opened

    assert output ==
             "ncode: ncode serve version 9.0.0 (pid 5151) speaks another protocol, and something may answer on its socket.\n" <>
               "  Stop it with the ncode that started it, then start ncode serve again with this version; if none runs, see ncode serve status.\n"
  end

  test "a storage refusal is reported with its own status, on stderr and in the log", c do
    refusal = fn _boot, _log, _fun ->
      {:error,
       Words.failure(
         3,
         "Another ncode session holds your conversations database.",
         "Quit it first.",
         :data_lease_held
       )}
    end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        output =
          capture_io(:stderr, fn ->
            send(
              self(),
              {:code, Serve.foreground(signals: false, storage: refusal, socket_path: c.socket)}
            )
          end)

        send(self(), {:stderr, output})
      end)

    assert_received {:code, 3}
    assert_received {:stderr, output}
    assert output =~ "holds your conversations database"

    assert log =~
             "ncode serve could not start: Another ncode session holds your conversations database. Quit it first."
  end

  # pass 89a C19: a second serve is told the first one runs, instead of
  # reaching the lease and being told it is "starting or stopping".
  test "a serve that already answers here is said with its pid, exit 3, and nothing opens", c do
    test = self()

    output =
      capture_io(:stderr, fn ->
        send(
          test,
          {:code,
           Serve.foreground(
             signals: false,
             probe: fn -> {:running, %{pid: 4242}} end,
             storage: storage(test),
             socket_path: c.socket
           )}
        )
      end)

    assert_received {:code, 3}
    refute_received :storage_opened

    assert output ==
             "ncode: ncode serve is already running (pid 4242).\n" <>
               "  ncode and ncode -p attach to it; stop it with ncode serve stop before you start another.\n"

    refute output =~ "starting or stopping"

    # one that does not answer, or none: the storage (and its lease) decide,
    # as before. Another version's whose socket answers is refused before
    # the storage opens (round 11: the lease only excludes a holder of the
    # same data; the next test)
    for answer <- [:stopped, {:unreachable, %{pid: 9}}, :unknown] do
      refusal = fn _boot, _log, _fun ->
        send(test, :storage_opened)
        {:error, Words.failure(3, "held.", "", :data_lease_held)}
      end

      capture_io(:stderr, fn ->
        send(
          test,
          {:code,
           Serve.foreground(
             signals: false,
             probe: fn -> answer end,
             storage: refusal,
             socket_path: c.socket
           )}
        )
      end)

      assert_received :storage_opened
      assert_received {:code, 3}
    end
  end

  # R3-14.3 (updates lane round 8): `ncode serve stop` never ends process 1
  # (a serve that is a container's first process greets as it), so a second
  # start beside one is told to stop it where it runs; a serve of another
  # pid is still sent to `ncode serve stop`. Exit 3 either way, nothing opens.
  test "a second start beside a serve that greets as process 1 is told where to stop it", c do
    test = self()

    for {pid, action} <- [
          {1,
           "  ncode and ncode -p attach to it; ncode serve stop cannot end process 1: stop it where it runs (if it is a container's first process, stop that container) before you start another.\n"},
          {4242,
           "  ncode and ncode -p attach to it; stop it with ncode serve stop before you start another.\n"}
        ] do
      output =
        capture_io(:stderr, fn ->
          send(
            test,
            {:code,
             Serve.foreground(
               signals: false,
               probe: fn -> {:running, %{pid: pid}} end,
               storage: storage(test),
               socket_path: c.socket
             )}
          )
        end)

      assert_received {:code, 3}
      refute_received :storage_opened
      assert output == "ncode: ncode serve is already running (pid #{pid}).\n" <> action
    end
  end

  test "the serve log is in the canonical state folder, whatever XDG_STATE_HOME says" do
    assert Serve.log_path() == Path.join(Serve.state_dir(), "serve.log")

    if System.get_env("XDG_STATE_HOME") in [nil, ""],
      do: assert(Path.dirname(Serve.log_path()) == Path.dirname(PersistedSession.log_path(nil)))

    home = Path.join("/tmp", "p89f-home")

    expected =
      if match?({:unix, :darwin}, :os.type()),
        do: Path.join([home, "Library", "Logs", "SwarmCode"]),
        else: Path.join([home, ".local", "state", "swarm-code"])

    previous = System.get_env("XDG_STATE_HOME")
    System.put_env("XDG_STATE_HOME", "/tmp/p89f-not-the-canonical-state")

    try do
      assert Serve.state_dir(home) == expected
    after
      if previous,
        do: System.put_env("XDG_STATE_HOME", previous),
        else: System.delete_env("XDG_STATE_HOME")
    end
  end

  defp start_serve(c, test, extra) do
    defaults = [
      signals: false,
      storage: storage(test),
      socket_path: c.socket,
      storage_pids: [],
      stop_runs: fn -> :ok end,
      on_stack: fn stack -> send(test, {:stack, stack}) end,
      stack: [env: %{}]
    ]

    start_supervised!({Task,
     fn ->
       # The serve's "listening" line goes to stderr; kept out of the run's output.
       {code, _stderr} =
         with_io(:stderr, fn -> Serve.foreground(Keyword.merge(defaults, extra)) end)

       send(test, {:code, code})
     end})
  end

  test "a SIGTERM during startup is kept and closes the serve once it is up", c do
    test = self()

    gated = fn _boot, _log, fun ->
      send(test, {:storage_opening, self()})
      receive(do: (:go -> {:ok, fun.(:launcher)}))
    end

    serve = start_serve(c, test, storage: gated)
    assert_receive {:storage_opening, opener}
    send(serve, {:shutdown_signal, :sigterm})
    send(opener, :go)
    assert_receive {:code, 143}, 30_000
    refute File.exists?(c.manifest)
  end

  test "a storage process ending closes the serve with 1", c do
    test = self()
    storage_pid = start_supervised!({Agent, fn -> :storage end}, id: :storage)
    _serve = start_serve(c, test, storage_pids: [storage_pid])
    assert_receive {:stack, _stack}, 30_000
    Process.exit(storage_pid, :kill)
    assert_receive {:code, 1}, 30_000
    refute File.exists?(c.manifest)
  end

  test "a part of the stack ending closes the serve with 1", c do
    test = self()
    _serve = start_serve(c, test, [])
    assert_receive {:stack, stack}, 30_000
    %{sessions: sessions} = :sys.get_state(stack)
    Process.exit(sessions, :kill)
    assert_receive {:code, 1}, 30_000
    refute File.exists?(c.manifest)
  end

  test "the close stops accepting, then stops the runs, then the tree", c do
    test = self()
    serve = start_serve(c, test, stop_runs: gated_runs(test))
    assert_receive {:stack, stack}, 30_000
    assert File.exists?(c.manifest)
    ref = Process.monitor(stack)
    send(serve, {:shutdown_signal, :sigterm})
    assert_receive {:stopping_runs, ^serve}, 30_000

    try do
      # The runs stop while nobody new can attach and the tree still stands.
      refute File.exists?(c.manifest)
      refute File.exists?(c.socket)
      assert %{sessions: sessions} = :sys.get_state(stack)
      assert is_pid(sessions)
      refute_received {:DOWN, ^ref, :process, ^stack, _}
    after
      send(serve, :go_on)
    end

    assert_receive {:DOWN, ^ref, :process, ^stack, _}, 60_000
    assert_receive {:code, 143}, 60_000
    refute_received {:stopping_runs, _}
  end

  # GB1b-B15: the stack's calls are spies that answer at once and say each
  # call, so a retried `stop_accepting/1` or `stop/1` (B48: run once, never
  # retried) fails the test. A stand-in does not stop the tree; the stack
  # stops it itself when its caller, the serve, ends.
  defp spies(test, timed_out) do
    for name <- [:stop_accepting, :stop] do
      {name,
       fn _stack ->
         send(test, {:called, name})
         if name == timed_out, do: {:error, :timeout}, else: :ok
       end}
    end
  end

  defp assert_called_once(name) do
    assert_received {:called, ^name}
    refute_received {:called, ^name}
  end

  test "a stop_accepting that times out still stops the runs and the tree; the code is 1", c do
    test = self()

    serve =
      start_serve(c, test,
        stop_runs: gated_runs(test),
        stack_api: spies(test, :stop_accepting)
      )

    assert_receive {:stack, stack}, 30_000
    ref = Process.monitor(stack)
    send(serve, {:shutdown_signal, :sigterm})
    # The timeout does not end the close: the runs stop, then the tree.
    assert_receive {:stopping_runs, ^serve}, 30_000
    assert_received {:called, :stop_accepting}
    refute_received {:called, :stop}
    send(serve, :go_on)
    assert_receive {:code, 1}, 30_000
    assert_receive {:DOWN, ^ref, :process, ^stack, _}, 60_000
    refute_received {:called, :stop_accepting}
    assert_called_once(:stop)
    refute File.exists?(c.manifest)
  end

  test "a stop that times out makes the code 1 and is not tried again", c do
    test = self()

    serve =
      start_serve(c, test, stop_runs: gated_runs(test), stack_api: spies(test, :stop))

    assert_receive {:stack, stack}, 30_000
    ref = Process.monitor(stack)
    send(serve, {:shutdown_signal, :sigterm})
    assert_receive {:stopping_runs, ^serve}, 30_000
    send(serve, :go_on)
    assert_receive {:code, 1}, 30_000
    assert_receive {:DOWN, ^ref, :process, ^stack, _}, 60_000
    assert_called_once(:stop_accepting)
    assert_called_once(:stop)
    refute File.exists?(c.manifest)
  end

  # Gate C (GCS4, T8-F1): the stack's owner answers nothing through both of
  # the close's bounds (stop_accepting's, then quiesce's). The sessions'
  # closing flag, which every session's backend reads before it starts a
  # queued prompt or admits a launch, is still set before the runs stop:
  # the close sets it through what the stack's start answered, never through
  # the owner. The state is read with `Map.get/2`, so no failure prints it.
  test "an owner that answers nothing through both bounds: the sessions close before the runs stop",
       c do
    test = self()
    serve = start_serve(c, test, stop_runs: gated_runs(test))
    assert_receive {:stack, stack}, 30_000
    sessions = Map.get(:sys.get_state(stack), :sessions)
    assert is_pid(sessions)
    closing = Map.get(:sys.get_state(sessions), :closing)
    assert is_reference(closing)
    assert :atomics.get(closing, 1) == 0
    ref = Process.monitor(stack)
    :ok = :sys.suspend(stack)

    try do
      send(serve, {:shutdown_signal, :sigterm})
      assert_receive {:stopping_runs, ^serve}, 30_000
      assert :atomics.get(closing, 1) == 1
    after
      :sys.resume(stack)
    end

    send(serve, :go_on)
    # stop_accepting timed out, so the code is 1; the rest of the close ran.
    assert_receive {:code, 1}, 60_000
    assert_receive {:DOWN, ^ref, :process, ^stack, _}, 60_000
    refute File.exists?(c.manifest)
  end

  test "a callback that raises after the start still closes the stack, and the raise goes on",
       c do
    test = self()

    assert_raise RuntimeError, "on_stack failed", fn ->
      Serve.foreground(
        signals: false,
        storage: storage(test),
        socket_path: c.socket,
        storage_pids: [],
        stop_runs: fn -> :ok end,
        stack: [env: %{}],
        on_stack: fn stack ->
          send(test, {:stack, stack, Process.monitor(stack)})
          raise "on_stack failed"
        end
      )
    end

    assert_received {:stack, stack, ref}
    assert_receive {:DOWN, ^ref, :process, ^stack, _}, 60_000
    refute File.exists?(c.manifest)
    refute File.exists?(c.socket)
  end

  test "a storage whose Repo is gone does not start the serve: exit 1, no socket", c do
    # No storage_pids: the serve looks its Repo up, and this test VM has none
    # outside a fixture world.
    assert Serve.foreground(
             signals: false,
             storage: storage(self()),
             socket_path: c.socket,
             stop_runs: fn -> :ok end,
             on_stack: fn _stack -> flunk("the serve started without its Repo") end,
             stack: [env: %{}]
           ) == 1

    refute File.exists?(c.manifest)
    refute File.exists?(c.socket)
  end

  # T8-F9: a failure after the stack started is logged as the serve having
  # stopped, one before it as a serve that could not start; stderr is alike.
  test "a failure after the stack started logs 'stopped', one before it 'could not start'",
       c do
    failure = %{
      status: 1,
      message: "ncode stopped unexpectedly.",
      action: "Run it again; your conversation is saved.",
      reason: :unexpected_error
    }

    storage = fn
      :before -> fn _boot, _log, _fun -> {:error, failure} end
      :after -> fn _boot, _log, fun -> {:error, Map.put(failure, :code, fun.(:launcher))} end
    end

    serve = fn phase ->
      ExUnit.CaptureLog.capture_log(fn ->
        {code, _stderr} =
          with_io(:stderr, fn ->
            Serve.foreground(
              signals: false,
              storage: storage.(phase),
              socket_path: c.socket,
              storage_pids: [],
              stop_runs: fn -> :ok end,
              on_stack: fn _stack -> send(self(), {:shutdown_signal, :sigterm}) end,
              stack: [env: %{}]
            )
          end)

        assert code == 1
      end)
    end

    before = serve.(:before)
    assert before =~ "ncode serve could not start: ncode stopped unexpectedly."
    refute before =~ "ncode serve stopped:"

    after_start = serve.(:after)
    assert after_start =~ "ncode serve stopped: ncode stopped unexpectedly."
    refute after_start =~ "ncode serve could not start: ncode stopped"
  end

  # T8-F4: a launcher that is no longer live answers `:not_ready` at the
  # socket; the stack never starts and nothing at the manifest path changes.
  test "a launcher that is not live stops the serve before its stack: exit 1", c do
    test = self()
    launcher = start_supervised!({SwarmCodeCLI.Test.NotReadyLauncher, []})
    File.write!(c.manifest, "someone else's manifest")
    before = File.read!(c.manifest)

    {code, _stderr} =
      with_io(:stderr, fn ->
        Serve.foreground(
          signals: false,
          storage: fn _boot, _log, fun -> {:ok, fun.(launcher)} end,
          storage_pids: [],
          stop_runs: fn -> :ok end,
          stack_api: [start: fn _opts -> send(test, :stack_started) && {:error, :unused} end]
        )
      end)

    assert code == 1
    refute_received :stack_started
    assert File.read!(c.manifest) == before
  end

  # GB1a-B01: SIGHUP is trapped only when stdin and stdout are terminals.
  test "hangup_signals/2 traps SIGHUP only when stdin and stdout are both terminals" do
    assert Serve.hangup_signals(true, true) == [:sigterm, :sighup]
    assert Serve.hangup_signals(true, false) == [:sigterm]
    assert Serve.hangup_signals(false, true) == [:sigterm]
    assert Serve.hangup_signals(false, false) == [:sigterm]
  end

  # GB1a-B19: without `close_deadline_ms:` the serve installs its traps with
  # its own close deadline, the SIGHUP rule and a startup hold.
  test "the serve installs its traps with its own close deadline and a hold" do
    test = self()

    install = fn owner, opts ->
      send(test, {:installed, owner, opts})
      :ok
    end

    code =
      Serve.foreground(
        install_signals: install,
        storage: fn _boot, _log, _fun -> {:ok, 0} end
      )

    assert code == 0
    me = self()
    assert_received {:installed, ^me, opts}
    assert Keyword.fetch!(opts, :deadline_ms) == Serve.close_deadline_ms()

    assert Keyword.fetch!(opts, :signals) ==
             Serve.hangup_signals(
               :prim_tty.isatty(:stdin) == true,
               :prim_tty.isatty(:stdout) == true
             )

    assert is_reference(Keyword.fetch!(opts, :held))
  end

  # The child's test-only close deadline (`close_deadline_ms:`).
  @child_deadline_ms 1_000

  describe "the startup hold in a real VM" do
    @describetag timeout: 60_000

    # The child runs the real `Serve.foreground/1`: real traps, a 1,000 ms
    # test-only close deadline, a storage gated on a stdin line, and a close
    # that blocks for ever in `stop_runs`. Its only way out after a TERM is
    # the watchdog's deadline (143).
    defp serve_script(socket, gated?) do
      """
      alias SwarmCodeCLI.Release.Serve
      # `-pa` loads no application: the serve's manifest names the daemon
      # application's version, as in a release.
      :ok = Application.load(:swarm_code_daemon)

      storage = fn _boot, _log, fun ->
        IO.puts("opening")
        if #{gated?}, do: IO.gets("")
        {:ok, fun.(:launcher)}
      end

      code =
        Serve.foreground(
          storage: storage,
          socket_path: #{inspect(socket)},
          storage_pids: [],
          stack: [env: %{}],
          close_deadline_ms: #{@child_deadline_ms},
          on_stack: fn _stack -> IO.puts("up") end,
          stop_runs: fn ->
            IO.puts("closing")
            receive do: (:ncode_test_never -> :ok)
          end
        )

      IO.puts("returned \#{code}")
      System.halt(code)
      """
    end

    defp start_serve_vm(c, gated?) do
      elixir = System.find_executable("elixir") || flunk("elixir executable is unavailable")
      home = Path.join(Path.dirname(c.socket), "home")
      File.mkdir_p!(home)

      ChildVM.start(
        elixir,
        ChildVM.code_path() ++ ["-e", serve_script(c.socket, gated?)],
        [{"HOME", home}]
      )
    end

    defp child_output(child, text), do: ChildVM.output_until(child, text, 30_000)
    defp child_exit(child), do: ChildVM.exit_status(child, 20_000)

    defp term!(child), do: {_, 0} = System.cmd("/bin/kill", ["-TERM", "#{child.os_pid}"])

    test "a TERM while the storage opens is held; the deadline starts once it is open", c do
      child = start_serve_vm(c, true)
      port = child.port
      child_output(child, "opening")
      term!(child)

      # Held: with a 1,000 ms deadline an unheld watchdog would have halted.
      receive do
        {^port, {:exit_status, status}} -> flunk("the held serve ended with #{status}")
      after
        2_000 -> :ok
      end

      true = Port.command(port, "go\n")
      assert {143, output} = child_exit(child)
      assert output =~ "closing"
      refute output =~ "returned"
    end

    # GB1a-B01: the child's stdin and stdout are pipes (nohup, cron,
    # systemd), so SIGHUP stays ignored: the serve outlives twice its close
    # deadline, then a TERM ends it with 143.
    test "a HUP does not end a serve whose stdin and stdout are not terminals", c do
      child = start_serve_vm(c, false)
      port = child.port
      child_output(child, "up")
      {_, 0} = System.cmd("/bin/kill", ["-HUP", "#{child.os_pid}"])

      receive do
        {^port, {:exit_status, status}} -> flunk("the serve ended on SIGHUP with #{status}")
      after
        2 * @child_deadline_ms -> :ok
      end

      term!(child)
      assert {143, output} = child_exit(child)
      assert output =~ "closing"
    end

    test "a first TERM once the serve is up gets its deadline at once", c do
      child = start_serve_vm(c, false)
      child_output(child, "up")
      term!(child)
      assert {143, output} = child_exit(child)
      assert output =~ "closing"
      refute output =~ "returned"
    end
  end
end
