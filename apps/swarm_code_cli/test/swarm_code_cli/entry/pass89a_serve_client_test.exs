defmodule SwarmCodeCLI.Release.Pass89aServeClientTest do
  use ExUnit.Case, async: true
  alias SwarmCode.Protocol.{Scope, ServiceRequest}
  alias SwarmCodeCLI.Release.ServeClient
  alias SwarmCodeCLI.Test.FakeServe

  @run "7d01acff-2222-4222-8222-222222222222"
  @opened %{
    "status" => "opened",
    "nonce" => Base.url_encode64(:binary.copy(<<7>>, 32), padding: false),
    "source_epoch" => "7d01acff-7777-4777-8777-777777777777",
    "project_id" => "7d01acff-8888-4888-8888-888888888888",
    "project_root" => "/home/me/app",
    "conversation_id" => "7d01acff-9999-4999-8999-999999999999",
    "trusted" => true,
    "approval_mode" => "auto",
    "notice" => nil,
    "setup" => "provider_required",
    "open_settings" => "providers",
    "settings_mode" => "light"
  }
  @params %{
    "project_root" => "/home/me/app",
    "conversation" => "latest",
    "approval_mode" => nil,
    "extra_read_roots" => [],
    "interactive" => true,
    "effort" => nil
  }

  defp session(value),
    do: {:ok, %{"op" => "result", "response_kind" => "session", "value" => value}}

  defp pending_answer(%ServiceRequest{operation: :run_pending, params: %{"run_id" => id}}),
    do:
      {:ok,
       %{
         "op" => "result",
         "response_kind" => "run_pending",
         "value" => %{"pending" => id == @run}
       }}

  defp pending_body(pending),
    do: %{"op" => "result", "response_kind" => "run_pending", "value" => %{"pending" => pending}}

  defp elapsed_ms(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end

  defp eventually(fun, tries \\ 200)
  defp eventually(_fun, 0), do: false

  defp eventually(fun, tries) do
    if fun.() do
      true
    else
      receive after: (20 -> eventually(fun, tries - 1))
    end
  end

  test "connect greets with the nonce and answers the serve's epoch" do
    serve = FakeServe.start(fn _ -> :close end)
    assert {:ok, client, hello} = ServeClient.connect(serve.socket, serve.nonce)
    assert hello.source_epoch == serve.source_epoch
    assert hello.capabilities == [:session]
    ref = Process.monitor(client)
    assert :ok = ServeClient.close(client)
    assert_receive {:DOWN, ^ref, :process, ^client, _}, 2_000
  end

  test "a wrong nonce is refused and a missing socket is unavailable" do
    serve = FakeServe.start(fn _ -> :close end)
    assert {:error, :refused} = ServeClient.connect(serve.socket, String.duplicate("Z", 43))

    assert {:error, :unavailable} =
             ServeClient.connect(Path.join(serve.dir, "none.sock"), serve.nonce)
  end

  test "a serve that never answers the hello, or answers part of it, is unavailable within the deadline" do
    for hello <- [:stall, :stall_partial, :stall_partial_body] do
      serve = FakeServe.start(fn _ -> :close end, hello: hello)

      {ms, result} =
        elapsed_ms(fn -> ServeClient.connect(serve.socket, serve.nonce, timeout: 300) end)

      assert result == {:error, :unavailable}, inspect(hello)
      assert ms < 2_000, inspect({hello, ms})
    end
  end

  test "connect's one deadline covers the connect phase (B16)" do
    # The socket path is beyond the sun_path limit (107 bytes on macOS): the
    # connect attempt itself fails, so connect must answer in about the
    # deadline, never several times it.
    long = Path.join("/tmp", String.duplicate("n", 120) <> ".sock")

    {ms, result} =
      elapsed_ms(fn -> ServeClient.connect(long, String.duplicate("A", 43), timeout: 300) end)

    assert result == {:error, :unavailable}
    assert ms < 2_000
  end

  test "a hello_ok without the session capability or with another nonce is unavailable" do
    home = FakeServe.start(fn _ -> :close end, capabilities: [:home])
    assert {:error, :unavailable} = ServeClient.connect(home.socket, home.nonce)

    other = FakeServe.start(fn _ -> :close end, hello_nonce: String.duplicate("Q", 43))
    assert {:error, :unavailable} = ServeClient.connect(other.socket, other.nonce)
  end

  test "a hello_ok with another request id or with scope/sequence/time set is unavailable (B24)" do
    global = %Scope{kind: :global, id: nil, generation: 0}

    for opts <- [
          [hello_request_id: "7d01acff-0000-4000-8000-000000000000"],
          [hello_scope: global],
          [hello_sequence: 1],
          [hello_occurred_at: "2026-01-01T00:00:00Z"]
        ] do
      serve = FakeServe.start(fn _ -> :close end, opts)

      assert {:error, :unavailable} = ServeClient.connect(serve.socket, serve.nonce),
             inspect(opts)
    end
  end

  test "the owner leaving during the handshake ends the client" do
    serve = FakeServe.start(fn _ -> :close end, hello: :stall)
    test = self()

    owner =
      start_supervised!(
        {Task,
         fn ->
           ServeClient.connect(serve.socket, serve.nonce,
             timeout: 60_000,
             on_start: fn pid -> send(test, {:client, pid}) end
           )
         end},
        id: :owner
      )

    assert_receive {:client, client}, 2_000
    ref = Process.monitor(client)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^client, _}, 2_000
  end

  test "open_session decodes an opened session" do
    serve = FakeServe.start(fn %ServiceRequest{operation: :session_open} -> session(@opened) end)
    {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
    assert {:ok, opened} = ServeClient.open_session(client, @params)
    assert opened.nonce == @opened["nonce"]
    assert opened.source_epoch == @opened["source_epoch"]
    assert opened.conversation_id == @opened["conversation_id"]
    assert opened.trusted == true
    assert opened.approval_mode == "auto"
    assert opened.setup == :provider_required
    assert opened.open_settings == "providers"
    assert opened.settings_mode == "light"
  end

  test "a refusal keeps its reason and detail; an unknown reason is session_unavailable" do
    refused = %{
      "status" => "refused",
      "reason" => "conversation_ambiguous",
      "detail" => %{
        "count" => 2,
        "matches" => [%{"id" => "a1", "title" => "One"}, %{"id" => "a2", "title" => "Two"}]
      }
    }

    serve = FakeServe.start(fn _ -> session(refused) end)
    {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)

    assert {:error,
            {:refused, :conversation_ambiguous,
             %{count: 2, matches: [{"a1", "One"}, {"a2", "Two"}]}}} =
             ServeClient.open_session(client, @params)

    for {value, expected} <- [
          {%{"status" => "refused", "reason" => "weird", "detail" => nil},
           {:refused, :session_unavailable, nil}},
          {%{
             "status" => "refused",
             "reason" => "conversation_busy",
             "detail" => %{"why" => "queued"}
           }, {:refused, :conversation_busy, %{why: :queued}}},
          {%{
             "status" => "refused",
             "reason" => "conversation_busy",
             "detail" => %{"why" => "open"}
           }, {:refused, :conversation_busy, %{why: :open}}},
          {%{
             "status" => "refused",
             "reason" => "effort_conflict",
             "detail" => %{"effort" => "high"}
           }, {:refused, :effort_conflict, %{effort: "high"}}},
          {%{
             "status" => "refused",
             "reason" => "effort_conflict",
             "detail" => %{"effort" => nil}
           }, {:refused, :effort_conflict, %{effort: nil}}},
          {%{"status" => "refused", "reason" => "conversation_not_found", "detail" => nil},
           {:refused, :conversation_not_found, nil}}
        ] do
      other = FakeServe.start(fn _ -> session(value) end)
      {:ok, client, _} = ServeClient.connect(other.socket, other.nonce)
      assert {:error, ^expected} = ServeClient.open_session(client, @params)
    end
  end

  test "malformed refusal detail is unavailable, never silently nil or truncated (B21)" do
    malformed = [
      %{"status" => "refused", "reason" => "conversation_busy", "detail" => %{"why" => "later"}},
      %{"status" => "refused", "reason" => "conversation_busy", "detail" => "queued"},
      %{
        "status" => "refused",
        "reason" => "effort_conflict",
        "detail" => %{"effort" => String.duplicate("x", 25)}
      },
      %{"status" => "refused", "reason" => "effort_conflict", "detail" => %{"effort" => 3}},
      %{
        "status" => "refused",
        "reason" => "conversation_ambiguous",
        "detail" => %{
          "count" => 2,
          "matches" => [%{"id" => "a1", "title" => "One"}, %{"id" => 2, "title" => "Two"}]
        }
      },
      %{
        "status" => "refused",
        "reason" => "conversation_ambiguous",
        "detail" => %{
          "count" => 7,
          "matches" => for(n <- 1..7, do: %{"id" => "a#{n}", "title" => "T#{n}"})
        }
      },
      %{
        "status" => "refused",
        "reason" => "conversation_ambiguous",
        "detail" => %{"count" => 0, "matches" => []}
      },
      %{
        "status" => "refused",
        "reason" => "conversation_ambiguous",
        "detail" => %{
          "count" => 2,
          "matches" => [%{"id" => "a1", "title" => "One"}, %{"id" => "a2"}]
        }
      }
    ]

    for value <- malformed do
      serve = FakeServe.start(fn _ -> session(value) end)
      {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
      assert {:error, :unavailable} = ServeClient.open_session(client, @params), inspect(value)
    end
  end

  test "a malformed opened value is unavailable" do
    for bad <- [
          Map.put(@opened, "nonce", "short"),
          Map.put(@opened, "nonce", String.duplicate("!", 43)),
          Map.delete(@opened, "notice"),
          Map.delete(@opened, "settings_mode"),
          Map.put(@opened, "setup", "weird"),
          Map.put(@opened, "open_settings", "accounts"),
          Map.put(@opened, "trusted", "yes"),
          Map.put(@opened, "approval_mode", "sometimes"),
          Map.put(@opened, "extra", "field"),
          Map.delete(@opened, "project_id")
        ] do
      serve = FakeServe.start(fn _ -> session(bad) end)
      {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
      assert {:error, :unavailable} = ServeClient.open_session(client, @params), inspect(bad)
    end
  end

  test "settings_mode: nil stays nil, printable ASCII is kept, anything else within size becomes nil (B26, B59)" do
    for {value, expected} <- [
          {nil, nil},
          {"dark", "dark"},
          {"", nil},
          {"li\eght", nil},
          {"li\nht", nil},
          {String.duplicate("x", 20), nil},
          {123, nil}
        ] do
      serve = FakeServe.start(fn _ -> session(Map.put(@opened, "settings_mode", value)) end)
      {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
      assert {:ok, opened} = ServeClient.open_session(client, @params), inspect(value)
      assert opened.settings_mode == expected, inspect(value)
    end
  end

  test "a result without the v1 wrapper, or a wrong response_kind, is unavailable (B20)" do
    bad_bodies = [
      %{"response_kind" => "session", "value" => @opened},
      %{"op" => "other", "response_kind" => "session", "value" => @opened},
      %{"op" => "result", "response_kind" => "run_pending", "value" => @opened},
      %{"op" => "result", "response_kind" => "session", "value" => @opened, "extra" => 1}
    ]

    for body <- bad_bodies do
      serve = FakeServe.start(fn _ -> {:ok, body} end)
      {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
      assert {:error, :unavailable} = ServeClient.open_session(client, @params), inspect(body)
    end
  end

  test "a response with another nonce ends the client" do
    serve = FakeServe.start(fn _ -> session(@opened) end, reply_nonce: String.duplicate("W", 43))
    {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
    ref = Process.monitor(client)
    assert {:error, :unavailable} = ServeClient.open_session(client, @params)
    assert_receive {:DOWN, ^ref, :process, ^client, _}, 2_000
  end

  test "a reply with a non-global scope, a sequence, a time, or a non-result type ends the client (B24)" do
    global = %Scope{kind: :global, id: nil, generation: 0}

    for overrides <- [
          %{
            scope: %Scope{
              kind: :project,
              id: "7d01acff-8888-4888-8888-888888888888",
              generation: 0
            }
          },
          %{scope: nil},
          %{sequence: 1},
          %{occurred_at: "2026-01-01T00:00:00Z"},
          %{type: :ping}
        ] do
      serve = FakeServe.start(fn _ -> {:ok, pending_body(true), overrides} end)
      {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
      ref = Process.monitor(client)
      assert ServeClient.run_pending?(client, @run) == :unavailable, inspect(overrides)
      assert_receive {:DOWN, ^ref, :process, ^client, _}, 2_000
    end

    _ = global
  end

  test "an error frame settles its request as unavailable and the client keeps working (B24)" do
    error_body = %{
      "op" => "error",
      "code" => "deadline_expired",
      "message" => "request deadline has expired"
    }

    test = self()

    answer = fn
      %ServiceRequest{operation: :run_pending, params: %{"run_id" => @run}} ->
        send(test, :first_run_pending)
        {:error, error_body}

      %ServiceRequest{operation: :run_pending} ->
        {:ok, pending_body(false)}
    end

    serve = FakeServe.start(answer)
    {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
    assert ServeClient.run_pending?(client, @run) == :unavailable
    assert_received :first_run_pending
    assert Process.alive?(client)
    assert ServeClient.run_pending?(client, "7d01acff-0000-4000-8000-000000000000") == false
  end

  test "run_pending? answers true, false or :unavailable; a non-id is false" do
    serve = FakeServe.start(&pending_answer/1)
    {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
    assert ServeClient.run_pending?(client, @run) == true
    assert ServeClient.run_pending?(client, "7d01acff-0000-4000-8000-000000000000") == false
    assert ServeClient.run_pending?(client, "not-a-run") == false

    closing = FakeServe.start(fn _ -> :close end)
    {:ok, client, _} = ServeClient.connect(closing.socket, closing.nonce)
    assert ServeClient.run_pending?(client, @run) == :unavailable
  end

  test "run_pending? checks the id locally first, and a bad timeout is unavailable (B19)" do
    serve = FakeServe.start(&pending_answer/1)
    {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
    assert ServeClient.run_pending?(client, @run, 600_001) == :unavailable
    assert ServeClient.run_pending?(client, @run, 0) == :unavailable

    assert :ok = ServeClient.close(client)
    refute Process.alive?(client)
    assert ServeClient.run_pending?(client, "not-a-run") == false
    assert ServeClient.run_pending?(client, @run) == :unavailable
  end

  test "a malformed run.pending result is unavailable, never false (B20)" do
    for body <- [
          %{"response_kind" => "run_pending", "value" => %{"pending" => false}},
          %{"op" => "other", "response_kind" => "run_pending", "value" => %{"pending" => false}},
          %{"op" => "result", "response_kind" => "session", "value" => %{"pending" => false}},
          %{
            "op" => "result",
            "response_kind" => "run_pending",
            "value" => %{"pending" => false, "extra" => 1}
          },
          %{"op" => "result", "response_kind" => "run_pending", "value" => %{"pending" => "no"}},
          %{"op" => "result", "response_kind" => "run_pending", "value" => %{}}
        ] do
      serve = FakeServe.start(fn _ -> {:ok, body} end)
      {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
      assert ServeClient.run_pending?(client, @run) == :unavailable, inspect(body)
    end
  end

  test "a request past its deadline is :unavailable, a late reply is dropped, and the client keeps working (B17, B24)" do
    test = self()

    answer = fn
      %ServiceRequest{operation: :run_pending, params: %{"run_id" => @run}} ->
        {:delay, 400, {:ok, pending_body(true)}}

      %ServiceRequest{operation: :run_pending} ->
        send(test, {:answered, self()})
        {:ok, pending_body(false)}
    end

    serve = FakeServe.start(answer)
    {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
    {ms, reply} = elapsed_ms(fn -> ServeClient.run_pending?(client, @run, 200) end)
    assert reply == :unavailable
    assert ms < 2_000
    assert %{phase: :ready, pending: pending} = :sys.get_state(client)
    assert pending == %{}

    # The fake answers the late reply at ~400 ms; a fresh request then succeeds.
    assert ServeClient.run_pending?(client, "7d01acff-0000-4000-8000-000000000000") == false
    assert_received {:answered, _pid}
    assert Process.alive?(client)
  end

  test "at most 8 requests are in flight" do
    serve = FakeServe.start(fn _ -> :silent end)
    {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
    callers = start_supervised!({Task.Supervisor, []}, id: :callers)

    for _ <- 1..8,
        do:
          Task.Supervisor.async_nolink(callers, fn ->
            ServeClient.run_pending?(client, @run, 5_000)
          end)

    assert eventually(fn -> map_size(:sys.get_state(client).pending) == 8 end),
           "8 requests never got in flight"

    {ms, reply} = elapsed_ms(fn -> ServeClient.run_pending?(client, @run, 5_000) end)
    assert reply == :unavailable
    assert ms < 1_000
    # A non-UUID is false even on a saturated client (B19).
    assert ServeClient.run_pending?(client, "not-a-run") == false
  end

  test "a batch with a valid reply then a bad envelope settles each waiter exactly once (B22)" do
    test = self()

    batch =
      {:wait_for, test,
       {:batch,
        [
          {:ok, pending_body(true)},
          {:ok, pending_body(false), %{nonce: String.duplicate("W", 43)}}
        ]}}

    answer = fn %ServiceRequest{params: %{"run_id" => @run}} -> batch end

    serve = FakeServe.start(answer)
    {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)

    callers = start_supervised!({Task.Supervisor, []}, id: :batch_callers)

    first =
      Task.Supervisor.async_nolink(callers, fn ->
        ServeClient.run_pending?(client, @run, 5_000)
      end)

    second =
      Task.Supervisor.async_nolink(callers, fn ->
        ServeClient.run_pending?(client, @run, 5_000)
      end)

    assert_receive {:fake_serve_waiting, fake_pid, ref}, 2_000

    assert eventually(fn ->
             Process.alive?(client) and map_size(:sys.get_state(client).pending) == 2
           end)

    send(fake_pid, {:fake_serve_release, ref})

    results = [Task.await(first, 5_000), Task.await(second, 5_000)]
    assert true in results
    assert :unavailable in results
    refute Process.alive?(client)
  end

  test "an oversized outbound frame against the advertised limit is refused before send (B27)" do
    # A 43-byte limit cannot hold any session.open/run.pending frame; connect
    # still succeeds (the limit is only for outbound frames).
    serve = FakeServe.start(fn _ -> session(@opened) end, max_frame_bytes: 43)
    {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
    assert hello_limit(client) == 43
    assert {:error, :unavailable} = ServeClient.open_session(client, @params)
    assert ServeClient.run_pending?(client, @run) == :unavailable
    # Nothing was sent, so the client is still alive.
    assert Process.alive?(client)
  end

  defp hello_limit(client), do: :sys.get_state(client).frame_limit

  test "the client stops with its owner, and its status never shows the nonce" do
    serve = FakeServe.start(fn _ -> :close end)
    test = self()

    owner =
      start_supervised!(
        {Task,
         fn ->
           {:ok, client, _} = ServeClient.connect(serve.socket, serve.nonce)
           send(test, {:client, client})
           receive(do: (:go -> :ok))
         end},
        id: :owner
      )

    assert_receive {:client, client}
    {:status, _pid, _module, items} = :sys.get_status(client)
    refute inspect(items, limit: :infinity, printable_limit: :infinity) =~ serve.nonce
    ref = Process.monitor(client)
    send(owner, :go)
    assert_receive {:DOWN, ^ref, :process, ^client, _}, 2_000
  end

  test "status hides a nonce buffered in a partial frame, and redacts message/log (B18)" do
    serve = FakeServe.start(fn _ -> :close end, hello: :stall_partial_body)
    test = self()

    owner =
      start_supervised!(
        {Task,
         fn ->
           _result =
             ServeClient.connect(serve.socket, serve.nonce,
               timeout: 60_000,
               on_start: fn pid -> send(test, {:client, pid}) end
             )

           receive(do: (:go -> :ok))
         end},
        id: :owner
      )

    assert_receive {:client, client}, 2_000

    assert eventually(fn -> :sys.get_state(client).decoder.buffered_bytes > 0 end),
           "the partial hello body never reached the client's decoder"

    {:status, _pid, _module, items} = :sys.get_status(client)
    rendered = inspect(items, limit: :infinity, printable_limit: :infinity)
    refute rendered =~ serve.nonce
    assert rendered =~ "phase: :hello"
    assert rendered =~ "pending: 0"
    assert rendered =~ "decoder_buffered:"
    refute rendered =~ "buffer:"

    ref = Process.monitor(client)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^client, _}, 2_000

    # Callback shape: message/log, when present, are redacted and the allowlisted
    # state is the only state.
    status = %{
      pid: self(),
      module: ServeClient,
      state: %{phase: :ready, pending: %{}, nonce: serve.nonce, decoder: serve.nonce},
      message: serve.nonce,
      log: [serve.nonce]
    }

    projected = ServeClient.format_status(status)
    rendered = inspect(projected, limit: :infinity, printable_limit: :infinity)
    refute rendered =~ serve.nonce
    assert projected.state == %{phase: :ready, pending: 0, decoder_buffered: 0}
    assert projected.message == :redacted
    assert projected.log == :redacted
  end

  test "close on an already-down client is :ok (B23)" do
    dead =
      spawn(fn ->
        receive(do: (:never -> :ok))
      end)

    ref = Process.monitor(dead)
    Process.exit(dead, :kill)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}, 2_000
    assert ServeClient.close(dead) == :ok
  end
end
