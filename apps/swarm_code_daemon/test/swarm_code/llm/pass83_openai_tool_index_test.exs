defmodule SwarmCode.LLM.Pass83OpenAIToolIndexTest do
  # pass 83 T-B6: some OpenAI-compatible gateways stream tool calls without an
  # `index`. Every such call used to land in slot 0, so two parallel calls
  # merged into one call with unparseable arguments and the turn was wasted.
  use ExUnit.Case, async: false

  alias SwarmCode.Domain.LLM.{OpenAI, ProviderCaps, Request}
  alias SwarmCode.Domain.Providers.Provider
  alias SwarmCode.Test.LoopbackHTTP, as: HTTP

  setup do
    ProviderCaps.reset()
    on_exit(&ProviderCaps.reset/0)
    :ok
  end

  defp serve(deltas) do
    frames =
      Enum.map(
        deltas,
        &HTTP.sse(%{"choices" => [%{"index" => 0, "delta" => %{"tool_calls" => &1}}]})
      ) ++
        [
          HTTP.sse(%{
            "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "tool_calls"}]
          }),
          "data: [DONE]\n\n"
        ]

    server = HTTP.start(fn socket, _request, _index -> HTTP.stream(socket, frames) end)
    on_exit(fn -> HTTP.stop(server) end)

    %Provider{
      id: "pass83-tool-index-#{System.unique_integer([:positive])}",
      name: "t",
      kind: "openai_compatible",
      base_url: server.url,
      api_key: "key-fixture"
    }
  end

  defp stream(provider) do
    request = %Request{
      provider: provider,
      model: "m",
      system: "sys",
      messages: [%{role: "user", content: "hi"}],
      tools: []
    }

    OpenAI.stream(request, fn _event -> :ok end)
  end

  defp call(id, name, args) do
    %{"id" => id, "type" => "function", "function" => %{"name" => name, "arguments" => args}}
  end

  defp args(text), do: %{"function" => %{"arguments" => text}}

  test "one delta with two complete un-indexed calls decodes to two calls" do
    provider =
      serve([
        [
          call("call_a", "read_file", ~s({"path":"a.ex"})),
          call("call_b", "read_file", ~s({"path":"b.ex"}))
        ]
      ])

    assert {:ok, result} = stream(provider)
    assert_received {:http_request, 1, %{method: "POST", path: "/chat/completions"}}

    assert result.tool_calls == [
             %{id: "call_a", name: "read_file", args: %{"path" => "a.ex"}},
             %{id: "call_b", name: "read_file", args: %{"path" => "b.ex"}}
           ]

    assert result.stop_reason == "tool_use"
  end

  test "un-indexed fragments follow the call their id opened" do
    provider =
      serve([
        [call("call_a", "read_file", "")],
        [args(~s({"pa))],
        [args(~s(th":"a.ex"}))],
        [call("call_b", "grep", ~s({"pat))],
        [args(~s(tern":))],
        [Map.put(args(~s("x"})), "id", "call_b")]
      ])

    assert {:ok, result} = stream(provider)
    assert_received {:http_request, 1, %{method: "POST", path: "/chat/completions"}}

    assert result.tool_calls == [
             %{id: "call_a", name: "read_file", args: %{"path" => "a.ex"}},
             %{id: "call_b", name: "grep", args: %{"pattern" => "x"}}
           ]
  end

  # REV-5 of the reference: interleaved un-indexed calls (a, b, a). The third
  # fragment carries a's id and goes back to a's slot, not a new nameless one.
  test "an un-indexed fragment with an earlier call's id returns to that call" do
    provider =
      serve([
        [call("call_a", "read_file", ~s({"pa))],
        [call("call_b", "grep", ~s({"pattern":"x"}))],
        [Map.put(args(~s(th":"a.ex"})), "id", "call_a")]
      ])

    assert {:ok, result} = stream(provider)
    assert_received {:http_request, 1, %{method: "POST", path: "/chat/completions"}}

    assert result.tool_calls == [
             %{id: "call_a", name: "read_file", args: %{"path" => "a.ex"}},
             %{id: "call_b", name: "grep", args: %{"pattern" => "x"}}
           ]
  end

  # A pin: green before and after. An integer index still names the slot.
  test "indexed fragments with a re-emitted id still merge into one call" do
    provider =
      serve([
        [Map.put(call("call_1", "read_file", ""), "index", 0)],
        [%{"index" => 0, "id" => "call_1", "function" => %{"arguments" => ~s({"pa)}}],
        [%{"index" => 0, "id" => "call_1", "function" => %{"arguments" => ~s(th":"a.ex"})}}]
      ])

    assert {:ok, result} = stream(provider)
    assert_received {:http_request, 1, %{method: "POST", path: "/chat/completions"}}
    assert result.tool_calls == [%{id: "call_1", name: "read_file", args: %{"path" => "a.ex"}}]
  end
end
