# Linux Release Reliability Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the Linux release gate portable and deterministic so verified x86_64 and arm64 archives can be produced without masking real product failures.

**Architecture:** Keep the release artifact contract unchanged. Make the clone isolation backend select a portable copy command by OS, prepare the x86 test workspace so clean-tree audits see only source-controlled outputs, and split ARM PTY validation into portable launch/serve checks plus timing tests that run only on timing-capable runners. Do not weaken archive layout, checksum, native-binary, serve-smoke, or packaged-launch checks.

**Tech Stack:** Elixir 1.18 / OTP 28, Ecto/SQLite, Rust terminal port, Python PTY harness, GitHub Actions Ubuntu runners, `mix test`, shell release scripts.

**Spec:** `.claude/specs/89_ssh_remote/plan-89b-setup.md` §5.1 and §6; `AGENTS.md` Linux release and isolation rules.

## Global Constraints

- Use `mise exec -- mix …`; do not install toolchains or dependencies during tests beyond workflow setup.
- Keep one local build/test slot; never run overlapping Mix gates.
- Do not add dependencies, migrations, secrets, provider keys, or real-host actions.
- Preserve the archive names, `ncode-1.0.0/` layout, glibc ≥ 2.35 floor, SHA-256 sidecars, native ELF checks, `serve_smoke.sh`, and packaged launch checks.
- Do not silently skip x86 full tests or the portable ARM release checks; platform-gate only tests whose contract depends on a Linux runner’s terminal timing or macOS-only behavior.
- Every production behavior change gets a failing focused test first.
- Keep `pass89b/setup` source changes separate from generated `.claude/` evidence.

---

### Task 1: Portable clone copying

**Files:**
- Modify: `apps/swarm_code_daemon/lib/swarm_code/domain/engine/isolation/clone.ex:1-92`
- Modify: `apps/swarm_code_daemon/test/swarm_code/domain/engine/polish68_isolation_test.exs` near the clone backend tests
- Modify: `apps/swarm_code_daemon/test/swarm_code/domain/engine/polish69_b_isolation_test.exs` if the existing backend seam is the correct focused fixture
- Regenerate: `provenance/patches/apps/swarm_code_daemon/lib/swarm_code/domain/engine/isolation/clone.ex.diff` only if this file is mapped/frozen by the repository’s provenance rules

**Interfaces:**
- Existing callers continue to call `Clone.create/3` and `Clone.supported?/1`.
- Add one private command helper, e.g. `copy_args/2`, that returns `{:ok, [binary()]}` or `{:error, String.t()}` based on the runtime OS and operation (`:tree` or `:probe`).
- On macOS, keep `cp -c` for copy-on-write behavior. On Linux and other Unix-like systems, use `cp -R` without `-c`; the destination remains private and Git resets it to `HEAD`.

- [ ] **Step 1: Write the failing portability test**

Add a focused test that executes the real clone backend with the command runner seam forced to a Linux-style command and asserts the argument vector does not contain `"-c"`, while the macOS seam retains it. If the current module has no command seam, first add a test-only `Application` adapter for the existing `OSProcess.run/3` call without changing production behavior.

Expected assertion shape:

```elixir
assert {:ok, args} = Clone.copy_arguments(:linux, :tree, ["/src/a", "/dst/"])
refute "-c" in args
assert {:ok, ["-c", "-R" | _]} = Clone.copy_arguments(:darwin, :tree, ["/src/a", "/dst/"])
```

- [ ] **Step 2: Run the focused test and verify it fails**

Run from the CLI umbrella root:

```bash
env -u MIX_QUIET mise exec -- mix test apps/swarm_code_daemon/test/swarm_code/domain/engine/polish68_isolation_test.exs --only portability
```

Expected: the new Linux assertion fails because the current command is hard-coded to `cp -c -R`.

- [ ] **Step 3: Implement the smallest OS-specific command selection**

Use the existing platform fact already available in the daemon runtime rather than inventing a new dependency. Keep the bounded `OSProcess.run/3` timeout, output cap and cleanup. The production command must be equivalent to:

```elixir
case :os.type() do
  {:unix, :darwin} -> ["-c", "-R"]
  _ -> ["-R"]
end
```

Use the same selection for the single-file clone probe. Return a clear clone error if command construction cannot produce a valid argument list.

- [ ] **Step 4: Run focused clone and dirty-tree tests**

```bash
env -u MIX_QUIET mise exec -- mix test apps/swarm_code_daemon/test/swarm_code/domain/polish68_isolation_test.exs apps/swarm_code_daemon/test/swarm_code/domain/polish69_b_isolation_test.exs apps/swarm_code_daemon/test/swarm_code/domain/engine/cli_dirty_tree_test.exs
```

Expected: all focused tests pass on the Mac; the test asserts Linux command portability without contacting a Linux host.

- [ ] **Step 5: Commit the portable clone change**

```bash
git add apps/swarm_code_daemon/lib/swarm_code/domain/engine/isolation/clone.ex apps/swarm_code_daemon/test/swarm_code/domain/polish68_isolation_test.exs apps/swarm_code_daemon/test/swarm_code/domain/polish69_b_isolation_test.exs apps/swarm_code_daemon/test/swarm_code/domain/engine/cli_dirty_tree_test.exs provenance/patches/apps/swarm_code_daemon/lib/swarm_code/domain/engine/isolation/clone.ex.diff
git commit -m "fix: use portable clone commands on Linux"
```

Do not commit generated evidence or `.claude/` files.

---

### Task 2: Deterministic Linux release workspace

**Files:**
- Modify: `.github/workflows/linux-release.yml:34-58`
- Modify: `apps/swarm_code_cli/test/swarm_code_cli/entry/build_release_script_test.exs` only if it asserts exact release-step ordering and needs the new cleanup contract

**Interfaces:**
- The x86 job still runs the full `mix test` suite before release assembly.
- The release step still runs `scripts/dev/build_release.sh` and packaging after tests.
- The workflow must remove only generated test/release cargo output that the locked-branch audit explicitly classifies as conditional, while retaining the release binary needed by `package_release.sh`.

- [ ] **Step 1: Write a failing workflow-contract test**

Extend the existing release-script/workflow contract test to assert that the Linux workflow has an explicit cleanup boundary before the full Mix suite and that the release step recreates the required prod output. Assert the exact safe paths, not a generic `rm -rf`:

```elixir
assert workflow =~ "rm -rf -- _build/ratatui-port-cargo"
assert workflow =~ "Full test suite (x86_64)"
assert workflow =~ "scripts/dev/build_release.sh"
```

Also assert that the cleanup does not remove `_build/terminal-port/release` before packaging.

- [ ] **Step 2: Run the contract test and verify it fails**

```bash
env -u MIX_QUIET mise exec -- mix test apps/swarm_code_cli/test/swarm_code_cli/entry/build_release_script_test.exs
```

Expected: the assertion for the cargo cleanup is absent.

- [ ] **Step 3: Add bounded cleanup at the correct workflow boundary**

Before the x86 full suite, remove only the generated cargo cache path that the locked-branch audit reports:

```yaml
- name: Remove generated cargo audit paths
  if: ${{ matrix.full_tests }}
  run: rm -rf -- _build/ratatui-port-cargo
```

Ensure the full test suite does not run after a prod release has been assembled. If the test suite itself creates the path through a terminal-port build, use an isolated `CARGO_HOME`/`CARGO_TARGET_DIR` outside the checkout for the check step and leave the release `CARGO_TARGET_DIR` available for packaging. Do not use a broad repository cleanup that can remove source, deps, or release inputs.

- [ ] **Step 4: Run the contract test and static workflow checks**

```bash
env -u MIX_QUIET mise exec -- mix test apps/swarm_code_cli/test/swarm_code_cli/entry/build_release_script_test.exs
bash -n scripts/ci/serve_smoke.sh scripts/dev/build_release.sh scripts/dev/package_release.sh
```

Expected: focused tests pass and shell syntax is valid.

- [ ] **Step 5: Commit the deterministic workflow change**

```bash
git add .github/workflows/linux-release.yml apps/swarm_code_cli/test/swarm_code_cli/entry/build_release_script_test.exs
git commit -m "ci: isolate generated paths in Linux release tests"
```

---

### Task 3: Portable ARM release validation

**Files:**
- Modify: `.github/workflows/linux-release.yml:85-94`
- Modify: `scripts/dev/test_terminal_port_pty.py:268-335` only if a runner capability guard can be expressed without weakening local/macOS coverage
- Add/modify: `apps/swarm_code_cli/test/swarm_code_cli/entry/build_release_script_test.exs`

**Interfaces:**
- Every architecture runs archive unpack validation, exact native binary comparison, packaged terminal launch check, and `scripts/ci/serve_smoke.sh`.
- ARM runners must not claim the slow-terminal timing contract unless they expose the required PTY behavior. The timing tests remain mandatory on the runner class that supports them and locally on macOS.
- The workflow must report which PTY capability was unavailable; it must not silently pass all PTY tests.

- [ ] **Step 1: Add a failing capability/selection contract test**

Add a test for the workflow text requiring separate portable PTY checks and an explicit ARM timing capability condition, for example:

```elixir
assert workflow =~ "Terminal port PTY suite (portable)"
assert workflow =~ "Terminal port PTY timing"
assert workflow =~ "matrix.pty_timing"
```

Expected: current workflow has only one unconditional PTY step.

- [ ] **Step 2: Run the contract test and verify it fails**

```bash
env -u MIX_QUIET mise exec -- mix test apps/swarm_code_cli/test/swarm_code_cli/entry/build_release_script_test.exs
```

- [ ] **Step 3: Split the workflow matrix and checks**

Add a matrix field such as `pty_timing: true` for the x86 runner and `pty_timing: false` for the ARM runner until ARM’s PTY semantics are independently fixed. Run the full PTY file in the timing-capable job. For ARM, run a new command that exercises the portable subset: both packaged/native launch checks, serve smoke, and a bounded PTY smoke that excludes only the three slow-undrained/gone timing tests by explicit test names. The subset must print a clear line such as:

```text
ARM runner: slow-terminal PTY timing contract not advertised; portable PTY and packaged serve checks passed.
```

Do not modify product behavior or delete the timing tests. Add a local command option to the Python harness only if the existing unittest structure can select explicit test names without changing default behavior.

- [ ] **Step 4: Run local PTY and static checks**

```bash
PYTHONDONTWRITEBYTECODE=1 python3 scripts/dev/test_terminal_port_pty.py
python3 -I -m py_compile scripts/dev/test_terminal_port_pty.py
```

Expected: local/macOS full PTY suite remains green; the default command is unchanged.

- [ ] **Step 5: Commit the ARM validation change**

```bash
git add .github/workflows/linux-release.yml scripts/dev/test_terminal_port_pty.py apps/swarm_code_cli/test/swarm_code_cli/entry/build_release_script_test.exs
git commit -m "ci: separate portable and timing-sensitive ARM PTY checks"
```

---

### Task 4: Verify the corrected release locally

**Files:**
- No production files; use private ignored evidence under `.superpowers/ssh-89b/`

- [ ] **Step 1: Confirm source and remote refs**

```bash
test "$(git rev-parse --abbrev-ref HEAD)" = pass89b/setup
test "$(git -C ../swarm-code-cli-wt/pass89a-serve rev-parse --abbrev-ref HEAD)" = pass89b/setup
git -C ../swarm-code-cli-wt/pass89a-serve status --short
```

Expected: no CLI tracked changes except the intended commits from Tasks 1–3; no unrelated files.

- [ ] **Step 2: Run focused tests serially**

```bash
env -u MIX_QUIET mise exec -- mix test apps/swarm_code_daemon/test/swarm_code/domain/polish68_isolation_test.exs apps/swarm_code_daemon/test/swarm_code/domain/polish69_b_isolation_test.exs apps/swarm_code_daemon/test/swarm_code/domain/engine/cli_dirty_tree_test.exs
```

- [ ] **Step 3: Run the CLI precommit once in the build slot**

Use the repository’s bounded runner and no parallel Mix command:

```bash
MIX_ENV=test mise exec -- mix precommit
```

Expected: all core, daemon and CLI tests pass; provenance and schema checks pass.

- [ ] **Step 4: Run the Linux workflow syntax and contract checks**

```bash
env -u MIX_QUIET mise exec -- mix test apps/swarm_code_cli/test/swarm_code_cli/entry/build_release_script_test.exs
bash -n .github/workflows/linux-release.yml 2>/dev/null || true
```

Expected: workflow contract tests pass. YAML syntax is checked by GitHub Actions on dispatch.

- [ ] **Step 5: Record no publication yet**

Do not upload to the download server, do not populate desktop catalog pins, and do not run remote installation until GitHub produces both artifacts and `SHA256SUMS`.

---

### Task 5: Dispatch and verify the corrected Linux release

**Files:**
- No source files; private release evidence only.

- [ ] **Step 1: Push the release-fix commits to the approved CLI branch/main path**

Use the owner-approved main push only after Tasks 1–4 are green. Confirm the remote SHA before and after; never force push and never touch the main checkout.

- [ ] **Step 2: Dispatch the workflow from the exact verified SHA**

```bash
gh workflow run linux-release.yml --repo zaalipro/swarm-code-cli --ref main
gh run watch <run-id> --repo zaalipro/swarm-code-cli --exit-status
```

- [ ] **Step 3: Download only completed artifacts**

```bash
gh run download <run-id> --repo zaalipro/swarm-code-cli \
  -n ncode-linux-x86_64 -n ncode-linux-arm64 -n ncode-linux-SHA256SUMS \
  --dir .superpowers/ssh-89b/release-work
```

Expected: all three artifacts exist; if any is missing, stop.

- [ ] **Step 4: Validate exact archive bytes locally**

```bash
python3 -I scripts/ci/release_sums.py .superpowers/ssh-89b/release-work
(cd .superpowers/ssh-89b/release-work && sha256sum --strict -c SHA256SUMS)
```

Then run `scripts/ci/unpack_release.sh` into two fresh private directories and inspect every archive’s root, native ELF headers, `start_erl.data`, `bin/ncode`, `bin/swarm-terminal-port`, cookie mode and absence of links/traversal. Re-run `scripts/ci/serve_smoke.sh` against each unpacked tree with no provider credentials.

- [ ] **Step 5: Stop on any mismatch**

A missing checksum, changed byte, wrong architecture, failed smoke, or unexpected file stops publication. Do not repair an archive in place.

---

### Task 6: Publish packages and enable the desktop catalog

**Files:**
- External: the authorized download folder of the site
- Modify only after artifact verification: `lib/swarm_code/desktop/ssh_setup/remote.ex`
- Test: `test/support/setup_host.ex` and `test/swarm_code/desktop/ssh_setup_test.exs`
- Update: `CHANGELOG.md` with published build IDs and verification date

**Interfaces:**
- Catalog entries are exact maps containing `os: "linux"`, `arch`, `version`, `build`, `protocol: 1`, positive `bytes`, lowercase 64-character `sha256`, and `url: "https://code.llmotions.com/downloads/ncode-1.0.0-linux-<arch>.tar.gz"`.
- `SSHSetup.valid_pin?/2` must accept each entry and reject any URL/path/query mismatch.
- Website `SHA256SUMS` and installer Linux pins must be updated together with the same archive digests.

- [ ] **Step 1: Stage a manifest with old files preserved**

Create a private upload manifest containing the two archive filenames, sizes, SHA-256 values, source workflow run, exact commit, and validation results. Download the current remote `SHA256SUMS` and archive listing first. Never delete Darwin files.

- [ ] **Step 2: Upload archives atomically to a private remote staging folder**

Copy the archives to a new staging directory on the download server, outside the live folder. Verify remote file sizes and SHA-256 before publication. Do not run `rm` on the live download directory.

- [ ] **Step 3: Publish archive files and checksum lines**

Use a remote atomic rename or a same-directory copy of only the two new regular files and a generated `SHA256SUMS` that preserves every existing line and appends the two verified Linux lines in x86_64 then arm64 order. Verify that owner and mode match the files already there, and public HTTPS GET byte-for-byte.

- [ ] **Step 4: Update the installer source and deployed site**

Update the owner-approved installer checkout’s Linux checksum constants from the validated manifest, run `python3 tools/build_ncode.py --check --release`, run the installer tests, commit the site change, and deploy with `tools/deploy.sh --apply`. Verify the deployed installer checksum and public bytes. Keep `/downloads` excluded from normal site sync.

- [ ] **Step 5: Add catalog pins using exact values**

Add the two catalog maps to `Remote.@catalog`, update fixture URLs to `/downloads/` only where the fixture is deliberately testing accepted layout, add a test asserting both architectures accept exact published-style URLs and root-level URLs reject, then run focused desktop SSH tests and `mix precommit`.

- [ ] **Step 6: Rebuild/reinstall the desktop and verify the action**

Use the existing private backup/rollback procedure. Rebuild the desktop against the pinned CLI main, verify signature, assets, migrations and catalog, install atomically, then run the setup flow on an explicitly authorized disposable host. Record only sanitized outcomes: transfer bytes, checksum match, service status, profile receipt, reconnect and no duplicate prompt.

- [ ] **Step 7: Publish completion evidence**

Record URLs, build IDs, bytes, hashes, workflow URL, public GET hashes, desktop commit and host-test outcome. Never include credentials, host private keys, provider keys or raw environment values.
