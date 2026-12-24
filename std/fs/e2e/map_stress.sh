#!/bin/sh
set -eu

# Two processes on one shared file mapping (fs::map_shared): they hand blocks
# to each other, and race a double-written header (SQLite's walIndexWriteHdr /
# walIndexTryHdr), Pion with Pion and Pion with C. Runs on its own:
#
#   sh std/fs/e2e/map_stress.sh <path-to-pionc> [ROUNDS]
#
# A round is all six pairs: 300 turns for each ping / pong pair, 200,000
# accepted headers for each hdr-write / hdr-read pair. The first failure ends
# it with exit code 1. PION_FS_E2E_APP names an already built std/fs/e2e/app.
PIONC="${1:-}"
ROUNDS="${2:-1}"
case "$ROUNDS" in
  "" | *[!0-9]* | 0*) PIONC="" ;;
esac
if [ -z "$PIONC" ] || [ ! -x "$PIONC" ]; then
  echo "usage: $0 <path-to-pionc> [ROUNDS]" >&2
  exit 1
fi
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
P1=""
trap '[ -z "$P1" ] || kill "$P1" 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL: std/fs map_stress: round $N of $ROUNDS: $1" >&2
  exit 1
}

APP="${PION_FS_E2E_APP:-}"
if [ -z "$APP" ]; then
  APP="$TMP_DIR/fs_e2e.exe"
  "$PIONC" build -o "$APP" "$ROOT_DIR/std/fs/e2e/app"
fi
PEER="$TMP_DIR/map_peer.exe"
"${CC:-cc}" -O2 -Wall -Wextra -Werror -o "$PEER" "$ROOT_DIR/std/fs/e2e/map_peer.c"
SHM="$TMP_DIR/shm"

# peer <c|pion> <role>: becomes that process.
peer() {
  if [ "$1" = c ]; then exec "$PEER" "$2" "$SHM"; else exec "$APP" map-peer "$2" "$SHM"; fi
}
# peers <role a> <role b> <c|pion of a> <c|pion of b>
peers() {
  "$APP" map-init "$SHM"
  (peer "$3" "$1") > "$TMP_DIR/a.out" 2>&1 &
  P1=$!
  (peer "$4" "$2") > "$TMP_DIR/b.out" 2>&1 || fail "$4 $2 against $3 $1: $(cat "$TMP_DIR/b.out" "$TMP_DIR/a.out")"
  wait "$P1" || { P1=""; fail "$3 $1 against $4 $2: $(cat "$TMP_DIR/a.out")"; }
  P1=""
  SEEN=$(tr -d '\r' < "$TMP_DIR/b.out")
  echo "[SUMMARY] std/fs shared mapping: round $N of $ROUNDS: $3 $1 + $4 $2: ${SEEN:-ok}"
}

N=1
while [ "$N" -le "$ROUNDS" ]; do
  peers ping pong pion pion
  peers ping pong pion c
  peers ping pong c pion
  peers hdr-write hdr-read pion pion
  peers hdr-write hdr-read c pion
  peers hdr-write hdr-read pion c
  N=$((N + 1))
done
echo "[SUMMARY] std/fs shared mapping: $ROUNDS round(s) ok on $(uname -sm)"
