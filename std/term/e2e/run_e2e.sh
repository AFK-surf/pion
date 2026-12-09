#!/bin/sh
set -eu

# std/term cross-process E2E (Linux, macOS, Windows MSYS2): the app runs
# itself under a PTY / ConPTY and checks terminal size after pty_resize, raw
# byte input without echo (Ctrl+C and CR as bytes) and echo after restore,
# read_password hiding the password and restoring echo after a termination
# signal and EOF, VT output and the NO_COLOR / CLICOLOR_FORCE decision over pipes.
# Stress mode: PION_TERM_E2E_PW_REPEAT=N runs the read_password session
# (Ctrl+C mid-read, Ctrl+C racing the read, EOF) N times; default 1.
PIONC="${1:-}"
if [ -z "$PIONC" ] || [ ! -x "$PIONC" ]; then
  echo "usage: $0 <path-to-pionc>" >&2
  exit 1
fi

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

REPEAT="${PION_TERM_E2E_PW_REPEAT:-1}"
case "$REPEAT" in
  '' | *[!0-9]* | 0) echo "PION_TERM_E2E_PW_REPEAT must be a positive integer, got '$REPEAT'" >&2; exit 1 ;;
esac
export PION_TERM_E2E_PW_REPEAT="$REPEAT"
START=$(date +%s)
APP="$TMP_DIR/term_e2e.exe"
"$PIONC" build -o "$APP" "$ROOT_DIR/std/term/e2e/app"
OUT=$("$APP" drive </dev/null 2>"$TMP_DIR/stderr.txt" | tr -d '\r') || {
  echo "FAIL: std/term e2e driver exited non-zero" >&2
  printf '%s\n' "$OUT" >&2
  cat "$TMP_DIR/stderr.txt" >&2
  exit 1
}
if [ "$OUT" != "std_term_e2e ok" ] || [ -s "$TMP_DIR/stderr.txt" ]; then
  echo "FAIL: std/term e2e output mismatch" >&2
  printf 'stdout:\n%s\nstderr:\n' "$OUT" >&2
  cat "$TMP_DIR/stderr.txt" >&2
  exit 1
fi
echo "[PASS] std/term e2e (size after resize, raw input without echo, restore, read_password across termination signals / EOF, VT output, color decision; password session x$REPEAT) in $(( $(date +%s) - START ))s"
