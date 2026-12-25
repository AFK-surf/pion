#!/bin/sh
# End-to-end verification for same-file PIR non-flat RC array-element borrowing (`borrow_oi.pion`):
#   1. Exact checksum verification across dev, `--release`, and mono (`--emit-ssa`).
#   2. Adversarial soundness under ASan/LSan (must NOT produce UAF or leak; fail closed when
#      PION_REQUIRE_SANITIZERS=1).
#   3. Zero leaked objects via `--profile=alloc,rc --retained` (6 retained top-level global objects / 240 B (`EVIL`/`TL_BOX` negative fixtures), 0 leaked).
#   4. Wasm32 parity (identical checksum).
#
# Usage: sh tests/e2e/borrow_oi_nonflat/run_e2e.sh <pionc>
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
SRC="$ROOT_DIR/tests/e2e/borrow_oi_nonflat/borrow_oi_nonflat.pion"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
EXPECTED="borrow_oi_nonflat ok:-1954573791"

echo "=== E2E: borrow_oi_nonflat ==="

# 1. Dev + release + mono builds.
"$PIONC" build -o "$TMP_DIR/boi_dev" "$SRC"
"$PIONC" build --release -o "$TMP_DIR/boi_rel" "$SRC"
"$PIONC" build --release --emit-ssa "$TMP_DIR/boi.ssa" -o "$TMP_DIR/boi_mono" "$SRC"

DEV_OUT="$("$TMP_DIR/boi_dev")"
REL_OUT="$("$TMP_DIR/boi_rel")"
MONO_OUT="$("$TMP_DIR/boi_mono")"
echo "borrow_oi_nonflat -> dev=$DEV_OUT release=$REL_OUT mono=$MONO_OUT"
[ "$DEV_OUT" = "$EXPECTED" ] || { echo "FAIL: unexpected dev output ($DEV_OUT, expected $EXPECTED)" >&2; exit 1; }
[ "$REL_OUT" = "$EXPECTED" ] || { echo "FAIL: unexpected release output ($REL_OUT, expected $EXPECTED)" >&2; exit 1; }
[ "$MONO_OUT" = "$EXPECTED" ] || { echo "FAIL: unexpected mono output ($MONO_OUT, expected $EXPECTED)" >&2; exit 1; }

# 2. ASan/LSan (fail closed when PION_REQUIRE_SANITIZERS=1).
CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
fi
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  "$PIONC" build --release --emit-obj "$TMP_DIR/boi.o" "$SRC"
  "$CC_BIN" -fsanitize=address "$TMP_DIR/boi.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/boi_asan"
  ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/boi_asan")"
  [ "$ASAN_OUT" = "$EXPECTED" ] || { echo "FAIL: asan mismatch ($ASAN_OUT, expected $EXPECTED)" >&2; exit 1; }
  echo "borrow_oi_nonflat ASan/LSan: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "borrow_oi_nonflat ASan/LSan: SKIP (no PION_RT_ASAN_LIB)"
fi

# 2b. Zero leaked objects via --profile=alloc,rc --retained.
# Note: `borrow_oi_nonflat.pion` declares 2 top-level mutable globals (`EVIL`, `TL_BOX`)
# required by the `impl Eq` and `#thread_local` negative cases, accounting for 6 immortal
# global allocations (identical with borrow_oi OFF vs ON); any leak increases `inuse_count`.
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  PROF_JSON="$(env -u PION_RT_LIB "$PIONC" run --profile=alloc,rc --retained --sample-rate 1 --json "$SRC")"
  printf '%s' "$PROF_JSON" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
m = d["managed"]
assert m["inuse_count"] == 6, f"expected only the 6 immortal top-level global objects, got {m}"
print("borrow_oi_nonflat profile=alloc,rc: OK (inuse_count=%d, inuse_bytes=%d)" % (m["inuse_count"], m["inuse_bytes"]))
'
else
  echo "borrow_oi_nonflat profile=alloc,rc: SKIP (no libpionrt_prof.a)"
fi

# 3. PION_J2_DISABLE=pir_borrow experimental baseline toggle (same CAS: default -> pir_borrow -> default)
# using PION_KEEP_NATIVE_SSA=1 on real builds (no --emit-ssa bypass), plus Wasm32 parity.
count_rc_list() {
  python3 -S -c '
import sys
inc = dec = 0
for p in open(sys.argv[1], encoding="utf-8").read().splitlines():
    if not p:
        continue
    s = open(p, "r", encoding="utf-8", errors="ignore").read()
    inc += s.count("$pion_rc_inc(")
    dec += s.count("$pion_rc_dec(")
print(inc, dec)
' "$1"
}
count_rc_file() {
  python3 -S -c '
import sys
s = open(sys.argv[1], "r", encoding="utf-8", errors="ignore").read()
print(s.count("$pion_rc_inc("), s.count("$pion_rc_dec("))
' "$1"
}
list_ssas() {
  find "$1/ssa" -maxdepth 1 -name '*.ssa' 2>/dev/null | sort
}

# 3a. Native same-CAS default -> pir_borrow -> default via PION_KEEP_NATIVE_SSA=1.
CAS_DUAL="$TMP_DIR/cas_dual"
mkdir -p "$CAS_DUAL" "$TMP_DIR/boi_d1" "$TMP_DIR/boi_d2" "$TMP_DIR/boi_off"
PION_CACHE_DIR="$CAS_DUAL" PION_KEEP_NATIVE_SSA=1 PION_CAS_TRACE=1 \
  "$PIONC" build --release -o "$TMP_DIR/boi_d1/app.bin" "$SRC" 2>"$TMP_DIR/boi_d1.trace"
[ "$("$TMP_DIR/boi_d1/app.bin")" = "$EXPECTED" ] || { echo "FAIL: native dual def1 mismatch" >&2; exit 1; }
K_DEF1="$(cas_bin_trace_key MISS "$TMP_DIR/boi_d1.trace")"
[ -n "$K_DEF1" ] || { echo "FAIL: native dual def1 missing bin MISS key" >&2; cat "$TMP_DIR/boi_d1.trace" >&2; exit 1; }
list_ssas "$CAS_DUAL" > "$TMP_DIR/ssa_def1.list"
[ -s "$TMP_DIR/ssa_def1.list" ] || { echo "FAIL: native dual def1 wrote no ssa/*.ssa" >&2; exit 1; }
read -r NAT_DEF_INC NAT_DEF_DEC <<EOF
$(count_rc_list "$TMP_DIR/ssa_def1.list")
EOF

record_darwin_bin_hit "$CAS_DUAL" "$TMP_DIR/boi_hit/app.bin" "$K_DEF1" "$EXPECTED" "$SRC"
PION_CACHE_DIR="$CAS_DUAL" PION_J2_DISABLE=pir_borrow PION_KEEP_NATIVE_SSA=1 PION_CAS_TRACE=1 \
  "$PIONC" build --release -o "$TMP_DIR/boi_off/app.bin" "$SRC" 2>"$TMP_DIR/boi_off.trace"
[ "$("$TMP_DIR/boi_off/app.bin")" = "$EXPECTED" ] || { echo "FAIL: native pir_borrow output mismatch" >&2; exit 1; }
K_OFF="$(cas_bin_trace_key MISS "$TMP_DIR/boi_off.trace")"
[ -n "$K_OFF" ] && [ "$K_OFF" != "$K_DEF1" ] || { echo "FAIL: native pir_borrow did not use distinct traced bin key ($K_OFF vs $K_DEF1)" >&2; exit 1; }
list_ssas "$CAS_DUAL" > "$TMP_DIR/ssa_after_off.list"
comm -13 "$TMP_DIR/ssa_def1.list" "$TMP_DIR/ssa_after_off.list" > "$TMP_DIR/ssa_off.list"
[ -s "$TMP_DIR/ssa_off.list" ] || { echo "FAIL: native pir_borrow wrote no new ssa/*.ssa unit" >&2; exit 1; }
read -r NAT_OFF_INC NAT_OFF_DEC <<EOF
$(count_rc_list "$TMP_DIR/ssa_off.list")
EOF
[ "$NAT_OFF_INC" -gt "$NAT_DEF_INC" ] && [ "$NAT_OFF_DEC" -gt "$NAT_DEF_DEC" ] || {
  echo "FAIL: native pir_borrow did not visibly increase RC ops (def=${NAT_DEF_INC}/${NAT_DEF_DEC}, off=${NAT_OFF_INC}/${NAT_OFF_DEC})" >&2
  exit 1
}

PION_CACHE_DIR="$CAS_DUAL" PION_CAS_TRACE=1 \
  "$PIONC" build --release -o "$TMP_DIR/boi_d2/app.bin" "$SRC" 2>"$TMP_DIR/boi_d2.trace"
[ "$("$TMP_DIR/boi_d2/app.bin")" = "$EXPECTED" ] || { echo "FAIL: native switch-back output mismatch" >&2; exit 1; }
K_DEF2="$(cas_bin_trace_key HIT "$TMP_DIR/boi_d2.trace")"
[ "$K_DEF2" = "$K_DEF1" ] || { echo "FAIL: native switch-back did not HIT traced bin key ($K_DEF2 vs $K_DEF1)" >&2; cat "$TMP_DIR/boi_d2.trace" >&2; exit 1; }
same_bin_after_switch "$TMP_DIR/boi_d1/app.bin" "$TMP_DIR/boi_hit/app.bin" "$TMP_DIR/boi_d2/app.bin" || { echo "FAIL: native switch-back binary differs from default" >&2; exit 1; }
echo "borrow_oi_nonflat pir_borrow native: OK (traced_bin=$K_DEF1->$K_OFF->$K_DEF2, rc_inc/dec def=${NAT_DEF_INC}/${NAT_DEF_DEC} -> off=${NAT_OFF_INC}/${NAT_OFF_DEC}, linked image matches)"

# 3b. Wasm32 parity + same-CAS default -> pir_borrow -> default.
if command -v node >/dev/null 2>&1; then
  PION_CACHE_DIR="$CAS_DUAL" "$PIONC" build --release --target wasm32 --emit-ssa "$TMP_DIR/boi_w_def1.ssa" -o "$TMP_DIR/boi.wasm" "$SRC"
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/boi.wasm")"
  [ "$WASM_OUT" = "$EXPECTED" ] || { echo "FAIL: wasm32 mismatch ($WASM_OUT, expected $EXPECTED)" >&2; exit 1; }
  read -r W_DEF_INC W_DEF_DEC <<EOF
$(count_rc_file "$TMP_DIR/boi_w_def1.ssa")
EOF
  PION_CACHE_DIR="$CAS_DUAL" PION_J2_DISABLE=pir_borrow "$PIONC" build --release --target wasm32 --emit-ssa "$TMP_DIR/boi_w_off.ssa" -o "$TMP_DIR/boi_w_off.wasm" "$SRC"
  WASM_OFF_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/boi_w_off.wasm")"
  [ "$WASM_OFF_OUT" = "$EXPECTED" ] || { echo "FAIL: wasm32 pir_borrow mismatch ($WASM_OFF_OUT, expected $EXPECTED)" >&2; exit 1; }
  read -r W_OFF_INC W_OFF_DEC <<EOF
$(count_rc_file "$TMP_DIR/boi_w_off.ssa")
EOF
  [ "$W_OFF_INC" -gt "$W_DEF_INC" ] && [ "$W_OFF_DEC" -gt "$W_DEF_DEC" ] || {
    echo "FAIL: wasm32 pir_borrow did not visibly increase RC ops (def=${W_DEF_INC}/${W_DEF_DEC}, off=${W_OFF_INC}/${W_OFF_DEC})" >&2
    exit 1
  }
  ! cmp -s "$TMP_DIR/boi.wasm" "$TMP_DIR/boi_w_off.wasm" || { echo "FAIL: wasm32 pir_borrow binary identical to default" >&2; exit 1; }
  PION_CACHE_DIR="$CAS_DUAL" "$PIONC" build --release --target wasm32 --emit-ssa "$TMP_DIR/boi_w_def2.ssa" -o "$TMP_DIR/boi_w_def2.wasm" "$SRC"
  WASM_BACK_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/boi_w_def2.wasm")"
  [ "$WASM_BACK_OUT" = "$EXPECTED" ] || { echo "FAIL: wasm32 switch-back mismatch ($WASM_BACK_OUT)" >&2; exit 1; }
  cmp -s "$TMP_DIR/boi_w_def1.ssa" "$TMP_DIR/boi_w_def2.ssa" || { echo "FAIL: wasm32 switch-back SSA differs from default" >&2; exit 1; }
  cmp -s "$TMP_DIR/boi.wasm" "$TMP_DIR/boi_w_def2.wasm" || { echo "FAIL: wasm32 switch-back binary differs from default" >&2; exit 1; }
  echo "borrow_oi_nonflat Wasm32 + pir_borrow: OK (rc_inc/dec def=${W_DEF_INC}/${W_DEF_DEC} -> off=${W_OFF_INC}/${W_OFF_DEC}, switch-back byte-identical)"
else
  echo "borrow_oi_nonflat Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E borrow_oi_nonflat"
