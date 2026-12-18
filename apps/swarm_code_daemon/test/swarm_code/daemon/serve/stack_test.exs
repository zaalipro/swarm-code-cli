defmodule SwarmCode.Daemon.Serve.StackTest do
  @moduledoc """
  pass 89a: the serve tree end to end on the fixture database. The lobby
  opens a real session (`SessionSelection` + `SessionConfiguration` +
  `PersistedBackend`), the session's own connection talks to its backend,
  one conversation has one backend, and a run outlives every client.
  """
  use ExUnit.Case, async: false
  @moduletag :capture_log
  @moduletag timeout: 180_000

  import Bitwise
  import ExUnit.CaptureLog

  import SwarmCode.Test.C020Backend,
    only: [setup_world: 1, provider!: 3, eventually: 1]

  alias SwarmCode.Daemon.Serve.{Claim, Manifest, Sessions, Stack}
  alias SwarmCode.Daemon.Service
  alias SwarmCode.Daemon.Service.{LiveRuns, PersistedBackend}
  alias SwarmCode.Domain.{Conversations, Engine, Projects}
  alias SwarmCode.Protocol.{Envelope, Frame, Message, Scope, ServiceHandshake, ServiceRequest}
  alias SwarmCode.Test.{ServeStackOwner, SocketKeeper}

  @global %Scope{kind: :global, id: nil, generation: 0}
  # A frame's body is 1..1_048_576 bytes (`SwarmCode.Protocol.Frame`).
  @max_frame 1_048_576
  @hello_ms 10_000
  # Long enough for a client's connect and hello after its open (B11).
  @grace_ms 1_000

  setup do
    # Random, not VM-local (B13, F7): a folder a killed run left behind (the
    # world's database and project, the socket folder) must not be reused by
    # the next run's. Short, for the socket path limit.
    {:ok, _} = Application.ensure_all_started(:crypto)
    suffix = "#{:os.getpid()}-#{Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)}"
    world = setup_world("serve-stack-#{suffix}")
    # GA5-T1: stopped before the fixture Repo (reverse start order), so the
    # test's runs end while their Repo is up; an on_exit would run after it.
    start_supervised!(SwarmCode.Test.RunReaper)
    # T5-F16: before any stack, so the test's client sockets close after it.
    SocketKeeper.start!()
    # `SessionSelection.open/2` matches the project by its real path, and
    # `System.tmp_dir!()` is a symlink on macOS (`/var` → `/private/var`).
    {:ok, real} = SwarmCode.Domain.Tools.Path.real_path(world.root)
    {:ok, project} = Projects.update(world.project, %{root_path: real})
    world = %{world | root: real, project: project}
    {:ok, conversation} = Conversations.create(world.project.id)

    dir = Path.join("/tmp", "p89s-#{suffix}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{world: world, conversation: conversation, dir: dir, socket: Path.join(dir, "daemon.sock")}
  end

  # B10: the stack's owner is a process of the test supervisor, started after
  # the fixture Repo, so the stack is stopped (and joined) before the Repo.
  defp start_stack(c, extra \\ []) do
    test = self()
    opts = [socket_path: c.socket, version: "1.0.0", env: %{}] ++ extra

    start_supervised!(
      Supervisor.child_spec({Task, fn -> ServeStackOwner.own(test, opts) end},
        id: :stack_owner,
        shutdown: Stack.stop_budget_ms() + 1_000
      )
    )

    assert_receive {:stack, {:ok, stack, info}}, 10_000
    {stack, info}
  end

  defp start_result(opts) do
    case Stack.start(opts) do
      {:error, reason} ->
        {:error, reason}

      {:ok, stack, _info} ->
        Stack.stop(stack)
        :unexpected_start

      _ ->
        :unexpected
    end
  end

  # Round 14: a fixed, public test value for the manifests the round 14
  # tests write or have a stack publish, so no failing assertion or captured
  # log of theirs can show a real nonce.
  @test_nonce Base.url_encode64(:binary.copy("p89a-r14", 4), padding: false)

  # Round 12: a verified leftover of this protocol (all six fields, a pid
  # that is not this VM's), as a serve's hard exit leaves it.
  defp leftover!(c, nonce \\ Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)) do
    manifest = Manifest.path(c.socket)

    :ok =
      Manifest.write(manifest, %{
        version: "0.9.9",
        body_version: Manifest.body_version(),
        source_epoch: Ecto.UUID.generate(),
        nonce: nonce,
        pid: 4242,
        started_at: "2026-01-01T00:00:00Z"
      })

    manifest
  end

  # A retirement predicate that is the real one and tells the test what it
  # answered (B11: the barrier that the table saw every client leave).
  defp watched(test) do
    fn backend ->
      retirable = PersistedBackend.retirable?(backend, 5_000)
      send(test, {:retirable, backend, retirable})
      retirable
    end
  end

  defp child(stack, id) do
    %{supervisor: supervisor} = :sys.get_state(stack)
    {^id, pid, _type, _modules} = List.keyfind(Supervisor.which_children(supervisor), id, 0)
    pid
  end

  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms
  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # One frame, its length checked before its body is read (B14).
  defp next(socket, deadline, operation \\ nil) do
    with {:ok, <<length::32>>} <- :gen_tcp.recv(socket, 4, left(deadline)),
         :ok <- frame_length(length),
         {:ok, bytes} <- :gen_tcp.recv(socket, length, left(deadline)) do
      case Envelope.decode(bytes) do
        {:ok, %Message{body: %{"value" => %{"nonce" => _}}}} when operation != :session_open ->
          flunk("unexpected session reply")

        {:ok, message} ->
          {:ok, %{message | nonce: nil}}

        error ->
          error
      end
    end
  end

  defp frame_length(length) when length in 1..@max_frame, do: :ok
  defp frame_length(length), do: {:error, {:frame_length, length}}

  # T5-F16: the socket is the keeper's, so it closes after the stack.
  defp connect(path) do
    with {:ok, socket} <-
           :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :raw], 1000),
         do: {:ok, SocketKeeper.keep(socket)}
  end

  defp hello_frame(nonce) do
    Frame.encode!(%Message{
      version: 1,
      type: :hello,
      request_id: Ecto.UUID.generate(),
      nonce: nonce,
      scope: nil,
      sequence: nil,
      occurred_at: nil,
      body: ServiceHandshake.hello()
    })
  end

  defp hello!(path, nonce, epoch) do
    {:ok, socket} = connect(path)
    :ok = :gen_tcp.send(socket, hello_frame(nonce))
    assert {:ok, %Message{type: :hello_ok, body: body}} = next(socket, deadline(@hello_ms))
    assert {:ok, %{source_epoch: ^epoch}} = ServiceHandshake.decode_hello_ok(body)
    socket
  end

  defp call(socket, nonce, operation, params, scope \\ @global, timeout \\ 60_000) do
    {:ok, body} =
      ServiceRequest.encode(
        %ServiceRequest{operation: operation, params: params, timeout_ms: timeout},
        scope
      )

    :ok =
      :gen_tcp.send(
        socket,
        Frame.encode!(%Message{
          version: 1,
          type: :request,
          request_id: Ecto.UUID.generate(),
          nonce: nonce,
          scope: scope,
          sequence: nil,
          occurred_at: nil,
          body: body
        })
      )

    # The answer is due by the request's own deadline; a little more for
    # the transport.
    next(socket, deadline(timeout + 5_000), operation)
  end

  defp open!(c, info, conversation, extra \\ %{}) do
    lobby = hello!(c.socket, info.nonce, info.source_epoch)

    params =
      Map.merge(
        %{
          "project_root" => c.world.root,
          "conversation" => conversation,
          "approval_mode" => nil,
          "extra_read_roots" => [],
          "interactive" => false,
          "effort" => nil
        },
        extra
      )

    case call(lobby, info.nonce, :session_open, params) do
      {:ok, %Message{type: :response, body: %{"value" => value}}} -> {lobby, value}
      _ -> flunk("expected a session.open response")
    end
  end

  # The backend holding a conversation, looked up without being admitted as
  # one of its clients (B1: `Sessions.admit/2` belongs to the connections).
  defp holder!(conversation_id) do
    backend = Claim.holder(conversation_id)
    assert is_pid(backend)
    backend
  end

  defp list_params, do: %{"cursor" => nil, "page_size" => 50, "byte_limit" => 262_144}

  test "start writes a private manifest and clears a stale socket; stop removes both", c do
    # A socket file left behind by a hard exit.
    {:ok, stale} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
    :gen_tcp.close(stale)
    assert File.exists?(c.socket)

    {:ok, stack, info} = Stack.start(socket_path: c.socket, version: "1.0.0", env: %{})
    manifest = Path.join(Path.dirname(c.socket), "daemon.json")
    assert info.manifest == manifest
    assert info.socket == c.socket
    assert band(File.stat!(manifest).mode, 0o777) == 0o600
    json = manifest |> File.read!() |> Jason.decode!()
    assert Enum.sort(Map.keys(json)) == ~w(body_version nonce pid source_epoch started_at version)
    same? = json["nonce"] == info.nonce
    assert same?, "unexpected manifest nonce"
    assert json["source_epoch"] == info.source_epoch
    assert json["body_version"] == Manifest.body_version()
    assert json["pid"] == String.to_integer(System.pid())
    assert json["version"] == "1.0.0"

    assert :ok = Stack.stop(stack)
    refute File.exists?(manifest)
    refute File.exists?(c.socket)
    assert :ok = Stack.stop(stack)
  end

  test "a path that is not a socket is refused and left alone", c do
    File.write!(c.socket, "not a socket")
    assert {:error, :socket_path_taken} = start_result(socket_path: c.socket, version: "1.0.0")
    assert File.read!(c.socket) == "not a socket"
  end

  test "a socket path longer than the Service takes is refused before the cleanup", c do
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    deep = Path.join(c.dir, String.duplicate("d", 60))
    File.mkdir!(deep)
    File.chmod!(deep, 0o700)
    # One byte over: `deep`, a slash and the rest.
    over = Service.socket_path_max_bytes() + 1
    long = Path.join(deep, String.duplicate("s", over - byte_size(deep) - 1))
    assert byte_size(long) == over
    # F3: a manifest beside it is not removed for a start the Service would
    # refuse anyway.
    File.write!(Manifest.path(long), "keep")

    log =
      capture_log(fn ->
        assert {:error, :serve_unavailable} =
                 start_result(socket_path: long, version: "1.0.0", env: %{}, nonce: nonce)
      end)

    found? = log =~ "ncode serve could not start (stage: options)"
    assert found?, "unexpected serve log content"
    found? = log =~ nonce
    refute found?, "unexpected serve log content"
    unchanged? = File.read!(Manifest.path(long)) == "keep"
    assert unchanged?, "unexpected manifest replacement"

    # A stale socket at the limit can be cleaned without writing outside its runtime folder.
    File.rm!(Manifest.path(long))
    longest = binary_part(long, 0, Service.socket_path_max_bytes())
    _ = stale_socket!(%{socket: longest})
    File.chmod!(c.dir, 0o500)

    try do
      assert {:ok, stack, _info} = Stack.start(socket_path: longest, version: "1.0.0", env: %{})
      assert File.exists?(longest)
      assert :ok = Stack.stop(stack)
      assert File.ls!(deep) == []
    after
      File.chmod!(c.dir, 0o700)
    end
  end

  test "a socket named like the manifest in another letter case is refused untouched", c do
    # F4: on a case-insensitive volume (the macOS default) `DAEMON.JSON` and
    # `daemon.json` are one entry, so the manifest would replace the socket.
    for name <- ["DAEMON.JSON", "Daemon.json"] do
      log =
        capture_log(fn ->
          assert {:error, :serve_unavailable} =
                   start_result(socket_path: Path.join(c.dir, name), version: "1.0.0", env: %{})
        end)

      found? = log =~ "ncode serve could not start (stage: options)"
      assert found?, "unexpected serve log content"
      assert File.ls!(c.dir) == []
    end
  end

  test "a start that fails in a later stage logs that stage, never the nonce", c do
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    log =
      capture_log(fn ->
        # The sessions table takes only a map for `env:`.
        assert {:error, :serve_unavailable} =
                 start_result(socket_path: c.socket, version: "1.0.0", env: :bad, nonce: nonce)
      end)

    found? = log =~ "ncode serve could not start (stage: sessions)"
    assert found?, "unexpected serve log content"
    found? = log =~ nonce
    refute found?, "unexpected serve log content"
    refute File.exists?(Manifest.path(c.socket))
    refute File.exists?(c.socket)
  end

  # B0/C26: the nonce is in the Sessions and Service child specs. The Stack
  # adds its children with `Supervisor.start_child/2`, whose failure the
  # supervisor answers without a report (the test above). A child that dies
  # once started is reported by the one_for_all supervisor with its spec, in
  # a report of domain [:otp, :sasl], which Elixir's translator filter drops
  # while `handle_sasl_reports` is off (the next test). With SASL reports on,
  # this test fails: the report's start call holds the nonce.
  test "B0/C26: a serve child that dies leaves no nonce in the log", c do
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    {:ok, stack, _info} =
      Stack.start(socket_path: c.socket, version: "1.0.0", env: %{}, nonce: nonce)

    ref = Process.monitor(stack)
    sessions = child(stack, :sessions)

    log =
      capture_log(fn ->
        Process.exit(sessions, :kill)
        assert_receive {:DOWN, ^ref, :process, ^stack, {:shutdown, :serve_failed}}, 10_000
      end)

    found? = log =~ "ncode serve: a part of the serve ended; the serve closes"
    assert found?, "unexpected serve log content"
    found? = log =~ nonce
    refute found?, "the log holds the serve's nonce"
    refute File.exists?(Manifest.path(c.socket))
  end

  # B0/C26: the drop the test above relies on, read from the running logger
  # and from this repository's config files for the test VM and the release
  # (prod), never assumed from a default.
  test "B0/C26: OTP's SASL reports, which name a child's spec, are dropped" do
    %{filters: filters} = :logger.get_primary_config()
    {_fun, translator} = Keyword.fetch!(filters, :logger_translator)
    dropped? = Map.fetch(translator, :sasl) == {:ok, false}
    assert dropped?, "the logger keeps OTP's SASL reports"

    root = Path.expand("../../../../../..", __DIR__)

    for file <- ["config.exs", "runtime.exs"], env <- [:test, :prod] do
      path = Path.join([root, "config", file])
      assert File.regular?(path)
      config = Config.Reader.read!(path, env: env, target: :host)
      turned_on? = get_in(config, [:logger, :handle_sasl_reports]) not in [nil, false]
      refute turned_on?, "#{file} (#{env}) turns SASL reports on"
    end
  end

  test "max_sessions outside 1..504, or not an integer, is refused before anything is touched",
       c do
    {:ok, stale} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
    :gen_tcp.close(stale)
    manifest = Manifest.path(c.socket)
    File.write!(manifest, "stale")

    for max <- [0, -1, 505, nil, "3", 1.5] do
      log =
        capture_log(fn ->
          assert {:error, :serve_unavailable} =
                   start_result(
                     socket_path: c.socket,
                     version: "1.0.0",
                     env: %{},
                     max_sessions: max
                   )
        end)

      found? = log =~ "ncode serve could not start (stage: options)"
      assert found?, "unexpected serve log content"
      assert File.exists?(c.socket)
      unchanged? = File.read!(manifest) == "stale"
      assert unchanged?, "unexpected manifest replacement"
    end

    assert Sessions.max_connections(504) == 1_024
  end

  test "max_sessions 504 starts; max_sessions 1 bounds the listener", c do
    {:ok, stack, _info} =
      Stack.start(socket_path: c.socket, version: "1.0.0", env: %{}, max_sessions: 504)

    assert :ok = Stack.stop(stack)

    {_stack, info} = start_stack(c, max_sessions: 1)
    bound = Sessions.max_connections(1)
    _held = for _ <- 1..bound, do: hello!(c.socket, info.nonce, info.source_epoch)

    # One more is closed at once, never greeted.
    {:ok, extra} = connect(c.socket)
    _ = :gen_tcp.send(extra, hello_frame(info.nonce))
    assert {:error, reason} = next(extra, deadline(@hello_ms))
    assert reason in [:closed, :econnreset]
  end

  test "a socket folder that is not private is refused before anything in it is touched", c do
    open = Path.join(c.dir, "open")
    File.mkdir!(open)
    File.chmod!(open, 0o755)
    socket = Path.join(open, "daemon.sock")
    {:ok, stale} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, socket}}])
    :gen_tcp.close(stale)
    File.write!(Manifest.path(socket), "stale")

    log =
      capture_log(fn ->
        assert {:error, :serve_unavailable} =
                 start_result(socket_path: socket, version: "1.0.0", env: %{})
      end)

    found? = log =~ "ncode serve could not start (stage: options)"
    assert found?, "unexpected serve log content"
    assert File.exists?(socket)
    unchanged? = File.read!(Manifest.path(socket)) == "stale"
    assert unchanged?, "unexpected manifest replacement"
  end

  test "a relative socket path, or the manifest's own path, is refused untouched", c do
    same = Path.join(c.dir, "daemon.json")
    File.write!(same, "keep")

    log =
      capture_log(fn ->
        assert {:error, :serve_unavailable} =
                 start_result(socket_path: same, version: "1.0.0", env: %{})

        assert {:error, :serve_unavailable} =
                 start_result(socket_path: "daemon.sock", version: "1.0.0", env: %{})
      end)

    found? = log =~ "ncode serve could not start (stage: options)"
    assert found?, "unexpected serve log content"
    unchanged? = File.read!(same) == "keep"
    assert unchanged?, "unexpected manifest replacement"
  end

  # Round 12: the stale manifest is a verified one of this protocol (a folder
  # in its place, used here before, is now one the start cannot verify and
  # leaves alone: the round 12 test below). Its folder refuses the removal
  # from right after the cleanup's read.
  test "a stale manifest that cannot be removed fails the start and leaves the socket", c do
    {:ok, stale} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
    :gen_tcp.close(stale)
    manifest = leftover!(c)
    before = File.read!(manifest)
    on_exit(fn -> File.chmod(c.dir, 0o700) end)

    seam = fn
      :cleanup_read -> File.chmod!(c.dir, 0o500)
      _step -> :ok
    end

    log =
      capture_log(fn ->
        assert {:error, :serve_unavailable} =
                 start_result(socket_path: c.socket, version: "1.0.0", env: %{}, seam: seam)
      end)

    File.chmod!(c.dir, 0o700)
    found? = log =~ "ncode serve could not start (stage: cleanup)"
    assert found?, "unexpected serve log content"
    assert File.exists?(c.socket)
    unchanged? = File.read!(manifest) == before
    assert unchanged?, "unexpected manifest change"
    assert Enum.sort(File.ls!(c.dir)) == ["daemon.json", "daemon.sock"]
  end

  @tag :linux_cleanup
  test "a listener without a manifest is in use even if the directory becomes read-only", c do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
    before = File.lstat!(c.socket)

    try do
      for mode <- [0o700, 0o500] do
        seam = fn
          :cleanup_read -> File.chmod!(c.dir, mode)
          _ -> :ok
        end

        assert {:error, :socket_in_use} =
                 start_result(socket_path: c.socket, version: "1.0.0", env: %{}, seam: seam)

        assert File.ls!(c.dir) == ["daemon.sock"]
        assert File.lstat!(c.socket).inode == before.inode
        assert {:ok, probe} = connect(c.socket)
        :gen_tcp.close(probe)
      end
    after
      File.chmod!(c.dir, 0o700)
      :gen_tcp.close(listener)
    end
  end

  @tag :linux_cleanup
  test "a socket pin that cannot be removed is returned by name alongside the untouched socket",
       c do
    stale = stale_socket!(c)

    seam = fn
      :socket_dialed -> File.chmod!(c.dir, 0o500)
      _ -> :ok
    end

    log =
      try do
        capture_log(fn ->
          result = start_result(socket_path: c.socket, version: "1.0.0", env: %{}, seam: seam)
          send(self(), {:start, result})
        end)
      after
        File.chmod!(c.dir, 0o700)
      end

    assert_received {:start, {:error, {:serve_unavailable, pin}}}
    assert log =~ "it was left at #{pin}"
    assert Path.dirname(pin) == c.dir
    assert File.lstat!(pin).inode == stale.inode
    assert File.lstat!(c.socket).inode == stale.inode
    File.rm!(pin)
    assert File.ls!(c.dir) == ["daemon.sock"]
  end

  # pass 89a updates lane round 11 (C14/D26): the caller's lease excludes a
  # holder of the same data, not a serve of another protocol, or anything
  # else, using only this runtime folder. Another body version's manifest is
  # never removed (with a socket that answers, or with none), and a socket
  # something accepts on is never taken over; both are left as they were.
  # A leftover of this protocol (a manifest, a socket nobody accepts on) is
  # still removed.
  @tag :r11
  test "another body version's manifest and a socket that answers are refused and left alone",
       c do
    manifest = Manifest.path(c.socket)

    foreign =
      Jason.encode!(%{"body_version" => Manifest.body_version() + 1, "version" => "9.0.0"})

    File.write!(manifest, foreign)
    File.chmod!(manifest, 0o600)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])

    for _socket <- [:answers, :none] do
      log =
        capture_log(fn ->
          assert {:error, :foreign_manifest} =
                   start_result(socket_path: c.socket, version: "1.0.0", env: %{})
        end)

      found? = log =~ "ncode serve could not start (stage: foreign manifest)"
      assert found?, "unexpected serve log content"
      unchanged? = File.read!(manifest) == foreign
      assert unchanged?, "unexpected manifest replacement"

      if File.exists?(c.socket) do
        assert {:ok, probe} = connect(c.socket)
        :gen_tcp.close(probe)
        :gen_tcp.close(listener)
        File.rm!(c.socket)
      end
    end

    # this protocol's manifest beside a socket something accepts on. Round
    # 12: a verified one (all six fields): a body of this version with other
    # fields, used here before, is one the start cannot verify and leaves
    # alone whatever the socket (the round 12 test below), so it would no
    # longer reach the socket's check or this control's removal.
    File.rm!(manifest)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
    stale = File.read!(leftover!(c))

    log =
      capture_log(fn ->
        assert {:error, :socket_in_use} =
                 start_result(socket_path: c.socket, version: "1.0.0", env: %{})
      end)

    found? = log =~ "ncode serve could not start (stage: socket in use)"
    assert found?, "unexpected serve log content"
    assert File.read!(manifest) == stale
    assert {:ok, probe} = connect(c.socket)
    :gen_tcp.close(probe)

    # the control: nobody accepts on it any more, so both are leftovers
    :gen_tcp.close(listener)
    {:ok, stack, info} = Stack.start(socket_path: c.socket, version: "1.0.0", env: %{})
    assert {:ok, %{pid: pid}} = Manifest.read(info.manifest)
    assert pid == String.to_integer(System.pid())
    assert :ok = Stack.stop(stack)
  end

  # Round 12 (C14/D26): a manifest the start cannot verify as a leftover of
  # its own protocol is never removed, whether a stale socket is beside it or
  # none: a foreign body or this protocol's fields at mode 0400, contents
  # that are no manifest, this body version with other fields, a folder. The
  # start is refused (`:manifest_unverified`), and the entry and the socket
  # stay as they were. The verified leftover is the control (above, and the
  # last case here).
  @tag :r12
  test "a manifest the start cannot verify is left as it was, beside a stale socket or none", c do
    manifest = Manifest.path(c.socket)

    write = fn body, mode ->
      fn ->
        File.write!(manifest, body)
        File.chmod!(manifest, mode)
      end
    end

    this_protocol = fn mode ->
      fn ->
        _ = leftover!(c)
        File.chmod!(manifest, mode)
      end
    end

    cases = [
      {"a foreign body, mode 0400", write.(~s({"owner":"another program"}), 0o400)},
      {"this protocol's fields, mode 0400", this_protocol.(0o400)},
      {"no manifest inside", write.("not json", 0o600)},
      {"this body version, other fields",
       write.(Jason.encode!(%{"body_version" => Manifest.body_version(), "pid" => 4242}), 0o600)},
      {"a folder", fn -> File.mkdir!(manifest) end}
    ]

    for {name, make} <- cases, socket? <- [true, false] do
      make.()
      before = File.lstat!(manifest)
      contents = if before.type == :regular, do: File.read!(manifest)

      if socket? do
        {:ok, stale} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
        :gen_tcp.close(stale)
      end

      log =
        capture_log(fn ->
          assert start_result(socket_path: c.socket, version: "1.0.0", env: %{}) ==
                   {:error, :manifest_unverified},
                 name
        end)

      found? = log =~ "ncode serve could not start (stage: unverified manifest)"
      assert found?, "unexpected serve log content (#{name})"
      after_start = File.lstat!(manifest)

      assert {after_start.inode, after_start.mode, after_start.type} ==
               {before.inode, before.mode, before.type},
             name

      if contents, do: assert(File.read!(manifest) == contents, name)
      assert File.exists?(c.socket) == socket?, name

      _ = File.rm(c.socket)
      File.chmod!(manifest, 0o700)
      File.rm_rf!(manifest)
    end

    # the control: the same start with a verified leftover and a stale socket
    {:ok, stale} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
    :gen_tcp.close(stale)
    _ = leftover!(c)
    {:ok, stack, info} = Stack.start(socket_path: c.socket, version: "1.0.0", env: %{})
    assert {:ok, %{pid: pid}} = Manifest.read(info.manifest)
    assert pid == String.to_integer(System.pid())
    assert :ok = Stack.stop(stack)
  end

  # Round 12 (C14/D26): an entry that changes after the cleanup looked is
  # never removed or replaced, made so deterministically by the stack's test
  # seam: a verified leftover replaced right after the read, a manifest that
  # was absent at the read and appears right after it, one that appears
  # right before the publication, and a stale socket replaced by a live one
  # right after its dial. Each start is refused, the replacement stays where
  # it is, and nothing is left under a name the cleanup moved it to.
  @tag :r12
  test "an entry replaced or published after the cleanup looked is never removed or replaced",
       c do
    manifest = Manifest.path(c.socket)
    foreign = ~s({"another":"program"})

    replace = fn ->
      temp = Path.join(c.dir, "foreign.tmp")
      File.write!(temp, foreign)
      File.chmod!(temp, 0o600)
      File.rename!(temp, manifest)
    end

    refused = fn seam, reason, stage ->
      log =
        capture_log(fn ->
          assert {:error, ^reason} =
                   start_result(socket_path: c.socket, version: "1.0.0", env: %{}, seam: seam)
        end)

      found? = log =~ "ncode serve could not start (stage: #{stage})"
      assert found?, "unexpected serve log content"
    end

    # a verified leftover, replaced right after the read
    _ = leftover!(c)

    refused.(
      fn
        :cleanup_read -> replace.()
        _step -> :ok
      end,
      :manifest_unverified,
      "unverified manifest"
    )

    assert File.read!(manifest) == foreign
    assert File.ls!(c.dir) == ["daemon.json"]
    File.rm!(manifest)

    # absent at the read, there right after it
    refused.(
      fn
        :cleanup_read -> replace.()
        _step -> :ok
      end,
      :manifest_unverified,
      "unverified manifest"
    )

    assert File.read!(manifest) == foreign
    File.rm!(manifest)

    # there right before the publication
    refused.(
      fn
        :publish -> replace.()
        _step -> :ok
      end,
      :manifest_unverified,
      "unverified manifest"
    )

    assert File.read!(manifest) == foreign
    File.rm!(manifest)
    _ = File.rm(c.socket)

    # a stale socket replaced by a live one right after its dial; the live
    # one's owner is a process of this test, so it outlives the start
    test = self()

    binder =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:bind, from} ->
               {:ok, listener} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
               send(from, {:bound, File.lstat!(c.socket).inode})

               receive do
                 :done -> :gen_tcp.close(listener)
               end
           end
         end}
      )

    {:ok, stale} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
    :gen_tcp.close(stale)

    refused.(
      fn
        :socket_dialed ->
          File.rm!(c.socket)
          send(binder, {:bind, self()})

          receive do
            {:bound, inode} -> send(test, {:live_inode, inode})
          end

        _step ->
          :ok
      end,
      :socket_in_use,
      "socket in use"
    )

    assert_received {:live_inode, inode}
    assert File.lstat!(c.socket).inode == inode
    assert {:ok, probe} = connect(c.socket)
    :gen_tcp.close(probe)
    assert File.ls!(c.dir) == ["daemon.sock"]
    send(binder, :done)
  end

  defp asides(dir), do: dir |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".removing"))

  # Round 13 (review item 4): what the cleanup moved aside and could not put
  # back (something is at the path again) stays under its hidden name, which
  # `start/1` answers and the log names, never its contents; nothing at the
  # path is replaced. For the manifest and for the socket.
  @tag :r13
  test "a replacement the cleanup cannot put back stays aside, and its name is answered and logged",
       c do
    manifest = Manifest.path(c.socket)
    replacement = ~s({"another":"program"})

    # the manifest: a verified leftover replaced right after the read, then
    # a third entry at the path before the replacement goes back
    _ = leftover!(c)

    seam = fn
      :cleanup_read ->
        temp = Path.join(c.dir, "foreign.tmp")
        File.write!(temp, replacement)
        File.chmod!(temp, 0o600)
        File.rename!(temp, manifest)

      :put_back ->
        File.write!(manifest, "a third entry")

      _step ->
        :ok
    end

    log =
      capture_log(fn ->
        send(
          self(),
          {:result, start_result(socket_path: c.socket, version: "1.0.0", env: %{}, seam: seam)}
        )
      end)

    assert_received {:result, {:error, {:manifest_unverified, aside}}}
    assert [Path.basename(aside)] == asides(c.dir)
    assert Path.dirname(aside) == c.dir
    assert File.read!(aside) == replacement
    assert File.read!(manifest) == "a third entry"
    assert log =~ "ncode serve could not start (stage: unverified manifest)"
    assert log =~ "it was left at #{aside}"
    refute log =~ "another"
    File.rm!(aside)
    File.rm!(manifest)

    # the socket: a stale one replaced by a live one right after its dial,
    # then a third entry at the path; the live one keeps listening, aside
    test = self()

    binder =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:bind, from} ->
               {:ok, listener} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
               send(from, {:bound, File.lstat!(c.socket).inode})

               receive do
                 :done -> :gen_tcp.close(listener)
               end
           end
         end}
      )

    {:ok, stale} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
    :gen_tcp.close(stale)

    seam = fn
      :socket_dialed ->
        File.rm!(c.socket)
        send(binder, {:bind, self()})

        receive do
          {:bound, inode} -> send(test, {:live_inode, inode})
        end

      :put_back ->
        File.write!(c.socket, "a third entry")

      _step ->
        :ok
    end

    log =
      capture_log(fn ->
        send(
          self(),
          {:result, start_result(socket_path: c.socket, version: "1.0.0", env: %{}, seam: seam)}
        )
      end)

    assert_received {:result, {:error, {:socket_in_use, aside}}}
    assert_received {:live_inode, inode}
    assert File.lstat!(aside).inode == inode
    assert File.read!(c.socket) == "a third entry"
    assert [Path.basename(aside)] == asides(c.dir)
    assert log =~ "ncode serve could not start (stage: socket in use)"
    assert log =~ "it was left at #{aside}"
    send(binder, :done)
  end

  # Round 13 (review item 4): this serve's own manifest, moved aside by its
  # removal and not removable there, is named in the log (never its nonce),
  # stays pending (never reported done) and is removed from that very name
  # at the next try.
  @tag :r13
  test "its own manifest left aside is named, stays pending, and goes at the next try", c do
    once = start_supervised!(Supervisor.child_spec({Agent, fn -> false end}, id: make_ref()))
    dir = c.dir

    seam = fn
      :remove ->
        unless Agent.get_and_update(once, &{&1, true}), do: File.chmod!(dir, 0o500)

      _step ->
        :ok
    end

    {:ok, stack, info} =
      Stack.start(socket_path: c.socket, version: "1.0.0", env: %{}, seam: seam)

    log = capture_log(fn -> send(self(), {:accepting, Stack.stop_accepting(stack)}) end)
    File.chmod!(dir, 0o700)
    assert_received {:accepting, {:error, :timeout}}
    assert [name] = asides(dir)
    aside = Path.join(dir, name)

    assert log =~
             "ncode serve: its manifest could not be removed (eacces); it was left at #{aside}"

    refute log =~ info.nonce
    refute File.exists?(info.manifest)
    assert {:ok, %{nonce: nonce}} = Manifest.read(aside)
    assert nonce == info.nonce

    assert :ok = Stack.stop(stack)
    assert asides(dir) == []
    refute File.exists?(info.manifest)
  end

  # A socket nobody accepts on, as a serve's hard exit leaves it.
  defp stale_socket!(c) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, c.socket}}])
    :gen_tcp.close(listener)
    File.lstat!(c.socket)
  end

  # Round 14 (updates judge item 1a): a leftover the start-time cleanup
  # moved aside and could not remove there (the folder is read-only right
  # then) stays under that hidden name: `start/1` answers
  # `{:serve_unavailable, aside}` (the CLI's exit 1) and the log names it,
  # never its contents. The manifest alone, the manifest beside a stale
  # socket (its failed removal leaves the socket as it was), and a stale
  # socket alone.
  @tag :r14
  test "a leftover the start cannot remove stays aside, and its name is answered and logged",
       c do
    dir = c.dir
    on_exit(fn -> _ = File.chmod(dir, 0o700) end)
    manifest = Manifest.path(c.socket)

    for kind <- [:manifest, :manifest_and_socket, :socket] do
      bytes =
        if kind != :socket do
          _ = leftover!(c, @test_nonce)
          File.read!(manifest)
        end

      stale = if kind != :manifest, do: stale_socket!(c)

      once =
        start_supervised!(Supervisor.child_spec({Agent, fn -> false end}, id: {:once, kind}))

      seam = fn
        :remove ->
          unless Agent.get_and_update(once, &{&1, true}), do: File.chmod!(dir, 0o500)

        _step ->
          :ok
      end

      log =
        try do
          capture_log(fn ->
            send(
              self(),
              {:result,
               start_result(socket_path: c.socket, version: "1.0.0", env: %{}, seam: seam)}
            )
          end)
        after
          File.chmod!(dir, 0o700)
        end

      leaked? = String.contains?(log, @test_nonce)
      refute leaked?, "the log names the leftover's nonce (#{kind})"
      assert_received {:result, {:error, {:serve_unavailable, aside}}}
      assert [Path.basename(aside)] == asides(dir), "#{kind}"
      assert Path.dirname(aside) == dir
      assert log =~ "ncode serve could not start (stage: cleanup)"

      assert log =~
               "ncode serve: a manifest or socket an earlier serve left could not be removed; it was left at #{aside}"

      case kind do
        :manifest ->
          kept? = File.read!(aside) == bytes
          assert kept?, "the aside does not hold the leftover manifest"
          refute File.exists?(manifest)
          refute File.exists?(c.socket)

        :manifest_and_socket ->
          kept? = File.read!(aside) == bytes
          assert kept?, "the aside does not hold the leftover manifest"
          refute File.exists?(manifest)
          now = File.lstat!(c.socket)
          assert {now.inode, now.type, now.mode} == {stale.inode, stale.type, stale.mode}

        :socket ->
          moved = File.lstat!(aside)
          assert {moved.inode, moved.type} == {stale.inode, stale.type}
          refute File.exists?(c.socket)
          refute File.exists?(manifest)
      end

      File.rm!(aside)
      _ = File.rm(c.socket)
      assert File.ls!(dir) == [], "unreported cleanup entries after #{kind}"
    end
  end

  @tag :linux_cleanup
  test "a retry preserves a different manifest under the same aside inode", c do
    seam = fn
      :remove -> File.chmod!(c.dir, 0o500)
      _ -> :ok
    end

    {:ok, stack, _} = Stack.start(socket_path: c.socket, version: "1.0.0", env: %{}, seam: seam)

    try do
      assert {:error, :timeout} = Stack.stop_accepting(stack)
      File.chmod!(c.dir, 0o700)
      [name] = asides(c.dir)
      aside = Path.join(c.dir, name)
      inode = File.lstat!(aside).inode
      File.write!(aside, "other contents")
      assert File.lstat!(aside).inode == inode
      assert :ok = Stack.stop(stack)
      assert File.read!(aside) == "other contents"
    after
      File.chmod!(c.dir, 0o700)
    end
  end

  # Round 14 (updates judge item 1b): its own manifest, left aside at the
  # close (as above), is replaced under that hidden name by another entry (a
  # new inode, made while the one left there still exists), and a third
  # entry is at that name before the replacement could go back: the next try
  # leaves the replacement under a new hidden name and says so in the log,
  # never its contents or the nonce; nothing of this serve's is left, so the
  # stop is done.
  @tag :r14
  test "a replacement of its own manifest left aside stays aside at the close, named in the log",
       c do
    dir = c.dir
    on_exit(fn -> _ = File.chmod(dir, 0o700) end)
    once = start_supervised!(Supervisor.child_spec({Agent, fn -> false end}, id: make_ref()))
    third = start_supervised!(Supervisor.child_spec({Agent, fn -> nil end}, id: make_ref()))
    replacement = ~s({"another":"program"})

    seam = fn
      :remove ->
        unless Agent.get_and_update(once, &{&1, true}), do: File.chmod!(dir, 0o500)

      :put_back ->
        case Agent.get(third, & &1) do
          nil -> :ok
          path -> File.write!(path, "a third entry")
        end

      _step ->
        :ok
    end

    {:ok, stack, info} =
      Stack.start(
        socket_path: c.socket,
        version: "1.0.0",
        env: %{},
        seam: seam,
        nonce: @test_nonce
      )

    log =
      try do
        capture_log(fn -> send(self(), {:accepting, Stack.stop_accepting(stack)}) end)
      after
        File.chmod!(dir, 0o700)
      end

    leaked? = String.contains?(log, @test_nonce)
    refute leaked?, "the first try's log names the nonce"
    assert_received {:accepting, {:error, :timeout}}
    assert [name] = asides(dir)
    aside = Path.join(dir, name)
    assert log =~ "it was left at #{aside}"

    # another entry under that hidden name: a new inode, made while the
    # manifest left there still exists, then renamed over it
    temp = Path.join(dir, "replacement.tmp")
    File.write!(temp, replacement)
    File.chmod!(temp, 0o600)
    assert File.lstat!(temp).inode != File.lstat!(aside).inode
    File.rename!(temp, aside)
    :ok = Agent.update(third, fn _ -> aside end)

    log = capture_log(fn -> send(self(), {:stopped, Stack.stop(stack)}) end)
    leaked? = String.contains?(log, @test_nonce) or String.contains?(log, "another")
    refute leaked?, "the close's log names the nonce or the replacement's contents"
    assert_received {:stopped, :ok}
    assert [name2] = asides(dir) -- [name]
    aside2 = Path.join(dir, name2)

    assert log =~
             "ncode serve: what replaced its manifest could not be put back; it was left at #{aside2}"

    assert File.read!(aside2) == replacement
    assert File.read!(aside) == "a third entry"
    refute File.exists?(info.manifest)
  end

  # Round 13 (review item 1): the manifest's `started_at` is a wall-clock
  # second at least two after the VM's own start second, so ps (whole
  # seconds) can show a genuine serve started before it. With the VM
  # started in the second the publication would fall in, the stack waits
  # out the rest; with the VM started long before, it publishes at once.
  @tag :r13
  test "the manifest is published at least two seconds after the VM's start second", c do
    vm_start = 2_000_000_000
    test = self()

    clock = fn wall_ms ->
      wall = start_supervised!(Supervisor.child_spec({Agent, fn -> wall_ms end}, id: make_ref()))

      %{
        vm_start_s: fn -> vm_start end,
        wall_ms: fn -> Agent.get(wall, & &1) end,
        wait: fn ms ->
          send(test, {:waited, ms})
          Agent.update(wall, &(&1 + ms))
        end
      }
    end

    published = fn wall_ms ->
      {:ok, stack, info} =
        Stack.start(socket_path: c.socket, version: "1.0.0", env: %{}, clock: clock.(wall_ms))

      {:ok, %{started_at: started_at}} = Manifest.read(info.manifest)
      assert :ok = Stack.stop(stack)
      {:ok, at, 0} = DateTime.from_iso8601(started_at)
      DateTime.to_unix(at)
    end

    waited = fn ->
      Stream.repeatedly(fn ->
        receive do
          {:waited, ms} -> ms
        after
          0 -> nil
        end
      end)
      |> Enum.take_while(& &1)
    end

    # the VM's own second, 300 ms in: 1,700 ms to the floor
    assert published.(vm_start * 1_000 + 300) == vm_start + 2
    assert waited.() == [1_700]

    # one second after it, 999 ms in: 1 ms
    assert published.((vm_start + 1) * 1_000 + 999) == vm_start + 2
    assert waited.() == [1]

    # at the floor, and long after: no wait
    assert published.((vm_start + 2) * 1_000) == vm_start + 2
    assert published.((vm_start + 60) * 1_000 + 500) == vm_start + 60
    assert waited.() == []

    # the real clocks: this VM started long before this test
    {:ok, stack, info} = Stack.start(socket_path: c.socket, version: "1.0.0", env: %{})
    {:ok, %{started_at: started_at}} = Manifest.read(info.manifest)
    assert :ok = Stack.stop(stack)
    {:ok, at, 0} = DateTime.from_iso8601(started_at)

    vm_started =
      System.convert_time_unit(
        System.os_time() - (System.monotonic_time() - :erlang.system_info(:start_time)),
        :native,
        :second
      )

    assert DateTime.to_unix(at) >= vm_started + 2
    assert DateTime.to_unix(at) <= System.os_time(:second)
  end

  # B8: every child, the task supervisor among them (the Service watches only
  # the sessions table), takes the tree down, with the owner's exact reason.
  for id <- [:tasks, :backends, :sessions, :service] do
    test "a child that ends (#{id}) takes the tree down; the owner removes its manifest and ends",
         c do
      {stack, info} = start_stack(c)
      ref = Process.monitor(stack)
      Process.exit(child(stack, unquote(id)), :kill)
      assert_receive {:DOWN, ^ref, :process, ^stack, {:shutdown, :serve_failed}}, 10_000
      refute File.exists?(info.manifest)
      assert eventually(fn -> not File.exists?(c.socket) end)
    end
  end

  test "the owner's caller ending stops the tree", c do
    test = self()

    caller =
      start_supervised!(
        {Task,
         fn ->
           {:ok, stack, info} = Stack.start(socket_path: c.socket, version: "1.0.0", env: %{})
           send(test, {:started, stack, info})
           receive(do: (:never -> :ok))
         end},
        id: :caller
      )

    assert_receive {:started, stack, info}, 10_000
    ref = Process.monitor(stack)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^stack, _}, 40_000
    refute File.exists?(info.manifest)
    refute File.exists?(c.socket)
  end

  test "another body version belongs to another serve even with the same nonce", c do
    {stack, info} = start_stack(c)

    other =
      info.manifest
      |> File.read!()
      |> Jason.decode!()
      |> Map.merge(%{"body_version" => Manifest.body_version() + 1, "host" => "local"})

    File.write!(info.manifest, Jason.encode!(other))
    File.chmod!(info.manifest, 0o600)

    log =
      capture_log(fn ->
        assert :ok = Stack.stop_accepting(stack)
        assert File.exists?(info.manifest)
        assert :ok = Stack.stop(stack)
      end)

    found? = log =~ "could not be removed"
    refute found?, "unexpected serve log content"
    expected? = match?({:error, {:other_version, _}}, Manifest.read(info.manifest))
    assert expected?, "unexpected replacement manifest"
  end

  test "a manifest that is no longer this serve's is left alone", c do
    {stack, info} = start_stack(c)
    other = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    {:ok, current} = Manifest.read(info.manifest)
    :ok = Manifest.write(info.manifest, %{current | nonce: other})
    assert :ok = Stack.stop(stack)
    expected? = match?({:ok, %{nonce: ^other}}, Manifest.read(info.manifest))
    assert expected?, "unexpected replacement manifest"
  end

  test "a manifest of this serve that cannot be read safely stays pending, never done", c do
    # F2: the same inode and nonce, mode 0400: `Manifest.read/2` refuses it
    # (`:unsafe`), yet it is still this serve's.
    {:ok, stack, info} = Stack.start(socket_path: c.socket, version: "1.0.0", env: %{})
    File.chmod!(info.manifest, 0o400)

    log = capture_log(fn -> assert {:error, :timeout} = Stack.stop_accepting(stack) end)
    found? = log =~ "ncode serve: its manifest could not be removed (unsafe)"
    assert found?, "unexpected serve log content"
    # The listener is stopped all the same; the manifest stays.
    refute File.exists?(c.socket)
    assert File.exists?(info.manifest)
    # Readable again: `stop/1` removes it.
    File.chmod!(info.manifest, 0o600)
    assert :ok = Stack.stop(stack)
    refute File.exists?(info.manifest)

    # Still unreadable at `stop/1`: the stop says so and the manifest stays.
    {:ok, stack, info} = Stack.start(socket_path: c.socket, version: "1.0.0", env: %{})
    File.chmod!(info.manifest, 0o400)
    log = capture_log(fn -> assert {:error, :timeout} = Stack.stop(stack) end)
    found? = log =~ "ncode serve: its manifest could not be removed (unsafe)"
    assert found?, "unexpected serve log content"
    assert File.exists?(info.manifest)
    refute File.exists?(c.socket)
  end

  test "stop_accepting closes the listener and its clients only; stop ends the rest", c do
    {conversation, _provider, _server} =
      provider!(c.world, c.conversation, fn _ -> {:text, "ok"} end)

    {stack, info} = start_stack(c)
    {lobby, value} = open!(c, info, conversation.id)
    session = hello!(c.socket, value["nonce"], value["source_epoch"])
    backend = holder!(conversation.id)
    supervisor = :sys.get_state(stack).supervisor
    refs = Map.new([backend, info.sessions, supervisor], &{Process.monitor(&1), &1})

    assert :ok = Stack.stop_accepting(stack)
    refute File.exists?(info.manifest)
    refute File.exists?(c.socket)
    # Its clients are closed and nobody new connects.
    for socket <- [session, lobby] do
      closed? = :gen_tcp.recv(socket, 0, 5_000) == {:error, :closed}
      assert closed?, "expected the client socket to close without another reply"
    end

    assert {:error, _} = connect(c.socket)
    # The sessions table and the same backend still answer.
    assert Sessions.count(info.sessions) == 1
    assert %{} = :sys.get_state(backend)
    assert Claim.holder(conversation.id) == backend
    assert :ok = Stack.stop_accepting(stack)

    assert :ok = Stack.stop(stack)

    for {ref, pid} <- refs do
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 15_000
    end

    # An ended stack: both calls answer :ok.
    assert :ok = Stack.stop_accepting(stack)
    assert :ok = Stack.stop(stack)
    assert is_integer(Stack.stop_budget_ms()) and Stack.stop_budget_ms() > 0
  end

  test "stop_accepting on a live owner that does not answer in time is a timeout, not :ok", c do
    {stack, info} = start_stack(c)
    :ok = :sys.suspend(stack)

    try do
      assert {:error, :timeout} = Stack.stop_accepting(stack)
    after
      :sys.resume(stack)
    end

    # The request it took late is still carried out.
    assert eventually(fn -> not File.exists?(info.manifest) end)
  end

  # Every part of the tree, its supervisor first, each with a monitor.
  defp watch_tree(stack) do
    supervisor = :sys.get_state(stack).supervisor

    parts = [
      supervisor | for(id <- [:tasks, :backends, :sessions, :service], do: child(stack, id))
    ]

    {supervisor, Map.new(parts, &{Process.monitor(&1), &1})}
  end

  defp assert_ended(refs) do
    for {ref, pid} <- refs do
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 15_000
    end
  end

  test "a tree supervisor that does not answer leaves the owner free (stop_accepting)", c do
    {stack, info} = start_stack(c)
    {supervisor, refs} = watch_tree(stack)
    # F5: a suspended supervisor answers no `terminate_child`.
    :ok = :sys.suspend(supervisor)

    assert {:error, :timeout} = Stack.stop_accepting(stack)
    # The answer came from the owner, which still answers at once.
    assert :sys.get_state(stack, 1_000).supervisor == supervisor, "unexpected stack supervisor"
    refute File.exists?(info.manifest)
    # A suspended supervisor still takes its stop (a system message), with
    # the listener stop it never answered still queued.
    assert :ok = Stack.stop(stack)
    assert_ended(refs)
    refute File.exists?(c.socket)
  end

  test "a tree supervisor that does not answer leaves the owner free (its caller's end)", c do
    test = self()

    caller =
      start_supervised!(
        {Task,
         fn ->
           {:ok, stack, info} = Stack.start(socket_path: c.socket, version: "1.0.0", env: %{})
           send(test, {:started, stack, info})
           receive(do: (:never -> :ok))
         end},
        id: :caller
      )

    assert_receive {:started, stack, info}, 10_000
    {supervisor, refs} = watch_tree(stack)
    owner = Process.monitor(stack)
    # F5: the listener stop is never answered and stays queued at the
    # supervisor.
    :ok = :sys.suspend(supervisor)
    assert {:error, :timeout} = Stack.stop_accepting(stack)

    # The owner still takes its caller's end and closes the serve.
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^owner, :process, ^stack, :normal}, Stack.stop_budget_ms()
    assert_ended(refs)
    refute File.exists?(info.manifest)
    refute File.exists?(c.socket)
  end

  test "the listener is stopped only once the Service has ended, its supervisor gone or not",
       c do
    test = self()
    {stack, info} = start_stack(c)
    supervisor = :sys.get_state(stack).supervisor
    service = child(stack, :service)
    %{clients: clients, acceptor: acceptor} = :sys.get_state(service)
    owner = Process.monitor(stack)
    service_ref = Process.monitor(service)
    acceptor_ref = Process.monitor(acceptor)

    # F5: the Service's own stop waits for its clients' supervisor, held
    # here inside a child start until the test lets it go.
    # GA2 (GA-24): the hold has a deadline (it cannot wait forever if the
    # readiness assertion below times out) and its result is reported to
    # and joined by this test process.
    hold = fn ->
      send(test, {:held, self()})

      release =
        receive do
          :release -> :ignore
        after
          10_000 -> :ignore
        end

      send(test, {:hold_returned, release})
      release
    end

    holder =
      start_supervised!(
        {Task,
         fn ->
           result =
             try do
               DynamicSupervisor.start_child(clients, %{
                 id: :hold,
                 start: {:erlang, :apply, [hold, []]}
               })
             catch
               :exit, reason -> {:exit, reason}
             end

           send(test, {:holder_done, result})
           result
         end},
        id: :holder
      )

    hold_ref = Process.monitor(holder)
    assert_receive {:held, ^clients}, 5_000

    try do
      closing = Task.async(fn -> Stack.stop_accepting(stack) end)
      # The Service is in its stop (its acceptor has ended) when its
      # supervisor dies, so the stop request itself ends unanswered.
      assert_receive {:DOWN, ^acceptor_ref, :process, ^acceptor, _}, 5_000
      Process.exit(supervisor, :kill)
      # No answer while the Service lives.
      assert Task.yield(closing, 500) == nil
      refute_received {:DOWN, ^service_ref, :process, ^service, _}
      send(clients, :release)
      assert {:ok, :ok} = Task.yield(closing, 7_000)
      assert_receive {:DOWN, ^service_ref, :process, ^service, _}, 1_000
      send(clients, :release)
      # Join the holder: its start_child result is the child's :ignore hold
      # released (the clients supervisor answers the start before it handles
      # any exit), and the holder task ends normally.
      assert_receive {:hold_returned, :ignore}, 5_000
      assert_receive {:holder_done, :ignore}, 5_000
      assert_receive {:DOWN, ^hold_ref, :process, ^holder, :normal}, 5_000
    after
      send(clients, :release)
    end

    # The supervisor's end then closes the serve.
    assert_receive {:DOWN, ^owner, :process, ^stack, {:shutdown, :serve_failed}}, 10_000
    refute File.exists?(info.manifest)
    refute File.exists?(c.socket)
  end

  test "a tree supervisor that does not stop in time is killed, and stop says so", c do
    test = self()
    {stack, info} = start_stack(c)
    {supervisor, refs} = watch_tree(stack)
    owner = Process.monitor(stack)

    # F1: the supervisor is held inside a child start that never returns, so
    # it reads no message at all, its stop included (`:sys.suspend/1` would
    # not do: a suspended process still takes its stop).
    hold = fn ->
      send(test, {:stalled, self()})

      receive do
        :never -> :ok
      end
    end

    stall = %{id: :stall, start: {:erlang, :apply, [hold, []]}}

    start_supervised!(
      {Task, fn -> catch_exit(Supervisor.start_child(supervisor, stall)) end},
      id: :staller
    )

    assert_receive {:stalled, ^supervisor}, 5_000
    assert {:error, :timeout} = Stack.stop(stack)
    # Killed, and its end awaited before the answer; then every child ends.
    assert_receive {:DOWN, ^owner, :process, ^stack, :normal}, 5_000
    sup_ref = Enum.find_value(refs, fn {ref, pid} -> pid == supervisor && ref end)
    assert_receive {:DOWN, ^sup_ref, :process, ^supervisor, :killed}, 5_000
    assert_ended(Map.delete(refs, sup_ref))
    refute File.exists?(info.manifest)
    assert eventually(fn -> not File.exists?(c.socket) end)
  end

  test "each session's connection talks to its own backend", c do
    {conversation, _provider, _server} =
      provider!(c.world, c.conversation, fn _ -> {:text, "ok"} end)

    {:ok, second} = Conversations.create(c.world.project.id)
    {_stack, info} = start_stack(c)
    {_lobby, first} = open!(c, info, conversation.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    assert first["conversation_id"] == conversation.id
    assert first["project_root"] == c.world.root
    has_mode? = Map.has_key?(first, "settings_mode")
    assert has_mode?, "missing settings mode"
    {_lobby2, other} = open!(c, info, second.id)
    assert other["status"] == "opened", "expected session.open to succeed"
    assert other["conversation_id"] == second.id
    same_nonce? = other["nonce"] == first["nonce"]
    refute same_nonce?, "expected different session nonces"

    sessions = [
      {hello!(c.socket, first["nonce"], first["source_epoch"]), first, conversation.id},
      {hello!(c.socket, other["nonce"], other["source_epoch"]), other, second.id}
    ]

    for {socket, value, id} <- sessions do
      assert {:ok,
              %Message{
                type: :response,
                body: %{
                  "op" => "result",
                  "response_kind" => "conversation_list",
                  "value" => %{"current_id" => ^id}
                }
              }} = call(socket, value["nonce"], :conversation_list, list_params())
    end
  end

  test "a stored title of 120 CJK graphemes opens by its title", c do
    title = String.duplicate("会", 120)
    {:ok, titled} = Conversations.update(c.conversation, %{title: title})
    {conversation, _provider, _server} = provider!(c.world, titled, fn _ -> {:text, "ok"} end)
    {_stack, info} = start_stack(c)
    {_lobby, value} = open!(c, info, title)

    assert {value["status"], value["conversation_id"]} == {"opened", conversation.id},
           "expected the titled conversation"
  end

  test "a title that matches nothing is refused", c do
    {_stack, info} = start_stack(c)
    {_lobby, value} = open!(c, info, "no such title anywhere")
    refused? = match?(%{"status" => "refused", "reason" => "conversation_not_found"}, value)
    assert refused?, "unexpected session.open refusal"
  end

  test "--approval auto in an untrusted project is refused before a backend starts", c do
    {_conversation, _provider, _server} =
      provider!(c.world, c.conversation, fn _ -> {:text, "ok"} end)

    {_stack, info} = start_stack(c)
    {_lobby, value} = open!(c, info, c.conversation.id, %{"approval_mode" => "auto"})
    refused? = match?(%{"status" => "refused", "reason" => "untrusted_approval"}, value)
    assert refused?, "unexpected session.open refusal"
    assert Sessions.count(info.sessions) == 0
  end

  test "with every session taken the lobby still answers, with capacity_exceeded", c do
    {conversation, _provider, _server} =
      provider!(c.world, c.conversation, fn _ -> {:text, "ok"} end)

    {:ok, second} = Conversations.create(c.world.project.id)
    {_stack, info} = start_stack(c, max_sessions: 1)
    {_lobby, value} = open!(c, info, conversation.id)
    _session = hello!(c.socket, value["nonce"], value["source_epoch"])
    {_lobby2, refused} = open!(c, info, second.id)
    refused? = match?(%{"status" => "refused", "reason" => "capacity_exceeded"}, refused)
    assert refused?, "unexpected session.open refusal"
  end

  test "one conversation has one backend: a second open and a switch into it are refused", c do
    {conversation, _provider, _server} =
      provider!(c.world, c.conversation, fn _ -> {:text, "ok"} end)

    {:ok, other} = Conversations.create(c.world.project.id)
    {_stack, info} = start_stack(c)
    {_lobby, first} = open!(c, info, conversation.id)
    assert first["status"] == "opened", "expected session.open to succeed"
    # A holder with a connected client is busy (one nobody is connected to
    # is reattached, `Sessions`).
    _first_session = hello!(c.socket, first["nonce"], first["source_epoch"])

    {_lobby2, again} = open!(c, info, conversation.id)

    refused? =
      match?(
        %{
          "status" => "refused",
          "reason" => "conversation_busy",
          "detail" => %{"why" => "open"}
        },
        again
      )

    assert refused?, "unexpected session.open refusal"

    {_lobby3, elsewhere} = open!(c, info, other.id)
    assert elsewhere["status"] == "opened", "expected session.open to succeed"
    session = hello!(c.socket, elsewhere["nonce"], elsewhere["source_epoch"])

    assert {:ok, %Message{type: :response, body: %{"value" => outcome}}} =
             call(session, elsewhere["nonce"], :conversation_open, %{
               "conversation_id" => conversation.id
             })

    assert %{"status" => "rejected", "reason" => %{"code" => "busy"}} = outcome
  end

  test "a session with its own approval mode is refused a conversation with queued prompts", c do
    {conversation, _provider, _server} =
      provider!(c.world, c.conversation, fn _ -> {:text, "ok"} end)

    {:ok, _} = Conversations.append_queued(conversation.id, "later, please")
    {_stack, info} = start_stack(c)
    {_lobby, value} = open!(c, info, conversation.id, %{"approval_mode" => "read_only"})

    refused? =
      match?(
        %{
          "status" => "refused",
          "reason" => "conversation_busy",
          "detail" => %{"why" => "queued"}
        },
        value
      )

    assert refused?, "unexpected session.open refusal"
  end

  test "a running !cmd keeps a client-less backend until it ends", c do
    test = self()

    {conversation, _provider, _server} =
      provider!(c.world, c.conversation, fn _ -> {:text, "ok"} end)

    {_stack, info} =
      start_stack(c, grace_ms: @grace_ms, idle_check_ms: 20, retirable?: watched(test))

    {lobby, value} = open!(c, info, conversation.id)
    session = hello!(c.socket, value["nonce"], value["source_epoch"])
    backend = holder!(conversation.id)
    scope = %Scope{kind: :conversation, id: conversation.id, generation: 1}
    # The command runs until the test lets it end.
    release = Path.join(c.dir, "release")
    command = "while [ ! -e #{release} ]; do sleep 0.05; done"

    assert {:ok, %Message{type: :response, body: %{"value" => %{"status" => "accepted"}}}} =
             call(session, value["nonce"], :shell_run, %{"command" => command}, scope)

    ref = Process.monitor(backend)
    :gen_tcp.close(session)
    :gen_tcp.close(lobby)
    # Every client gone, the grace passed: the table asks, and the command
    # keeps the backend.
    assert_receive {:retirable, ^backend, false}, 15_000
    refute_received {:DOWN, ^ref, _, _, _}
    File.write!(release, "")
    assert_receive {:DOWN, ^ref, :process, ^backend, _}, 15_000
    assert eventually(fn -> Sessions.count(info.sessions) == 0 end)
  end

  test "a live run of a conversation switched to keeps its backend", c do
    test = self()

    {conversation, _provider, _server} =
      provider!(c.world, c.conversation, fn _ -> {:text, "ok"} end)

    {:ok, other} = Conversations.create(c.world.project.id)
    {other, _provider2, _server2} = provider!(c.world, other, fn _ -> :hang end)

    {_stack, info} =
      start_stack(c, grace_ms: @grace_ms, idle_check_ms: 20, retirable?: watched(test))

    {lobby, value} = open!(c, info, conversation.id)
    session = hello!(c.socket, value["nonce"], value["source_epoch"])
    backend = holder!(conversation.id)

    assert {:ok, %Message{type: :response, body: %{"value" => %{"status" => "accepted"}}}} =
             call(session, value["nonce"], :conversation_open, %{"conversation_id" => other.id})

    try do
      {:ok, run_id} = Engine.start_chat_turn(other, "hold on")
      assert eventually(fn -> run_id in Enum.map(LiveRuns.all(), & &1.run_id) end)
      ref = Process.monitor(backend)
      :gen_tcp.close(session)
      :gen_tcp.close(lobby)
      assert_receive {:retirable, ^backend, false}, 15_000
      refute_received {:DOWN, ^ref, _, _, _}
      Engine.stop_all(other.id)
      assert_receive {:DOWN, ^ref, :process, ^backend, _}, 15_000
    after
      Engine.stop_all(other.id)
    end
  end

  test "a run started through a session finishes after every client has left", c do
    test = self()

    # The first model call waits for the test; any later one answers at once.
    reply = fn
      1 ->
        send(test, {:held, self()})

        receive do
          :release -> {:text, "late-ok"}
        end

      _turn ->
        {:text, "ok"}
    end

    {conversation, _provider, _server} = provider!(c.world, c.conversation, reply)

    {_stack, info} =
      start_stack(c, grace_ms: @grace_ms, idle_check_ms: 20, retirable?: watched(test))

    {lobby, value} = open!(c, info, conversation.id)
    session = hello!(c.socket, value["nonce"], value["source_epoch"])
    backend = holder!(conversation.id)
    scope = %Scope{kind: :conversation, id: conversation.id, generation: 1}

    send_params = %{
      "action" => "send",
      "text" => "answer later",
      "target" => %{"kind" => "main", "id" => nil},
      "attachment_refs" => []
    }

    # F6: runs outlive the stack, so a failure from here on must still stop
    # this conversation's run while the fixture Repo is up.
    try do
      assert {:ok,
              %Message{
                type: :response,
                body: %{
                  "value" => %{
                    "status" => "accepted",
                    "disposition" => "started",
                    "identifiers" => [run_id]
                  }
                }
              }} = call(session, value["nonce"], :dispatch_send, send_params, scope)

      assert_receive {:held, handler}, 30_000
      ref = Process.monitor(backend)
      :gen_tcp.close(session)
      :gen_tcp.close(lobby)
      # The table has seen every client leave and found the run still live.
      assert_receive {:retirable, ^backend, false}, 15_000
      send(handler, :release)

      assert eventually(fn ->
               Enum.any?(
                 Conversations.list_runs(conversation.id),
                 &(&1.id == run_id and &1.status == "done")
               )
             end)

      assert Enum.any?(
               Conversations.list_messages(conversation.id),
               &(&1.role == "assistant" and &1.content == "late-ok")
             )

      assert_receive {:DOWN, ^ref, :process, ^backend, _}, 15_000
      assert eventually(fn -> Sessions.count(info.sessions) == 0 end)
    after
      Engine.stop_all(conversation.id)
    end
  end

  # T8-F1: the serve's close quiesces every session before the runs stop, so
  # a stopped turn's end starts no queued prompt behind the shutdown.
  test "after quiesce a stopped turn's end starts no queued prompt", c do
    test = self()

    reply = fn
      1 ->
        send(test, {:held, self()})
        receive(do: (:ncode_test_never -> {:text, "never"}))

      _turn ->
        {:text, "ok"}
    end

    {conversation, _provider, _server} = provider!(c.world, c.conversation, reply)
    {stack, info} = start_stack(c, grace_ms: @grace_ms)
    {_lobby, value} = open!(c, info, conversation.id)
    session = hello!(c.socket, value["nonce"], value["source_epoch"])
    backend = holder!(conversation.id)
    scope = %Scope{kind: :conversation, id: conversation.id, generation: 1}

    params = fn action, text ->
      %{
        "action" => action,
        "text" => text,
        "target" => %{"kind" => "main", "id" => nil},
        "attachment_refs" => []
      }
    end

    try do
      assert {:ok,
              %Message{
                body: %{"value" => %{"disposition" => "started", "identifiers" => [run_id]}}
              }} =
               call(session, value["nonce"], :dispatch_send, params.("send", "hold on"), scope)

      assert_receive {:held, _handler}, 30_000

      assert {:ok, %Message{body: %{"value" => %{"disposition" => "queued"}}}} =
               call(session, value["nonce"], :dispatch_send, params.("queue", "successor"), scope)

      runs = length(Conversations.list_runs(conversation.id))

      monitors = fn ->
        get_in(:sys.get_state(backend, 5_000).queues.entries, [conversation.id, :monitors]) ||
          %{}
      end

      assert eventually(fn -> map_size(monitors.()) > 0 end)

      assert :ok = Stack.stop_accepting(stack)
      assert :ok = Stack.quiesce(info)
      Engine.stop_all(conversation.id)

      assert eventually(fn ->
               Enum.any?(
                 Conversations.list_runs(conversation.id),
                 &(&1.id == run_id and &1.status != "running")
               )
             end)

      assert eventually(fn -> run_id not in Engine.running_run_ids() end)
      # Registry removal does not order the backend's DOWN. Wait until it
      # consumes the queue monitor and returns from its drain callback.
      assert eventually(fn -> monitors.() == %{} end)

      assert Conversations.get(conversation.id).queued == ["successor"]
      assert length(Conversations.list_runs(conversation.id)) == runs
      assert Engine.running_run_ids() == []
      assert :ok = Stack.stop(stack)
    after
      Engine.stop_all(conversation.id)
    end
  end

  # Gate C (GCS4, T8-F1): an owner that answers nothing through both of the
  # close's bounds (stuck in its manifest's I/O, say) kept the sessions'
  # closing flag unset, since only the owner named the sessions: the turn
  # the runs' stop ended then started its queued successor, and a send
  # through a session that was still open started a turn. The close's
  # quiesce now needs nothing of the owner.
  test "GCS4: an owner that does not answer through both bounds: the queue stays and a send is refused",
       c do
    test = self()

    reply = fn
      1 ->
        send(test, {:held, self()})
        receive(do: (:ncode_test_never -> {:text, "never"}))

      _turn ->
        {:text, "ok"}
    end

    {conversation, _provider, _server} = provider!(c.world, c.conversation, reply)
    {stack, info} = start_stack(c, grace_ms: @grace_ms)
    {_lobby, value} = open!(c, info, conversation.id)
    session = hello!(c.socket, value["nonce"], value["source_epoch"])
    backend = holder!(conversation.id)
    scope = %Scope{kind: :conversation, id: conversation.id, generation: 1}

    params = fn action, text ->
      %{
        "action" => action,
        "text" => text,
        "target" => %{"kind" => "main", "id" => nil},
        "attachment_refs" => []
      }
    end

    try do
      assert {:ok,
              %Message{
                body: %{"value" => %{"disposition" => "started", "identifiers" => [run_id]}}
              }} =
               call(session, value["nonce"], :dispatch_send, params.("send", "hold on"), scope)

      assert_receive {:held, _handler}, 30_000

      assert {:ok, %Message{body: %{"value" => %{"disposition" => "queued"}}}} =
               call(session, value["nonce"], :dispatch_send, params.("queue", "successor"), scope)

      runs = length(Conversations.list_runs(conversation.id))

      monitors = fn ->
        get_in(:sys.get_state(backend, 5_000).queues.entries, [conversation.id, :monitors]) ||
          %{}
      end

      assert eventually(fn -> map_size(monitors.()) > 0 end)

      # The owner answers nothing through stop_accepting's bound and
      # quiesce's: what it was asked waits in its mailbox.
      :ok = :sys.suspend(stack)

      quiesced =
        try do
          assert {:error, :timeout} = Stack.stop_accepting(stack)
          # What the close passes: the start's info, never the owner.
          quiesced = Stack.quiesce(info)
          # The runs' stop: the held turn ends.
          Engine.stop_all(conversation.id)

          assert eventually(fn ->
                   Enum.any?(
                     Conversations.list_runs(conversation.id),
                     &(&1.id == run_id and &1.status != "running")
                   )
                 end)

          assert eventually(fn -> run_id not in Engine.running_run_ids() end)
          # The backend has consumed the turn's end (its queue monitor); a
          # monitor left means it started what it popped.
          assert eventually(fn -> monitors.() == %{} end),
                 "queued #{inspect(Conversations.get(conversation.id).queued)}, " <>
                   "runs #{length(Conversations.list_runs(conversation.id))} (were #{runs}), " <>
                   "live #{length(Engine.running_run_ids())}"

          assert Conversations.get(conversation.id).queued == ["successor"]
          assert length(Conversations.list_runs(conversation.id)) == runs
          assert Engine.running_run_ids() == []

          # The listener's stop waits in the owner's mailbox, so the session's
          # own connection is still open; a send through it starts nothing.
          assert {:ok, %Message{body: %{"value" => %{"status" => "rejected"} = refused}}} =
                   call(session, value["nonce"], :dispatch_send, params.("send", "late"), scope)

          assert refused["reason"]["code"] == "busy"
          assert refused["reason"]["text"] =~ "ncode serve is closing"
          assert refused["identifiers"] == []
          assert length(Conversations.list_runs(conversation.id)) == runs
          assert Conversations.get(conversation.id).queued == ["successor"]
          quiesced
        after
          :sys.resume(stack)
        end

      assert quiesced == :ok
      # What it took late is carried out: the listener and the manifest go.
      assert eventually(fn -> not File.exists?(info.manifest) end)
      assert :ok = Stack.stop(stack)
    after
      Engine.stop_all(conversation.id)
    end
  end

  # A stack whose tree has ended: its sessions table is gone, and the
  # `:one_for_all` tree took the backends with it. `:ok`, and (GCS4) the
  # closing flag is set all the same.
  test "quiesce of a stack whose sessions table has ended is :ok, and sets the flag" do
    sessions = start_supervised!({Agent, fn -> nil end}, id: :ended_sessions)
    ref = Process.monitor(sessions)
    :ok = stop_supervised(:ended_sessions)
    assert_receive {:DOWN, ^ref, :process, ^sessions, _}
    closing = :atomics.new(1, [])
    assert Stack.quiesce(%{sessions: sessions, closing: closing}) == :ok
    assert :atomics.get(closing, 1) == 1
  end

  # GB1a-T8-F101 kept: one bound (5 s). GCS4: quiesce asks no owner (it
  # takes no owner at all), so the bound the owner's answer shared is now
  # the table's and its sessions' alone. The flag is set before the table
  # is asked, and a table that never answers is a timeout within the bound.
  test "quiesce asks no owner: the flag is set first, and a silent table is a timeout within one bound" do
    test = self()
    closing = :atomics.new(1, [])

    sessions =
      start_supervised!(
        Supervisor.child_spec(
          {Task,
           fn ->
             receive do
               {:"$gen_call", _from, :quiesce} -> send(test, {:asked, :atomics.get(closing, 1)})
             end

             receive(do: (:ncode_test_never -> :ok))
           end},
          id: :silent_sessions
        )
      )

    started = System.monotonic_time(:millisecond)
    assert Stack.quiesce(%{sessions: sessions, closing: closing}) == {:error, :timeout}
    assert System.monotonic_time(:millisecond) - started < 5_000 + 750
    assert_received {:asked, 1}
    assert :atomics.get(closing, 1) == 1
  end

  # -- pass 89a admission lane ------------------------------------------------

  defp send_params(text),
    do: %{
      "action" => "send",
      "text" => text,
      "target" => %{"kind" => "main", "id" => nil},
      "attachment_refs" => []
    }

  # One attached job on `conversation`: the lobby's open, the session's
  # hello, one prompt; then (for a finished job) its run is done and the
  # backend may retire; then the client leaves and the table has seen it.
  defp job!(c, info, conversation, finished?) do
    {lobby, value} = open!(c, info, conversation.id)

    assert {value["status"], value["conversation_id"]} == {"opened", conversation.id},
           "expected the job's session to open"

    session = hello!(c.socket, value["nonce"], value["source_epoch"])
    backend = holder!(conversation.id)
    scope = %Scope{kind: :conversation, id: conversation.id, generation: 1}

    assert {:ok,
            %Message{
              type: :response,
              body: %{"value" => %{"status" => "accepted", "identifiers" => [run_id]}}
            }} = call(session, value["nonce"], :dispatch_send, send_params("go"), scope)

    if finished? do
      assert eventually(fn ->
               Enum.any?(
                 Conversations.list_runs(conversation.id),
                 &(&1.id == run_id and &1.status == "done")
               )
             end)

      # The run's processes are gone too (the barrier the sweep's check needs).
      assert eventually(fn -> PersistedBackend.retirable?(backend, 5_000) end)
    else
      assert eventually(fn -> run_id in Enum.map(LiveRuns.all(), & &1.run_id) end)
    end

    :gen_tcp.close(session)
    :gen_tcp.close(lobby)

    assert eventually(fn ->
             match?(%{clients: 0}, :sys.get_state(info.sessions).sessions[backend])
           end)

    {backend, run_id}
  end

  # Capacity sweep: sequential short jobs (an attached `ncode -p` each)
  # past max_sessions. Each finished job's session keeps its slot through
  # its grace; at the limit the next open retires the oldest session that
  # may retire, never one whose run is live, and opens.
  test "capacity: sequential short jobs past max_sessions open; a live run's session stays", c do
    {live, _provider, _server} = provider!(c.world, c.conversation, fn _ -> :hang end)

    jobs =
      for _ <- 1..3 do
        {:ok, conversation} = Conversations.create(c.world.project.id)

        {conversation, _provider, _server} =
          provider!(c.world, conversation, fn _ -> {:text, "ok"} end)

        conversation
      end

    {_stack, info} = start_stack(c, max_sessions: 2, grace_ms: 30_000)

    try do
      {live_backend, live_run} = job!(c, info, live, false)
      live_ref = Process.monitor(live_backend)

      for conversation <- jobs do
        {_backend, _run} = job!(c, info, conversation, true)
        assert eventually(fn -> Sessions.count(info.sessions) <= 2 end)
      end

      # The live run's session was never taken, and its run goes on.
      refute_received {:DOWN, ^live_ref, _, _, _}
      assert live_run in Enum.map(LiveRuns.all(), & &1.run_id)
      assert Claim.holder(live.id) == live_backend
    after
      Engine.stop_all(live.id)
    end
  end

  # A1: an in-session switch never stops another backend. Into a
  # conversation whose holder has no client (here with a live run and
  # nothing else of its own) it stays refused, with words that name what
  # works now (`ncode --resume ID`, first), and that works: the lobby's open
  # reattaches the holder while its run goes on. Once a client is connected
  # there, the switch says so instead. (A holder that could not hand over as
  # it is: `claim_test.exs`, "A1: a switch into a holder that cannot hand
  # over".)
  test "A1: a switch into an idle session's conversation names ncode --resume, which works", c do
    {conversation, _provider, _server} =
      provider!(c.world, c.conversation, fn _ -> {:text, "ok"} end)

    {:ok, target} = Conversations.create(c.world.project.id)
    {target, _provider2, _server2} = provider!(c.world, target, fn _ -> :hang end)
    {_stack, info} = start_stack(c, grace_ms: 30_000)

    {_lobby, a} = open!(c, info, conversation.id)
    a_session = hello!(c.socket, a["nonce"], a["source_epoch"])
    a_scope = %Scope{kind: :conversation, id: conversation.id, generation: 1}

    switches = [
      {:conversation_open, %{"conversation_id" => target.id}, @global},
      {:dispatch_send, send_params("/resume #{target.id}"), a_scope}
    ]

    try do
      {holder, run_id} = job!(c, info, target, false)

      for {operation, params, scope} <- switches do
        assert {:ok, %Message{type: :response, body: %{"value" => outcome}}} =
                 call(a_session, a["nonce"], operation, params, scope)

        assert %{"status" => "rejected", "reason" => %{"code" => "busy", "text" => text}} =
                 outcome

        assert text == PersistedBackend.resume_words(target.id, :plain)
        # A1: what opens it, and when, come first (a one-line notice at 80 columns).
        assert String.starts_with?(text, "Open it now: ncode --resume #{target.id} ")
        refute text =~ "open it there"
      end

      # What the words name works: the lobby's open of the conversation
      # reattaches its holder, and the run goes on.
      {_lobby2, resumed} = open!(c, info, target.id, %{"interactive" => true})

      assert {resumed["status"], resumed["conversation_id"]} == {"opened", target.id},
             "expected ncode --resume to open the conversation"

      _resumed_session = hello!(c.socket, resumed["nonce"], resumed["source_epoch"])
      assert run_id in Enum.map(LiveRuns.all(), & &1.run_id)
      assert is_pid(Claim.holder(target.id))
      _ = holder

      # Now a client is connected there: the switch says so.
      assert {:ok, %Message{type: :response, body: %{"value" => outcome}}} =
               call(a_session, a["nonce"], :conversation_open, %{"conversation_id" => target.id})

      assert %{"status" => "rejected", "reason" => %{"code" => "busy", "text" => text}} = outcome
      assert text =~ "open in another ncode session"
      assert :sys.get_state(holder!(conversation.id)).opts[:conversation_id] == conversation.id
    after
      Engine.stop_all(target.id)
    end
  end
end
