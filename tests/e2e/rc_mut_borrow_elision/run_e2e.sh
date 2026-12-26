#!/bin/sh
# End-to-end verification for the `mut`-local / `mut`-field RC elisions:
#   1. `hot.pion` (the `make_packet` shapes): `--profile=rc` counts 0 increments
#      in the loop of each of modes a (plain `let mut` argument before one with
#      unknown effects),
#      b (`mut` field passed to a callee that never writes it) and c (`if is` /
#      `match` over a `let mut` local no arm reassigns), with exact checksums.
#   2. Adversarial matrix (`adversarial.pion`): closure-captured locals, aliasing
#      callees, rebinding arms; exact checksum on dev, `--release` and Wasm32, no
#      use-after-free or leak under ASan/LSan (fail closed when
#      PION_REQUIRE_SANITIZERS=1); the cross-package pair `xpkg/` likewise.
#
# Usage: sh tests/e2e/rc_mut_borrow_elision/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
DIR="$ROOT_DIR/tests/e2e/rc_mut_borrow_elision"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
EXPECTED="rc_mut_borrow_elision ok:9163"

echo "=== E2E: rc_mut_borrow_elision ==="

# 1. Zero RC increments on the elided paths.
HOT="$DIR/hot.pion"
"$PIONC" build --release -o "$TMP_DIR/hot" "$HOT"
for M in a b c; do
  OUT="$("$TMP_DIR/hot" "$M" 1000)"
  case "$M" in
    a) WANT="acc=24500" ;;
    b) WANT="acc=13500" ;;
    *) WANT="acc=49000" ;;
  esac
  [ "$OUT" = "$WANT" ] || { echo "FAIL: hot $M checksum ($OUT, expected $WANT)" >&2; exit 1; }
done
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  for M in a b c; do
    for N in 1000 2000; do
      env -u PION_RT_LIB "$PIONC" run --profile=rc --profile-out "$TMP_DIR/prof_${M}_$N.json" "$HOT" -- "$M" "$N" >/dev/null
    done
    python3 -S - "$TMP_DIR/prof_${M}_1000.json" "$TMP_DIR/prof_${M}_2000.json" "$M" <<'PY'
import json, sys
a = json.load(open(sys.argv[1]))["rc"]
b = json.load(open(sys.argv[2]))["rc"]
# Only the set-up outside the loop may retain (the `let mut` initializers): the
# loop body itself runs with zero increments, so doubling the trip count adds none.
assert a["inc"] == b["inc"] and a["inc"] <= 2, f"mode {sys.argv[3]}: RC increments grow with the loop: n=1000 {a}, n=2000 {b}"
print(f"rc_mut_borrow_elision --profile=rc {sys.argv[3]}: OK (loop body 0 inc; total inc={a['inc']} at n=1000 and n=2000)")
PY
  done
  # Cross-package: 50 `peek(c.s, ..)` calls drop their pin (the `@pir-v1` facts
  # say `peek` writes no field), the 50 aliasing `swap_in(c.s, c, ..)` keep it.
  env -u PION_RT_LIB "$PIONC" run --profile=rc --profile-out "$TMP_DIR/prof_xpkg.json" "$DIR/xpkg/app" >/dev/null
  python3 -S - "$TMP_DIR/prof_xpkg.json" <<'PY'
import json, sys
rc = json.load(open(sys.argv[1]))["rc"]
assert rc["inc"] <= 101, f"xpkg: expected at most 101 RC increments (no pin for `peek`), got {rc}"
print(f"rc_mut_borrow_elision --profile=rc xpkg: OK (inc={rc['inc']})")
PY
else
  echo "rc_mut_borrow_elision --profile=rc: SKIP (no libpionrt_prof.a)"
fi

# 2. Adversarial matrix: dev + release.
SRC="$DIR/adversarial.pion"
"$PIONC" build -o "$TMP_DIR/adv_dev" "$SRC"
"$PIONC" build --release -o "$TMP_DIR/adv_rel" "$SRC"
DEV_OUT="$("$TMP_DIR/adv_dev")"
REL_OUT="$("$TMP_DIR/adv_rel")"
echo "rc_mut_borrow_elision -> dev=$DEV_OUT release=$REL_OUT"
[ "$DEV_OUT" = "$EXPECTED" ] || { echo "FAIL: dev output ($DEV_OUT, expected $EXPECTED)" >&2; exit 1; }
[ "$REL_OUT" = "$EXPECTED" ] || { echo "FAIL: release output ($REL_OUT, expected $EXPECTED)" >&2; exit 1; }
XPKG="$DIR/xpkg/app"
XEXPECTED="rc_mut_borrow_elision xpkg ok:11964"
for MODE in dev release; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  "$PIONC" build $FLAG -o "$TMP_DIR/xpkg_$MODE" "$XPKG"
  XOUT="$("$TMP_DIR/xpkg_$MODE")"
  [ "$XOUT" = "$XEXPECTED" ] || { echo "FAIL: xpkg $MODE output ($XOUT, expected $XEXPECTED)" >&2; exit 1; }
done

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
    XA="$TMP_DIR/libxpkg_$MODE.a"
    "$PIONC" build $FLAG --emit-staticlib "$XA" "$XPKG"
    "$CC_BIN" -fsanitize=address -Wl,--whole-archive "$XA" -Wl,--no-whole-archive "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/xpkg_asan_$MODE" 2>/dev/null \
      || "$CC_BIN" -fsanitize=address -Wl,-force_load,"$XA" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/xpkg_asan_$MODE"
    ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/xpkg_asan_$MODE")"
    [ "$ASAN_OUT" = "$XEXPECTED" ] || { echo "FAIL: xpkg asan $MODE mismatch ($ASAN_OUT, expected $XEXPECTED)" >&2; exit 1; }
  done
  echo "rc_mut_borrow_elision ASan/LSan (dev + release): OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "rc_mut_borrow_elision ASan/LSan: SKIP (no PION_RT_ASAN_LIB)"
fi

# 2c. Wasm32 parity.
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/adv.wasm" "$SRC"
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/adv.wasm")"
  [ "$WASM_OUT" = "$EXPECTED" ] || { echo "FAIL: wasm32 mismatch ($WASM_OUT, expected $EXPECTED)" >&2; exit 1; }
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/xpkg.wasm" "$XPKG"
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xpkg.wasm")"
  [ "$WASM_OUT" = "$XEXPECTED" ] || { echo "FAIL: xpkg wasm32 mismatch ($WASM_OUT, expected $XEXPECTED)" >&2; exit 1; }
  echo "rc_mut_borrow_elision Wasm32: OK"
else
  echo "rc_mut_borrow_elision Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E rc_mut_borrow_elision"
