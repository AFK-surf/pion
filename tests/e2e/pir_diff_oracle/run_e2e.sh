#!/bin/sh
# Phase 0 Differential Correctness Oracle E2E:
#   1. Generates structurally varied, deterministic seeded Pion programs covering
#      high-risk PIR/LLBC/CAS seam classes (mut RC field + self-replacing CClosure
#      calls, flat val struct RC fields across runtime ops, unannotated Ok/Err/None
#      dual-flow across inlined/indirect/closure/beta-reduced sinks, packed <=8B
#      structs + niche Option[Enum] + jtbl + Map + StrView + Ptr + Strong/Weak)
#      and asserts exact stdout equality across all 5 modes:
#        - Native dev
#        - Native --release
#        - Wasm32 --release (required in CI / PION_REQUIRE_WASM=1)
#        - Native dev ASan (+LSan on Linux; required when PION_REQUIRE_SANITIZERS=1)
#        - Native --release ASan (+LSan on Linux; required when PION_REQUIRE_SANITIZERS=1)
#      Also asserts the golden digest for default seed=42 cases=16 so frontend
#      regressions that affect all 5 modes identically are caught.
#   2. Generates a 3-package workspace (core_types -> mid_ops -> app_main) and asserts:
#        - Cold-source (in a DIFFERENT directory basename, catching #478 EMPTY_SPAN
#          cwd basename leaks) vs warm-.pionstub Wasm32 byte-for-byte parity &
#          Native/Wasm32 stdout parity;
#        - 2 concurrent processes sharing a fresh cold CAS produce byte-for-byte
#          identical Wasm32 output (concurrent cold-CAS smoke test).
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
GEN="$ROOT_DIR/tests/e2e/pir_diff_oracle/gen_oracle.py"
TMP=$(mktemp -d)
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT INT TERM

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

# Run a command, capturing stdout to $2 and stderr to $3; print diagnostics on failure.
run_checked() {
  mode_label="$1"
  out_file="$2"
  err_file="$3"
  shift 3
  set +e
  "$@" >"$out_file" 2>"$err_file"
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    echo "FAIL [pir_diff_oracle mode=$mode_label]: exit rc=$rc" >&2
    if [ -s "$out_file" ]; then
      echo "--- stdout ($mode_label) ---" >&2
      tail -n 30 "$out_file" >&2
    fi
    if [ -s "$err_file" ]; then
      echo "--- stderr ($mode_label) ---" >&2
      tail -n 40 "$err_file" >&2
    fi
    exit 1
  fi
}

CAS_BASE="$TMP/cas_single"
mkdir -p "$CAS_BASE"

# --- Part 1: 5-way differential execution on seeded multi-family program ---
SEED="${PION_ORACLE_SEED:-42}"
CASES="${PION_ORACLE_CASES:-16}"
SRC="$TMP/oracle_s${SEED}.pion"
"$PY" "$GEN" --mode single --seed "$SEED" --cases "$CASES" --out "$SRC"

run_checked "dev" "$TMP/out_dev.txt" "$TMP/err_dev.txt" \
  env PION_CACHE_DIR="$CAS_BASE" "$PIONC" run "$SRC"
OUT_DEV=$(cat "$TMP/out_dev.txt")

case "$OUT_DEV" in
  "ORACLE_OK seed=${SEED} cases=${CASES} digest="*) ;;
  *)
    echo "FAIL [pir_diff_oracle mode=dev]: unexpected output: $OUT_DEV" >&2
    exit 1
    ;;
esac

if [ -n "${PION_ORACLE_EXPECT_DIGEST:-}" ]; then
  EXPECT_LINE="ORACLE_OK seed=${SEED} cases=${CASES} digest=${PION_ORACLE_EXPECT_DIGEST}"
  if [ "$OUT_DEV" != "$EXPECT_LINE" ]; then
    echo "FAIL [pir_diff_oracle golden]: expected '$EXPECT_LINE', got '$OUT_DEV'" >&2
    exit 1
  fi
elif [ "$SEED" = "42" ] && [ "$CASES" = "16" ]; then
  GOLDEN_FILE="$ROOT_DIR/tests/e2e/pir_diff_oracle/golden_s42_c16.txt"
  if [ -f "$GOLDEN_FILE" ]; then
    EXPECT_LINE=$(cat "$GOLDEN_FILE")
    if [ "$OUT_DEV" != "$EXPECT_LINE" ]; then
      echo "FAIL [pir_diff_oracle golden s42]: expected '$EXPECT_LINE', got '$OUT_DEV'" >&2
      exit 1
    fi
  fi
fi

run_checked "rel" "$TMP/out_rel.txt" "$TMP/err_rel.txt" \
  env PION_CACHE_DIR="$CAS_BASE" "$PIONC" run --release "$SRC"
OUT_REL=$(cat "$TMP/out_rel.txt")

if [ "$OUT_DEV" != "$OUT_REL" ]; then
  echo "FAIL [pir_diff_oracle]: dev vs release mismatch!" >&2
  echo "  dev: $OUT_DEV" >&2
  echo "  rel: $OUT_REL" >&2
  exit 1
fi

MODES="dev,rel"

REQUIRE_WASM="${PION_REQUIRE_WASM:-0}"
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
  REQUIRE_WASM=1
fi

if command -v node >/dev/null 2>&1; then
  run_checked "wasm32" "$TMP/out_wasm.txt" "$TMP/err_wasm.txt" \
    env PION_CACHE_DIR="$CAS_BASE" "$PIONC" run --release --target wasm32 "$SRC"
  OUT_WASM=$(cat "$TMP/out_wasm.txt")
  if [ "$OUT_DEV" != "$OUT_WASM" ]; then
    echo "FAIL [pir_diff_oracle]: dev vs wasm32 mismatch!" >&2
    echo "  dev:  $OUT_DEV" >&2
    echo "  wasm: $OUT_WASM" >&2
    exit 1
  fi
  MODES="${MODES},wasm32"
elif [ "$REQUIRE_WASM" = "1" ]; then
  echo "FAIL [pir_diff_oracle]: node missing while Wasm32 differential mode is required" >&2
  exit 1
fi

CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0:quarantine_size_mb=16}"
fi

REQUIRE_SAN="${PION_REQUIRE_SANITIZERS:-0}"
ASAN_LIB=""
if [ -n "${PION_RT_ASAN_LIB:-}" ]; then
  if [ -f "${PION_RT_ASAN_LIB}" ]; then
    ASAN_LIB="$PION_RT_ASAN_LIB"
  elif [ "$REQUIRE_SAN" = "1" ]; then
    echo "FAIL [pir_diff_oracle]: PION_RT_ASAN_LIB=${PION_RT_ASAN_LIB} does not exist" >&2
    exit 1
  fi
else
  set +e
  CC="${PION_SAN_CC:-$CC_BIN}" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP/libpionrt_asan.a" >"$TMP/san_rt.log" 2>&1
  SAN_RC=$?
  set -e
  if [ "$SAN_RC" -eq 0 ] && [ -f "$TMP/libpionrt_asan.a" ]; then
    ASAN_LIB="$TMP/libpionrt_asan.a"
  elif [ "$REQUIRE_SAN" = "1" ]; then
    echo "FAIL [pir_diff_oracle]: ASan runtime required (PION_REQUIRE_SANITIZERS=1) but san-rt.sh failed (rc=$SAN_RC):" >&2
    cat "$TMP/san_rt.log" >&2
    exit 1
  fi
fi

if [ -n "$ASAN_LIB" ]; then
  run_checked "asan-dev-build" "$TMP/b_adev.out" "$TMP/b_adev.err" \
    env PION_CACHE_DIR="$CAS_BASE" "$PIONC" build --emit-obj "$TMP/oracle_dev_asan.o" "$SRC"
  run_checked "asan-dev-link" "$TMP/l_adev.out" "$TMP/l_adev.err" \
    "$CC_BIN" -fsanitize=address "$TMP/oracle_dev_asan.o" "$ASAN_LIB" -lm -lpthread -o "$TMP/oracle_dev_asan"
  run_checked "asan-dev" "$TMP/out_adev.txt" "$TMP/err_adev.txt" \
    env ASAN_OPTIONS="$ASAN_OPTS" "$TMP/oracle_dev_asan"
  OUT_ASAN_DEV=$(cat "$TMP/out_adev.txt")
  if [ "$OUT_DEV" != "$OUT_ASAN_DEV" ]; then
    echo "FAIL [pir_diff_oracle]: dev vs asan-dev mismatch!" >&2
    echo "  dev:      $OUT_DEV" >&2
    echo "  asan-dev: $OUT_ASAN_DEV" >&2
    exit 1
  fi

  run_checked "asan-rel-build" "$TMP/b_arel.out" "$TMP/b_arel.err" \
    env PION_CACHE_DIR="$CAS_BASE" "$PIONC" build --release --emit-obj "$TMP/oracle_rel_asan.o" "$SRC"
  run_checked "asan-rel-link" "$TMP/l_arel.out" "$TMP/l_arel.err" \
    "$CC_BIN" -fsanitize=address "$TMP/oracle_rel_asan.o" "$ASAN_LIB" -lm -lpthread -o "$TMP/oracle_rel_asan"
  run_checked "asan-rel" "$TMP/out_arel.txt" "$TMP/err_arel.txt" \
    env ASAN_OPTIONS="$ASAN_OPTS" "$TMP/oracle_rel_asan"
  OUT_ASAN_REL=$(cat "$TMP/out_arel.txt")
  if [ "$OUT_DEV" != "$OUT_ASAN_REL" ]; then
    echo "FAIL [pir_diff_oracle]: dev vs asan-rel mismatch!" >&2
    echo "  dev:      $OUT_DEV" >&2
    echo "  asan-rel: $OUT_ASAN_REL" >&2
    exit 1
  fi
  MODES="${MODES},asan-dev,asan-rel"
fi

# --- Part 2: 3-package workspace cold-source (distinct dir basename) vs warm-.pionstub + concurrent CAS ---
WS_DIR_A="$TMP/ws_alpha_s${SEED}"
WS_DIR_B="$TMP/ws_beta_different_basename_s${SEED}"
"$PY" "$GEN" --mode ws --seed "$SEED" --out "$WS_DIR_A"

CAS_COLD_A="$TMP/cas_ws_cold_a"
CAS_COLD_B_NAT="$TMP/cas_ws_cold_b_nat"
CAS_COLD_B_WASM="$TMP/cas_ws_cold_b_wasm"
CAS_CONC="$TMP/cas_ws_conc"
mkdir -p "$CAS_COLD_A" "$CAS_COLD_B_NAT" "$CAS_COLD_B_WASM" "$CAS_CONC"

# Step 2a: Cold native + Wasm32 builds in CAS_COLD_A populate both native and Wasm32
# CAS entries (.o/.ssa/.pionstub) for core_types and mid_ops so Step 2b's Wasm32 rebuild
# genuinely loads mid_ops from warm .pionstub instead of recompiling it from source.
run_checked "ws-cold-a-native-build" "$TMP/ws_ca.out" "$TMP/ws_ca.err" \
  sh -c 'cd "$1" && PION_CACHE_DIR="$2" "$3" build --release -o "$4" app_main' _ "$WS_DIR_A" "$CAS_COLD_A" "$PIONC" "$TMP/ws_cold_a"
run_checked "ws-cold-a-wasm-build" "$TMP/ws_caw.out" "$TMP/ws_caw.err" \
  sh -c 'cd "$1" && PION_CACHE_DIR="$2" "$3" build --release --target wasm32 -o "$4" app_main' _ "$WS_DIR_A" "$CAS_COLD_A" "$PIONC" "$TMP/ws_cold_a.wasm"
run_checked "ws-cold-a-native" "$TMP/ws_ca_run.out" "$TMP/ws_ca_run.err" "$TMP/ws_cold_a"
WS_OUT_COLD=$(cat "$TMP/ws_ca_run.out")
case "$WS_OUT_COLD" in
  "WS_ORACLE_OK seed=${SEED} tag=done digest="*) ;;
  *)
    echo "FAIL [pir_diff_oracle]: unexpected workspace output: $WS_OUT_COLD" >&2
    exit 1
    ;;
esac

# Step 2b: Touch leaf package app_main so rebuild reads warm .pionstub for core_types/mid_ops.
printf '\n// warm-stub-touch\n' >> "$WS_DIR_A/app_main/src/main.pion"
run_checked "ws-warm-a-native-build" "$TMP/ws_wa.out" "$TMP/ws_wa.err" \
  sh -c 'cd "$1" && PION_CACHE_DIR="$2" "$3" build --release -o "$4" app_main' _ "$WS_DIR_A" "$CAS_COLD_A" "$PIONC" "$TMP/ws_warm_a"
run_checked "ws-warm-a-wasm-build" "$TMP/ws_waw.out" "$TMP/ws_waw.err" \
  sh -c 'cd "$1" && PION_CACHE_DIR="$2" "$3" build --release --target wasm32 -o "$4" app_main' _ "$WS_DIR_A" "$CAS_COLD_A" "$PIONC" "$TMP/ws_warm_a.wasm"

# Step 2c: Copy exact touched workspace to a DIFFERENT parent directory basename and build
# in FRESH EMPTY CAS directories (catches BOTH cold-source vs warm-.pionstub inline divergence
# AND #478 Part 3 EMPTY_SPAN cwd basename leaks).
cp -R "$WS_DIR_A" "$WS_DIR_B"
run_checked "ws-cold-b-native-build" "$TMP/ws_cb.out" "$TMP/ws_cb.err" \
  sh -c 'cd "$1" && PION_CACHE_DIR="$2" "$3" build --release -o "$4" app_main' _ "$WS_DIR_B" "$CAS_COLD_B_NAT" "$PIONC" "$TMP/ws_cold_b"
run_checked "ws-cold-b-wasm-build" "$TMP/ws_cbw.out" "$TMP/ws_cbw.err" \
  sh -c 'cd "$1" && PION_CACHE_DIR="$2" "$3" build --release --target wasm32 -o "$4" app_main' _ "$WS_DIR_B" "$CAS_COLD_B_WASM" "$PIONC" "$TMP/ws_cold_b.wasm"

run_checked "ws-warm-a-native" "$TMP/ws_wa_run.out" "$TMP/ws_wa_run.err" "$TMP/ws_warm_a"
run_checked "ws-cold-b-native" "$TMP/ws_cb_run.out" "$TMP/ws_cb_run.err" "$TMP/ws_cold_b"
WS_OUT_WARM=$(cat "$TMP/ws_wa_run.out")
WS_OUT_COLD_B=$(cat "$TMP/ws_cb_run.out")
if [ "$WS_OUT_COLD" != "$WS_OUT_WARM" ] || [ "$WS_OUT_COLD" != "$WS_OUT_COLD_B" ]; then
  echo "FAIL [pir_diff_oracle]: workspace cold vs warm stdout mismatch!" >&2
  echo "  cold_a: $WS_OUT_COLD" >&2
  echo "  warm_a: $WS_OUT_WARM" >&2
  echo "  cold_b: $WS_OUT_COLD_B" >&2
  exit 1
fi

SHA_WARM=$(file_sha "$TMP/ws_warm_a.wasm")
SHA_COLD_B=$(file_sha "$TMP/ws_cold_b.wasm")
if [ "$SHA_WARM" != "$SHA_COLD_B" ]; then
  echo "FAIL [pir_diff_oracle]: cold-source (distinct dir) vs warm-.pionstub Wasm32 byte mismatch! warm=$SHA_WARM cold=$SHA_COLD_B" >&2
  exit 1
fi

if command -v node >/dev/null 2>&1; then
  run_checked "ws-wasm32" "$TMP/ws_wasm.out" "$TMP/ws_wasm.err" \
    node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP/ws_warm_a.wasm"
  WS_OUT_WASM=$(cat "$TMP/ws_wasm.out")
  if [ "$WS_OUT_COLD" != "$WS_OUT_WASM" ]; then
    echo "FAIL [pir_diff_oracle]: workspace native vs wasm32 stdout mismatch!" >&2
    echo "  native: $WS_OUT_COLD" >&2
    echo "  wasm32: $WS_OUT_WASM" >&2
    exit 1
  fi
fi

# Step 2d: Concurrent cold-CAS smoke test (2 processes racing on a fresh shared CAS).
PION_CACHE_DIR="$CAS_CONC" "$PIONC" build --release --target wasm32 -o "$TMP/ws_conc_1.wasm" "$WS_DIR_A/app_main" >"$TMP/c1.out" 2>"$TMP/c1.err" &
PID1=$!
PION_CACHE_DIR="$CAS_CONC" "$PIONC" build --release --target wasm32 -o "$TMP/ws_conc_2.wasm" "$WS_DIR_A/app_main" >"$TMP/c2.out" 2>"$TMP/c2.err" &
PID2=$!
RC1=0; wait "$PID1" || RC1=$?
RC2=0; wait "$PID2" || RC2=$?
if [ "$RC1" -ne 0 ] || [ "$RC2" -ne 0 ]; then
  echo "FAIL [pir_diff_oracle]: concurrent cold-CAS Wasm32 build failed (rc1=$RC1 rc2=$RC2)" >&2
  cat "$TMP/c1.err" "$TMP/c2.err" >&2
  exit 1
fi
SHA_C1=$(file_sha "$TMP/ws_conc_1.wasm")
SHA_C2=$(file_sha "$TMP/ws_conc_2.wasm")
if [ "$SHA_C1" != "$SHA_COLD_B" ] || [ "$SHA_C2" != "$SHA_COLD_B" ]; then
  echo "FAIL [pir_diff_oracle]: concurrent cold-CAS Wasm32 determinism mismatch! ref=$SHA_COLD_B c1=$SHA_C1 c2=$SHA_C2" >&2
  exit 1
fi

echo "[SUMMARY] pir_diff_oracle modes=$MODES seed=$SEED cases=$CASES ws_wasm_sha=${SHA_COLD_B%????????????????????????????????????????????????} $OUT_DEV"
echo "PASS: pir_diff_oracle (seed=$SEED cases=$CASES modes=$MODES ws_wasm_sha=${SHA_COLD_B%????????????????????????????????????????????????} $OUT_DEV)"
