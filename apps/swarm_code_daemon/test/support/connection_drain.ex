defmodule SwarmCode.Test.ConnectionDrain do
  @moduledoc """
  pass 89a: waits on a `Service.Connection`'s drain, shared by the daemon's
  admit suite and the CLI's bridge suite.
  """
  import ExUnit.Assertions, only: [flunk: 1]

  @doc "Polls `check` (every 20 ms, for at most 2 s) until it holds."
  def wait_until(check, tries \\ 100) do
    cond do
      check.() ->
        :ok

      tries > 0 ->
        receive do
        after
          20 -> wait_until(check, tries - 1)
        end

      true ->
        flunk("the condition never held")
    end
  end

  @doc "The connection's own flag. One that has already stopped never drained."
  def draining?(connection) do
    :sys.get_state(connection).draining
  catch
    :exit, _ -> flunk("the connection stopped instead of draining")
  end
end
