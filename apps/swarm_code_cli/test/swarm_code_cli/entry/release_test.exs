defmodule SwarmCodeCLI.ReleaseTest do
  @moduledoc """
  Pass 70 E4: the release's own command line, the grammar the launcher shares,
  and the exit codes a real VM halts with.
  """
  # Not async: `run/1`'s exact-stderr assertion captures the one named stderr
  # device, which an async test writing to it meanwhile would add to.
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  alias SwarmCodeCLI.Release

  @conversation "7d01acff-1111-4111-8111-111111111111"

  describe "parse/1" do
    test "the full grammar" do
      assert {:ok, %{mode: :tui, project: nil, conversation: nil, model: nil, format: :text}} =
               Release.parse([])

      assert {:ok, %{mode: :prompt, prompt: "hi", format: :json, conversation: "new"}} =
               Release.parse(["--new", "-p", "hi", "--json"])

      assert {:ok, %{mode: :plain, format: :ndjson, project: "dir", conversation: "latest"}} =
               Release.parse(["dir", "--plain", "--ndjson", "--continue"])

      assert {:ok, %{conversation: @conversation, model: "p/m"}} =
               Release.parse(["--resume=" <> @conversation, "--model=p/m"])

      assert {:ok, %{project: "-dir"}} = Release.parse(["--", "-dir"])
      assert {:ok, %{prompt: "-v means verbose?"}} = Release.parse(["-p", "-v means verbose?"])
      assert :help = Release.parse(["--help", "--bogus"])
      assert :version = Release.parse(["-V"])
      # cli020 B16
      assert :version = Release.parse(["-v"])
      assert :version = Release.parse(["version"])
      assert :help = Release.parse(["help"])
      assert {:config, ["doctor", "--json"]} = Release.parse(["doctor", "--json"])
      assert Release.usage() =~ "Examples:"
    end

    # cli020 B3: `--fail-on-denied` goes with -p or --plain.
    test "--fail-on-denied" do
      assert {:ok, %{mode: :prompt, fail_on_denied: true}} =
               Release.parse(["-p", "hi", "--fail-on-denied"])

      assert {:ok, %{mode: :plain, fail_on_denied: true}} =
               Release.parse(["--fail-on-denied", "--plain"])

      assert {:ok, %{fail_on_denied: false}} = Release.parse(["-p", "hi"])

      assert {:error, "--fail-on-denied goes with -p or --plain."} =
               Release.parse(["--fail-on-denied"])

      assert {:error, "--fail-on-denied is given twice."} =
               Release.parse(["-p", "x", "--fail-on-denied", "--fail-on-denied"])
    end

    test "usage errors name the problem" do
      for {args, text} <- [
            {["--bogus"], "unknown option '--bogus'."},
            # cli020 B19: a prefix or a title is resolved later; bare
            # --resume is the launcher's picker.
            {["--resume"],
             "--resume needs an id or a title here; ncode --resume alone opens the picker."},
            {["--resume", " "],
             "--resume needs an id or a title here; ncode --resume alone opens the picker."},
            {["--new", "--resume", @conversation],
             "choose one of --new, --continue and --resume."},
            {["--json"], "--json goes with -p."},
            {["--ndjson"], "--ndjson goes with --plain."},
            {["--plain", "-p", "x"], "-p and --plain do not go together."},
            {["-p", "a", "--prompt", "b"], "-p is given twice."},
            {["-p", " "], "-p needs a prompt of at most 256 KiB."},
            {["-p", String.duplicate("x", 262_145)], "-p needs a prompt of at most 256 KiB."},
            {["--model", ""], "--model needs a model name."},
            {["a", "b"], "name one directory at most."}
          ] do
        assert {:error, ^text} = Release.parse(args), inspect(args, limit: 3)
      end
    end
  end

  describe "run/1" do
    test "help, version and usage errors" do
      assert capture_io(fn -> assert Release.run(["--help"]) == 0 end) =~ "Usage: ncode"
      assert capture_io(fn -> assert Release.run(["--version"]) == 0 end) =~ ~r/^ncode \S+/

      assert capture_io(:stderr, fn -> assert Release.run(["--bogus"]) == 2 end) ==
               "ncode: unknown option '--bogus'. Run 'ncode --help'.\n"
    end

    test "the full screen is not started from eval" do
      assert capture_io(:stderr, fn -> assert Release.run([]) == 2 end) =~
               "starts from the ncode command"
    end
  end

  # The VM halts with the code: a subprocess on this build's code paths.
  describe "main/1 in a VM of its own" do
    defp halt_code(args) do
      paths =
        for app <- [:swarm_code_cli, :swarm_code_core],
            do: ["-pa", Path.join(Application.app_dir(app), "ebin")]

      expression = "SwarmCodeCLI.Release.main(System.argv())"

      {output, code} =
        System.cmd(
          System.find_executable("elixir"),
          List.flatten(paths) ++ ["-e", expression, "--" | args],
          stderr_to_stdout: true
        )

      {code, output}
    end

    test "exits 0 for --version and 2 for a usage error" do
      assert {0, "ncode " <> _} = halt_code(["--version"])
      assert {2, "ncode: unknown option '--nope'." <> _} = halt_code(["--nope"])
      assert {2, "ncode: --json goes with -p." <> _} = halt_code(["--json"])
    end

    # pass 89a: the release's own clauses send these words to Serve and Bridge.
    test "serve and bridge reach their own entries, not the generic main/1" do
      assert {2, serve} = halt_code(["serve", "nope"])

      assert serve =~
               "ncode: serve takes --foreground, install, status, stop or logs [--lines N]."

      assert {2, bridge} = halt_code(["bridge", "x"])
      assert bridge =~ "usage: ncode bridge (it takes no arguments)"
    end
  end

  # cli020 B23 (competitors-4).
  describe "the other headless flags" do
    test "parse --output-format, --max-turns, --max-budget-usd and --approval" do
      assert {:ok, %{format: :stream_json, max_turns: 3, max_budget_usd: 0.5, approval: "auto"}} =
               Release.parse([
                 "-p",
                 "x",
                 "--output-format",
                 "stream-json",
                 "--max-turns=3",
                 "--max-budget-usd",
                 "0.5",
                 "--approval",
                 "auto"
               ])

      assert {:ok, %{format: :json}} = Release.parse(["-p", "x", "--output-format=json"])

      assert {:ok, %{format: :text, approval: nil}} =
               Release.parse(["-p", "x", "--output-format", "text"])

      assert {:ok, %{approval: "full_access"}} = Release.parse(["-p", "x", "--approval", "full"])
      assert {:ok, %{approval: "read_only"}} = Release.parse(["-p", "x", "--approval=read-only"])
    end

    test "their usage errors" do
      for {args, text} <- [
            {["--max-turns", "3"], "--max-turns goes with -p."},
            {["--plain", "--output-format", "json"], "--output-format goes with -p."},
            {["-p", "x", "--output-format", "yaml"],
             "--output-format is text, json or stream-json."},
            {["-p", "x", "--json", "--output-format", "stream-json"],
             "--json and --output-format stream-json do not go together."},
            {["-p", "x", "--max-turns", "0"], "--max-turns needs a number from 1 to 200."},
            {["-p", "x", "--max-turns", "201"], "--max-turns needs a number from 1 to 200."},
            {["-p", "x", "--max-budget-usd", "0"],
             "--max-budget-usd needs an amount above 0 (in dollars)."},
            {["-p", "x", "--max-budget-usd", "-1"],
             "--max-budget-usd needs an amount above 0 (in dollars)."},
            {["-p", "x", "--approval", "yolo"], "--approval is read-only, auto or full."},
            {["-p", "x", "--max-turns", "2", "--max-turns", "3"], "--max-turns is given twice."}
          ] do
        assert {:error, ^text} = Release.parse(args), inspect(args)
      end
    end

    # cli020 finisher: the 0.2.0 engine (F8) is synced, so --approval is
    # passed on (headless_approval_test covers the run and the refusal).
    test "--approval is parsed into the run's approval mode" do
      for {flag, mode} <- [{"read-only", "read_only"}, {"auto", "auto"}, {"full", "full_access"}] do
        assert {:ok, %{approval: ^mode}} = Release.parse(["-p", "x", "--approval", flag])
      end
    end
  end
end
