#!/bin/sh
# End-to-end verification for last-use moves into `let` aggregates
# (`struct` / enum constructor / tuple / array literal, nested; and their `push`):
#   1. `hot.pion`: under `--profile=rc` the loop body of mode a (nested
#      `Leaf::A(s)` -> `Cell` -> `Outer::Wrap` -> `[c]` chain) and of mode b
#      (`let t = (i, mk(i)); q.push(t)`) retains nothing, and mode c
#      (`Pair::{ x: dead, y: live }` with `live` used afterwards) retains
#      exactly once per iteration (`live`), with exact checksums.
#   2. Adversarial matrix (`adversarial.pion`): duplicate uses, field reads,
#      outliving borrows, `if` branches, outer locals stored in a loop, `let mut`,
#      or-patterns, untyped `Ok(..)`, early `return` / `break`, string concat,
#      closure captures, shadowing, nested tuples / arrays, self-mentioning `push`,
#      untyped `Ok(..)` / `Err(..)` / `None` locals returned twice in one array / tuple:
#      exact checksum on dev, `--release` and Wasm32, and no use-after-free,
#      double free or leak under ASan/LSan (fail closed when PION_REQUIRE_SANITIZERS=1).
#
# Usage: sh tests/e2e/rc_last_use_move/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
DIR="$ROOT_DIR/tests/e2e/rc_last_use_move"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
EXPECTED="rc_last_use_move ok:1938"

echo "=== E2E: rc_last_use_move ==="

# 1. Retains per loop iteration on the moved paths.
HOT="$DIR/hot.pion"
"$PIONC" build --release -o "$TMP_DIR/hot" "$HOT"
for M in a b c; do
  OUT="$("$TMP_DIR/hot" "$M" 1000)"
  case "$M" in
    a) WANT="acc=3997" ;;
    b) WANT="acc=1004" ;;
    *) WANT="acc=11676" ;;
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
m = sys.argv[3]
# 1000 more iterations: mode c keeps one retain per iteration for `live`, a and b none.
want = 1000 if m == "c" else 0
got = b["inc"] - a["inc"]
assert got == want, f"mode {m}: {got} RC increments per 1000 iterations (expected {want}): n=1000 {a}, n=2000 {b}"
print(f"rc_last_use_move --profile=rc {m}: OK ({got} inc per 1000 iterations; total inc={a['inc']} at n=1000)")
PY
  done
else
  echo "rc_last_use_move --profile=rc: SKIP (no libpionrt_prof.a)"
fi

# 2. Adversarial matrix: dev + release.
SRC="$DIR/adversarial.pion"
"$PIONC" build -o "$TMP_DIR/adv_dev" "$SRC"
"$PIONC" build --release -o "$TMP_DIR/adv_rel" "$SRC"
DEV_OUT="$("$TMP_DIR/adv_dev")"
REL_OUT="$("$TMP_DIR/adv_rel")"
echo "rc_last_use_move -> dev=$DEV_OUT release=$REL_OUT"
[ "$DEV_OUT" = "$EXPECTED" ] || { echo "FAIL: dev output ($DEV_OUT, expected $EXPECTED)" >&2; exit 1; }
[ "$REL_OUT" = "$EXPECTED" ] || { echo "FAIL: release output ($REL_OUT, expected $EXPECTED)" >&2; exit 1; }

# 2b. ASan/LSan (both programs).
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
    "$PIONC" build $FLAG --emit-obj "$TMP_DIR/hot_$MODE.o" "$HOT"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/hot_$MODE.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/hot_asan_$MODE"
    for M in a b c; do
      ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/hot_asan_$MODE" "$M" 50 >/dev/null
    done
  done
  echo "rc_last_use_move ASan/LSan (dev + release): OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "rc_last_use_move ASan/LSan: SKIP (no PION_RT_ASAN_LIB)"
fi

# 2c. Wasm32 parity.
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/adv.wasm" "$SRC" 2>/dev/null
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/adv.wasm")"
  [ "$WASM_OUT" = "$EXPECTED" ] || { echo "FAIL: wasm32 mismatch ($WASM_OUT, expected $EXPECTED)" >&2; exit 1; }
  echo "rc_last_use_move Wasm32: OK"
else
  echo "rc_last_use_move Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E rc_last_use_move"
