#!/usr/bin/env bash
# Canonical QBE backend regression gate for AFK-surf/pion.
# Runs all 26 QBE contract, fuzz & codegen E2E suites so no suite is omitted when changing vendor/qbe/.
# Usage: bash scripts/test-qbe-gate.sh [repo-root] [pionc-path]
set -euo pipefail

WT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
PIONC="${2:-$WT/out/pionc2}"
QBE="${PION_QBE:-$WT/out/qbe}"

if [[ ! -x "$QBE" ]]; then
  echo "FAIL: QBE binary not found at $QBE (run scripts/build-qbe.sh first)" >&2
  exit 2
fi
if [[ ! -x "$PIONC" ]]; then
  echo "FAIL: pionc binary not found at $PIONC (run scripts/bootstrap.sh or pass [pionc-path])" >&2
  exit 2
fi

export PION_QBE="$QBE"

SUITES=(
  "tests/e2e/p68b_qbe_caddr_cast/run_e2e.sh"
  "tests/e2e/p78_qbe_arm64_bigframe_spill/run_e2e.sh"
  "tests/e2e/p90_qbe_far_branch_rega/run_e2e.sh"
  "tests/e2e/p98_section_gc/run_e2e.sh"
  "tests/e2e/p100_qbe_soundness/run_e2e.sh"
  "tests/e2e/p102_qbe_codegen_opts/run_e2e.sh"
  "tests/e2e/p105_arm64_spill_pairs/run_e2e.sh"
  "tests/e2e/p111_arm64_addr_opts/run_e2e.sh"
  "tests/e2e/p113_amd64_fp_dep_and_cvt_width/run_e2e.sh"
  "tests/e2e/p114_qbe_jtbl_edge_spill/run_e2e.sh"
  "tests/e2e/p117_qbe_counted_loop_unroll/run_e2e.sh"
  "tests/e2e/p118_qbe_jtbl_idx_and_widecmp/run_e2e.sh"
  "tests/e2e/p119_amd64_fp_rhs_load_fold/run_e2e.sh"
  "tests/e2e/p120_win64_xmm_callee_saved/run_e2e.sh"
  "tests/e2e/p122_arm64_guarded_dispatch/run_e2e.sh"
  "tests/e2e/p124_arm64_win/run_e2e.sh"
  "tests/e2e/p124_counted_array_length/run_e2e.sh"
  "tests/e2e/p160_qbe_spill_slot_color/run_e2e.sh"
  "tests/e2e/p161_qbe_weak_rodata/run_e2e.sh"
  "tests/e2e/p162_qbe_leaf_tco/run_e2e.sh"
  "tests/e2e/p163_qbe_tail_merge_tbz/run_e2e.sh"
  "tests/e2e/p164_qbe_arm64_rc_stubs_bti/run_e2e.sh"
  "tests/e2e/p165_qbe_amd64_rc_stubs/run_e2e.sh"
  "tests/e2e/p_threaded_jtbl/run_e2e.sh"
)

TOTAL=$(( ${#SUITES[@]} + 2 ))
echo "=== [1/${TOTAL}] tests/qbe_contract/run.sh ==="
sh "$WT/tests/qbe_contract/run.sh" "$QBE"

idx=2
for s in "${SUITES[@]}"; do
  echo "=== [${idx}/${TOTAL}] ${s} ==="
  sh "$WT/$s" "$PIONC"
  idx=$((idx + 1))
done

echo "=== [${idx}/${TOTAL}] scripts/test-fuzz-qbe.sh ==="
bash "$WT/scripts/test-fuzz-qbe.sh" "$QBE"

echo "ALL ${TOTAL} QBE CONTRACT, FUZZ & E2E SUITES PASSED!"
