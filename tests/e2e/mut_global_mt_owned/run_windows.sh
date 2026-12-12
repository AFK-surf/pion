#!/bin/sh
# Windows x64 (MSYS2, scripts/test-windows.sh [5/5]) end to end for the thread
# ownership checks run_e2e.sh [4/6] and [6/6] run on POSIX: the same Pion
# packages and C hosts (fixtures.sh), compiled by the gate's pionc, linked by
# $CC against the gate's $PION_RT_LIB, and called from Windows threads
# (CreateThread / WaitForSingleObject / CloseHandle):
#   [1/2] a single-threaded `mut`-field struct global, read through
#         `pion_rc_mg_load`: sequential handoff to another thread and the
#         owner after `pion_enter_mt()` pass; a host thread after
#         `pion_enter_mt()` reading it through a scalar export (no RC), a
#         `c_fn_ptr` callback or an export that retains its `String` child
#         aborts with "wrong thread for global". A private Array[Int] gets
#         separate owner and foreign reads through an array-only export.
#   [2/2] borrowed `String` parameters of bodied C exports, owner-checked by
#         `pion_rc_param_owner`: same thread, sequential handoff and a frozen
#         handle pass without RC, Int/Ptr/Double are not checked, and a host
#         thread passing the main thread's unfrozen `String` after
#         `pion_enter_mt()` aborts with "rc on non-owning thread".
# Each abort is a non-zero exit with the message on stderr (SetErrorMode: no
# crash dialog). No sanitizers on this host; run_e2e.sh covers them.
set -eu

PIONC="${1:?usage: run_windows.sh <pionc>}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
. "$SCRIPT_DIR/fixtures.sh"
CC_BIN="${CC:-gcc}"
RT_LIB="${PION_RT_LIB:?run_windows.sh needs PION_RT_LIB (the gate's libpionrt.a)}"
# The gate's CAS when there is one: nothing here asserts CAS hits or misses.
CAS_DIR="${PION_CACHE_DIR:-$TMP_DIR/cas}"
mkdir -p "$CAS_DIR"

# win_host <name> <object>: <name>.exe from <name>.c, the Pion object and the runtime.
win_host() {
  "$CC_BIN" -O2 -Wall -Wextra -Werror -I"$ROOT_DIR/runtime" "$TMP_DIR/$1.c" "$2" "$RT_LIB" \
    -lm -lws2_32 -o "$TMP_DIR/$1.exe"
}

echo "=== [1/2] Windows: single-threaded mutable global, host threads after pion_enter_mt() ==="
mgo_write_owned "$TMP_DIR"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --no-main --emit-obj "$TMP_DIR/owned.o" \
  --emit-ssa "$TMP_DIR/owned.ssa" "$TMP_DIR/owned.pion"
grep -q 'call \$pion_rc_mg_load(l \$pion_const_STATE)' "$TMP_DIR/owned.ssa" ||
  { echo "FAIL: STATE reads must go through pion_rc_mg_load" >&2; exit 1; }
if grep -q 'loadl \$pion_const_STATE' "$TMP_DIR/owned.ssa"; then
  echo "FAIL: owned.ssa must not directly load \$pion_const_STATE" >&2
  exit 1
fi
win_host owned_host "$TMP_DIR/owned.o"
HO_OUT="$(mgo_out "$TMP_DIR/owned_host.exe" handoff)"
[ "$HO_OUT" = "$MGO_HO_EXPECTED" ] || { echo "FAIL: handoff '$HO_OUT'" >&2; exit 1; }
echo "  native (handoff+owner): $HO_OUT"
mgo_expect_table_owners native "$TMP_DIR/owned_host.exe"
for MODE in scalar cb touch array_foreign static_foreign; do
  mgo_expect_mg_owner native "$TMP_DIR/owned_host.exe" "$MODE"
done

echo "=== [2/2] Windows: borrowed object params of bodied C exports are owner-checked on entry ==="
mgo_write_pc "$TMP_DIR"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --no-main --emit-obj "$TMP_DIR/pc.o" \
  --emit-ssa "$TMP_DIR/pc.ssa" "$TMP_DIR/pc.pion"
awk '/^export function w \$pion_pc_len\(/,/^\}/' "$TMP_DIR/pc.ssa" | grep -q 'call \$pion_rc_param_owner(l %p0)' ||
  { echo "FAIL: pion_pc_len must owner-check its String parameter" >&2; exit 1; }
if awk '/^export function w \$pion_pc_scalar\(/,/^\}/' "$TMP_DIR/pc.ssa" | grep -q 'pion_rc_param_owner'; then
  echo "FAIL: Int/Ptr/Double params must not be owner-checked" >&2
  exit 1
fi
win_host pc_host "$TMP_DIR/pc.o"
PC_OUT="$(mgo_out "$TMP_DIR/pc_host.exe" ok)"
[ "$PC_OUT" = "$MGO_PC_EXPECTED" ] || { echo "FAIL: pc host '$PC_OUT'" >&2; exit 1; }
echo "  native (same thread, ST handoff, frozen, Ptr/scalar): $PC_OUT"
mgo_expect_param_owner native "$TMP_DIR/pc_host.exe"
echo "[PASS] mut_global_mt_owned (Windows)"
