#!/bin/sh
# Standing multi-seed structural differential oracle fuzzer for Linux stations
# (outside CI's 3-minute budget). Pre-builds libpionrt_asan.a once and reuses it
# across all seeds so each seed runs in ~2 seconds.
#
# Usage:
#   sh scripts/fuzz-pir-oracle.sh <pionc> [num_seeds] [start_seed] [cases_per_seed]
set -eu
PIONC="${1:?usage: fuzz-pir-oracle.sh <pionc> [num_seeds] [start_seed] [cases_per_seed]}"
NUM_SEEDS="${2:-25}"
START_SEED="${3:-1}"
CASES="${4:-16}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

TMP_ASAN=""
cleanup() { [ -z "$TMP_ASAN" ] || rm -rf "$TMP_ASAN"; }
trap cleanup EXIT INT TERM

if [ -z "${PION_RT_ASAN_LIB:-}" ] || [ ! -f "${PION_RT_ASAN_LIB}" ]; then
  TMP_ASAN=$(mktemp -d)
  if CC="${CC:-cc}" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP_ASAN/libpionrt_asan.a" >/dev/null 2>&1; then
    export PION_RT_ASAN_LIB="$TMP_ASAN/libpionrt_asan.a"
  fi
fi

i=0
while [ "$i" -lt "$NUM_SEEDS" ]; do
  seed=$((START_SEED + i))
  PION_ORACLE_SEED="$seed" PION_ORACLE_CASES="$CASES" \
    sh "$ROOT_DIR/tests/e2e/pir_diff_oracle/run_e2e.sh" "$PIONC"
  i=$((i + 1))
done
echo "[PASS] fuzz-pir-oracle.sh: $NUM_SEEDS/$NUM_SEEDS seeds (start=$START_SEED cases=$CASES) all matched!"
