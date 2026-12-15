defmodule SwarmCodeCLI.Pass89aChildVMTest do
  # pass 89a (T8-F7 round 2): the child-VM reader's deadlines are absolute
  # even while output keeps arriving. The output is queued in the mailbox
  # before the read (a port's messages are plain messages to its owner), so
  # a reader that took queued messages past its deadline would read them
  # all, reach the late match or exit at their end, and pass.
  use ExUnit.Case, async: true

  alias SwarmCodeCLI.Test.ChildVM

  # An expired deadline must win even with 1 MiB ready to receive.
  @chunk :binary.copy("y\n", 512)

  defp child do
    armed = :atomics.new(1, [])
    :ok = :atomics.put(armed, 1, 1)
    %ChildVM{port: make_ref(), os_pid: 0, marker: "unused", armed: armed}
  end

  defp flood(port, last, chunks \\ 1024) do
    for _ <- 1..chunks, do: send(self(), {port, {:data, @chunk}})
    send(self(), last)
  end

  # GB0-F101: 4 MiB queued. Each message read copies up to 64 KiB of kept
  # output (and `output_until/3` scans it), so 4,096 of them take far longer
  # than a 1 ms deadline: it passes while the queue is being read. A reader
  # that checked its deadline only on entry would read on to the late match
  # or the late exit.
  @mid_read_chunks 4096

  defp queued, do: elem(Process.info(self(), :message_queue_len), 1)

  test "output_until/3 flunks at its deadline though output is still queued, before a late match" do
    child = child()
    flood(child.port, {child.port, {:data, "late match\n"}})

    assert_raise ExUnit.AssertionError, ~r/no "late match" from the VM/, fn ->
      ChildVM.output_until(child, "late match", 0)
    end

    assert queued() > 0
  end

  test "output_until/3 flunks at its deadline before a late exit" do
    child = child()
    flood(child.port, {child.port, {:exit_status, 0}})

    assert_raise ExUnit.AssertionError, ~r/no "never" from the VM/, fn ->
      ChildVM.output_until(child, "never", 0)
    end

    assert queued() > 0
  end

  test "exit_status/2 flunks at its deadline though output is still queued, before a late exit" do
    child = child()
    flood(child.port, {child.port, {:exit_status, 0}})

    assert_raise ExUnit.AssertionError, ~r/the VM did not end/, fn ->
      ChildVM.exit_status(child, 0)
    end

    assert queued() > 0
  end

  test "output_until/3 stops at a deadline that passes mid-read, before a late match" do
    child = child()
    flood(child.port, {child.port, {:data, "late match\n"}}, @mid_read_chunks)

    assert_raise ExUnit.AssertionError, ~r/no "late match" from the VM/, fn ->
      ChildVM.output_until(child, "late match", 1)
    end

    assert queued() > 0
  end

  test "exit_status/2 stops at a deadline that passes mid-read, before a late exit" do
    child = child()
    flood(child.port, {child.port, {:exit_status, 0}}, @mid_read_chunks)

    assert_raise ExUnit.AssertionError, ~r/the VM did not end/, fn ->
      ChildVM.exit_status(child, 1)
    end

    assert queued() > 0
    assert :atomics.get(child.armed, 1) == 1
  end

  test "within its deadline a reader takes the queued output and its end" do
    child = child()
    port = child.port
    send(self(), {port, {:data, "up\n"}})
    send(self(), {port, {:data, "bye\n"}})
    send(self(), {port, {:exit_status, 3}})

    assert ChildVM.output_until(child, "up", 5_000) =~ "up"
    assert :atomics.get(child.armed, 1) == 1
    assert {3, "bye\n"} = ChildVM.exit_status(child, 5_000)
    assert :atomics.get(child.armed, 1) == 0
  end
end
