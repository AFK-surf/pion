#include "../all.h"

typedef struct Amd64Op Amd64Op;

enum Amd64Reg {
	RAX = RXX+1, /* caller-save */
	RCX,  /* caller-save */
	RDX,  /* caller-save */
	RSI,  /* caller-save on sysv, callee-save on win */
	RDI,  /* caller-save on sysv, callee-save on win */
	R8,  /* caller-save */
	R9,  /* caller-save */
	R10,  /* caller-save */
	R11,  /* caller-save */

	RBX, /* callee-save */
	R12,
	R13,
	R14,
	R15,

	RBP, /* globally live */
	RSP,

	XMM0, /* sse */
	XMM1,
	XMM2,
	XMM3,
	XMM4,
	XMM5,
	XMM6,
	XMM7,
	XMM8,
	XMM9,
	XMM10,
	XMM11,
	XMM12,
	XMM13,
	XMM14,
	XMM15,

	NFPR = XMM14 - XMM0 + 1, /* reserve XMM15 */
	NGPR = RSP - RAX + 1,
	NFPS = NFPR,

	NGPS_SYSV = R11 - RAX + 1,
	NCLR_SYSV = R15 - RBX + 1,

	NGPS_WIN = R11 - RAX + 1 - 2,  /* -2 for RDI/RDI */
	NCLR_WIN = R15 - RBX + 1 + 2,  /* +2 for RDI/RDI */
	/* Microsoft x64: xmm0..xmm5 are volatile, xmm6..xmm15 are
	 * nonvolatile (all 128 bits) */
	NFPS_WIN = XMM5 - XMM0 + 1,
	NXMM_WIN = XMM15 - XMM6 + 1,
};
MAKESURE(reg_not_tmp, XMM15 < (int)Tmp0);

struct Amd64Op {
	char nmem;
	char zflag;
	char lflag;
};

/* Isolated conversions do not justify an extra instruction on all CPUs.
 * A group of conversions can repeatedly merge unused destination lanes.
 * Used by amd64_sysv (text and ELF) only; amd64_win keeps its scalar
 * conversions unchanged (its prologue saves the nonvolatile xmm6..xmm15
 * it writes, see amd64_winabi_emitfn). */
static inline int
amd64_grouped_cvt(const Blk *b)
{
	uint count = 0;

	for (uint n = 0; n < b->nins; n++)
		if (b->ins[n].op == Oswtof || b->ins[n].op == Osltof)
			if (++count == 2)
				return 1;
	return 0;
}

/* Only trust real word writes (including 32-bit divl/idivl zero-extending
 * RAX/RDX). Stop at calls, swaps, or any other op outside this subset. */
static inline int
amd64_table_word(const Blk *b)
{
	Ref idx = b->jmp.arg;

	if (!isreg(idx) || req(idx, TMP(R11)) || req(idx, TMP(RSP)))
		return 0;
	for (uint n = b->nins; n; n--) {
		const Ins *i = &b->ins[n-1];
		switch (i->op) {
		case Onop: case Odbgloc:
			continue;
		case Oloaduw: case Oloadvuw: case Oloadub: case Oloaduh: case Oloadvuh:
		case Oextuw: case Oextub: case Oextuh:
			if (req(i->to, idx))
				return 1;
			break;
		case Ocopy:
			if (req(i->to, i->arg[0]))
				continue;
			if (req(i->to, idx))
				return i->cls == Kw && !req(i->arg[0], R);
			break;
		case Oload: case Oloadsw:
		case Oadd: case Osub: case Oand: case Oor: case Oxor:
			if (req(i->to, idx))
				return i->cls == Kw;
			break;
		case Oxdiv: case Oxidiv:
			if (req(idx, TMP(RAX)) || req(idx, TMP(RDX)))
				return i->cls == Kw;
			return 0;
		default:
			return 0;
		}
	}
	return 0;
}

static inline uint32_t
amd64_gpr_bit(int r)
{
	if (r >= RAX && r <= R15 && r != RSP)
		return 1u << (r - RAX);
	return 0u;
}

/* Tracks GPRs whose upper 32 bits are guaranteed zero by a preceding instruction
 * in the current basic block, allowing redundant same-register Oextuw (movl r,r)
 * elision. */
static inline uint32_t
amd64_w32_update(const Ins *i, uint32_t mask, const Fn *fn)
{
	if (i->op == Onop || i->op == Odbgloc)
		return mask;
	if (i->op == Ocopy && (req(i->to, i->arg[0]) || req(i->arg[0], R)))
		return mask;
	if (i->op == Ocall)
		return 0u;
	if (i->op == Oswap) {
		if (isreg(i->arg[0]))
			mask &= ~amd64_gpr_bit(i->arg[0].val);
		if (isreg(i->arg[1]))
			mask &= ~amd64_gpr_bit(i->arg[1].val);
		return mask;
	}
	if (i->op == Osign)
		mask &= ~amd64_gpr_bit(RDX);
	if (i->op == Oxdiv || i->op == Oxidiv || i->op == Oximul || i->op == Oxmul
	|| i->op == Odiv || i->op == Oudiv || i->op == Orem || i->op == Ourem)
		mask &= ~(amd64_gpr_bit(RAX) | amd64_gpr_bit(RDX));
	if (!isreg(i->to))
		return mask;
	uint32_t bit = amd64_gpr_bit(i->to.val);
	if (!bit)
		return mask;
	switch (i->op) {
	case Oloadub:
	case Oloaduh:
	case Oloadvuh:
	case Oloaduw:
	case Oloadvuw:
	case Oextub:
	case Oextuh:
	case Oextuw:
		return mask | bit;
	case Oadd:
	case Osub:
	case Oneg:
	case Obswap:
	case Oand:
	case Oor:
	case Oxor:
	case Omul:
	case Oload:
	case Oloadsw:
	case Ostosi:
	case Odtosi:
	case Ocopy:
		return i->cls == Kw ? (mask | bit) : (mask & ~bit);
	case Oshl:
	case Oshr:
	case Osar:
	case Oror:
		if (i->cls == Kw && rtype(i->arg[1]) == RCon) {
			const Con *c = &fn->con[i->arg[1].val];
			if (c->type == CBits && (c->bits.i & 31) != 0)
				return mask | bit;
		}
		return mask & ~bit;
	default:
		if (INRANGE(i->op, Oflag, Oflag1))
			return mask | bit;
		return mask & ~bit;
	}
}

/* targ.c */
extern Amd64Op amd64_op[];

/* sysv.c (abi) */
extern int amd64_sysv_rsave[];
extern int amd64_sysv_rclob[];
bits amd64_sysv_retregs(Ref, int[2]);
bits amd64_sysv_argregs(Ref, int[2]);
void amd64_sysv_abi(Fn *);

/* winabi.c */
extern int amd64_winabi_rsave[];
extern int amd64_winabi_rclob[];
/* amd64_win: %rbp, when it is the frame register, is %rsp + WinFpOff after
 * the prologue, so one-byte displacements reach the slots 0..239. A multiple
 * of 16, at most 240 (UNWIND_INFO.FrameOffset). */
enum { WinFpOff = 112 };
int amd64_winabi_rbp(Fn *, int64_t);
extern int amd64_winabi_xclob[];
bits amd64_winabi_retregs(Ref, int[2]);
bits amd64_winabi_argregs(Ref, int[2]);
void amd64_winabi_abi(Fn *);

/* isel.c */
void amd64_isel(Fn *);

/* emit.c */
void amd64_sysv_emitfn(Fn *, FILE *);
void amd64_winabi_emitfn(Fn *, FILE *);
void amd64_share_zero_stores(Fn *);
int amd64_gpcopy(Ins *);
Ins *amd64_lastcopy(Ins *, Ins *, Ins *);
int amd64_moveback(Ins *, Ins *, Ins *);
Ins *amd64_rcstub(Fn *, Ins *, Ins *, Ins *, char *);
int amd64_flags_dead_before(Ins *, int);
int amd64_winabi_uses_xmm15(Fn *);

/* Does the SysV function keep %rbp as its frame pointer? emit.c and
 * elf.c must agree byte for byte. Besides a leaf, a function whose
 * every call is a tail call (see qbe_tailplan) and that has no stack
 * slot and no callee-saved register sets up nothing: its tail jumps
 * leave with %rsp as it came in. */
static inline int
amd64_sysv_rbp(Fn *fn, TailPlan *tp)
{
	int k;

	if (fn->vararg || fn->dynalloc)
		return 1;
	if (fn->leaf)
		return 0;
	if (tp->nkeep || fn->slot)
		return 1;
	for (k=0; k<NCLR_SYSV; k++)
		if (fn->reg & BIT(amd64_sysv_rclob[k]))
			return 1;
	return !qbe_noslot(fn, -1);
}

/* Bytes for qbe_tailplan: the epilogue pops the callee-saved registers
 * (%rbx 1 byte, %r12-%r15 2) and leaves; with no slot and none of them,
 * a function whose every call is a tail call has no epilogue at all. */
static inline void
amd64_sysv_tailcost(Fn *fn, TailCost *c)
{
	int k, e;

	e = 1;
	for (k=0; k<NCLR_SYSV; k++)
		if (fn->reg & BIT(amd64_sysv_rclob[k]))
			e += amd64_sysv_rclob[k] == RBX ? 1 : 2;
	c->call = c->jump = 5;
	c->br = 2;
	c->ret = 1;
	c->epi = e;
	c->epi0 = !fn->vararg && !fn->dynalloc && !fn->slot && e == 1
		&& qbe_noslot(fn, -1) ? 0 : e;
}
