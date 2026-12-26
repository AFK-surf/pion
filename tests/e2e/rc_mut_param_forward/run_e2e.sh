#!/bin/sh
# End-to-end verification for `mut` parameters forwarded through several layers
# and for borrowed lets passed beside them:
#   1. `fwd.pion`: the dev and `--release` SSA of every middle layer (`b_mid`,
#      `b_top`, `s_mid`, `s_top`, `t_mid`, `t_top`, `f_mid`, `f_top`) holds no
#      `pion_rc_inc` / `pion_rc_dec` and no temp `alloc8 8` slot. Both modes
#      keep the exact checksum. Across the whole program, `--profile=rc` counts
#      1000 increments per 1000 iterations (1000 in m_mid; t_leaf moves its fresh slice into st.buf).
#   2. Adversarial aliasing / rebinding / field-overwrite matrix
#      (`adversarial.pion`): exact checksum on dev, `--release` and Wasm32
#      (dev + release), no use-after-free or leak under ASan/LSan (fail closed
#      when PION_REQUIRE_SANITIZERS=1).
#
# Usage: sh tests/e2e/rc_mut_param_forward/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
DIR="$ROOT_DIR/tests/e2e/rc_mut_param_forward"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
EXPECTED="rc_mut_param_forward ok:5729"
FWD_EXPECTED="fwd acc=27793353 s=p-994 n=499500"

echo "=== E2E: rc_mut_param_forward ==="

# 1. Zero RC / temp slots on the forwarding layers.
FWD="$DIR/fwd.pion"
for MODE in dev release; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  "$PIONC" build $FLAG --emit-ssa "$TMP_DIR/fwd_$MODE.ssa" -o "$TMP_DIR/fwd_$MODE" "$FWD"
  python3 -S - "$TMP_DIR/fwd_$MODE.ssa" "$MODE" <<'PY'
import re, sys
fn = None
cnt = {}
for line in open(sys.argv[1], encoding="utf-8"):
    m = re.match(r'^(?:export )?function .*?\$(\S+?)\(', line)
    if m:
        fn = m.group(1).split("_fn_")[-1]
        cnt[fn] = [0, 0, 0]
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
    if re.search(r'=l alloc8 8$', line.strip()):
        cnt[fn][2] += 1
want = ("b_mid", "b_top", "s_mid", "s_top", "t_mid", "t_top", "f_mid", "f_top")
# Every layer (and `m_mid`) must stay out of line: a missing one would go unchecked.
bad = [f"{f}: not found in SSA" for f in want + ("m_mid",) if f not in cnt]
bad += [f"{f}={cnt[f]}" for f in want if f in cnt and cnt[f] != [0, 0, 0]]
# `m_mid` (dev; `--release` expands each RC op inline into fast and slow paths,
# and the profile below counts that build): only the scrutinee pin, one
# increment released on each arm's exit; the match binding beside `mut buf`
# borrows from it.
if sys.argv[2] == "dev" and "m_mid" in cnt and (cnt["m_mid"][0] != 1 or cnt["m_mid"][2] != 0):
    bad.append(f"m_mid={cnt['m_mid']} (expected exactly the scrutinee pin: inc=1, no temp slot)")
if bad:
    sys.exit(f"FAIL ({sys.argv[2]}): RC / temp slots on forwarding layers (inc, dec, alloc8): " + ", ".join(bad))
print(f"rc_mut_param_forward SSA ({sys.argv[2]}): " + ", ".join(want) + ": 0 inc / 0 dec / 0 temp slot")
PY
  OUT="$("$TMP_DIR/fwd_$MODE" 1000)"
  [ "$OUT" = "$FWD_EXPECTED" ] || { echo "FAIL: fwd $MODE checksum ($OUT, expected $FWD_EXPECTED)" >&2; exit 1; }
done
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  for N in 1000 2000; do
    env -u PION_RT_LIB "$PIONC" run --profile=rc --profile-out "$TMP_DIR/prof_$N.json" "$FWD" -- "$N" >/dev/null
  done
  python3 -S - "$TMP_DIR/prof_1000.json" "$TMP_DIR/prof_2000.json" <<'PY'
import json, sys
a = json.load(open(sys.argv[1]))["rc"]
b = json.load(open(sys.argv[2]))["rc"]
# Per 1000 iterations, m_mid pins the scrutinee 1000 times because m_leaf
# can overwrite ks.eng. Every fifth call to t_leaf moves the fresh result of
# b.slice(0, 4) into st.buf without an extra retain. The receiver snapshot
# borrows st across the slice and store. The string rebind in s_leaf,
# the borrowed aad in f_mid and the match binding in m_mid add no increments.
assert b["inc"] - a["inc"] == 1000, f"expected 1000 increments per 1000 iterations: n=1000 {a}, n=2000 {b}"
print(f"rc_mut_param_forward --profile=rc: OK (1000 inc per 1000 iterations; inc={a['inc']} at n=1000, {b['inc']} at n=2000)")
PY
else
  echo "rc_mut_param_forward --profile=rc: SKIP (no libpionrt_prof.a)"
fi

# 2. Adversarial matrix: dev + release.
SRC="$DIR/adversarial.pion"
"$PIONC" build -o "$TMP_DIR/adv_dev" "$SRC"
"$PIONC" build --release -o "$TMP_DIR/adv_rel" "$SRC"
DEV_OUT="$("$TMP_DIR/adv_dev")"
REL_OUT="$("$TMP_DIR/adv_rel")"
echo "rc_mut_param_forward -> dev=$DEV_OUT release=$REL_OUT"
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
    for P in adv fwd; do
      S="$SRC"; WANT="$EXPECTED"
      [ "$P" = "fwd" ] && { S="$FWD"; WANT="$FWD_EXPECTED"; }
      "$PIONC" build $FLAG --emit-obj "$TMP_DIR/${P}_$MODE.o" "$S"
      "$CC_BIN" -fsanitize=address "$TMP_DIR/${P}_$MODE.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/${P}_asan_$MODE"
      ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/${P}_asan_$MODE")"
      [ "$ASAN_OUT" = "$WANT" ] || { echo "FAIL: asan $P $MODE mismatch ($ASAN_OUT, expected $WANT)" >&2; exit 1; }
    done
  done
  echo "rc_mut_param_forward ASan/LSan (dev + release, adversarial + fwd): OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "rc_mut_param_forward ASan/LSan: SKIP (no PION_RT_ASAN_LIB)"
fi

# 2c. Wasm32 parity (dev + release).
if command -v node >/dev/null 2>&1; then
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = "release" ] && FLAG="--release"
    "$PIONC" build $FLAG --target wasm32 -o "$TMP_DIR/adv_$MODE.wasm" "$SRC"
    WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/adv_$MODE.wasm")"
    [ "$WASM_OUT" = "$EXPECTED" ] || { echo "FAIL: wasm32 $MODE mismatch ($WASM_OUT, expected $EXPECTED)" >&2; exit 1; }
  done
  echo "rc_mut_param_forward Wasm32 (dev + release): OK"
else
  echo "rc_mut_param_forward Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E rc_mut_param_forward"
