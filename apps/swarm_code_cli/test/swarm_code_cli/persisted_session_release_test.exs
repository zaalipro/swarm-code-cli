defmodule SwarmCodeCLI.Release.PersistedSessionTest do
  # pass70 B3: failures are one human sentence plus an action and an exit
  # status, never a stack trace, never "SAVED DEV SESSION".
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  alias SwarmCodeCLI.Release.PersistedSession

  test "without a terminal the session refuses with a usage status and one sentence" do
    output = capture_io(:stderr, fn -> assert PersistedSession.run() == 2 end)
    assert output =~ ~r/^ncode: /
    refute output =~ "**"
    refute output =~ "SAVED DEV SESSION"
    refute output =~ "RuntimeError"
    assert length(String.split(String.trim(output), "\n")) <= 3
  end

  test "a failure prints the sentence and the action and returns its status" do
    failure = %{status: 3, message: "The ncode app is open.", action: "Quit it."}
    output = capture_io(:stderr, fn -> assert PersistedSession.report(failure) == 3 end)
    [first, second | _] = String.split(output, "\n")
    assert first == "ncode: The ncode app is open."
    assert second == "  Quit it."
  end

  test "a sentence that names ncode is not prefixed twice" do
    failure = %{status: 3, message: "ncode could not start.", action: "Reinstall ncode."}
    output = capture_io(:stderr, fn -> assert PersistedSession.report(failure) == 3 end)
    assert hd(String.split(output, "\n")) == "ncode: could not start."
  end

  test "SWARM_ASCII=1 selects the ASCII glyph tier (pass70 Q12)" do
    assert PersistedSession.ascii?(%{"SWARM_ASCII" => "1"})
    refute PersistedSession.ascii?(%{"SWARM_ASCII" => "0"})
    refute PersistedSession.ascii?(%{"LANG" => "en_US.UTF-8"})
  end

  test "a stray or damaged database file is said as such (pass70 Q13)" do
    alias SwarmCode.Daemon.Schema.Refusal

    for refusal <- [
          Refusal.not_a_database(),
          Refusal.damaged(),
          Refusal.database_mode("/data/swarm_code.db")
        ] do
      assert PersistedSession.schema_words(refusal) == {refusal.message, refusal.action}
      refute refusal.message =~ "does not know"
    end

    unknown = %{Refusal.damaged() | message: "Schema contract mismatch."}
    {general, _} = PersistedSession.schema_words(unknown)
    assert general =~ "does not know"
  end

  # pass71 S4 (R1): the exit summary names every run the quit stopped.
  test "the exit summary lists each stopped run under the count" do
    text =
      PersistedSession.stopped_lines([
        %{id: "a", kind: "chat", title: "Fix the login test\nsecond line"},
        %{id: "b", kind: "swarm", title: "Research caching"},
        %{id: "c", kind: nil, title: nil}
      ])

    pad = String.duplicate(" ", 16)

    assert text ==
             "3 live runs\n" <>
               pad <>
               "· Fix the login test\n" <>
               pad <> "· Research caching · swarm\n" <> pad <> "· Untitled run"

    assert PersistedSession.stopped_lines([%{id: "a", kind: "chat", title: "One"}]) ==
             "1 live run\n" <> pad <> "· One"
  end

  # pass76 cli-quit-attention: the quit stops the runs of every conversation,
  # so the summary lists them all and names where the other ones ran.
  describe "the exit summary across conversations" do
    @shown "11111111-1111-4111-8111-111111111111"
    @pad String.duplicate(" ", 16)

    defp stopped_runs do
      [
        %{
          id: "a",
          kind: "chat",
          title: "Fix the login test",
          conversation_id: @shown,
          conversation: "Login work"
        },
        %{
          id: "b",
          kind: "swarm",
          title: "Research caching",
          conversation_id: "22222222-2222-4222-8222-222222222222",
          conversation: "Caching\nnotes"
        },
        %{
          id: "c",
          kind: "chat",
          title: "Triage",
          conversation_id: "33333333-3333-4333-8333-333333333333",
          conversation: nil
        }
      ]
    end

    test "each run of another conversation names it and the count says how many" do
      assert PersistedSession.stopped_lines(stopped_runs(), @shown) ==
               "3 live runs (2 in other conversations)\n" <>
                 @pad <>
                 "· Fix the login test\n" <>
                 @pad <>
                 "· Research caching · swarm · in Caching\n" <>
                 @pad <> "· Triage · in another conversation"

      [one | _] = stopped_runs()
      other = %{one | id: "d", conversation_id: "22222222-2222-4222-8222-222222222222"}

      assert PersistedSession.stopped_lines([one, other], @shown) ==
               "2 live runs (1 in another conversation)\n" <>
                 @pad <>
                 "· Fix the login test\n" <> @pad <> "· Fix the login test · in Login work"
    end

    test "runs of the shown conversation, or of an unknown one, read as before" do
      [one | _] = stopped_runs()

      assert PersistedSession.stopped_lines([one], @shown) ==
               "1 live run\n" <> @pad <> "· Fix the login test"

      assert PersistedSession.stopped_lines([one, hd(tl(stopped_runs()))], nil) ==
               "2 live runs\n" <>
                 @pad <> "· Fix the login test\n" <> @pad <> "· Research caching · swarm"

      assert PersistedSession.stopped_lines([%{id: "x", kind: nil, title: nil}], @shown) ==
               "1 live run\n" <> @pad <> "· Untitled run"
    end

    test "the block lists them under Stopped, with the resume hint of the shown conversation" do
      text =
        PersistedSession.summary_text(%{
          title: "Login work",
          conversation: @shown,
          root: System.get_env("PWD"),
          stopped: stopped_runs()
        })

      assert text =~ "  Stopped       3 live runs (2 in other conversations)\n"
      assert text =~ @pad <> "· Research caching · swarm · in Caching\n"
      assert text =~ "ncode --resume " <> @shown

      quiet =
        PersistedSession.summary_text(%{
          title: "Login work",
          conversation: @shown,
          root: System.get_env("PWD"),
          stopped: []
        })

      refute quiet =~ "Stopped"
    end
  end

  test "the private log lives in the platform's state directory" do
    path = PersistedSession.log_path()
    assert Path.basename(path) == "cli.log"

    if match?({:unix, :darwin}, :os.type()),
      do:
        assert(
          path == Path.join([System.user_home!(), "Library", "Logs", "SwarmCode", "cli.log"])
        )
  end

  # pass72 F: the cli.log handler dropped every app `Logger` call (OTP's
  # default-handler filters keep only the otp/sasl domains), so a session that
  # closed on "the daemon connection closed" had no reason in the log.
  @tag :tmp_dir
  @tag :capture_log
  test "the cli.log handler keeps the app's own Logger messages", %{tmp_dir: dir} do
    path = Path.join(dir, "cli.log")
    handler = PersistedSession.log_handler(path)
    assert handler.filter_default == :log
    refute Enum.any?(handler.filters, fn {id, _} -> id in [:domain, :no_domain] end)

    id = :pass72_cli_log_test
    :ok = :logger.add_handler(id, :logger_std_h, handler)

    try do
      require Logger
      Logger.warning("pass72 cli.log probe")
      :ok = :logger_std_h.filesync(id)
      assert File.read!(path) =~ ~r/^\d\d:\d\d:\d\d\.\d{3} \[warning\] pass72 cli.log probe$/m

      # A line of a run's own processes names it, so one run can be followed.
      SwarmCode.Domain.Engine.Telemetry.put_op_metadata("run-1", "agent-2", "op-3")
      Logger.warning("a command ended badly")
      :ok = :logger_std_h.filesync(id)

      assert File.read!(path) =~
               ~r/^[\d:.]+ sc_run_id=run-1 sc_agent_id=agent-2 sc_op_id=op-3 \[warning\] a command ended badly$/m
    after
      Logger.reset_metadata()
      :logger.remove_handler(id)
    end
  end

  # The report of a crash has the value that did not fit, the arguments of the call
  # that failed and those the process was started with: prompts, answers and whole
  # histories.
  @tag :tmp_dir
  test "a crash is in cli.log without the conversation the process held", %{tmp_dir: dir} do
    path = Path.join(dir, "cli.log")
    history = [%{role: "user", content: "MARKER-IN-THE-HISTORY"}]
    {:ok, default} = :logger.get_handler_config(:default)

    try do
      :ok = PersistedSession.route_logs(path)

      {:ok, server} = Agent.start(fn -> history end, name: :crashed_with_its_history)
      ref = Process.monitor(server)
      Agent.cast(server, &Map.fetch!(%{}, &1))
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}

      tasks = start_supervised!(Task.Supervisor)
      {:ok, task} = Task.Supervisor.start_child(tasks, Enum, :fetch!, [history, 7])
      ref = Process.monitor(task)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}

      # No server and no task: the runtime itself reports it, a moment later.
      {bare, ref} = spawn_monitor(fn -> raise KeyError, key: history, term: %{} end)
      assert_receive {:DOWN, ^ref, :process, ^bare, _reason}

      log = logged(path, "Process #{inspect(bare)} raised an exception")
      refute log =~ "MARKER"

      # What went wrong, in which process and where is all there.
      assert log =~ "GenServer :crashed_with_its_history terminating"
      assert log =~ "KeyError"
      assert log =~ ~r/agent\/server\.ex:\d+/
      assert log =~ "Task #{inspect(task)} started from"
      assert log =~ "Enum.OutOfBoundsError"
      assert log =~ "Enum.fetch!/2"

      # A report of another shape than it promises is one line, and the log goes on.
      :logger.error(%{label: {:gen_statem, :terminate}, reason: history})
      :ok = :logger_std_h.filesync(:default)
      assert File.read!(path) =~ "A report that could not be read: {:gen_statem, :terminate}"
      refute File.read!(path) =~ "MARKER"
    after
      :logger.remove_primary_filter(:swarm_code_reports)
      :logger.remove_handler(:default)
      :ok = :logger.add_handler(:default, default.module, default)
    end
  end

  test "the runtime's report of a heap that grew too large stays as it is" do
    sizes = [old_heap_block_size: 1_598, heap_block_size: 987, mbuf_size: 0]
    report = {~c"Process: ~p~nContext: ~p~nGC Info: ~p~n", [self(), :heap_limit, sizes]}
    event = %{level: :error, msg: report, meta: %{error_logger: %{emulator: true}}}
    assert PersistedSession.report_filter(event, []) == :ignore
  end

  # What the log says once `words` are in it.
  defp logged(path, words, tries \\ 300) do
    :ok = :logger_std_h.filesync(:default)
    log = File.read!(path)

    cond do
      log =~ words ->
        log

      tries == 0 ->
        flunk("not in the log: #{words}\n#{log}")

      true ->
        Process.sleep(10)
        logged(path, words, tries - 1)
    end
  end

  # At the debug level Elixir's report of a crashed process also prints its whole
  # state (an agent's conversation), at a level the log keeps.
  test "the release logs from info on" do
    config = Path.expand("../../../../config/config.exs", __DIR__)
    assert Config.Reader.read!(config, env: :prod)[:logger][:level] == :info
  end

  test "the test runner entry refuses outside MIX_ENV=test only" do
    # In the test build the guard passes and the terminal check answers.
    output = capture_io(:stderr, fn -> assert PersistedSession.run_for_test([]) == 2 end)
    assert output =~ "ncode: "
  end

  test "an unknown release mode is a usage error, never a module lookup" do
    output = capture_io(:stderr, fn -> assert PersistedSession.run_entry("Elixir.File") == 2 end)
    assert output =~ ~s(ncode: this build has no "Elixir.File" mode.)
  end

  # pass71 F18 (review R20): the exit summary's resume hint names the
  # conversation it closed.
  test "the resume hint names the conversation" do
    id = "3e4a58b5-0000-4000-8000-000000000001"
    here = System.get_env("PWD")
    assert PersistedSession.resume_command(here, id) == "ncode --resume " <> id
    assert PersistedSession.resume_command("/p/x y", id) == "ncode '/p/x y' --resume " <> id
    assert PersistedSession.resume_command("/p/x", nil) == "ncode /p/x --continue"
    assert PersistedSession.resume_command(here, "not-an-id") == "ncode --continue"
  end

  # pass71 F19 (review R17): an unknown --model says which model it was.
  test "an unknown model is named" do
    assert PersistedSession.unknown_model_words("gpt-9-turbo") ==
             ~s(No provider offers the model "gpt-9-turbo".)

    assert PersistedSession.unknown_model_words(nil) ==
             "No provider offers the model given with --model."
  end

  # pass72 G17 (QA Q17): after a hang-up the closing words went to a
  # terminal that no longer answered, and the VM never stopped.
  test "the closing words never wait on a terminal that is gone" do
    silent = spawn(fn -> receive do: (:never -> :ok) end)

    {micros, result} =
      :timer.tc(fn -> SwarmCodeCLI.Release.PersistedSession.say(silent, "bye", 200) end)

    assert result == :timeout
    assert micros < 1_000_000
    Process.exit(silent, :kill)
  end
end
