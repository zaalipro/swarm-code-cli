#!/usr/bin/env bash
# pass 89a: packs the release that build_release.sh assembled as
# OUT_DIR/ncode-<version>-<os>-<arch>.tar.gz (top folder ncode-<version>/, the
# layout code/install.sh expects) and writes its SHA-256 line (the SHA256SUMS
# format) beside it. Publishing stays the owner's step.
#
# The release must hold, as real files (no symbolic links): the executables
# bin/ncode, bin/swarm_code_cli and bin/swarm-terminal-port; the files
# bin/load_provider_env.sh, releases/COOKIE and releases/start_erl.data; and
# the runtime start_erl.data names: erts-<erts>/bin/beam.smp,
# releases/<version>/start.boot and lib/. bin/swarm-terminal-port and beam.smp
# must be built for the target the archive is named after (thin Mach-O arm64
# on macOS, ELF x86-64 or aarch64 on Linux).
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

# Every folder is resolved with CDPATH cleared (cd prints a folder it found
# through CDPATH, which would join the path) and an x after pwd's newline:
# $(...) drops every final newline, so a name ending in one would become its
# sibling.
here="$(dirname -- "${BASH_SOURCE[0]}" && printf x)"
here=${here%$'\n'x}
root="$(CDPATH= cd -P -- "$here/../.." && pwd -P && printf x)"
root=${root%$'\n'x}
rel="${1:-$root/_build/${MIX_ENV:-prod}/rel/swarm_code_cli}"
out="${2:-$root/_build/package}"

if [[ ! -d $rel ]]; then
  echo "package_release: no release at $rel (run scripts/dev/build_release.sh first)" >&2
  exit 1
fi
rel="$(CDPATH= cd -P -- "$rel" && pwd -P && printf x)"
rel=${rel%$'\n'x}
# What the release needs, as real files (build_release.sh makes them): cp -R
# copies a link as a link and chmod follows one. The release is checked here,
# again with the runtime start_erl.data names, and its staged copy before chmod.
folders=(bin releases)
executables=(bin/ncode bin/swarm_code_cli bin/swarm-terminal-port)
readables=(bin/load_provider_env.sh releases/COOKIE releases/start_erl.data)
check_tree() {
  local tree="$1" path
  for path in "${folders[@]}"; do
    if [[ -L $tree/$path || ! -d $tree/$path ]]; then
      echo "package_release: $tree/$path is not a folder" >&2
      exit 1
    fi
  done
  for path in "${executables[@]}"; do
    if [[ -L $tree/$path || ! -f $tree/$path || ! -x $tree/$path ]]; then
      echo "package_release: $tree/$path is not an executable file" >&2
      exit 1
    fi
  done
  for path in "${readables[@]}"; do
    if [[ -L $tree/$path || ! -f $tree/$path || ! -r $tree/$path ]]; then
      echo "package_release: $tree/$path is not a readable regular file" >&2
      exit 1
    fi
  done
}
check_tree "$rel"

# Mix writes "<erts> <version>" with no final newline
# (Mix.Release.make_start_erl/2). The raw bytes are checked before any $(...),
# which drops NUL bytes and final newlines: at most 128 bytes, each one a byte
# the value may hold (digits, letters, '.', '+', '-', the space, a final LF).
# Then the whole content is matched after at most one final LF is dropped (the
# x keeps the newlines $(...) would drop). LC_ALL=C keeps tr's and the
# regex's ranges to single bytes.
LC_ALL=C
data_file="$rel/releases/start_erl.data"
data_bytes="$(head -c 129 -- "$data_file" | wc -c)"
odd_bytes="$(head -c 129 -- "$data_file" | LC_ALL=C tr -d '0-9A-Za-z.+ \n-' | wc -c)"
data=""
if ((data_bytes <= 128 && odd_bytes == 0)); then
  data="$(head -c 128 -- "$data_file" && printf x)"
  data="${data%x}"
  data=${data%$'\n'}
fi
data_re='^([0-9]+(\.[0-9]+)*) ([0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?)$'
if [[ ! $data =~ $data_re ]]; then
  echo "package_release: $data_file does not hold '<erts> <version>'" >&2
  exit 1
fi
erts="${BASH_REMATCH[1]}"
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

folders+=(lib "erts-${erts}" "erts-${erts}/bin" "releases/${version}")
executables+=("erts-${erts}/bin/beam.smp")
readables+=("releases/${version}/start.boot")
check_tree "$rel"
# The two native executables must be built for the target the archive is
# named after: a release assembled for another machine is refused, never
# renamed. Read from the file's header; a universal Mach-O is refused too.
native_target() {
  local head
  head="$(od -An -tx1 -N 20 -- "$1" | tr -d ' \t\n')"
  case "$head" in
    cffaedfe0c000001*) echo darwin-arm64 ;;
    7f454c46020101*)
      case "${head:36:4}" in
        3e00) echo linux-x86_64 ;;
        b700) echo linux-arm64 ;;
        *) echo other ;;
      esac
      ;;
    *) echo other ;;
  esac
}
for path in bin/swarm-terminal-port "erts-${erts}/bin/beam.smp"; do
  if [[ "$(native_target "$rel/$path")" != "$target" ]]; then
    echo "package_release: $rel/$path is not a $target executable" >&2
    exit 1
  fi
done

name="ncode-${version}-${target}"
mkdir -p -- "$out"
out="$(CDPATH= cd -P -- "$out" && pwd -P && printf x)"
out=${out%$'\n'x}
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
# The archive does not depend on the packing account or its umask (cp -R
# applied it): every entry is readable by all and writable by its owner only,
# folders and executables searchable, the cookie private; tar records root as
# the owner and no extended attributes, ACLs or file flags (bsdtar stores the
# macOS ones by default). The flags are only for a tar this script knows;
# another tar packs with its own defaults.
chmod -R u+rwX,go+rX,go-w "$stage/ncode-${version}"
chmod 0600 "$stage/ncode-${version}/releases/COOKIE"
case "$(tar --version 2>/dev/null || true)" in
  *bsdtar*)
    tar_flags=(--uid 0 --gid 0 --uname root --gname root --no-xattrs --no-acls --no-fflags)
    ;;
  *"GNU tar"*) tar_flags=(--owner=0 --group=0 --numeric-owner) ;;
  *) tar_flags=() ;;
esac
# No AppleDouble files in the archive.
if ! COPYFILE_DISABLE=1 tar ${tar_flags[@]+"${tar_flags[@]}"} \
  -C "$stage" -czf "$stage/${name}.tar.gz" "ncode-${version}"; then
  echo "package_release: tar could not pack $rel" >&2
  exit 1
fi

# Check before publishing: the layout install.sh and the launcher need, and
# the checksum.
if ! listing="$(tar -tzf "$stage/${name}.tar.gz")"; then
  echo "package_release: tar could not list ${name}.tar.gz" >&2
  exit 1
fi
for needed in "${executables[@]}" "${readables[@]}"; do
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
