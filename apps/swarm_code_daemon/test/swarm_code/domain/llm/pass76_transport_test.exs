defmodule SwarmCode.Domain.LLM.Pass76TransportTest do
  @moduledoc """
  The synced LLM stack over real loopback HTTP, including the CLI behaviours
  the live runtime's frozen copy carried and the synced files keep as recorded
  provenance patches (cli020 L2, `notes/fix-L.md`): the exact call deadline on
  an owned transport, one hard cap across a call's re-attempts, the response
  byte ceiling, exact-key redaction, no URL or host in the logs, and a
  malformed event that fails the call.
  """
  use ExUnit.Case, async: false
  alias SwarmCode.Domain.LLM
  alias SwarmCode.Domain.LLM.{Request, Result}
  alias SwarmCode.Domain.Providers.Provider
  alias SwarmCode.Domain.Test.LoopbackHTTP, as: HTTP
  @moduletag :capture_log

  setup do
    LLM.ProviderCaps.reset()

    put_env(:llm_providers, %{
      "openai_compatible" => LLM.OpenAI,
      "anthropic" => LLM.Anthropic
    })

    on_exit(fn -> LLM.ProviderCaps.reset() end)
    :ok
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:swarm_code_daemon, key)
    Application.put_env(:swarm_code_daemon, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:swarm_code_daemon, key, old)
        :error -> Application.delete_env(:swarm_code_daemon, key)
      end
    end)
  end

  defp fixture(handler, kind \\ "openai_compatible", api_key \\ "fixture-private-key") do
    server = HTTP.start(handler)
    on_exit(fn -> HTTP.stop(server) end)

    provider = %Provider{
      # A 429 cools its provider id down for every caller; a shared id would
      # leak one test's cooldown into the next.
      id: "fixture-id-#{System.unique_integer([:positive])}",
      kind: kind,
      name: "fixture",
      base_url: server.url,
      api_key: api_key
    }

    %Request{
      provider: provider,
      model: "fixture-model",
      messages: [%{role: "user", content: "hello"}],
      effort: nil,
      deadline_ms: 10_000
    }
  end

  defp collect do
    owner = self()
    fn event -> send(owner, event) end
  end

  defp frame(delta, finish \\ nil),
    do: HTTP.sse(%{"choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => finish}]})

  test "real chunked HTTP assembles split text, reasoning, tool arguments and cached usage" do
    bytes =
      frame(%{"content" => "Hello ", "reasoning_content" => "Consider"}) <>
        frame(%{
          "content" => "world",
          "tool_calls" => [
            %{
              "index" => 0,
              "id" => "call-1",
              "function" => %{"name" => "read_file", "arguments" => "{\"path\":"}
            }
          ]
        }) <>
        frame(
          %{"tool_calls" => [%{"index" => 0, "function" => %{"arguments" => "\"hello.ex\"}"}}]},
          "tool_calls"
        ) <>
        HTTP.sse(%{
          "choices" => [],
          "usage" => %{
            "prompt_tokens" => 10,
            "completion_tokens" => 4,
            "prompt_tokens_details" => %{"cached_tokens" => 7}
          }
        }) <> "data: [DONE]\n\n"

    request =
      fixture(fn socket, _, _ ->
        HTTP.stream(socket, for(<<chunk::binary-size(1) <- bytes>>, do: chunk))
      end)

    assert {:ok, %Result{} = result} = LLM.stream(request, collect())
    assert result.text == "Hello world"
    assert result.reasoning == "Consider"

    assert result.tool_calls == [
             %{id: "call-1", name: "read_file", args: %{"path" => "hello.ex"}}
           ]

    assert result.usage == %{input: 10, output: 4, cache_read: 7}
    assert_received {:text_delta, "Hello "}
    assert_received {:http_request, 1, %{path: "/chat/completions", headers: headers, body: body}}
    assert headers["authorization"] == "Bearer fixture-private-key"
    assert Jason.decode!(body)["model"] == "fixture-model"
  end

  test "truncation retries real requests and resets partial output" do
    request =
      fixture(fn socket, _, n ->
        HTTP.stream(
          socket,
          if(n == 1,
            do: [frame(%{"content" => "Partial"})],
            else: [frame(%{"content" => "Complete"}, "stop")]
          )
        )
      end)

    assert {:ok, %Result{text: "Complete"}} = LLM.stream(request, collect())
    assert_received {:retry, 2, 5, "stream ended early"}
    assert_received {:text_reset}
    assert_received {:reasoning_reset}
    assert_received {:http_request, 2, _}
  end

  test "one-attempt streams cannot report success without a terminal marker" do
    request =
      fixture(fn socket, _, _ -> HTTP.stream(socket, [frame(%{"content" => "Partial"})]) end)

    assert {:error, message} = LLM.stream_once(request, collect())
    assert message =~ "stream ended early"
    refute_received {:retry, _, _, _}
  end

  test "invalid tool JSON remains a model-visible argument error" do
    request =
      fixture(fn socket, _, _ ->
        HTTP.stream(socket, [
          frame(
            %{
              "tool_calls" => [
                %{
                  "index" => 0,
                  "id" => "bad",
                  "function" => %{"name" => "write_file", "arguments" => "{broken"}
                }
              ]
            },
            "tool_calls"
          )
        ])
      end)

    assert {:ok, %Result{tool_calls: [call]}} = LLM.stream(request, nil)
    assert call.args == %{}
    assert is_binary(call.args_error)
    assert call.args_raw == "{broken"
  end

  test "401 is not retried and error bodies cannot echo credentials" do
    request = fixture(fn socket, _, _ -> HTTP.respond(socket, 401, "fixture-private-key") end)
    assert {:error, :unauthorized, message} = LLM.stream(request, collect())
    assert message =~ "Unauthorized (401)"
    refute message =~ "fixture-private-key"
    refute_received {:retry, _, _, _}
  end

  test "a removed model names itself, the provider and the way out, and is asked for once" do
    words = "unknown provider for model fixture-model"

    for {kind, status, body} <- [
          {"openai_compatible", 400,
           Jason.encode!(%{error: %{code: "model_not_found", message: words}})},
          {"openai_compatible", 404,
           Jason.encode!(%{error: %{message: "The model `fixture-model` does not exist"}})},
          {"anthropic", 400, words},
          {"anthropic", 404,
           Jason.encode!(%{
             type: "error",
             error: %{type: "not_found_error", message: "model: fixture-model"}
           })},
          {"anthropic", 400,
           Jason.encode!(%{
             type: "error",
             error: %{type: "not_found_error", message: "model: fixture-model"}
           })},
          {"openai_compatible", 400,
           Jason.encode!(%{
             error: %{message: ~s(The model "fixture-model" is not available from fixture.)}
           })}
        ] do
      request = fixture(fn socket, _, _ -> HTTP.respond(socket, status, body) end, kind)

      assert {:error, :model_missing, message} = LLM.stream(request, collect())

      assert message ==
               ~s(The model "fixture-model" is not available from fixture. ) <>
                 "Choose another model, then Retry. (HTTP #{status}: #{body})"

      # Whoever only has the sentence arrives at the same kind.
      assert LLM.Error.classify(nil, nil, message) == :model_missing

      assert_received {:http_request, 1, _}
      refute_received {:http_request, 2, _}
      refute_received {:retry, _, _, _}
    end
  end

  test "a wrong address keeps its own advice and is not taken for a removed model" do
    for kind <- ["openai_compatible", "anthropic"],
        body <- ["", ~s({"detail":"Not Found"}), "<html><a href=/models>Models</a></html>"] do
      request = fixture(fn socket, _, _ -> HTTP.respond(socket, 404, body) end, kind)

      assert {:error, :provider, message} = LLM.stream(request, collect())
      assert message == ~s(Not found (404\): check the base URL or model for provider "fixture")
    end
  end

  test "an address or a file that is missing beside a model keeps its own words" do
    file = "For model fixture-model, the attached file file-123 does not exist"
    address = "Invalid URL (POST /v1/models/chat/completions)"

    for {status, words, expected} <- [
          {400, file, "Bad request (400) from fixture: "},
          {404, address, ~s(Not found (404\): check the base URL or model for provider "fixture")}
        ],
        body <- [words, Jason.encode!(%{error: %{message: words}})] do
      request = fixture(fn socket, _, _ -> HTTP.respond(socket, status, body) end)

      assert {:error, :provider, message} = LLM.stream(request, collect())
      assert message == if(status == 400, do: expected <> body, else: expected)
    end
  end

  test "a removed model is asked for once, whatever status says so" do
    words = "unknown provider for model fixture-model, key fixture-private-key"

    for kind <- ["openai_compatible", "anthropic"], status <- [408, 409, 429, 500, 503, 529] do
      request =
        fixture(
          fn socket, _, n ->
            if n == 1,
              do: HTTP.respond(socket, status, words, [{"retry-after", "0"}]),
              else: HTTP.respond(socket, 400, "request number two")
          end,
          kind
        )

      assert {:error, :model_missing, message} = LLM.stream(request, collect())

      assert message ==
               ~s(The model "fixture-model" is not available from fixture. ) <>
                 "Choose another model, then Retry. (HTTP #{status}: " <>
                 "unknown provider for model fixture-model, key [REDACTED])"

      assert_received {:http_request, 1, _}
      refute_received {:http_request, 2, _}
      refute_received {:retry, _, _, _}
      # Nobody else of this provider has to wait for it.
      assert LLM.Gate.cooldown_until(request.provider.id) == nil
    end
  end

  test "a removed model at the front of a long error body is asked for once" do
    body =
      ~S({"error":{"message":"model \"fixture-model\" not found","diagnostic":") <>
        String.duplicate("x", 66_000) <> ~S("}})

    request = fixture(fn socket, _, _ -> HTTP.respond(socket, 503, body) end)

    assert {:error, :model_missing, message} = LLM.stream(request, collect())
    assert message =~ ~s(The model "fixture-model" is not available from fixture. )
    refute message =~ "xxx"
    refute_received {:retry, _, _, _}
    assert LLM.Gate.cooldown_until(request.provider.id) == nil
  end

  test "a busy provider that names the model is asked again" do
    for {status, words} <- [
          {429, "Rate limit reached for model fixture-model"},
          {503, "The model fixture-model is overloaded"},
          {429,
           ~s(The model "fixture-model" is not available from this provider until your ) <>
             "rate limit resets."},
          {503,
           ~s(The model "fixture-model" is not available from this server while it restarts.)}
        ] do
      request =
        fixture(fn socket, _, n ->
          if n == 1,
            do: HTTP.respond(socket, status, words, [{"retry-after", "0"}]),
            else: HTTP.stream(socket, [frame(%{"content" => "Ready"}, "stop")])
        end)

      assert {:ok, %Result{text: "Ready"}} = LLM.stream(request, collect())
      shown = "HTTP #{status}"
      assert_received {:retry, 2, 5, ^shown}
    end
  end

  test "a removed model whose name reads like a parameter does not cost another request" do
    for {kind, model} <- [
          {"anthropic", "fixture-opus-4-6-thinking"},
          {"openai_compatible", "unrecognized-reasoning_effort"}
        ] do
      request =
        fixture(
          fn socket, _, _ ->
            HTTP.respond(socket, 400, "unknown provider for model " <> model)
          end,
          kind
        )

      request = %{request | model: model, effort: "medium"}
      assert {:error, :model_missing, message} = LLM.stream(request, collect())
      assert message =~ model

      assert_received {:http_request, 1, _}
      refute_received {:http_request, 2, _}
      refute_received {:retry, _, _, _}
    end
  end

  test "a removed model reported inside a 200 has the same kind" do
    for error <- [
          %{"message" => "unknown provider for model fixture-model"},
          %{
            "code" => "model_not_found",
            "message" => "The model `fixture-model` does not exist."
          },
          %{"code" => "model_not_found", "message" => "No access", "status" => 404}
        ] do
      request =
        fixture(fn socket, _, _ -> HTTP.stream(socket, [HTTP.sse(%{"error" => error})]) end)

      assert {:error, :model_missing, message} = LLM.stream(request, collect())
      assert message == "fixture stream error: " <> error["message"]
      assert_received {:http_request, 1, _}
      refute_received {:http_request, 2, _}
    end
  end

  test "a removed model reported inside a 200 needs no code when its words are clear" do
    words = "The model `fixture-model` does not exist or you do not have access to it."

    for {kind, error} <- [
          {"openai_compatible", %{"type" => "invalid_request_error", "message" => words}},
          {"openai_compatible",
           %{"type" => "invalid_request_error", "code" => "bad_model", "message" => words}},
          {"openai_compatible", %{"message" => words}},
          {"anthropic", %{"type" => "invalid_request_error", "message" => words}},
          {"anthropic", %{"message" => words}}
        ] do
      request =
        fixture(fn socket, _, _ -> HTTP.stream(socket, [in_band_error(kind, error)]) end, kind)

      assert {:error, :model_missing, message} = LLM.stream(request, collect())
      assert message == "fixture stream error: " <> words
      assert_received {:http_request, 1, _}
      refute_received {:http_request, 2, _}
    end
  end

  test "the code of a removed model wins over a type that is usually worth another try" do
    error = %{
      "type" => "api_error",
      "code" => "model_not_found",
      "message" => "No such deployment"
    }

    for kind <- ["openai_compatible", "anthropic"] do
      request =
        fixture(
          fn socket, _, n ->
            if n == 1,
              do: HTTP.stream(socket, [in_band_error(kind, error)]),
              else: HTTP.respond(socket, 400, "request number two")
          end,
          kind
        )

      assert {:error, :model_missing, "fixture stream error: No such deployment"} =
               LLM.stream(request, collect())

      assert_received {:http_request, 1, _}
      refute_received {:http_request, 2, _}
      refute_received {:retry, _, _, _}
    end
  end

  defp in_band_error("anthropic", error),
    do: HTTP.event("error", %{"type" => "error", "error" => error})

  defp in_band_error(_openai, error), do: HTTP.sse(%{"error" => error})

  test "rate limiting retries then succeeds" do
    request =
      fixture(fn socket, _, n ->
        if n == 1,
          do: HTTP.respond(socket, 429, "busy", [{"retry-after", "0"}]),
          else: HTTP.stream(socket, [frame(%{"content" => "Ready"}, "stop")])
      end)

    assert {:ok, %Result{text: "Ready"}} = LLM.stream(request, collect())
    # cli020 fix S2: a retry that came from a status names it.
    assert_received {:retry, 2, 5, "HTTP 429"}
  end

  test "cross-origin redirects never deliver credentials or prompts to the target" do
    target = HTTP.start(fn socket, _, _ -> HTTP.respond(socket, 200, "unexpected") end)
    on_exit(fn -> HTTP.stop(target) end)

    request =
      fixture(
        fn socket, _, _ ->
          HTTP.respond(socket, 307, "", [{"location", target.url <> "/stolen"}])
        end,
        "anthropic"
      )

    assert {:error, _kind, message} = LLM.stream(request, nil)
    assert message =~ "Redirected (307)"
    assert_received {:http_request, 1, %{path: "/v1/messages"}}
    refute_receive {:http_request, _, %{path: "/stolen"}}, 100
  end

  test "model listing uses the real credentialed endpoint" do
    request =
      fixture(fn socket, _, _ ->
        HTTP.respond(socket, 200, Jason.encode!(%{"data" => [%{"id" => "actual-model"}]}), [
          {"content-type", "application/json"}
        ])
      end)

    assert {:ok, ["actual-model"]} = LLM.list_models(request.provider)
    assert_received {:http_request, 1, %{method: "GET", path: "/models"}}
  end

  test "model listing bounds oversized JSON responses" do
    put_env(:llm_max_response_bytes, 128)

    request =
      fixture(fn socket, _, _ ->
        HTTP.respond(
          socket,
          200,
          Jason.encode!(%{"data" => [%{"id" => String.duplicate("m", 256)}]}),
          [{"content-type", "application/json"}]
        )
      end)

    assert {:error, message} = LLM.list_models(request.provider)
    assert message =~ "response exceeded"
  end

  test "model listing redacts an arbitrary echoed credential" do
    request =
      fixture(fn socket, _, _ -> HTTP.respond(socket, 403, "fixture-private-key denied") end)

    assert {:error, message} = LLM.list_models(request.provider)
    assert message =~ "Forbidden"
    refute message =~ "fixture-private-key"
  end

  test "cancellation during retry backoff prevents the next request" do
    request =
      fixture(fn socket, _, _ -> HTTP.respond(socket, 429, "busy", [{"retry-after", "60"}]) end)

    request = %{request | deadline_ms: 120_000}
    owner = self()
    task = Task.async(fn -> LLM.stream(request, fn event -> send(owner, event) end) end)
    assert_receive {:retry, 2, 5, "HTTP 429"}, 2_000
    Task.shutdown(task, :brutal_kill)
    refute_receive {:http_request, 2, _}, 100
  end

  test "an idle stream observes a short call deadline" do
    request =
      fixture(fn socket, _, _ ->
        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\ncontent-type: text/event-stream\r\n\r\n"
        )

        :gen_tcp.recv(socket, 0, 3_000)
      end)

    started = System.monotonic_time(:millisecond)
    assert {:error, :timeout, _} = LLM.stream(%{request | deadline_ms: 50}, nil)
    assert System.monotonic_time(:millisecond) - started < 800
  end

  test "Anthropic streaming preserves signed thinking continuation and prompt cache usage" do
    frames = [
      HTTP.event("message_start", %{
        "message" => %{
          "usage" => %{
            "input_tokens" => 3,
            "cache_creation_input_tokens" => 2,
            "cache_read_input_tokens" => 5
          }
        }
      }),
      HTTP.event("content_block_start", %{
        "index" => 0,
        "content_block" => %{"type" => "thinking", "thinking" => ""}
      }),
      HTTP.event("content_block_delta", %{
        "index" => 0,
        "delta" => %{"type" => "thinking_delta", "thinking" => "Reason"}
      }),
      HTTP.event("content_block_delta", %{
        "index" => 0,
        "delta" => %{"type" => "signature_delta", "signature" => "signed-proof"}
      }),
      HTTP.event("content_block_stop", %{"index" => 0}),
      HTTP.event("content_block_start", %{
        "index" => 1,
        "content_block" => %{
          "type" => "tool_use",
          "id" => "tool-1",
          "name" => "read_file",
          "input" => %{}
        }
      }),
      HTTP.event("content_block_delta", %{
        "index" => 1,
        "delta" => %{"type" => "input_json_delta", "partial_json" => "{\"path\":\"code.ex\"}"}
      }),
      HTTP.event("content_block_stop", %{"index" => 1}),
      HTTP.event("message_delta", %{
        "delta" => %{"stop_reason" => "tool_use"},
        "usage" => %{"output_tokens" => 4}
      }),
      HTTP.event("message_stop", %{})
    ]

    request = fixture(fn socket, _, _ -> HTTP.stream(socket, frames) end, "anthropic")
    assert {:ok, %Result{} = result} = LLM.stream(request, collect())
    assert result.reasoning == "Reason"
    assert result.usage == %{input: 10, output: 4, cache_read: 5, cache_write: 2}

    assert [%{"thinking" => "Reason", "signature" => "signed-proof"}, %{"type" => "tool_use"}] =
             result.provider_blocks

    assert [%{args: %{"path" => "code.ex"}}] = result.tool_calls

    continuation = %{
      request
      | messages: [
          %{role: "user", content: "hello"},
          %{
            role: "assistant",
            content: result.text,
            tool_calls: result.tool_calls,
            provider_blocks: result.provider_blocks
          },
          %{
            role: "tool",
            tool_call_id: "tool-1",
            name: "read_file",
            content: "code",
            is_error: false
          }
        ]
    }

    assert {:ok, _} = LLM.stream(continuation, nil)
    assert_received {:http_request, 2, %{headers: headers, body: body}}
    assert headers["x-api-key"] == "fixture-private-key"
    wire = Jason.decode!(body)
    assistant = Enum.find(wire["messages"], &(&1["role"] == "assistant"))
    assert hd(assistant["content"])["signature"] == "signed-proof"
    assert List.last(wire["messages"])["content"] |> hd() |> Map.fetch!("tool_use_id") == "tool-1"
  end

  test "malformed event JSON before terminal marker fails instead of silently losing content" do
    request =
      fixture(fn socket, _, _ ->
        HTTP.stream(socket, ["data: {broken\n\n", "data: [DONE]\n\n"])
      end)

    assert {:error, message} = LLM.stream_once(request, nil)
    assert message =~ "invalid JSON"
  end

  test "the streaming response has a byte ceiling, including unterminated SSE" do
    put_env(:llm_max_response_bytes, 128)

    request =
      fixture(fn socket, _, _ ->
        HTTP.stream(socket, ["data: " <> String.duplicate("x", 256)])
      end)

    assert {:error, message} = LLM.stream_once(request, nil)
    assert message =~ "response exceeded"
  end

  test "an unterminated SSE event past the event ceiling fails the call cleanly (OpenAI)" do
    put_env(:llm_max_sse_event_bytes, 1_024)

    request =
      fixture(fn socket, _, _ ->
        HTTP.stream(socket, ["data: " <> String.duplicate("x", 600), String.duplicate("x", 600)])
      end)

    assert {:error, message} = LLM.stream_once(request, nil)
    assert message =~ "SSE event exceeded 1024 bytes"
    refute message =~ "response exceeded"
  end

  test "an unterminated SSE event past the event ceiling fails the call cleanly (Anthropic)" do
    put_env(:llm_max_sse_event_bytes, 1_024)

    request =
      fixture(
        fn socket, _, _ ->
          HTTP.stream(socket, ["data: " <> String.duplicate("x", 600), String.duplicate("x", 600)])
        end,
        "anthropic"
      )

    assert {:error, message} = LLM.stream_once(request, nil)
    assert message =~ "SSE event exceeded 1024 bytes"
  end

  test "a normal stream is unchanged under a small event ceiling" do
    put_env(:llm_max_sse_event_bytes, 1_024)

    request =
      fixture(fn socket, _, _ ->
        HTTP.stream(socket, [
          frame(%{"content" => "Hello "}),
          frame(%{"content" => "world"}, "stop"),
          "data: [DONE]\n\n"
        ])
      end)

    assert {:ok, %Result{text: "Hello world"}} = LLM.stream_once(request, nil)
  end

  test "transport relays callbacks on the caller and closes its socket if a callback raises" do
    owner = self()

    request =
      fixture(fn socket, _, _ ->
        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\ncontent-type: text/event-stream\r\n\r\n"
        )

        chunk = frame(%{"content" => "hello"})
        :gen_tcp.send(socket, [Integer.to_string(byte_size(chunk), 16), "\r\n", chunk, "\r\n"])
        send(owner, {:callback_socket, :gen_tcp.recv(socket, 0, 2_000)})
      end)

    assert_raise RuntimeError, "callback stopped", fn ->
      LLM.stream(request, fn _ ->
        assert self() == owner
        raise "callback stopped"
      end)
    end

    assert_receive {:callback_socket, {:error, :closed}}, 1_000
  end

  # Every message `fun` made this process receive from its transport, or send
  # to it, as `{:receive | :send, message}`.
  defp transport_messages(fun) do
    me = self()
    tracer = start_supervised!({Task, fn -> gather_messages([]) end})
    session = :trace.session_create(__MODULE__, tracer, [])
    1 = :trace.process(session, me, true, [:send, :receive])

    value =
      try do
        fun.()
      after
        ref = :trace.delivered(session, me)
        assert_receive {:trace_delivered, ^me, ^ref}, 5_000
        :trace.session_destroy(session)
      end

    send(tracer, {:gathered, me})
    assert_receive {:gathered, messages}, 5_000
    # It ends by itself; this makes room for the next one.
    stop_supervised(Task)
    {value, messages}
  end

  defp gather_messages(acc) do
    receive do
      # The loopback server's own report of the request it was sent.
      {:trace, _pid, :receive, {:http_request, _, _}} -> gather_messages(acc)
      {:trace, _pid, :receive, message} -> gather_messages([{:receive, message} | acc])
      {:trace, _pid, :send, message, _to} -> gather_messages([{:send, message} | acc])
      {:gathered, test} -> send(test, {:gathered, Enum.reverse(acc)})
    end
  end

  defp holding(messages, text) do
    for {_direction, message} <- messages,
        :binary.match(:erlang.term_to_binary(message), text) != :nomatch,
        do: message
  end

  test "neither the request nor the answer so far travels with a streamed chunk" do
    history = "the-history-of-this-conversation"

    for kind <- ["openai_compatible", "anthropic"] do
      frames =
        if kind == "anthropic" do
          delta = fn text ->
            HTTP.event("content_block_delta", %{
              "index" => 0,
              "delta" => %{"type" => "text_delta", "text" => text}
            })
          end

          [
            HTTP.event("content_block_start", %{
              "index" => 0,
              "content_block" => %{"type" => "text", "text" => ""}
            }),
            delta.("first-words"),
            for(n <- 1..20, do: delta.(" #{n}")),
            HTTP.event("message_stop", %{})
          ]
        else
          [
            frame(%{"content" => "first-words"}),
            for(n <- 1..20, do: frame(%{"content" => " #{n}"})),
            frame(%{}, "stop")
          ]
        end

      request =
        fixture(fn socket, _, _ -> HTTP.stream(socket, List.flatten(frames)) end, kind)

      request = %{request | messages: [%{role: "user", content: history}]}

      {result, messages} = transport_messages(fn -> LLM.stream(request, nil) end)

      assert {:ok, %Result{text: text}} = result
      assert text == "first-words" <> Enum.map_join(1..20, "", &" #{&1}")
      assert_received {:http_request, 1, %{body: body}}
      assert body =~ history

      # Twenty chunks and more came through, so there was something to look at.
      assert length(messages) >= 20
      assert holding(messages, history) == []
      # The first words arrive once and are never sent back and forth again.
      assert [_chunk] = holding(messages, "first-words")
    end
  end

  test "an error body, too, is read without the request travelling" do
    history = "the-history-of-this-conversation"
    request = fixture(fn socket, _, _ -> HTTP.respond(socket, 400, "bad thing") end)
    request = %{request | messages: [%{role: "user", content: history}]}

    {result, messages} = transport_messages(fn -> LLM.stream(request, nil) end)

    assert {:error, :provider, "Bad request (400) from fixture: bad thing"} = result
    assert messages != []
    assert holding(messages, history) == []
  end

  test "each answer of a redirect starts empty" do
    put_env(:llm_max_response_bytes, 40)
    again = [{"location", "/again"}]

    # Three answers of 20 bytes: together they are over the ceiling.
    request =
      fixture(fn socket, _, n ->
        if n < 3,
          do: HTTP.respond(socket, 307, "moved, moved, moved.", again),
          else: HTTP.respond(socket, 400, "the last one's words")
      end)

    assert {:error, :provider, "Bad request (400) from fixture: the last one's words"} =
             LLM.stream(request, nil)

    assert_received {:http_request, 3, %{path: "/again"}}

    # An empty last answer does not inherit the words of the one before it.
    request =
      fixture(fn socket, _, n ->
        if n == 1,
          do: HTTP.respond(socket, 307, "moved", again),
          else: HTTP.respond(socket, 400, "")
      end)

    assert {:error, :provider, "Bad request (400) from fixture: "} = LLM.stream(request, nil)

    listing =
      fixture(fn socket, _, n ->
        if n == 1,
          do: HTTP.respond(socket, 307, "moved", again),
          else: HTTP.respond(socket, 200, ~s({"data": [{"id": "m"}]}))
      end)

    assert {:ok, ["m"]} = LLM.list_models(listing.provider)
  end

  test "a keep-alive chunk cannot restart the no-progress deadline" do
    owner = self()

    request =
      fixture(fn socket, _, _ ->
        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\ncontent-type: text/event-stream\r\n\r\n"
        )

        Process.sleep(400)
        :gen_tcp.send(socket, "1\r\nx\r\n")
        send(owner, {:deadline_socket, :gen_tcp.recv(socket, 0, 2_000)})
      end)

    started = System.monotonic_time(:millisecond)
    assert {:error, :timeout, _} = LLM.stream(%{request | deadline_ms: 500}, nil)
    assert System.monotonic_time(:millisecond) - started < 750
    assert_receive {:deadline_socket, {:error, :closed}}, 500
  end

  test "semantic effort fallback shares the original deadline" do
    request =
      fixture(fn socket, _, n ->
        if n == 1 do
          Process.sleep(350)
          HTTP.respond(socket, 400, "unsupported reasoning_effort")
        else
          :gen_tcp.send(
            socket,
            "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\ncontent-type: text/event-stream\r\n\r\n"
          )

          :gen_tcp.recv(socket, 0, 2_000)
        end
      end)

    started = System.monotonic_time(:millisecond)
    # BUGS-49 gives every attempt its own idle window; the hard cap counts
    # from the start of the call (here `max_tokens: 1`, so the cap is the
    # deadline itself) and the effort re-attempt does not restart it.
    assert {:error, :timeout, _} =
             LLM.stream(%{request | deadline_ms: 500, effort: "medium", max_tokens: 1}, nil)

    assert System.monotonic_time(:millisecond) - started < 750
  end

  test "oversized error bodies cannot expose a credential prefix at the retention boundary" do
    request =
      fixture(fn socket, _, _ ->
        HTTP.respond(socket, 403, String.duplicate(" ", 65_530) <> "fixture-private-key denied")
      end)

    assert {:error, _kind, message} = LLM.stream(request, nil)
    assert message =~ "Forbidden (403)"
    refute message =~ ":  fixtur"
    assert message =~ "response body omitted"
  end

  test "error redaction precedes snippet truncation and includes short API keys" do
    for kind <- ["openai_compatible", "anthropic"], key <- ["fixture-private-key", "tiny"] do
      request =
        fixture(
          fn socket, _, _ ->
            HTTP.respond(socket, 403, String.duplicate("x", 290) <> key <> " denied")
          end,
          kind
        )

      request = %{request | provider: %{request.provider | api_key: key}}
      assert {:error, _kind, message} = LLM.stream(request, nil)
      refute message =~ String.slice(key, 0, 10)
      assert {:error, message} = LLM.list_models(request.provider)
      refute message =~ String.slice(key, 0, 10)
    end
  end

  test "credentialed same-origin redirects never log secret query values" do
    request =
      fixture(fn socket, _, n ->
        if n == 1 do
          HTTP.respond(socket, 307, "", [{"location", "/models?token=fixture-private-key"}])
        else
          HTTP.respond(socket, 200, ~s({"data": []}), [{"content-type", "application/json"}])
        end
      end)

    log =
      ExUnit.CaptureLog.capture_log([level: :debug], fn ->
        assert {:ok, []} = LLM.list_models(request.provider)
      end)

    refute log =~ "fixture-private-key"
  end

  test "cancelling the stream owner closes the socket and prevents retries" do
    owner = self()

    request =
      fixture(fn socket, _, _ ->
        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\ncontent-type: text/event-stream\r\n\r\n"
        )

        send(owner, :stream_open)
        send(owner, {:socket_after_cancel, :gen_tcp.recv(socket, 0, 3_000)})
      end)

    task = Task.async(fn -> LLM.stream(request, collect()) end)
    assert_receive :stream_open, 2_000
    Task.shutdown(task, :brutal_kill)
    assert_receive {:socket_after_cancel, {:error, :closed}}, 3_000
    refute_receive {:http_request, 2, _}, 100
  end

  test "a refused cross-origin redirect logs neither the target host nor its port" do
    target = HTTP.start(fn socket, _, _ -> HTTP.respond(socket, 200, "unexpected") end)
    on_exit(fn -> HTTP.stop(target) end)
    port = target.url |> URI.parse() |> Map.fetch!(:port) |> Integer.to_string()

    request =
      fixture(fn socket, _, _ ->
        HTTP.respond(socket, 302, "", [{"location", target.url <> "/elsewhere"}])
      end)

    log =
      ExUnit.CaptureLog.capture_log([level: :debug], fn ->
        assert {:error, _kind, message} = LLM.stream(request, nil)
        assert message =~ "Redirected (302)"
      end)

    assert log =~ "refused a cross-origin credentialed redirect"
    refute log =~ port
  end

  describe "pass76 fix-m3-sse" do
    # The heuristic `sk-…` mask stops at the `.`, so masking first would leave
    # `.secret-tail` of this key behind.
    @dotted_key "sk-test-fixture.secret-tail"

    test "an in-band error never leaves any part of the exact key (OpenAI)" do
      request =
        fixture(
          fn socket, _, _ ->
            HTTP.stream(socket, [
              HTTP.sse(%{"error" => %{"message" => "bad key #{@dotted_key} for you"}})
            ])
          end,
          "openai_compatible",
          @dotted_key
        )

      assert {:error, _kind, message} = LLM.stream(request, nil)
      refute message =~ "secret-tail"
      refute message =~ "fixture."
      assert message =~ "bad key"
    end

    test "an in-band error never leaves any part of the exact key (Anthropic)" do
      request =
        fixture(
          fn socket, _, _ ->
            HTTP.stream(socket, [
              HTTP.event("error", %{
                "error" => %{
                  "type" => "invalid_request_error",
                  "message" => "bad key #{@dotted_key} for you"
                }
              })
            ])
          end,
          "anthropic",
          @dotted_key
        )

      assert {:error, _kind, message} = LLM.stream(request, nil)
      refute message =~ "secret-tail"
      refute message =~ "fixture."
      assert message =~ "bad key"
    end

    for kind <- ["openai_compatible", "anthropic"] do
      test "an HTTP status body never leaves any part of the exact key (#{kind})" do
        request =
          fixture(
            fn socket, _, _ ->
              HTTP.respond(socket, 403, "denied #{@dotted_key} here")
            end,
            unquote(kind),
            @dotted_key
          )

        assert {:error, _kind, message} = LLM.stream(request, nil)
        refute message =~ "secret-tail"
        refute message =~ "fixture."
      end
    end

    for {kind, label} <- [{"openai_compatible", "OpenAI"}, {"anthropic", "Anthropic"}] do
      test "an SSE overflow on an open connection closes it, frees the slot and does not retry (#{label})" do
        put_env(:llm_max_sse_event_bytes, 1_024)
        owner = self()

        request =
          fixture(
            fn socket, _, n ->
              send(owner, {:attempt, n})
              HTTP.stream_open(socket, ["data: " <> String.duplicate("x", 600)])
              HTTP.stream_open(socket, [String.duplicate("x", 600)])
              send(owner, {:socket_after_overflow, :gen_tcp.recv(socket, 0, 5_000)})
            end,
            unquote(kind)
          )

        assert {:error, message} = LLM.stream_once(request, nil)
        assert message =~ "SSE event exceeded 1024 bytes"
        assert_receive {:socket_after_overflow, {:error, :closed}}, 5_000
        assert_received {:attempt, 1}
        refute_received {:attempt, 2}
        assert LLM.Gate.stats()[request.provider.id] in [nil, %{in_flight: 0, waiting: 0}]
      end

      test "an SSE overflow followed by a dropped connection is not retried into success (#{label})" do
        put_env(:llm_max_sse_event_bytes, 1_024)
        owner = self()

        good =
          if unquote(kind) == "anthropic",
            do: [
              HTTP.event("message_start", %{"message" => %{"usage" => %{}}}),
              HTTP.event("message_stop", %{})
            ],
            else: [frame(%{"content" => "fine"}, "stop"), "data: [DONE]\n\n"]

        request =
          fixture(
            fn socket, _, n ->
              send(owner, {:attempt, n})

              if n == 1 do
                HTTP.stream_open(socket, ["data: " <> String.duplicate("x", 600)])
                HTTP.stream_open(socket, [String.duplicate("x", 600)])
                :gen_tcp.close(socket)
              else
                HTTP.stream(socket, good)
              end
            end,
            unquote(kind)
          )

        assert {:error, message} = LLM.stream_once(request, nil)
        assert message =~ "SSE event exceeded 1024 bytes"
        refute_received {:attempt, 2}
      end
    end
  end
end
