# scripts/ci/release_sums.py
"""pass 89a: SHA256SUMS for the Linux release, the workflow's sums job
(T17-F2; stdlib only, Python 3.8 or later).

    python3 -I scripts/ci/release_sums.py DIST

DIST must hold exactly one ncode-<version>-linux-x86_64.tar.gz and one
ncode-<version>-linux-arm64.tar.gz of one version, each with the sidecar
package_release.sh wrote beside it (<archive>.sha256), and no other ncode-*
entry. Each sidecar must be exactly one line, "<64 lowercase hex>  <its own
archive's name>" and a final LF, whose digest is that archive's SHA-256,
computed here: a sidecar that names the other archive (swapped), repeats or
adds a line, or holds a digest of other bytes is refused, so the list can
never miss an architecture. Then DIST/SHA256SUMS is written (the x86_64 line,
then the arm64 line; a temporary file in DIST, then a rename) and printed.

Exit 0 written, 1 refused (one sentence on stderr), 2 usage.
"""
import hashlib
import os
import re
import sys
import tempfile

ARCHES = ("x86_64", "arm64")
VERSION = r"[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?"
ARCHIVE = re.compile(r"\Ancode-(%s)-linux-(x86_64|arm64)\.tar\.gz\Z" % VERSION)
SIDECAR_BYTES = 4096


class Refused(Exception):
    pass


def digest(path):
    sha = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1048576), b""):
            sha.update(chunk)
    return sha.hexdigest()


def regular(path):
    return os.path.isfile(path) and not os.path.islink(path)


def archives(dist):
    """{arch: (name, version)}, refusing anything else named ncode-*."""
    found = {}
    names = sorted(os.listdir(dist))
    for name in names:
        if not name.startswith("ncode-"):
            continue
        if name.endswith(".sha256") and name[: -len(".sha256")] in names:
            continue
        match = ARCHIVE.match(name)
        if match is None:
            raise Refused("%s is neither a Linux release archive nor its sidecar" % name)
        version, arch = match.group(1), match.group(2)
        if arch in found:
            raise Refused("there is more than one %s archive" % arch)
        if not regular(os.path.join(dist, name)):
            raise Refused("%s is not a regular file" % name)
        found[arch] = (name, version)
    for arch in ARCHES:
        if arch not in found:
            raise Refused("there is no %s archive" % arch)
    versions = {version for _, version in found.values()}
    if len(versions) != 1:
        raise Refused("the archives have two versions: %s" % " and ".join(sorted(versions)))
    return found


def line_for(dist, name):
    """The sidecar's one line, checked against the archive itself."""
    sidecar = os.path.join(dist, name + ".sha256")
    if not regular(sidecar):
        raise Refused("%s.sha256 is missing or not a regular file" % name)
    with open(sidecar, "rb") as handle:
        raw = handle.read(SIDECAR_BYTES + 1)
    expected = ("%s  %s\n" % (digest(os.path.join(dist, name)), name)).encode()
    if raw != expected:
        raise Refused(
            "%s.sha256 is not exactly one line naming %s with its SHA-256" % (name, name))
    return raw


def main():
    if len(sys.argv) != 2:
        sys.stderr.write("usage: release_sums.py DIST\n")
        return 2
    dist = sys.argv[1]
    try:
        if not os.path.isdir(dist):
            raise Refused("%s is not a folder" % dist)
        found = archives(dist)
        body = b"".join(line_for(dist, found[arch][0]) for arch in ARCHES)
        fd, temporary = tempfile.mkstemp(prefix=".SHA256SUMS.", dir=dist)
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(body)
            os.chmod(temporary, 0o644)
            os.replace(temporary, os.path.join(dist, "SHA256SUMS"))
        except BaseException:
            try:
                os.unlink(temporary)
            except OSError:
                pass
            raise
    except Refused as why:
        sys.stderr.write("release_sums.py: %s\n" % why)
        return 1
    except OSError:
        sys.stderr.write("release_sums.py: could not read the archives or write SHA256SUMS in %s\n" % dist)
        return 1
    sys.stdout.write(body.decode())
    return 0


if __name__ == "__main__":
    sys.exit(main())
