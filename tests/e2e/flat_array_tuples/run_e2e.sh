#!/bin/sh
# Flat inline `Array[(T0, T1, ...)]` (2..=8 slots, the `val struct` slot rules):
# 1. `hot.pion`: flat element flags in the SSA, and `--profile=alloc,rc` sees no
#    `alloc:tuple` / `alloc:scalar_tuple` / `alloc:flat_unbox` for `push((a, b))`
#    and `let (a, b) = q[i]`, with every allocation freed.
# 2. `adversarial.pion` (POD, RC, packed / unit-enum / Option / Result slots, boxed
#    fallbacks, literal / push / set / get / pop / remove / insert / blit_to /
#    copy / == / swap / reverse / extend / FixedArray / ImmArray / Map / generics /
#    cross-thread deep freeze): same output in dev, --release, ASan+LSan and Wasm32.
# 3. `cache.pion`: fused `let t = agg; q.push(t)` in leaf functions inlined by --release
#    evaluates each aggregate once (the cached function body is never rewritten).
# 4. `regress.pion`: a pure-scalar element escaping through a value-key `Map`
#    lookup argument stays a heap value, and erased generics building
#    `Array[(.., T)]` in enum payloads (recursive ones too) are monomorphized.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/flat_array_tuples"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
CAS_DIR="$TMP_DIR/cas"
export PION_CACHE_DIR="$CAS_DIR/dev"
EXPECT_HOT="rc 12561840 scalar 49955000"
EXPECT_REG="regress mv=1748 esc=268 sum=2685 lst=16 enum=1491"

check() {
  if ! diff -u "$DIR/expected.txt" "$2"; then
    echo "FAIL: flat_array_tuples adversarial $1" >&2
    exit 1
  fi
  echo "flat_array_tuples adversarial $1 ok"
}
check_hot() {
  if [ "$2" != "$EXPECT_HOT" ]; then
    echo "FAIL: flat_array_tuples hot $1: got '$2', expected '$EXPECT_HOT'" >&2
    exit 1
  fi
  echo "flat_array_tuples hot $1 ok"
}
check_reg() {
  if [ "$2" != "$EXPECT_REG" ]; then
    echo "FAIL: flat_array_tuples regress $1: got '$2', expected '$EXPECT_REG'" >&2
    exit 1
  fi
  echo "flat_array_tuples regress $1 ok"
}

# 1. Layout: both hot arrays are flat (16 B stride; RC mask on slot 1 for `(Int, Item)`).
"$PIONC" build --release --emit-ssa "$TMP_DIR/hot.ssa" -o "$TMP_DIR/hot_rel" "$DIR/hot.pion"
python3 -S - "$TMP_DIR/hot.ssa" <<'PY'
import re, sys
ssa = open(sys.argv[1]).read()
def body(name):
    m = re.search(r"function [^\n]*\$[^\s(]*%s\([^\n]*\)\s*\{(.*?)\n\}" % re.escape(name), ssa, re.S)
    assert m, "function %s not found" % name
    return m.group(1)
def has_stack_arr_flags(b, flags_word):
    lines = b.splitlines()
    for i in range(2, len(lines) - 1):
        m = re.match(r" (%t\d+) =l add %t\d+, 16$", lines[i])
        if m and lines[i - 2].endswith(", 8") and lines[i - 1].startswith(" storel ") and not lines[i - 1].startswith(" storel 562962838323201,"):
            if lines[i + 1] == f" storel {flags_word}, {m.group(1)}":
                return True
    return False
for fn, flags in (("rc_pairs", 16 + 2 * 256), ("scalar_pairs", 16)):
    b = body(fn)
    stride, rc_mask = flags & 255, flags >> 8
    flags_word = rc_mask | (stride << 32)
    assert "call $pion_arr_new(" not in b and "alloc8 64" in b and has_stack_arr_flags(b, flags_word), "%s: no stack flat Array[(..)] (flags_word %d):\n%s" % (fn, flags_word, b)
    assert "$pion_alloc_uninit" not in b and "$pion_box" not in b, "%s still boxes a tuple:\n%s" % (fn, b)
print("flat_array_tuples SSA: flat flags and 0 tuple boxes ok")
PY
check_hot "native release" "$("$TMP_DIR/hot_rel")"
check_hot "native dev" "$("$PIONC" run "$DIR/hot.pion")"

PROF_LIB="${PION_RT_PROF_LIB:-$ROOT_DIR/out/libpionrt_prof.a}"
if [ -s "$PROF_LIB" ]; then
  env -u PION_RT_LIB PION_RT_PROF_LIB="$PROF_LIB" PION_CACHE_DIR="$CAS_DIR/prof" \
    "$PIONC" run --profile=alloc,rc --profile-out "$TMP_DIR/hot.prof.json" "$DIR/hot.pion" > /dev/null
  python3 -S - "$TMP_DIR/hot.prof.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
m = d["managed"]
reasons = {}
for r in d.get("alloc_reasons", []):
    reasons[r["reason"]] = r["count"]
bad = {k: v for k, v in reasons.items() if k in ("alloc:tuple", "alloc:scalar_tuple", "alloc:flat_unbox") and v}
assert not bad, "hot.pion still allocates tuples: %s" % bad
assert m["inuse_count"] == 0 and m["alloc_count"] == m["free_count"], "hot.pion leaks: %s" % m
assert m["alloc_count"] < 100, "hot.pion allocates per element: %s" % m
print("flat_array_tuples profile: %d allocs, 0 tuple / flat_unbox, inuse=0 ok" % m["alloc_count"])
PY
  # Cached leaf bodies stay intact: inlined by --release, each `let t = agg; q.push(t)`
  # still builds its strings once (a rewritten cached body evaluated them twice: 604).
  env -u PION_RT_LIB PION_RT_PROF_LIB="$PROF_LIB" PION_CACHE_DIR="$CAS_DIR/prof" \
    "$PIONC" run --profile=alloc --profile-out "$TMP_DIR/cache.prof.json" "$DIR/cache.pion" > "$TMP_DIR/cache.out"
  [ "$(head -n 1 "$TMP_DIR/cache.out")" = "cache 800" ] || { echo "FAIL: cache.pion output $(head -n 1 "$TMP_DIR/cache.out")" >&2; exit 1; }
  python3 -S - "$TMP_DIR/cache.prof.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))["managed"]
assert m["alloc_count"] == 402 and m["inuse_count"] == 0, "cache.pion: expected 402 allocations, 0 in use: %s" % m
print("flat_array_tuples cache: 402 allocs (stack empty arrays, each fused push evaluated once) ok")
PY
else
  echo "NOTE: no libpionrt_prof.a; skipping --profile=alloc,rc"
fi

# 2. Adversarial matrix. Tuples over 8 slots and `dyn Trait` slots stay boxed (flags 1).
SRC="$DIR/adversarial.pion"
"$PIONC" build --release --emit-ssa "$TMP_DIR/adv.ssa" -o "$TMP_DIR/adv_rel" "$SRC"
python3 -S - "$TMP_DIR/adv.ssa" <<'PY'
import re, sys
ssa = open(sys.argv[1]).read()
m = re.search(r"function [^\n]*\$[^\s(]*boxed\([^\n]*\)\s*\{(.*?)\n\}", ssa, re.S)
assert m, "function boxed not found"
b = m.group(1)
assert "call $pion_arr_new(" not in b, "boxed(): unexpected pion_arr_new:\n%s" % b
lines = b.splitlines()
flags = []
for i in range(2, len(lines) - 1):
    mm = re.match(r" (%t\d+) =l add %t\d+, 16$", lines[i])
    if mm and lines[i - 2].endswith(", 8") and lines[i - 1].startswith(" storel ") and not lines[i - 1].startswith(" storel 562962838323201,"):
        fm = re.match(r" storel (\d+), " + re.escape(mm.group(1)) + r"$", lines[i + 1])
        if fm:
            flags.append(fm.group(1))
assert flags == ["1", "1"], "boxed(): expected two stack pointer arrays, got flags %s" % flags
print("flat_array_tuples SSA: >8-slot and dyn tuples stay boxed ok")
PY
"$PIONC" run "$SRC" > "$TMP_DIR/dev.out"
check "native dev" "$TMP_DIR/dev.out"
PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" run --release "$SRC" > "$TMP_DIR/rel.out"
check "native release" "$TMP_DIR/rel.out"
check_reg "native dev" "$("$PIONC" run "$DIR/regress.pion")"
check_reg "native release" "$(PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" run --release "$DIR/regress.pion")"

if command -v node >/dev/null 2>&1; then
  for MODE in "" --release; do
    PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" build $MODE --target wasm32 -o "$TMP_DIR/adv.wasm" "$SRC"
    node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/adv.wasm" > "$TMP_DIR/wasm.out"
    check "wasm32 ${MODE:-dev}" "$TMP_DIR/wasm.out"
    PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" build $MODE --target wasm32 -o "$TMP_DIR/hot.wasm" "$DIR/hot.pion"
    check_hot "wasm32 ${MODE:-dev}" "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/hot.wasm")"
    PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" build $MODE --target wasm32 -o "$TMP_DIR/reg.wasm" "$DIR/regress.pion"
    check_reg "wasm32 ${MODE:-dev}" "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/reg.wasm")"
  done
else
  echo "NOTE: node unavailable; skipping flat_array_tuples Wasm32"
fi

CC_BIN="${CC:-cc}"
ASAN_LIB="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-$TMP_DIR/libpionrt_asan.a}}"
if [ -s "$ASAN_LIB" ] || CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$ASAN_LIB"; then
  # LeakSanitizer is unavailable on Darwin (Apple Clang ASan aborts on detect_leaks=1).
  ASAN_OPTS="detect_leaks=1"
  if [ "$(uname -s)" = "Darwin" ]; then
    ASAN_OPTS="detect_leaks=0"
  fi
  for MODE in "" --release; do
    for P in adversarial hot regress cache; do
      PION_CACHE_DIR="$CAS_DIR/asan" "$PIONC" build $MODE --emit-obj "$TMP_DIR/$P.o" "$DIR/$P.pion"
      "$CC_BIN" -fsanitize=address "$TMP_DIR/$P.o" "$ASAN_LIB" -lm -lpthread -o "$TMP_DIR/${P}_asan"
    done
    ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/adversarial_asan" > "$TMP_DIR/asan.out"
    check "ASan/LSan ${MODE:-dev}" "$TMP_DIR/asan.out"
    check_hot "ASan/LSan ${MODE:-dev}" "$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/hot_asan")"
    check_reg "ASan/LSan ${MODE:-dev}" "$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/regress_asan")"
    [ "$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/cache_asan")" = "cache 800" ] || { echo "FAIL: cache ASan/LSan ${MODE:-dev}" >&2; exit 1; }
  done
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but cc -fsanitize=address is unavailable" >&2
  exit 1
else
  echo "NOTE: cc -fsanitize=address unavailable; skipping flat_array_tuples ASan"
fi

echo "[PASS] flat_array_tuples"
