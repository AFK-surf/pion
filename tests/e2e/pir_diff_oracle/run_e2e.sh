#!/bin/sh
# Phase 0 Differential Correctness Oracle E2E:
#   1. Generates deterministic seeded multi-family Pion programs (mut RC field +
#      CClosure overwrite, flat val struct + RC fields in loops across runtime
#      calls, unannotated Ok/Err/None dual-flow across inlined/indirect/closure
#      sinks, packed val structs + jtbl + Map + Ptr + Strong/Weak) and asserts
#      byte-for-byte stdout equality across:
#        - Native dev
#        - Native --release
#        - Wasm32 --release (when node is available)
#        - Native dev ASan (+LSan on Linux)
#        - Native --release ASan (+LSan on Linux)
#   2. Generates a 3-package workspace and asserts:
#        - Cold-source vs warm-.pionstub Wasm32 byte-for-byte parity & Native
#          stdout parity (dev + release);
#        - 2 concurrent processes sharing a fresh cold CAS produce byte-for-byte
#          identical Wasm32 output (catches #478-class CAS race/determinism bugs).
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
GEN="$ROOT_DIR/tests/e2e/pir_diff_oracle/gen_oracle.py"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PY=""
if command -v python3 >/dev/null 2>&1; then
  PY="python3"
elif command -v python >/dev/null 2>&1; then
  PY="python"
else
  echo "FAIL: python3/python required for pir_diff_oracle" >&2
  exit 1
fi

SHA_CMD="sha256sum"
if ! command -v sha256sum >/dev/null 2>&1; then
  SHA_CMD="shasum -a 256"
fi

file_sha() {
  $SHA_CMD "$1" | awk '{print $1}'
}

CAS_BASE="$TMP/cas_single"
mkdir -p "$CAS_BASE"

# --- Part 1: 5-way differential execution on seeded multi-family program ---
SEED="${PION_ORACLE_SEED:-42}"
CASES="${PION_ORACLE_CASES:-16}"
SRC="$TMP/oracle_s${SEED}.pion"
"$PY" "$GEN" --mode single --seed "$SEED" --cases "$CASES" --out "$SRC"

OUT_DEV=$(PION_CACHE_DIR="$CAS_BASE" "$PIONC" run "$SRC")
OUT_REL=$(PION_CACHE_DIR="$CAS_BASE" "$PIONC" run --release "$SRC")

case "$OUT_DEV" in
  "ORACLE_OK cases=${CASES} digest="*) ;;
  *)
    echo "FAIL: unexpected dev output: $OUT_DEV" >&2
    exit 1
    ;;
esac

if [ "$OUT_DEV" != "$OUT_REL" ]; then
  echo "FAIL: dev vs release mismatch!" >&2
  echo "  dev: $OUT_DEV" >&2
  echo "  rel: $OUT_REL" >&2
  exit 1
fi

MODES="dev,rel"

if command -v node >/dev/null 2>&1; then
  OUT_WASM=$(PION_CACHE_DIR="$CAS_BASE" "$PIONC" run --release --target wasm32 "$SRC")
  if [ "$OUT_DEV" != "$OUT_WASM" ]; then
    echo "FAIL: dev vs wasm32 mismatch!" >&2
    echo "  dev:  $OUT_DEV" >&2
    echo "  wasm: $OUT_WASM" >&2
    exit 1
  fi
  MODES="${MODES},wasm32"
fi

CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0:quarantine_size_mb=16}"
fi

ASAN_LIB=""
if [ -n "${PION_RT_ASAN_LIB:-}" ] && [ -f "${PION_RT_ASAN_LIB}" ]; then
  ASAN_LIB="$PION_RT_ASAN_LIB"
elif CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP/libpionrt_asan.a" >/dev/null 2>&1; then
  ASAN_LIB="$TMP/libpionrt_asan.a"
fi

if [ -n "$ASAN_LIB" ]; then
  PION_CACHE_DIR="$CAS_BASE" "$PIONC" build --emit-obj "$TMP/oracle_dev_asan.o" "$SRC"
  "$CC_BIN" -fsanitize=address "$TMP/oracle_dev_asan.o" "$ASAN_LIB" -lm -lpthread -o "$TMP/oracle_dev_asan"
  OUT_ASAN_DEV=$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP/oracle_dev_asan")
  if [ "$OUT_DEV" != "$OUT_ASAN_DEV" ]; then
    echo "FAIL: dev vs asan-dev mismatch!" >&2
    echo "  dev:      $OUT_DEV" >&2
    echo "  asan-dev: $OUT_ASAN_DEV" >&2
    exit 1
  fi

  PION_CACHE_DIR="$CAS_BASE" "$PIONC" build --release --emit-obj "$TMP/oracle_rel_asan.o" "$SRC"
  "$CC_BIN" -fsanitize=address "$TMP/oracle_rel_asan.o" "$ASAN_LIB" -lm -lpthread -o "$TMP/oracle_rel_asan"
  OUT_ASAN_REL=$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP/oracle_rel_asan")
  if [ "$OUT_DEV" != "$OUT_ASAN_REL" ]; then
    echo "FAIL: dev vs asan-rel mismatch!" >&2
    echo "  dev:      $OUT_DEV" >&2
    echo "  asan-rel: $OUT_ASAN_REL" >&2
    exit 1
  fi
  MODES="${MODES},asan-dev,asan-rel"
fi

# --- Part 2: 3-package workspace cold-source vs warm-.pionstub + concurrent cold CAS parity ---
WS_DIR="$TMP/ws_s${SEED}"
"$PY" "$GEN" --mode ws --seed "$SEED" --out "$WS_DIR"

CAS_COLD_A="$TMP/cas_ws_cold_a"
CAS_COLD_B="$TMP/cas_ws_cold_b"
CAS_CONC="$TMP/cas_ws_conc"
mkdir -p "$CAS_COLD_A" "$CAS_COLD_B" "$CAS_CONC"

# Build cold in CAS_COLD_A (populates .pionstub for core_types and mid_ops).
PION_CACHE_DIR="$CAS_COLD_A" "$PIONC" build --release -o "$TMP/ws_cold_a" "$WS_DIR/app_main" >/dev/null
PION_CACHE_DIR="$CAS_COLD_A" "$PIONC" build --release --target wasm32 -o "$TMP/ws_cold_a.wasm" "$WS_DIR/app_main" >/dev/null
WS_OUT_COLD=$("$TMP/ws_cold_a")
case "$WS_OUT_COLD" in
  "WS_ORACLE_OK seed=${SEED} tag=done digest="*) ;;
  *)
    echo "FAIL: unexpected workspace output: $WS_OUT_COLD" >&2
    exit 1
    ;;
esac

# Touch leaf package app_main so rebuild reads warm .pionstub for core_types/mid_ops.
printf '\n// warm-stub-touch\n' >> "$WS_DIR/app_main/src/main.pion"
PION_CACHE_DIR="$CAS_COLD_A" "$PIONC" build --release -o "$TMP/ws_warm_a" "$WS_DIR/app_main" >/dev/null
PION_CACHE_DIR="$CAS_COLD_A" "$PIONC" build --release --target wasm32 -o "$TMP/ws_warm_a.wasm" "$WS_DIR/app_main" >/dev/null

# Fresh cold build on the exact same touched workspace in CAS_COLD_B.
PION_CACHE_DIR="$CAS_COLD_B" "$PIONC" build --release -o "$TMP/ws_cold_b" "$WS_DIR/app_main" >/dev/null
PION_CACHE_DIR="$CAS_COLD_B" "$PIONC" build --release --target wasm32 -o "$TMP/ws_cold_b.wasm" "$WS_DIR/app_main" >/dev/null

WS_OUT_WARM=$("$TMP/ws_warm_a")
WS_OUT_COLD_B=$("$TMP/ws_cold_b")
if [ "$WS_OUT_COLD" != "$WS_OUT_WARM" ] || [ "$WS_OUT_COLD" != "$WS_OUT_COLD_B" ]; then
  echo "FAIL: workspace cold vs warm stdout mismatch!" >&2
  echo "  cold_a: $WS_OUT_COLD" >&2
  echo "  warm_a: $WS_OUT_WARM" >&2
  echo "  cold_b: $WS_OUT_COLD_B" >&2
  exit 1
fi

SHA_WARM=$(file_sha "$TMP/ws_warm_a.wasm")
SHA_COLD_B=$(file_sha "$TMP/ws_cold_b.wasm")
if [ "$SHA_WARM" != "$SHA_COLD_B" ]; then
  echo "FAIL: cold-source vs warm-.pionstub Wasm32 byte mismatch! warm=$SHA_WARM cold=$SHA_COLD_B" >&2
  exit 1
fi

if command -v node >/dev/null 2>&1; then
  WS_OUT_WASM=$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP/ws_warm_a.wasm")
  if [ "$WS_OUT_COLD" != "$WS_OUT_WASM" ]; then
    echo "FAIL: workspace native vs wasm32 stdout mismatch!" >&2
    echo "  native: $WS_OUT_COLD" >&2
    echo "  wasm32: $WS_OUT_WASM" >&2
    exit 1
  fi
fi

# 2 concurrent processes sharing fresh cold CAS_CONC on Wasm32 (#478-class race check).
PION_CACHE_DIR="$CAS_CONC" "$PIONC" build --release --target wasm32 -o "$TMP/ws_conc_1.wasm" "$WS_DIR/app_main" >/dev/null &
PID1=$!
PION_CACHE_DIR="$CAS_CONC" "$PIONC" build --release --target wasm32 -o "$TMP/ws_conc_2.wasm" "$WS_DIR/app_main" >/dev/null &
PID2=$!
RC1=0; wait "$PID1" || RC1=$?
RC2=0; wait "$PID2" || RC2=$?
if [ "$RC1" -ne 0 ] || [ "$RC2" -ne 0 ]; then
  echo "FAIL: concurrent cold-CAS Wasm32 build failed (rc1=$RC1 rc2=$RC2)" >&2
  exit 1
fi
SHA_C1=$(file_sha "$TMP/ws_conc_1.wasm")
SHA_C2=$(file_sha "$TMP/ws_conc_2.wasm")
if [ "$SHA_C1" != "$SHA_COLD_B" ] || [ "$SHA_C2" != "$SHA_COLD_B" ]; then
  echo "FAIL: concurrent cold-CAS Wasm32 determinism mismatch! ref=$SHA_COLD_B c1=$SHA_C1 c2=$SHA_C2" >&2
  exit 1
fi

echo "PASS: pir_diff_oracle (seed=$SEED cases=$CASES modes=$MODES ws_wasm_sha=${SHA_COLD_B%????????????????????????????????????????????????} $OUT_DEV)"
