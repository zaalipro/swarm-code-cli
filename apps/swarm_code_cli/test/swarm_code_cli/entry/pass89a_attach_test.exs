defmodule SwarmCodeCLI.Release.Pass89aAttachTest do
  use ExUnit.Case, async: true
  alias SwarmCodeCLI.Release.{Attach, PersistedSession, Reasons, ServeClient, Words}
  alias SwarmCodeCLI.Test.FakeServe

  defp manifest!(serve, extra \\ %{}) do
    json =
      Map.merge(
        %{
          "version" => "1.0.0",
          "body_version" => 1,
          "source_epoch" => serve.source_epoch,
          "nonce" => serve.nonce,
          "pid" => 4242,
          "started_at" => "2026-12-11T10:00:00Z"
        },
        extra
      )

    raw_manifest!(serve, json)
  end

  defp raw_manifest!(serve, json) do
    path = Path.join(serve.dir, "daemon.json")
    File.write!(path, Jason.encode!(json))
    File.chmod!(path, 0o600)
    %{socket: serve.socket, manifest: path}
  end

  defp pending(value),
    do:
      {:ok,
       %{"op" => "result", "response_kind" => "run_pending", "value" => %{"pending" => value}}}

  # One connection of a fake started with `events: self()`, in order (R5: one
  # acceptor process sends every event). Each next `{:fake_serve, _}` message
  # must be the expected one: an unexpected event (a duplicate request, a
  # second connection) fails here instead of being skipped. After `:closed`
  # every event of that connection is in the mailbox, so a `refute_received`
  # after it is sound.
  defp assert_connection(events) do
    for expected <- [:accepted | events] ++ [:closed] do
      assert_receive {:fake_serve, actual}, 2_000
      assert actual == expected
    end
  end

  test "paths/1 is the canonical runtime folder of a home" do
    base =
      if match?({:unix, :darwin}, :os.type()),
        do: "/tmp/t7-home/Library/Caches/swarm-code",
        else: "/tmp/t7-home/.local/state/swarm-code/run"

    assert Attach.paths("/tmp/t7-home") ==
             {:ok,
              %{socket: Path.join(base, "daemon.sock"), manifest: Path.join(base, "daemon.json")}}
  end

  test "a test boot, or attach switched off, is always :own" do
    serve = FakeServe.start(fn _ -> :close end)
    paths = manifest!(serve)
    assert Attach.detect(%{boot: :test}, enabled: true, paths: paths) == :own
    assert Attach.detect(nil, enabled: false, paths: paths) == :own
    assert Attach.detect(nil, paths: paths) == :own
    assert {:attach, _} = Attach.detect(nil, enabled: true, paths: paths)
  end

  test "the test environment switches attach off" do
    assert Application.get_env(:swarm_code_cli, :serve_attach) == false
  end

  test "an absent manifest skips the identity-bearing read and dial" do
    serve = FakeServe.start(fn _ -> :close end)
    paths = %{socket: serve.socket, manifest: Path.join(serve.dir, "daemon.json")}
    unexpected = fn _ -> flunk("read or dial without a manifest") end
    assert :none = Attach.live(paths, read_manifest: unexpected, dial: unexpected)
    File.write!(paths.manifest, "{}")

    reader = fn _ ->
      send(self(), :read_manifest)
      {:error, :identity_unavailable}
    end

    assert :none = Attach.live(paths, read_manifest: reader, dial: unexpected)
    assert_received :read_manifest
  end

  test "no manifest is :own" do
    serve = FakeServe.start(fn _ -> :close end)

    assert Attach.detect(nil,
             enabled: true,
             paths: %{socket: serve.socket, manifest: Path.join(serve.dir, "daemon.json")}
           ) == :own
  end

  test "a live serve that does not greet is busy, not :own" do
    serve = FakeServe.start(fn _ -> :close end, hello: :close)
    paths = manifest!(serve)
    assert {:busy, %{socket: socket}} = Attach.live(paths)
    assert socket == serve.socket
    assert {:error, failure} = Attach.detect(nil, enabled: true, paths: paths)
    assert failure == Attach.unavailable()
  end

  test "a live serve with a matching epoch attaches" do
    serve = FakeServe.start(fn _ -> :close end)
    paths = manifest!(serve)
    assert {:attach, probe} = Attach.detect(nil, enabled: true, paths: paths)
    assert probe.socket == serve.socket
    assert probe.nonce == serve.nonce
    assert probe.source_epoch == serve.source_epoch
    assert probe.version == "1.0.0"
    assert probe.pid == 4242
  end

  test "a cold bridge can greet after two seconds without redialling or opening local storage" do
    serve = FakeServe.start(fn _ -> :close end, hello: {:delay, 2_661}, events: self())
    paths = manifest!(serve)
    assert {:attach, _} = Attach.detect(nil, enabled: true, paths: paths)
    assert_connection([:hello])
    refute_received {:fake_serve, _}
  end

  test "a local control probe still times out before a cold bridge greets" do
    serve = FakeServe.start(fn _ -> :close end, hello: {:delay, 2_661})
    assert {:busy, _} = Attach.live(manifest!(serve))
  end

  test "detection honors an explicit greeting deadline instead of the bridge default" do
    serve = FakeServe.start(fn _ -> :close end, hello: {:delay, 300})

    assert Attach.detect(nil, enabled: true, paths: manifest!(serve), timeout: 50) ==
             {:error, Attach.unavailable()}
  end

  test "a manifest whose serve is gone is :own" do
    serve = FakeServe.start(fn _ -> :close end)
    paths = %{manifest!(serve) | socket: Path.join(serve.dir, "gone.sock")}
    assert Attach.detect(nil, enabled: true, paths: paths) == :own
  end

  test "another protocol body version is refused with serve_version_mismatch, before any hello" do
    serve = FakeServe.start(fn _ -> :close end, events: self())
    paths = manifest!(serve, %{"body_version" => 2, "version" => "9.9.9"})
    socket = serve.socket

    assert {:mismatch,
            %{
              socket: ^socket,
              body_version: 2,
              version: "9.9.9",
              pid: 4242,
              nonce: nil,
              source_epoch: nil,
              started_at: nil
            }} = Attach.live(paths)

    assert_connection([])
    refute_received {:fake_serve, :hello}

    assert {:error, failure} = Attach.detect(nil, enabled: true, paths: paths)
    assert_connection([])
    refute_received {:fake_serve, :hello}
    assert failure == Attach.version_failure("9.9.9")
    assert failure.status == 3
    assert Reasons.for_failure(failure) == "serve_version_mismatch"
    assert "serve_version_mismatch" in Reasons.all()
  end

  test "a body version 2 manifest with a key this build does not know, same app version, is a mismatch (GA-8)" do
    serve = FakeServe.start(fn _ -> :close end, events: self())
    paths = manifest!(serve, %{"body_version" => 2, "future" => "x"})

    assert {:mismatch, %{version: "1.0.0", body_version: 2}} = Attach.live(paths)
    assert_connection([])
    refute_received {:fake_serve, :hello}

    assert Attach.detect(nil, enabled: true, paths: paths) ==
             {:error, Attach.version_failure("1.0.0")}

    assert_connection([])
    refute_received {:fake_serve, :hello}
  end

  test "a foreign manifest without version or pid says unknown (R4)" do
    serve = FakeServe.start(fn _ -> :close end, events: self())
    paths = raw_manifest!(serve, %{"body_version" => 2})

    assert {:mismatch,
            %{
              version: nil,
              pid: nil,
              body_version: 2,
              nonce: nil,
              source_epoch: nil,
              started_at: nil
            }} =
             Attach.live(paths)

    assert_connection([])
    refute_received {:fake_serve, :hello}

    assert {:error, failure} = Attach.detect(nil, enabled: true, paths: paths)
    assert_connection([])
    refute_received {:fake_serve, :hello}
    assert failure == Attach.version_failure(nil)

    assert failure.message ==
             "ncode serve on this machine (version unknown) speaks another protocol."

    assert failure.action ==
             "Stop it with the ncode that started it, then start ncode serve again with this version."
  end

  test "a foreign manifest whose socket is gone is :own" do
    serve = FakeServe.start(fn _ -> :close end)

    paths = %{
      manifest!(serve, %{"body_version" => 2})
      | socket: Path.join(serve.dir, "gone.sock")
    }

    assert Attach.live(paths) == :none
    assert Attach.detect(nil, enabled: true, paths: paths) == :own
  end

  test "a socket file nobody accepts on is :own, whatever the body version" do
    serve = FakeServe.start(fn _ -> :close end)
    stale = Path.join(serve.dir, "stale.sock")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, stale}}, active: false])
    :ok = :gen_tcp.close(listener)
    assert File.exists?(stale)

    assert Attach.live(%{manifest!(serve) | socket: stale}) == :none
    assert Attach.live(%{manifest!(serve, %{"body_version" => 2}) | socket: stale}) == :none
  end

  # pass 89a updates lane round 12: OTP 28 answers a dial of a path longer
  # than a socket address holds by exiting the caller with :badarg. The
  # default dial takes that as an answer it cannot decide (never absence),
  # so the caller is not taken down and nothing is called :own.
  test "the default dial of a socket path too long for an address cannot decide, and does not crash" do
    serve = FakeServe.start(fn _ -> :close end)
    long = Path.join([serve.dir, String.duplicate("l", 120), "daemon.sock"])
    paths = %{manifest!(serve, %{"body_version" => 2}) | socket: long}

    assert {:mismatch, %{socket: ^long, body_version: 2}} = Attach.live(paths)
    refute Attach.detect(nil, enabled: true, paths: paths) == :own
  end

  test "only a definite dial answer is absence (B31)" do
    test_pid = self()

    dial = fn answer ->
      fn socket ->
        send(test_pid, {:dialed, socket})
        answer
      end
    end

    # A dial that finds a listener answers an open socket handle (the verified
    # `{:ok, socket_handle}` shape); live/2 must close it before it answers.
    # The handle is a loopback listen socket, so the fake sees no connection.
    accepts = fn socket ->
      send(test_pid, {:dialed, socket})
      {:ok, handle} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      send(test_pid, {:handle, handle})
      {:ok, handle}
    end

    same = FakeServe.start(fn _ -> :close end, hello: :close)
    same_paths = manifest!(same)
    same_socket = same.socket

    assert {:busy, %{socket: ^same_socket}} =
             Attach.live(same_paths, dial: dial.({:error, :timeout}))

    assert_received {:dialed, ^same_socket}
    assert {:busy, _} = Attach.live(same_paths, dial: dial.({:error, :emfile}))
    assert {:busy, _} = Attach.live(same_paths, dial: accepts)
    assert_received {:handle, handle}
    assert Port.info(handle) == nil
    assert Attach.live(same_paths, dial: dial.({:error, :econnrefused})) == :none
    assert Attach.live(same_paths, dial: dial.({:error, :enoent})) == :none

    assert Attach.detect(nil, enabled: true, paths: same_paths, dial: dial.({:error, :timeout})) ==
             {:error, Attach.unavailable()}

    other = FakeServe.start(fn _ -> :close end, events: self())
    other_paths = manifest!(other, %{"body_version" => 2, "future" => "x"})
    other_socket = other.socket

    # CQ-7.1, C (X2): another body version is never greeted; a dial that
    # cannot decide is a mismatch, and detect says serve_version_mismatch.
    assert {:mismatch, %{version: "1.0.0", nonce: nil}} =
             Attach.live(other_paths, dial: dial.({:error, :timeout}))

    assert_received {:dialed, ^other_socket}

    assert Attach.detect(nil, enabled: true, paths: other_paths, dial: dial.({:error, :timeout})) ==
             {:error, Attach.version_failure("1.0.0")}

    # CQ-7.1, C: a foreign listener is a mismatch too; only absence is :none.
    assert {:mismatch, %{version: "1.0.0", nonce: nil}} = Attach.live(other_paths, dial: accepts)
    assert_received {:handle, handle}
    assert Port.info(handle) == nil
    assert Attach.live(other_paths, dial: dial.({:error, :econnrefused})) == :none
    assert Attach.live(other_paths, dial: dial.({:error, :enoent})) == :none

    # An injected dial never connects: a known control connection on the same
    # serial fake is the first and only connection it saw, through its close.
    {:ok, client, _hello} = ServeClient.connect(other.socket, other.nonce)
    ServeClient.close(client)
    assert_connection([:hello])
    refute_received {:fake_serve, _}
  end

  test "a serve that greets with another epoch is busy, not attached" do
    serve = FakeServe.start(fn _ -> :close end)
    paths = manifest!(serve, %{"source_epoch" => "7d01acff-0000-4000-8000-000000000000"})
    assert {:busy, _} = Attach.live(paths)
    assert Attach.detect(nil, enabled: true, paths: paths) == {:error, Attach.unavailable()}
  end

  test "only the body version is compared: another app version attaches" do
    serve = FakeServe.start(fn _ -> :close end)
    paths = manifest!(serve, %{"version" => "9.9.9"})
    assert {:attach, %{version: "9.9.9"}} = Attach.detect(nil, enabled: true, paths: paths)
  end

  test "a serve that never answers the hello is busy within the timeout" do
    serve = FakeServe.start(fn _ -> :close end, hello: :stall)
    paths = manifest!(serve)
    started = System.monotonic_time(:millisecond)
    assert {:busy, _} = Attach.live(paths, timeout: 300)
    assert System.monotonic_time(:millisecond) - started < 2_000
  end

  # pass 89a updates lane round 8 (R3-14.9): `timeout:` may be what is left
  # of a caller's own deadline, asked right before the greeting (after the
  # manifest's read spent part of it). Nothing left is no greeting at all,
  # and the dial decides; some left is a greeting of that long.
  test "a greeting's limit may be asked after the read: nothing left greets nobody" do
    test = self()
    {:ok, _} = Application.ensure_all_started(:crypto)
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    dir = Path.join("/tmp", "scl-p89t-#{:os.getpid()}-#{suffix}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    socket = Path.join(dir, "daemon.sock")
    manifest = Path.join(dir, "daemon.json")
    File.write!(manifest, "{}")
    # a listener that never answers: a connection only waits in its queue
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, socket}}, active: false, packet: :raw])

    fields = %{
      version: "1.0.0",
      body_version: 1,
      nonce: Base.url_encode64(:binary.copy(<<7>>, 32), padding: false),
      source_epoch: "7d01acff-5555-4555-8555-555555555555",
      pid: 4242,
      started_at: "2026-12-11T10:00:00Z"
    }

    opts = fn left ->
      [
        read_manifest: fn ^manifest ->
          send(test, :read)
          {:ok, fields}
        end,
        timeout: fn ->
          send(test, :asked)
          left
        end,
        dial: fn ^socket ->
          send(test, :dial)
          {:error, :timeout}
        end
      ]
    end

    order = fn ->
      for _ <- 1..3 do
        receive do
          step when step in [:read, :asked, :dial] -> step
        after
          0 -> nil
        end
      end
    end

    assert {:busy, %{pid: 4242}} = Attach.live(%{socket: socket, manifest: manifest}, opts.(0))
    assert order.() == [:read, :asked, :dial]
    assert :gen_tcp.accept(listener, 0) == {:error, :timeout}

    started = System.monotonic_time(:millisecond)
    assert {:busy, %{pid: 4242}} = Attach.live(%{socket: socket, manifest: manifest}, opts.(50))
    assert System.monotonic_time(:millisecond) - started < 1_500
    assert order.() == [:read, :asked, :dial]
    assert {:ok, greeted} = :gen_tcp.accept(listener, 0)
    :gen_tcp.close(greeted)
  end

  test "open_params names the conversation as the serve reads it" do
    params = Attach.open_params("/p", :latest, interactive: true)

    assert params == %{
             "project_root" => "/p",
             "conversation" => "latest",
             "approval_mode" => nil,
             "extra_read_roots" => [],
             "interactive" => true,
             "effort" => nil,
             "skip_held" => false
           }

    assert Attach.open_params("/p", :new)["conversation"] == "new"

    assert Attach.open_params("/p", "my title",
             approval_mode: "auto",
             extra_read_roots: ["/read"]
           ) ==
             %{
               "project_root" => "/p",
               "conversation" => "my title",
               "approval_mode" => "auto",
               "extra_read_roots" => ["/read"],
               "interactive" => false,
               "effort" => nil,
               "skip_held" => false
             }

    assert Attach.open_params("/p", :latest, effort: "high")["effort"] == "high"
    assert Attach.open_params("/p", :latest, skip_held: true)["skip_held"] == true
  end

  # GB4 (B07): only Home, the bare `--resume` picker and the settings-only
  # opening skip a held conversation; every named opening keeps Q3.
  test "skip_held is true only for Home, the picker and the settings-only latest" do
    assert PersistedSession.skip_held?(:latest, :home, false)
    assert PersistedSession.skip_held?(:latest, :picker, false)
    assert PersistedSession.skip_held?(:latest, nil, true)
    refute PersistedSession.skip_held?(:latest, nil, false)
    refute PersistedSession.skip_held?(:new, nil, false)
    refute PersistedSession.skip_held?(:new, nil, true)
    refute PersistedSession.skip_held?("7d01acff-1111-4111-8111-111111111111", nil, false)
    refute PersistedSession.skip_held?("my title", nil, true)

    # F101: the settings exception holds only without a conversation override.
    settings = %{"SWARM_SETTINGS_ONLY" => "1"}
    assert PersistedSession.attach_open_opts(:latest, nil, settings) == [skip_held: true]

    assert PersistedSession.attach_open_opts(
             :latest,
             nil,
             Map.put(settings, "SWARM_CONVERSATION", "")
           ) == [skip_held: true]

    assert PersistedSession.attach_open_opts(
             :latest,
             nil,
             Map.put(settings, "SWARM_CONVERSATION", "latest")
           ) == [skip_held: false]

    assert PersistedSession.attach_open_opts(:latest, nil, %{}) == [skip_held: false]
    # The bare picker does not depend on the override.
    assert PersistedSession.attach_open_opts(:latest, :picker, %{"SWARM_CONVERSATION" => "x"}) ==
             [skip_held: true]
  end

  test "client_effort reads NCODE_EFFORT, then SWARM_EFFORT, and only a level key" do
    assert Attach.client_effort(%{}) == nil
    assert Attach.client_effort(%{"SWARM_EFFORT" => "low"}) == "low"
    assert Attach.client_effort(%{"NCODE_EFFORT" => "  ", "SWARM_EFFORT" => "low"}) == "low"
    assert Attach.client_effort(%{"NCODE_EFFORT" => "xhigh", "SWARM_EFFORT" => "low"}) == "xhigh"

    assert Attach.client_effort(%{"NCODE_EFFORT" => "NOT A LEVEL", "SWARM_EFFORT" => "low"}) ==
             nil
  end

  @run "7d01acff-2222-4222-8222-222222222222"

  test "pending_checker opens a fresh greeted connection for each check (B33)" do
    serve =
      FakeServe.start(fn %{params: %{"run_id" => id}} -> pending(id == @run) end, events: self())

    {:ok, probe} = Attach.live(manifest!(serve))
    assert_connection([:hello])
    check = Attach.pending_checker(probe)

    for {id, expected} <- [
          {@run, true},
          {"7d01acff-0000-4000-8000-000000000000", false},
          {@run, true}
        ] do
      assert check.(id) == expected
      assert_connection([:hello, {:request, :run_pending}])
    end

    gone = Attach.pending_checker(%{probe | socket: Path.join(serve.dir, "gone.sock")})
    assert gone.(@run) == :unavailable
  end

  test "a cold bridge on run.pending answers on the first connection" do
    serve =
      FakeServe.start(fn %{operation: :run_pending} -> pending(true) end,
        hello: {:delay, 2_661},
        events: self()
      )

    assert Attach.pending_checker(serve).(@run) == true
    assert_connection([:hello, {:request, :run_pending}])
    refute_received {:fake_serve, _}
  end

  test "pending_checker tries a closed check once more (B33)" do
    calls = :counters.new(1, [])

    serve =
      FakeServe.start(
        fn _ ->
          :counters.add(calls, 1, 1)
          if :counters.get(calls, 1) == 1, do: :close, else: pending(true)
        end,
        events: self()
      )

    {:ok, probe} = Attach.live(manifest!(serve))
    assert_connection([:hello])
    assert Attach.pending_checker(probe).(@run) == true
    assert :counters.get(calls, 1) == 2
    assert_connection([:hello, {:request, :run_pending}])
    assert_connection([:hello, {:request, :run_pending}])
  end

  test "pending_checker answers :unavailable after exactly two closed tries (B33)" do
    calls = :counters.new(1, [])

    serve =
      FakeServe.start(
        fn _ ->
          :counters.add(calls, 1, 1)
          :close
        end,
        events: self()
      )

    {:ok, probe} = Attach.live(manifest!(serve))
    assert_connection([:hello])
    assert Attach.pending_checker(probe).(@run) == :unavailable
    assert :counters.get(calls, 1) == 2
    assert_connection([:hello, {:request, :run_pending}])
    assert_connection([:hello, {:request, :run_pending}])
  end

  test "pending_checker refuses a serve with another epoch without asking it (B33)" do
    calls = :counters.new(1, [])

    serve =
      FakeServe.start(
        fn _ ->
          :counters.add(calls, 1, 1)
          pending(true)
        end,
        events: self()
      )

    {:ok, probe} = Attach.live(manifest!(serve))
    assert_connection([:hello])

    other =
      Attach.pending_checker(%{probe | source_epoch: "7d01acff-0000-4000-8000-000000000000"})

    assert other.(@run) == :unavailable
    assert_connection([:hello])
    assert_connection([:hello])
    refute_received {:fake_serve, {:request, _}}
    assert :counters.get(calls, 1) == 0
  end

  test "invalid_request is a usage failure that echoes nothing; an overlong title never reaches the serve (R3)" do
    assert Attach.invalid_request() == %{
             status: 2,
             message: "These session options are not valid for ncode serve.",
             action:
               "Check the project path, the --add-dir folders and the --resume selection (an ID, or a title of at most 120 characters without control characters).",
             reason: :usage
           }

    assert Reasons.for_failure(Attach.invalid_request()) == "usage"

    serve = FakeServe.start(fn _ -> :close end, events: self())
    {:ok, client, _hello} = ServeClient.connect(serve.socket, serve.nonce)
    title = String.duplicate("t", 121)

    assert ServeClient.open_session(client, Attach.open_params("/p", title)) ==
             {:error, :invalid_request}

    ServeClient.close(client)
    assert_connection([:hello])
    refute_received {:fake_serve, {:request, _}}
  end

  test "session/1 is the shape run_ui and Headless read" do
    opened = %{
      nonce: String.duplicate("N", 43),
      source_epoch: "e",
      project_id: "p",
      project_root: "/p",
      conversation_id: "c",
      trusted: true,
      approval_mode: "full_access",
      notice: "hi",
      setup: :provider_required,
      open_settings: "providers",
      settings_mode: "light"
    }

    session = Attach.session(opened)
    assert session.settings_mode == "light"
    assert session.open_settings == "providers"
    assert session.project.id == "p"
    assert session.project.root_path == "/p"
    assert session.project.approval_mode == "full_access"
    assert %DateTime{} = session.project.trusted_at
    assert session.conversation.id == "c"
    assert session.notice == "hi"
    refute Attach.session(%{opened | trusted: false}).project.trusted_at
  end

  test "refusals read like the local ones" do
    rows = [{"7d01acff-1111-4111-8111-111111111111", "One"}]

    assert Attach.refusal(:conversation_ambiguous, %{count: 3, matches: rows}, "On") ==
             PersistedSession.resume_failure("On", {:ambiguous, 3, rows})

    assert Attach.refusal(:conversation_not_found, nil, "nothing") ==
             PersistedSession.resume_failure("nothing", :none)

    assert Reasons.for_failure(Attach.refusal(:capacity_exceeded, nil, :latest)) ==
             "session_unavailable"

    assert Attach.model_refusal().status == 2
    assert Reasons.for_failure(Attach.model_refusal()) == "usage"
    assert Attach.unavailable().status == 1
    assert Reasons.for_failure(Attach.unavailable()) == "session_unavailable"

    untrusted = Attach.refusal(:untrusted_approval, nil, :latest)
    assert untrusted.status == 3
    assert Reasons.for_failure(untrusted) == "untrusted_approval"

    busy = Attach.refusal(:conversation_busy, %{why: :open}, :latest)
    assert busy.status == 1
    assert busy.message =~ "open in another ncode session"
    assert Reasons.for_failure(busy) == "session_unavailable"
    queued = Attach.refusal(:conversation_busy, %{why: :queued}, :latest)
    assert queued.message =~ "queued prompts"

    effort = Attach.refusal(:effort_conflict, %{effort: "high"}, :latest)
    assert effort.status == 2
    assert effort.message =~ "high"
    assert Reasons.for_failure(effort) == "usage"

    assert Reasons.for_failure(Attach.refusal(:session_unavailable, nil, :latest)) ==
             "session_unavailable"

    assert Attach.plain_refusal().status == 2
    assert Reasons.for_failure(Attach.plain_refusal()) == "usage"

    # pass 89a capacity sweep: finished sessions no longer hold their slot
    # at the limit (the serve retires one), so the words do not ask to close
    # an attached session.
    assert Attach.refusal(:capacity_exceeded, nil, :latest) == %{
             status: 1,
             message: "ncode serve is at capacity for opening sessions.",
             action: "Try again once a running turn or another open ncode session has ended.",
             reason: :session_unavailable
           }

    typed = Attach.refusal(:session_unavailable, nil, :latest)

    assert typed == %{
             status: 1,
             message: "ncode serve could not open this session.",
             action: "Try again or check ncode serve status.",
             reason: :session_unavailable
           }

    refute typed == Attach.unavailable()
    assert Attach.refusal(:conversation_ambiguous, nil, "On") == typed

    assert Attach.unavailable() == %{
             status: 1,
             message: "ncode serve on this machine did not answer.",
             action:
               "Check it with ncode serve status; if it still does not answer, run ncode serve stop.",
             reason: :session_unavailable
           }

    assert Attach.version_failure("9.9.9") == %{
             status: 3,
             message: "ncode serve on this machine (version 9.9.9) speaks another protocol.",
             action:
               "Stop it with the ncode that started it, then start ncode serve again with this version.",
             reason: :serve_version_mismatch
           }

    assert Attach.version_failure(nil).message ==
             "ncode serve on this machine (version unknown) speaks another protocol."

    refute Attach.version_failure(nil).action =~ "ncode serve stop"
    assert Attach.unavailable().action =~ "run ncode serve stop"

    invalid = Attach.refusal(:invalid_project, nil, :latest)
    assert invalid == Words.session_failure(:invalid_project, :latest)
    assert invalid.status == 2
    assert invalid.message == "That project directory cannot be opened."
    assert Reasons.for_failure(invalid) == "invalid_project"

    id = "7d01acff-3333-4333-8333-333333333333"

    assert Attach.refusal(:conversation_not_found, nil, id) ==
             Words.session_failure(:conversation_not_found, id)

    for value <- [String.upcase(id), String.duplicate("a", 36), String.duplicate("-", 36)] do
      assert Attach.refusal(:conversation_not_found, nil, value) ==
               PersistedSession.resume_failure(value, :none)
    end
  end
end
