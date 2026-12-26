# P124 arm64_win fixture (QBE IL). Every function is exported and has a
# deterministic result the C driver (driver.c) recomputes.

type :s16 = { l, l }

export data $p124_tbl = { l 11, l 22, l 33, l 44, l 55, l 66, l 77, l 88 }
data $p124_big_tbl = { z 36000, l 4242, z 8, l 4343 }

# variadic callee: sum of %n longs (va_list = char * on Windows ARM64)
export function l $p124_vsum(w %n, ...) {
@start
	%ap =l alloc8 32
	vastart %ap
	%acc =l copy 0
	%i =w copy 0
@loop
	%c =w csltw %i, %n
	jnz %c, @body, @end
@body
	%v =l vaarg %ap
	%acc =l add %acc, %v
	%i =w add %i, 1
	jmp @loop
@end
	ret %acc
}

# variadic callee: sum of %n doubles (passed in x0-x7 / stack, not v0-v7)
export function d $p124_vdsum(w %n, ...) {
@start
	%ap =l alloc8 32
	vastart %ap
	%acc =d copy d_0
	%i =w copy 0
@loop
	%c =w csltw %i, %n
	jnz %c, @body, @end
@body
	%v =d vaarg %ap
	%acc =d add %acc, %v
	%i =w add %i, 1
	jmp @loop
@end
	ret %acc
}

# variadic callee with named doubles first: (d a, d b, l n, ...) where the
# variadic tail alternates l, d: returns a*1000 + b*100 + sum(l) + sum(d)*10
export function d $p124_vmix(d %a, d %b, w %n, ...) {
@start
	%ap =l alloc8 32
	vastart %ap
	%acc =d mul %a, d_1000
	%t =d mul %b, d_100
	%acc =d add %acc, %t
	%i =w copy 0
@loop
	%c =w csltw %i, %n
	jnz %c, @body, @end
@body
	%vl =l vaarg %ap
	%vf =d sltof %vl
	%acc =d add %acc, %vf
	%vd =d vaarg %ap
	%vd =d mul %vd, d_10
	%acc =d add %acc, %vd
	%i =w add %i, 1
	jmp @loop
@end
	ret %acc
}

# QBE -> QBE variadic calls: register-only, stack-spilled, floats in x regs
export function l $p124_callv() {
@start
	%a =l call $p124_vsum(w 3, ..., l 10, l 20, l 30)
	%b =l call $p124_vsum(w 11, ..., l 1, l 2, l 3, l 4, l 5, l 6, l 7, l 8, l 9, l 10, l 11)
	%c =d call $p124_vdsum(w 9, ..., d d_0.5, d d_1.5, d d_2.5, d d_3.5, d d_4.5, d d_5.5, d d_6.5, d d_7.5, d d_8.5)
	%d =d call $p124_vmix(d d_1, d d_2, w 3, ..., l 5, d d_0.25, l 6, d d_0.5, l 7, d d_0.75)
	%ci =l dtosi %c
	%di =l dtosi %d
	%r =l mul %a, 1000000
	%t =l mul %b, 10000
	%r =l add %r, %t
	%t =l mul %ci, 10
	%r =l add %r, %t
	%r =l add %r, %di
	ret %r
}

# 70 KB frame: probe loop, sub sp, #N, lsl #12 allocation
export function l $p124_big(l %k) {
@start
	%buf =l alloc8 70000
	%p =l add %buf, 69992
	storel %k, %p
	storel %k, %buf
	%q =l add %buf, 40000
	storel 7, %q
	%a =l loadl %p
	%b =l loadl %q
	%c =l loadl %buf
	%r =l add %a, %b
	%r =l add %r, %c
	ret %r
}

# 600 KB frame: probe size through mov / movk x16, many probed pages
export function l $p124_huge(l %k) {
@start
	%buf =l alloc8 600000
	%p =l add %buf, 599992
	storel %k, %p
	%q =l add %buf, 300000
	storel %k, %q
	storel %k, %buf
	%a =l loadl %p
	%b =l loadl %q
	%c =l loadl %buf
	%r =l add %a, %b
	%r =l add %r, %c
	ret %r
}

# 20 MB frame (structure only, never called: larger than any main-thread
# stack): allocation through x16 (mov / movk) beyond `sub sp, #imm, lsl #12`
export function l $p124_giant(l %k) {
@start
	%buf =l alloc8 20000000
	%p =l add %buf, 19999992
	storel %k, %p
	%a =l loadl %p
	ret %a
}

# 1 KB frame: 504 < frame <= 4095, two-step allocation without a probe
export function l $p124_mid(l %k) {
@start
	%buf =l alloc8 1000
	%p =l add %buf, 992
	storel %k, %p
	%a =l loadl %p
	%r =l mul %a, 3
	ret %r
}

# dynamic alloca: epilogue resets sp from x29
export function l $p124_dyn(l %n) {
@start
	%sz =l mul %n, 8
	%buf =l alloc8 %sz
	%i =l copy 0
@loop
	%c =w csltl %i, %n
	jnz %c, @body, @end
@body
	%o =l mul %i, 8
	%p =l add %buf, %o
	storel %i, %p
	%i =l add %i, 1
	jmp @loop
@end
	%o =l sub %n, 1
	%o =l mul %o, 8
	%p =l add %buf, %o
	%r =l loadl %p
	ret %r
}

# every callee-saved register (x19-x28, d8-d15) live across an indirect call
export function l $p124_pressure(l %a, l %b, l %cb) {
@start
	%x1 =l add %a, 1
	%x2 =l add %a, 2
	%x3 =l add %a, 3
	%x4 =l add %a, 4
	%x5 =l add %a, 5
	%x6 =l add %a, 6
	%x7 =l add %a, 7
	%x8 =l add %a, 8
	%x9 =l add %a, 9
	%x10 =l add %a, 10
	%x11 =l add %a, 11
	%x12 =l add %a, 12
	%f0 =d sltof %a
	%f1 =d add %f0, d_1
	%f2 =d add %f0, d_2
	%f3 =d add %f0, d_3
	%f4 =d add %f0, d_4
	%f5 =d add %f0, d_5
	%f6 =d add %f0, d_6
	%f7 =d add %f0, d_7
	%f8 =d add %f0, d_8
	%f9 =d add %f0, d_9
	%y =l call %cb(l %b)
	%s =l add %x1, %x2
	%s =l add %s, %x3
	%s =l add %s, %x4
	%s =l add %s, %x5
	%s =l add %s, %x6
	%s =l add %s, %x7
	%s =l add %s, %x8
	%s =l add %s, %x9
	%s =l add %s, %x10
	%s =l add %s, %x11
	%s =l add %s, %x12
	%s =l add %s, %y
	%g =d add %f1, %f2
	%g =d add %g, %f3
	%g =d add %g, %f4
	%g =d add %g, %f5
	%g =d add %g, %f6
	%g =d add %g, %f7
	%g =d add %g, %f8
	%g =d add %g, %f9
	%gi =l dtosi %g
	%s =l add %s, %gi
	ret %s
}

# jump table (same-section .long table after `br x17`)
export function w $p124_sw(w %x) {
@start
	jtbl %x, @def, @c0, @c1, @c2, @c3, @c4
@c0
	ret 100
@c1
	ret 101
@c2
	ret 102
@c3
	%y =w add %x, 200
	ret %y
@c4
	ret 104
@def
	ret 99
}

# symbol + offset: small (adrp/add :lo12: then add #off) and > 4095
export function l $p124_addr(l %i) {
@start
	%p =l add $p124_tbl, 16
	%a =l loadl %p
	%q =l add $p124_big_tbl, 36000
	%b =l loadl %q
	%q2 =l add $p124_big_tbl, 36016
	%c =l loadl %q2
	%o =l mul %i, 8
	%r0 =l add $p124_tbl, %o
	%d =l loadl %r0
	%s =l add %a, %b
	%s =l add %s, %c
	%s =l add %s, %d
	ret %s
}

# float -> int saturating conversion (fcvtzs is native on ARM64)
export function l $p124_sat(d %x) {
@start
	%r =l dtosi %x
	ret %r
}

# variadic callee whose home area pushes the whole allocation past 4 KB
# (64 + frame + 16 >= 4096 with frame + 16 < 4096): probed from entry sp
export function l $p124_vbig(w %n, ...) {
@start
	%buf =l alloc8 3984
	%ap =l alloc8 32
	vastart %ap
	%e =l add %buf, 3976
	storel 5, %e
	storel 6, %buf
	%acc =l copy 0
	%i =w copy 0
@loop
	%c =w csltw %i, %n
	jnz %c, @body, @end
@body
	%v =l vaarg %ap
	%acc =l add %acc, %v
	%i =w add %i, 1
	jmp @loop
@end
	%x =l loadl %e
	%y =l loadl %buf
	%acc =l add %acc, %x
	%acc =l add %acc, %y
	ret %acc
}

# 7 named gp arguments, then a 16-byte named composite that no longer
# fits (it goes to the stack and closes x0-x7), then variadic ones:
# returns a1+..+a6 + s.x*10 + s.y*100 + 1000*sum(variadic longs)
export function l $p124_vlast(l %a1, l %a2, l %a3, l %a4, l %a5, l %a6, w %n, :s16 %s, ...) {
@start
	%ap =l alloc8 32
	vastart %ap
	%acc =l add %a1, %a2
	%acc =l add %acc, %a3
	%acc =l add %acc, %a4
	%acc =l add %acc, %a5
	%acc =l add %acc, %a6
	%sx =l loadl %s
	%sp =l add %s, 8
	%sy =l loadl %sp
	%t =l mul %sx, 10
	%acc =l add %acc, %t
	%t =l mul %sy, 100
	%acc =l add %acc, %t
	%i =w copy 0
@loop
	%c =w csltw %i, %n
	jnz %c, @body, @end
@body
	%v =l vaarg %ap
	%v =l mul %v, 1000
	%acc =l add %acc, %v
	%i =w add %i, 1
	jmp @loop
@end
	ret %acc
}

# QBE -> QBE calls of the two above
export function l $p124_callv2() {
@start
	%sp =l alloc8 16
	storel 3, %sp
	%sp8 =l add %sp, 8
	storel 4, %sp8
	%a =l call $p124_vlast(l 1, l 2, l 3, l 4, l 5, l 6, w 2, :s16 %sp, ..., l 100, l 200)
	%b =l call $p124_vbig(w 3, ..., l 7, l 8, l 9)
	%r =l mul %b, 1000000
	%r =l add %r, %a
	ret %r
}

# symbol +/- 16 MiB and + 4 TiB: offsets beyond the add-immediate forms
# (each returned address is materialized, never folded)
export function l $p124_bigoff(w %k) {
@start
	%c =w ceqw %k, 0
	jnz %c, @plus, @n1
@n1
	%c1 =w ceqw %k, 1
	jnz %c1, @minus, @huge
@plus
	%p =l add $p124_tbl, 16777216
	ret %p
@minus
	%m =l add $p124_tbl, -16777216
	ret %m
@huge
	%h =l add $p124_tbl, 4398046511104
	ret %h
}
