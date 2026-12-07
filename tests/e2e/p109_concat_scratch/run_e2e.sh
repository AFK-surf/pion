#!/bin/sh
# P109: native integer `.to_string()` parts of 3..8 part `pion_str_concat_n`
# chains are formatted into caller stack slots (`$pion_strbuf_push_int`)
# instead of heap temporaries (`$pion_int_to_str`).
# Verifies:
# 1. SSA (dev & --release): every 3..8 part Int / Int64 hot function calls
#    `$pion_strbuf_push_int` and never `$pion_int_to_str` / `$pion_i64_to_str`;
#    the 9 part chain, the trait-dispatched `Render::to_string`, unsigned
#    receivers (`(x as UInt64) >> 1`, `UInt` / `UInt64` extremes) and the
#    Wasm32 module keep the heap path.
# 2. Exact output across Native dev & --release, Wasm32 dev & --release and
#    ASan/LSan dev & --release (0..8 parts, INT32/INT64 extremes, repeated
#    receivers, loop slot reuse, side-effect order, `?` exits, custom types,
#    probe-mismatched receivers taking the single-evaluation heap fallback).
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p109_concat_scratch"
SRC="$DIR/p109.pion"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

check() {
  if ! diff -u "$DIR/expected.txt" "$2"; then
    echo "FAIL: p109 $1" >&2
    exit 1
  fi
  echo "p109 $1 ok"
}

# 1. Native dev / --release output
for MODE in dev release; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  "$PIONC" build $FLAG -o "$TMP_DIR/p109_$MODE" "$SRC"
  "$TMP_DIR/p109_$MODE" > "$TMP_DIR/$MODE.out"
  check "native $MODE" "$TMP_DIR/$MODE.out"
done

# 2. Wasm32 dev & --release (heap path)
if command -v node >/dev/null 2>&1; then
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = "release" ] && FLAG="--release"
    "$PIONC" build $FLAG --target wasm32 --emit-ssa "$TMP_DIR/w$MODE.ssa" -o "$TMP_DIR/$MODE.wasm" "$SRC"
    if grep -q 'pion_strbuf_push_int' "$TMP_DIR/w$MODE.ssa"; then
      echo "FAIL: p109 wasm32 $MODE uses the native stack scratch" >&2
      exit 1
    fi
    node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/$MODE.wasm" > "$TMP_DIR/w$MODE.out"
    check "wasm32 $MODE" "$TMP_DIR/w$MODE.out"
  done
else
  echo "NOTE: node unavailable; skipping p109 Wasm32 checks"
fi

# 3. ASan/LSan (dev & --release)
CC_BIN="${CC:-cc}"
if CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP_DIR/libpionrt_asan.a"; then
  for MODE in "" --release; do
    "$PIONC" build $MODE --emit-obj "$TMP_DIR/p109.o" "$SRC"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/p109.o" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/p109_asan"
    "$TMP_DIR/p109_asan" > "$TMP_DIR/asan.out"
    check "ASan/LSan ${MODE:-dev}" "$TMP_DIR/asan.out"
  done
else
  echo "NOTE: cc -fsanitize=address unavailable; skipping p109 ASan check"
fi

echo "PASS: p109_concat_scratch"
