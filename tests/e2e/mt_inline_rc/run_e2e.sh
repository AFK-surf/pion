#!/bin/sh
# MT inline RC fast path (`compiler/src/core/inline_rc.pion`):
#   Every release function with expanded RC sites caches `%_rc_tid` once in its
#   entry block from `pion_rc_key`: 1 in ST, `pion_cur_tid()` in MT, or
#   an unmatchable sentinel until the cap is confirmed. Each site takes the
#   non-atomic `local_rc` path when
#   `owner_tid == %_rc_tid` in ST and MT alike. Covers:
#   - thread-owned objects churned on 7 spawned threads and the main thread in MT;
#   - frozen `ImmArray` elements shared across threads and objects sent over a
#     `Channel` (atomic `shared_rc`, dropped on other threads);
#   - immortalized globals read before and after `pion_enter_mt()`;
#   - `mid_enter`, whose prologue runs single-threaded and which enters MT
#     halfway through and keeps running its expanded sites.
#   dev (no inline RC) == release output (deterministic), release SSA shape,
#   and release objects under ASan + LSan and TSan.
# `mt_immortal.pion`: a site whose `owner_tid` misses checks `PION_FLAG_IMMORTAL`
#   before calling the runtime, so in MT string literals, `None` and unit variants
#   loaded from memory never call `pion_rc_inc` / `pion_rc_dec` (counted through
#   GNU ld `--wrap` where available), while frozen non-immortal records still
#   do; dev == release, SSA block order, ASan + LSan and TSan.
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
IMM_SRC="$SCRIPT_DIR/mt_immortal.pion"
IMM_EXPECTED="mt_immortal st=455006 mt=2275030 frozen=190000"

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
for LIMIT in 0 32768; do
  REL_OUT="$(PION_HEAP_MAX_MB="$LIMIT" "$TMP_DIR/rel")"
  [ "$REL_OUT" = "$DEV_OUT" ] || { echo "FAIL: release output at heap limit $LIMIT: '$REL_OUT'" >&2; exit 1; }
done
echo "  dev == release with unlimited and 32 GiB heap caps"

# Only a shared root freezes its records on MT entry. Match the value stored in g_shared.
awk '
  $1 == "storel" && $3 == "$pion_const_g_shared" {
    sub(/,$/, "", $2)
    shared = (prev == "call $pion_rc_immortalize(l " $2 ")")
  }
  { prev = $1 " " $2 " " $3 }
  END { exit !shared }
' "$TMP_DIR/rel.ssa" || { echo "FAIL: g_shared must be published as a shared root" >&2; exit 1; }

for FN in churn mid_enter; do
  BODY="$(FN_HEAD="\$pion_fn_$FN(" awk 'index($0, "function") && index($0, ENVIRON["FN_HEAD"]) {f=1} f{print} f && /^}/{exit}' "$TMP_DIR/rel.ssa")"
  [ -n "$BODY" ] || { echo "FAIL: $FN missing from release SSA" >&2; exit 1; }
  [ "$(printf '%s\n' "$BODY" | grep -c '%_rc_tid =w phi @_rct_mt %_rc_tm, @_rct_st %_rc_key')" = 1 ] || {
    echo "FAIL: $FN must cache %_rc_tid exactly once" >&2; printf '%s\n' "$BODY" >&2; exit 1; }
  printf '%s\n' "$BODY" | grep -qE '%_rc[id]_hit_[0-9]+ =w ceqw %_rc[id]_ot_[0-9]+, %_rc_tid' || {
    echo "FAIL: $FN sites must compare owner_tid with %_rc_tid" >&2; exit 1; }
done
if grep -q 'pion_destroy_obj' "$TMP_DIR/rel.ssa"; then
  echo "FAIL: inline dec must leave the zero drop to pion_rc_dec" >&2
  exit 1
fi
echo "  release SSA: cached %_rc_tid prologue + owner_tid == %_rc_tid sites (OK)"

PION_CACHE_DIR="$CAS_DIR" "$PIONC" build -o "$TMP_DIR/imm_dev" "$IMM_SRC"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --emit-ssa "$TMP_DIR/imm.ssa" -o "$TMP_DIR/imm_rel" "$IMM_SRC"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --emit-obj "$TMP_DIR/imm.o" "$IMM_SRC"
IMM_OUT="$("$TMP_DIR/imm_dev")"
[ "$IMM_OUT" = "$IMM_EXPECTED" ] || { echo "FAIL: mt_immortal dev output '$IMM_OUT'" >&2; exit 1; }
IMM_OUT="$("$TMP_DIR/imm_rel")"
[ "$IMM_OUT" = "$IMM_EXPECTED" ] || { echo "FAIL: mt_immortal release output '$IMM_OUT'" >&2; exit 1; }
# Every expanded site of the five loops: miss -> immortal check -> end, else the
# runtime call (which owns frozen shared_rc); no site loads pion_rc_key.
for FN in word_loop lit_loop opt_loop mode_loop frozen_loop; do
  BODY="$(FN_HEAD="\$pion_fn_$FN(" awk 'index($0, "function") && index($0, ENVIRON["FN_HEAD"]) {f=1} f{print} f && /^}/{exit}' "$TMP_DIR/imm.ssa")"
  NSITE="$(printf '%s\n' "$BODY" | grep -cE '^@_rc[id]_miss_[0-9]+$' || true)"
  [ "$NSITE" -ge 2 ] || { echo "FAIL: $FN must expand its RC sites" >&2; printf '%s\n' "$BODY" >&2; exit 1; }
  NIMM="$(printf '%s\n' "$BODY" | awk '
    /^@_rc[id]_miss_[0-9]+$/ { k = substr($0, 5, 1); id = substr($0, 12); want = 1; next }
    want == 1 { want = (index($0, "%_rc" k "_fa_" id " =l add ") && index($0, ", -10")) ? 2 : 0; next }
    want == 2 { want = (index($0, "%_rc" k "_fl_" id " =w loaduh %_rc" k "_fa_" id)) ? 3 : 0; next }
    want == 3 { want = (index($0, "%_rc" k "_im_" id " =w and %_rc" k "_fl_" id ", 2")) ? 4 : 0; next }
    want == 4 { if ($0 == "    jnz %_rc" k "_im_" id ", @_rc" k "_end_" id ", @_rc" k "_slow_" id) n++; want = 0; next }
    END { print n + 0 }')"
  [ "$NIMM" = "$NSITE" ] || { echo "FAIL: $FN: $NIMM of $NSITE miss blocks start with the immortal check" >&2; printf '%s\n' "$BODY" >&2; exit 1; }
  NMT="$(printf '%s\n' "$BODY" | grep -c 'loadw \$pion_rc_key$' || true)"
  [ "$NMT" = 1 ] || {
    echo "FAIL: $FN: pion_rc_key must be loaded once, by the %_rc_tid prologue ($NMT loads, $NSITE sites)" >&2; exit 1; }
done
echo "  mt_immortal dev == release: $IMM_OUT; miss -> immortal -> end / runtime call (OK)"

# Count the runtime calls of the release object (GNU ld `--wrap`; other linkers
# skip): MT immortal traffic stays inline (~216k calls before the immortal
# check moved ahead of pion_rc_key), frozen non-immortal records keep calling.
cat > "$TMP_DIR/rc_count.c" <<'CEOF'
#include <stdatomic.h>
#include <stdio.h>
#include "pion_rt.h"
#include "pion_prof.h"
void __real_pion_rc_inc(void *o);
void __real_pion_rc_dec(void *o);
static _Atomic unsigned long n_imm, n_other;
static void count(void *o) {
    if (!o) return;
    if (((PionHeader *)o - 1)->flags & PION_FLAG_IMMORTAL) atomic_fetch_add(&n_imm, 1);
    else atomic_fetch_add(&n_other, 1);
}
void __wrap_pion_rc_inc(void *o) { count(o); __real_pion_rc_inc(o); }
void __wrap_pion_rc_dec(void *o) { count(o); __real_pion_rc_dec(o); }
/* --profile=rc disables expansion and labels surviving calls. Forward those
 * calls to the same counter and uninstrumented runtime as the release object. */
void pion_prof_rc_inc_site(void *o, uint64_t site) { (void)site; __wrap_pion_rc_inc(o); }
void pion_prof_rc_dec_site(void *o, uint64_t site) { (void)site; __wrap_pion_rc_dec(o); }
void *pion_prof_alloc_uninit_site(uint32_t n, uint16_t tag, PionDropFn drop, uint64_t site) {
    (void)site;
    return pion_alloc_uninit(n, tag, drop);
}
void *pion_prof_alloc_site(uint32_t n, uint16_t tag, PionDropFn drop, uint64_t site) {
    (void)site;
    return pion_alloc(n, tag, drop);
}
__attribute__((destructor)) static void report(void) {
    fprintf(stderr, "rc_calls immortal=%lu other=%lu\n", atomic_load(&n_imm), atomic_load(&n_other));
}
CEOF
RT_NATIVE="${PION_RT_LIB:-}"
if [ -z "$RT_NATIVE" ] || [ ! -f "$RT_NATIVE" ]; then RT_NATIVE="$ROOT_DIR/runtime/pion_rt.c"; fi
# Probe linker `--wrap` support on a minimal program only (`probe` is never
# defined, so only a working `--wrap` links it; macOS ld64 has none: skip);
# once supported, building, linking and running the counter fail closed.
cat > "$TMP_DIR/wrap_probe.c" <<'CEOF'
int probe(void);
int __wrap_probe(void) { return 0; }
int main(void) { return probe(); }
CEOF
if "$CC_BIN" "$TMP_DIR/wrap_probe.c" -Wl,--wrap=probe -o "$TMP_DIR/wrap_probe" >/dev/null 2>&1 &&
  "$TMP_DIR/wrap_probe"; then
  # ARM64 and x86_64 calls also enter through the runtime's register stubs
  # (pion_rc_{inc,dec}_xN: mov x0, xN; b pion_rc_{inc,dec}), whose branch is
  # internal to the runtime object and may bypass GNU ld --wrap (an
  # intra-object branch): wrap every stub the
  # object calls too, with the same move ahead of the counting wrapper.
  set -- "$TMP_DIR/imm.o"
  case "$(uname -s):$(uname -m)" in
    Linux:x86_64|Linux:aarch64|Linux:arm64)
      PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --profile=rc \
        --emit-obj "$TMP_DIR/no_inline.o" --emit-ssa "$TMP_DIR/no_inline.ssa" "$SRC"
      if grep -q '\$pion_rc_key' "$TMP_DIR/no_inline.ssa"; then
        echo "FAIL: no-inline control contains an inline RC prologue" >&2; exit 1
      fi
      set -- "$@" "$TMP_DIR/no_inline.o" "$TMP_DIR/rel.o"
      ;;
  esac
  STUB_WRAPS=""
  arg=rdi
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) arg=rcx ;; esac
  for STUB in $(nm -u "$@" | awk '{print $NF}' | grep -E '^pion_rc_(inc|dec)_x[0-9]+$' | sort -u); do
    STUB_WRAPS="$STUB_WRAPS -Wl,--wrap=$STUB"
    printf '__asm__(".text\\n.p2align 2\\n.globl __wrap_%s\\n__wrap_%s:\\nmov x0, x%s\\nb __wrap_%s\\n");\n' \
      "$STUB" "$STUB" "${STUB##*_x}" "${STUB%_x*}" >> "$TMP_DIR/rc_count.c"
  done
  # x86_64 passes the first argument in rdi on ELF, rcx on Win64.
  for STUB in $(nm -u "$@" | awk '{print $NF}' | grep -E '^pion_rc_(inc|dec)_(rax|rbx|rcx|rdx|rsi|rdi|r8|r9|r10|r11|r12|r13|r14|r15)$' | sort -u); do
    STUB_WRAPS="$STUB_WRAPS -Wl,--wrap=$STUB"
    printf '__asm__(".text\\n.p2align 4\\n.globl __wrap_%s\\n__wrap_%s:\\nmovq %%%s, %%%s\\njmp __wrap_%s\\n");\n' \
      "$STUB" "$STUB" "${STUB##*_}" "$arg" "${STUB%_*}" >> "$TMP_DIR/rc_count.c"
  done
  # shellcheck disable=SC2086
  "$CC_BIN" -I"$ROOT_DIR/runtime" "$TMP_DIR/imm.o" "$TMP_DIR/rc_count.c" "$RT_NATIVE" \
    -Wl,--wrap=pion_rc_inc -Wl,--wrap=pion_rc_dec $STUB_WRAPS -lm -lpthread -o "$TMP_DIR/imm_wrap" ||
    { echo "FAIL: mt_immortal --wrap call counter failed to build" >&2; exit 1; }
  WRAP_OUT="$("$TMP_DIR/imm_wrap" 2>"$TMP_DIR/imm_wrap.err")" ||
    { echo "FAIL: mt_immortal --wrap run failed" >&2; cat "$TMP_DIR/imm_wrap.err" >&2; exit 1; }
  [ "$WRAP_OUT" = "$IMM_EXPECTED" ] || { echo "FAIL: mt_immortal --wrap output '$WRAP_OUT'" >&2; exit 1; }
  COUNTS="$(cat "$TMP_DIR/imm_wrap.err")"
  N_IMM="$(printf '%s\n' "$COUNTS" | sed -n 's/^rc_calls immortal=\([0-9]*\) other=[0-9]*$/\1/p')"
  N_OTHER="$(printf '%s\n' "$COUNTS" | sed -n 's/^rc_calls immortal=[0-9]* other=\([0-9]*\)$/\1/p')"
  [ -n "$N_IMM" ] && [ -n "$N_OTHER" ] || { echo "FAIL: no rc_calls report: '$COUNTS'" >&2; exit 1; }
  # Immortal calls left: sites outside the expanded loops (a few dozen).
  [ "$N_IMM" -lt 1000 ] || { echo "FAIL: $N_IMM pion_rc_inc/dec calls on immortal objects" >&2; exit 1; }
  # frozen_loop alone: 2 * ceil(20000 / 3) frozen calls in MT.
  [ "$N_OTHER" -ge 13334 ] || { echo "FAIL: only $N_OTHER calls on non-immortal objects (frozen path skipped?)" >&2; exit 1; }
  echo "  mt_immortal runtime calls: immortal=$N_IMM (< 1000), non-immortal=$N_OTHER (>= 13334) (OK)"
  if [ -f "$TMP_DIR/no_inline.o" ]; then
    COUNT_EXPECTED="$("$TMP_DIR/dev" rc-count)"
    for OBJ in no_inline rel; do
      # shellcheck disable=SC2086
      "$CC_BIN" -I"$ROOT_DIR/runtime" "$TMP_DIR/$OBJ.o" "$TMP_DIR/rc_count.c" "$RT_NATIVE" \
        -Wl,--wrap=pion_rc_inc -Wl,--wrap=pion_rc_dec $STUB_WRAPS -lm -lpthread -o "$TMP_DIR/${OBJ}_wrap"
      WRAP_OUT="$(PION_HEAP_MAX_MB=0 "$TMP_DIR/${OBJ}_wrap" rc-count 2>"$TMP_DIR/${OBJ}_wrap.err")"
      [ "$WRAP_OUT" = "$COUNT_EXPECTED" ] || { echo "FAIL: $OBJ --wrap output '$WRAP_OUT'" >&2; exit 1; }
    done
    # Immortal and null values can still bypass the runtime at expanded sites.
    # Count only non-null, non-immortal objects for the no-inline comparison.
    NO_INLINE_COUNTS="$(sed -n 's/^rc_calls .* other=\([0-9]*\)$/\1/p' "$TMP_DIR/no_inline_wrap.err")"
    REL_COUNTS="$(sed -n 's/^rc_calls .* other=\([0-9]*\)$/\1/p' "$TMP_DIR/rel_wrap.err")"
    [ -n "$NO_INLINE_COUNTS" ] && [ "$NO_INLINE_COUNTS" = "$REL_COUNTS" ] || {
      echo "FAIL: unlimited heap RC calls differ (no-inline=$NO_INLINE_COUNTS, release=$REL_COUNTS)" >&2; exit 1; }
    WRAP_OUT="$(PION_HEAP_MAX_MB=16385 "$TMP_DIR/rel_wrap" rc-count 2>"$TMP_DIR/over_cap_wrap.err")"
    [ "$WRAP_OUT" = "$COUNT_EXPECTED" ] || { echo "FAIL: 16385 MiB --wrap output '$WRAP_OUT'" >&2; exit 1; }
    OVER_CAP_COUNTS="$(sed -n 's/^rc_calls .* other=\([0-9]*\)$/\1/p' "$TMP_DIR/over_cap_wrap.err")"
    [ "$NO_INLINE_COUNTS" = "$OVER_CAP_COUNTS" ] || {
      echo "FAIL: 16385 MiB heap RC calls differ (no-inline=$NO_INLINE_COUNTS, release=$OVER_CAP_COUNTS)" >&2; exit 1; }
    WRAP_OUT="$(PION_HEAP_MAX_MB=16384 "$TMP_DIR/rel_wrap" rc-count 2>"$TMP_DIR/bounded_wrap.err")"
    [ "$WRAP_OUT" = "$COUNT_EXPECTED" ] || { echo "FAIL: bounded heap --wrap output '$WRAP_OUT'" >&2; exit 1; }
    BOUNDED_COUNTS="$(sed -n 's/^rc_calls .* other=\([0-9]*\)$/\1/p' "$TMP_DIR/bounded_wrap.err")"
    [ -n "$BOUNDED_COUNTS" ] && [ "$BOUNDED_COUNTS" -lt "$REL_COUNTS" ] || {
      echo "FAIL: bounded heap did not elide RC calls (bounded=$BOUNDED_COUNTS, unlimited=$REL_COUNTS)" >&2; exit 1; }
    echo "  non-immortal RC calls: no-inline=$NO_INLINE_COUNTS unlimited=$REL_COUNTS over-cap=$OVER_CAP_COUNTS bounded=$BOUNDED_COUNTS (OK)"
  fi
else
  echo "  NOTE: linker without --wrap; mt_immortal call counts skipped"
fi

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
  for OBJ in rel imm; do
    WANT="$EXPECTED"
    [ "$OBJ" = imm ] && WANT="$IMM_EXPECTED"
    "$CC_BIN" "-fsanitize=$1" "$TMP_DIR/$OBJ.o" "$TMP_DIR/libpionrt_$1.a" -lm -lpthread \
      -o "$TMP_DIR/${OBJ}_$1" || { echo "FAIL: $2 link failed ($OBJ)" >&2; exit 1; }
    SAN_OUT="$(ASAN_OPTIONS=halt_on_error=1 TSAN_OPTIONS=halt_on_error=1 "$TMP_DIR/${OBJ}_$1")" ||
      { echo "FAIL: $2 run failed ($OBJ)" >&2; exit 1; }
    [ "$SAN_OUT" = "$WANT" ] || { echo "FAIL: $2 output '$SAN_OUT' ($OBJ)" >&2; exit 1; }
  done
  echo "  $2: OK (mt_inline_rc + mt_immortal)"
}
san_check address "ASan + LSan"
san_check thread "TSan"
echo "[PASS] mt_inline_rc"
