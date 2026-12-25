defmodule SwarmCode.Domain.Engine.CrashReportTest do
  @moduledoc "What a crash report shows of a conversation: names, ids and sizes, never the text."
  use ExUnit.Case, async: true

  alias SwarmCode.Domain.Engine.{AgentServer, CrashReport, RunServer}
  alias SwarmCode.Domain.LLM.Chunks
  alias SwarmCode.Domain.Research
  alias SwarmCode.Domain.Workflows.Runner

  @text "what the person wrote"
  @bytes byte_size(@text)

  defp text?(term), do: inspect(term, limit: :infinity, printable_limit: :infinity) =~ @text

  describe "outline/1" do
    test "keeps names and numbers and gives a size for the rest" do
      ref = make_ref()

      assert CrashReport.outline(@text) == {:bytes, @bytes}
      assert CrashReport.outline(<<1::3>>) == {:bits, 3}
      assert CrashReport.outline([@text, @text]) == {:items, 2}
      assert CrashReport.outline([@text | @text]) == {:items, :improper}
      assert CrashReport.outline(%{@text => @text}) == {:keys, 1}

      assert CrashReport.outline(%SwarmCode.Domain.LLM.Result{text: @text}) ==
               {:struct, SwarmCode.Domain.LLM.Result}

      assert CrashReport.outline(Chunks.new(@text)) == {:bytes, @bytes}
      assert CrashReport.outline(MapSet.new([@text])) == {:items, 1}

      for term <- [:done, nil, 1, 1.5, self(), ref], do: assert(CrashReport.outline(term) == term)

      assert CrashReport.outline({:op_done, ref, {:ok, @text}}) ==
               {:op_done, ref, {:ok, {:bytes, @bytes}}}
    end

    test "stops at large and at deeply nested tuples" do
      assert CrashReport.outline(List.to_tuple(Enum.to_list(1..20))) == {:fields, 20}
      deep = Enum.reduce(1..50, @text, fn _, inner -> {:next, inner} end)
      refute text?(CrashReport.outline(deep))

      assert CrashReport.outline(deep) ==
               {:next, {:next, {:next, {:next, {:fields, 2}}}}}
    end

    test "an outline is its own outline" do
      for term <- [@text, [@text], %{a: 1}, {:ok, @text}, {1, 2, 3, 4, 5, 6, 7, 8, 9}] do
        outlined = CrashReport.outline(term)
        assert CrashReport.outline(outlined) == outlined
      end
    end
  end

  describe "format_status/1 of the servers of a run" do
    @servers [AgentServer, RunServer, Runner, Research.Server]

    test "every part of a crash is there without its text" do
      state = %{
        run_id: "run-1",
        node_id: "node-1",
        root_node_id: "node-0",
        turn: 3,
        status: :thinking,
        system: @text,
        messages: [%{role: "user", content: @text}],
        nodes: %{"node-1" => %{result: @text}},
        assistant_text: Chunks.new(@text),
        steer: [@text | @text],
        held: {:inline_compact, "node-1", [@text], @text}
      }

      status = %{
        state: state,
        message: {:"$gen_cast", {:user_message, @text, []}},
        reason: {:badkey, :missing, state},
        log: [{:in, {:user_message, @text}}],
        # OTP may add keys.
        later: @text
      }

      for server <- @servers do
        # What OTP asks before it uses the callback.
        Code.ensure_loaded!(server)
        assert function_exported?(server, :format_status, 1)
        shown = server.format_status(status)

        assert Map.keys(shown) == Map.keys(status)
        refute text?(shown)
        assert shown.message == {:"$gen_cast", {:user_message, {:bytes, @bytes}, {:items, 0}}}
        assert shown.reason == {:badkey, :missing, {:keys, map_size(state)}}
        assert Map.keys(shown.state) == Map.keys(state)

        assert %{
                 turn: 3,
                 status: :thinking,
                 system: {:bytes, @bytes},
                 messages: {:items, 1},
                 nodes: {:keys, 1},
                 assistant_text: {:bytes, @bytes},
                 steer: {:items, :improper}
               } = shown.state
      end

      assert %{run_id: "run-1", node_id: "node-1"} = AgentServer.format_status(status).state
      assert %{root_node_id: "node-0"} = RunServer.format_status(status).state
      assert %{run_id: "run-1"} = Runner.format_status(status).state
      assert %{run_id: "run-1"} = Research.Server.format_status(status).state
    end

    test "whatever is asked about, it answers with the same keys" do
      odd = [nil, @text, [@text | @text], {@text}, %{@text => @text}, Chunks.new(@text)]

      for server <- @servers, term <- odd do
        # What `:sys.get_status/1` asks with, and a crash.
        for keys <- [[:state, :log], [:state, :log, :message, :reason]] do
          shown = server.format_status(Map.new(keys, &{&1, term}))
          assert Enum.sort(Map.keys(shown)) == Enum.sort(keys)
          refute text?(shown)
        end
      end
    end
  end

  describe "clean/1" do
    defp caught(fun) do
      fun.()
    catch
      kind, reason -> {kind, reason, __STACKTRACE__}
    end

    defp fail_on(value), do: %{wanted: _} = Function.identity(value)
    defp only_atoms(value) when is_atom(value), do: value

    defp invalid do
      {%{note: @text}, %{role: :string, content: :string}}
      |> Ecto.Changeset.cast(%{"content" => @text, "role" => ""}, [:role, :content])
      |> Ecto.Changeset.validate_required([:role])
      |> Ecto.Changeset.validate_change(:content, fn :content, text ->
        [content: {"is too short", [text: text]}]
      end)
    end

    # What `Logger` makes of the reason of a crash.
    defp printed({reason, stack}), do: Exception.format_exit({reason, stack})

    test "the reason names the call and the kind of value, not the value" do
      errors = [
        {fn -> fail_on(@text) end, "no match of right hand side value: {:bytes, 21}"},
        {fn -> only_atoms(@text) end, "only_atoms({:bytes, 21})"},
        {fn -> Map.fetch!(%{@text => 1}, :missing) end, "key :missing not found in"},
        {fn -> String.to_integer(@text) end, "binary_to_integer({:bytes, 21})"},
        # The message has the whole string in it, or the whole struct.
        {fn -> Jason.encode!(@text <> <<0xFF>>) end, "invalid byte 0xFF in ("},
        {fn ->
           raise Ecto.StaleEntryError, action: :update, changeset: %{data: %{note: @text}}
         end, "attempted to update a stale struct:\n\n%{note: (23 bytes)}"},
        {fn -> raise("no \"a \\\" b\" here") end, "(RuntimeError) no (8 bytes) here"},
        {fn -> apply(__MODULE__, :not_there, [@text]) end, "not_there({:bytes, 21})"},
        {fn -> Enum.count(Function.identity(@text)) end, "protocol Enumerable not implemented"},
        {fn -> Function.identity(fn -> :ok end).(@text) end,
         "with arity 0 called with 1 argument ({:bytes, 21})"},
        # The value is in the location of the stack's first entry.
        {fn -> "it said: " <> Function.identity({:error, @text}) end,
         "expected a binary but got: {:error, {:bytes, 21}}"},
        {fn -> Ecto.Changeset.apply_action!(invalid(), :insert) end, "could not perform insert"},
        {fn -> Ecto.Changeset.apply_action!(invalid(), :insert) end, ~s(role: [{"can't be blank")}
      ]

      for {fun, said} <- errors do
        {:error, reason, stack} = caught(fun)
        report = %{label: {:gen_server, :terminate}, reason: {reason, stack}, last_message: @text}
        cleaned = CrashReport.clean(report)

        refute text?(cleaned)
        assert cleaned.last_message == {:bytes, @bytes}
        assert printed(cleaned.reason) =~ said
        # The way to the failure stays.
        assert printed(cleaned.reason) =~ "crash_report_test.exs"
      end
    end

    test "an exception that was raised keeps its message and loses the value" do
      raised = {%RuntimeError{message: "the disk is full"}, []}

      report = %{
        label: {:gen_server, :terminate},
        reason: raised,
        last_message: nil,
        state: @text
      }

      assert %{reason: ^raised, state: {:bytes, @bytes}} = CrashReport.clean(report)

      kept = %{report | reason: %RuntimeError{message: "the disk is full"}}
      assert CrashReport.clean(kept).reason == %RuntimeError{message: "the disk is full"}

      held = %{report | reason: %KeyError{key: :a, term: %{text: @text}}}
      assert CrashReport.clean(held).reason == %KeyError{key: :a, term: {:keys, 1}}

      asked = %{report | reason: %KeyError{key: @text, term: %{}}}
      assert CrashReport.clean(asked).reason == %KeyError{key: {:bytes, @bytes}, term: {:keys, 0}}

      called = %{report | reason: %BadArityError{function: &only_atoms/1, args: [@text, 1]}}
      assert CrashReport.clean(called).reason.args == [{:bytes, @bytes}, 1]
    end

    # On its own or in a tuple it is inspected, field by field, not asked for its message.
    test "an exception that is only passed on loses what its fields hold" do
      for exception <- [
            %Jason.DecodeError{position: 3, token: nil, data: @text},
            %SyntaxError{file: "a.exs", line: 1, column: 1, snippet: @text, description: "no"},
            %UnicodeConversionError{encoded: @text, message: "invalid"}
          ],
          reason <- [
            exception,
            {:error, exception},
            {:exit, exception},
            {:start_failed, exception},
            {exception, []},
            {:error, {exception, []}}
          ] do
        refute text?(CrashReport.format(:exit, reason))
        report = %{label: {:gen_server, :terminate}, reason: reason, last_message: nil}
        refute text?(CrashReport.clean(report).reason)

        info = [error_info: {:exit, reason, []}]
        refute text?(CrashReport.clean(%{label: {:proc_lib, :crash}, report: [info, []]}))
        refute text?(CrashReport.format_status(%{reason: reason}, []))
      end

      said = CrashReport.format(:exit, {:error, %RuntimeError{message: "the disk is full"}})
      assert said == ~s(** (exit\) {:error, %RuntimeError{message: "the disk is full"}})
    end

    test "the exit of a call keeps who was called" do
      call = {GenServer, :call, [:nobody_here, {:say, @text}, 5_000]}
      report = %{label: {:gen_server, :terminate}, reason: {:noproc, call}}
      cleaned = CrashReport.clean(report)
      refute text?(cleaned)

      assert printed(cleaned.reason) =~
               "GenServer.call(:nobody_here, {:say, {:bytes, 21}}, 5000)"
    end

    test "a task's arguments, a process's error and a supervisor's child" do
      {:error, reason, stack} = caught(fn -> fail_on(@text) end)

      reports = [
        %{
          label: {Task.Supervisor, :terminating},
          report: %{args: [@text, 1], reason: {reason, stack}, name: self()}
        },
        %{
          label: {:proc_lib, :crash},
          report: [[initial_call: {A, :b, 1}, error_info: {:error, reason, stack}], []]
        },
        %{
          label: {:supervisor, :child_terminated},
          report: [
            supervisor: {self(), Some.Supervisor},
            errorContext: :child_terminated,
            reason: {reason, stack},
            offender: [pid: self(), id: :agent, mfargs: {A, :start_link, [@text]}]
          ]
        }
      ]

      [task, process, child] = Enum.map(reports, &CrashReport.clean/1)
      for report <- [task, process, child], do: refute(text?(report))

      assert task.report.args == [{:bytes, @bytes}, 1]

      assert [[initial_call: _, error_info: {:error, {:badmatch, _}, [_ | _]}], []] =
               process.report

      assert [
               supervisor: {_, Some.Supervisor},
               errorContext: :child_terminated,
               reason: {_, _},
               offender: [pid: _, id: :agent, mfargs: {A, :start_link, 1}]
             ] = child.report
    end

    test "a child whose start failed says why and where, also below another supervisor" do
      {:error, reason, stack} = caught(fn -> fail_on(@text) end)
      raised = {%RuntimeError{message: "cannot open the window"}, stack}

      for {failure, said} <- [
            {{reason, stack}, "no match of right hand side value: {:bytes, 21}"},
            {raised, "cannot open the window"}
          ],
          reason <- [
            {:EXIT, failure},
            {:shutdown, {:failed_to_start_child, :window, {:EXIT, failure}}}
          ] do
        report = %{
          label: {:supervisor, :start_error},
          report: [
            supervisor: {self(), Some.Supervisor},
            errorContext: :start_error,
            reason: reason,
            offender: [pid: :undefined, id: :window, mfargs: {A, :start_link, [@text]}]
          ]
        }

        cleaned = CrashReport.clean(report)
        refute text?(cleaned)

        # What `Logger` prints of it.
        why = with {:EXIT, why} <- cleaned.report[:reason], do: why
        shown = Exception.format_exit(why)
        assert shown =~ said
        assert shown =~ "crash_report_test.exs"
      end
    end

    test "a changeset that is no changeset any more does not make a report fail" do
      {:error, _reason, stack} = caught(fn -> fail_on(@text) end)
      whole = struct(Ecto.Changeset, action: :insert, changes: %{note: @text}, params: %{})

      for {changeset, shown} <- [
            {nil, nil},
            {%{note: @text}, {:keys, 1}},
            {%{whole | errors: nil}, {:struct, Ecto.Changeset}},
            {%{whole | changes: nil}, {:struct, Ecto.Changeset}}
          ],
          stack <- [stack, []] do
        reason = %Ecto.InvalidChangesetError{action: :insert, changeset: changeset}
        report = %{label: {:gen_server, :terminate}, reason: {reason, stack}}
        assert %{reason: {cleaned, _stack}} = CrashReport.clean(report)
        assert cleaned == %Ecto.InvalidChangesetError{action: :insert, changeset: shown}
      end

      odd = %{whole | errors: [@text, note: {"is odd", [@text]}]}
      reason = %Ecto.InvalidChangesetError{action: :insert, changeset: odd}
      report = %{label: {:gen_server, :terminate}, reason: {reason, stack}}
      assert %{reason: {%{changeset: cleaned}, _stack}} = CrashReport.clean(report)
      assert cleaned.errors == [{:bytes, @bytes}, note: {"is odd", [{:bytes, @bytes}]}]
      assert cleaned.changes == %{note: {:bytes, @bytes}}
    end

    test "a value that only looks like a set does not make a report fail" do
      for set <- [Map.put(MapSet.new(), :map, nil), Map.delete(MapSet.new(), :map)] do
        report = %{label: {:gen_server, :terminate}, reason: {:badmatch, set}, state: set}
        assert CrashReport.clean(report).reason == {:badmatch, {:struct, MapSet}}
      end
    end

    # The filter of a log is removed when it raises, and every later report is then printed whole.
    test "a report of another shape than expected says only that" do
      for report <- [
            %{label: {:gen_statem, :terminate}, reason: @text, queue: [:a | @text]},
            %{label: {Task.Supervisor, :terminating}, report: @text},
            %{label: {:proc_lib, :crash}, report: @text}
          ] do
        assert CrashReport.clean(report) == %{unexpected_report: report.label}
      end
    end

    test "a state machine's events, data and reason are sizes, its state's name stays" do
      {:error, reason, stack} = caught(fn -> fail_on(@text) end)

      report = %{
        label: {:gen_statem, :terminate},
        name: self(),
        queue: [{:cast, {:request, @text}}, {:info, @text}],
        postponed: [{{:call, {self(), make_ref()}}, {:say, @text}}],
        modules: [__MODULE__],
        callback_mode: :state_functions,
        state_enter: false,
        state: {:connected, %{requests: [@text]}},
        timeouts: {1, [{{:timeout, :idle}, @text}]},
        log: [@text],
        reason: {:error, reason, stack},
        client_info: :undefined,
        process_label: :undefined
      }

      cleaned = CrashReport.clean(report)
      refute text?(cleaned)
      assert Map.keys(cleaned) == Map.keys(report)
      assert cleaned.queue == [{:cast, {:request, {:bytes, @bytes}}}, {:info, {:bytes, @bytes}}]
      assert [{{:call, {_, _}}, {:say, {:bytes, @bytes}}}] = cleaned.postponed
      assert cleaned.state == {:connected, {:keys, 1}}
      assert {:error, {:badmatch, {:bytes, @bytes}}, [_ | _]} = cleaned.reason

      assert Map.take(cleaned, [:name, :modules, :callback_mode, :state_enter]) ==
               Map.take(report, [:name, :modules, :callback_mode, :state_enter])
    end

    test "a process's mailbox and dictionary, and its neighbours' too" do
      process = [
        pid: self(),
        messages: [{:request, @text}],
        links: [self()],
        dictionary: [{:job, @text}, {:"$initial_call", {A, :b, 1}}]
      ]

      report = %{
        label: {:proc_lib, :crash},
        report: [[{:error_info, {:exit, :boom, []}} | process], [neighbour: process]]
      }

      cleaned = CrashReport.clean(report)
      refute text?(cleaned)
      assert [info, [neighbour: linked]] = cleaned.report

      for shown <- [info, linked] do
        assert shown[:pid] == self()
        assert shown[:messages] == [{:request, {:bytes, @bytes}}]
        assert shown[:dictionary] == [{:job, {:bytes, @bytes}}, {:"$initial_call", {A, :b, 1}}]
      end
    end

    # A workflow is evaluated, and what its author's `raise` says can be an agent's answer.
    test "the message of an exception raised in an evaluated program is a size" do
      {function, _binding} = Code.eval_string("fn said -> raise(\"invalid: \" <> said) end")
      {:error, raised, stack} = caught(fn -> function.(@text) end)

      report = %{label: {Task.Supervisor, :terminating}, report: %{reason: {raised, stack}}}
      cleaned = CrashReport.clean(report)
      refute text?(cleaned)
      assert printed(cleaned.report.reason) =~ "(RuntimeError) (30 bytes)"

      for way <- ["exit", "throw"] do
        {function, _} = Code.eval_string("fn said -> #{way}(%RuntimeError{message: said}) end")

        said =
          try do
            function.(@text)
          catch
            kind, reason -> CrashReport.format(kind, reason, __STACKTRACE__)
          end

        refute text?(said)
        assert said =~ "RuntimeError"
      end
    end

    test "any other report is left as it is" do
      for report <- [%{label: {:gen_event, :start}, a: 1}, %{}, %{label: :other}],
          do: assert(CrashReport.clean(report) == report)
    end
  end

  describe "format/3" do
    test "a caught failure names the error and the call, not the text" do
      for {fails, name} <- [
            {fn -> fail_on(%{said: @text}) end, "MatchError"},
            {fn -> only_atoms(@text) end, "FunctionClauseError"},
            {fn -> Map.fetch!(Function.identity(%{@text => 1}), :wanted) end, "KeyError"},
            {fn -> "it said: " <> Function.identity([@text]) end, "ArgumentError"}
          ] do
        {kind, reason, stack} = caught(fails)
        line = CrashReport.format(kind, reason, stack)
        refute line =~ @text
        assert line =~ name
        assert line =~ "crash_report_test.exs:"
      end
    end

    test "the reason of a task that ended is an exit" do
      {:error, reason, stack} = caught(fn -> only_atoms(@text) end)
      line = CrashReport.format(:exit, {reason, stack})
      refute line =~ @text
      assert line =~ "FunctionClauseError"
      assert line =~ "only_atoms"

      # What a run could not be started with, as its caller hands it on.
      started = {GenServer, :call, [:nobody, {:start_child, @text}, :infinity]}
      line = CrashReport.format(:exit, {:error, {:start_failed, {:noproc, started}}})
      refute line =~ @text
      assert line =~ "{:error, {:start_failed, {:noproc, {GenServer, :call, [:nobody, "

      # A row that was refused: which field, and why.
      line = CrashReport.format(:exit, {:error, invalid()})
      refute line =~ @text
      assert line =~ ~s(role: {"can't be blank")
      assert line =~ ~s(content: {"is too short")

      assert CrashReport.format(:exit, :killed) == "** (exit) killed"
      assert CrashReport.format(:throw, @text) == "** (throw) {:bytes, #{@bytes}}"
    end
  end
end
