defmodule SwarmCode.Domain.Tools.BackgroundProcs do
  @moduledoc """
  What a run left running (spec 67 G30).

  `run_command` returns as soon as the command itself is over, and whatever it
  started stays alive on purpose — `npm run dev &` is the whole point of the
  call. Before this table there was no record of it: three "start the server"
  turns left three servers on ports 4000–4002, Stop could not see them and the
  only cure was Activity Monitor. Codex keeps the same book
  (`core/src/unified_exec/process_manager.rs:1698`) and terminates on drop.

  A tiny public ETS table so the swarm pane can list them without asking any
  RunServer: key `{run_id, os_pid}`, value `{command, started_at, watch,
  status, conversation_id}`. The list is what is *still* running: an entry ends
  with its own process, whether or not that one writes to the command's output.
  While anything is listed, one `ps` every 2 s looks at all of it.

  The system uses process numbers again, so a janitor keeps the start of each of
  its processes and signals one only while the process with that number started
  then. It ends them itself and looks again afterwards: a row goes for good only
  once nothing of it was found running. `watch` is `{janitor, start}`, nil without
  a janitor: should that one die, the process stays listed and can be stopped by
  its start, which is nil until a look has shown it, or `{:by, at}` for a job that
  only the shell has named: that one had started then.

  spec 74 UX-9: every chat message is its own run, so a process keyed by run
  alone was out of reach of the next turn — `poll:`/`stop:` said "it belongs
  to another run" and the strip dropped it once the new turn was focused. Each
  row also records the conversation (from the trusted tool context, never the
  model's arguments); `poll/3` and `stop/3` reach a process of an earlier run
  of the same conversation, and `list_conversation/1` is what the strip shows.

  spec 67 T25 (G25): the janitor is also where a survivor's output goes. It
  keeps a 64 KB rolling ring of everything printed since the last read, so
  `run_command` with `poll: <os_pid>` can hand the model more output — and, once
  the process is over, its exit code. The ring lives in the janitor **process**,
  not in the table: that process already owns the port, one mailbox is cheaper
  than an ETS write per chunk, and it dies with the survivor. A survivor whose
  output goes to a file has a janitor without a port.
  """
  use GenServer

  alias SwarmCode.Domain.OSProcess

  @table __MODULE__
  @look_ms 2_000

  @type entry :: %{
          run_id: String.t() | nil,
          conversation_id: String.t() | nil,
          os_pid: pos_integer(),
          command: String.t(),
          started_at: DateTime.t()
        }

  def start_link(_opts \\ []),
    do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__, hibernate_after: 15_000)

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{reapers: %{}, joiners: %{}, look: nil}}
  end

  # A janitor listed something.
  @impl true
  def handle_cast(:watch, %{look: nil} = state), do: {:noreply, arm(state)}
  def handle_cast(:watch, state), do: {:noreply, state}

  defp arm(state) do
    Process.send_after(self(), :look, @look_ms)
    %{state | look: :armed}
  end

  # `reapers` maps a task's monitor ref to `%{pid, identity}`: the asynchronous
  # kills that are still running, owned here even after their visible row is
  # gone. A row whose process may still run comes back as it was. `joiners` maps
  # a join id to `{from, deadline}` for `await_reapers/1`; the server never waits
  # on a task, it only answers when the book empties or a joiner's own deadline
  # passes.
  @impl true
  def handle_call({:reap, run_id, os_pid, what}, _from, state) do
    key = {run_id, os_pid}

    case :ets.lookup(@table, key) do
      [{^key, _command, started_at, watch, _status, _conv} = row] ->
        identity = {key, started_at, watch && elem(watch, 0)}

        case Enum.find(state.reapers, fn {_ref, reaper} -> reaper.identity == identity end) do
          {_ref, reaper} ->
            {:reply, {:ok, reaper.pid}, state}

          nil ->
            # Before the task, which may have to put the row back.
            :ets.match_delete(@table, {key, :_, started_at, :_, :_, :_})

            case start_reaper(row, what) do
              {:ok, pid} ->
                ref = Process.monitor(pid)
                reapers = Map.put(state.reapers, ref, %{pid: pid, identity: identity})
                {:reply, {:ok, pid}, %{state | reapers: reapers}}

              :error ->
                put_back(row)
                {:reply, {:error, :not_started}, state}
            end
        end

      [] ->
        # The row is gone; a reaper that took it may still be killing.
        case Enum.find(state.reapers, fn {_ref, reaper} -> elem(reaper.identity, 0) == key end) do
          {_ref, reaper} -> {:reply, {:ok, reaper.pid}, state}
          nil -> {:reply, :none, state}
        end
    end
  end

  # One clock read: the timeout branch and the timer share the same
  # nonnegative remainder, so a pause between two reads cannot arm a negative
  # timer and crash the server that owns the table and the reaper book.
  def handle_call({:await, deadline}, from, state) do
    left = deadline - System.monotonic_time(:millisecond)

    cond do
      map_size(state.reapers) == 0 ->
        {:reply, :ok, state}

      left <= 0 ->
        {:reply, {:error, :timeout}, state}

      true ->
        id = make_ref()
        Process.send_after(self(), {:join_deadline, id}, left)
        {:noreply, %{state | joiners: Map.put(state.joiners, id, from)}}
    end
  end

  # `look` is nil while nothing is listed: no timer and no `ps`.
  @impl true
  def handle_info(:look, state) do
    listed = :ets.match(@table, {:"$1", :_, :_, {:"$2", :"$3"}, nil, :_})

    case listed != [] && start_look(listed) do
      false -> {:noreply, %{state | look: nil}}
      {:ok, pid} -> {:noreply, %{state | look: Process.monitor(pid)}}
      :error -> {:noreply, arm(state)}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{look: ref} = state),
    do: {:noreply, arm(state)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.reapers, ref) do
      {nil, _reapers} ->
        {:noreply, state}

      {_reaper, reapers} ->
        state = %{state | reapers: reapers}

        if map_size(reapers) == 0 do
          Enum.each(state.joiners, fn {_id, from} -> GenServer.reply(from, :ok) end)
          {:noreply, %{state | joiners: %{}}}
        else
          {:noreply, state}
        end
    end
  end

  def handle_info({:join_deadline, id}, state) do
    case Map.pop(state.joiners, id) do
      {nil, _joiners} ->
        {:noreply, state}

      {from, joiners} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | joiners: joiners}}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # One list of every process for all janitors: each finds in it what it watches and, where that
  # has ended, what it left. A row without its janitor stays while its own process runs.
  defp start_look(listed) do
    case Task.Supervisor.start_child(__MODULE__.Supervisor, fn ->
           at = System.monotonic_time()
           {watched, alone} = Enum.split_with(listed, fn [_, pid, _] -> Process.alive?(pid) end)

           with {:ok, all} <- OSProcess.processes() do
             for pid <- watched |> Enum.map(&Enum.at(&1, 1)) |> Enum.uniq(),
                 do: send(pid, {:look, at, all})

             for [{_run_id, os_pid} = key, janitor, start] <- alone,
                 not runs?(all, os_pid, start),
                 do: :ets.match_delete(@table, {key, :_, :_, {janitor, :_}, :_, :_})
           end
         end) do
      {:ok, pid} -> {:ok, pid}
      _error -> :error
    end
  catch
    :exit, _reason -> :error
  end

  # The task owns the kill of one row: the janitor does it, and the task lives until it is done. A
  # late end cannot delete or signal a row that replaced this one.
  defp start_reaper(row, what) do
    case Task.Supervisor.start_child(SwarmCode.Domain.TaskSupervisor, fn ->
           with {:error, reason} <- stop_row(row, what), do: exit({:shutdown, reason})
         end) do
      {:ok, pid} -> {:ok, pid}
      _error -> :error
    end
  catch
    :exit, _reason -> :error
  end

  # Stops what the row, which is out of the table already, was for: its own process, or with
  # `:all` everything its janitor watches.
  defp stop_row({{_run_id, os_pid}, _command, _started_at, watch, status, _conv} = row, what) do
    cond do
      watch != nil ->
        {janitor, _start} = watch

        case call(janitor, {:stop, what}) do
          {:ok, []} ->
            {:error, :none}

          {:ok, [_ | _]} ->
            :ok

          # `ps` had no answer, or the janitor none yet; in that case it drops the row itself.
          _unknown ->
            if Process.alive?(janitor),
              do: unchecked(row),
              else: stop_alone(row, what)
        end

      # Only what no janitor watches is signalled by its bare number.
      status == nil ->
        OSProcess.kill_tree(os_pid)

      true ->
        {:error, :none}
    end
  end

  # Of a row whose janitor is gone. That one may have ended with all it watched, or have died: the
  # process with the number is the row's own only if it started when the row says. Another janitor
  # takes it over then, with the rest of its group, and stops it.
  defp stop_alone({{run_id, os_pid} = key, command, _, {_janitor, start}, _, conv} = row, what) do
    with {:ok, all} <- OSProcess.processes(),
         true <- runs?(all, os_pid, start),
         own = Map.put(all[os_pid], :tree, OSProcess.trees(all, [os_pid])),
         left = all |> OSProcess.group_roots([own.pgid]) |> Map.put(os_pid, own),
         info = %{run_id: run_id, conversation_id: conv, command: command, left: fn -> left end},
         {:ok, _pids} = adopt(nil, info),
         janitor when is_pid(janitor) <- janitor_pid(key),
         # What a subshell of a command started is only in the group that the command leads.
         what = if(own.pgid == os_pid, do: :all, else: what),
         {:ok, [_ | _]} <- call(janitor, {:stop, what}) do
      :ok
    else
      none when none in [false, {:ok, []}] -> {:error, :none}
      _no_answer_or_left -> unchecked(row)
    end
  end

  # The process that has the number is the one that is meant.
  defp runs?(_all, _os_pid, nil), do: false
  defp runs?(all, os_pid, {:by, at}), do: is_map_key(all, os_pid) and all[os_pid].at <= at
  defp runs?(all, os_pid, start), do: all[os_pid][:start] == start

  defp unchecked(row) do
    put_back(row)
    {:error, :unchecked}
  end

  # As it was, unless another process of the run has its number by now.
  defp put_back(row) do
    :ets.insert_new(@table, row)
    GenServer.cast(__MODULE__, :watch)
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Waits until every asynchronous kill `kill_async/2` admitted has finished, or
  `timeout_ms` has passed (a monotonic deadline; `0` does not wait). A timeout
  does not stop or revoke anything: the reapers keep running and stay owned.
  """
  @spec await_reapers(non_neg_integer()) :: :ok | {:error, :timeout}
  def await_reapers(timeout_ms) when is_integer(timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + max(timeout_ms, 0)
    GenServer.call(__MODULE__, {:await, deadline}, :infinity)
  catch
    :exit, _no_server -> :ok
  end

  @doc """
  Remembers the processes `run_id`'s command left behind, and returns the key
  the janitor hands back to `delete/1` when they are gone.

  A command whose survivor could not be identified (no `jobs -p` line the shell
  agreed to print) is remembered under no pid at all rather than under a wrong
  one: `kill/2` would otherwise signal a pid that has already been recycled.
  """
  @spec put(String.t() | nil, [pos_integer()], String.t()) :: [{String.t() | nil, pos_integer()}]
  def put(run_id, os_pids, command), do: put(run_id, os_pids, command, nil)

  @doc """
  `put/3`, recording the janitor that holds this survivor's output ring and
  (spec 74 UX-9) the conversation the run belongs to.
  """
  @spec put(String.t() | nil, [pos_integer()], String.t(), pid() | nil, String.t() | nil) :: [
          {String.t() | nil, pos_integer()}
        ]
  def put(run_id, os_pids, command, janitor, conversation_id \\ nil) do
    started_at = DateTime.utc_now()

    for os_pid <- os_pids, is_integer(os_pid) and os_pid > 1 do
      key = {run_id, os_pid}
      insert(key, {command, started_at, janitor, conversation_id})
      key
    end
  end

  @doc "Forgets the keys `put/3` returned (the survivor's pipe finally closed)."
  @spec delete([{String.t() | nil, pos_integer()}] | {String.t() | nil, pos_integer()}) :: :ok
  def delete(keys) when is_list(keys), do: Enum.each(keys, &delete/1)

  def delete({_run_id, _os_pid} = key) do
    :ets.delete(@table, key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Everything `run_id` left **running**, oldest first.

  spec 67 T25: what has ended stays in the table for a few minutes so that one
  last `poll` can collect its exit code. It is not in this list — this is what
  the pane offers a Stop button for.
  """
  @spec list(String.t() | nil) :: [entry()]
  def list(run_id) do
    # spec 68 T10: filter at the ETS level with match_object.
    @table
    |> :ets.match_object({{run_id, :_}, :_, :_, :_, nil, :_})
    |> Enum.map(&entry/1)
    |> Enum.sort_by(& &1.started_at, DateTime)
  rescue
    ArgumentError -> []
  end

  @doc """
  spec 74 UX-9: everything the runs of `conversation_id` left **running**,
  grouped by run — `[{run_id, [entry]}]`, the run whose process started first
  first, each run's entries oldest first. `[]` for a nil conversation.
  """
  @spec list_conversation(String.t() | nil) :: [{String.t() | nil, [entry()]}]
  def list_conversation(conversation_id) when is_binary(conversation_id) do
    @table
    |> :ets.match_object({:_, :_, :_, :_, nil, conversation_id})
    |> Enum.map(&entry/1)
    |> Enum.group_by(& &1.run_id)
    |> Enum.map(fn {run_id, entries} ->
      {run_id, Enum.sort_by(entries, & &1.started_at, DateTime)}
    end)
    |> Enum.sort_by(fn {_run_id, [first | _]} -> first.started_at end, DateTime)
  rescue
    ArgumentError -> []
  end

  def list_conversation(_conversation_id), do: []

  @doc "Everything every run left running, oldest first."
  @spec list_all() :: [entry()]
  def list_all do
    # spec 68 T10: filter at the ETS level with match_object.
    @table
    |> :ets.match_object({:_, :_, :_, :_, nil, :_})
    |> Enum.map(&entry/1)
    |> Enum.sort_by(& &1.started_at, DateTime)
  rescue
    ArgumentError -> []
  end

  defp entry({{run_id, os_pid}, command, started_at, _watch, _status, conversation_id}),
    do: %{
      run_id: run_id,
      conversation_id: conversation_id,
      os_pid: os_pid,
      command: command,
      started_at: started_at
    }

  @doc """
  Kills one survivor **and its descendants** and forgets it.

  With the descendants because the pid `jobs -p` reported is usually a
  wrapper: `npm run dev` is npm, and the server is its child.

  spec 74 BUGS-54: the janitor decides what that means. A yielded shell that
  has exited is not signalled — its pid may already belong to someone else —
  the processes it left running are; a row whose shell is known to be gone is
  never signalled by pid either, even with no janitor left to ask.
  """
  @spec kill(String.t() | nil, pos_integer()) :: :ok
  def kill(run_id, os_pid) do
    _found = kill_found(run_id, os_pid, os_pid)
    :ok
  end

  # `:none` when nothing of it was found running, `:unchecked` when it may still run: its row is
  # back.
  defp kill_found(run_id, os_pid, what) do
    case reap(run_id, os_pid, what) do
      {:ok, pid} -> await_down(pid)
      :none -> {:error, :none}
      # The task could not start: the row is still there, so kill it here.
      {:error, :not_started} -> kill_direct(run_id, os_pid, what)
    end
  end

  # The caller waits on the owned reaper; the server never does.
  defp await_down(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:shutdown, reason}} when reason in [:none, :unchecked] ->
        {:error, reason}

      {:DOWN, ^ref, :process, ^pid, _reason} ->
        :ok
    end
  end

  defp kill_direct(run_id, os_pid, what) do
    case row({run_id, os_pid}) do
      nil ->
        {:error, :none}

      row ->
        delete({run_id, os_pid})
        stop_row(row, what)
    end
  end

  defp row(key) do
    List.first(:ets.lookup(@table, key))
  rescue
    ArgumentError -> nil
  end

  # The row says the process has not been seen to exit.
  defp running?(key), do: match?({_key, _command, _started_at, _watch, nil, _conv}, row(key))

  @doc """
  Kills everything `run_id` left running, also what took the place of a listed process since the
  last look. Returns how many were listed.
  """
  @spec kill_all(String.t() | nil) :: non_neg_integer()
  def kill_all(run_id) do
    entries = list(run_id)
    Enum.each(entries, &kill_found(run_id, &1.os_pid, :all))
    length(entries)
  end

  @doc """
  `kill/2` without waiting for the kill (spec 74 UI-SPEED-17).

  The row goes at once — the strip empties on the next render and `list/1`
  stops offering it — and the kill (a TERM, up to 500 ms of polls, then KILL)
  runs in the janitor, for a `TaskSupervisor` child that owns the request. The
  server registers that task and the exact row, so `await_reapers/1` still sees
  it. Quit keeps the synchronous `kill_all/1` for visible rows and joins the rest.
  """
  @spec kill_async(String.t() | nil, pos_integer()) :: :ok
  def kill_async(run_id, os_pid), do: kill_async(run_id, os_pid, os_pid)

  defp kill_async(run_id, os_pid, what) do
    case reap(run_id, os_pid, what) do
      {:ok, _pid} -> :ok
      :none -> :ok
      # The task could not start: the row is still there, so the direct kill
      # (the same janitor authority) does it.
      {:error, :not_started} -> kill_direct(run_id, os_pid, what)
    end

    :ok
  end

  defp reap(run_id, os_pid, what) do
    GenServer.call(__MODULE__, {:reap, run_id, os_pid, what})
  catch
    :exit, _reason -> {:error, :not_started}
  end

  @doc "`kill_all/1` with `kill_async/2` per row. Returns how many it signalled."
  @spec kill_all_async(String.t() | nil) :: non_neg_integer()
  def kill_all_async(run_id) do
    entries = list(run_id)
    Enum.each(entries, &kill_async(run_id, &1.os_pid, :all))
    length(entries)
  end

  defp insert(key, {command, started_at, janitor, conversation_id}) do
    watch = if janitor, do: {janitor, nil}
    :ets.insert(@table, {key, command, started_at, watch, nil, conversation_id})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # ------------------------------------------------------------------ T25: the janitor

  # What a survivor may have printed since the last read. Codex keeps 1 MiB per
  # process; this is one op's worth of catching up, and the model can poll again.
  @ring_bytes 64 * 1024

  # How long a finished survivor stays pollable, so a model that yielded can
  # still collect the exit code of the command it started.
  @linger_ms :timer.minutes(5)

  # spec 74 BUGS-54: how often a yielded command's janitor looks for the status
  # file of its shell. The look at everything listed sees one that left none.
  @shell_check_ms 1_000

  @doc """
  Hands `port` to a janitor process and registers what it is draining
  (spec 67 T1/T25). Returns the pids it registered. Without a port (nil) the
  janitor watches what a command left running with its output elsewhere.

  Must be called by the port's owner: `Port.connect/2` only works from there.
  `Port.close/1` is deliberately not an option — the survivor's next write would
  get EPIPE, which a shell ignores and Node and Python die on.

  `info` carries `:run_id`, `:conversation_id` (spec 74 UX-9), `:os_pids` (on
  the yield path the shell, which is still running), `:left` (what a command that
  is over left running, `RunCommand.left_running/4`, from a function that is
  called once the port is handed over), `:command`, `:tmp` (files the janitor
  removes once the pipe closes) and `:rc_file` (where the shell writes its exit
  status). spec 74 BUGS-54: the janitor watches the shell and, once it exits,
  records its status and registers what it left running.

  spec 74 BUGS-23: `Port.connect/2` redirects only *future* messages, so the
  output already queued in the caller's mailbox — everything the survivor
  printed while the op was reporting progress and running `ps` — used to be
  dropped with the op. It is drained into a backlog right after the connect
  and replayed by the janitor, in order, before anything newer. A port that
  closed before the handover hands over its real exit status (from that
  backlog, else the status file), never an invented 0.
  """
  @spec adopt(port() | nil, map()) :: {:ok, [pos_integer()]}
  def adopt(port, info) do
    parent = self()

    info =
      Map.merge(
        %{run_id: nil, conversation_id: nil, command: "", os_pids: [], tmp: [], rc_file: nil},
        info
      )

    case Task.Supervisor.start_child(__MODULE__.Supervisor, fn ->
           ref = Process.monitor(parent)

           # The keys are only known once the janitor's own pid is, so they
           # arrive in its first message rather than in the closure.
           receive do
             {^parent, :keys, keys, left, backlog} ->
               Process.demonitor(ref, [:flush])
               janitor(port, info, keys, left, backlog)

             {:DOWN, ^ref, :process, ^parent, _reason} ->
               :ok
           end
         end) do
      {:ok, janitor} ->
        backlog = if port, do: hand_over(port, janitor, info), else: []

        # spec 74 BUGS-23: the pids are read after the handover, so the `ps`
        # behind them no longer widens the window in which the
        # survivor's output lands in this process instead of the janitor.
        left = if fun = info[:left], do: fun.(), else: %{}
        pids = info.os_pids ++ Map.keys(left)
        keys = put(info.run_id, pids, info.command, janitor, info.conversation_id)

        send(janitor, {parent, :keys, keys, left, backlog})
        GenServer.cast(__MODULE__, :watch)
        {:ok, pids}

      _error ->
        close(port)
        {:ok, []}
    end
  end

  defp hand_over(port, janitor, info) do
    Port.connect(port, janitor)
    Process.unlink(port)
    backlog(port)
  rescue
    # The port closed between the drain decision and the handover: all
    # it ever sent is already here, the exit status included.
    _ -> port |> backlog() |> with_exit_status(port, info)
  end

  # Everything `port` sent that is still in this process's mailbox, oldest
  # first. After `Port.connect/2` and `Process.unlink/1` nothing new arrives.
  defp backlog(port, acc \\ []) do
    receive do
      {^port, _message} = message -> backlog(port, [message | acc])
      {:EXIT, ^port, _reason} = message -> backlog(port, [message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # A closed port whose exit status is not in the backlog: the shell's status
  # file says it, or the janitor is told the pipe is closed with no status.
  defp with_exit_status(backlog, port, info) do
    if Enum.any?(backlog, &match?({_port, {:exit_status, _status}}, &1)) do
      backlog
    else
      case read_rc(Map.get(info, :rc_file)) do
        nil -> backlog ++ [{:EXIT, port, :closed}]
        status -> backlog ++ [{port, {:exit_status, status}}]
      end
    end
  end

  defp read_rc(nil), do: nil

  defp read_rc(file) do
    with {:ok, text} <- File.read(file),
         {status, ""} <- Integer.parse(String.trim(text)) do
      status
    else
      _ -> nil
    end
  end

  @doc """
  Everything `os_pid` has printed since the last poll, and its exit code once it
  has one (spec 67 T25 / G25).

  `status` is nil while it runs. A survivor that has both finished and been read
  is forgotten, so the poll after that one reports it gone.

  spec 74 BUGS-54: a yielded shell that exited while something it started goes
  on answers its exit code (`:unknown` when the shell never reported one) and
  `survivors`, the pids it left running. It stays pollable and stoppable until
  they are gone too. Nobody but the shell learns how one of those ends: its
  status is `:unknown`. `quiet` is true when nothing more is printed here.
  """
  @spec poll(String.t() | nil, pos_integer()) ::
          {:ok,
           %{
             output: binary(),
             status: integer() | :unknown | nil,
             dropped: non_neg_integer(),
             survivors: [pos_integer()],
             quiet: boolean()
           }}
          | {:error, :unknown}
  def poll(run_id, os_pid), do: poll(run_id, nil, os_pid)

  @doc """
  spec 74 UX-9: `poll/2` from a run of `conversation_id` — the exact
  `{run_id, os_pid}` row, else that pid's row in another run of the same
  conversation (the next chat turn is a new run). Any other conversation's
  process is `{:error, :unknown}`.
  """
  @spec poll(String.t() | nil, String.t() | nil, pos_integer()) ::
          {:ok, map()} | {:error, :unknown}
  def poll(run_id, conversation_id, os_pid) do
    with {_run_id, _pid} = key <- find_key(run_id, conversation_id, os_pid),
         pid when is_pid(pid) <- janitor_pid(key) do
      answer = call(pid, {:poll, os_pid})

      # What it prints went with its janitor, but it still runs.
      if answer == {:error, :unknown} and running?(key) and not Process.alive?(pid),
        do: {:ok, %{output: "", status: nil, dropped: 0, survivors: [], quiet: true}},
        else: answer
    else
      _none -> {:error, :unknown}
    end
  end

  @doc """
  True while the process `poll/3` would answer for has not been seen to exit.
  It reads the table alone, so the output stays for the poll.
  """
  @spec running?(String.t() | nil, String.t() | nil, pos_integer()) :: boolean()
  def running?(run_id, conversation_id, os_pid) do
    case find_key(run_id, conversation_id, os_pid) do
      nil -> false
      key -> running?(key)
    end
  end

  @doc """
  Kills `os_pid` and its descendants and forgets it. `{:error, :unknown}` when it
  is not listed, `{:error, :none}` when nothing of it was found running, and
  `{:error, :unchecked}` when it may still run: `ps` did not answer, or it did
  not end. It stays listed then.
  """
  @spec stop(String.t() | nil, pos_integer()) :: :ok | {:error, :unknown | :none | :unchecked}
  def stop(run_id, os_pid), do: stop(run_id, nil, os_pid)

  @doc "spec 74 UX-9: `stop/2`, reaching the runs of `conversation_id` as `poll/3` does."
  @spec stop(String.t() | nil, String.t() | nil, pos_integer()) ::
          :ok | {:error, :unknown | :none | :unchecked}
  def stop(run_id, conversation_id, os_pid) do
    case find_key(run_id, conversation_id, os_pid) do
      {owner_run, ^os_pid} -> kill_found(owner_run, os_pid, os_pid)
      nil -> {:error, :unknown}
    end
  end

  @doc """
  `stop/3` for the survivors strip (spec 74 UI-SPEED-17): the row is gone at
  once and the kill runs in an owned task. The `run_command` tool's `stop:`
  keeps `stop/3`, whose `:ok` means the kill is done.
  """
  @spec stop_async(String.t() | nil, String.t() | nil, pos_integer()) :: :ok | {:error, :unknown}
  def stop_async(run_id, conversation_id, os_pid) do
    case find_key(run_id, conversation_id, os_pid) do
      {owner_run, ^os_pid} -> kill_async(owner_run, os_pid)
      nil -> {:error, :unknown}
    end
  end

  # spec 74 UX-9: the row the call means. Ownership is read from the stored
  # row, never from the caller: a pid of another conversation (or a row with
  # no conversation) is not found. Of several rows of one pid — a recycled pid
  # across turns — the running one wins, then the newest.
  defp find_key(run_id, conversation_id, os_pid) do
    exact = {run_id, os_pid}

    case :ets.lookup(@table, exact) do
      [_row] ->
        exact

      [] when is_binary(conversation_id) ->
        @table
        |> :ets.match_object({{:_, os_pid}, :_, :_, :_, :_, conversation_id})
        |> Enum.sort_by(fn {_key, _command, at, _watch, status, _conv} ->
          {status == nil, DateTime.to_unix(at, :microsecond)}
        end)
        |> List.last()
        |> case do
          {key, _command, _at, _watch, _status, _conv} -> key
          nil -> nil
        end

      [] ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  # One request to a janitor: `{:poll, os_pid}` or `{:stop, os_pid | :all}`. A
  # janitor that is gone, or does not answer in 30 s, is `{:error, :unknown}`:
  # it asks `ps` first, which can take seconds on a busy machine.
  defp call(pid, {message, os_pid}) do
    ref = Process.monitor(pid)
    send(pid, {message, os_pid, self(), ref})

    receive do
      {^ref, reply} ->
        Process.demonitor(ref, [:flush])
        {:ok, reply}

      {:DOWN, ^ref, :process, ^pid, _reason} ->
        {:error, :unknown}
    after
      30_000 ->
        Process.demonitor(ref, [:flush])
        {:error, :unknown}
    end
  end

  defp janitor_pid(key) do
    case row(key) do
      {_key, _command, _started_at, {pid, _start}, _status, _conv} -> pid
      _other -> nil
    end
  end

  # `shell` is the command itself, when it was still running. `survivors` is what
  # it left running, `%{pid => process}` (`OSProcess.group_roots/2`), each with
  # its tree as the last look showed it: besides a running shell, what `stop:`
  # may signal.
  defp janitor(port, info, keys, left, backlog) do
    shell =
      case info.os_pids do
        [os_pid | _] -> %{pid: os_pid, start: nil, exited: nil}
        [] -> nil
      end

    state = %{
      port: port,
      info: info,
      keys: keys,
      ring: SwarmCode.Domain.Tools.RunCommand.tail_new(),
      dropped: 0,
      status: nil,
      shell: shell,
      survivors: left,
      # A list of processes that was asked for before this says nothing new, and may still have
      # what was stopped since.
      looked_at: System.monotonic_time()
    }

    if shell, do: send(self(), :check_shell)
    note_starts(info, left)
    replay(backlog, state)
  end

  # spec 74 BUGS-23: what the op had already received, before anything newer.
  defp replay([], state), do: drain(state)

  defp replay([{from, {:data, data}} | rest], %{port: from} = state),
    do: replay(rest, push(state, IO.iodata_to_binary(data)))

  defp replay([{from, {:exit_status, status}} | _rest], %{port: from} = state),
    do: finish(%{state | status: status})

  defp replay([{:EXIT, from, _reason} | _rest], %{port: from} = state), do: finish(state)
  defp replay([_other | rest], state), do: replay(rest, state)

  # Nothing to read, nothing that runs and nobody left to answer for.
  defp drain(%{port: nil, survivors: none, keys: []}) when none == %{}, do: :ok

  defp drain(%{port: port} = state) do
    receive do
      {^port, {:data, data}} ->
        drain(push(state, IO.iodata_to_binary(data)))

      {^port, {:exit_status, status}} ->
        finish(%{state | status: status})

      {:EXIT, ^port, _reason} ->
        finish(state)

      :check_shell ->
        # The first time the start of the shell is written down.
        state = check_shell(state)
        state = if state.shell.start, do: state, else: looked(state)

        if state.shell.exited == nil,
          do: Process.send_after(self(), :check_shell, @shell_check_ms)

        drain(state)

      {:look, at, all} ->
        drain(if at > state.looked_at, do: seen(state, all), else: state)

      {:forget, os_pid} ->
        drain(forget(state, os_pid))

      {:poll, os_pid, from, ref} ->
        state = if state.survivors == %{}, do: state, else: looked(state)
        state = if last_answer?(state, os_pid), do: last_output(state), else: state
        send(from, {ref, taken(state, os_pid)})
        state = %{state | ring: SwarmCode.Domain.Tools.RunCommand.tail_new(), dropped: 0}
        drain(forget(state, os_pid))

      {:stop, what, from, ref} ->
        stop_request(state, what, from, ref)

      :shutdown ->
        :ok
    after
      if(over?(state), do: @linger_ms, else: :infinity) -> forget_all(state)
    end
  end

  # The command and everything it started are over. The rows keep their status
  # for `@linger_ms` so one last poll can report the exit code.
  defp over?(state),
    do: state.port == nil and state.survivors == %{} and not shell_runs?(state)

  defp shell_runs?(state), do: match?(%{exited: nil}, state.shell)

  defp forget_all(state) do
    Enum.each(state.info.tmp, &File.rm/1)
    Enum.each(state.keys, &drop/1)
  end

  # Of one that has ended, and has been read or was kept long enough. The shell
  # goes on answering for what it left, and for a pipe that is still open.
  defp forget(state, os_pid) do
    shell? = match?(%{pid: ^os_pid}, state.shell)

    if is_map_key(state.survivors, os_pid) or (shell? and not over?(state)) do
      state
    else
      {gone, keys} = Enum.split_with(state.keys, &match?({_run_id, ^os_pid}, &1))
      Enum.each(gone, &drop/1)
      %{state | keys: keys}
    end
  end

  # spec 74 BUGS-54: a yielded command's shell can exit while something it
  # started still holds the pipe, and `{:exit_status, _}` only comes when the
  # last writer closes it — so `poll` said "pending" forever and `stop:` killed
  # a dead pid. Every `@shell_check_ms`: the status file (the shell's EXIT trap
  # writes it, `exit N` included).
  # Once it is gone its status is recorded and what it left running is
  # registered under this janitor, so the pane lists it and Stop reaches it.
  # A pipe that is closed says so as well.
  defp check_shell(%{shell: %{exited: nil}, info: %{rc_file: rc_file}} = state) do
    over? = state.port == nil or (rc_file != nil and File.exists?(rc_file))
    if over?, do: shell_exited(state), else: state
  end

  defp check_shell(state), do: state

  # `all` is the list of processes that showed it, when one did.
  defp shell_exited(state, all \\ nil)

  defp shell_exited(%{shell: %{exited: nil} = shell, info: info} = state, all) do
    state = if all, do: state, else: %{state | looked_at: System.monotonic_time()}

    opts = [
      held?: state.port != nil,
      start: shell.start,
      exited?: state.status != nil,
      processes: all
    ]

    case SwarmCode.Domain.Tools.RunCommand.left_running(
           info.command,
           info.rc_file,
           shell.pid,
           opts
         ) do
      {:ok, left} ->
        status = read_rc(info.rc_file) || state.status || :unknown
        state = listed(state, left)
        mark_exited({info.run_id, shell.pid}, status)
        put_in(state.shell.exited, status)

      # What it left cannot be told without a list: the next check asks again.
      {:error, _named} ->
        state
    end
  end

  # The end of the pipe says how a shell ended that left no status.
  defp shell_exited(%{shell: %{exited: :unknown} = shell, status: status} = state, _all)
       when is_integer(status) do
    mark_exited({state.info.run_id, shell.pid}, status)
    put_in(state.shell.exited, status)
  end

  defp shell_exited(state, _all), do: state

  defp looked(state) do
    case look(state) do
      {:ok, state, _all} -> state
      :error -> state
    end
  end

  # Asks what runs, without waiting for the common look.
  defp look(state) do
    at = System.monotonic_time()

    if state.survivors == %{} and not shell_runs?(state) do
      {:ok, state, %{}}
    else
      with {:ok, all} <- OSProcess.processes(),
           do: {:ok, seen(%{state | looked_at: at}, all), all}
    end
  end

  defp seen(%{shell: %{pid: os_pid, exited: nil} = shell} = state, all) do
    case all[os_pid] do
      # Once its status is here, whatever has its number is another process.
      %{start: start} = found
      when state.status == nil and (shell.start == nil or shell.start == start) ->
        note_starts(state.info, %{os_pid => found})
        put_in(state.shell.start, start)

      _none_or_another ->
        shell_exited(state, all)
    end
  end

  defp seen(state, all) do
    survivors = Map.new(state.survivors, fn {pid, p} -> {pid, settled(p, all[pid])} end)
    note_starts(state.info, survivors)

    {ended, left} =
      Map.split_with(survivors, fn {os_pid, process} ->
        all[os_pid][:start] != process.start
      end)

    left =
      Map.new(left, fn {os_pid, process} ->
        {os_pid, Map.put(process, :tree, OSProcess.trees(all, [os_pid]))}
      end)

    if ended == %{},
      do: %{state | survivors: left},
      else: ended(%{state | survivors: left}, ended, all)
  end

  # A job that only the shell has named so far (`RunCommand.left_running/4`) ran at `named_at`. The
  # process that has its number and had started by then is the job; without one the job is over.
  defp settled(%{start: nil, named_at: named_at}, %{at: at} = found) when at <= named_at,
    do: found

  defp settled(%{start: nil} = job, _none_or_later), do: %{job | start: :over}
  defp settled(process, _found), do: process

  # What an ended process leaves in its group is listed in its place: a server
  # without its wrapper. A group's number is taken as long as it has a member, so
  # if another process has the number now, the group is no longer the same. Of a
  # job that only the shell had named nobody saw the group: it may be its own. For
  # any other job that number is not asked: a later process may have led it.
  defp ended(state, ended, all) do
    same? = fn group -> all[group] == nil or is_map_key(state.survivors, group) end

    groups =
      for {os_pid, %{pgid: pgid, start: start}} <- ended,
          group <- if(start == :over, do: [pgid, os_pid], else: [pgid]),
          same?.(group),
          do: group

    state = listed(state, OSProcess.group_roots(all, groups))

    for {os_pid, _process} <- ended do
      mark_exited({state.info.run_id, os_pid}, :unknown)
      Process.send_after(self(), {:forget, os_pid}, @linger_ms)
    end

    state
  end

  defp listed(%{info: info} = state, processes) do
    new = Map.drop(processes, Map.keys(state.survivors))
    keys = put(info.run_id, Map.keys(new), info.command, self(), info.conversation_id)
    if keys != [], do: GenServer.cast(__MODULE__, :watch)
    note_starts(info, new)
    %{state | survivors: Map.merge(state.survivors, new), keys: Enum.uniq(state.keys ++ keys)}
  end

  # Of a command that starts processes faster than they are stopped, the rest stays listed.
  @stop_rounds 5

  # What `stop:` kills: the shell itself while it runs, with what it started;
  # once it has exited, only what it left running — its own pid may already be
  # someone else's. Stopping the shell, or the last pid this janitor watches,
  # ends the janitor; stopping one of several survivors forgets that one and
  # keeps draining the rest.
  #
  # The janitor stops them itself, however long `ps` takes: whoever asked may
  # have given up, and nobody else knows these processes.
  defp stop_request(state, what, from, ref) do
    case stop(state, what, state.survivors, @stop_rounds, []) do
      {:ok, stopped, state} ->
        last? = state.survivors == %{} and not shell_runs?(state)

        state =
          if last?,
            do: forget_all(state),
            else: Enum.reduce([what | stopped], state, &forget(&2, &1))

        send(from, {ref, stopped})
        if not last?, do: drain(state)

      {:unknown, state} ->
        send(from, {ref, :unknown})
        drain(state)
    end
  end

  # Looks, stops what `what` means, and looks again, until nothing of it is found: a process can
  # start another one, or end by itself, between the look and the signal. `before` is what the last
  # look had shown. Without a list of processes nothing is signalled.
  defp stop(state, what, before, rounds, stopped) do
    with {:ok, state, all} <- state |> check_shell() |> look() do
      case targets(state, what, before, all) do
        [] ->
          {:ok, stopped, state}

        _left when rounds == 0 ->
          {:unknown, state}

        targets ->
          OSProcess.kill_known(OSProcess.trees(all, targets))
          stop(state, what, state.survivors, rounds - 1, targets ++ stopped)
      end
    else
      :error -> {:unknown, state}
    end
  end

  defp targets(state, what, before, all) do
    shell? = what == :all or match?(%{pid: ^what}, state.shell)

    cond do
      # What a subshell started (`(server &)`) is not in the shell's tree, but in its group.
      shell? and shell_runs?(state) ->
        Enum.uniq([state.shell.pid | Map.keys(OSProcess.group_roots(all, [state.shell.pid]))])

      shell? ->
        Map.keys(state.survivors)

      is_map_key(state.survivors, what) ->
        [what]

      is_map_key(before, what) ->
        in_place_of(what, before, state.survivors)

      true ->
        []
    end
  end

  # One that has just ended is stopped with what took its place: what was in its tree, or whatever
  # is new when it was the only one. What else is new may be another job's; it is listed now.
  defp in_place_of(os_pid, before, survivors) do
    new = Map.drop(survivors, Map.keys(before))
    tree = Map.new(before[os_pid].tree)

    for {pid, process} <- new,
        map_size(before) == 1 or tree[pid][:start] == process.start,
        do: pid
  end

  # The pipe is closed: nothing more comes from it. What the command left
  # running may go on without it.
  defp finish(state), do: state |> closed() |> drain()

  defp closed(state) do
    state = looked(shell_exited(%{state | port: nil}))
    # Until what a shell left is known, its files say where to look.
    if not shell_runs?(state), do: Enum.each(state.info.tmp, &File.rm/1)
    state
  end

  # The answer that says that a process is over is the last one for it, and what it printed last
  # may still be on its way here. The end of the pipe comes right after that, unless something else
  # holds it.
  @last_output_ms 500

  defp last_output(state, until \\ System.monotonic_time(:millisecond) + @last_output_ms)
  defp last_output(%{port: nil} = state, _until), do: state

  defp last_output(%{port: port} = state, until) do
    left = until - System.monotonic_time(:millisecond)

    # Looked at first: output that never stops would be read for good.
    if left <= 0 do
      state
    else
      receive do
        {^port, {:data, data}} ->
          last_output(push(state, IO.iodata_to_binary(data)), until)

        {^port, {:exit_status, status}} ->
          closed(%{state | status: status})

        {:EXIT, ^port, _reason} ->
          closed(state)
      after
        left -> state
      end
    end
  end

  # spec 73 T98: the ring is the same chunk queue as run_command's tail
  # (spec 73 T101) — `ring <> chunk` then `binary_part/3` copied 64 KB per
  # chunk of a chatty survivor for the life of the run. It is materialised
  # here, once per poll; the bytes the exact cut drops are counted with the
  # whole chunks dropped while streaming, so `dropped` reads as before.
  defp taken(%{ring: {_queue, size} = ring} = state, os_pid) do
    output = SwarmCode.Domain.Tools.RunCommand.tail_binary(ring, @ring_bytes)
    {status, survivors} = outcome(state, os_pid)

    %{
      output: output,
      status: status,
      dropped: state.dropped + (size - byte_size(output)),
      survivors: survivors,
      quiet: state.port == nil
    }
  end

  # spec 74 BUGS-54: the shell's own pid answers the shell's exit once it is
  # known, with what it left running.
  defp outcome(state, os_pid) do
    cond do
      match?(%{pid: ^os_pid, exited: nil}, state.shell) -> {nil, []}
      match?(%{pid: ^os_pid}, state.shell) -> {state.shell.exited, Map.keys(state.survivors)}
      is_map_key(state.survivors, os_pid) -> {nil, []}
      true -> {:unknown, []}
    end
  end

  defp last_answer?(state, os_pid),
    do: match?({status, []} when status != nil, outcome(state, os_pid))

  defp push(state, chunk) do
    {ring, dropped} = SwarmCode.Domain.Tools.RunCommand.tail_push(state.ring, chunk, @ring_bytes)
    %{state | ring: ring, dropped: state.dropped + dropped}
  end

  # Without this janitor only the row can tell its process from a later one with the number.
  defp note_starts(info, processes) do
    for {os_pid, process} <- processes, janitor_pid({info.run_id, os_pid}) == self() do
      start = process.start || {:by, process.named_at}
      :ets.update_element(@table, {info.run_id, os_pid}, {4, {self(), start}})
    end
  rescue
    ArgumentError -> :ok
  end

  # spec 74 BUGS-23: a pipe that closed without a status is `:unknown`, not a
  # made-up 0 — either way the row leaves `list/1`.
  defp mark_exited(key, status) do
    if janitor_pid(key) == self(), do: :ets.update_element(@table, key, {5, status})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # The row is another janitor's when a later process of the run got the number.
  defp drop(key), do: if(janitor_pid(key) == self(), do: delete(key))

  defp close(nil), do: :ok

  defp close(port) do
    Port.close(port)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end
