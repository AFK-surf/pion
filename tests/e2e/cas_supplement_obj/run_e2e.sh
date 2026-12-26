#!/bin/sh
# The objects `pionc` writes from its own SSA next to a build's packages
# (`v1/prof_bm` for `--profile`, `v1/cliid` for a linked `pionc`) are keyed
# like every QBE object (SPEC.md §6 "Compiler Fingerprint"):
#   macOS: another MACOSX_DEPLOYMENT_TARGET never reuses a `prof_bm` object
#          built for the old one (its LC_BUILD_VERSION `minos` follows it);
#   Linux: another `qbe` (source id) never reuses one either.
# Usage: sh tests/e2e/cas_supplement_obj/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$HERE/../../.." && pwd)"

fail() {
  echo "FAIL (cas_supplement_obj): $*" >&2
  exit 1
}

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
WS="$TMP_DIR/ws"
mkdir -p "$WS/app/src"
printf '[package]\nname = "app"\nversion = "0.1.0"\n' > "$WS/app/pion.toml"
cat > "$WS/app/src/main.pion" <<'PION'
pub fn main(world : World) -> Int {
  io_println(world, "prof ok")
  0
}
PION

# --profile resolves its own runtime: build it from the sources, never a
# PION_RT_LIB set for plain builds.
prof() {
  (cd "$WS" && env -u PION_RT_LIB -u PION_RT_PROF_LIB -u PION_RT_CLI_PROF_LIB PION_SRC="$ROOT_DIR" "$@" "$PIONC" build --profile=alloc -o "$TMP_DIR/app_prof" app) ||
    fail "profile build failed ($*)"
  [ "$("$TMP_DIR/app_prof")" = "prof ok" ] || fail "profiled app output ($*)"
}
bm_objs() { ls "$PION_CACHE_DIR/v1/prof_bm" 2>/dev/null | grep -c '\.o$' || true; }

python3 -S "$HERE/minos.py" "$PIONC"

case "$(uname -s)" in
  Darwin)
    prof env MACOSX_DEPLOYMENT_TARGET=14.0
    [ "$(bm_objs)" = 1 ] || fail "want 1 prof_bm object after the 14.0 build, got $(bm_objs)"
    prof env MACOSX_DEPLOYMENT_TARGET=15.0
    [ "$(bm_objs)" = 2 ] || fail "15.0 reused the 14.0 prof_bm object ($(bm_objs) objects)"
    for O in "$PION_CACHE_DIR"/v1/prof_bm/*.o; do
      otool -l "$O" | grep -E '^ *minos ' | head -1
    done | sort > "$TMP_DIR/minos.txt"
    grep -q 'minos 14.0' "$TMP_DIR/minos.txt" && grep -q 'minos 15.0' "$TMP_DIR/minos.txt" ||
      fail "prof_bm objects: $(cat "$TMP_DIR/minos.txt")"
    echo "(1) macOS: MACOSX_DEPLOYMENT_TARGET 14.0 / 15.0 -> two prof_bm objects (minos 14.0, 15.0) -> OK"
    ;;
  Linux)
    QBE="$(cd "$WS" && "$PIONC" doctor --json | python3 -S -c 'import json,sys; print(json.load(sys.stdin)["qbe"]["path"])')"
    prof env
    [ "$(bm_objs)" = 1 ] || fail "want 1 prof_bm object, got $(bm_objs)"
    python3 -S - "$QBE" "$TMP_DIR/qbe_other" <<'PY'
import sys
b = bytearray(open(sys.argv[1], "rb").read())
tag = b"\nPION-QBE-SRC-ID:"
if b.count(tag) == 1:
    i = b.find(tag) + len(tag)
    b[i:i + 64] = bytes(b[i:i + 64]).translate(bytes.maketrans(b"0123456789abcdef", b"123456789abcdef0"))
else:
    b += b"\0pad\n"
open(sys.argv[2], "wb").write(b)
PY
    chmod +x "$TMP_DIR/qbe_other"
    prof env PION_QBE="$TMP_DIR/qbe_other"
    [ "$(bm_objs)" = 2 ] || fail "another qbe reused the prof_bm object ($(bm_objs) objects)"
    prof env
    [ "$(bm_objs)" = 2 ] || fail "the first qbe did not hit its own prof_bm object ($(bm_objs) objects)"
    echo "(1) Linux: another qbe -> its own prof_bm object, the first qbe hits its own -> OK"
    ;;
  *)
    echo "SKIP: cas_supplement_obj covers macOS and Linux"
    exit 0
    ;;
esac
echo "PASS: cas_supplement_obj"
