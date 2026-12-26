#!/bin/sh
# P102: Regression test for the 11 Lean-verified QBE backend codegen optimizations:
#   1. x86-64 cmp $0, %r -> test %r, %r
#   2. x86-64 Kl shl $1/$2/$3 folded into SIB scale 2/4/8 (+ disp32 overflow & CAddr guards)
#   3. x86-64 intra-function short branch rel8 relaxation + reloc shift + >127B long fallback
#   4. x86-64 multi-byte NOP alignment padding
#   5. x86-64 accumulator ALU imm32 short form (05 + 8*g)
#   6. AArch64 prologue/epilogue callee-saved stp/ldp pairing (emit.c & macho.c)
#   7. x86-64 cross-BB SIB index reconstruction (rematindex) + dead shift elimination
#   8. x86-64 short-branch rel8 layout solver with 16-byte loop alignment (relaxloops)
#   9. x86-64 adjacent single-use integer load folding into cmp (foldcompareloads) + safety guards
#  10. x86-64 `copy 0` -> xor %r32, %r32 when intrablock FLAGS are dead (kept as mov $0 when live)
#  11. x86-64 three-address integer add -> lea (reg+reg, reg+disp32, Kw, %r12/%r13) when FLAGS are dead
#  ELF64 x86-64 function sections: loop functions 32-byte, jump tables 4-byte, loop-free functions byte-aligned
#  ELF64 startup locality: `main` + constant initializers in `.text.startup.<sym>`
set -eu

PIONC="${1:-}"
: "$PIONC"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
CC="${CC:-cc}"

if [ ! -x "$QBE" ]; then
  echo "FAIL: QBE binary not found at $QBE" >&2
  exit 1
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/opts.ssa" <<'EOF'
data $gval = align 8 { l 1000 }
export data $sib_table = align 8 { l 77 }

export function l $helper(l %x) {
@start
  %r =l add %x, 7
  ret %r
}

# Opt 1: register compare against zero -> test %r, %r
export function l $opt1_cmp0(l %a, w %b) {
@start
  %c1 =w ceql %a, 0
  %c2 =w csltl %a, 0
  %c3 =w cnew %b, 0
  %c4 =w csgew %b, 0
  %s1 =w add %c1, %c2
  %s2 =w add %s1, %c3
  %s3 =w add %s2, %c4
  %res =l extsw %s3
  ret %res
}

# Opt 2: shlq $1/$2/$3 folded into SIB scale 2/4/8, plus live-use preservation
export function l $opt2_sib(l %p16, l %p32, l %p64, l %idx) {
@start
  %o1 =l shl %idx, 1
  %a1 =l add %p16, %o1
  %v1 =w loaduh %a1
  %v1l =l extuw %v1

  %o2 =l shl %idx, 2
  %a2 =l add %p32, %o2
  %v2 =w loaduw %a2
  %v2l =l extuw %v2

  %o3 =l shl %idx, 3
  %a3 =l add %p64, %o3
  %v3 =l loadl %a3

  # Keep %o3 live in another computation to ensure use-count safety
  %s1 =l add %v1l, %v2l
  %s2 =l add %s1, %v3
  %s3 =l add %s2, %o3
  ret %s3
}

# Opt 2 regression A: scaled disp32 overflow (0x20000000 << 3 == 0x100000000) must NOT truncate to disp32=0
export function l $opt2_sib_wide(l %p, l %i) {
@start
  %j =l add %i, 536870912
  %s =l shl %j, 3
  %a =l add %p, %s
  %v =l loadl %a
  ret %v
}

# Opt 2 regression B: scaled symbol address ($sib_table << 3) must NOT drop CAddr relocation
export function l $opt2_sib_sym(l %p, l %i) {
@start
  %j =l add %i, $sib_table
  %s =l shl %j, 3
  %a =l add %p, %s
  %v =l loadl %a
  ret %v
}

# Opt 3A: short branch relaxation + relocation offset adjustment after short branches
export function l $opt3_short_br(l %x) {
@start
  %c =w csltl %x, 0
  jnz %c, @neg, @pos
@neg
  %nx =l sub 0, %x
  %n =l call $helper(l %nx)
  jmp @done
@pos
  %px =l add %x, 1
  %n2 =l call $helper(l %px)
@done
  %v =l phi @neg %n, @pos %n2
  %g =l loadl $gval
  %out =l add %v, %g
  ret %out
}

# Opt 3B: branch spanning >127 bytes must remain rel32 and execute accurately
export function l $opt3_long_br(l %x) {
@start
  %c =w csltl %x, 0
  jnz %c, @far_neg, @pos
@pos
  %a0 =l call $helper(l %x)
  %a1 =l call $helper(l %a0)
  %a2 =l call $helper(l %a1)
  %a3 =l call $helper(l %a2)
  %a4 =l call $helper(l %a3)
  %a5 =l call $helper(l %a4)
  %a6 =l call $helper(l %a5)
  %a7 =l call $helper(l %a6)
  %a8 =l call $helper(l %a7)
  %a9 =l call $helper(l %a8)
  %a10 =l call $helper(l %a9)
  %a11 =l call $helper(l %a10)
  %a12 =l call $helper(l %a11)
  %a13 =l call $helper(l %a12)
  %a14 =l call $helper(l %a13)
  %a15 =l call $helper(l %a14)
  %a16 =l call $helper(l %a15)
  %a17 =l call $helper(l %a16)
  %a18 =l call $helper(l %a17)
  %a19 =l call $helper(l %a18)
  ret %a19
@far_neg
  %r =l sub 0, %x
  ret %r
}

# Opt 4: loop with backedge triggering bounded 16-byte alignment (pad <= 7, multi-byte NOPs)
export function l $opt4_loop(l %n) {
@start
  %z =l copy 4294967297
  jmp @loop
@loop
  %i =l phi @start 0, @loop %i1
  %acc =l phi @start %z, @loop %acc1
  %acc1 =l add %acc, %i
  %i1 =l add %i, 1
  %cond =w csltl %i1, %n
  jnz %cond, @loop, @exit
@exit
  %lo =l extuw %acc1
  %res =l sub %lo, 1
  ret %res
}

# Opt 5: accumulator ALU imm32 short form
export function l $opt5_acc(l %x) {
@start
  %r0 =l call $helper(l %x)
  %r1 =l add %r0, 100000
  %r2 =l xor %r1, 65536
  %c =w ceql %r2, 200000
  %cl =l extuw %c
  %out =l add %r2, %cl
  ret %out
}

# Opt 6: callee-saved GPR + FPR across calls (triggers stp/ldp on arm64)
export function l $opt6_clob(l %a, l %b, l %c, l %d, d %fa, d %fb) {
@start
  %h1 =l call $helper(l %a)
  %h2 =l call $helper(l %b)
  %h3 =l call $helper(l %c)
  %h4 =l call $helper(l %d)
  %s1 =l add %a, %b
  %s2 =l add %c, %d
  %s3 =l add %s1, %s2
  %s4 =l add %h1, %h2
  %s5 =l add %h3, %h4
  %s6 =l add %s3, %s4
  %s7 =l add %s6, %s5
  %fs =d add %fa, %fb
  %fi =l dtosi %fs
  %tot =l add %s7, %fi
  ret %tot
}

# Opt 7A: cross-BB SIB index reconstruction (rematindex) across two distinct successor blocks
# Shared %s in @start cannot be sunk locally; rematindex rewrites both successors to scale-8 SIB
# and eliminates the dead shl instruction.
export function l $opt7_xbb_sib(l %p, l %q, l %idx, w %flag) {
@start
  %s =l shl %idx, 3
  jnz %flag, @left, @right
@left
  %a =l add %p, %s
  %v1 =l loadl %a
  ret %v1
@right
  %b =l add %q, %s
  %v2 =l loadl %b
  ret %v2
}

# Opt 7B: cross-BB SIB live-use preservation (%s still used in arithmetic, so shl must remain live)
export function l $opt7_xbb_sib_live(l %p, l %q, l %idx, w %flag) {
@start
  %s =l shl %idx, 3
  jnz %flag, @left, @right
@left
  %a =l add %p, %s
  %v1 =l loadl %a
  %r1 =l add %v1, %s
  ret %r1
@right
  %b =l add %q, %s
  %v2 =l loadl %b
  ret %v2
}

# Opt 8A: loop with 16-byte alignment, short branches, and inner relocation
export function l $opt8_relax_loop(l %n) {
@start
  jmp @loop
@loop
  %i =l phi @start 0, @next %i1
  %acc =l phi @start 0, @next %acc2
  %odd =l and %i, 1
  %is_odd =w cnel %odd, 0
  jnz %is_odd, @add_call, @add_plain
@add_call
  %h =l call $helper(l %i)
  %acc_c =l add %acc, %h
  jmp @next
@add_plain
  %g =l loadl $gval
  %acc_p =l add %acc, %g
@next
  %acc2 =l phi @add_call %acc_c, @add_plain %acc_p
  %i1 =l add %i, 1
  %cond =w csltl %i1, %n
  jnz %cond, @loop, @exit
@exit
  ret %acc2
}

# Opt 8B: aligned loop with both a far (>127B) branch (must widen to rel32) and a short backedge
export function l $opt8_relax_loop_far(l %n, l %flag) {
@start
  jmp @loop
@loop
  %i =l phi @start 0, @latch %i1
  %acc =l phi @start 0, @latch %acc1
  %c =w cnel %flag, 0
  jnz %c, @far_exit, @body
@body
  %a0 =l call $helper(l %acc)
  %a1 =l call $helper(l %a0)
  %a2 =l call $helper(l %a1)
  %a3 =l call $helper(l %a2)
  %a4 =l call $helper(l %a3)
  %a5 =l call $helper(l %a4)
  %a6 =l call $helper(l %a5)
  %a7 =l call $helper(l %a6)
  %a8 =l call $helper(l %a7)
  %a9 =l call $helper(l %a8)
  %a10 =l call $helper(l %a9)
  %a11 =l call $helper(l %a10)
  %a12 =l call $helper(l %a11)
  %a13 =l call $helper(l %a12)
  %a14 =l call $helper(l %a13)
  %a15 =l call $helper(l %a14)
  %a16 =l call $helper(l %a15)
  %a17 =l call $helper(l %a16)
  %a18 =l call $helper(l %a17)
  %a19 =l call $helper(l %a18)
@latch
  %acc1 =l copy %a19
  %i1 =l add %i, 1
  %cond =w csltl %i1, %n
  jnz %cond, @loop, @done
@done
  ret %acc1
@far_exit
  ret -999
}

# Opt 9A: memory operand cmp folding — 4 independent single-use shapes (no CSE/reuse)
# (a) 32-bit integer load (`load`, which parses as Oload Kw, not Oloadsw) + csltw
export function w $opt9_memcmp_w(l %p32, w %key32) {
@start
  %v =w load %p32
  %c =w csltw %v, %key32
  ret %c
}

# (b) 64-bit SIB scaled load + ceql
export function w $opt9_memcmp_sib(l %p64, l %idx, l %key64) {
@start
  %s =l shl %idx, 3
  %a =l add %p64, %s
  %v =l loadl %a
  %c =w ceql %v, %key64
  ret %c
}

# (c) 64-bit load + cmp against $0 (must stay cmpq $0, (%mem), never mis-encoded as test)
export function w $opt9_memcmp_zero(l %p64) {
@start
  %v =l loadl %p64
  %c =w ceql %v, 0
  ret %c
}

# (d) 64-bit load + cmp against non-zero imm32 (100 = 0x64)
export function w $opt9_memcmp_imm(l %p64) {
@start
  %v =l loadl %p64
  %c =w csgtl %v, 100
  ret %c
}

# Opt 9B: negative safety guards — loadsw vs 64-bit cmp, intervening store alias, multi-use load
export function l $opt9_memcmp_guards(l %p64, l %p32) {
@start
  # Guard 1: loadsw -> 64-bit cmp (sign-extension must not fold as 64-bit load)
  %sw =l loadsw %p32
  %c1 =w ceql %sw, -5
  # Guard 2: intervening store overwrites *p64 before cmp
  %old =l loadl %p64
  storel 9999, %p64
  %c2 =w ceql %old, 42
  # Guard 3: multi-use load must preserve register value
  %m =l loadl %p64
  %c3 =w ceql %m, 9999
  %s1 =w add %c1, %c2
  %s2 =w add %s1, %c3
  %sl =l extsw %s2
  %out =l add %sl, %m
  ret %out
}

# Opt 10A: zero arguments (incl. %r8/%r9, Kl and Kw) become xor %r32, %r32: the call kills FLAGS
export function l $mix6(l %a, l %b, l %c, l %d, l %e, l %f) {
@start
  %b1 =l mul %b, 10
  %c1 =l mul %c, 100
  %d1 =l mul %d, 1000
  %e1 =l mul %e, 10000
  %f1 =l mul %f, 100000
  %s1 =l add %a, %b1
  %s2 =l add %s1, %c1
  %s3 =l add %s2, %d1
  %s4 =l add %s3, %e1
  %s5 =l add %s4, %f1
  ret %s5
}

export function l $mix6w(w %a, w %b, w %c, w %d, w %e, w %f) {
@start
  %al =l extuw %a
  %bl =l extuw %b
  %cl =l extuw %c
  %dl =l extuw %d
  %el =l extuw %e
  %fl =l extuw %f
  %r =l call $mix6(l %al, l %bl, l %cl, l %dl, l %el, l %fl)
  ret %r
}

export function l $opt10_zero_args(l %a, l %b, l %c, l %d, l %e, l %f) {
@start
  %r =l call $mix6(l 0, l %a, l 0, l %b, l 0, l 0)
  ret %r
}

export function l $opt10_zero_args_w(l %a, l %b, l %c, l %d, l %e, l %f) {
@start
  %r =l call $mix6w(w %f, w 0, w %e, w 0, w 0, w 0)
  ret %r
}

# Opt 10B: FLAGS live between the compare and cmov: the materialised 0 must stay mov $0
export function l $opt10_zero_flags(l %a, l %b, l %x) {
@start
  %c =w csltl %a, %b
  jnz %c, @t, @f
@t
  jmp @j
@f
  jmp @j
@j
  %r =l phi @t %x, @f 0
  ret %r
}

# Opt 11A: Kl reg+reg and reg+imm32 three-address adds (operands stay live) -> lea
export function l $opt11_lea(l %a, l %b) {
@start
  %s =l add %a, %b
  %t =l add %a, 100000
  %u =l xor %s, %t
  %v =l sub %u, %a
  %w =l sub %v, %b
  ret %w
}

# Opt 11B: Kw adds -> 32-bit lea (low 32 bits only, upper input garbage ignored;
# imm 4294967295 is -1 in 32 bits)
export function w $opt11_lea_w(l %x, l %y) {
@start
  %s =w add %x, %y
  %t =w add %x, 4294967295
  %u =w xor %s, %t
  %v =w sub %u, %y
  %w =w sub %v, %x
  ret %w
}

# Opt 11C: values living across a call sit in %rbx/%r12..%r15: lea with %r12 (SIB base)
# and %r13 (mod=01 disp8 base) must encode exactly
export function l $opt11_lea_callee(l %p) {
@start
  %p1 =l add %p, 8
  %p2 =l add %p, 16
  %p3 =l add %p, 24
  %p4 =l add %p, 32
  %a =l loadl %p
  %b =l loadl %p1
  %c =l loadl %p2
  %d =l loadl %p3
  %e =l loadl %p4
  %h =l call $helper(l %a)
  %s1 =l add %a, %b
  %s2 =l add %b, %c
  %s3 =l add %c, %d
  %s4 =l add %d, %e
  %s5 =l add %e, %a
  %s6 =l add %b, %d
  %s7 =l add %c, %e
  %s8 =l add %a, %c
  %s9 =l add %d, 1000
  %s10 =l add %e, -77
  %x1 =l xor %s1, %s2
  %x2 =l xor %x1, %s3
  %x3 =l xor %x2, %s4
  %x4 =l xor %x3, %s5
  %x5 =l xor %x4, %s6
  %x6 =l xor %x5, %s7
  %x7 =l xor %x6, %s8
  %x8 =l xor %x7, %s9
  %x9 =l xor %x8, %s10
  %y1 =l sub %x9, %a
  %y2 =l sub %y1, %b
  %y3 =l sub %y2, %c
  %y4 =l sub %y3, %d
  %y5 =l sub %y4, %e
  %y6 =l sub %y5, %h
  ret %y6
}

# Opt 11D: Kw add whose ZF feeds jnz directly (no test): FLAGS live -> must stay add
export function l $opt11_lea_flags(w %x, w %y) {
@start
  %s =w add %x, %y
  jnz %s, @nz, @z
@nz
  %q =w sub %x, %y
  %ql =l extuw %q
  ret %ql
@z
  %p =w xor %x, %y
  %pl =l extuw %p
  %r =l add %pl, 1000000
  ret %r
}

# Opt 12A: narrow ceql/cnel of extuw/extsw + dedupjmp ext stripping
export function w $opt12_cmp_narrow(w %a, w %b, w %u) {
@start
  %gt =w csgtw %a, %b
  %gtl =l extuw %gt
  %nz =w cnel %gtl, 0
  jnz %nz, @t, @f
@t
  %ul =l extuw %u
  %oor =w ceql %ul, -1
  %sl =l extsw %u
  %eqm1 =w ceql %sl, -1
  jnz %eqm1, @ism1, @notm1
@ism1
  %r1 =w add %oor, 10
  ret %r1
@notm1
  %lt =w csltw %a, 100
  %ltl =l extuw %lt
  jnz %ltl, @small, @big
@small
  ret 20
@big
  ret 30
@f
  ret 40
}

# Opt 12B: IEEE-754 self-equality/inequality -> cod/cuod (ucomisd + jnp/jp, NaN-safe)
export function w $opt12_fp_self(d %x) {
@start
  %eq =w ceqd %x, %x
  jnz %eq, @ord, @nan
@ord
  %ne =w cned %x, %x
  jnz %ne, @nan, @ok
@ok
  ret 1
@nan
  ret 0
}

# Opt 12C: GCM dead sink + sink-jmp-cmp preserves seljmp flag fusion across arms
export function l $opt12_gcm_jnz(l %p) {
@start
  %tag =l loadl %p
  %c3 =w ceql %tag, 3
  jnz %c3, @v3, @n3
@v3
  %a3 =l add %p, 16
  %v3 =l loadl %a3
  ret %v3
@n3
  %c4 =w ceql %tag, 4
  jnz %c4, @v4, @n4
@v4
  %a4 =l add %p, 8
  %v4 =l loadl %a4
  ret %v4
@n4
  %c5 =w ceql %tag, 5
  jnz %c5, @v5, @n5
@v5
  %a5 =l add %p, 8
  %v5 =l loadl %a5
  ret %v5
@n5
  %c6 =w ceql %tag, 6
  jnz %c6, @v6, @n6
@v6
  %a6 =l add %p, 8
  %v6 =l loadl %a6
  ret %v6
@n6
  ret 0
}

# Opt 12D: Jjmp kills flags -> copy 0 becomes xorl before unconditional jump
export function l $opt12_jmp_zero(w %c, l %sink) {
@start
  jnz %c, @a, @b
@a
  storel 1, %sink
  %va =l copy 0
  jmp @join
@b
  storel 2, %sink
  %vb =l copy 7
  jmp @join
@join
  %r =l phi @a %va, @b %vb
  ret %r
}

# Opt 12E: FP +0.0 materializes via xorps (including xmm8..15, phi, spilled slots); -0.0 preserves sign bit
export function d $opt12_fp_poszero() {
@start
  ret d_0.0
}
export function d $opt12_fp_negzero() {
@start
  ret d_-0.0
}
export function s $opt12_f32_poszero() {
@start
  ret s_0.0
}
export function s $opt12_f32_negzero() {
@start
  ret s_-0.0
}
export function d $opt12_fp_zero_hi(d %a0, d %a1, d %a2, d %a3, d %a4, d %a5, d %a6, d %a7, w %c) {
@start
  jnz %c, @z, @nz
@z
  jmp @join
@nz
  jmp @join
@join
  %p0 =d phi @z d_0.0, @nz %a0
  %p1 =d phi @z d_0.0, @nz %a1
  %p2 =d phi @z d_0.0, @nz %a2
  %p3 =d phi @z d_0.0, @nz %a3
  %p4 =d phi @z d_0.0, @nz %a4
  %p5 =d phi @z d_0.0, @nz %a5
  %p6 =d phi @z d_0.0, @nz %a6
  %p7 =d phi @z d_0.0, @nz %a7
  %p8 =d phi @z d_0.0, @nz d_-0.0
  %p9 =d phi @z d_0.0, @nz d_1.5
  %t0 =d add %p0, %p1
  %t1 =d add %p2, %p3
  %t2 =d add %p4, %p5
  %t3 =d add %p6, %p7
  %t4 =d add %p8, %p9
  %u0 =d add %t0, %t1
  %u1 =d add %t2, %t3
  %u2 =d add %u0, %u1
  %res =d add %u2, %t4
  ret %res
}
export function d $opt12_fp_zero_spill(d %a0, s %f0, w %c) {
@start
  jnz %c, @z, @nz
@z
  jmp @join
@nz
  jmp @join
@join
  %pd =d phi @z d_0.0, @nz %a0
  %ps =s phi @z s_0.0, @nz %f0
  %k =l call $opt12_call_bump(l 1)
  %kd =d sltof %k
  %psd =d exts %ps
  %s1 =d add %pd, %psd
  %res =d add %s1, %kd
  ret %res
}

# Opt 12F: seljmp dead-use regression (ifconvert leaves dead cross-block use so nuse>1
# entering isel; ceqd/cned/sub/and must still preserve flags for jnz and schedblk must
# not sink multi-use or Cfeq/Cfne defs)
export function w $opt12_b1_feq(d %x, d %y, w %z) {
@s
  %c =w ceqd %x, %y
  jnz %c, @t, @f
@t
  %o =w add %c, %z
  jnz %o, @a, @b
@a
  jmp @j
@b
  jmp @j
@j
  %ph =w phi @a 1, @b 2
  ret 7
@f
  ret 1
}
export function w $opt12_b1_feq_sink(d %x, d %y, w %z, l %a0, l %b0) {
@s
  %c =w ceqd %x, %y
  %k =w csltl %a0, %b0
  jnz %c, @t, @f
@t
  %o =w add %c, %z
  jnz %o, @a, @b
@a
  jmp @j
@b
  jmp @j
@j
  %ph =w phi @a 1, @b 2
  %r =w add %k, 7
  ret %r
@f
  ret %k
}
export function w $opt12_b1_fne_sink(d %x, d %y, w %z, l %a0, l %b0) {
@s
  %c =w cned %x, %y
  %k =w csltl %a0, %b0
  jnz %c, @t, @f
@t
  %o =w add %c, %z
  jnz %o, @a, @b
@a
  jmp @j
@b
  jmp @j
@j
  %ph =w phi @a 1, @b 2
  %r =w add %k, 7
  ret %r
@f
  ret %k
}
export function w $opt12_b1_sub(w %x, w %y, w %z) {
@s
  %c =w sub %x, %y
  jnz %c, @t, @f
@t
  %o =w add %c, %z
  jnz %o, @a, @b
@a
  jmp @j
@b
  jmp @j
@j
  %ph =w phi @a 1, @b 2
  ret 7
@f
  ret 1
}
export function w $opt12_b1_and_sink(w %x, w %y, w %z, l %a0, l %b0) {
@s
  %c =w and %x, %y
  %k =w csltl %a0, %b0
  jnz %c, @t, @f
@t
  %o =w add %c, %z
  jnz %o, @a, @b
@a
  jmp @j
@b
  jmp @j
@j
  %ph =w phi @a 1, @b 2
  %r =w add %k, 7
  ret %r
@f
  ret %k
}

# Opt 12G: Jjtbl kills flags (starts with cmpl) -> copy 0 before jtbl becomes xorl
export function l $opt12_jtbl_zero(w %k, l %p) {
@start
  %z =l copy 0
  storel %z, %p
  jtbl %k, @def, @c0, @c1, @c2, @c3, @c4
@c0
  ret 10
@c1
  ret 20
@c2
  ret 30
@c3
  ret 40
@c4
  ret 50
@def
  ret %z
}

# Opt 12H: schedblk must not sink cmp across Ocall
export function l $opt12_call_bump(l %x) {
@start
  %r =l add %x, 1
  ret %r
}
export function l $opt12_gcm_call_guard(l %a, l %b) {
@start
  %c =w ceql %a, %b
  %v =l call $opt12_call_bump(l %a)
  jnz %c, @eq, @ne
@eq
  %r =l add %v, 100
  ret %r
@ne
  ret %v
}

# Opt 13 (E171): full-function loop-order ABI register hint prescan
export function l $opt13_helper5(l %a, l %b, l %c, l %d, l %e) {
@start
  %s1 =l add %a, %b
  %s2 =l add %c, %d
  %s3 =l add %s1, %s2
  %r =l add %s3, %e
  ret %r
}
# Positive: loop accumulator flows into 5th ABI arg (%r8 on amd64_sysv, x4 on arm64)
# in @exit. Full-function prescan seeds the ABI hint before @loop is allocated,
# eliminating the post-loop register-to-register mov.
export function l $opt13_abi_hint_loop_arg5(l %n) {
@start
  jmp @loop
@loop
  %i =l phi @start 0, @loop %i1
  %acc =l phi @start 0, @loop %acc1
  %acc1 =l add %acc, %i
  %i1 =l add %i, 1
  %cond =w csltl %i1, %n
  jnz %cond, @loop, @exit
@exit
  %r =l call $opt13_helper5(l 1, l 2, l 3, l 4, l %acc1)
  ret %r
}
# Negative: non-entry call result live across a second call must keep callee-saved reg
# (strict sethint0 respects hint.m call clobber mask).
export function l $opt13_abi_hint_live_call(l %x, l %y, w %c) {
@start
  jnz %c, @work, @skip
@work
  %a =l call $helper(l %x)
  %b =l call $helper(l %y)
  %s =l add %a, %b
  ret %s
@skip
  ret %y
}
EOF

# Opt 2 regression C: 300 live cross-call values pushing stack frame past 1024B
# while accessing p + ((idx - 268435200) << 3) (near INT32_MIN displacement).
# Must not fold into RSlot+disp32 that overflows int32_t after spill().
{
  echo 'export function $opt2_escape(l %p) {'
  echo '@start'
  echo '  ret'
  echo '}'
  echo 'export function l $opt2_item(l %k) {'
  echo '@start'
  echo '  ret %k'
  echo '}'
  echo 'export function l $opt2_sib_pressure(l %idx) {'
  echo '@start'
  echo '  %p =l alloc8 8'
  echo '  storel 7, %p'
  echo '  call $opt2_escape(l %p)'
  k=0
  while [ $k -lt 300 ]; do
    echo "  %v$k =l call \$opt2_item(l $k)"
    k=$((k + 1))
  done
  echo '  %j =l add %idx, -268435200'
  echo '  %s =l shl %j, 3'
  echo '  %a =l add %p, %s'
  echo '  %val =l loadl %a'
  echo '  %acc0 =l add %val, %v0'
  k=1
  while [ $k -lt 300 ]; do
    prev=$((k - 1))
    echo "  %acc$k =l add %acc$prev, %v$k"
    k=$((k + 1))
  done
  echo '  ret %acc299'
  echo '}'
} >> "$TMP_DIR/opts.ssa"

cat > "$TMP_DIR/driver.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern int64_t sib_table;
extern int64_t opt1_cmp0(int64_t a, int32_t b);
extern int64_t opt2_sib(const uint16_t *p16, const uint32_t *p32, const int64_t *p64, int64_t idx);
extern int64_t opt2_sib_wide(uintptr_t p, int64_t i);
extern int64_t opt2_sib_sym(uintptr_t p, int64_t i);
extern int64_t opt2_sib_pressure(int64_t idx);
extern int64_t opt3_short_br(int64_t x);
extern int64_t opt3_long_br(int64_t x);
extern int64_t opt4_loop(int64_t n);
extern int64_t opt5_acc(int64_t x);
extern int64_t opt6_clob(int64_t a, int64_t b, int64_t c, int64_t d, double fa, double fb);
extern int64_t opt7_xbb_sib(const int64_t *p, const int64_t *q, int64_t idx, int32_t flag);
extern int64_t opt7_xbb_sib_live(const int64_t *p, const int64_t *q, int64_t idx, int32_t flag);
extern int64_t opt8_relax_loop(int64_t n);
extern int64_t opt8_relax_loop_far(int64_t n, int64_t flag);
extern int32_t opt9_memcmp_w(const int32_t *p32, int32_t key32);
extern int32_t opt9_memcmp_sib(const int64_t *p64, int64_t idx, int64_t key64);
extern int32_t opt9_memcmp_zero(const int64_t *p64);
extern int32_t opt9_memcmp_imm(const int64_t *p64);
extern int64_t opt9_memcmp_guards(int64_t *p64, const int32_t *p32);
extern int64_t opt10_zero_args(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f);
extern int64_t opt10_zero_args_w(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f);
extern int64_t opt10_zero_flags(int64_t a, int64_t b, int64_t x);
extern int64_t opt11_lea(int64_t a, int64_t b);
extern uint32_t opt11_lea_w(uint64_t x, uint64_t y);
extern int64_t opt11_lea_callee(const int64_t *p);
extern int64_t opt11_lea_flags(uint32_t x, uint32_t y);
extern int32_t opt12_cmp_narrow(int32_t a, int32_t b, int32_t u);
extern int32_t opt12_fp_self(double x);
extern int64_t opt12_gcm_jnz(const int64_t *p);
extern int64_t opt12_jmp_zero(int32_t c, int64_t *sink);
extern double  opt12_fp_poszero(void);
extern double  opt12_fp_negzero(void);
extern float   opt12_f32_poszero(void);
extern float   opt12_f32_negzero(void);
extern double  opt12_fp_zero_hi(double, double, double, double, double, double, double, double, int32_t);
extern double  opt12_fp_zero_spill(double, float, int32_t);
extern int32_t opt12_b1_feq(double, double, int32_t);
extern int32_t opt12_b1_feq_sink(double, double, int32_t, int64_t, int64_t);
extern int32_t opt12_b1_fne_sink(double, double, int32_t, int64_t, int64_t);
extern int32_t opt12_b1_sub(int32_t, int32_t, int32_t);
extern int32_t opt12_b1_and_sink(int32_t, int32_t, int32_t, int64_t, int64_t);
extern int64_t opt12_jtbl_zero(int32_t, int64_t *);
extern int64_t opt12_gcm_call_guard(int64_t, int64_t);
extern int64_t opt13_abi_hint_loop_arg5(int64_t);
extern int64_t opt13_abi_hint_live_call(int64_t, int64_t, int32_t);

int main(void) {
    /* Opt 1: test zero, positive, negative, INT64_MIN, INT32_MIN */
    if (opt1_cmp0(0, 0) != 2) { fprintf(stderr, "opt1(0,0) failed\n"); return 1; }
    if (opt1_cmp0(-1, -5) != 2) { fprintf(stderr, "opt1(-1,-5) failed\n"); return 1; }
    if (opt1_cmp0(42, 7) != 2) { fprintf(stderr, "opt1(42,7) failed\n"); return 1; }
    if (opt1_cmp0(INT64_MIN, INT32_MIN) != 2) { fprintf(stderr, "opt1(MIN,MIN) failed\n"); return 1; }
    if (opt1_cmp0(0, 5) != 3) { fprintf(stderr, "opt1(0,5) failed\n"); return 1; }

    /* Opt 2: SIB scaling + live use */
    uint16_t a16[4] = {10, 20, 30, 40};
    uint32_t a32[4] = {100, 200, 300, 400};
    int64_t  a64[4] = {1000, 2000, 3000, 4000};
    for (int64_t i = 0; i < 4; i++) {
        int64_t got = opt2_sib(a16, a32, a64, i);
        int64_t exp = (int64_t)a16[i] + (int64_t)a32[i] + a64[i] + (i << 3);
        if (got != exp) {
            fprintf(stderr, "opt2(%lld) got %lld exp %lld\n", (long long)i, (long long)got, (long long)exp);
            return 1;
        }
    }

    /* Opt 2 regressions: wide disp32 overflow (0x20000000 << 3) and scaled CAddr ($sib_table << 3) */
    uintptr_t p_wide = (uintptr_t)a64 - ((uintptr_t)0x20000000ULL << 3);
    if (opt2_sib_wide(p_wide, 2) != 3000) {
        fprintf(stderr, "opt2_sib_wide failed\n");
        return 1;
    }
    uintptr_t p_sym = (uintptr_t)a64 - ((uintptr_t)&sib_table << 3);
    if (opt2_sib_sym(p_sym, 3) != 4000) {
        fprintf(stderr, "opt2_sib_sym failed\n");
        return 1;
    }
    /* Opt 2 regression C: 300 spilled values + near-INT32_MIN slot displacement */
    int64_t r_pres = opt2_sib_pressure(268435200LL);
    int64_t e_pres = 7 + (300LL * 299LL) / 2;
    if (r_pres != e_pres) {
        fprintf(stderr, "opt2_sib_pressure got %lld exp %lld\n", (long long)r_pres, (long long)e_pres);
        return 1;
    }

    /* Opt 3: short branches + relocations + long (>127B) branch */
    if (opt3_short_br(-10) != 10 + 7 + 1000) { fprintf(stderr, "opt3(-10) failed\n"); return 1; }
    if (opt3_short_br(10) != 11 + 7 + 1000) { fprintf(stderr, "opt3(10) failed\n"); return 1; }
    if (opt3_short_br(0) != 1 + 7 + 1000) { fprintf(stderr, "opt3(0) failed\n"); return 1; }
    if (opt3_long_br(-42) != 42) { fprintf(stderr, "opt3_long(-42) failed\n"); return 1; }
    if (opt3_long_br(5) != 5 + 20 * 7) { fprintf(stderr, "opt3_long(5) failed\n"); return 1; }

    /* Opt 4: aligned loop */
    if (opt4_loop(100) != 4950) { fprintf(stderr, "opt4(100) failed\n"); return 1; }

    /* Opt 5: accumulator ALU imm32 */
    int64_t r5 = opt5_acc(10);
    int64_t e5 = ((10 + 7 + 100000) ^ 65536);
    if (r5 != e5) { fprintf(stderr, "opt5(10) got %lld exp %lld\n", (long long)r5, (long long)e5); return 1; }

    /* Opt 6: callee-saved GPR + FPR */
    int64_t r6 = opt6_clob(1, 2, 3, 4, 12.5, 7.5);
    int64_t e6 = (1+2+3+4) + (8+9+10+11) + 20;
    if (r6 != e6) { fprintf(stderr, "opt6 got %lld exp %lld\n", (long long)r6, (long long)e6); return 1; }

    /* Opt 7: cross-BB SIB index reconstruction across two successors + live-use preservation */
    int64_t b64[4] = {10000, 20000, 30000, 40000};
    for (int64_t i = 0; i < 4; i++) {
        if (opt7_xbb_sib(a64, b64, i, 1) != a64[i]) {
            fprintf(stderr, "opt7_xbb_sib(left,%lld) failed\n", (long long)i);
            return 1;
        }
        if (opt7_xbb_sib(a64, b64, i, 0) != b64[i]) {
            fprintf(stderr, "opt7_xbb_sib(right,%lld) failed\n", (long long)i);
            return 1;
        }
        if (opt7_xbb_sib_live(a64, b64, i, 1) != a64[i] + (i << 3)) {
            fprintf(stderr, "opt7_xbb_sib_live(left,%lld) failed\n", (long long)i);
            return 1;
        }
        if (opt7_xbb_sib_live(a64, b64, i, 0) != b64[i]) {
            fprintf(stderr, "opt7_xbb_sib_live(right,%lld) failed\n", (long long)i);
            return 1;
        }
    }

    /* Opt 8: loop alignment + short branch relaxation + far branch widening */
    int64_t r8 = opt8_relax_loop(10);
    /* i=0,2,4,6,8 -> +1000 each (5000); i=1,3,5,7,9 -> +(i+7) = 8+10+12+14+16 = 60 */
    if (r8 != 5060) { fprintf(stderr, "opt8_relax_loop got %lld exp 5060\n", (long long)r8); return 1; }
    if (opt8_relax_loop_far(3, 1) != -999) { fprintf(stderr, "opt8_far(flag=1) failed\n"); return 1; }
    if (opt8_relax_loop_far(3, 0) != 3 * 20 * 7) { fprintf(stderr, "opt8_far(flag=0) failed\n"); return 1; }

    /* Opt 9: memory operand cmp folding (4 independent shapes) + safety guards */
    int64_t m64[4] = {0, 50, 200, 300};
    int32_t m32[2] = {-5, 10};
    if (opt9_memcmp_w(m32, 0) != 1 || opt9_memcmp_w(m32, -5) != 0) {
        fprintf(stderr, "opt9_memcmp_w failed\n"); return 1;
    }
    if (opt9_memcmp_sib(m64, 2, 200) != 1 || opt9_memcmp_sib(m64, 2, 999) != 0) {
        fprintf(stderr, "opt9_memcmp_sib failed\n"); return 1;
    }
    if (opt9_memcmp_zero(&m64[0]) != 1 || opt9_memcmp_zero(&m64[1]) != 0) {
        fprintf(stderr, "opt9_memcmp_zero failed\n"); return 1;
    }
    if (opt9_memcmp_imm(&m64[2]) != 1 || opt9_memcmp_imm(&m64[1]) != 0) {
        fprintf(stderr, "opt9_memcmp_imm failed\n"); return 1;
    }
    int64_t g64 = 42;
    int64_t r9g = opt9_memcmp_guards(&g64, m32);
    if (r9g != 3 + 9999 || g64 != 9999) {
        fprintf(stderr, "opt9_guards got %lld (g64=%lld)\n", (long long)r9g, (long long)g64);
        return 1;
    }

    /* Opt 10: zero idiom (incoming argument registers hold garbage that must be zeroed) */
    if (opt10_zero_args(3, 4, 91, 92, 93, 94) != 3 * 10 + 4 * 1000) {
        fprintf(stderr, "opt10_zero_args got %lld\n", (long long)opt10_zero_args(3, 4, 91, 92, 93, 94)); return 1;
    }
    if (opt10_zero_args_w(91, 92, 93, 94, 5, 6) != 6 + 5 * 100) {
        fprintf(stderr, "opt10_zero_args_w got %lld\n", (long long)opt10_zero_args_w(91, 92, 93, 94, 5, 6)); return 1;
    }
    if (opt10_zero_flags(1, 2, 77) != 77 || opt10_zero_flags(2, 1, 77) != 0
    || opt10_zero_flags(-5, -5, 77) != 0 || opt10_zero_flags(INT64_MIN, 0, 9) != 9) {
        fprintf(stderr, "opt10_zero_flags failed\n"); return 1;
    }

    /* Opt 11: three-address lea */
    {
        int64_t la[4] = {0, 123456789, -987654321, INT64_MAX};
        int64_t lb[4] = {0, -42, 5, 1};
        for (int k = 0; k < 4; k++) {
            uint64_t a = (uint64_t)la[k], b = (uint64_t)lb[k];
            int64_t exp = (int64_t)((((a + b) ^ (a + 100000u)) - a) - b);
            if (opt11_lea(la[k], lb[k]) != exp) { fprintf(stderr, "opt11_lea(%d) failed\n", k); return 1; }
        }
        uint64_t wx[3] = {0x180000000ULL, 0xdeadbeef00000005ULL, 0xffffffffffffffffULL};
        uint64_t wy[3] = {0x380000000ULL, 0x12345678fffffffbULL, 0x0000000100000002ULL};
        for (int k = 0; k < 3; k++) {
            uint32_t x = (uint32_t)wx[k], y = (uint32_t)wy[k];
            uint32_t exp = (((x + y) ^ (x - 1u)) - y) - x;
            if (opt11_lea_w(wx[k], wy[k]) != exp) { fprintf(stderr, "opt11_lea_w(%d) failed\n", k); return 1; }
        }
        int64_t ca = 11, cb = -22, cc = 333, cd = 4444, ce = -55555;
        uint64_t A = (uint64_t)ca, B = (uint64_t)cb, C = (uint64_t)cc, D = (uint64_t)cd, E = (uint64_t)ce;
        uint64_t cx = (A + B) ^ (B + C) ^ (C + D) ^ (D + E) ^ (E + A) ^ (B + D) ^ (C + E) ^ (A + C)
            ^ (D + 1000u) ^ (E - 77u);
        int64_t cexp = (int64_t)(cx - A - B - C - D - E - (A + 7u));
        int64_t cv[5] = {ca, cb, cc, cd, ce};
        if (opt11_lea_callee(cv) != cexp) {
            fprintf(stderr, "opt11_lea_callee got %lld exp %lld\n", (long long)opt11_lea_callee(cv), (long long)cexp);
            return 1;
        }
        if (opt11_lea_flags(5, (uint32_t)-5) != (int64_t)(5u ^ (uint32_t)-5) + 1000000
        || opt11_lea_flags(9, 4) != 5 || opt11_lea_flags(0, 0) != 1000000) {
            fprintf(stderr, "opt11_lea_flags failed\n"); return 1;
        }
    }

    /* Opt 12: compare narrowing, FP self-cmp, GCM jnz fusion, Jjmp dead-flags, FP +-0.0 */
    {
        if (opt12_cmp_narrow(5, 10, -1) != 40
        || opt12_cmp_narrow(10, 5, -1) != 10
        || opt12_cmp_narrow(10, 5, 0) != 20
        || opt12_cmp_narrow(200, 5, 0) != 30) {
            fprintf(stderr, "opt12_cmp_narrow failed\n"); return 1;
        }
        uint64_t nan_bits = 0x7ff8000000000000ULL, inf_bits = 0x7ff0000000000000ULL;
        double dnan, dinf;
        memcpy(&dnan, &nan_bits, 8);
        memcpy(&dinf, &inf_bits, 8);
        if (opt12_fp_self(0.0) != 1 || opt12_fp_self(-0.0) != 1
        || opt12_fp_self(42.5) != 1 || opt12_fp_self(dinf) != 1
        || opt12_fp_self(-dinf) != 1 || opt12_fp_self(dnan) != 0) {
            fprintf(stderr, "opt12_fp_self failed\n"); return 1;
        }
        int64_t e3[3] = {3, 111, 222}, e4[3] = {4, 333, 444}, e5[3] = {5, 555, 666}, e6[3] = {6, 777, 888}, e9[3] = {9, 1, 2};
        if (opt12_gcm_jnz(e3) != 222 || opt12_gcm_jnz(e4) != 333
        || opt12_gcm_jnz(e5) != 555 || opt12_gcm_jnz(e6) != 777
        || opt12_gcm_jnz(e9) != 0) {
            fprintf(stderr, "opt12_gcm_jnz failed\n"); return 1;
        }
        int64_t zsink = 0;
        if (opt12_jmp_zero(1, &zsink) != 0 || zsink != 1
        || opt12_jmp_zero(0, &zsink) != 7 || zsink != 2) {
            fprintf(stderr, "opt12_jmp_zero failed\n"); return 1;
        }
        double dpz = opt12_fp_poszero(), dnz = opt12_fp_negzero();
        float  fpz = opt12_f32_poszero(), fnz = opt12_f32_negzero();
        uint64_t dpzb, dnzb; uint32_t fpzb, fnzb;
        memcpy(&dpzb, &dpz, 8); memcpy(&dnzb, &dnz, 8);
        memcpy(&fpzb, &fpz, 4); memcpy(&fnzb, &fnz, 4);
        if (dpzb != 0ULL || dnzb != 0x8000000000000000ULL
        || fpzb != 0U || fnzb != 0x80000000U) {
            fprintf(stderr, "opt12_fp_zero bits mismatch: %llx %llx %x %x\n",
                (unsigned long long)dpzb, (unsigned long long)dnzb, fpzb, fnzb);
            return 1;
        }
        if (opt12_fp_zero_hi(1, 2, 3, 4, 5, 6, 7, 8, 1) != 0.0
        || opt12_fp_zero_hi(1, 2, 3, 4, 5, 6, 7, 8, 0) != 37.5) {
            fprintf(stderr, "opt12_fp_zero_hi failed\n"); return 1;
        }
        if (opt12_fp_zero_spill(10.0, 2.5f, 1) != 2.0
        || opt12_fp_zero_spill(10.0, 2.5f, 0) != 14.5) {
            fprintf(stderr, "opt12_fp_zero_spill failed\n"); return 1;
        }
        double fv[3] = {0.0, 1.5, dnan};
        for (int i = 0; i < 3; i++) {
            for (int j = 0; j < 3; j++) {
                double x = fv[i], y = fv[j];
                int eq = (x == y), ne = (x != y);
                if (opt12_b1_feq(x, y, 5) != (eq ? 7 : 1)
                || opt12_b1_feq_sink(x, y, 5, 1, 2) != (eq ? 8 : 1)
                || opt12_b1_fne_sink(x, y, 5, 1, 2) != (ne ? 8 : 1)) {
                    fprintf(stderr, "opt12_b1_fp(%d,%d) failed\n", i, j); return 1;
                }
            }
        }
        for (int i = 0; i < 4; i++) {
            for (int j = 0; j < 4; j++) {
                if (opt12_b1_sub(i, j, 5) != ((i - j) ? 7 : 1)
                || opt12_b1_and_sink(i, j, 5, 1, 2) != ((i & j) ? 8 : 1)) {
                    fprintf(stderr, "opt12_b1_int(%d,%d) failed\n", i, j); return 1;
                }
            }
        }
        int64_t jsink = 99;
        if (opt12_jtbl_zero(2, &jsink) != 30 || jsink != 0
        || opt12_jtbl_zero(9, &jsink) != 0) {
            fprintf(stderr, "opt12_jtbl_zero failed\n"); return 1;
        }
        if (opt12_gcm_call_guard(7, 7) != 108 || opt12_gcm_call_guard(7, 8) != 8) {
            fprintf(stderr, "opt12_gcm_call_guard failed\n"); return 1;
        }
        if (opt13_abi_hint_loop_arg5(10) != 55 || opt13_abi_hint_loop_arg5(1) != 10) {
            fprintf(stderr, "opt13_abi_hint_loop_arg5 failed\n"); return 1;
        }
        if (opt13_abi_hint_live_call(10, 20, 1) != 44 || opt13_abi_hint_live_call(10, 20, 0) != 20) {
            fprintf(stderr, "opt13_abi_hint_live_call failed\n"); return 1;
        }
    }

    printf("ALL_OPTS_OK %lld %lld %lld\n", (long long)opt3_short_br(-10), (long long)opt4_loop(100), (long long)r6);
    return 0;
}
EOF

# 0. Verify >1 GiB stack frame (>29-bit SLOT(s) index) fails closed instead of sign-flipping
cat > "$TMP_DIR/slot_ovf.ssa" <<'EOF'
export function l $slot_ovf() {
@start
  %big =l alloc8 1073741824
  %top =l alloc8 8
  storel 42, %top
  call $esc(l %big, l %top)
  %v =l loadl %top
  ret %v
}
EOF
set +e
"$QBE" -t amd64_sysv -o "$TMP_DIR/slot_ovf.s" "$TMP_DIR/slot_ovf.ssa" > "$TMP_DIR/slot_ovf.err" 2>&1
OVF_RC=$?
set -e
if [ "$OVF_RC" -eq 0 ] || ! grep -F 'out of 29-bit range' "$TMP_DIR/slot_ovf.err" >/dev/null; then
  echo "FAIL: >1 GiB stack slot did not fail closed (rc=$OVF_RC): $(cat "$TMP_DIR/slot_ovf.err")" >&2
  exit 1
fi

# 1. Verify AArch64 text assembly has stp/ldp for GPR and FPR pairs
"$QBE" -t arm64 -o "$TMP_DIR/opts_arm64.s" "$TMP_DIR/opts.ssa"
grep -E 'stp[[:space:]]+x[0-9]+, x[0-9]+, \[x29,' "$TMP_DIR/opts_arm64.s" >/dev/null || {
  echo "FAIL: arm64 emit.c did not emit GPR stp pair in prologue" >&2
  cat "$TMP_DIR/opts_arm64.s" >&2
  exit 1
}
grep -E 'ldp[[:space:]]+x[0-9]+, x[0-9]+, \[x29,' "$TMP_DIR/opts_arm64.s" >/dev/null || {
  echo "FAIL: arm64 emit.c did not emit GPR ldp pair in epilogue" >&2
  exit 1
}
grep -E 'stp[[:space:]]+d[0-9]+, d[0-9]+, \[x29,' "$TMP_DIR/opts_arm64.s" >/dev/null || {
  echo "FAIL: arm64 emit.c did not emit FPR stp pair in prologue" >&2
  exit 1
}
grep -E 'ldp[[:space:]]+d[0-9]+, d[0-9]+, \[x29,' "$TMP_DIR/opts_arm64.s" >/dev/null || {
  echo "FAIL: arm64 emit.c did not emit FPR ldp pair in epilogue" >&2
  exit 1
}
python3 -SE - "$TMP_DIR/opts_arm64.s" <<'PYEOF'
import re, sys
s = open(sys.argv[1]).read()
def body(name):
    m = re.search(rf'(?:^|\n){re.escape(name)}:\n(.*?)(?=\n/\* end function |\Z)', s, re.S)
    assert m, f"arm64: missing function {name}"
    return m.group(1)
b13p = body('opt13_abi_hint_loop_arg5')
assert re.search(r'\tadd\tx4, (?:x4, x[0-9]+|x[0-9]+, x4)', b13p), f"arm64: opt13_abi_hint_loop_arg5 did not accumulate directly in x4:\n{b13p}"
assert not re.search(r'\tmov\tx4, x[0-9]+', b13p), f"arm64: opt13_abi_hint_loop_arg5 kept redundant mov to x4:\n{b13p}"
b13n = body('opt13_abi_hint_live_call')
assert re.search(r'\tmov\tx(19|2[0-8]), x0', b13n), f"arm64: opt13_abi_hint_live_call did not preserve call result in callee-saved reg:\n{b13n}"
PYEOF

# 1b. Verify amd64/emit.c text assembly (amd64_sysv, amd64_win, amd64_apple) for
# Opt 1 (cmp $0 -> test), Opt 10 (dead-FLAGS copy 0 -> xorl, live-FLAGS kept),
# and Opt 11 (dead-FLAGS 3-addr add -> lea, live-FLAGS kept).
for TGT in amd64_sysv amd64_win amd64_apple; do
  "$QBE" -t "$TGT" -o "$TMP_DIR/opts_${TGT}.s" "$TMP_DIR/opts.ssa"
  python3 -SE - "$TGT" "$TMP_DIR/opts_${TGT}.s" <<'PYEOF'
import re, sys
tgt, path = sys.argv[1], sys.argv[2]
txt = open(path).read()
pfx = '_' if tgt == 'amd64_apple' else ''
def body(fn):
    m = re.search(rf'^{pfx}{fn}:\n(.*?)/\* end function', txt, re.M | re.S)
    assert m, f"{tgt}: missing {fn}"
    return m.group(1)

b1 = body('opt1_cmp0')
assert re.search(r'\ttest[lq] %[a-z0-9]+, %[a-z0-9]+', b1), f"{tgt}: opt1_cmp0 missing test"
assert not re.search(r'\tcmp[lq] \$0, %', b1), f"{tgt}: opt1_cmp0 kept cmp $0, %reg"

for fn10 in ('opt10_zero_args', 'opt10_zero_args_w'):
    b10 = body(fn10)
    assert re.search(r'\txorl %[a-z0-9]+, %[a-z0-9]+', b10), f"{tgt}: {fn10} missing xorl"
    assert not re.search(r'\tmov[lq] \$0, %', b10), f"{tgt}: {fn10} kept mov $0, %reg"

b10b = body('opt10_zero_flags')
assert re.search(r'\tcmov', b10b), f"{tgt}: opt10_zero_flags missing cmov"
assert re.search(r'\tmov[lq] \$0, %', b10b), f"{tgt}: opt10_zero_flags dropped mov $0"
assert not re.search(r'\txor[lq]? ', b10b), f"{tgt}: opt10_zero_flags emitted xor with live flags"

b11a = body('opt11_lea')
assert re.search(r'\tleaq \(%r[a-z0-9]+,%r[a-z0-9]+\), %r', b11a), f"{tgt}: opt11_lea missing reg+reg leaq"
assert re.search(r'\tleaq 100000\(%r[a-z0-9]+\), %r', b11a), f"{tgt}: opt11_lea missing disp32 leaq"
assert not re.search(r'\taddq ', b11a), f"{tgt}: opt11_lea kept addq"

b11b = body('opt11_lea_w')
assert re.search(r'\tleal \(%r[a-z0-9]+,%r[a-z0-9]+\), %[er]', b11b), f"{tgt}: opt11_lea_w missing reg+reg leal"
assert re.search(r'\tleal -1\(%r[a-z0-9]+\), %[er]', b11b), f"{tgt}: opt11_lea_w missing disp8 -1 leal"
assert not re.search(r'\taddl ', b11b), f"{tgt}: opt11_lea_w kept addl"

b11d = body('opt11_lea_flags')
assert re.search(r'\taddl %', b11d), f"{tgt}: opt11_lea_flags lost addl"
pre_j = b11d.split('\tj', 1)[0]
assert not re.search(r'\tlea[lq] ', pre_j), f"{tgt}: opt11_lea_flags emitted lea before jcc"

for fn12 in ('opt12_cmp_narrow', 'opt12_fp_self', 'opt12_gcm_jnz'):
    b12 = body(fn12)
    assert not re.search(r'\tset[a-z]+ ', b12), f"{tgt}: {fn12} kept unfused setcc:\n{b12}"

b12d = body('opt12_jmp_zero')
assert re.search(r'\txorl %[a-z0-9]+, %[a-z0-9]+', b12d), f"{tgt}: opt12_jmp_zero missing xorl"
assert not re.search(r'\tmov[lq] \$0, %', b12d), f"{tgt}: opt12_jmp_zero kept mov $0"

for fn12z in ('opt12_fp_poszero', 'opt12_f32_poszero'):
    b12z = body(fn12z)
    assert re.search(r'\txorps %xmm0, %xmm0', b12z), f"{tgt}: {fn12z} missing xorps"
    assert not re.search(r'\tmovs[sd] ', b12z), f"{tgt}: {fn12z} kept memory movs"
for fn12nz in ('opt12_fp_negzero', 'opt12_f32_negzero'):
    b12nz = body(fn12nz)
    assert not re.search(r'\txorps ', b12nz), f"{tgt}: {fn12nz} clobbered -0.0 with xorps"

b12hi = body('opt12_fp_zero_hi')
assert re.search(r'\txorps %xmm(8|9|1[0-5]), %xmm\1', b12hi), f"{tgt}: opt12_fp_zero_hi missing high xmm xorps:\n{b12hi}"
b12sp = body('opt12_fp_zero_spill')
if tgt != 'amd64_win':
    assert re.search(r'\tmovq \$0, ', b12sp) and re.search(r'\tmovl \$0, ', b12sp), f"{tgt}: opt12_fp_zero_spill missing movq/movl $0 slot:\n{b12sp}"
b12jt = body('opt12_jtbl_zero')
assert re.search(r'\txorl %[a-z0-9]+, %[a-z0-9]+', b12jt), f"{tgt}: opt12_jtbl_zero missing xorl:\n{b12jt}"
assert not re.search(r'\tmov[lq] \$0, %', b12jt), f"{tgt}: opt12_jtbl_zero kept mov $0:\n{b12jt}"
if tgt != 'amd64_win':
    b13p = body('opt13_abi_hint_loop_arg5')
    assert re.search(r'\taddq %r[a-z0-9]+, %r8', b13p), f"{tgt}: opt13_abi_hint_loop_arg5 did not accumulate directly in %r8:\n{b13p}"
    assert not re.search(r'\tmovq %r[a-z0-9]+, %r8', b13p), f"{tgt}: opt13_abi_hint_loop_arg5 kept redundant movq to %r8:\n{b13p}"
b13n = body('opt13_abi_hint_live_call')
cs_re = r'\tmovq %rax, %(rbx|rsi|rdi|r1[2-5]|rbp)' if tgt == 'amd64_win' else r'\tmovq %rax, %(rbx|r1[2-5]|rbp)'
assert re.search(cs_re, b13n), f"{tgt}: opt13_abi_hint_live_call did not preserve call result in callee-saved reg:\n{b13n}"
PYEOF
done
echo "[PASS] amd64/emit.c text (amd64_sysv, amd64_win, amd64_apple): test / xorl / lea / cmp-fusion / fp-zero + live-FLAGS guards"

# Startup locality: on ELF targets the C entry `main` and every compiler-generated
# constant initializer it runs before the user's code go to `.text.startup.<sym>`
# (GNU ld's default script, and lld / mold with `-z keep-text-section-prefix`, which
# pionc passes them, place `.text.startup*` together); every other function stays in
# `.text.<sym>`. Both are still one section per function for `--gc-sections`.
cat > "$TMP_DIR/startup.ssa" <<'EOF'
export function w $pion_fn_work() {
@start
  ret 7
}
function $pion_init_consts__body() {
@start
  call $pion_pkg_a_init_consts()
  call $pion_unit_init_all_a()
  call $pion_init_chunk_0()
  call $pion_icp_const_K()
  call $pion_init_const_K()
  ret
}
export function w $pion_pkg_a_fn_init_helper() {
@start
  ret 1
}
export function $pion_init_consts() {
@start
  call $pion_init_consts__body()
  ret
}
export function w $pion_fn_dead() {
@start
  ret 3
}
export function $pion_pkg_a_init_consts() {
@start
  call $pion_pkg_a_init_consts__body()
  call $pion_pkg_a_init_chunk_0()
  ret
}
function $pion_pkg_a_init_consts__body() {
@start
  ret
}
export function w $pion_fn_pad() {
@start
  ret 2
}
export function w $pion_pkg_a_fn_init_constants() {
@start
  ret 0
}
export function w $pion_pkg_a_fn_init_chunk_0() {
@start
  ret 0
}
function $pion_pkg_a_init_chunk_0() {
@start
  ret
}
export function $pion_unit_init_all_a() {
@start
  call $pion_unit_init_all_a__body()
  ret
}
function $pion_unit_init_all_a__body() {
@start
  ret
}
function $pion_init_chunk_0() {
@start
  ret
}
function $pion_icp_const_K() {
@start
  ret
}
export function $pion_init_const_K() {
@start
  ret
}
export function w $main() {
@start
  call $pion_init_consts()
  %a =w call $pion_fn_work()
  %b =w call $pion_pkg_a_fn_init_helper()
  %c =w call $pion_fn_pad()
  %d =w call $pion_pkg_a_fn_init_constants()
  %e =w call $pion_pkg_a_fn_init_chunk_0()
  %s =w add %a, %b
  %t =w add %s, %d
  %u =w add %t, %e
  %r =w add %u, %c
  %z =w sub %r, 10
  ret %z
}
EOF
STARTUP_FNS="main pion_init_consts pion_init_consts__body pion_init_const_K pion_init_chunk_0 pion_icp_const_K pion_unit_init_all_a pion_unit_init_all_a__body pion_pkg_a_init_consts pion_pkg_a_init_consts__body pion_pkg_a_init_chunk_0"
PLAIN_FNS="pion_fn_work pion_fn_dead pion_pkg_a_fn_init_helper pion_fn_pad pion_pkg_a_fn_init_constants pion_pkg_a_fn_init_chunk_0"
for STGT in amd64_sysv arm64; do
  "$QBE" -t "$STGT" --obj -o "$TMP_DIR/startup_$STGT.o" "$TMP_DIR/startup.ssa"
  "$QBE" -t "$STGT" -o "$TMP_DIR/startup_$STGT.s" "$TMP_DIR/startup.ssa"
  python3 -SE - "$STGT" "$TMP_DIR/startup_$STGT.o" "$TMP_DIR/startup_$STGT.s" "$STARTUP_FNS" "$PLAIN_FNS" <<'PYEOF'
import re, struct, sys
tgt, obj, asm, startup, plain = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4].split(), sys.argv[5].split()
d = open(obj, 'rb').read()
assert d[:4] == b'\x7fELF' and d[4] == 2, f"{tgt}: not an ELF64 object"
shoff, = struct.unpack_from('<Q', d, 0x28)
shentsize, shnum, shstrndx = struct.unpack_from('<HHH', d, 0x3a)
hdrs = [struct.unpack_from('<IIQQQQIIQQ', d, shoff + i * shentsize) for i in range(shnum)]
stroff = hdrs[shstrndx][4]
name = lambda o: d[stroff + o:d.index(b'\0', stroff + o)].decode()
secs = {name(h[0]): h for h in hdrs}
SHF_EXECINSTR = 4
for kind, fns, pfx in (('startup', startup, '.text.startup.'), ('plain', plain, '.text.')):
    for fn in fns:
        h = secs.get(pfx + fn)
        assert h is not None and h[2] & SHF_EXECINSTR, f"{tgt} --obj: {kind} function {fn} not in its own {pfx}{fn} section: {sorted(secs)}"
        if kind == 'plain':
            assert '.text.startup.' + fn not in secs, f"{tgt} --obj: {fn} must not be a startup section"
s = open(asm).read()
for fn in startup:
    assert re.search(r'\.section \.text\.startup\.' + re.escape(fn) + r',"ax"', s), f"{tgt} asm: missing .text.startup.{fn}"
for fn in plain:
    assert re.search(r'\.section \.text\.' + re.escape(fn) + r',"ax"', s), f"{tgt} asm: missing .text.{fn}"
PYEOF
done
echo "[PASS] ELF64 startup locality: main + constant initializers in .text.startup.<sym> (amd64_sysv, arm64; --obj and asm), other functions in .text.<sym>"
if [ "$(uname -s)" = "Linux" ] && [ "$(uname -m)" = "x86_64" ] && command -v nm >/dev/null 2>&1; then
  # The linker "$CC" runs decides how `.text.startup*` is placed: GNU ld's default
  # script groups it; lld and mold only with -z keep-text-section-prefix (what pionc
  # passes them); with any other linker only the run and the section GC are checked.
  STARTUP_LD="$("$CC" -Wl,--version 2>/dev/null | head -n 1)"
  case "$STARTUP_LD" in
    *LLD*|*mold*) STARTUP_LDFLAGS="-Wl,-z,keep-text-section-prefix"; STARTUP_ORDER=1 ;;
    "GNU ld"*) STARTUP_LDFLAGS=""; STARTUP_ORDER=1 ;;
    *) STARTUP_LDFLAGS=""; STARTUP_ORDER=0 ;;
  esac
  # shellcheck disable=SC2086
  "$CC" -Wl,--gc-sections $STARTUP_LDFLAGS "$TMP_DIR/startup_amd64_sysv.o" -o "$TMP_DIR/startup_x64"
  "$TMP_DIR/startup_x64"
  nm -n --defined-only "$TMP_DIR/startup_x64" | awk -v st="$STARTUP_FNS" -v pl="$PLAIN_FNS" -v order="$STARTUP_ORDER" '
    BEGIN { n = split(st, a, " "); for (i = 1; i <= n; i++) S[a[i]] = 1; m = split(pl, b, " "); for (i = 1; i <= m; i++) P[b[i]] = 1 }
    ($2 == "T" || $2 == "t") && (($3 in S) || ($3 in P)) {
      seen[$3] = 1
      if ($3 in S) { if (run == "done" && order) { bad++; print "  startup function " $3 " after a plain one" > "/dev/stderr" } run = "on" }
      else if (run == "on") run = "done"
    }
    END {
      for (k in S) if (!(k in seen)) { bad++; print "  missing " k > "/dev/stderr" }
      if ("pion_fn_dead" in seen) { bad++; print "  --gc-sections kept pion_fn_dead" > "/dev/stderr" }
      for (k in P) if (k != "pion_fn_dead" && !(k in seen)) { bad++; print "  missing " k > "/dev/stderr" }
      if (bad) exit 1
    }' || {
    echo "FAIL: linked x86_64 startup functions are not contiguous (or --gc-sections regressed)" >&2
    nm -n --defined-only "$TMP_DIR/startup_x64" >&2
    exit 1
  }
  if [ "$STARTUP_ORDER" = 1 ]; then
    echo "[PASS] x86_64 linked startup functions contiguous ($STARTUP_LD), dead function collected by --gc-sections"
  else
    echo "[PASS] x86_64 startup program runs, dead function collected by --gc-sections (contiguity not checked: linker \"$STARTUP_LD\")"
  fi
fi

# 2. Verify x86-64 direct ELF64 encoding + disassembly + relocations + execution
UNAME_S="$(uname -s)"
UNAME_M="$(uname -m)"
if [ "$UNAME_M" = "x86_64" ]; then
  case "$UNAME_S" in
    MINGW*|MSYS*|CYGWIN*)
      "$CC" -c "$TMP_DIR/opts_amd64_win.s" -o "$TMP_DIR/opts_win.o"
      "$CC" -O2 "$TMP_DIR/driver.c" "$TMP_DIR/opts_win.o" -o "$TMP_DIR/test_win.exe"
      OUT_WIN="$("$TMP_DIR/test_win.exe" | tr -d '\r')"
      if [ "$OUT_WIN" != "ALL_OPTS_OK 1017 4950 68" ]; then
        echo "FAIL: amd64_win text-asm execution mismatch: $OUT_WIN" >&2
        exit 1
      fi
      echo "[PASS] x86_64 Win64 text execution: $OUT_WIN"
      echo "[PASS] p102_qbe_codegen_opts"
      exit 0
      ;;
  esac
  # Verify both text asm (-t amd64_sysv) and direct ELF64 (-t amd64_sysv --obj)
  # succeed without out-of-range disp32 on opt2_sib_pressure
  "$QBE" -t amd64_sysv -o "$TMP_DIR/opts_x64.s" "$TMP_DIR/opts.ssa"
  "$CC" -c "$TMP_DIR/opts_x64.s" -o "$TMP_DIR/opts_x64_asm.o"
  "$CC" -O2 "$TMP_DIR/driver.c" "$TMP_DIR/opts_x64_asm.o" -o "$TMP_DIR/test_x64_asm"
  OUT_X64_ASM="$("$TMP_DIR/test_x64_asm")"
  if [ "$OUT_X64_ASM" != "ALL_OPTS_OK 1017 4950 68" ]; then
    echo "FAIL: x86_64 text-asm execution mismatch: $OUT_X64_ASM" >&2
    exit 1
  fi

  "$QBE" -t amd64_sysv --obj -o "$TMP_DIR/opts_x64.o" "$TMP_DIR/opts.ssa"
  if command -v objdump >/dev/null 2>&1; then
    objdump -dr "$TMP_DIR/opts_x64.o" > "$TMP_DIR/opts_x64.dis"
    # Opt 1: test %r, %r
    awk '/<opt1_cmp0>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -E 'test[[:space:]]+%' >/dev/null || {
      echo "FAIL: amd64/elf.c did not emit test %r, %r for cmp \$0" >&2
      awk '/<opt1_cmp0>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    }
    # Opt 2: all three SIB scales 2, 4, 8 in <opt2_sib>
    for sc in 2 4 8; do
      awk '/<opt2_sib>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -F ",${sc})" >/dev/null || {
        echo "FAIL: amd64/isel.c did not fold shl into SIB scale ${sc} in opt2_sib" >&2
        awk '/<opt2_sib>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
        exit 1
      }
    done
    # Opt 2 regression A: opt2_sib_wide must keep 0x20000000 add (never drop into disp32=0)
    awk '/<opt2_sib_wide>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -E '0x20000000|0x100000000' >/dev/null || {
      echo "FAIL: opt2_sib_wide dropped 0x20000000 offset!" >&2
      awk '/<opt2_sib_wide>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    }
    # Opt 2 regression B: opt2_sib_sym must keep sib_table relocation
    awk '/<opt2_sib_sym>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -F 'sib_table' >/dev/null || {
      echo "FAIL: opt2_sib_sym dropped sib_table relocation!" >&2
      awk '/<opt2_sib_sym>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    }
    # Opt 3A: short branch eb or 7x in opt3_short_br
    awk '/<opt3_short_br>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -E ':[[:space:]]+(eb|7[0-9a-f])[[:space:]]' >/dev/null || {
      echo "FAIL: amd64/elf.c did not relax short branch in opt3_short_br" >&2
      awk '/<opt3_short_br>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    }
    # Opt 3B: long (>127B) branch stays rel32 (0f 8x) in opt3_long_br
    awk '/<opt3_long_br>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -E ':[[:space:]]+0f 8[0-9a-f][[:space:]]' >/dev/null || {
      echo "FAIL: opt3_long_br did not preserve rel32 for >127B jump" >&2
      awk '/<opt3_long_br>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    }
    # Opt 4: multi-byte NOP alignment padding (0f 1f or 66 90) in opt4_loop
    awk '/<opt4_loop>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -E '0f 1f|66 90' >/dev/null || {
      echo "FAIL: amd64/elf.c did not emit multi-byte NOP padding in opt4_loop" >&2
      awk '/<opt4_loop>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    }
    # Opt 5: accumulator short form (05/2d/35/3d with 48 prefix)
    awk '/<opt5_acc>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -E ':[[:space:]]+(48 )?(05|2d|35|3d)[[:space:]]' >/dev/null || {
      echo "FAIL: amd64/elf.c did not emit accumulator imm32 short form in opt5_acc" >&2
      awk '/<opt5_acc>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    }
    # Opt 7A: cross-BB SIB index reconstruction across two successors (>=2 scale-8 SIBs, 0 shl)
    OPT7_SIB_CNT="$(awk '/<opt7_xbb_sib>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -Fc ',8)' || true)"
    if [ "$OPT7_SIB_CNT" -lt 2 ]; then
      echo "FAIL: amd64/isel.c did not reconstruct >=2 cross-BB scale-8 SIBs in opt7_xbb_sib (got $OPT7_SIB_CNT)" >&2
      awk '/<opt7_xbb_sib>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    fi
    if awk '/<opt7_xbb_sib>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -E '\bshl[lq]?\b' >/dev/null; then
      echo "FAIL: amd64/isel.c did not eliminate dead shl in opt7_xbb_sib" >&2
      awk '/<opt7_xbb_sib>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    fi
    # Opt 8A: aligned loop has both multi-byte NOPs and short rel8 branches
    awk '/<opt8_relax_loop>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -E ':[[:space:]]+(eb|7[0-9a-f])[[:space:]]' >/dev/null || {
      echo "FAIL: amd64/elf.c did not emit rel8 short branch in aligned opt8_relax_loop" >&2
      awk '/<opt8_relax_loop>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    }
    # Opt 8B: aligned loop with far >127B jump widens to rel32 (0f 8x)
    awk '/<opt8_relax_loop_far>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -E ':[[:space:]]+0f 8[0-9a-f][[:space:]]' >/dev/null || {
      echo "FAIL: opt8_relax_loop_far did not widen >127B branch to rel32" >&2
      awk '/<opt8_relax_loop_far>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    }
    # Opt 9A(a): 32-bit memory-operand cmp (objdump omits 'l' suffix when reg is 32-bit)
    awk '/<opt9_memcmp_w>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -E 'cmpl?[[:space:]]+.*\(' >/dev/null || {
      echo "FAIL: amd64/isel.c did not fold 32-bit load into cmp in opt9_memcmp_w" >&2
      awk '/<opt9_memcmp_w>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    }
    # Opt 9A(b): 64-bit SIB scaled memory-operand cmp
    awk '/<opt9_memcmp_sib>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -E 'cmpq?[[:space:]]+.*,8\)' >/dev/null || {
      echo "FAIL: amd64/isel.c did not fold SIB load into cmp in opt9_memcmp_sib" >&2
      awk '/<opt9_memcmp_sib>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    }
    # Opt 9A(c): 64-bit cmpq $0x0, (%mem) (not mis-encoded as test)
    awk '/<opt9_memcmp_zero>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -E 'cmpq[[:space:]]+\$0x0,.*\(' >/dev/null || {
      echo "FAIL: opt9_memcmp_zero did not emit cmpq \$0x0, (%mem)" >&2
      awk '/<opt9_memcmp_zero>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    }
    # Opt 9A(d): 64-bit non-zero immediate cmpq $0x64, (%mem)
    awk '/<opt9_memcmp_imm>:/,/^$/' "$TMP_DIR/opts_x64.dis" | grep -E 'cmpq[[:space:]]+\$0x64,.*\(' >/dev/null || {
      echo "FAIL: opt9_memcmp_imm did not emit cmpq \$0x64, (%mem)" >&2
      awk '/<opt9_memcmp_imm>:/,/^$/' "$TMP_DIR/opts_x64.dis" >&2
      exit 1
    }
    # Opt 10A: copy 0 -> xor %r32,%r32, including REX.RB forms 45 31 c0 (%r8d) and 45 31 c9 (%r9d)
    for fn10 in opt10_zero_args opt10_zero_args_w; do
      for enc in '45 31 c0' '45 31 c9'; do
        awk "/<$fn10>:/,/^\$/" "$TMP_DIR/opts_x64.dis" | grep -F ":	$enc " >/dev/null || {
          echo "FAIL: $fn10 did not zero an %r8/%r9 argument with xor ($enc)" >&2
          awk "/<$fn10>:/,/^\$/" "$TMP_DIR/opts_x64.dis" >&2
          exit 1
        }
      done
      if awk "/<$fn10>:/,/^\$/" "$TMP_DIR/opts_x64.dis" | grep -E 'mov[lq]?[[:space:]]+\$0x0,' >/dev/null; then
        echo "FAIL: $fn10 kept a mov \$0 although FLAGS are dead before the call" >&2
        awk "/<$fn10>:/,/^\$/" "$TMP_DIR/opts_x64.dis" >&2
        exit 1
      fi
    done
    # Opt 10B: FLAGS live between cmp and cmov -> the 0 must stay mov $0 (xor would clobber them)
    OPT10B="$(awk '/<opt10_zero_flags>:/,/^$/' "$TMP_DIR/opts_x64.dis")"
    if ! printf '%s\n' "$OPT10B" | grep -E 'cmov' >/dev/null \
    || ! printf '%s\n' "$OPT10B" | grep -E 'mov[lq]?[[:space:]]+\$0x0,' >/dev/null \
    || printf '%s\n' "$OPT10B" | grep -E '[[:space:]]xor' >/dev/null; then
      echo "FAIL: opt10_zero_flags must keep mov \$0 between cmp and cmov (no xor)" >&2
      printf '%s\n' "$OPT10B" >&2
      exit 1
    fi
    # Opt 11A: Kl lea reg+reg and reg+disp32 (100000 = 0x186a0), no add left
    OPT11A="$(awk '/<opt11_lea>:/,/^$/' "$TMP_DIR/opts_x64.dis")"
    if ! printf '%s\n' "$OPT11A" | grep -E 'lea[[:space:]]+\(%r[a-z0-9]+,%r[a-z0-9]+,1\),%r' >/dev/null \
    || ! printf '%s\n' "$OPT11A" | grep -E 'lea[[:space:]]+0x186a0\(%r[a-z0-9]+\),%r' >/dev/null \
    || printf '%s\n' "$OPT11A" | grep -E '[[:space:]]add[[:space:]]' >/dev/null; then
      echo "FAIL: opt11_lea did not emit 64-bit three-address lea" >&2
      printf '%s\n' "$OPT11A" >&2
      exit 1
    fi
    # Opt 11B: Kw lea writes a 32-bit register; 4294967295 becomes disp8 -1
    OPT11B="$(awk '/<opt11_lea_w>:/,/^$/' "$TMP_DIR/opts_x64.dis")"
    if ! printf '%s\n' "$OPT11B" | grep -E 'lea[[:space:]]+\(%r[a-z0-9]+,%r[a-z0-9]+,1\),%e' >/dev/null \
    || ! printf '%s\n' "$OPT11B" | grep -E 'lea[[:space:]]+-0x1\(%r[a-z0-9]+\),%e' >/dev/null \
    || printf '%s\n' "$OPT11B" | grep -E '[[:space:]]add[[:space:]]' >/dev/null; then
      echo "FAIL: opt11_lea_w did not emit 32-bit three-address lea" >&2
      printf '%s\n' "$OPT11B" >&2
      exit 1
    fi
    # Opt 11C: %r12 and %r13 as lea base (SIB / mod=01 disp8 forms)
    OPT11C="$(awk '/<opt11_lea_callee>:/,/^$/' "$TMP_DIR/opts_x64.dis")"
    for r in r12 r13; do
      printf '%s\n' "$OPT11C" | grep -E "lea[[:space:]]+(0x0)?\(%$r[,)]" >/dev/null || {
        echo "FAIL: opt11_lea_callee has no lea with %$r base" >&2
        printf '%s\n' "$OPT11C" >&2
        exit 1
      }
    done
    # Opt 11D: Kw add whose ZF feeds jnz must stay add (FLAGS live)
    OPT11D="$(awk '/<opt11_lea_flags>:/,/^$/' "$TMP_DIR/opts_x64.dis")"
    if ! printf '%s\n' "$OPT11D" | grep -E '[[:space:]]add[[:space:]]+%' >/dev/null \
    || printf '%s\n' "$OPT11D" | sed -n '1,/j[n]\{0,1\}[ez]/p' | grep -E '[[:space:]]lea[[:space:]]' >/dev/null; then
      echo "FAIL: opt11_lea_flags turned a FLAGS-producing add into lea" >&2
      printf '%s\n' "$OPT11D" >&2
      exit 1
    fi
    # Opt 12: direct ELF64 parity for cmp fusion, Jjmp/Jjtbl xorl, FP +0.0 xorps (low + xmm8..15 + spill), -0.0 preservation
    for fn12 in opt12_cmp_narrow opt12_fp_self opt12_gcm_jnz; do
      if awk "/<$fn12>:/,/^\$/" "$TMP_DIR/opts_x64.dis" | grep -E '[[:space:]]set[a-z]+[[:space:]]' >/dev/null; then
        echo "FAIL: ELF $fn12 kept unfused setcc" >&2
        awk "/<$fn12>:/,/^\$/" "$TMP_DIR/opts_x64.dis" >&2
        exit 1
      fi
    done
    for fn12j in opt12_jmp_zero opt12_jtbl_zero; do
      OPT12J="$(awk "/<$fn12j>:/,/^\$/" "$TMP_DIR/opts_x64.dis")"
      if ! printf '%s\n' "$OPT12J" | grep -E '[[:space:]]xor[[:space:]]+%[er]' >/dev/null \
      || printf '%s\n' "$OPT12J" | grep -E '[[:space:]]mov[lq]?[[:space:]]+\$0x0,%' >/dev/null; then
        echo "FAIL: ELF $fn12j did not rewrite copy 0 to xorl" >&2
        printf '%s\n' "$OPT12J" >&2
        exit 1
      fi
    done
    for fn12z in opt12_fp_poszero opt12_f32_poszero; do
      OPT12Z="$(awk "/<$fn12z>:/,/^\$/" "$TMP_DIR/opts_x64.dis")"
      if ! printf '%s\n' "$OPT12Z" | grep -E '0f 57 c0[[:space:]]+xorps[[:space:]]+%xmm0,%xmm0' >/dev/null; then
        echo "FAIL: ELF $fn12z did not emit xorps %xmm0,%xmm0" >&2
        printf '%s\n' "$OPT12Z" >&2
        exit 1
      fi
    done
    for fn12nz in opt12_fp_negzero opt12_f32_negzero; do
      if awk "/<$fn12nz>:/,/^\$/" "$TMP_DIR/opts_x64.dis" | grep -E '[[:space:]]xorps[[:space:]]' >/dev/null; then
        echo "FAIL: ELF $fn12nz clobbered -0.0 with xorps" >&2
        awk "/<$fn12nz>:/,/^\$/" "$TMP_DIR/opts_x64.dis" >&2
        exit 1
      fi
    done
    OPT12HI="$(awk '/<opt12_fp_zero_hi>:/,/^$/' "$TMP_DIR/opts_x64.dis")"
    if ! printf '%s\n' "$OPT12HI" | grep -E '45 0f 57 [c-f][0-9a-f][[:space:]]+xorps[[:space:]]+%xmm(8|9|1[0-5]),%xmm' >/dev/null; then
      echo "FAIL: ELF opt12_fp_zero_hi missing REX.RB xorps %xmm8..15" >&2
      printf '%s\n' "$OPT12HI" >&2
      exit 1
    fi
    OPT12SP="$(awk '/<opt12_fp_zero_spill>:/,/^$/' "$TMP_DIR/opts_x64.dis")"
    if ! printf '%s\n' "$OPT12SP" | grep -E 'movq[[:space:]]+\$0x0,' >/dev/null \
    || ! printf '%s\n' "$OPT12SP" | grep -E 'movl[[:space:]]+\$0x0,' >/dev/null; then
      echo "FAIL: ELF opt12_fp_zero_spill missing movq/movl \$0x0 to stack slot" >&2
      printf '%s\n' "$OPT12SP" >&2
      exit 1
    fi
  fi
  "$CC" -O2 "$TMP_DIR/driver.c" "$TMP_DIR/opts_x64.o" -o "$TMP_DIR/test_x64"
  OUT_X64="$("$TMP_DIR/test_x64")"
  if [ "$OUT_X64" != "ALL_OPTS_OK 1017 4950 68" ]; then
    echo "FAIL: x86_64 execution mismatch: $OUT_X64" >&2
    exit 1
  fi
  echo "[PASS] x86_64 ELF64 encoding + relocs + execution: $OUT_X64"
  # Function sections: a direct ELF64 `.text.<sym>` section is promoted to
  # 32 bytes only when its function has a true loop header (opt4_loop,
  # opt8_relax_loop) and to 4 for an inline jump table (opt12_jtbl_zero);
  # a loop-free function stays byte-aligned whether it branches
  # (opt3_short_br) or not (opt12_fp_poszero), so it carries no padding.
  # Every loop function starts at a multiple of 32 in the linked program.
  if command -v readelf >/dev/null 2>&1 && command -v nm >/dev/null 2>&1; then
    readelf -SW "$TMP_DIR/opts_x64.o" | awk '
      { sub(/^ *\[ *[0-9]+\] */, "") }
      $1 ~ /^\.text\./ && $2 == "PROGBITS" {
        name = substr($1, 7); al = $NF + 0
        if (name in want) { seen[name] = 1; if (al != want[name]) { bad++; print "  " $1 " Al=" al " want " want[name] > "/dev/stderr" } }
        if (al >= 32) print name
      }
      BEGIN { want["opt4_loop"] = 32; want["opt8_relax_loop"] = 32; want["opt12_jtbl_zero"] = 4
              want["opt3_short_br"] = 1; want["opt12_fp_poszero"] = 1 }
      END { for (k in want) if (!(k in seen)) { bad++; print "  .text." k " missing" > "/dev/stderr" } if (bad) exit 1 }' > "$TMP_DIR/qbe_fns.txt" || {
      echo "FAIL: amd64/elf.c function section alignment (loop function: 32; jump table: 4; loop-free: 1)" >&2
      exit 1
    }
    nm "$TMP_DIR/test_x64" | awk 'NR == FNR { want[$1] = 1; next }
      ($2 == "T" || $2 == "t") && ($3 in want) {
        n++; a = 0; h = $1
        for (i = 1; i <= length(h); i++) a = (a * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1) % 32
        if (a != 0) { bad++; print "  " $3 " @0x" h }
      }
      END { printf "  %d loop-aligned QBE functions checked\n", n; if (n < 2 || bad) exit 1 }' "$TMP_DIR/qbe_fns.txt" - >&2 || {
      echo "FAIL: a loop-aligned QBE function entry in the linked x86_64 binary is not at a multiple of 32" >&2
      exit 1
    }
    echo "[PASS] x86_64 ELF64 function sections: loop functions 32, jump tables 4, loop-free functions byte-aligned"
  fi

  # Cross-check AArch64 if cross-gcc + qemu-aarch64 are installed
  if command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 && command -v qemu-aarch64 >/dev/null 2>&1; then
    aarch64-linux-gnu-gcc -static -O2 "$TMP_DIR/driver.c" "$TMP_DIR/opts_arm64.s" -o "$TMP_DIR/test_arm64"
    OUT_ARM64="$(qemu-aarch64 "$TMP_DIR/test_arm64")"
    if [ "$OUT_ARM64" != "$OUT_X64" ]; then
      echo "FAIL: aarch64 execution mismatch: $OUT_ARM64 != $OUT_X64" >&2
      exit 1
    fi
    echo "[PASS] aarch64 cross-execution parity: $OUT_ARM64"
  fi
elif [ "$UNAME_M" = "arm64" ] || [ "$UNAME_M" = "aarch64" ]; then
  if [ "$(uname -s)" = "Darwin" ]; then
    "$QBE" -t arm64_apple --obj -o "$TMP_DIR/opts_arm64.o" "$TMP_DIR/opts.ssa"
    if command -v otool >/dev/null 2>&1; then
      otool -tV "$TMP_DIR/opts_arm64.o" > "$TMP_DIR/opts_arm64.dis"
      grep -E 'stp[[:space:]]+x[0-9]+, x[0-9]+, \[x29,' "$TMP_DIR/opts_arm64.dis" >/dev/null || {
        echo "FAIL: arm64/macho.c did not emit GPR stp pair" >&2
        exit 1
      }
      grep -E 'ldp[[:space:]]+x[0-9]+, x[0-9]+, \[x29,' "$TMP_DIR/opts_arm64.dis" >/dev/null || {
        echo "FAIL: arm64/macho.c did not emit GPR ldp pair" >&2
        exit 1
      }
      grep -E 'stp[[:space:]]+d[0-9]+, d[0-9]+, \[x29,' "$TMP_DIR/opts_arm64.dis" >/dev/null || {
        echo "FAIL: arm64/macho.c did not emit FPR stp pair" >&2
        exit 1
      }
      grep -E 'ldp[[:space:]]+d[0-9]+, d[0-9]+, \[x29,' "$TMP_DIR/opts_arm64.dis" >/dev/null || {
        echo "FAIL: arm64/macho.c did not emit FPR ldp pair" >&2
        exit 1
      }
    fi
    "$CC" -O2 "$TMP_DIR/driver.c" "$TMP_DIR/opts_arm64.o" -o "$TMP_DIR/test_arm64"
  else
    "$CC" -O2 "$TMP_DIR/driver.c" "$TMP_DIR/opts_arm64.s" -o "$TMP_DIR/test_arm64"
  fi
  OUT_ARM64="$("$TMP_DIR/test_arm64")"
  if [ "$OUT_ARM64" != "ALL_OPTS_OK 1017 4950 68" ]; then
    echo "FAIL: arm64 execution mismatch: $OUT_ARM64" >&2
    exit 1
  fi
  echo "[PASS] arm64 native Mach-O/asm encoding + execution: $OUT_ARM64"
fi

echo "[PASS] p102_qbe_codegen_opts"
