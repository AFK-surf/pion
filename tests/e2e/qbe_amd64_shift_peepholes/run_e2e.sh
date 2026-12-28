#!/bin/sh
# Regression tests for QBE amd64 shift peepholes:
#   1. Fixed non-zero Kw shift/rotate (shl/shr/sar/ror) sets w32 in emit.c & elf.c,
#      eliding a redundant same-register Oextuw (movl %r, %r / mov r, r).
#      Zero, multiples of 32, variable counts, Kl shifts, and cross-BB keep extuw.
#   2. Single-use same-block Oand mask on a variable shift/rotate count is elided
#      when the mask covers all hardware-read count bits (31 for Kw, 63 for Kl).
#      Partial masks (& 31 for Kl, & 7, & 15, & 47), multi-use, cross-BB, and
#      self-shifts (%m op %m) keep the `and`.
set -eu

PIONC="${1:-}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
CC_BIN="${CC:-cc}"

if [ ! -x "$QBE" ]; then
  echo "FAIL: QBE binary not found at $QBE" >&2
  exit 1
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/shifts.ssa" <<'EOF'
# --- Opt 1 positive: fixed non-zero Kw shift/rotate + l extuw ---
# dirty_id(x) returns x in %rax so the Kw shift operates directly on %eax
# and the following l extuw is a same-register %eax -> %eax extension.
export function l $z_shr16(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w shr %v, 16
  %r =l extuw %t
  ret %r
}

export function l $z_shl1(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w shl %v, 1
  %r =l extuw %t
  ret %r
}

export function l $z_sar7(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w sar %v, 7
  %r =l extuw %t
  ret %r
}

export function l $z_ror13(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w ror %v, 13
  %r =l extuw %t
  ret %r
}

export function l $z_shl33(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w shl %v, 33
  %r =l extuw %t
  ret %r
}

export function l $z_shr257(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w shr %v, 257
  %r =l extuw %t
  ret %r
}

export function l $z_shr_neg1(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w shr %v, -1
  %r =l extuw %t
  ret %r
}

# --- Opt 1 negative: must keep extuw ---
export function l $zn_shr0(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w shr %v, 0
  %r =l extuw %t
  ret %r
}

export function l $zn_shl0(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w shl %v, 0
  %r =l extuw %t
  ret %r
}

export function l $zn_sar0(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w sar %v, 0
  %r =l extuw %t
  ret %r
}

export function l $zn_ror0(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w ror %v, 0
  %r =l extuw %t
  ret %r
}

export function l $zn_shr32(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w shr %v, 32
  %r =l extuw %t
  ret %r
}

export function l $zn_shl32(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w shl %v, 32
  %r =l extuw %t
  ret %r
}

export function l $zn_sar32(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w sar %v, 32
  %r =l extuw %t
  ret %r
}

export function l $zn_ror32(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w ror %v, 32
  %r =l extuw %t
  ret %r
}

export function l $zn_shr256(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w shr %v, 256
  %r =l extuw %t
  ret %r
}

export function l $zn_shr_neg32(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =w shr %v, -32
  %r =l extuw %t
  ret %r
}

export function l $zn_var(l %x, w %c) {
@start
  %v =l call $dirty_id(l %x)
  %t =w shr %v, %c
  %r =l extuw %t
  ret %r
}

export function l $zn_kl_shr16(l %x) {
@start
  %v =l call $dirty_id(l %x)
  %t =l shr %v, 16
  %r =l extuw %t
  ret %r
}

export function l $zn_cross_bb(l %x, w %flag) {
@start
  %v =l call $dirty_id(l %x)
  %t =w shr %v, 16
  jnz %flag, @ext, @other
@ext
  %r =l extuw %t
  ret %r
@other
  %s =w add %t, 1
  %q =l extuw %s
  ret %q
}

# --- Opt 2 positive: redundant low-bit mask on variable shift count ---
export function l $m_l_shr63(l %x, l %c) {
@start
  %m =l and %c, 63
  %r =l shr %x, %m
  ret %r
}

export function l $m_l_shl63(l %x, l %c) {
@start
  %m =l and %c, 63
  %r =l shl %x, %m
  ret %r
}

export function l $m_l_sar63(l %x, l %c) {
@start
  %m =l and %c, 63
  %r =l sar %x, %m
  ret %r
}

export function l $m_l_ror63(l %x, l %c) {
@start
  %m =l and %c, 63
  %r =l ror %x, %m
  ret %r
}

export function l $m_l_shr_ff(l %x, l %c) {
@start
  %m =l and %c, 255
  %r =l shr %x, %m
  ret %r
}

export function l $m_l_shl_neg1(l %x, l %c) {
@start
  %m =l and %c, -1
  %r =l shl %x, %m
  ret %r
}

export function l $m_l_shr_rev(l %x, l %c) {
@start
  %m =l and 63, %c
  %r =l shr %x, %m
  ret %r
}

export function l $m_l_shr_hi(l %x, l %c) {
@start
  %m =l and %c, 4294967359
  %r =l shr %x, %m
  ret %r
}

export function l $m_l_shr127(l %x, l %c) {
@start
  %m =l and %c, 127
  %r =l shr %x, %m
  ret %r
}

export function w $m_w_shr31(w %x, w %c) {
@start
  %m =w and %c, 31
  %r =w shr %x, %m
  ret %r
}

export function w $m_w_shl31(w %x, w %c) {
@start
  %m =w and %c, 31
  %r =w shl %x, %m
  ret %r
}

export function w $m_w_sar31(w %x, w %c) {
@start
  %m =w and %c, 31
  %r =w sar %x, %m
  ret %r
}

export function w $m_w_ror31(w %x, w %c) {
@start
  %m =w and %c, 31
  %r =w ror %x, %m
  ret %r
}

export function l $m_w63_l_shr(l %x, w %c) {
@start
  %m =w and %c, 63
  %r =l shr %x, %m
  ret %r
}

export function w $m_l63_w_shr(w %x, l %c) {
@start
  %m =l and %c, 63
  %r =w shr %x, %m
  ret %r
}

export function w $m_w_sar_ff(w %x, w %c) {
@start
  %m =w and %c, 255
  %r =w sar %x, %m
  ret %r
}

# --- Opt 2 negative: must keep `and` ---
export function l $mn_l_shr31(l %x, l %c) {
@start
  %m =l and %c, 31
  %r =l shr %x, %m
  ret %r
}

export function l $mn_l_shr7(l %x, l %c) {
@start
  %m =l and %c, 7
  %r =l shr %x, %m
  ret %r
}

export function w $mn_w_shr15(w %x, w %c) {
@start
  %m =w and %c, 15
  %r =w shr %x, %m
  ret %r
}

export function l $mn_w47_l_shr(l %x, w %c) {
@start
  %m =w and %c, 47
  %r =l shr %x, %m
  ret %r
}

export function l $mn_multi_use(l %x, l %c) {
@start
  %m =l and %c, 63
  %r =l shr %x, %m
  %o =l add %r, %m
  ret %o
}

export function l $mn_cross_bb(l %x, l %c, w %n) {
@start
  %m =l and %c, 63
  %z =w ceqw %n, 0
  jnz %z, @alt, @loop
@loop
  %i =w phi @start %n, @loop %i1
  %cur =l phi @start %x, @loop %cur1
  %cur1 =l shr %cur, %m
  %i1 =w sub %i, 1
  jnz %i1, @loop, @done
@done
  ret %cur1
@alt
  ret %x
}

export function l $mn_self_shift(l %c) {
@start
  %m =l and %c, 63
  %r =l shr %m, %m
  ret %r
}
EOF

cat > "$TMP_DIR/driver.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

__attribute__((noinline))
uint64_t dirty_id(uint64_t x) { return x; }

extern uint64_t z_shr16(uint64_t);
extern uint64_t z_shl1(uint64_t);
extern uint64_t z_sar7(uint64_t);
extern uint64_t z_ror13(uint64_t);
extern uint64_t z_shl33(uint64_t);
extern uint64_t z_shr257(uint64_t);
extern uint64_t z_shr_neg1(uint64_t);

extern uint64_t zn_shr0(uint64_t);
extern uint64_t zn_shl0(uint64_t);
extern uint64_t zn_sar0(uint64_t);
extern uint64_t zn_ror0(uint64_t);
extern uint64_t zn_shr32(uint64_t);
extern uint64_t zn_shl32(uint64_t);
extern uint64_t zn_sar32(uint64_t);
extern uint64_t zn_ror32(uint64_t);
extern uint64_t zn_shr256(uint64_t);
extern uint64_t zn_shr_neg32(uint64_t);
extern uint64_t zn_var(uint64_t, uint32_t);
extern uint64_t zn_kl_shr16(uint64_t);
extern uint64_t zn_cross_bb(uint64_t, uint32_t);

extern uint64_t m_l_shr63(uint64_t, uint64_t);
extern uint64_t m_l_shl63(uint64_t, uint64_t);
extern uint64_t m_l_sar63(uint64_t, uint64_t);
extern uint64_t m_l_ror63(uint64_t, uint64_t);
extern uint64_t m_l_shr_ff(uint64_t, uint64_t);
extern uint64_t m_l_shl_neg1(uint64_t, uint64_t);
extern uint64_t m_l_shr_rev(uint64_t, uint64_t);
extern uint64_t m_l_shr_hi(uint64_t, uint64_t);
extern uint64_t m_l_shr127(uint64_t, uint64_t);
extern uint32_t m_w_shr31(uint32_t, uint32_t);
extern uint32_t m_w_shl31(uint32_t, uint32_t);
extern uint32_t m_w_sar31(uint32_t, uint32_t);
extern uint32_t m_w_ror31(uint32_t, uint32_t);
extern uint64_t m_w63_l_shr(uint64_t, uint32_t);
extern uint32_t m_l63_w_shr(uint32_t, uint64_t);
extern uint32_t m_w_sar_ff(uint32_t, uint32_t);

extern uint64_t mn_l_shr31(uint64_t, uint64_t);
extern uint64_t mn_l_shr7(uint64_t, uint64_t);
extern uint32_t mn_w_shr15(uint32_t, uint32_t);
extern uint64_t mn_w47_l_shr(uint64_t, uint32_t);
extern uint64_t mn_multi_use(uint64_t, uint64_t);
extern uint64_t mn_cross_bb(uint64_t, uint64_t, uint32_t);
extern uint64_t mn_self_shift(uint64_t);

static uint32_t ror32(uint32_t x, unsigned c) {
  c &= 31u;
  return c ? (uint32_t)((x >> c) | (x << (32u - c))) : x;
}

static uint64_t ror64(uint64_t x, unsigned c) {
  c &= 63u;
  return c ? ((x >> c) | (x << (64u - c))) : x;
}

static void chk64(const char *name, uint64_t got, uint64_t want, uint64_t x, uint64_t c) {
  if (got != want) {
    fprintf(stderr, "FAIL %s x=0x%llx c=0x%llx got=0x%llx want=0x%llx\n",
            name, (unsigned long long)x, (unsigned long long)c,
            (unsigned long long)got, (unsigned long long)want);
    exit(1);
  }
}

static void chk32(const char *name, uint32_t got, uint32_t want, uint32_t x, uint64_t c) {
  if (got != want) {
    fprintf(stderr, "FAIL %s x=0x%x c=0x%llx got=0x%x want=0x%x\n",
            name, x, (unsigned long long)c, got, want);
    exit(1);
  }
}

int main(void) {
  static const uint64_t vals[] = {
    0ULL,
    1ULL,
    0xdeadbeef12345678ULL,
    0xffffffff80000001ULL,
    0x12345678deadbeefULL,
    0x8000000000000001ULL,
    0xffffffffffffffffULL,
  };
  static const uint64_t cnts[] = {
    0ULL, 1ULL, 7ULL, 8ULL, 15ULL, 16ULL, 31ULL, 32ULL, 33ULL,
    47ULL, 48ULL, 63ULL, 64ULL, 65ULL, 95ULL, 127ULL, 255ULL, 256ULL, 257ULL,
    (uint64_t)-1LL, (uint64_t)-7LL, (uint64_t)-32LL, 0x123456789abcdef5ULL,
  };
  size_t nv = sizeof(vals) / sizeof(vals[0]);
  size_t nc = sizeof(cnts) / sizeof(cnts[0]);

  for (size_t i = 0; i < nv; i++) {
    uint64_t x = vals[i];
    uint32_t xw = (uint32_t)x;
    chk64("z_shr16", z_shr16(x), (uint64_t)(xw >> 16), x, 16);
    chk64("z_shl1", z_shl1(x), (uint64_t)(uint32_t)(xw << 1), x, 1);
    chk64("z_sar7", z_sar7(x), (uint64_t)(uint32_t)((int32_t)xw >> 7), x, 7);
    chk64("z_ror13", z_ror13(x), (uint64_t)ror32(xw, 13), x, 13);
    chk64("z_shl33", z_shl33(x), (uint64_t)(uint32_t)(xw << 1), x, 33);
    chk64("z_shr257", z_shr257(x), (uint64_t)(xw >> 1), x, 257);
    chk64("z_shr_neg1", z_shr_neg1(x), (uint64_t)(xw >> 31), x, (uint64_t)-1LL);

    chk64("zn_shr0", zn_shr0(x), (uint64_t)xw, x, 0);
    chk64("zn_shl0", zn_shl0(x), (uint64_t)xw, x, 0);
    chk64("zn_sar0", zn_sar0(x), (uint64_t)xw, x, 0);
    chk64("zn_ror0", zn_ror0(x), (uint64_t)xw, x, 0);
    chk64("zn_shr32", zn_shr32(x), (uint64_t)xw, x, 32);
    chk64("zn_shl32", zn_shl32(x), (uint64_t)xw, x, 32);
    chk64("zn_sar32", zn_sar32(x), (uint64_t)xw, x, 32);
    chk64("zn_ror32", zn_ror32(x), (uint64_t)xw, x, 32);
    chk64("zn_shr256", zn_shr256(x), (uint64_t)xw, x, 256);
    chk64("zn_shr_neg32", zn_shr_neg32(x), (uint64_t)xw, x, (uint64_t)-32LL);
    chk64("zn_kl_shr16", zn_kl_shr16(x), (uint64_t)(uint32_t)(x >> 16), x, 16);
    chk64("zn_cross_bb_1", zn_cross_bb(x, 1), (uint64_t)(xw >> 16), x, 1);
    chk64("zn_cross_bb_0", zn_cross_bb(x, 0), (uint64_t)(uint32_t)((xw >> 16) + 1u), x, 0);

    for (size_t j = 0; j < nc; j++) {
      uint64_t c = cnts[j];
      uint32_t cw = (uint32_t)c;
      chk64("zn_var", zn_var(x, cw), (uint64_t)(xw >> (cw & 31u)), x, c);

      chk64("m_l_shr63", m_l_shr63(x, c), x >> (c & 63u), x, c);
      chk64("m_l_shl63", m_l_shl63(x, c), x << (c & 63u), x, c);
      chk64("m_l_sar63", m_l_sar63(x, c), (uint64_t)((int64_t)x >> (c & 63u)), x, c);
      chk64("m_l_ror63", m_l_ror63(x, c), ror64(x, (unsigned)c), x, c);
      chk64("m_l_shr_ff", m_l_shr_ff(x, c), x >> (c & 63u), x, c);
      chk64("m_l_shl_neg1", m_l_shl_neg1(x, c), x << (c & 63u), x, c);
      chk64("m_l_shr_rev", m_l_shr_rev(x, c), x >> (c & 63u), x, c);
      chk64("m_l_shr_hi", m_l_shr_hi(x, c), x >> (c & 63u), x, c);
      chk64("m_l_shr127", m_l_shr127(x, c), x >> (c & 63u), x, c);

      chk32("m_w_shr31", m_w_shr31(xw, cw), xw >> (cw & 31u), xw, c);
      chk32("m_w_shl31", m_w_shl31(xw, cw), (uint32_t)(xw << (cw & 31u)), xw, c);
      chk32("m_w_sar31", m_w_sar31(xw, cw), (uint32_t)((int32_t)xw >> (cw & 31u)), xw, c);
      chk32("m_w_ror31", m_w_ror31(xw, cw), ror32(xw, (unsigned)cw), xw, c);
      chk64("m_w63_l_shr", m_w63_l_shr(x, cw), x >> (cw & 63u), x, c);
      chk32("m_l63_w_shr", m_l63_w_shr(xw, c), xw >> (c & 31u), xw, c);
      chk32("m_w_sar_ff", m_w_sar_ff(xw, cw), (uint32_t)((int32_t)xw >> (cw & 31u)), xw, c);

      chk64("mn_l_shr31", mn_l_shr31(x, c), x >> (c & 31u), x, c);
      chk64("mn_l_shr7", mn_l_shr7(x, c), x >> (c & 7u), x, c);
      chk32("mn_w_shr15", mn_w_shr15(xw, cw), xw >> (cw & 15u), xw, c);
      chk64("mn_w47_l_shr", mn_w47_l_shr(x, cw), x >> (cw & 47u), x, c);
      chk64("mn_multi_use", mn_multi_use(x, c), (x >> (c & 63u)) + (c & 63u), x, c);
      chk64("mn_cross_bb_1", mn_cross_bb(x, c, 1), x >> (c & 63u), x, c);
      chk64("mn_cross_bb_2", mn_cross_bb(x, c, 2), (x >> (c & 63u)) >> (c & 63u), x, c);
      chk64("mn_cross_bb_0", mn_cross_bb(x, c, 0), x, x, c);
    }
  }
  for (size_t j = 0; j < nc; j++) {
    uint64_t c = cnts[j];
    uint64_t m = c & 63u;
    chk64("mn_self_shift", mn_self_shift(c), m >> m, c, c);
  }
  printf("SHIFT_PEEPHOLES_OK\n");
  return 0;
}
EOF

# Sanity emit for both SysV ELF and Win64 COFF (text + --obj).
for T in amd64_sysv amd64_win; do
  "$QBE" -t "$T" -o "$TMP_DIR/$T.s" "$TMP_DIR/shifts.ssa"
  "$QBE" -t "$T" --obj -o "$TMP_DIR/$T.o" "$TMP_DIR/shifts.ssa"
  [ -s "$TMP_DIR/$T.s" ] || { echo "FAIL: empty $T.s" >&2; exit 1; }
  [ -s "$TMP_DIR/$T.o" ] || { echo "FAIL: empty $T.o" >&2; exit 1; }
done

# Inspect text (.s) for both amd64_sysv and amd64_win, and direct ELF (--obj)
# on amd64_sysv whenever an x86_64 disassembler is available (required on Linux x86_64).
check_listing() {
  mode="$1"
  label="$2"
  path="$3"
  python3 -S -E - "$mode" "$label" "$path" <<'PYEOF'
import re
import sys

mode, label, path = sys.argv[1], sys.argv[2], sys.argv[3]

REG32 = {
    "eax", "ebx", "ecx", "edx", "esi", "edi", "ebp", "esp",
    "r8d", "r9d", "r10d", "r11d", "r12d", "r13d", "r14d", "r15d",
}
REG64_TO_REG32 = {
    "rax": "eax", "rbx": "ebx", "rcx": "ecx", "rdx": "edx",
    "rsi": "esi", "rdi": "edi", "rbp": "ebp", "rsp": "esp",
    "r8": "r8d", "r9": "r9d", "r10": "r10d", "r11": "r11d",
    "r12": "r12d", "r13": "r13d", "r14": "r14d", "r15": "r15d",
}
REG64 = set(REG64_TO_REG32)
SHIFT_BASE = {
    "shl": "shl", "sal": "shl", "shll": "shl", "sall": "shl", "shlq": "shl", "salq": "shl",
    "shr": "shr", "shrl": "shr", "shrq": "shr",
    "sar": "sar", "sarl": "sar", "sarq": "sar",
    "ror": "ror", "rorl": "ror", "rorq": "ror",
}
COND_JMPS = {"je", "jz", "jne", "jnz", "ja", "jae", "jb", "jbe", "jg", "jge", "jl", "jle", "js", "jns"}
ALL_JMPS = COND_JMPS | {"jmp"}
KW_ADD_OPS = {"add", "addl", "lea", "leal", "inc", "incl"}
INT_RE = re.compile(r"^[+-]?(?:0[xX][0-9a-fA-F]+|[0-9]+)$")
STOP_RE = re.compile(r"^(?:\.globl|\.type|\.size|\.def|\.seh_endproc|\.section|\.text|\.data|/\*\s*end function)")
LOCAL_LBL_RE = re.compile(r"^(\.?L[A-Za-z0-9_.$]+):$")
GLOBAL_LBL_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*):$")
LOCAL_REF_RE = re.compile(r"^(?:\.[A-Za-z0-9_.$]+|l[a-z0-9_.$]+)$")
DIS_HDR_RE = re.compile(r"^[0-9a-fA-F]+\s+<([^>+]+)>:$")
DIS_INS_RE = re.compile(r"^\s*([0-9a-fA-F]+):\s+(.*)$")
RAW_BYTES_RE = re.compile(r"^(?:[0-9a-fA-F]{2}\s+)+")
HEX_ADDR_RE = re.compile(r"^(?:0[xX])?([0-9a-fA-F]+)$")

def strip_comment(s):
    s = s.split("#", 1)[0]
    s = re.sub(r"/\*.*?\*/", "", s)
    return s.strip()

def norm_op(op):
    op = op.strip()
    if op.startswith("%"):
        op = op[1:]
    return op.lower()

def parse_imm(op):
    op = op.strip()
    if mode == "att":
        if not op.startswith("$"):
            return None
        op = op[1:].strip()
    else:
        if "[" in op or "ptr" in op.lower():
            return None
    if INT_RE.match(op):
        return int(op, 0)
    return None

def parse_ins_text(text):
    text = strip_comment(text)
    if not text or text.startswith("."):
        return None
    text = re.sub(r"<[^>]*>", "", text).strip()
    if not text:
        return None
    parts = text.split(None, 1)
    mn = parts[0].lower()
    ops = [norm_op(x) for x in parts[1].split(",")] if len(parts) > 1 and parts[1].strip() else []
    return (mn, ops)

def parse_functions(text):
    funcs = {}
    cur = None
    lines = text.splitlines()
    if mode == "att":
        for raw in lines:
            s = raw.strip()
            if cur is None:
                m = GLOBAL_LBL_RE.match(s)
                if m:
                    cur = m.group(1)
                    funcs[cur] = []
                continue
            if STOP_RE.match(s):
                cur = None
                continue
            lm = LOCAL_LBL_RE.match(s)
            if lm:
                funcs[cur].append(("label", lm.group(1)))
                continue
            gm = GLOBAL_LBL_RE.match(s)
            if gm:
                cur = gm.group(1)
                funcs[cur] = []
                continue
            ins = parse_ins_text(s)
            if ins:
                funcs[cur].append(("ins", None, ins[0], ins[1]))
    else:
        for raw in lines:
            s = raw.rstrip()
            hm = DIS_HDR_RE.match(s.strip())
            if hm:
                cur = hm.group(1)
                funcs[cur] = []
                continue
            if cur is None:
                continue
            if not s.strip():
                cur = None
                continue
            im = DIS_INS_RE.match(s)
            if not im:
                continue
            addr = int(im.group(1), 16)
            rest = im.group(2)
            if "\t" in rest:
                tparts = [p for p in rest.split("\t") if p.strip()]
                insn_str = "\t".join(tparts[1:]) if len(tparts) >= 2 else tparts[0]
                if RAW_BYTES_RE.match(insn_str.strip()):
                    insn_str = RAW_BYTES_RE.sub("", insn_str.strip(), count=1)
            else:
                insn_str = RAW_BYTES_RE.sub("", rest.strip(), count=1)
            ins = parse_ins_text(insn_str)
            if ins:
                funcs[cur].append(("ins", addr, ins[0], ins[1]))
    return funcs

def insns_of(items):
    return [(mn, ops) for it in items if it[0] == "ins" for mn, ops in [(it[2], it[3])]]

def is_same_reg_mov32(mn, ops, reg=None):
    return (
        mn in ("mov", "movl")
        and len(ops) == 2
        and ops[0] == ops[1]
        and ops[0] in REG32
        and (reg is None or ops[0] == reg)
    )

def is_and_op(mn):
    return mn in ("and", "andb", "andw", "andl", "andq")

def is_and_imm(mn, ops, want):
    if mn not in ("and", "andl", "andq") or len(ops) != 2:
        return False
    imm_op = ops[0] if mode == "att" else ops[1]
    return parse_imm(imm_op) == want

def is_shift(mn, ops, width=None, base=None, need_cl=False, imm_byte=None):
    b = SHIFT_BASE.get(mn)
    if b is None or not ops:
        return False
    if base is not None and b != base:
        return False
    dst_op = ops[-1] if mode == "att" else ops[0]
    if width == "w":
        if mode == "att" and not mn.endswith("l"):
            return False
        if dst_op not in REG32:
            return False
    elif width == "l":
        if mode == "att" and not mn.endswith("q"):
            return False
        if dst_op not in REG64:
            return False
    if need_cl:
        if len(ops) != 2:
            return False
        cnt_op = ops[0] if mode == "att" else ops[1]
        return cnt_op == "cl"
    if imm_byte is not None:
        # LLVM 18/20/21 llvm-objdump -d -Mintel prints D1 shifts as unary `shl eax` / `shr eax`.
        if mode == "intel" and len(ops) == 1:
            return (imm_byte & 0xff) == 1
        if len(ops) != 2:
            return False
        cnt_op = ops[0] if mode == "att" else ops[1]
        v = parse_imm(cnt_op)
        return v is not None and (v & 0xff) == (imm_byte & 0xff)
    return True

def shift_dst_reg32(mn, ops, width):
    dst_op = ops[-1] if mode == "att" else ops[0]
    if width == "w":
        return dst_op
    return REG64_TO_REG32[dst_op]

def is_kw_add_to_reg(mn, ops, reg32):
    if mn not in KW_ADD_OPS or not ops:
        return False
    if mode == "att" and mn in ("add", "lea", "inc"):
        return False
    dst_op = ops[-1] if mode == "att" else ops[0]
    return dst_op == reg32

def reachable_from(blocks, start, excluded=frozenset()):
    if not blocks or start in excluded:
        return set()
    seen = set()
    stack = [start]
    while stack:
        u = stack.pop()
        if u in seen or u in excluded:
            continue
        seen.add(u)
        for v in blocks[u]["succs"]:
            if v not in seen and v not in excluded:
                stack.append(v)
    return seen

def compute_doms(blocks, entry=0):
    reach = reachable_from(blocks, entry)
    preds = {i: [] for i in reach}
    for u in reach:
        for v in blocks[u]["succs"]:
            if v in reach:
                preds[v].append(u)
    dom = {i: ({entry} if i == entry else set(reach)) for i in reach}
    changed = True
    while changed:
        changed = False
        for n in reach:
            if n == entry:
                continue
            if not preds[n]:
                new_d = {n}
            else:
                new_d = set.intersection(*(dom[p] for p in preds[n])) | {n}
            if new_d != dom[n]:
                dom[n] = new_d
                changed = True
    return dom, preds

def natural_loop_body(preds, hdr, tail):
    body = {hdr}
    if tail != hdr:
        body.add(tail)
        stack = [tail]
        while stack:
            x = stack.pop()
            for p in preds.get(x, ()):
                if p not in body:
                    body.add(p)
                    stack.append(p)
    return body

def jmp_target(mn, ops):
    if mn not in ALL_JMPS or len(ops) != 1:
        return None
    op = ops[0]
    if mode == "att":
        return op if LOCAL_REF_RE.match(op) else None
    m = HEX_ADDR_RE.match(op)
    return int(m.group(1), 16) if m else None

def build_blocks(items):
    if mode == "att":
        blocks = []
        lbl_to_idx = {}
        cur_lbl = "<entry>"
        cur_ins = []
        def flush():
            nonlocal cur_ins
            idx = len(blocks)
            if cur_lbl is not None:
                lbl_to_idx[cur_lbl.lower()] = idx
            blocks.append({"lbl": cur_lbl, "insns": cur_ins, "succs": []})
            cur_ins = []
        for it in items:
            if it[0] == "label":
                if cur_ins or cur_lbl is not None:
                    flush()
                cur_lbl = it[1]
            else:
                _, _, mn, ops = it
                cur_ins.append((mn, ops))
                if mn in ALL_JMPS or mn in ("ret", "retq"):
                    flush()
                    cur_lbl = None
        if cur_ins:
            flush()
        for i, blk in enumerate(blocks):
            if not blk["insns"]:
                if i + 1 < len(blocks):
                    blk["succs"].append(i + 1)
                continue
            mn, ops = blk["insns"][-1]
            if mn in ("ret", "retq"):
                continue
            tgt = jmp_target(mn, ops)
            tgt_idx = lbl_to_idx.get(tgt.lower()) if tgt is not None else None
            if mn == "jmp":
                if tgt_idx is not None:
                    blk["succs"].append(tgt_idx)
            else:
                if i + 1 < len(blocks):
                    blk["succs"].append(i + 1)
                if tgt_idx is not None and tgt_idx != (i + 1):
                    blk["succs"].append(tgt_idx)
        return blocks
    else:
        ins_items = [it for it in items if it[0] == "ins"]
        targets = set()
        for _, addr, mn, ops in ins_items:
            t = jmp_target(mn, ops)
            if t is not None:
                targets.add(t)
        blocks = []
        addr_to_idx = {}
        cur_addr = None
        cur_ins = []
        def flush():
            nonlocal cur_addr, cur_ins
            if not cur_ins:
                return
            idx = len(blocks)
            if cur_addr is not None:
                addr_to_idx[cur_addr] = idx
            blocks.append({"lbl": hex(cur_addr) if cur_addr is not None else "<entry>", "insns": cur_ins, "succs": []})
            cur_addr = None
            cur_ins = []
        for _, addr, mn, ops in ins_items:
            if cur_ins and addr in targets:
                flush()
            if cur_addr is None:
                cur_addr = addr
            cur_ins.append((mn, ops))
            if mn in ALL_JMPS or mn in ("ret", "retq"):
                flush()
        flush()
        for i, blk in enumerate(blocks):
            mn, ops = blk["insns"][-1]
            if mn in ("ret", "retq"):
                continue
            t = jmp_target(mn, ops)
            tgt_idx = addr_to_idx.get(t) if t is not None else None
            if mn == "jmp":
                if tgt_idx is not None:
                    blk["succs"].append(tgt_idx)
            else:
                if i + 1 < len(blocks):
                    blk["succs"].append(i + 1)
                if tgt_idx is not None and tgt_idx != (i + 1):
                    blk["succs"].append(tgt_idx)
        return blocks

def fmt_fn(items):
    out = []
    for it in items:
        if it[0] == "label":
            out.append(f"{it[1]}:")
        else:
            _, addr, mn, ops = it
            p = f"0x{addr:x}: " if addr is not None else "  "
            out.append(f"{p}{mn} {', '.join(ops)}".rstrip())
    return "\n".join(out)

def fail(fn, msg, items):
    sys.stderr.write(f"FAIL: [{label}] {fn}: {msg}\n{fmt_fn(items)}\n")
    sys.exit(1)

with open(path, "r", encoding="utf-8") as f:
    funcs = parse_functions(f.read())

def get_fn(name):
    items = funcs.get(name)
    if not items or not insns_of(items):
        sys.stderr.write(f"FAIL: [{label}] missing or empty function {name}\n")
        sys.exit(1)
    return items

no_zext_specs = [
    ("z_shr16", "shr", 16),
    ("z_shl1", "shl", 1),
    ("z_sar7", "sar", 7),
    ("z_ror13", "ror", 13),
    ("z_shl33", "shl", 33),
    ("z_shr257", "shr", 257),
    ("z_shr_neg1", "shr", -1),
]
for fn, base, imm in no_zext_specs:
    items = get_fn(fn)
    ins = insns_of(items)
    sh_match = next(
        ((mn, ops) for mn, ops in ins if is_shift(mn, ops, width="w", base=base, imm_byte=imm)),
        None,
    )
    if sh_match is None:
        fail(fn, f"missing expected Kw {base} imm8={imm & 0xff}", items)
    if any(is_same_reg_mov32(mn, ops) for mn, ops in ins):
        fail(fn, "kept redundant same-reg mov r32, r32", items)

has_zext_specs = [
    # Shift by 0 is folded away before emission; verify extuw on %eax still follows call.
    ("zn_shr0", "w", None, None, False),
    ("zn_shl0", "w", None, None, False),
    ("zn_sar0", "w", None, None, False),
    ("zn_ror0", "w", None, None, False),
    ("zn_shr32", "w", "shr", 32, False),
    ("zn_shl32", "w", "shl", 32, False),
    ("zn_sar32", "w", "sar", 32, False),
    ("zn_ror32", "w", "ror", 32, False),
    ("zn_shr256", "w", "shr", 256, False),
    ("zn_shr_neg32", "w", "shr", -32, False),
    ("zn_var", "w", "shr", None, True),
    ("zn_kl_shr16", "l", "shr", 16, False),
]
for fn, width, base, imm, need_cl in has_zext_specs:
    items = get_fn(fn)
    ins = insns_of(items)
    if base is None:
        anchor_idx = next(
            (i for i, (mn, _) in enumerate(ins) if mn in ("call", "callq")),
            None,
        )
        if anchor_idx is None:
            fail(fn, "missing expected call before extuw", items)
        target_reg = "eax"
    else:
        anchor_idx = next(
            (
                i for i, (mn, ops) in enumerate(ins)
                if is_shift(mn, ops, width=width, base=base, need_cl=need_cl, imm_byte=imm)
            ),
            None,
        )
        if anchor_idx is None:
            fail(fn, f"missing expected {width} {base} instruction", items)
        target_reg = shift_dst_reg32(ins[anchor_idx][0], ins[anchor_idx][1], width)
    if not any(is_same_reg_mov32(mn, ops, reg=target_reg) for mn, ops in ins[anchor_idx + 1:]):
        fail(fn, f"dropped required same-reg mov {target_reg}, {target_reg}", items)

# Dedicated cross-BB check for zn_cross_bb:
# Kw shr by 16 must precede the branch without a same-reg mov on its destination
# register before it; every non-add (@ext) path after the branch must execute a
# same-reg mov on that destination register before ret (independent @other paths
# that execute a 32-bit add to the destination register are allowed to omit it,
# and postopt-merged tails are also accepted).
items = get_fn("zn_cross_bb")
blocks = build_blocks(items)
b0_idx = next(
    (
        i for i, b in enumerate(blocks)
        if b["insns"]
        and b["insns"][-1][0] in COND_JMPS
        and len(b["succs"]) == 2
        and any(is_shift(mn, ops, width="w", base="shr", imm_byte=16) for mn, ops in b["insns"])
    ),
    None,
)
if b0_idx is None:
    fail("zn_cross_bb", "expected Kw shr 16 before conditional branch", items)
b0 = blocks[b0_idx]
sh_pos = next(
    i for i, (mn, ops) in enumerate(b0["insns"])
    if is_shift(mn, ops, width="w", base="shr", imm_byte=16)
)
target_reg = shift_dst_reg32(b0["insns"][sh_pos][0], b0["insns"][sh_pos][1], "w")
if any(is_same_reg_mov32(mn, ops, reg=target_reg) for mn, ops in b0["insns"][sh_pos + 1:]):
    fail("zn_cross_bb", f"same-reg mov {target_reg}, {target_reg} moved before branch", items)

def check_ext_branch(start_idx):
    saw_ext_zext = False
    stack = [start_idx]
    seen = set()
    while stack:
        idx = stack.pop()
        if idx in seen:
            continue
        seen.add(idx)
        blk = blocks[idx]
        stopped = False
        for mn, ops in blk["insns"]:
            if is_same_reg_mov32(mn, ops, reg=target_reg):
                saw_ext_zext = True
                stopped = True
                break
            if is_kw_add_to_reg(mn, ops, target_reg):
                stopped = True
                break
            if mn in ("ret", "retq"):
                return (saw_ext_zext, True)
        if not stopped:
            for s in blk["succs"]:
                stack.append(s)
    return (saw_ext_zext, False)

s0, s1 = b0["succs"]
saw0, bad0 = check_ext_branch(s0)
saw1, bad1 = check_ext_branch(s1)
if bad0 or bad1:
    fail("zn_cross_bb", f"@ext path reaches ret without same-reg mov {target_reg}, {target_reg}", items)
if not (saw0 or saw1):
    fail("zn_cross_bb", f"@ext branch missing same-reg mov {target_reg}, {target_reg}", items)

no_and_specs = [
    ("m_l_shr63", "l", "shr"),
    ("m_l_shl63", "l", "shl"),
    ("m_l_sar63", "l", "sar"),
    ("m_l_ror63", "l", "ror"),
    ("m_l_shr_ff", "l", "shr"),
    ("m_l_shl_neg1", "l", "shl"),
    ("m_l_shr_rev", "l", "shr"),
    ("m_l_shr_hi", "l", "shr"),
    ("m_l_shr127", "l", "shr"),
    ("m_w_shr31", "w", "shr"),
    ("m_w_shl31", "w", "shl"),
    ("m_w_sar31", "w", "sar"),
    ("m_w_ror31", "w", "ror"),
    ("m_w63_l_shr", "l", "shr"),
    ("m_l63_w_shr", "w", "shr"),
    ("m_w_sar_ff", "w", "sar"),
]
for fn, width, base in no_and_specs:
    items = get_fn(fn)
    ins = insns_of(items)
    if not any(is_shift(mn, ops, width=width, base=base, need_cl=True) for mn, ops in ins):
        fail(fn, f"missing expected {width} variable {base} by cl", items)
    if any(is_and_op(mn) for mn, _ in ins):
        fail(fn, "kept redundant and instruction", items)

has_and_specs = [
    ("mn_l_shr31", "l", 31),
    ("mn_l_shr7", "l", 7),
    ("mn_w_shr15", "w", 15),
    ("mn_w47_l_shr", "l", 47),
    ("mn_multi_use", "l", 63),
    ("mn_self_shift", "l", 63),
]
for fn, width, want_imm in has_and_specs:
    items = get_fn(fn)
    ins = insns_of(items)
    if not any(is_shift(mn, ops, width=width, base="shr", need_cl=True) for mn, ops in ins):
        fail(fn, f"missing expected {width} variable shr by cl", items)
    if not any(is_and_imm(mn, ops, want_imm) for mn, ops in ins):
        fail(fn, f"dropped required and imm={want_imm}", items)

# Dedicated cross-BB check for mn_cross_bb using real CFG dominance and natural loops:
# find the loop containing Kl variable shr by cl via dominating back-edges, confirm
# the natural loop body contains no `and`, and confirm deleting all blocks containing
# `and 63` disconnects the function entry from that loop header.
items = get_fn("mn_cross_bb")
blocks = build_blocks(items)
dom, preds = compute_doms(blocks, entry=0)
back_edges = [
    (u, h)
    for u in dom
    for h in blocks[u]["succs"]
    if h in dom[u]
]
if not back_edges:
    fail("mn_cross_bb", "missing expected dominating loop back-edge", items)
shr_loops = []
for tail, hdr in back_edges:
    body = natural_loop_body(preds, hdr, tail)
    if any(
        is_shift(mn, ops, width="l", base="shr", need_cl=True)
        for b_idx in body
        for mn, ops in blocks[b_idx]["insns"]
    ):
        shr_loops.append((hdr, body))
if not shr_loops:
    fail("mn_cross_bb", "missing expected Kl variable shr by cl inside natural loop", items)
and_blocks = {
    i for i, b in enumerate(blocks)
    if any(is_and_imm(mn, ops, 63) for mn, ops in b["insns"])
}
if not and_blocks:
    fail("mn_cross_bb", "missing required and imm=63", items)
reach_without_and = reachable_from(blocks, 0, excluded=and_blocks)
for hdr, body in shr_loops:
    if any(is_and_op(mn) for b_idx in body for mn, _ in blocks[b_idx]["insns"]):
        fail("mn_cross_bb", "unexpected and instruction inside natural loop body", items)
    if hdr in reach_without_and:
        fail("mn_cross_bb", "loop header reachable from entry without passing and imm=63", items)
PYEOF
}

check_listing att amd64_sysv.s "$TMP_DIR/amd64_sysv.s"
check_listing att amd64_win.s "$TMP_DIR/amd64_win.s"

HOST_OS="$(uname -s)"
HOST_ARCH="$(uname -m)"
NEED_OBJDUMP=0
if [ "$HOST_OS" = "Linux" ] && { [ "$HOST_ARCH" = "x86_64" ] || [ "$HOST_ARCH" = "amd64" ]; }; then
  NEED_OBJDUMP=1
fi

OBJDUMP=""
for t in llvm-objdump objdump; do
  if command -v "$t" >/dev/null 2>&1 \
  && "$t" -d -Mintel "$TMP_DIR/amd64_sysv.o" > "$TMP_DIR/obj.dis" 2>/dev/null \
  && grep -q '<z_shr16>:' "$TMP_DIR/obj.dis"; then
    OBJDUMP="$t"
    break
  fi
done

if [ -n "$OBJDUMP" ]; then
  check_listing intel "amd64_sysv.o ($OBJDUMP)" "$TMP_DIR/obj.dis"
elif [ "$NEED_OBJDUMP" = 1 ]; then
  echo "FAIL: qbe_amd64_shift_peepholes needs an x86_64 objdump/llvm-objdump on ${HOST_OS}/${HOST_ARCH}" >&2
  exit 1
else
  rm -f "$TMP_DIR/obj.dis"
  echo "NOTE: qbe_amd64_shift_peepholes: no x86_64 objdump on ${HOST_OS}/${HOST_ARCH}; skipping --obj disasm and execution"
fi

if [ "$NEED_OBJDUMP" = 1 ]; then
  for route in s o; do
    "$CC_BIN" -O2 "$TMP_DIR/driver.c" "$TMP_DIR/amd64_sysv.$route" -o "$TMP_DIR/test_$route"
    OUT="$("$TMP_DIR/test_$route")"
    if [ "$OUT" != "SHIFT_PEEPHOLES_OK" ]; then
      echo "FAIL: amd64_sysv.$route execution output: $OUT" >&2
      exit 1
    fi
  done
  echo "[PASS] qbe_amd64_shift_peepholes (sysv+win text, --obj disasm via $OBJDUMP, and execution)"
elif [ -n "$OBJDUMP" ]; then
  echo "[PASS] qbe_amd64_shift_peepholes (sysv+win text and --obj disasm via $OBJDUMP)"
else
  echo "[PASS] qbe_amd64_shift_peepholes (sysv+win text; --obj disasm skipped)"
fi
