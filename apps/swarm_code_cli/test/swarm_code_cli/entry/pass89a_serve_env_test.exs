defmodule SwarmCodeCLI.Release.Pass89aServeEnvTest do
  @moduledoc """
  pass 89a D23: a serve started in the background runs with the provider
  settings its launcher decided. The first launcher loads the provider file
  (shell exports win over it, NCODE_X over SWARM_X); `ServeControl`'s
  background script then starts the serve, which must run with exactly what
  a `serve --foreground` of the same shell runs with: a name the file gave
  the first launch never beats one the shell exported, and the release's own
  reading of `NCODE_EFFORT` (before `SWARM_EFFORT`, `SessionConfiguration`
  and `Attach.client_effort/1`) answers for the detached serve what it
  answers for that shell's clients, or the serve refuses them
  (`:effort_conflict`).

  Launches through the real `bin/ncode` and the real provider loader,
  against a stub release whose `swarm_code_cli` records what it was given:
  the first records the environment `serve install` runs with and runs
  `ServeControl.background_script/0` as the VM does; the detached launch it
  starts records the second; a `serve --foreground` and a client (`-p`) of
  the same shell record theirs. The real `~/.secrets` is never read: each
  case names its own file and a scratch `HOME`.
  """
  use ExUnit.Case, async: true

  alias SwarmCodeCLI.Release.{Attach, ServeControl}

  @root Path.expand("../../../../..", __DIR__)

  # The launcher's list (rel/overlays/bin/ncode) and its SWARM_ names: every
  # one starts unset, whatever the shell running the suite exports, and every
  # one is recorded under both prefixes.
  @names ~w(MODEL BASE_URL API_KEY PROVIDER EFFORT CONVERSATION KEYMAP ASCII COMPANION
            THEME MOUSE APPROVAL ENV_FILE CONFIG_DIR SHELL CODE_CONFIG_DIR CODE_SHELL
            MODEL_OVERRIDE)
  @recorded Enum.flat_map(@names, &["NCODE_" <> &1, "SWARM_" <> &1])

  # The first call (no $STUB_LOG1 yet) records and starts the background
  # launch the way `start_background/1` does (its script, the launcher, the
  # out file), then waits for the detached launch's record, at most 10 s;
  # any later call only records, to $STUB_LOG2.
  @stub """
  #!/usr/bin/env bash
  record() {
    for name in #{Enum.join(@recorded, " ")}; do
      if [[ -n ${!name+x} ]]; then
        printf '%s=%s\\n' "$name" "${!name}"
      else
        printf '%s=<unset>\\n' "$name"
      fi
    done
    printf 'ARGS=%s\\n' "$*"
  }
  if [[ ! -e "$STUB_LOG1" ]]; then
    record "$@" >"$STUB_LOG1.tmp" && mv "$STUB_LOG1.tmp" "$STUB_LOG1"
    /bin/sh -c "$(cat "$STUB_BACKGROUND")" "$SWARM_NCODE_BIN" "$STUB_OUT" >/dev/null
    for _ in $(seq 1 200); do
      [[ -e "$STUB_LOG2" ]] && exit 0
      sleep 0.05
    done
    exit 7
  fi
  record "$@" >"$STUB_LOG2.tmp" && mv "$STUB_LOG2.tmp" "$STUB_LOG2"
  """

  @serve_args "eval SwarmCodeCLI.Release.main(System.argv()) serve --foreground"

  setup do
    base = Path.join(System.tmp_dir!(), "p89-env-#{System.unique_integer([:positive])}")
    bin = Path.join(base, "release/bin")
    home = Path.join(base, "home")
    Enum.each([bin, home, Path.join(base, "release/releases")], &File.mkdir_p!/1)

    File.cp!(Path.join(@root, "rel/overlays/bin/ncode"), Path.join(bin, "ncode"))

    File.cp!(
      Path.join(@root, "scripts/dev/load_provider_env.sh"),
      Path.join(bin, "load_provider_env.sh")
    )

    File.write!(Path.join(bin, "swarm_code_cli"), @stub)
    Enum.each(["ncode", "swarm_code_cli"], &File.chmod!(Path.join(bin, &1), 0o755))
    File.write!(Path.join(base, "release/releases/start_erl.data"), "16.0 1.1.0\n")
    File.write!(Path.join(base, "background.sh"), ServeControl.background_script())
    on_exit(fn -> File.rm_rf!(base) end)

    %{base: base, bin: bin, home: home, secrets: Path.join(base, "secrets.env")}
  end

  # From a shell that exports `shell` and a provider file that holds `file`:
  # the records of the first launch (`serve install`), of the detached serve
  # it starts, of a `serve --foreground` and of a client (`-p`).
  defp launch(c, shell, file) do
    File.write!(
      c.secrets,
      Enum.map_join(file, fn {name, value} -> "export #{name}=#{value}\n" end)
    )

    env =
      Enum.flat_map(@names, &[{"NCODE_" <> &1, nil}, {"SWARM_" <> &1, nil}]) ++
        [
          {"HOME", c.home},
          {"NCODE_ENV_FILE", c.secrets},
          {"STUB_BACKGROUND", Path.join(c.base, "background.sh")},
          {"STUB_OUT", Path.join(c.base, "serve.out")}
        ] ++ shell

    first = Path.join(c.base, "first.log")
    detached = Path.join(c.base, "detached.log")
    run(c, ["serve", "install"], env, first, detached)

    # $STUB_LOG1 is there now: these only record.
    foreground = Path.join(c.base, "foreground.log")
    run(c, ["serve", "--foreground"], env, first, foreground)
    client = Path.join(c.base, "client.log")
    run(c, ["-p", "hi"], env, first, client)

    {record(first), record(detached), record(foreground), record(client)}
  end

  defp run(c, args, env, log1, log2) do
    assert {_, 0} =
             System.cmd(Path.join(c.bin, "ncode"), args,
               env: env ++ [{"STUB_LOG1", log1}, {"STUB_LOG2", log2}],
               cd: c.base,
               stderr_to_stdout: true
             )
  end

  defp record(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Map.new(&List.to_tuple(String.split(&1, "=", parts: 2)))
  end

  # The effort a process of that environment asks for, or serves with: the
  # release's own reading (NCODE_EFFORT, else SWARM_EFFORT).
  defp effort(record) do
    record
    |> Map.take(@recorded)
    |> Map.reject(fn {_name, value} -> value == "<unset>" end)
    |> Attach.client_effort()
  end

  # The detached serve has every recorded name as a foreground serve of the
  # same shell has it, and asks for the effort that shell's clients ask for.
  defp assert_parity({_first, detached, foreground, client}) do
    assert detached["ARGS"] == @serve_args
    assert foreground["ARGS"] == @serve_args
    assert detached == foreground
    assert effort(detached) == effort(client)
  end

  test "a SWARM_MODEL the shell exports beats the file's NCODE_MODEL in both launches", c do
    {first, detached, _foreground, _client} =
      launched = launch(c, [{"SWARM_MODEL", "shell-model"}], [{"NCODE_MODEL", "file-model"}])

    assert first["ARGS"] == "eval SwarmCodeCLI.Release.main(System.argv()) serve install"
    assert first["SWARM_MODEL"] == "shell-model"
    assert detached["SWARM_MODEL"] == "shell-model"
    assert_parity(launched)
  end

  test "the reverse pairing: an NCODE_MODEL the shell exports beats the file's SWARM_MODEL", c do
    {first, detached, _foreground, _client} =
      launched = launch(c, [{"NCODE_MODEL", "shell-model"}], [{"SWARM_MODEL", "file-model"}])

    assert first["SWARM_MODEL"] == "shell-model"
    assert detached["SWARM_MODEL"] == "shell-model"
    assert_parity(launched)
  end

  test "a model only the file names reaches both launches", c do
    {first, detached, _foreground, _client} =
      launched = launch(c, [], [{"NCODE_MODEL", "file-model"}])

    assert first["SWARM_MODEL"] == "file-model"
    assert detached["SWARM_MODEL"] == "file-model"
    assert detached["NCODE_MODEL"] == "file-model"
    assert_parity(launched)
  end

  test "an NCODE_EFFORT the shell exports stays the detached launch's NCODE_EFFORT", c do
    {first, detached, _foreground, client} =
      launched = launch(c, [{"NCODE_EFFORT", "high"}], [{"NCODE_EFFORT", "low"}])

    assert first["SWARM_EFFORT"] == "high"
    assert first["NCODE_EFFORT"] == "high"
    assert detached["SWARM_EFFORT"] == "high"
    assert detached["NCODE_EFFORT"] == "high"
    assert effort(client) == "high"
    assert_parity(launched)
  end

  # The installer lane's round 2: the release reads NCODE_EFFORT before
  # SWARM_EFFORT, so with the shell's SWARM_EFFORT and the file's NCODE_EFFORT
  # a foreground serve and the shell's clients run at the file's level; the
  # detached serve keeps the first launch's NCODE_EFFORT and runs at it too,
  # so its own clients are not refused.
  test "the shell's SWARM_EFFORT and the file's NCODE_EFFORT: the detached serve keeps the first launch's NCODE_EFFORT",
       c do
    {first, detached, _foreground, client} =
      launched = launch(c, [{"SWARM_EFFORT", "high"}], [{"NCODE_EFFORT", "low"}])

    assert first["SWARM_EFFORT"] == "high"
    assert first["NCODE_EFFORT"] == "low"
    assert detached["NCODE_EFFORT"] == first["NCODE_EFFORT"]
    assert detached["SWARM_EFFORT"] == first["SWARM_EFFORT"]
    assert effort(client) == "low"
    assert effort(detached) == "low"
    assert_parity(launched)
  end
end
