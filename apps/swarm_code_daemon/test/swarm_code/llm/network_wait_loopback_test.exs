defmodule SwarmCode.LLM.NetworkWaitLoopbackTest do
  @moduledoc """
  The desktop's `llm/network_wait_test.exs` runs on Bypass, which this repository does not carry.
  This is its core on the loopback fixture: a provider that has answered before is waited for while
  its name does not resolve, without using up an attempt; one that never answered is not.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias SwarmCode.Domain.LLM
  alias SwarmCode.Domain.LLM.{Request, Result}
  alias SwarmCode.Domain.Providers.Provider
  alias SwarmCode.Domain.Test.LocalName
  alias SwarmCode.Test.LoopbackHTTP, as: HTTP

  @name "provider.test"

  setup do
    LLM.ProviderCaps.reset()
    LocalName.up(@name)
    before = for key <- [:llm_retry_sleep, :llm_providers], do: {key, env(key)}
    Application.put_env(:swarm_code_daemon, :llm_providers, %{"openai_compatible" => LLM.OpenAI})

    server = HTTP.start(fn socket, _request, _index -> ready(socket) end)

    on_exit(fn ->
      HTTP.stop(server)
      LLM.ProviderCaps.reset()

      for {key, value} <- before do
        case value do
          {:ok, value} -> Application.put_env(:swarm_code_daemon, key, value)
          :error -> Application.delete_env(:swarm_code_daemon, key)
        end
      end
    end)

    request = %Request{
      provider: %Provider{
        id: "network-#{System.unique_integer([:positive])}",
        kind: "openai_compatible",
        name: "fixture",
        base_url: String.replace(server.url, "127.0.0.1", @name),
        api_key: "fixture-key"
      },
      model: "m",
      messages: [%{role: "user", content: "hello"}],
      tools: []
    }

    %{request: request}
  end

  defp env(key), do: Application.fetch_env(:swarm_code_daemon, key)

  defp ready(socket) do
    choice = %{"index" => 0, "delta" => %{"content" => "Ready"}, "finish_reason" => "stop"}
    HTTP.stream(socket, [HTTP.sse(%{"choices" => [choice]}), "data: [DONE]\n\n"])
  end

  # The sleeps between two tries are this function instead: `fun.(n)` for the n-th of them.
  defp during_sleep(fun) do
    me = self()
    count = :counters.new(1, [])

    Application.put_env(:swarm_code_daemon, :llm_retry_sleep, fn ms ->
      :counters.add(count, 1, 1)
      send(me, {:slept, ms})
      fun.(:counters.get(count, 1))
    end)
  end

  defp collect do
    me = self()
    fn event -> send(me, {:event, event}) end
  end

  test "a lost network is waited for, and the line says so", c do
    assert {:ok, %Result{text: "Ready"}} = LLM.stream(c.request, nil)
    LocalName.forget()
    # More sleeps than a call has attempts.
    during_sleep(fn n -> if n == 7, do: LocalName.resolve(@name) end)

    assert {:ok, %Result{text: "Ready"}} = LLM.stream(c.request, collect())
    for _ <- 1..7, do: assert_received({:slept, _ms})
    refute_received {:slept, _ms}
    assert_received {:event, {:gate_wait, "waiting for the network · 29m left"}}
    refute_received {:event, {:retry, _, _, _}}
  end

  test "a provider that never answered is given up after its two tries", c do
    LocalName.forget()
    during_sleep(fn _n -> :ok end)

    assert {:error, :network, message} = LLM.stream(c.request, collect())
    assert message =~ "request failed after 2 attempts"
    assert_received {:event, {:retry, 2, 2, "network"}}
  end
end
