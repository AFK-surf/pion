#!/bin/sh
# The link id of a pionc must not depend on the host that built it (SPEC.md §6 "Compiler
# Fingerprint"): builds pionc twice through scripts/build-pionc-release.sh on this host, under two
# macOS deployment targets (the host fact that reached every Mach-O object of link id v1), and
# requires the same `cache_fp.front` while the two binaries really were built for different
# targets. Elsewhere there is no such host fact in the objects: it says so and exits 0.
#
# Usage: sh scripts/check-linkid-host.sh <driver pionc>
#   PION_LINKID_TARGETS (default "15.0 26.0"): the two deployment targets.
# Needs out/qbe and out/libpionrt_cli.a of this checkout like build-pionc-release.sh (PION_QBE /
# PION_RT_LIB override them), from any current directory. Two release builds of compiler/src
# (each with a fresh cache).
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
[ $# -eq 1 ] || { echo "usage: sh scripts/check-linkid-host.sh <driver pionc>" >&2; exit 2; }
DRIVER=$1
case "$DRIVER" in
  /*) ;;
  *) DRIVER="$(pwd)/$DRIVER" ;;
esac
# The binaries are compared where they lie, away from any qbe: name this checkout's.
PION_QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
PION_RT_LIB="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt_cli.a}"
export PION_QBE PION_RT_LIB
if [ "$(uname -s)" != Darwin ]; then
  echo "check-linkid-host: not macOS: no deployment target reaches the objects; nothing to check"
  exit 0
fi
[ -x "$PION_QBE" ] || { echo "FAIL: no qbe at $PION_QBE (build the checkout first, or set PION_QBE)" >&2; exit 1; }
set -- ${PION_LINKID_TARGETS:-15.0 26.0}
[ $# -eq 2 ] && [ "$1" != "$2" ] || { echo "PION_LINKID_TARGETS needs two different targets" >&2; exit 2; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

front() { # <pionc>: cache_fp.front from an empty environment but this checkout's qbe; it must be
  # the semantic fingerprint (an image-bound one differs per binary by construction)
  env -i PATH=/usr/bin:/bin HOME="$TMP/home" PION_CACHE_DIR="$TMP/doctor-cas" PION_QBE="$PION_QBE" "$1" doctor --json |
    python3 -S -c 'import json,sys
c = json.load(sys.stdin)["cache_fp"]
if c.get("mode") != "semantic":
    sys.exit("cache_fp.mode is %r, not semantic: nothing to compare" % c.get("mode"))
print(c["front"])'
}
minos() { # <pionc>: LC_BUILD_VERSION minos of the binary
  python3 -S - "$1" <<'PY'
import struct, sys
d = open(sys.argv[1], "rb").read()
ncmds = struct.unpack_from("<I", d, 16)[0]
off = 32
for _ in range(ncmds):
    cmd, size = struct.unpack_from("<II", d, off)
    if cmd == 0x32:
        v = struct.unpack_from("<I", d, off + 12)[0]
        print("%d.%d" % (v >> 16, (v >> 8) & 0xFF))
        break
    off += size
PY
}

T0=$(date +%s)
for V in "$1" "$2"; do
  (cd "$ROOT_DIR" && MACOSX_DEPLOYMENT_TARGET=$V sh "$ROOT_DIR/scripts/build-pionc-release.sh" "$DRIVER" "$TMP/pionc-$V") > "$TMP/build-$V.log" 2>&1 ||
    { cat "$TMP/build-$V.log" >&2; echo "FAIL: build-pionc-release.sh under MACOSX_DEPLOYMENT_TARGET=$V" >&2; exit 1; }
done
A_MIN=$(minos "$TMP/pionc-$1"); B_MIN=$(minos "$TMP/pionc-$2")
[ "$A_MIN" != "$B_MIN" ] || { echo "FAIL: both builds have minos $A_MIN: the deployment target did not reach them" >&2; exit 1; }
A_FRONT=$(front "$TMP/pionc-$1") || { echo "FAIL: pionc built for $1" >&2; exit 1; }
B_FRONT=$(front "$TMP/pionc-$2") || { echo "FAIL: pionc built for $2" >&2; exit 1; }
echo "MACOSX_DEPLOYMENT_TARGET=$1: minos $A_MIN front $A_FRONT"
echo "MACOSX_DEPLOYMENT_TARGET=$2: minos $B_MIN front $B_FRONT"
[ "$A_FRONT" = "$B_FRONT" ] || { echo "FAIL: the deployment target of the building host changed cache_fp.front" >&2; exit 1; }
echo "PASS: check-linkid-host ($(( $(date +%s) - T0 )) s)"
