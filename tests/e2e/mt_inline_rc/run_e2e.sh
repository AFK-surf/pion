#!/bin/sh
# MT inline RC fast path (`compiler/src/core/inline_rc.pion`):
#   Every release function with expanded RC sites caches `%_rc_tid` once in its
#   entry block (1 while single-threaded, `pion_cur_tid()` after
#   `pion_enter_mt()`), and each site takes the non-atomic `local_rc` path when
#   `owner_tid == %_rc_tid` in ST and MT alike. Covers:
#   - thread-owned objects churned on 7 spawned threads and the main thread in MT;
#   - frozen `ImmArray` elements shared across threads and objects sent over a
#     `Channel` (atomic `shared_rc`, dropped on other threads);
#   - immortalized globals read before and after `pion_enter_mt()`;
#   - `mid_enter`, whose prologue runs single-threaded and which enters MT
#     halfway through and keeps running its expanded sites.
#   dev (no inline RC) == release output (deterministic), release SSA shape,
#   and release objects under ASan + LSan and TSan.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"
CC_BIN="${CC:-cc}"
SRC="$SCRIPT_DIR/mt_inline_rc.pion"
EXPECTED="mt_inline_rc st=92889 mid=3347560 after=92889 pipe=4589780 late=131352"

PION_CACHE_DIR="$CAS_DIR" "$PIONC" build -o "$TMP_DIR/dev" "$SRC"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --emit-ssa "$TMP_DIR/rel.ssa" -o "$TMP_DIR/rel" "$SRC"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --emit-obj "$TMP_DIR/rel.o" "$SRC"

DEV_OUT="$("$TMP_DIR/dev")"
[ "$DEV_OUT" = "$EXPECTED" ] || { echo "FAIL: dev output '$DEV_OUT'" >&2; exit 1; }
i=0
while [ "$i" -lt 3 ]; do
  REL_OUT="$("$TMP_DIR/rel")"
  [ "$REL_OUT" = "$EXPECTED" ] || { echo "FAIL: release output '$REL_OUT' (run $i)" >&2; exit 1; }
  i=$((i + 1))
done
echo "  dev == release x3: $REL_OUT"

for FN in churn mid_enter; do
  BODY="$(FN_HEAD="\$pion_fn_$FN(" awk 'index($0, "function") && index($0, ENVIRON["FN_HEAD"]) {f=1} f{print} f && /^}/{exit}' "$TMP_DIR/rel.ssa")"
  [ -n "$BODY" ] || { echo "FAIL: $FN missing from release SSA" >&2; exit 1; }
  [ "$(printf '%s\n' "$BODY" | grep -c '%_rc_tid =l phi @_rct_mt %_rc_tm, @_rct_st 1')" = 1 ] || {
    echo "FAIL: $FN must cache %_rc_tid exactly once" >&2; printf '%s\n' "$BODY" >&2; exit 1; }
  printf '%s\n' "$BODY" | grep -qE '%_rc[id]_hit_[0-9]+ =w ceqw %_rc[id]_ot_[0-9]+, %_rc_tid' || {
    echo "FAIL: $FN sites must compare owner_tid with %_rc_tid" >&2; exit 1; }
done
if grep -q 'pion_destroy_obj' "$TMP_DIR/rel.ssa"; then
  echo "FAIL: inline dec must leave the zero drop to pion_rc_dec" >&2
  exit 1
fi
echo "  release SSA: cached %_rc_tid prologue + owner_tid == %_rc_tid sites (OK)"

# san_check KIND LABEL: link rel.o against the KIND-sanitized runtime and run it.
# Only an unsupported sanitizer (`san-rt.sh` exit 77) may skip, and not under
# PION_REQUIRE_SANITIZERS=1; any other build, link or run failure fails.
san_check() {
  SAN_RC=0
  CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" "$1" "$TMP_DIR/libpionrt_$1.a" || SAN_RC=$?
  if [ "$SAN_RC" -eq 77 ]; then
    if [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
      echo "FAIL: $2 required (PION_REQUIRE_SANITIZERS=1) but unavailable" >&2
      exit 1
    fi
    echo "  NOTE: $2 unavailable on this toolchain; skipped"
    return 0
  fi
  [ "$SAN_RC" -eq 0 ] || { echo "FAIL: san-rt.sh $1 failed (exit $SAN_RC)" >&2; exit 1; }
  "$CC_BIN" "-fsanitize=$1" "$TMP_DIR/rel.o" "$TMP_DIR/libpionrt_$1.a" -lm -lpthread \
    -o "$TMP_DIR/rel_$1" || { echo "FAIL: $2 link failed" >&2; exit 1; }
  SAN_OUT="$(ASAN_OPTIONS=halt_on_error=1 TSAN_OPTIONS=halt_on_error=1 "$TMP_DIR/rel_$1")" ||
    { echo "FAIL: $2 run failed" >&2; exit 1; }
  [ "$SAN_OUT" = "$EXPECTED" ] || { echo "FAIL: $2 output '$SAN_OUT'" >&2; exit 1; }
  echo "  $2: OK"
}
san_check address "ASan + LSan"
san_check thread "TSan"
echo "[PASS] mt_inline_rc"
