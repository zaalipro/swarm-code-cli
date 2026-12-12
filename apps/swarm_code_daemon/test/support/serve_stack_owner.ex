defmodule SwarmCode.Test.ServeStackOwner do
  @moduledoc """
  pass 89a: the body of a test's `ncode serve` stack owner (a `Task` under the
  test supervisor). It starts the stack, tells `test` the result as
  `{:stack, result}`, and stops the stack when its supervisor ends it, so the
  stack is joined before the fixture Repo stops. Shared by the daemon's
  `serve/stack_test.exs` and the CLI's `entry/pass89a_attach_e2e_test.exs`.
  """

  alias SwarmCode.Daemon.Serve.Stack

  @spec own(pid(), keyword()) :: term()
  def own(test, opts) do
    Process.flag(:trap_exit, true)
    result = Stack.start(opts)
    send(test, {:stack, result})

    with {:ok, stack, _info} <- result do
      receive do
        {:EXIT, _supervisor, _reason} -> Stack.stop(stack)
      end
    end
  end
end
