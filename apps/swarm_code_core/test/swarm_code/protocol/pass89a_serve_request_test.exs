defmodule SwarmCode.Protocol.Pass89aServeRequestTest do
  use ExUnit.Case, async: true
  alias SwarmCode.Protocol.{Scope, ServiceHandshake, ServiceRequest}

  @global %Scope{kind: :global, id: nil, generation: 0}
  @conversation %Scope{
    kind: :conversation,
    id: "7d01acff-1111-4111-8111-111111111111",
    generation: 1
  }
  @run "7d01acff-2222-4222-8222-222222222222"
  @open %{
    "op" => "session.open",
    "timeout_ms" => 60_000,
    "project_root" => "/home/me/app",
    "conversation" => "latest",
    "approval_mode" => nil,
    "extra_read_roots" => [],
    "interactive" => true,
    "effort" => nil
  }

  test "session.open decodes in the global scope and needs the session capability" do
    assert {:ok, %ServiceRequest{operation: :session_open, params: params}} =
             ServiceRequest.decode(@open, @global)

    assert params["conversation"] == "latest"
    assert ServiceRequest.capability(:session_open, params) == :session
    assert ServiceRequest.capability_for_wire(@open) == :session
  end

  test "session.open is refused outside the global scope and with bad params" do
    assert {:error, _} = ServiceRequest.decode(@open, @conversation)
    assert {:error, _} = ServiceRequest.decode(Map.delete(@open, "interactive"), @global)

    for {key, bad} <- [
          {"project_root", "relative/path"},
          {"project_root", "/a\nb"},
          {"project_root", "/" <> String.duplicate("a", 4_096)},
          {"conversation", ""},
          {"conversation", "   "},
          {"conversation", String.duplicate("t", 121)},
          {"conversation", String.duplicate("会", 121)},
          {"conversation", "a\u0007b"},
          {"effort", ""},
          {"effort", "HIGH"},
          {"effort", String.duplicate("x", 25)},
          {"effort", 3},
          {"approval_mode", "yolo"},
          {"extra_read_roots", ["relative"]},
          {"extra_read_roots", ["/a", "/a"]},
          {"extra_read_roots", Enum.map(1..9, &"/r#{&1}")},
          {"interactive", "yes"}
        ] do
      assert {:error, _} = ServiceRequest.decode(Map.put(@open, key, bad), @global),
             inspect({key, bad})
    end
  end

  # GA2 (GA-23): every approval mode decodes and is preserved, and a full
  # set of eight distinct absolute read roots is accepted.
  test "session.open keeps each approval mode and eight distinct read roots" do
    for mode <- ["read_only", "auto", "full_access"] do
      assert {:ok, %ServiceRequest{operation: :session_open, params: params}} =
               ServiceRequest.decode(%{@open | "approval_mode" => mode}, @global)

      assert params["approval_mode"] == mode
    end

    roots = Enum.map(1..8, &"/r#{&1}")

    assert {:ok, %ServiceRequest{params: params}} =
             ServiceRequest.decode(%{@open | "extra_read_roots" => roots}, @global)

    assert params["extra_read_roots"] == roots
  end

  test "a stored title of 120 CJK graphemes and an effort key are accepted" do
    title = String.duplicate("会", 120)
    assert byte_size(title) == 360

    assert {:ok, %ServiceRequest{params: params}} =
             ServiceRequest.decode(
               %{@open | "conversation" => title, "effort" => "xhigh"},
               @global
             )

    assert params["conversation"] == title
    assert params["effort"] == "xhigh"
  end

  # GB4 (B07): `skip_held` is an optional boolean; absent is accepted.
  test "session.open takes an optional boolean skip_held" do
    for value <- [true, false, nil] do
      assert {:ok, %ServiceRequest{params: params}} =
               ServiceRequest.decode(Map.put(@open, "skip_held", value), @global)

      assert params["skip_held"] == value
    end

    assert {:ok, %ServiceRequest{params: params}} = ServiceRequest.decode(@open, @global)
    refute Map.has_key?(params, "skip_held")

    for bad <- ["true", 1, "yes", []] do
      assert {:error, _} =
               ServiceRequest.decode(Map.put(@open, "skip_held", bad), @global),
             inspect(bad)
    end
  end

  # E33: `queue` is an optional boolean on a dispatch; absent is accepted, and
  # an explicit queue request that refuses the queue is invalid.
  test "dispatch takes an optional boolean queue" do
    send = %{
      "op" => "dispatch",
      "timeout_ms" => 30_000,
      "action" => "send",
      "text" => "hello",
      "target" => %{"kind" => "main", "id" => nil},
      "attachment_refs" => []
    }

    assert {:ok, %ServiceRequest{operation: :dispatch_send, params: params}} =
             ServiceRequest.decode(send, @conversation)

    refute Map.has_key?(params, "queue")

    for value <- [true, false, nil] do
      assert {:ok, %ServiceRequest{params: params}} =
               ServiceRequest.decode(Map.put(send, "queue", value), @conversation)

      assert params["queue"] == value
    end

    for bad <- ["false", 0, "no", []] do
      assert {:error, _} =
               ServiceRequest.decode(Map.put(send, "queue", bad), @conversation),
             inspect(bad)
    end

    queue = %{send | "action" => "queue"}
    assert {:ok, _} = ServiceRequest.decode(Map.put(queue, "queue", true), @conversation)
    assert {:error, _} = ServiceRequest.decode(Map.put(queue, "queue", false), @conversation)
    # Another unknown key is still refused.
    assert {:error, _} = ServiceRequest.decode(Map.put(send, "wait", false), @conversation)

    request = %ServiceRequest{
      operation: :dispatch_send,
      params: send |> Map.drop(["op", "timeout_ms"]) |> Map.put("queue", false),
      timeout_ms: 30_000
    }

    assert {:ok, %{"op" => "dispatch", "queue" => false}} =
             ServiceRequest.encode(request, @conversation)
  end

  test "run.pending takes one run id in the global scope" do
    body = %{"op" => "run.pending", "timeout_ms" => 5_000, "run_id" => @run}
    assert {:ok, %ServiceRequest{operation: :run_pending}} = ServiceRequest.decode(body, @global)
    assert ServiceRequest.capability(:run_pending, %{}) == :session
    assert {:error, _} = ServiceRequest.decode(%{body | "run_id" => "nope"}, @global)
    assert {:error, _} = ServiceRequest.decode(body, @conversation)
  end

  test "encode round-trips both operations" do
    pending = %ServiceRequest{
      operation: :run_pending,
      params: %{"run_id" => @run},
      timeout_ms: 5_000
    }

    assert {:ok, %{"op" => "run.pending"}} = ServiceRequest.encode(pending, @global)

    open = %ServiceRequest{
      operation: :session_open,
      params: Map.drop(@open, ["op", "timeout_ms"]),
      timeout_ms: 60_000
    }

    assert {:ok, %{"op" => "session.open"}} = ServiceRequest.encode(open, @global)
  end

  test "the handshake knows the session capability" do
    assert {:ok, body} =
             ServiceHandshake.encode_hello_ok(%ServiceHandshake.HelloOk{
               source_epoch: "7d01acff-3333-4333-8333-333333333333",
               connection_id: "7d01acff-4444-4444-8444-444444444444",
               capabilities: [:session],
               max_frame_bytes: 1_048_576
             })

    assert body["capabilities"] == ["session"]

    assert {:ok, %ServiceHandshake.HelloOk{capabilities: [:session]}} =
             ServiceHandshake.decode_hello_ok(body)
  end
end
