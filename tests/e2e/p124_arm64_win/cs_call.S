// P124: callee-saved register harness for arm64_win code, assembled as
// COFF (Windows ARM64) or ELF (Linux ARM64: arm64_win's fixed-argument
// convention is plain AAPCS64). No ELF-only or COFF-only directives.
//
// long p124_cs_call(long (*fn)(long, long, long), long a, long b, long c,
//                   unsigned long *bad)
// Loads distinct 64-bit patterns into x19-x28 and d8-d15, calls fn(a, b, c),
// then stores a bit mask of every callee-saved register whose value changed
// (bit 0..9: x19..x28, bit 10..17: d8..d15, bit 18: sp) into *bad.

	.macro pat reg, n
	mov	\reg, #0x\n\n
	movk	\reg, #0xa5a5, lsl #16
	movk	\reg, #0x\n\n, lsl #32
	movk	\reg, #0x5a5a, lsl #48
	.endm

	.macro chkx reg, n, bit
	pat	x10, \n
	cmp	\reg, x10
	cset	x12, ne
	orr	x11, x11, x12, lsl #\bit
	.endm

	.macro chkd reg, n, bit
	pat	x10, \n
	fmov	x13, \reg
	cmp	x13, x10
	cset	x12, ne
	orr	x11, x11, x12, lsl #\bit
	.endm

	.text
	.p2align 2
	.globl	p124_cs_call
p124_cs_call:
	stp	x29, x30, [sp, #-176]!
	mov	x29, sp
	stp	x19, x20, [sp, #16]
	stp	x21, x22, [sp, #32]
	stp	x23, x24, [sp, #48]
	stp	x25, x26, [sp, #64]
	stp	x27, x28, [sp, #80]
	stp	d8, d9, [sp, #96]
	stp	d10, d11, [sp, #112]
	stp	d12, d13, [sp, #128]
	stp	d14, d15, [sp, #144]
	str	x4, [sp, #160]
	mov	x9, x0
	mov	x0, x1
	mov	x1, x2
	mov	x2, x3
	pat	x19, 19
	pat	x20, 20
	pat	x21, 21
	pat	x22, 22
	pat	x23, 23
	pat	x24, 24
	pat	x25, 25
	pat	x26, 26
	pat	x27, 27
	pat	x28, 28
	pat	x10, 08
	fmov	d8, x10
	pat	x10, 09
	fmov	d9, x10
	pat	x10, 10
	fmov	d10, x10
	pat	x10, 11
	fmov	d11, x10
	pat	x10, 12
	fmov	d12, x10
	pat	x10, 13
	fmov	d13, x10
	pat	x10, 14
	fmov	d14, x10
	pat	x10, 15
	fmov	d15, x10
	blr	x9
	mov	x11, #0
	chkx	x19, 19, 0
	chkx	x20, 20, 1
	chkx	x21, 21, 2
	chkx	x22, 22, 3
	chkx	x23, 23, 4
	chkx	x24, 24, 5
	chkx	x25, 25, 6
	chkx	x26, 26, 7
	chkx	x27, 27, 8
	chkx	x28, 28, 9
	chkd	d8, 08, 10
	chkd	d9, 09, 11
	chkd	d10, 10, 12
	chkd	d11, 11, 13
	chkd	d12, 12, 14
	chkd	d13, 13, 15
	chkd	d14, 14, 16
	chkd	d15, 15, 17
	mov	x13, sp
	cmp	x13, x29
	cset	x12, ne
	orr	x11, x11, x12, lsl #18
	ldr	x4, [sp, #160]
	str	x11, [x4]
	ldp	x19, x20, [sp, #16]
	ldp	x21, x22, [sp, #32]
	ldp	x23, x24, [sp, #48]
	ldp	x25, x26, [sp, #64]
	ldp	x27, x28, [sp, #80]
	ldp	d8, d9, [sp, #96]
	ldp	d10, d11, [sp, #112]
	ldp	d12, d13, [sp, #128]
	ldp	d14, d15, [sp, #144]
	ldp	x29, x30, [sp], #176
	ret
