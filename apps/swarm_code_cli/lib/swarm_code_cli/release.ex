defmodule SwarmCodeCLI.Release do
  @moduledoc """
  Entry point for the packaged SwarmCode terminal client.

  `rel/overlays/bin/ncode` parses the command line itself: the
  full-screen view starts the release (`bin/swarm_code_cli start`) and the
  headless modes evaluate `SwarmCodeCLI.Release.main(System.argv())` with
  `-p PROMPT [--json]` or `--plain [--ndjson]`. The same grammar is accepted
  here so the release can also be driven directly; `parse/1` is that grammar.

  Exit codes: 0 done, 1 the run failed, 2 usage, 3 startup refused.
  """

  alias SwarmCodeCLI.Release.{Headless, Reasons}

  @compile {:no_warn_undefined, [SwarmCode.Domain.Paths]}

  @resume_needs_value "--resume needs an id or a title here; ncode --resume alone opens the picker."

  @usage """
  Usage: ncode [DIR] [--new | --continue | --resume ID] [--model M]
               [-p PROMPT [--json] [--fail-on-denied]] [--plain [--ndjson]]
         ncode settings [QUERY] [--dir DIR]
         ncode config COMMAND [ARGS]     (ncode config help lists them)
         ncode update [--yes]            install the latest ncode CLI
         ncode acp                       Agent Client Protocol agent over stdio (for editors)
         ncode serve [--foreground]      keep ncode running for the clients that attach
         ncode serve install | status | stop | logs [--lines N]
         ncode bridge                    stdin and stdout to the local ncode serve socket (ssh)
         ncode help | version | doctor

  Opens the saved session for DIR (default: the current directory).
  With no flag it opens Home: recent work, live runs, resume (Esc continues the latest).

    settings [QUERY]  open Settings, at QUERY when given ('ncode settings providers');
                      it opens even when no model provider is set up yet
    config COMMAND    read and change settings from scripts, dotfiles and SSH
    doctor            check the install, the providers and the database (config doctor)
                      (a folder with one of these names: ncode ./settings, ./config)
    serve             Ctrl-C ends a foreground serve at once; ncode serve stop
                      closes it cleanly (the runs stop, the database closes)

    --new             start a new conversation
    --continue, -c    continue the latest conversation, skipping Home
    --resume, -r [ID] open the conversation with this id, 6+ characters of it or its
                      title; without one, pick it from a list
    --model, -m M     use model M (or provider/model) for this session only
    -p PROMPT         run one turn without the full-screen view, print the answer
                      and exit; approvals nobody can give are denied, and one
                      stderr line says which. PROMPT - reads the prompt from stdin;
                      with a PROMPT, piped stdin is sent after it
    --json            with -p: print one JSON object instead of the streamed answer
    --fail-on-denied  with -p or --plain: exit 1 when a tool call was denied
    --output-format F with -p: text (the default), json (= --json) or stream-json
                      (one JSON record per line, the last {"type":"summary",...})
    --max-turns N     with -p: stop the run after N turns of its lead (1-200);
                      a swarm or workflow it launched counts the same way
    --max-budget-usd X  with -p: stop the run once it and what it launched cost more than $X
    --approval MODE   with -p: read-only, auto or full for this run only
    --add-dir DIR     let agents read another folder (read-only, this session only;
                      repeat it, up to 8); works with the full-screen view and -p
    --image, -i PATH  with -p: attach an image (PNG, JPEG, GIF or WebP inside the
                      project folder; repeat it, up to 4)
    -o, --output-last-message FILE  with -p: also write the final answer to FILE
    --plain           line-by-line presenter for pipes, CI and SSH (type `help`)
    --ndjson          with --plain: one JSON record per line
    --help, -h        this text
    --version, -V, -v the version

  Examples:
    ncode
    ncode -p "explain this repo" --json
    ncode settings providers
    ncode config doctor

  Exit codes: 0 done, 1 the run failed, 2 usage, 3 startup refused,
  4 changed elsewhere (ncode config), 129/143 closed by SIGHUP/SIGTERM.
  Keys in the full-screen view: Ctrl-P palette, ? every key, Esc stops a turn or
  goes back, Ctrl-F opens an agent from the side panel, Ctrl-B its shape,
  Ctrl-C twice quits.
  """

  # The prompt's size is the composer's: one paste.
  @max_prompt_bytes 262_144
  # How long a pipe beside a prompt may send nothing before that is said.
  @stdin_wait_ms 3_000
  @stdin_waiting "ncode: waiting for standard input to end; use </dev/null if there is none."

  # C-FEAT-10: the images a `-p` run takes.
  @max_images 4

  # C-FEAT-12: the extra read folders `--add-dir` names (the launcher exports
  # them in SWARM_ADD_DIRS, one per line).
  @max_add_dirs 8

  @type options :: %{
          mode: :tui | :plain | :prompt | :settings,
          project: binary() | nil,
          conversation: binary() | nil,
          model: binary() | nil,
          prompt: binary() | nil,
          format: :text | :json | :ndjson,
          fail_on_denied: boolean()
        }

  @doc """
  The CLI preferences file (pass 72, P6): `cli.json` in the SwarmCode config
  directory, beside the database. nil when the domain is not loaded.
  """
  @spec preferences_path() :: Path.t() | nil
  def preferences_path do
    Path.join(SwarmCode.Domain.Paths.config_dir(), "cli.json")
  rescue
    _ -> nil
  end

  @doc "Runs the command line and halts the VM with its exit code."
  def main(["tui"]), do: SwarmCodeCLI.Release.PersistedSession.run()
  # C-FEAT-13: `ncode acp`, an Agent Client Protocol agent over stdio.
  def main(["acp"]), do: SwarmCodeCLI.Release.Acp.main([])

  # pass 89a: `ncode serve …` and `ncode bridge` (the launcher checked the words).
  def main(["serve" | rest]), do: SwarmCodeCLI.Release.Serve.main(rest)
  def main(["bridge" | rest]), do: SwarmCodeCLI.Release.Bridge.main(rest)

  def main(["managed-v1", action]) when action in ["status", "apply", "turn"],
    do: SwarmCodeCLI.Release.Managed.main(action)

  def main(args) when is_list(args) do
    # cli020 B2: the headless output and the prompt on stdin are UTF-8 whatever
    # the locale says (under LANG=C the devices start as latin1).
    configure_io()
    # cli020 B9: SIGTERM and SIGHUP close the session the normal way.
    if headless_args?(args), do: SwarmCodeCLI.Release.Signals.install(self())
    code = run(args)
    flush_logs()
    System.halt(code)
  end

  @doc """
  cli020 B15 (onboarding-3): writes what the log handler still buffers before
  the VM halts (a halt drops it, so cli.log stayed empty after a failure).
  Bounded: a log that cannot be written within `timeout` is left as it is.
  """
  @spec flush_logs(non_neg_integer()) :: :ok
  def flush_logs(timeout \\ 2_000) do
    {pid, ref} =
      spawn_monitor(fn ->
        _ = Logger.flush()
        _ = :logger_std_h.filesync(:default)
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)
        :ok
    end
  end

  @doc """
  cli020 B2: puts the standard devices in unicode mode, so a `-p` answer, a
  `--json` summary and a prompt read from stdin keep their UTF-8 under
  `LC_ALL=C` (the VM opens them as latin1 there).
  """
  @spec configure_io([atom() | pid()]) :: :ok
  def configure_io(devices \\ [:standard_io, :standard_error]) do
    Enum.each(devices, fn device ->
      try do
        :io.setopts(device, encoding: :unicode)
      catch
        _, _ -> :ok
      end
    end)
  end

  defp headless_args?(["config" | _]), do: false

  defp headless_args?(args),
    do: Enum.any?(args, &(&1 in ["-p", "--prompt", "--print", "--plain"]))

  @doc "Runs the command line and returns the exit code (the VM keeps running)."
  @spec run([binary()]) :: 0 | 1 | 2 | 3 | 4 | 129 | 143
  def run(args) do
    case parse(args) do
      {:config, rest} ->
        SwarmCodeCLI.Release.ConfigCommand.run(rest)

      :help ->
        IO.write(@usage)
        0

      :version ->
        IO.puts("ncode " <> version())
        0

      {:error, message} ->
        IO.puts(:stderr, "ncode: " <> message <> " Run 'ncode --help'.")
        2

      {:ok, %{mode: mode}} when mode in [:tui, :settings] ->
        IO.puts(
          :stderr,
          "ncode: the full-screen view starts from the ncode command, not from eval. " <>
            "Use -p or --plain here."
        )

        2

      {:ok, options} ->
        with {:ok, options} <- headless_approval(options),
             {:ok, options} <- add_read_roots(options),
             {:ok, options} <- read_prompt(options) do
          Headless.run(mode(options), headless_options(options))
        else
          {:error, message} ->
            IO.puts(:stderr, "ncode: " <> message)
            Headless.json_failure(options.format, message, 2, Reasons.get(:usage))
        end
    end
  end

  @doc "The usage text."
  def usage, do: @usage

  @doc """
  Parses the command line.

  Returns `:help`, `:version`, `{:error, message}` for a usage error, or
  `{:ok, options}`. A flag given twice, a missing value, `--json` without
  `-p`, `--ndjson` without `--plain`, `-p` with `--plain`, two conversation
  choices or two directories are usage errors.
  """
  @spec parse([binary()]) ::
          :help | :version | {:error, binary()} | {:ok, options()} | {:config, [binary()]}
  # pass74 S1-13/S1-14: the first word `settings` or `config` is the
  # subcommand (a folder of that name opens with ./settings or -- settings).
  def parse(["config" | rest]), do: {:config, rest}
  # cli020 B16: the conventional words.
  def parse(["help" | _]), do: :help
  def parse(["version" | _]), do: :version
  def parse(["doctor" | rest]), do: {:config, ["doctor" | rest]}
  def parse(["settings" | rest]), do: settings(rest, [], nil)

  def parse(args) when is_list(args) do
    initial = %{
      mode: :tui,
      project: nil,
      conversation: nil,
      model: nil,
      prompt: nil,
      json?: false,
      plain?: false,
      ndjson?: false,
      fail_on_denied?: false,
      output_format: nil,
      max_turns: nil,
      max_budget_usd: nil,
      approval: nil,
      images: [],
      output_file: nil,
      seen: MapSet.new()
    }

    with {:ok, parsed} <- flags(args, initial) do
      cond do
        :help in parsed.seen -> :help
        :version in parsed.seen -> :version
        true -> validate(parsed)
      end
    end
  end

  defp settings([], words, dir) do
    query = words |> Enum.reverse() |> Enum.join(" ")

    if byte_size(query) > 200,
      do: {:error, "the settings query is too long (200 bytes at most)."},
      else:
        {:ok,
         %{
           mode: :settings,
           project: dir,
           conversation: nil,
           model: nil,
           prompt: nil,
           format: :text,
           query: query
         }}
  end

  defp settings([flag | _], _words, _dir) when flag in ["--help", "-h"], do: :help

  defp settings(["--dir" <> _ | _], _words, dir) when dir != nil,
    do: {:error, "name one directory at most."}

  defp settings(["--dir", dir | rest], words, nil) when dir != "--",
    do: settings(rest, words, dir)

  defp settings(["--dir=" <> dir | rest], words, nil), do: settings(rest, words, dir)
  defp settings(["--dir" | _], _words, _dir), do: {:error, "--dir needs a value."}

  defp settings(["-" <> _ = flag | _], _words, _dir) when flag != "-",
    do: {:error, "settings takes a query and --dir only."}

  defp settings([word | rest], words, dir), do: settings(rest, [word | words], dir)

  defp flags([], parsed), do: {:ok, parsed}

  defp flags([flag | rest], parsed) do
    case flag do
      # Help and the version answer at once, as the launcher does.
      flag when flag in ["--help", "-h"] ->
        {:ok, %{parsed | seen: MapSet.put(parsed.seen, :help)}}

      flag when flag in ["--version", "-V", "-v"] ->
        {:ok, %{parsed | seen: MapSet.put(parsed.seen, :version)}}

      "--new" ->
        conversation(parsed, "new", rest)

      flag when flag in ["--continue", "-c"] ->
        conversation(parsed, "latest", rest)

      "--resume=" <> id ->
        conversation(parsed, id, rest)

      # cli020 B19: a value is an id, a 6+ character id prefix or a title,
      # resolved once storage is open; bare --resume is the TUI's picker
      # (the launcher's), so here it needs a value.
      flag when flag in ["--resume", "-r"] ->
        case rest do
          [value | rest] when value != "--" ->
            if String.starts_with?(value, "-"),
              do: {:error, @resume_needs_value},
              else: conversation(parsed, value, rest)

          _ ->
            {:error, @resume_needs_value}
        end

      "--model=" <> model ->
        once(parsed, :model, rest, &%{&1 | model: model})

      flag when flag in ["--model", "-m"] ->
        value(flag, rest, fn model, rest -> once(parsed, :model, rest, &%{&1 | model: model}) end)

      "--prompt=" <> prompt ->
        once(parsed, :prompt, rest, &%{&1 | prompt: prompt})

      flag when flag in ["-p", "--prompt", "--print"] ->
        value(flag, rest, fn prompt, rest ->
          once(parsed, :prompt, rest, &%{&1 | prompt: prompt})
        end)

      "--json" ->
        once(parsed, :json, rest, &%{&1 | json?: true})

      "--plain" ->
        once(parsed, :plain, rest, &%{&1 | plain?: true})

      "--ndjson" ->
        once(parsed, :ndjson, rest, &%{&1 | ndjson?: true})

      "--fail-on-denied" ->
        once(parsed, :fail_on_denied, rest, &%{&1 | fail_on_denied?: true})

      # C-FEAT-10: -p takes images (repeatable) and an output file.
      "--image=" <> path ->
        image(parsed, path, rest)

      flag when flag in ["--image", "-i"] ->
        value(flag, rest, fn path, rest -> image(parsed, path, rest) end)

      "--output-last-message=" <> path ->
        output_file(parsed, path, rest)

      flag when flag in ["-o", "--output-last-message"] ->
        value(flag, rest, fn path, rest -> output_file(parsed, path, rest) end)

      # cli020 B23 (competitors-4): the other headless flags.
      "--output-format=" <> v ->
        b23(parsed, :output_format, v, rest)

      "--max-turns=" <> v ->
        b23(parsed, :max_turns, v, rest)

      "--max-budget-usd=" <> v ->
        b23(parsed, :max_budget_usd, v, rest)

      "--approval=" <> v ->
        b23(parsed, :approval, v, rest)

      "--" <> name = flag
      when name in ["output-format", "max-turns", "max-budget-usd", "approval"] ->
        key = name |> String.replace("-", "_") |> b23_key()
        value(flag, rest, fn v, rest -> b23(parsed, key, v, rest) end)

      "--" ->
        directories(rest, parsed)

      "-" <> _ = flag when flag != "-" ->
        {:error, "unknown option '#{flag}'."}

      directory ->
        directory(parsed, directory, rest)
    end
  end

  defp image(parsed, path, rest) do
    if String.trim(path) == "",
      do: {:error, "--image needs a file."},
      else: flags(rest, %{parsed | images: [path | parsed.images]})
  end

  defp output_file(parsed, path, rest) do
    if String.trim(path) == "",
      do: {:error, "-o needs a file."},
      else: once(parsed, :output_file, rest, &%{&1 | output_file: path})
  end

  defp b23_key("output_format"), do: :output_format
  defp b23_key("max_turns"), do: :max_turns
  defp b23_key("max_budget_usd"), do: :max_budget_usd
  defp b23_key("approval"), do: :approval

  defp b23(parsed, key, value, rest),
    do: once(parsed, key, rest, &Map.put(&1, key, value))

  defp directories([], parsed), do: {:ok, parsed}

  defp directories([directory | rest], parsed) do
    with {:ok, parsed} <- set_directory(parsed, directory), do: directories(rest, parsed)
  end

  defp directory(parsed, directory, rest) do
    with {:ok, parsed} <- set_directory(parsed, directory), do: flags(rest, parsed)
  end

  defp set_directory(%{project: nil} = parsed, directory),
    do: {:ok, %{parsed | project: directory}}

  defp set_directory(_, _), do: {:error, "name one directory at most."}

  defp value(_flag, [value | rest], continue) when value != "--", do: continue.(value, rest)
  defp value(flag, _, _), do: {:error, "#{flag} needs a value."}

  defp conversation(%{conversation: nil} = parsed, value, rest),
    do: flags(rest, %{parsed | conversation: value})

  defp conversation(_, _, _),
    do: {:error, "choose one of --new, --continue and --resume."}

  defp once(parsed, key, rest, update) do
    if MapSet.member?(parsed.seen, key),
      do: {:error, "#{flag_name(key)} is given twice."},
      else: flags(rest, update.(%{parsed | seen: MapSet.put(parsed.seen, key)}))
  end

  defp flag_name(:prompt), do: "-p"
  defp flag_name(:fail_on_denied), do: "--fail-on-denied"
  defp flag_name(:output_file), do: "-o"
  defp flag_name(:output_format), do: "--output-format"
  defp flag_name(:max_turns), do: "--max-turns"
  defp flag_name(:max_budget_usd), do: "--max-budget-usd"
  defp flag_name(key), do: "--" <> Atom.to_string(key)

  defp validate(parsed) do
    cond do
      parsed.json? and parsed.prompt == nil ->
        {:error, "--json goes with -p."}

      parsed.ndjson? and not parsed.plain? ->
        {:error, "--ndjson goes with --plain."}

      parsed.plain? and parsed.prompt != nil ->
        {:error, "-p and --plain do not go together."}

      parsed.fail_on_denied? and parsed.prompt == nil and not parsed.plain? ->
        {:error, "--fail-on-denied goes with -p or --plain."}

      parsed.images != [] and parsed.prompt == nil ->
        {:error, "--image goes with -p."}

      length(parsed.images) > @max_images ->
        {:error, "at most #{@max_images} --image."}

      parsed.output_file != nil and parsed.prompt == nil ->
        {:error, "-o goes with -p."}

      parsed.model != nil and String.trim(parsed.model) == "" ->
        {:error, "--model needs a model name."}

      b23_error(parsed) != nil ->
        {:error, b23_error(parsed)}

      parsed.conversation not in [nil, "new", "latest"] and
          not resume_value?(parsed.conversation) ->
        {:error, @resume_needs_value}

      parsed.prompt != nil and parsed.prompt != "-" and not prompt?(parsed.prompt) ->
        {:error, "-p needs a prompt of at most 256 KiB."}

      true ->
        mode =
          cond do
            parsed.prompt != nil -> :prompt
            parsed.plain? -> :plain
            true -> :tui
          end

        format =
          cond do
            parsed.json? or parsed.output_format == "json" -> :json
            parsed.output_format == "stream-json" -> :stream_json
            parsed.ndjson? -> :ndjson
            true -> :text
          end

        {:ok,
         %{
           mode: mode,
           project: parsed.project,
           conversation: parsed.conversation,
           model: parsed.model,
           prompt: parsed.prompt,
           format: format,
           fail_on_denied: parsed.fail_on_denied?,
           max_turns: parsed.max_turns && String.to_integer(parsed.max_turns),
           max_budget_usd: parsed.max_budget_usd && budget_value(parsed.max_budget_usd),
           approval: approval_value(parsed.approval),
           images: parsed.images |> Enum.reverse() |> Enum.map(&Path.expand/1),
           output_file: parsed.output_file && Path.expand(parsed.output_file)
         }}
    end
  end

  # cli020 B23: the four flags' rules (all with -p).
  defp b23_error(parsed) do
    given =
      Enum.find([:output_format, :max_turns, :max_budget_usd, :approval], &(parsed[&1] != nil))

    cond do
      given != nil and parsed.prompt == nil ->
        flag_name(given) <> " goes with -p."

      parsed.output_format not in [nil, "text", "json", "stream-json"] ->
        "--output-format is text, json or stream-json."

      parsed.json? and parsed.output_format in ["text", "stream-json"] ->
        "--json and --output-format #{parsed.output_format} do not go together."

      parsed.max_turns != nil and
          not (parsed.max_turns =~ ~r/\A[0-9]{1,3}\z/ and
                   String.to_integer(parsed.max_turns) in 1..200) ->
        "--max-turns needs a number from 1 to 200."

      parsed.max_budget_usd != nil and budget_value(parsed.max_budget_usd) == nil ->
        "--max-budget-usd needs an amount above 0 (in dollars)."

      parsed.approval != nil and approval_value(parsed.approval) == nil ->
        "--approval is read-only, auto or full."

      true ->
        nil
    end
  end

  defp budget_value(text) do
    with true <- text =~ ~r/\A[0-9]{1,6}(\.[0-9]{1,6})?\z/,
         {value, ""} <- Float.parse(text),
         true <- value > 0 do
      value
    else
      _ -> nil
    end
  end

  defp approval_value("read-only"), do: "read_only"
  defp approval_value("auto"), do: "auto"
  defp approval_value("full"), do: "full_access"
  defp approval_value(_), do: nil

  defp resume_value?(value),
    do:
      String.valid?(value) and String.trim(value) != "" and byte_size(value) <= 200 and
        not String.match?(value, ~r/[\x00-\x1f\x7f]/)

  defp prompt?(text),
    do: byte_size(text) <= @max_prompt_bytes and String.valid?(text) and String.trim(text) != ""

  @doc """
  cli020 B1: the prompt `-p -` reads from stdin, and the piped stdin a `-p
  PROMPT` gets when the launcher saw a pipe or a file there
  (`SWARM_STDIN_PIPED=1`). Both are read in unicode mode (B2) and bounded to
  256 KiB in bytes.

  A pipe that comes with a PROMPT and has sent nothing for `:wait_ms` (3 s) is
  said once on `:error` (stderr), since a pipe that nobody closes looks like a
  hang; the wait for its end goes on.
  """
  @spec read_prompt(map(), atom() | pid(), map(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def read_prompt(options, device \\ :stdio, env \\ System.get_env(), opts \\ [])

  def read_prompt(%{mode: :prompt, prompt: "-"} = options, device, _env, _opts) do
    case read_stdin(device) do
      {:ok, text} ->
        if String.trim(text) == "",
          do: {:error, "the prompt on stdin is empty."},
          else: {:ok, %{options | prompt: text}}

      {:error, :empty} ->
        {:error, "the prompt on stdin is empty."}

      {:error, :unicode} ->
        {:error, "the prompt on stdin is not UTF-8."}

      {:error, :too_large} ->
        {:error, "the prompt on stdin is over 256 KiB."}
    end
  end

  def read_prompt(%{mode: :prompt, prompt: prompt} = options, device, env, opts)
      when is_binary(prompt) do
    if Map.get(env, "SWARM_STDIN_PIPED") == "1" do
      case device |> first_char(opts) |> read_rest(device) do
        {:ok, stdin} ->
          if String.trim(stdin) == "",
            do: {:ok, options},
            else: piped(options, prompt <> "\n\n<stdin>\n" <> stdin <> "\n</stdin>")

        {:error, :empty} ->
          {:ok, options}

        {:error, :unicode} ->
          {:error, "the prompt on stdin is not UTF-8."}

        {:error, :too_large} ->
          {:error, "the prompt and its piped stdin are over 256 KiB."}
      end
    else
      {:ok, options}
    end
  end

  def read_prompt(options, _device, _env, _opts), do: {:ok, options}

  defp piped(options, text) do
    if byte_size(text) <= @max_prompt_bytes,
      do: {:ok, %{options | prompt: text}},
      else: {:error, "the prompt and its piped stdin are over 256 KiB."}
  end

  # A read answers only once it has all it asked for or the pipe has ended, so
  # the first character is asked for alone: it tells that something came.
  defp first_char(device, opts) do
    first = Task.async(fn -> IO.read(device, 1) end)

    case Task.yield(first, Keyword.get(opts, :wait_ms, @stdin_wait_ms)) do
      {:ok, read} ->
        read

      nil ->
        IO.puts(Keyword.get(opts, :error, :stderr), @stdin_waiting)
        Task.await(first, :infinity)
    end
  end

  defp read_rest(first, device) when is_binary(first) do
    case IO.read(device, @max_prompt_bytes) do
      rest when is_binary(rest) -> stdin_text(first <> rest)
      :eof -> stdin_text(first)
      error -> stdin_text(error)
    end
  end

  defp read_rest(ended, _device), do: stdin_text(ended)

  defp read_stdin(device), do: device |> IO.read(@max_prompt_bytes + 1) |> stdin_text()

  # A unicode device counts characters, so the byte bound is checked again.
  defp stdin_text(read) do
    case read do
      :eof ->
        {:error, :empty}

      text when is_binary(text) and byte_size(text) > @max_prompt_bytes ->
        {:error, :too_large}

      text when is_binary(text) ->
        if String.valid?(text), do: {:ok, text}, else: {:error, :unicode}

      {:error, _} ->
        {:error, :unicode}
    end
  end

  defp mode(%{mode: :prompt, prompt: prompt, format: format}), do: {:prompt, prompt, format}
  defp mode(%{mode: :plain, format: format}), do: {:plain, format}

  # cli020 B23 + F8: `--approval` (the flag, or the launcher's
  # SWARM_HEADLESS_APPROVAL export) is this session's approval mode for the
  # runs it starts (`Engine` `approval_mode:`); the project row never changes.
  defp headless_approval(options) do
    mode =
      Map.get(options, :approval) ||
        approval_env(System.get_env("SWARM_HEADLESS_APPROVAL"))

    {:ok, Map.put(options, :approval, mode)}
  end

  defp approval_env(value) when value in ["read_only", "auto", "full_access"], do: value
  defp approval_env(_), do: nil

  # C-FEAT-12: the launcher's `--add-dir` folders (SWARM_ADD_DIRS).
  defp add_read_roots(options) do
    {:ok, Map.put(options, :extra_read_roots, extra_read_roots(System.get_env("SWARM_ADD_DIRS")))}
  end

  @doc """
  C-FEAT-12: the absolute folders in `SWARM_ADD_DIRS` (one per line; blanks,
  relative paths and everything past the eighth are dropped).
  """
  @spec extra_read_roots(binary() | nil) :: [Path.t()]
  def extra_read_roots(value) when is_binary(value) do
    value
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&(&1 != "" and Path.type(&1) == :absolute))
    |> Enum.uniq()
    |> Enum.take(@max_add_dirs)
  end

  def extra_read_roots(_), do: []

  @doc false
  # The keyword `Headless.run/2` takes for the parsed `options`.
  def headless_options(options) do
    [
      project_root: options.project && Path.expand(options.project),
      conversation: options.conversation,
      model: options.model,
      fail_on_denied: Map.get(options, :fail_on_denied) == true || nil,
      max_turns: Map.get(options, :max_turns),
      max_budget_usd: Map.get(options, :max_budget_usd),
      approval_mode: Map.get(options, :approval),
      images: Map.get(options, :images) |> presence(),
      output_file: Map.get(options, :output_file),
      extra_read_roots: Map.get(options, :extra_read_roots) |> presence()
    ]
    |> Enum.reject(fn {_, value} -> is_nil(value) end)
  end

  defp presence(list) when list in [nil, []], do: nil
  defp presence(list), do: list

  defp version do
    Application.load(:swarm_code_cli)

    case Application.spec(:swarm_code_cli, :vsn) do
      nil -> "unknown"
      vsn -> to_string(vsn)
    end
  end
end
