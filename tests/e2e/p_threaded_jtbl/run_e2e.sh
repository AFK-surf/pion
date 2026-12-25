#!/bin/sh
# Shared-table threaded Jjtbl dispatch in QBE (amd64/arm64 text + --obj):
#   When a large Jjtbl dispatch block (njtbl >= 64) has a tiny pure integer
#   header (<= 6 non-nop GPR insns, no symbol relocations), unconditional Jjmp
#   backedges to it (directly or through up to 3 empty forwarding blocks)
#   replicate the dispatch sequence inline while sharing the single jump table.
# Verifies:
#   1. interp64 (64-arm interpreter loop with direct + forwarded backedges)
#      emits >= 60 indirect jumps sharing 1 jump table on amd64_sysv, amd64_win,
#      arm64, arm64_apple (text + amd64_sysv/arm64_apple --obj).
#   2. small8 (8-arm loop, njtbl < 64) emits exactly 1 indirect jump (+0 B on
#      non-interpreters).
#   3. far_arm64 (> 1 MiB synthetic function with a 64-arm Jjtbl) cleanly falls
#      back to far=1 on arm64 text, arm64_apple text and arm64_apple --obj.
#   4. Host execution (text + --obj) matches C reference oracles across 50,000+
#      interpreter steps and all small8 inputs (bad 0).
#   5. ASan + UBSan QBE replays all inputs across all 4 targets (text + --obj)
#      with zero diagnostics and byte-for-byte identity with out/qbe.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
CC_BIN="${CC:-cc}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
fail() {
  echo "FAIL: p_threaded_jtbl $*" >&2
  exit 1
}
[ -x "$QBE" ] || fail "QBE binary not found at $QBE"

F="$TMP_DIR/fix"
mkdir -p "$F"
python3 -SE - "$F" <<'PYEOF'
import os, sys

out_dir = sys.argv[1]

# 1. interp64 + small8 SSA (use alloc8 so QBE mem.c promotes to 65-pred SSA phis)
lines = []
lines.append("export function l $interp64(l %code, l %acc0) {")
lines.append("@entry")
lines.append("  %pc_s =l alloc8 8")
lines.append("  %acc_s =l alloc8 8")
lines.append("  storel 0, %pc_s")
lines.append("  storel %acc0, %acc_s")
lines.append("  jmp @dispatch")
lines.append("@dispatch")
lines.append("  %pc =l loadl %pc_s")
lines.append("  %off =l shl %pc, 2")
lines.append("  %ptr =l add %code, %off")
lines.append("  %raw =w loaduw %ptr")
lines.append("  %op =w and %raw, 255")
targets = ", ".join(f"@op{i}" for i in range(64))
lines.append(f"  jtbl %op, @def, {targets}")
for i in range(64):
    lines.append(f"@op{i}")
    lines.append(f"  %pc{i} =l add %pc, 1")
    lines.append(f"  storel %pc{i}, %pc_s")
    lines.append(f"  %acc{i}_in =l loadl %acc_s")
    k = i % 4
    c = (i * 7 + 3) & 255
    if k == 0:
        lines.append(f"  %acc{i} =l add %acc{i}_in, {c}")
    elif k == 1:
        lines.append(f"  %acc{i} =l xor %acc{i}_in, {c}")
    elif k == 2:
        lines.append(f"  %t{i} =l mul %acc{i}_in, 3")
        lines.append(f"  %acc{i} =l add %t{i}, {c}")
    else:
        lines.append(f"  %acc{i} =l sub %acc{i}_in, {c}")
    lines.append(f"  storel %acc{i}, %acc_s")
    # Half jump directly to @dispatch, half through an empty forwarding block @fwd{i}.
    if i % 2 == 0:
        lines.append("  jmp @dispatch")
    else:
        lines.append(f"  jmp @fwd{i}")
        lines.append(f"@fwd{i}")
        lines.append("  jmp @dispatch")
lines.append("@def")
lines.append("  %res =l loadl %acc_s")
lines.append("  ret %res")
lines.append("}")
lines.append("")

# small8: 8-arm switch (< 64) must NOT be threaded
lines.append("export function l $small8(l %code, l %acc0) {")
lines.append("@entry")
lines.append("  %pc_s =l alloc8 8")
lines.append("  %acc_s =l alloc8 8")
lines.append("  storel 0, %pc_s")
lines.append("  storel %acc0, %acc_s")
lines.append("  jmp @dispatch")
lines.append("@dispatch")
lines.append("  %pc =l loadl %pc_s")
lines.append("  %off =l shl %pc, 2")
lines.append("  %ptr =l add %code, %off")
lines.append("  %raw =w loaduw %ptr")
lines.append("  %op =w and %raw, 255")
stargets = ", ".join(f"@s{i}" for i in range(8))
lines.append(f"  jtbl %op, @sdef, {stargets}")
for i in range(8):
    lines.append(f"@s{i}")
    lines.append(f"  %pc{i} =l add %pc, 1")
    lines.append(f"  storel %pc{i}, %pc_s")
    lines.append(f"  %acc{i}_in =l loadl %acc_s")
    lines.append(f"  %acc{i} =l add %acc{i}_in, {i * 11 + 1}")
    lines.append(f"  storel %acc{i}, %acc_s")
    lines.append("  jmp @dispatch")
lines.append("@sdef")
lines.append("  %sres =l loadl %acc_s")
lines.append("  ret %sres")
lines.append("}")

# bigframe64: > 32 KiB frame with unpromoted pc slot past 32760 B offset.
# Exercises ARM64 text fixarg (add x17, x29, #off) inside a threaded Jjtbl
# header so in-place Ins mutation would drop address computation on copies.
lines.append("")
lines.append("export function l $bigframe64(l %code, l %acc0) {")
lines.append("@entry")
lines.append("  %pad =l alloc8 40000")
lines.append("  %pc_s =l alloc8 8")
lines.append("  %acc_s =l alloc8 8")
lines.append("  storel 0, %pc_s")
lines.append("  storel %acc0, %acc_s")
lines.append("  call $touch_slots(l %pad, l %pc_s, l %acc_s)")
lines.append("  jmp @dispatch")
lines.append("@dispatch")
lines.append("  %pc =l loadl %pc_s")
lines.append("  %off =l shl %pc, 2")
lines.append("  %ptr =l add %code, %off")
lines.append("  %raw =w loaduw %ptr")
lines.append("  %op =w and %raw, 255")
lines.append(f"  jtbl %op, @bdef, {targets}")
for i in range(64):
    lines.append(f"@op{i}")
    lines.append(f"  %pc{i} =l add %pc, 1")
    lines.append(f"  storel %pc{i}, %pc_s")
    lines.append(f"  %acc{i}_in =l loadl %acc_s")
    k = i % 4
    c = (i * 7 + 3) & 255
    if k == 0:
        lines.append(f"  %acc{i} =l add %acc{i}_in, {c}")
    elif k == 1:
        lines.append(f"  %acc{i} =l xor %acc{i}_in, {c}")
    elif k == 2:
        lines.append(f"  %t{i} =l mul %acc{i}_in, 3")
        lines.append(f"  %acc{i} =l add %t{i}, {c}")
    else:
        lines.append(f"  %acc{i} =l sub %acc{i}_in, {c}")
    lines.append(f"  storel %acc{i}, %acc_s")
    lines.append("  jmp @dispatch")
lines.append("@bdef")
lines.append("  %bres =l loadl %acc_s")
lines.append("  ret %bres")
lines.append("}")

# interp256_ub: 256-arm u8-loaded threaded Jjtbl; bounds are proven by loadub (0..255 < 256)
# so cmp+jae/bhs must be elided on every target while op 255 returns.
lines.append("")
lines.append("export function l $interp256_ub(l %code, l %acc0) {")
lines.append("@entry")
lines.append("  %pc_s =l alloc8 8")
lines.append("  %acc_s =l alloc8 8")
lines.append("  storel 0, %pc_s")
lines.append("  storel %acc0, %acc_s")
lines.append("  jmp @dispatch")
lines.append("@dispatch")
lines.append("  %pc =l loadl %pc_s")
lines.append("  %ptr =l add %code, %pc")
lines.append("  %op0 =w loadub %ptr")
lines.append("  %op1 =l extuw %op0")
lines.append("  %op =w copy %op1")
t256 = ", ".join(f"@u{i}" for i in range(256))
lines.append(f"  jtbl %op, @udef, {t256}")
for i in range(255):
    lines.append(f"@u{i}")
    lines.append(f"  %pc{i} =l add %pc, 1")
    lines.append(f"  storel %pc{i}, %pc_s")
    lines.append(f"  %acc{i}_in =l loadl %acc_s")
    c = (i * 13 + 5) & 255
    if (i & 1) == 0:
        lines.append(f"  %acc{i} =l add %acc{i}_in, {c}")
    else:
        lines.append(f"  %acc{i} =l xor %acc{i}_in, {c}")
    lines.append(f"  storel %acc{i}, %acc_s")
    lines.append("  jmp @dispatch")
lines.append("@u255")
lines.append("@udef")
lines.append("  %ures =l loadl %acc_s")
lines.append("  ret %ures")
lines.append("}")

# interp64_mask: 64-arm Jjtbl with index masked by `and 63` (< 64); bounds proven.
lines.append("")
lines.append("export function l $interp64_mask(l %code, l %acc0) {")
lines.append("@entry")
lines.append("  %pc_s =l alloc8 8")
lines.append("  %acc_s =l alloc8 8")
lines.append("  storel 0, %pc_s")
lines.append("  storel %acc0, %acc_s")
lines.append("  jmp @dispatch")
lines.append("@dispatch")
lines.append("  %pc =l loadl %pc_s")
lines.append("  %off =l shl %pc, 2")
lines.append("  %ptr =l add %code, %off")
lines.append("  %raw =w loaduw %ptr")
lines.append("  %op =w and %raw, 63")
m64 = ", ".join(f"@m{i}" for i in range(64))
lines.append(f"  jtbl %op, @mdef, {m64}")
for i in range(63):
    lines.append(f"@m{i}")
    lines.append(f"  %pc{i} =l add %pc, 1")
    lines.append(f"  storel %pc{i}, %pc_s")
    lines.append(f"  %acc{i}_in =l loadl %acc_s")
    lines.append(f"  %acc{i} =l add %acc{i}_in, {i * 3 + 1}")
    lines.append(f"  storel %acc{i}, %acc_s")
    lines.append("  jmp @dispatch")
lines.append("@m63")
lines.append("@mdef")
lines.append("  %mres =l loadl %acc_s")
lines.append("  ret %mres")
lines.append("}")

# extuw_elide / extuw_keep_cast / extuw_keep_arg: verify redundant same-reg Oextuw
# elision on amd64 is applied after loadub and NOT applied after Ocast or 64-bit arg.
lines.append("")
lines.append("export function l $extuw_elide(l %p, l %tbl) {")
lines.append("@start")
lines.append("  %b =w loadub %p")
lines.append("  %x =l extuw %b")
lines.append("  %s =l shl %x, 3")
lines.append("  %q =l add %tbl, %s")
lines.append("  %v =l loadl %q")
lines.append("  ret %v")
lines.append("}")
lines.append("")
lines.append("export function l $extuw_keep_cast(s %v) {")
lines.append("@start")
lines.append("  %w =w cast %v")
lines.append("  %x =l extuw %w")
lines.append("  ret %x")
lines.append("}")
lines.append("")
lines.append("export function l $extuw_keep_arg(l %v) {")
lines.append("@start")
lines.append("  %w =w copy %v")
lines.append("  %x =l extuw %w")
lines.append("  ret %x")
lines.append("}")

with open(os.path.join(out_dir, "interp.ssa"), "w") as f:
    f.write("\n".join(lines) + "\n")

# 2. far_arm64.ssa: > 1.1 MiB function with 64-arm jtbl to force ARM64 far=1 fallback.
# Each `storel <distinct 64-bit imm>, %sink` is 5 ARM64 insns (20 bytes) with 0 SSA
# temps (distinct per iteration so post-rega constant-register reuse cannot fold them),
# so 64 * 900 = 57,600 ops produces > 1.15 MiB of ARM64 code in < 0.5 s.
flines = []
flines.append("export function l $far_interp64(l %code, l %sink) {")
flines.append("@entry")
flines.append("  %pc_s =l alloc8 8")
flines.append("  storel 0, %pc_s")
flines.append("  jmp @dispatch")
flines.append("@dispatch")
flines.append("  %pc =l loadl %pc_s")
flines.append("  %off =l shl %pc, 2")
flines.append("  %ptr =l add %code, %off")
flines.append("  %op =w loaduw %ptr")
flines.append(f"  jtbl %op, @def, {targets}")
pad_c = 0x123456789abcdef1
for i in range(64):
    flines.append(f"@op{i}")
    flines.append(f"  %pc{i} =l add %pc, 1")
    flines.append(f"  storel %pc{i}, %pc_s")
    c = pad_c ^ (i * 0x0001000100010001)
    for j in range(900):
        cj = c ^ (j * 0x0001000300050007)
        flines.append(f"  storel {cj}, %sink")
    flines.append("  jmp @dispatch")
flines.append("@def")
flines.append("  %fres =l loadl %pc_s")
flines.append("  ret %fres")
flines.append("}")
with open(os.path.join(out_dir, "far_arm64.ssa"), "w") as f:
    f.write("\n".join(flines) + "\n")

# 3. C oracle driver
c_src = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

extern int64_t interp64(const uint32_t *code, int64_t acc0);
extern int64_t bigframe64(const uint32_t *code, int64_t acc0);
extern int64_t small8(const uint32_t *code, int64_t acc0);
extern int64_t interp256_ub(const uint8_t *code, int64_t acc0);
extern int64_t interp64_mask(const uint32_t *code, int64_t acc0);
extern int64_t extuw_elide(const uint8_t *p, const int64_t *tbl);
extern int64_t extuw_keep_cast(double v);
extern int64_t extuw_keep_arg(int64_t v);

void touch_slots(void *pad, int64_t *pc_s, int64_t *acc_s) {
    (void)pad;
    *pc_s = 0;
    *acc_s = *acc_s;
}

static int64_t ref_interp64(const uint32_t *code, int64_t acc) {
    size_t pc = 0;
    for (;;) {
        uint32_t op = code[pc] & 255u;
        if (op >= 64u) return acc;
        pc++;
        int64_t c = (int64_t)((op * 7u + 3u) & 255u);
        switch (op & 3u) {
            case 0: acc = (int64_t)((uint64_t)acc + (uint64_t)c); break;
            case 1: acc ^= c; break;
            case 2: acc = (int64_t)((uint64_t)acc * 3ULL + (uint64_t)c); break;
            case 3: acc = (int64_t)((uint64_t)acc - (uint64_t)c); break;
        }
    }
}

static int64_t ref_small8(const uint32_t *code, int64_t acc) {
    size_t pc = 0;
    for (;;) {
        uint32_t op = code[pc] & 255u;
        if (op >= 8u) return acc;
        pc++;
        acc = (int64_t)((uint64_t)acc + (uint64_t)(op * 11u + 1u));
    }
}

int main(void) {
    enum { N = 50000 };
    uint32_t *prog = (uint32_t *)malloc((N + 1) * sizeof(uint32_t));
    if (!prog) return 2;
    uint64_t s = 0x123456789abcdef0ULL;
    int bad = 0;

    /* Full 50,000-step pseudo-random program with dirty upper 24 bits in opcodes */
    for (int i = 0; i < N; i++) {
        s = s * 6364136223846793005ULL + 1442695040888963407ULL;
        uint32_t op = (uint32_t)((s >> 32) & 63u);
        uint32_t dirty = (uint32_t)(s & 0xffffff00u);
        prog[i] = dirty | op;
    }
    prog[N] = 0xdeadbe00u | 64u;
    int64_t got = interp64(prog, 42);
    int64_t want = ref_interp64(prog, 42);
    if (got != want) {
        fprintf(stderr, "interp64 mismatch: got=%lld want=%lld\n", (long long)got, (long long)want);
        bad++;
    }
    int64_t bgot = bigframe64(prog, 42);
    if (bgot != want) {
        fprintf(stderr, "bigframe64 mismatch: got=%lld want=%lld\n", (long long)bgot, (long long)want);
        bad++;
    }

    /* Every single opcode 0..63 individually + default 64..255 */
    for (uint32_t op = 0; op < 80; op++) {
        uint32_t tiny[3] = { 0xabc00000u | op, 0x12300000u | ((op * 13u) & 63u), 99u };
        int64_t g = interp64(tiny, (int64_t)op - 100);
        int64_t w = ref_interp64(tiny, (int64_t)op - 100);
        if (g != w) {
            fprintf(stderr, "interp64 op=%u mismatch: got=%lld want=%lld\n", op, (long long)g, (long long)w);
            bad++;
        }
    }

    /* small8 */
    for (int i = 0; i < 4096; i++) {
        s = s * 6364136223846793005ULL + 1442695040888963407ULL;
        prog[i] = (uint32_t)(s & 0xffffff00u) | (uint32_t)((s >> 32) & 7u);
    }
    prog[4096] = 8u;
    int64_t sg = small8(prog, -7);
    int64_t sw = ref_small8(prog, -7);
    if (sg != sw) {
        fprintf(stderr, "small8 mismatch: got=%lld want=%lld\n", (long long)sg, (long long)sw);
        bad++;
    }

    /* interp256_ub: exercise all 255 non-exit opcodes + 255 exit */
    uint8_t *bprog = (uint8_t *)malloc(10001);
    if (!bprog) return 2;
    int64_t bwant = 17;
    for (int i = 0; i < 10000; i++) {
        uint8_t op = (uint8_t)(i < 255 ? i : ((i * 37 + 11) % 255));
        bprog[i] = op;
        int64_t c = (int64_t)((op * 13u + 5u) & 255u);
        bwant = (op & 1u) ? (bwant ^ c) : (int64_t)((uint64_t)bwant + (uint64_t)c);
    }
    bprog[10000] = 255u;
    int64_t bg = interp256_ub(bprog, 17);
    if (bg != bwant) {
        fprintf(stderr, "interp256_ub mismatch: got=%lld want=%lld\n", (long long)bg, (long long)bwant);
        bad++;
    }
    free(bprog);

    /* interp64_mask: dirty upper bits masked by 63, exit on 63 */
    int64_t mwant = -123;
    for (int i = 0; i < 4096; i++) {
        uint32_t op = (uint32_t)(i < 63 ? i : ((i * 29 + 7) % 63));
        prog[i] = 0xfeed0000u | (op + 64u * ((uint32_t)i & 3u));
        mwant = (int64_t)((uint64_t)mwant + (uint64_t)(op * 3u + 1u));
    }
    prog[4096] = 0xcafe0000u | 63u | 128u;
    int64_t mg = interp64_mask(prog, -123);
    if (mg != mwant) {
        fprintf(stderr, "interp64_mask mismatch: got=%lld want=%lld\n", (long long)mg, (long long)mwant);
        bad++;
    }

    /* extuw elision & soundness checks (dirty upper 32 bits must be cleared!) */
    int64_t tbl[256];
    for (int i = 0; i < 256; i++) tbl[i] = (int64_t)i * 0x100000003LL + 7;
    uint8_t idx_b = 0xf5u;
    if (extuw_elide(&idx_b, tbl) != tbl[0xf5u]) {
        fprintf(stderr, "extuw_elide mismatch\n");
        bad++;
    }
    union { double d; uint64_t u; } u;
    u.u = 0xdeadbeef87654321ULL;
    if ((uint64_t)extuw_keep_cast(u.d) != 0x87654321ULL) {
        fprintf(stderr, "extuw_keep_cast mismatch: got=0x%llx\n", (unsigned long long)extuw_keep_cast(u.d));
        bad++;
    }
    if ((uint64_t)extuw_keep_arg((int64_t)0xcafebabe12345678ULL) != 0x12345678ULL) {
        fprintf(stderr, "extuw_keep_arg mismatch: got=0x%llx\n", (unsigned long long)extuw_keep_arg((int64_t)0xcafebabe12345678ULL));
        bad++;
    }

    free(prog);
    printf("p_threaded_jtbl bad %d\n", bad);
    return bad ? 1 : 0;
}
'''
with open(os.path.join(out_dir, "driver.c"), "w") as f:
    f.write(c_src)
PYEOF

# 1. Codegen checks across all 4 targets (text + --obj)
for T in amd64_sysv amd64_win arm64 arm64_apple; do
  "$QBE" -t "$T" -o "$TMP_DIR/interp_$T.s" "$F/interp.ssa"
  "$QBE" -t "$T" --obj -o "$TMP_DIR/interp_$T.o" "$F/interp.ssa"
done

python3 -SE - "$TMP_DIR" <<'PYEOF'
import re, sys

td = sys.argv[1]

def split_fn(text, name):
    # Matches `name:` or `_name:` through `/* end function name */`
    m = re.search(rf'^_?{name}:\n.*?/\* end function {name} \*/', text, re.M | re.S)
    if not m:
        raise SystemExit(f"FAIL: p_threaded_jtbl missing function {name}")
    return m.group(0)

for t in ("amd64_sysv", "amd64_win"):
    s = open(f"{td}/interp_{t}.s").read()
    big = split_fn(s, "interp64")
    bf = split_fn(s, "bigframe64")
    small = split_fn(s, "small8")
    for label, body in (("interp64", big), ("bigframe64", bf)):
        n_jmp = body.count("jmpq *%r11")
        n_tbl = len(re.findall(r'^\.?L?jt\d+:', body, re.M))
        if n_jmp < 60 or n_tbl != 1:
            raise SystemExit(f"FAIL: p_threaded_jtbl {t} {label}: jmp={n_jmp} tbl={n_tbl}")
    n_small_jmp = small.count("jmpq *%r11")
    n_small_tbl = len(re.findall(r'^\.?L?jt\d+:', small, re.M))
    if n_small_jmp != 1 or n_small_tbl != 1:
        raise SystemExit(f"FAIL: p_threaded_jtbl {t} small8: jmp={n_small_jmp} tbl={n_small_tbl}")
    # Unproven bounds (and 255 with njtbl=64) must keep cmpl+jae.
    if big.count("cmpl $64") < 60 or big.count("jae ") < 60:
        raise SystemExit(f"FAIL: p_threaded_jtbl {t} interp64 missing bounds check")
    # Proven bounds (256-arm loadub and 64-arm and 63) must elide cmpl+jae completely.
    u256 = split_fn(s, "interp256_ub")
    m64 = split_fn(s, "interp64_mask")
    if u256.count("jmpq *%r11") < 250 or u256.count("cmpl ") != 0 or u256.count("jae ") != 0:
        raise SystemExit(f"FAIL: p_threaded_jtbl {t} interp256_ub: jmp={u256.count('jmpq *%r11')} cmpl={u256.count('cmpl ')} jae={u256.count('jae ')}")
    if m64.count("jmpq *%r11") < 60 or m64.count("cmpl ") != 0 or m64.count("jae ") != 0:
        raise SystemExit(f"FAIL: p_threaded_jtbl {t} interp64_mask: jmp={m64.count('jmpq *%r11')} cmpl={m64.count('cmpl ')} jae={m64.count('jae ')}")
    # Redundant same-reg Oextuw after loadub must be elided on amd64.
    ee = split_fn(s, "extuw_elide")
    if re.search(r'\bmovl\s+%e\w+,\s+%e\w+', ee):
        raise SystemExit(f"FAIL: p_threaded_jtbl {t} extuw_elide kept redundant movl:\n{ee}")

for t in ("arm64", "arm64_apple"):
    s = open(f"{td}/interp_{t}.s").read()
    big = split_fn(s, "interp64")
    bf = split_fn(s, "bigframe64")
    small = split_fn(s, "small8")
    for label, body in (("interp64", big), ("bigframe64", bf)):
        n_br = len(re.findall(r'\bbr\s+x17\b', body))
        n_tbl = len(re.findall(r'^(?:\.L|L)jt\d+:', body, re.M))
        if n_br < 60 or n_tbl != 1:
            raise SystemExit(f"FAIL: p_threaded_jtbl {t} {label}: br={n_br} tbl={n_tbl}")
    # Regression guard: bigframe64's header load must emit x17 address setup on every
    # threaded copy rather than mutating ht->ins in place on the first emission.
    n_bf_ldr_x17 = len(re.findall(r'\bldr\s+\w+,\s*\[x17\]', bf))
    n_bf_add_x17 = len(re.findall(r'\badd\s+x17,\s*x29,', bf))
    if n_bf_ldr_x17 >= 60 and n_bf_add_x17 < 60:
        raise SystemExit(f"FAIL: p_threaded_jtbl {t} bigframe64: in-place fixarg mutation (ldr [x17]={n_bf_ldr_x17}, add x17,x29={n_bf_add_x17})")
    n_small_br = len(re.findall(r'\bbr\s+x17\b', small))
    n_small_tbl = len(re.findall(r'^(?:\.L|L)jt\d+:', small, re.M))
    if n_small_br != 1 or n_small_tbl != 1:
        raise SystemExit(f"FAIL: p_threaded_jtbl {t} small8: br={n_small_br} tbl={n_small_tbl}")
    # Unproven bounds must keep cmp+bhs; proven bounds (loadub 256 / and 63) must elide them.
    if len(re.findall(r'\bbhs\b', big)) < 60:
        raise SystemExit(f"FAIL: p_threaded_jtbl {t} interp64 missing bhs bounds check")
    u256 = split_fn(s, "interp256_ub")
    m64 = split_fn(s, "interp64_mask")
    if len(re.findall(r'\bbr\s+x17\b', u256)) < 250 or re.search(r'\b(cmp|bhs|bcc)\b', u256):
        raise SystemExit(f"FAIL: p_threaded_jtbl {t} interp256_ub kept bounds check")
    if len(re.findall(r'\bbr\s+x17\b', m64)) < 60 or re.search(r'\b(cmp|bhs|bcc)\b', m64):
        raise SystemExit(f"FAIL: p_threaded_jtbl {t} interp64_mask kept bounds check")

# Direct --obj byte checks across all 4 targets (ELF, COFF, Mach-O):
for t in ("amd64_sysv", "amd64_win"):
    amd_obj = open(f"{td}/interp_{t}.o", "rb").read()
    n_amd_obj = amd_obj.count(b"\x41\xff\xe3")
    if n_amd_obj < 120:
        raise SystemExit(f"FAIL: p_threaded_jtbl {t} --obj: expected >=120 jmpq *%r11, got {n_amd_obj}")
for t in ("arm64", "arm64_apple"):
    arm_obj = open(f"{td}/interp_{t}.o", "rb").read()
    n_arm_obj = arm_obj.count(b"\x20\x02\x1f\xd6")
    if n_arm_obj < 120:
        raise SystemExit(f"FAIL: p_threaded_jtbl {t} --obj: expected >=120 br x17, got {n_arm_obj}")
print("p_threaded_jtbl codegen ok (4 targets text + --obj, bigframe64 arm64 fixarg guard ok)")
PYEOF

# 2. ARM64 > 1 MiB far fallback check (text + --obj)
"$QBE" -t arm64 -o "$TMP_DIR/far_arm64.s" "$F/far_arm64.ssa"
"$QBE" -t arm64_apple -o "$TMP_DIR/far_arm64_apple.s" "$F/far_arm64.ssa"
"$QBE" -t arm64_apple --obj -o "$TMP_DIR/far_arm64_apple.o" "$F/far_arm64.ssa"
python3 -SE - "$TMP_DIR" <<'PYEOF'
import re, sys
td = sys.argv[1]
for t in ("arm64", "arm64_apple"):
    s = open(f"{td}/far_{t}.s").read()
    n_br = len(re.findall(r'\bbr\s+x17\b', s))
    if n_br != 1:
        raise SystemExit(f"FAIL: p_threaded_jtbl far_{t}: expected far=1 fallback (1 br x17), got {n_br}")
arm_obj = open(f"{td}/far_arm64_apple.o", "rb").read()
n_br_obj = arm_obj.count(b"\x20\x02\x1f\xd6")
if n_br_obj != 1:
    raise SystemExit(f"FAIL: p_threaded_jtbl far_arm64_apple --obj: expected far=1 fallback (1 br x17), got {n_br_obj}")
print("p_threaded_jtbl arm64 far=1 fallback ok")
PYEOF

# 3. Host execution against C oracle (text + --obj)
HOST_S="$(uname -s)"
HOST_M="$(uname -m)"
OBJ=0
case "$HOST_S/$HOST_M" in
  Linux/x86_64|Linux/amd64) HT=amd64_sysv; OBJ=1 ;;
  Linux/aarch64|Linux/arm64) HT=arm64 ;;
  Darwin/arm64|Darwin/aarch64) HT=arm64_apple; OBJ=1 ;;
  *) HT="" ;;
esac

if [ -n "$HT" ]; then
  "$CC_BIN" -O1 "$F/driver.c" "$TMP_DIR/interp_$HT.s" -o "$TMP_DIR/run_text"
  OUT=$("$TMP_DIR/run_text")
  [ "$OUT" = "p_threaded_jtbl bad 0" ] || fail "host text: $OUT"
  echo "p_threaded_jtbl host text ($HT): $OUT"
  if [ "$OBJ" = 1 ]; then
    "$CC_BIN" -O1 "$F/driver.c" "$TMP_DIR/interp_$HT.o" -o "$TMP_DIR/run_obj"
    OUT=$("$TMP_DIR/run_obj")
    [ "$OUT" = "p_threaded_jtbl bad 0" ] || fail "host obj: $OUT"
    echo "p_threaded_jtbl host obj ($HT): $OUT"
  fi
fi

if [ "$HT" = amd64_sysv ] && command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 && command -v qemu-aarch64 >/dev/null 2>&1; then
  aarch64-linux-gnu-gcc -static -O1 "$F/driver.c" "$TMP_DIR/interp_arm64.s" -o "$TMP_DIR/run_arm64_text"
  OUT=$(qemu-aarch64 "$TMP_DIR/run_arm64_text")
  [ "$OUT" = "p_threaded_jtbl bad 0" ] || fail "qemu-aarch64 text: $OUT"
  aarch64-linux-gnu-gcc -static -O1 "$F/driver.c" "$TMP_DIR/interp_arm64.o" -o "$TMP_DIR/run_arm64_obj"
  OUT=$(qemu-aarch64 "$TMP_DIR/run_arm64_obj")
  [ "$OUT" = "p_threaded_jtbl bad 0" ] || fail "qemu-aarch64 obj: $OUT"
  echo "p_threaded_jtbl qemu-aarch64 text & obj: $OUT"
fi

# 4. ASan + UBSan QBE replay (text + --obj)
SAN_QBE=""
if [ -n "${PION_QBE_SAN:-}" ] && [ -x "$PION_QBE_SAN" ]; then
  SAN_QBE="$PION_QBE_SAN"
else
  SAN_RC=0
  CC="$CC_BIN" sh "$ROOT_DIR/scripts/build-qbe-san.sh" "$TMP_DIR/sanq" || SAN_RC=$?
  if [ "$SAN_RC" -eq 0 ]; then
    SAN_QBE="$TMP_DIR/sanq/qbe"
  elif [ "$SAN_RC" -ne 77 ]; then
    fail "ASan+UBSan QBE build failed (exit $SAN_RC)"
  fi
fi
if [ -n "$SAN_QBE" ]; then
  export ASAN_OPTIONS="detect_leaks=0:halt_on_error=1:detect_stack_use_after_return=0:fast_unwind_on_malloc=0:quarantine_size_mb=16"
  export UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1"
  for T in amd64_sysv amd64_win arm64 arm64_apple; do
    "$SAN_QBE" -t "$T" -o "$TMP_DIR/san_$T.s" "$F/interp.ssa" 2> "$TMP_DIR/san_$T.err"
    [ ! -s "$TMP_DIR/san_$T.err" ] || { cat "$TMP_DIR/san_$T.err" >&2; fail "san $T stderr"; }
    cmp "$TMP_DIR/interp_$T.s" "$TMP_DIR/san_$T.s" || fail "san $T text mismatch"
  done
  for T in amd64_sysv amd64_win arm64 arm64_apple; do
    "$SAN_QBE" -t "$T" --obj -o "$TMP_DIR/san_$T.o" "$F/interp.ssa" 2> "$TMP_DIR/san_$T.o.err"
    [ ! -s "$TMP_DIR/san_$T.o.err" ] || { cat "$TMP_DIR/san_$T.o.err" >&2; fail "san $T --obj stderr"; }
    cmp "$TMP_DIR/interp_$T.o" "$TMP_DIR/san_$T.o" || fail "san $T --obj mismatch"
  done
  echo "p_threaded_jtbl ASan+UBSan QBE: 8 outputs (4 text + 4 --obj) clean and equal to out/qbe"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
  fail "needs ASan+UBSan (PION_REQUIRE_SANITIZERS=1)"
fi

echo "PASS: p_threaded_jtbl"
