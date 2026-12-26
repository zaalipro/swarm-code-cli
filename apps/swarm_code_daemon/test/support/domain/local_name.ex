defmodule SwarmCode.Domain.Test.LocalName do
  @moduledoc """
  A host name that only this VM knows, for tests about a provider on the network.

  A loopback host is never waited for, so a test that serves from this machine asks for the
  server by a name that does not say so. While a test uses this, names come from this VM's own
  table only: one that is not there fails at once as `:nxdomain`, and nothing asks a DNS server.
  For `async: false` tests, since the table belongs to the VM.
  """

  @doc "Makes `name` resolve to 127.0.0.1 until the test ends."
  def up(name) do
    lookup = :inet_db.res_option(:lookup)
    :ok = :inet_db.set_lookup([:file])
    resolve(name)

    ExUnit.Callbacks.on_exit(fn ->
      :inet_db.del_host({127, 0, 0, 1})
      :inet_db.set_lookup(lookup)
    end)

    name
  end

  def resolve(name),
    do: :ok = :inet_db.add_host({127, 0, 0, 1}, [~c"localhost", String.to_charlist(name)])

  @doc "The name does not resolve any more, as on a Mac that has just woken up."
  def forget, do: :ok = :inet_db.del_host({127, 0, 0, 1})
end
