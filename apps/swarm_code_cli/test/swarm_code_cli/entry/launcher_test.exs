defmodule SwarmCodeCLI.Release.LauncherTest do
  @moduledoc """
  Pass 70 E4: `rel/overlays/bin/ncode` run as a subprocess against a stub
  release. The launcher owns usage (exit 2, before any VM starts), maps the
  session flags to the environment the release reads, and picks the full
  screen, `-p` or the plain presenter. The stub records what it was asked and
  exits with the code the test chooses, which the launcher must pass through.
  """
  use ExUnit.Case, async: true

  @launcher Path.expand("../../../../../rel/overlays/bin/ncode", __DIR__)
  @conversation "7d01acff-1111-4111-8111-111111111111"

  @stub """
  #!/usr/bin/env bash
  {
    printf 'ARGS'
    for a in "$@"; do printf ' [%s]' "$a"; done
    printf '\\n'
    printf 'CONVERSATION=%s\\n' "${SWARM_CONVERSATION-<unset>}"
    printf 'MODEL=%s\\n' "${SWARM_MODEL_OVERRIDE-<unset>}"
    printf 'ROOT=%s\\n' "${SWARM_PROJECT_ROOT-<unset>}"
    printf 'TUI=%s\\n' "${SWARM_RELEASE_TUI-<unset>}"
    printf 'PIPED=%s\\n' "${SWARM_STDIN_PIPED-<unset>}"
    printf 'PICKER=%s\\n' "${SWARM_RESUME_PICKER-<unset>}"
    printf 'APPROVAL=%s\\n' "${SWARM_HEADLESS_APPROVAL-<unset>}"
    printf 'ADD_DIRS=%s\\n' "$(printf '%s' "${SWARM_ADD_DIRS-<unset>}" | tr '\\n' '|')"
    printf 'BIN=%s\\n' "${SWARM_NCODE_BIN-<unset>}"
    printf 'NCONV=%s\\n' "${NCODE_CONVERSATION-<unset>}"
    printf 'SETTINGS_OPEN=%s\\n' "${SWARM_SETTINGS_OPEN-<unset>}"
    printf 'SETTINGS_ONLY=%s\\n' "${SWARM_SETTINGS_ONLY-<unset>}"
    printf 'EFFORT=%s\\n' "${SWARM_EFFORT-<unset>}"
  } >"$STUB_LOG"
  # pass 89a: a stub refusal (the update check's words) goes to stderr, its
  # clearance line (T15-F2) to stdout.
  [[ -z "${STUB_STDERR-}" ]] || printf '%s\\n' "$STUB_STDERR" >&2
  [[ -z "${STUB_STDOUT-}" ]] || printf '%s\\n' "$STUB_STDOUT"
  exit "${STUB_EXIT:-0}"
  """

  # pass 89a (Q19, B10/D21/F37, T15-F4): an update check that answers call N
  # with STUB_EXIT_N and, for "clear", the clearance line; every call is counted.
  @update_stub """
  #!/usr/bin/env bash
  calls=$(( $(cat "$STUB_DIR/calls" 2>/dev/null || echo 0) + 1 ))
  echo "$calls" >"$STUB_DIR/calls"
  printf '%s\\n' "$*" >>"$STUB_DIR/args"
  answer_var="STUB_ANSWER_$calls"
  case "${!answer_var:-clear}" in
    clear) printf '%s\\n' "$STUB_TOKEN"; exit 0 ;;
    refuse) echo "ncode serve is running (pid 4242). Run ncode serve stop, then ncode update, then start ncode serve again." >&2; exit 3 ;;
  esac
  exit 9
  """

  @token SwarmCodeCLI.Release.Serve.update_clear_token()

  setup do
    base =
      Path.join(System.tmp_dir!(), "ncode-launcher-#{System.unique_integer([:positive])}")

    bin = Path.join(base, "release/bin")
    project = Path.join(base, "project")
    File.mkdir_p!(bin)
    File.mkdir_p!(project)
    File.mkdir_p!(Path.join(base, "release/releases"))
    File.cp!(@launcher, Path.join(bin, "ncode"))
    File.write!(Path.join(bin, "swarm_code_cli"), @stub)
    File.write!(Path.join(bin, "load_provider_env.sh"), ":\n")
    File.write!(Path.join(base, "release/releases/start_erl.data"), "16.0 0.1.0\n")
    File.chmod!(Path.join(bin, "ncode"), 0o755)
    File.chmod!(Path.join(bin, "swarm_code_cli"), 0o755)
    on_exit(fn -> File.rm_rf!(base) end)

    %{
      launcher: Path.join(bin, "ncode"),
      project: project,
      log: Path.join(base, "stub.log")
    }
  end

  defp quoted(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"

  # The first whole line in `file`, or what is there when the time is over.
  defp said_by(file, deadline) do
    text = if File.exists?(file), do: File.read!(file), else: ""

    if String.ends_with?(text, "\n") or System.monotonic_time(:millisecond) > deadline do
      text
    else
      receive after: (50 -> said_by(file, deadline))
    end
  end

  defp launch(context, args, env \\ []) do
    env =
      [
        {"STUB_LOG", context.log},
        {"SWARM_MODEL_OVERRIDE", nil},
        {"SWARM_CONVERSATION", nil},
        {"SWARM_RELEASE_TUI", nil},
        {"TERM", "xterm-256color"}
      ] ++ env

    {output, code} =
      System.cmd("bash", [context.launcher | args],
        env: env,
        cd: context.project,
        stderr_to_stdout: true
      )

    {code, output}
  end

  @pty_run Path.expand("../../../../../scripts/ci/pty_run.py", __DIR__)

  # The launcher on a pseudo-terminal, for the full-screen path. pty_run.py,
  # not script(1): BSD and util-linux script take different arguments (pass 89a).
  defp tty(context, args) do
    {output, code} =
      System.cmd("python3", ["-I", @pty_run, "bash", context.launcher | args],
        env: [
          {"STUB_LOG", context.log},
          {"TERM", "xterm-256color"},
          {"SWARM_CONVERSATION", nil},
          {"PTY_RUN_DEADLINE_S", nil}
        ],
        cd: context.project,
        stderr_to_stdout: true
      )

    {code, output}
  end

  # pass 89a: `ncode update` on a pseudo-terminal that answers the question
  # with `answer` once it has been asked. One deadline (20 s) covers the run;
  # past it the launcher is killed and the status is 124.
  @answer_tty ~S"""
  import os, pty, select, signal, sys, time

  answer = sys.argv[1].encode() + b"\n"
  deadline = time.monotonic() + 20
  pid, fd = pty.fork()
  if pid == 0:
      os.execvp(sys.argv[2], sys.argv[2:])
  seen, answered, timed_out = b"", False, False
  while True:
      left = deadline - time.monotonic()
      if left <= 0:
          timed_out = True
          break
      ready, _, _ = select.select([fd], [], [], left)
      if not ready:
          continue
      try:
          data = os.read(fd, 65536)
      except OSError:
          data = b""
      if not data:
          break
      seen += data
      if not answered and b"Continue? [y/N] " in seen:
          os.write(fd, answer)
          answered = True
  if timed_out:
      os.kill(pid, signal.SIGKILL)
  _, status = os.waitpid(pid, 0)
  os.close(fd)
  sys.stdout.write(seen.decode("utf-8", "replace"))
  code = os.waitstatus_to_exitcode(status)
  sys.exit(124 if timed_out else (128 - code if code < 0 else code))
  """

  defp answer_on_tty(context, answer, env) do
    {output, code} =
      System.cmd(
        "python3",
        ["-I", "-c", @answer_tty, answer, "bash", context.launcher, "update"],
        env: [{"STUB_LOG", context.log}, {"TERM", "xterm-256color"} | env],
        cd: context.project,
        stderr_to_stdout: true
      )

    {code, output}
  end

  defp stub(context) do
    context.log
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Map.new(fn line ->
      case String.split(line, ["=", " "], parts: 2) do
        [key, value] -> {key, value}
        [key] -> {key, ""}
      end
    end)
  end

  describe "usage" do
    # cli020 finisher: bash 5.3 writes a here-document into a pipe when it
    # fits the pipe size it was built for; when macOS hands out small (512
    # byte) pipes under pipe-memory pressure, `cat <<'HELP'` waited for ever
    # and `ncode --help` hung. The launcher prints its words with builtins.
    test "the launcher uses no here-document" do
      refute File.read!(@launcher) =~ ~r/<<-?\s*['"]?[A-Z_]+/
    end

    test "--help and --version answer without starting the release", context do
      assert {0, help} = launch(context, ["--help"])
      assert help =~ "Usage: ncode [DIR] [--new | --continue | --resume ID] [--model M]"

      assert help =~
               "Exit codes: 0 done, 1 the run failed, 2 usage, 3 startup refused,\n4 changed"

      assert {0, "ncode 0.1.0\n"} = launch(context, ["--version"])
      refute File.exists?(context.log)
    end

    # orbit S7: no flag opens Home, so `--continue` is no longer "the default".
    # The launcher's words and the release's agree on the lines they share.
    test "--help says no flag opens Home and --continue skips it", context do
      assert {0, help} = launch(context, ["--help"])
      lines = String.split(help, "\n")

      home =
        "With no flag it opens Home: recent work, live runs, resume (Esc continues the latest)."

      continue = "  --continue, -c    continue the latest conversation, skipping Home"

      env =
        "  NCODE_CONVERSATION   latest, new, or a conversation id (the flags win; unset opens Home)"

      for line <- [home, continue, env], do: assert(line in lines)
      assert help =~ "opens Home"
      refute Enum.find(lines, &(&1 =~ "--continue")) =~ "(the default)"
      refute Enum.find(lines, &(&1 =~ "NCODE_CONVERSATION")) =~ "(default)"

      release = String.split(SwarmCodeCLI.Release.usage(), "\n")
      for line <- [home, continue], do: assert(line in release)
      refute Enum.find(release, &(&1 =~ "--continue")) =~ "(the default)"

      # The first usage line and the exit-code line stay byte-identical.
      assert hd(lines) == "Usage: ncode [DIR] [--new | --continue | --resume ID] [--model M]"

      assert help =~
               "Exit codes: 0 done, 1 the run failed, 2 usage, 3 startup refused,\n4 changed"
    end

    test "no flag leaves the conversation unset (Home); -c and --new set it", context do
      assert {0, _} = launch(context, [])
      assert File.read!(context.log) =~ "CONVERSATION=<unset>"

      assert {0, _} = launch(context, ["-c"])
      assert File.read!(context.log) =~ "CONVERSATION=latest"

      assert {0, _} = launch(context, ["--new"])
      assert File.read!(context.log) =~ "CONVERSATION=new"
    end

    test "every usage error exits 2 with one line and starts nothing", context do
      for args <- [
            ["--bogus"],
            ["--resume"],
            ["--resume", " "],
            ["--new", "--continue"],
            ["--model"],
            ["--model", " "],
            ["-p"],
            ["-p", "   "],
            ["-p", "one", "-p", "two"],
            ["--ndjson"],
            ["--plain", "-p", "x"],
            ["a", "b"]
          ] do
        assert {2, output} = launch(context, args), inspect(args)
        assert [line] = String.split(output, "\n", trim: true), inspect(args)
        assert line =~ ~r/^ncode: .+ Run 'ncode --help'\.$/
      end

      refute File.exists?(context.log)
    end

    # cli020 B4: with --json the usage error is also the JSON summary on stdout.
    test "with --json a usage error prints the summary object on stdout", context do
      for {args, sentence} <- [
            {["--json"], "--json goes with -p. Run 'ncode --help'."},
            {["-p", "x", "--json", "--bogus\"\\"],
             "unknown option '--bogus\"\\'. Run 'ncode --help'."}
          ] do
        {stdout, 2} =
          System.cmd("bash", ["-c", "bash \"$@\" 2>/dev/null", "_", context.launcher | args],
            env: [{"STUB_LOG", context.log}],
            cd: context.project
          )

        assert %{
                 "exit_code" => 2,
                 "state" => "not_started",
                 "reason" => "usage",
                 "error" => ^sentence,
                 "denied" => []
               } = Jason.decode!(stdout)
      end

      refute File.exists?(context.log)
    end

    test "a directory that does not exist is a usage error", context do
      assert {2, "ncode: './nowhere' is not a directory.\n"} = launch(context, ["./nowhere"])
    end

    # cli020 B16 (onboarding-10, onboarding-24).
    test "help, version, -v and doctor are words; an unknown word says so", context do
      assert {0, help} = launch(context, ["help"])
      assert help =~ "Examples:\n  ncode\n  ncode -p \"explain this repo\" --json\n"
      assert help =~ "ncode settings providers\n  ncode config doctor\n"
      assert help =~ "--fail-on-denied"
      assert help =~ "--model, -m M"
      assert help =~ "4 changed elsewhere (ncode config)"
      assert {0, "ncode 0.1.0\n"} = launch(context, ["version"])
      assert {0, "ncode 0.1.0\n"} = launch(context, ["-v"])
      refute File.exists?(context.log)

      assert {0, _} = launch(context, ["doctor", "--json"])

      assert stub(context)["ARGS"] ==
               "[eval] [SwarmCodeCLI.Release.main(System.argv())] [config] [doctor] [--json]"

      assert {2, output} = launch(context, ["sttings"])

      assert output ==
               "ncode: 'sttings' is not a folder or a command. Did you mean --help? " <>
                 "(To open a folder named sttings, use ./sttings.)\n"

      File.mkdir_p!(Path.join(context.project, "help"))
      assert {0, _} = launch(context, ["./help"])
      assert stub(context)["ROOT"] =~ "/help"
    end
  end

  describe "-p" do
    test "evaluates the headless entry with only -p and --json; the rest is exported", context do
      assert {0, ""} =
               launch(context, [
                 "--resume",
                 @conversation,
                 "--model",
                 "anthropic/claude",
                 "-p",
                 "list the notes",
                 "--json"
               ])

      log = stub(context)

      assert log["ARGS"] ==
               "[eval] [SwarmCodeCLI.Release.main(System.argv())] [-p] [list the notes] [--json]"

      assert log["CONVERSATION"] == @conversation
      assert log["MODEL"] == "anthropic/claude"
      # The command ran in the project, so the project is where it ran.
      assert log["ROOT"] == resolved(context.project, "-P")
      assert log["TUI"] == "<unset>"
    end

    # cli020 B1: piped stdin goes with the prompt; /dev/null and `-p -` never
    # mark it (the release reads `-p -` itself).
    test "a pipe or a file on stdin is marked for the prompt; /dev/null is not", context do
      launch(context, ["-p", "hi"])
      assert stub(context)["PIPED"] == "1"

      file = Path.join(context.project, "input.txt")
      File.write!(file, "diff")

      for {redirect, expected} <- [{file, "1"}, {"/dev/null", "<unset>"}] do
        System.cmd("bash", ["-c", "bash \"$1\" -p hi < \"$2\"", "_", context.launcher, redirect],
          env: [{"STUB_LOG", context.log}, {"SWARM_STDIN_PIPED", "1"}],
          cd: context.project
        )

        assert stub(context)["PIPED"] == expected, redirect
      end

      launch(context, ["-p", "-"])
      assert stub(context)["PIPED"] == "<unset>"
    end

    # The release behind the launcher is a real VM that reads the prompt, so
    # the pipe, the mark and the words on stderr are the ones a user gets.
    test "a pipe that stays open is said on stderr, and is read when it ends", context do
      elixir = System.find_executable("elixir") || flunk("elixir executable is unavailable")

      ebins =
        for app <- [:swarm_code_cli, :swarm_code_core],
            do: ["-pa", Application.app_dir(app, "ebin")]

      script = """
      alias SwarmCodeCLI.Release
      Release.configure_io()
      {:ok, options} = Release.parse(System.argv())
      {:ok, options} = Release.read_prompt(options)
      IO.write(options.prompt)
      """

      command =
        Enum.map_join([elixir | List.flatten(ebins)] ++ ["-e", script, "--"], " ", &quoted/1)

      File.write!(
        Path.join(Path.dirname(context.launcher), "swarm_code_cli"),
        "#!/usr/bin/env bash\nshift 2\nexec #{command} \"$@\"\n"
      )

      [out, err, go] = for name <- ~w(out err go), do: Path.join(context.project, name)

      # The writer of the pipe sends nothing until the file is there (30 s at most).
      held = """
      { for _ in $(seq 300); do [[ -e "$4" ]] && break; sleep 0.1; done; printf 'late diff'; } |
        bash "$1" -p review >"$2" 2>"$3"
      """

      task =
        Task.async(fn ->
          System.cmd("bash", ["-c", held, "_", context.launcher, out, err, go],
            cd: context.project
          )
        end)

      waiting = "ncode: waiting for standard input to end; use </dev/null if there is none.\n"
      said = said_by(err, System.monotonic_time(:millisecond) + 25_000)
      File.write!(go, "")

      assert {_, 0} = Task.await(task, 40_000)
      assert said == waiting
      assert File.read!(err) == waiting
      assert File.read!(out) == "review\n\n<stdin>\nlate diff\n</stdin>"
    end

    test "--fail-on-denied is passed to the headless entry", context do
      launch(context, ["-p", "hi", "--fail-on-denied", "--json"])

      assert stub(context)["ARGS"] ==
               "[eval] [SwarmCodeCLI.Release.main(System.argv())] [-p] [hi] [--json] [--fail-on-denied]"

      launch(context, ["--plain", "--fail-on-denied"])
      assert stub(context)["ARGS"] =~ "[--plain] [--fail-on-denied]"

      assert {2, "ncode: --fail-on-denied goes with -p or --plain. Run 'ncode --help'.\n"} =
               launch(context, ["--fail-on-denied"])
    end

    # cli020 B19: a prefix or a title passes to the release, which resolves it.
    test "--resume takes a prefix or a title; bare --resume is the TUI's picker", context do
      launch(context, ["-r", "Fix the login", "-p", "hi"])
      assert stub(context)["CONVERSATION"] == "Fix the login"
      launch(context, ["--resume", "7d01ac", "--plain"])
      assert stub(context)["CONVERSATION"] == "7d01ac"

      for args <- [["--resume", "-p", "hi"], ["--plain", "--resume"]] do
        assert {2, output} = launch(context, args), inspect(args)

        assert output ==
                 "ncode: --resume needs an id or a title here; ncode --resume alone opens the picker. Run 'ncode --help'.\n"
      end

      assert {0, output} = tty(context, ["--resume"])
      assert stub(context)["TUI"] == "1"
      assert stub(context)["PICKER"] == "1"
      assert stub(context)["CONVERSATION"] == "latest"
      # cli020 B20 (onboarding-18): the startup line, no newline.
      assert output =~ "Starting ncode…"
      refute output =~ "Starting ncode…\r\n"

      assert {0, _} = tty(context, [])
      assert stub(context)["PICKER"] == "<unset>"
    end

    # cli020 B23 (competitors-4).
    test "the other headless flags pass to the release; --approval is exported", context do
      launch(context, [
        "-p",
        "hi",
        "--output-format",
        "stream-json",
        "--max-turns",
        "5",
        "--max-budget-usd=0.25",
        "--approval",
        "full"
      ])

      log = stub(context)

      assert log["ARGS"] ==
               "[eval] [SwarmCodeCLI.Release.main(System.argv())] [-p] [hi] " <>
                 "[--output-format] [stream-json] [--max-turns] [5] [--max-budget-usd] [0.25]"

      assert log["APPROVAL"] == "full_access"

      launch(context, ["-p", "hi", "--output-format", "json"], [
        {"SWARM_HEADLESS_APPROVAL", "auto"}
      ])

      log = stub(context)
      assert log["ARGS"] =~ "[-p] [hi] [--json]"
      assert log["APPROVAL"] == "<unset>"

      for {args, line} <- [
            {["--max-turns", "2"], "--max-turns goes with -p."},
            {["-p", "x", "--max-turns", "300"], "--max-turns needs a number from 1 to 200."},
            {["-p", "x", "--max-budget-usd", "0.0"],
             "--max-budget-usd needs an amount above 0 (in dollars)."},
            {["-p", "x", "--approval", "yolo"], "--approval is read-only, auto or full."},
            {["-p", "x", "--output-format", "xml"],
             "--output-format is text, json or stream-json."}
          ] do
        assert {2, output} = launch(context, args), inspect(args)
        assert output == "ncode: #{line} Run 'ncode --help'.\n"
      end

      {stdout, 2} =
        System.cmd(
          "bash",
          [
            "-c",
            "bash \"$@\" 2>/dev/null",
            "_",
            context.launcher,
            "-p",
            "x",
            "--output-format",
            "stream-json",
            "--max-turns",
            "0"
          ],
          env: [{"STUB_LOG", context.log}],
          cd: context.project
        )

      assert %{
               "exit_code" => 2,
               "state" => "not_started",
               "reason" => "usage",
               "type" => "summary"
             } = Jason.decode!(stdout)
    end

    test "the run's exit code is the command's", context do
      for code <- [0, 1, 3] do
        assert {^code, _} = launch(context, ["-p", "hi"], [{"STUB_EXIT", "#{code}"}])
      end
    end

    test "without --model an exported override never applies", context do
      launch(context, ["-p", "hi"], [{"SWARM_MODEL_OVERRIDE", "stray"}])
      assert stub(context)["MODEL"] == "<unset>"
    end

    # pass71 F9 (review R6): a one-shot no longer lands in the working
    # conversation; -c and --resume still choose one, and so does the export.
    test "-p alone starts a new conversation", context do
      launch(context, ["-p", "hi"])
      assert stub(context)["CONVERSATION"] == "new"
      launch(context, ["-p", "hi"], [{"SWARM_CONVERSATION", @conversation}])
      assert stub(context)["CONVERSATION"] == @conversation
      launch(context, ["--plain"])
      assert stub(context)["CONVERSATION"] == "<unset>"
    end

    test "--new and --continue name the conversation; the flag wins over the export", context do
      launch(context, ["--new", "-p", "hi"], [{"SWARM_CONVERSATION", @conversation}])
      assert stub(context)["CONVERSATION"] == "new"
      launch(context, ["-c", "-p", "hi"])
      assert stub(context)["CONVERSATION"] == "latest"
    end
  end

  # C-FEAT-10: -p takes --image PATH (repeatable) and -o FILE; both reach the
  # release as absolute paths, resolved where the command ran.
  describe "images and the output file" do
    test "-p passes absolute paths for --image (repeated) and -o", context do
      assert {0, _} =
               launch(context, [
                 "-p",
                 "x",
                 "--image",
                 "a.png",
                 "--image=sub/b.png",
                 "-o",
                 "out.txt"
               ])

      cwd = resolved(context.project, "-P")
      args = stub(context)["ARGS"]

      assert args =~ "[--image] [#{cwd}/a.png] [--image] [#{cwd}/sub/b.png]"
      assert args =~ "[--output-last-message] [#{cwd}/out.txt]"
    end

    test "an absolute path is kept as it is", context do
      assert {0, _} =
               launch(context, ["-p", "x", "-i", "/tmp/c.png", "--output-last-message=/tmp/o"])

      args = stub(context)["ARGS"]
      assert args =~ "[--image] [/tmp/c.png]"
      assert args =~ "[--output-last-message] [/tmp/o]"
    end

    test "without -p, with a fifth image, a blank or a repeated -o: exit 2", context do
      five = Enum.flat_map(1..5, &["--image", "#{&1}.png"])

      for {args, text} <- [
            {["--image", "a.png"], "--image goes with -p."},
            {["-o", "out.txt"], "-o goes with -p."},
            {["-p", "x"] ++ five, "at most 4 --image."},
            {["-p", "x", "--image", " "], "--image needs a file."},
            {["-p", "x", "-o", "a", "-o", "b"], "-o is given twice."}
          ] do
        assert {2, output} = launch(context, args), inspect(args)
        assert output =~ text, inspect(args)
      end

      refute File.exists?(context.log)
    end

    test "four images are accepted", context do
      four = Enum.flat_map(1..4, &["--image", "#{&1}.png"])
      assert {0, _} = launch(context, ["-p", "x"] ++ four)
    end

    test "the release parses them into options and headless_options/1" do
      assert {:ok, options} =
               SwarmCodeCLI.Release.parse([
                 "-p",
                 "x",
                 "--image",
                 "/tmp/a.png",
                 "-i",
                 "/tmp/b.png",
                 "-o",
                 "/tmp/out.txt"
               ])

      assert options.images == ["/tmp/a.png", "/tmp/b.png"]
      assert options.output_file == "/tmp/out.txt"
      headless = SwarmCodeCLI.Release.headless_options(options)
      assert headless[:images] == ["/tmp/a.png", "/tmp/b.png"]
      assert headless[:output_file] == "/tmp/out.txt"

      assert {:ok, bare} = SwarmCodeCLI.Release.parse(["-p", "x"])
      assert bare.images == []
      bare_headless = SwarmCodeCLI.Release.headless_options(bare)
      refute Keyword.has_key?(bare_headless, :images)
      refute Keyword.has_key?(bare_headless, :output_file)

      assert {:error, "--image goes with -p."} = SwarmCodeCLI.Release.parse(["--image", "a"])
      assert {:error, "-o goes with -p."} = SwarmCodeCLI.Release.parse(["-o", "a"])

      assert {:error, "at most 4 --image."} =
               SwarmCodeCLI.Release.parse(
                 ["-p", "x"] ++ Enum.flat_map(1..5, &["--image", "#{&1}.png"])
               )
    end
  end

  # C-FEAT-12: --add-dir DIR (repeatable, at most 8) exports SWARM_ADD_DIRS, the
  # real paths one per line, for the TUI and for -p.
  describe "--add-dir" do
    test "two folders reach the release as real paths, one per line", context do
      a = Path.join(context.project, "a")
      b = Path.join(context.project, "b")
      File.mkdir_p!(a)
      File.mkdir_p!(b)

      assert {0, _} = launch(context, ["-p", "x", "--add-dir", "a", "--add-dir=" <> b])

      cwd = resolved(context.project, "-P")
      assert stub(context)["ADD_DIRS"] == "#{cwd}/a|#{cwd}/b"
    end

    test "without the flag the variable is not set, even if the shell had one", context do
      assert {0, _} = launch(context, ["-p", "x"], [{"SWARM_ADD_DIRS", "/elsewhere"}])
      assert stub(context)["ADD_DIRS"] == "<unset>"
    end

    test "a file, a missing folder, a blank value or a ninth folder: exit 2", context do
      File.write!(Path.join(context.project, "file.txt"), "x")

      nine =
        Enum.flat_map(1..9, fn n ->
          dir = Path.join(context.project, "d#{n}")
          File.mkdir_p!(dir)
          ["--add-dir", dir]
        end)

      for {args, text} <- [
            {["--add-dir", "file.txt"], "--add-dir needs a directory."},
            {["--add-dir", "nope"], "--add-dir needs a directory."},
            {["--add-dir", " "], "--add-dir needs a directory."},
            {["--add-dir"], "--add-dir needs a value."},
            {nine, "at most 8 --add-dir."}
          ] do
        assert {2, output} = launch(context, args), inspect(args)
        assert output =~ text, inspect(args)
      end
    end
  end

  # C-FEAT-13: `ncode acp` goes straight to the release's ACP entry.
  describe "acp" do
    test "evaluates the ACP entry and nothing else", context do
      assert {0, ""} = launch(context, ["acp"], [{"SWARM_CONVERSATION", @conversation}])
      log = stub(context)

      assert log["ARGS"] == "[eval] [SwarmCodeCLI.Release.main(System.argv())] [acp]"
      assert log["CONVERSATION"] == "<unset>"
      assert log["TUI"] == "<unset>"
    end

    test "takes no arguments", context do
      assert {2, output} = launch(context, ["acp", "--verbose"])
      assert output =~ "acp takes no arguments."
      refute File.exists?(context.log)
    end

    test "the release routes it and lists it in its usage" do
      assert SwarmCodeCLI.Release.usage() =~ "ncode acp"
      assert {:module, _} = Code.ensure_loaded(SwarmCodeCLI.Release.Acp)
      assert function_exported?(SwarmCodeCLI.Release.Acp, :main, 1)
    end
  end

  # pass 89a: every session variable a shell could carry into serve or bridge
  # (each must arrive unset), and one setting that must survive them.
  @session_env [
    {"SWARM_CONVERSATION", @conversation},
    {"NCODE_CONVERSATION", @conversation},
    {"SWARM_MODEL_OVERRIDE", "m"},
    {"SWARM_RELEASE_TUI", "1"},
    {"SWARM_SETTINGS_OPEN", "providers"},
    {"SWARM_SETTINGS_ONLY", "1"},
    {"SWARM_RESUME_PICKER", "1"},
    {"SWARM_ADD_DIRS", "/a"},
    {"SWARM_HEADLESS_APPROVAL", "auto"},
    {"SWARM_PROJECT_ROOT", "/stale/project"},
    {"SWARM_STDIN_PIPED", "1"},
    {"NCODE_EFFORT", "high"}
  ]
  @cleared ~w(CONVERSATION NCONV MODEL TUI SETTINGS_OPEN SETTINGS_ONLY PICKER ADD_DIRS APPROVAL ROOT PIPED)

  @serve_help [
    "       ncode serve [--foreground]      keep ncode running for the clients that attach",
    "       ncode serve install | status | stop | logs [--lines N]",
    "       ncode bridge                    stdin and stdout to the local ncode serve socket (ssh)",
    "  serve             Ctrl-C ends a foreground serve at once; ncode serve stop",
    "                    closes it cleanly (the runs stop, the database closes)"
  ]

  # pass 89a: `ncode serve …` and `ncode bridge` go straight to the release.
  describe "serve and bridge" do
    # A `uname` that names `system`, first on PATH.
    defp uname_env(context, system) do
      dir = Path.join(Path.dirname(context.log), "uname-#{system}")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "uname"), "#!/bin/sh\necho #{system}\n")
      File.chmod!(Path.join(dir, "uname"), 0o755)
      [{"PATH", dir <> ":" <> System.get_env("PATH", "/usr/bin:/bin")}]
    end

    # pass 89a A4/D27/F41: on macOS a bare serve is the foreground serve and
    # starts as `serve --foreground` (its command line is what stop's and the
    # startup words' identity checks read); Linux keeps the background start.
    test "a bare serve starts as serve --foreground on macOS and stays bare on Linux", context do
      for {system, sent} <- [{"Darwin", "[serve] [--foreground]"}, {"Linux", "[serve]"}] do
        assert {0, ""} = launch(context, ["serve"], uname_env(context, system) ++ @session_env)
        log = stub(context)
        assert log["ARGS"] == "[eval] [SwarmCodeCLI.Release.main(System.argv())] " <> sent
        for key <- @cleared, do: assert(log[key] == "<unset>", "#{system}: #{key}")
        assert String.ends_with?(log["BIN"], "/release/bin/ncode")
      end

      # updates lane round 3 (B2): a uname that fails, or names neither, is
      # not taken as Linux: bash's own OSTYPE decides, so a Mac serve still
      # starts as `serve --foreground`; a Linux OSTYPE keeps the bare start
      failing = Path.join(Path.dirname(context.log), "uname-failing")
      File.mkdir_p!(failing)
      File.write!(Path.join(failing, "uname"), "#!/bin/sh\nexit 1\n")
      File.chmod!(Path.join(failing, "uname"), 0o755)
      failing_path = [{"PATH", failing <> ":" <> System.get_env("PATH", "/usr/bin:/bin")}]

      for {ostype, sent} <- [
            {"darwin25.6.0", "[serve] [--foreground]"},
            {"linux-gnu", "[serve]"}
          ],
          path <- [failing_path, uname_env(context, "Plan9")] do
        assert {0, ""} =
                 launch(context, ["serve"], path ++ [{"OSTYPE", ostype}] ++ @session_env)

        assert stub(context)["ARGS"] ==
                 "[eval] [SwarmCodeCLI.Release.main(System.argv())] " <> sent
      end

      # every other form is sent as written, on both
      for system <- ["Darwin", "Linux"],
          args <- [["serve", "--foreground"], ["serve", "status"], ["serve", "stop"]] do
        assert {0, ""} = launch(context, args, uname_env(context, system))

        assert stub(context)["ARGS"] ==
                 "[eval] [SwarmCodeCLI.Release.main(System.argv())] " <>
                   Enum.map_join(args, " ", &"[#{&1}]")
      end
    end

    test "serve's words reach the release with the installed launcher's path", context do
      # (a bare serve on macOS: the test above)
      for args <- [
            ["serve"],
            ["serve", "--foreground"],
            ["serve", "install"],
            ["serve", "status"],
            ["serve", "stop"],
            ["serve", "logs"],
            ["serve", "logs", "--lines", "1"],
            ["serve", "logs", "--lines", "50"],
            ["serve", "logs", "--lines", "0050"],
            ["serve", "logs", "--lines", "5000"]
          ] do
        assert {0, ""} = launch(context, args, uname_env(context, "Linux") ++ @session_env)
        log = stub(context)

        assert log["ARGS"] ==
                 "[eval] [SwarmCodeCLI.Release.main(System.argv())] " <>
                   Enum.map_join(args, " ", &"[#{&1}]")

        for key <- @cleared, do: assert(log[key] == "<unset>", "#{inspect(args)}: #{key}")
        assert log["EFFORT"] == "high"
        assert String.ends_with?(log["BIN"], "/release/bin/ncode")
      end
    end

    test "serve refuses other words before any VM starts", context do
      for {args, words} <- [
            {["serve", "--verbose"],
             "serve takes --foreground, install, status, stop or logs [--lines N]."},
            {["serve", "install", "now"], "serve takes"},
            {["serve", "logs", "--lines"], "serve takes"},
            {["serve", "logs", "--count", "5"],
             "serve takes --foreground, install, status, stop or logs [--lines N]."},
            {["serve", "logs", "--lines", "0"], "--lines needs a number from 1 to 5000."},
            {["serve", "logs", "--lines", "5001"], "--lines needs a number from 1 to 5000."},
            {["serve", "logs", "--lines", "x"], "--lines needs a number from 1 to 5000."}
          ] do
        assert {2, output} = launch(context, args)
        assert output =~ words
        refute File.exists?(context.log)
      end
    end

    test "bridge evaluates the bridge entry and takes no arguments", context do
      assert {0, ""} = launch(context, ["bridge"], @session_env)
      log = stub(context)
      assert log["ARGS"] == "[eval] [SwarmCodeCLI.Release.main(System.argv())] [bridge]"
      for key <- @cleared, do: assert(log[key] == "<unset>", key)
      assert log["EFFORT"] == "high"
      File.rm!(context.log)
      assert {2, output} = launch(context, ["bridge", "x"])
      assert output =~ "bridge takes no arguments."
      refute File.exists?(context.log)
    end

    test "bridge with a JSON flag says its one stderr line and prints no summary", context do
      for args <- [
            ["bridge", "--json"],
            ["bridge", "--output-format", "stream-json"],
            ["bridge", "--output-format=json"]
          ] do
        assert {2, "ncode: bridge takes no arguments. Run 'ncode --help'.\n"} =
                 launch(context, args)

        refute File.exists?(context.log)
      end
    end

    test "the help lists both and how to stop a foreground serve", context do
      assert {0, help} = launch(context, ["--help"])
      launcher = String.split(help, "\n")
      release = String.split(SwarmCodeCLI.Release.usage(), "\n")

      for line <- @serve_help do
        assert line in launcher, line
        assert line in release, line
      end
    end

    # The real loader returns 2 under `set -e` when NCODE_ENV_FILE names a
    # missing file (verified scripts/dev/load_provider_env.sh:34-40); this
    # stand-in fails the same way, so only the commands that source it fail.
    test "the provider settings load only for the commands that start a serve", context do
      File.write!(
        Path.join(Path.dirname(context.launcher), "load_provider_env.sh"),
        "echo 'NCODE_ENV_FILE (or SWARM_ENV_FILE) must point to an existing environment file.' >&2\nreturn 2\n"
      )

      for args <- [
            ["serve", "status"],
            ["serve", "stop"],
            ["serve", "logs"],
            ["serve", "logs", "--lines", "5"],
            ["bridge"]
          ] do
        assert {0, ""} = launch(context, args)
        assert stub(context)["ARGS"] =~ "[#{List.last(args)}]"
        File.rm!(context.log)
      end

      for args <- [["serve"], ["serve", "--foreground"], ["serve", "install"]] do
        assert {2, output} = launch(context, args)
        assert output =~ "must point to an existing environment file."
        refute File.exists?(context.log)
      end
    end
  end

  describe "--add-dir in the release" do
    alias SwarmCodeCLI.Release
    alias SwarmCodeCLI.Release.PersistedSession

    test "SWARM_ADD_DIRS becomes absolute, unique folders, eight at most" do
      assert Release.extra_read_roots(nil) == []
      assert Release.extra_read_roots("") == []
      assert Release.extra_read_roots("/a\n\nrelative\n/b\n/a\n") == ["/a", "/b"]

      nine = Enum.map_join(1..9, "\n", &"/d#{&1}")
      assert Release.extra_read_roots(nine) == Enum.map(1..8, &"/d#{&1}")
    end

    test "headless_options/1 carries them, and leaves the key out without any" do
      assert {:ok, options} = Release.parse(["-p", "x"])
      refute Keyword.has_key?(Release.headless_options(options), :extra_read_roots)

      options = Map.put(options, :extra_read_roots, ["/a", "/b"])
      assert Release.headless_options(options)[:extra_read_roots] == ["/a", "/b"]
    end

    test "the persisted backend child gets them as extra_read_roots" do
      session = %{project: %{root_path: "/p", id: "pid"}}
      env = %{"SWARM_ADD_DIRS" => "/a\n/b"}

      opts = PersistedSession.backend_options(session, "cid", "epoch", env)
      assert opts[:extra_read_roots] == ["/a", "/b"]
      assert opts[:project_root] == "/p"
      assert opts[:conversation_id] == "cid"

      assert PersistedSession.backend_options(session, "cid", "epoch", %{})[:extra_read_roots] ==
               []
    end

    # `-p`, `--plain` and `ncode acp` have no panel: nobody would see the lines
    # a model writes about a run's agents.
    test "a session without the full screen asks for no agent status lines" do
      session = %{project: %{root_path: "/p", id: "pid"}, conversation: %{id: "cid"}}
      options = [approval_mode: "auto", extra_read_roots: ["/a"]]
      opts = SwarmCodeCLI.Release.Headless.backend_options(session, "epoch", options)

      assert opts[:agent_lines] == false
      assert opts[:approval_mode] == "auto"
      assert opts[:extra_read_roots] == ["/a"]
      assert {opts[:project_root], opts[:project_id]} == {"/p", "pid"}
      assert {opts[:conversation_id], opts[:source_epoch]} == {"cid", "epoch"}

      assert SwarmCodeCLI.Release.Headless.backend_options(session, "epoch", [])[
               :extra_read_roots
             ] == []

      refute Keyword.has_key?(
               PersistedSession.backend_options(session, "cid", "epoch", %{}),
               :agent_lines
             )
    end
  end

  # C-FEAT-9: `ncode update` runs the hosted installer; the tests point
  # NCODE_INSTALL_URL at a local script.
  describe "update" do
    test "--yes asks the release's serve check, then downloads the installer and runs it",
         context do
      dir = Path.dirname(context.log)
      marker = Path.join(dir, "installer-ran")

      File.write!(
        Path.join(dir, "fake.sh"),
        "#!/bin/sh\necho ran > \"" <> marker <> "\"\n"
      )

      assert {0, _} =
               launch(context, ["update", "--yes"], [
                 {"NCODE_INSTALL_URL", "file://" <> Path.join(dir, "fake.sh")},
                 {"STUB_STDOUT", @token}
               ])

      assert File.read!(marker) == "ran\n"
      assert stub(context)["ARGS"] == "[eval] [SwarmCodeCLI.Release.Serve.update_check()]"
    end

    # pass 89a T15-F2/F6, C20: only exit 0 with the release's clearance line
    # goes on; a signal stops the update; a release that could not run the
    # check says how to repair it; nothing is downloaded on any of them.
    test "a check that is not a clearance downloads nothing", context do
      dir = Path.dirname(context.log)
      marker = Path.join(dir, "installer-ran")
      File.write!(Path.join(dir, "fake.sh"), "#!/bin/sh\necho ran > \"" <> marker <> "\"\n")
      url = {"NCODE_INSTALL_URL", "file://" <> Path.join(dir, "fake.sh")}

      repair =
        "  If ncode serve runs, stop it (or end its process), then reinstall ncode: curl -fsSL https://code.llmotions.com/install.sh | sh\n"

      for {env, status, output} <- [
            # exit 0 without the line: the VM ended, nothing was decided
            {[], 1,
             "ncode: ncode update could not check whether ncode serve is running (status 0), so nothing was downloaded.\n" <>
               repair},
            {[{"STUB_STDOUT", "something else"}], 1,
             "something else\nncode: ncode update could not check whether ncode serve is running (status 0), so nothing was downloaded.\n" <>
               repair},
            # the line with another status is not a clearance either
            {[{"STUB_STDOUT", @token}, {"STUB_EXIT", "1"}], 1,
             "ncode: ncode update could not check whether ncode serve is running (status 1), so nothing was downloaded.\n" <>
               repair},
            {[{"STUB_EXIT", "127"}], 127,
             "ncode: ncode update could not check whether ncode serve is running (status 127), so nothing was downloaded.\n" <>
               repair},
            # a signal to the check: its status, nothing more
            {[{"STUB_EXIT", "143"}], 143, ""},
            {[{"STUB_EXIT", "129"}], 129, ""}
          ] do
        assert {^status, ^output} = launch(context, ["update", "--yes"], [url | env])
        File.rm!(context.log)
      end

      # a release whose VM cannot start at all
      File.rm!(Path.join(Path.dirname(context.launcher), "swarm_code_cli"))
      assert {127, output} = launch(context, ["update", "--yes"], [url])
      assert output =~ "(status 127), so nothing was downloaded.\n" <> repair
      refute File.exists?(marker)
    end

    test "lines the check printed before its clearance go to stderr, and the update goes on",
         context do
      dir = Path.dirname(context.log)
      marker = Path.join(dir, "installer-ran")
      File.write!(Path.join(dir, "fake.sh"), "#!/bin/sh\necho ran > \"" <> marker <> "\"\n")

      assert {0, "a log line\n"} =
               launch(context, ["update", "--yes"], [
                 {"NCODE_INSTALL_URL", "file://" <> Path.join(dir, "fake.sh")},
                 {"STUB_STDOUT", "a log line\n" <> @token}
               ])

      assert File.read!(marker) == "ran\n"
    end

    # pass 89a B10/D21/F37 (T15-F4): the answer can come long after the first
    # check, so the check runs again after it, right before the download.
    test "on a terminal the check runs again after the answer; a serve started meanwhile stops the update",
         context do
      dir = Path.dirname(context.log)
      File.write!(Path.join(Path.dirname(context.launcher), "swarm_code_cli"), @update_stub)
      marker = Path.join(dir, "installer-ran")
      File.write!(Path.join(dir, "fake.sh"), "#!/bin/sh\necho ran > \"" <> marker <> "\"\n")
      calls = Path.join(dir, "calls")

      env = [
        {"NCODE_INSTALL_URL", "file://" <> Path.join(dir, "fake.sh")},
        {"STUB_DIR", dir},
        {"STUB_TOKEN", @token}
      ]

      # clear before the question, a serve running after the answer
      assert {3, output} = answer_on_tty(context, "y", [{"STUB_ANSWER_2", "refuse"} | env])
      assert output =~ "Continue? [y/N] "
      assert output =~ "ncode serve is running (pid 4242)."
      assert File.read!(calls) == "2\n"
      refute File.exists?(marker)

      # clear both times: the installer runs
      File.rm!(calls)
      assert {0, _} = answer_on_tty(context, "y", env)
      assert File.read!(calls) == "2\n"
      assert File.read!(marker) == "ran\n"
      File.rm!(marker)

      # no: one check, nothing downloaded
      File.rm!(calls)
      assert {1, output} = answer_on_tty(context, "n", env)
      assert output =~ "ncode: update cancelled."
      assert File.read!(calls) == "1\n"
      refute File.exists?(marker)

      # --yes: one check, right before the download
      File.rm!(calls)
      assert {3, _} = launch(context, ["update", "--yes"], [{"STUB_ANSWER_1", "refuse"} | env])
      assert File.read!(calls) == "1\n"
      refute File.exists?(marker)
    end

    # pass 89a (r3-contracts §1, Q19): the release's serve check runs first;
    # its status is the update's, and --yes never skips it.
    test "a refusing serve check is the update's status and nothing is downloaded", context do
      dir = Path.dirname(context.log)
      marker = Path.join(dir, "installer-ran")
      File.write!(Path.join(dir, "fake.sh"), "#!/bin/sh\necho ran > \"" <> marker <> "\"\n")

      for sentence <- [
            "ncode serve is running (pid 4242). Run ncode serve stop, then ncode update, then start ncode serve again.",
            "ncode serve (pid 4242) does not answer. Run ncode serve stop, then ncode update.",
            "ncode serve version 0.9.0 (pid 4242) is running. Stop it with the ncode that started it, then run ncode update.",
            "ncode could not tell whether ncode serve is running. Run ncode serve status, stop it if it runs, then run ncode update again."
          ] do
        assert {3, output} =
                 launch(context, ["update", "--yes"], [
                   {"NCODE_INSTALL_URL", "file://" <> Path.join(dir, "fake.sh")},
                   {"STUB_EXIT", "3"},
                   {"STUB_STDERR", sentence}
                 ])

        assert output == sentence <> "\n"
        assert stub(context)["ARGS"] == "[eval] [SwarmCodeCLI.Release.Serve.update_check()]"
        File.rm!(context.log)
      end

      refute File.exists?(marker)
    end

    # pass 89a: the check clears, so curl runs and fails (37, "couldn't read
    # file"); under pipefail curl's status is the update's, not the installer's.
    test "a failing download is the command's status", context do
      dir = Path.dirname(context.log)

      assert {code, output} =
               launch(context, ["update", "--yes"], [
                 {"NCODE_INSTALL_URL", "file://" <> Path.join(dir, "missing.sh")},
                 {"STUB_STDOUT", @token}
               ])

      assert stub(context)["ARGS"] == "[eval] [SwarmCodeCLI.Release.Serve.update_check()]"
      refute output =~ "could not check"
      assert output =~ "curl: (37)"
      assert code == 37
    end

    test "without --yes and without a terminal it is a usage error", context do
      assert {2, output} = launch(context, ["update"])
      assert output =~ "ncode: ncode update needs --yes without a terminal. Run 'ncode --help'."
      refute File.exists?(context.log)
    end

    test "anything but --yes is a usage error and runs nothing", context do
      dir = Path.dirname(context.log)
      marker = Path.join(dir, "installer-ran")
      File.write!(Path.join(dir, "fake.sh"), "#!/bin/sh\necho ran > \"" <> marker <> "\"\n")
      env = [{"NCODE_INSTALL_URL", "file://" <> Path.join(dir, "fake.sh")}]

      for args <- [["update", "--bogus"], ["update", "--yes", "x"], ["update", "-y"]] do
        assert {2, output} = launch(context, args, env), inspect(args)
        assert output =~ "update takes --yes only."
      end

      refute File.exists?(marker)
      refute File.exists?(context.log)
    end

    test "--help lists it, in the launcher and in the release", context do
      assert {0, help} = launch(context, ["--help"])
      assert help =~ "ncode update [--yes]"
      assert SwarmCodeCLI.Release.usage() =~ "ncode update [--yes]"
    end
  end

  describe "the presenter" do
    test "--plain [--ndjson] evaluates the plain presenter for the named directory", context do
      dir = Path.join(context.project, "sub")
      File.mkdir_p!(dir)
      assert {0, _} = launch(context, ["--plain", "--ndjson", dir])
      log = stub(context)

      assert log["ARGS"] ==
               "[eval] [SwarmCodeCLI.Release.main(System.argv())] [--plain] [--ndjson]"

      assert log["ROOT"] == resolved(dir)
    end

    test "without a terminal the plain presenter answers, and says so", context do
      # System.cmd gives the launcher pipes, not a terminal.
      assert {0, output} = launch(context, [])
      assert output =~ "not a terminal, so the plain presenter answers (--plain)."
      assert stub(context)["ARGS"] =~ "[--plain]"
    end
  end

  # The temporary directory is behind a symlink on macOS: a named directory
  # is resolved the launcher's way (`cd && pwd`), the directory the command
  # runs in is the physical one (`pwd -P`).
  defp resolved(path, flag \\ "-L") do
    {path, 0} = System.cmd("bash", ["-c", "cd -- \"$1\" && pwd " <> flag, "_", path])
    String.trim(path)
  end
end
