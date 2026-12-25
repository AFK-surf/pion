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
LIVE_PIDS=""
cleanup() {
  for _p in $LIVE_PIDS; do
    case "$_p" in
      ''|*[!0-9]*|0) ;;
      *) kill "$_p" 2>/dev/null || true ;;
    esac
  done
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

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
PEER_PID=""

# peer <c|pion> <role> <shm>: becomes that process.
peer() {
  if [ "$1" = c ]; then exec "$PEER" "$2" "$3"; else exec "$APP" map-peer "$2" "$3"; fi
}
# run_pair <id> <role a> <role b> <c|pion of a> <c|pion of b>
run_pair() {
  _id="$1"; _ra="$2"; _rb="$3"; _ka="$4"; _kb="$5"
  _shm="$TMP_DIR/shm_$_id"
  _aout="$TMP_DIR/a_$_id.out"
  _bout="$TMP_DIR/b_$_id.out"
  _sout="$TMP_DIR/sum_$_id.out"
  "$APP" map-init "$_shm"
  (peer "$_ka" "$_ra" "$_shm") > "$_aout" 2>&1 &
  _pa=$!
  _rc=0
  (peer "$_kb" "$_rb" "$_shm") > "$_bout" 2>&1 || _rc=$?
  if [ "$_rc" -ne 0 ]; then
    kill "$_pa" 2>/dev/null || true
    wait "$_pa" 2>/dev/null || true
    echo "FAIL: std/fs map_stress: round $N of $ROUNDS: $_kb $_rb against $_ka $_ra: $(cat "$_bout" "$_aout")" >&2
    exit 1
  fi
  wait "$_pa" || {
    echo "FAIL: std/fs map_stress: round $N of $ROUNDS: $_ka $_ra against $_kb $_rb: $(cat "$_aout")" >&2
    exit 1
  }
  _seen=""
  IFS= read -r _seen < "$_bout" || true
  _seen="${_seen%"$(printf '\r')"}"
  echo "[SUMMARY] std/fs shared mapping: round $N of $ROUNDS: $_ka $_ra + $_kb $_rb: ${_seen:-ok}" > "$_sout"
}
wait_pair() {
  _pid="$1"; _id="$2"
  _rc=0
  wait "$_pid" || _rc=$?
  [ "$_rc" -eq 0 ] || fail "pair $_id failed (rc=$_rc)"
  cat "$TMP_DIR/sum_$_id.out"
}

N=1
while [ "$N" -le "$ROUNDS" ]; do
  # Start pion/pion ping-pong while compiling map_peer.c on round 1.
  run_pair 1 ping pong pion pion &
  P_1=$!
  LIVE_PIDS="$P_1"
  if [ "$N" -eq 1 ]; then
    "${CC:-cc}" -O2 -Wall -Wextra -Werror -o "$PEER" "$ROOT_DIR/std/fs/e2e/map_peer.c"
  fi
  run_pair 2 ping pong pion c &
  P_2=$!
  run_pair 3 ping pong c pion &
  P_3=$!
  LIVE_PIDS="$P_1 $P_2 $P_3"
  wait_pair "$P_1" 1
  wait_pair "$P_2" 2
  wait_pair "$P_3" 3
  LIVE_PIDS=""
  # Two concurrent header-race pairs (= 4 spinning processes) keep 4 vCPUs full
  # without starving the 30 s reader deadline.
  run_pair 4 hdr-write hdr-read pion pion &
  P_4=$!
  run_pair 5 hdr-write hdr-read c pion &
  P_5=$!
  LIVE_PIDS="$P_4 $P_5"
  wait_pair "$P_4" 4
  wait_pair "$P_5" 5
  LIVE_PIDS=""
  run_pair 6 hdr-write hdr-read pion c
  cat "$TMP_DIR/sum_6.out"
  N=$((N + 1))
done
echo "[SUMMARY] std/fs shared mapping: $ROUNDS round(s) ok on $(uname -sm)"
