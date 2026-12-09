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

# l + bigframe (alloc16 32768 forces large slot offsets on arm64/rv64)
lines.append("export function l $pm_slot_cycle_l_big(w %n, l %seed) {")
lines.append("@start")
lines.append("\t%buf =l alloc16 32768")
lines.append("\tstorel %seed, %buf")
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
lines.append("\t%b0 =l loadl %buf")
lines.append("\t%acc0 =l copy %b0")
for k in range(32):
    lines.append(f"\t%m{k} =l mul %p{k}, {k + 5}")
    lines.append(f"\t%acc{k+1} =l add %acc{k}, %m{k}")
lines.append("\tret %acc32")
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
double pm_slot_cycle_d(int32_t n, double seed);
float pm_slot_cycle_s(int32_t n, float seed);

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
	int64_t p[32], q[32], acc = seed;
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

echo "PASS: p100_qbe_soundness (Pion dev/release/wasm32 + SSA asm/--obj x6 targets + qbe-tv + pm slot cycles)"
