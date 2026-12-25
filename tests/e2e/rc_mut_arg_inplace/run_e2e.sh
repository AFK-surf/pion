#!/bin/sh
# End-to-end verification for in-place `mut` arguments (#811):
#   1. The #811 reproducer (`layered.pion`): `--release` SSA of `leaf` / `mid` /
#      `top` / `flat` holds no `pion_rc_inc` / `pion_rc_dec` (out-of-line or
#      inlined), `main` no increment, `--profile=rc` counts 0 increments, and
#      the checksums of both modes stay exact.
#   2. Adversarial aliasing / rebinding / evaluation-order matrix
#      (`adversarial.pion`): exact checksum on dev, `--release` and Wasm32, no
#      use-after-free or leak under ASan/LSan (fail closed when
#      PION_REQUIRE_SANITIZERS=1).
#
# Usage: sh tests/e2e/rc_mut_arg_inplace/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
DIR="$ROOT_DIR/tests/e2e/rc_mut_arg_inplace"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
EXPECTED="rc_mut_arg_inplace ok:13544"

echo "=== E2E: rc_mut_arg_inplace ==="

# 1. #811 reproducer: zero RC traffic on borrowed / `mut` argument forwarding.
LAY="$DIR/layered.pion"
"$PIONC" build --release --emit-ssa "$TMP_DIR/lay.ssa" -o "$TMP_DIR/lay" "$LAY"
python3 -S - "$TMP_DIR/lay.ssa" <<'PY'
import re, sys
fn = None
cnt = {}
for line in open(sys.argv[1], encoding="utf-8"):
    m = re.match(r'^(?:export )?function .*?\$(\S+?)\(', line)
    if m:
        fn = m.group(1).split("_fn_")[-1]
        cnt[fn] = [0, 0]
        continue
    if line.startswith("}"):
        fn = None
        continue
    if fn is None:
        continue
    if "call $pion_rc_inc(" in line or re.search(r'%_rci_nz_\d+ =', line):
        cnt[fn][0] += 1
    if "call $pion_rc_dec(" in line or re.search(r'%_rcd_nz_\d+ =', line):
        cnt[fn][1] += 1
bad = [f"{f}={cnt.get(f)}" for f in ("leaf", "mid", "top", "flat") if cnt.get(f) != [0, 0]]
if cnt.get("main", [1, 0])[0] != 0:
    bad.append(f"main inc={cnt.get('main')}")
if bad:
    sys.exit("FAIL: RC ops left on #811 forwarding paths: " + ", ".join(bad))
print("rc_mut_arg_inplace #811 SSA: leaf/mid/top/flat 0 inc / 0 dec, main 0 inc")
PY
LAY_L="$("$TMP_DIR/lay" layered 1000)"
LAY_F="$("$TMP_DIR/lay" flat 1000)"
[ "$LAY_L" = "acc=52292" ] && [ "$LAY_F" = "acc=52292" ] || { echo "FAIL: #811 checksum (layered=$LAY_L flat=$LAY_F)" >&2; exit 1; }
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  for M in layered flat; do
    env -u PION_RT_LIB "$PIONC" run --profile=rc --profile-out "$TMP_DIR/prof_$M.json" "$LAY" -- "$M" 1000 >/dev/null
    python3 -S - "$TMP_DIR/prof_$M.json" "$M" <<'PY'
import json, sys
rc = json.load(open(sys.argv[1]))["rc"]
assert rc["inc"] == 0, f"{sys.argv[2]}: expected 0 RC increments for 1000 calls, got {rc}"
print(f"rc_mut_arg_inplace --profile=rc {sys.argv[2]}: OK (inc={rc['inc']}, dec={rc['dec']})")
PY
  done
else
  echo "rc_mut_arg_inplace --profile=rc: SKIP (no libpionrt_prof.a)"
fi

# 2. Adversarial matrix: dev + release.
SRC="$DIR/adversarial.pion"
"$PIONC" build -o "$TMP_DIR/adv_dev" "$SRC"
"$PIONC" build --release -o "$TMP_DIR/adv_rel" "$SRC"
DEV_OUT="$("$TMP_DIR/adv_dev")"
REL_OUT="$("$TMP_DIR/adv_rel")"
echo "rc_mut_arg_inplace -> dev=$DEV_OUT release=$REL_OUT"
[ "$DEV_OUT" = "$EXPECTED" ] || { echo "FAIL: dev output ($DEV_OUT, expected $EXPECTED)" >&2; exit 1; }
[ "$REL_OUT" = "$EXPECTED" ] || { echo "FAIL: release output ($REL_OUT, expected $EXPECTED)" >&2; exit 1; }

# 2b. ASan/LSan.
CC_BIN="${CC:-cc}"
if [ "$(uname -s 2>/dev/null || echo unknown)" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
fi
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = "release" ] && FLAG="--release"
    "$PIONC" build $FLAG --emit-obj "$TMP_DIR/adv_$MODE.o" "$SRC"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/adv_$MODE.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/adv_asan_$MODE"
    ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/adv_asan_$MODE")"
    [ "$ASAN_OUT" = "$EXPECTED" ] || { echo "FAIL: asan $MODE mismatch ($ASAN_OUT, expected $EXPECTED)" >&2; exit 1; }
  done
  echo "rc_mut_arg_inplace ASan/LSan (dev + release): OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "rc_mut_arg_inplace ASan/LSan: SKIP (no PION_RT_ASAN_LIB)"
fi

# 2c. Wasm32 parity.
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/adv.wasm" "$SRC"
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/adv.wasm")"
  [ "$WASM_OUT" = "$EXPECTED" ] || { echo "FAIL: wasm32 mismatch ($WASM_OUT, expected $EXPECTED)" >&2; exit 1; }
  echo "rc_mut_arg_inplace Wasm32: OK"
else
  echo "rc_mut_arg_inplace Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E rc_mut_arg_inplace"
