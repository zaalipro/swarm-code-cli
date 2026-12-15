#!/usr/bin/env bash
# Builds the release from this checkout and installs it as the `ncode` command
# (the contributor path; users install with the one-line installer from
# code.llmotions.com).
#
#   scripts/install.sh              -> ~/.local/share/ncode and ~/.local/bin/ncode
#   NCODE_PREFIX=/opt/x scripts/install.sh   (SWARMCODE_PREFIX is still read)
#
# Re-running replaces the previous install. Nothing outside the prefix is
# touched, and the user's conversations live in the canonical database, not
# under the prefix, so a reinstall never loses them. `swarmcode`, the old
# name, stays as a command that runs ncode.
set -euo pipefail

# pass 89a: the checkout is resolved with CDPATH cleared and an x after pwd's
# newline, as in scripts/dev/build_release.sh, so a relative call under an
# exported CDPATH, or a checkout whose name ends in a newline, builds and
# installs this checkout's release and never its sibling's.
here="$(dirname -- "${BASH_SOURCE[0]}" && printf x)"
here=${here%$'\n'x}
root="$(CDPATH= cd -P -- "$here/.." && pwd -P && printf x)"
root=${root%$'\n'x}
prefix="${NCODE_PREFIX:-${SWARMCODE_PREFIX:-$HOME/.local}}"
share="$prefix/share/ncode"
bin="$prefix/bin"

# build_release.sh honours an exported MIX_ENV and writes _build/$MIX_ENV/rel;
# this installs the prod release, so it builds that one.
MIX_ENV=prod "$root/scripts/dev/build_release.sh"

release="$root/_build/prod/rel/swarm_code_cli"
[[ -x "$release/bin/ncode" ]] || { echo "install: the release has no bin/ncode" >&2; exit 1; }

rm -rf -- "$share"
mkdir -p -- "$share" "$bin"
cp -R -- "$release/." "$share/"
chmod 0600 "$share/releases/COOKIE"

cat > "$bin/ncode" <<SHIM
#!/bin/sh
exec "$share/bin/ncode" "\$@"
SHIM
chmod 0755 "$bin/ncode"

# The old command name keeps working: it runs the release's deprecated alias.
cat > "$bin/swarmcode" <<SHIM
#!/bin/sh
exec "$share/bin/swarmcode" "\$@"
SHIM
chmod 0755 "$bin/swarmcode"

echo "Installed ncode: $bin/ncode -> $share"
if [[ -d "$prefix/share/swarmcode" ]]; then
  echo "The previous install is still in $prefix/share/swarmcode; nothing uses it now, so you can remove it."
fi
case ":$PATH:" in
  *":$bin:"*) echo "Run: ncode [DIR]" ;;
  *) echo "Add $bin to your PATH, then run: ncode [DIR]" ;;
esac
