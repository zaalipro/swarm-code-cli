defmodule SwarmCodeCLI.Release.Pass89aBridgeTest do
  @moduledoc """
  pass 89a: `ncode bridge` against loopback peers, stalling stdio devices
  and a real `SwarmCode.Daemon.Service` (this file crosses into the daemon:
  it is listed in `r1019_app_boundary_test.exs`).
  """
  use ExUnit.Case, async: true
  @moduletag :capture_log
  import ExUnit.CaptureLog
  import SwarmCode.Test.ConnectionDrain
  alias SwarmCode.Protocol.{Frame, FrameDecoder, Message, Scope, ServiceHandshake, ServiceRequest}
  alias SwarmCodeCLI.Release.Bridge

  @global %Scope{kind: :global, id: nil, generation: 0}

  setup do
    # Random, not VM-local: `System.unique_integer/1` restarts small in every
    # VM, so a folder a killed run left behind would collide on the next run.
    {:ok, _} = Application.ensure_all_started(:crypto)
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    dir = Path.join("/tmp", "p89b-#{:os.getpid()}-#{suffix}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{path: Path.join(dir, "daemon.sock")}
  end

  # `exit_on_close: false`: a peer that reads the bridge's EOF still sends
  # what it has queued before its own close (by default the EOF closes the
  # socket at once and drops that output).
  defp listen(path) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        {:ifaddr, {:local, path}},
        active: false,
        packet: :raw,
        exit_on_close: false
      ])

    on_exit(fn -> :gen_tcp.close(listener) end)
    listener
  end

  # A peer that sends back whatever it reads, and closes after the bridge's
  # end of input; `connections` peers in turn.
  defp echo_server(path, connections \\ 1) do
    listener = listen(path)

    start_supervised!(
      {Task,
       fn ->
         for _ <- 1..connections do
           {:ok, socket} = :gen_tcp.accept(listener)
           echo(socket)
         end
       end},
      id: make_ref()
    )
  end

  defp echo(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, bytes} ->
        :ok = :gen_tcp.send(socket, bytes)
        echo(socket)

      {:error, _} ->
        :gen_tcp.close(socket)
    end
  end

  # A peer that runs `fun` on the accepted socket.
  defp peer(path, fun) do
    listener = listen(path)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listener)
         fun.(socket)
       end},
      id: make_ref()
    )
  end

  # Reads one whole frame from the socket.
  defp recv_frame(socket) do
    {:ok, <<length::32>> = header} = :gen_tcp.recv(socket, 4, 5_000)
    {:ok, body} = :gen_tcp.recv(socket, length, 5_000)
    header <> body
  end

  # Every byte until the socket closes.
  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, bytes} -> recv_all(socket, acc <> bytes)
      {:error, _} -> acc
    end
  end

  # An IO device that serves `bytes` and answers a read it cannot fill
  # whole never (a stalled ssh), or, as output, never answers a write.
  defp device(mode, bytes \\ <<>>),
    do: start_supervised!({Task, fn -> serve_io(mode, bytes) end}, id: make_ref())

  defp serve_io(mode, bytes) do
    receive do
      {:io_request, from, ref, {:setopts, _opts}} ->
        send(from, {:io_reply, ref, :ok})
        serve_io(mode, bytes)

      {:io_request, from, ref, :getopts} ->
        send(from, {:io_reply, ref, [binary: true, encoding: :latin1]})
        serve_io(mode, bytes)

      {:io_request, from, ref, {:get_chars, _encoding, _prompt, count}}
      when mode == :input and byte_size(bytes) >= count ->
        <<chunk::binary-size(count), rest::binary>> = bytes
        send(from, {:io_reply, ref, chunk})
        serve_io(mode, rest)

      {:io_request, _from, _ref, _stalled} ->
        serve_io(mode, bytes)
    end
  end

  # A dial the test watches: it tells `test`, then answers like an absent serve.
  defp dial_probe(test) do
    fn _address, _port, _options, _timeout ->
      send(test, :dialed)
      {:error, :enoent}
    end
  end

  # An input device that serves `bytes` like a latin1 StringIO (at most the
  # count asked for, so a read of 10 with 3 bytes left returns those 3) and
  # tells `test` the count of each read. Once empty it answers :eof (`:eof`,
  # the default) or leaves the read unanswered (`:stall`, a stdin that stops).
  defp counted(test, bytes, at_end \\ :eof),
    do: start_supervised!({Task, fn -> counted_io(test, bytes, at_end) end}, id: make_ref())

  defp counted_io(test, bytes, at_end) do
    receive do
      {:io_request, from, ref, {:setopts, _opts}} ->
        send(from, {:io_reply, ref, :ok})
        counted_io(test, bytes, at_end)

      {:io_request, from, ref, :getopts} ->
        send(from, {:io_reply, ref, [binary: true, encoding: :latin1]})
        counted_io(test, bytes, at_end)

      {:io_request, _from, _ref, {:get_chars, _encoding, _prompt, count}}
      when bytes == <<>> and at_end == :stall ->
        send(test, {:read, count})
        receive(do: (:never -> :ok))

      {:io_request, from, ref, {:get_chars, _encoding, _prompt, count}} ->
        send(test, {:read, count})
        take = min(count, byte_size(bytes))
        <<chunk::binary-size(take), rest::binary>> = bytes
        send(from, {:io_reply, ref, if(take == 0, do: :eof, else: chunk)})
        counted_io(test, rest, at_end)
    end
  end

  # The {:read, count} messages received so far, in order.
  defp collect_reads(acc \\ []) do
    receive do
      {:read, count} -> collect_reads([count | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # An input device that adds each `{delay_ms, bytes}` step to what it can
  # serve once the delay (counted from the step before) has passed, answers a
  # read with what it has, at most the count asked for (a pipe's short read),
  # and answers :eof once the last step is served and read. A `{:manual,
  # bytes}` step is served only when the test sends the device `:step`.
  defp paced(steps),
    do: start_supervised!({Task, fn -> paced_io(next_step(steps), <<>>, nil) end}, id: make_ref())

  defp next_step([{:manual, _bytes} | _] = steps), do: steps

  defp next_step([{delay, _bytes} | _] = steps) do
    Process.send_after(self(), :step, delay)
    steps
  end

  defp next_step([]), do: []

  defp paced_io(steps, buffer, waiting) do
    receive do
      :step ->
        [{_delay, bytes} | rest] = steps
        answer(next_step(rest), buffer <> bytes, waiting)

      {:io_request, from, ref, {:setopts, _opts}} ->
        send(from, {:io_reply, ref, :ok})
        paced_io(steps, buffer, waiting)

      {:io_request, from, ref, :getopts} ->
        send(from, {:io_reply, ref, [binary: true, encoding: :latin1]})
        paced_io(steps, buffer, waiting)

      {:io_request, from, ref, {:get_chars, _encoding, _prompt, count}} ->
        answer(steps, buffer, {from, ref, count})
    end
  end

  defp answer(steps, buffer, nil), do: paced_io(steps, buffer, nil)

  defp answer([], <<>>, {from, ref, _count}) do
    send(from, {:io_reply, ref, :eof})
    paced_io([], <<>>, nil)
  end

  defp answer(steps, <<>>, waiting), do: paced_io(steps, <<>>, waiting)

  defp answer(steps, buffer, {from, ref, count}) do
    take = min(count, byte_size(buffer))
    <<chunk::binary-size(take), rest::binary>> = buffer
    send(from, {:io_reply, ref, chunk})
    paced_io(steps, rest, nil)
  end

  # An output device that tells `test` each write and answers it only on
  # `:release` (a pipe whose reader is slow).
  defp gated_output(test),
    do: start_supervised!({Task, fn -> gated_io(test) end}, id: make_ref())

  defp gated_io(test) do
    receive do
      {:io_request, from, ref, {:setopts, _opts}} ->
        send(from, {:io_reply, ref, :ok})

      {:io_request, from, ref, :getopts} ->
        send(from, {:io_reply, ref, [binary: true, encoding: :latin1]})

      {:io_request, from, ref, {:put_chars, _encoding, chars}} ->
        send(test, {:writing, self(), IO.iodata_to_binary(chars)})
        receive(do: (:release -> send(from, {:io_reply, ref, :ok})))
    end

    gated_io(test)
  end

  # A device that refuses byte mode: every setopts fails and it says it is unicode.
  defp refusing, do: start_supervised!({Task, fn -> refusing_io() end}, id: make_ref())

  defp refusing_io do
    receive do
      {:io_request, from, ref, {:setopts, _opts}} ->
        send(from, {:io_reply, ref, {:error, :enotsup}})

      {:io_request, from, ref, :getopts} ->
        send(from, {:io_reply, ref, [binary: false, encoding: :unicode]})

      {:io_request, from, ref, _other} ->
        send(from, {:io_reply, ref, {:error, :request}})
    end

    refusing_io()
  end

  # An output device whose every write fails with a reason that holds the
  # bytes it was given (the canary).
  defp leaking_output,
    do: start_supervised!({Task, fn -> leaking_io() end}, id: make_ref())

  defp leaking_io do
    receive do
      {:io_request, from, ref, {:setopts, _opts}} ->
        send(from, {:io_reply, ref, :ok})

      {:io_request, from, ref, :getopts} ->
        send(from, {:io_reply, ref, [binary: true, encoding: :latin1]})

      {:io_request, from, ref, {:put_chars, encoding, chars}} ->
        send(from, {:io_reply, ref, {:error, {:put_chars, encoding, chars}}})
    end

    leaking_io()
  end

  defp frame(body), do: <<byte_size(body)::32, body::binary>>

  defp run(path, input, opts \\ []) do
    input =
      if is_binary(input), do: elem(StringIO.open(input, encoding: :latin1), 1), else: input

    output =
      Keyword.get_lazy(opts, :output, fn -> elem(StringIO.open("", encoding: :latin1), 1) end)

    {:ok, error} = StringIO.open("")

    code =
      Bridge.run(
        [socket_path: path, input: input, output: output, error: error, route_logs: false] ++
          Keyword.delete(opts, :output)
      )

    text =
      if is_pid(output) and Keyword.has_key?(opts, :output),
        do: nil,
        else: elem(StringIO.contents(output), 1)

    {code, text, elem(StringIO.contents(error), 1)}
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {result, System.monotonic_time(:millisecond) - started}
  end

  # Runs the bridge in a supervised caller of its own; the result comes back
  # as {:bridged, {code, stdout_text, stderr_text}}.
  defp bridge_task(path, input, opts) do
    test = self()

    start_supervised!(
      {Task, fn -> send(test, {:bridged, run(path, input, opts)}) end},
      id: make_ref()
    )
  end

  defp flush_armed(coordinator) do
    receive do
      {:bridge, ^coordinator, :armed} -> flush_armed(coordinator)
    after
      0 -> :ok
    end
  end

  describe "frames both ways" do
    test "frames go to the socket whole and its bytes come back unchanged", c do
      echo_server(c.path)
      bytes = frame("hello") <> frame(:binary.copy(<<0, 255, 10, 13>>, 20_000))
      assert {0, ^bytes, ""} = run(c.path, bytes)
    end

    test "a frame of exactly 1 MiB goes through", c do
      echo_server(c.path)
      bytes = frame(:binary.copy(<<7>>, 1_048_576))
      assert {0, ^bytes, ""} = run(c.path, bytes)
    end

    test "stdin and stdout that start in unicode carry bytes unchanged", c do
      echo_server(c.path)
      bytes = frame(<<0, 255, 128, 10, 13, 200>>)
      {:ok, input} = StringIO.open(bytes)
      {:ok, output} = StringIO.open("")
      assert {0, nil, ""} = run(c.path, input, output: output)
      assert StringIO.contents(output) == {"", bytes}
    end

    test "a stdin that refuses byte mode is 1 and never dials", c do
      test = self()
      assert {1, _, _} = run(c.path, refusing(), dial: dial_probe(test))
      refute_received :dialed
    end

    test "a stdout that refuses byte mode is 1", c do
      echo_server(c.path)
      assert {1, nil, _} = run(c.path, frame("hi"), output: refusing())
    end
  end

  describe "the first frame" do
    test "a bad, empty or cut first frame is 1 and never dials", c do
      test = self()

      for {bytes, reads} <- [
            {<<1_048_577::32>> <> "x", [1, 1, 1, 1]},
            {<<0::32>>, [1, 1, 1, 1]},
            {<<10::32, "abc">>, [1, 1, 1, 1, 10, 7]}
          ] do
        assert {1, "", _} = run(c.path, counted(test, bytes), dial: dial_probe(test))
        assert collect_reads() == reads
        refute_received :dialed
      end
    end

    test "an empty stdin is 0 and never dials", c do
      test = self()
      assert {0, "", ""} = run(c.path, "", dial: dial_probe(test))
      refute_received :dialed
    end

    test "a stalled body is cut partial_ms after its last bytes", c do
      test = self()

      bridge_task(c.path, counted(test, <<10::32, "abc">>, :stall),
        partial_ms: 250,
        dial: dial_probe(test)
      )

      for count <- [1, 1, 1, 1, 10] do
        assert_receive {:read, ^count}, 5_000
      end

      assert_receive {:read, 7}, 5_000
      t0 = System.monotonic_time(:millisecond)
      assert_receive {:bridged, {1, _, _}}, 5_000
      assert (System.monotonic_time(:millisecond) - t0) in 180..1_500
      refute_received :dialed
    end

    test "one header byte and then nothing is cut after partial_ms", c do
      test = self()
      bridge_task(c.path, counted(test, <<0>>, :stall), partial_ms: 250, dial: dial_probe(test))
      assert_receive {:read, 1}, 5_000
      assert_receive {:read, 1}, 5_000
      t0 = System.monotonic_time(:millisecond)
      assert_receive {:bridged, {1, _, _}}, 5_000
      assert (System.monotonic_time(:millisecond) - t0) in 180..1_500
      refute_received :dialed
    end

    test "a frame whose bytes keep coming is not cut, however long it takes", c do
      echo_server(c.path)

      input =
        paced([{0, <<0, 0>>}, {120, <<0, 8>>}, {120, "ab"}, {120, "cdef"}, {120, "gh"}])

      {result, elapsed} = timed(fn -> run(c.path, input, partial_ms: 400) end)
      expected = frame("abcdefgh")
      assert {0, ^expected, ""} = result
      assert elapsed > 400
    end
  end

  describe "later frames" do
    for tail <- [<<0::32>>, <<10::32, "abc">>] do
      @tail tail
      test "a bad second frame (#{inspect(tail)}) is 1 and none of it reaches the serve", c do
        test = self()
        input = paced([{0, frame("one")}, {:manual, @tail}])

        peer(c.path, fn socket ->
          first = recv_frame(socket)
          send(test, {:peer_got_first, first})
          send(test, {:peer_bytes, first <> recv_all(socket, <<>>)})
        end)

        bridge_task(c.path, input, [])
        assert_receive {:peer_got_first, first}, 5_000
        assert first == frame("one")
        send(input, :step)
        assert_receive {:bridged, {1, _, _}}, 5_000
        assert_receive {:peer_bytes, bytes}, 5_000
        assert bytes == frame("one")
      end
    end
  end

  describe "replies" do
    test "a stalled stdout holds the socket and the drain bound ends the bridge with 1", c do
      echo_server(c.path)
      stalled = device(:output)

      {result, elapsed} =
        timed(fn -> run(c.path, frame("hello"), output: stalled, drain_ms: 200) end)

      assert {1, nil, _} = result
      assert elapsed < 5_000
    end

    # Release each matching prefix, leaving only the final write blocked.
    defp hold_last_write(out, expected) do
      assert_receive {:writing, ^out, written}, 5_000
      size = byte_size(written)
      assert size > 0
      assert <<^written::binary-size(size), rest::binary>> = expected

      if rest != "" do
        send(out, :release)
        hold_last_write(out, rest)
      end
    end

    # The serve sends `reply` and closes while stdin is still open; the
    # bridge's stdout holds the last write until the test has seen the close, so
    # the socket is not read again and stdin's EOF finds a serve that has
    # already closed its side (the half-close answers :enotconn on macOS and
    # BSD). The close is then read and judged with the bytes before it.
    for {name, reply, code, split?} <- [
          {"a complete reply then the serve's close is exit 0", <<2::32, "ok">>, 0, false},
          {"a complete reply split after the header then the serve's close is exit 0",
           <<2::32, "ok">>, 0, true},
          {"a reply cut by the serve's close is exit 1", <<10::32, "abc">>, 1, false}
        ] do
      @split split?
      @reply reply
      @code code
      test "#{name}, also when stdin ends after the close", c do
        test = self()
        reply = @reply

        peer =
          peer(c.path, fn socket ->
            _ = recv_frame(socket)

            if @split do
              <<header::binary-size(4), body::binary>> = reply
              :ok = :gen_tcp.send(socket, header)

              receive do
                :send_body -> :ok = :gen_tcp.send(socket, body)
              end
            else
              :ok = :gen_tcp.send(socket, reply)
            end

            :ok = :gen_tcp.close(socket)
            send(test, :peer_closed)
          end)

        input = paced([{0, frame("hi")}, {:manual, <<>>}])
        out = gated_output(test)
        # Neither partial-frame timeout may decide the close-order test.
        bridge_task(c.path, input, output: out, observer: test, partial_ms: 60_000)

        if @split do
          <<header::binary-size(4), body::binary>> = reply
          hold_last_write(out, header)
          send(out, :release)
          send(peer, :send_body)
          hold_last_write(out, body)
        else
          hold_last_write(out, reply)
        end

        assert_receive :peer_closed, 5_000
        send(input, :step)
        assert_receive {:bridge, _coordinator, {:input_end, result}}, 5_000

        if match?({:unix, :darwin}, :os.type()),
          do: assert(result == {:error, :enotconn}),
          else: assert(result in [:ok, {:error, :enotconn}])

        refute_received {:bridged, _}
        send(out, :release)
        code = @code
        assert_receive {:bridged, {^code, nil, ""}}, 5_000
        refute_received {:writing, ^out, _}
      end
    end

    test "a reply header that arrives in pieces is read on and forwarded whole", c do
      test = self()

      peer(c.path, fn socket ->
        send(test, {:peer, self()})
        _ = recv_frame(socket)
        :ok = :gen_tcp.send(socket, <<0, 0>>)
        receive(do: (:rest -> :ok))
        :ok = :gen_tcp.send(socket, <<0, 5, "hello">>)
        receive(do: (:close -> :gen_tcp.close(socket)))
      end)

      bridge_task(c.path, device(:input, frame("hi")), observer: test, partial_ms: 5_000)
      assert_receive {:peer, peer}, 5_000
      assert_receive {:bridge, coordinator, :armed}, 5_000
      assert_receive {:bridge, ^coordinator, :armed}, 5_000
      send(peer, :rest)
      assert_receive {:bridge, ^coordinator, :armed}, 5_000
      send(peer, :close)
      assert_receive {:bridged, {0, <<0, 0, 0, 5, "hello">>, ""}}, 5_000
    end

    for {name, partial} <- [{"header", <<0, 0>>}, {"body", <<10::32, "abc">>}] do
      @partial partial
      test "a reply #{name} that stops while the serve stays open is 1 after partial_ms", c do
        partial = @partial

        peer(c.path, fn socket ->
          _ = recv_frame(socket)
          :ok = :gen_tcp.send(socket, partial)
          receive(do: (:never -> :ok))
        end)

        {result, elapsed} =
          timed(fn -> run(c.path, device(:input, frame("hi")), partial_ms: 250) end)

        expected = if byte_size(partial) < 4, do: "", else: partial
        assert {1, ^expected, _} = result
        assert elapsed in 180..1_500
      end
    end

    test "a reply length of 0 after a valid frame is 1, the valid frame written first", c do
      peer(c.path, fn socket ->
        _ = recv_frame(socket)
        :ok = :gen_tcp.send(socket, frame("ok") <> <<0::32>> <> "junk")
        receive(do: (:never -> :ok))
      end)

      expected = frame("ok")
      assert {1, ^expected, _} = run(c.path, device(:input, frame("hi")), drain_ms: 5_000)
    end

    test "an invalid reply header split across two reads is 1 and nothing is written", c do
      test = self()

      peer(c.path, fn socket ->
        send(test, {:peer, self()})
        _ = recv_frame(socket)
        :ok = :gen_tcp.send(socket, <<0, 0>>)
        receive(do: (:rest -> :ok))
        :ok = :gen_tcp.send(socket, <<0, 0>>)
        receive(do: (:never -> :ok))
      end)

      bridge_task(c.path, device(:input, frame("hi")), observer: test, partial_ms: 5_000)
      assert_receive {:peer, peer}, 5_000
      assert_receive {:bridge, coordinator, :armed}, 5_000
      assert_receive {:bridge, ^coordinator, :armed}, 5_000
      send(peer, :rest)
      assert_receive {:bridged, {1, "", _}}, 5_000
    end

    test "a zero reply header followed by a valid frame is 1 and nothing is written", c do
      peer(c.path, fn socket ->
        _ = recv_frame(socket)
        :ok = :gen_tcp.send(socket, <<0::32>> <> frame("ok"))
        receive(do: (:never -> :ok))
      end)

      assert {1, "", _} = run(c.path, device(:input, frame("hi")), drain_ms: 5_000)
    end

    test "a reply length over 1 MiB is 1 and nothing is written", c do
      peer(c.path, fn socket ->
        _ = recv_frame(socket)
        :ok = :gen_tcp.send(socket, <<1_048_577::32>>)
        receive(do: (:never -> :ok))
      end)

      assert {1, "", _} = run(c.path, device(:input, frame("hi")))
    end

    test "a failed stdout write is 1 and its reason reaches no diagnostic", c do
      echo_server(c.path)
      canary = "canary-#{System.unique_integer([:positive])}"

      {result, log} =
        with_log(fn -> run(c.path, frame(canary), output: leaking_output()) end)

      assert {1, nil, words} = result
      refute words =~ canary
      refute log =~ canary
    end

    test "only one write is in flight, and the socket waits for it", c do
      test = self()

      peer(c.path, fn socket ->
        send(test, {:peer, self()})
        _ = recv_frame(socket)
        :ok = :gen_tcp.send(socket, frame("A"))
        receive(do: (:second -> :ok))
        :ok = :gen_tcp.send(socket, frame("B"))
        send(test, :sent_b)
        receive(do: (:close -> :gen_tcp.close(socket)))
      end)

      out = gated_output(test)
      bridge_task(c.path, device(:input, frame("hi")), output: out, observer: test)
      assert_receive {:peer, peer}, 5_000
      assert_receive {:bridge, coordinator, {:writer, writer}}, 5_000
      assert_receive {:writing, ^out, a}, 5_000
      assert a == frame("A")
      flush_armed(coordinator)
      send(peer, :second)
      assert_receive :sent_b, 5_000
      refute_receive {:bridge, ^coordinator, :armed}, 300
      assert Process.info(writer, :message_queue_len) == {:message_queue_len, 0}
      send(out, :release)
      assert_receive {:bridge, ^coordinator, :armed}, 5_000
      assert_receive {:writing, ^out, b}, 5_000
      assert b == frame("B")
      send(out, :release)
      send(peer, :close)
      assert_receive {:bridged, {0, nil, ""}}, 5_000
    end
  end

  describe "reply_step/2" do
    defp steps(parts) do
      Enum.reduce(parts, {[], {:header, <<>>}, []}, fn part, {out, position, statuses} ->
        {more, position, status} = Bridge.reply_step(part, position)
        {[out, more], position, [status | statuses]}
      end)
    end

    test "every 2-way and 3-way split of a stream gives the stream back whole" do
      stream = frame("hello") <> frame(<<0, 1, 2>>)
      n = byte_size(stream)

      splits =
        for(k <- 0..n, do: [binary_part(stream, 0, k), binary_part(stream, k, n - k)]) ++
          for i <- 0..n,
              j <- (i + 1)..n//1,
              do: [
                binary_part(stream, 0, i),
                binary_part(stream, i, j - i),
                binary_part(stream, j, n - j)
              ]

      for parts <- splits do
        {out, position, statuses} = steps(parts)
        assert IO.iodata_to_binary(out) == stream
        assert position == {:header, <<>>}
        assert Enum.all?(statuses, &(&1 == :ok))
      end
    end

    test "a length of 0 or over 1 MiB is a bad reply; a short header is held" do
      {out, _position, :bad_reply} =
        Bridge.reply_step(frame("ok") <> <<0::32>> <> "junk", {:header, <<>>})

      assert IO.iodata_to_binary(out) == frame("ok")
      assert {[], _, :bad_reply} = Bridge.reply_step(<<1_048_577::32>>, {:header, <<>>})
      assert {[], {:header, <<0, 0>>} = held, :ok} = Bridge.reply_step(<<0, 0>>, {:header, <<>>})
      assert {[], _, :bad_reply} = Bridge.reply_step(<<0, 0>>, held)
    end
  end

  describe "sends and ownership" do
    test "a peer that never reads ends the bridge with 1 at the send timeout", c do
      peer(c.path, fn _socket -> receive(do: (:never -> :ok)) end)
      big = frame(:binary.copy(<<1>>, 1_000_000))

      {result, elapsed} =
        timed(fn -> run(c.path, device(:input, big <> big), send_timeout: 200) end)

      assert {1, _, _} = result
      assert elapsed in 200..2_000
    end

    for {verdict, code} <- [{:ok, 0}, {{:error, :closed}, 1}] do
      @verdict verdict
      @code code
      test "a close while a send is outstanding waits for its result (#{inspect(verdict)})",
           c do
        test = self()

        peer(c.path, fn socket ->
          send(test, {:peer, self()})
          receive(do: (:close -> :gen_tcp.close(socket)))
        end)

        held_send = fn _socket, _iodata ->
          send(test, {:sending, self()})
          receive(do: ({:result, verdict} -> verdict))
        end

        bridge_task(c.path, device(:input, frame("hi")), send: held_send, observer: test)
        assert_receive {:sending, reader}, 5_000
        assert_receive {:peer, peer}, 5_000
        assert_receive {:bridge, coordinator, :armed}, 5_000
        send(peer, :close)
        assert_receive {:bridge, ^coordinator, :closed_while_sending}, 5_000
        refute_received {:bridged, _}
        send(reader, {:result, @verdict})
        code = @code
        assert_receive {:bridged, {^code, _, _}}, 5_000
      end
    end

    test "one frame is outstanding: the next is not read before its grant", c do
      test = self()
      echo_server(c.path)
      frames = for n <- 1..20, into: <<>>, do: frame("f#{n}")
      bridge_task(c.path, counted(test, frames), observer: test, hold_grants: true)

      assert_receive {:bridge, coordinator, {:ready, 1}}, 5_000
      assert_receive {:bridge, ^coordinator, :armed}, 5_000
      assert collect_reads() == [1, 1, 1, 1, 2]
      refute_receive {:read, _}, 300
      assert Process.info(coordinator, :message_queue_len) == {:message_queue_len, 0}

      for n <- 1..20 do
        send(coordinator, {:bridge_grant, n})

        if n < 20 do
          next = n + 1
          assert_receive {:bridge, ^coordinator, {:ready, ^next}}, 5_000
        end
      end

      assert_receive {:bridged, {0, ^frames, ""}}, 5_000
    end

    test "a caller that dies takes the coordinator, both workers and the socket", c do
      test = self()

      peer(c.path, fn socket ->
        _ = recv_frame(socket)
        send(test, :peer_got_frame)
        send(test, {:peer_end, :gen_tcp.recv(socket, 0)})
      end)

      caller = bridge_task(c.path, device(:input, frame("hi")), observer: test)
      assert_receive {:bridge, coordinator, {:reader, reader}}, 5_000
      assert_receive {:bridge, ^coordinator, {:writer, writer}}, 5_000
      assert_receive :peer_got_frame, 5_000

      monitors = for pid <- [coordinator, reader, writer], do: Process.monitor(pid)
      Process.exit(caller, :kill)

      for monitor <- monitors do
        assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
      end

      assert_receive {:peer_end, {:error, _}}, 5_000
    end

    test "two runs in one process leave nothing behind for each other", c do
      echo_server(c.path, 2)
      send(self(), :sentinel)
      assert {0, _, ""} = run(c.path, frame("one"))
      assert {0, _, ""} = run(c.path, frame("two"))
      assert Process.info(self(), :messages) == {:messages, [:sentinel]}
    end
  end

  describe "the dial" do
    test "no serve is exit 3 with a sentence", c do
      assert {3, "", words} = run(c.path, frame("hi"))
      assert words =~ "ncode serve is not running on this machine"
    end

    test "a listener in a non-private folder receives no connection", c do
      listener = listen(c.path)
      File.chmod!(Path.dirname(c.path), 0o755)
      assert {3, "", words} = run(c.path, frame("hi"), drain_ms: 100)

      assert words ==
               "ncode: ncode serve's folder on this machine is not private (a 0700 folder owned by you), so ncode bridge did not connect.\n"

      assert {:error, :timeout} = :gen_tcp.accept(listener, 100)
    end

    test "a missing folder counts as absent", c do
      assert {3, "", words} =
               run(Path.join(c.path, "daemon.sock"), frame("hi"), dial: dial_probe(self()))

      assert words =~ "ncode serve is not running on this machine"
      refute_received :dialed
    end

    test "a path at the socket limit is dialled; a longer or relative one is not", c do
      test = self()
      max = SwarmCode.Daemon.Service.socket_path_max_bytes()
      prefix = Path.dirname(c.path) <> "/"
      at_limit = prefix <> String.duplicate("a", max - byte_size(prefix))

      assert {3, "", words} = run(at_limit, frame("hi"), dial: dial_probe(test))
      assert_received :dialed
      assert words =~ "ncode serve is not running on this machine"

      for path <- [at_limit <> "a", "daemon.sock"] do
        assert {3, "", words} = run(path, frame("hi"), dial: dial_probe(test))
        assert words =~ "ncode serve is not running on this machine"
        refute_received :dialed
      end
    end

    test "no socket path is 3 with its own sentence" do
      test = self()
      assert {3, "", words} = run(nil, frame("hi"), dial: dial_probe(test))
      assert words =~ "could not determine a valid socket path"
      refute_received :dialed
    end

    test "a dial that fails without showing absence is 1", c do
      for dial <- [
            fn _, _, _, _ -> {:error, :timeout} end,
            fn _, _, _, _ -> exit(:badarg) end
          ] do
        assert {1, "", words} = run(c.path, frame("hi"), dial: dial)
        assert words =~ "could not reach ncode serve on this machine"
      end
    end

    test "a refused dial is 3 with the not-running sentence", c do
      dial = fn _, _, _, _ -> {:error, :econnrefused} end
      assert {3, "", words} = run(c.path, frame("hi"), dial: dial)
      assert words =~ "ncode serve is not running on this machine"
    end
  end

  describe "entry, logs and signals" do
    test "ncode bridge takes no arguments" do
      {:ok, error} = StringIO.open("")
      assert Bridge.entry(["--now"], error: error) == 2
      assert elem(StringIO.contents(error), 1) =~ "usage: ncode bridge"
    end

    test "a stderr that refuses its writes changes no exit code", c do
      assert Bridge.entry(["--now"], error: refusing()) == 2

      base = fn ->
        [
          input: elem(StringIO.open(frame("hi"), encoding: :latin1), 1),
          output: elem(StringIO.open("", encoding: :latin1), 1),
          error: refusing(),
          route_logs: false
        ]
      end

      assert Bridge.entry([], [socket_path: nil] ++ base.()) == 3
      assert Bridge.entry([], [socket_path: c.path] ++ base.()) == 3
      unreachable = fn _, _, _, _ -> {:error, :timeout} end
      assert Bridge.entry([], [socket_path: c.path, dial: unreachable] ++ base.()) == 1
    end

    test "logs that cannot be routed are silenced, never raised" do
      test = self()
      quiet = fn -> send(test, :quiet) && :ok end

      assert Bridge.route_logs(fn -> raise "no home" end, quiet) == :ok
      assert_received :quiet
      assert Bridge.route_logs(fn -> :ok end, quiet) == :ok
      refute_received :quiet
    end

    test "SIGTERM halts with 143 and SIGHUP with 129, without OTP's flush" do
      test = self()
      halt = fn code, options -> send(test, {:halt, code, options}) end
      assert Bridge.on_signal(:sigterm, halt) == :ok
      assert_receive {:halt, 143, [flush: false]}
      assert Bridge.on_signal(:sighup, halt) == :ok
      assert_receive {:halt, 129, [flush: false]}
    end
  end

  describe "a real Service" do
    # A backend that answers a request only after the test's `:release`.
    defp held_backend(test) do
      receive do
        {:"$gen_call", from, {:service_request, _id, _scope, _request}} ->
          send(test, {:held, self()})

          receive do
            :release ->
              GenServer.reply(
                from,
                {:ok, %{"op" => "result", "response_kind" => "echo", "value" => %{}}}
              )
          end

          held_backend(test)
      end
    end

    defp start_service(c) do
      test = self()
      nonce = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      epoch = Ecto.UUID.generate()
      backend = start_supervised!({Task, fn -> held_backend(test) end}, id: :backend)
      caps = SwarmCode.Daemon.Service.default_capabilities()

      admit = fn presented ->
        if presented == nonce do
          send(test, {:connection, self()})
          {:ok, %{nonce: presented, backend: backend, capabilities: caps, source_epoch: epoch}}
        else
          :error
        end
      end

      # GA5-OOS-a (OOS26): start_supervised!/1 would print the child spec,
      # generated nonce included, if the start failed.
      started =
        start_supervised(
          {SwarmCode.Daemon.Service,
           socket_path: c.path,
           nonce: nonce,
           source_epoch: epoch,
           backend: backend,
           capabilities: caps,
           admit: admit}
        )

      unless match?({:ok, _}, started), do: flunk("the Service did not start")
      nonce
    end

    defp hello(nonce) do
      %Message{
        version: 1,
        type: :hello,
        request_id: Ecto.UUID.generate(),
        nonce: nonce,
        scope: nil,
        sequence: nil,
        occurred_at: nil,
        body: ServiceHandshake.hello()
      }
      |> Frame.encode!()
      |> IO.iodata_to_binary()
    end

    # Never include the protocol bytes or a mailbox dump in a failure.
    defp service_event(tag) do
      receive do
        {^tag, value} -> value
      after
        10_000 -> flunk("Timed out waiting for a service event")
      end
    end

    defp service_messages(result) do
      case result do
        {0, output, ""} when is_binary(output) ->
          case FrameDecoder.push(FrameDecoder.new(), output) do
            {:ok, messages, _} -> messages
            _ -> flunk("Invalid service frames")
          end

        _ ->
          flunk("Bridge did not finish cleanly")
      end
    end

    test "a request sent right before EOF is answered by a real Service, then the bridge ends 0",
         c do
      nonce = start_service(c)
      request_id = Ecto.UUID.generate()

      {:ok, body} =
        ServiceRequest.encode(
          %ServiceRequest{
            operation: :conversation_list,
            params: %{"cursor" => nil, "page_size" => 50, "byte_limit" => 262_144},
            timeout_ms: 10_000
          },
          @global
        )

      request =
        Frame.encode!(%Message{
          version: 1,
          type: :request,
          request_id: request_id,
          nonce: nonce,
          scope: @global,
          sequence: nil,
          occurred_at: nil,
          body: body
        })

      bridge_task(c.path, IO.iodata_to_binary([hello(nonce), request]), [])

      connection = service_event(:connection)
      held = service_event(:held)
      # The connection has handled the bridge's EOF before the answer exists (T3's drain).
      wait_until(fn -> draining?(connection) end)
      send(held, :release)
      messages = service_event(:bridged) |> service_messages()
      expected = %{"op" => "result", "response_kind" => "echo", "value" => %{}}

      valid? =
        match?(
          [
            %Message{type: :hello_ok},
            %Message{type: :response, request_id: ^request_id, body: ^expected}
          ],
          messages
        )

      assert valid?, "Expected hello acknowledgement and matching echo response"
    end

    test "a hello that comes after the serve's handshake clock still gets its answer", c do
      nonce = start_service(c)
      messages = run(c.path, paced([{2_500, hello(nonce)}])) |> service_messages()
      valid? = match?([%Message{type: :hello_ok}], messages)
      assert valid?, "Expected a single hello acknowledgement"
    end
  end
end
