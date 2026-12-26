#!/bin/sh
# P109: native string `+` chains of 2..64 parts holding built-in `Int` /
# `Int64` `.to_string()` parts call `$pion_str_concat_mix`, which formats those
# integers itself, instead of heap temporaries (`$pion_int_to_str`).
# Verifies:
# 1. SSA (dev & --release): the 3..9 part chains, the decimal-width probes and
#    the 64-part chain (its last part an integer: mask bit 63) call
#    `$pion_str_concat_mix` and neither `$pion_int_to_str` nor
#    `$pion_strbuf_push_int`; the 65-part chain takes the span path
#    (`$pion_str_concat_spans` + stack `$pion_strbuf_push_int`), still with
#    no heap temporary.
# 2. Exact output across Native dev & --release, Wasm32 dev & --release (the
#    heap path) and ASan/LSan dev & --release: 0..64 parts, every decimal width
#    from 1 to 19 digits with and without a sign, INT32/INT64 extremes,
#    repeated receivers, loop slot reuse, side-effect order, `?` exits, custom
#    types, unsigned and probe-mismatched receivers taking the heap path.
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

# 1b. Native SSA: which chains take the mixed concatenation
for MODE in dev release; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  "$PIONC" build $FLAG --emit-ssa "$TMP_DIR/n$MODE.ssa" -o "$TMP_DIR/n$MODE.bin" "$SRC"
  python3 -S - "$TMP_DIR/n$MODE.ssa" "$MODE" <<'PY'
import re, sys
ssa = open(sys.argv[1]).read()
def body(name):
    m = re.search(r"function [^\n]*\$pion_fn_" + name + r"\(.*?\n}\n", ssa, re.S)
    assert m, f"p109 {sys.argv[2]}: no function {name} in SSA"
    return m.group(0)
outlined = {"hot3": 3, "hot4": 4, "hot5": 5, "widths64": 5, "widths32": 3}
for name in ("hot3", "hot4", "hot5", "hot6", "hot7", "hot8", "same_recv", "wide9", "widths64", "widths32", "wide64"):
    b = body(name)
    if name in outlined:
        n = outlined[name]
        assert f"call $__pion_str_m{n}(" in b, f"p109 {sys.argv[2]}: {name} must call $__pion_str_m{n}:\n{b}"
        assert f"function l $__pion_str_m{n}(" in ssa and f"call $pion_str_concat_mix(l {n}, l %s, l %m)" in ssa, f"p109 {sys.argv[2]}: missing helper $__pion_str_m{n}"
    else:
        assert "call $pion_str_concat_mix(" in b, f"p109 {sys.argv[2]}: {name} must call pion_str_concat_mix:\n{b}"
    for bad in ("$pion_int_to_str(", "$pion_strbuf_push_int(", "$pion_str_concat_n("):
        assert bad not in b, f"p109 {sys.argv[2]}: {name} must not call {bad}:\n{b}"
w64 = body("wide64")
assert "call $pion_str_concat_mix(l 64, " in w64 and ", l -6148914691236517206)" in w64, f"p109 {sys.argv[2]}: wide64 mask (odd bits up to 63):\n{w64}"
w65 = body("wide65")
assert "pion_str_concat_mix" not in w65 and "call $pion_str_concat_spans(l 65," in w65 and "call $pion_strbuf_push_int(" in w65 and "$pion_int_to_str(" not in w65, f"p109 {sys.argv[2]}: wide65 must take the span path:\n{w65}"
print(f"p109 SSA {sys.argv[2]} ok")
PY
done

# 2. Wasm32 dev & --release (heap path)
if command -v node >/dev/null 2>&1; then
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = "release" ] && FLAG="--release"
    "$PIONC" build $FLAG --target wasm32 --emit-ssa "$TMP_DIR/w$MODE.ssa" -o "$TMP_DIR/$MODE.wasm" "$SRC"
    if grep -q 'pion_strbuf_push_int\|pion_str_concat_mix\|\$__pion_str_' "$TMP_DIR/w$MODE.ssa"; then
      echo "FAIL: p109 wasm32 $MODE uses a native-only concatenation" >&2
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
