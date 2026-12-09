#!/bin/sh
# E2E: local non-escaping sret `Result[T, E]` with RC payloads lives in a 24 B
# immortal stack header (flags = 3) and its payload is released by tag on every
# scope exit (fallthrough, break/continue, early return, `?`, closures, threads),
# slots of closed scopes are recycled so recursive frames stay flat,
# same-type sret functions copy-return such a local (`return r` / tail `r`),
# while escaping results (pushed, stored, captured, `==`, passed to an escaping
# callee, returned from a non-sret generic fn, flowing out of a match arm) stay boxed.
# Runs dev + release natively, under ASan/LSan and TSan, and on Wasm32.
#
# Usage: sh tests/e2e/p159_sroa_rc_sret_result/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$HERE/../../.." && pwd)"
SRC="$HERE/p159.pion"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
CC_BIN="${CC:-cc}"
WANT="sres_a=226120
sres_b=15586
sres_c=75432
sres_d=34251
sres_e=8583"

echo "=== E2E: p159_sroa_rc_sret_result ==="
"$PIONC" build --emit-ssa "$TMP_DIR/dev.ssa" -o "$TMP_DIR/dev" "$SRC"
for f in sum_loop early keep_bind chain chain2 lex_all try_loop with_mut reuse_mix fwd fwd_loop fwd_tail; do
  BODY="$(awk -v f="\$pion_fn_$f(" 'index($0, "function ") && index($0, f) { on = 1 } on { print } on && $0 == "}" { exit }' "$TMP_DIR/dev.ssa")"
  [ -n "$BODY" ] || { echo "FAIL: missing $f in dev SSA" >&2; exit 1; }
  if printf '%s\n' "$BODY" | grep -q 'sret_rok'; then
    echo "FAIL: $f must stack-allocate its local RC sret Result" >&2
    exit 1
  fi
done
# 5 results, at most 3 simultaneously live: closed-scope slots are recycled.
N_HDR="$(awk 'index($0, "function ") && index($0, "$pion_fn_reuse_mix(") { on = 1 } on { print } on && $0 == "}" { exit }' "$TMP_DIR/dev.ssa" | grep -c 'storeh 5, ')"
[ "$N_HDR" = "3" ] || { echo "FAIL: reuse_mix must recycle stack Result slots (got $N_HDR headers)" >&2; exit 1; }
for f in tail_match tail_if; do
  N_HDR="$(awk -v f="\$pion_fn_$f(" 'index($0, "function ") && index($0, f) { on = 1 } on { print } on && $0 == "}" { exit }' "$TMP_DIR/dev.ssa" | grep -c 'storeh 5, ')"
  [ "$N_HDR" = "1" ] || { echo "FAIL: tail arms of $f must share one stack Result header (got $N_HDR)" >&2; exit 1; }
done
for f in esc_arr esc_struct esc_clo esc_eq esc_pass esc_gen fwd_two; do
  awk -v f="\$pion_fn_$f(" 'index($0, "function ") && index($0, f) { on = 1 } on { print } on && $0 == "}" { exit }' "$TMP_DIR/dev.ssa" |
    grep -q 'sret_rok' || { echo "FAIL: escaping $f must box its Result" >&2; exit 1; }
done
"$PIONC" build --release -o "$TMP_DIR/rel" "$SRC"
for m in dev rel; do
  OUT="$("$TMP_DIR/$m")"
  [ "$OUT" = "$WANT" ] || { echo "FAIL: $m output ($OUT)" >&2; exit 1; }
done
echo "p159 dev/release: OK"

UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
fi
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
TSAN_RT="${PION_TSAN_RT_LIB:-}"
for m in "" --release; do
  if { [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; } || { [ -n "$TSAN_RT" ] && [ -f "$TSAN_RT" ]; }; then
    "$PIONC" build $m --emit-obj "$TMP_DIR/p159.o" "$SRC"
  fi
  if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
    "$CC_BIN" -fsanitize=address "$TMP_DIR/p159.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/p159_asan"
    OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/p159_asan")"
    [ "$OUT" = "$WANT" ] || { echo "FAIL: asan ${m:-dev} output ($OUT)" >&2; exit 1; }
    echo "p159 ASan/LSan ${m:-dev}: OK"
  elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
    echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
    exit 1
  fi
  if [ -n "$TSAN_RT" ] && [ -f "$TSAN_RT" ]; then
    "$CC_BIN" -fsanitize=thread "$TMP_DIR/p159.o" "$TSAN_RT" -lm -lpthread -o "$TMP_DIR/p159_tsan"
    OUT="$("$TMP_DIR/p159_tsan")"
    [ "$OUT" = "$WANT" ] || { echo "FAIL: tsan ${m:-dev} output ($OUT)" >&2; exit 1; }
    echo "p159 TSan ${m:-dev}: OK"
  elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
    echo "FAIL: PION_REQUIRE_SANITIZERS=1 but TSan runtime archive is missing" >&2
    exit 1
  fi
done

if command -v node >/dev/null 2>&1; then
  for m in "" --release; do
    "$PIONC" build $m --target wasm32 -o "$TMP_DIR/p159.wasm" "$SRC"
    OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/p159.wasm")"
    [ "$OUT" = "$WANT" ] || { echo "FAIL: wasm32 ${m:-dev} output ($OUT)" >&2; exit 1; }
  done
  echo "p159 Wasm32 dev/release: OK"
else
  echo "p159 Wasm32: SKIP (no node)"
fi
