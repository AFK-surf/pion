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
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"
BUGS="$ROOT_DIR/tests/tv/qbe_bugs"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"

# Split sections 1 to C3, C4 to the end, and each independent sub-suite (p160-p165)
# into balanced static lanes: 3 lanes on Darwin, 2 lanes on Linux (respecting
# PION_E2E_GROUP_JOBS). Each lane gives every unit its own TMP_DIR and
# PION_CACHE_DIR; no files or caches are shared.
p100_core_1() {
# 1. QBE-1 from pure Pion: `p & (p | 1)` of a phi, then `& 65535`.
wf > "$TMP_DIR/mask.pion" <<'PION'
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
python3 -S - "$TMP_DIR/pm_slot_cycle.ssa" <<'PY'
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

wf > "$TMP_DIR/pm_drv.c" <<'C'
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
python3 -S - "$TMP_DIR/pm_arm64_apple.s" "$TMP_DIR/pm_rv64.s" <<'PY'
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
wf > "$TMP_DIR/macho_odd_lit4_a.ssa" <<'SSA'
export function s $macho_odd_lit4_a(s %a) {
@start
	%x =s add %a, s_1.234567
	ret %x
}
SSA

wf > "$TMP_DIR/macho_odd_lit4_b.ssa" <<'SSA'
export function s $macho_odd_lit4_b(s %a) {
@start
	%x =s add %a, s_1.234567
	%y =s add %x, %a
	ret %y
}
SSA

wf > "$TMP_DIR/macho_mixed_sec.ssa" <<'SSA'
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

wf > "$TMP_DIR/macho_empty.ssa" <<'SSA'
SSA

"$QBE" -t arm64_apple --obj -o "$TMP_DIR/macho_odd_lit4_a.o" "$TMP_DIR/macho_odd_lit4_a.ssa"
"$QBE" -t arm64_apple --obj -o "$TMP_DIR/macho_odd_lit4_b.o" "$TMP_DIR/macho_odd_lit4_b.ssa"
"$QBE" -t arm64_apple --obj -o "$TMP_DIR/macho_mixed_sec.o" "$TMP_DIR/macho_mixed_sec.ssa"
"$QBE" -t arm64_apple --obj -o "$TMP_DIR/macho_empty.o" "$TMP_DIR/macho_empty.ssa"

python3 -S - "$TMP_DIR/macho_odd_lit4_a.o" "$TMP_DIR/macho_odd_lit4_b.o" "$TMP_DIR/macho_mixed_sec.o" "$TMP_DIR/macho_empty.o" "$TMP_DIR/pm_arm64_apple.o" <<'PY'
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
    wf > "$TMP_DIR/macho_drv.c" <<'C'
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
python3 -S - "$TMP_DIR/rv64_bigframe.ssa" <<'PY'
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

wf > "$TMP_DIR/rv64_bigframe_drv.c" <<'C'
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
python3 -S - "$TMP_DIR/rv64_bigframe.s" <<'PY'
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
wf > "$TMP_DIR/umulh_test.ssa" <<'SSA'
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
python3 -S - "$TMP_DIR" <<'PY'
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

python3 -S - "$TMP_DIR/umulh_drv.c" <<'PY'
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

# Constant shift counts outside the width are taken modulo it; as
# rejects such an immediate on rv64, so the lowering must reduce it.
wf > "$TMP_DIR/shcount.ssa" <<'SSA'
export function w $shw(w %a) {
@start
	%x =w shl %a, 33
	%y =w shr %a, -1
	%z =w sar %a, 35
	%r =w xor %x, %y
	%r =w xor %r, %z
	ret %r
}
export function l $shl(l %a) {
@start
	%x =l shl %a, 65
	%y =l shr %a, -1
	%z =l sar %a, 4096
	%r =l xor %x, %y
	%r =l xor %r, %z
	ret %r
}
SSA
wf > "$TMP_DIR/shcount_drv.c" <<'C'
#include <stdint.h>
#include <stdio.h>
int32_t shw(int32_t);
int64_t shl(int64_t);
int main(void) {
	int32_t a = (int32_t)0x80000005;
	int64_t b = (int64_t)0x8000000000000005;
	int32_t rw = (int32_t)((uint32_t)a << 1 ^ (uint32_t)a >> 31) ^ a >> 3;
	int64_t rl = (int64_t)((uint64_t)b << 1 ^ (uint64_t)b >> 63) ^ b;
	if (shw(a) != rw || shl(b) != rl) { printf("FAIL shift counts\n"); return 1; }
	return 0;
}
C
"$QBE" -t rv64 -o "$TMP_DIR/shcount_rv64.s" "$TMP_DIR/shcount.ssa"
python3 -S - "$TMP_DIR/shcount_rv64.s" <<'PY'
import re, sys
asm = open(sys.argv[1]).read()
got = re.findall(r'(?m)^\s*(s(?:ll|rl|ra)w?) \w+, \w+, (-?\d+)$', asm)
want = [("sllw", "1"), ("srlw", "31"), ("sraw", "3"), ("sll", "1"), ("srl", "63"), ("sra", "0")]
assert sorted(got) == sorted(want), f"rv64 shift counts: {got}\n{asm}"
PY
"$QBE" -o "$TMP_DIR/shcount_host.s" "$TMP_DIR/shcount.ssa"
cc "$TMP_DIR/shcount_host.s" "$TMP_DIR/shcount_drv.c" -o "$TMP_DIR/shcount_host"
"$TMP_DIR/shcount_host"
if command -v riscv64-linux-gnu-gcc >/dev/null 2>&1 && command -v qemu-riscv64 >/dev/null 2>&1; then
  riscv64-linux-gnu-gcc -static "$TMP_DIR/shcount_rv64.s" "$TMP_DIR/shcount_drv.c" -o "$TMP_DIR/shcount_rv64"
  qemu-riscv64 "$TMP_DIR/shcount_rv64"
  echo "p100 shift counts rv64 QEMU execution ok"
fi

wf > "$TMP_DIR/umulh_e2e.pion" <<'PION'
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
WANT_MHI=$(python3 -S - <<'PY'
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
}

p100_run_p160() {
  sh "$ROOT_DIR/tests/e2e/p160_qbe_spill_slot_color/run_e2e.sh" "$PIONC"
}

p100_run_p162() {
  PION_QBE="$QBE" sh "$ROOT_DIR/tests/e2e/p162_qbe_leaf_tco/run_e2e.sh"
}

p100_core_2() {
# C4: QBE `ctz` / `clz` (defined at 0: 32 / 64) on every target: baseline
# x86-64 bsf/bsr + cmov (no BMI1 tzcnt / ABM lzcnt), ARMv8.0 rbit/clz, RV64GC
# SWAR (no Zbb); text + --obj encodings, constant folding, register pressure,
# and Pion `trailing_zeros` / `leading_zeros` dev / release / Wasm32 parity.
wf > "$TMP_DIR/bitscan.ssa" <<'SSA'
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
python3 -S - "$TMP_DIR" <<'PY'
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

python3 -S - "$TMP_DIR/bitscan_drv.c" <<'PY'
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

wf > "$TMP_DIR/bitscan_e2e.pion" <<'PION'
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
WANT_BITSCAN=$(python3 -S - <<'PY'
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
python3 -S - "$TMP_DIR/sroa_m.txt" "$TMP_DIR/sroa_c.txt" <<'PY'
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

# Disjoint + cascading threadjmp batching + shared Phi dominator-tree boundary
# (7 targets -K asm, 5 targets -K --obj, host asm + --obj exec, -d C IR check).
wf > "$TMP_DIR/threadjmp_batch.ssa" <<'SSA'
export function l $tj_disjoint_and_cascade(w %sel1, w %sel2, w %sel3, l %a, l %b, l %c) {
@start
	jnz %sel1, @r1_t, @r1_f
@r1_t
	%a1 =l add %a, 10
	jmp @r1_disp
@r1_f
	%b1 =l add %b, 20
	jmp @r1_disp
@r1_disp
	%t1 =w phi @r1_t 1, @r1_f 0
	%v1 =l phi @r1_t %a1, @r1_f %b1
	jnz %t1, @r1_arm1, @r1_arm0
@r1_arm1
	%r1_1 =l add %v1, 100
	jmp @r1_join
@r1_arm0
	%r1_0 =l sub %v1, 50
	jmp @r1_join
@r1_join
	%out1 =l phi @r1_arm1 %r1_1, @r1_arm0 %r1_0
	jtbl %sel2, @r2_p2, @r2_p0, @r2_p1
@r2_p0
	%w0 =l mul %a, 3
	jmp @r2_disp
@r2_p1
	%w1 =l mul %b, 5
	jmp @r2_disp
@r2_p2
	%w2 =l mul %c, 7
	jmp @r2_disp
@r2_disp
	%t2 =w phi @r2_p0 0, @r2_p1 1, @r2_p2 2
	%v2 =l phi @r2_p0 %w0, @r2_p1 %w1, @r2_p2 %w2
	%idx2 =w add %t2, 0
	jtbl %idx2, @r2_c2, @r2_c0, @r2_c1
@r2_c0
	%o2_0 =l add %v2, 11
	jmp @r2_join
@r2_c1
	%o2_1 =l add %v2, 22
	jmp @r2_join
@r2_c2
	%o2_2 =l add %v2, 33
	jmp @r2_join
@r2_join
	%out2 =l phi @r2_c0 %o2_0, @r2_c1 %o2_1, @r2_c2 %o2_2
	jnz %sel3, @r3_a, @r3_b
@r3_a
	%v3a =l add %c, 3
	jmp @r3_disp1
@r3_b
	%v3b =l sub %c, 7
	jmp @r3_disp1
@r3_disp1
	%k1 =w phi @r3_a 1, @r3_b 0
	%p1 =l phi @r3_a %v3a, @r3_b %v3b
	jnz %k1, @r3_m1, @r3_m0
@r3_m1
	%p1m =l add %p1, 13
	jmp @r3_disp2
@r3_m0
	%p0m =l sub %p1, 17
	jmp @r3_disp2
@r3_disp2
	%k2 =w phi @r3_m1 0, @r3_m0 1
	%p2 =l phi @r3_m1 %p1m, @r3_m0 %p0m
	jnz %k2, @r3_end1, @r3_end0
@r3_end1
	%s12a =l sub %out1, %out2
	%p2a =l mul %p2, 3
	%res1 =l add %s12a, %p2a
	ret %res1
@r3_end0
	%s12b =l add %out1, %out2
	%p2b =l mul %p2, 5
	%res0a =l add %s12b, %p2b
	%res0 =l add %res0a, 1
	ret %res0
}

export function l $tj_shared_phi_dom_boundary(w %c1, w %c2, w %c3, l %x, l %y) {
@start
	jnz %c1, @p_const, @p_var
@p_const
	%vx =l add %x, 5
	jmp @d1
@p_var
	%vy =l add %y, 9
	jmp @d1
@d1
	%tag1 =w phi @p_const 1, @p_var %c2
	%val1 =l phi @p_const %vx, @p_var %vy
	jnz %tag1, @arm_t, @arm_f
@arm_t
	%t_sub =l mul %val1, 2
	jnz %c3, @deep_a, @deep_b
@deep_a
	%da =l add %t_sub, %val1
	jmp @merge1
@deep_b
	%db =l sub %t_sub, %val1
	jmp @merge1
@arm_f
	%af =l add %val1, 41
	jmp @merge1
@merge1
	%m1 =l phi @deep_a %da, @deep_b %db, @arm_f %af
	%m1_raw =l phi @deep_a %val1, @deep_b %val1, @arm_f 7
	%sum1 =l add %m1, %m1_raw
	jnz %c3, @q_const, @q_var
@q_const
	%qx =l add %sum1, 100
	jmp @d2
@q_var
	%qy =l sub %sum1, 200
	jmp @d2
@d2
	%tag2 =w phi @q_const 0, @q_var %c2
	%val2 =l phi @q_const %qx, @q_var %qy
	jnz %tag2, @d2_t, @d2_f
@d2_t
	%r2t =l add %val2, 19
	ret %r2t
@d2_f
	%r2f =l sub %val2, 23
	ret %r2f
}
SSA

wf > "$TMP_DIR/threadjmp_batch_drv.c" <<'C'
#include <stdint.h>
#include <stdio.h>

int64_t tj_disjoint_and_cascade(int32_t s1, int32_t s2, int32_t s3, int64_t a, int64_t b, int64_t c);
int64_t tj_shared_phi_dom_boundary(int32_t c1, int32_t c2, int32_t c3, int64_t x, int64_t y);

static int64_t ref_dc(int32_t s1, int32_t s2, int32_t s3, int64_t a, int64_t b, int64_t c) {
	int64_t out1 = s1 ? ((a + 10) + 100) : ((b + 20) - 50);
	int64_t out2 = (s2 == 0) ? (a * 3 + 11) : (s2 == 1 ? (b * 5 + 22) : (c * 7 + 33));
	int64_t p2 = s3 ? ((c + 3) + 13) : ((c - 7) - 17);
	int32_t k2 = s3 ? 0 : 1;
	return k2 ? ((out1 - out2) + p2 * 3) : ((out1 + out2) + p2 * 5 + 1);
}

static int64_t ref_dom(int32_t c1, int32_t c2, int32_t c3, int64_t x, int64_t y) {
	int32_t tag1 = c1 ? 1 : c2;
	int64_t val1 = c1 ? (x + 5) : (y + 9);
	int64_t m1, m1_raw;
	if (tag1) {
		int64_t t_sub = val1 * 2;
		m1 = c3 ? (t_sub + val1) : (t_sub - val1);
		m1_raw = val1;
	} else {
		m1 = val1 + 41;
		m1_raw = 7;
	}
	int64_t sum1 = m1 + m1_raw;
	int32_t tag2 = c3 ? 0 : c2;
	int64_t val2 = c3 ? (sum1 + 100) : (sum1 - 200);
	return tag2 ? (val2 + 19) : (val2 - 23);
}

int main(void) {
	for (int s1 = 0; s1 < 2; s1++)
		for (int s2 = 0; s2 < 4; s2++)
			for (int s3 = 0; s3 < 2; s3++) {
				int64_t got = tj_disjoint_and_cascade(s1, s2, s3, 17, -29, 43);
				int64_t want = ref_dc(s1, s2, s3, 17, -29, 43);
				if (got != want) {
					fprintf(stderr, "FAIL tj_disjoint_and_cascade(%d,%d,%d): got %lld want %lld\n",
					        s1, s2, s3, (long long)got, (long long)want);
					return 1;
				}
			}
	for (int c1 = 0; c1 < 2; c1++)
		for (int c2 = 0; c2 < 2; c2++)
			for (int c3 = 0; c3 < 2; c3++) {
				int64_t got = tj_shared_phi_dom_boundary(c1, c2, c3, 131, -73);
				int64_t want = ref_dom(c1, c2, c3, 131, -73);
				if (got != want) {
					fprintf(stderr, "FAIL tj_shared_phi_dom_boundary(%d,%d,%d): got %lld want %lld\n",
					        c1, c2, c3, (long long)got, (long long)want);
					return 1;
				}
			}
	return 0;
}
C

for t in amd64_sysv amd64_apple amd64_win arm64 arm64_apple arm64_win rv64; do
  "$QBE" -K -t "$t" -o "$TMP_DIR/tj_batch_$t.s" "$TMP_DIR/threadjmp_batch.ssa"
  test -s "$TMP_DIR/tj_batch_$t.s"
done
for t in amd64_sysv amd64_win arm64 arm64_apple arm64_win; do
  "$QBE" -K --obj -t "$t" -o "$TMP_DIR/tj_batch_$t.o" "$TMP_DIR/threadjmp_batch.ssa"
  test -s "$TMP_DIR/tj_batch_$t.o"
done
"$QBE" -K -o "$TMP_DIR/tj_batch_host.s" "$TMP_DIR/threadjmp_batch.ssa"
cc "$TMP_DIR/tj_batch_host.s" "$TMP_DIR/threadjmp_batch_drv.c" -o "$TMP_DIR/tj_batch_asm"
"$TMP_DIR/tj_batch_asm"
case "$(uname -s):$(uname -m)" in
  Darwin:arm64|Linux:x86_64|Linux:amd64)
    "$QBE" -K --obj -o "$TMP_DIR/tj_batch_host.o" "$TMP_DIR/threadjmp_batch.ssa"
    cc "$TMP_DIR/tj_batch_host.o" "$TMP_DIR/threadjmp_batch_drv.c" -o "$TMP_DIR/tj_batch_obj"
    "$TMP_DIR/tj_batch_obj"
    ;;
esac
"$QBE" -d C -o /dev/null "$TMP_DIR/threadjmp_batch.ssa" 2> "$TMP_DIR/tj_batch_c.txt"
python3 -S - "$TMP_DIR/tj_batch_c.txt" <<'PY'
import sys
txt = open(sys.argv[1]).read()
fn_start = txt.index("**** Function tj_disjoint_and_cascade ****")
fn_end = txt.index("**** Function tj_shared_phi_dom_boundary ****")
sec = txt[fn_start:fn_end]
for lbl in ("@r1_disp", "@r2_disp", "@r3_disp1", "@r3_disp2"):
    # Check only the last "> After CFG simplification:" section in this function
    idx = sec.rfind("> After CFG simplification:")
    assert idx >= 0
    tail = sec[idx:]
    assert lbl not in tail, f"expected batched threadjmp to eliminate {lbl}:\n{tail}"
print("p100 threadjmp_batch (7-target -K + 5-target --obj + exec + IR): OK")
PY

# parse.c 64 KiB buffer boundary + float literals + --obj-batch multi-file test.
python3 -S - "$TMP_DIR/parse_64k_a.ssa" "$TMP_DIR/parse_64k_b.ssa" <<'PY'
import sys

def pad_to(buf, target_pos, prefix="# "):
    cur = len(buf.encode("utf-8"))
    assert cur < target_pos, f"already past {target_pos}: {cur}"
    rem = target_pos - cur
    lines = []
    while rem > 80:
        lines.append("# " + "x" * 77 + "\n")
        rem -= 80
    if rem > 3:
        lines.append("# " + "y" * (rem - 3) + "\n")
    else:
        lines.append(" " * rem)
    return buf + "".join(lines)

# File A: tokens intentionally straddling 65536, 131072, 196608, 262144, 327680, 393216 byte offsets.
s = ""
# Boundary 1 (65536): long comment crossing 65536
s = pad_to(s, 65536 - 40)
s += "# comment_crossing_64k_boundary_" + "z" * 100 + "\n"
assert len(s.encode()) > 65536

s += "export function l $parse_64k_int_and_ident(l %x) {\n@start\n"
# Boundary 2 (131072): identifier straddling 131072
s = pad_to(s, 131072 - 15)
s += "\t%ident_cross_64k_boundary_alpha =l add %x, 12345\n"
assert len(s.encode()) > 131072

# Boundary 3 (196608): negative integer literal straddling 196608
s = pad_to(s, 196608 - 80)
s += "\t%v_int =l add %ident_cross_64k_boundary_alpha, "
cur = len(s.encode())
pad = 196608 - cur - 8
assert pad >= 0
s += " " * pad + "-987654321012345\n"
assert len(s.encode()) > 196608
s += "\tret %v_int\n}\n"

# Boundary 4 (262144): string literal straddling 262144
s = pad_to(s, 262144 - 30)
s += 'export data $parse_64k_str = { b "hello_64k_boundary_world_0123456789_abcdef", b 0 }\n'
assert len(s.encode()) > 262144

# Boundary 5 (327680): scientific-notation double literal straddling 327680
s += "export function d $parse_64k_dbl_sci(d %a) {\n@start\n"
s = pad_to(s, 327680 - 60)
s += "\t%r =d add %a, "
cur = len(s.encode())
pad = 327680 - cur - 10
assert pad >= 0
s += " " * pad + "d_-1.23456789012345e-10\n\tret %r\n}\n"
assert len(s.encode()) > 327680

# Boundary 6 (393216): hex float literal straddling 393216 + tight punctuation (no spaces before , / ))
s += "export function s $parse_64k_flt_hex(s %a) {\n@start\n"
s = pad_to(s, 393216 - 60)
s += "\t%r =s add %a, "
cur = len(s.encode())
pad = 393216 - cur - 6
assert pad >= 0
s += " " * pad + "s_0x1.8p+4\n\tret %r\n}\n"
assert len(s.encode()) > 393216

open(sys.argv[1], "w").write(s)

# File B: edge-case float/double literals (neg-zero, DBL_MAX, subnormal/min, inf, -inf, nan, no-space comma/paren)
b = """export data $parse_64k_flt_tbl = align 8 {
\td d_-0.0, d d_0x1.fffffffffffffp+1023, d d_0x1p-1022, d d_inf, d d_-inf, d d_nan
}
export data $parse_64k_s_tbl = align 4 {
\ts s_-0.0, s s_0x1.fffffep+127, s s_inf, s s_-inf, s s_nan
}
export function d $parse_64k_edge_d(d %x) {
@start
\t%a =d add %x,d_1.5e+2
\t%b =d sub %a,d_-0.0
\tret %b
}
export function s $parse_64k_edge_s(s %x) {
@start
\t%a =s add %x,s_2.5e-1
\tret %a
}
"""
open(sys.argv[2], "w").write(b)
PY

wf > "$TMP_DIR/parse_64k_drv.c" <<'C'
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern int64_t parse_64k_int_and_ident(int64_t x);
extern const char parse_64k_str[];
extern double parse_64k_dbl_sci(double a);
extern float parse_64k_flt_hex(float a);
extern const double parse_64k_flt_tbl[6];
extern const float parse_64k_s_tbl[5];
extern double parse_64k_edge_d(double x);
extern float parse_64k_edge_s(float x);

static uint64_t dbits(double d) { uint64_t u; memcpy(&u, &d, 8); return u; }
static uint32_t fbits(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }

int main(void) {
	if (parse_64k_int_and_ident(1000000LL) != (1000000LL + 12345LL - 987654321012345LL)) {
		fprintf(stderr, "FAIL parse_64k_int_and_ident\n");
		return 1;
	}
	if (strcmp(parse_64k_str, "hello_64k_boundary_world_0123456789_abcdef") != 0) {
		fprintf(stderr, "FAIL parse_64k_str: %s\n", parse_64k_str);
		return 1;
	}
	if (dbits(parse_64k_dbl_sci(0.0)) != dbits(-1.23456789012345e-10)) {
		fprintf(stderr, "FAIL parse_64k_dbl_sci\n");
		return 1;
	}
	if (fbits(parse_64k_flt_hex(0.0f)) != fbits(24.0f)) {
		fprintf(stderr, "FAIL parse_64k_flt_hex\n");
		return 1;
	}
	if (dbits(parse_64k_flt_tbl[0]) != 0x8000000000000000ULL) {
		fprintf(stderr, "FAIL d_-0.0 bits=0x%llx\n", (unsigned long long)dbits(parse_64k_flt_tbl[0]));
		return 1;
	}
	if (dbits(parse_64k_flt_tbl[1]) != dbits(0x1.fffffffffffffp+1023)) {
		fprintf(stderr, "FAIL d_DBL_MAX\n");
		return 1;
	}
	if (dbits(parse_64k_flt_tbl[2]) != dbits(0x1p-1022)) {
		fprintf(stderr, "FAIL d_DBL_MIN\n");
		return 1;
	}
	if (!isinf(parse_64k_flt_tbl[3]) || signbit(parse_64k_flt_tbl[3])) {
		fprintf(stderr, "FAIL d_inf\n");
		return 1;
	}
	if (!isinf(parse_64k_flt_tbl[4]) || !signbit(parse_64k_flt_tbl[4])) {
		fprintf(stderr, "FAIL d_-inf\n");
		return 1;
	}
	if (!isnan(parse_64k_flt_tbl[5])) {
		fprintf(stderr, "FAIL d_nan\n");
		return 1;
	}
	if (fbits(parse_64k_s_tbl[0]) != 0x80000000U) {
		fprintf(stderr, "FAIL s_-0.0 bits=0x%x\n", fbits(parse_64k_s_tbl[0]));
		return 1;
	}
	if (fbits(parse_64k_s_tbl[1]) != fbits(0x1.fffffep+127f)) {
		fprintf(stderr, "FAIL s_FLT_MAX\n");
		return 1;
	}
	if (!isinf(parse_64k_s_tbl[2]) || signbit(parse_64k_s_tbl[2])) {
		fprintf(stderr, "FAIL s_inf\n");
		return 1;
	}
	if (!isinf(parse_64k_s_tbl[3]) || !signbit(parse_64k_s_tbl[3])) {
		fprintf(stderr, "FAIL s_-inf\n");
		return 1;
	}
	if (!isnan(parse_64k_s_tbl[4])) {
		fprintf(stderr, "FAIL s_nan\n");
		return 1;
	}
	if (parse_64k_edge_d(1.0) != 151.0 || parse_64k_edge_s(1.0f) != 1.25f) {
		fprintf(stderr, "FAIL parse_64k_edge_d/s\n");
		return 1;
	}
	return 0;
}
C

"$QBE" -K -o "$TMP_DIR/parse_64k_a.s" "$TMP_DIR/parse_64k_a.ssa"
"$QBE" -K -o "$TMP_DIR/parse_64k_b.s" "$TMP_DIR/parse_64k_b.ssa"
cc "$TMP_DIR/parse_64k_a.s" "$TMP_DIR/parse_64k_b.s" "$TMP_DIR/parse_64k_drv.c" -lm -o "$TMP_DIR/parse_64k_asm"
"$TMP_DIR/parse_64k_asm"
case "$(uname -s):$(uname -m)" in
  Darwin:arm64|Linux:x86_64|Linux:amd64)
    "$QBE" -K --obj-batch \
      "$TMP_DIR/parse_64k_a.ssa" "$TMP_DIR/parse_64k_a.o" \
      "$TMP_DIR/parse_64k_b.ssa" "$TMP_DIR/parse_64k_b.o"
    cc "$TMP_DIR/parse_64k_a.o" "$TMP_DIR/parse_64k_b.o" "$TMP_DIR/parse_64k_drv.c" -lm -o "$TMP_DIR/parse_64k_obj"
    "$TMP_DIR/parse_64k_obj"
    ;;
esac
echo "p100 parse_64k_boundary + --obj-batch: OK"
# Negative floating-point literal regressions (must fail non-zero, never misparse as Td/Ts).
for bad_flt in "d_f" "d_1.0e" "d_0x" "d_+" "d_infx" "d_nan(abc" "d_," "d_  foo"; do
  printf 'export function d $bad() {\n@start\n\tret %s\n}\n' "$bad_flt" > "$TMP_DIR/bad_flt.ssa"
  if "$QBE" -o /dev/null "$TMP_DIR/bad_flt.ssa" 2>/dev/null; then
    echo "FAIL: QBE accepted malformed float literal '$bad_flt'" >&2
    exit 1
  fi
done
echo "p100 parse_bad_float_literals (8 negative cases): OK"
}

p100_run_p161() {
  PION_QBE="$QBE" sh "$ROOT_DIR/tests/e2e/p161_qbe_weak_rodata/run_e2e.sh"
}

p100_run_p163() {
  PION_QBE="$QBE" sh "$ROOT_DIR/tests/e2e/p163_qbe_tail_merge_tbz/run_e2e.sh"
}

p100_run_p164() {
  PION_QBE="$QBE" sh "$ROOT_DIR/tests/e2e/p164_qbe_arm64_rc_stubs_bti/run_e2e.sh"
}

p100_run_p165() {
  PION_QBE="$QBE" sh "$ROOT_DIR/tests/e2e/p165_qbe_amd64_rc_stubs/run_e2e.sh"
}

p100_group_max() {
  if [ -n "${PION_E2E_GROUP_JOBS:-}" ]; then
    echo "$PION_E2E_GROUP_JOBS"
    return 0
  fi
  if [ "$(uname -s)" = Darwin ]; then
    _n="$(/usr/sbin/sysctl -n hw.logicalcpu 2>/dev/null || echo 1)"
    _m=3
  else
    _n="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)"
    _m=2
  fi
  [ "$_n" -lt "$_m" ] && _m="$_n"
  [ "$_m" -ge 1 ] || _m=1
  echo "$_m"
}

p100_run_unit() {
  _u_fn="$1"
  _u_dir="$TMP_DIR/grp_${_u_fn}"
  mkdir -p "$_u_dir/cas"
  (
    TMP_DIR="$_u_dir"
    export PION_CACHE_DIR="$_u_dir/cas"
    "$_u_fn"
  )
}

p100_run_lanes() {
  _pl_max="$(p100_group_max)"
  if [ "$_pl_max" -le 1 ]; then
    for _pl_fn in p100_core_1 p100_run_p160 p100_run_p162 p100_core_2 p100_run_p161 p100_run_p163 p100_run_p164 p100_run_p165; do
      p100_run_unit "$_pl_fn"
    done
    return 0
  fi
  _pl_pids=""
  _pl_names=""
  _pl_idx=0
  _pl_rc=0
  _pl_cleanup() {
    for _p in $_pl_pids; do kill "$_p" 2>/dev/null || true; done
    for _p in $_pl_pids; do wait "$_p" 2>/dev/null || true; done
  }
  trap '_pl_cleanup; rm -rf "$TMP_DIR"' EXIT
  trap '_pl_cleanup; exit 1' HUP INT TERM
  _pl_launch() {
    _pl_idx=$((_pl_idx + 1))
    _pl_name="lane_${_pl_idx}"
    _pl_list="$1"
    (
      set -eu
      _pl_rc_file="$TMP_DIR/${_pl_name}.rc"
      trap 'echo $? > "$_pl_rc_file"' EXIT
      trap 'exit 1' HUP INT TERM
      for _pl_fn in $_pl_list; do
        p100_run_unit "$_pl_fn"
      done
    ) >"$TMP_DIR/${_pl_name}.log" 2>&1 &
    _pl_pids="${_pl_pids:+$_pl_pids }$!"
    _pl_names="${_pl_names:+$_pl_names }$_pl_name"
  }
  if [ "$_pl_max" -ge 3 ]; then
    _pl_launch "p100_run_p160 p100_run_p165"
    _pl_launch "p100_core_1 p100_core_2 p100_run_p164"
    _pl_launch "p100_run_p162 p100_run_p163 p100_run_p161"
  else
    _pl_launch "p100_run_p160 p100_run_p161 p100_run_p163"
    _pl_launch "p100_core_1 p100_core_2 p100_run_p162 p100_run_p164 p100_run_p165"
  fi
  for _pl_pid in $_pl_pids; do
    set -- $_pl_names
    _pl_name="$1"
    shift
    _pl_names="$*"
    _pl_st=0
    wait "$_pl_pid" || _pl_st=$?
    [ -f "$TMP_DIR/${_pl_name}.log" ] && cat "$TMP_DIR/${_pl_name}.log"
    _pl_code="$(cat "$TMP_DIR/${_pl_name}.rc" 2>/dev/null || echo missing)"
    if [ "$_pl_st" -ne 0 ] || [ "$_pl_code" != "0" ]; then
      echo "FAIL: p100_qbe_soundness $_pl_name (wait=$_pl_st, status=$_pl_code)" >&2
      _pl_rc=1
    fi
  done
  trap 'rm -rf "$TMP_DIR"' EXIT
  trap - HUP INT TERM
  return "$_pl_rc"
}

p100_run_lanes
echo "PASS: p100_qbe_soundness (Pion dev/release/wasm32 + SSA 6-target asm / 5-target --obj + qbe-tv + pm slot cycles + arm64 Mach-O LC_SEGMENT_64 + rv64 bigframe + umulh + ctz/clz + sroa_jmp + p160_spill_color + p161_weak_rodata + p162_leaf_tco + p163_tail_merge_tbz + p164_arm64_rc_stubs_bti + p165_amd64_rc_stubs)"
