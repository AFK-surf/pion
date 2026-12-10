#!/bin/sh
# CI (Windows jobs): run tests/e2e/cross_toolchain/app executables that a
# Linux job cross-compiled with Zig (`scripts/ci-cross-zig.sh
# --windows-artifacts`) and compare their output with a native build of the
# same source on this machine. Windows ARM64 also runs the x64 one (emulated).
# usage: sh run_windows_artifacts.sh <pionc> <artifact dir> <exe>...
set -eu
PIONC="${1:?usage: run_windows_artifacts.sh <pionc> <dir> <exe>...}"
DIR="$2"
shift 2
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
T0=$(date +%s)
"$PIONC" build --release -o "$TMP_DIR/native" "$HERE/app"
NATIVE="$("$TMP_DIR/native.exe" | tr -d '\r')"
for exe in "$@"; do
  [ -f "$DIR/$exe" ] || { echo "FAIL: missing cross artifact $DIR/$exe" >&2; exit 1; }
  "$DIR/$exe" > "$TMP_DIR/out.txt" || { echo "FAIL: $exe exited non-zero" >&2; exit 1; }
  GOT="$(tr -d '\r' < "$TMP_DIR/out.txt")"
  [ "$GOT" = "$NATIVE" ] || { printf 'FAIL: %s output\n%s\n!= native\n%s\n' "$exe" "$GOT" "$NATIVE" >&2; exit 1; }
  echo "[PASS] cross-compiled $exe runs, output == native: $(printf '%s' "$GOT" | tr '\n' '|')"
done
echo "[SUMMARY] run_windows_artifacts: $# executables in $(( $(date +%s) - T0 ))s"
