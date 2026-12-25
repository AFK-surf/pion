#!/bin/sh
# Loop-invariant view headers and loop bounds-check elimination
# (`pir_hoist_loop_arr_hdrs`, `pir_try_emit_while_bce`), and the writable-`Bytes`
# fast loop of `b[i] = v`.
#   1. app (+ package vkern) prints expected.txt on native dev, --release,
#      ASan/LSan and Wasm32: BytesView / ImmBytesView / StrView byte loops,
#      read_u64_be / read_i32_le loops, a view in a struct field, nested
#      subviews, empty views, a view of a `Bytes` written and `take_imm`-ed
#      inside the loop, and a `let mut` view rebound inside the loop.
#   2. Each out-of-range loop (cases.txt: past the end, negative start, empty
#      view, INT_MIN / INT_MAX starts, an 8-byte read one byte short) panics
#      with its exact index and length on native dev and --release (two of them
#      on Wasm32), and `b[i] = v` on a read-only mmap `Bytes` keeps its panic.
#   3. --release SSA: the fast loop of every kernel has no `$pion_panic_oob`,
#      the versioned `b[i] = v` fast loop no read-only `Bytes` test; the
#      rebound view keeps its checks.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/view_bce_hoist"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
fail() { echo "FAIL: $*" >&2; exit 1; }
WANT="$(cat "$DIR/expected.txt")"
echo "=== view_bce_hoist: view header hoisting + loop BCE ==="

# --- 1. outputs -------------------------------------------------------------------
PION_KEEP_NATIVE_SSA=1 "$PIONC" build --release -o "$TMP_DIR/app_rel" "$DIR/app"
cat "$PION_CACHE_DIR"/ssa/*.ssa > "$TMP_DIR/app.ssa" 2>/dev/null || true
"$PIONC" build -o "$TMP_DIR/app_dev" "$DIR/app"
for M in dev rel; do
  OUT="$("$TMP_DIR/app_$M")"
  [ "$OUT" = "$WANT" ] || fail "native $M printed '$OUT'"
done
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  case "$(uname -s)" in
    Darwin) ASAN_OPTS="detect_leaks=0:halt_on_error=1" ;;
    *) ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}" ;;
  esac
  for FLAG in "" --release; do
    A="$TMP_DIR/libapp.a"
    "$PIONC" build $FLAG --emit-staticlib "$A" "$DIR/app"
    "${CC:-cc}" -fsanitize=address -Wl,--whole-archive "$A" -Wl,--no-whole-archive "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/app_asan" 2>/dev/null \
      || "${CC:-cc}" -fsanitize=address -Wl,-force_load,"$A" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/app_asan"
    OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/app_asan")"
    [ "$OUT" = "$WANT" ] || fail "ASan $FLAG printed '$OUT'"
  done
  ASAN_NOTE=", ASan/LSan"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  fail "PION_REQUIRE_SANITIZERS=1 but no ASan runtime archive"
else
  ASAN_NOTE=""
fi
HAVE_NODE=0
if command -v node >/dev/null 2>&1; then
  HAVE_NODE=1
  for FLAG in "" --release; do
    "$PIONC" build $FLAG --target wasm32 -o "$TMP_DIR/app.wasm" "$DIR/app"
    OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/app.wasm")"
    [ "$OUT" = "$WANT" ] || fail "wasm32 $FLAG printed '$OUT'"
  done
fi
echo "1. checksums: native dev, --release$ASAN_NOTE$( [ $HAVE_NODE = 1 ] && echo ', Wasm32') = expected.txt -> OK"

# --- 2. out-of-range loops and read-only Bytes ------------------------------------
N=0
while read -r CASE IDX LEN; do
  for M in dev rel; do
    ERR="$(sh -c '"$0" "$1" 2>&1; echo "rc=$?"' "$TMP_DIR/app_$M" "$CASE" 2>/dev/null)"
    RC=${ERR##*rc=}
    if [ "$RC" -eq 0 ] || ! printf '%s' "$ERR" | grep -qF "index ${IDX} out of bounds (len ${LEN})"; then
      fail "native $M case $CASE (index $IDX, len $LEN): rc=$RC $ERR"
    fi
  done
  N=$((N + 1))
done < "$DIR/cases.txt"
for M in dev rel; do
  ERR="$(sh -c '"$0" ro_set "$1" 2>&1; echo "rc=$?"' "$TMP_DIR/app_$M" "$TMP_DIR/ro.bin" 2>/dev/null)"
  RC=${ERR##*rc=}
  [ "$RC" -ne 0 ] && printf '%s' "$ERR" | grep -qF "cannot mutate read-only mmap Bytes" || fail "native $M ro_set: rc=$RC $ERR"
done
if [ $HAVE_NODE = 1 ]; then
  for C in "bv_end 32 32" "u64_end 25 32"; do
    set -- $C
    set +e
    ERR="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/app.wasm" "$1" 2>&1)"
    RC=$?
    set -e
    [ "$RC" -ne 0 ] && printf '%s' "$ERR" | grep -qF "idx=$2, len=$3" || fail "wasm32 case $1: rc=$RC $ERR"
  done
fi
echo "2. $N out-of-range loops panic with exact index / length (native dev + --release), read-only mmap b[i] = v panics -> OK"

# --- 3. --release SSA ---------------------------------------------------------------
[ -s "$TMP_DIR/app.ssa" ] || fail "no native SSA kept in $PION_CACHE_DIR/ssa"
python3 -SE - "$TMP_DIR/app.ssa" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
fns = {}
for m in re.finditer(r"^(?:export )?function [^$]*\$(\S+?)\(.*?^}", s, re.M | re.S):
    fns[m.group(1)] = m.group(0)
def body(name):
    hits = [b for n, b in fns.items() if n.endswith("_fn_" + name)]
    if len(hits) != 1:
        sys.exit("FAIL: %d SSA functions named *_fn_%s" % (len(hits), name))
    return hits[0]
kernels = ["pattern", "fill_len", "bytes_eq_pat", "bv_eq_pat", "bv_sum", "bv_u64", "sv_sum",
           "ibv_sum", "ibv_i32", "sv_get_sum", "pkt_sum"]
for k in kernels:
    b = body(k)
    m = re.search(r"^@wh_(?:u4c|fast)_", b, re.M)
    if not m:
        sys.exit("FAIL: %s has no BCE fast loop" % k)
    fast = b[m.start():]
    end = re.search(r"^@wh_(?:slow|e)_", fast, re.M)
    fast = fast[:end.start()] if end else fast
    # A versioned loop (`pattern`) also proves `cap >= 0` before its fast loop; a
    # statically proven one (`fill_len`) keeps the per-write read-only test.
    if "$pion_panic_oob" in fast or (k == "pattern" and "@bytes_ro" in fast):
        sys.exit("FAIL: %s fast loop keeps a bounds or read-only check:\n%s" % (k, fast))
if "$pion_panic_oob" not in body("rebind_view"):
    sys.exit("FAIL: rebind_view (a `let mut` view) lost its bounds check")
print("3. --release SSA: %d kernels have check-free fast loops, the rebound view keeps its check -> OK" % len(kernels))
PY
echo "=== view_bce_hoist: ALL PASSED ==="
