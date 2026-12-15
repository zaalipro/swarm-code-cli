defmodule SwarmCode.Test.SocketKeeper do
  @moduledoc """
  pass 89a (T5-F16): owns a test's client sockets, so that they close after
  the Service the test started, not when the test process exits.

  A socket closes with its owner. Owned by the test process, a client socket
  closed as soon as the test body ended, outside `capture_log`, and the
  Service's connection logged `the client closed its connection` before the
  test supervisor stopped the Service. The keeper is started under the test
  supervisor before the Service, so it stops after it: the connections end
  with the Service first, and their sockets then close with no one to log
  it. The test still sends, receives and closes on the sockets it keeps
  (only `sendfile` is the owner's alone).
  """
  import ExUnit.Callbacks, only: [start_supervised!: 2]

  @key {__MODULE__, :keeper}

  @doc """
  Starts this test's keeper (once per test). Call it in the test process
  before the Service it connects to is started.
  """
  @spec start!() :: pid()
  def start! do
    case Process.get(@key) do
      keeper when is_pid(keeper) ->
        keeper

      nil ->
        keeper = start_supervised!({Agent, fn -> :socket_keeper end}, id: __MODULE__)
        Process.put(@key, keeper)
        keeper
    end
  end

  @doc "Gives `socket` to this test's keeper; answers the socket."
  @spec keep(port()) :: port()
  def keep(socket) do
    case Process.get(@key) do
      keeper when is_pid(keeper) ->
        :ok = :gen_tcp.controlling_process(socket, keeper)
        socket

      nil ->
        raise ArgumentError, "no SocketKeeper was started for this test"
    end
  end
end
