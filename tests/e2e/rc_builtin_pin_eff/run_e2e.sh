#!/bin/sh
# End-to-end verification for builtin calls reading `mut` RC fields
# (`bo_emit_builtin_pinned_args`: a builtin's release effects gate the pin):
#   1. `hot.pion` (the `PacketKeys::header_aad` shapes: `length`, `blit_to`,
#      `Array.get`, `Map.get`, `StringBuilder.write_string`, chained fields): the
#      dev and `--release` SSA of every `p_*` holds no `pion_rc_inc` /
#      `pion_rc_dec`, `--profile=rc` counts no increment per iteration (doubling
#      the trip count adds none), and the checksum stays exact.
#   2. Adversarial matrix (`adversarial.pion`): `Array.set` / `Map.set` /
#      `clear` / `remove` / `Array.blit_to` releasing the owner of the value
#      read, later arguments rebinding the field or the chain, `let mut`
#      rebinding, >62-arm and or-pattern matches; exact checksum on dev,
#      `--release` and Wasm32 (dev + release), no use-after-free or leak under
#      ASan/LSan (fail closed when PION_REQUIRE_SANITIZERS=1).
#
# Usage: sh tests/e2e/rc_builtin_pin_eff/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
DIR="$ROOT_DIR/tests/e2e/rc_builtin_pin_eff"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
EXPECTED="rc_builtin_pin_eff ok:4069"
HOT_EXPECTED="hot acc=34050 sb=50"

echo "=== E2E: rc_builtin_pin_eff ==="

# 1. Zero RC on the builtin calls of `hot.pion`.
HOT="$DIR/hot.pion"
for MODE in dev release; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  "$PIONC" build $FLAG --emit-ssa "$TMP_DIR/hot_$MODE.ssa" -o "$TMP_DIR/hot_$MODE" "$HOT"
  python3 -S - "$TMP_DIR/hot_$MODE.ssa" "$MODE" <<'PY'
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
want = ("p_len", "p_blit", "p_arr", "p_strs", "p_map", "p_str", "p_sb", "p_chain")
bad = [f"{f}: not found in SSA" for f in want if f not in cnt]
bad += [f"{f}={cnt[f]}" for f in want if f in cnt and cnt[f] != [0, 0]]
if bad:
    sys.exit(f"FAIL ({sys.argv[2]}): RC on builtin `mut`-field reads (inc, dec): " + ", ".join(bad))
print(f"rc_builtin_pin_eff SSA ({sys.argv[2]}): " + ", ".join(want) + ": 0 inc / 0 dec")
PY
  OUT="$("$TMP_DIR/hot_$MODE" 1000)"
  [ "$OUT" = "$HOT_EXPECTED" ] || { echo "FAIL: hot $MODE checksum ($OUT, expected $HOT_EXPECTED)" >&2; exit 1; }
done
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  for N in 1000 2000; do
    env -u PION_RT_LIB "$PIONC" run --profile=rc --profile-out "$TMP_DIR/prof_$N.json" "$HOT" -- "$N" >/dev/null
  done
  python3 -S - "$TMP_DIR/prof_1000.json" "$TMP_DIR/prof_2000.json" <<'PY'
import json, sys
a = json.load(open(sys.argv[1]))["rc"]
b = json.load(open(sys.argv[2]))["rc"]
assert a["inc"] == b["inc"], f"RC increments grow with the loop: n=1000 {a}, n=2000 {b}"
print(f"rc_builtin_pin_eff --profile=rc: OK (loop body 0 inc; total inc={a['inc']} at n=1000 and n=2000)")
PY
else
  echo "rc_builtin_pin_eff --profile=rc: SKIP (no libpionrt_prof.a)"
fi

# 2. Adversarial matrix: dev + release.
SRC="$DIR/adversarial.pion"
"$PIONC" build -o "$TMP_DIR/adv_dev" "$SRC"
"$PIONC" build --release -o "$TMP_DIR/adv_rel" "$SRC"
DEV_OUT="$("$TMP_DIR/adv_dev")"
REL_OUT="$("$TMP_DIR/adv_rel")"
echo "rc_builtin_pin_eff -> dev=$DEV_OUT release=$REL_OUT"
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
    for P in adv hot; do
      S="$SRC"; WANT="$EXPECTED"
      [ "$P" = "hot" ] && { S="$HOT"; WANT="$HOT_EXPECTED"; }
      "$PIONC" build $FLAG --emit-obj "$TMP_DIR/${P}_$MODE.o" "$S"
      "$CC_BIN" -fsanitize=address "$TMP_DIR/${P}_$MODE.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/${P}_asan_$MODE"
      ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/${P}_asan_$MODE")"
      [ "$ASAN_OUT" = "$WANT" ] || { echo "FAIL: asan $P $MODE mismatch ($ASAN_OUT, expected $WANT)" >&2; exit 1; }
    done
  done
  echo "rc_builtin_pin_eff ASan/LSan (dev + release, adversarial + hot): OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "rc_builtin_pin_eff ASan/LSan: SKIP (no PION_RT_ASAN_LIB)"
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
  echo "rc_builtin_pin_eff Wasm32 (dev + release): OK"
else
  echo "rc_builtin_pin_eff Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E rc_builtin_pin_eff"
