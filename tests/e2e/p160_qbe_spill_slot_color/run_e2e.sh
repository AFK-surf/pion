#!/bin/sh
# P160: Post-rega dead two-step reload fusion + spill-slot liveness graph
# coloring and hot-slot short-displacement layout (vendor/qbe/spill.c).
set -eu

PIONC="${1:-}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
CC_BIN="${CC:-cc}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

if [ ! -x "$QBE" ]; then
  echo "FAIL: QBE binary not found at $QBE" >&2
  exit 1
fi

# Generate adversarial SSA covering:
# 1. multi_phase_spill: 4 sequential disjoint phases of 12 live-across-call l/w
#    values + a hot loop referencing 4 spilled values 8x each (tests frame
#    compaction + hot-slot disp8(%rbp) placement + dead two-step reload fusion).
# 2. mixed_alloc_and_spill: alloc16 + alloc8 + alloc4 + 16 spilled l/w/s/d
#    values across calls (tests fn->firstspill boundary and 16B alignment).
# 3. jtbl_loop_spill: jump-table loop with 18 live-across-call values and
#    rotated phis (tests Jjtbl liveness, parallel-move slot cycles).
# 4. leaf_spill: leaf function with 20 live integer values (tests amd64_sysv
#    fp==RSP low-to-high direction and arm64/rv64).
# 5. odd_base_alloc4: single alloc4 4 (odd fn->firstspill) + mixed 4B/8B spills.
# 6. multiword_80: >64 spill slots (2 phases x 45 = 90 spills; exercises
#    nwords >= 2 bitsets and color_cap growth beyond 32).
# 7. vararg_dyn_div_shift: vararg (...) + runtime dynalloc + sdiv/rem
#    (Osign/Oxidiv) + variable shift (RCX count) + ctz/clz + dbgloc.
# 8. hot_alloc_vs_cold_spills: cold alloc16 256 + 2 hot alloc8 8 in loop +
#    alloc4 4 + 20 cold spills (tests unified hot alloc+spill disp8 packing
#    and 16B alignment preservation).
# 9. hlt_tail_merge_oob: 4 distinct branches to Jhlt blocks calling $trap_oob
#    (2 sharing identical constant args) + hot return path (tests Jhlt tail
#    merging + identical prefix dedup).
# 10. poc_flag_split_diff_cmp: 2 Jhlt blocks with distinct csgtl compares
#     followed by identical zero-arg copy + $trap_flag call (tests that
#     merge_hlt_tails never splits across live CPU flags between cmp and setg).
python3 -S - "$TMP_DIR/stress.ssa" <<'PYEOF'
import sys

out = ['dbgfile "p160.pion"']

# Helper callee: deterministic mix of 3 args
out.append("""
export function l $mix3(l %a, l %b, l %c) {
@start
  %t1 =l mul %a, 1315423911
  %t2 =l xor %t1, %b
  %t3 =l add %t2, %c
  %t4 =l shr %t3, 7
  %r =l xor %t3, %t4
  ret %r
}
""")

# 1. multi_phase_spill: 4 sequential phases of 12 spilled values + hot spilled accumulator
lines = ["export function l $multi_phase_spill(l %seed) {", "@start"]
lines.append("  %h0 =l call $mix3(l %seed, l 1, l 2)")
lines.append("  %h1 =l call $mix3(l %seed, l 3, l 4)")
lines.append("  %h2 =l call $mix3(l %seed, l 5, l 6)")
lines.append("  %h3 =l call $mix3(l %seed, l 7, l 8)")
lines.append("  %acc0 =l copy %seed")
for phase in range(4):
    base = phase * 100
    for i in range(12):
        lines.append(f"  %p{phase}_{i} =l call $mix3(l %acc{phase}, l {base + i}, l {base + i + 17})")
    lines.append(f"  %m{phase} =l call $mix3(l %h0, l %h1, l %h2)")
    cur = f"%m{phase}"
    for i in range(12):
        nxt = f"%c{phase}_{i}"
        lines.append(f"  {nxt} =l xor {cur}, %p{phase}_{i}")
        cur = nxt
    lines.append(f"  %k{phase} =l call $mix3(l {cur}, l %h3, l %h0)")
    lines.append(f"  %acc{phase+1} =l add %acc{phase}, %k{phase}")

lines.append("  jmp @loop")
lines.append("@loop")
lines.append("  %idx =w phi @start 0, @loop %idx1")
lines.append("  %lacc =l phi @start %acc4, @loop %lacc4")
lines.append("  %lacc1 =l call $mix3(l %lacc, l %h0, l %h1)")
lines.append("  %lacc2 =l call $mix3(l %lacc1, l %h2, l %h3)")
lines.append("  %lacc3 =l add %lacc2, %h0")
lines.append("  %lacc4 =l xor %lacc3, %h1")
lines.append("  %idx1 =w add %idx, 1")
lines.append("  %cond =w csltw %idx1, 8")
lines.append("  jnz %cond, @loop, @done")
lines.append("@done")
lines.append("  %f1 =l add %lacc4, %h2")
lines.append("  %f2 =l xor %f1, %h3")
lines.append("  ret %f2")
lines.append("}")
out.append("\n".join(lines))

# 2. mixed_alloc_and_spill: alloc16, alloc8, alloc4 + mixed w/l/s/d spills
lines = ["export function l $mixed_alloc_and_spill(l %x) {", "@start"]
lines.append("  %a16 =l alloc16 32")
lines.append("  %a8 =l alloc8 16")
lines.append("  %a4 =l alloc4 4")
lines.append("  storel %x, %a16")
lines.append("  %a16_hi =l add %a16, 16")
lines.append("  %x1 =l add %x, 99")
lines.append("  storel %x1, %a16_hi")
lines.append("  storel %x, %a8")
lines.append("  %xw =w copy %x")
lines.append("  storew %xw, %a4")
lines.append("  %al_bad =l and %a16, 15")
for i in range(10):
    lines.append(f"  %vl{i} =l call $mix3(l %x, l {i+1}, l {i+11})")
    lines.append(f"  %vw{i} =w copy %vl{i}")
    lines.append(f"  %vd{i} =d sltof %vl{i}")
    lines.append(f"  %vs{i} =s swtof %vw{i}")
lines.append("  %z =l call $mix3(l %x, l 77, l 88)")
cur = "%z"
for i in range(10):
    lines.append(f"  %dl{i} =l dtosi %vd{i}")
    lines.append(f"  %sw{i} =w stosi %vs{i}")
    lines.append(f"  %se{i} =l extsw %sw{i}")
    lines.append(f"  %we{i} =l extsw %vw{i}")
    lines.append(f"  %t0_{i} =l xor {cur}, %vl{i}")
    lines.append(f"  %t1_{i} =l add %t0_{i}, %we{i}")
    lines.append(f"  %t2_{i} =l xor %t1_{i}, %dl{i}")
    lines.append(f"  %t3_{i} =l add %t2_{i}, %se{i}")
    cur = f"%t3_{i}"
lines.append("  %r16 =l loadl %a16")
lines.append("  %r16h =l loadl %a16_hi")
lines.append("  %r8 =l loadl %a8")
lines.append("  %r4 =l loadsw %a4")
lines.append(f"  %s1 =l add {cur}, %r16")
lines.append("  %s2 =l xor %s1, %r16h")
lines.append("  %s3 =l add %s2, %r8")
lines.append("  %s4 =l xor %s3, %r4")
lines.append("  %s5 =l or %s4, %al_bad")
lines.append("  ret %s5")
lines.append("}")
out.append("\n".join(lines))

# 3. jtbl_loop_spill: jump-table loop with 18 live-across-call rotated phis
N = 18
lines = ["export function l $jtbl_loop_spill(l %seed, w %iters) {", "@start"]
for i in range(N):
    lines.append(f"  %init{i} =l call $mix3(l %seed, l {i}, l {i*7+3})")
lines.append("  jmp @hdr")
lines.append("@hdr")
lines.append("  %n =w phi @start 0, @latch %n1")
for i in range(N):
    lines.append(f"  %v{i} =l phi @start %init{i}, @latch %nv{i}")
lines.append("  %done =w csgew %n, %iters")
lines.append("  jnz %done, @exit, @disp")
lines.append("@disp")
lines.append("  %tag =w and %n, 3")
lines.append("  jtbl %tag, @arm0, @arm0, @arm1, @arm2, @arm3")
for arm in range(4):
    lines.append(f"@arm{arm}")
    lines.append(f"  %a{arm} =l call $mix3(l %v{arm}, l %v{(arm+5)%N}, l {arm+10})")
    lines.append("  jmp @latch")
lines.append("@latch")
lines.append("  %up =l phi @arm0 %a0, @arm1 %a1, @arm2 %a2, @arm3 %a3")
for i in range(N):
    if i == 0:
        lines.append("  %nv0 =l xor %v1, %up")
    else:
        lines.append(f"  %nv{i} =l copy %v{(i + 1) % N}")
lines.append("  %n1 =w add %n, 1")
lines.append("  jmp @hdr")
lines.append("@exit")
cur = "%v0"
for i in range(1, N):
    lines.append(f"  %e{i} =l xor {cur}, %v{i}")
    cur = f"%e{i}"
lines.append(f"  ret {cur}")
lines.append("}")
out.append("\n".join(lines))

# 4. leaf_spill: pure leaf function with 20 simultaneously live values
lines = ["export function l $leaf_spill(l %a, l %b) {", "@start"]
for i in range(20):
    lines.append(f"  %q{i} =l add %a, {i * 13 + 1}")
    lines.append(f"  %r{i} =l mul %q{i}, %b")
    lines.append(f"  %s{i} =l xor %r{i}, {i * 31 + 7}")
cur = "%s0"
for i in range(1, 20):
    lines.append(f"  %u{i} =l add {cur}, %s{i}")
    cur = f"%u{i}"
lines.append(f"  ret {cur}")
lines.append("}")
out.append("\n".join(lines))

# 5. odd_base_alloc4: ONLY alloc4 4 (odd fn->firstspill = 1) + mixed 4B/8B spills
lines = ["export function l $odd_base_alloc4(l %x) {", "@start"]
lines.append("  %a4 =l alloc4 4")
lines.append("  %xw =w copy %x")
lines.append("  storew %xw, %a4")
for i in range(12):
    lines.append(f"  %ol{i} =l call $mix3(l %x, l {i+10}, l {i+20})")
    lines.append(f"  %ow{i} =w copy %ol{i}")
lines.append("  %oz =l call $mix3(l %x, l 301, l 302)")
cur = "%oz"
for i in range(12):
    lines.append(f"  %oe{i} =l extsw %ow{i}")
    lines.append(f"  %ox{i} =l xor {cur}, %ol{i}")
    lines.append(f"  %oa{i} =l add %ox{i}, %oe{i}")
    cur = f"%oa{i}"
lines.append("  %r4 =l loadsw %a4")
lines.append(f"  %res =l xor {cur}, %r4")
lines.append("  ret %res")
lines.append("}")
out.append("\n".join(lines))

# 6. multiword_80: 2 sequential phases of 45 live-across-call values (= 90 spills)
#    Exercises nwords >= 2 (>64 slots) and color_cap growth (>32 colors).
lines = ["export function l $multiword_80(l %seed) {", "@start"]
lines.append("  %acc0 =l copy %seed")
for phase in range(2):
    for i in range(45):
        lines.append(f"  %w{phase}_{i} =l call $mix3(l %acc{phase}, l {phase*100+i}, l {i*3+5})")
    cur = f"%acc{phase}"
    for i in range(45):
        lines.append(f"  %u{phase}_{i} =l xor {cur}, %w{phase}_{i}")
        cur = f"%u{phase}_{i}"
    lines.append(f"  %acc{phase+1} =l call $mix3(l {cur}, l {phase+1}, l 999)")
lines.append("  ret %acc2")
lines.append("}")
out.append("\n".join(lines))

# 7. vararg_dyn_div_shift: vararg + dynalloc + div/rem + variable shift + ctz/clz + dbgloc
lines = ["export function l $vararg_dyn_div_shift(l %a, l %b, w %sh, l %dyn_sz, ...) {", "@start"]
lines.append("  dbgloc 10, 1")
lines.append("  %buf =l alloc8 %dyn_sz")
lines.append("  storel %a, %buf")
lines.append("  %dv0 =l and %b, 255")
lines.append("  %dv =l or %dv0, 3")
lines.append("  %sh_m =w and %sh, 31")
for i in range(14):
    lines.append(f"  dbgloc {20 + i}, 3")
    lines.append(f"  %k{i} =l call $mix3(l %a, l %b, l {i+1})")
lines.append("  dbgloc 40, 1")
lines.append("  %q =l div %a, %dv")
lines.append("  %rm =l rem %a, %dv")
lines.append("  %s1 =l shl %q, %sh_m")
lines.append("  %s2 =l sar %rm, %sh_m")
lines.append("  %cz =l ctz %dv")
lines.append("  %lz =l clz %dv")
lines.append("  %t0 =l xor %s1, %s2")
lines.append("  %t1 =l add %t0, %cz")
lines.append("  %t2 =l xor %t1, %lz")
cur = "%t2"
for i in range(14):
    lines.append(f"  %x{i} =l xor {cur}, %k{i}")
    cur = f"%x{i}"
lines.append("  %bval =l loadl %buf")
lines.append(f"  %fin =l add {cur}, %bval")
lines.append("  ret %fin")
lines.append("}")
out.append("\n".join(lines))

# 8. hot_alloc_vs_cold_spills: cold alloc16 256 + 2 hot alloc8 8 in loop + alloc4 4 + 20 cold spills
lines = ["export function l $hot_alloc_vs_cold_spills(l %seed) {", "@start"]
lines.append("  %cold16 =l alloc16 256")
lines.append("  %hot0 =l alloc8 8")
lines.append("  %hot1 =l alloc8 8")
lines.append("  %a4 =l alloc4 4")
lines.append("  %al_bad =l and %cold16, 15")
lines.append("  storel %seed, %cold16")
lines.append("  %c16_hi =l add %cold16, 240")
lines.append("  %s_hi =l add %seed, 33")
lines.append("  storel %s_hi, %c16_hi")
lines.append("  storel %seed, %hot0")
lines.append("  %s1 =l xor %seed, 12345")
lines.append("  storel %s1, %hot1")
lines.append("  %sw =w copy %seed")
lines.append("  storew %sw, %a4")
for i in range(20):
    lines.append(f"  %cs{i} =l call $mix3(l %seed, l {i+1}, l {i+51})")
lines.append("  jmp @hloop")
lines.append("@hloop")
lines.append("  %hi =w phi @start 0, @hloop %hi1")
lines.append("  %v0 =l loadl %hot0")
lines.append("  %v1 =l loadl %hot1")
lines.append("  %nv0 =l add %v0, %v1")
lines.append("  %nv1 =l xor %v1, %nv0")
lines.append("  storel %nv0, %hot0")
lines.append("  storel %nv1, %hot1")
lines.append("  %v0b =l loadl %hot0")
lines.append("  %v1b =l loadl %hot1")
lines.append("  %nv0b =l add %v0b, 7")
lines.append("  %nv1b =l xor %v1b, 13")
lines.append("  storel %nv0b, %hot0")
lines.append("  storel %nv1b, %hot1")
lines.append("  %hi1 =w add %hi, 1")
lines.append("  %hcond =w csltw %hi1, 8")
lines.append("  jnz %hcond, @hloop, @hdone")
lines.append("@hdone")
lines.append("  %fh0 =l loadl %hot0")
lines.append("  %fh1 =l loadl %hot1")
lines.append("  %fc0 =l loadl %cold16")
lines.append("  %fc1 =l loadl %c16_hi")
lines.append("  %fa4 =l loadsw %a4")
lines.append("  %r0 =l xor %fh0, %fh1")
lines.append("  %r1 =l add %r0, %fc0")
lines.append("  %r2 =l xor %r1, %fc1")
lines.append("  %r3 =l add %r2, %fa4")
cur = "%r3"
for i in range(20):
    lines.append(f"  %m{i} =l xor {cur}, %cs{i}")
    cur = f"%m{i}"
lines.append(f"  %out =l or {cur}, %al_bad")
lines.append("  ret %out")
lines.append("}")
out.append("\n".join(lines))

# 9. hlt_tail_merge_oob: 4 branches to Jhlt blocks calling $trap_oob (2 with identical const args)
out.append("""
export function l $hlt_tail_merge_oob(l %x, l %len) {
@start
  %c0 =w csltl %x, 0
  jnz %c0, @oob0, @chk1
@chk1
  %c1 =w csgtl %x, %len
  jnz %c1, @oob1, @chk2
@chk2
  %c2 =w ceql %len, 999999
  jnz %c2, @oob2, @chk3
@chk3
  %c3 =w ceql %x, 888888
  jnz %c3, @oob3, @ok
@oob0
  call $trap_oob(l 7, l 10)
  hlt
@oob1
  call $trap_oob(l %x, l %len)
  hlt
@oob2
  call $trap_oob(l 7, l 10)
  hlt
@oob3
  call $trap_oob(l %len, l %x)
  hlt
@ok
  %a =l add %x, %len
  %b =l xor %a, 42
  ret %b
}
""")

# 10. poc_flag_split_diff_cmp: distinct csgtl compares + shared Ocopy $0 + call $trap_flag; hlt
out.append("""
export function l $poc_flag_split_diff_cmp(l %x, l %y, l %z, w %take) {
@start
  %is1 =w ceqw %take, 1
  jnz %is1, @t1, @chk2
@chk2
  %is2 =w ceqw %take, 2
  jnz %is2, @t2, @ok
@t1
  %c1 =w csgtl %x, %y
  %z1 =l copy 0
  call $trap_flag(l %z1, w %c1)
  hlt
@t2
  %c2 =w csgtl %x, %z
  %z2 =l copy 0
  call $trap_flag(l %z2, w %c2)
  hlt
@ok
  %r0 =l add %x, %y
  %r1 =l xor %r0, %z
  ret %r1
}
""")

# 11. zero_struct_ret: 8x storel 0 + 4x storew 0 followed by ret (tests
#     amd64_share_zero_stores Jret0 dead-register materialization)
lines = ["export function l $zero_struct_ret(l %p) {", "@start"]
for off in range(0, 64, 8):
    lines.append(f"  %q{off} =l add %p, {off}")
    lines.append(f"  storel 0, %q{off}")
for off in range(64, 80, 4):
    lines.append(f"  %w{off} =l add %p, {off}")
    lines.append(f"  storew 0, %w{off}")
lines.append("  ret 42")
lines.append("}")
out.append("\n".join(lines))

# 12. zero_struct_call: 8x storel 0 followed by Ocall (tests Ocall dead proof
#     and preservation of call arguments)
lines = ["export function l $zero_struct_call(l %p, l %x) {", "@start"]
for off in range(0, 64, 8):
    lines.append(f"  %q{off} =l add %p, {off}")
    lines.append(f"  storel 0, %q{off}")
lines.append("  %r =l call $mix3(l %x, l 13, l 29)")
lines.append("  ret %r")
lines.append("}")
out.append("\n".join(lines))

# 13. zero_live_flags: live EFLAGS across zero stores (must NOT clobber flags)
out.append("""
export function l $zero_live_flags(l %p, l %a, l %b) {
@start
  %gt =w csgtl %a, %b
  %p1 =l add %p, 8
  storel 0, %p
  storel 0, %p1
  jnz %gt, @yes, @no
@yes
  ret 1
@no
  ret 0
}
""")

# 14. loop_vs_cold_backjump: true single-depth loop header (1 < loop < 100) vs
#     non-loop cold-block back-jump (loop == 1) to verify bounded `.p2align 4,,7`
out.append("""
export function l $loop_vs_cold_backjump(l %n) {
@start
  %neg =w csltl %n, 0
  jnz %neg, @_rcd_slow_cold, @merge
@merge
  %v =l phi @start %n, @_rcd_slow_cold 5
  jmp @loop
@loop
  %i =l phi @merge 0, @loop %i1
  %s =l phi @merge 0, @loop %s1
  %s1 =l add %s, %i
  %i1 =l add %i, 1
  %c =w csltl %i1, %v
  jnz %c, @loop, @done
@done
  ret %s1
@_rcd_slow_cold
  jmp @merge
}
""")

# 15. nested_loop_align: outer loop (loop == 10 -> `.p2align 4,,7`) + inner
#     nested loop (loop >= 100 -> full `.p2align 4`)
out.append("""
export function l $nested_loop_align(l %n, l %m) {
@start
  jmp @outer
@outer
  %i =l phi @start 0, @outer_next %i1
  %acc =l phi @start 0, @outer_next %acc_in
  jmp @inner
@inner
  %j =l phi @outer 0, @inner %j1
  %s =l phi @outer %acc, @inner %s1
  %p =l add %i, %j
  %s1 =l add %s, %p
  %j1 =l add %j, 1
  %cj =w csltl %j1, %m
  jnz %cj, @inner, @outer_next
@outer_next
  %acc_in =l copy %s1
  %i1 =l add %i, 1
  %ci =w csltl %i1, %n
  jnz %ci, @outer, @done
@done
  ret %acc_in
}
""")

# 16. void_ret_zero_stores: void function ending with 8x storel 0 + 4x storew 0
#     + ret (verifies Jret0/void RCall guard and zero-register sharing on both
#     amd64_sysv and amd64_win)
lines = ["export function $void_ret_zero_stores(l %p) {", "@start"]
for off in range(0, 64, 8):
    lines.append(f"  %q{off} =l add %p, {off}")
    lines.append(f"  storel 0, %q{off}")
for off in range(64, 80, 4):
    lines.append(f"  %w{off} =l add %p, {off}")
    lines.append(f"  storew 0, %w{off}")
lines.append("  ret")
lines.append("}")
out.append("\n".join(lines))

# 17. ret_live_rax_zero_stores: call leaves return value live in %rax across
#     4x storel 0 before returning (including simpljmp-folded jmp @empty_ret);
#     must share a zero reg WITHOUT clobbering %rax
lines = [
    "export function l $ret_live_rax_zero_stores(l %a, l %b, l %p, w %sel) {",
    "@start",
    "  %v =l call $mix3(l %a, l %b, l 91)",
    "  jnz %sel, @branch_a, @branch_b",
    "@branch_a",
]
for off in range(0, 32, 8):
    lines.append(f"  %pa{off} =l add %p, {off}")
    lines.append(f"  storel 0, %pa{off}")
lines.append("  ret %v")
lines.append("@branch_b")
for off in range(0, 32, 8):
    lines.append(f"  %pb{off} =l add %p, {off}")
    lines.append(f"  storel 0, %pb{off}")
lines.append("  %v2 =l add %v, 1")
lines.append("  ret %v2")
lines.append("}")
out.append("\n".join(lines))

# 18. ret_live_pair_zero_stores: 16B struct return (RAX+RDX on amd64_sysv)
#     live across 4x storel 0 before ret; must preserve both RAX and RDX
out.append("""
type :pair16 = { l, l }
export function :pair16 $ret_live_pair_zero_stores(l %a, l %b, l %p) {
@start
  %s =l alloc8 16
  %x0 =l call $mix3(l %a, l %b, l 17)
  %x1 =l call $mix3(l %b, l %a, l 31)
  storel %x0, %s
  %s1 =l add %s, 8
  storel %x1, %s1
  %p1 =l add %p, 8
  %p2 =l add %p, 16
  %p3 =l add %p, 24
  storel 0, %p
  storel 0, %p1
  storel 0, %p2
  storel 0, %p3
  ret %s
}
""")

with open(sys.argv[1], "w") as f:
    f.write("\n".join(out) + "\n")
PYEOF

# 1. Verify all 7 targets with -K (backend contract check)
for TGT in amd64_sysv amd64_apple amd64_win arm64 arm64_apple arm64_win rv64; do
  "$QBE" -K -t "$TGT" -o "$TMP_DIR/$TGT.s" "$TMP_DIR/stress.ssa"
done
echo "p160: all 7 targets -K text emit ok"

# 2. Verify all 5 --obj targets with -K
for TGT in amd64_sysv amd64_win arm64 arm64_apple arm64_win; do
  "$QBE" -K --obj -t "$TGT" -o "$TMP_DIR/$TGT.o" "$TMP_DIR/stress.ssa"
done
echo "p160: all 5 targets -K --obj emit ok"

# 3. Verify amd64_sysv frame compaction and disp8(%rbp) placement on multi_phase_spill
python3 -S - "$TMP_DIR/amd64_sysv.s" "$TMP_DIR/amd64_win.s" <<'PYEOF'
import re, sys

asm = open(sys.argv[1]).read()
asm_win = open(sys.argv[2]).read()
m = re.search(r'multi_phase_spill:.*?(?=/\* end function)', asm, re.S)
assert m, "multi_phase_spill not found"
body = m.group(0)
sm = re.search(r'subq \$(\d+), %rsp', body)
assert sm, "subq not found in multi_phase_spill"
fsz = int(sm.group(1))
disp8 = len(re.findall(r'-([1-9]|[1-9][0-9]|1[01][0-9]|12[0-8])\(%rbp\)', body))
disp32 = len(re.findall(r'-(129|1[3-9][0-9]|[2-9][0-9]{2,})\(%rbp\)', body))
print(f"p160: multi_phase_spill amd64_sysv frame={fsz}B, disp8(%rbp)={disp8}, disp32(%rbp)={disp32}")
assert fsz <= 256, f"expected compacted frame <= 256B, got {fsz}B"
assert disp8 > disp32, f"expected disp8 ({disp8}) > disp32 ({disp32})"

m_ha = re.search(r'hot_alloc_vs_cold_spills:.*?(?=/\* end function)', asm, re.S)
assert m_ha, "hot_alloc_vs_cold_spills not found"
body_ha = m_ha.group(0)
sm_ha = re.search(r'subq \$(\d+), %rsp', body_ha)
assert sm_ha, "subq not found in hot_alloc_vs_cold_spills"
fsz_ha = int(sm_ha.group(1))
disp8_ha = len(re.findall(r'-([1-9]|[1-9][0-9]|1[01][0-9]|12[0-8])\(%rbp\)', body_ha))
disp32_ha = len(re.findall(r'-(129|1[3-9][0-9]|[2-9][0-9]{2,})\(%rbp\)', body_ha))
print(f"p160: hot_alloc_vs_cold_spills amd64_sysv frame={fsz_ha}B, disp8(%rbp)={disp8_ha}, disp32(%rbp)={disp32_ha}")
assert fsz_ha <= 480, f"expected hot_alloc_vs_cold_spills frame <= 480B, got {fsz_ha}B"
assert disp8_ha > disp32_ha, f"expected hot_alloc_vs_cold_spills disp8 ({disp8_ha}) > disp32 ({disp32_ha})"

m_hlt = re.search(r'hlt_tail_merge_oob:.*?(?=/\* end function)', asm, re.S)
assert m_hlt, "hlt_tail_merge_oob not found"
body_hlt = m_hlt.group(0)
calls_oob = len(re.findall(r'\bcallq?\s+trap_oob\b', body_hlt))
print(f"p160: hlt_tail_merge_oob amd64_sysv call trap_oob count={calls_oob}")
assert calls_oob == 1, f"expected call trap_oob count == 1 after Jhlt tail merge, got {calls_oob}"

m_flg = re.search(r'poc_flag_split_diff_cmp:.*?(?=/\* end function)', asm, re.S)
assert m_flg, "poc_flag_split_diff_cmp not found"
body_flg = m_flg.group(0)
calls_flg = len(re.findall(r'\bcallq?\s+trap_flag\b', body_flg))
setg_cnt = len(re.findall(r'\bsetg\b', body_flg))
print(f"p160: poc_flag_split_diff_cmp amd64_sysv call trap_flag={calls_flg}, setg={setg_cnt}")
assert calls_flg == 1, f"expected call trap_flag == 1, got {calls_flg}"
assert setg_cnt == 2, f"expected 2 local setg (never split across jmp from cmp), got {setg_cnt}"
# Ensure no basic block ends with cmpq followed by jmp (or xorl between cmpq and setg)
cur_cmp = False
for raw_ln in body_flg.splitlines():
    ln = raw_ln.strip()
    if ln.startswith('.L') or ln.endswith(':'):
        assert not cur_cmp, f"poc_flag_split_diff_cmp split cmp across label: {body_flg}"
    elif ln.startswith('cmpq'):
        cur_cmp = True
    elif ln.startswith('setg'):
        cur_cmp = False
    elif ln.startswith('jmp'):
        assert not cur_cmp, f"poc_flag_split_diff_cmp split cmp across jmp:\n{body_flg}"
    elif ln.startswith('xor'):
        assert not cur_cmp, f"poc_flag_split_diff_cmp clobbered live flags with xor between cmp and setg:\n{body_flg}"

# Verify amd64 zero-store sharing on zero_struct_ret, zero_struct_call, void_ret_zero_stores, ret_live_rax_zero_stores
for fn in ("zero_struct_ret", "zero_struct_call", "void_ret_zero_stores", "ret_live_rax_zero_stores"):
    mf = re.search(rf'{fn}:.*?(?=/\* end function)', asm, re.S)
    assert mf, f"{fn} not found"
    fbody = mf.group(0)
    assert "xorl " in fbody, f"expected xorl zero materialization in {fn}:\n{fbody}"
    assert "movq $0," not in fbody, f"unexpected movq $0 in {fn}:\n{fbody}"
    assert "movl $0," not in fbody, f"unexpected movl $0 in {fn}:\n{fbody}"

# Also verify void_ret_zero_stores on amd64_win
mfw = re.search(r'void_ret_zero_stores:.*?(?=/\* end function)', asm_win, re.S)
assert mfw, "void_ret_zero_stores not found in amd64_win"
wbody = mfw.group(0)
assert "xorl " in wbody, f"expected xorl in amd64_win void_ret_zero_stores:\n{wbody}"
assert "movq $0," not in wbody and "movl $0," not in wbody, f"unexpected imm zero store in amd64_win:\n{wbody}"

# Verify tiered loop alignment: single-depth -> `.p2align 4,,7`, cold backjump -> none, nested inner -> `.p2align 4`
ml = re.search(r'loop_vs_cold_backjump:.*?(?=/\* end function)', asm, re.S)
assert ml, "loop_vs_cold_backjump not found"
lbody = ml.group(0)
p2s = re.findall(r'\.p2align\b[^\n]*', lbody)
assert p2s == [".p2align 4,,7"], f"expected single '.p2align 4,,7' in loop_vs_cold_backjump, got {p2s}:\n{lbody}"

mn = re.search(r'nested_loop_align:.*?(?=/\* end function)', asm, re.S)
assert mn, "nested_loop_align not found"
nbody = mn.group(0)
np2s = re.findall(r'\.p2align\b[^\n]*', nbody)
assert ".p2align 4,,7" in np2s and ".p2align 4" in np2s, f"expected both '.p2align 4,,7' (outer) and '.p2align 4' (inner) in nested_loop_align, got {np2s}:\n{nbody}"
print("p160: amd64 zero-store sharing & tiered loop alignment (.p2align 4,,7 / .p2align 4) verified")
PYEOF

# 4. Differential execution against C reference on host (Linux x86_64/arm64 or macOS arm64)
cat > "$TMP_DIR/driver.c" <<'CEOF'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

extern int64_t multi_phase_spill(int64_t seed);
extern int64_t mixed_alloc_and_spill(int64_t x);
extern int64_t jtbl_loop_spill(int64_t seed, int32_t iters);
extern int64_t leaf_spill(int64_t a, int64_t b);
extern int64_t odd_base_alloc4(int64_t x);
extern int64_t multiword_80(int64_t seed);
extern int64_t vararg_dyn_div_shift(int64_t a, int64_t b, int32_t sh, int64_t dyn_sz, ...);
extern int64_t hot_alloc_vs_cold_spills(int64_t seed);
extern int64_t hlt_tail_merge_oob(int64_t x, int64_t len);
extern int64_t poc_flag_split_diff_cmp(int64_t x, int64_t y, int64_t z, int32_t take);
extern int64_t zero_struct_ret(void *p);
extern int64_t zero_struct_call(void *p, int64_t x);
extern int64_t zero_live_flags(void *p, int64_t a, int64_t b);
extern int64_t loop_vs_cold_backjump(int64_t n);
extern int64_t nested_loop_align(int64_t n, int64_t m);
extern void void_ret_zero_stores(void *p);
extern int64_t ret_live_rax_zero_stores(int64_t a, int64_t b, void *p, int32_t sel);
typedef struct { int64_t a; int64_t b; } Pair16;
extern Pair16 ret_live_pair_zero_stores(int64_t a, int64_t b, void *p);

void trap_oob(int64_t idx, int64_t len) {
    fprintf(stderr, "UNEXPECTED trap_oob(%lld, %lld)\n", (long long)idx, (long long)len);
    abort();
}

void trap_flag(int64_t a, int32_t c) {
    fprintf(stderr, "UNEXPECTED trap_flag(%lld, %d)\n", (long long)a, c);
    abort();
}

static int64_t ref_mix3(int64_t a, int64_t b, int64_t c) {
    uint64_t t1 = (uint64_t)a * 1315423911ULL;
    uint64_t t2 = t1 ^ (uint64_t)b;
    uint64_t t3 = t2 + (uint64_t)c;
    uint64_t t4 = t3 >> 7;
    return (int64_t)(t3 ^ t4);
}

static int64_t ref_multi_phase_spill(int64_t seed) {
    int64_t h0 = ref_mix3(seed, 1, 2);
    int64_t h1 = ref_mix3(seed, 3, 4);
    int64_t h2 = ref_mix3(seed, 5, 6);
    int64_t h3 = ref_mix3(seed, 7, 8);
    int64_t acc = seed;
    for (int phase = 0; phase < 4; phase++) {
        int64_t base = phase * 100;
        int64_t p[12];
        for (int i = 0; i < 12; i++)
            p[i] = ref_mix3(acc, base + i, base + i + 17);
        int64_t cur = ref_mix3(h0, h1, h2);
        for (int i = 0; i < 12; i++)
            cur ^= p[i];
        int64_t k = ref_mix3(cur, h3, h0);
        acc = (int64_t)((uint64_t)acc + (uint64_t)k);
    }
    int64_t lacc = acc;
    for (int idx = 0; idx < 8; idx++) {
        lacc = ref_mix3(lacc, h0, h1);
        lacc = ref_mix3(lacc, h2, h3);
        lacc = (int64_t)((uint64_t)lacc + (uint64_t)h0);
        lacc ^= h1;
    }
    int64_t f1 = (int64_t)((uint64_t)lacc + (uint64_t)h2);
    return f1 ^ h3;
}

static int64_t ref_mixed_alloc_and_spill(int64_t x) {
    int64_t vl[10];
    int32_t vw[10];
    double vd[10];
    float vs[10];
    for (int i = 0; i < 10; i++) {
        vl[i] = ref_mix3(x, i + 1, i + 11);
        vw[i] = (int32_t)vl[i];
        vd[i] = (double)vl[i];
        vs[i] = (float)vw[i];
    }
    uint64_t cur = (uint64_t)ref_mix3(x, 77, 88);
    for (int i = 0; i < 10; i++) {
        int64_t dl = (int64_t)vd[i];
        int32_t sw = (int32_t)vs[i];
        cur ^= (uint64_t)vl[i];
        cur += (uint64_t)(int64_t)vw[i];
        cur ^= (uint64_t)dl;
        cur += (uint64_t)(int64_t)sw;
    }
    cur += (uint64_t)x;
    cur ^= (uint64_t)((uint64_t)x + 99ULL);
    cur += (uint64_t)x;
    cur ^= (uint64_t)(int64_t)(int32_t)x;
    return (int64_t)cur;
}

static int64_t ref_jtbl_loop_spill(int64_t seed, int32_t iters) {
    int64_t v[18];
    for (int i = 0; i < 18; i++)
        v[i] = ref_mix3(seed, i, i * 7 + 3);
    for (int32_t n = 0; n < iters; n++) {
        int arm = n & 3;
        int64_t up = ref_mix3(v[arm], v[(arm + 5) % 18], arm + 10);
        int64_t nv[18];
        nv[0] = v[1] ^ up;
        for (int i = 1; i < 18; i++)
            nv[i] = v[(i + 1) % 18];
        for (int i = 0; i < 18; i++)
            v[i] = nv[i];
    }
    int64_t cur = v[0];
    for (int i = 1; i < 18; i++)
        cur ^= v[i];
    return cur;
}

static int64_t ref_leaf_spill(int64_t a, int64_t b) {
    uint64_t cur = 0;
    for (int i = 0; i < 20; i++) {
        uint64_t q = (uint64_t)a + (uint64_t)(i * 13 + 1);
        uint64_t r = q * (uint64_t)b;
        uint64_t s = r ^ (uint64_t)(i * 31 + 7);
        cur = (i == 0) ? s : (cur + s);
    }
    return (int64_t)cur;
}

static int64_t ref_odd_base_alloc4(int64_t x) {
    int64_t ol[12];
    int32_t ow[12];
    for (int i = 0; i < 12; i++) {
        ol[i] = ref_mix3(x, i + 10, i + 20);
        ow[i] = (int32_t)ol[i];
    }
    uint64_t cur = (uint64_t)ref_mix3(x, 301, 302);
    for (int i = 0; i < 12; i++) {
        cur ^= (uint64_t)ol[i];
        cur += (uint64_t)(int64_t)ow[i];
    }
    cur ^= (uint64_t)(int64_t)(int32_t)x;
    return (int64_t)cur;
}

static int64_t ref_multiword_80(int64_t seed) {
    int64_t acc = seed;
    for (int phase = 0; phase < 2; phase++) {
        int64_t w[45];
        for (int i = 0; i < 45; i++)
            w[i] = ref_mix3(acc, phase * 100 + i, i * 3 + 5);
        int64_t cur = acc;
        for (int i = 0; i < 45; i++)
            cur ^= w[i];
        acc = ref_mix3(cur, phase + 1, 999);
    }
    return acc;
}

static int64_t ref_vararg_dyn_div_shift(int64_t a, int64_t b, int32_t sh) {
    int64_t dv = (b & 255) | 3;
    int32_t sh_m = sh & 31;
    int64_t q = a / dv;
    int64_t rm = a % dv;
    uint64_t s1 = (uint64_t)q << sh_m;
    int64_t s2 = rm >> sh_m;
    int64_t cz = __builtin_ctzll((unsigned long long)dv);
    int64_t lz = __builtin_clzll((unsigned long long)dv);
    uint64_t cur = (s1 ^ (uint64_t)s2) + (uint64_t)cz;
    cur ^= (uint64_t)lz;
    for (int i = 0; i < 14; i++)
        cur ^= (uint64_t)ref_mix3(a, b, i + 1);
    cur += (uint64_t)a;
    return (int64_t)cur;
}

static int64_t ref_hot_alloc_vs_cold_spills(int64_t seed) {
    uint64_t cs[20];
    for (int i = 0; i < 20; i++)
        cs[i] = (uint64_t)ref_mix3(seed, i + 1, i + 51);
    uint64_t hot0 = (uint64_t)seed;
    uint64_t hot1 = (uint64_t)seed ^ 12345ULL;
    for (int hi = 0; hi < 8; hi++) {
        uint64_t nv0 = hot0 + hot1;
        uint64_t nv1 = hot1 ^ nv0;
        hot0 = nv0 + 7ULL;
        hot1 = nv1 ^ 13ULL;
    }
    uint64_t cur = hot0 ^ hot1;
    cur += (uint64_t)seed;
    cur ^= (uint64_t)seed + 33ULL;
    cur += (uint64_t)(int64_t)(int32_t)seed;
    for (int i = 0; i < 20; i++)
        cur ^= cs[i];
    return (int64_t)cur;
}

static int64_t ref_hlt_tail_merge_oob(int64_t x, int64_t len) {
    return (int64_t)(((uint64_t)x + (uint64_t)len) ^ 42ULL);
}

static int64_t ref_poc_flag_split_diff_cmp(int64_t x, int64_t y, int64_t z) {
    return (int64_t)(((uint64_t)x + (uint64_t)y) ^ (uint64_t)z);
}

int main(void) {
    const int64_t seeds[] = {0, 1, -1, 42, 0x123456789abcdefLL, -0x76543210fedcba9LL};
    for (size_t i = 0; i < sizeof(seeds)/sizeof(seeds[0]); i++) {
        int64_t s = seeds[i];
        int64_t g1 = multi_phase_spill(s), e1 = ref_multi_phase_spill(s);
        if (g1 != e1) { fprintf(stderr, "FAIL multi_phase_spill(%lld): got %lld want %lld\n", (long long)s, (long long)g1, (long long)e1); return 1; }
        int64_t g2 = mixed_alloc_and_spill(s), e2 = ref_mixed_alloc_and_spill(s);
        if (g2 != e2) { fprintf(stderr, "FAIL mixed_alloc_and_spill(%lld): got %lld want %lld\n", (long long)s, (long long)g2, (long long)e2); return 1; }
        for (int32_t it = 0; it <= 25; it += 5) {
            int64_t g3 = jtbl_loop_spill(s, it), e3 = ref_jtbl_loop_spill(s, it);
            if (g3 != e3) { fprintf(stderr, "FAIL jtbl_loop_spill(%lld,%d): got %lld want %lld\n", (long long)s, it, (long long)g3, (long long)e3); return 1; }
        }
        int64_t g4 = leaf_spill(s, s * 3 + 7), e4 = ref_leaf_spill(s, s * 3 + 7);
        if (g4 != e4) { fprintf(stderr, "FAIL leaf_spill(%lld): got %lld want %lld\n", (long long)s, (long long)g4, (long long)e4); return 1; }
        int64_t g5 = odd_base_alloc4(s), e5 = ref_odd_base_alloc4(s);
        if (g5 != e5) { fprintf(stderr, "FAIL odd_base_alloc4(%lld): got %lld want %lld\n", (long long)s, (long long)g5, (long long)e5); return 1; }
        int64_t g6 = multiword_80(s), e6 = ref_multiword_80(s);
        if (g6 != e6) { fprintf(stderr, "FAIL multiword_80(%lld): got %lld want %lld\n", (long long)s, (long long)g6, (long long)e6); return 1; }
        int64_t g7 = vararg_dyn_div_shift(s, s * 5 + 17, (int32_t)(i * 3 + 1), 32, 111LL, 222LL);
        int64_t e7 = ref_vararg_dyn_div_shift(s, s * 5 + 17, (int32_t)(i * 3 + 1));
        if (g7 != e7) { fprintf(stderr, "FAIL vararg_dyn_div_shift(%lld): got %lld want %lld\n", (long long)s, (long long)g7, (long long)e7); return 1; }
        int64_t g8 = hot_alloc_vs_cold_spills(s), e8 = ref_hot_alloc_vs_cold_spills(s);
        if (g8 != e8) { fprintf(stderr, "FAIL hot_alloc_vs_cold_spills(%lld): got %lld want %lld\n", (long long)s, (long long)g8, (long long)e8); return 1; }
        int64_t g9 = hlt_tail_merge_oob((int64_t)(i * 11), (int64_t)(i * 11 + 50));
        int64_t e9 = ref_hlt_tail_merge_oob((int64_t)(i * 11), (int64_t)(i * 11 + 50));
        if (g9 != e9) { fprintf(stderr, "FAIL hlt_tail_merge_oob(%zu): got %lld want %lld\n", i, (long long)g9, (long long)e9); return 1; }
        int64_t g10 = poc_flag_split_diff_cmp(s, s + 3, s - 5, 0);
        int64_t e10 = ref_poc_flag_split_diff_cmp(s, s + 3, s - 5);
        if (g10 != e10) { fprintf(stderr, "FAIL poc_flag_split_diff_cmp(%lld): got %lld want %lld\n", (long long)s, (long long)g10, (long long)e10); return 1; }
    }
    {
        unsigned char buf[80];
        for (size_t k = 0; k < sizeof(buf); k++) buf[k] = 0xa5;
        if (zero_struct_ret(buf) != 42) { fprintf(stderr, "FAIL zero_struct_ret rc\n"); return 1; }
        for (size_t k = 0; k < sizeof(buf); k++)
            if (buf[k] != 0) { fprintf(stderr, "FAIL zero_struct_ret byte %zu = %u\n", k, buf[k]); return 1; }

        for (size_t k = 0; k < 64; k++) buf[k] = 0x5a;
        int64_t gc = zero_struct_call(buf, 12345);
        int64_t ec = ref_mix3(12345, 13, 29);
        if (gc != ec) { fprintf(stderr, "FAIL zero_struct_call: got %lld want %lld\n", (long long)gc, (long long)ec); return 1; }
        for (size_t k = 0; k < 64; k++)
            if (buf[k] != 0) { fprintf(stderr, "FAIL zero_struct_call byte %zu = %u\n", k, buf[k]); return 1; }

        int64_t pairs[][2] = {{10, 5}, {5, 5}, {5, 10}, {-1, -2}, {-2, -1}};
        for (size_t k = 0; k < sizeof(pairs)/sizeof(pairs[0]); k++) {
            int64_t zbuf[2] = { -1, -1 };
            int64_t gf = zero_live_flags(zbuf, pairs[k][0], pairs[k][1]);
            int64_t ef = pairs[k][0] > pairs[k][1] ? 1 : 0;
            if (gf != ef || zbuf[0] != 0 || zbuf[1] != 0) {
                fprintf(stderr, "FAIL zero_live_flags(%lld,%lld): got %lld want %lld z=(%lld,%lld)\n",
                    (long long)pairs[k][0], (long long)pairs[k][1], (long long)gf, (long long)ef,
                    (long long)zbuf[0], (long long)zbuf[1]);
                return 1;
            }
        }

        if (loop_vs_cold_backjump(-3) != 10 || loop_vs_cold_backjump(10) != 45) {
            fprintf(stderr, "FAIL loop_vs_cold_backjump\n");
            return 1;
        }
        /* sum_{i=0..3} sum_{j=0..4} (i + j) = 5*(0+1+2+3) + 4*(0+1+2+3+4) = 30 + 40 = 70 */
        if (nested_loop_align(4, 5) != 70) {
            fprintf(stderr, "FAIL nested_loop_align\n");
            return 1;
        }

        for (size_t k = 0; k < sizeof(buf); k++) buf[k] = 0x7e;
        void_ret_zero_stores(buf);
        for (size_t k = 0; k < sizeof(buf); k++)
            if (buf[k] != 0) { fprintf(stderr, "FAIL void_ret_zero_stores byte %zu = %u\n", k, buf[k]); return 1; }

        for (int32_t sel = 0; sel <= 1; sel++) {
            for (size_t k = 0; k < 32; k++) buf[k] = 0x3c;
            int64_t gr = ret_live_rax_zero_stores(77, 99, buf, sel);
            int64_t er = ref_mix3(77, 99, 91) + (sel ? 0 : 1);
            if (gr != er) {
                fprintf(stderr, "FAIL ret_live_rax_zero_stores(sel=%d): got %lld want %lld\n", sel, (long long)gr, (long long)er);
                return 1;
            }
            for (size_t k = 0; k < 32; k++)
                if (buf[k] != 0) { fprintf(stderr, "FAIL ret_live_rax_zero_stores byte %zu\n", k); return 1; }
        }

        for (size_t k = 0; k < 32; k++) buf[k] = 0x99;
        Pair16 gp = ret_live_pair_zero_stores(123, 456, buf);
        int64_t ep0 = ref_mix3(123, 456, 17);
        int64_t ep1 = ref_mix3(456, 123, 31);
        if (gp.a != ep0 || gp.b != ep1) {
            fprintf(stderr, "FAIL ret_live_pair_zero_stores: got (%lld,%lld) want (%lld,%lld)\n",
                (long long)gp.a, (long long)gp.b, (long long)ep0, (long long)ep1);
            return 1;
        }
        for (size_t k = 0; k < 32; k++)
            if (buf[k] != 0) { fprintf(stderr, "FAIL ret_live_pair_zero_stores byte %zu\n", k); return 1; }
    }
    puts("p160 differential ok (18 functions)");
    return 0;
}
CEOF

HOST_S="$(uname -s)"
HOST_M="$(uname -m)"
HOST_TGT=""
case "$HOST_S/$HOST_M" in
  Linux/x86_64|Linux/amd64)    HOST_TGT="amd64_sysv" ;;
  Linux/aarch64|Linux/arm64)   HOST_TGT="arm64" ;;
  Darwin/arm64|Darwin/aarch64) HOST_TGT="arm64_apple" ;;
esac

if [ -n "$HOST_TGT" ]; then
  "$CC_BIN" -O2 "$TMP_DIR/driver.c" "$TMP_DIR/$HOST_TGT.o" -o "$TMP_DIR/run_obj"
  "$TMP_DIR/run_obj"
  "$CC_BIN" -O2 "$TMP_DIR/driver.c" "$TMP_DIR/$HOST_TGT.s" -o "$TMP_DIR/run_asm"
  "$TMP_DIR/run_asm"
fi

# 5. ASan + UBSan QBE replay across all 6 targets (-K) and 5 --obj targets
QBE_SAN=""
if [ -n "${PION_QBE_SAN:-}" ] && [ -x "$PION_QBE_SAN" ]; then
  QBE_SAN="$PION_QBE_SAN"
else
  SAN_RC=0
  CC="$CC_BIN" sh "$ROOT_DIR/scripts/build-qbe-san.sh" "$TMP_DIR/sanq" || SAN_RC=$?
  if [ "$SAN_RC" -eq 0 ]; then
    QBE_SAN="$TMP_DIR/sanq/qbe"
  elif [ "$SAN_RC" -ne 77 ]; then
    echo "FAIL: p160 ASan+UBSan QBE build failed (exit $SAN_RC)" >&2
    exit 1
  fi
fi

if [ -n "$QBE_SAN" ] && [ -x "$QBE_SAN" ]; then
  if [ "$HOST_S" = "Darwin" ]; then
    export ASAN_OPTIONS="detect_leaks=0:halt_on_error=1:detect_stack_use_after_return=0:fast_unwind_on_malloc=0:quarantine_size_mb=16"
  else
    export ASAN_OPTIONS="detect_leaks=1:halt_on_error=1:detect_stack_use_after_return=0:fast_unwind_on_malloc=0:quarantine_size_mb=16"
  fi
  export UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1"
  for TGT in amd64_sysv amd64_apple amd64_win arm64 arm64_apple arm64_win rv64; do
    "$QBE_SAN" -K -t "$TGT" -o /dev/null "$TMP_DIR/stress.ssa" 2>"$TMP_DIR/san.err"
    if [ -s "$TMP_DIR/san.err" ]; then
      echo "FAIL: p160 QBE_SAN -K -t $TGT produced stderr:" >&2
      cat "$TMP_DIR/san.err" >&2
      exit 1
    fi
  done
  for TGT in amd64_sysv amd64_win arm64 arm64_apple arm64_win; do
    "$QBE_SAN" -K --obj -t "$TGT" -o /dev/null "$TMP_DIR/stress.ssa" 2>"$TMP_DIR/san.err"
    if [ -s "$TMP_DIR/san.err" ]; then
      echo "FAIL: p160 QBE_SAN -K --obj -t $TGT produced stderr:" >&2
      cat "$TMP_DIR/san.err" >&2
      exit 1
    fi
  done
  echo "p160: ASan+UBSan QBE 7x -K + 5x --obj ok (stderr empty)"
fi

echo "PASS: p160_qbe_spill_slot_color"
