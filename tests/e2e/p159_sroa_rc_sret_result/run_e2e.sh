#!/bin/sh
# E2E: local non-escaping sret `Result[T, E]` with RC payloads lives in a 24 B
# immortal stack header (flags = 3) and its payload is released by tag on every
# scope exit (fallthrough, break/continue, early return, `?`, closures, threads),
# slots of closed scopes are recycled so recursive frames stay flat,
# same-type sret functions copy-return stack locals even through a tail match,
# while escaping results (pushed, stored, captured, `==`, passed to an escaping
# callee, returned from a non-sret generic fn, flowing out of a non-tail match arm)
# stay boxed.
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
for f in sum_loop early keep_bind chain chain2 lex_all try_loop with_mut reuse_mix fwd fwd_loop fwd_tail fwd_two; do
  BODY="$(awk -v f="\$pion_fn_$f(" 'index($0, "function ") && index($0, f) { on = 1 } on { print } on && $0 == "}" { exit }' "$TMP_DIR/dev.ssa")"
  [ -n "$BODY" ] || { echo "FAIL: missing $f in dev SSA" >&2; exit 1; }
  if printf '%s\n' "$BODY" | grep -q 'sret_rok'; then
    echo "FAIL: $f must stack-allocate its local RC sret Result" >&2
    exit 1
  fi
done
# 5 results, at most 3 simultaneously live: closed-scope slots are recycled.
# Packed header word for (rc=1, tag=5, flags=3) = (3<<48)|(5<<32)|1 = 844446404968449.
N_HDR="$(awk 'index($0, "function ") && index($0, "$pion_fn_reuse_mix(") { on = 1 } on { print } on && $0 == "}" { exit }' "$TMP_DIR/dev.ssa" | grep -c 'storel 844446404968449, ')"
[ "$N_HDR" = "3" ] || { echo "FAIL: reuse_mix must recycle stack Result slots (got $N_HDR headers)" >&2; exit 1; }
for f in tail_match tail_if; do
  N_HDR="$(awk -v f="\$pion_fn_$f(" 'index($0, "function ") && index($0, f) { on = 1 } on { print } on && $0 == "}" { exit }' "$TMP_DIR/dev.ssa" | grep -c 'storel 844446404968449, ')"
  [ "$N_HDR" = "1" ] || { echo "FAIL: tail arms of $f must share one stack Result header (got $N_HDR)" >&2; exit 1; }
done
for f in esc_arr esc_struct esc_clo esc_eq esc_pass esc_gen esc_match_mid; do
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

# Cross-package RC val struct sret parity (cold + warm stub, named fn value,
# generic pass-through, tail recursion, duplicate RC fields, 1-field RC val struct).
XDIR="$TMP_DIR/xpkg_vs"
mkdir -p "$XDIR/lib/src" "$XDIR/app/src"
cat > "$XDIR/lib/pion.toml" <<'EOF'
[package]
name = "vslib"
version = "0.1.0"
EOF
cat > "$XDIR/lib/src/model.pion" <<'EOF'
pub val struct OneRc { pub s : String }
pub val struct PairRc { pub a : String; pub b : String; pub n : Int }
pub fn mk_one(k : Int) -> OneRc { OneRc::{ s: "o_" + k.to_string() } }
pub fn mk_dup(k : Int) -> PairRc {
  let s = "d_" + k.to_string()
  PairRc::{ a: s, b: s, n: k }
}
pub fn tail_dup(k : Int, d : Int) -> PairRc {
  if d > 0 { tail_dup(k + 1, d - 1) } else { mk_dup(k) }
}
pub fn pick_pair(x : PairRc, y : PairRc, left : Bool) -> PairRc { if left { x } else { y } }
EOF
cat > "$XDIR/app/pion.toml" <<'EOF'
[package]
name = "vsapp"
version = "0.1.0"
[dependencies]
vslib = { path = "../lib" }
EOF
cat > "$XDIR/app/src/main.pion" <<'EOF'
import "vslib"
fn id_gen[T](x : T) -> T { x }
fn call_fn(f : (Int) -> vslib::PairRc, k : Int) -> Int {
  let p = f(k)
  p.a.length() + p.b.length() + p.n
}
fn call_pick(f : (vslib::PairRc, vslib::PairRc, Bool) -> vslib::PairRc, a : vslib::PairRc, b : vslib::PairRc, left : Bool) -> Int {
  let r = f(a, b, left)
  r.a.length() + r.n
}
pub fn main(world : World) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < 200 {
    let o = vslib::mk_one(i)
    let p = vslib::tail_dup(i, 2)
    let g = id_gen(vslib::mk_dup(i))
    acc = acc + o.s.length() + p.a.length() + p.b.length() + p.n + g.n
    acc = acc + call_fn(vslib::mk_dup, i)
    acc = acc + call_pick(vslib::pick_pair, p, g, i % 2 == 0)
    i = i + 1
  }
  io_println(world, acc.to_string())
  0
}
EOF
XWANT="85550"
XMODES="dev/release/warm"
"$PIONC" build -o "$TMP_DIR/xvs_dev" "$XDIR/app"
[ "$("$TMP_DIR/xvs_dev")" = "$XWANT" ] || { echo "FAIL: xvs dev mismatch" >&2; exit 1; }
"$PIONC" build --release -o "$TMP_DIR/xvs_rel" "$XDIR/app"
[ "$("$TMP_DIR/xvs_rel")" = "$XWANT" ] || { echo "FAIL: xvs rel mismatch" >&2; exit 1; }
# Warm stub rebuild after caller-only edit
printf '\n// warm edit\n' >> "$XDIR/app/src/main.pion"
"$PIONC" build --release -o "$TMP_DIR/xvs_warm" "$XDIR/app"
[ "$("$TMP_DIR/xvs_warm")" = "$XWANT" ] || { echo "FAIL: xvs warm mismatch" >&2; exit 1; }
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  "$PIONC" build --release --emit-ssa "$TMP_DIR/xvs.ssa" -o "$TMP_DIR/xvs_tmp" "$XDIR/app"
  "${PION_QBE:-$ROOT_DIR/out/qbe}" --obj -o "$TMP_DIR/xvs.o" "$TMP_DIR/xvs.ssa"
  "$CC_BIN" -fsanitize=address "$TMP_DIR/xvs.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/xvs_asan"
  [ "$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/xvs_asan")" = "$XWANT" ] || { echo "FAIL: xvs asan mismatch" >&2; exit 1; }
  XMODES="$XMODES/ASan+LSan"
fi
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/xvs.wasm" "$XDIR/app"
  [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xvs.wasm")" = "$XWANT" ] || { echo "FAIL: xvs wasm32 mismatch" >&2; exit 1; }
  XMODES="$XMODES/Wasm32"
fi
echo "p159 cross-pkg RC val struct sret ($XMODES): OK ($XWANT)"
