#!/usr/bin/env bash
# scripts/ci/serve_smoke.sh RELEASE_DIR
# pass 89a: the serve smoke (CI on both Linux runners; the Mac with T20):
# `ncode serve --foreground` under a scratch HOME, one `ncode -p` turn
# attached to it against a loopback fake model, a second attached turn from
# another HOME whose socket is bridge_proxy.py (every connection goes through
# `ncode bridge`), that HOME refused with serve_version_mismatch against
# another body version, the packaged bridge's SIGTERM and SIGHUP, `ncode serve
# status`, `ncode update` refused while the serve runs, `ncode serve logs`, the
# --plain and attached --model refusals, on macOS the `ncode serve install`
# refusal, SIGTERM (exit 143, no daemon.json left), and on Linux the
# background start, status and stop. It never uses the real HOME or a real provider: run directly, it always re-runs
# itself under `env -i` with PATH, LANG and TERM only, so no NCODE_*, SWARM_*,
# OPENAI_*, ANTHROPIC_*, XDG_* or TMPDIR of the caller reaches it. Only
# `ncode serve --foreground` gets the fake provider. Every wait has a
# deadline. Sourced, the file only defines its functions and changes no shell
# option: `set -euo pipefail` runs in smoke() and in the direct-run guard.

# bash reaps its finished background jobs itself, so `kill -0` fails once
# the job has ended; `wait` still returns its status afterwards.
gone() { ! kill -0 "$1" 2>/dev/null; }

# Waits up to $1 seconds for the test in the remaining words.
await() {
  local seconds=$1 i
  shift
  for ((i = 0; i < seconds * 4; i++)); do
    if "$@"; then return 0; fi
    sleep 0.25
  done
  return 1
}

# Runs a command with a deadline (macOS has no coreutils timeout): TERM at
# the deadline, KILL 10 s later, and 124 for a command that ran out of
# time, whatever it then exited with.
bounded() {
  local seconds=$1 pid i code=0
  shift
  "$@" &
  pid=$!
  for ((i = 0; i < seconds * 4; i++)); do
    gone "$pid" && break
    sleep 0.25
  done
  if ! gone "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
    for ((i = 0; i < 40; i++)); do
      gone "$pid" && break
      sleep 0.25
    done
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    return 124
  fi
  wait "$pid" || code=$?
  return "$code"
}

# Whether $1 is a running job of this shell (`jobs -pr`). A numeric signal
# goes only to such a pid: once bash has reaped a job, its number may be
# another process's.
running() {
  local job
  [[ -n "$1" ]] || return 1
  for job in $(jobs -pr); do
    [[ "$job" == "$1" ]] && return 0
  done
  return 1
}

# A child of this shell: KILL only while it is a running job, then always wait.
reap() {
  local pid=$1
  [[ -n "$pid" ]] || return 0
  if running "$pid"; then kill -KILL "$pid" 2>/dev/null || true; fi
  wait "$pid" 2>/dev/null || true
}

# The pid daemon.json names, for the update step's assertion only (nothing
# else of the file is printed). Cleanup never signals a pid it printed.
manifest_pid() {
  python3 -I -c 'import json,sys; print(int(json.load(open(sys.argv[1]))["pid"]))' "$manifest" 2>/dev/null || true
}

# Linux, after a background start was attempted: a leftover serve is not this
# shell's child, so it is signalled only through a pidfd whose process
# matches daemon.json and the scratch instance_owner.json (pid, boot id,
# process start; owner_record.ex, process_identity.ex). Never a numeric kill;
# on anything unsupported, missing, malformed or different it signals nothing.
# Neither file is printed.
stop_owned() {
  [[ -f "$manifest" ]] || return 0
  python3 -I - "$manifest" "$scratch/home/$data_rel/instance_owner.json" <<'PY'
import json, os, select, signal, sys


def load(path):
    with open(path, "rb") as handle:
        raw = handle.read(65537)
    if len(raw) > 65536:
        raise ValueError("too large")
    document = json.loads(raw)
    if not isinstance(document, dict):
        raise ValueError("not an object")
    return document


def skip(why):
    sys.stderr.write("serve_smoke: not signalled (%s)\n" % why)
    return 0


def ended(fd, seconds):
    ready, _, _ = select.select([fd], [], [], seconds)
    return bool(ready)


def main():
    if not hasattr(os, "pidfd_open") or not hasattr(signal, "pidfd_send_signal"):
        return skip("no pidfd on this platform")
    try:
        manifest, owner = load(sys.argv[1]), load(sys.argv[2])
    except (OSError, ValueError):
        return skip("daemon.json or instance_owner.json is missing or malformed")
    pid = manifest.get("pid")
    if type(pid) is not int or pid <= 1 or type(owner.get("pid")) is not int or owner["pid"] != pid:
        return skip("daemon.json and instance_owner.json do not name one pid above 1")
    try:
        fd = os.pidfd_open(pid)
    except OSError:
        return skip("no such process")
    try:
        try:
            with open("/proc/sys/kernel/random/boot_id") as handle:
                boot_id = handle.read().strip()
            with open("/proc/%d/stat" % pid) as handle:
                stat = handle.read()
            start = "linux-proc-start:" + stat.rsplit(")", 1)[1].split()[19]
        except (OSError, IndexError):
            return skip("the process identity could not be read")
        if owner.get("boot_id") != boot_id or owner.get("process_start_id") != start:
            return skip("the process is not this smoke's serve")
        signal.pidfd_send_signal(fd, signal.SIGTERM)
        if ended(fd, 30):
            return 0
        signal.pidfd_send_signal(fd, signal.SIGKILL)
        if ended(fd, 10):
            return 0
        sys.stderr.write("serve_smoke: pid %d outlived the smoke\n" % pid)
        return 1
    except ProcessLookupError:
        return 0
    finally:
        os.close(fd)


sys.exit(main())
PY
}

manifest_or_gone() { [[ -s "$manifest" ]] || gone "$serve_pid"; }

# TERM, so the proxy kills and reaps its bridges; KILL only after 30 s.
stop_proxy() {
  local code=0
  [[ -n "$proxy_pid" ]] || return 0
  if running "$proxy_pid"; then kill -TERM "$proxy_pid" 2>/dev/null || true; fi
  await 30 gone "$proxy_pid" || {
    if running "$proxy_pid"; then kill -KILL "$proxy_pid" 2>/dev/null || true; fi
    code=1
  }
  wait "$proxy_pid" 2>/dev/null || code=$?
  proxy_pid=""
  return "$code"
}

cleanup() {
  stop_proxy || true
  if [[ "${bg_attempted:-0}" == 1 ]]; then stop_owned || true; fi
  reap "$serve_pid"
  reap "$model_pid"
  rm -rf -- "$scratch"
}

fail() {
  local log
  echo "serve_smoke: $1" >&2
  # The proxy's stop settles every bridge's timing line before proxy.out is shown.
  stop_proxy || true
  for log in "$scratch"/*.out "$scratch"/*.err "$scratch"/*.json \
    "$scratch/home/$state_rel/serve.log" "$scratch/home/$state_rel/serve.out" \
    "$scratch/home/$state_rel/cli.log" "$scratch/home2/$state_rel/cli.log"; do
    [[ -f "$log" ]] && { echo "--- $log" >&2; tail -n 40 "$log" >&2; }
  done
  exit 1
}

check_turn() {
  python3 -I -c 'import json,sys; s=json.loads(open(sys.argv[1]).read().strip().splitlines()[-1]); assert s["state"]=="done" and "smoke-ok" in s["text"], s["state"]' "$1"
}

smoke() {
  set -euo pipefail
  rel="$(cd -- "${1:?usage: serve_smoke.sh RELEASE_DIR}" && pwd)"
  here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
  case "$(uname -s)" in
    Darwin)
      base=/private/tmp
      runtime_rel="Library/Caches/swarm-code"
      state_rel="Library/Logs/SwarmCode"
      data_rel="Library/Application Support/SwarmCode"
      ;;
    *)
      base=/tmp
      runtime_rel=".local/state/swarm-code/run"
      state_rel=".local/state/swarm-code"
      data_rel=".local/share/swarm-code"
      ;;
  esac
  scratch="$(mktemp -d "$base/ncode-smoke.XXXXXX")"
  chmod 0700 "$scratch"
  serve_pid=""
  model_pid=""
  proxy_pid=""
  bg_attempted=0
  export HOME="$scratch/home"
  home2="$scratch/home2"
  manifest="$HOME/$runtime_rel/daemon.json"
  trap cleanup EXIT
  mkdir -p "$HOME/project" "$home2/project"

  python3 -I "$here/fake_model_server.py" "$scratch/port" &
  model_pid=$!
  await 25 test -s "$scratch/port" || fail "the fake model did not start"
  port="$(cat "$scratch/port")"
  # Only `ncode serve --foreground` gets the fake provider: a client that fell
  # back to its own storage then fails with no provider instead of answering
  # smoke-ok.
  provider_env=(NCODE_MODEL=smoke "NCODE_BASE_URL=http://127.0.0.1:${port}/v1" NCODE_API_KEY=)

  (cd "$HOME/project" && exec env "${provider_env[@]}" "$rel/bin/ncode" serve --foreground \
    </dev/null >"$scratch/serve.out" 2>&1) &
  serve_pid=$!
  await 120 manifest_or_gone || fail "no daemon.json after 120 s"
  [[ -s "$manifest" ]] || fail "the serve ended before it wrote daemon.json"

  (cd "$HOME/project" && bounded 180 "$rel/bin/ncode" -p "say the smoke word" --json \
    </dev/null >"$scratch/turn1.json" 2>"$scratch/turn1.err") || fail "the attached -p turn failed"
  check_turn "$scratch/turn1.json" || fail "the attached -p turn did not answer smoke-ok"
  echo "attached -p ok"

  # A second client, in another HOME, whose serve socket is the proxy: each of
  # its connections is one `ncode bridge` to the real serve (89b's remote path).
  dir2="$home2/$runtime_rel"
  python3 -I "$here/bridge_proxy.py" "$dir2/daemon.sock" "$rel/bin/ncode" 300 \
    >"$scratch/proxy.out" 2>&1 &
  proxy_pid=$!
  await 25 test -S "$dir2/daemon.sock" || fail "the bridge proxy did not listen"
  cp -- "$manifest" "$dir2/daemon.json"
  chmod 0600 "$dir2/daemon.json"
  (cd "$home2/project" && unset NCODE_MODEL NCODE_BASE_URL NCODE_API_KEY && export HOME="$home2" &&
    bounded 180 "$rel/bin/ncode" -p "say the smoke word" --json \
    </dev/null >"$scratch/turn2.json" 2>"$scratch/turn2.err") || fail "the -p turn through ncode bridge failed"
  check_turn "$scratch/turn2.json" || fail "the -p turn through ncode bridge did not answer smoke-ok"
  [[ ! -e "$home2/$data_rel/swarm_code.db" ]] ||
    fail "the second HOME opened its own database instead of going through ncode bridge"
  # R3-17.20 (4): another body version beside a listening socket is never
  # greeted. With only body_version changed in the second HOME's copy (the
  # file rewritten in place, so its mode 0600 stays), -p --json exits 3 with
  # reason serve_version_mismatch. The proxy still listens here; this check
  # stays out of the forwarded-bridges minimum.
  python3 -I -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); assert d["body_version"] != 2; d["body_version"]=2; open(p,"w").write(json.dumps(d))' \
    "$dir2/daemon.json" || fail "could not rewrite body_version in the second HOME's daemon.json"
  code=0
  (cd "$home2/project" && unset NCODE_MODEL NCODE_BASE_URL NCODE_API_KEY && export HOME="$home2" &&
    bounded 120 "$rel/bin/ncode" -p hi --json </dev/null >"$scratch/mismatch.json" 2>"$scratch/mismatch.err") || code=$?
  [[ "$code" -eq 3 ]] || fail "-p against another body version ended with $code, not 3"
  grep -qF '"reason":"serve_version_mismatch"' "$scratch/mismatch.json" ||
    fail "-p against another body version did not give reason serve_version_mismatch"
  cp -- "$manifest" "$dir2/daemon.json"
  chmod 0600 "$dir2/daemon.json"
  echo "serve_version_mismatch ok"
  stop_proxy || fail "the bridge proxy did not stop cleanly"
  # One marker per bridge that carried bytes both ways (a minimum: pending
  # checks open more connections).
  forwarded="$(grep -cE '^bridge [0-9]+ forwarded both ways$' "$scratch/proxy.out" || true)"
  [[ "$forwarded" -ge 3 ]] ||
    fail "only $forwarded bridges carried bytes both ways for the second client; its probe, its lobby and its session need 3 or more"
  echo "attached -p through ncode bridge ok"
  grep -E '^bridge [0-9]+ (replied|closed|failed) ' "$scratch/proxy.out" | sed 's/^/  /' || true

  # r3-rulings R3-12-Q4: one packaged bridge per signal.
  for sig in TERM HUP; do
    bounded 120 python3 -I "$here/bridge_signal.py" "$rel/bin/ncode" "$manifest" "$sig" \
      >>"$scratch/bridge_signal.out" 2>&1 || fail "ncode bridge did not end as SIG$sig asks"
  done
  echo "ncode bridge SIGTERM 143 and SIGHUP 129 ok"

  bounded 60 "$rel/bin/ncode" serve status >"$scratch/status.out" 2>&1 || fail "serve status failed"
  grep -q "ncode serve: running" "$scratch/status.out" || fail "serve status did not say running"
  echo "serve status ok"

  # r3-contracts §1 (Q19): ncode update refuses while a serve runs. The
  # installer URL is a closed local port, so a wrong pass installs nothing.
  code=0
  (cd "$HOME/project" && export NCODE_INSTALL_URL="http://127.0.0.1:9/ncode-smoke-install.sh" &&
    bounded 120 "$rel/bin/ncode" update --yes </dev/null >"$scratch/update.out" 2>&1) || code=$?
  [[ "$code" -eq 3 ]] || fail "ncode update --yes ended with $code while the serve runs, not 3"
  pid="$(manifest_pid)"
  grep -qF "ncode serve is running (pid $pid)." "$scratch/update.out" ||
    fail "ncode update did not name the running serve"
  grep -qF "Run ncode serve stop, then ncode update, then start ncode serve again." "$scratch/update.out" ||
    fail "ncode update did not say what to do"
  echo "ncode update refused while serve runs ok"

  # R3-17.20 (1): serve logs shows the serve's own log, its startup line included.
  bounded 60 "$rel/bin/ncode" serve logs --lines 5000 >"$scratch/logs.out" 2>&1 || fail "serve logs failed"
  grep -qF 'ncode serve started (pid ' "$scratch/logs.out" || fail "serve.log has no startup line"
  echo "serve logs ok"

  # R3-17.20 (2): --plain cannot attach to the running serve.
  code=0
  (cd "$HOME/project" && bounded 60 "$rel/bin/ncode" --plain </dev/null >"$scratch/plain.out" 2>&1) || code=$?
  [[ "$code" -eq 2 ]] || fail "ncode --plain ended with $code while the serve runs, not 2"
  grep -qF "ncode: --plain cannot attach to the ncode serve running on this machine." "$scratch/plain.out" ||
    fail "ncode --plain did not refuse with its sentence"
  echo "--plain refused while serve runs ok"

  # R3-17.20 (3): an attached -p cannot change the serve's model.
  code=0
  (cd "$HOME/project" && bounded 60 "$rel/bin/ncode" -p hi --model other --json </dev/null \
    >"$scratch/model.out" 2>&1) || code=$?
  [[ "$code" -eq 2 ]] || fail "-p --model ended with $code while the serve runs, not 2"
  grep -qF '"reason":"usage"' "$scratch/model.out" || fail "-p --model did not give reason usage"
  grep -qF -- "--model cannot change the model of the ncode serve running on this machine." "$scratch/model.out" ||
    fail "-p --model did not refuse with its sentence"
  echo "attached --model refused ok"

  # R3-17.20 (5): on macOS, ServeControl's Linux-only words. The serve runs, so
  # even a wrong pass stops at its probe before any unit or crontab.
  if [[ "$(uname -s)" == Darwin ]]; then
    # Copied from apps/swarm_code_cli/lib/swarm_code_cli/release/serve_control.ex (linux/1), never retyped.
    install_words="ncode serve install sets up Linux hosts; on a Mac run ncode serve in a terminal (it stays in the foreground)."
    code=0
    (cd "$HOME/project" && bounded 60 "$rel/bin/ncode" serve install </dev/null >"$scratch/install.out" 2>&1) || code=$?
    [[ "$code" -eq 1 ]] || fail "ncode serve install ended with $code on macOS, not 1"
    grep -qF -- "$install_words" "$scratch/install.out" || fail "ncode serve install did not refuse with its macOS sentence"
    echo "serve install refused on macOS ok"
  fi

  { running "$serve_pid" && kill -TERM "$serve_pid" 2>/dev/null; } || fail "the serve had ended before SIGTERM"
  await 150 gone "$serve_pid" || fail "the serve did not end within 150 s of SIGTERM"
  code=0
  wait "$serve_pid" || code=$?
  serve_pid=""
  [[ "$code" -eq 143 ]] || fail "serve ended with $code, not 143"
  [[ ! -e "$manifest" ]] || fail "daemon.json is still there"
  echo "serve TERM ok"

  if [[ "$(uname -s)" == Linux ]]; then
    # `ncode serve` on Linux starts it in the background (setsid nohup). It
    # opens no session, so it gets no provider.
    bg_attempted=1
    (cd "$HOME/project" && bounded 120 "$rel/bin/ncode" serve \
      </dev/null >"$scratch/bg.out" 2>&1) || fail "the background start failed"
    grep -q "ncode serve is running" "$scratch/bg.out" || fail "the background start did not say running"
    bounded 60 "$rel/bin/ncode" serve status >"$scratch/bgstatus.out" 2>&1 || fail "serve status (background) failed"
    grep -q "ncode serve: running" "$scratch/bgstatus.out" || fail "serve status (background) did not say running"
    bounded 150 "$rel/bin/ncode" serve stop >"$scratch/bgstop.out" 2>&1 || fail "serve stop failed"
    grep -q "ncode serve stopped." "$scratch/bgstop.out" || fail "serve stop did not say stopped"
    [[ ! -e "$manifest" ]] || fail "daemon.json is still there after serve stop"
    echo "background start, status and stop ok"
  fi
  echo "serve smoke ok"
}

# Run directly: always re-run under `env -i`, then call smoke. Sourced (by
# that re-run or by a check), the file only defines its functions.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  case "$(uname -s)" in Darwin) lang=en_US.UTF-8 ;; *) lang=C.UTF-8 ;; esac
  self="$(cd -- "$(dirname -- "$0")" && pwd)/$(basename -- "$0")"
  exec env -i PATH="$PATH" LANG="$lang" TERM=dumb \
    bash -c 'file=$1; shift; source "$file"; smoke "$@"' serve-smoke "$self" "$@"
fi
