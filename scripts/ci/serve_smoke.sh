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
# RELEASE_DIR is a release tree: the build's, or (CI) the uploaded archive
# unpacked by unpack_release.sh.

# Whether job $1 of this shell has ended. bash reaps its finished background
# jobs itself, after which the number may be another process's, so this asks
# the job table (`running`), never the pid; `wait` still returns the job's
# status afterwards.
gone() { ! running "$1"; }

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

# Runs a command with a deadline (macOS has no coreutils timeout) through
# bounded.py: the command gets a process group of its own, which gets TERM at
# the deadline and KILL once the command has ended or 10 s later, while the
# command is still unreaped (so the group is still its own); 124 for a
# command that ran out of time, whatever it then exited with, else its own
# status. Nothing is signalled after the command was reaped.
bounded() {
  python3 -I "$(dirname -- "${BASH_SOURCE[0]}")/bounded.py" "$@"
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

# Linux: a serve started in the background is not this shell's child, and one
# still opening its storage has written neither daemon.json nor
# instance_owner.json (D25). settle_scratch.py ends every process of this
# smoke that still runs, each found through a pidfd whose process carries this
# scratch HOME or matches daemon.json and the scratch instance_owner.json
# (pid, boot id, process start; owner_record.ex, process_identity.ex), and
# waits until it has ended. Never a numeric kill; neither file is printed.
# Non-zero when something outlived the waits or could not be checked: cleanup
# then keeps the scratch folder and fails.
stop_owned() {
  python3 -I "$(dirname -- "${BASH_SOURCE[0]}")/settle_scratch.py" \
    "$scratch/home" "$manifest" "$scratch/home/$data_rel/instance_owner.json"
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

# The scratch folder goes only once nothing of this smoke can still use it:
# the proxy, then the children, then (Linux) every other process of this
# smoke. If that cannot be settled, the folder stays and the smoke fails.
cleanup() {
  stop_proxy || true
  reap "$serve_pid"
  reap "$model_pid"
  if [[ "${settle_needed:-0}" == 1 ]] && ! stop_owned; then
    echo "serve_smoke: kept $scratch, which a process of this smoke may still use" >&2
    exit 1
  fi
  rm -rf -- "$scratch"
}

# T17-F3: the number of distinct bridges in proxy.out ($1) numbered $2 to $3
# that forwarded bytes both ways.
forwarded_count() {
  local n count=0
  for n in $(sed -n -E 's/^bridge ([0-9]+) forwarded both ways$/\1/p' "$1" | sort -n -u); do
    if ((n >= $2 && n <= $3)); then count=$((count + 1)); fi
  done
  echo "$count"
}

# The number of the last connection the proxy accepted (proxy.out, $1), 0 for none.
last_bridge() {
  local n
  n="$(sed -n -E 's/^bridge ([0-9]+) (started|failed to start after [0-9]+ ms)$/\1/p' "$1" | sort -n | tail -n 1)"
  echo "${n:-0}"
}

three_forwarded() { [[ "$(forwarded_count "$scratch/proxy.out" 1 2147483647)" -ge 3 ]]; }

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
      # Every process the smoke starts on macOS is one of its children.
      settle_needed=0
      ;;
    *)
      base=/tmp
      runtime_rel=".local/state/swarm-code/run"
      state_rel=".local/state/swarm-code"
      data_rel=".local/share/swarm-code"
      # The background start's serve is not (stop_owned, D25).
      settle_needed=1
      ;;
  esac
  scratch="$(mktemp -d "$base/ncode-smoke.XXXXXX")"
  chmod 0700 "$scratch"
  serve_pid=""
  model_pid=""
  proxy_pid=""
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
  # The proxy outlives every wait it serves (T17-F8): the listen wait, turn 2,
  # the markers' wait and the version check, plus 180 s for bounded's KILL
  # graces and the copies. stop_proxy always ends it before that.
  dir2="$home2/$runtime_rel"
  listen_s=25 turn2_s=180 markers_s=10 mismatch_s=120
  proxy_s=$((listen_s + turn2_s + markers_s + mismatch_s + 180))
  python3 -I "$here/bridge_proxy.py" "$dir2/daemon.sock" "$rel/bin/ncode" "$proxy_s" \
    >"$scratch/proxy.out" 2>&1 &
  proxy_pid=$!
  await "$listen_s" test -S "$dir2/daemon.sock" || fail "the bridge proxy did not listen"
  cp -- "$manifest" "$dir2/daemon.json"
  chmod 0600 "$dir2/daemon.json"
  (cd "$home2/project" && unset NCODE_MODEL NCODE_BASE_URL NCODE_API_KEY && export HOME="$home2" &&
    bounded "$turn2_s" "$rel/bin/ncode" -p "say the smoke word" --json \
    </dev/null >"$scratch/turn2.json" 2>"$scratch/turn2.err") || fail "the -p turn through ncode bridge failed"
  check_turn "$scratch/turn2.json" || fail "the -p turn through ncode bridge did not answer smoke-ok"
  [[ ! -e "$home2/$data_rel/swarm_code.db" ]] ||
    fail "the second HOME opened its own database instead of going through ncode bridge"
  # One marker per bridge that carried bytes both ways. Turn 2's own bridges
  # (its probe, its lobby and its session; a minimum, pending checks open
  # more) are counted before the version check (T17-F3), and the last
  # connection accepted so far is noted, so that no bridge of the check can
  # make up a missing one.
  await "$markers_s" three_forwarded ||
    fail "only $(forwarded_count "$scratch/proxy.out" 1 2147483647) bridges carried bytes both ways for the second client; its probe, its lobby and its session need 3 or more"
  turn2_last="$(last_bridge "$scratch/proxy.out")"
  running "$proxy_pid" || fail "the bridge proxy ended before the version check"
  # R3-17.20 (4): another body version beside a listening socket is never
  # greeted. With only body_version changed in the second HOME's copy (the
  # file rewritten in place, so its mode 0600 stays), -p --json exits 3 with
  # reason serve_version_mismatch. The proxy still listens here; this check
  # stays out of the forwarded-bridges minimum, and once the proxy has stopped
  # no bridge it opened may have forwarded both ways.
  python3 -I -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); assert d["body_version"] != 2; d["body_version"]=2; open(p,"w").write(json.dumps(d))' \
    "$dir2/daemon.json" || fail "could not rewrite body_version in the second HOME's daemon.json"
  code=0
  (cd "$home2/project" && unset NCODE_MODEL NCODE_BASE_URL NCODE_API_KEY && export HOME="$home2" &&
    bounded "$mismatch_s" "$rel/bin/ncode" -p hi --json </dev/null >"$scratch/mismatch.json" 2>"$scratch/mismatch.err") || code=$?
  [[ "$code" -eq 3 ]] || fail "-p against another body version ended with $code, not 3"
  grep -qF '"reason":"serve_version_mismatch"' "$scratch/mismatch.json" ||
    fail "-p against another body version did not give reason serve_version_mismatch"
  cp -- "$manifest" "$dir2/daemon.json"
  chmod 0600 "$dir2/daemon.json"
  echo "serve_version_mismatch ok"
  stop_proxy || fail "the bridge proxy did not stop cleanly"
  forwarded="$(forwarded_count "$scratch/proxy.out" 1 "$turn2_last")"
  [[ "$forwarded" -ge 3 ]] ||
    fail "only $forwarded bridges carried bytes both ways for the second client; its probe, its lobby and its session need 3 or more"
  added="$(forwarded_count "$scratch/proxy.out" "$((turn2_last + 1))" 2147483647)"
  [[ "$added" -eq 0 ]] ||
    fail "$added bridges carried bytes both ways for the client of another body version, which must never greet"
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
    # opens no session, so it gets no provider. Its serve leaves bounded's
    # process group; if this step fails, cleanup's stop_owned settles it.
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
