defmodule SwarmCode.Domain.Engine.CrashReport do
  @moduledoc """
  What a crash report says about a process that holds a conversation: names, ids and sizes,
  never the text.

  OTP logs a crashed process with its last message, its state, the reason (the value that did
  not match is part of it) and the arguments of the call that failed. In this app those are
  prompts, answers, tool arguments and whole histories.

    * `format_status/2` is a server's `format_status/1`. OTP calls it for `:sys.get_status/1`
      and before it logs the server's crash.
    * `clean/1` is for the primary filter of a log. It covers what no server's callback sees:
      the call that failed, a task's arguments, a supervisor's reports, other servers.
    * `format/3` is for a log line of our own about a failure that was caught.

  An exception's own message stays, since it says what went wrong, but for the strings it quotes:
  a library prints the whole value, or the whole row, it could not use. That of one raised in an
  evaluated program (a workflow) is only a size: its author puts into it whatever the program
  holds, an agent's answer too.
  Nothing here raises (`:logger` removes a filter that does), and no term is walked further than
  a few nested tuples: a report must not fail or take long.
  """

  alias SwarmCode.Domain.LLM.Chunks

  # What `outline/1` puts in a term's place. An outlined term is its own outline, so a report
  # that a server has already cleaned keeps its sizes in the log's filter.
  @sizes [:bytes, :bits, :items, :keys, :fields, :struct]

  # Tuples nest: a queue and a tree are tuples, however much they hold.
  @depth 4
  @fields 8

  # The fields of an exception that hold the value it is about.
  @values [:key, :term, :value, :original]

  # A string as `inspect/1` writes it, and how long a message is searched for them.
  @quoted ~r/"(?:[^"\\]++|\\.)*+"|<<[^>]*+>>/s
  @words 8_192

  # Of a mailbox or a queue; `Logger` prints no more of a list.
  @events 50

  # What `Logger` reads of a crashed process's dictionary: names and ids.
  @dictionary [
    :"$logger_metadata$",
    :"$ancestors",
    :"$callers",
    :"$initial_call",
    :logger_enabled
  ]

  defguardp is_proper(list) when is_list(list) and length(list) >= 0

  @doc "The map of a `format_status/1` callback without its text; `keep` names the state's ids."
  @spec format_status(map(), [atom()]) :: map()
  def format_status(status, keep) do
    Map.new(status, fn
      {:state, %{} = state} -> {:state, sizes(state, keep)}
      {:message, message} -> {:message, outline(message)}
      {:reason, reason} -> {:reason, ended(reason)}
      # The events of `:sys.log/2` are messages and states.
      {:log, _events} -> {:log, []}
      {key, value} -> {key, outline(value)}
    end)
  end

  defp sizes(state, keep) do
    for {key, value} <- Map.delete(state, :__struct__), into: %{} do
      if key in keep, do: {key, value}, else: {outline(key), outline(value)}
    end
  end

  @doc "A report of `:logger` (the map in `msg: {:report, map}`) without its text."
  @spec clean(map()) :: map()
  def clean(report) do
    cleaned(report)
  rescue
    # Of another shape than its label promises: only the label is left, and not as one, or
    # `Logger` would look for the rest.
    _unexpected -> %{unexpected_report: outline(Map.get(report, :label))}
  end

  defp cleaned(%{label: {server, :terminate}} = report)
       when server in [:gen_server, :gen_event] do
    report
    |> Map.replace_lazy(:last_message, &outline/1)
    |> Map.replace_lazy(:state, &outline/1)
    |> Map.replace_lazy(:reason, &ended/1)
    |> Map.replace(:log, [])
  end

  defp cleaned(%{label: {:gen_statem, :terminate}} = report) do
    {class, reason, stack} = report.reason
    {reason, stack} = failure(class, reason, stack)

    report
    |> Map.put(:reason, {class, reason, stack})
    |> Map.replace_lazy(:queue, &events/1)
    |> Map.replace_lazy(:postponed, &events/1)
    |> Map.replace_lazy(:state, &outline/1)
    |> Map.replace_lazy(:timeouts, &outline/1)
    |> Map.replace(:log, [])
  end

  defp cleaned(%{label: {Task.Supervisor, :terminating}} = report) do
    task =
      report.report
      |> Map.replace_lazy(:args, &arguments/1)
      |> Map.replace_lazy(:reason, &ended/1)

    %{report | report: task}
  end

  # The process's mailbox and dictionary are here too, and those of the processes linked to it:
  # a log at level debug prints them.
  defp cleaned(%{label: {:proc_lib, :crash}} = report) do
    [info, linked] = report.report

    linked =
      Enum.map(linked, fn
        {:neighbour, neighbour} -> {:neighbour, keyed(neighbour)}
        other -> outline(other)
      end)

    %{report | report: [keyed(info), linked]}
  end

  # A server without a clause for a message logs it.
  defp cleaned(%{label: {GenServer, :no_handle_info}} = report),
    do: update_in(report.report.message, &outline/1)

  defp cleaned(%{label: {:supervisor, _what}, report: info} = report),
    do: %{report | report: keyed(info)}

  defp cleaned(report), do: report

  @doc """
  What `Exception.format/3` says of a failure that was caught, without its text. The filter of a
  log cannot clean a line that is a string already. The reason of a task that ended is an `:exit`.
  """
  @spec format(Exception.kind(), term(), Exception.stacktrace()) :: String.t()
  def format(kind, reason, stack \\ []) do
    {reason, stack} = failure(kind, reason, stack)
    Exception.format(kind, reason, stack)
  rescue
    _unexpected -> "** (#{kind}) a failure that could not be read"
  end

  @doc """
  The shape of a term: atoms, numbers, pids and functions as they are, a small tuple with its
  elements outlined, a size for the rest. `{:error, "no such file"}` is
  `{:error, {:bytes, 12}}`.
  """
  @spec outline(term()) :: term()
  def outline(term), do: outline(term, @depth)

  defp outline(term, _depth) when is_binary(term), do: {:bytes, byte_size(term)}
  defp outline(term, _depth) when is_bitstring(term), do: {:bits, bit_size(term)}
  defp outline(%Chunks{size: size}, _depth) when is_integer(size), do: {:bytes, size}
  defp outline(%MapSet{map: %{} = map}, _depth), do: {:items, map_size(map)}
  defp outline(%module{}, _depth), do: {:struct, module}
  defp outline(term, _depth) when is_map(term), do: {:keys, map_size(term)}
  defp outline(term, _depth) when is_proper(term), do: {:items, length(term)}
  defp outline(term, _depth) when is_list(term), do: {:items, :improper}

  defp outline({size, n} = term, _depth) when size in @sizes and (is_integer(n) or is_atom(n)),
    do: term

  defp outline(term, depth) when is_tuple(term) and tuple_size(term) <= @fields and depth > 0,
    do: term |> Tuple.to_list() |> Enum.map(&outline(&1, depth - 1)) |> List.to_tuple()

  defp outline(term, _depth) when is_tuple(term), do: {:fields, tuple_size(term)}
  defp outline(term, _depth), do: term

  ## ------------------------------------------------------------------ private

  # Supervisors and `:proc_lib` report a list of pairs, and its order is part of its shape.
  defp keyed(info) when is_proper(info) do
    Enum.map(info, fn
      {:reason, reason} ->
        {:reason, ended(reason)}

      {:error_info, {class, reason, stack}} ->
        {reason, stack} = failure(class, reason, stack)
        {:error_info, {class, reason, stack}}

      {:messages, messages} ->
        {:messages, events(messages)}

      {:dictionary, dictionary} ->
        {:dictionary, Enum.map(dictionary, &entry_of_dictionary/1)}

      # A child is started with its prompt and history: only their number.
      {:offender, offender} ->
        {:offender, keyed(offender)}

      {:mfargs, {m, f, args}} when is_proper(args) ->
        {:mfargs, {m, f, length(args)}}

      pair ->
        pair
    end)
  end

  defp keyed(info), do: outline(info)

  defp entry_of_dictionary({key, value}) when key in @dictionary, do: {key, value}
  defp entry_of_dictionary({key, value}), do: {outline(key), outline(value)}

  defp events(events) when is_proper(events),
    do: events |> Enum.take(@events) |> Enum.map(&outline/1)

  defp events(events), do: outline(events)

  # Only what was raised is asked for its message.
  defp failure(:error, reason, stack), do: failure(reason, stack)
  defp failure(_kind, %{__exception__: true} = e, stack), do: {ended(e), stack(stack)}
  defp failure(_kind, reason, stack), do: failure(reason, stack)

  defp failure(reason, stack) do
    reason = reason(reason)
    {if(evaluated?(stack), do: without_words(reason), else: reason), stack(stack)}
  end

  # Whether the code that failed was evaluated: Elixir and Erlang call it from these.
  defp evaluated?(stack) when is_proper(stack) do
    Enum.any?(stack, fn
      {:elixir, :eval_external_handler, _args, _location} -> true
      {:erl_eval, _function, _args, _location} -> true
      _compiled -> false
    end)
  end

  defp evaluated?(_stack), do: false

  defp without_words(%{__exception__: true} = exception) do
    :maps.map(
      fn _field, value -> if is_binary(value), do: size(value), else: value end,
      exception
    )
  end

  defp without_words(reason), do: reason

  defp words(message) when is_binary(message) and byte_size(message) <= @words,
    do: Regex.replace(@quoted, message, &size/1)

  defp words(message) when is_binary(message), do: size(message)
  defp words(message), do: outline(message)

  defp size(text), do: "(#{byte_size(text)} bytes)"

  # The reason of a process that ended. An exception without a stacktrace, on its own or in a
  # tuple, is printed with all its fields, and any of them can hold what it is about.
  defp ended(%{__exception__: true} = exception) do
    :maps.map(
      fn
        field, value when field in [:__struct__, :__exception__, :message, :args, :changeset] ->
          value

        _field, value ->
          outline(value)
      end,
      reason(exception)
    )
  end

  defp ended(reason), do: reason(reason)

  # With its stacktrace, an exception, or an error of the runtime such as `{:badmatch, value}`.
  defp reason({reason, [{m, f, _args, location} | _] = stack})
       when is_atom(m) and is_atom(f) and is_list(location),
       do: failure(reason, stack)

  defp reason({reason, [{fun, _args, location} | _] = stack})
       when is_function(fun) and is_list(location),
       do: failure(reason, stack)

  defp reason({%{__exception__: true} = exception, []}), do: {reason(exception), []}

  # A child whose start raised, and the same below another supervisor.
  defp reason({:EXIT, reason}), do: {:EXIT, ended(reason)}

  defp reason({:shutdown, {:failed_to_start_child, id, reason}}),
    do: {:shutdown, {:failed_to_start_child, id, ended(reason)}}

  # What this app wraps a failure in on its way to a log line.
  defp reason({tag, reason}) when tag in [:error, :exit, :start_failed],
    do: {tag, ended(reason)}

  # A function called with the wrong number of arguments: the message counts them.
  defp reason({:badarity, {fun, args}}) when is_function(fun),
    do: {:badarity, {fun, arguments(args)}}

  # The exit of a call that found nobody: `{:noproc, {GenServer, :call, arguments}}`.
  defp reason({reason, {m, f, args}})
       when is_atom(m) and is_atom(f) and is_proper(args) and length(args) <= @fields,
       do: {reason(reason), {m, f, Enum.map(args, &outline/1)}}

  defp reason(%{__exception__: true} = exception) do
    @values
    |> Enum.reduce(exception, &Map.replace_lazy(&2, &1, fn v -> outline(v) end))
    |> Map.replace_lazy(:args, &arguments/1)
    |> Map.replace_lazy(:message, &words/1)
    |> Map.replace_lazy(:changeset, &changeset/1)
  end

  defp reason(%Ecto.Changeset{} = changeset), do: changeset(changeset)
  defp reason(reason), do: outline(reason)

  defp arguments(args) when is_proper(args), do: Enum.map(args, &outline/1)
  defp arguments(args), do: outline(args)

  # The message of the exception is made from the changeset: which fields were wrong and how
  # stays, what was in them does not. Without `types` nothing looks into the changes.
  defp changeset(%Ecto.Changeset{changes: changes, errors: errors} = changeset)
       when is_map(changes) and is_proper(errors) do
    %{
      changeset
      | changes: Map.new(changes, fn {field, value} -> {field, outline(value)} end),
        errors: Enum.map(errors, &invalid/1),
        data: outline(changeset.data),
        params: outline(changeset.params),
        types: %{}
    }
  end

  defp changeset(changeset), do: outline(changeset)

  defp invalid({field, {message, details}}) when is_proper(details) do
    details =
      Enum.map(details, fn
        {key, value} -> {key, outline(value)}
        other -> outline(other)
      end)

    {field, {message, details}}
  end

  defp invalid(other), do: outline(other)

  defp stack(stack) when is_proper(stack), do: Enum.map(stack, &entry/1)
  defp stack(stack), do: outline(stack)

  # The call that failed has its arguments where the others have their number. OTP explains an
  # argument error by looking at them (`:error_info`), which outlines would only mislead.
  defp entry({m, f, args, location}) when is_proper(args) and is_proper(location),
    do: {m, f, Enum.map(args, &outline/1), List.keydelete(location, :error_info, 0)}

  defp entry({fun, args, location}) when is_proper(args) and is_proper(location),
    do: {fun, Enum.map(args, &outline/1), List.keydelete(location, :error_info, 0)}

  # A text joined to a value that is none fails without a call: the value is in the location.
  defp entry({m, f, arity, location}) when is_integer(arity), do: {m, f, arity, cause(location)}
  defp entry({fun, arity, location}) when is_integer(arity), do: {fun, arity, cause(location)}
  defp entry(entry), do: outline(entry)

  defp cause(location) when is_proper(location) do
    Enum.map(location, fn
      {:error_info, %{cause: cause} = info} -> {:error_info, %{info | cause: outline(cause)}}
      other -> other
    end)
  end

  defp cause(location), do: location
end
