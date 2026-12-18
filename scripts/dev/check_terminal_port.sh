#!/usr/bin/env bash
set -euo pipefail

# pass 89a: the checkout is resolved with CDPATH cleared (cd prints a folder
# it found through CDPATH, which would join the path) and an x after pwd's
# newline ($(...) drops every final newline, so a name ending in one would
# become its sibling), as in build_release.sh, which runs this script.
here="$(dirname -- "${BASH_SOURCE[0]}" && printf x)"
here=${here%$'\n'x}
terminal_port_root="$(CDPATH= cd -P -- "$here/../.." && pwd -P && printf x)"
terminal_port_root=${terminal_port_root%$'\n'x}
cd -- "$terminal_port_root"
export RUSTUP_AUTO_INSTALL=0
terminal_port_cargo="$(mise which cargo)"
export RUSTUP_TOOLCHAIN="$(awk '$1 == "rust" { print $2 }' .tool-versions)"
export CARGO_TARGET_DIR="$terminal_port_root/_build/terminal-port"
# Rustup's proxy links must stay out of the checkout inspected by the release audit.
if [[ ${GITHUB_ACTIONS:-} == true ]]; then
  export CARGO_HOME="${RUNNER_TEMP:?missing runner temp directory}/ratatui-port-cargo"
else
  export CARGO_HOME="$terminal_port_root/_build/ratatui-port-cargo"
fi

# Prefer the repository-local compiler when one was installed for this checkout.
# Otherwise mise/rustup selects the user's pinned compiler. Never install here.
if [[ -d "$terminal_port_root/_build/ratatui-port-toolchain/toolchains" ]]; then
  export RUSTUP_HOME="$terminal_port_root/_build/ratatui-port-toolchain"
fi

"$terminal_port_cargo" fmt --manifest-path native/terminal_port/Cargo.toml --check
"$terminal_port_cargo" test --manifest-path native/terminal_port/Cargo.toml --locked
# pass 89a: releases ship the optimised port on every platform.
"$terminal_port_cargo" build --manifest-path native/terminal_port/Cargo.toml --release --locked
python3 scripts/dev/verify_terminal_port_licenses.py
