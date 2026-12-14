defmodule SwarmCodeCLI.Release.Pass89aServeEnvTest do
  @moduledoc """
  pass 89a D23: a serve started in the background runs with the provider
  settings its launcher decided. The first launcher loads the provider file
  (shell exports win over it, NCODE_X over SWARM_X); `ServeControl`'s
  background script then starts the launcher again, which must not let a
  name the file gave the first launch beat one the shell exported.

  Two launches through the real `bin/ncode` and the real provider loader,
  against a stub release whose `swarm_code_cli` records what it was given:
  the first records the environment `serve --foreground` would run with and
  runs `ServeControl.background_script/0` as the VM does; the detached
  launch it starts records the second. The real `~/.secrets` is never read:
  each case names its own file and a scratch `HOME`.
  """
  use ExUnit.Case, async: true

  alias SwarmCodeCLI.Release.ServeControl

  @root Path.expand("../../../../..", __DIR__)
  @recorded ~w(SWARM_MODEL NCODE_MODEL SWARM_EFFORT NCODE_EFFORT)

  # The launcher's list (rel/overlays/bin/ncode) and its SWARM_ names: every
  # one starts unset, whatever the shell running the suite exports.
  @names ~w(MODEL BASE_URL API_KEY PROVIDER EFFORT CONVERSATION KEYMAP ASCII COMPANION
            THEME MOUSE APPROVAL ENV_FILE CONFIG_DIR SHELL CODE_CONFIG_DIR CODE_SHELL
            MODEL_OVERRIDE)

  # The first call records and starts the background launch the way
  # `start_background/1` does (its script, the launcher, the out file), then
  # waits for the detached launch's record, at most 10 s; the second records.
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
    File.write!(Path.join(base, "release/releases/start_erl.data"), "16.0 1.0.0\n")
    File.write!(Path.join(base, "background.sh"), ServeControl.background_script())
    on_exit(fn -> File.rm_rf!(base) end)

    %{base: base, bin: bin, home: home, secrets: Path.join(base, "secrets.env")}
  end

  # Both launches, from a shell that exports `shell` and a provider file that
  # holds `file`: {first launch's record, detached launch's record}.
  defp launch(c, shell, file) do
    File.write!(
      c.secrets,
      Enum.map_join(file, fn {name, value} -> "export #{name}=#{value}\n" end)
    )

    logs = for n <- 1..2, do: Path.join(c.base, "launch#{n}.log")

    env =
      Enum.flat_map(@names, &[{"NCODE_" <> &1, nil}, {"SWARM_" <> &1, nil}]) ++
        [
          {"HOME", c.home},
          {"NCODE_ENV_FILE", c.secrets},
          {"STUB_LOG1", Enum.at(logs, 0)},
          {"STUB_LOG2", Enum.at(logs, 1)},
          {"STUB_BACKGROUND", Path.join(c.base, "background.sh")},
          {"STUB_OUT", Path.join(c.base, "serve.out")}
        ] ++ shell

    assert {_, 0} =
             System.cmd(Path.join(c.bin, "ncode"), ["serve", "install"],
               env: env,
               cd: c.base,
               stderr_to_stdout: true
             )

    Enum.map(logs, &record/1) |> List.to_tuple()
  end

  defp record(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Map.new(&List.to_tuple(String.split(&1, "=", parts: 2)))
  end

  test "a SWARM_MODEL the shell exports beats the file's NCODE_MODEL in both launches", c do
    {first, detached} =
      launch(c, [{"SWARM_MODEL", "shell-model"}], [{"NCODE_MODEL", "file-model"}])

    assert first["ARGS"] == "eval SwarmCodeCLI.Release.main(System.argv()) serve install"
    assert detached["ARGS"] == "eval SwarmCodeCLI.Release.main(System.argv()) serve --foreground"
    assert first["SWARM_MODEL"] == "shell-model"
    assert detached["SWARM_MODEL"] == "shell-model"
  end

  test "the reverse pairing: an NCODE_MODEL the shell exports beats the file's SWARM_MODEL", c do
    {first, detached} =
      launch(c, [{"NCODE_MODEL", "shell-model"}], [{"SWARM_MODEL", "file-model"}])

    assert first["SWARM_MODEL"] == "shell-model"
    assert detached["SWARM_MODEL"] == "shell-model"
  end

  test "a model only the file names reaches both launches", c do
    {first, detached} = launch(c, [], [{"NCODE_MODEL", "file-model"}])
    assert first["SWARM_MODEL"] == "file-model"
    assert detached["SWARM_MODEL"] == "file-model"
    assert detached["NCODE_MODEL"] == "file-model"
  end

  # NCODE_EFFORT is read by the release itself (`SessionConfiguration`), so
  # the detached launch must not take the file's over the shell's either.
  test "an NCODE_EFFORT the shell exports stays the detached launch's NCODE_EFFORT", c do
    {first, detached} =
      launch(c, [{"NCODE_EFFORT", "high"}], [{"NCODE_EFFORT", "low"}])

    assert first["SWARM_EFFORT"] == "high"
    assert first["NCODE_EFFORT"] == "high"
    assert detached["SWARM_EFFORT"] == "high"
    assert detached["NCODE_EFFORT"] == "high"
  end
end
