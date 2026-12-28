#!/bin/sh
# K1: QBE backend contract check (SPEC.md "QBE backend contract check (K1)").
#   (a) `qbe -K` / PION_QBE_CHECK=1 checks every instruction after register
#       allocation and block layout against the emitter contract (vendor/qbe/
#       check.c: operation and class, operand kinds, register banks, `swap`
#       register to register) and the target's ABI tables against the platform
#       ABI at start-up (amd64/targ.c, arm64/targ.c). Here: the fixture passes
#       on all six targets through text and --obj, the checks ran (counter of
#       PION_QBE_CHECK_STATS), and the output is byte-identical with the check
#       off.
#   (b) check_abi.py: the prologues / epilogues / stack probes QBE really emits
#       for abi_frame.ssa, through the text emitter and the object writers, on
#       amd64_sysv, arm64, amd64_win and arm64_win, plus its mutation self-test.
# usage: run.sh [qbe]   (needs a host C compiler and assembler, no pionc)
set -eu

QBE="${1:-$(dirname "$0")/../../out/qbe}"
# CI may run everything under PION_QBE_CHECK=1: this script switches it itself.
unset PION_QBE_CHECK PION_QBE_CHECK_ALL PION_QBE_CHECK_STATS
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
FIX="$DIR/abi_frame.ssa"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM

N=0
for t in amd64_sysv amd64_apple amd64_win arm64 arm64_apple arm64_win; do
  "$QBE" -t "$t" -o "$TMP/off.s" "$FIX"
  PION_QBE_CHECK_STATS="$TMP/stats" "$QBE" -K -t "$t" -o "$TMP/on.s" "$FIX"
  cmp "$TMP/off.s" "$TMP/on.s"
  N=$((N + 1))
  if [ "$t" != amd64_apple ]; then
    "$QBE" -t "$t" --obj -o "$TMP/off.o" "$FIX"
    PION_QBE_CHECK=1 PION_QBE_CHECK_STATS="$TMP/stats" "$QBE" -t "$t" --obj -o "$TMP/on.o" "$FIX"
    cmp "$TMP/off.o" "$TMP/on.o"
    N=$((N + 1))
  fi
done
GOT=$(grep -c '^qbe-check target=[a-z0-9_]* fns=1 ins=[1-9][0-9]* violations=0$' "$TMP/stats")
if [ "$GOT" -ne "$N" ]; then
  cat "$TMP/stats" >&2
  echo "FAIL: K1(a) counted $GOT of $N checked runs" >&2
  exit 1
fi
# Off by default: no counter without -K / PION_QBE_CHECK=1.
PION_QBE_CHECK_STATS="$TMP/stats.off" "$QBE" -t amd64_sysv -o /dev/null "$FIX"
if [ -e "$TMP/stats.off" ]; then
  echo "FAIL: K1(a) ran without -K / PION_QBE_CHECK=1" >&2
  exit 1
fi
# A stack pointer moved in the body (salloc) passes on every target, rv64
# included, whose stack pointer is not the last of its GPRs.
DYN="$DIR/dyn_alloc.ssa"
for t in amd64_sysv amd64_win arm64 arm64_win rv64; do
  "$QBE" -K -t "$t" -o "$TMP/dyn.s" "$DYN"
done
grep -q 'sub sp, sp, t' "$TMP/dyn.s" || { cat "$TMP/dyn.s" >&2; echo "FAIL: K1(a) rv64 fixture moved no stack pointer" >&2; exit 1; }
echo "[PASS] K1(a) qbe -K / PION_QBE_CHECK=1: $N runs (6 targets, text + --obj) checked, 0 violations, output byte-identical to the check off; dynamic alloc on 5 targets incl. rv64"

# K1(a) C negative-control harness: cross-target ops, Ocall slot/mem, Oswap rglob/slot.
ROOT_DIR=$(CDPATH= cd -- "$DIR/../.." && pwd)
QBE_DIR="$ROOT_DIR/vendor/qbe"
QBE_BUILD="$(dirname -- "$QBE")/qbe-build"
CC_BIN="${CC:-}"
if [ -z "$CC_BIN" ]; then
  if command -v cc >/dev/null 2>&1; then CC_BIN=cc
  elif command -v gcc >/dev/null 2>&1; then CC_BIN=gcc
  else CC_BIN=clang; fi
fi
NEG_BIN="$TMP/check_neg"
if [ -f "$QBE_BUILD/check.o" ] && [ -f "$QBE_BUILD/util.o" ]; then
  NEG_OBJS=""
  for f in "$QBE_BUILD"/*.o "$QBE_BUILD"/amd64/*.o "$QBE_BUILD"/arm64/*.o "$QBE_BUILD"/rv64/*.o; do
    case "$f" in
      */main.o) continue ;;
    esac
    NEG_OBJS="$NEG_OBJS $f"
  done
  "$CC_BIN" -std=c99 -O2 -I"$QBE_DIR" "$DIR/check_neg.c" $NEG_OBJS -o "$NEG_BIN"
else
  "$CC_BIN" -std=c99 -O2 -I"$QBE_DIR" "$DIR/check_neg.c" \
    "$QBE_DIR/check.c" "$QBE_DIR/util.c" "$QBE_DIR/parse.c" "$QBE_DIR/abi.c" \
    "$QBE_DIR/cfg.c" "$QBE_DIR/mem.c" "$QBE_DIR/ssa.c" "$QBE_DIR/alias.c" \
    "$QBE_DIR/load.c" "$QBE_DIR/copy.c" "$QBE_DIR/fold.c" "$QBE_DIR/gvn.c" \
    "$QBE_DIR/gcm.c" "$QBE_DIR/simpl.c" "$QBE_DIR/ifopt.c" "$QBE_DIR/live.c" \
    "$QBE_DIR/spill.c" "$QBE_DIR/postopt.c" "$QBE_DIR/rega.c" "$QBE_DIR/emit.c" \
    "$QBE_DIR/amd64/targ.c" "$QBE_DIR/amd64/sysv.c" "$QBE_DIR/amd64/isel.c" \
    "$QBE_DIR/amd64/emit.c" "$QBE_DIR/amd64/winabi.c" "$QBE_DIR/amd64/elf.c" \
    "$QBE_DIR/arm64/targ.c" "$QBE_DIR/arm64/abi.c" "$QBE_DIR/arm64/isel.c" \
    "$QBE_DIR/arm64/emit.c" "$QBE_DIR/arm64/macho.c" \
    "$QBE_DIR/rv64/targ.c" "$QBE_DIR/rv64/abi.c" "$QBE_DIR/rv64/isel.c" \
    "$QBE_DIR/rv64/emit.c" -o "$NEG_BIN"
fi
"$NEG_BIN" sign_bit
"$NEG_BIN" pos_swap
"$NEG_BIN" pos_amd64_div_kd
"$NEG_BIN" pos_arm64_div_kl
NEG_CNT=0
for tc in \
  "neg_cross_op_amd64:must be lowered" \
  "neg_cross_op_arm64:must be lowered" \
  "neg_cross_op_rv64:must be lowered" \
  "neg_amd64_div_kl:no such class" \
  "neg_amd64_stoui:must be lowered" \
  "neg_call_slot:first operand kind" \
  "neg_call_mem:first operand kind" \
  "neg_swap_rsp:globally live" \
  "neg_swap_rbp:globally live" \
  "neg_swap_slot:swap operand is not a register" \
  "neg_swap_arm64_sp:globally live" \
  "neg_swap_arm64_x18:globally live"; do
  name="${tc%%:*}"
  expect="${tc#*:}"
  set +e
  OUT=$("$NEG_BIN" "$name" 2>&1)
  RC=$?
  set -e
  if [ "$RC" -ne 1 ] || ! printf '%s' "$OUT" | grep -q "$expect"; then
    echo "FAIL: K1(a) negative control $name (rc=$RC, expected '$expect'): $OUT" >&2
    exit 1
  fi
  NEG_CNT=$((NEG_CNT + 1))
done
echo "[PASS] K1(a) negative controls: 3 positive + $NEG_CNT negative cases rejected (cross-target ops, per-target op/class, Ocall slot/mem, Oswap rglob/slot)"

python3 "$DIR/check_abi.py" "$QBE" "$FIX" --self-test amd64_sysv arm64 amd64_win arm64_win
python3 "$DIR/shift_reduction.py" "$QBE" "$TMP" "$CC_BIN"

# Post-rega whole-block deduplication (dedup_blocks) + cascading merge_jmp_tails:
# verify on amd64_sysv and arm64 under -K (qbe_check_fn) that identical conditional
# blocks merge and trigger predecessor tail merging, while dbgloc and threaded jtbl
# blocks stay unmerged, and verify native execution output on the host target.
BD="$DIR/block_dedup.ssa"
for t in amd64_sysv arm64; do
  "$QBE" -K -t "$t" -o "$TMP/bd_$t.s" "$BD"
  c_cond=$(grep -c 'sink_cond' "$TMP/bd_$t.s")
  c_common=$(grep -c 'sink_common' "$TMP/bd_$t.s")
  c_dbg=$(grep -c 'sink_dbg' "$TMP/bd_$t.s")
  c_jtbl=$(grep -c 'sink_jtbl' "$TMP/bd_$t.s")
  if [ "$c_cond" -ne 1 ] || [ "$c_common" -ne 1 ] || [ "$c_dbg" -ne 2 ] || [ "$c_jtbl" -ne 2 ]; then
    echo "FAIL: block_dedup ($t): sink_cond=$c_cond (want 1) sink_common=$c_common (want 1) sink_dbg=$c_dbg (want 2) sink_jtbl=$c_jtbl (want 2)" >&2
    cat "$TMP/bd_$t.s" >&2
    exit 1
  fi
done
cat > "$TMP/bd_main.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

int64_t sink1(int64_t x) { return x + 1; }
int64_t sink2(int64_t x) { return x + 2; }
int64_t sink3(int64_t x) { return x + 30; }
int64_t sink4(int64_t x) { return x + 40; }
int64_t sink_common(int64_t x) { return x ^ 0x55; }
int64_t sink_cond(int64_t y) { return y; }
int64_t sink_dbg(int64_t x) { return x; }
int64_t sink_jtbl(int64_t x) { return x + 3; }

extern int64_t dd_cascade(int32_t sel, int32_t alt, int64_t x, int64_t y);
extern int64_t dd_keep_dbgloc(int32_t sel, int64_t x);
extern int64_t dd_keep_threaded_jtbl(int32_t sel, int64_t x, int32_t op);

static int64_t expect_cascade(int32_t sel, int32_t alt, int64_t x, int64_t y) {
	int64_t r;
	if (alt) {
		int64_t a = sel ? (x + 1) : (x + 2);
		r = ((((a + 13) ^ 7) * 3) ^ 0x55);
	} else {
		r = sel ? (x + 30) : (x + 40);
	}
	return r + (y < 0 ? 100 : 200);
}

int main(void) {
	int32_t sels[2] = {0, 1};
	int32_t alts[2] = {0, 1};
	int64_t ys[2] = {-5, 5};
	for (int i = 0; i < 2; i++) {
		for (int k = 0; k < 2; k++) {
			for (int j = 0; j < 2; j++) {
				int64_t got = dd_cascade(sels[i], alts[k], 10, ys[j]);
				int64_t want = expect_cascade(sels[i], alts[k], 10, ys[j]);
				if (got != want) {
					fprintf(stderr, "dd_cascade(%d, %d, 10, %lld)=%lld want %lld\n",
						sels[i], alts[k], (long long)ys[j], (long long)got, (long long)want);
					return 1;
				}
			}
		}
		if (dd_keep_dbgloc(sels[i], -3) != -2 || dd_keep_dbgloc(sels[i], 4) != 6) {
			fprintf(stderr, "dd_keep_dbgloc mismatch for sel=%d\n", sels[i]);
			return 1;
		}
		if (dd_keep_threaded_jtbl(sels[i], 5, 0) != 18 || dd_keep_threaded_jtbl(sels[i], 5, 1) != 28) {
			fprintf(stderr, "dd_keep_threaded_jtbl mismatch for sel=%d\n", sels[i]);
			return 1;
		}
	}
	return 0;
}
EOF
"$QBE" -K -o "$TMP/bd_host.s" "$BD"
"$CC_BIN" -O2 "$TMP/bd_main.c" "$TMP/bd_host.s" -o "$TMP/bd_run"
"$TMP/bd_run"
echo "[PASS] block_dedup: amd64_sysv + arm64 (-K) whole-block dedup & cascading tail merge + dbgloc/threaded-jtbl negative controls + host run"

# Post-rega spill-slot pion_rc_dec batching (batch_slot_rc_dec):
# verify across amd64_sysv, amd64_win, arm64, arm64_apple (and rv64 text) under -K
# (text + --obj where supported), plus native execution on the host target asserting
# exact per-pointer decrement counts (including duplicate-slot count == 2).
RSB="$DIR/rc_slot_batch.ssa"
for t in amd64_sysv amd64_win arm64 arm64_apple rv64; do
  "$QBE" -K -t "$t" -o "$TMP/rsb_$t.s" "$RSB"
  if [ "$t" != rv64 ]; then
    "$QBE" -K -t "$t" --obj -o "$TMP/rsb_$t.o" "$RSB"
  fi
  python3 - "$TMP/rsb_$t.s" "$t" <<'PY'
import re, sys
path, targ = sys.argv[1], sys.argv[2]
txt = open(path).read()
fns = {}
cur = None
for line in txt.splitlines():
    m = re.match(r'^_?(rc_batch_[a-z_]+):', line)
    if m:
        cur = m.group(1)
        fns[cur] = {"mask": 0, "dec": 0}
        continue
    if cur is None:
        continue
    if re.search(r'\b_?pion_rc_dec_mask\b', line):
        fns[cur]["mask"] += 1
    elif re.search(r'\b_?pion_rc_dec\b', line):
        fns[cur]["dec"] += 1

want = {
    "rc_batch_pos":        {"mask": 1, "dec": 0},
    "rc_batch_neg_dup":    {"mask": 1, "dec": 2},
    "rc_batch_neg_two":    {"mask": 0, "dec": 2},
    "rc_batch_neg_dbgloc": {"mask": 0, "dec": 4},
}
for k, exp in want.items():
    got = fns.get(k)
    if got != exp:
        sys.stderr.write(f"FAIL: rc_slot_batch ({targ}) {k}: got {got}, want {exp}\n")
        sys.exit(1)
PY
done
cat > "$TMP/rsb_main.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static int dec_counts[8];
static uint64_t objects[8];

int64_t make_val(int64_t i) { return i + 1; }
int64_t make_ptr(int64_t base, int64_t i) { return (int64_t)(uintptr_t)&((uint64_t *)(uintptr_t)base)[i]; }
void barrier(void) {}

void pion_rc_dec(void *p) {
	uintptr_t u = (uintptr_t)p;
	uintptr_t b = (uintptr_t)&objects[0];
	if (u >= b && u < b + sizeof(objects) && ((u - b) % sizeof(uint64_t)) == 0) {
		dec_counts[(u - b) / sizeof(uint64_t)]++;
	} else {
		fprintf(stderr, "unexpected pion_rc_dec ptr %p\n", p);
		dec_counts[7] += 100;
	}
}

void pion_rc_dec_mask(void *base, uint64_t mask) {
	void **slots = (void **)base;
	while (mask) {
		unsigned idx = (unsigned)__builtin_ctzll(mask);
		mask &= mask - 1ULL;
		pion_rc_dec(slots[idx]);
	}
}

extern int64_t rc_batch_pos(int64_t base);
extern int64_t rc_batch_neg_dup(int64_t base);
extern int64_t rc_batch_neg_two(int64_t base);
extern int64_t rc_batch_neg_dbgloc(int64_t base);

static int check(const char *name, int64_t ret, const int want[5]) {
	if (ret != 156) {
		fprintf(stderr, "%s: ret=%lld want 156\n", name, (long long)ret);
		return 1;
	}
	for (int i = 0; i < 5; i++) {
		if (dec_counts[i] != want[i]) {
			fprintf(stderr, "%s: slot %d dec_count=%d want %d\n", name, i, dec_counts[i], want[i]);
			return 1;
		}
	}
	if (dec_counts[5] || dec_counts[6] || dec_counts[7]) {
		fprintf(stderr, "%s: stray dec counts %d %d %d\n", name, dec_counts[5], dec_counts[6], dec_counts[7]);
		return 1;
	}
	return 0;
}

int main(void) {
	int64_t base = (int64_t)(uintptr_t)&objects[0];
	const int w_pos[5] = {1, 1, 1, 1, 1};
	const int w_dup[5] = {2, 1, 1, 1, 0};
	const int w_two[5] = {1, 1, 0, 0, 0};
	const int w_dbg[5] = {1, 1, 1, 1, 0};

	memset(dec_counts, 0, sizeof(dec_counts));
	if (check("pos", rc_batch_pos(base), w_pos)) return 1;
	memset(dec_counts, 0, sizeof(dec_counts));
	if (check("neg_dup", rc_batch_neg_dup(base), w_dup)) return 1;
	memset(dec_counts, 0, sizeof(dec_counts));
	if (check("neg_two", rc_batch_neg_two(base), w_two)) return 1;
	memset(dec_counts, 0, sizeof(dec_counts));
	if (check("neg_dbgloc", rc_batch_neg_dbgloc(base), w_dbg)) return 1;
	return 0;
}
EOF
"$QBE" -K -o "$TMP/rsb_host.s" "$RSB"
"$CC_BIN" -O2 "$TMP/rsb_main.c" -c -o "$TMP/rsb_main.o"
"$CC_BIN" -O2 "$TMP/rsb_main.o" "$TMP/rsb_host.s" -o "$TMP/rsb_run"
"$TMP/rsb_run"
"$QBE" -K --obj -o "$TMP/rsb_host.o" "$RSB"
"$CC_BIN" -O2 "$TMP/rsb_main.o" "$TMP/rsb_host.o" -o "$TMP/rsb_run_obj"
"$TMP/rsb_run_obj"
echo "[PASS] rc_slot_batch: amd64_sysv/amd64_win/arm64/arm64_apple/rv64 (-K, text + --obj) + host run (exact counts incl. dup==2)"

# Post-rega forward-CFG constant/symbol register reuse (reuse_const_regs):
# verify across amd64_sysv, amd64_win, arm64, arm64_apple under -K (text + --obj),
# checking exact lea/adrp/imm64 materialization counts and running a native C harness
# on the host target (both text and --obj).
CRR="$DIR/const_reg_reuse.ssa"
for t in amd64_sysv amd64_win arm64 arm64_apple; do
  "$QBE" -K -t "$t" -o "$TMP/crr_$t.s" "$CRR"
  "$QBE" -K -t "$t" --obj -o "$TMP/crr_$t.o" "$CRR"
  python3 - "$TMP/crr_$t.s" "$t" <<'PY'
import re, sys
path, targ = sys.argv[1], sys.argv[2]
txt = open(path).read()
fns = {}
cur = None
for line in txt.splitlines():
    m = re.match(r'^_?(cr_(?:pos|neg)_[a-z0-9_]+):', line)
    if m:
        cur = m.group(1)
        fns[cur] = {"g_tag_load": 0, "imm64_hi": 0}
        continue
    if cur is None:
        continue
    if targ.startswith("amd64"):
        if re.search(r'\bleaq\s+_?g_tag\(%rip\)', line):
            fns[cur]["g_tag_load"] += 1
        if "1234605616436508552" in line:
            fns[cur]["imm64_hi"] += 1
    else:
        if re.search(r'\badrp\b.*_?g_tag', line):
            fns[cur]["g_tag_load"] += 1
        if re.search(r'\bmovk\b.*#0x1122,\s*lsl #48', line):
            fns[cur]["imm64_hi"] += 1

checks = [
    ("cr_pos_sym_multi",     "g_tag_load", lambda v: v == 1, "== 1"),
    ("cr_pos_cfg_fwd",       "g_tag_load", lambda v: v == 1, "== 1"),
    ("cr_pos_imm64",         "imm64_hi",   lambda v: v == 1, "== 1"),
    ("cr_neg_loop_backedge", "g_tag_load", lambda v: v >= 2, ">= 2"),
    ("cr_neg_call_clobber",  "g_tag_load", lambda v: v >= 2, ">= 2"),
    ("cr_neg_trunc32_imm64", "imm64_hi",   lambda v: v == 2, "== 2"),
]
for fn_name, key, pred, desc in checks:
    got = fns.get(fn_name, {}).get(key, -1)
    if not pred(got):
        sys.stderr.write(f"FAIL: const_reg_reuse ({targ}) {fn_name}.{key}={got}, want {desc}\n")
        sys.exit(1)
PY
done
cat > "$TMP/crr_main.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern uint64_t g_tag;
extern uint64_t g_alt;

static volatile uint64_t sink_scratch = 0;

void clobber(void) {
	/* Touch volatile state and return; compiler emits a real call that clobbers caller-saved regs. */
	sink_scratch = sink_scratch * 6364136223846793005ULL + 1442695040888963407ULL;
}

int64_t sink1(int64_t a) {
	return *(int64_t *)(uintptr_t)a;
}

int64_t sink2(int64_t a, int64_t b) {
	return (a == b ? 1 : 0) + *(int64_t *)(uintptr_t)a;
}

int64_t sink3(int64_t a, int64_t b, int64_t c) {
	return *(int64_t *)(uintptr_t)a + (b == c ? 7 : 0);
}

int64_t sink4(int64_t a, int64_t b, int64_t c, int64_t d) {
	if (a != b || b != c || c != d)
		return -1;
	return a;
}

extern int64_t cr_pos_sym_multi(int64_t *out);
extern int64_t cr_pos_cfg_fwd(int32_t cond, int64_t *out);
extern int64_t cr_pos_imm64(int64_t *out);
extern int64_t cr_neg_loop_backedge(int32_t n, int64_t *out);
extern int64_t cr_neg_call_clobber(int64_t *out);
extern int64_t cr_neg_trunc32_imm64(int64_t *out, const int64_t *in);

int main(void) {
	int64_t buf[8];
	int64_t tag_addr = (int64_t)(uintptr_t)&g_tag;
	int64_t alt_addr = (int64_t)(uintptr_t)&g_alt;
	int64_t tag_val = 1161981756646125696LL;
	int64_t alt_val = 72623859790382856LL;
	int64_t imm64 = 1234605616436508552LL;

	memset(buf, 0, sizeof(buf));
	if (cr_pos_sym_multi(buf) != tag_addr || buf[0] != tag_addr || buf[1] != tag_addr) {
		fprintf(stderr, "cr_pos_sym_multi mismatch\n");
		return 1;
	}

	memset(buf, 0, sizeof(buf));
	if (cr_pos_cfg_fwd(1, buf) != tag_val || buf[0] != tag_addr || buf[1] != tag_addr || buf[2] != 0) {
		fprintf(stderr, "cr_pos_cfg_fwd(1) mismatch\n");
		return 1;
	}

	memset(buf, 0, sizeof(buf));
	if (cr_pos_cfg_fwd(0, buf) != tag_val + 7 || buf[0] != tag_addr || buf[1] != 0 || buf[2] != tag_addr) {
		fprintf(stderr, "cr_pos_cfg_fwd(0) mismatch\n");
		return 1;
	}

	memset(buf, 0, sizeof(buf));
	if (cr_pos_imm64(buf) != imm64 || buf[0] != imm64) {
		fprintf(stderr, "cr_pos_imm64 mismatch\n");
		return 1;
	}

	memset(buf, 0, sizeof(buf));
	int64_t lr = cr_neg_loop_backedge(3, buf);
	int64_t want_lr = tag_val + (tag_val + 1) + alt_val + alt_val;
	if (lr != want_lr || buf[0] != tag_addr || buf[1] != alt_addr || buf[2] != alt_addr) {
		fprintf(stderr, "cr_neg_loop_backedge mismatch: got %lld want %lld\n", (long long)lr, (long long)want_lr);
		return 1;
	}

	memset(buf, 0, sizeof(buf));
	if (cr_neg_call_clobber(buf) != tag_val * 2 || buf[0] != tag_val || buf[1] != tag_val) {
		fprintf(stderr, "cr_neg_call_clobber mismatch\n");
		return 1;
	}

	memset(buf, 0, sizeof(buf));
	if (cr_neg_trunc32_imm64(buf, buf) != imm64 || buf[0] != imm64 || buf[1] != (int64_t)(uint32_t)imm64 || buf[2] != imm64) {
		fprintf(stderr, "cr_neg_trunc32_imm64 mismatch: buf[0]=%#llx buf[1]=%#llx buf[2]=%#llx\n",
			(unsigned long long)buf[0], (unsigned long long)buf[1], (unsigned long long)buf[2]);
		return 1;
	}
	return 0;
}
EOF
"$QBE" -K -o "$TMP/crr_host.s" "$CRR"
"$CC_BIN" -O2 "$TMP/crr_main.c" -c -o "$TMP/crr_main.o"
"$CC_BIN" -O2 "$TMP/crr_main.o" "$TMP/crr_host.s" -o "$TMP/crr_run"
"$TMP/crr_run"
"$QBE" -K --obj -o "$TMP/crr_host.o" "$CRR"
"$CC_BIN" -O2 "$TMP/crr_main.o" "$TMP/crr_host.o" -o "$TMP/crr_run_obj"
"$TMP/crr_run_obj"
echo "[PASS] const_reg_reuse: amd64_sysv/amd64_win/arm64/arm64_apple (-K, text + --obj) + host run (sym/cfg/imm64/backedge/call-clobber)"

# Shared jump-table cross-target replicatedispatch (jtbl_owner):
# verify across amd64_sysv, amd64_win, arm64, arm64_apple under -K (text + --obj):
#   - rd_pos_loop: 5 indirect branches sharing 1 jump table (all lea/adr target same label)
#   - rd_pos_dead_owner: original owner unreachable -> promoted clone owns the 1 table (3 branches, 1 table)
#   - rd_neg_bigtbl / rd_neg_call: not replicated (1 branch, 1 table)
#   - rd_far_arm64: >1 MiB function on arm64/arm64_apple cleanly falls back to far=1 (text + --obj)
#   - host native execution (text + --obj) matches C reference.
SRD="$DIR/shared_replicatedispatch.ssa"
for t in amd64_sysv amd64_win arm64 arm64_apple; do
  "$QBE" -K -t "$t" -o "$TMP/srd_$t.s" "$SRD"
  "$QBE" -K -t "$t" --obj -o "$TMP/srd_$t.o" "$SRD"
  python3 - "$TMP/srd_$t.s" "$t" <<'PY'
import re, sys
path, targ = sys.argv[1], sys.argv[2]
txt = open(path).read()
fns = {}
for m in re.finditer(r'^_?(rd_(?:pos|neg)_[a-z0-9_]+):\n(.*?)^/\* end function (\S+) \*/$', txt, re.M | re.S):
    if m[1] == m[3]:
        fns[m[1]] = m[2]

br_re = re.compile(r'^\tjmpq \*%\w+$' if targ.startswith("amd64") else r'^\tbr\tx\d+$', re.M)
jt_def_re = re.compile(r'^(\.?Ljt\d+):$', re.M)
jt_ref_re = re.compile(r'\bleaq\s+(\.?Ljt\d+)\(%rip\)' if targ.startswith("amd64") else r'\badr\s+x\d+,\s*(\.?Ljt\d+)')

want = {
    "rd_pos_loop":       (5, 1),
    "rd_pos_dead_owner": (3, 1),
    "rd_neg_bigtbl":     (1, 1),
    "rd_neg_call":       (1, 1),
}
for name, (want_br, want_jt) in want.items():
    body = fns.get(name)
    if body is None:
        sys.stderr.write(f"FAIL: shared_replicatedispatch ({targ}) missing {name}\n")
        sys.exit(1)
    got_br = len(br_re.findall(body))
    jt_defs = jt_def_re.findall(body)
    jt_refs = jt_ref_re.findall(body)
    if got_br != want_br or len(jt_defs) != want_jt or len(jt_refs) != want_br or set(jt_refs) != set(jt_defs):
        sys.stderr.write(
            f"FAIL: shared_replicatedispatch ({targ}) {name}: br={got_br} (want {want_br}), "
            f"jt_defs={jt_defs} (want {want_jt}), jt_refs={jt_refs}\n"
        )
        sys.exit(1)
PY
done
# ARM64 far=1 (> 1 MiB) fallback with replicatedispatch
python3 - "$TMP/rd_far_arm64.ssa" <<'PY'
import sys
lines = [
    "export function w $rd_far_arm64(l %src, l %sink, w %n, w %acc) {",
    "@start",
    "\t%i =w copy 0",
    "\tjmp @check",
    "@check",
    "\t%test =w csltw %i, %n",
    "\tjnz %test, @dispatch, @exit",
    "@dispatch",
    "\t%ix =l extsw %i",
    "\t%off =l mul %ix, 4",
    "\t%ptr =l add %src, %off",
    "\t%op =w loadw %ptr",
    "\t%i =w add %i, 1",
    "\tjtbl %op, @fallback, @a, @b, @a, @c",
    "@a",
    "\t%acc =w add %acc, %op",
    "\tjmp @check",
    "@b",
    "\t%acc =w mul %acc, 17",
    "\tjmp @check",
    "@c",
    "\t%acc =w xor %acc, 123",
    "\tjmp @check",
    "@fallback",
    "\t%acc =w sub %acc, %op",
]
pad_c = 0x123456789abcdef1
for k in range(58000):
    pad_c = (pad_c * 6364136223846793005 + 1442695040888963407) & 0xffffffffffffffff
    lines.append(f"\tstorel {pad_c}, %sink")
lines += [
    "\tjmp @check",
    "@exit",
    "\tret %acc",
    "}",
]
open(sys.argv[1], "w").write("\n".join(lines) + "\n")
PY
for t in arm64 arm64_apple; do
  "$QBE" -K -t "$t" -o "$TMP/rd_far_$t.s" "$TMP/rd_far_arm64.ssa"
  "$QBE" -K -t "$t" --obj -o "$TMP/rd_far_$t.o" "$TMP/rd_far_arm64.ssa"
  python3 - "$TMP/rd_far_$t.s" "$t" <<'PY'
import re, sys
path, targ = sys.argv[1], sys.argv[2]
txt = open(path).read()
brs = len(re.findall(r'^\tbr\tx17$', txt, re.M))
jts = len(re.findall(r'^\.?Ljt\d+:$', txt, re.M))
bccs = len(re.findall(r'^\tbcc\t1f$', txt, re.M))
if brs != 5 or jts != 5 or bccs != 5:
    sys.stderr.write(f"FAIL: rd_far_arm64 ({targ}): br={brs} jt={jts} bcc={bccs}, want 5/5/5\n")
    sys.exit(1)
PY
done
cat > "$TMP/srd_main.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>

int32_t rd_opaque(int32_t x) { (void)x; return 0; }

extern int32_t rd_pos_loop(const int32_t *src, int32_t n, int32_t acc);
extern int32_t rd_pos_dead_owner(const int32_t *src, int32_t n, int32_t acc);
extern int32_t rd_neg_bigtbl(const int32_t *src, int32_t n, int32_t acc);
extern int32_t rd_neg_call(const int32_t *src, int32_t n, int32_t acc);

static int32_t ref_loop(const int32_t *src, int32_t n, int32_t acc) {
	uint32_t a = (uint32_t)acc;
	for (int32_t i = 0; i < n; i++) {
		uint32_t op = (uint32_t)src[i];
		switch (op) {
		case 0: case 2: a += op; break;
		case 1: a *= 17u; break;
		case 3: a ^= 123u; break;
		default: a -= op; break;
		}
	}
	return (int32_t)a;
}

static int32_t ref_dead_owner(const int32_t *src, int32_t n, int32_t acc) {
	uint32_t a = (uint32_t)acc;
	for (int32_t i = 0; ; i++) {
		uint32_t sel = a & 3u;
		if (sel == 0u) a += 1u;
		else if (sel == 1u) a *= 3u;
		else a ^= 7u;
		if (i >= n) break;
		uint32_t op = (uint32_t)src[i];
		switch (op) {
		case 0: a += op; break;
		case 1: a *= 5u; break;
		case 2: a ^= 11u; break;
		default: a -= op; break;
		}
	}
	return (int32_t)a;
}

int main(void) {
	const int32_t ops[12] = {0, 1, 2, 3, 4, -1, 32, 0, 1, 3, 2, 99};
	for (int32_t n = 0; n <= 12; n++) {
		int32_t w_loop = ref_loop(ops, n, 42);
		int32_t w_dead = ref_dead_owner(ops, n, 42);
		if (rd_pos_loop(ops, n, 42) != w_loop) {
			fprintf(stderr, "rd_pos_loop(n=%d) mismatch\n", n);
			return 1;
		}
		if (rd_pos_dead_owner(ops, n, 42) != w_dead) {
			fprintf(stderr, "rd_pos_dead_owner(n=%d) mismatch\n", n);
			return 1;
		}
		if (rd_neg_bigtbl(ops, n, 42) != w_loop) {
			fprintf(stderr, "rd_neg_bigtbl(n=%d) mismatch\n", n);
			return 1;
		}
		if (rd_neg_call(ops, n, 42) != w_loop) {
			fprintf(stderr, "rd_neg_call(n=%d) mismatch\n", n);
			return 1;
		}
	}
	return 0;
}
EOF
"$QBE" -K -o "$TMP/srd_host.s" "$SRD"
"$CC_BIN" -O2 "$TMP/srd_main.c" -c -o "$TMP/srd_main.o"
"$CC_BIN" -O2 "$TMP/srd_main.o" "$TMP/srd_host.s" -o "$TMP/srd_run"
"$TMP/srd_run"
"$QBE" -K --obj -o "$TMP/srd_host.o" "$SRD"
"$CC_BIN" -O2 "$TMP/srd_main.o" "$TMP/srd_host.o" -o "$TMP/srd_run_obj"
"$TMP/srd_run_obj"
echo "[PASS] shared_replicatedispatch: amd64_sysv/amd64_win/arm64/arm64_apple (-K, text + --obj) + dead-owner promotion + arm64 far=1 + host run"

# Post-threadjmp/ifconvert/bitopt narrow_ext32_uses:
# verify across amd64_sysv, amd64_win, arm64, arm64_apple (text + --obj) and rv64 (text)
# under -K that redundant extuw/extsw on Kw operands and narrow jumps (jnz/jtbl/retw/...)
# are stripped (0 setcc on amd64*, 0 cset on arm64* for short-circuit jnz & sel0; 0 register
# extsw on arith/retw/jtbl/chain; 0 sext.w on rv64), while general safety controls
# (sub-32-bit extub/extsb/extuh/extsh) and negative controls (Kl-used extuw/extsw,
# shared cmp+Kl store, Kl-source jtbl) are preserved without regression, plus host native
# execution (both text assembly and --obj).
NE32="$DIR/narrow_ext32.ssa"
for t in amd64_sysv amd64_win arm64 arm64_apple rv64; do
  "$QBE" -K -t "$t" -o "$TMP/ne32_$t.s" "$NE32"
  if [ "$t" != rv64 ]; then
    "$QBE" -K -t "$t" --obj -o "$TMP/ne32_$t.o" "$NE32"
  fi
  python3 - "$TMP/ne32_$t.s" "$t" <<'PY'
import re, sys
path, targ = sys.argv[1], sys.argv[2]
txt = open(path).read()
fns = {}
for m in re.finditer(r'^_?(ne32_(?:pos|neg)_[a-z0-9_]+):\n(.*?)^/\* end function (\S+) \*/$', txt, re.M | re.S):
    if m[1] == m[3]:
        fns[m[1]] = m[2]

def count(fn_name, pat):
    body = fns.get(fn_name)
    if body is None:
        sys.stderr.write(f"FAIL: narrow_ext32 ({targ}) missing {fn_name}\n")
        sys.exit(1)
    return len(re.findall(pat, body, re.M))

if targ.startswith("amd64"):
    checks = [
        ("ne32_pos_shortcircuit_jnz", r'^\tset[a-z]+\b', 0),
        ("ne32_pos_sel0",             r'^\tset[a-z]+\b', 0),
        ("ne32_pos_extsw_arith_retw", r'^\tmovslq\s+%',  0),
        ("ne32_pos_extsw_jtbl",       r'^\tmovslq\s+%',  0),
        ("ne32_pos_chain",            r'^\tmovslq\s+%',  0),
        ("ne32_neg_kl_extsw_kept",    r'^\tmovslq\s+%',  1),
        ("ne32_neg_kl_jtbl",          r'^\tmovq\b',      0),
        ("ne32_neg_kl_jtbl",          r'^\tmovl\s+%\w+,\s+%r10d\b', 1),
    ]
elif targ.startswith("arm64"):
    checks = [
        ("ne32_pos_shortcircuit_jnz", r'^\tcset\b',      0),
        ("ne32_pos_sel0",             r'^\tcset\b',      0),
        ("ne32_pos_extsw_arith_retw", r'^\tsxtw\b',      0),
        ("ne32_pos_extsw_jtbl",       r'^\tsxtw\b',      0),
        ("ne32_pos_chain",            r'^\tsxtw\b',      0),
        ("ne32_neg_kl_extsw_kept",    r'^\tsxtw\b',      1),
        ("ne32_neg_cmp_shared_kl",    r'^\tcset\b',      1),
        ("ne32_neg_cmp_shared_kl",    r'^\tmov\tw\d+,\s*w\d+\b', 0),
    ]
else:
    # rv64
    checks = [
        ("ne32_pos_extsw_arith_retw", r'^\tsext\.w\b',   0),
        ("ne32_pos_extsw_jtbl",       r'^\tsext\.w\b',   0),
        ("ne32_pos_chain",            r'^\tsext\.w\b',   0),
    ]
    if count("ne32_neg_kl_extsw_kept", r'^\tsext\.w\b') < 1:
        sys.stderr.write(f"FAIL: narrow_ext32 ({targ}) ne32_neg_kl_extsw_kept missing sext.w\n")
        sys.exit(1)

for fn_name, pat, want in checks:
    got = count(fn_name, pat)
    if got != want:
        sys.stderr.write(f"FAIL: narrow_ext32 ({targ}) {fn_name} /{pat}/ = {got}, want {want}\n{fns.get(fn_name, '')}\n")
        sys.exit(1)
PY
done
cat > "$TMP/ne32_main.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>

extern int32_t ne32_pos_shortcircuit_jnz(int32_t a, int32_t b, int32_t *out);
extern int32_t ne32_pos_sel0(int32_t a, int32_t b, int32_t x, int32_t y);
extern int32_t ne32_pos_extsw_arith_retw(int32_t x);
extern int32_t ne32_pos_extsw_jtbl(int32_t idx);
extern int32_t ne32_pos_chain(int32_t x);
extern int32_t ne32_pos_kl_dirty(uint64_t raw, int32_t *out);
extern int32_t ne32_neg_extub_jnz(int32_t x, int32_t *out);
extern int32_t ne32_neg_extsb_cmp(int32_t x);
extern int32_t ne32_neg_extuh_jnz(int32_t x, int32_t *out);
extern int32_t ne32_neg_extsh_cmp(int32_t x);
extern uint64_t ne32_neg_kl_extuw_kept(uint64_t raw, int32_t *out);
extern int64_t ne32_neg_kl_extsw_kept(uint64_t raw, int32_t *out);
extern int32_t ne32_neg_cmp_shared_kl(int32_t a, int32_t b, int32_t *out, int64_t *out2);
extern int32_t ne32_neg_kl_jtbl(uint64_t raw);
extern int32_t ne32_neg_chain_live_kl(int32_t c1, int32_t c2, uint64_t raw, int64_t *out);
extern uint64_t ne32_neg_bitopt_fuse_rotate_obj(uint64_t a);

int main(void) {
	int32_t out = -1;
	int64_t out2 = -1;

	/* Pos 1: short-circuit && */
	if (ne32_pos_shortcircuit_jnz(0, 42, &out) != 22 || out != 0) {
		fprintf(stderr, "ne32_pos_shortcircuit_jnz(0, 42) failed\n"); return 1;
	}
	if (ne32_pos_shortcircuit_jnz(1, 41, &out) != 22 || out != 0) {
		fprintf(stderr, "ne32_pos_shortcircuit_jnz(1, 41) failed\n"); return 1;
	}
	if (ne32_pos_shortcircuit_jnz(1, 42, &out) != 11 || out != 1) {
		fprintf(stderr, "ne32_pos_shortcircuit_jnz(1, 42) failed\n"); return 1;
	}

	/* Pos 2: threadjmp + ifconvert Osel0 fusion */
	if (ne32_pos_sel0(0, 10, 111, 222) != 222 ||
	    ne32_pos_sel0(1, 10, 111, 222) != 111 ||
	    ne32_pos_sel0(1, 42, 111, 222) != 222 ||
	    ne32_pos_sel0(1, -1, 111, 222) != 111) {
		fprintf(stderr, "ne32_pos_sel0 failed\n"); return 1;
	}

	/* Pos 3: extsw -> Kw arith + retw and jtbl */
	if (ne32_pos_extsw_arith_retw(-1) != 6 ||
	    ne32_pos_extsw_arith_retw((int32_t)0x80000000u) != (int32_t)0x80000007u ||
	    ne32_pos_extsw_arith_retw(0x7fffffff) != (int32_t)0x80000006u) {
		fprintf(stderr, "ne32_pos_extsw_arith_retw failed\n"); return 1;
	}
	if (ne32_pos_extsw_jtbl(0) != 100 || ne32_pos_extsw_jtbl(1) != 101 ||
	    ne32_pos_extsw_jtbl(2) != 102 || ne32_pos_extsw_jtbl(3) != 999 ||
	    ne32_pos_extsw_jtbl(-1) != 999 || ne32_pos_extsw_jtbl((int32_t)0x80000000u) != 999) {
		fprintf(stderr, "ne32_pos_extsw_jtbl failed\n"); return 1;
	}

	/* Pos 4: chained extsw -> extuw */
	if (ne32_pos_chain(-1) != 8 || ne32_pos_chain(0) != 9 ||
	    ne32_pos_chain((int32_t)0x80000000u) != (int32_t)0x80000009u) {
		fprintf(stderr, "ne32_pos_chain failed\n"); return 1;
	}

	/* Pos 5: Kl source with dirty upper 32 bits -> extuw -> jnz/retw */
	if (ne32_pos_kl_dirty(0x1234567800000000ULL, &out) != 0 || out != 0) {
		fprintf(stderr, "ne32_pos_kl_dirty(dirty zero) failed\n"); return 1;
	}
	if (ne32_pos_kl_dirty(0x123456780000002aULL, &out) != 42 || out != 1) {
		fprintf(stderr, "ne32_pos_kl_dirty(dirty 42) failed\n"); return 1;
	}

	/* General safety regression: sub-32-bit extensions must NEVER be stripped */
	if (ne32_neg_extub_jnz(0x100, &out) != 0 || out != 0 ||
	    ne32_neg_extub_jnz(0x101, &out) != 1 || out != 1 ||
	    ne32_neg_extub_jnz((int32_t)0x80000000u, &out) != 0 || out != 0) {
		fprintf(stderr, "ne32_neg_extub_jnz failed\n"); return 1;
	}
	if (ne32_neg_extsb_cmp(0x80) != 1 || ne32_neg_extsb_cmp(0x7f) != 0 ||
	    ne32_neg_extsb_cmp(0x100) != 0 || ne32_neg_extsb_cmp(-1) != 1) {
		fprintf(stderr, "ne32_neg_extsb_cmp failed\n"); return 1;
	}
	if (ne32_neg_extuh_jnz(0x10000, &out) != 0 || out != 0 ||
	    ne32_neg_extuh_jnz(0x10001, &out) != 1 || out != 1 ||
	    ne32_neg_extuh_jnz((int32_t)0x80000000u, &out) != 0 || out != 0) {
		fprintf(stderr, "ne32_neg_extuh_jnz failed\n"); return 1;
	}
	if (ne32_neg_extsh_cmp(0x8000) != 1 || ne32_neg_extsh_cmp(0x7fff) != 0 ||
	    ne32_neg_extsh_cmp(0x10000) != 0 || ne32_neg_extsh_cmp(-1) != 1) {
		fprintf(stderr, "ne32_neg_extsh_cmp failed\n"); return 1;
	}

	/* Neg 1: Kl use keeps extuw/extsw with exact upper-32-bit zero/sign extension */
	if (ne32_neg_kl_extuw_kept(0xdeadbeef80000001ULL, &out) != 0x0000000080000001ULL || out != 1) {
		fprintf(stderr, "ne32_neg_kl_extuw_kept(dirty non-zero) failed\n"); return 1;
	}
	if (ne32_neg_kl_extuw_kept(0xdeadbeef00000000ULL, &out) != 0ULL || out != 0) {
		fprintf(stderr, "ne32_neg_kl_extuw_kept(dirty zero) failed\n"); return 1;
	}
	if (ne32_neg_kl_extsw_kept(0x0000000080000001ULL, &out) != (int64_t)0xffffffff80000001ULL || out != 1) {
		fprintf(stderr, "ne32_neg_kl_extsw_kept(neg32) failed\n"); return 1;
	}
	if (ne32_neg_kl_extsw_kept(0xdeadbeef7fffffffULL, &out) != 0x000000007fffffffLL || out != 1) {
		fprintf(stderr, "ne32_neg_kl_extsw_kept(pos32 dirty) failed\n"); return 1;
	}
	if (ne32_neg_kl_extsw_kept(0xdeadbeef00000000ULL, &out) != 0LL || out != 0) {
		fprintf(stderr, "ne32_neg_kl_extsw_kept(zero dirty) failed\n"); return 1;
	}

	/* Neg 2: shared cmp + Kl store keeps extuw without arm64 extra-mov regression */
	if (ne32_neg_cmp_shared_kl(0, 10, &out, &out2) != 22 || out != 0 || out2 != 77) {
		fprintf(stderr, "ne32_neg_cmp_shared_kl(0, 10) failed\n"); return 1;
	}
	if (ne32_neg_cmp_shared_kl(1, 10, &out, &out2) != 11 || out != 1 || out2 != 1) {
		fprintf(stderr, "ne32_neg_cmp_shared_kl(1, 10) failed\n"); return 1;
	}
	if (ne32_neg_cmp_shared_kl(1, 50, &out, &out2) != 22 || out != 0 || out2 != 0) {
		fprintf(stderr, "ne32_neg_cmp_shared_kl(1, 50) failed\n"); return 1;
	}

	/* Neg 3: Kl-source extuw -> jtbl handles dirty upper 32 bits */
	if (ne32_neg_kl_jtbl(0xdeadbeef00000000ULL) != 100 ||
	    ne32_neg_kl_jtbl(0xdeadbeef00000001ULL) != 101 ||
	    ne32_neg_kl_jtbl(0xdeadbeef00000002ULL) != 999 ||
	    ne32_neg_kl_jtbl(0x00000001ffffffffULL) != 999) {
		fprintf(stderr, "ne32_neg_kl_jtbl failed\n"); return 1;
	}

	/* Neg 4 (P0): 3-level ext32 chain where %e0 has a live Kl use */
	out2 = 0;
	if (ne32_neg_chain_live_kl(1, 1, 0x0000000080000029ULL, &out2) != 1 ||
	    out2 != (int64_t)0xffffffff80000029ULL) {
		fprintf(stderr, "ne32_neg_chain_live_kl(1,1,neg32) failed (out2=%#llx)\n", (unsigned long long)out2); return 1;
	}
	out2 = 0;
	if (ne32_neg_chain_live_kl(1, 1, 0xdeadbeef00000000ULL, &out2) != 0 ||
	    out2 != 0LL) {
		fprintf(stderr, "ne32_neg_chain_live_kl(1,1,zero) failed (out2=%#llx)\n", (unsigned long long)out2); return 1;
	}

	/* Neg 5 (P1): bitopt + fuse_rotate in --obj mode without ext32 */
	{
		const uint64_t inputs[4] = {
			0x123456789abcdef0ULL, 0x8000000000000001ULL,
			0xffffffffffffffffULL, 0x0000000000000080ULL
		};
		for (int i = 0; i < 4; i++) {
			uint64_t a = inputs[i];
			uint64_t x = a >> 7;
			uint64_t r = x | (a << 57);
			uint64_t want = r ^ (x + 1ULL);
			uint64_t got = ne32_neg_bitopt_fuse_rotate_obj(a);
			if (got != want) {
				fprintf(stderr, "ne32_neg_bitopt_fuse_rotate_obj(%#llx)=%#llx want %#llx\n",
					(unsigned long long)a, (unsigned long long)got, (unsigned long long)want);
				return 1;
			}
		}
	}
	return 0;
}
EOF
"$QBE" -K -o "$TMP/ne32_host.s" "$NE32"
"$CC_BIN" -O2 "$TMP/ne32_main.c" -c -o "$TMP/ne32_main.o"
"$CC_BIN" -O2 "$TMP/ne32_main.o" "$TMP/ne32_host.s" -o "$TMP/ne32_run"
"$TMP/ne32_run"
"$QBE" -K --obj -o "$TMP/ne32_host.o" "$NE32"
"$CC_BIN" -O2 "$TMP/ne32_main.o" "$TMP/ne32_host.o" -o "$TMP/ne32_run_obj"
"$TMP/ne32_run_obj"
"$QBE" --obj -o "$TMP/ne32_host_fast.o" "$NE32"
"$CC_BIN" -O2 "$TMP/ne32_main.o" "$TMP/ne32_host_fast.o" -o "$TMP/ne32_run_obj_fast"
"$TMP/ne32_run_obj_fast"
echo "[PASS] narrow_ext32: amd64_sysv/amd64_win/arm64/arm64_apple/rv64 (-K, text + --obj + fast --obj) + sel0/chain/kl_dirty + shared-Kl, Kl-jtbl, 3-level-chain & bitopt-rotate negative controls + host run"

# Post-rega physical-register copy propagation, exact-liveness dead-copy removal,
# and backward def-copy coalescing (post_rega_copy_opt):
# verify across amd64_sysv, amd64_win, arm64, arm64_apple (text + --obj) and
# rv64 (text, no-op) under -K, with tight reg-reg mov assertions and native
# host execution (both text assembly and --obj) covering all 4 positive and
# 6 negative controls.
PRC="$DIR/post_rega_copy.ssa"
for t in amd64_sysv amd64_win arm64 arm64_apple rv64; do
  "$QBE" -K -t "$t" -o "$TMP/prc_$t.s" "$PRC"
  if [ "$t" != rv64 ]; then
    "$QBE" -K -t "$t" --obj -o "$TMP/prc_$t.o" "$PRC"
  fi
  if [ "$t" != rv64 ]; then
    python3 - "$TMP/prc_$t.s" "$t" <<'PY'
import re, sys
path, targ = sys.argv[1], sys.argv[2]
txt = open(path).read()
fns = {}
for m in re.finditer(r'^_?(prc_(?:pos|neg)_[a-z0-9_]+):\n(.*?)^/\* end function (\S+) \*/$', txt, re.M | re.S):
    if m[1] == m[3]:
        fns[m[1]] = m[2]

def count(fn_name, pat):
    body = fns.get(fn_name)
    if body is None:
        sys.stderr.write(f"FAIL: post_rega_copy ({targ}) missing {fn_name}\n")
        sys.exit(1)
    return len(re.findall(pat, body, re.M))

if targ.startswith("amd64"):
    movq_rr = r'^\tmovq\s+%(?!rsp|rbp)[a-z0-9]+,\s*%(?!rsp|rbp)[a-z0-9]+$'
    movl_rr = r'^\tmovl\s+%[a-z0-9]+,\s*%[a-z0-9]+$'
    bwd_cap = 8 if targ == "amd64_sysv" else 10
    checks = [
        ("prc_pos_fwd_dead",   movq_rr, lambda v: v == 1, f"== 1"),
        ("prc_pos_cfg_fwd",    movq_rr, lambda v: v == 1, f"== 1"),
        ("prc_pos_bwd_coal",   movq_rr, lambda v: v <= bwd_cap, f"<= {bwd_cap}"),
        ("prc_neg_kw_zeroext", movl_rr, lambda v: v >= 2, ">= 2"),
        ("prc_neg_kw_moveback", movl_rr, lambda v: v >= 4, ">= 4"),
        ("prc_neg_amd64_osub", r'^\tnegq\b', lambda v: v == 0, "== 0"),
    ]
    if targ == "amd64_sysv":
        checks.append(("prc_neg_bwd_rb", r'^\tmovslq\s+%eax,\s*%rsi\n\tmovq\s+%rsi,\s*%rax$', lambda v: v == 1, "== 1"))
else:
    mov_a64 = r'^\tmov\t[xw]\d+,\s*[xw]\d+$'
    mov_w32 = r'^\tmov\tw\d+,\s*w\d+$'
    checks = [
        ("prc_pos_fwd_dead",   mov_a64, lambda v: v == 1, "== 1"),
        ("prc_pos_cfg_fwd",    mov_a64, lambda v: v == 1, "== 1"),
        ("prc_pos_bwd_coal",   mov_a64, lambda v: v <= 13, "<= 13"),
        ("prc_neg_kw_zeroext", mov_w32, lambda v: v >= 1, ">= 1"),
        ("prc_neg_kw_moveback", mov_w32, lambda v: v >= 4, ">= 4"),
    ]

for fn_name, pat, pred, desc in checks:
    got = count(fn_name, pat)
    if not pred(got):
        sys.stderr.write(f"FAIL: post_rega_copy ({targ}) {fn_name} /{pat}/ = {got}, want {desc}\n{fns.get(fn_name, '')}\n")
        sys.exit(1)
PY
  fi
done
cat > "$TMP/prc_main.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static volatile uint64_t prc_sink = 0;

int64_t prc_id(int64_t x) { return x; }
int32_t prc_idw(int32_t x) { return x + 1; }
int32_t prc_sum2w(int32_t a, int32_t b) { return a * 3 + b * 5; }
int64_t prc_sum2(int64_t a, int64_t b) { return a * 3 + b * 5; }
int64_t prc_sum3(int64_t a, int64_t b, int64_t c) { return a + b * 2 + c * 3; }
void prc_clobber(void) {
	prc_sink = prc_sink * 6364136223846793005ULL + 1442695040888963407ULL;
}

extern int64_t prc_pos_fwd_dead(int64_t a, int64_t b, int64_t *out);
extern int64_t prc_pos_cfg_fwd(int32_t cond, int64_t a, int64_t b, int64_t *out);
extern int64_t prc_pos_bwd_coal(const int64_t *env, int32_t idx);
extern int64_t prc_pos_unified_ret(int32_t sel, int64_t a, int64_t b, int64_t c);
extern int64_t prc_neg_kw_zeroext(uint64_t raw, int64_t *out);
extern int32_t prc_neg_kw_moveback(int32_t p);
extern int64_t prc_neg_amd64_xsel(int32_t c1, int32_t c2, int64_t a, int64_t b, int64_t c);
extern int64_t prc_neg_swap_cycle(int32_t n, int64_t a0, int64_t b0, int64_t c0, int64_t x0, int64_t y0);
extern int64_t prc_neg_loop_backedge(int32_t n, int64_t init, int64_t step, int64_t *out);
extern int64_t prc_neg_call_clobber(int64_t a, int64_t b, int64_t *out);
extern int64_t prc_neg_div_rem_blit(int64_t a, int64_t b, const int64_t *src, int64_t *dst);
extern int64_t prc_neg_amd64_osub(int64_t a, int64_t b, int64_t *out);
extern int64_t prc_neg_bwd_rb(const int64_t *env, int64_t idx, const int64_t *hdr);

int main(void) {
	int64_t out[8];

	/* Pos 1: prc_pos_fwd_dead */
	memset(out, 0, sizeof(out));
	if (prc_pos_fwd_dead(11, 23, out) != prc_sum2(11, 23) + 11 || out[0] != 23 || out[1] != 11) {
		fprintf(stderr, "prc_pos_fwd_dead failed\n"); return 1;
	}

	/* Pos 2: prc_pos_cfg_fwd */
	memset(out, 0, sizeof(out));
	if (prc_pos_cfg_fwd(1, 17, 30, out) != prc_sum2(31, 17) + 17 || out[0] != 31) {
		fprintf(stderr, "prc_pos_cfg_fwd(1) failed\n"); return 1;
	}
	memset(out, 0, sizeof(out));
	if (prc_pos_cfg_fwd(0, 17, 30, out) != prc_sum2(32, 17) + 17 || out[0] != 32) {
		fprintf(stderr, "prc_pos_cfg_fwd(0) failed\n"); return 1;
	}

	/* Pos 3: prc_pos_bwd_coal */
	struct { int64_t len; uint8_t bytes[16]; } qobj = { 8, {10, 20, 30, 40, 50, 60, 70, 80} };
	int64_t aobj[8];
	memset(aobj, 0, sizeof(aobj));
	aobj[4] = (int64_t)(uintptr_t)&qobj;
	int64_t env[8] = {0, (int64_t)(uintptr_t)aobj, 100, 200, 300, 400, 500, 600};
	int64_t a = env[1], b = env[2], c = env[3], d = env[4], e = env[5], f = env[6], g = env[7];
	int64_t want_bwd = prc_sum3(a, b, c + 40) + prc_sum3(d, e, f) + prc_sum3(g, a, b) + d + e + f + g;
	if (prc_pos_bwd_coal(env, 3) != want_bwd) {
		fprintf(stderr, "prc_pos_bwd_coal failed\n"); return 1;
	}

	/* Pos 4: prc_pos_unified_ret */
	if (prc_pos_unified_ret(0, 10, 20, 30) != 30 ||
	    prc_pos_unified_ret(1, 10, 20, 30) != -10 ||
	    prc_pos_unified_ret(2, 10, 20, 30) != (0xA ^ 30)) {
		fprintf(stderr, "prc_pos_unified_ret failed\n"); return 1;
	}

	/* Neg 1: prc_neg_kw_zeroext (dirty upper 32 bits) */
	memset(out, 0, sizeof(out));
	if (prc_neg_kw_zeroext(0xdeadbeef0000002aULL, out) != 84 ||
	    (uint64_t)out[0] != 0xdeadbeef0000002aULL || out[1] != 42) {
		fprintf(stderr, "prc_neg_kw_zeroext(42) failed\n"); return 1;
	}
	memset(out, 0, sizeof(out));
	if (prc_neg_kw_zeroext(0xffffffff00000000ULL, out) != 0 ||
	    (uint64_t)out[0] != 0xffffffff00000000ULL || out[1] != 0) {
		fprintf(stderr, "prc_neg_kw_zeroext(0) failed\n"); return 1;
	}
	if (prc_neg_kw_moveback(7) != prc_sum2w(7, 8)) {
		fprintf(stderr, "prc_neg_kw_moveback failed\n"); return 1;
	}

	/* Neg 2: prc_neg_amd64_xsel (all 4 branch combinations) */
	for (int c1 = 0; c1 < 2; c1++) {
		for (int c2 = 0; c2 < 2; c2++) {
			int64_t x = c1 ? 1000 : 2000;
			int64_t y = c2 ? x : 3000;
			int64_t got = prc_neg_amd64_xsel(c1, c2, 1000, 2000, 3000);
			if (got != x + y) {
				fprintf(stderr, "prc_neg_amd64_xsel(%d,%d)=%lld want %lld\n",
					c1, c2, (long long)got, (long long)(x + y));
				return 1;
			}
		}
	}

	/* Neg 3: prc_neg_swap_cycle (2-reg & 3-reg rotations) */
	for (int n = 0; n <= 7; n++) {
		int64_t sa = 1, sb = 2, sc = 3, sx = 10, sy = 20;
		for (int i = 0; i < n; i++) {
			int64_t na = sb, nb = sc, nc = sa;
			int64_t nx = sy, ny = sx;
			sa = na; sb = nb; sc = nc; sx = nx; sy = ny;
		}
		int64_t want = sa * 3 + sb * 5 + sc * 7 + sx * 11 + sy * 13;
		int64_t got = prc_neg_swap_cycle(n, 1, 2, 3, 10, 20);
		if (got != want) {
			fprintf(stderr, "prc_neg_swap_cycle(%d)=%lld want %lld\n",
				n, (long long)got, (long long)want);
			return 1;
		}
	}

	/* Neg 4: prc_neg_loop_backedge */
	memset(out, 0, sizeof(out));
	if (prc_neg_loop_backedge(4, 10, 5, out) != (10 + 15 + 20 + 25) ||
	    out[0] != 10 || out[1] != 15 || out[2] != 20 || out[3] != 25) {
		fprintf(stderr, "prc_neg_loop_backedge failed\n"); return 1;
	}

	/* Neg 5: prc_neg_call_clobber */
	memset(out, 0, sizeof(out));
	if (prc_neg_call_clobber(13, 29, out) != (42 + 13 + 29) ||
	    out[0] != 42 || out[1] != 13 || out[2] != 29) {
		fprintf(stderr, "prc_neg_call_clobber failed\n"); return 1;
	}

	/* Neg 6: prc_neg_div_rem_blit */
	int64_t src[8] = {101, 202, 303, 404, 505, 606, 707, 808};
	int64_t dst[8];
	memset(dst, 0, sizeof(dst));
	int64_t da = -100, db = 7;
	int64_t want_dr = (da / db) + (da % db) +
		(int64_t)((uint64_t)da / (uint64_t)db) +
		(int64_t)((uint64_t)da % (uint64_t)db) +
		src[0] + src[7];
	int64_t got_dr = prc_neg_div_rem_blit(da, db, src, dst);
	if (got_dr != want_dr || memcmp(src, dst, sizeof(src)) != 0) {
		fprintf(stderr, "prc_neg_div_rem_blit failed: got %lld want %lld\n",
			(long long)got_dr, (long long)want_dr);
		return 1;
	}

	/* Neg 7: prc_neg_amd64_osub */
	memset(out, 0, sizeof(out));
	if (prc_neg_amd64_osub(17, 100, out) != ((100 - 17) + 17) || out[0] != 83) {
		fprintf(stderr, "prc_neg_amd64_osub failed\n"); return 1;
	}

	/* Neg 8: prc_neg_bwd_rb (fast & slow paths) */
	int32_t rb_arr[4] = {10, -25, 30, -40};
	int64_t rb_env[8] = {(int64_t)(uintptr_t)rb_arr, 1, 2, 3, 4, 5, 6, 7};
	int64_t rb_hdr_fast[2] = {3, 10};
	int64_t rb_hdr_slow[2] = {10, 3};
	int64_t tail_sum = 1 + 2 + 3 + 4 + 5 + 6 + 7;
	int64_t want_fast = prc_sum3((int64_t)(uintptr_t)rb_hdr_fast, 3, -25) + tail_sum;
	int64_t want_slow = prc_sum3((int64_t)(uintptr_t)rb_hdr_slow, -25, 1) + (tail_sum - 1);
	if (prc_neg_bwd_rb(rb_env, 1, rb_hdr_fast) != want_fast ||
	    prc_neg_bwd_rb(rb_env, 1, rb_hdr_slow) != want_slow) {
		fprintf(stderr, "prc_neg_bwd_rb failed\n"); return 1;
	}
	return 0;
}
EOF
"$QBE" -K -o "$TMP/prc_host.s" "$PRC"
"$CC_BIN" -O2 "$TMP/prc_main.c" -c -o "$TMP/prc_main.o"
"$CC_BIN" -O2 "$TMP/prc_main.o" "$TMP/prc_host.s" -o "$TMP/prc_run"
"$TMP/prc_run"
"$QBE" -K --obj -o "$TMP/prc_host.o" "$PRC"
"$CC_BIN" -O2 "$TMP/prc_main.o" "$TMP/prc_host.o" -o "$TMP/prc_run_obj"
"$TMP/prc_run_obj"
echo "[PASS] post_rega_copy: amd64_sysv/amd64_win/arm64/arm64_apple/rv64 (-K, text + --obj) + fwd/cfg/bwd/unified-ret + 8 negative controls + host run"

# E183: Compile-speed bit-identical invariants (chunk pool + oversized chunk,
# rega scratch reuse, gcm elimsunk cascade, amd64 rematindex/foldoperandloads
# hit & fast-skip, color_spill_slots nwords > 1, --obj-batch util_reset).
CSI="$DIR/compile_speed_invariants.ssa"
for t in amd64_sysv amd64_win arm64 arm64_apple arm64_win rv64; do
  "$QBE" -t "$t" -o "$TMP/csi_$t.s" "$CSI"
  "$QBE" -K -t "$t" -o "$TMP/csi_${t}_k.s" "$CSI"
  cmp "$TMP/csi_$t.s" "$TMP/csi_${t}_k.s"
  if [ "$t" != rv64 ]; then
    "$QBE" -t "$t" --obj -o "$TMP/csi_$t.o" "$CSI"
    "$QBE" -K -t "$t" --obj -o "$TMP/csi_${t}_k.o" "$CSI"
    cmp "$TMP/csi_$t.o" "$TMP/csi_${t}_k.o"
  fi
done
# Verify --obj-batch resets chunk pool cleanly and emits byte-identical .o
"$QBE" -K -t amd64_sysv --obj-batch "$CSI" "$TMP/csi_b1.o" "$CSI" "$TMP/csi_b2.o"
cmp "$TMP/csi_amd64_sysv.o" "$TMP/csi_b1.o"
cmp "$TMP/csi_amd64_sysv.o" "$TMP/csi_b2.o"
# Structural assertions on amd64_sysv assembly
awk '/^e183_rematindex_hit:/,/\/\* end function/' "$TMP/csi_amd64_sysv.s" > "$TMP/csi_remat.s"
grep -q ', 8)' "$TMP/csi_remat.s" || { cat "$TMP/csi_remat.s" >&2; echo "FAIL: E183 rematindex did not emit scaled SIB" >&2; exit 1; }
if grep -q 'shlq' "$TMP/csi_remat.s"; then
  cat "$TMP/csi_remat.s" >&2
  echo "FAIL: E183 rematindex did not eliminate dead shlq" >&2
  exit 1
fi
awk '/^e183_foldload_hit:/,/\/\* end function/' "$TMP/csi_amd64_sysv.s" > "$TMP/csi_fold.s"
grep -q 'cmpq (' "$TMP/csi_fold.s" || { cat "$TMP/csi_fold.s" >&2; echo "FAIL: E183 foldoperandloads missed cmpq" >&2; exit 1; }
grep -q 'subsd (' "$TMP/csi_fold.s" || { cat "$TMP/csi_fold.s" >&2; echo "FAIL: E183 foldoperandloads missed subsd" >&2; exit 1; }
grep -q 'divsd (' "$TMP/csi_fold.s" || { cat "$TMP/csi_fold.s" >&2; echo "FAIL: E183 foldoperandloads missed divsd" >&2; exit 1; }
"$QBE" -d G -t amd64_sysv -o /dev/null "$CSI" 2> "$TMP/csi_gcm.ir"
awk '/Function e183_gcm_elimsunk/{f=1;next} /Function /{f=0} f' "$TMP/csi_gcm.ir" | awk '/After GCM:/{g=1;next} g' > "$TMP/csi_gcm_fn.ir"
if grep -qE '%dead1|%dead2|%addr =l|%snk\.2|%snk\.3|%snk\.4' "$TMP/csi_gcm_fn.ir"; then
  cat "$TMP/csi_gcm_fn.ir" >&2
  echo "FAIL: E183 gcm elimsunk left dead cascading defs in IR" >&2
  exit 1
fi
cat > "$TMP/csi_main.c" << 'EOF'
#include <stdint.h>
#include <stdio.h>

int64_t e183_helper(int64_t a, int64_t b) { return a * 3 + b; }

extern int64_t e183_oversize_alloc(int64_t x, int32_t c);
extern int64_t e183_reuse_check(int64_t a, int64_t b, int32_t n);
extern int64_t e183_gcm_elimsunk(int64_t x, int64_t y, const int64_t *p, int32_t c);
extern int64_t e183_rematindex_hit(const int64_t *b1, const int64_t *b2, int64_t idx, int32_t c);
extern int64_t e183_rematindex_skip(const int64_t *b, int64_t off);
extern double  e183_foldload_hit(const int64_t *pi, const double *pd, int64_t x, double y);
extern int64_t e183_foldload_skip(int64_t x, int64_t y);
extern int64_t e183_spill_nwords2(const int64_t *arr, int64_t seed, int32_t branch);

int main(void) {
	if (e183_oversize_alloc(100, 0) != 100 + 279 + 10) { fprintf(stderr, "oversize_alloc(0) fail\n"); return 1; }
	if (e183_oversize_alloc(100, 5) != 100 + 279 + 20) { fprintf(stderr, "oversize_alloc(5) fail\n"); return 1; }

	int64_t acc = 7;
	for (int i = 0; i < 4; i++) acc = e183_helper(acc, 5) + 3;
	if (e183_reuse_check(7, 5, 4) != acc || e183_reuse_check(7, 5, 0) != 7) {
		fprintf(stderr, "reuse_check fail\n"); return 1;
	}

	int64_t arr1[16], arr2[16];
	for (int i = 0; i < 16; i++) { arr1[i] = 1000 + i * 17; arr2[i] = 2000 + i * 23; }
	if (e183_gcm_elimsunk(2, 3, arr1, 1) != arr1[6] || e183_gcm_elimsunk(2, 3, arr1, 0) != arr1[6] + 5) {
		fprintf(stderr, "gcm_elimsunk fail\n"); return 1;
	}
	if (e183_rematindex_hit(arr1, arr2, 5, 1) != arr1[5] || e183_rematindex_hit(arr1, arr2, 5, 0) != arr2[5]) {
		fprintf(stderr, "rematindex_hit fail\n"); return 1;
	}
	if (e183_rematindex_skip(arr1, 24) != arr1[3]) {
		fprintf(stderr, "rematindex_skip fail\n"); return 1;
	}

	int64_t cmpv = 50;
	double dv = 4.0;
	if (e183_foldload_hit(&cmpv, &dv, 10, 20.0) != 16.0 || e183_foldload_hit(&cmpv, &dv, 60, 20.0) != 5.0) {
		fprintf(stderr, "foldload_hit fail\n"); return 1;
	}
	if (e183_foldload_skip(40, 50) != 1 || e183_foldload_skip(60, 50) != 0) {
		fprintf(stderr, "foldload_skip fail\n"); return 1;
	}

	int64_t big[72];
	for (int i = 0; i < 72; i++) big[i] = 10000 + i * 37;
	for (int br = 0; br <= 1; br++) {
		int64_t seed = 19;
		int64_t c1 = e183_helper(seed, 7);
		int64_t p1 = e183_helper(c1, br ? 11 : 13);
		for (int i = 0; i < 12; i++) p1 += big[br ? i : (i + 12)];
		for (int i = 0; i < 72; i++) p1 += big[i];
		int64_t p2 = e183_helper(p1, 17);
		for (int i = 0; i < 32; i++) p2 += big[i];
		int64_t got = e183_spill_nwords2(big, seed, br);
		if (got != p2) {
			fprintf(stderr, "spill_nwords2(%d) got=%lld want=%lld\n", br, (long long)got, (long long)p2);
			return 1;
		}
	}
	return 0;
}
EOF
"$QBE" -K -o "$TMP/csi_host.s" "$CSI"
"$CC_BIN" -O2 "$TMP/csi_main.c" -c -o "$TMP/csi_main.o"
"$CC_BIN" -O2 "$TMP/csi_main.o" "$TMP/csi_host.s" -o "$TMP/csi_run"
"$TMP/csi_run"
"$QBE" -K --obj -o "$TMP/csi_host.o" "$CSI"
"$CC_BIN" -O2 "$TMP/csi_main.o" "$TMP/csi_host.o" -o "$TMP/csi_run_obj"
"$TMP/csi_run_obj"
echo "[PASS] compile_speed_invariants: 6 targets (-K, text + --obj + --obj-batch) + rematindex/foldload/elimsunk/nwords2 + host run"

# E184 SSA / object-emitter / liveness speed invariants (ssa_obj_live_speed):
# verify across all 6 targets (-K, text + --obj for 5 obj targets) plus host native execution:
#   - ssa.c: same-block use-before-def (u->u.ins < v->def), self-ref (u->u.ins == v->def),
#     cross-block non-dominating single-def, valid self-loop phi edge, mixed promote() multi-def + single-def
#   - negative control: non-dominating phi edge rejected by ssacheck
#   - arm64 me_compute_gpr_out: nested loops/back-edges reverse-RPO fixpoint
#   - live.c: >64 live temps (bnt >= 2) contiguous BSet pool across blocks
E184="$DIR/ssa_obj_live_speed.ssa"
for t in amd64_sysv amd64_apple amd64_win arm64 arm64_apple arm64_win; do
  "$QBE" -K -t "$t" -o "$TMP/e184_$t.s" "$E184"
  if [ "$t" != amd64_apple ]; then
    "$QBE" -K -t "$t" --obj -o "$TMP/e184_$t.o" "$E184"
  fi
done
# Negative control: non-dominating phi edge must be rejected by ssacheck
cat > "$TMP/e184_bad_phi.ssa" <<'EOF'
export function w $e184_bad_phi(w %cond, w %a) {
@start
	jnz %cond, @left, @right
@left
	%x =w add %a, 5
	jmp @join
@right
	jmp @join
@join
	%r =w phi @left %x, @right %x
	ret %r
}
EOF
set +e
BAD_PHI_OUT=$("$QBE" -K -t amd64_sysv -o /dev/null "$TMP/e184_bad_phi.ssa" 2>&1)
BAD_PHI_RC=$?
set -e
if [ "$BAD_PHI_RC" -eq 0 ] || ! printf '%s' "$BAD_PHI_OUT" | grep -q 'used undefined'; then
  echo "FAIL: e184 non-dominating phi edge was not rejected (rc=$BAD_PHI_RC): $BAD_PHI_OUT" >&2
  exit 1
fi
# Verify valid self-loop phi skips redundant renaming (no %next.1 or %i1.1 in -d N)
"$QBE" -d N -t amd64_sysv -o /dev/null "$E184" 2> "$TMP/e184_ssa.ir"
awk '/Function e184_ssa_selfloop_phi/{f=1;next} /Function /{f=0} f' "$TMP/e184_ssa.ir" | awk '/After SSA construction:/{g=1;next} g' > "$TMP/e184_selfloop.ir"
if grep -qE '%(next|i1)\.[0-9]+' "$TMP/e184_selfloop.ir"; then
  cat "$TMP/e184_selfloop.ir" >&2
  echo "FAIL: e184 valid self-loop phi triggered unnecessary SSA renaming" >&2
  exit 1
fi
cat > "$TMP/e184_main.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>

int64_t e184_helper(int64_t a, int64_t b) { return a * 3 + b; }

extern int32_t e184_ssa_sameblk_ubd(int32_t n);
extern int32_t e184_ssa_self_ref(int32_t flag);
extern int32_t e184_ssa_crossblk_nondom(int32_t cond, int32_t v);
extern int32_t e184_ssa_selfloop_phi(int32_t n, int32_t init);
extern int32_t e184_ssa_mixed_promote(int32_t n, int32_t base);
extern int64_t e184_arm64_rpo_liveness(int64_t outer_n, int64_t inner_n, int64_t a, int64_t b, int64_t c);
extern int64_t e184_live_pool_gt64(const int64_t *arr, int32_t cond);

static int64_t ref_rpo_liveness(int64_t outer_n, int64_t inner_n, int64_t a, int64_t b, int64_t c) {
	int64_t acc = 0;
	for (int64_t oi = 0; oi < outer_n; oi++) {
		int64_t sub = acc;
		for (int64_t ii = 0; ii < inner_n; ii++) {
			if ((ii & 1) == 0)
				sub = sub + a + oi;
			else
				sub = e184_helper(sub, b) ^ c;
		}
		acc = sub + c;
	}
	return acc;
}

int main(void) {
	/* (a) same-block use-before-def: i=0 skips, i=1..3 add 7,8,9 -> 24 */
	if (e184_ssa_sameblk_ubd(4) != 24 || e184_ssa_sameblk_ubd(1) != 0) {
		fprintf(stderr, "e184_ssa_sameblk_ubd mismatch: got %d, %d\n",
			e184_ssa_sameblk_ubd(4), e184_ssa_sameblk_ubd(1));
		return 1;
	}
	/* (b) self-reference in loop */
	if (e184_ssa_self_ref(3) != 42 || e184_ssa_self_ref(1) != 42) {
		fprintf(stderr, "e184_ssa_self_ref mismatch\n");
		return 1;
	}
	/* (c) cross-block non-dominating single-def */
	if (e184_ssa_crossblk_nondom(1, 23) != 123 || e184_ssa_crossblk_nondom(0, 23) != 99) {
		fprintf(stderr, "e184_ssa_crossblk_nondom mismatch\n");
		return 1;
	}
	/* (d) valid self-loop phi */
	if (e184_ssa_selfloop_phi(5, 10) != 20 || e184_ssa_selfloop_phi(1, 10) != 10) {
		fprintf(stderr, "e184_ssa_selfloop_phi mismatch\n");
		return 1;
	}
	/* (e) mixed promote() multi-def + single-def */
	int32_t base = 10;
	int32_t cur = base + 1;
	for (int32_t i = 0; i < 6; i++)
		cur += (i & 1) ? (base + 5) : ((base + 2) + (base + 3));
	int32_t want_mix = cur + (base + 1);
	if (e184_ssa_mixed_promote(6, base) != want_mix || e184_ssa_mixed_promote(0, base) != 2 * (base + 1)) {
		fprintf(stderr, "e184_ssa_mixed_promote mismatch\n");
		return 1;
	}
	/* (f) arm64 reverse-RPO nested loop liveness */
	int64_t want_rpo = ref_rpo_liveness(4, 5, 13, 7, 0x55);
	int64_t got_rpo = e184_arm64_rpo_liveness(4, 5, 13, 7, 0x55);
	if (got_rpo != want_rpo) {
		fprintf(stderr, "e184_arm64_rpo_liveness got=%lld want=%lld\n",
			(long long)got_rpo, (long long)want_rpo);
		return 1;
	}
	/* (g) >64 live temps contiguous BSet pool */
	int64_t arr[70];
	int64_t sum_all = 0;
	for (int i = 0; i < 70; i++) {
		arr[i] = 1000 + i * 19;
		sum_all += arr[i];
	}
	int64_t sum_right = sum_all - 2 * arr[1];
	if (e184_live_pool_gt64(arr, 1) != sum_all || e184_live_pool_gt64(arr, 0) != sum_right) {
		fprintf(stderr, "e184_live_pool_gt64 mismatch\n");
		return 1;
	}
	return 0;
}
EOF
"$QBE" -K -o "$TMP/e184_host.s" "$E184"
"$CC_BIN" -O2 "$TMP/e184_main.c" -c -o "$TMP/e184_main.o"
"$CC_BIN" -O2 "$TMP/e184_main.o" "$TMP/e184_host.s" -o "$TMP/e184_run"
"$TMP/e184_run"
"$QBE" -K --obj -o "$TMP/e184_host.o" "$E184"
"$CC_BIN" -O2 "$TMP/e184_main.o" "$TMP/e184_host.o" -o "$TMP/e184_run_obj"
"$TMP/e184_run_obj"
echo "[PASS] ssa_obj_live_speed: 6 targets (-K, text + --obj) + ssa boundaries/neg-phi/selfloop + rpo-liveness + live-pool-gt64 + host run"

# Check both emitters, including each commutative order and the call barrier.
for t in arm64 arm64_apple arm64_win; do
    "$QBE" -K -t "$t" -o "$TMP/$t.s" "$DIR/arm64_shift_alu.ssa"
    "$QBE" -K -t "$t" --obj -o "$TMP/$t.o" "$DIR/arm64_shift_alu.ssa"
done
python3 - "$TMP" "$CC_BIN" "$QBE" "$DIR/arm64_shift_alu.ssa" <<'PY'
import platform, re, shutil, struct, subprocess, sys
from pathlib import Path

tmp = Path(sys.argv[1])
shifts = dict(shl='lsl', shr='lsr', sar='asr', ror='ror')
ops = {'add': 'add', 'sub': 'sub', 'and': 'and', 'or': 'orr', 'xor': 'eor'}
cases = {}
for cls in 'wl':
    for shift, mnemonic in shifts.items():
        for op, alu in ops.items():
            for side in ('r' if op == 'sub' else 'rl'):
                name = f'sa_{cls}_{shift}_{op}_{side}'
                cases[name] = None if shift == 'ror' and op in ('add', 'sub') else (alu, mnemonic)
    for guard in ('reverse', 'multi', 'same_add', 'same_or', 'same_xor', 'call', 'zero', 'wide'):
        cases[f'sa_{cls}_{guard}'] = None

def code(path, relocs=None):
    # Concatenate executable sections in emission order. Rebase relocation
    # sites to this stream so even one-section-per-function objects work.
    data = path.read_bytes()
    text = bytearray()
    def read(fmt, p):
        return struct.unpack_from('<'+fmt, data, p)
    if data.startswith(b'\x7fELF'):
        off, = read('Q', 40)
        stride, count = read('HH', 58)
        sections = [read('IIQQQQII', off+i*stride) for i in range(count)]
        bases = {}
        for i, (_, typ, flags, _, p, n, _, _) in enumerate(sections):
            if typ == 1 and flags & 4:
                bases[i] = len(text)
                text.extend(data[p:p+n])
        if relocs is not None:
            for _, typ, _, _, p, n, _, idx in sections:
                if typ == 4 and idx in bases:  # SHT_RELA targeting executable code
                    for pc, info, add in struct.iter_unpack('<QQq', data[p:p+n]):
                        relocs.append((bases[idx]+pc, info & 0xffffffff, info >> 32, add))
    elif data.startswith(b'\xcf\xfa\xed\xfe'):
        p = 32
        for _ in range(read('I', 16)[0]):
            cmd, length = read('II', p)
            if cmd == 0x19:  # LC_SEGMENT_64
                for i in range(read('I', p+64)[0]):
                    sec = p+72+80*i
                    if read('16s', sec)[0].rstrip(b'\0') != b'__text':
                        continue
                    size, pos, _, rp, nr = read('QIIII', sec+40)
                    if relocs is not None:
                        for pc, word in struct.iter_unpack('<II', data[rp:rp+8*nr]):
                            relocs.append((len(text)+pc, word >> 28, word & 0xffffff, 0))
                    text.extend(data[pos:pos+size])
            p += length
    else:
        assert data[:2] == b'\x64\xaa'  # ARM64 COFF
        for i in range(read('H', 2)[0]):
            size, pos, rp, nr, flags = read('III4xH2xI', 36+40*i)
            if flags & 0x20:  # IMAGE_SCN_CNT_CODE, including long section names
                if relocs is not None:
                    for pc, sym, typ in struct.iter_unpack('<IIH', data[rp:rp+10*nr]):
                        relocs.append((len(text)+pc, typ, sym, 0))
                text.extend(data[pos:pos+size])
    return bytes(text)

assembler = None
if shutil.which('aarch64-linux-gnu-as'):
    assembler = ['aarch64-linux-gnu-as']
elif platform.system() == 'Darwin' and shutil.which('as'):
    assembler = ['as', '-arch', 'arm64']
elif shutil.which('clang') and 'aarch64' in subprocess.check_output(['clang', '--print-targets'], text=True):
    assembler = ['clang', '--target=aarch64-linux-gnu', '-c']

for target in ('arm64', 'arm64_apple', 'arm64_win'):
    asm = (tmp / (target + '.s')).read_text()
    bodies = dict(re.findall(r'^_?(sa_\w+):\n(.*?)^/\* end function', asm, re.M | re.S))
    assert bodies.keys() == cases.keys(), (target, bodies.keys() ^ cases.keys())
    for name, body in bodies.items():
        expected = cases[name]
        fused = re.findall(r'^\s*(add|sub|and|orr|eor)\s+.*?, (lsl|lsr|asr|ror) #(\d+)', body, re.M)
        assert fused == ([(*expected, '5')] if expected else []), (target, name, body)
        standalone = re.findall(r'^\s*(lsl|lsr|asr|ror)\s', body, re.M)
        if expected:
            assert not standalone, (target, name, body)
        elif '_ror_' in name:
            assert standalone == ['ror'] and '\t' + name.split('_')[3] + '\t' in body, (target, name, body)
        elif name.endswith('_call'):
            assert body.index('\tlsl\t') < body.index('\tbl\t'), (target, name, body)
        elif not name.endswith('_zero'):
            assert standalone == ['lsl'], (target, name, body)
    obj = code(tmp / (target + '.o'))
    assert obj
    if assembler:
        # Only directives vary between formats. Assemble all instructions together
        # with external calls left unresolved, matching the object relocation sites.
        src = tmp / 'instructions.s'
        src.write_text('.text\n' + ''.join(line for line in asm.splitlines(True) if line.startswith('\t')))
        ref = tmp / 'reference.o'
        subprocess.run(assembler + ['-o', str(ref), str(src)], check=True)
        assert obj == code(ref), (target, 'shift ALU text/object mismatch')
    print('[PASS]', target, 'shift ALU: 66 fusions, 22 guards,', len(obj), 'bytes, assembler:', assembler)

# Independent integer oracle, including negative inputs to arithmetic right shift.
driver = ['#include <stdint.h>', 'uint32_t sa_id_w(uint32_t y) { return y; }',
          'uint64_t sa_id_l(uint64_t y) { return y; }', 'int main(void) {']
for idx, name in enumerate(cases, 1):
    _, cls, kind, *rest = name.split('_')
    bits = 32 if cls == 'w' else 64
    mask = (1 << bits) - 1
    typ = f'uint{bits}_t'
    driver.append(f'extern {typ} {name}({typ}, {typ});')
    for x, y in [(0, mask), (mask, 0), (0x91234567abcdef01 & mask, 0xabcdef0187654321 & mask)]:
        a, s = y + 3, (x << 5) & mask
        if kind in shifts:
            signed = x if x < 1 << (bits-1) else x - (1 << bits)
            v = dict(shl=s, shr=x >> 5, sar=signed >> 5, ror=(x >> 5) | (x << (bits-5)))[kind]
            want = {'add': a+v, 'sub': (a-v)^x, 'and': a&v, 'or': a|v, 'xor': a^v}[rest[0]]
        else:
            want = {'reverse': s-y, 'multi': s-(y^s), 'call': y^s, 'zero': a^x,
                    'wide': a^(x<<1), 'same_add': s+s, 'same_or': s, 'same_xor': 0}[name.split('_', 2)[2]]
        driver.append(f'if ({name}({x}ULL, {y}ULL) != {want & mask}ULL) return {idx};')
driver.append('return 0; }')
src, exe = tmp / 'shift.c', tmp / 'shift.exe'
src.write_text('\n'.join(driver))
def run_oracle(ssa_file, prefix):
    host = platform.system()
    if platform.machine().lower() in ('arm64', 'aarch64'):
        target = {'Darwin': 'arm64_apple', 'Windows': 'arm64_win'}.get(host, 'arm64')
        subprocess.run([sys.argv[2], str(src), str(tmp / (prefix + target + '.o')), '-o', str(exe)], check=True)
        subprocess.run([str(exe)], check=True)
    elif shutil.which('aarch64-linux-gnu-gcc') and shutil.which('qemu-aarch64'):
        subprocess.run(['aarch64-linux-gnu-gcc', '-static', str(src), str(tmp / (prefix + 'arm64.o')), '-o', str(exe)], check=True)
        subprocess.run(['qemu-aarch64', str(exe)], check=True)
    else:
        print('[SKIP] ARM64 execution unavailable, running oracle on host')
        subprocess.run([sys.argv[3], '-K', '--obj', '-o', str(tmp / 'host.o'), str(ssa_file)], check=True)
        subprocess.run([sys.argv[2], str(src), str(tmp / 'host.o'), '-o', str(exe)], check=True)
        subprocess.run([str(exe)], check=True)

run_oracle(sys.argv[4], '')
print('[PASS] shift ALU: 264 return values')

# Keep functions and their symbol references in emission order to pair
# relocation sites with independent expectations across all three formats.
ssa = ['''type :pg_big = { l 3 }
export data $g8 = align 8 { l -1, l 123 }
data $g1 = align 1 { z 16 }
data $g4 = align 4 { z 16 }
weak data $wk = { l 1 }
common data $cm = { z 8 }''']
checks = {}
def case(name, body, op=None, size=0, cls='l', arg='', off=0):
    checks[name] = (op if isinstance(op, tuple) else (op,)), size, off
    ssa.append(f'export function {cls} $pg_{name}({arg}) {{\n@start\n{body}\n}}')

for op, cls, width, mnemonic in [
        ('loadsb','w',1,'ldrsb'), ('loadsb','l',1,'ldrsb'), ('loadub','l',1,'ldrb'),
        ('loadsh','w',2,'ldrsh'), ('loadsh','l',2,'ldrsh'), ('loaduh','l',2,'ldrh'),
        ('loadsw','l',4,'ldrsw'), ('loaduw','l',4,'ldr'), ('loadw','w',4,'ldr'),
        ('loadl','l',8,'ldr'), ('loads','s',4,'ldr'), ('loadd','d',8,'ldr')]:
    case(op+cls, f'%p =l copy $g8\n%v ={cls} {op} %p\nret %v', mnemonic, width, cls)
for suffix, cls, width, op in [('b','w',1,'strb'), ('h','w',2,'strh'), ('w','w',4,'str'),
                               ('l','l',8,'str'), ('s','s',4,'str'), ('d','d',8,'str')]:
    case('store'+suffix, f'store{suffix} %v, $g8\nret', op, width, '', cls+' %v')
    if cls in 'wl':
        case('zero'+suffix, f'store{suffix} 0, $g8\nret', op, width, '')
case('imm', 'storel 42, $g8\nret', 'str', 8, '')
case('fpimm', 'stored d_1.5, $g8\nret', 'str', 8, '')
for cls in 'sd':
    case('pool'+cls, f'%v ={cls} add %x, {cls}_123.25\nret %v', 'ldr', 4 if cls=='s' else 8, cls, cls+' %x')
for name, off in [('plus',8), ('minus',-8), ('misaligned',2)]:
    cls = 'w' if off == 2 else 'l'
    case(name, f'%p =l add $g8, {off}\n%v ={cls} load{cls} %p\nret %v',
         None if off == 2 else 'ldr', 4 if off == 2 else 8, cls, off=off)
case('byte', '%v =w loadub $g1\nret %v', 'ldrb', 1, 'w')
case('putbyte', 'storeb 0, $g1\nret', 'strb', 1, '')
for sym in ['g1','g4','wk','cm','undefined_data','later']:
    case(sym, f'%v =l loadl ${sym}\nret %v')
case('half', '%v =w loaduh $g1\nret %v', cls='w')
case('word', 'storew 0, $g1\nret', cls='')
case('live', '%p =l copy $g8\nstorel 0, %p\nret %p')
case('self', '%p =l copy $g8\nstorel %p, %p\nret', cls='')
# simpljmp merges returns. Neither void (R) nor an indirect result (CALL(0),
# caller storage in x8) needs x0 live at the shared return.
case('retok_void', '''jnz %cond, @write, @skip
@write
storel 0, $g8
ret
@skip
ret''', 'str', 8, '', 'w %cond')
case('retok_cptr', '''%p =l alloc8 24
%v =l loadl $g8
storel %v, %p
%q =l add %p, 8
storel 22, %q
%r =l add %p, 16
storel 33, %r
storel 0, $g8
ret %p''', ('ldr', 'str'), 8, ':pg_big')
ssa.append('data $later = { l 7 }')
fixture = tmp / 'page.ssa'
fixture.write_text('\n'.join(ssa)+'\n')

# Compare the two instructions and both relocations at every reference.
triples = dict(arm64='aarch64-linux-gnu', arm64_apple='arm64-apple-macos11',
               arm64_win='aarch64-windows-gnu')
clang = shutil.which('clang')
if clang and 'aarch64' not in subprocess.check_output([clang, '--print-targets'], text=True):
    clang = None
for target, triple in triples.items():
    apple, win = target == 'arm64_apple', target == 'arm64_win'
    asm, obj = (tmp / ('page-'+target+ext) for ext in ('.s', '.o'))
    for flags, path in [([], asm), (['--obj'], obj)]:
        subprocess.run([sys.argv[3], '-K', '-t', target, *flags, '-o', str(path), str(fixture)], check=True)
    bodies = dict(re.findall(r'^_?pg_(\w+):\n(.*?)^/\* end function', asm.read_text(), re.M | re.S))
    assert list(bodies) == list(checks), target
    relocs = []
    raw = code(obj, relocs)
    pairs = [r for r in relocs if not (apple and r[1] == 10)]
    sites = []
    for name, (ops, size, off) in checks.items():
        body = bodies[name]
        lows = [line for line in body.splitlines() if '@pageoff' in line or ':lo12:' in line]
        assert len(lows) == len(ops), (target, name, body)
        sites.extend((name, op, size, off, low) for op, low in zip(ops, lows))
    assert len(pairs) == 2*len(sites), (target, pairs)
    addends = []
    for i, (name, op, size, off, low) in enumerate(sites):
        body = bodies[name]
        if win and off:
            op, off = None, 0
        assert low.split()[0] == (op or 'add'), (target, name, body)
        if off:
            assert body.count(f'{off:+d}') == 2 and '+-' not in body, body
        if name.startswith('zero'):
            assert ('xzr' if size == 8 else 'wzr') in low, low
        if name.startswith('retok_') and op == 'str':
            assert '[x0,' in low and not re.search(r'^\s*add\s', body, re.M), body
        if name == 'loadll':
            assert re.search(r'ldr\s+(x\d+), \[\1,', low), low
        (pc, hi, sym, a), (pc2, lo, sym2, b) = pairs[2*i:2*i+2]
        assert pc2 == pc+4 and sym == sym2, (target, name, pairs[2*i:2*i+2])
        if apple:
            assert (hi, lo) == (3, 4)
            if off:
                addends.extend([(site, 10, off & 0xffffff, 0) for site in (pc, pc2)])
        elif win:
            assert (hi, lo) == (4, 7 if op else 6)
        else:
            assert (hi, lo) == (275, {1:278, 2:284, 4:285, 8:286}[size] if op else 277)
            assert a == b == off, (name, a, b, off)
        page, word = struct.unpack_from('<II', raw, pc)
        assert page & ~31 == 0x90000000 and (word >> 5) & 31 == page & 31
        if op:
            # Scaled unsigned immediate, zero imm12 before linking.
            assert word & 0x3b3ffc00 == 0x39000000 and 1 << (word >> 30) == size, (name, hex(word))
            assert bool(word & 0xc00000) == op.startswith('ld'), name
            if name.startswith('zero'):
                assert word & 31 == 31
        else:
            assert word == 0x91000000 | (page & 31)*33, (name, hex(word))
    if apple:
        assert [r for r in relocs if r[1] == 10] == addends
    cross = [clang, '--target='+triple, '-c'] if clang else None
    if not cross and target == 'arm64' and shutil.which('aarch64-linux-gnu-as'):
        cross = ['aarch64-linux-gnu-as']
    if cross:
        ref = tmp / 'page-ref.o'
        if win:
            # Clang folds the section offset of temporary COFF labels into
            # both instructions. Name pool symbols to match QBE's symbolic
            # relocations with zero inline addends, leaving opcodes intact.
            named = asm.read_text().replace('.Lfp', 'pg_const_')
            asm = tmp / 'page-coff.s'
            asm.write_text(re.sub(r'^(pg_const_\d+):', r'.globl \1\n\1:', named, flags=re.M))
        subprocess.run(cross + ['-o', str(ref), str(asm)], check=True)
        assert raw == code(ref), (target, 'pageoff text/object mismatch')
    print('[PASS]', target, len(checks), 'pageoff cases,', len(raw), 'bytes, assembler:', cross if cross is not None else 'SKIPPED')

src.write_text('''
#include <stdint.h>
uint64_t undefined_data = 99;
extern uint64_t g8[], pg_loadll(void), pg_loadubl(void), pg_plus(void), pg_later(void);
extern uint64_t pg_undefined_data(void), pg_loadsbl(void), pg_loadshl(void), pg_loadswl(void);
extern uint64_t *pg_live(void);
extern void pg_retok_void(unsigned);
struct pg_big { uint64_t a, b, c; };
extern struct pg_big pg_retok_cptr(void);
extern void pg_imm(void), pg_fpimm(void), pg_zerol(void), pg_self(void);
extern void pg_storel(uint64_t), pg_storeb(unsigned), pg_stored(double);
extern float pg_pools(float);
extern double pg_poold(double), pg_loaddd(void);
int main(void) {
    if (pg_loadll() != UINT64_MAX || pg_loadubl() != 255 || pg_plus() != 123) return 1;
    if (pg_loadsbl() != UINT64_MAX || pg_loadshl() != UINT64_MAX || pg_loadswl() != UINT64_MAX) return 2;
    if (pg_pools(1) != 124.25f || pg_poold(2) != 125.25) return 3;
    if (pg_later() != 7 || pg_undefined_data() != 99) return 4;
    pg_imm(); if (g8[0] != 42) return 5;
    pg_storel(256); pg_storeb(3); if (g8[0] != 259) return 6;
    pg_zerol(); if (g8[0]) return 7;
    pg_stored(3.25); if (pg_loaddd() != 3.25) return 8;
    pg_fpimm(); if (pg_loaddd() != 1.5) return 9;
    if (pg_live() != g8 || g8[0]) return 10;
    pg_self(); if (g8[0] != (uintptr_t)g8) return 11;
    g8[0] = 17;
    pg_retok_void(0); if (g8[0] != 17) return 12;
    pg_retok_void(1); if (g8[0] != 0) return 13;
    g8[0] = 41;
    struct pg_big result = pg_retok_cptr();
    if (result.a != 41 || result.b != 22 || result.c != 33 || g8[0] != 0) return 14;
    return 0;
}
''')
run_oracle(fixture, 'page-')
print('[PASS] pageoff execution oracle')

# Extension semantics and ARM64 bitfield extraction. Use the same C ABI
# for every case so all boundary inputs exercise every generated function.
ext = {}
def add(name, body, want):
    ext[name] = (f'export function l $ex_{name}(l %p, l %x) {{\n@start\n{body}\nret %r\n}}\n', want)

for suffix, typ in [('w','int32_t'), ('uw','int32_t'), ('sb','int8_t'), ('sh','int16_t'),
                    ('ub','uint8_t'), ('uh','uint16_t')]:
    for sign in 'su':
        add(suffix+sign, f'%v =w load{suffix} %p\n%r =l ext{sign}w %v',
            ('(int64_t)' if sign == 's' else '(uint32_t)')+f'({typ})x')
add('multi', '%v =w loadw %p\nstorew %v, %p\n%r =l extsw %v', '(int32_t)x')
for name, op, want in [
        ('byte','extub %x','(uint8_t)x'), ('half','extuh %x','(uint16_t)x'),
        ('shr','shr %x, 1','(uint32_t)x >> 1'), ('mask','and %x, 2147483647','x & 2147483647'),
        ('cmp','cnew %x, 0','(uint32_t)x != 0'),
        ('sign','and %x, 2147483648','(int32_t)(x & 2147483648u)'),
        ('sar','sar %x, 1','(int32_t)x >> 1')]:
    add(name, f'%v =w {op}\n%r =l extsw %v', want)
for cls in 'wl':
    for op, width in [('extub',8), ('extuh',16), ('and',11)]:
        mask = (1 << width)-1
        arg = f'%s, {mask}' if op == 'and' else '%s'
        body = f'%s ={cls} shr %x, 5\n%v ={cls} {op} {arg}'
        add(cls+op, body+('\n%r =l extsw %v' if cls=='w' else '\n%r =l copy %v'), f'(x >> 5) & {mask}')
add('cut', '%s =w shr %x, 28\n%r =l extub %s', '((uint32_t)x >> 28)')
add('sink', '%s =w shr %x, 4\n%t =l add %x, 17\n%v =l extuh %s\n%r =l xor %t, %v',
    '(x + 17) ^ ((x >> 4) & 65535)')
add('live', '%s =l shr %x, 7\n%v =l extub %s\n%r =l xor %v, %s', '(x >> 7) ^ ((x >> 7) & 255)')
add('bad', '%s =w shr %x, 3\n%v =w and %s, 85\n%r =l extuw %v', '(x >> 3) & 85')
add('zero', '%s =w shr %x, 0\n%r =l extub %s', '(uint8_t)x')
add('gap', '%a =w add %x, 1\n%b =w sub %x, 3\n%t =l xor %x, 255\nstorel %t, %p\n%u =l extuw %a\n%v =l extuw %b\n%r =l add %u, %v',
    '(uint64_t)(uint32_t)(x+1) + (uint32_t)(x-3)')
add('overwrite', '%a =w add %x, 1\n%b =l extuw %a\n%c =l add %b, %x\n%r =l extuw %c', '(uint32_t)(2*x+1)')
add('dead', '%s =w shr %x, 6\n%r =l extub %s\nstorel %x, %p', '(x >> 6) & 255')
add('call', '%a =w add %x, 1\n%b =w call $ex_id(w %a)\n%r =l extuw %b', '(uint32_t)(x+1)')
fixture = tmp / 'ext.ssa'
fixture.write_text(''.join(f for f, _ in ext.values()))
for target in [*triples, 'amd64_sysv']:
    cmd = [sys.argv[3], '-K', '-t', target]
    trace = subprocess.run(cmd + ['-d', 'KI', str(fixture)], capture_output=True, text=True, check=True).stderr
    validated = dict(re.findall(r'> After rotate fusion:\s+function \$ex_(\w+)\(\) \{(.*?)\}', trace, re.S))
    ir = dict(re.findall(r'> After instruction selection:\s+function \$ex_(\w+)\(\) \{(.*?)\}', trace, re.S))
    assert validated.keys() == ir.keys() == ext.keys(), target
    for suffix in ('w','uw','sb','sh','ub','uh'):
        for sign in 'su':
            # Load class is part of the effect checked by qbe-tv through -d K.
            assert '=w load' in validated[suffix+sign], validated[suffix+sign]
            body = ir[suffix+sign]
            if suffix in ('sb','sh') and sign == 'u':
                assert f'=w load{suffix}' in body and '=l extuw' in body, body
            else:
                op = sign+'w' if suffix in ('w','uw') else suffix
                assert f'=l load{op}' in body and '=l ext' not in body, body
    assert '=w load' in ir['multi'] and '=l extsw' in ir['multi']
    for name in ('byte','half','shr','mask','cmp'):
        assert '=l extuw' in validated[name], validated[name]
    asm, obj = (tmp / ('ext-'+target+extn) for extn in ('.s', '.o'))
    for flags, path in [([],asm), (['--obj'],obj)]:
        subprocess.run(cmd + flags + ['-o', str(path), str(fixture)], check=True)
    if target == 'amd64_sysv':
        continue
    bodies = dict(re.findall(r'^_?ex_(\w+):\n(.*?)^/\* end function', asm.read_text(), re.M | re.S))
    assert bodies.keys() == ext.keys()
    for name in ('byte','half','shr','mask','cmp','gap','ubs','uhs','ubu','uhu','sbu','shu'):
        assert not re.search(r'\bsxtw\b|\bmov\s+(w\d+), \1\b', bodies[name]), bodies[name]
    for name in ('call','overwrite'):
        assert re.search(r'\bmov\s+(w\d+), \1\b', bodies[name]), bodies[name]
    for name in ('sign','sar','multi'):
        assert 'sxtw' in bodies[name], bodies[name]
    for cls, reg in [('w','w'), ('l','x')]:
        for op, width in [('extub',8), ('extuh',16), ('and',11)]:
            body = bodies[cls+op]
            assert re.search(r'ubfx\s+'+reg+r'\d+, '+reg+r'\d+, #5, #'+str(width), body), body
            assert not re.search(r'\b(lsr|sxtw)\b|\bmov\s+w', body), body
    for name, args in [('cut','#28, #4'), ('sink','#4, #16'), ('dead','#6, #8')]:
        assert 'ubfx' in bodies[name] and args in bodies[name], bodies[name]
    for name in ('zero','bad','live'):
        assert 'ubfx' not in bodies[name], bodies[name]
    cross = [clang, '--target='+triples[target], '-c'] if clang else None
    if not cross and target == 'arm64' and shutil.which('aarch64-linux-gnu-as'):
        cross = ['aarch64-linux-gnu-as']
    if cross:
        ref = tmp / 'ext-ref.o'
        subprocess.run(cross + ['-o', str(ref), str(asm)], check=True)
        assert code(obj) == code(ref), (target, 'ext32 text/object mismatch')
    print('[PASS]', target, len(ext), 'ext32 cases,', len(code(obj)), 'bytes, assembler:', cross or 'SKIPPED')

driver = ['#include <stdint.h>', 'uint32_t ex_id(uint32_t v) { return v; }',
          'int main(void) {', 'uint64_t p, x;', 'uint64_t inputs[] = {0, 1, 127, 32767, 0x7fffffff,',
          '0x80000000u, -1, -128, -32768, 0xabcdef0192345678ULL};',
          'for (unsigned i=0; i<sizeof inputs/sizeof *inputs; ++i) { x = inputs[i];']
for idx, (name, (_, want)) in enumerate(ext.items(), 1):
    driver.append(f'extern uint64_t ex_{name}(uint64_t *, uint64_t);')
    driver.append(f'p=x; if (ex_{name}(&p,x) != (uint64_t)({want})) return {idx};')
src.write_text('\n'.join(driver + ['} return 0; }']))
run_oracle(fixture, 'ext-')
if platform.system() == 'Linux' and platform.machine() == 'x86_64':
    subprocess.run([sys.argv[2], str(src), str(tmp / 'ext-amd64_sysv.o'), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
print('[PASS] ext32 execution oracle')

# Sign-extended compares, multi-block addressing and cold ABI copies.
fixture = Path(sys.argv[4]).with_name('arm64_signed_idx.ssa')
for target, triple in triples.items():
    cmd = [sys.argv[3], '-K', '-t', target]
    asm, obj = (tmp / ('sx-'+target+suffix) for suffix in ('.s', '.o'))
    for flags, path in [([], asm), (['--obj'], obj)]:
        subprocess.run(cmd + flags + ['-o', str(path), str(fixture)], check=True)
    bodies = dict(re.findall(r'^_?sx_(\w+):\n(.*?)^/\* end function', asm.read_text(), re.M | re.S))
    for name in ('left', 'right', 'twice', 'select', 'bounds'):
        assert re.search(r'\bcmp\s+x\d+, w\d+, sxtw', bodies[name]), bodies[name]
    for name in ('left', 'right', 'twice', 'select', 'shift', 'byte'):
        assert not re.search(r'^\s*(sxtw|lsl)\s', bodies[name], re.M), bodies[name]
    for name in ('bounds', 'shift'):
        assert re.search(r'\[x\d+, w\d+, sxtw #2\]', bodies[name]), bodies[name]
    assert re.search(r'\[x\d+, w\d+, sxtw\]', bodies['byte']), bodies['byte']
    trace = subprocess.run(cmd + ['-d', 'I', str(fixture)], capture_output=True, text=True, check=True).stderr
    ir = dict(re.findall(r'> After instruction selection:\s+function \$sx_(\w+)\(\) \{(.*?)\}', trace, re.S))
    hot, cold = ir['bounds'].split('\n@panic\n')
    assert 'extsw' not in hot and 'shl' not in hot and cold.count('extsw') == 1, ir['bounds']
    loc, = re.findall(r'(%\S+) =l extsw', cold)
    assert len(re.findall(r'R\d+ =l copy ' + re.escape(loc) + r'\b', cold)) == 2, cold
    hot, cold = ir['keep'].split('\n@panic\n')
    assert 'extsw' in hot and 'extsw' not in cold, ir['keep']
    for name in ('imm', 'add', 'mismatch'):
        hot, cold = ir[name].split('\n@panic\n')
        assert hot.count('extsw') == 1 and 'extsw' not in cold, ir[name]
    assert ir['same'].count('extsw') == 1, ir['same']
    assert 'extsw' not in ir['loop'] and 'shl' not in ir['loop'], ir['loop']
    hot, cold = ir['many'].split('\n@panic\n')
    assert cold.count('extsw') == 4 and hot.count('extsw') == 1, ir['many']
    if clang:
        ref = tmp / 'sx-ref.o'
        subprocess.run([clang, '--target='+triple, '-c', str(asm), '-o', str(ref)], check=True)
        assert code(obj) == code(ref), (target, 'signed index text/object mismatch')
    print('[PASS]', target, 'signed index', len(code(obj)), 'bytes, assembler:', clang or 'SKIPPED')

src.write_text(r'''
#include <stdint.h>
#include <setjmp.h>
#include <stdlib.h>
extern int sx_left(int, int64_t), sx_right(int, uint64_t), sx_twice(int);
extern int sx_select(int, uint64_t, int, int), sx_bounds(int, uint64_t, int *);
extern int sx_shift(int, int *, int), sx_byte(int, unsigned char *, int);
extern int sx_loop(int, int *, int), sx_same(int, int), sx_imm(int);
extern int sx_many(int, int, int, int, int, int64_t, int);
extern int64_t sx_keep(int, int64_t);
static jmp_buf env;
void sx_five(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e) {
    if (a != -1 || b != 0 || c != 1 || d != INT32_MIN || e != INT32_MAX) abort();
    longjmp(env, 1);
}
void sx_panic(int64_t i, uint64_t len, int64_t again) {
    if (i != -1 || len != 3 || again != i) abort();
    longjmp(env, 1);
}
int main(void) {
    int a[] = {11,22,33}, v[] = {INT32_MIN,-1,0,1,INT32_MAX};
    unsigned char b[] = {51,52,53};
    for (int j=0; j<5; ++j) {
        int64_t i = v[j];
        if (sx_twice(i) != (1234567 < i)) return 1;
        for (int k=0; k<5; ++k) {
            int64_t x = v[k];
            if (sx_left(i,x) != (i < x)) return 2;
            if (sx_right(i,x) != ((uint64_t)x < (uint64_t)i)) return 3;
            if (sx_select(i,x,17,23) != ((uint64_t)i < (uint64_t)x ? 17 : 23)) return 4;
        }
    }
    if (sx_bounds(2,3,a) != 33 || sx_keep(1,3) != 2) return 5;
    if (sx_shift(-1,a+1,1) != 11 || sx_byte(-1,b+1,1) != 51) return 6;
    if (sx_loop(-1,a+1,3) != 11 || sx_same(-1,1) || !sx_imm(9)) return 8;
    if (sx_many(-1,0,1,INT32_MIN,INT32_MAX,0,1) != 2) return 9;
    if (!setjmp(env)) { sx_many(-1,0,1,INT32_MIN,INT32_MAX,0,0); return 10; }
    if (!setjmp(env)) { sx_bounds(-1,3,a); return 7; }
    return 0;
}
''')
run_oracle(fixture, 'sx-')
print('[PASS] signed index execution oracle')

# Zero-extended compares, indexed addressing and cold ABI copies (uxtw).
fixture = Path(sys.argv[4]).with_name('arm64_unsigned_idx.ssa')
for target, triple in triples.items():
    cmd = [sys.argv[3], '-K', '-t', target]
    asm, obj = (tmp / ('ux-'+target+suffix) for suffix in ('.s', '.o'))
    for flags, path in [([], asm), (['--obj'], obj)]:
        subprocess.run(cmd + flags + ['-o', str(path), str(fixture)], check=True)
    bodies = dict(re.findall(r'^_?ux_(\w+):\n(.*?)^/\* end function', asm.read_text(), re.M | re.S))
    for name in ('left', 'right', 'twice', 'sgt', 'select', 'bounds_ret', 'cinc', 'both_ux_ux'):
        assert re.search(r'\bcmp\s+x\d+, w\d+, uxtw\b', bodies[name]), (target, name, bodies[name])
    assert re.search(r'\bcinc\s+w\d+, w\d+, hi\b', bodies['cinc']), (target, 'cinc', bodies['cinc'])
    assert re.search(r'\bcmp\s+x\d+, w\d+, sxtw\b', bodies['both_sx_ux']), (target, bodies['both_sx_ux'])
    assert 'uxtw' not in bodies['both_sx_ux'], (target, bodies['both_sx_ux'])
    for name in ('ldrb', 'ldrb_comm', 'ldrb_shl0', 'ldrsb_l', 'ldrsb_w', 'strb'):
        assert re.search(r'\[x\d+, w\d+, uxtw\]', bodies[name]), (target, name, bodies[name])
    for name in ('ldrh', 'ldrsh_l', 'ldrsh_w', 'strh'):
        assert re.search(r'\[x\d+, w\d+, uxtw #1\]', bodies[name]), (target, name, bodies[name])
    for name in ('bounds_ret', 'ldrw', 'ldrsw', 'ldrs', 'strw', 'strs', 'loop'):
        assert re.search(r'\[x\d+, w\d+, uxtw #2\]', bodies[name]), (target, name, bodies[name])
    for name in ('ldrl', 'ldrd', 'strl', 'strd'):
        assert re.search(r'\[x\d+, w\d+, uxtw #3\]', bodies[name]), (target, name, bodies[name])
    for name in ('bounds', 'keep', 'same', 'imm', 'mismatch', 'sub', 'sub_shl',
                 'nonkw_cmp', 'nonkw_addr', 'shl_bad', 'multi_byte'):
        assert 'uxtw' not in bodies[name], (target, name, bodies[name])
    assert 'sxtw' not in bodies['left'], (target, bodies['left'])
    trace = subprocess.run(cmd + ['-d', 'I', str(fixture)], capture_output=True, text=True, check=True).stderr
    ir = dict(re.findall(r'> After instruction selection:\s+function \$ux_(\w+)\(\) \{(.*?)\}', trace, re.S))
    assert 'extuw' not in ir['bounds_ret'] and 'shl' not in ir['bounds_ret'], ir['bounds_ret']
    hot, cold = ir['bounds'].split('\n@panic\n')
    assert hot.count('extuw') == 1 and 'extuw' not in cold, ir['bounds']
    hot, cold = ir['keep'].split('\n@panic\n')
    assert 'extuw' in hot and 'extuw' not in cold, ir['keep']
    for name in ('imm', 'mismatch'):
        hot, cold = ir[name].split('\n@panic\n')
        assert hot.count('extuw') == 1 and 'extuw' not in cold, ir[name]
    assert ir['same'].count('extuw') == 1, ir['same']
    assert 'extuw' not in ir['loop'] and 'shl' not in ir['loop'], ir['loop']
    if clang:
        ref = tmp / 'ux-ref.o'
        subprocess.run([clang, '--target='+triple, '-c', str(asm), '-o', str(ref)], check=True)
        assert code(obj) == code(ref), (target, 'unsigned index text/object mismatch')
    print('[PASS]', target, 'unsigned index', len(code(obj)), 'bytes, assembler:', clang or 'SKIPPED')

src.write_text(r'''
#include <stdint.h>
#include <setjmp.h>
#include <stdlib.h>
extern int ux_left(uint32_t, int64_t), ux_right(uint32_t, uint64_t), ux_twice(uint32_t);
extern int ux_sgt(uint32_t, int64_t), ux_select(uint32_t, uint64_t, int, int);
extern int ux_bounds(uint32_t, uint64_t, int *), ux_bounds_ret(uint32_t, uint64_t, int *), ux_cinc(int, int, uint32_t, uint64_t);
extern int ux_ldrb(uint32_t, uint8_t *, int), ux_ldrb_comm(uint32_t, uint8_t *, int);
extern int ux_ldrb_shl0(uint32_t, uint8_t *, int);
extern int64_t ux_ldrsb_l(uint32_t, int8_t *);
extern int ux_ldrsb_w(uint32_t, int8_t *);
extern int ux_ldrh(uint32_t, uint16_t *);
extern int64_t ux_ldrsh_l(uint32_t, int16_t *);
extern int ux_ldrsh_w(uint32_t, int16_t *);
extern int ux_ldrw(uint32_t, uint32_t *, int);
extern int64_t ux_ldrsw(uint32_t, int32_t *);
extern int64_t ux_ldrl(uint32_t, uint64_t *);
extern float ux_ldrs(uint32_t, float *);
extern double ux_ldrd(uint32_t, double *);
extern void ux_strb(uint32_t, uint8_t *, int);
extern void ux_strh(uint32_t, uint16_t *, int);
extern void ux_strw(uint32_t, uint32_t *, int);
extern void ux_strl(uint32_t, uint64_t *, int64_t);
extern void ux_strs(uint32_t, float *, float);
extern void ux_strd(uint32_t, double *, double);
extern int64_t ux_keep(uint32_t, uint64_t);
extern int ux_loop(uint32_t, int *, int), ux_same(uint32_t, int);
extern int ux_both_sx_ux(int, uint32_t), ux_both_ux_ux(uint32_t, uint32_t);
extern int ux_imm(uint32_t), ux_mismatch(uint32_t, uint8_t *, int);
extern int ux_sub(uint32_t, uint8_t *), ux_sub_shl(uint32_t, int *);
extern int ux_nonkw_cmp(uint64_t, int64_t), ux_nonkw_addr(uint64_t, int *);
extern int64_t ux_shl_bad(uint32_t, int64_t *);
extern int ux_multi_byte(uint32_t, uint8_t *, uint8_t **);
static jmp_buf env;
void ux_panic(uint64_t i, uint64_t len, uint64_t again) {
    if (i != 0x80000000ULL || len != 3 || again != i) abort();
    longjmp(env, 1);
}
int main(void) {
    uint64_t vals[] = {
        0ULL, 1ULL, 0x7fffffffULL, 0x80000000ULL, 0xffffffffULL,
        0xdeadbeef80000000ULL, 0x12345678ffffffffULL, 0xffffffff00000001ULL
    };
    int64_t refs[] = {-1LL, 0LL, 1234567LL, 0x7fffffffLL, 0x80000000LL, 0xffffffffLL, -0x80000000LL};
    int (*volatile f_left)(uint64_t, int64_t) = (int (*)(uint64_t, int64_t))(void *)ux_left;
    int (*volatile f_right)(uint64_t, uint64_t) = (int (*)(uint64_t, uint64_t))(void *)ux_right;
    int (*volatile f_twice)(uint64_t) = (int (*)(uint64_t))(void *)ux_twice;
    int (*volatile f_sgt)(uint64_t, int64_t) = (int (*)(uint64_t, int64_t))(void *)ux_sgt;
    int (*volatile f_sel)(uint64_t, uint64_t, int, int) = (int (*)(uint64_t, uint64_t, int, int))(void *)ux_select;
    int (*volatile f_cinc)(int, int, uint64_t, uint64_t) = (int (*)(int, int, uint64_t, uint64_t))(void *)ux_cinc;
    int (*volatile f_bux)(uint64_t, uint64_t) = (int (*)(uint64_t, uint64_t))(void *)ux_both_ux_ux;
    for (int j=0; j<8; ++j) {
        uint64_t raw = vals[j], u = (uint32_t)raw;
        int64_t su = (int64_t)u;
        if (f_twice(raw) != (1234567LL < su)) return 1;
        for (int k=0; k<7; ++k) {
            int64_t x = refs[k];
            if (f_left(raw, x) != (su < x)) return 2;
            if (f_sgt(raw, x) != (su > x)) return 3;
            if (f_right(raw, (uint64_t)x) != ((uint64_t)x < u)) return 4;
            if (f_sel(raw, (uint64_t)x, 17, 23) != (u < (uint64_t)x ? 17 : 23)) return 5;
            if (f_cinc(40, 99, raw, (uint64_t)x) != (40 + (u < (uint64_t)x))) return 6;
        }
        if (f_bux(raw, 0xdeadbeef00000001ULL) != (u < 1ULL)) return 7;
    }
    if (ux_both_sx_ux(-1, 0xffffffffu) != 1 || ux_both_sx_ux(1, 0x80000000u) != 1) return 8;
    if (ux_both_sx_ux(0, 0u) != 0) return 9;

    /* Test high-bit index 0x80000000 with dirty upper 32 bits against adjusted base pointers. */
    uint64_t hi = 0xdeadbeef80000000ULL;
    uint64_t idx = 0x80000000ULL;
    uint8_t bbuf[4] = {0x11, 0xfe, 0x33, 0x44};
    uint16_t hbuf[4] = {0x1234, 0xfe02, 0x5678, 0x9abc};
    uint32_t wbuf[4] = {0x11223344u, 0xfedcba98u, 0x55667788u, 0x99aabbccu};
    uint64_t lbuf[4] = {0x0102030405060708ULL, 0xf1f2f3f4f5f6f7f8ULL, 2ULL, 3ULL};
    float sbuf[4] = {1.5f, -2.25f, 3.0f, 4.0f};
    double dbuf[4] = {1.25, -3.5, 6.75, 8.0};

    uintptr_t bp = (uintptr_t)&bbuf[1] - idx * 1;
    uintptr_t hp = (uintptr_t)&hbuf[1] - idx * 2;
    uintptr_t wp = (uintptr_t)&wbuf[1] - idx * 4;
    uintptr_t lp = (uintptr_t)&lbuf[1] - idx * 8;
    uintptr_t sp = (uintptr_t)&sbuf[1] - idx * 4;
    uintptr_t dp = (uintptr_t)&dbuf[1] - idx * 8;

    int (*volatile f_ldrb)(uint64_t, uintptr_t, int) = (int (*)(uint64_t, uintptr_t, int))(void *)ux_ldrb;
    int (*volatile f_ldrbc)(uint64_t, uintptr_t, int) = (int (*)(uint64_t, uintptr_t, int))(void *)ux_ldrb_comm;
    int (*volatile f_ldrb0)(uint64_t, uintptr_t, int) = (int (*)(uint64_t, uintptr_t, int))(void *)ux_ldrb_shl0;
    int64_t (*volatile f_ldsbl)(uint64_t, uintptr_t) = (int64_t (*)(uint64_t, uintptr_t))(void *)ux_ldrsb_l;
    int (*volatile f_ldsbw)(uint64_t, uintptr_t) = (int (*)(uint64_t, uintptr_t))(void *)ux_ldrsb_w;
    int (*volatile f_ldrh)(uint64_t, uintptr_t) = (int (*)(uint64_t, uintptr_t))(void *)ux_ldrh;
    int64_t (*volatile f_ldshl)(uint64_t, uintptr_t) = (int64_t (*)(uint64_t, uintptr_t))(void *)ux_ldrsh_l;
    int (*volatile f_ldshw)(uint64_t, uintptr_t) = (int (*)(uint64_t, uintptr_t))(void *)ux_ldrsh_w;
    int (*volatile f_ldrw)(uint64_t, uintptr_t, int) = (int (*)(uint64_t, uintptr_t, int))(void *)ux_ldrw;
    int64_t (*volatile f_ldrsw)(uint64_t, uintptr_t) = (int64_t (*)(uint64_t, uintptr_t))(void *)ux_ldrsw;
    int64_t (*volatile f_ldrl)(uint64_t, uintptr_t) = (int64_t (*)(uint64_t, uintptr_t))(void *)ux_ldrl;
    float (*volatile f_ldrs)(uint64_t, uintptr_t) = (float (*)(uint64_t, uintptr_t))(void *)ux_ldrs;
    double (*volatile f_ldrd)(uint64_t, uintptr_t) = (double (*)(uint64_t, uintptr_t))(void *)ux_ldrd;
    void (*volatile f_strb)(uint64_t, uintptr_t, int) = (void (*)(uint64_t, uintptr_t, int))(void *)ux_strb;
    void (*volatile f_strh)(uint64_t, uintptr_t, int) = (void (*)(uint64_t, uintptr_t, int))(void *)ux_strh;
    void (*volatile f_strw)(uint64_t, uintptr_t, int) = (void (*)(uint64_t, uintptr_t, int))(void *)ux_strw;
    void (*volatile f_strl)(uint64_t, uintptr_t, int64_t) = (void (*)(uint64_t, uintptr_t, int64_t))(void *)ux_strl;
    void (*volatile f_strs)(uint64_t, uintptr_t, float) = (void (*)(uint64_t, uintptr_t, float))(void *)ux_strs;
    void (*volatile f_strd)(uint64_t, uintptr_t, double) = (void (*)(uint64_t, uintptr_t, double))(void *)ux_strd;

    if (f_ldrb(hi, bp, 1) != 0xfe || f_ldrbc(hi, bp, 1) != 0xfe || f_ldrb0(hi, bp, 1) != 0xfe) return 10;
    if (f_ldsbl(hi, bp) != -2LL || f_ldsbw(hi, bp) != -2) return 11;
    if (f_ldrh(hi, hp) != 0xfe02 || f_ldshl(hi, hp) != -510LL || f_ldshw(hi, hp) != -510) return 12;
    if ((uint32_t)f_ldrw(hi, wp, 1) != 0xfedcba98u || f_ldrsw(hi, wp) != (int64_t)(int32_t)0xfedcba98u) return 13;
    if ((uint64_t)f_ldrl(hi, lp) != 0xf1f2f3f4f5f6f7f8ULL) return 14;
    if (f_ldrs(hi, sp) != -2.25f || f_ldrd(hi, dp) != -3.5) return 15;

    f_strb(hi, bp, 0x7a); if (bbuf[1] != 0x7a) return 16;
    f_strh(hi, hp, 0x4321); if (hbuf[1] != 0x4321) return 17;
    f_strw(hi, wp, 0x13579bdf); if (wbuf[1] != 0x13579bdfu) return 18;
    f_strl(hi, lp, 0x0f1e2d3c4b5a6978LL); if (lbuf[1] != 0x0f1e2d3c4b5a6978ULL) return 19;
    f_strs(hi, sp, 7.25f); if (sbuf[1] != 7.25f) return 20;
    f_strd(hi, dp, -9.75); if (dbuf[1] != -9.75) return 21;

    int a[] = {11, 22, 33};
    if (ux_bounds(2, 3, a) != 33 || ux_bounds_ret(2, 3, a) != 33 || ux_bounds_ret(0x80000000u, 3, a) != -1 || ux_keep(1, 3) != 2) return 22;
    if (ux_loop(2, a, 3) != 33 || ux_same(0x80000000u, 1) || !ux_imm(9)) return 23;
    if (ux_mismatch(0, bbuf, 1) != 0x11) return 24;
    if (ux_sub(1, bbuf + 2) != 0x7a || ux_sub_shl(1, a + 2) != 22) return 25;
    if (ux_nonkw_cmp(0x80000000ULL, 0x80000001LL) != 1 || ux_nonkw_addr(1, a) != 22) return 26;
    if (ux_shl_bad(1, (int64_t *)lbuf) != (int64_t)lbuf[2]) return 27;
    uint8_t *outp = 0;
    if (ux_multi_byte(2, bbuf, &outp) != 0x33 || outp != &bbuf[2]) return 28;
    if (!setjmp(env)) { ux_bounds(0x80000000u, 3, a); return 29; }
    return 0;
}
''')
run_oracle(fixture, 'ux-')
if platform.system() == 'Darwin' and platform.machine().lower() in ('arm64', 'aarch64'):
    subprocess.run([sys.argv[2], str(src), str(tmp / 'ux-arm64_apple.s'), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
print('[PASS] unsigned index execution oracle (obj + asm)')

# Force either successor to fall through by putting hlt on the other edge.
fixture = tmp / 'sign.ssa'
functions, checks, expected = [], [], {}
for cls, reg, bit in [('w', 'w', 31), ('l', 'x', 63)]:
    for cond in ('lt', 'ge'):
        for invert in (0, 1):
            name = f'sign_{cls}_{cond}_{invert}'
            edges = '@ok, @trap' if invert else '@trap, @ok'
            nz = (cond == 'lt') ^ invert
            expected[name] = ('tbnz' if nz else 'tbz', reg, str(bit))
            functions.append(f'''export function w ${name}(l %x) {{
@start
    %c =w cs{cond}{cls} %x, 0
    jnz %c, {edges}
@ok
    ret 0
@trap
    call $sign_trap()
    hlt
}}
''')
            checks.append(f'extern int {name}(uint64_t);')
            checks.append(f'if (taken({name}, x) != (((x >> {bit}) & 1) == {int(nz)})) return {len(expected)};')

# The calls fit the instruction-count estimate but their wide constants
# expand to four moves each, pushing the actual target past imm14 range.
functions.append('''export function w $sign_far(l %x) {
@start
    %c =w csltl %x, 0
    jnz %c, @trap, @ok
@ok
''' + ''.join(f'    call $sign_pad(l {0x123456789abc1000+i})\n' for i in range(1800)) + '''
    ret 0
@trap
    call $sign_trap()
    hlt
}
''')
fixture.write_text('\n'.join(functions))
for target, triple in triples.items():
    cmd = [sys.argv[3], '-K', '-t', target]
    asm, obj = (tmp / ('sign-'+target+suffix) for suffix in ('.s', '.o'))
    for flags, path in [([], asm), (['--obj'], obj)]:
        subprocess.run(cmd + flags + ['-o', str(path), str(fixture)], check=True)
    bodies = dict(re.findall(r'^_?(sign_\w+):\n(.*?)^/\* end function', asm.read_text(), re.M | re.S))
    for name, want in expected.items():
        body = bodies[name]
        assert re.findall(r'\b(tbn?z)\s+([wx])\d+, #(\d+)', body) == [want], (target, name, body)
        assert not re.search(r'\bcmp\b', body), body
    far = bodies['sign_far']
    assert re.search(r'\bcmp\s+x\d+, #0\s+b\.?lt\b', far), far[:400]
    assert not re.search(r'\btbn?z\b', far) and len(code(obj)) > 32768
    if clang:
        ref = tmp / 'sign-ref.o'
        subprocess.run([clang, '--target='+triple, '-c', str(asm), '-o', str(ref)], check=True)
        assert code(obj) == code(ref), (target, 'sign branch text/object mismatch')
    print('[PASS]', target, 'sign branches', len(code(obj)), 'bytes, assembler:', clang or 'SKIPPED')

src.write_text(r'''
#include <stdint.h>
#include <setjmp.h>
static jmp_buf env;
void sign_pad(uint64_t x) { (void)x; }
void sign_trap(void) { longjmp(env, 1); }
static int taken(int (*fn)(uint64_t), uint64_t x) {
    if (setjmp(env)) return 1;
    return fn(x);
}
extern int sign_far(uint64_t);
int main(void) {
    uint64_t inputs[] = {INT32_MIN, -1, 0, 1, INT32_MAX, INT64_MIN, INT64_MAX,
                         0xdeadbeef7fffffffULL, 0x0000000080000000ULL};
    for (unsigned i=0; i<sizeof inputs/sizeof *inputs; ++i) {
        uint64_t x = inputs[i];
        if (taken(sign_far, x) != (x >> 63)) return 9;
''' + '\n'.join(checks) + '\n} return 0; }')
run_oracle(fixture, 'sign-')
print('[PASS] sign branch execution oracle')

fixture = tmp / 'stack.ssa'
args = ', '.join(['l %val'] * 8)
functions = ['type :pair = { l, l }']
for kind, tail in [('wide', 'l %val, l 0, w %val'), ('byte', 'ub %val'), ('half', 'uh %val')]:
    functions.append(f'''export function l $stack_{kind}(l %val) {{
@start
    %ret =l call $check_{kind}({args}, {tail})
    ret %ret
}}''')
functions.append(f'''export function l $stack_nested(l %val) {{
@start
    %buf =l alloc16 %val
    %next =l add %buf, 8
    storel %val, %buf
    %inner =l call $stack_wide(l %val)
    storel %inner, %next
    %ret =l call $check_pair({args}, l %val, :pair %buf, l 0)
    %kept =l loadl %buf
    %sum =l add %kept, %ret
    ret %sum
}}''')
for name, cls, cmp in [('low', 'l', 'csltw %val, 1'), ('addr', 'l', 'csltl %val, $anchor'),
                       ('lt', 'd', 'cltd %val, d_0'), ('ge', 'd', 'cged %val, d_0')]:
    functions.append(f'''export function w $stack_{name}({cls} %val) {{
@start
    %cond =w {cmp}
    jnz %cond, @yes, @no
@yes
    call $mark()
    ret 1
@no
    ret 0
}}''')
fixture.write_text('\n'.join(functions)+'\n')
for target, triple in triples.items():
    for prefix, cmd in [('stack', [sys.argv[3], '-K', '-t', target]),
                        ('slot', [str(tmp / 'check_neg'), 'slots', target])]:
        asm, obj = (tmp / (prefix+'-'+target+suffix) for suffix in ('.s', '.o'))
        for path in (asm, obj):
            opts = (['--obj'] if path == obj else []) + ['-o', str(path), str(fixture)]
            subprocess.run(cmd + (opts if prefix == 'stack' else [str(path)]), check=True)
        if clang:
            ref = tmp / 'stack-ref.o'
            subprocess.run([clang, '--target='+triple, '-c', str(asm), '-o', str(ref)], check=True)
            assert code(obj) == code(ref), (target, prefix, 'text/object mismatch', asm.read_text())
        print('[PASS]', target, prefix, len(code(obj)), 'bytes, assembler:', clang or 'SKIPPED')
        parts = re.split(r'^_?'+prefix+r'_(\w+):\s*$', asm.read_text(), flags=re.M)
        bodies = dict(zip(parts[1::2], parts[2::2]))
        if prefix == 'stack':
            for name, op in [('wide', 'str'), ('byte', 'strb'), ('half', 'strh')]:
                body = bodies[name]
                if target != 'arm64_apple':
                    op = 'str'
                assert re.search(r'\b'+op+r'\s+w\d+, \[sp', body), body
                assert not re.search(r'\badd\s+x\d+, sp,', body), body
            assert re.search(r'\bstp\s+x\d+, xzr, \[sp', bodies['wide']), bodies['wide']
            for name in ('low', 'addr', 'lt', 'ge'):
                assert not re.search(r'\btbn?z\b', bodies[name]), bodies[name]
        else:
            for name, reg in [('w', 'w'), ('l', 'x'), ('far', 'x')]:
                body = bodies[name]
                scratch = 'x18' if target == 'arm64' else 'x17'
                base = scratch if name == 'far' else 'x29,'
                assert re.search(r'\bstr\s+'+reg+r'zr, \['+base, body), body
                assert not re.search(r'\bmov\s+[wx]17, #0\b|\bfmov\s+[ds]31', body), body
            assert re.search(r'\bstr\s+d31,', bodies['fp']), bodies['fp']
            assert re.search(r'\bstr\s+w17,', bodies['high']), bodies['high']

src.write_text(r'''
#include <stdint.h>
#include <stdlib.h>
#define FIRST uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f, uint64_t g, uint64_t h
struct pair { uint64_t first, second; };
char anchor;
void mark(void) {}
uint64_t check_wide(FIRST, uint64_t x, uint64_t zero, unsigned y) {
    if (x != a || zero || y != (unsigned)a) abort();
    return x + 1;
}
uint64_t check_byte(FIRST, unsigned char x) { return x; }
uint64_t check_half(FIRST, unsigned short x) { return x; }
uint64_t check_pair(FIRST, uint64_t x, struct pair pair, uint64_t zero) {
    if (x != a || pair.first != x || pair.second != x+1 || zero) abort();
    return pair.second;
}
extern uint64_t stack_wide(uint64_t), stack_byte(uint64_t), stack_half(uint64_t), stack_nested(uint64_t);
extern int stack_low(uint64_t), stack_addr(uintptr_t), stack_lt(double), stack_ge(double);
int main(void) {
    if (stack_wide(0x100012345ULL) != 0x100012346ULL || stack_nested(64) != 129) return 1;
    if (stack_byte(0x12345) != 0x45 || stack_half(0x12345) != 0x2345) return 2;
    if (!stack_low(0) || stack_low(1) || !stack_addr((uintptr_t)&anchor-1) || stack_addr((uintptr_t)&anchor)) return 3;
    if (!stack_lt(-1) || stack_lt(-0.) || stack_ge(-1) || !stack_ge(0.)) return 4;
    return 0;
}
''')
run_oracle(fixture, 'stack-')
print('[PASS] stack arguments and sign exclusions execution oracle')
if platform.machine().lower() in ('arm64', 'aarch64') or (shutil.which('aarch64-linux-gnu-gcc') and shutil.which('qemu-aarch64')):
    src.write_text(r'''
#include <stdint.h>
extern unsigned slot_w(uint64_t), slot_high(uint64_t);
extern uint64_t slot_l(uint64_t), slot_far(uint64_t), slot_fp(uint64_t);
int main(void) {
    return slot_w(-1) || slot_l(-1) || slot_far(-1) || slot_fp(-1) || slot_high(-1);
}
''')
    run_oracle(None, 'slot-')
    print('[PASS] slot copy execution oracle')
PY

# Custom 15/16/17-byte section names: COFF (arm64_win, amd64_win) must store
# exact NUL-terminated names without overflowing a 16-byte sectname field into
# flags (0x40='@') and must deduplicate repeated 16-byte section declarations.
# Mach-O (arm64_apple) keeps fixed 16-byte non-NUL-terminated sectname fields.
python3 - "$TMP" "$QBE" <<'PY'
import pathlib, struct, subprocess, sys

tmp = pathlib.Path(sys.argv[1])
qbe = sys.argv[2]

s15 = '.0123456789abcd'
s16 = '.0123456789abcde'
s17 = '.0123456789abcdef'
assert (len(s15), len(s16), len(s17)) == (15, 16, 17)

coff_ssa = tmp / 'coff_sec16.ssa'
coff_ssa.write_text(
    f'section "{s15}"\n'
    'export data $s15 = { w 1 }\n'
    f'section "{s16}"\n'
    'export data $s16_a = { w 2 }\n'
    f'section "{s16}"\n'
    'export data $s16_b = { w 3 }\n'
    f'section "{s17}"\n'
    'export data $s17 = { w 4 }\n'
)

def parse_coff(path, want_machine):
    data = path.read_bytes()
    machine, nsec, _ts, symtab_off, nsyms, opt_sz, _ch = struct.unpack_from('<HHIIIHH', data, 0)
    assert machine == want_machine, (path.name, hex(machine), hex(want_machine))
    strtab_off = symtab_off + nsyms * 18
    strtab_sz = struct.unpack_from('<I', data, strtab_off)[0]
    strtab = data[strtab_off:strtab_off + strtab_sz]
    def sec_name(raw8):
        if raw8.startswith(b'/'):
            off = int(raw8[1:].split(b'\0', 1)[0])
            return strtab[off:strtab.index(b'\0', off)]
        return raw8.rstrip(b'\0')
    def sym_name(raw8):
        if raw8[:4] == b'\0\0\0\0':
            off = struct.unpack_from('<I', raw8, 4)[0]
            return strtab[off:strtab.index(b'\0', off)]
        return raw8.rstrip(b'\0')
    secs = []
    for i in range(nsec):
        off = 20 + opt_sz + 40 * i
        secs.append(sec_name(data[off:off + 8]))
    sec_syms = []
    exp_syms = {}
    i = 0
    while i < nsyms:
        off = symtab_off + 18 * i
        name = sym_name(data[off:off + 8])
        val, sec_num, _typ, scl, naux = struct.unpack_from('<IhHBB', data, off + 8)
        if scl == 3 and naux == 1:
            sec_syms.append((sec_num, name))
        elif scl == 2:
            exp_syms[name] = (sec_num, val)
        i += 1 + naux
    return secs, sec_syms, exp_syms

want_secs = [s15.encode(), s16.encode(), s17.encode()]
for target, want_machine in (('arm64_win', 0xaa64), ('amd64_win', 0x8664)):
    obj = tmp / f'sec16_{target}.o'
    subprocess.run([qbe, '-K', '-t', target, '--obj', '-o', str(obj), str(coff_ssa)], check=True)
    secs, sec_syms, exp_syms = parse_coff(obj, want_machine)
    assert secs == want_secs, (target, secs, want_secs)
    assert sec_syms == [(1, want_secs[0]), (2, want_secs[1]), (3, want_secs[2])], (target, sec_syms)
    assert exp_syms[b's15'][0] == 1, (target, exp_syms)
    assert exp_syms[b's16_a'][0] == 2 and exp_syms[b's16_b'][0] == 2, (target, exp_syms)
    assert exp_syms[b's16_a'][1] != exp_syms[b's16_b'][1], (target, exp_syms)
    assert exp_syms[b's17'][0] == 3, (target, exp_syms)
    print('[PASS]', target, 'COFF custom section names 15/16/17B exact + 16B dedup')

macho_ssa = tmp / 'macho_sec16.ssa'
macho_ssa.write_text(
    f'section "__DATA,{s16}"\n'
    'export data $m16_a = { w 1 }\n'
    f'section "__DATA,{s16}"\n'
    'export data $m16_b = { w 2 }\n'
)
macho_obj = tmp / 'sec16_arm64_apple.o'
subprocess.run([qbe, '-K', '-t', 'arm64_apple', '--obj', '-o', str(macho_obj), str(macho_ssa)], check=True)
data = macho_obj.read_bytes()
assert data[:4] == b'\xcf\xfa\xed\xfe', data[:4]
ncmds = struct.unpack_from('<I', data, 16)[0]
p = 32
sect_idx = 0
matched_sects = []
symtab = None
for _ in range(ncmds):
    cmd, cmdsize = struct.unpack_from('<II', data, p)
    if cmd == 0x19:  # LC_SEGMENT_64
        nsects = struct.unpack_from('<I', data, p + 64)[0]
        for i in range(nsects):
            sect_idx += 1
            sec = p + 72 + 80 * i
            sectname = data[sec:sec + 16]
            segname = data[sec + 16:sec + 32].rstrip(b'\0')
            if sectname == s16.encode():
                assert segname == b'__DATA', (segname, sectname)
                matched_sects.append(sect_idx)
    elif cmd == 0x2:  # LC_SYMTAB
        symtab = struct.unpack_from('<IIII', data, p + 8)
    p += cmdsize
assert len(matched_sects) == 1, matched_sects
assert symtab is not None
symoff, nsyms, stroff, strsize = symtab
syms = {}
for i in range(nsyms):
    strx, n_type, n_sect, n_desc, n_value = struct.unpack_from('<IBBHQ', data, symoff + 16 * i)
    end = data.index(b'\0', stroff + strx)
    syms[data[stroff + strx:end]] = (n_sect, n_value)
assert syms[b'_m16_a'][0] == matched_sects[0] and syms[b'_m16_b'][0] == matched_sects[0], syms
assert syms[b'_m16_a'][1] != syms[b'_m16_b'][1], syms
print('[PASS] arm64_apple Mach-O 16B custom section name exact + dedup')
PY

python3 - "$QBE" "$TMP" <<'PY'
import pathlib, re, subprocess, sys
qbe, tmp = sys.argv[1], pathlib.Path(sys.argv[2])
ssa = tmp / 'volatile_relaxed.ssa'
ssa.write_text("""
export function w $anti_fwd_w(l %p, w %x) {
@start
	storevw %x, %p
	%r =w loadvuw %p
	ret %r
}
export function w $anti_fwd_h(l %p, w %x) {
@start
	storevh %x, %p
	%r =w loadvuh %p
	ret %r
}
export function w $clobber_esc_w() {
@start
	%s =l alloc4 4
	storew 11, %s
	%a =w loaduw %s
	storevw 22, %s
	%b =w loaduw %s
	%c =w add %a, %b
	ret %c
}
export function w $clobber_esc_h() {
@start
	%s =l alloc4 4
	storeh 11, %s
	%a =w loaduh %s
	storevh 22, %s
	%b =w loaduh %s
	%c =w add %a, %b
	ret %c
}
export function w $spin_w(l %p) {
@start
@l
	%v =w loadvuw %p
	%c =w ceqw %v, 0
	jnz %c, @l, @d
@d
	ret %v
}
export function w $spin_h(l %p) {
@start
@l
	%v =w loadvuh %p
	%c =w ceqw %v, 0
	jnz %c, @l, @d
@d
	ret %v
}
export function w $big_frame_vh_vw(w %x) {
@start
	%pad =l alloc8 17000
	%s =l alloc4 4
	storevh %x, %s
	%h =w loadvuh %s
	storevw %h, %s
	%w =w loadvuw %s
	call $use(l %pad)
	ret %w
}
""")
def fn_slice(txt, name, t):
    m = re.search(rf'^_?{re.escape(name)}:\s*\n(.*?)/\* end function {re.escape(name)} \*/', txt, re.M | re.S)
    assert m, (t, name, 'missing function slice', txt)
    return m.group(1)

def must_order(body, store_re, load_re, t, name):
    ms = re.search(store_re, body, re.M)
    assert ms, (t, name, 'missing store', store_re, body)
    ml = re.search(load_re, body[ms.end():], re.M)
    assert ml, (t, name, 'missing load after store', load_re, body)

def must_spin(body, load_re, br_re, t, name):
    mb = re.search(br_re, body, re.M)
    assert mb, (t, name, 'missing back-edge branch', br_re, body)
    lbl = mb.group(1)
    mlbl = re.search(rf'^{re.escape(lbl)}:\s*$', body[:mb.start()], re.M)
    assert mlbl, (t, name, 'missing loop label before branch', lbl, body)
    loop = body[mlbl.end():mb.start()]
    assert re.search(load_re, loop, re.M), (t, name, 'load hoisted out of spin loop', loop)

for t in ('amd64_sysv', 'amd64_apple', 'amd64_win', 'arm64', 'arm64_apple', 'arm64_win', 'rv64'):
    out_s = tmp / f'vol_{t}.s'
    subprocess.run([qbe, '-K', '-t', t, '-o', str(out_s), str(ssa)], check=True)
    txt = out_s.read_text()
    if t.startswith('amd64'):
        p_reg, w_reg, h_reg = ('%rcx', '%edx', '%dx') if t == 'amd64_win' else ('%rdi', '%esi', '%si')
        must_order(fn_slice(txt, 'anti_fwd_w', t), rf'\bmovl\s+{w_reg},\s*\({p_reg}\)', rf'\bmovl\s+\({p_reg}\),', t, 'anti_fwd_w')
        must_order(fn_slice(txt, 'anti_fwd_h', t), rf'\bmovw\s+{h_reg},\s*\({p_reg}\)', rf'\bmovzwl\s+\({p_reg}\),', t, 'anti_fwd_h')
        for fn, st, ld in [
            ('clobber_esc_w', r'\$22,\s*\S*\(%rsp\)', r'\bmovl\s+\S*\(%rsp\),'),
            ('clobber_esc_h', r'\$22,\s*\S*\(%rsp\)', r'\bmovzwl\s+\S*\(%rsp\),'),
        ]:
            b = fn_slice(txt, fn, t)
            must_order(b, st, ld, t, fn)
            assert not re.search(r'\bmovl\s+\$22,\s*%eax\b', b), (t, fn, 'folded to constant 22', b)
            assert re.search(r'\baddl\s+\$11,', b), (t, fn, 'missing add 11', b)
        must_spin(fn_slice(txt, 'spin_w', t), r'\bmovl\s+\(%[a-z0-9]+\),', r'\bjz\s+(\.?L[A-Za-z0-9_]+)\b', t, 'spin_w')
        must_spin(fn_slice(txt, 'spin_h', t), r'\bmovzwl\s+\(%[a-z0-9]+\),', r'\bjz\s+(\.?L[A-Za-z0-9_]+)\b', t, 'spin_h')
        bf = fn_slice(txt, 'big_frame_vh_vw', t)
        assert re.search(r'\bcallq?\s+_?use\b', bf), (t, 'big_frame_vh_vw', 'missing use(pad)', bf)
        assert 'movw' in bf and 'movzwl' in bf and 'movl' in bf, (t, 'big_frame_vh_vw', bf)
    elif t.startswith('arm64'):
        must_order(fn_slice(txt, 'anti_fwd_w', t), r'\bstr\s+w\d+,\s*\[x\d+\]', r'\bldr\s+w\d+,\s*\[x\d+\]', t, 'anti_fwd_w')
        must_order(fn_slice(txt, 'anti_fwd_h', t), r'\bstrh\s+w\d+,\s*\[x\d+\]', r'\bldrh\s+w\d+,\s*\[x\d+\]', t, 'anti_fwd_h')
        for fn, st, ld in [
            ('clobber_esc_w', r'#22\b[\s\S]*?\bstr\s+w\d+,\s*\[x29,', r'\bldr\s+w\d+,\s*\[x29,'),
            ('clobber_esc_h', r'#22\b[\s\S]*?\bstrh\s+w\d+,\s*\[x29,', r'\bldrh\s+w\d+,\s*\[x29,'),
        ]:
            b = fn_slice(txt, fn, t)
            must_order(b, st, ld, t, fn)
            assert not re.search(r'\bmov\s+w0,\s*#22\b\s*\n(?:\s*ldp\b.*\n)?\s*ret\b', b), (t, fn, 'folded to constant 22', b)
            assert re.search(r'\badd\s+w\d+,\s*w\d+,\s*#11\b', b), (t, fn, 'missing add 11', b)
        must_spin(fn_slice(txt, 'spin_w', t), r'\bldr\s+w\d+,\s*\[x\d+\]', r'\bcbz\s+w\d+,\s*(\.?L[A-Za-z0-9_]+)\b', t, 'spin_w')
        must_spin(fn_slice(txt, 'spin_h', t), r'\bldrh\s+w\d+,\s*\[x\d+\]', r'\bcbz\s+w\d+,\s*(\.?L[A-Za-z0-9_]+)\b', t, 'spin_h')
        bf = fn_slice(txt, 'big_frame_vh_vw', t)
        assert re.search(r'\bbl\s+_?use\b', bf), (t, 'big_frame_vh_vw', 'missing use(pad)', bf)
        assert re.search(r'\bstrh\s+w', bf) and re.search(r'\bldrh\s+w', bf) and re.search(r'\bstr\s+w', bf) and re.search(r'\bldr\s+w', bf), (t, 'big_frame_vh_vw', bf)
        big_reg = 'x18' if t == 'arm64' else 'x17'
        assert re.search(rf'\badd\s+{big_reg},\s*x29,\s*{big_reg}\b', bf), (t, 'big_frame_vh_vw', f'missing large-offset {big_reg} fixarg', bf)
    else:
        must_order(fn_slice(txt, 'anti_fwd_w', t), r'\bsw\s+a1,\s*0\(a0\)', r'\blw\s+a0,\s*0\(a0\)', t, 'anti_fwd_w')
        must_order(fn_slice(txt, 'anti_fwd_h', t), r'\bsh\s+a1,\s*0\(a0\)', r'\blhu\s+a0,\s*0\(a0\)', t, 'anti_fwd_h')
        for fn, st, ld in [
            ('clobber_esc_w', r'\bli\s+t\d+,\s*22\b[\s\S]*?\bsw\s+t\d+,\s*-?\d+\(fp\)', r'\blw\s+t\d+,\s*-?\d+\(fp\)'),
            ('clobber_esc_h', r'\bli\s+t\d+,\s*22\b[\s\S]*?\bsh\s+t\d+,\s*-?\d+\(fp\)', r'\blhu\s+t\d+,\s*-?\d+\(fp\)'),
        ]:
            b = fn_slice(txt, fn, t)
            must_order(b, st, ld, t, fn)
            assert not re.search(r'\bli\s+a0,\s*22\b', b), (t, fn, 'folded to constant 22', b)
            assert re.search(r'\baddw\s+a0,\s*t\d+,\s*11\b', b), (t, fn, 'missing add 11', b)
        must_spin(fn_slice(txt, 'spin_w', t), r'\blw\s+a0,\s*0\([a-z0-9]+\)', r'\bbnez\s+t\d+,\s*(\.?L[A-Za-z0-9_]+)\b', t, 'spin_w')
        must_spin(fn_slice(txt, 'spin_h', t), r'\blhu\s+a0,\s*0\([a-z0-9]+\)', r'\bbnez\s+t\d+,\s*(\.?L[A-Za-z0-9_]+)\b', t, 'spin_h')
        bf = fn_slice(txt, 'big_frame_vh_vw', t)
        assert re.search(r'\bcall\s+use\b', bf), (t, 'big_frame_vh_vw', 'missing use(pad)', bf)
        assert 'sh ' in bf and 'lhu ' in bf and 'sw ' in bf and 'lw ' in bf, (t, 'big_frame_vh_vw', bf)
    if t not in ('amd64_apple', 'rv64'):
        out_o = tmp / f'vol_{t}.o'
        subprocess.run([qbe, '-K', '-t', t, '--obj', '-o', str(out_o), str(ssa)], check=True)
        assert out_o.stat().st_size > 0
print('[PASS] volatile relaxed ops (storevh/storevw/loadvuh/loadvuw): 7 targets asm + 5 targets --obj under -K')
PY

# Loop backedge single-jump test: when neither successor is b->link and s1 is a
# backedge (s1->id <= b->id) while s2 is a forward exit (s2->id > b->id), swap
# so the conditional branch takes the backedge and jmp falls out to the exit.
# Covers amd64_sysv/amd64_win/arm64/arm64_apple (text + --obj under -K),
# Mach-O instruction decoding for arm64_apple, ELF objdump for amd64_sysv,
# integer + cbz/tbz + all float/NaN compares, forward-only negative control,
# and host execution oracle.
python3 - "$QBE" "$TMP" "$CC_BIN" <<'PY'
import pathlib, platform, re, shutil, struct, subprocess, sys

qbe, tmp, cc = sys.argv[1], pathlib.Path(sys.argv[2]), sys.argv[3]
ssa = tmp / 'loop_backedge_jump.ssa'
ssa.write_text("""
export function l $int_self_loop(l %p0, w %p1) {
@start
	%t0 =l alloc8 8
	%t1 =l alloc8 8
	%t2 =l alloc4 4
	storel %p0, %t0
	storel 0, %t1
	storew 0, %t2
	%t3 =w loadsw %t2
	%t4 =w csltw %t3, %p1
	jnz %t4, @wh_b_0, @wh_e_2
@wh_b_0
	%t5 =l loadl %t0
	%t6 =l mul %t5, 6364136223846793005
	%t7 =l add %t6, 1442695040888963407
	storel %t7, %t0
	%t10 =l shr %t7, 29
	%t11 =l loadl %t1
	%t12 =l xor %t11, %t10
	storel %t12, %t1
	%t13 =w loadsw %t2
	%t14 =w add %t13, 1
	storew %t14, %t2
	jmp @wh_c_1
@wh_c_1
	%t15 =w loadsw %t2
	%t16 =w csltw %t15, %p1
	jnz %t16, @wh_b_0, @wh_e_2
@wh_e_2
	%t17 =l loadl %t1
	ret %t17
}

export function w $int_two_blk_loop(w %start, w %n) {
@start
	%accp =l alloc4 4
	%ip =l alloc4 4
	storew 0, %accp
	storew %start, %ip
	%ok =w csltw %start, %n
	jnz %ok, @head, @exit
@head
	%i0 =w loadsw %ip
	%a0 =w loadsw %accp
	%a1 =w add %a0, %i0
	storew %a1, %accp
	%i1 =w add %i0, 1
	storew %i1, %ip
	jmp @latch
@latch
	%i2 =w loadsw %ip
	%c =w csltw %i2, %n
	jnz %c, @head, @exit
@exit
	%res =w loadsw %accp
	ret %res
}

export function w $int_uns_loop(w %start, w %n) {
@start
	%accp =l alloc4 4
	%ip =l alloc4 4
	storew 0, %accp
	storew %start, %ip
	%ok =w cultw %start, %n
	jnz %ok, @loop, @exit
@loop
	%i0 =w loadsw %ip
	%a0 =w loadsw %accp
	%a1 =w add %a0, %i0
	storew %a1, %accp
	%i1 =w add %i0, 1
	storew %i1, %ip
	jmp @latch
@latch
	%i2 =w loadsw %ip
	%c =w cultw %i2, %n
	jnz %c, @loop, @exit
@exit
	%res =w loadsw %accp
	ret %res
}

export function w $int_cbz_loop(w %x) {
@start
	%cp =l alloc4 4
	%vp =l alloc4 4
	storew 0, %cp
	storew %x, %vp
	jnz %x, @loop, @exit
@loop
	%v0 =w loadsw %vp
	%v1 =w sub %v0, 1
	storew %v1, %vp
	%c0 =w loadsw %cp
	%c1 =w add %c0, 1
	storew %c1, %cp
	jmp @latch
@latch
	%v2 =w loadsw %vp
	jnz %v2, @loop, @exit
@exit
	%res =w loadsw %cp
	ret %res
}

export function w $int_tbz_loop(w %mask) {
@start
	%cp =l alloc4 4
	%mp =l alloc4 4
	storew 0, %cp
	storew %mask, %mp
	%b0 =w and %mask, 1
	jnz %b0, @loop, @exit
@loop
	%m0 =w loadsw %mp
	%m1 =w shr %m0, 1
	storew %m1, %mp
	%c0 =w loadsw %cp
	%c1 =w add %c0, 1
	storew %c1, %cp
	jmp @latch
@latch
	%m2 =w loadsw %mp
	%b2 =w and %m2, 1
	jnz %b2, @loop, @exit
@exit
	%res =w loadsw %cp
	ret %res
}

export function w $fwd_only_ctrl(w %a, w %b, w %use_mid) {
@start
	jnz %use_mid, @cmp, @mid
@cmp
	%c =w csltw %a, %b
	jnz %c, @then, @else
@mid
	%r0 =w add %b, 99
	jnz %r0, @then, @else
@then
	%x =w add %a, 10
	ret %x
@else
	%y =w sub %b, 10
	ret %y
}

export function w $flt_gt_loop(d %x1, d %lim, w %enter) {
@start
	%cp =l alloc4 4
	%vp =l alloc8 8
	storew 0, %cp
	stored %x1, %vp
	jnz %enter, @loop, @exit
@loop
	%c0 =w loadsw %cp
	%c1 =w add %c0, 1
	storew %c1, %cp
	%v0 =d loadd %vp
	%v1 =d sub %v0, d_1.0
	stored %v1, %vp
	%cap =w csgew %c1, 16
	jnz %cap, @exit, @latch
@latch
	%v2 =d loadd %vp
	%ok2 =w cgtd %v2, %lim
	jnz %ok2, @loop, @exit
@exit
	%res =w loadsw %cp
	ret %res
}

export function w $flt_ge_loop(d %x1, d %lim, w %enter) {
@start
	%cp =l alloc4 4
	%vp =l alloc8 8
	storew 0, %cp
	stored %x1, %vp
	jnz %enter, @loop, @exit
@loop
	%c0 =w loadsw %cp
	%c1 =w add %c0, 1
	storew %c1, %cp
	%v0 =d loadd %vp
	%v1 =d sub %v0, d_1.0
	stored %v1, %vp
	%cap =w csgew %c1, 16
	jnz %cap, @exit, @latch
@latch
	%v2 =d loadd %vp
	%ok2 =w cged %v2, %lim
	jnz %ok2, @loop, @exit
@exit
	%res =w loadsw %cp
	ret %res
}

export function w $flt_lt_loop(d %x1, d %lim, w %enter) {
@start
	%cp =l alloc4 4
	%vp =l alloc8 8
	storew 0, %cp
	stored %x1, %vp
	jnz %enter, @loop, @exit
@loop
	%c0 =w loadsw %cp
	%c1 =w add %c0, 1
	storew %c1, %cp
	%v0 =d loadd %vp
	%v1 =d add %v0, d_1.0
	stored %v1, %vp
	%cap =w csgew %c1, 16
	jnz %cap, @exit, @latch
@latch
	%v2 =d loadd %vp
	%ok2 =w cltd %v2, %lim
	jnz %ok2, @loop, @exit
@exit
	%res =w loadsw %cp
	ret %res
}

export function w $flt_le_loop(d %x1, d %lim, w %enter) {
@start
	%cp =l alloc4 4
	%vp =l alloc8 8
	storew 0, %cp
	stored %x1, %vp
	jnz %enter, @loop, @exit
@loop
	%c0 =w loadsw %cp
	%c1 =w add %c0, 1
	storew %c1, %cp
	%v0 =d loadd %vp
	%v1 =d add %v0, d_1.0
	stored %v1, %vp
	%cap =w csgew %c1, 16
	jnz %cap, @exit, @latch
@latch
	%v2 =d loadd %vp
	%ok2 =w cled %v2, %lim
	jnz %ok2, @loop, @exit
@exit
	%res =w loadsw %cp
	ret %res
}

export function w $flt_o_latch(d %x1, d %lim, w %enter) {
@start
	%cp =l alloc4 4
	%vp =l alloc8 8
	storew 0, %cp
	stored %x1, %vp
	jnz %enter, @loop, @exit
@loop
	%c0 =w loadsw %cp
	%c1 =w add %c0, 1
	storew %c1, %cp
	%done =w csgew %c1, 4
	jnz %done, @exit, @latch
@latch
	%v2 =d loadd %vp
	%ok2 =w cod %v2, %lim
	jnz %ok2, @loop, @exit
@exit
	%res =w loadsw %cp
	ret %res
}

export function w $flt_uo_latch(d %x1, d %lim, w %enter) {
@start
	%cp =l alloc4 4
	%vp =l alloc8 8
	storew 0, %cp
	stored %x1, %vp
	jnz %enter, @loop, @exit
@loop
	%c0 =w loadsw %cp
	%c1 =w add %c0, 1
	storew %c1, %cp
	%done =w csgew %c1, 4
	jnz %done, @exit, @latch
@latch
	%v2 =d loadd %vp
	%ok2 =w cuod %v2, %lim
	jnz %ok2, @loop, @exit
@exit
	%res =w loadsw %cp
	ret %res
}

export function w $flt_eq_loop(d %x1, d %lim, w %enter) {
@start
	%cp =l alloc4 4
	storew 0, %cp
	jnz %enter, @loop, @exit
@loop
	%c0 =w loadsw %cp
	%c1 =w add %c0, 1
	storew %c1, %cp
	%done =w csgew %c1, 4
	jnz %done, @exit, @latch
@latch
	%ok2 =w ceqd %x1, %lim
	jnz %ok2, @loop, @exit
@exit
	%res =w loadsw %cp
	ret %res
}

export function w $flt_ne_loop(d %x1, d %lim, w %enter) {
@start
	%cp =l alloc4 4
	storew 0, %cp
	jnz %enter, @loop, @exit
@loop
	%c0 =w loadsw %cp
	%c1 =w add %c0, 1
	storew %c1, %cp
	%done =w csgew %c1, 4
	jnz %done, @exit, @latch
@latch
	%ok2 =w cned %x1, %lim
	jnz %ok2, @loop, @exit
@exit
	%res =w loadsw %cp
	ret %res
}
""")

def fn_slice(txt, name):
    m = re.search(rf'^_?{re.escape(name)}:\n(.*?)(?=\n(?:\.type |\.seh_endproc|/\* end function|\.globl |\.p2align 4\n_|\Z))', txt, re.M | re.S)
    assert m, (name, 'missing function slice')
    return m.group(1)

def check_asm_backedge(body, t, name):
    lines = [ln.strip() for ln in body.splitlines() if ln.strip()]
    lbl_pos = {}
    for idx, ln in enumerate(lines):
        m = re.match(r'^(\.?L(?:bb)?\d+):$', ln)
        if m:
            lbl_pos[m.group(1)] = idx
    found = 0
    matched_ops = []
    for idx in range(len(lines) - 1):
        ln0, ln1 = lines[idx], lines[idx + 1]
        if t.startswith('amd64'):
            m0 = re.match(r'^j(?!mp\b)[a-z]+\s+(\.?Lbb\d+)$', ln0)
            m1 = re.match(r'^jmp\s+(\.?Lbb\d+)$', ln1)
        else:
            m0 = re.match(r'^(?:b\.?[a-z]{2}|cbn?z|tbn?z)\s+(?:[^,]+,\s*)*(\.?L\d+)$', ln0)
            m1 = re.match(r'^b\s+(\.?L\d+)$', ln1)
        if m0 and m1:
            t_cond, t_uncond = m0.group(1), m1.group(1)
            if t_cond in lbl_pos and t_uncond in lbl_pos:
                p_cond, p_uncond = lbl_pos[t_cond], lbl_pos[t_uncond]
                assert not (p_uncond <= idx and p_cond > idx), (
                    f"{t} {name}: unswapped loop double-jump: {ln0} ; {ln1}\n{body}"
                )
                if p_cond <= idx and p_uncond > idx:
                    found += 1
                    matched_ops.append(ln0.split()[0])
    assert found >= 1, f"{t} {name}: expected swapped cond-backedge + fwd-jmp pair\n{body}"
    if not t.startswith('amd64'):
        if name == 'int_cbz_loop':
            assert any(op in ('cbz', 'cbnz') for op in matched_ops), f"{t} {name}: expected cbz/cbnz latch, got {matched_ops}\n{body}"
        elif name == 'int_tbz_loop':
            assert any(op in ('tbz', 'tbnz') for op in matched_ops), f"{t} {name}: expected tbz/tbnz latch, got {matched_ops}\n{body}"

def check_fwd_only_not_swapped(body, t):
    lines = [ln.strip() for ln in body.splitlines() if ln.strip()]
    lbl_pos = {}
    for idx, ln in enumerate(lines):
        m = re.match(r'^(\.?L(?:bb)?\d+):$', ln)
        if m:
            lbl_pos[m.group(1)] = idx
    found_unswapped = 0
    for idx in range(len(lines) - 1):
        ln0, ln1 = lines[idx], lines[idx + 1]
        if t.startswith('amd64'):
            m0 = re.match(r'^(j(?!mp\b)[a-z]+)\s+(\.?Lbb\d+)$', ln0)
            m1 = re.match(r'^jmp\s+(\.?Lbb\d+)$', ln1)
            cond_op = m0.group(1) if m0 else ''
            t_cond = m0.group(2) if m0 else ''
            expect_unswapped = ('jz', 'je')
        else:
            m0 = re.match(r'^(b\.?[a-z]{2}|cbn?z|tbn?z)\s+(?:[^,]+,\s*)*(\.?L\d+)$', ln0)
            m1 = re.match(r'^b\s+(\.?L\d+)$', ln1)
            cond_op = m0.group(1) if m0 else ''
            t_cond = m0.group(2) if m0 else ''
            expect_unswapped = ('cbz',)
        if m0 and m1 and t_cond in lbl_pos and m1.group(1) in lbl_pos:
            p_cond, p_uncond = lbl_pos[t_cond], lbl_pos[m1.group(1)]
            assert not (p_cond <= idx and p_uncond > idx), (
                f"{t} fwd_only_ctrl: unexpectedly emitted cond-backedge + fwd-jmp: {ln0} ; {ln1}\n{body}"
            )
            if p_cond > idx and p_uncond > p_cond and cond_op in expect_unswapped:
                found_unswapped += 1
    assert found_unswapped == 1, f"{t} fwd_only_ctrl: expected 1 unswapped non-adjacent forward pair\n{body}"

checked_fns = [
    'int_self_loop', 'int_two_blk_loop', 'int_uns_loop', 'int_cbz_loop', 'int_tbz_loop',
    'flt_gt_loop', 'flt_ge_loop', 'flt_lt_loop', 'flt_le_loop',
    'flt_o_latch', 'flt_uo_latch', 'flt_eq_loop', 'flt_ne_loop',
]
for t in ('amd64_sysv', 'amd64_win', 'arm64', 'arm64_apple'):
    out_s = tmp / f'lbj_{t}.s'
    subprocess.run([qbe, '-K', '-t', t, '-o', str(out_s), str(ssa)], check=True)
    txt = out_s.read_text()
    for fn in checked_fns:
        check_asm_backedge(fn_slice(txt, fn), t, fn)
    check_fwd_only_not_swapped(fn_slice(txt, 'fwd_only_ctrl'), t)
    out_o = tmp / f'lbj_{t}.o'
    subprocess.run([qbe, '-K', '-t', t, '--obj', '-o', str(out_o), str(ssa)], check=True)
    assert out_o.stat().st_size > 0

def sext(v, bits):
    return v - (1 << bits) if v & (1 << (bits - 1)) else v

def decode_arm64_cond_off(w):
    if (w & 0xff000010) == 0x54000000:
        return sext((w >> 5) & 0x7ffff, 19) * 4
    if (w & 0x7e000000) == 0x34000000:
        return sext((w >> 5) & 0x7ffff, 19) * 4
    if (w & 0x7e000000) == 0x36000000:
        return sext((w >> 5) & 0x3fff, 14) * 4
    return None

ARM64_LATCH_KIND = {
    'int_cbz_loop': (0x7e000000, 0x34000000),
    'int_tbz_loop': (0x7e000000, 0x36000000),
}

def check_arm64_words(words, label, fn):
    found = 0
    matched_words = []
    for i in range(len(words) - 1):
        co = decode_arm64_cond_off(words[i])
        if co is not None and (words[i + 1] & 0xfc000000) == 0x14000000:
            uo = sext(words[i + 1] & 0x03ffffff, 26) * 4
            assert not (uo <= 0 and co > 0), f"{label} --obj {fn}: unswapped double-jump at +{i*4:#x}"
            if co <= 0 and uo > 0:
                found += 1
                matched_words.append(words[i])
    assert found >= 1, f"{label} --obj {fn}: expected cond-backedge + fwd-b pair"
    if fn in ARM64_LATCH_KIND:
        mask, val = ARM64_LATCH_KIND[fn]
        assert any((w & mask) == val for w in matched_words), (
            f"{label} --obj {fn}: expected opcode (w & {mask:#x}) == {val:#x}, got {[hex(w) for w in matched_words]}"
        )

def check_macho_backedge(obj_path, fn_names):
    data = obj_path.read_bytes()
    assert data[:4] == b'\xcf\xfa\xed\xfe'
    ncmds = struct.unpack_from('<I', data, 16)[0]
    p, sect_idx, text_secs, symtab = 32, 0, {}, None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from('<II', data, p)
        if cmd == 0x19:
            nsects = struct.unpack_from('<I', data, p + 64)[0]
            for i in range(nsects):
                sect_idx += 1
                sec = p + 72 + 80 * i
                segname = data[sec + 16:sec + 32].rstrip(b'\0')
                addr, size, offset = struct.unpack_from('<QQI', data, sec + 32)
                if segname == b'__TEXT':
                    text_secs[sect_idx] = (addr, offset, size)
        elif cmd == 0x2:
            symtab = struct.unpack_from('<IIII', data, p + 8)
        p += cmdsize
    symoff, nsyms, stroff, _ = symtab
    sec_addrs = {idx: set() for idx in text_secs}
    syms = {}
    for i in range(nsyms):
        strx, n_type, n_sect, _, n_value = struct.unpack_from('<IBBHQ', data, symoff + 16 * i)
        if (n_type & 0xe0) != 0 or (n_type & 0x0e) != 0x0e or n_sect not in text_secs:
            continue
        end = data.index(b'\0', stroff + strx)
        name = data[stroff + strx:end].decode()
        sec_addrs[n_sect].add(n_value)
        syms[name] = (n_sect, n_value)
    sec_sorted = {idx: sorted(addrs) for idx, addrs in sec_addrs.items()}
    for fn in fn_names:
        n_sect, n_value = syms['_' + fn]
        sec_addr, sec_off, sec_sz = text_secs[n_sect]
        addrs = sec_sorted[n_sect]
        pos = addrs.index(n_value)
        start = n_value - sec_addr
        end = (addrs[pos + 1] - sec_addr) if pos + 1 < len(addrs) else sec_sz
        assert 0 <= start < end <= sec_sz and (end - start) % 4 == 0, (fn, start, end, sec_sz)
        words = struct.unpack_from(f'<{(end - start) // 4}I', data, sec_off + start)
        check_arm64_words(words, 'arm64_apple', fn)

def check_elf_arm64_backedge(obj_path, fn_names):
    data = obj_path.read_bytes()
    assert data[:4] == b'\x7fELF' and data[4] == 2 and data[5] == 1
    e_shoff = struct.unpack_from('<Q', data, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from('<HHH', data, 58)
    secs = []
    for i in range(e_shnum):
        sh = e_shoff + i * e_shentsize
        sh_name, sh_type, sh_flags, _, sh_offset, sh_size, sh_link, _, _, sh_entsize = struct.unpack_from('<IIQQQQIIQQ', data, sh)
        secs.append((sh_name, sh_type, sh_flags, sh_offset, sh_size, sh_link, sh_entsize))
    syms = {}
    for _, sh_type, _, sh_offset, sh_size, sh_link, sh_entsize in secs:
        if sh_type == 2:  # SHT_SYMTAB
            str_off = secs[sh_link][3]
            for pos in range(sh_offset, sh_offset + sh_size, sh_entsize):
                st_name, _, _, st_shndx, st_value, st_size = struct.unpack_from('<IBBHQQ', data, pos)
                if st_name and 0 < st_shndx < len(secs) and (secs[st_shndx][2] & 0x4):
                    end = data.index(b'\0', str_off + st_name)
                    syms[data[str_off + st_name:end].decode()] = (st_shndx, st_value, st_size)
    for fn in fn_names:
        shndx, val, sz = syms[fn]
        sec_off, sec_sz = secs[shndx][3], secs[shndx][4]
        span = sz if sz else sec_sz - val
        assert span > 0 and span % 4 == 0, (fn, span)
        words = struct.unpack_from(f'<{span // 4}I', data, sec_off + val)
        check_arm64_words(words, 'arm64', fn)

check_macho_backedge(tmp / 'lbj_arm64_apple.o', checked_fns)
check_elf_arm64_backedge(tmp / 'lbj_arm64.o', checked_fns)

mach = platform.machine().lower()
is_linux = sys.platform.startswith('linux')
is_darwin = sys.platform == 'darwin'
host_obj = None
if is_linux and mach in ('x86_64', 'amd64'):
    host_obj = tmp / 'lbj_amd64_sysv.o'
    if shutil.which('objdump'):
        od = subprocess.check_output(['objdump', '-d', str(host_obj)], text=True)
        for fn in checked_fns:
            m = re.search(rf'^[0-9a-f]+ <{re.escape(fn)}>:\n(.*?)(?=\n[0-9a-f]+ <|\Z)', od, re.M | re.S)
            assert m, fn
            insns = []
            for ln in m.group(1).splitlines():
                ps = ln.split('\t')
                if len(ps) >= 3:
                    pc = int(ps[0].strip().rstrip(':'), 16)
                    op = ps[2].split()
                    tgt = None
                    if op and op[0].startswith('j') and len(op) >= 2:
                        try:
                            tgt = int(op[1], 16)
                        except ValueError:
                            pass
                    insns.append((pc, op[0] if op else '', tgt))
            found = 0
            for i in range(len(insns) - 1):
                pc0, op0, t0 = insns[i]
                pc1, op1, t1 = insns[i + 1]
                if op0.startswith('j') and op0 != 'jmp' and op1 == 'jmp' and t0 is not None and t1 is not None:
                    assert not (t1 <= pc1 and t0 > pc0), f"amd64_sysv --obj {fn}: unswapped {op0} {t0:#x}; jmp {t1:#x}"
                    if t0 <= pc0 and t1 > pc1:
                        found += 1
            assert found >= 1, f"amd64_sysv --obj {fn}: expected cond-backedge + fwd-jmp pair"
elif is_linux and mach in ('aarch64', 'arm64'):
    host_obj = tmp / 'lbj_arm64.o'
elif is_darwin and mach in ('arm64', 'aarch64'):
    host_obj = tmp / 'lbj_arm64_apple.o'

if host_obj is None:
    print(f'[PASS] loop_backedge_jump: amd64_sysv/amd64_win/arm64/arm64_apple (-K, text + --obj), Mach-O + ARM64 ELF decode (oracle skipped on {sys.platform}/{mach})')
else:
    drv = tmp / 'lbj_drv.c'
    drv.write_text("""
#include <math.h>
#include <stdint.h>

extern uint64_t int_self_loop(uint64_t seed, int32_t n);
extern int32_t int_two_blk_loop(int32_t start, int32_t n);
extern int32_t int_uns_loop(uint32_t start, uint32_t n);
extern int32_t int_cbz_loop(int32_t x);
extern int32_t int_tbz_loop(uint32_t mask);
extern int32_t fwd_only_ctrl(int32_t a, int32_t b, int32_t use_mid);
extern int32_t flt_gt_loop(double x1, double lim, int32_t enter);
extern int32_t flt_ge_loop(double x1, double lim, int32_t enter);
extern int32_t flt_lt_loop(double x1, double lim, int32_t enter);
extern int32_t flt_le_loop(double x1, double lim, int32_t enter);
extern int32_t flt_o_latch(double x1, double lim, int32_t enter);
extern int32_t flt_uo_latch(double x1, double lim, int32_t enter);
extern int32_t flt_eq_loop(double x1, double lim, int32_t enter);
extern int32_t flt_ne_loop(double x1, double lim, int32_t enter);

static uint64_t ref_self(uint64_t x, int32_t n) {
    if (n <= 0) return 0;
    uint64_t a = 0;
    for (int32_t i = 0; i < n; i++) {
        x = x * 6364136223846793005ULL + 1442695040888963407ULL;
        a ^= x >> 29;
    }
    return a;
}

int main(void) {
    if (int_self_loop(7, 0) != 0 || int_self_loop(7, -3) != 0) return 1;
    if (int_self_loop(7, 100) != ref_self(7, 100)) return 2;
    if (int_two_blk_loop(0, 0) != 0 || int_two_blk_loop(2, 6) != 14) return 3;
    if (int_uns_loop(5, 5) != 0 || int_uns_loop(0, 4) != 6) return 4;
    if (int_cbz_loop(0) != 0 || int_cbz_loop(5) != 5) return 5;
    if (int_tbz_loop(0) != 0 || int_tbz_loop(0x1f) != 5 || int_tbz_loop(0x11) != 1) return 6;
    if (fwd_only_ctrl(5, -99, 0) != -109 || fwd_only_ctrl(5, 0, 0) != 15) return 7;
    if (fwd_only_ctrl(1, 2, 1) != 11 || fwd_only_ctrl(5, 2, 1) != -8) return 8;
    if (flt_gt_loop(4.5, 1.0, 0) != 0 || flt_gt_loop(4.5, 1.0, 1) != 4 || flt_gt_loop(1.5, 1.0, 1) != 1) return 9;
    if (flt_ge_loop(4.0, 1.0, 0) != 0 || flt_ge_loop(4.0, 1.0, 1) != 4 || flt_ge_loop(1.5, 1.0, 1) != 1) return 10;
    if (flt_lt_loop(-0.5, 3.0, 0) != 0 || flt_lt_loop(-0.5, 3.0, 1) != 4 || flt_lt_loop(2.5, 3.0, 1) != 1) return 11;
    if (flt_le_loop(-1.0, 3.0, 0) != 0 || flt_le_loop(-1.0, 3.0, 1) != 5 || flt_le_loop(2.5, 3.0, 1) != 1) return 12;
    double qnan = NAN, pinf = INFINITY, ninf = -INFINITY;
    if (flt_gt_loop(qnan, 0.0, 1) != 1 || flt_gt_loop(0.0, qnan, 1) != 1) return 13;
    if (flt_ge_loop(qnan, 0.0, 1) != 1 || flt_ge_loop(0.0, qnan, 1) != 1) return 14;
    if (flt_lt_loop(qnan, 0.0, 1) != 1 || flt_lt_loop(0.0, qnan, 1) != 1) return 15;
    if (flt_le_loop(qnan, 0.0, 1) != 1 || flt_le_loop(0.0, qnan, 1) != 1) return 16;
    if (flt_gt_loop(ninf, 0.0, 1) != 1 || flt_lt_loop(pinf, 0.0, 1) != 1) return 17;
    if (flt_gt_loop(1.0, -0.0, 1) != 1 || flt_lt_loop(-1.0, 0.0, 1) != 1) return 18;
    if (flt_o_latch(qnan, 0.0, 1) != 1 || flt_o_latch(0.0, 1.0, 1) != 4) return 19;
    if (flt_uo_latch(0.0, 1.0, 1) != 1 || flt_uo_latch(qnan, 1.0, 1) != 4) return 20;
    if (flt_eq_loop(qnan, qnan, 1) != 1 || flt_eq_loop(0.0, -0.0, 1) != 4) return 21;
    if (flt_ne_loop(qnan, qnan, 1) != 4 || flt_ne_loop(0.0, -0.0, 1) != 1) return 22;
    return 0;
}
""")
    exe = tmp / 'lbj_run'
    subprocess.run([cc, str(host_obj), str(drv), '-lm', '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True, timeout=5)
    print(f'[PASS] loop_backedge_jump: amd64_sysv/amd64_win/arm64/arm64_apple (-K, text + --obj), Mach-O + ELF decode, host oracle ({host_obj.name})')
PY

# selmask (ifopt.c) and clz-fold (amd64/isel.c):
# verify -K text + --obj across targets, exact instruction shapes (0 setcc/cset/xor/sub),
# negative controls (multi-use, wrong const, reversed sub, dirty-high cnew->Kl, rv64 untouched),
# and host execution oracle over boundary inputs.
python3 - "$DIR/selmask_clz_fold.ssa" "$TMP" "$QBE" "$CC_BIN" <<'PY'
import pathlib, platform, re, subprocess, sys

fix, tmp_s, qbe, cc = sys.argv[1:]
tmp = pathlib.Path(tmp_s)

def parse_fns(asm_text):
    fns = {}
    cur = None
    body = []
    for raw in asm_text.splitlines():
        m = re.match(r'^_?((?:sm|clz)_[a-z0-9_]+|clz(?:32|64)_[a-z0-9_]+):$', raw)
        if m:
            cur = m.group(1)
            body = []
            continue
        if cur is not None:
            if raw.startswith('/* end function'):
                fns[cur] = body
                cur = None
                continue
            s = raw.strip()
            if s and not s.startswith('.') and not s.startswith('//') and not s.startswith('#'):
                body.append(s)
    return fns

def mnems(lines):
    out = []
    for l in lines:
        if l.endswith(':'):
            continue
        out.append(l.split()[0])
    return out

objs = {}
for t in ('amd64_sysv', 'amd64_win', 'arm64', 'arm64_apple', 'arm64_win', 'rv64'):
    s_path = tmp / f'smclz_{t}.s'
    subprocess.run([qbe, '-K', '-t', t, '-o', str(s_path), fix], check=True)
    if t != 'rv64':
        o_path = tmp / f'smclz_{t}.o'
        subprocess.run([qbe, '-K', '-t', t, '--obj', '-o', str(o_path), fix], check=True)
        objs[t] = o_path
    fns = parse_fns(s_path.read_text())
    if t.startswith('amd64'):
        for nm in ('sm_ptr_off', 'sm_ptr_off4', 'sm_ptr_off_neg4', 'sm_ptr_off_rev', 'sm_w_cnew'):
            ms = mnems(fns[nm])
            assert any(m.startswith('cmov') for m in ms), (t, nm, fns[nm])
            assert not any(m.startswith('set') or m.startswith('and') or m.startswith('xor') for m in ms), (t, nm, fns[nm])
            assert len(ms) == 4, (t, nm, fns[nm])  # lea/add + test + cmov + ret
        for nm in ('sm_cltl', 'sm_ceql', 'sm_extuw', 'sm_extsw', 'sm_neg', 'sm_store_gap', 'sm_cnew_kl_dirty', 'sm_big_cbits', 'sm_other_eq_p'):
            ms = mnems(fns[nm])
            assert any(m.startswith('cmov') for m in ms), (t, nm, fns[nm])
            assert not any(m.startswith('set') or m.startswith('and') for m in ms), (t, nm, fns[nm])
        msc = mnems(fns['sm_chained_in_blk'])
        assert sum(m.startswith('cmov') for m in msc) == 2 and not any(m.startswith('set') or m.startswith('and') for m in msc), (t, msc)
        ms2 = mnems(fns['sm_two_in_blk'])
        assert sum(m.startswith('cmov') for m in ms2) == 2 and not any(m.startswith('set') for m in ms2), (t, ms2)
        for nm in ('sm_neg_mask_multi', 'sm_neg_cmp_multi', 'sm_neg_ext_multi', 'sm_neg_sub1', 'sm_neg_caddr'):
            ms = mnems(fns[nm])
            assert any(m.startswith('set') for m in ms) and any(m.startswith('and') for m in ms), (t, nm, fns[nm])
        for nm in ('clz32_xor31', 'clz32_xor31_rev', 'clz32_sub31', 'clz64_xor63', 'clz64_sub63', 'clz64_w_xor63', 'clz64_w_sub63'):
            ms = mnems(fns[nm])
            assert any(m.startswith('bsr') for m in ms) and any(m == 'cmovnz' for m in ms), (t, nm, fns[nm])
            assert not any(m.startswith('xor') or m.startswith('sub') for m in ms), (t, nm, fns[nm])
            assert len(ms) == 4, (t, nm, fns[nm])  # mov + bsr + cmovnz + ret
        for nm in ('clz32_neg_multi', 'clz32_neg_xor30', 'clz64_w_neg_xor31', 'clz64_neg_xor31'):
            assert any(m.startswith('xor') for m in mnems(fns[nm])), (t, nm, fns[nm])
        for nm in ('clz32_neg_sub_rev', 'clz32_neg_sub_multi'):
            assert any(m.startswith('sub') for m in mnems(fns[nm])), (t, nm, fns[nm])
        for nm, want_op in (
            ('clz32_neg_add31', ('add', 'lea')), ('clz32_neg_mul31', ('imul',)),
            ('clz32_neg_and31', ('and',)), ('clz32_neg_or31', ('or',)),
            ('clz64_neg_add63', ('add', 'lea')), ('clz64_neg_mul63', ('imul',)),
            ('clz64_neg_and63', ('and',)), ('clz64_neg_or63', ('or',)),
            ('clz64_w_neg_add63', ('add', 'lea')), ('clz64_w_neg_mul63', ('imul',)),
            ('clz64_w_neg_and63', ('and',)), ('clz64_w_neg_or63', ('or',)),
        ):
            ms = mnems(fns[nm])
            assert any(m.startswith(want_op) for m in ms) and any(m.startswith('xor') for m in ms), (t, nm, fns[nm])
        for nm in (
            'clz32_xor31_jnz', 'clz32_sub31_jnz',
            'clz64_w_dir_xor63_jnz', 'clz64_w_cpy_xor63_jnz',
            'clz64_w_dir_sub63_jnz', 'clz64_w_cpy_sub63_jnz',
            'clz32_xor31_gap_jnz', 'clz32_sub31_gap_jnz',
            'clz64_w_dir_xor63_gap_jnz', 'clz64_w_cpy_xor63_gap_jnz',
            'clz64_w_dir_sub63_gap_jnz', 'clz64_w_cpy_sub63_gap_jnz',
            'clz32_xor31_deadcpy_jnz',
        ):
            ms = mnems(fns[nm])
            assert any(m.startswith('bsr') for m in ms) and any(m == 'cmovnz' for m in ms), (t, nm, fns[nm])
            assert any(m.startswith('test') for m in ms), (t, nm, fns[nm])
            assert not any(('$31' in l or '$63' in l) and l.lstrip().startswith('xor') for l in fns[nm]), (t, nm, fns[nm])
            assert not any(('$31' in l or '$63' in l) and l.lstrip().startswith('sub') for l in fns[nm]), (t, nm, fns[nm])
        for nm in (
            'clz32_xor31_sel', 'clz32_sub31_sel',
            'clz64_w_dir_xor63_sel', 'clz64_w_cpy_xor63_sel',
            'clz64_w_dir_sub63_sel', 'clz64_w_cpy_sub63_sel',
        ):
            ms = mnems(fns[nm])
            assert any(m.startswith('bsr') for m in ms) and any(m.startswith('test') for m in ms), (t, nm, fns[nm])
            assert not any(('$31' in l or '$63' in l) and (l.lstrip().startswith('xor') or l.lstrip().startswith('sub')) for l in fns[nm]), (t, nm, fns[nm])
            assert sum(m.startswith('cmov') for m in ms) >= 2, (t, nm, fns[nm])
        for nm in ('clz32_call_store_xor31', 'clz32_call_store_sub31', 'clz64_w_call_store_xor63', 'clz64_w_call_store_sub63'):
            ms = mnems(fns[nm])
            assert any(m.startswith('call') for m in ms) and any(m.startswith('bsr') for m in ms) and any(m == 'cmovnz' for m in ms), (t, nm, fns[nm])
            assert not any(('$31' in l or '$63' in l) and (l.lstrip().startswith('xor') or l.lstrip().startswith('sub')) for l in fns[nm]), (t, nm, fns[nm])
        assert not any(l.startswith('set') for l in fns['sm_clz_loop']), (t, 'sm_clz_loop', fns['sm_clz_loop'])
        assert not any('$31' in l and l.startswith('xor') for l in fns['sm_clz_loop']), (t, 'sm_clz_loop', fns['sm_clz_loop'])
    elif t.startswith('arm64'):
        want_len = {'arm64_apple': 4, 'arm64': 5, 'arm64_win': 7}[t]
        for nm in ('sm_ptr_off', 'sm_ptr_off4', 'sm_ptr_off_neg4', 'sm_ptr_off_rev', 'sm_w_cnew'):
            ms = mnems(fns[nm])
            assert 'csel' in ms and 'cset' not in ms and 'and' not in ms, (t, nm, fns[nm])
            assert len(ms) == want_len, (t, nm, fns[nm])  # add/sub + cmp + csel + ret (+ BTI / win64 frame)
        for nm in ('sm_cltl', 'sm_ceql', 'sm_extuw', 'sm_extsw', 'sm_neg', 'sm_store_gap', 'sm_cnew_kl_dirty', 'sm_big_cbits', 'sm_other_eq_p'):
            ms = mnems(fns[nm])
            assert 'csel' in ms and 'cset' not in ms and 'and' not in ms, (t, nm, fns[nm])
        msc = mnems(fns['sm_chained_in_blk'])
        assert msc.count('csel') == 2 and 'cset' not in msc and 'and' not in msc, (t, msc)
        ms2 = mnems(fns['sm_two_in_blk'])
        assert ms2.count('csel') == 2 and 'cset' not in ms2, (t, ms2)
        for nm in ('sm_neg_mask_multi', 'sm_neg_cmp_multi', 'sm_neg_ext_multi', 'sm_neg_sub1', 'sm_neg_caddr'):
            ms = mnems(fns[nm])
            assert 'cset' in ms and 'and' in ms, (t, nm, fns[nm])
        msl = mnems(fns['sm_clz_loop'])
        assert 'csel' in msl and 'cset' not in msl, (t, 'sm_clz_loop', fns['sm_clz_loop'])
    else:  # rv64 must stay untouched by selmask (T.cansel == 0)
        for nm in ('sm_ptr_off', 'sm_ptr_off4', 'sm_cltl', 'sm_extuw', 'sm_neg'):
            assert 'and' in mnems(fns[nm]), (t, nm, fns[nm])

sysname = platform.system().lower()
mach = platform.machine().lower()
host_obj = None
if sysname == 'linux' and mach in ('x86_64', 'amd64'):
    host_obj = objs['amd64_sysv']
elif sysname == 'linux' and mach in ('aarch64', 'arm64'):
    host_obj = objs['arm64']
elif sysname == 'darwin' and mach in ('arm64', 'aarch64'):
    host_obj = objs['arm64_apple']

if host_obj is None:
    print('[PASS] selmask_clz_fold: 6 targets (-K, text + --obj), asm & negative controls (host oracle skipped)')
else:
    drv = tmp / 'smclz_drv.c'
    drv.write_text("""
#include <stdint.h>
#include <stdio.h>

extern int64_t sm_ptr_off(int64_t p, int64_t off);
extern int64_t sm_ptr_off4(int64_t p);
extern int64_t sm_ptr_off_neg4(int64_t p);
extern int64_t sm_ptr_off_rev(int64_t p, int64_t off);
extern int32_t sm_w_cnew(int32_t p, int32_t off);
extern int64_t sm_cltl(int64_t x, int64_t a, int64_t b);
extern int64_t sm_ceql(int64_t x, int64_t a, int64_t b);
extern int64_t sm_extuw(int64_t x, int32_t a, int32_t b);
extern int64_t sm_extsw(int64_t x, int32_t a, int32_t b);
extern int64_t sm_neg(int64_t x, int64_t a, int64_t b);
extern int64_t sm_two_in_blk(int64_t p1, int64_t p2, int64_t off);
extern int64_t sm_cnew_kl_dirty(int64_t p, int64_t x);
extern int64_t sm_store_gap(int64_t p, int64_t off, int64_t *out);
extern int64_t sm_neg_mask_multi(int64_t p, int64_t off);
extern int64_t sm_neg_cmp_multi(int64_t p, int64_t off);
extern int64_t sm_neg_ext_multi(int64_t x, int32_t a, int32_t b);
extern int64_t sm_neg_sub1(int64_t x, int64_t a, int64_t b);
extern int32_t clz32_xor31(uint32_t x);
extern int32_t clz32_xor31_rev(uint32_t x);
extern int32_t clz32_sub31(uint32_t x);
extern int64_t clz64_xor63(uint64_t x);
extern int64_t clz64_sub63(uint64_t x);
extern int32_t clz64_w_xor63(uint64_t x);
extern int32_t clz64_w_sub63(uint64_t x);
extern int32_t clz32_neg_multi(uint32_t x);
extern int32_t clz32_neg_xor30(uint32_t x);
extern int32_t clz32_neg_sub_rev(uint32_t x);
extern int32_t clz64_w_neg_xor31(uint64_t x);
extern int64_t clz64_neg_xor31(uint64_t x);
extern int32_t clz32_neg_sub_multi(uint32_t x);
extern int32_t sm_clz_loop(const uint32_t *base, int32_t n);
extern int64_t sm_glb[4];
extern int64_t sm_big_cbits(int64_t a, int64_t b);
extern int64_t sm_other_eq_p(int64_t p);
extern int64_t sm_chained_in_blk(int64_t x, int64_t a, int64_t b);
extern int64_t sm_neg_caddr(int64_t a, int64_t b);
extern int32_t clz32_neg_add31(uint32_t x);
extern int32_t clz32_neg_mul31(uint32_t x);
extern int32_t clz32_neg_and31(uint32_t x);
extern int32_t clz32_neg_or31(uint32_t x);
extern int64_t clz64_neg_add63(uint64_t x);
extern int64_t clz64_neg_mul63(uint64_t x);
extern int64_t clz64_neg_and63(uint64_t x);
extern int64_t clz64_neg_or63(uint64_t x);
extern int32_t clz64_w_neg_add63(uint64_t x);
extern int32_t clz64_w_neg_mul63(uint64_t x);
extern int32_t clz64_w_neg_and63(uint64_t x);
extern int32_t clz64_w_neg_or63(uint64_t x);
extern int32_t clz32_xor31_jnz(uint32_t x);
extern int32_t clz32_sub31_jnz(uint32_t x);
extern int32_t clz64_w_dir_xor63_jnz(uint64_t x);
extern int32_t clz64_w_cpy_xor63_jnz(uint64_t x);
extern int32_t clz64_w_dir_sub63_jnz(uint64_t x);
extern int32_t clz64_w_cpy_sub63_jnz(uint64_t x);
extern int32_t clz32_xor31_gap_jnz(uint32_t x, int32_t *out);
extern int32_t clz32_sub31_gap_jnz(uint32_t x, int32_t *out);
extern int32_t clz64_w_dir_xor63_gap_jnz(uint64_t x, int32_t *out);
extern int32_t clz64_w_cpy_xor63_gap_jnz(uint64_t x, int32_t *out);
extern int32_t clz64_w_dir_sub63_gap_jnz(uint64_t x, int32_t *out);
extern int32_t clz64_w_cpy_sub63_gap_jnz(uint64_t x, int32_t *out);
extern int32_t clz32_xor31_deadcpy_jnz(uint32_t x);
extern int32_t clz32_xor31_sel(uint32_t x, int32_t a, int32_t b);
extern int32_t clz32_sub31_sel(uint32_t x, int32_t a, int32_t b);
extern int32_t clz64_w_dir_xor63_sel(uint64_t x, int32_t a, int32_t b);
extern int32_t clz64_w_cpy_xor63_sel(uint64_t x, int32_t a, int32_t b);
extern int32_t clz64_w_dir_sub63_sel(uint64_t x, int32_t a, int32_t b);
extern int32_t clz64_w_cpy_sub63_sel(uint64_t x, int32_t a, int32_t b);
extern int32_t clz32_con0_xor31(void);
extern int32_t clz32_con1_sub31(void);
extern int64_t clz64_con_big_xor63(void);
extern int64_t clz64_con_big_sub63(void);
extern int32_t clz32_call_store_xor31(uint32_t x, int32_t *out);
extern int32_t clz32_call_store_sub31(uint32_t x, int32_t *out);
extern int32_t clz64_w_call_store_xor63(uint64_t x, int32_t *out);
extern int32_t clz64_w_call_store_sub63(uint64_t x, int32_t *out);

static int32_t ref_clz32(uint32_t x) { return x ? __builtin_clz(x) : 32; }
static int32_t ref_clz64(uint64_t x) { return x ? __builtin_clzll(x) : 64; }

int main(void) {
    int64_t ps[] = {0, 0x1000, -16, 0x100000000LL};
    int64_t offs[] = {0, 4, -4, 32};
    for (int i = 0; i < 4; i++) {
        int64_t p = ps[i];
        if (sm_ptr_off4(p) != (p ? p + 4 : 0)) return 1;
        if (sm_ptr_off_neg4(p) != (p ? p - 4 : 0)) return 2;
        if (sm_cnew_kl_dirty(p, p) != ((uint32_t)p ? p : 0)) return 3;
        for (int j = 0; j < 4; j++) {
            int64_t o = offs[j];
            int64_t want = p ? p + o : 0;
            int64_t out = -1;
            if (sm_ptr_off(p, o) != want) return 4;
            if (sm_ptr_off_rev(p, o) != want) return 5;
            if (sm_store_gap(p, o, &out) != want || out != o) return 6;
            if (sm_neg_mask_multi(p, o) != want + (p ? -1 : 0)) return 7;
            if (sm_neg_cmp_multi(p, o) != want + (p ? 1 : 0)) return 8;
        }
    }
    int32_t wps[] = {0, 1, -1, 0x7fffffff};
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++)
            if (sm_w_cnew(wps[i], (int32_t)offs[j]) != (wps[i] ? (int32_t)(wps[i] + offs[j]) : 0)) return 9;
    int64_t xs[] = {0x123456789abcdef0LL, -5, 0};
    int64_t as[] = {-5, 0, 5};
    for (int i = 0; i < 3; i++) {
        for (int a = 0; a < 3; a++) {
            for (int b = 0; b < 3; b++) {
                int64_t x = xs[i], va = as[a], vb = as[b];
                if (sm_cltl(x, va, vb) != (va < vb ? x : 0)) return 10;
                if (sm_ceql(x, va, vb) != (va == vb ? x : 0)) return 11;
                if (sm_extuw(x, (int32_t)va, (int32_t)vb) != (va != vb ? x : 0)) return 12;
                if (sm_extsw(x, (int32_t)va, (int32_t)vb) != (va != vb ? x : 0)) return 13;
                if (sm_neg(x, va, vb) != (va == vb ? x : 0)) return 14;
                if (sm_neg_ext_multi(x, (int32_t)va, (int32_t)vb) != ((va != vb ? x : 0) + (va != vb ? 1 : 0))) return 15;
                if (sm_neg_sub1(x, va, vb) != (x & (1 - (va < vb ? 1 : 0)))) return 16;
            }
        }
    }
    if (sm_two_in_blk(0, 0x200, 4) != 0x208) return 17;
    if (sm_two_in_blk(0x100, 0x200, 4) != (0x104 ^ 0x208)) return 18;
    uint32_t u32s[] = {0u, 1u, 2u, 3u, 0x7fffffffu, 0x80000000u, 0xffffffffu, 0x00ff0000u};
    for (int i = 0; i < 8; i++) {
        uint32_t v = u32s[i];
        int32_t c = ref_clz32(v);
        if (clz32_xor31(v) != (c ^ 31)) return 19;
        if (clz32_xor31_rev(v) != (31 ^ c)) return 20;
        if (clz32_sub31(v) != (31 - c)) return 21;
        if (clz32_neg_multi(v) != ((c ^ 31) + c)) return 22;
        if (clz32_neg_xor30(v) != (c ^ 30)) return 23;
        if (clz32_neg_sub_rev(v) != (c - 31)) return 24;
        if (clz32_neg_sub_multi(v) != ((31 - c) + c)) return 25;
    }
    uint64_t u64s[] = {0ULL, 1ULL, 2ULL, 0x7fffffffULL, 0x80000000ULL, 1ULL << 62, 1ULL << 63, ~0ULL};
    for (int i = 0; i < 8; i++) {
        uint64_t v = u64s[i];
        int32_t c = ref_clz64(v);
        if (clz64_xor63(v) != (int64_t)(c ^ 63)) return 26;
        if (clz64_sub63(v) != (int64_t)(63 - c)) return 27;
        if (clz64_w_xor63(v) != (c ^ 63)) return 28;
        if (clz64_w_sub63(v) != (63 - c)) return 29;
        if (clz64_w_neg_xor31(v) != (c ^ 31)) return 30;
        if (clz64_neg_xor31(v) != (int64_t)(c ^ 31)) return 31;
    }
    int32_t want_loop = 0;
    for (int i = 0; i < 8; i++) want_loop += (ref_clz32(u32s[i]) ^ 31);
    if (sm_clz_loop(u32s, 8) != want_loop) return 32;
    if (sm_clz_loop(0, 0) != 0) return 33;
    if (sm_big_cbits(1, 2) != 0x123456789abcdef0LL || sm_big_cbits(2, 1) != 0) return 34;
    if (sm_other_eq_p(0) != 0 || sm_other_eq_p(0x123456789abcdef0LL) != 0x123456789abcdef0LL || sm_other_eq_p(-1) != -1) return 35;
    if (sm_chained_in_blk(0, 1, 2) != 0 || sm_chained_in_blk(0x100, 1, 2) != 0x108 || sm_chained_in_blk(0x100, 2, 1) != 0) return 36;
    if (sm_neg_caddr(1, 2) != (int64_t)(uintptr_t)&sm_glb[0] || sm_neg_caddr(2, 1) != 0) return 37;
    for (int i = 0; i < 8; i++) {
        uint32_t v = u32s[i];
        int32_t c = ref_clz32(v);
        if (clz32_neg_add31(v) != (c + 31)) return 38;
        if (clz32_neg_mul31(v) != (c * 31)) return 39;
        if (clz32_neg_and31(v) != (c & 31)) return 40;
        if (clz32_neg_or31(v) != (c | 31)) return 41;
    }
    for (int i = 0; i < 8; i++) {
        uint64_t v = u64s[i];
        int64_t c = (int64_t)ref_clz64(v);
        int32_t cw = (int32_t)c;
        if (clz64_neg_add63(v) != (c + 63)) return 42;
        if (clz64_neg_mul63(v) != (c * 63)) return 43;
        if (clz64_neg_and63(v) != (c & 63)) return 44;
        if (clz64_neg_or63(v) != (c | 63)) return 45;
        if (clz64_w_neg_add63(v) != (cw + 63)) return 46;
        if (clz64_w_neg_mul63(v) != (cw * 63)) return 47;
        if (clz64_w_neg_and63(v) != (cw & 63)) return 48;
        if (clz64_w_neg_or63(v) != (cw | 63)) return 49;
    }
    for (int i = 0; i < 8; i++) {
        uint32_t v = u32s[i];
        int32_t c = ref_clz32(v);
        int32_t wx = c ^ 31, ws = 31 - c, out = -999;
        if (clz32_xor31_jnz(v) != (wx != 0)) return 50;
        if (clz32_sub31_jnz(v) != (ws != 0)) return 51;
        if (clz32_xor31_gap_jnz(v, &out) != (wx != 0) || out != wx) return 52;
        out = -999;
        if (clz32_sub31_gap_jnz(v, &out) != (ws != 0) || out != ws) return 53;
        if (clz32_xor31_deadcpy_jnz(v) != (wx != 0)) return 54;
        if (clz32_xor31_sel(v, 11, 22) != (wx != 0 ? 11 : 22)) return 55;
        if (clz32_sub31_sel(v, 11, 22) != (ws != 0 ? 11 : 22)) return 56;
        out = -999;
        if (clz32_call_store_xor31(v, &out) != wx || out != 7) return 57;
        out = -999;
        if (clz32_call_store_sub31(v, &out) != ws || out != 7) return 58;
    }
    for (int i = 0; i < 8; i++) {
        uint64_t v = u64s[i];
        int32_t c = ref_clz64(v);
        int32_t wx = c ^ 63, ws = 63 - c, out = -999;
        if (clz64_w_dir_xor63_jnz(v) != (wx != 0)) return 59;
        if (clz64_w_cpy_xor63_jnz(v) != (wx != 0)) return 60;
        if (clz64_w_dir_sub63_jnz(v) != (ws != 0)) return 61;
        if (clz64_w_cpy_sub63_jnz(v) != (ws != 0)) return 62;
        if (clz64_w_dir_xor63_gap_jnz(v, &out) != (wx != 0) || out != wx) return 63;
        out = -999;
        if (clz64_w_cpy_xor63_gap_jnz(v, &out) != (wx != 0) || out != wx) return 64;
        out = -999;
        if (clz64_w_dir_sub63_gap_jnz(v, &out) != (ws != 0) || out != ws) return 65;
        out = -999;
        if (clz64_w_cpy_sub63_gap_jnz(v, &out) != (ws != 0) || out != ws) return 66;
        if (clz64_w_dir_xor63_sel(v, 11, 22) != (wx != 0 ? 11 : 22)) return 67;
        if (clz64_w_cpy_xor63_sel(v, 11, 22) != (wx != 0 ? 11 : 22)) return 68;
        if (clz64_w_dir_sub63_sel(v, 11, 22) != (ws != 0 ? 11 : 22)) return 69;
        if (clz64_w_cpy_sub63_sel(v, 11, 22) != (ws != 0 ? 11 : 22)) return 70;
        out = -999;
        if (clz64_w_call_store_xor63(v, &out) != wx || out != 7) return 71;
        out = -999;
        if (clz64_w_call_store_sub63(v, &out) != ws || out != 7) return 72;
    }
    if (clz32_con0_xor31() != (32 ^ 31)) return 73;
    if (clz32_con1_sub31() != (31 - 31)) return 74;
    if (clz64_con_big_xor63() != (int64_t)(ref_clz64(0x123456789abcdef0ULL) ^ 63)) return 75;
    if (clz64_con_big_sub63() != (int64_t)(63 - ref_clz64(0x123456789abcdef0ULL))) return 76;
    return 0;
}
""")
    exe = tmp / 'smclz_run'
    subprocess.run([cc, str(host_obj), str(drv), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True, timeout=5)
    print(f'[PASS] selmask_clz_fold: 6 targets (-K, text + --obj), asm & negative controls, host oracle ({host_obj.name})')
PY

# amd64/isel.c anumber() Osub constant addressing folding:
# verify -K text + --obj across targets, exact instruction shapes on amd64_sysv/amd64_win,
# multi-use/stack-slot/overflow/Kw/CAddr/non-commutative guards, and Linux x86-64 host run.
python3 - "$DIR/amd64_anumber_osub.ssa" "$TMP" "$QBE" "$CC_BIN" <<'PY'
import pathlib, platform, re, subprocess, sys

fix, tmp_s, qbe, cc = sys.argv[1:]
tmp = pathlib.Path(tmp_s)

def parse_fns(asm_text):
    fns = {}
    cur = None
    body = []
    for raw in asm_text.splitlines():
        m = re.match(r'^_?(osub_(?:pos|neg|caddr_pos|caddr_neg|flag)_[a-z0-9_]+):$', raw)
        if m:
            cur = m.group(1)
            body = []
            continue
        if cur is not None:
            if raw.startswith('/* end function'):
                fns[cur] = body
                cur = None
                continue
            s = raw.strip()
            if s and not s.startswith('.') and not s.startswith('//') and not s.startswith('#'):
                body.append(s)
    return fns

objs = {}
for t in ('amd64_sysv', 'amd64_apple', 'amd64_win', 'arm64', 'arm64_apple', 'arm64_win', 'rv64'):
    s_path = tmp / f'osub_{t}.s'
    subprocess.run([qbe, '-K', '-t', t, '-o', str(s_path), fix], check=True)
    if t not in ('amd64_apple', 'rv64'):
        o_path = tmp / f'osub_{t}.o'
        subprocess.run([qbe, '-K', '-t', t, '--obj', '-o', str(o_path), fix], check=True)
        objs[t] = o_path
    if t not in ('amd64_sysv', 'amd64_win'):
        continue
    fns = parse_fns(s_path.read_text())
    def body(name):
        if name not in fns:
            raise AssertionError(f'osub ({t}): missing {name}')
        return '\n'.join(fns[name])
    def count(name, pat):
        return len(re.findall(pat, body(name), re.M))

    # Positive checks
    sum4_asm = body('osub_pos_sum4')
    for disp in ('-1(', '-2(', '-3('):
        if disp not in sum4_asm:
            raise AssertionError(f'osub ({t}) sum4 missing {disp}:\n{sum4_asm}')
    if count('osub_pos_sum4', r'^subq\s+\$4,') != 1:
        raise AssertionError(f'osub ({t}) sum4 expected 1 subq $4:\n{sum4_asm}')
    sum4_lines = fns['osub_pos_sum4']
    # Extract the loop body starting at `movq` (after prologue/entry test).
    loop_start = next((idx for idx, l in enumerate(sum4_lines) if l.startswith('movq ') and not l.endswith(':')), None)
    loop_end = next((idx for idx in range(loop_start or 0, len(sum4_lines)) if sum4_lines[idx].startswith('jmp ')), None)
    if loop_start is None or loop_end is None or (loop_end - loop_start + 1) > 12:
        raise AssertionError(f'osub ({t}) sum4 loop too many ins:\n{sum4_asm}')

    for name, pat in [
        ('osub_pos_load_p_m8', r'^movq\s+-8\(%[a-z0-9]+\),\s*%rax$'),
        ('osub_pos_store_p_m8', r'^movq\s+%[a-z0-9]+,\s+-8\(%[a-z0-9]+\)$'),
        ('osub_pos_load_p_i_m1', r'^movzb[ql]\s+-1\(%[a-z0-9]+,\s*%[a-z0-9]+,\s*1\),\s*%[a-z0-9]+$'),
        ('osub_pos_load_p_i_m1_s8', r'^movq\s+-8\(%[a-z0-9]+,\s*%[a-z0-9]+,\s*8\),\s*%rax$'),
        ('osub_pos_load_p16_i_m1_s4', r'^movl\s+12\(%[a-z0-9]+,\s*%[a-z0-9]+,\s*4\),\s*%eax$'),
        ('osub_pos_load_p_i_m1_s4_p16', r'^movl\s+12\(%[a-z0-9]+,\s*%[a-z0-9]+,\s*4\),\s*%eax$'),
        ('osub_pos_load_p_i32min_disp', r'^movq\s+-2147483648\(%[a-z0-9]+\),\s*%rax$'),
        ('osub_pos_shared_addr', r'^movzb[ql]\s+-1\(%[a-z0-9]+,\s*%[a-z0-9]+,\s*1\),\s*%[a-z0-9]+$'),
    ]:
        if count(name, pat) < 1 or count(name, r'^subq\s+\$') != 0:
            raise AssertionError(f'osub ({t}) {name} failed /{pat}/ or kept subq:\n{body(name)}')

    # Multi-use sub must stay unfolded and preserve subq.
    for name in ('osub_pos_multi_use_jnz', 'osub_pos_multi_use_arith'):
        if count(name, r'^subq\s+\$1,') != 1:
            raise AssertionError(f'osub ({t}) {name} lost subq $1:\n{body(name)}')

    # Stack slot positive checks (subq only allowed for prologue rsp allocation).
    slot_sub8 = body('osub_pos_slot_sub8_asm')
    if not re.search(r'^movq\s+-8\(%rsp\),\s*%rax$', slot_sub8, re.M):
        raise AssertionError(f'osub ({t}) osub_pos_slot_sub8_asm missing -8(%rsp):\n{slot_sub8}')
    slot_i = body('osub_pos_slot_add_sub_i')
    if not re.search(r'^movq\s+-?\d+\(%[a-z0-9]+,\s*%[a-z0-9]+,\s*8\),\s*%rax$', slot_i, re.M):
        raise AssertionError(f'osub ({t}) osub_pos_slot_add_sub_i missing folded slot load:\n{slot_i}')
    if re.search(r'^subq\s+\$1,', slot_i, re.M):
        raise AssertionError(f'osub ({t}) osub_pos_slot_add_sub_i kept subq $1:\n{slot_i}')
    slot_rbp = body('osub_pos_slot_sub8_rbp_asm')
    if t == 'amd64_win':
        if not re.search(r'^movq\s+-120\(%rbp\),\s*%rax$', slot_rbp, re.M):
            raise AssertionError(f'osub ({t}) osub_pos_slot_sub8_rbp_asm expected -120(%rbp):\n{slot_rbp}')
    elif not re.search(r'^movq\s+-8\(%rsp\),\s*%rax$', slot_rbp, re.M):
        raise AssertionError(f'osub ({t}) osub_pos_slot_sub8_rbp_asm expected -8(%rsp):\n{slot_rbp}')

    # Negative checks: none of these may fold into a memory displacement.
    for name in ('osub_neg_const_lhs', 'osub_neg_neg_int32_min', 'osub_neg_scale8_overflow'):
        btxt = body(name)
        if not re.search(r'^subq\b', btxt, re.M):
            raise AssertionError(f'osub ({t}) {name} unexpectedly eliminated subq:\n{btxt}')
    for name in (
        'osub_neg_int64_min',
        'osub_neg_u32_overflow',
        'osub_neg_neg_disp32_overflow',
        'osub_neg_caddr',
    ):
        btxt = body(name)
        if not re.search(r'^negq\b', btxt, re.M) or not re.search(r'^movq\s+\(%[a-z0-9]+\),\s*%rax$', btxt, re.M):
            raise AssertionError(f'osub ({t}) {name} unexpectedly folded into disp:\n{btxt}')
    if '-1(' in body('osub_neg_kw_sub') or not re.search(r'^subl\s+\$1,', body('osub_neg_kw_sub'), re.M):
        raise AssertionError(f'osub ({t}) osub_neg_kw_sub unexpectedly folded:\n{body("osub_neg_kw_sub")}')
    if '2147483648(' in body('osub_neg_neg_int32_min'):
        raise AssertionError(f'osub ({t}) osub_neg_neg_int32_min emitted illegal disp32:\n{body("osub_neg_neg_int32_min")}')
    if '-2147483649(' in body('osub_neg_neg_disp32_overflow'):
        raise AssertionError(f'osub ({t}) osub_neg_neg_disp32_overflow emitted illegal disp32:\n{body("osub_neg_neg_disp32_overflow")}')
    if count('osub_neg_boundary_combine', r'^movq\s+2147483647\(%[a-z0-9]+\),\s*%rax$') != 1 or count('osub_neg_boundary_combine', r'^subq\b') != 0:
        raise AssertionError(f'osub ({t}) osub_neg_boundary_combine unexpected asm:\n{body("osub_neg_boundary_combine")}')
    slot_big = body('osub_neg_slot_sub_big')
    if '-2147483649(' in slot_big or not re.search(r'^subq\s+%[a-z0-9]+,\s*%rax$', slot_big, re.M):
        raise AssertionError(f'osub ({t}) osub_neg_slot_sub_big unexpectedly folded:\n{slot_big}')

    # CAddr +/-16 MiB offset ceiling checks (small code model R_X86_64_PC32 safety).
    ca_pos_big = body('osub_caddr_neg_pos_big_s8')
    if '+2147483640' in ca_pos_big or 'leaq osub_caddr_answer(%rip),' not in ca_pos_big or not re.search(r'^subq\s+\$-268435455,', ca_pos_big, re.M):
        raise AssertionError(f'osub ({t}) osub_caddr_neg_pos_big_s8 folded large offset into CAddr:\n{ca_pos_big}')
    ca_neg_big = body('osub_caddr_neg_neg_big_s8')
    if '-2147483640' in ca_neg_big or 'leaq osub_caddr_answer(%rip),' not in ca_neg_big or not re.search(r'^subq\s+\$268435455,', ca_neg_big, re.M):
        raise AssertionError(f'osub ({t}) osub_caddr_neg_neg_big_s8 folded large offset into CAddr:\n{ca_neg_big}')
    ca_small = body('osub_caddr_pos_small_s8')
    if 'leaq osub_caddr_answer-8(%rip),' not in ca_small or re.search(r'^subq\s+\$1,', ca_small, re.M):
        raise AssertionError(f'osub ({t}) osub_caddr_pos_small_s8 failed to fold small offset:\n{ca_small}')

# Pre-existing GVN fold produces $sym+2147483647 before isel; arm64/macho.c
# still rejects 24-bit Mach-O addends, so keep the unscaled CAddr regression
# on amd64 targets (and link/run it on Linux x86-64).
caddr_big_ssa = tmp / 'osub_caddr_big.ssa'
caddr_big_ssa.write_text("""export data $osub_caddr_unscaled_answer = { w 73 }

export function w $osub_caddr_neg_unscaled_big(l %i) {
@start
	%d =l sub %i, -2147483647
	%a =l add $osub_caddr_unscaled_answer, %d
	%r =w loaduw %a
	ret %r
}
""")
caddr_big_objs = {}
for t in ('amd64_sysv', 'amd64_apple', 'amd64_win'):
    cs_path = tmp / f'osub_caddr_big_{t}.s'
    subprocess.run([qbe, '-K', '-t', t, '-o', str(cs_path), str(caddr_big_ssa)], check=True)
    if t != 'amd64_apple':
        co_path = tmp / f'osub_caddr_big_{t}.o'
        subprocess.run([qbe, '-K', '-t', t, '--obj', '-o', str(co_path), str(caddr_big_ssa)], check=True)
        caddr_big_objs[t] = co_path
    if t in ('amd64_sysv', 'amd64_win'):
        cfns = parse_fns(cs_path.read_text())
        ca_unscaled = '\n'.join(cfns['osub_caddr_neg_unscaled_big'])
        if '+2147483647' in ca_unscaled or 'leaq osub_caddr_unscaled_answer(%rip),' not in ca_unscaled or not re.search(r'^leaq\s+2147483647\(%[a-z0-9]+\),\s*%[a-z0-9]+$', ca_unscaled, re.M) or re.search(r'^addq\s+\$2147483647,', ca_unscaled, re.M):
            raise AssertionError(f'osub ({t}) osub_caddr_neg_unscaled_big did not emit flag-neutral leaq split:\n{ca_unscaled}')
    else:
        cs_txt = cs_path.read_text()
        if '+2147483647' in cs_txt or 'leaq _osub_caddr_unscaled_answer(%rip),' not in cs_txt or not re.search(r'^\s*leaq\s+2147483647\(%[a-z0-9]+\),\s*%[a-z0-9]+$', cs_txt, re.M) or re.search(r'^\s*addq\s+\$2147483647,', cs_txt, re.M):
            raise AssertionError(f'osub ({t}) osub_caddr_neg_unscaled_big did not emit flag-neutral leaq split:\n{cs_txt}')

# Flag-neutral CAddr split regressions: oversized (>16 MiB and >32-bit) global
# addends and extern addends must use leaq rather than EFLAGS-clobbering addq
# when fixarg() runs between cmp and cmov/jcc.
def assert_flag_neutral(t, fn_name, lines):
    cmp_idx = next((idx for idx, ln in enumerate(lines) if ln.startswith('cmpq ')), None)
    if cmp_idx is None:
        raise AssertionError(f'osub ({t}) {fn_name} missing cmpq:\n' + '\n'.join(lines))
    use_idx = next(
        (idx for idx in range(cmp_idx + 1, len(lines)) if re.match(r'^(cmov[a-z]+|j(?:g|ge|l|le|e|ne|z|nz|a|ae|b|be))\s', lines[idx])),
        None,
    )
    if use_idx is None:
        raise AssertionError(f'osub ({t}) {fn_name} missing flag consumer after cmpq:\n' + '\n'.join(lines))
    between = lines[cmp_idx + 1:use_idx]
    for ln in between:
        if re.match(r'^(add|sub)[bwlq]?\s', ln):
            raise AssertionError(f'osub ({t}) {fn_name} clobbered EFLAGS with `{ln}` between cmpq and `{lines[use_idx]}`:\n' + '\n'.join(lines))
    return between

flag_ssa = tmp / 'osub_flag.ssa'
flag_ssa.write_text("""export data $osub_flag_big = { w 42 }
export data $osub_flag_bss = { z 33554436 }

export function l $osub_flag_phi_32m(l %x, l %y, l %alt) {
@start
	%a =l add $osub_flag_big, 33554432
	%c =w csltl %x, %y
	jnz %c, @join, @alt
@alt
	jmp @join
@join
	%p =l phi @start %a, @alt %alt
	ret %p
}

export function l $osub_flag_phi_16m(l %x, l %y, l %alt) {
@start
	%a =l add $osub_flag_big, 16777216
	%c =w csltl %x, %y
	jnz %c, @join, @alt
@alt
	jmp @join
@join
	%p =l phi @start %a, @alt %alt
	ret %p
}

export function l $osub_flag_phi_16m_p1(l %x, l %y, l %alt) {
@start
	%a =l add $osub_flag_big, 16777217
	%c =w csltl %x, %y
	jnz %c, @join, @alt
@alt
	jmp @join
@join
	%p =l phi @start %a, @alt %alt
	ret %p
}

export function l $osub_flag_xsel_32m(l %x, l %y, l %alt) {
@start
	%a =l add $osub_flag_big, 33554432
	%c =w csltl %x, %y
	jnz %c, @t, @f
@t
	jmp @join
@f
	jmp @join
@join
	%p =l phi @t %a, @f %alt
	ret %p
}

export function l $osub_flag_xsel_16m_p1(l %x, l %y, l %alt) {
@start
	%a =l add $osub_flag_big, 16777217
	%c =w csltl %x, %y
	jnz %c, @t, @f
@t
	jmp @join
@f
	jmp @join
@join
	%p =l phi @t %a, @f %alt
	ret %p
}

export function w $osub_flag_cmp_load_32m(l %x, l %y) {
@start
	%a =l add $osub_flag_bss, 33554432
	%c =w csltl %x, %y
	%v =w loaduw %a
	jnz %c, @then, @else
@then
	%r1 =w add %v, %c
	%r1b =w add %r1, 10
	ret %r1b
@else
	%r2 =w add %v, %c
	ret %r2
}

export function l $osub_flag_phi_2p33(l %x, l %y, l %alt) {
@start
	%a =l add $osub_flag_big, 8589934592
	%c =w csltl %x, %y
	jnz %c, @join, @alt
@alt
	jmp @join
@join
	%p =l phi @start %a, @alt %alt
	%q =l sub %p, 8589934592
	ret %q
}

export function l $osub_flag_xsel_2p33(l %x, l %y, l %alt) {
@start
	%a =l add $osub_flag_big, 8589934592
	%c =w csltl %x, %y
	jnz %c, @t, @f
@t
	jmp @join
@f
	jmp @join
@join
	%p =l phi @t %a, @f %alt
	%q =l sub %p, 8589934592
	ret %q
}

export function l $osub_flag_jcc_2p33(l %x, l %y, l %out) {
@start
	%a =l add $osub_flag_big, 8589934592
	%c =w csltl %x, %y
	storel %a, %out
	jnz %c, @lt, @ge
@lt
	%q =l loadl %out
	%r1 =l sub %q, 8589934592
	%c64 =l extuw %c
	%r1b =l add %r1, %c64
	ret %r1b
@ge
	%c64b =l extuw %c
	ret %c64b
}
""")
flag_objs = {}
for t in ('amd64_sysv', 'amd64_apple', 'amd64_win'):
    fs_path = tmp / f'osub_flag_{t}.s'
    subprocess.run([qbe, '-K', '-t', t, '-o', str(fs_path), str(flag_ssa)], check=True)
    if t != 'amd64_apple':
        fo_path = tmp / f'osub_flag_{t}.o'
        subprocess.run([qbe, '-K', '-t', t, '--obj', '-o', str(fo_path), str(flag_ssa)], check=True)
        flag_objs[t] = fo_path
    sym_pfx = '_' if t == 'amd64_apple' else ''
    ffns = parse_fns(fs_path.read_text())
    f16_lines = ffns['osub_flag_phi_16m']
    assert_flag_neutral(t, 'osub_flag_phi_16m', f16_lines)
    if f'leaq {sym_pfx}osub_flag_big+16777216(%rip),' not in '\n'.join(f16_lines):
        raise AssertionError(f'osub ({t}) osub_flag_phi_16m failed to fold +16777216:\n' + '\n'.join(f16_lines))
    for fn_name, sym, disp in (
        ('osub_flag_phi_32m', f'{sym_pfx}osub_flag_big', '33554432'),
        ('osub_flag_phi_16m_p1', f'{sym_pfx}osub_flag_big', '16777217'),
        ('osub_flag_xsel_32m', f'{sym_pfx}osub_flag_big', '33554432'),
        ('osub_flag_xsel_16m_p1', f'{sym_pfx}osub_flag_big', '16777217'),
        ('osub_flag_cmp_load_32m', f'{sym_pfx}osub_flag_bss', '33554432'),
    ):
        lines = ffns[fn_name]
        between = '\n'.join(assert_flag_neutral(t, fn_name, lines))
        if f'leaq {sym}(%rip),' not in between or not re.search(rf'^leaq\s+{disp}\(%[a-z0-9]+\),\s*%[a-z0-9]+$', between, re.M):
            raise AssertionError(f'osub ({t}) {fn_name} missing flag-neutral leaq split:\n' + '\n'.join(lines))
    for fn_name in ('osub_flag_phi_2p33', 'osub_flag_xsel_2p33', 'osub_flag_jcc_2p33'):
        lines = ffns[fn_name]
        between = '\n'.join(assert_flag_neutral(t, fn_name, lines))
        if (
            f'leaq {sym_pfx}osub_flag_big(%rip),' not in between
            or not re.search(r'^movq\s+\$8589934592,\s*%[a-z0-9]+$', between, re.M)
            or not re.search(r'^leaq\s+\(%[a-z0-9]+,\s*%[a-z0-9]+,\s*1\),\s*%[a-z0-9]+$', between, re.M)
        ):
            raise AssertionError(f'osub ({t}) {fn_name} missing flag-neutral 64-bit leaq split:\n' + '\n'.join(lines))

# extern $sym + 8 between cmp and cmov/jcc (amd64_win rejects SExt).
ext_ssa = tmp / 'osub_ext.ssa'
ext_ssa.write_text("""export function l $osub_flag_ext_phi(l %a, l %b) {
@start
	%c =w csltl %a, %b
	jnz %c, @lt, @ge
@lt
	%p =l add extern $osub_ext, 8
	jmp @join
@ge
	%q =l add %a, 0
	jmp @join
@join
	%r =l phi @lt %p, @ge %q
	ret %r
}

export function w $osub_flag_ext_cmp_load(l %a, l %b) {
@start
	%p =l add extern $osub_ext, 8
	%c =w csltl %a, %b
	%v =w loaduw %p
	jnz %c, @lt, @ge
@lt
	%r1 =w add %v, %c
	%r1b =w add %r1, 10
	ret %r1b
@ge
	%r2 =w add %v, %c
	ret %r2
}
""")
ext_objs = {}
for t in ('amd64_sysv', 'amd64_apple'):
    es_path = tmp / f'osub_ext_{t}.s'
    subprocess.run([qbe, '-K', '-t', t, '-o', str(es_path), str(ext_ssa)], check=True)
    if t == 'amd64_sysv':
        eo_path = tmp / f'osub_ext_{t}.o'
        subprocess.run([qbe, '-K', '-t', t, '--obj', '-o', str(eo_path), str(ext_ssa)], check=True)
        ext_objs[t] = eo_path
    sym_pfx = '_' if t == 'amd64_apple' else ''
    efns = parse_fns(es_path.read_text())
    for fn_name in ('osub_flag_ext_phi', 'osub_flag_ext_cmp_load'):
        lines = efns[fn_name]
        between = '\n'.join(assert_flag_neutral(t, fn_name, lines))
        if f'movq {sym_pfx}osub_ext@gotpcrel(%rip),' not in between or not re.search(r'^leaq\s+8\(%[a-z0-9]+\),\s*%[a-z0-9]+$', between, re.M):
            raise AssertionError(f'osub ({t}) {fn_name} missing flag-neutral extern leaq split:\n' + '\n'.join(lines))

mach = platform.machine().lower()
sysn = platform.system().lower()
if not (sysn == 'linux' and mach in ('x86_64', 'amd64')):
    print('[PASS] amd64_anumber_osub: 7 targets (-K, text + --obj), asm & negative controls (host oracle skipped)')
    sys.exit(0)

drv = tmp / 'osub_drv.c'
drv.write_text(r"""
#include <stdint.h>
#include <stdio.h>

extern int64_t osub_sym;
extern int32_t osub_flag_big;
int64_t osub_ext[2] = {11, 22};
extern int64_t osub_pos_sum4(const uint8_t *p, int64_t n);
extern int64_t osub_pos_load_p_m8(const uint8_t *p);
extern void osub_pos_store_p_m8(uint8_t *p, int64_t v);
extern uint32_t osub_pos_load_p_i_m1(const uint8_t *p, int64_t i);
extern int64_t osub_pos_load_p_i_m1_s8(const int64_t *p, int64_t i);
extern int32_t osub_pos_load_p16_i_m1_s4(const uint8_t *p, int64_t i);
extern int32_t osub_pos_load_p_i_m1_s4_p16(const uint8_t *p, int64_t i);
extern int64_t osub_pos_load_p_i32min_disp(uintptr_t p);
extern uint32_t osub_pos_shared_addr(uint8_t *p, int64_t i);
extern uint32_t osub_pos_multi_use_jnz(const uint8_t *p, int64_t i);
extern int64_t osub_pos_multi_use_arith(const uint8_t *p, int64_t i);
extern int64_t osub_pos_slot_add_sub_i(int64_t v0, int64_t v1, int64_t i);
extern uint32_t osub_neg_const_lhs(uintptr_t p);
extern int64_t osub_neg_int64_min(uintptr_t p);
extern int64_t osub_neg_neg_int32_min(uintptr_t p);
extern int64_t osub_neg_u32_overflow(uintptr_t p);
extern int64_t osub_neg_neg_disp32_overflow(uintptr_t p);
extern int64_t osub_neg_scale8_overflow(const int64_t *p, int64_t i);
extern uint32_t osub_neg_kw_sub(const uint8_t *p, uint32_t i);
extern uint64_t osub_neg_kw_wrap_val(uint32_t i);
extern int64_t osub_neg_caddr(uintptr_t p);
extern int64_t osub_neg_boundary_combine(uintptr_t p);
extern uint32_t osub_caddr_neg_pos_big_s8(int64_t i);
extern uint32_t osub_caddr_neg_neg_big_s8(int64_t i);
extern uint32_t osub_caddr_neg_unscaled_big(int64_t i);
extern uint32_t osub_caddr_pos_small_s8(int64_t i);
extern uint64_t osub_flag_phi_32m(int64_t x, int64_t y, uint64_t alt);
extern uint64_t osub_flag_phi_16m(int64_t x, int64_t y, uint64_t alt);
extern uint64_t osub_flag_phi_16m_p1(int64_t x, int64_t y, uint64_t alt);
extern uint64_t osub_flag_xsel_32m(int64_t x, int64_t y, uint64_t alt);
extern uint64_t osub_flag_xsel_16m_p1(int64_t x, int64_t y, uint64_t alt);
extern uint32_t osub_flag_cmp_load_32m(int64_t x, int64_t y);
extern uint64_t osub_flag_phi_2p33(int64_t x, int64_t y, uint64_t alt);
extern uint64_t osub_flag_xsel_2p33(int64_t x, int64_t y, uint64_t alt);
extern uint64_t osub_flag_jcc_2p33(int64_t x, int64_t y, uint64_t *out);
extern uint64_t osub_flag_ext_phi(int64_t a, int64_t b);
extern uint32_t osub_flag_ext_cmp_load(int64_t a, int64_t b);

int main(void) {
    uint8_t buf[64];
    for (int k = 0; k < 64; k++) buf[k] = (uint8_t)(k + 1);

    if (osub_pos_sum4(buf, 0) != 0) return 1;
    if (osub_pos_sum4(buf, 4) != 10) return 2;
    if (osub_pos_sum4(buf, 16) != 136) return 3;
    if (osub_pos_sum4(buf, 64) != 64 * 65 / 2) return 4;

    int64_t qbuf[8] = {0x1122334455667788LL, -2, 3, 4, 5, 6, 7, 8};
    if (osub_pos_load_p_m8((const uint8_t *)&qbuf[1]) != qbuf[0]) return 5;
    osub_pos_store_p_m8((uint8_t *)&qbuf[2], 0x0102030405060708LL);
    if (qbuf[1] != 0x0102030405060708LL) return 6;

    if (osub_pos_load_p_i_m1(buf, 1) != 1 || osub_pos_load_p_i_m1(buf, 10) != 10) return 7;
    if (osub_pos_load_p_i_m1_s8(qbuf, 1) != qbuf[0] || osub_pos_load_p_i_m1_s8(qbuf, 4) != qbuf[3]) return 8;

    int32_t *ibuf = (int32_t *)(buf + 16);
    ibuf[0] = 0x12345678;
    ibuf[3] = -987654321;
    if (osub_pos_load_p16_i_m1_s4(buf, 1) != 0x12345678) return 9;
    if (osub_pos_load_p16_i_m1_s4(buf, 4) != -987654321) return 10;
    if (osub_pos_load_p_i_m1_s4_p16(buf, 1) != 0x12345678) return 11;
    if (osub_pos_load_p_i_m1_s4_p16(buf, 4) != -987654321) return 12;

    uintptr_t a = (uintptr_t)&qbuf[0];
    if (osub_pos_load_p_i32min_disp(a + 2147483648ULL) != qbuf[0]) return 13;

    uint8_t sbuf[8] = {10, 20, 30, 40, 50, 60, 70, 80};
    if (osub_pos_shared_addr(sbuf, 3) != 60 || sbuf[2] != 7) return 14;

    if (osub_pos_multi_use_jnz(buf, 1) != 1) return 15;
    if (osub_pos_multi_use_jnz(buf, 2) != 102) return 16;
    if (osub_pos_multi_use_arith(buf, 1) != 1) return 17;
    if (osub_pos_multi_use_arith(buf, 5) != 9) return 18;

    if (osub_pos_slot_add_sub_i(1111, 2222, 1) != 1111) return 19;
    if (osub_pos_slot_add_sub_i(1111, 2222, 2) != 2222) return 20;

    if (osub_neg_const_lhs((uintptr_t)16 - (uintptr_t)&buf[3]) != 4) return 21;
    if (osub_neg_int64_min(a + 0x8000000000000000ULL) != qbuf[0]) return 22;
    if (osub_neg_neg_int32_min(a - 2147483648ULL) != qbuf[0]) return 23;
    if (osub_neg_u32_overflow(a + 0x100000000ULL) != qbuf[0]) return 24;
    if (osub_neg_neg_disp32_overflow(a + 2147483649ULL) != qbuf[0]) return 25;
    if (osub_neg_scale8_overflow(qbuf, 268435457LL) != qbuf[0]) return 26;
    if (osub_neg_scale8_overflow(qbuf, 268435458LL) != qbuf[1]) return 27;
    if (osub_neg_kw_sub(buf, 1) != 1 || osub_neg_kw_sub(buf, 5) != 5) return 28;
    if (osub_neg_kw_wrap_val(0) != 0xffffffffULL) return 29;
    if (osub_neg_caddr(a + (uintptr_t)&osub_sym) != qbuf[0]) return 30;
    if (osub_neg_boundary_combine(a + 1ULL - 2147483648ULL) != qbuf[0]) return 31;
    if (osub_caddr_neg_pos_big_s8(-268435455LL) != 73) return 32;
    if (osub_caddr_neg_neg_big_s8(268435455LL) != 73) return 33;
    if (osub_caddr_neg_unscaled_big(-2147483647LL) != 73) return 34;
    if (osub_caddr_pos_small_s8(1LL) != 73) return 35;

    uint64_t fbase = (uint64_t)(uintptr_t)&osub_flag_big;
    uint64_t alt = 0x12345678ULL;
    if (osub_flag_phi_32m(1, 2, alt) != fbase + 33554432ULL) return 36;
    if (osub_flag_phi_32m(2, 1, alt) != alt) return 37;
    if (osub_flag_phi_16m(1, 2, alt) != fbase + 16777216ULL) return 38;
    if (osub_flag_phi_16m(2, 1, alt) != alt) return 39;
    if (osub_flag_phi_16m_p1(1, 2, alt) != fbase + 16777217ULL) return 40;
    if (osub_flag_phi_16m_p1(2, 1, alt) != alt) return 41;
    if (osub_flag_xsel_32m(1, 2, alt) != fbase + 33554432ULL) return 42;
    if (osub_flag_xsel_32m(2, 1, alt) != alt) return 43;
    if (osub_flag_xsel_16m_p1(1, 2, alt) != fbase + 16777217ULL) return 44;
    if (osub_flag_xsel_16m_p1(2, 1, alt) != alt) return 45;
    if (osub_flag_cmp_load_32m(1, 2) != 11) return 46;
    if (osub_flag_cmp_load_32m(2, 1) != 0) return 47;
    uint64_t off2p33 = 8589934592ULL;
    uint64_t alt2p33 = fbase + 1234ULL + off2p33;
    if (osub_flag_phi_2p33(1, 2, alt2p33) != fbase) return 48;
    if (osub_flag_phi_2p33(2, 1, alt2p33) != fbase + 1234ULL) return 49;
    if (osub_flag_xsel_2p33(1, 2, alt2p33) != fbase) return 50;
    if (osub_flag_xsel_2p33(2, 1, alt2p33) != fbase + 1234ULL) return 51;
    uint64_t out2p33 = 0;
    if (osub_flag_jcc_2p33(1, 2, &out2p33) != fbase + 1ULL || out2p33 != fbase + off2p33) return 52;
    out2p33 = 0;
    if (osub_flag_jcc_2p33(2, 1, &out2p33) != 0 || out2p33 != fbase + off2p33) return 53;
    if (osub_flag_ext_phi(1, 2) != (uint64_t)(uintptr_t)&osub_ext[1]) return 54;
    if (osub_flag_ext_phi(2, 1) != 2ULL) return 55;
    if (osub_flag_ext_cmp_load(1, 2) != 33) return 56;
    if (osub_flag_ext_cmp_load(2, 1) != 22) return 57;
    return 0;
}
""")
for mode, inps in (
    ('asm', [tmp / 'osub_amd64_sysv.s', tmp / 'osub_caddr_big_amd64_sysv.s', tmp / 'osub_flag_amd64_sysv.s', tmp / 'osub_ext_amd64_sysv.s']),
    ('obj', [objs['amd64_sysv'], caddr_big_objs['amd64_sysv'], flag_objs['amd64_sysv'], ext_objs['amd64_sysv']]),
):
    exe = tmp / f'osub_run_{mode}'
    subprocess.run([cc, *[str(p) for p in inps], str(drv), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True, timeout=5)
print('[PASS] amd64_anumber_osub: 7 targets (-K, text + --obj), asm & negative controls, Linux host oracle (asm + obj)')
PY
