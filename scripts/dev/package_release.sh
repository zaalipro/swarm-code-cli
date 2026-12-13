#!/usr/bin/env bash
# pass 89a: packs the release that build_release.sh assembled as
# OUT_DIR/ncode-<version>-<os>-<arch>.tar.gz (top folder ncode-<version>/,
# the layout code/install.sh expects: bin/ncode, releases/COOKIE) and writes
# its SHA-256 line (the SHA256SUMS format) beside it. Publishing stays the
# owner's step.
#
# Usage: package_release.sh [RELEASE_DIR [OUT_DIR]]
# Exit 0 packed, 1 refused or failed, 2 usage.
set -euo pipefail

if [[ $# -gt 2 ]]; then
  echo "usage: package_release.sh [RELEASE_DIR [OUT_DIR]]" >&2
  exit 2
fi
# Any other failing command (cd, mktemp, cp, mv, a checksum tool) ends the
# run with 1, never with the tool's own status (GNU tar's fatal status is 2).
trap 'echo "package_release: a step failed (package_release.sh line $LINENO)" >&2; exit 1' ERR

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
rel="${1:-$root/_build/${MIX_ENV:-prod}/rel/swarm_code_cli}"
out="${2:-$root/_build/package}"

if [[ ! -d $rel ]]; then
  echo "package_release: no release at $rel (run scripts/dev/build_release.sh first)" >&2
  exit 1
fi
rel="$(CDPATH= cd -P -- "$rel" && pwd -P)"
# What the launcher needs, as real files (build_release.sh makes them): cp -R
# copies a link as a link and chmod follows one. The release is checked here,
# and its staged copy again before chmod.
check_tree() {
  local tree="$1" path
  for path in bin releases; do
    if [[ -L $tree/$path || ! -d $tree/$path ]]; then
      echo "package_release: $tree/$path is not a folder" >&2
      exit 1
    fi
  done
  for path in bin/ncode bin/swarm_code_cli bin/swarm-terminal-port; do
    if [[ -L $tree/$path || ! -f $tree/$path || ! -x $tree/$path ]]; then
      echo "package_release: $tree/$path is not an executable file" >&2
      exit 1
    fi
  done
  for path in bin/load_provider_env.sh releases/COOKIE releases/start_erl.data; do
    if [[ -L $tree/$path || ! -f $tree/$path || ! -r $tree/$path ]]; then
      echo "package_release: $tree/$path is not a readable regular file" >&2
      exit 1
    fi
  done
}
check_tree "$rel"

# Mix writes "<erts> <version>" with no final newline
# (Mix.Release.make_start_erl/2). Read at most 129 bytes and match the whole
# content: a second line, a third field or more than 128 bytes is refused.
# $(...) drops every final newline, so the x keeps them for the byte count;
# then at most one final LF is dropped. LC_ALL=C makes ${#data} count bytes.
LC_ALL=C
data_file="$rel/releases/start_erl.data"
data="$(head -c 129 -- "$data_file" && printf x)"
data="${data%x}"
if ((${#data} <= 128)); then
  data=${data%$'\n'}
fi
data_re='^([0-9]+(\.[0-9]+)*) ([0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?)$'
if ((${#data} > 128)) || [[ ! $data =~ $data_re ]]; then
  echo "package_release: $data_file does not hold '<erts> <version>'" >&2
  exit 1
fi
version="${BASH_REMATCH[3]}"

# The pairs of install.sh's release_target (task 18): darwin-arm64,
# linux-x86_64 and linux-arm64, and no other.
system="$(uname -s)"
machine="$(uname -m)"
case "$system/$machine" in
  Darwin/arm64 | Darwin/aarch64) target=darwin-arm64 ;;
  Linux/x86_64 | Linux/amd64) target=linux-x86_64 ;;
  Linux/aarch64 | Linux/arm64) target=linux-arm64 ;;
  *)
    echo "package_release: no release target for $system $machine" >&2
    exit 1
    ;;
esac

name="ncode-${version}-${target}"
mkdir -p -- "$out"
out="$(CDPATH= cd -P -- "$out" && pwd -P)"
# The copy below must not walk into its own stage.
case "$out/" in
  "$rel/"*)
    echo "package_release: OUT_DIR $out is inside the release $rel" >&2
    exit 1
    ;;
esac

stage="$(mktemp -d "$out/.stage.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
cp -R -- "$rel" "$stage/ncode-${version}"
check_tree "$stage/ncode-${version}"
chmod 0600 "$stage/ncode-${version}/releases/COOKIE"
# No AppleDouble files in the archive.
if ! COPYFILE_DISABLE=1 tar -C "$stage" -czf "$stage/${name}.tar.gz" "ncode-${version}"; then
  echo "package_release: tar could not pack $rel" >&2
  exit 1
fi

# Check before publishing: the layout install.sh and the launcher need, and
# the checksum.
if ! listing="$(tar -tzf "$stage/${name}.tar.gz")"; then
  echo "package_release: tar could not list ${name}.tar.gz" >&2
  exit 1
fi
for needed in bin/ncode bin/swarm_code_cli bin/swarm-terminal-port bin/load_provider_env.sh \
  releases/COOKIE releases/start_erl.data; do
  if ! grep -qxF -- "ncode-${version}/$needed" <<<"$listing"; then
    echo "package_release: the archive has no ncode-${version}/$needed" >&2
    exit 1
  fi
done
if command -v sha256sum >/dev/null 2>&1; then
  sum_tool=(sha256sum)
else
  sum_tool=(shasum -a 256)
fi
# Simple commands, not a subshell: bash 3.2 runs the ERR trap only for them.
cd -- "$stage"
"${sum_tool[@]}" "${name}.tar.gz" >"${name}.tar.gz.sha256"
"${sum_tool[@]}" -c "${name}.tar.gz.sha256" >/dev/null
cd -- "$out"

# Publish. mv onto a folder would move the file inside it, so both names must
# be absent or regular files. The checksum goes last: a .sha256 beside an
# archive always matches it.
for dest in "$out/${name}.tar.gz" "$out/${name}.tar.gz.sha256"; do
  if [[ -L $dest || (-e $dest && ! -f $dest) ]]; then
    echo "package_release: $dest exists and is not a regular file" >&2
    exit 1
  fi
done
sum_line="$(cat -- "$stage/${name}.tar.gz.sha256")"
rm -f -- "$out/${name}.tar.gz.sha256"
mv -f -- "$stage/${name}.tar.gz" "$out/${name}.tar.gz"
mv -f -- "$stage/${name}.tar.gz.sha256" "$out/${name}.tar.gz.sha256"
echo "Packed $out/${name}.tar.gz"
echo "$sum_line"
