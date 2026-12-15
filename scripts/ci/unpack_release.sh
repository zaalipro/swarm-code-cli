#!/usr/bin/env bash
# scripts/ci/unpack_release.sh ARCHIVE DEST
# pass 89a (D28): unpacks a release archive that package_release.sh wrote into
# an empty folder and checks what install.sh and the launcher need there, so
# CI smokes the archive it uploads, not the build tree it packed.
#
# ARCHIVE is ncode-<version>-<target>.tar.gz with its sidecar ARCHIVE.sha256
# beside it, exactly one line "<64 lowercase hex>  <archive name>" holding the
# archive's SHA-256. DEST must be an empty folder (not a link). Every member
# must lie under ncode-<version>/ (no absolute name, no ..) before anything is
# written. After unpacking, ncode-<version>/ must hold, as real files, the
# executables bin/ncode, bin/swarm_code_cli and bin/swarm-terminal-port, the
# files bin/load_provider_env.sh, releases/COOKIE and releases/start_erl.data
# (naming this version), and what start_erl.data names for the runtime:
# erts-<erts>/bin/beam.smp, releases/<version>/start.boot and lib/.
# On success the absolute path of DEST/ncode-<version> is the only line on
# stdout. Exit 0 unpacked, 1 refused (one sentence on stderr), 2 usage.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: unpack_release.sh ARCHIVE DEST" >&2
  exit 2
fi
trap 'echo "unpack_release: a step failed (unpack_release.sh line $LINENO)" >&2; exit 1' ERR
refuse() {
  echo "unpack_release: $1" >&2
  exit 1
}

archive=$1
dest=$2
LC_ALL=C
name="${archive##*/}"
name_re='^ncode-([0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?)-(darwin-arm64|linux-x86_64|linux-arm64)\.tar\.gz$'
[[ $name =~ $name_re ]] || refuse "$name is not named ncode-<version>-<target>.tar.gz"
version="${BASH_REMATCH[1]}"
top="ncode-${version}"
[[ -f $archive && ! -L $archive ]] || refuse "$archive is not a regular file"
sidecar="${archive}.sha256"
[[ -f $sidecar && ! -L $sidecar ]] || refuse "$sidecar is missing or not a regular file"

if command -v sha256sum >/dev/null 2>&1; then
  sum="$(sha256sum -- "$archive")"
else
  sum="$(shasum -a 256 -- "$archive")"
fi
sum="${sum%% *}"
# The whole sidecar, its final newline kept (the x), against the one line it
# must be: a second or repeated line, another archive's name or digest fails.
line="$(head -c 4097 -- "$sidecar" && printf x)"
line="${line%x}"
[[ $line == "$sum  $name"$'\n' ]] ||
  refuse "$sidecar is not exactly one line naming $name with its SHA-256"

[[ -d $dest && ! -L $dest ]] || refuse "$dest is not a folder"
[[ -z "$(ls -A -- "$dest")" ]] || refuse "$dest is not empty"

listing="$(tar -tzf "$archive")" || refuse "tar could not list $name"
while IFS= read -r entry; do
  case "$entry" in
    "$top" | "$top/"*) ;;
    *) refuse "$name has a member outside $top/" ;;
  esac
  case "/$entry/" in
    */../*) refuse "$name has a member with .. in its name" ;;
  esac
done <<<"$listing"

tar -xzf "$archive" -C "$dest" || refuse "tar could not unpack $name"
root="$dest/$top"
[[ -d $root && ! -L $root ]] || refuse "$name has no folder $top"

check_tree() {
  local path
  for path in bin releases lib; do
    [[ -d $root/$path && ! -L $root/$path ]] || refuse "$top/$path is not a folder"
  done
  for path in "$@"; do
    case "$path" in
      +*)
        path="${path#+}"
        [[ -f $root/$path && ! -L $root/$path && -x $root/$path ]] ||
          refuse "$top/$path is not an executable file"
        ;;
      *)
        [[ -f $root/$path && ! -L $root/$path && -r $root/$path ]] ||
          refuse "$top/$path is not a readable regular file"
        ;;
    esac
  done
}
check_tree +bin/ncode +bin/swarm_code_cli +bin/swarm-terminal-port \
  bin/load_provider_env.sh releases/COOKIE releases/start_erl.data

data="$(head -c 129 -- "$root/releases/start_erl.data" && printf x)"
data="${data%x}"
data=${data%$'\n'}
data_re='^([0-9]+(\.[0-9]+)*) ([^ ]+)$'
[[ ${#data} -le 128 && $data =~ $data_re ]] ||
  refuse "$top/releases/start_erl.data does not hold '<erts> <version>'"
erts="${BASH_REMATCH[1]}"
[[ ${BASH_REMATCH[3]} == "$version" ]] ||
  refuse "$top/releases/start_erl.data names another version than $name"
check_tree "+erts-${erts}/bin/beam.smp" "releases/${version}/start.boot"

resolved="$(CDPATH= cd -P -- "$root" && pwd -P && printf x)"
printf '%s\n' "${resolved%$'\n'x}"
