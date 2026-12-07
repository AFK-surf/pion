#!/bin/sh
# Large-corpus standing differential fuzz driver for Pion PIR correctness oracle.
# Runs `tests/e2e/pir_diff_oracle/run_e2e.sh` across many seeds (default 25) to
# stress dev / release / wasm32 / ASan(+LSan) parity and cold-source vs
# warm-.pionstub + concurrent cold-CAS byte parity outside CI's 3-minute budget.
set -eu

PIONC="${1:?usage: fuzz-pir-oracle.sh <pionc> [num_seeds]}"
NUM_SEEDS="${2:-${PION_FUZZ_SEEDS:-25}}"
START_SEED="${PION_FUZZ_START_SEED:-1}"
CASES="${PION_ORACLE_CASES:-16}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

i=0
while [ "$i" -lt "$NUM_SEEDS" ]; do
  S=$((START_SEED + i))
  PION_ORACLE_SEED="$S" PION_ORACLE_CASES="$CASES" \
    sh "$ROOT_DIR/tests/e2e/pir_diff_oracle/run_e2e.sh" "$PIONC"
  i=$((i + 1))
done
echo "[PASS] fuzz-pir-oracle.sh: $NUM_SEEDS/$NUM_SEEDS seeds (start=$START_SEED cases=$CASES) all matched!"
