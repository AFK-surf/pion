#!/bin/sh
# Struct update `T::{ ..base, f: v }` copy path (`pir_emit_heap_struct_moving`):
# slots read from the same field of one base are copied raw (>= 11 slots: one
# `memcpy` / Wasm32 `memory.copy`) and retained by one `pion_rc_inc_mask`
# (Wasm32: on-demand `__pion_rtw2_rc_inc_mask`) whose mask leaves out the
# overridden slots. Covers a 22-field builder (String / Option[String] /
# ImmArray / Double / Float / Byte / Bool), self-assign, slot swap, zero-override
# clone, a `mut` field written by the overrides, `mut self`, boxed (closure-
# captured) / `mut`-local / match-bound / array-element bases, a 70-field struct
# (two mask chunks), generic (live type param) and small-struct fallbacks, and
# frozen clones on spawned threads: native dev/release, Wasm32 dev/release, release
# and Wasm32 SSA shape, `--profile=alloc,rc` (zero bytes in use), ASan + LSan
# (LSan on Linux only) and TSan.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../../.." && pwd)"
SRC="$SCRIPT_DIR/struct_update_copy.pion"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
CC_BIN="${CC:-cc}"
EXP="struct_update_copy total=10072521 counter=1022 wide=37610 gen=26 pt=8 mt=1801400 base=3702 edge=75659"
fail() { echo "FAIL: struct_update_copy: $*" >&2; exit 1; }

for MODE in dev release; do
  FLAG=""
  [ "$MODE" = release ] && FLAG="--release"
  "$PIONC" build $FLAG -o "$TMP_DIR/bin_$MODE" "$SRC"
  OUT="$("$TMP_DIR/bin_$MODE")"
  [ "$OUT" = "$EXP" ] || fail "native $MODE output '$OUT'"
done
echo "  native dev == release: $EXP"

# fn_body SSA_FILE NAME: one function body of an `--emit-ssa` file.
fn_body() {
  FN_HEAD="$2(" awk 'index($0, "function") && index($0, ENVIRON["FN_HEAD"]) {f=1} f{print} f && /^}/{exit}' "$1"
}
"$PIONC" build --release --emit-ssa "$TMP_DIR/rel.ssa" -o "$TMP_DIR/rel_ssa" "$SRC"
# 22 slots, RC slots {0,1,2,3,4,5,6,18,19,20} (mask 1835135): one 176 B memcpy and
# one mask; an owned override leaves its bit out (`short`: slot 1, `alias`: slot 19),
# a borrowed one stays in (`help`, `adopt_name`'s `o.name`: the base is `self`, the
# variable with the most same-field slots, not the first one seen), and no copied
# slot is loaded.
for SPEC in 'Arg__help 1835135' 'Arg__short 1835133' 'Arg__alias 1310847' 'Arg__adopt_name 1835135'; do
  set -- $SPEC
  BODY="$(fn_body "$TMP_DIR/rel.ssa" "\$pion_m_$1")"
  [ -n "$BODY" ] || fail "$1 missing from release SSA"
  printf '%s\n' "$BODY" | grep -qE '^ call \$memcpy\(l %t[0-9]+, l %p0, l 176\)$' || fail "$1: no 176 B memcpy"
  printf '%s\n' "$BODY" | grep -qE "^ call \\\$pion_rc_inc_mask\\(l %t[0-9]+, l $2\\)$" || fail "$1: mask must be $2"
  if printf '%s\n' "$BODY" | grep -q 'loadl %p0'; then fail "$1: copied slots must not be loaded"; fi
done
WIDE="$(fn_body "$TMP_DIR/rel.ssa" '$pion_fn_wide_bump')"
# 70 slots, `s64` (slot 64) overridden: chunk 0 = slots 0..9 + 62, chunk 1 = 63, 65, 69.
printf '%s\n' "$WIDE" | grep -qE '^ call \$memcpy\(l %t[0-9]+, l %p0, l 560\)$' || fail "wide_bump: no 560 B memcpy"
printf '%s\n' "$WIDE" | grep -q ', l 4611686018427388927)$' || fail "wide_bump: chunk 0 mask"
printf '%s\n' "$WIDE" | grep -qE '^ call \$pion_rc_inc_mask\(l %t[0-9]+, l 69\)$' || fail "wide_bump: chunk 1 mask must skip slot 64"
CNT="$(fn_body "$TMP_DIR/rel.ssa" '$pion_fn_counter_update')"
# 8 slots, 5 copied: raw slot copies after the allocation (below the memcpy cut-off),
# the single copied RC slot (`label`) retained directly.
if printf '%s\n' "$CNT" | grep -q 'memcpy\|pion_rc_inc_mask'; then fail "counter_update: 5 slots must not memcpy"; fi
[ "$(printf '%s\n' "$CNT" | grep -c ' =l loadl %t[0-9]*$')" = 5 ] || fail "counter_update: expected 5 raw slot loads"
for FN in '$pion_fn_pt_move' '$pion_fn_gen_set'; do
  BODY="$(fn_body "$TMP_DIR/rel.ssa" "$FN")"
  [ -n "$BODY" ] || fail "$FN missing from release SSA"
  if printf '%s\n' "$BODY" | grep -q 'memcpy\|pion_rc_inc_mask'; then fail "$FN must keep the per-slot path"; fi
done
echo "  release SSA: memcpy + mask without overridden slots, raw copies, per-slot fallbacks (OK)"

if command -v node >/dev/null 2>&1; then
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = release ] && FLAG="--release"
    "$PIONC" build $FLAG --target wasm32 --emit-ssa "$TMP_DIR/w_$MODE.ssa" -o "$TMP_DIR/w_$MODE.wasm" "$SRC"
    WOUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/w_$MODE.wasm")"
    [ "$WOUT" = "$EXP" ] || fail "wasm32 $MODE output '$WOUT'"
  done
  if grep '\$pion_rc_inc_mask' "$TMP_DIR/w_release.ssa" >/dev/null; then fail "wasm32 must not call \$pion_rc_inc_mask"; fi
  # Wasm32 keeps the borrowed override in the mask too, as native does.
  for SPEC in 'Arg__short 1835133' 'Arg__adopt_name 1835135'; do
    set -- $SPEC
    WBODY="$(fn_body "$TMP_DIR/w_release.ssa" "\$pion_m_$1")"
    printf '%s\n' "$WBODY" | grep -qE '^ blit %p0, %t[0-9]+, 176$' || fail "wasm32 $1: no memory.copy blit"
    printf '%s\n' "$WBODY" | grep -qE "^ call \\\$__pion_rtw2_rc_inc_mask\\(l %t[0-9]+, l $2\\)$" || fail "wasm32 $1: mask must be $2"
  done
  # A 4-slot pure clone keeps the Wasm32 box call.
  QBODY="$(fn_body "$TMP_DIR/w_release.ssa" '$pion_fn_quad_clone')"
  printf '%s\n' "$QBODY" | grep -q 'call \$__pion_rtw2_box4(' || fail "wasm32 quad_clone: no 4-slot box call"
  if printf '%s\n' "$QBODY" | grep -q 'rc_inc_mask\|blit'; then fail "wasm32 quad_clone must keep the box call"; fi
  "$PIONC" run --target wasm32 --profile=alloc,rc --profile-out "$TMP_DIR/w_prof.json" "$SRC" >/dev/null 2>&1 ||
    fail "wasm32 --profile=alloc,rc run failed"
  python3 - "$TMP_DIR/w_prof.json" <<'PYEOF' || fail "wasm32 --profile=alloc,rc leaks"
import json, sys
m = json.load(open(sys.argv[1]))["managed"]
sys.exit(0 if m["inuse_bytes"] == 0 and m["inuse_count"] == 0 and m["alloc_count"] == m["free_count"] else 1)
PYEOF
  echo "  wasm32 dev == release, blit + __pion_rtw2_rc_inc_mask, 4-slot box call, --profile=alloc,rc 0 B in use (OK)"
else
  echo "  NOTE: node unavailable; wasm32 checks skipped"
fi

# Native `--profile=alloc,rc` retains each copied slot at its site: nothing left in use.
env -u PION_RT_LIB "$PIONC" run --profile=alloc,rc --profile-out "$TMP_DIR/prof.json" "$SRC" >/dev/null 2>&1 ||
  fail "--profile=alloc,rc run failed"
python3 - "$TMP_DIR/prof.json" <<'PYEOF' || fail "--profile=alloc,rc leaks"
import json, sys
d = json.load(open(sys.argv[1]))
m = d["managed"]
ok = m["inuse_bytes"] == 0 and m["inuse_count"] == 0 and m["alloc_count"] == m["free_count"] and m["alloc_count"] > 8000
sys.exit(0 if ok else 1)
PYEOF
echo "  --profile=alloc,rc: 0 B in use (OK)"

# san_lib KIND PREBUILT: reuse the sanitized runtime the gate scripts built once
# (same compiler), else build it; 1 when the toolchain lacks the sanitizer.
san_lib() {
  PRE="$2"
  if [ -n "$PRE" ] && [ -s "$PRE" ] &&
    { [ ! -f "$PRE.cc" ] || [ "$(cat "$PRE.cc")" = "$CC_BIN" ]; }; then
    cp "$PRE" "$TMP_DIR/libpionrt_$1.a"
    return 0
  fi
  SAN_RC=0
  CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" "$1" "$TMP_DIR/libpionrt_$1.a" || SAN_RC=$?
  if [ "$SAN_RC" -eq 77 ]; then
    [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ] && fail "-fsanitize=$1 required (PION_REQUIRE_SANITIZERS=1) but unavailable"
    echo "  NOTE: -fsanitize=$1 unavailable on this toolchain; skipped"
    return 1
  fi
  [ "$SAN_RC" -eq 0 ] || fail "san-rt.sh $1 failed (exit $SAN_RC)"
}
# san_check KIND LABEL ASAN_OPTIONS: dev and release objects against the sanitized runtime.
san_check() {
  for MODE in "" --release; do
    "$PIONC" build $MODE --emit-obj "$TMP_DIR/san.o" "$SRC"
    "$CC_BIN" "-fsanitize=$1" "$TMP_DIR/san.o" "$TMP_DIR/libpionrt_$1.a" -lm -lpthread -o "$TMP_DIR/san_$1" ||
      fail "$2 link failed"
    SOUT="$(ASAN_OPTIONS="$3" TSAN_OPTIONS=halt_on_error=1 "$TMP_DIR/san_$1")" || fail "$2 run failed (${MODE:-dev})"
    [ "$SOUT" = "$EXP" ] || fail "$2 output '$SOUT' (${MODE:-dev})"
  done
  echo "  $2 dev + release: OK"
}
if san_lib address "${PION_ASAN_RT_LIB:-${PION_RT_ASAN_LIB:-}}"; then
  if [ "$(uname -s)" = Linux ]; then
    san_check address "ASan + LSan" "detect_leaks=1:halt_on_error=1"
  else
    san_check address "ASan" "detect_leaks=0:halt_on_error=1"
  fi
fi
if san_lib thread "${PION_TSAN_RT_LIB:-${PION_RT_TSAN_LIB:-}}"; then
  san_check thread "TSan" ""
fi
echo "[PASS] struct_update_copy"
