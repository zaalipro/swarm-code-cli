defmodule SwarmCodeCLI.Release.Bridge do
  @moduledoc """
  pass 89a: `ncode bridge`. It joins stdin and stdout to the local
  `ncode serve` socket for a client that reaches this machine over ssh
  without stream-local forwarding (`ssh host ncode bridge`).

  It is frame-transparent and bounded. Each run has three processes, and the
  caller only waits for the first one's answer:

  - the coordinator, which the caller monitors and which monitors the caller.
    It owns the socket, the timers and the exit code, and it starts the two
    workers linked under `trap_exit`. Whatever happens, the caller receives
    one correlated answer (or the coordinator's DOWN), never a worker's
    message;
  - the reader, started first. It puts stdin in byte mode, then reads it one
    frame at a time (a 4-byte big-endian length, then 1 byte to 1 MiB): the
    first byte with no clock, the other three header bytes one per read and
    the body at most 4 KiB per read, saying when a frame starts, at every
    read that brings bytes and when the frame is complete. It then waits for
    the coordinator's grant (one frame outstanding) and sends the frame
    whole;
  - the writer, started only once the serve was dialled, which happens when
    the first frame is complete (a hello that comes late is never lost to
    the serve's handshake clock). It writes the serve's bytes to stdout and
    acknowledges each write; the socket is read again (`active: :once`) only
    after the acknowledgement, so a slow stdout slows the serve, never memory.

  Every worker message carries the run's token and every timer its own id;
  the timers and leftovers die with the coordinator's mailbox.

  Exit codes:

  - 0: stdin ended before its first byte (nothing was dialled), or the serve
    closed the socket at a reply frame boundary after the last send
    succeeded, with no stdin frame being read, held or sent. At stdin's
    end, a serve that has already closed (the half-close answers
    `:enotconn`) is judged the same way, by what it sent and by its close.
  - 1: stdin or stdout cannot be put in binary latin1; a stdin frame of 0
    bytes or over 1 MiB, or one cut by EOF or a read error; a stdin frame in
    which no read returns bytes for `partial_ms` (2 s, Connection's own bound;
    the clock starts at the frame's first byte and restarts at every read
    that returns bytes, and the wait for a frame's first byte has no bound);
    a send that cannot hand its bytes to the socket within `send_timeout`
    (bytes the socket accepted count as sent and, as in Connection, a wait at
    a frame boundary has no bound); a reply length of 0 or over 1 MiB (the
    valid bytes before it are written first); a reply frame in which no
    bytes arrive for `partial_ms` while stdout is not being written; a reply
    cut by the serve's close; a failed stdout write; replies still not
    drained `drain_ms` (30 s) after stdin's end; a half-close at stdin's end
    that answers anything but `:ok` or `:enotconn`; a reader, writer or
    coordinator crash; a dial that fails without showing that the serve is
    absent.
  - 2: arguments.
  - 3: the socket path could not be determined or validated, the socket's
    folder is not a private one (a 0700 folder owned by this uid, or the uid
    could not be read), or the serve is absent (decided only once the first
    stdin frame is complete).
  - 143 and 129: SIGTERM and SIGHUP to the packaged bridge (`main/1` only).

  Stdout is the protocol, relayed byte for byte, so the logs go to cli.log
  and no diagnostic ever carries frame bytes.
  """
  alias SwarmCode.Daemon.Platform.ProcessIdentity
  alias SwarmCodeCLI.Release.{Attach, PersistedSession}

  @compile {:no_warn_undefined, [SwarmCode.Daemon.Service, ProcessIdentity]}

  @max_frame 1_048_576
  @drain_ms 30_000
  @partial_ms 2_000
  @send_timeout_ms 45_000
  @read_cap 4_096

  @absent "ncode: ncode serve is not running on this machine (ncode serve starts it)."
  @not_private "ncode: ncode serve's folder on this machine is not private (a 0700 folder owned by you), so ncode bridge did not connect."
  @no_path "ncode: could not determine a valid socket path for ncode serve on this machine."
  @unreachable "ncode: could not reach ncode serve on this machine; check it with ncode serve status."

  @doc "`ncode bridge ARGS`; traps SIGTERM and SIGHUP, then halts the VM with the exit code."
  def main(args) do
    for {signal, id} <- [sigterm: :ncode_bridge_term, sighup: :ncode_bridge_hup] do
      _ = System.trap_signal(signal, id, fn -> on_signal(signal) end)
    end

    code = entry(args)
    SwarmCodeCLI.Release.flush_logs()
    System.halt(code)
  end

  @doc false
  # The packaged bridge's answer to SIGTERM and SIGHUP: write what the log
  # handler holds, then halt at once with 143 or 129. Elixir runs user traps
  # before OTP's own SIGTERM answer (init:stop/0, exit 0), so that answer never
  # runs. The VM's exit closes this bridge's socket; the serve and its runs
  # are untouched. No watchdog (C44).
  @spec on_signal(:sigterm | :sighup, (non_neg_integer(), keyword() -> term())) :: :ok
  def on_signal(signal, halt \\ &:erlang.halt/2) do
    SwarmCodeCLI.Release.flush_logs()
    halt.(SwarmCodeCLI.Release.Signals.exit_code(signal), flush: false)
    :ok
  end

  @doc "The exit code of `ncode bridge` with `args`: it takes none (2 otherwise)."
  @spec entry([String.t()], keyword()) :: 0 | 1 | 2 | 3
  def entry(args, opts \\ [])
  def entry([], opts), do: run(opts)

  def entry(_args, opts) do
    say(Keyword.get(opts, :error, :standard_error), "usage: ncode bridge (it takes no arguments)")
    2
  end

  @doc """
  Runs the bridge. Options (tests): `socket_path:`, `input:`, `output:`,
  `error:`, `route_logs:` (default true), `partial_ms:` (2_000), `drain_ms:`
  (30_000), `send_timeout:` (45_000), `dial:` (`&:gen_tcp.connect/4`),
  `send:` (`&:gen_tcp.send/2`), `observer:` (nil) and `hold_grants:` (false).
  """
  @spec run(keyword()) :: 0 | 1 | 3
  def run(opts) do
    if Keyword.get(opts, :route_logs, true),
      do: route_logs(&PersistedSession.route_logs/0, &quiet_console/0)

    caller = self()
    ref = make_ref()
    {coordinator, monitor} = spawn_monitor(fn -> coordinate(caller, ref, opts) end)

    receive do
      {^ref, code, words} ->
        receive do
          {:DOWN, ^monitor, :process, ^coordinator, _reason} -> :ok
        end

        if words, do: say(Keyword.get(opts, :error, :standard_error), words)
        code

      {:DOWN, ^monitor, :process, ^coordinator, _reason} ->
        1
    end
  end

  @doc false
  # Stdout is the protocol: logs go to cli.log, and when that cannot be set up
  # (no home, an unwritable folder) to nowhere, never to the terminal.
  @spec route_logs((-> term()), (-> :ok)) :: :ok
  def route_logs(setup, quiet) do
    setup.()
    :ok
  catch
    _, _ -> quiet.()
  end

  defp quiet_console do
    _ = :logger.remove_handler(:default)
    :ok
  end

  @doc false
  # Bytes, not characters: binary latin1, asked for and then checked (a
  # StringIO takes only the encoding; the group leader takes both).
  @spec byte_mode(pid() | atom()) :: :ok | :error
  def byte_mode(device) do
    if io_call(fn -> :io.setopts(device, binary: true, encoding: :latin1) end) != :ok,
      do: io_call(fn -> :io.setopts(device, encoding: :latin1) end)

    case io_call(fn -> :io.getopts(device) end) do
      opts when is_list(opts) ->
        if Keyword.get(opts, :binary) == true and Keyword.get(opts, :encoding) == :latin1,
          do: :ok,
          else: :error

      _ ->
        :error
    end
  end

  # Best effort: a stderr that is closed or refuses never changes the exit code.
  defp say(device, words), do: io_call(fn -> IO.puts(device, words) end)

  defp io_call(fun) do
    fun.()
  catch
    _, _ -> :error
  end

  @doc false
  # One socket read through the reply's framing: the bytes to forward (whole
  # valid headers and body bytes, unchanged), where the stream is next, and
  # :bad_reply at a length of 0 or over 1 MiB (that header and what follows
  # are never forwarded; the position is not used after it).
  @spec reply_step(binary(), {:header, binary()} | {:body, pos_integer()}) ::
          {iodata(), {:header, binary()} | {:body, pos_integer()}, :ok | :bad_reply}
  def reply_step(bytes, position), do: reply_step(bytes, position, [])

  defp reply_step(<<>>, position, out), do: {Enum.reverse(out), position, :ok}

  defp reply_step(bytes, {:header, held}, out) do
    need = 4 - byte_size(held)

    case bytes do
      <<more::binary-size(need), rest::binary>> ->
        <<length::32>> = header = held <> more

        if length in 1..@max_frame,
          do: reply_step(rest, {:body, length}, [header | out]),
          else: {Enum.reverse(out), {:header, held}, :bad_reply}

      short ->
        {Enum.reverse(out), {:header, held <> short}, :ok}
    end
  end

  defp reply_step(bytes, {:body, remaining}, out) when byte_size(bytes) < remaining,
    do: {Enum.reverse([bytes | out]), {:body, remaining - byte_size(bytes)}, :ok}

  defp reply_step(bytes, {:body, remaining}, out) do
    <<body::binary-size(remaining), rest::binary>> = bytes
    reply_step(rest, {:header, <<>>}, [body | out])
  end

  ## The coordinator

  defp coordinate(caller, ref, opts) do
    Process.flag(:trap_exit, true)
    caller_monitor = Process.monitor(caller)
    token = make_ref()
    coordinator = self()
    input = Keyword.get(opts, :input, :standard_io)
    send_fun = Keyword.get(opts, :send, &:gen_tcp.send/2)
    reader = spawn_link(fn -> reader(input, coordinator, token, send_fun) end)

    state = %{
      caller: caller,
      ref: ref,
      caller_monitor: caller_monitor,
      token: token,
      opts: opts,
      input: input,
      output: Keyword.get(opts, :output, :standard_io),
      observer: Keyword.get(opts, :observer),
      hold_grants: Keyword.get(opts, :hold_grants, false),
      partial_ms: Keyword.get(opts, :partial_ms, @partial_ms),
      drain_ms: Keyword.get(opts, :drain_ms, @drain_ms),
      send_timeout: Keyword.get(opts, :send_timeout, @send_timeout_ms),
      socket: nil,
      reader: reader,
      writer: nil,
      # :idle | :reading | :ready | :sending
      stdin: :idle,
      closed?: false,
      writing?: false,
      failing?: false,
      # Where the serve's byte stream is: inside a frame's header or body.
      reply: {:header, <<>>},
      # {timer, id} | nil each.
      partial: nil,
      reply_timer: nil,
      drain: nil,
      frames: 0,
      held: nil
    }

    observe(state, {:reader, reader})
    loop(state)
  end

  defp loop(%{token: token, socket: socket, held: held} = state) do
    receive do
      {:DOWN, monitor, :process, _pid, _reason} when monitor == state.caller_monitor ->
        # The caller is gone: nobody waits for an answer.
        cleanup(state, 1)

      {^token, :timeout, id, kind} ->
        timeout(state, id, kind)

      {^token, event} ->
        if state.failing?, do: failing(state, event), else: event(state, event)

      {:tcp, ^socket, bytes} when socket != nil and not state.failing? ->
        reply(state, bytes)

      {:tcp_closed, ^socket} when socket != nil and not state.failing? ->
        if state.stdin == :sending do
          observe(state, :closed_while_sending)
          loop(%{state | closed?: true})
        else
          classify(state)
        end

      {:tcp_error, ^socket, _reason} when socket != nil and not state.failing? ->
        finish(state, 1)

      {:bridge_grant, ^held} when held != nil ->
        grant(%{state | held: nil})

      {:EXIT, pid, :normal} when pid == state.reader or pid == state.writer ->
        loop(state)

      {:EXIT, pid, _reason} when pid == state.writer ->
        finish(state, 1)

      {:EXIT, pid, _reason} when pid == state.reader and not state.failing? ->
        finish(state, 1)

      {:EXIT, _other, _reason} ->
        # The socket's port (the socket messages decide), or a reader that
        # ends while the run is already failing.
        loop(state)
    end
  end

  defp event(state, :unusable_input), do: finish(state, 1)

  defp event(state, :frame_started),
    do: loop(%{state | stdin: :reading, partial: rearm(state, state.partial, :partial)})

  defp event(state, :frame_progress),
    do: loop(%{state | partial: rearm(state, state.partial, :partial)})

  defp event(state, :frame_ready) do
    frames = state.frames + 1
    state = %{state | partial: cancel(state.partial), frames: frames, stdin: :ready}
    observe(state, {:ready, frames})

    case dialled(state) do
      {:ok, state} ->
        if state.hold_grants, do: loop(%{state | held: frames}), else: grant(state)

      {:refused, code, words} ->
        finish(state, code, words)
    end
  end

  defp event(state, :frame_sent) do
    state = %{state | stdin: :idle}
    if state.closed?, do: classify(state), else: loop(state)
  end

  defp event(state, why) when why in [:send_failed, :bad_frame, :input_cut],
    do: finish(state, 1)

  defp event(%{socket: nil} = state, :input_end), do: finish(state, 0)

  defp event(state, :input_end) do
    case :gen_tcp.shutdown(state.socket, :write) do
      # :enotconn: the serve has closed its side already (macOS says so for a
      # Unix socket). That is no verdict: the bytes it sent before and its
      # close are still to be read, and they decide; the drain bounds them.
      result when result in [:ok, {:error, :enotconn}] ->
        observe(state, {:input_end, result})
        drain = state.drain || timer(state.token, :drain, state.drain_ms)
        loop(%{state | drain: drain})

      _error ->
        finish(state, 1)
    end
  end

  defp event(state, :output_ready), do: arm(state)

  defp event(state, why) when why in [:unusable_output, :write_failed], do: finish(state, 1)

  defp event(state, :written) do
    state = %{state | writing?: false}
    reply_clock(state) |> arm()
  end

  defp event(state, _unknown), do: loop(state)

  # While failing (a bad reply after a valid prefix), only the prefix's write
  # and the drain bound end the run; stdin no longer matters.
  defp failing(state, why) when why in [:written, :write_failed], do: finish(state, 1)
  defp failing(state, _ignored), do: loop(state)

  defp timeout(state, id, kind) do
    current =
      case kind do
        :partial -> state.partial
        :reply -> state.reply_timer
        :drain -> state.drain
      end

    case current do
      {_timer, ^id} -> finish(state, 1)
      _stale -> loop(state)
    end
  end

  # The first complete frame dials the serve; later frames find it dialled.
  defp dialled(%{socket: nil} = state) do
    case dial(state.opts, state.send_timeout) do
      {:ok, socket} ->
        coordinator = self()
        token = state.token
        output = state.output
        input = state.input
        writer = spawn_link(fn -> writer(output, input, coordinator, token) end)
        state = %{state | socket: socket, writer: writer}
        observe(state, {:writer, writer})
        {:ok, state}

      {:refused, code, words} ->
        {:refused, code, words}
    end
  end

  defp dialled(state), do: {:ok, state}

  defp grant(state) do
    send(state.reader, {state.token, :send, state.socket})
    loop(%{state | stdin: :sending})
  end

  defp reply(state, bytes) do
    state = %{state | reply_timer: cancel(state.reply_timer)}
    {out, position, status} = reply_step(bytes, state.reply)
    state = %{state | reply: position}

    case {status, out} do
      {:ok, []} ->
        state |> reply_clock() |> arm()

      {:ok, out} ->
        send(state.writer, {state.token, :write, out})
        loop(%{state | writing?: true})

      {:bad_reply, []} ->
        finish(state, 1)

      {:bad_reply, out} ->
        send(state.writer, {state.token, :write, out})
        drain = state.drain || timer(state.token, :drain, state.drain_ms)

        loop(%{
          state
          | writing?: true,
            failing?: true,
            partial: cancel(state.partial),
            held: nil,
            drain: drain
        })
    end
  end

  # The reply's own clock: only while its parser is inside a frame and no
  # stdout write is in flight.
  defp reply_clock(%{reply: {:header, <<>>}} = state), do: state

  defp reply_clock(state),
    do: %{state | reply_timer: rearm(state, state.reply_timer, :reply)}

  defp arm(state) do
    case :inet.setopts(state.socket, active: :once) do
      :ok ->
        observe(state, :armed)
        loop(state)

      _error ->
        # A re-arm error is never an orderly close (C32).
        finish(state, 1)
    end
  end

  # The serve has closed and no send is outstanding.
  defp classify(state) do
    if state.stdin == :idle and state.reply == {:header, <<>>} and not state.writing?,
      do: finish(state, 0),
      else: finish(state, 1)
  end

  defp finish(state, code, words \\ nil) do
    cleanup(state, code)
    send(state.caller, {state.ref, code, words})
    :ok
  end

  # Timers and leftover messages die with this process's mailbox.
  defp cleanup(state, code) do
    if state.socket do
      # A failure aborts the socket instead of waiting on pending output (C31).
      if code != 0, do: _ = :inet.setopts(state.socket, linger: {true, 0})
      _ = :gen_tcp.close(state.socket)
    end

    for pid <- [state.reader, state.writer], is_pid(pid), do: Process.exit(pid, :kill)
    :ok
  end

  defp observe(%{observer: nil}, _event), do: :ok
  defp observe(%{observer: observer}, event), do: send(observer, {:bridge, self(), event})

  ## The dial

  # Called by the coordinator once the first stdin frame is complete.
  defp dial(opts, send_timeout) do
    path =
      case Keyword.fetch(opts, :socket_path) do
        {:ok, path} -> path
        :error -> attach_socket()
      end

    cond do
      not is_binary(path) ->
        {:refused, 3, @no_path}

      Path.type(path) != :absolute or
          byte_size(path) > SwarmCode.Daemon.Service.socket_path_max_bytes() ->
        {:refused, 3, @absent}

      true ->
        with :ok <- check_folder(Path.dirname(path)) do
          connect(Keyword.get(opts, :dial, &:gen_tcp.connect/4), path, send_timeout)
        end
    end
  end

  # Match Serve.Manifest's private_dir rule without reading the manifest.
  defp check_folder(dir) do
    case File.lstat(dir) do
      {:error, :enoent} ->
        {:refused, 3, @absent}

      {:ok, %{type: :directory, mode: mode, uid: uid}} when Bitwise.band(mode, 0o7777) == 0o700 ->
        case ProcessIdentity.current() do
          {:ok, %{uid: ^uid}} -> :ok
          _ -> {:refused, 3, @not_private}
        end

      _ ->
        {:refused, 3, @not_private}
    end
  catch
    _, _ -> {:refused, 3, @not_private}
  end

  defp attach_socket do
    case Attach.paths() do
      {:ok, %{socket: socket}} -> socket
      _ -> nil
    end
  end

  defp connect(dial, path, send_timeout) do
    options = [
      :binary,
      active: false,
      packet: :raw,
      send_timeout: send_timeout,
      send_timeout_close: true
    ]

    case dial.({:local, path}, 0, options, 5_000) do
      {:ok, socket} -> {:ok, socket}
      {:error, reason} when reason in [:enoent, :econnrefused] -> {:refused, 3, @absent}
      _other -> {:refused, 1, @unreachable}
    end
  catch
    _, _ -> {:refused, 1, @unreachable}
  end

  ## The reader

  defp reader(input, coordinator, token, send_fun) do
    if byte_mode(input) == :ok,
      do: read_frames(input, coordinator, token, send_fun),
      else: send(coordinator, {token, :unusable_input})
  end

  defp read_frames(input, coordinator, token, send_fun) do
    # The first byte has no clock: a client may stay quiet between frames.
    case binread(input, 1) do
      <<first>> ->
        send(coordinator, {token, :frame_started})
        read_frame(first, input, coordinator, token, send_fun)

      :eof ->
        send(coordinator, {token, :input_end})

      _error ->
        send(coordinator, {token, :input_cut})
    end
  end

  defp read_frame(first, input, coordinator, token, send_fun) do
    # One header byte per read: each is its own progress.
    with {:ok, rest} <- read_exactly(input, 3, 1, [], coordinator, token),
         <<length::32>> = IO.iodata_to_binary([first | rest]),
         {:size, true} <- {:size, length in 1..@max_frame},
         {:ok, body} <- read_exactly(input, length, @read_cap, [], coordinator, token) do
      send(coordinator, {token, :frame_ready})

      # The coordinator's grant: no further frame is read before it.
      receive do
        {^token, :send, socket} ->
          if send_frame(send_fun, socket, [<<length::32>> | body]) == :ok do
            send(coordinator, {token, :frame_sent})
            read_frames(input, coordinator, token, send_fun)
          else
            send(coordinator, {token, :send_failed})
          end
      end
    else
      {:size, false} -> send(coordinator, {token, :bad_frame})
      :cut -> send(coordinator, {token, :input_cut})
    end
  end

  # Reads exactly `missing` bytes, at most `cap` per read; every read that
  # returns bytes is progress (a pipe or a StringIO may return fewer).
  defp read_exactly(_input, 0, _cap, acc, _coordinator, _token), do: {:ok, Enum.reverse(acc)}

  defp read_exactly(input, missing, cap, acc, coordinator, token) do
    case binread(input, min(missing, cap)) do
      bytes when is_binary(bytes) and byte_size(bytes) > 0 and byte_size(bytes) <= missing ->
        send(coordinator, {token, :frame_progress})
        read_exactly(input, missing - byte_size(bytes), cap, [bytes | acc], coordinator, token)

      _eof_or_error ->
        :cut
    end
  end

  defp binread(input, count) do
    IO.binread(input, count)
  catch
    _, _ -> {:error, :read}
  end

  defp send_frame(send_fun, socket, iodata) do
    case send_fun.(socket, iodata) do
      :ok -> :ok
      _error -> :error
    end
  catch
    _, _ -> :error
  end

  ## The writer

  defp writer(output, input, coordinator, token) do
    if output == input or byte_mode(output) == :ok do
      send(coordinator, {token, :output_ready})
      write_loop(output, coordinator, token)
    else
      send(coordinator, {token, :unusable_output})
    end
  end

  defp write_loop(output, coordinator, token) do
    receive do
      {^token, :write, iodata} ->
        if write(output, iodata) == :ok do
          send(coordinator, {token, :written})
          write_loop(output, coordinator, token)
        else
          # A fixed word: the device's reason may hold reply bytes (C39).
          send(coordinator, {token, :write_failed})
        end
    end
  end

  defp write(output, iodata) do
    case :file.write(output, iodata) do
      :ok -> :ok
      _ -> :error
    end
  catch
    _, _ -> :error
  end

  ## Timers

  defp timer(token, kind, ms) do
    id = make_ref()
    {Process.send_after(self(), {token, :timeout, id, kind}, ms), id}
  end

  # Only :partial and :reply are re-armed; the drain is armed once.
  defp rearm(state, current, kind) when kind in [:partial, :reply] do
    cancel(current)
    timer(state.token, kind, state.partial_ms)
  end

  defp cancel(nil), do: nil

  defp cancel({timer, _id}) do
    Process.cancel_timer(timer)
    nil
  end
end
