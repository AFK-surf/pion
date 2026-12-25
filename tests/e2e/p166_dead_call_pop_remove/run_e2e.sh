#!/bin/sh
# E2E: dead-return LSCall clearing + Array.pop/remove discard & non-escaping
# stack-slot fast paths (Native dev/release, OOB panic, Wasm32, ASan/LSan,
# --profile=alloc,rc zero-alloc loop check).
#
# Usage: sh tests/e2e/p166_dead_call_pop_remove/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$HERE/../../.." && pwd)"
SRC="$HERE/p166.pion"
PROF_SRC="$HERE/p166_prof.pion"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
CC_BIN="${CC:-cc}"

echo "=== E2E: p166_dead_call_pop_remove ==="
"$PIONC" build --emit-ssa "$TMP_DIR/dev.ssa" -o "$TMP_DIR/dev" "$SRC"
"$PIONC" build --release -o "$TMP_DIR/rel" "$SRC"
DEV_OUT="$("$TMP_DIR/dev")"
REL_OUT="$("$TMP_DIR/rel")"
case "$DEV_OUT" in
  "p166_ok sum="*) ;;
  *) echo "FAIL: bad dev output: $DEV_OUT" >&2; exit 1 ;;
esac
[ "$DEV_OUT" = "$REL_OUT" ] || { echo "FAIL: dev ($DEV_OUT) != rel ($REL_OUT)" >&2; exit 1; }
WANT="$DEV_OUT"
echo "p166 dev/release: OK ($WANT)"

# Discarded remove(oob) must still panic.
cat > "$TMP_DIR/oob.pion" <<'EOF'
pub fn main(w : World) -> Int {
  let a : Array[Int] = [1, 2]
  ignore(a.remove(2))
  io_println(w, "BAD_NO_PANIC")
  0
}
EOF
"$PIONC" build -o "$TMP_DIR/oob" "$TMP_DIR/oob.pion"
OOB_RC=0
OOB_OUT="$("$TMP_DIR/oob" 2>&1)" || OOB_RC=$?
[ "$OOB_RC" -ne 0 ] && ! printf '%s' "$OOB_OUT" | grep -q 'BAD_NO_PANIC' && printf '%s' "$OOB_OUT" | grep -qiE 'out of bounds|panic' || {
  echo "FAIL: discarded remove(oob) did not panic with OOB message (rc=$OOB_RC): $OOB_OUT" >&2
  exit 1
}
echo "p166 discarded remove OOB panic: OK (rc=$OOB_RC)"

# ASan/LSan (0 leaks)
UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
fi
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
for m in "" --release; do
  if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
    "$PIONC" build $m --emit-obj "$TMP_DIR/p166.o" "$SRC"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/p166.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/p166_asan"
    OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/p166_asan")"
    [ "$OUT" = "$WANT" ] || { echo "FAIL: asan ${m:-dev} output ($OUT)" >&2; exit 1; }
    echo "p166 ASan/LSan ${m:-dev}: OK"
  elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
    echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
    exit 1
  fi
done

# Wasm32 dev/release parity
if command -v node >/dev/null 2>&1; then
  for m in "" --release; do
    "$PIONC" build $m --target wasm32 -o "$TMP_DIR/p166.wasm" "$SRC"
    OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/p166.wasm")"
    [ "$OUT" = "$WANT" ] || { echo "FAIL: wasm32 ${m:-dev} output ($OUT)" >&2; exit 1; }
  done
  echo "p166 Wasm32 dev/release: OK"
else
  echo "p166 Wasm32: SKIP (no node)"
fi

# --profile=alloc,rc: 10,000-iteration loop does 0 managed heap allocs & inuse == 0
PROF_LIB="${PION_RT_PROF_LIB:-$ROOT_DIR/out/libpionrt_prof.a}"
if [ -s "$PROF_LIB" ]; then
  env -u PION_RT_LIB PION_RT_PROF_LIB="$PROF_LIB" \
    "$PIONC" run --profile=alloc,rc --profile-out "$TMP_DIR/p166_prof.json" "$PROF_SRC" > "$TMP_DIR/prof.out"
  grep -q '^prof_ok ' "$TMP_DIR/prof.out" || { echo "FAIL: bad prof output" >&2; exit 1; }
  python3 -S - "$TMP_DIR/p166_prof.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))["managed"]
assert m["inuse_count"] == 0 and m["alloc_count"] == m["free_count"], f"leak in p166_prof: {m}"
# Only the 2 arrays + their 2 initial backing buffers (4 allocations total across 10,000 iterations).
assert m["alloc_count"] <= 4, f"unexpected heap allocs in 10k loop: {m}"
print("p166 profile=alloc,rc: OK (alloc=%d free=%d inuse=%d)" % (m["alloc_count"], m["free_count"], m["inuse_count"]))
PY
  env -u PION_RT_LIB PION_RT_PROF_LIB="$PROF_LIB" \
    "$PIONC" run --profile=alloc,rc --profile-out "$TMP_DIR/p166_main_prof.json" "$SRC" > /dev/null
  python3 -S - "$TMP_DIR/p166_main_prof.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))["managed"]
assert m["inuse_count"] == 0 and m["alloc_count"] == m["free_count"], f"leak in p166 main: {m}"
print("p166 main profile=alloc,rc: OK (alloc=%d free=%d inuse=%d)" % (m["alloc_count"], m["free_count"], m["inuse_count"]))
PY
else
  echo "p166 profile=alloc,rc: SKIP (no libpionrt_prof.a)"
fi

echo "PASS: p166_dead_call_pop_remove"
