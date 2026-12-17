defmodule SwarmCodeCLI.Release.Pass89bProfileTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log
  alias SwarmCode.Test.{C020Backend, LoopbackHTTP, ServeStackOwner}
  alias SwarmCode.Daemon.Serve.{Stack, Sessions}
  alias SwarmCode.Domain.{Conversations, Providers, Projects}
  alias SwarmCodeCLI.Release.{Headless, ServeClient}
  import ExUnit.CaptureIO

  setup do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    world = C020Backend.setup_world("profile-#{suffix}")
    {:ok, root} = SwarmCode.Domain.Tools.Path.real_path(world.root)
    {:ok, project} = Projects.update(world.project, %{root_path: root})
    dir = Path.join("/tmp", "p89b-#{suffix}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    test = self()

    {:ok, %{socket: socket}} = SwarmCodeCLI.Release.Attach.paths(dir)
    File.mkdir_p!(Path.dirname(socket))
    File.chmod!(Path.dirname(socket), 0o700)

    opts = [
      socket_path: socket,
      version: "1.0.0",
      env: %{},
      grace_ms: 1_000
    ]

    info = start_stack(opts)

    server =
      LoopbackHTTP.start(fn socket, req, _ ->
        if req.method == "GET" do
          LoopbackHTTP.respond(
            socket,
            200,
            Jason.encode!(%{data: [%{id: "first"}, %{id: "next"}]}),
            [{"content-type", "application/json"}]
          )
        else
          body = Jason.decode!(req.body)
          send(test, {:model, body["model"], body["reasoning_effort"]})

          LoopbackHTTP.stream(socket, [
            LoopbackHTTP.sse(%{
              "choices" => [
                %{
                  "index" => 0,
                  "delta" => %{"content" => "remote answer"},
                  "finish_reason" => "stop"
                }
              ]
            })
          ])
        end
      end)

    on_exit(fn -> LoopbackHTTP.stop(server) end)
    slot = %{"provider" => Ecto.UUID.generate(), "model" => "first", "effort" => "high"}

    provider = %{
      "id" => slot["provider"],
      "name" => "Test",
      "kind" => "openai_compatible",
      "base_url" => server.url <> "/v1",
      "source" => "local",
      "levels" => %{}
    }

    request = %{
      "epoch" => info.source_epoch,
      "root" => root,
      "id" => Ecto.UUID.generate(),
      "revision" => 0,
      "change" => Ecto.UUID.generate(),
      "chat" => slot,
      "worker" => slot,
      "providers" => [provider],
      "secrets" => [],
      "variables" => "APP_LABEL=hello=world",
      "remove" => []
    }

    %{info: info, root: root, project: project, request: request, home: dir, opts: opts}
  end

  defp start_stack(opts) do
    test = self()

    start_supervised!(
      Supervisor.child_spec({Task, fn -> ServeStackOwner.own(test, opts) end},
        id: :stack_owner,
        shutdown: Stack.stop_budget_ms() + 1_000
      )
    )

    assert_receive {:stack, {:ok, _stack, info}}, 10_000
    info
  end

  test "a restarted service binds a fresh profile only to the exact saved chat in its folder",
       c do
    assert {:ok, %{"profile" => old}} = apply_profile(c.info, c.request)
    assert Jason.decode!(turn(c, old, "new"))["state"] == "done"
    assert_received {:opened, id}
    assert_received {:model, _, _}
    stop_supervised!(:stack_owner)
    info = start_stack(c.opts)
    refute info.source_epoch == c.info.source_epoch
    restarted = %{c | info: info}
    assert turn(restarted, old, id) =~ "not_started"
    refute_received {:opened, _}

    req =
      Map.merge(c.request, %{
        "id" => Ecto.UUID.generate(),
        "epoch" => info.source_epoch,
        "change" => Ecto.UUID.generate(),
        "resume" => id
      })

    assert {:ok, %{"profile" => ref, "resume" => ^id}} = apply_profile(info, req)
    assert {:error, "stale"} = apply_profile(info, %{req | "epoch" => c.info.source_epoch})

    assert {:error, "stale"} =
             apply_profile(info, %{
               req
               | "id" => Ecto.UUID.generate(),
                 "root" => Path.dirname(c.root)
             })

    assert {:error, "stale"} =
             apply_profile(info, %{
               req
               | "id" => Ecto.UUID.generate(),
                 "resume" => Ecto.UUID.generate()
             })

    assert turn(restarted, ref, "new") =~ "not_started"
    refute_received {:opened, _}
    refute_received {:model, _, _}
    assert Jason.decode!(turn(restarted, ref, id))["conversation_id"] == id
    assert_received {:opened, ^id}
    assert_received {:model, "first", "high"}
    assert length(Conversations.list_messages(id)) == 4
    assert Providers.list() == []
  end

  alias SwarmCodeCLI.Test.ChildVM

  defp client(c, action) do
    entry = ~s|SwarmCodeCLI.Release.main(["managed-v1", "#{action}"])|

    ChildVM.start(System.find_executable("elixir"), ChildVM.code_path() ++ ["-e", entry, "--"], [
      {"HOME", c.home}
    ])
  end

  defp frame(child, data) do
    bytes = if is_map(data), do: Jason.encode!(data), else: data

    true =
      Port.command(child.port, [String.pad_leading(to_string(byte_size(bytes)), 8, "0"), bytes])
  end

  defp event(output) do
    ["ncode-v1:" <> json] = String.split(output, "\n", trim: true)
    Jason.decode!(json)
  end

  test "the real release entry reads separate byte frames and opens the chat before reading a UTF-8 prompt",
       c do
    epoch = c.info.source_epoch
    assert {0, status} = ChildVM.exit_status(client(c, "status"), 10_000)
    assert %{"state" => "running", "epoch" => ^epoch, "protocol" => 1} = event(status)
    apply = client(c, "apply")
    assert %{"ready" => ^epoch} = event(ChildVM.output_until(apply, "\n", 10_000))
    frame(apply, %{c.request | "variables" => "APP_LABEL=🌿 café"})
    assert {0, answer} = ChildVM.exit_status(apply, 10_000)
    assert %{"profile" => profile, "names" => ["APP_LABEL"]} = event(answer)
    refute answer =~ "café"
    turn = client(c, "turn")
    assert %{"ready" => ^epoch} = event(ChildVM.output_until(turn, "\n", 10_000))
    frame(turn, %{"profile" => profile, "root" => c.root, "conversation" => "new"})
    assert %{"opened" => id} = event(ChildVM.output_until(turn, "\n", 10_000))
    assert Conversations.list_messages(id) == []
    refute_received {:model, _, _}
    frame(turn, "🌿 hello\nsecond line")
    assert {0, output} = ChildVM.exit_status(turn, 20_000)
    assert_received {:model, "first", "high"}

    assert %{"state" => "done", "text" => "remote answer", "conversation_id" => ^id} =
             Jason.decode!(output)

    assert Enum.any?(Conversations.list_messages(id), &(&1.content == "🌿 hello\nsecond line"))
    assert Providers.list() == []
  end

  defp apply_profile(info, req) do
    {:ok, client, _} = ServeClient.connect(info.socket, info.nonce)

    try do
      ServeClient.profile(client, req)
    after
      ServeClient.close(client)
    end
  end

  test "diagnostics never render the profile's environment or credential slots", c do
    p = %{
      c.request
      | "secrets" => [%{"slot" => c.request["chat"]["provider"], "value" => "synthetic-key"}]
    }

    shown =
      inspect(
        %SwarmCode.Protocol.ServiceRequest{operation: :profile, params: p, timeout_ms: 5000},
        limit: :infinity
      )

    refute shown =~ "synthetic-key"
    refute shown =~ "hello=world"
  end

  test "termination while awaiting a private frame exits with the signal status", c do
    child = client(c, "apply")
    assert %{"ready" => _} = event(ChildVM.output_until(child, "\n", 10_000))
    assert {:os_pid, pid} = Port.info(child.port, :os_pid)
    assert pid == child.os_pid
    assert {_, 0} = System.cmd("/bin/kill", ["-TERM", to_string(pid)])
    assert {143, _} = ChildVM.exit_status(child, 10_000)
    assert Sessions.count(c.info.sessions) == 0
  end

  test "capacity reclaims only idle profiles and never loses the active conversation", c do
    first = %{c.request | "variables" => ""}
    assert {:ok, %{"profile" => ref}} = apply_profile(c.info, first)
    assert Jason.decode!(turn(c, ref, "new"))["state"] == "done"
    assert_received {:opened, cid}

    idle = %{first | "id" => Ecto.UUID.generate()}
    assert {:ok, _} = apply_profile(c.info, idle)

    for _ <- 1..63 do
      req = %{first | "id" => Ecto.UUID.generate(), "change" => Ecto.UUID.generate()}
      assert {:ok, _} = apply_profile(c.info, req)
    end

    assert {:error, "expired"} = apply_profile(c.info, Map.take(idle, ~w(epoch root id)))

    assert {:ok, %{"conversation" => ^cid}} =
             apply_profile(c.info, Map.take(first, ~w(epoch root id)))

    assert Jason.decode!(turn(c, ref, cid))["state"] == "done"
  end

  test "an existing remote provider is selected by its ID without any Mac key", c do
    [p] = c.request["providers"]

    {:ok, remote} =
      Providers.create(%{
        name: "Remote studio",
        kind: p["kind"],
        base_url: p["base_url"],
        models: ["first"]
      })

    assert {:ok, %{"existing" => existing}} =
             SwarmCodeCLI.Release.Managed.status(fn -> {:running, c.info} end, "session")

    fingerprint =
      :crypto.hash(:sha256, [p["kind"], 0, p["base_url"]]) |> Base.encode16(case: :lower)

    assert existing == [%{"id" => remote.id, "endpoint" => fingerprint}]
    slot = %{c.request["chat"] | "provider" => remote.id}
    row = %{p | "source" => "existing", "id" => remote.id}
    req = %{c.request | "providers" => [row], "chat" => slot, "worker" => slot}
    assert {:ok, %{"profile" => ref}} = apply_profile(c.info, req)
    assert Jason.decode!(turn(c, ref, "new"))["state"] == "done"
    assert_received {:model, "first", "high"}
    assert [^remote] = Providers.list()
  end

  test "managed launcher speaks a bounded stdin-only protocol and refuses a stopped service", c do
    alias SwarmCodeCLI.Release.Managed
    probe = fn -> {:running, c.info} end

    assert {:ok, %{"state" => "running", "epoch" => epoch, "protocol" => 1}} =
             Managed.status(probe, "session")

    assert epoch == c.info.source_epoch
    assert {:ok, %{"state" => "stopped"}} = Managed.status(fn -> :stopped end, "session")
    assert {:error, "busy"} = Managed.status(fn -> :unknown end, "session")
    {:ok, io} = StringIO.open("00000002{}00000003abc")
    assert {:ok, "{}"} = Managed.read_frame(io, 2)
    assert :error = Managed.read_frame(io, 2)
    StringIO.close(io)
    {:ok, input} = StringIO.open("00000003ab")
    assert :error = Managed.read_frame(input, 3)
    StringIO.close(input)
  end

  defp turn(c, ref, conversation) do
    test = self()

    capture_io(fn ->
      code =
        Headless.managed(
          c.info,
          c.root,
          conversation,
          ref,
          fn id ->
            send(test, {:opened, id})
            "a plain question"
          end,
          route_logs: false
        )

      send(test, {:code, code})
    end)
  end

  test "providerless serve validates the actual endpoint without writing settings, pins the chat before dispatch and switches only the next turn",
       c do
    assert function_exported?(Code.ensure_loaded!(ServeClient), :profile, 2)
    assert Providers.list() == []
    assert {:ok, %{"protocol" => 1}} = apply_profile(c.info, %{"epoch" => c.info.source_epoch})

    assert {:ok, %{"profile" => ref, "names" => ["APP_LABEL"], "chat" => chat} = receipt} =
             apply_profile(c.info, c.request)

    assert chat == c.request["chat"]
    assert {:ok, ^receipt} = apply_profile(c.info, c.request)
    assert {:ok, ^receipt} = apply_profile(c.info, Map.put(ref, "root", c.root))
    assert Sessions.count(c.info.sessions) == 0
    assert Providers.list() == []
    refute inspect(receipt) =~ "hello=world"
    refute_received {:model, _, _}
    output = turn(c, ref, "new")
    assert_received {:opened, id}
    assert_received {:code, 0}
    assert_received {:model, "first", "high"}

    assert %{"state" => "done", "text" => "remote answer", "conversation_id" => ^id} =
             Jason.decode!(output)

    assert Conversations.get!(id).chat_provider_id == nil
    assert Providers.list() == []
    assert turn(c, ref, "new") =~ "not_started"
    refute_received {:opened, _}

    replacement = %{
      c.request
      | "revision" => 1,
        "change" => Ecto.UUID.generate(),
        "variables" => "",
        "secrets" => [],
        "chat" => %{chat | "model" => "next", "effort" => "low"}
    }

    assert {:error, "model_missing"} =
             apply_profile(c.info, put_in(replacement, ["chat", "model"], "missing"))

    assert {:ok, %{"profile" => next, "names" => ["APP_LABEL"]}} =
             apply_profile(c.info, replacement)

    assert next["revision"] == 2
    probe = Map.take(c.request, ~w(epoch id root))

    assert {:ok, %{"profile" => ^next, "names" => ["APP_LABEL"], "conversation" => ^id} = current} =
             apply_profile(c.info, probe)

    assert map_size(current) == 3
    assert {:error, "stale"} = apply_profile(c.info, %{probe | "root" => Path.dirname(c.root)})
    assert {:error, "stale"} = apply_profile(c.info, c.request)
    assert turn(c, ref, id) =~ "not_started"
    refute_received {:opened, _}
    assert Jason.decode!(turn(c, next, id))["text"] == "remote answer"
    assert_received {:opened, ^id}
    assert_received {:model, "next", "low"}
    assert Providers.list() == []
  end

  test "a different service, root, missing effort, protected variable or plaintext key fails closed",
       c do
    for {request, why} <- [
          {%{c.request | "epoch" => Ecto.UUID.generate()}, "stale"},
          {%{c.request | "root" => c.root <> "/missing"}, "folder"},
          {put_in(c.request, ["worker", "effort"], "not_offered"), "effort"},
          {%{c.request | "variables" => "PATH=canary"}, "variables"},
          {%{
             c.request
             | "secrets" => [%{"slot" => c.request["chat"]["provider"], "value" => "fake-canary"}]
           }, "endpoint"}
        ] do
      assert {:error, ^why} = apply_profile(c.info, request)
    end

    assert Providers.list() == []
    refute_received {:model, _, _}
  end
end
