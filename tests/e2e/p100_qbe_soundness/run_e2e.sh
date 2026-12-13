#!/bin/sh
# P100: QBE soundness regressions found by the Lean-model review of vendor/qbe
# (tests/tv/qbe_bugs B7-B13):
#   QBE-1 copy.c dwl: a phi refuted in one arm of an `and` (or proved only by
#         a refuted cycle assumption) must not count as narrow in the other
#         arm, or `& 65535` is dropped;
#   QBE-2 gvn.c usecls: `jnz` tests 32 bits, a 64-bit `ret` of the tested temp
#         on the zero edge is not 0;
#   QBE-3 load.c loadopt: forwarding a narrow store to a load at a higher
#         offset masks the bits shifted down from above the stored bytes;
#   QBE-4 mem.c promote: an l-class loadsw/loaduw of a promoted 4-byte slot
#         extends 32 -> 64 bits;
#   QBE-5 copy.c copyref: `=l cnew %w, 0` is not replaced by the w temp,
#         nor (phicopyref, B13) an l 0/1 phi by the w jnz argument.
# 1. the 10-line pure-Pion QBE-1 reproducer: dev, --release and Wasm32 print
#    the masked value 22136 (0x5678), not 305419896 (0x12345678);
# 2. tests/tv/qbe_bugs through the host's text assembly and --obj with exact
#    results, arm64_apple / amd64_sysv text + --obj all emitted, and the
#    `qbe -d MG` trace of B7-B9, B11a/b, B12, B13 (w) validated by qbe-tv --strict.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"
BUGS="$ROOT_DIR/tests/tv/qbe_bugs"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"

# 1. QBE-1 from pure Pion: `p & (p | 1)` of a phi, then `& 65535`.
cat <<'PION' > "$TMP_DIR/mask.pion"
fn mask16(c : Bool, x : Int, y : Int) -> Int {
  let p = if c { x } else { y }
  (p & (p | 1)) & 65535
}

fn main(world : World) -> Unit {
  let xs = [0x12345678, 3]
  io_println(world, mask16(true, 0x12345678, 3).to_string())
  io_println(world, mask16(xs.length() == 2, xs[0], xs[1]).to_string())
}
PION
WANT="22136
22136"
"$PIONC" build -o "$TMP_DIR/mask_dev" "$TMP_DIR/mask.pion"
"$PIONC" build --release -o "$TMP_DIR/mask_rel" "$TMP_DIR/mask.pion"
"$PIONC" build --target wasm32 -o "$TMP_DIR/mask.wasm" "$TMP_DIR/mask.pion"
for run in "dev:$TMP_DIR/mask_dev" "release:$TMP_DIR/mask_rel" "wasm32:node $WASM_RT $TMP_DIR/mask.wasm"; do
  label=${run%%:*}
  OUT=$(${run#*:})
  if [ "$OUT" != "$WANT" ]; then
    echo "FAIL: p100 QBE-1 Pion $label printed '$OUT', want 22136 twice" >&2
    exit 1
  fi
  echo "p100 QBE-1 Pion $label -> $(printf '%s' "$OUT" | tr '\n' ' ')"
done

# 2. SSA reproducers + C driver: host text asm and --obj run with exact results.
"$QBE" -o "$TMP_DIR/bugs.s" "$BUGS/qbe_bugs.ssa"
cc "$TMP_DIR/bugs.s" "$BUGS/driver.c" -o "$TMP_DIR/bugs_asm"
"$TMP_DIR/bugs_asm"
case "$(uname -s):$(uname -m)" in
  Darwin:arm64|Linux:x86_64|Linux:amd64)
    "$QBE" --obj -o "$TMP_DIR/bugs.o" "$BUGS/qbe_bugs.ssa"
    cc "$TMP_DIR/bugs.o" "$BUGS/driver.c" -o "$TMP_DIR/bugs_obj"
    "$TMP_DIR/bugs_obj"
    ;;
esac
for t in amd64_sysv arm64_apple; do
  "$QBE" -t "$t" -o "$TMP_DIR/bugs_$t.s" "$BUGS/qbe_bugs.ssa"
  "$QBE" -t "$t" --obj -o "$TMP_DIR/bugs_$t.o" "$BUGS/qbe_bugs.ssa"
  test -s "$TMP_DIR/bugs_$t.s"
  test -s "$TMP_DIR/bugs_$t.o"
done
# QBE-3: after load elimination the forwarded halfword keeps its `and 255`.
"$QBE" -d MG -o /dev/null "$BUGS/qbe_bugs.ssa" 2> "$TMP_DIR/bugs.mg"
awk '/^\*\*\*\* Function bug10_load_shr_mask /{f=1} f&&/^> After load elimination:/{l=1} l&&/^}/{exit} l{print}' \
  "$TMP_DIR/bugs.mg" > "$TMP_DIR/bug10.le"
if ! grep -q '=w and %ld\.[0-9]*, 255$' "$TMP_DIR/bug10.le"; then
  cat "$TMP_DIR/bug10.le" >&2
  echo "FAIL: p100 QBE-3 load forwarding lost its mask" >&2
  exit 1
fi

# B13: the l 0/1 phi stays, the w one still folds into the jnz argument.
gvn_of() {
  awk -v fn="$1" '$0 == "**** Function " fn " ****" {f=1} f&&/^> After GVN:/{l=1} l&&/^}/{exit} l{print}' "$TMP_DIR/bugs.mg"
}
if ! gvn_of bug13_phi_width_l | grep -q '=l phi '; then
  gvn_of bug13_phi_width_l >&2
  echo "FAIL: p100 B13 l phi was replaced" >&2
  exit 1
fi
if gvn_of bug13_phi_width_w | grep -q ' phi '; then
  gvn_of bug13_phi_width_w >&2
  echo "FAIL: p100 B13 w phi no longer folds" >&2
  exit 1
fi

# 3. qbe-tv on the real optimiser's trace (bug13_phi_width_l: see test-tv.sh,
#    its unchanged l phi is checked in step 2).
"$PIONC" build -o "$TMP_DIR/qbe-tv" "$ROOT_DIR/tools/qbe_tv_cli"
set +e
TV=$("$TMP_DIR/qbe-tv" --trace "$TMP_DIR/bugs.mg" --strict)
set -e
for f in bug7_dwl_phi_retry bug7b_dwl_nested_cycle bug8_dwl_phi_cycle bug9_gvn_jnz_retl \
         bug11a_promote_loadsw bug11b_promote_loaduw bug12_cnew_l_result \
         bug13_phi_width_w; do
  if ! printf '%s\n' "$TV" | grep -qx "VALIDATED $f"; then
    printf '%s\n' "$TV" >&2
    echo "FAIL: p100 qbe-tv did not validate $f" >&2
    exit 1
  fi
done

# 4. rega.c pmgen() slot-involved parallel-move cycles (Reg<->Slot, Slot<->Slot,
#    rho fan-out, bigframe alloc16 32768, w/l/s/d) across all 6 targets (asm + --obj).
python3 - "$TMP_DIR/pm_slot_cycle.ssa" <<'PY'
import sys
lines = []
# w: 32 live values, pairwise 2-cycles, 3-cycle, and rho fan-out (p27 <- p0)
lines.append("export function w $pm_slot_cycle_w(w %n, w %seed) {")
lines.append("@start")
for k in range(32):
    lines.append(f"\t%i{k} =w add %seed, {k + 1}")
lines.append("\tjmp @loop")
lines.append("@loop")
lines.append("\t%cnt =w phi @start %n, @body %cnt1")
for k in range(32):
    src = (k ^ 1) if k < 24 else (26 if k == 24 else (24 if k == 25 else (25 if k == 26 else (0 if k == 27 else k))))
    lines.append(f"\t%p{k} =w phi @start %i{k}, @body %p{src}")
lines.append("\tjnz %cnt, @body, @done")
lines.append("@body")
lines.append("\t%cnt1 =w sub %cnt, 1")
lines.append("\tjmp @loop")
lines.append("@done")
lines.append("\t%acc0 =w copy 0")
for k in range(32):
    lines.append(f"\t%m{k} =w mul %p{k}, {k + 3}")
    lines.append(f"\t%acc{k+1} =w add %acc{k}, %m{k}")
lines.append("\tret %acc32")
lines.append("}")

# l + bigframe (escaped alloc16 32768 forces a genuine >32 KiB stack frame on arm64/rv64/amd64)
lines.append("export function l $pm_slot_cycle_l_big(w %n, l %seed) {")
lines.append("@start")
lines.append("\t%buf =l alloc16 32768")
lines.append("\t%b0 =l call $pm_touch_buf(l %buf, l %seed)")
for k in range(32):
    lines.append(f"\t%i{k} =l add %seed, {k * 1000003 + 7}")
lines.append("\tjmp @loop")
lines.append("@loop")
lines.append("\t%cnt =w phi @start %n, @body %cnt1")
for k in range(32):
    src = (k ^ 1) if k < 28 else ((k - 28 + 1) % 4 + 28)
    lines.append(f"\t%p{k} =l phi @start %i{k}, @body %p{src}")
lines.append("\tjnz %cnt, @body, @done")
lines.append("@body")
lines.append("\t%cnt1 =w sub %cnt, 1")
lines.append("\tjmp @loop")
lines.append("@done")
lines.append("\t%b1 =l loadl %buf")
lines.append("\t%acc0 =l add %b0, %b1")
for k in range(32):
    lines.append(f"\t%m{k} =l mul %p{k}, {k + 5}")
    lines.append(f"\t%acc{k+1} =l add %acc{k}, %m{k}")
lines.append("\tret %acc32")
lines.append("}")

# l + 320 live rotated values (forces >2048 B far-offset RSlot<-RSlot and RSlot<-RCon copies on RV64)
lines.append("export function l $pm_slot_cycle_l_far320(w %n, l %seed) {")
lines.append("@start")
for k in range(320):
    if k < 8 or k >= 312:
        continue
    lines.append(f"\t%i{k} =l add %seed, {3 * k + 7}")
lines.append("\tjmp @loop")
lines.append("@loop")
lines.append("\t%cnt =w phi @start %n, @body %cnt1")
for k in range(320):
    init = str(1000000 + k * 17) if (k < 8 or k >= 312) else f"%i{k}"
    lines.append(f"\t%p{k} =l phi @start {init}, @body %p{k ^ 1}")
lines.append("\tjnz %cnt, @body, @done")
lines.append("@body")
lines.append("\t%cnt1 =w sub %cnt, 1")
lines.append("\tjmp @loop")
lines.append("@done")
lines.append("\t%acc0 =l copy 0")
for k in range(320):
    lines.append(f"\t%m{k} =l mul %p{k}, {k + 1}")
    lines.append(f"\t%acc{k+1} =l add %acc{k}, %m{k}")
lines.append("\tret %acc320")
lines.append("}")

# d: 36 live doubles (>31 arm64 FPRs, >15 amd64 XMMs)
lines.append("export function d $pm_slot_cycle_d(w %n, d %seed) {")
lines.append("@start")
for k in range(36):
    lines.append(f"\t%i{k} =d add %seed, d_{k + 1}.25")
lines.append("\tjmp @loop")
lines.append("@loop")
lines.append("\t%cnt =w phi @start %n, @body %cnt1")
for k in range(36):
    src = (k ^ 1) if k < 32 else ((k - 32 + 1) % 4 + 32)
    lines.append(f"\t%p{k} =d phi @start %i{k}, @body %p{src}")
lines.append("\tjnz %cnt, @body, @done")
lines.append("@body")
lines.append("\t%cnt1 =w sub %cnt, 1")
lines.append("\tjmp @loop")
lines.append("@done")
lines.append("\t%acc0 =d copy d_0.0")
for k in range(36):
    lines.append(f"\t%m{k} =d mul %p{k}, d_{k + 2}.0")
    lines.append(f"\t%acc{k+1} =d add %acc{k}, %m{k}")
lines.append("\tret %acc36")
lines.append("}")

# s: 36 live single-precision floats
lines.append("export function s $pm_slot_cycle_s(w %n, s %seed) {")
lines.append("@start")
for k in range(36):
    lines.append(f"\t%i{k} =s add %seed, s_{k + 1}.5")
lines.append("\tjmp @loop")
lines.append("@loop")
lines.append("\t%cnt =w phi @start %n, @body %cnt1")
for k in range(36):
    src = (k ^ 1) if k < 32 else ((k - 32 + 1) % 4 + 32)
    lines.append(f"\t%p{k} =s phi @start %i{k}, @body %p{src}")
lines.append("\tjnz %cnt, @body, @done")
lines.append("@body")
lines.append("\t%cnt1 =w sub %cnt, 1")
lines.append("\tjmp @loop")
lines.append("@done")
lines.append("\t%acc0 =s copy s_0.0")
for k in range(36):
    lines.append(f"\t%m{k} =s mul %p{k}, s_{k + 2}.0")
    lines.append(f"\t%acc{k+1} =s add %acc{k}, %m{k}")
lines.append("\tret %acc36")
lines.append("}")
open(sys.argv[1], "w").write("\n".join(lines) + "\n")
PY

cat <<'C' > "$TMP_DIR/pm_drv.c"
#include <stdint.h>
#include <stdio.h>
int32_t pm_slot_cycle_w(int32_t n, int32_t seed);
int64_t pm_slot_cycle_l_big(int32_t n, int64_t seed);
int64_t pm_slot_cycle_l_far320(int32_t n, int64_t seed);
double pm_slot_cycle_d(int32_t n, double seed);
float pm_slot_cycle_s(int32_t n, float seed);

int64_t pm_touch_buf(int64_t *buf, int64_t seed) {
	buf[0] = seed;
	buf[4095] = seed ^ 0x55AA55AA55AA55AALL;
	return buf[4095];
}

static int32_t ref_w(int32_t n, int32_t seed) {
	int32_t p[32], q[32], acc = 0;
	for (int k = 0; k < 32; k++) p[k] = seed + k + 1;
	for (int it = 0; it < n; it++) {
		for (int k = 0; k < 32; k++) {
			int s = k < 24 ? (k ^ 1) : (k == 24 ? 26 : k == 25 ? 24 : k == 26 ? 25 : k == 27 ? 0 : k);
			q[k] = p[s];
		}
		for (int k = 0; k < 32; k++) p[k] = q[k];
	}
	for (int k = 0; k < 32; k++) acc += p[k] * (k + 3);
	return acc;
}
static int64_t ref_l(int32_t n, int64_t seed) {
	int64_t p[32], q[32], acc = (seed ^ 0x55AA55AA55AA55AALL) + seed;
	for (int k = 0; k < 32; k++) p[k] = seed + (int64_t)k * 1000003LL + 7LL;
	for (int it = 0; it < n; it++) {
		for (int k = 0; k < 32; k++) {
			int s = k < 28 ? (k ^ 1) : ((k - 28 + 1) % 4 + 28);
			q[k] = p[s];
		}
		for (int k = 0; k < 32; k++) p[k] = q[k];
	}
	for (int k = 0; k < 32; k++) acc += p[k] * (int64_t)(k + 5);
	return acc;
}
static int64_t ref_l_far320(int32_t n, int64_t seed) {
	uint64_t p[320], q[320], acc = 0;
	for (int k = 0; k < 320; k++) {
		p[k] = (k < 8 || k >= 312) ? (uint64_t)(1000000ULL + (uint64_t)k * 17ULL)
		                           : (uint64_t)seed + (uint64_t)(3 * k + 7);
	}
	for (int it = 0; it < n; it++) {
		for (int k = 0; k < 320; k++) q[k] = p[k ^ 1];
		for (int k = 0; k < 320; k++) p[k] = q[k];
	}
	for (int k = 0; k < 320; k++) acc += p[k] * (uint64_t)(k + 1);
	return (int64_t)acc;
}
static double ref_d(int32_t n, double seed) {
	double p[36], q[36], acc = 0.0;
	for (int k = 0; k < 36; k++) p[k] = seed + (double)(k + 1) + 0.25;
	for (int it = 0; it < n; it++) {
		for (int k = 0; k < 36; k++) {
			int s = k < 32 ? (k ^ 1) : ((k - 32 + 1) % 4 + 32);
			q[k] = p[s];
		}
		for (int k = 0; k < 36; k++) p[k] = q[k];
	}
	for (int k = 0; k < 36; k++) acc += p[k] * (double)(k + 2);
	return acc;
}
static float ref_s(int32_t n, float seed) {
	float p[36], q[36], acc = 0.0f;
	for (int k = 0; k < 36; k++) p[k] = seed + (float)(k + 1) + 0.5f;
	for (int it = 0; it < n; it++) {
		for (int k = 0; k < 36; k++) {
			int s = k < 32 ? (k ^ 1) : ((k - 32 + 1) % 4 + 32);
			q[k] = p[s];
		}
		for (int k = 0; k < 36; k++) p[k] = q[k];
	}
	for (int k = 0; k < 36; k++) acc += p[k] * (float)(k + 2);
	return acc;
}
int main(void) {
	int fails = 0;
	for (int n = 0; n <= 7; n++) {
		if (pm_slot_cycle_w(n, 17) != ref_w(n, 17)) { printf("FAIL w n=%d\n", n); fails++; }
		if (pm_slot_cycle_l_big(n, 0x123456789LL) != ref_l(n, 0x123456789LL)) { printf("FAIL l n=%d\n", n); fails++; }
		if (pm_slot_cycle_l_far320(n, 0x123456789LL) != ref_l_far320(n, 0x123456789LL)) { printf("FAIL far320 n=%d\n", n); fails++; }
		if (pm_slot_cycle_d(n, 3.5) != ref_d(n, 3.5)) { printf("FAIL d n=%d\n", n); fails++; }
		if (pm_slot_cycle_s(n, 2.5f) != ref_s(n, 2.5f)) { printf("FAIL s n=%d\n", n); fails++; }
	}
	return fails ? 1 : 0;
}
C

"$QBE" -o "$TMP_DIR/pm_host.s" "$TMP_DIR/pm_slot_cycle.ssa"
cc "$TMP_DIR/pm_host.s" "$TMP_DIR/pm_drv.c" -o "$TMP_DIR/pm_host_asm"
"$TMP_DIR/pm_host_asm"
case "$(uname -s):$(uname -m)" in
  Darwin:arm64|Linux:x86_64|Linux:amd64|Linux:aarch64)
    "$QBE" --obj -o "$TMP_DIR/pm_host.o" "$TMP_DIR/pm_slot_cycle.ssa"
    cc "$TMP_DIR/pm_host.o" "$TMP_DIR/pm_drv.c" -o "$TMP_DIR/pm_host_obj"
    "$TMP_DIR/pm_host_obj"
    ;;
esac
for t in amd64_sysv amd64_win arm64_apple arm64 arm64_win rv64; do
  "$QBE" -t "$t" -d R -o /dev/null "$TMP_DIR/pm_slot_cycle.ssa" 2> "$TMP_DIR/pm_$t.R"
  if grep -Eq 'swap[wlsd].*S[0-9]|swap[wlsd].*, S[0-9]' "$TMP_DIR/pm_$t.R"; then
    echo "FAIL: p100 rega emitted Oswap with RSlot for target $t" >&2
    exit 1
  fi
  "$QBE" -t "$t" -o "$TMP_DIR/pm_$t.s" "$TMP_DIR/pm_slot_cycle.ssa"
  test -s "$TMP_DIR/pm_$t.s"
  if [ "$t" != "rv64" ]; then
    "$QBE" -t "$t" --obj -o "$TMP_DIR/pm_$t.o" "$TMP_DIR/pm_slot_cycle.ssa"
    test -s "$TMP_DIR/pm_$t.o"
  fi
done

# Verify pm_slot_cycle_l_big actually kept its >32 KiB stack frame on arm64_apple and
# pm_slot_cycle_l_far320 actually exercised far-offset (>2048 B) RSlot<-RSlot copies
# on rv64 (preventing silent dead-alloc/promotion false passes).
python3 - "$TMP_DIR/pm_arm64_apple.s" "$TMP_DIR/pm_rv64.s" <<'PY'
import re, sys
arm_s = open(sys.argv[1]).read()
rv_s = open(sys.argv[2]).read()
m_arm = re.search(r'_pm_slot_cycle_l_big:.*?(?=\n\.globl|\Z)', arm_s, re.S)
assert m_arm, "missing _pm_slot_cycle_l_big in arm64_apple asm"
big_body = m_arm.group(0)
assert re.search(r'\bmov\s+x16,\s*#3[2-9]\d\d\d\b', big_body), (
    "expected >32 KiB frame allocation in _pm_slot_cycle_l_big"
)
m_rv = re.search(r'pm_slot_cycle_l_far320:.*?(?=\n\.globl|\Z)', rv_s, re.S)
assert m_rv, "missing pm_slot_cycle_l_far320 in rv64 asm"
rv_body = m_rv.group(0)
far_ld = len(re.findall(r'\bfld\s+ft11,\s*0\(t6\)', rv_body))
far_st = len(re.findall(r'\bfsd\s+ft11,\s*0\(t6\)', rv_body))
assert far_ld > 0 and far_st > 0, (
    f"expected RV64 far-offset RSlot<-RSlot copies via ft11/0(t6), got ld={far_ld} st={far_st}"
)
PY

# Verify arm64_apple --obj Mach-O LC_SEGMENT_64 layout invariants:
# - non-zerofill sections precede zerofill sections
# - every file-backed section has (offset - seg.fileoff == addr) and natural alignment
# - seg.filesize <= seg.vmsize even for odd-word (4 mod 8) __text + __literal4 / align-16 / __bss / TLV
# Use two non-fmov float constants in 1-op and 2-op variants so at least one guarantees
# (__text.size % 8 == 4) immediately followed by __literal4 (align 2^2 = 4).
cat <<'SSA' > "$TMP_DIR/macho_odd_lit4_a.ssa"
export function s $macho_odd_lit4_a(s %a) {
@start
	%x =s add %a, s_1.234567
	ret %x
}
SSA

cat <<'SSA' > "$TMP_DIR/macho_odd_lit4_b.ssa"
export function s $macho_odd_lit4_b(s %a) {
@start
	%x =s add %a, s_1.234567
	%y =s add %x, %a
	ret %y
}
SSA

cat <<'SSA' > "$TMP_DIR/macho_mixed_sec.ssa"
data $m_const16 = align 16 { l 11, l 22 }
data $m_data = align 8 { l 33 }
data $m_bss = align 16 { z 48 }
thread data $m_tls = align 8 { l 77 }
export function l $macho_mixed_read() {
@start
	%a =l loadl $m_const16
	%b =l loadl $m_data
	%c =l loadl $m_bss
	%d =l loadl thread $m_tls
	%s1 =l add %a, %b
	%s2 =l add %s1, %c
	%s3 =l add %s2, %d
	ret %s3
}
SSA

cat <<'SSA' > "$TMP_DIR/macho_empty.ssa"
SSA

"$QBE" -t arm64_apple --obj -o "$TMP_DIR/macho_odd_lit4_a.o" "$TMP_DIR/macho_odd_lit4_a.ssa"
"$QBE" -t arm64_apple --obj -o "$TMP_DIR/macho_odd_lit4_b.o" "$TMP_DIR/macho_odd_lit4_b.ssa"
"$QBE" -t arm64_apple --obj -o "$TMP_DIR/macho_mixed_sec.o" "$TMP_DIR/macho_mixed_sec.ssa"
"$QBE" -t arm64_apple --obj -o "$TMP_DIR/macho_empty.o" "$TMP_DIR/macho_empty.ssa"

python3 - "$TMP_DIR/macho_odd_lit4_a.o" "$TMP_DIR/macho_odd_lit4_b.o" "$TMP_DIR/macho_mixed_sec.o" "$TMP_DIR/macho_empty.o" "$TMP_DIR/pm_arm64_apple.o" <<'PY'
import struct, sys

MH_MAGIC_64 = 0xfeedfacf
LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x2
S_ZEROFILL = 0x1
S_THREAD_LOCAL_ZEROFILL = 0x12

saw_odd_text_with_lit4 = False
saw_mixed_align16_tlv_bss = False

for path in sys.argv[1:]:
    buf = open(path, "rb").read()
    magic, cputype, cpusub, filetype, ncmds, sizeofcmds, flags, res = struct.unpack_from("<IIIIIIII", buf, 0)
    assert magic == MH_MAGIC_64, f"{path}: bad magic {magic:#x}"
    off = 32
    found_seg = False
    nsects_total = 0
    symtab_info = None
    sects_seen = {}
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", buf, off)
        if cmd == LC_SEGMENT_64:
            found_seg = True
            _, vmaddr, vmsize, fileoff, filesize, maxprot, initprot, nsects, sflags = struct.unpack_from(
                "<16sQQQQIIII", buf, off + 8
            )
            assert vmaddr == 0, f"{path}: seg vmaddr={vmaddr}"
            assert filesize <= vmsize, f"{path}: LC_SEGMENT_64 filesize ({filesize}) > vmsize ({vmsize})"
            assert fileoff + filesize <= len(buf), f"{path}: segment overflows file"
            nsects_total = nsects
            seen_zf = False
            sec_off = off + 72
            for si in range(nsects):
                sectname, segname, addr, size, soff, align, reloff, nreloc, secflags, r1, r2, r3 = struct.unpack_from(
                    "<16s16sQQIIIIIIII", buf, sec_off + si * 80
                )
                sname = sectname.split(b"\0", 1)[0].decode("ascii", "replace")
                sects_seen[sname] = (size, align)
                al = 1 << align
                assert addr % al == 0, f"{path}: sect {si} ({sname}) addr {addr} not {al}-aligned"
                stype = secflags & 0xff
                is_zf = stype in (S_ZEROFILL, S_THREAD_LOCAL_ZEROFILL)
                if is_zf:
                    seen_zf = True
                    assert soff == 0, f"{path}: zerofill sect {si} ({sname}) has nonzero offset {soff}"
                else:
                    assert not seen_zf, f"{path}: non-zerofill sect {si} ({sname}) follows zerofill"
                    assert soff % al == 0, f"{path}: sect {si} ({sname}) offset {soff} not {al}-aligned"
                    assert soff - fileoff == addr, (
                        f"{path}: sect {si} ({sname}) offset-fileoff ({soff - fileoff}) != addr ({addr})"
                    )
                    assert soff + size <= fileoff + filesize, f"{path}: sect {si} ({sname}) exceeds seg filesize"
        elif cmd == LC_SYMTAB:
            symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", buf, off + 8)
            symtab_info = (symoff, nsyms, stroff, strsize)
        off += cmdsize
    assert found_seg, f"{path}: missing LC_SEGMENT_64"
    assert symtab_info is not None, f"{path}: missing LC_SYMTAB"
    symoff, nsyms, stroff, strsize = symtab_info
    for ni in range(nsyms):
        n_strx, n_type, n_sect, n_desc, n_value = struct.unpack_from("<IBBHQ", buf, symoff + ni * 16)
        if (n_type & 0x0e) == 0x0e:  # N_SECT
            assert 1 <= n_sect <= nsects_total, f"{path}: sym {ni} n_sect={n_sect} out of 1..{nsects_total}"
    if "__text" in sects_seen and "__literal4" in sects_seen:
        if (sects_seen["__text"][0] % 8) == 4 and sects_seen["__literal4"][1] == 2:
            saw_odd_text_with_lit4 = True
    if "__bss" in sects_seen and "__thread_vars" in sects_seen and "__data" in sects_seen:
        if sects_seen["__data"][1] >= 4:
            saw_mixed_align16_tlv_bss = True

assert saw_odd_text_with_lit4, "regression must cover (__text.size % 8 == 4) + __literal4 (align 4)"
assert saw_mixed_align16_tlv_bss, "regression must cover align-16 __data + __thread_vars + __bss"
PY

if [ "$(uname -s)" = "Darwin" ]; then
  for obj in "$TMP_DIR/macho_odd_lit4_a.o" "$TMP_DIR/macho_odd_lit4_b.o" "$TMP_DIR/macho_mixed_sec.o" "$TMP_DIR/macho_empty.o" "$TMP_DIR/pm_arm64_apple.o"; do
    nm "$obj" >/dev/null
    otool -l "$obj" >/dev/null
  done
  if [ "$(uname -m)" = "arm64" ]; then
    cat <<'C' > "$TMP_DIR/macho_drv.c"
#include <math.h>
#include <stdint.h>
#include <stdio.h>
float macho_odd_lit4_a(float a);
float macho_odd_lit4_b(float a);
int64_t macho_mixed_read(void);
int main(void) {
	if (fabsf(macho_odd_lit4_a(2.0f) - 3.234567f) > 1e-5f) { printf("FAIL lit4_a\n"); return 1; }
	if (fabsf(macho_odd_lit4_b(2.0f) - 5.234567f) > 1e-5f) { printf("FAIL lit4_b\n"); return 1; }
	if (macho_mixed_read() != 121LL) { printf("FAIL mixed=%lld\n", (long long)macho_mixed_read()); return 1; }
	return 0;
}
C
    cc "$TMP_DIR/macho_odd_lit4_a.o" "$TMP_DIR/macho_odd_lit4_b.o" "$TMP_DIR/macho_mixed_sec.o" "$TMP_DIR/macho_drv.c" -o "$TMP_DIR/macho_drv"
    "$TMP_DIR/macho_drv"
  fi
fi

# 6. RV64 >2 KiB stack-frame slot offsets in Jjnz, Jjtbl, and positive-offset Oaddr:
#    - Jjnz / Jjtbl with spilled RSlot arg at fp offset < -2048 must fixmem() via t6
#    - Oaddr with stack-passed aggregate arg at fp offset > 2047 must materialize via li+add
python3 - "$TMP_DIR/rv64_bigframe.ssa" <<'PY'
import sys
lines = []
lines.append("type :rvpair = { l, l }")

# (a) Far-offset spilled Jjnz arg (< -2048 from fp):
#     spill.c walks blocks in reverse RPO, so spilling %c in @bot FIRST assigns it
#     a low slot index (28 loop-hot values occupy all 25 RV64 GP regs across @bot_end
#     so %c remains RSlot at jnz), and then spilling 280 live l values in @start raises
#     fn->slot past 560 so slot(%c) = -4 * (fn->slot - s) < -2048.
lines.append("export function l $rv64_bigframe_jnz(w %c, l %seed) {")
lines.append("@start")
for k in range(280):
    lines.append(f"\t%v{k} =l add %seed, {k * 131 + 17}")
lines.append("\t%k0 =l call $rv64_noop(l %seed)")
lines.append("\t%acc0 =l copy %k0")
for k in range(280):
    lines.append(f"\t%acc{k+1} =l add %acc{k}, %v{k}")
lines.append("\tjmp @bot_prep")
lines.append("@bot_prep")
for k in range(28):
    lines.append(f"\t%h{k} =l add %acc280, {k * 13 + 5}")
lines.append("\tjmp @bot_loop")
lines.append("@bot_loop")
lines.append("\t%it =w phi @bot_prep 4, @bot_loop %it1")
lines.append("\t%ha =l phi @bot_prep %acc280, @bot_loop %ha28")
lines.append("\t%ha0 =l add %ha, 1")
for k in range(28):
    lines.append(f"\t%ha{k+1} =l add %ha{k}, %h{k}")
lines.append("\t%it1 =w sub %it, 1")
lines.append("\tjnz %it1, @bot_loop, @bot_end")
lines.append("@bot_end")
lines.append("\tjnz %c, @taken, @not_taken")
lines.append("@taken")
lines.append("\t%t0 =l add %ha28, 1000")
for k in range(28):
    lines.append(f"\t%t{k+1} =l add %t{k}, %h{k}")
lines.append("\tret %t28")
lines.append("@not_taken")
lines.append("\t%f0 =l add %ha28, 2000")
for k in range(28):
    lines.append(f"\t%f{k+1} =l add %f{k}, %h{k}")
lines.append("\tret %f28")
lines.append("}")

# (b) Far-offset spilled Jjtbl arg (< -2048 from fp):
lines.append("export function l $rv64_bigframe_jtbl(w %idx, l %seed) {")
lines.append("@start")
for k in range(280):
    lines.append(f"\t%v{k} =l add %seed, {k * 97 + 31}")
lines.append("\t%k0 =l call $rv64_noop(l %seed)")
lines.append("\t%acc0 =l copy %k0")
for k in range(280):
    lines.append(f"\t%acc{k+1} =l add %acc{k}, %v{k}")
lines.append("\tjmp @bot_prep")
lines.append("@bot_prep")
for k in range(28):
    lines.append(f"\t%h{k} =l add %acc280, {k * 19 + 3}")
lines.append("\tjmp @bot_loop")
lines.append("@bot_loop")
lines.append("\t%it =w phi @bot_prep 4, @bot_loop %it1")
lines.append("\t%ha =l phi @bot_prep %acc280, @bot_loop %ha28")
lines.append("\t%ha0 =l add %ha, 1")
for k in range(28):
    lines.append(f"\t%ha{k+1} =l add %ha{k}, %h{k}")
lines.append("\t%it1 =w sub %it, 1")
lines.append("\tjnz %it1, @bot_loop, @bot_end")
lines.append("@bot_end")
lines.append("\tjtbl %idx, @def, @c0, @c1, @c2, @c3")
for lbl, off in [("c0", 10), ("c1", 20), ("c2", 30), ("c3", 40), ("def", 99)]:
    lines.append(f"@{lbl}")
    lines.append(f"\t%r_{lbl}_0 =l add %ha28, {off}")
    for k in range(28):
        lines.append(f"\t%r_{lbl}_{k+1} =l add %r_{lbl}_{k}, %h{k}")
    lines.append(f"\tret %r_{lbl}_28")
lines.append("}")

# (c) Positive-offset (> +2047 from fp) stack-passed aggregate Oaddr
params = ", ".join([f"l %p{k}" for k in range(264)] + [":rvpair %s"])
lines.append(f"export function l $rv64_bigframe_oaddr_pos({params}) {{")
lines.append("@start")
lines.append("\t%sum =l call $rv64_read_pair(l %s)")
lines.append("\t%r =l add %sum, %p0")
lines.append("\t%r2 =l add %r, %p263")
lines.append("\tret %r2")
lines.append("}")

open(sys.argv[1], "w").write("\n".join(lines) + "\n")
PY

cat <<'C' > "$TMP_DIR/rv64_bigframe_drv.c"
#include <stdint.h>
#include <stdio.h>

typedef struct { int64_t a; int64_t b; } RvPair;

int64_t rv64_noop(int64_t v) {
	return v ^ 0x1234LL;
}

int64_t rv64_read_pair(const RvPair *p) {
	return p->a * 3 + p->b * 5;
}

int64_t rv64_bigframe_jnz(int32_t c, int64_t seed);
int64_t rv64_bigframe_jtbl(int32_t idx, int64_t seed);
int64_t rv64_bigframe_oaddr_pos(
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,
	RvPair s);

static int64_t ref_jnz(int32_t c, int64_t seed) {
	int64_t acc = seed ^ 0x1234LL;
	for (int k = 0; k < 280; k++) acc += seed + k * 131 + 17;
	int64_t ha = acc;
	for (int it = 0; it < 4; it++) {
		ha += 1;
		for (int k = 0; k < 28; k++) ha += acc + k * 13 + 5;
	}
	int64_t res = ha + (c ? 1000 : 2000);
	for (int k = 0; k < 28; k++) res += acc + k * 13 + 5;
	return res;
}
static int64_t ref_jtbl(int32_t idx, int64_t seed) {
	int64_t acc = seed ^ 0x1234LL;
	for (int k = 0; k < 280; k++) acc += seed + k * 97 + 31;
	int64_t ha = acc;
	for (int it = 0; it < 4; it++) {
		ha += 1;
		for (int k = 0; k < 28; k++) ha += acc + k * 19 + 3;
	}
	int64_t add = (idx == 0) ? 10 : (idx == 1) ? 20 : (idx == 2) ? 30 : (idx == 3) ? 40 : 99;
	int64_t res = ha + add;
	for (int k = 0; k < 28; k++) res += acc + k * 19 + 3;
	return res;
}

int main(void) {
	if (rv64_bigframe_jnz(1, 77) != ref_jnz(1, 77)) { printf("FAIL jnz 1\n"); return 1; }
	if (rv64_bigframe_jnz(0, 77) != ref_jnz(0, 77)) { printf("FAIL jnz 0\n"); return 1; }
	for (int idx = -1; idx <= 5; idx++) {
		if (rv64_bigframe_jtbl(idx, 55) != ref_jtbl(idx, 55)) { printf("FAIL jtbl %d\n", idx); return 1; }
	}
	RvPair p = { 11, 13 };
	int64_t got = rv64_bigframe_oaddr_pos(
		100,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
		0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
		0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
		0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
		0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
		0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
		0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
		0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
		0,0,0,0,0,0,0,200, p);
	if (got != 11 * 3 + 13 * 5 + 100 + 200) { printf("FAIL oaddr_pos got=%lld\n", (long long)got); return 1; }
	return 0;
}
C

"$QBE" -t rv64 -o "$TMP_DIR/rv64_bigframe.s" "$TMP_DIR/rv64_bigframe.ssa"
python3 - "$TMP_DIR/rv64_bigframe.s" <<'PY'
import re, sys
asm = open(sys.argv[1]).read()
# Every immediate offset in add rd, fp, imm and off(fp) must fit RV64 12-bit signed [-2048, 2047].
for m in re.finditer(r'\badd\s+\w+,\s*fp,\s*(-?\d+)\b', asm):
    imm = int(m.group(1))
    assert -2048 <= imm <= 2047, f"out-of-range fp add immediate: {m.group(0)}"
for m in re.finditer(r'(-?\d+)\(fp\)', asm):
    imm = int(m.group(1))
    assert -2048 <= imm <= 2047, f"out-of-range fp mem offset: {m.group(0)}"

m_jnz = re.search(r'rv64_bigframe_jnz:.*?(?=\n\.type\s+rv64_bigframe_jnz)', asm, re.S)
assert m_jnz and re.search(r'\blw\s+t6,\s*0\(t6\)\s*\n\s*b(?:eq|ne)z\s+t6,', m_jnz.group(0)), (
    "expected far-offset RSlot Jjnz reload via lw t6, 0(t6)"
)
m_jtbl = re.search(r'rv64_bigframe_jtbl:.*?(?=\n\.type\s+rv64_bigframe_jtbl)', asm, re.S)
assert m_jtbl and re.search(r'\blw\s+t5,\s*0\(t6\)\s*\n\s*slli\s+t5,\s*t5,\s*32', m_jtbl.group(0)), (
    "expected far-offset RSlot Jjtbl reload via lw t5, 0(t6)"
)
m_oaddr = re.search(r'rv64_bigframe_oaddr_pos:.*?(?=\n\.type\s+rv64_bigframe_oaddr_pos)', asm, re.S)
assert m_oaddr and re.search(r'\bli\s+(\w+),\s*20[4-9]\d\b\s*\n\s*add\s+\1,\s*fp,\s*\1\b', m_oaddr.group(0)), (
    "expected positive >2047 Oaddr materialization via li + add"
)
PY

"$QBE" -o "$TMP_DIR/rv64_bf_host.s" "$TMP_DIR/rv64_bigframe.ssa"
cc "$TMP_DIR/rv64_bf_host.s" "$TMP_DIR/rv64_bigframe_drv.c" -o "$TMP_DIR/rv64_bf_host"
"$TMP_DIR/rv64_bf_host"
if command -v riscv64-linux-gnu-gcc >/dev/null 2>&1 && command -v qemu-riscv64 >/dev/null 2>&1; then
  riscv64-linux-gnu-gcc -static "$TMP_DIR/rv64_bigframe.s" "$TMP_DIR/rv64_bigframe_drv.c" -o "$TMP_DIR/rv64_bf_rv"
  qemu-riscv64 "$TMP_DIR/rv64_bf_rv"
  echo "p100 rv64_bigframe QEMU execution ok"
fi

# C3: QBE `umulh` + Pion `UInt64::mul_hi` cross-target soundness, encoding, constant folding, pressure & Wasm32 parity.
cat <<'SSA' > "$TMP_DIR/umulh_test.ssa"
export function l $umulh_vv(l %a, l %b) {
@start
  %r =l umulh %a, %b
  ret %r
}

export function l $umulh_vc(l %a) {
@start
  %r =l umulh %a, 11400714819323198485
  ret %r
}

export function l $umulh_cv(l %b) {
@start
  %r =l umulh 11400714819323198485, %b
  ret %r
}

export function l $umulh_cc() {
@start
  %r =l umulh 18446744073709551615, 18446744073709551615
  ret %r
}

export function l $umulh_pressure(l %a, l %b, l %c, l %d, l %e, l %f) {
@start
  %sp =l alloc8 16
  storel %e, %sp
  %sp8 =l add %sp, 8
  storel %f, %sp8
  %q =l udiv %a, %c
  %rem =l urem %b, %d
  %h0 =l umulh %a, %b
  %h1 =l umulh %c, %d
  %h2 =l umulh %q, %rem
  %e2 =l loadl %sp
  %f2 =l loadl %sp8
  %h3 =l umulh %e2, %f2
  %h4 =l umulh %h0, %h1
  %h5 =l umulh %h2, %h3
  %s0 =l xor %h0, %h1
  %s1 =l xor %s0, %h2
  %s2 =l xor %s1, %h3
  %s3 =l xor %s2, %h4
  %s4 =l xor %s3, %h5
  %s5 =l xor %s4, %q
  %s6 =l xor %s5, %rem
  ret %s6
}
SSA

for t in amd64_sysv amd64_win arm64 arm64_apple arm64_win rv64; do
  "$QBE" -K -t "$t" -o "$TMP_DIR/umulh_$t.s" "$TMP_DIR/umulh_test.ssa"
  test -s "$TMP_DIR/umulh_$t.s"
done
"$QBE" -K -t amd64_sysv --obj -o "$TMP_DIR/umulh_amd64_sysv.o" "$TMP_DIR/umulh_test.ssa"
"$QBE" -K -t arm64_apple --obj -o "$TMP_DIR/umulh_arm64_apple.o" "$TMP_DIR/umulh_test.ssa"
python3 - "$TMP_DIR" <<'PY'
import re, struct, sys
d = sys.argv[1]
for t, insn in [("amd64_sysv", "mulq"), ("amd64_win", "mulq"), ("arm64", "umulh"), ("arm64_apple", "umulh"), ("arm64_win", "umulh"), ("rv64", "mulhu")]:
    s = open(f"{d}/umulh_{t}.s").read()
    assert re.search(r'(?m)^[ \t]*' + re.escape(insn) + r'[ \t]+', s), f"{t} missing {insn}:\n{s}"
    # umulh_cc must constant-fold to -2 (0xfffffffffffffffe = 18446744073709551614, arm64 movn x0, #1)
    assert "-2" in s or "18446744073709551614" in s or "0xfffffffffffffffe" in s or "movn\tx0, #1" in s, f"{t} did not fold umulh_cc:\n{s}"
# Verify ARM64 Mach-O emits UMULH (opcode bits 0x9bc07c00, mask 0xffe0fc00).
obj = open(f"{d}/umulh_arm64_apple.o", "rb").read()
words = struct.unpack(f"<{len(obj)//4}I", obj[: (len(obj)//4)*4])
umulh_words = [w for w in words if (w & 0xffe0fc00) == 0x9bc07c00]
assert len(umulh_words) >= 8, f"expected >=8 ARM64 UMULH encodings in Mach-O, got {len(umulh_words)}"
print(f"p100 umulh cross-target asm + arm64 Mach-O ({len(umulh_words)} UMULH words) ok")
PY

python3 - "$TMP_DIR/umulh_drv.c" <<'PY'
import sys
edges = [
    0, 1, 2, 3,
    0xFFFFFFFF, 0x100000000, 0x100000001,
    0x7FFFFFFFFFFFFFFF, 0x8000000000000000, 0x8000000000000001,
    0xFFFFFFFFFFFFFFFE, 0xFFFFFFFFFFFFFFFF,
]
pairs = [(a, b) for a in edges for b in edges]
# 256 deterministic splitmix64 pairs
s = 0x9E3779B97F4A7C15
def nxt():
    global s
    s = (s + 0x9E3779B97F4A7C15) & 0xFFFFFFFFFFFFFFFF
    z = s
    z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & 0xFFFFFFFFFFFFFFFF
    z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & 0xFFFFFFFFFFFFFFFF
    return z ^ (z >> 31)
for _ in range(256):
    pairs.append((nxt(), nxt()))
K = 11400714819323198485
def mhi(a, b):
    return (a * b) >> 64
def press(a, b, c, d, e, f):
    q = a // c
    rem = b % d
    h0 = mhi(a, b)
    h1 = mhi(c, d)
    h2 = mhi(q, rem)
    h3 = mhi(e, f)
    h4 = mhi(h0, h1)
    h5 = mhi(h2, h3)
    return h0 ^ h1 ^ h2 ^ h3 ^ h4 ^ h5 ^ q ^ rem

with open(sys.argv[1], "w") as out:
    out.write("#include <stdint.h>\n#include <stdio.h>\n#include <stdlib.h>\n")
    out.write("extern uint64_t umulh_vv(uint64_t, uint64_t);\n")
    out.write("extern uint64_t umulh_vc(uint64_t);\n")
    out.write("extern uint64_t umulh_cv(uint64_t);\n")
    out.write("extern uint64_t umulh_cc(void);\n")
    out.write("extern uint64_t umulh_pressure(uint64_t,uint64_t,uint64_t,uint64_t,uint64_t,uint64_t);\n")
    out.write("static void chk(const char *tag, uint64_t got, uint64_t want) {\n")
    out.write("  if (got != want) { fprintf(stderr, \"FAIL %s: got %llu want %llu\\n\", tag, (unsigned long long)got, (unsigned long long)want); exit(1); }\n")
    out.write("}\nint main(void) {\n")
    out.write(f"  chk(\"cc\", umulh_cc(), {mhi(0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF)}ULL);\n")
    for idx, (a, b) in enumerate(pairs):
        out.write(f"  chk(\"vv_{idx}\", umulh_vv({a}ULL, {b}ULL), {mhi(a, b)}ULL);\n")
        if idx < 32:
            out.write(f"  chk(\"vc_{idx}\", umulh_vc({a}ULL), {mhi(a, K)}ULL);\n")
            out.write(f"  chk(\"cv_{idx}\", umulh_cv({b}ULL), {mhi(K, b)}ULL);\n")
    for idx in range(32):
        a, b = nxt(), nxt()
        c, d = (nxt() | 1), (nxt() | 1)
        e, f = nxt(), nxt()
        out.write(f"  chk(\"p_{idx}\", umulh_pressure({a}ULL,{b}ULL,{c}ULL,{d}ULL,{e}ULL,{f}ULL), {press(a,b,c,d,e,f)}ULL);\n")
    out.write("  return 0;\n}\n")
PY

"$QBE" -K -o "$TMP_DIR/umulh_host.s" "$TMP_DIR/umulh_test.ssa"
cc "$TMP_DIR/umulh_host.s" "$TMP_DIR/umulh_drv.c" -o "$TMP_DIR/umulh_host_asm"
"$TMP_DIR/umulh_host_asm"
case "$(uname -s):$(uname -m)" in
  Darwin:arm64|Linux:x86_64|Linux:amd64)
    "$QBE" -K --obj -o "$TMP_DIR/umulh_host.o" "$TMP_DIR/umulh_test.ssa"
    cc "$TMP_DIR/umulh_host.o" "$TMP_DIR/umulh_drv.c" -o "$TMP_DIR/umulh_host_obj"
    "$TMP_DIR/umulh_host_obj"
    ;;
esac
if command -v riscv64-linux-gnu-gcc >/dev/null 2>&1 && command -v qemu-riscv64 >/dev/null 2>&1; then
  riscv64-linux-gnu-gcc -static "$TMP_DIR/umulh_rv64.s" "$TMP_DIR/umulh_drv.c" -o "$TMP_DIR/umulh_rv64"
  qemu-riscv64 "$TMP_DIR/umulh_rv64"
  echo "p100 umulh rv64 QEMU execution ok"
fi

cat <<'PION' > "$TMP_DIR/umulh_e2e.pion"
fn next_u64(s : UInt64) -> UInt64 {
  let mut z = s + 0x9E3779B97F4A7C15UL
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9UL
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBUL
  z ^ (z >> 31)
}

fn main(world : World) -> Unit {
  let edges : Array[UInt64] = [
    0UL, 1UL, 2UL, 3UL,
    0xFFFFFFFFUL, 0x100000000UL, 0x100000001UL,
    0x7FFFFFFFFFFFFFFFUL, 0x8000000000000000UL, 0x8000000000000001UL,
    0xFFFFFFFFFFFFFFFEUL, 0xFFFFFFFFFFFFFFFFUL,
  ]
  let mut acc : UInt64 = 0UL
  let mut i = 0
  while i < edges.length() {
    let mut j = 0
    while j < edges.length() {
      let h = edges[i].mul_hi(edges[j])
      acc = (acc ^ h).rotate_left(7) + h
      j = j + 1
    }
    i = i + 1
  }
  let mut s : UInt64 = 0x9E3779B97F4A7C15UL
  let mut k = 0
  while k < 256 {
    s = s + 0x9E3779B97F4A7C15UL
    let a = next_u64(s)
    s = s + 0x9E3779B97F4A7C15UL
    let b = next_u64(s)
    let h = a.mul_hi(b)
    acc = (acc ^ h).rotate_left(11) + h
    k = k + 1
  }
  io_println(world, acc.to_string())
}
PION
WANT_MHI=$(python3 - <<'PY'
M = 0xFFFFFFFFFFFFFFFF
def rol(x, r): return ((x << r) | (x >> (64 - r))) & M
def nxt(s):
    z = (s + 0x9E3779B97F4A7C15) & M
    z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & M
    z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & M
    return z ^ (z >> 31)
edges = [0, 1, 2, 3, 0xFFFFFFFF, 0x100000000, 0x100000001, 0x7FFFFFFFFFFFFFFF, 0x8000000000000000, 0x8000000000000001, 0xFFFFFFFFFFFFFFFE, 0xFFFFFFFFFFFFFFFF]
acc = 0
for a in edges:
    for b in edges:
        h = (a * b) >> 64
        acc = (rol(acc ^ h, 7) + h) & M
s = 0x9E3779B97F4A7C15
for _ in range(256):
    s = (s + 0x9E3779B97F4A7C15) & M
    a = nxt(s)
    s = (s + 0x9E3779B97F4A7C15) & M
    b = nxt(s)
    h = (a * b) >> 64
    acc = (rol(acc ^ h, 11) + h) & M
print(acc)
PY
)
"$PIONC" build -o "$TMP_DIR/umulh_dev" "$TMP_DIR/umulh_e2e.pion"
"$PIONC" build --release -o "$TMP_DIR/umulh_rel" "$TMP_DIR/umulh_e2e.pion"
"$PIONC" build --target wasm32 -o "$TMP_DIR/umulh.wasm" "$TMP_DIR/umulh_e2e.pion"
for run in "dev:$TMP_DIR/umulh_dev" "release:$TMP_DIR/umulh_rel" "wasm32:node $WASM_RT $TMP_DIR/umulh.wasm"; do
  label=${run%%:*}
  OUT=$(${run#*:})
  if [ "$OUT" != "$WANT_MHI" ]; then
    echo "FAIL: p100 umulh Pion $label printed '$OUT', want '$WANT_MHI'" >&2
    exit 1
  fi
  echo "p100 umulh Pion $label -> $OUT ok"
done

# C4: QBE `ctz` / `clz` (defined at 0: 32 / 64) on every target: baseline
# x86-64 bsf/bsr + cmov (no BMI1 tzcnt / ABM lzcnt), ARMv8.0 rbit/clz, RV64GC
# SWAR (no Zbb); text + --obj encodings, constant folding, register pressure,
# and Pion `trailing_zeros` / `leading_zeros` dev / release / Wasm32 parity.
cat <<'SSA' > "$TMP_DIR/bitscan.ssa"
export function w $ctz_w(w %a) {
@start
  %r =w ctz %a
  ret %r
}
export function w $clz_w(w %a) {
@start
  %r =w clz %a
  ret %r
}
export function l $ctz_l(l %a) {
@start
  %r =l ctz %a
  ret %r
}
export function l $clz_l(l %a) {
@start
  %r =l clz %a
  ret %r
}
export function w $ctz_w_of_l(l %a) {
@start
  %r =w ctz %a
  ret %r
}
export function l $fold() {
@start
  %a =w ctz 0
  %b =w clz 0
  %c =l ctz 0
  %d =l clz 0
  %e =l ctz 9223372036854775808
  %f =w clz 1
  %g =l clz 1
  %h =w ctz 2147483648
  %s0 =l extuw %a
  %s1 =l extuw %b
  %s2 =l extuw %f
  %s3 =l extuw %h
  %t0 =l mul %s0, 1
  %t1 =l mul %s1, 256
  %t2 =l mul %c, 65536
  %t3 =l mul %d, 16777216
  %t4 =l mul %e, 4294967296
  %t5 =l mul %s2, 1099511627776
  %t6 =l mul %g, 281474976710656
  %u0 =l add %t0, %t1
  %u1 =l add %u0, %t2
  %u2 =l add %u1, %t3
  %u3 =l add %u2, %t4
  %u4 =l add %u3, %t5
  %u5 =l add %u4, %t6
  %u6 =l xor %u5, %s3
  ret %u6
}
export function l $press(l %a, l %b, l %c, w %d) {
@start
  %q =l udiv %a, %c
  %x0 =l ctz %a
  %x1 =l clz %b
  %x2 =w ctz %d
  %x3 =w clz %d
  %x4 =l ctz %q
  %x5 =l clz %q
  %y2 =l extuw %x2
  %y3 =l extuw %x3
  %s0 =l add %x0, %x1
  %s1 =l mul %s0, 131
  %s2 =l add %s1, %y2
  %s3 =l mul %s2, 131
  %s4 =l add %s3, %y3
  %s5 =l mul %s4, 131
  %s6 =l add %s5, %x4
  %s7 =l mul %s6, 131
  %s8 =l add %s7, %x5
  %c0 =w ceql %a, 0
  jnz %c0, @z, @nz
@z
  ret %s8
@nz
  %e =l xor %s8, %q
  ret %e
}
SSA

for t in amd64_sysv amd64_win arm64 arm64_apple arm64_win rv64; do
  "$QBE" -K -t "$t" -o "$TMP_DIR/bitscan_$t.s" "$TMP_DIR/bitscan.ssa"
  test -s "$TMP_DIR/bitscan_$t.s"
done
"$QBE" -K -t amd64_sysv --obj -o "$TMP_DIR/bitscan_amd64_sysv.o" "$TMP_DIR/bitscan.ssa"
"$QBE" -K -t arm64_apple --obj -o "$TMP_DIR/bitscan_arm64_apple.o" "$TMP_DIR/bitscan.ssa"
python3 - "$TMP_DIR" <<'PY'
import re, struct, sys
d = sys.argv[1]
fold = 17767280054116415  # ctz/clz of 0 = 32 / 64, ctz 2^63 = 63, clz 1 = 31 / 63, ctz 2^31 = 31
for t in ["amd64_sysv", "amd64_win"]:
    s = open(f"{d}/bitscan_{t}.s").read()
    for insn in ["bsfl", "bsfq", "bsrl", "bsrq", "cmov"]:
        assert re.search(r'(?m)^[ \t]*' + insn, s), f"{t} missing {insn}:\n{s}"
    assert not re.search(r'tzcnt|lzcnt|popcnt', s), f"{t} uses a non-baseline instruction:\n{s}"
    assert str(fold) in s, f"{t} did not fold:\n{s}"
for t in ["arm64", "arm64_apple", "arm64_win"]:
    s = open(f"{d}/bitscan_{t}.s").read()
    assert re.search(r'(?m)^[ \t]*rbit[ \t]', s) and re.search(r'(?m)^[ \t]*clz[ \t]', s), f"{t} missing rbit/clz:\n{s}"
s = open(f"{d}/bitscan_rv64.s").read()
assert not re.search(r'(?m)^[ \t]*(ctz|clz|cpop)w?[ \t]', s), f"rv64 must not need Zbb:\n{s}"
assert "srl" in s and "mul" in s, f"rv64 missing the SWAR lowering:\n{s}"
# amd64 ELF: bsf (0F BC) / bsr (0F BD) and a cmove / cmovne (0F 44 / 0F 45) follow.
obj = open(f"{d}/bitscan_amd64_sysv.o", "rb").read()
assert obj.count(b"\x0f\xbc") >= 4 and obj.count(b"\x0f\xbd") >= 4, "amd64 ELF missing bsf/bsr"
assert obj.count(b"\x0f\x44") + obj.count(b"\x0f\x45") >= 8, "amd64 ELF missing cmov"
# arm64 Mach-O: RBIT (0x5ac00000) and CLZ (0x5ac01000), either width.
obj = open(f"{d}/bitscan_arm64_apple.o", "rb").read()
words = struct.unpack(f"<{len(obj)//4}I", obj[: (len(obj)//4)*4])
rbit = [w for w in words if (w & 0x7ffffc00) == 0x5ac00000]
clz = [w for w in words if (w & 0x7ffffc00) == 0x5ac01000]
assert len(rbit) >= 4 and len(clz) >= 8, f"arm64 Mach-O RBIT={len(rbit)} CLZ={len(clz)}"
print(f"p100 ctz/clz cross-target asm + amd64 ELF + arm64 Mach-O ({len(rbit)} RBIT, {len(clz)} CLZ) ok")
PY

python3 - "$TMP_DIR/bitscan_drv.c" <<'PY'
import sys
M = (1 << 64) - 1
def ctz(v, n):
    v &= (1 << n) - 1
    return n if v == 0 else (v & -v).bit_length() - 1
def clz(v, n):
    v &= (1 << n) - 1
    return n - v.bit_length()
edges = [0, 1, 2, 3, 0x80, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 0x100000000, 0x100000001,
         0x7FFFFFFFFFFFFFFF, 0x8000000000000000, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFF00000000,
         0xF0F0F0F0F0F0F0F0]
s = 0x9E3779B97F4A7C15
def nxt():
    global s
    s = (s + 0x9E3779B97F4A7C15) & M
    z = s
    z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & M
    z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & M
    return z ^ (z >> 31)
vals = edges + [nxt() >> (k % 64) for k in range(256)]
fold = ctz(0, 32) | clz(0, 32) << 8 | ctz(0, 64) << 16 | clz(0, 64) << 24 | ctz(1 << 63, 64) << 32 | clz(1, 32) << 40 | clz(1, 64) << 48
fold ^= ctz(1 << 31, 32)
def press(a, b, c, d):
    q = a // c
    r = ((((((ctz(a, 64) + clz(b, 64)) * 131 + ctz(d, 32)) * 131 + clz(d, 32)) * 131 + ctz(q, 64)) * 131) + clz(q, 64)) & M
    return r if a == 0 else r ^ q
with open(sys.argv[1], "w") as o:
    o.write("#include <stdint.h>\n#include <stdio.h>\n#include <stdlib.h>\n")
    o.write("extern uint32_t ctz_w(uint32_t), clz_w(uint32_t), ctz_w_of_l(uint64_t);\n")
    o.write("extern uint64_t ctz_l(uint64_t), clz_l(uint64_t), fold(void), press(uint64_t, uint64_t, uint64_t, uint32_t);\n")
    o.write("static void chk(const char *t, int i, uint64_t g, uint64_t w) {\n")
    o.write("  if (g != w) { fprintf(stderr, \"FAIL %s %d: got %llu want %llu\\n\", t, i, (unsigned long long)g, (unsigned long long)w); exit(1); }\n}\n")
    o.write("int main(void) {\n")
    o.write(f"  chk(\"fold\", 0, fold(), {fold}ULL);\n")
    for i, v in enumerate(vals):
        w = v & 0xFFFFFFFF
        o.write(f"  chk(\"ctz_w\", {i}, ctz_w({w}U), {ctz(v, 32)}); chk(\"clz_w\", {i}, clz_w({w}U), {clz(v, 32)});\n")
        o.write(f"  chk(\"ctz_l\", {i}, ctz_l({v}ULL), {ctz(v, 64)}); chk(\"clz_l\", {i}, clz_l({v}ULL), {clz(v, 64)}); chk(\"ctz_wl\", {i}, ctz_w_of_l({v}ULL), {ctz(v, 32)});\n")
    for i in range(48):
        a, b, c, d = nxt() >> (i % 60), nxt(), nxt() | 1, nxt() & 0xFFFFFFFF
        if i == 0: a = 0
        if i == 1: d = 0
        o.write(f"  chk(\"press\", {i}, press({a}ULL, {b}ULL, {c}ULL, {d}U), {press(a, b, c, d)}ULL);\n")
    o.write("  return 0;\n}\n")
PY
"$QBE" -K -o "$TMP_DIR/bitscan_host.s" "$TMP_DIR/bitscan.ssa"
cc "$TMP_DIR/bitscan_host.s" "$TMP_DIR/bitscan_drv.c" -o "$TMP_DIR/bitscan_host_asm"
"$TMP_DIR/bitscan_host_asm"
case "$(uname -s):$(uname -m)" in
  Darwin:arm64|Linux:x86_64|Linux:amd64)
    "$QBE" -K --obj -o "$TMP_DIR/bitscan_host.o" "$TMP_DIR/bitscan.ssa"
    cc "$TMP_DIR/bitscan_host.o" "$TMP_DIR/bitscan_drv.c" -o "$TMP_DIR/bitscan_host_obj"
    "$TMP_DIR/bitscan_host_obj"
    ;;
esac
if command -v riscv64-linux-gnu-gcc >/dev/null 2>&1 && command -v qemu-riscv64 >/dev/null 2>&1; then
  riscv64-linux-gnu-gcc -static "$TMP_DIR/bitscan_rv64.s" "$TMP_DIR/bitscan_drv.c" -o "$TMP_DIR/bitscan_rv64"
  qemu-riscv64 "$TMP_DIR/bitscan_rv64"
  echo "p100 ctz/clz rv64 QEMU execution ok"
fi
echo "p100 ctz/clz host asm + --obj: 271 values x 5 forms, 48 pressure cases, folding ok"

cat <<'PION' > "$TMP_DIR/bitscan_e2e.pion"
fn next_u64(s : UInt64) -> UInt64 {
  let mut z = s + 0x9E3779B97F4A7C15UL
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9UL
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBUL
  z ^ (z >> 31)
}

fn main(world : World) -> Unit {
  let edges : Array[UInt64] = [
    0UL, 1UL, 2UL, 0x80UL, 0x7FFFFFFFUL, 0x80000000UL, 0xFFFFFFFFUL, 0x100000000UL,
    0x7FFFFFFFFFFFFFFFUL, 0x8000000000000000UL, 0xFFFFFFFFFFFFFFFFUL, 0xFFFFFFFF00000000UL,
  ]
  let mut acc = 0
  let mut s : UInt64 = 0x9E3779B97F4A7C15UL
  let mut k = 0
  while k < 268 {
    let v = if k < edges.length() {
      edges[k]
    } else {
      s = s + 0x9E3779B97F4A7C15UL
      next_u64(s) >> (k % 64)
    }
    let w = v.reinterpret_as_int64().to_int()
    let u = w.reinterpret_as_uint()
    acc = acc * 31 + v.trailing_zeros() + v.leading_zeros() * 3 + w.trailing_zeros() * 5 + w.leading_zeros() * 7 +
      u.trailing_zeros() * 11 + u.leading_zeros() * 13 + v.reinterpret_as_int64().trailing_zeros() * 17
    k = k + 1
  }
  io_println(world, acc.to_string())
}
PION
WANT_BITSCAN=$(python3 - <<'PY'
M = (1 << 64) - 1
def ctz(v, n):
    v &= (1 << n) - 1
    return n if v == 0 else (v & -v).bit_length() - 1
def clz(v, n):
    v &= (1 << n) - 1
    return n - v.bit_length()
def nxt(s):
    z = (s + 0x9E3779B97F4A7C15) & M
    z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & M
    z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & M
    return z ^ (z >> 31)
edges = [0, 1, 2, 0x80, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 0x100000000, 0x7FFFFFFFFFFFFFFF, 0x8000000000000000, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFF00000000]
acc = 0
s = 0x9E3779B97F4A7C15
for k in range(268):
    if k < len(edges):
        v = edges[k]
    else:
        s = (s + 0x9E3779B97F4A7C15) & M
        v = nxt(s) >> (k % 64)
    t = ctz(v, 64) + clz(v, 64) * 3 + ctz(v, 32) * 5 + clz(v, 32) * 7 + ctz(v, 32) * 11 + clz(v, 32) * 13 + ctz(v, 64) * 17
    acc = (acc * 31 + t) & 0xFFFFFFFF
acc = acc - (1 << 32) if acc >> 31 else acc
print(acc)
PY
)
"$PIONC" build -o "$TMP_DIR/bitscan_dev" "$TMP_DIR/bitscan_e2e.pion"
"$PIONC" build --release -o "$TMP_DIR/bitscan_rel" "$TMP_DIR/bitscan_e2e.pion"
"$PIONC" build --target wasm32 -o "$TMP_DIR/bitscan.wasm" "$TMP_DIR/bitscan_e2e.pion"
for run in "dev:$TMP_DIR/bitscan_dev" "release:$TMP_DIR/bitscan_rel" "wasm32:node $WASM_RT $TMP_DIR/bitscan.wasm"; do
  label=${run%%:*}
  OUT=$(${run#*:})
  if [ "$OUT" != "$WANT_BITSCAN" ]; then
    echo "FAIL: p100 ctz/clz Pion $label printed '$OUT', want '$WANT_BITSCAN'" >&2
    exit 1
  fi
  echo "p100 ctz/clz Pion $label -> $OUT ok"
done

# Multi-slot SROA + Phi-constant jump threading regression suite (6 targets -K asm, 5 targets --obj, host exec).
SROA_SSA="$BUGS/sroa_jmp.ssa"
SROA_DRV="$BUGS/sroa_jmp_driver.c"
for t in amd64_sysv amd64_win arm64 arm64_apple arm64_win rv64; do
  "$QBE" -K -t "$t" -o "$TMP_DIR/sroa_jmp_$t.s" "$SROA_SSA"
done
for t in amd64_sysv amd64_win arm64 arm64_apple arm64_win; do
  "$QBE" -K --obj -t "$t" -o "$TMP_DIR/sroa_jmp_$t.o" "$SROA_SSA"
done
"$QBE" -K -o "$TMP_DIR/sroa_jmp_host.s" "$SROA_SSA"
cc "$TMP_DIR/sroa_jmp_host.s" "$SROA_DRV" -o "$TMP_DIR/sroa_jmp_asm"
"$TMP_DIR/sroa_jmp_asm"
case "$(uname -s):$(uname -m)" in
  Darwin:arm64|Linux:x86_64|Linux:amd64)
    "$QBE" -K --obj -o "$TMP_DIR/sroa_jmp_host.o" "$SROA_SSA"
    cc "$TMP_DIR/sroa_jmp_host.o" "$SROA_DRV" -o "$TMP_DIR/sroa_jmp_obj"
    "$TMP_DIR/sroa_jmp_obj"
    ;;
esac
# Verify -d M / -d C IR invariants: positive SROA removes alloc8, negative keeps it;
# positive jump threading removes @dispatch, negative dup-pred keeps @disp's phi.
"$QBE" -d M -o /dev/null "$SROA_SSA" 2> "$TMP_DIR/sroa_m.txt"
"$QBE" -d C -o /dev/null "$SROA_SSA" 2> "$TMP_DIR/sroa_c.txt"
python3 - "$TMP_DIR/sroa_m.txt" "$TMP_DIR/sroa_c.txt" <<'PY'
import sys

def section(path, fn, header):
    lines = open(path).read().splitlines()
    in_fn = False
    in_sec = False
    out = []
    for l in lines:
        if l.startswith("**** Function "):
            if in_fn:
                break
            in_fn = (l == f"**** Function {fn} ****")
            in_sec = False
            continue
        if in_fn:
            if l.startswith("> "):
                in_sec = (l == header)
                if in_sec:
                    out = []
                continue
            if in_sec:
                out.append(l)
    return "\n".join(out)

m_path, c_path = sys.argv[1], sys.argv[2]
for fn in ["sroa_pos_2field", "sroa_pos_3field_dead", "sroa_pos_copy_chain",
           "sroa_pos_float_partial", "sroa_pos_storel_narrow_loads", "sroa_pos_storew_kl_ext"]:
    ir = section(m_path, fn, "> After slot promotion:")
    assert ir and "alloc" not in ir, f"expected SROA to remove alloc in {fn}:\n{ir}"
for fn in ["sroa_neg_overlap", "sroa_neg_selfstore", "sroa_neg_float_loadsw",
           "sroa_neg_float_loaduw", "sroa_neg_double_narrow_int", "sroa_neg_readonly_off"]:
    ir = section(m_path, fn, "> After slot promotion:")
    assert "alloc" in ir, f"expected negative SROA to keep alloc in {fn}:\n{ir}"

ir_2way = section(c_path, "jmp_pos_2way_enum", "> After CFG simplification:")
assert ir_2way and "@dispatch" not in ir_2way, f"expected threadjmp to eliminate @dispatch:\n{ir_2way}"
ir_dup = section(c_path, "jmp_neg_dup_pred_phi", "> After CFG simplification:")
assert "@disp" in ir_dup and "phi" in ir_dup, f"expected jmp_neg_dup_pred_phi to keep @disp/@arm1 phi:\n{ir_dup}"
ir_lh = section(c_path, "crash_cross_phi_partial2", "> After CFG simplification:")
assert "@h" in ir_lh and "phi" in ir_lh, f"expected loop header @h in crash_cross_phi_partial2 to remain unthreaded:\n{ir_lh}"
print("p100 sroa_jmp IR assertions (-d M / -d C): OK")
PY
sh "$ROOT_DIR/tests/e2e/p160_qbe_spill_slot_color/run_e2e.sh" "$PIONC"
echo "PASS: p100_qbe_soundness (Pion dev/release/wasm32 + SSA 6-target asm / 5-target --obj + qbe-tv + pm slot cycles + arm64 Mach-O LC_SEGMENT_64 + rv64 bigframe + umulh + ctz/clz + sroa_jmp + p160_spill_color)"
