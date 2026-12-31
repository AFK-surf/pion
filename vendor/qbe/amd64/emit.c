#include "all.h"


typedef struct E E;

struct E {
	FILE *f;
	Fn *fn;
	int fp;
	uint64_t fsz;
	int nclob;
	int grouped_cvt;
	bits xmm_save; /* amd64_win: nonvolatile xmm6..xmm15 to save */
	int nxmm;
	uint64_t locsz; /* amd64_win: bytes of the local slot area */
	int framed; /* amd64_win: has a prologue (and unwind info) */
};

#define CMP(X) \
	X(Ciule,      "be", "a") \
	X(Ciult,      "b", "ae") \
	X(Cisle,      "le", "g") \
	X(Cislt,      "l", "ge") \
	X(Cisgt,      "g", "le") \
	X(Cisge,      "ge", "l") \
	X(Ciugt,      "a", "be") \
	X(Ciuge,      "ae", "b") \
	X(Cieq,       "z", "nz") \
	X(Cine,       "nz", "z") \
	X(NCmpI+Cfle, "?" , "?") \
	X(NCmpI+Cflt, "?",  "?") \
	X(NCmpI+Cfgt, "a", "be") \
	X(NCmpI+Cfge, "ae", "b") \
	X(NCmpI+Cfo,  "np", "p") \
	X(NCmpI+Cfuo, "p", "np")

enum {
	SLong = 0,
	SWord = 1,
	SShort = 2,
	SByte = 3,

	Ki = -1, /* matches Kw and Kl */
	Ka = -2, /* matches all classes */
};

/* Instruction format strings:
 *
 * if the format string starts with -, the instruction
 * is assumed to be 3-address and is put in 2-address
 * mode using an extra mov if necessary
 *
 * if the format string starts with +, the same as the
 * above applies, but commutativity is also assumed
 *
 * %k  is used to set the class of the instruction,
 *     it'll expand to "l", "q", "ss", "sd", depending
 *     on the instruction class
 * %0  designates the first argument
 * %1  designates the second argument
 * %=  designates the result
 *
 * if %k is not used, a prefix to 0, 1, or = must be
 * added, it can be:
 *   M - memory reference
 *   L - long  (64 bits)
 *   W - word  (32 bits)
 *   H - short (16 bits)
 *   B - byte  (8 bits)
 *   S - single precision float
 *   D - double precision float
 */
static struct {
	short op;
	short cls;
	char *fmt;
} omap[] = {
	{ Oadd,     Ka, "+add%k %1, %=" },
	{ Osub,     Ka, "-sub%k %1, %=" },
	{ Oand,     Ki, "+and%k %1, %=" },
	{ Oor,      Ki, "+or%k %1, %=" },
	{ Oxor,     Ki, "+xor%k %1, %=" },
	{ Osar,     Ki, "-sar%k %B1, %=" },
	{ Oshr,     Ki, "-shr%k %B1, %=" },
	{ Oshl,     Ki, "-shl%k %B1, %=" },
	{ Oror,     Ki, "-ror%k %B1, %=" },
	{ Omul,     Ki, "+imul%k %1, %=" },
	{ Omul,     Ks, "+mulss %1, %=" },
	{ Omul,     Kd, "+mulsd %1, %=" },
	{ Odiv,     Ka, "-div%k %1, %=" },
	{ Ostorel,  Ka, "movq %L0, %M1" },
	{ Ostorew,  Ka, "movl %W0, %M1" },
	{ Ostorevw, Ka, "movl %W0, %M1" },
	{ Ostoreh,  Ka, "movw %H0, %M1" },
	{ Ostorevh, Ka, "movw %H0, %M1" },
	{ Ostoreb,  Ka, "movb %B0, %M1" },
	{ Ostores,  Ka, "movss %S0, %M1" },
	{ Ostored,  Ka, "movsd %D0, %M1" },
	{ Oload,    Ka, "mov%k %M0, %=" },
	{ Oloadsw,  Kl, "movslq %M0, %L=" },
	{ Oloadsw,  Kw, "movl %M0, %W=" },
	{ Oloaduw,  Ki, "movl %M0, %W=" },
	{ Oloadvuw, Ki, "movl %M0, %W=" },
	{ Oloadsh,  Ki, "movsw%k %M0, %=" },
	{ Oloaduh,  Ki, "movzw%k %M0, %=" },
	{ Oloadvuh, Ki, "movzw%k %M0, %=" },
	{ Oloadsb,  Ki, "movsb%k %M0, %=" },
	{ Oloadub,  Ki, "movzb%k %M0, %=" },
	{ Oextsw,   Kl, "movslq %W0, %L=" },
	{ Oextuw,   Kl, "movl %W0, %W=" },
	{ Oextsh,   Ki, "movsw%k %H0, %=" },
	{ Oextuh,   Ki, "movzw%k %H0, %=" },
	{ Oextsb,   Ki, "movsb%k %B0, %=" },
	{ Oextub,   Ki, "movzb%k %B0, %=" },

	{ Oexts,    Kd, "cvtss2sd %0, %=" },
	{ Otruncd,  Ks, "cvtsd2ss %0, %=" },
	{ Osqrt,    Ks, "sqrtss %0, %=" },
	{ Osqrt,    Kd, "sqrtsd %0, %=" },
	{ Ostosi,   Ki, "cvttss2si%k %0, %=" },
	{ Odtosi,   Ki, "cvttsd2si%k %0, %=" },
	{ Oswtof,   Ka, "cvtsi2%kl %W0, %=" },
	{ Osltof,   Ka, "cvtsi2%kq %L0, %=" },
	{ Ocast,    Ki, "movq %D0, %L=" },
	{ Ocast,    Ka, "movq %L0, %D=" },

	{ Oaddr,    Ki, "lea%k %M0, %=" },
	{ Oswap,    Ki, "xchg%k %0, %1" },
	{ Osign,    Kl, "cqto" },
	{ Osign,    Kw, "cltd" },
	{ Oxdiv,    Ki, "div%k %0" },
	{ Oxidiv,   Ki, "idiv%k %0" },
	{ Oximul,   Ki, "imul%k %0" },
	{ Oxmul,    Ki, "mul%k %0" },
	{ Oxbsf,    Ki, "bsf%k %0, %=" },
	{ Oxbsr,    Ki, "bsr%k %0, %=" },
	{ Oxcmp,    Ks, "ucomiss %S0, %S1" },
	{ Oxcmp,    Kd, "ucomisd %D0, %D1" },
	{ Oxcmp,    Ki, "cmp%k %0, %1" },
	{ Oxtest,   Ki, "test%k %0, %1" },
#define X(c, s, _) \
	{ Oflag+c,  Ki, "set" s " %B=\n\tmovzb%k %B=, %=" },
	CMP(X)
#undef X
	{ Oflagfeq, Ki, "setz %B=\n\tmovzb%k %B=, %=" },
	{ Oflagfne, Ki, "setnz %B=\n\tmovzb%k %B=, %=" },
	{ NOp, 0, 0 }
};

static char cmov[][2][16] = {
#define X(c, s0, s1) \
	[c] = { \
		"cmov" s0 " %0, %=", \
		"cmov" s1 " %1, %=", \
	},
	CMP(X)
#undef X
};

static char *rname[][4] = {
	[RAX] = {"rax", "eax", "ax", "al"},
	[RBX] = {"rbx", "ebx", "bx", "bl"},
	[RCX] = {"rcx", "ecx", "cx", "cl"},
	[RDX] = {"rdx", "edx", "dx", "dl"},
	[RSI] = {"rsi", "esi", "si", "sil"},
	[RDI] = {"rdi", "edi", "di", "dil"},
	[RBP] = {"rbp", "ebp", "bp", "bpl"},
	[RSP] = {"rsp", "esp", "sp", "spl"},
	[R8 ] = {"r8" , "r8d", "r8w", "r8b"},
	[R9 ] = {"r9" , "r9d", "r9w", "r9b"},
	[R10] = {"r10", "r10d", "r10w", "r10b"},
	[R11] = {"r11", "r11d", "r11w", "r11b"},
	[R12] = {"r12", "r12d", "r12w", "r12b"},
	[R13] = {"r13", "r13d", "r13w", "r13b"},
	[R14] = {"r14", "r14d", "r14w", "r14b"},
	[R15] = {"r15", "r15d", "r15w", "r15b"},
};


static int64_t
slot(Ref r, E *e)
{
	int64_t s;

	s = rsval(r);
	assert(s <= e->fn->slot);
	/* specific to NAlign == 3 */
	if (T.windows) {
		/* amd64_win (winabi_framesz): the slots start at %rsp, and
		 * the caller's area (s < 0, -2 is the return address) is
		 * past the frame, the pushed GPRs and the saved %rbp. */
		s = s >= 0 ? 4LL * s : 4LL * -s - 8LL + (int64_t)e->fsz
			+ 8LL * ((int64_t)e->nclob + (e->fp == RBP));
		return e->fp == RBP ? s - WinFpOff : s;
	}
	if (s < 0) {
		if (e->fp == RSP)
			return 4LL * -s - 8LL + (int64_t)e->fsz + (int64_t)e->nclob * 8LL;
		else
			return 4LL * -s;
	}
	else if (e->fp == RSP)
		return 4LL * s + (int64_t)e->nclob * 8LL;
	else if (e->fn->vararg)
		return -176LL + -4LL * ((int64_t)e->fn->slot - s);
	else
		return -4LL * ((int64_t)e->fn->slot - s);
}

static void
emitcon(Con *con, E *e, int is_call)
{
	char *p, *l;

	switch (con->type) {
	case CAddr:
		l = str(con->sym.id);
		p = l[0] == '"' ? "" : T.assym;
		if (con->sym.type == SThr) {
			assert(!T.apple);
			fprintf(e->f, "%%fs:%s%s@tpoff", p, l);
		} else if (con->sym.type == SPriv) {
			fprintf(e->f, "%df", 990001 + amd64_fp_priv_id(l));
		} else {
			assert((con->sym.type & ~SExt) == SGlo);
			if (!is_call)
				pe_addrsig_sym(l);
			fprintf(e->f, "%s%s", p, l);
		}
		if (con->bits.i)
			fprintf(e->f, "%+"PRId64, con->bits.i);
		break;
	case CBits:
		fprintf(e->f, "%"PRId64, con->bits.i);
		break;
	default:
		die("unreachable");
	}
}

static char *
regtoa(int reg, int sz)
{
	static char buf[6];

	assert(reg <= XMM15);
	if (reg >= XMM0) {
		sprintf(buf, "xmm%d", reg-XMM0);
		return buf;
	} else
		return rname[reg][sz];
}

static Ref
getarg(char c, Ins *i)
{
	switch (c) {
	case '0':
		return i->arg[0];
	case '1':
		return i->arg[1];
	case '=':
		return i->to;
	default:
		die("invalid arg letter %c", c);
	}
}

static void emitins(Ins, E *);

static void
emitcopy(Ref r1, Ref r2, int k, E *e)
{
	Ins icp;

	icp.op = Ocopy;
	icp.arg[0] = r2;
	icp.to = r1;
	icp.cls = k;
	emitins(icp, e);
}

static void
emitf(char *s, Ins *i, E *e)
{
	static char clstoa[][3] = {"l", "q", "ss", "sd"};
	char c;
	int sz;
	Ref ref;
	Mem *m;
	Con off;

	switch (*s) {
	case '+':
		if (req(i->arg[1], i->to)) {
			ref = i->arg[0];
			i->arg[0] = i->arg[1];
			i->arg[1] = ref;
		}
		/* fall through */
	case '-':
		assert((!req(i->arg[1], i->to) || req(i->arg[0], i->to)) &&
			"cannot convert to 2-address");
		emitcopy(i->to, i->arg[0], i->cls, e);
		s++;
		break;
	}

	fputc('\t', e->f);
Next:
	while ((c = *s++) != '%')
		if (!c) {
			fputc('\n', e->f);
			return;
		} else
			fputc(c, e->f);
	switch ((c = *s++)) {
	case '%':
		fputc('%', e->f);
		break;
	case 'k':
		fputs(clstoa[i->cls], e->f);
		break;
	case '0':
	case '1':
	case '=':
		sz = KWIDE(i->cls) ? SLong : SWord;
		s--;
		goto Ref;
	case 'D':
	case 'S':
		sz = SLong; /* does not matter for floats */
	Ref:
		c = *s++;
		ref = getarg(c, i);
		switch (rtype(ref)) {
		case RTmp:
			assert(isreg(ref));
			fprintf(e->f, "%%%s", regtoa(ref.val, sz));
			break;
		case RSlot: {
			int64_t so = slot(ref, e);
			if (so < INT32_MIN || so > INT32_MAX)
				die("amd64 emit: stack slot displacement out of disp32 range");
			fprintf(e->f, "%"PRId64"(%%%s)",
				so,
				regtoa(e->fp, SLong)
			);
			break;
		}
		case RMem:
		Mem:
			m = &e->fn->mem[ref.val];
			if (rtype(m->base) == RSlot) {
				int64_t so = slot(m->base, e);
				int64_t cur = (m->offset.type == CUndef) ? 0 : m->offset.bits.i;
				if (so < INT32_MIN || so > INT32_MAX
				|| cur < INT32_MIN || cur > INT32_MAX
				|| cur + so < INT32_MIN || cur + so > INT32_MAX)
					die("amd64 emit: stack displacement out of disp32 range");
				off.type = CBits;
				off.bits.i = so;
				addcon(&m->offset, &off, 1);
				m->base = TMP(e->fp);
			}
			if (m->offset.type != CUndef)
				emitcon(&m->offset, e, 0);
			fputc('(', e->f);
			if (!req(m->base, R))
				fprintf(e->f, "%%%s",
					regtoa(m->base.val, SLong)
				);
			else if (m->offset.type == CAddr)
				fprintf(e->f, "%%rip");
			if (!req(m->index, R))
				fprintf(e->f, ", %%%s, %d",
					regtoa(m->index.val, SLong),
					m->scale
				);
			fputc(')', e->f);
			break;
		case RCon:
			fputc('$', e->f);
			if (sz == SByte
			&& e->fn->con[ref.val].type == CBits)
				/* x86 masks shift counts; match elf.c */
				fprintf(e->f, "%d",
					(int)(e->fn->con[ref.val].bits.i & 0xff));
			else
				emitcon(&e->fn->con[ref.val], e, 0);
			break;
		default:
			die("unreachable");
		}
		break;
	case 'L':
		sz = SLong;
		goto Ref;
	case 'W':
		sz = SWord;
		goto Ref;
	case 'H':
		sz = SShort;
		goto Ref;
	case 'B':
		sz = SByte;
		goto Ref;
	case 'M':
		c = *s++;
		ref = getarg(c, i);
		switch (rtype(ref)) {
		case RMem:
			goto Mem;
		case RSlot: {
			int64_t so = slot(ref, e);
			if (so < INT32_MIN || so > INT32_MAX)
				die("amd64 emit: stack slot displacement out of disp32 range");
			fprintf(e->f, "%"PRId64"(%%%s)",
				so,
				regtoa(e->fp, SLong)
			);
			break;
		}
		case RCon:
			off = e->fn->con[ref.val];
			emitcon(&off, e, 0);
			if (off.type == CAddr)
			if (off.sym.type != SThr)
				fprintf(e->f, "(%%rip)");
			break;
		case RTmp:
			assert(isreg(ref));
			fprintf(e->f, "(%%%s)", regtoa(ref.val, SLong));
			break;
		default:
			die("unreachable");
		}
		break;
	default:
		die("invalid format specifier %%%c", c);
	}
	goto Next;
}

static bits negmask[4] = {
	[Ks] = 0x80000000,
	[Kd] = 0x8000000000000000,
};

static void
emitins(Ins i, E *e)
{
	Ref r;
	int64_t val;
	int o, t0;
	Ins ineg;
	Con *con;
	char *sym;

	switch (i.op) {
	default:
		if (isxsel(i.op))
			goto case_Oxsel;
	Table:
		/* most instructions are just pulled out of
		 * the table omap[], some special cases are
		 * detailed below */
		for (o=0;; o++) {
			/* this linear search should really be a binary
			 * search */
			if (omap[o].op == NOp)
				die("no match for %s(%c)",
					optab[i.op].name, "wlsd"[i.cls]);
			if (omap[o].op == i.op)
			if (omap[o].cls == i.cls
			|| (omap[o].cls == Ki && KBASE(i.cls) == 0)
			|| (omap[o].cls == Ka))
				break;
		}
		emitf(omap[o].fmt, &i, e);
		break;
	case Onop:
		/* just do nothing for nops, they are inserted
		 * by some passes */
		break;
	case Oswtof:
	case Osltof:
		/* Scalar SSE conversion merges the unused upper lanes
		 * (grouped_cvt is never set by amd64_winabi_emitfn). */
		if (e->grouped_cvt)
			emitf("xorps %=, %=", &i, e);
		goto Table;
	case Omul:
		/* here, we try to use the 3-addresss form
		 * of multiplication when possible */
		if (rtype(i.arg[1]) == RCon) {
			r = i.arg[0];
			i.arg[0] = i.arg[1];
			i.arg[1] = r;
		}
		if (KBASE(i.cls) == 0 /* only available for ints */
		&& rtype(i.arg[0]) == RCon
		&& rtype(i.arg[1]) == RTmp) {
			emitf("imul%k %0, %1, %=", &i, e);
			break;
		}
		goto Table;
	case Osub:
		/* we have to use the negation trick to handle
		 * some 3-address subtractions */
		if (req(i.to, i.arg[1]) && !req(i.arg[0], i.to)) {
			ineg = (Ins){Oneg, i.cls, i.to, {i.to}};
			emitins(ineg, e);
			emitf("add%k %0, %=", &i, e);
			break;
		}
		goto Table;
	case Obswap:
		/* bswap is 2-address: copy the source first, so a
		 * source register still live after it is untouched. */
		assert(isreg(i.to));
		if (!req(i.to, i.arg[0]))
			emitcopy(i.to, i.arg[0], i.cls, e);
		emitf("bswap%k %=", &i, e);
		break;
	case Oneg:
		if (!req(i.to, i.arg[0]))
			emitcopy(i.to, i.arg[0], i.cls, e);
		if (KBASE(i.cls) == 0)
			emitf("neg%k %=", &i, e);
		else
			fprintf(e->f,
				"\txorp%c %sfp%d(%%rip), %%%s\n",
				"xxsd"[i.cls],
				T.asloc,
				stashbits(negmask[i.cls], 16),
				regtoa(i.to.val, SLong)
			);
		break;
	case Odiv:
		/* use xmm15 to adjust the instruction when the
		 * conversion to 2-address in emitf() would fail */
		if (req(i.to, i.arg[1])) {
			i.arg[1] = TMP(XMM0+15);
			emitcopy(i.arg[1], i.to, i.cls, e);
			emitcopy(i.to, i.arg[0], i.cls, e);
			i.arg[0] = i.to;
		}
		goto Table;
	case Ocopy:
		/* copies are used for many things; see my note
		 * to understand how to load big constants:
		 * https://c9x.me/notes/2015-09-19.html */
		assert(rtype(i.to) != RMem);
		if (req(i.to, R) || req(i.arg[0], R))
			break;
		if (req(i.to, i.arg[0]))
			break;
		/* A register copy only has a live scalar low lane. amd64_win
		 * keeps the scalar low-lane move (its prologue saves the
		 * nonvolatile xmm6..xmm15 it writes, all 128 bits). */
		if (!T.windows && KBASE(i.cls) && isreg(i.to) && isreg(i.arg[0])) {
			emitf("movaps %0, %=", &i, e);
			break;
		}
		t0 = rtype(i.arg[0]);
		if (KBASE(i.cls) && t0 == RCon) {
			con = &e->fn->con[i.arg[0].val];
			assert(con->type == CBits
				&& (i.cls == Kd ? con->bits.i == 0
				                : (uint32_t)con->bits.i == 0));
			if (isreg(i.to)) {
				emitf("xorps %=, %=", &i, e);
			} else {
				assert(rtype(i.to) == RSlot);
				emitf(i.cls == Kd ? "movq $0, %=" : "movl $0, %=", &i, e);
			}
			break;
		}
		if (i.cls == Kl
		&& t0 == RCon
		&& e->fn->con[i.arg[0].val].type == CBits) {
			val = e->fn->con[i.arg[0].val].bits.i;
			if (isreg(i.to))
			if (val >= 0 && val <= UINT32_MAX) {
				emitf("movl %W0, %W=", &i, e);
				break;
			}
			if (rtype(i.to) == RSlot)
			if (val < INT32_MIN || val > INT32_MAX) {
				emitf("movl %0, %=", &i, e);
				emitf("movl %0>>32, 4+%=", &i, e);
				break;
			}
		}
		if (isreg(i.to)
		&& t0 == RCon
		&& e->fn->con[i.arg[0].val].type == CAddr) {
			emitf("lea%k %M0, %=", &i, e);
			break;
		}
		if (rtype(i.to) == RSlot
		&& (t0 == RSlot || t0 == RMem)) {
			i.cls = KWIDE(i.cls) ? Kd : Ks;
			i.arg[1] = TMP(XMM0+15);
			emitf("mov%k %0, %1", &i, e);
			emitf("mov%k %1, %=", &i, e);
			break;
		}
		/* conveniently, the assembler knows if it
		 * should use movabsq when reading movq */
		emitf("mov%k %0, %=", &i, e);
		break;
	case Oaddr:
		if (rtype(i.arg[0]) != RCon)
			goto Table;
		con = &e->fn->con[i.arg[0].val];
		assert(isreg(i.to) && con->type == CAddr);
		sym = str(con->sym.id);
		if (T.apple && (con->sym.type & SThr)) {
			fprintf(e->f,
				"\tmovq %s%s@tlvp(%%rip), %%%s\n",
				sym[0] == '"' ? "" : T.assym, sym,
				regtoa(i.to.val, SLong));
			break;
		}
		if (T.windows && con->sym.type != SGlo)
			die("extern/thread unsupported on amd64_win");
		switch (con->sym.type) {
		case SThr:
			/* derive the symbol address from the TCB
			 * address at offset 0 of %fs */
			emitf("movq %%fs:0, %L=", &i, e);
			fprintf(e->f, "\tleaq %s%s@tpoff",
				sym[0] == '"' ? "" : T.assym, sym);
			if (con->bits.i)
				fprintf(e->f, "%+"PRId64,
					con->bits.i);
			fprintf(e->f, "(%%%s), %%%s\n",
				regtoa(i.to.val, SLong),
				regtoa(i.to.val, SLong));
			break;
		case SExtThr:
			/* initial-exec TLS: load offset from
			 * GOT, add to thread-base register */
			assert(!con->bits.i);
			emitf("movq %%fs:0, %L=", &i, e);
			fprintf(e->f,
				"\taddq %s%s@gottpoff(%%rip), %%%s\n",
				sym[0] == '"' ? "" : T.assym, sym,
				regtoa(i.to.val, SLong));
			break;
		case SExt:
			/* load address from the GOT */
			assert(!con->bits.i);
			fprintf(e->f,
				"\tmovq %s%s@gotpcrel(%%rip), %%%s\n",
				sym[0] == '"' ? "" : T.assym, sym,
				regtoa(i.to.val, SLong));
			break;
		default:
			goto Table;
		}
		break;
	case Oxcmp:
		if (!KBASE(i.cls) && rtype(i.arg[0]) == RCon && isreg(i.arg[1])
		&& i.arg[1].val < XMM0) {
			con = &e->fn->con[i.arg[0].val];
			if (con->type == CBits
			&& (KWIDE(i.cls) ? con->bits.i
				: (int64_t)(int32_t)(uint32_t)con->bits.i) == 0) {
				emitf("test%k %1, %1", &i, e);
				break;
			}
		}
		goto Table;
	case Oxtest:
		if (rtype(i.arg[0]) == RCon) {
			con = &e->fn->con[i.arg[0].val];
			if (con->type == CBits) {
				val = KWIDE(i.cls) ? con->bits.i
					: (int64_t)(int32_t)(uint32_t)con->bits.i;
				if (val >= 0 && val <= 0x7f) {
					emitf("testb %B0, %B1", &i, e);
					break;
				}
			}
		}
		goto Table;
	case Ocall:
		/* calls simply have a weird syntax in AT&T
		 * assembly... */
		switch (rtype(i.arg[0])) {
		case RCon:
			con = &e->fn->con[i.arg[0].val];
			fprintf(e->f, "\tcallq ");
			emitcon(con, e, 1);
			if (con->type == CAddr
			&& (con->sym.type & SExt)
			&& !T.apple)
				fprintf(e->f, "@plt");
			fprintf(e->f, "\n");
			break;
		case RTmp:
			emitf("callq *%L0", &i, e);
			break;
		default:
			die("invalid call argument");
		}
		break;
	case Osalloc:
		/* there is no good reason why this is here
		 * maybe we should split Osalloc in 2 different
		 * instructions depending on the result
		 */
		assert(e->fp == RBP);
		emitf("subq %L0, %%rsp", &i, e);
		if (!req(i.to, R))
			emitcopy(i.to, TMP(RSP), Kl, e);
		break;
	case Oswap:
		if (!isreg(i.arg[0]) || !isreg(i.arg[1]))
			die("amd64: invalid Oswap operand");
		if (KBASE(i.cls) == 0)
			goto Table;
		/* for floats, there is no swap instruction
		 * so we use xmm15 as a temporary
		 */
		emitcopy(TMP(XMM0+15), i.arg[0], i.cls, e);
		emitcopy(i.arg[0], i.arg[1], i.cls, e);
		emitcopy(i.arg[1], TMP(XMM0+15), i.cls, e);
		break;
	case Odbgloc:
		emitdbgloc(i.arg[0].val, i.arg[1].val, e->f);
		break;
	case_Oxsel:
		if (req(i.to, i.arg[1]))
			emitf(cmov[i.op-Oxsel][0], &i, e);
		else {
			if (!req(i.to, i.arg[0]))
				emitf("mov %0, %=", &i, e);
			emitf(cmov[i.op-Oxsel][1], &i, e);
		}
		break;
	}
}

/* Intrablock arithmetic-FLAGS liveness matching amd64/elf.c and
 * tests/lean/proofs/QbeX86ZeroLea.lean. */
static int
flags_dead_before(Ins *i, int after)
{
	switch (i->op) {
	case Ocall: case Oxcmp: case Oxtest:
		return 1;
	case Oadd: case Osub: case Oand: case Oor: case Oxor:
		return !KBASE(i->cls) || after;
	case Onop: case Odbgloc: case Ocopy: case Oaddr:
	case Ocast: case Oswap: case Oswtof: case Osltof:
	case Ostosi: case Odtosi: case Oexts: case Otruncd: case Osqrt:
		return after;
	default:
		return (isload(i->op) || isstore(i->op) || isvload(i->op) || isvstore(i->op) || isext(i->op)) ? after : 0;
	}
}

static int
emit_zero_idiom(Ins *i, E *e)
{
	Con *c;

	if (i->op != Ocopy || KBASE(i->cls) || req(i->to, R) || !isreg(i->to)
	|| i->to.val >= XMM0 || rtype(i->arg[0]) != RCon)
		return 0;
	c = &e->fn->con[i->arg[0].val];
	if (c->type != CBits || c->bits.i != 0)
		return 0;
	fprintf(e->f, "\txorl %%%s, %%%s\n",
		rname[i->to.val][SWord], rname[i->to.val][SWord]);
	return 1;
}

static int
emit_lea_add(Ins *i, E *e)
{
	Ref a, v;
	int64_t disp;
	int sz;

	if (i->op != Oadd || KBASE(i->cls) || req(i->to, R) || !isreg(i->to)
	|| i->to.val >= XMM0 || req(i->to, i->arg[0]) || req(i->to, i->arg[1]))
		return 0;
	a = i->arg[0];
	v = i->arg[1];
	if (!isreg(a)) {
		a = i->arg[1];
		v = i->arg[0];
	}
	if (!isreg(a) || a.val >= XMM0)
		return 0;
	sz = KWIDE(i->cls) ? SLong : SWord;
	if (isreg(v)) {
		if (v.val >= XMM0 || (req(a, TMP(RSP)) && req(v, TMP(RSP))))
			return 0;
		if (req(v, TMP(RSP))) {
			v = a;
			a = TMP(RSP);
		}
		fprintf(e->f, "\tlea%c (%%%s,%%%s), %%%s\n",
			KWIDE(i->cls) ? 'q' : 'l',
			rname[a.val][SLong], rname[v.val][SLong], rname[i->to.val][sz]);
		return 1;
	}
	if (rtype(v) == RCon && e->fn->con[v.val].type == CBits) {
		disp = e->fn->con[v.val].bits.i;
		if (!KWIDE(i->cls))
			disp = (int64_t)(int32_t)(uint32_t)disp;
		if (disp < INT32_MIN || disp > INT32_MAX)
			return 0;
		if (disp == 0)
			fprintf(e->f, "\tlea%c (%%%s), %%%s\n",
				KWIDE(i->cls) ? 'q' : 'l',
				rname[a.val][SLong], rname[i->to.val][sz]);
		else
			fprintf(e->f, "\tlea%c %"PRId64"(%%%s), %%%s\n",
				KWIDE(i->cls) ? 'q' : 'l',
				disp, rname[a.val][SLong], rname[i->to.val][sz]);
		return 1;
	}
	return 0;
}

/* A 64-bit move between two general registers (%rax-%r15, never %rsp or
 * %rbp): what `movq %rB, %rA` emits for an Ocopy of class l. */
int
amd64_gpcopy(Ins *i)
{
	return i->op == Ocopy && i->cls == Kl
		&& isreg(i->to) && isreg(i->arg[0])
		&& i->to.val != i->arg[0].val
		&& i->to.val >= RAX && i->to.val <= R15
		&& i->arg[0].val >= RAX && i->arg[0].val <= R15;
}

/* prev if it is the last real instruction (Onop / Odbgloc aside) before
 * end in [start, end), or if there is none there (prev then came before
 * start, in the block this one falls into); else 0. */
Ins *
amd64_lastcopy(Ins *start, Ins *end, Ins *prev)
{
	Ins *p;

	for (p = end; p > start;) {
		--p;
		if (p->op == Onop || p->op == Odbgloc)
			continue;
		return p == prev ? prev : 0;
	}
	return prev;
}

/* Is i the move back of the move just emitted (`movq %rA, %rB` then
 * `movq %rB, %rA`)? prev is the last instruction emitted on its own as a
 * 64-bit register move, 0 if none: one of this block, or the last of the
 * block that falls into this one (Jjmp) when this one has no other
 * predecessor (no label in between). It must be the real instruction
 * right before i (none but Onop / Odbgloc between), so a label, a branch,
 * a skipped extension, a zero idiom or any other instruction between the
 * two keeps the second move. %rA already holds that value in all 64 bits
 * and movq leaves the flags alone, so the second move changes nothing;
 * class w moves (movl clears bits 32-63) never take part. Text asm and
 * --obj agree. */
int
amd64_moveback(Ins *start, Ins *i, Ins *prev)
{
	if (!prev || !amd64_gpcopy(i))
		return 0;
	prev = amd64_lastcopy(start, i, prev);
	return prev
		&& i->to.val == prev->arg[0].val
		&& i->arg[0].val == prev->to.val;
}

/* The registers with an RC entry stub in the runtime (runtime/pion_rt.c,
 * ELF and COFF): pion_rc_{dec,inc}_<reg> moves <reg> into the argument
 * register and jumps to pion_rc_{dec,inc}. Exclude the argument, %rsp and %rbp. */
#define AMD64_RCSTUB_REGS \
	(((BIT(RSI - RAX + 1) - 1) << RAX) | ((BIT(R15 - R8 + 1) - 1) << R8))
#define AMD64_WIN_RCSTUB_REGS \
	(((BIT(RAX - RAX + 1) - 1) << RAX) | ((BIT(R15 - RDX + 1) - 1) << RDX))

/* `movq %reg, %rdi` (Windows: %rcx) and a direct call of pion_rc_dec / pion_rc_inc as
 * the next real instruction (only Onop / Odbgloc between): the move goes
 * and the call goes to the stub of reg. Returns the call and writes the
 * stub's name (buf, 24 bytes), or 0. A tail call (tail) reaches the stub
 * after the epilogue, which pops the callee-saved registers this function
 * pushed and, for a frame over 2 GiB, writes %r11: a stub of one of those
 * would read the wrong value, so a tail call takes none of them. Startup
 * code (pion_is_startup_sym: `main` and the constant initializers) runs
 * once and keeps its moves: a stub costs 8 bytes once per register a
 * program calls it for and saves 3 per call, and the smallest programs
 * (`hello`) have their only RC call in `main`. The caller checks the
 * target (Apple has no stubs). */
Ins *
amd64_rcstub(Fn *fn, Ins *i, Ins *end, Ins *tail, char *buf)
{
	Ins *j;
	Con *c;
	char *s;
	int r, *pr;

	if (!amd64_gpcopy(i) || i->to.val != (T.windows ? RCX : RDI)
	|| pion_is_startup_sym(fn->name))
		return 0;
	r = i->arg[0].val;
	if (!((T.windows ? AMD64_WIN_RCSTUB_REGS : AMD64_RCSTUB_REGS) & BIT(r)))
		return 0;
	for (j = i + 1; j < end && (j->op == Onop || j->op == Odbgloc); j++)
		;
	if (j == end || j->op != Ocall || rtype(j->arg[0]) != RCon)
		return 0;
	c = &fn->con[j->arg[0].val];
	if (c->type != CAddr || (c->sym.type & ~SExt) != SGlo || c->bits.i)
		return 0;
	s = str(c->sym.id);
	if (strcmp(s, "pion_rc_dec") != 0 && strcmp(s, "pion_rc_inc") != 0)
		return 0;
	if (j == tail) {
		if (r == R11)
			return 0;
		/* Win64 currently keeps every call for SEH. Its saves include RSI/RDI. */
		for (pr = T.windows ? amd64_winabi_rclob : amd64_sysv_rclob; *pr >= 0; pr++)
			if (*pr == r && (fn->reg & BIT(r)))
				return 0;
	}
	sprintf(buf, "%s_%s", s, rname[r][0]);
	return j;
}

/* Emit b's instructions but skip (a tail call, emitted after the
 * epilogue). mov64 is the move carried in from the block falling into
 * this one (see amd64_moveback), 0 if none. With rcstubs (ELF or
 * COFF) a call of pion_rc_{dec,inc} whose argument move goes calls the
 * register's stub (amd64_rcstub); tailstub gets the stub the tail call
 * takes, "" if none. Returns the last 64-bit register move emitted. */
static Ins *
emitblk(Blk *b, E *e, Ins *skip, Ins *mov64, int rcstubs, char *tailstub)
{
	uint8_t sbuf[256];
	uint8_t *dead;
	uint n;
	Ins *rccall, *rc;
	Con *con;
	char rcstub[24];

	dead = b->nins < sizeof sbuf ? sbuf : emalloc(b->nins + 1);
	dead[b->nins] = (b->jmp.type == Jret0 || b->jmp.type == Jhlt
		|| b->jmp.type == Jjmp || b->jmp.type == Jjtbl);
	for (n = b->nins; n > 0; n--)
		dead[n-1] = flags_dead_before(&b->ins[n-1], dead[n]);
	uint32_t w32 = 0;
	rccall = 0;
	tailstub[0] = 0;
	for (n = 0; n < b->nins; n++) {
		Ins *i = &b->ins[n];
		if (i == skip)
			continue;
		if (i == rccall) {
			/* the call whose argument move went: its register's stub */
			con = &e->fn->con[i->arg[0].val];
			fprintf(e->f, "\tcallq %s%s%s\n", T.assym, rcstub,
				(con->sym.type & SExt) && !T.windows ? "@plt" : "");
			w32 = amd64_w32_update(i, w32, e->fn);
			rccall = 0;
			continue;
		}
		if (amd64_moveback(b->ins, i, mov64)) {
			w32 = amd64_w32_update(i, w32, e->fn);
			continue;
		}
		if (rcstubs) {
			rc = amd64_rcstub(e->fn, i, &b->ins[b->nins], skip, rcstub);
			if (rc) {
				if (rc == skip)
					strcpy(tailstub, rcstub);
				else
					rccall = rc;
				w32 = amd64_w32_update(i, w32, e->fn);
				continue;
			}
		}
		if (i->op == Oextuw && i->cls == Kl && isreg(i->to)
		&& req(i->to, i->arg[0]) && (w32 & amd64_gpr_bit(i->to.val)))
			continue;
		if (dead[n+1] && (emit_zero_idiom(i, e)
		|| emit_lea_add(i, e))) {
			w32 = amd64_w32_update(i, w32, e->fn);
			continue;
		}
		emitins(*i, e);
		w32 = amd64_w32_update(i, w32, e->fn);
		if (i->op != Onop && i->op != Odbgloc)
			mov64 = amd64_gpcopy(i) ? i : 0;
	}
	if (dead != sbuf)
		free(dead);
	return mov64;
}

static void
emitjtbl(Blk *b, int id0, E *e, int emit_table)
{
	int jtid = id0 + ((emit_table || !b->jtbl_owner) ? b->id : b->jtbl_owner->id);
	FILE *f = e->f;
	char *idx_reg, *address_index = rname[R10][SLong];
	uint32_t jk;

	if (rtype(b->jmp.arg) == RSlot) {
		Ins li = { .op = Oload, .cls = Kw, .to = TMP(R10), .arg = { b->jmp.arg, R } };
		emitf("movl %M0, %W=", &li, e);
		idx_reg = rname[R10][SWord];
	} else {
		assert(isreg(b->jmp.arg));
		idx_reg = rname[b->jmp.arg.val][SWord];
	}
	if (!qbe_jtbl_bounds_proven(b, e->fn)) {
		fprintf(f, "\tcmpl $%"PRIu32", %%%s\n", b->njtbl, idx_reg);
		fprintf(f, "\tjae %sbb%d\n", T.asloc, id0 + b->s1->id);
	}
	fprintf(f, "\tleaq %sjt%d(%%rip), %%r11\n", T.asloc, jtid);
	if (amd64_table_word(b))
		address_index = rname[b->jmp.arg.val][SLong];
	else if (rtype(b->jmp.arg) != RSlot)
		fprintf(f, "\tmovl %%%s, %%r10d\n", idx_reg);
	fprintf(f, "\tmovslq (%%r11,%%%s,4), %%r10\n", address_index);
	fprintf(f, "\taddq %%r10, %%r11\n");
	fprintf(f, "\tjmpq *%%r11\n");
	if (!emit_table)
		return;
	/* In COFF and Mach-O the table stays in the function's section. In
	 * `__TEXT,__const` it would have no symbol of its own, and a Mach-O linker
	 * takes it for a part of the symbol before it: often a weak string literal,
	 * which it drops, table included, where another object has the same one. */
	if (!T.windows && !T.apple)
		fprintf(f, ".section .rodata\n");
	fprintf(f, ".p2align 2\n");
	fprintf(f, "%sjt%d:\n", T.asloc, jtid);
	for (jk = 0; jk < b->njtbl; jk++)
		fprintf(f, "\t.long %sbb%d - %sjt%d\n",
			T.asloc, id0 + b->jtbl[jk]->id, T.asloc, jtid);
	if (!T.windows && !T.apple)
		fprintf(f, ".previous\n");
}

static void
sysv_framesz(E *e)
{
	uint64_t i, o, f;

	/* specific to NAlign == 3 */
	o = 0;
	if (!e->fn->leaf) {
		for (i=0, o=0; i<NCLR_SYSV; i++)
			o ^= e->fn->reg >> amd64_sysv_rclob[i];
		o &= 1;
	}
	f = e->fn->slot;
	f = (f + 3) & -4;
	if (f > 0
	&& e->fp == RSP
	&& e->fn->salign == 4)
		f += 2;
	e->fsz = 4*f + 8*o + 176*e->fn->vararg;
}

/* Restore the callee-saved registers and pop the frame (no ret). */
static void
sysv_epilogue(E *e)
{
	Fn *fn;
	FILE *f;
	Ins itmp;
	int *r;

	fn = e->fn;
	f = e->f;
	if (fn->dynalloc)
		fprintf(f,
			"\tmovq %%rbp, %%rsp\n"
			"\tsubq $%"PRIu64", %%rsp\n",
			e->fsz + e->nclob * 8);
	for (r=&amd64_sysv_rclob[NCLR_SYSV]; r>amd64_sysv_rclob;)
		if (fn->reg & BIT(*--r)) {
			itmp.arg[0] = TMP(*r);
			emitf("popq %L0", &itmp, e);
		}
	if (e->fp == RBP)
		fputs("\tleave\n", f);
	else if (e->fsz)
		fprintf(f,
			"\taddq $%"PRIu64", %%rsp\n",
			e->fsz);
}

void
amd64_sysv_emitfn(Fn *fn, FILE *f)
{
	static char *ctoa[][2] = {
	#define X(c, s, n) [c] = {s, n},
		CMP(X)
	#undef X
	};
	static int id0;
	Blk *b, *s;
	Ins itmp;
	int *r, c, o, n, lbl;
	uint p;
	E *e;
	TailPlan tp;
	TailCost tc;
	Ins *carry = 0, *mov64;
	char tailstub[24];

	e = &(E){.f = f, .fn = fn};
	emitfnlnk(fn->name, &fn->lnk, f);
	amd64_sysv_tailcost(fn, &tc);
	qbe_tailplan(fn, &tp, &tc);
	if (amd64_sysv_rbp(fn, &tp)) {
		e->fp = RBP;
		fputs("\tpushq %rbp\n\tmovq %rsp, %rbp\n", f);
	} else
		e->fp = RSP;
	sysv_framesz(e);
	if (e->fsz)
		fprintf(f, "\tsubq $%"PRIu64", %%rsp\n", e->fsz);
	if (fn->vararg) {
		o = -176;
		for (r=amd64_sysv_rsave; r<&amd64_sysv_rsave[6]; r++, o+=8)
			fprintf(f, "\tmovq %%%s, %d(%%rbp)\n", rname[*r][0], o);
		for (n=0; n<8; ++n, o+=16)
			fprintf(f, "\tmovaps %%xmm%d, %d(%%rbp)\n", n, o);
	}
	for (r=amd64_sysv_rclob; r<&amd64_sysv_rclob[NCLR_SYSV]; r++)
		if (fn->reg & BIT(*r)) {
			itmp.arg[0] = TMP(*r);
			emitf("pushq %L0", &itmp, e);
			e->nclob++;
		}

	for (lbl=0, b=fn->start; b; b=b->link) {
		Ins *tail = tp.tc ? tp.tc[b->id] : 0;
		/* a move carried in from the block falling into this one */
		mov64 = b->npred > 1 ? 0 : carry;
		carry = 0;
		if (tp.dead && tp.dead[b->id]) {
			/* empty return block only tail calls led to */
			lbl = 1;
			continue;
		}
		if (lbl || b->npred > 1) {
			if (b->loop > 1) {
				for (p=0; p<b->npred; p++)
					if (b->pred[p]->id >= b->id)
						break;
				if (p != b->npred)
					fprintf(f, b->loop >= 100 ? ".p2align 4\n" : ".p2align 4,,7\n");
			}
			fprintf(f, "%sbb%d:\n", T.asloc, id0+b->id);
		}
		e->grouped_cvt = amd64_grouped_cvt(b);
		/* RC stubs: ELF only (Apple has none in its runtime) */
		mov64 = emitblk(b, e, tail, mov64, !T.apple, tailstub);
		lbl = 1;
		if (tail) {
			/* direct tail call: pop the frame, then jump */
			Con *con = &fn->con[tail->arg[0].val];
			sysv_epilogue(e);
			fprintf(f, "\tjmp ");
			if (tailstub[0])
				fprintf(f, "%s%s", T.assym, tailstub);
			else
				emitcon(con, e, 1);
			if ((con->sym.type & SExt) && !T.apple)
				fprintf(f, "@plt");
			fprintf(f, "\n");
			continue;
		}
		switch (b->jmp.type) {
		case Jhlt:
			fprintf(f, "\tud2\n");
			break;
		case Jret0:
			sysv_epilogue(e);
			fputs("\tret\n", f);
			break;
		case Jjmp: {
			Blk *ht = qbe_threaded_jtbl_target(b, fn);
			if (ht) {
				for (uint hn = 0; hn < ht->nins; hn++) {
					if (ht->ins[hn].op == Onop || ht->ins[hn].op == Odbgloc)
						continue;
					emitins(ht->ins[hn], e);
				}
				emitjtbl(ht, id0, e, 0);
				break;
			}
		}
		Jmp:
			if (b->s1 != b->link)
				fprintf(f, "\tjmp %sbb%d\n",
					T.asloc, id0+b->s1->id);
			else {
				lbl = 0;
				if (b->jmp.type == Jjmp)
					carry = amd64_lastcopy(b->ins, &b->ins[b->nins], mov64);
			}
			break;
		case Jjtbl:
			emitjtbl(b, id0, e, !b->jtbl_owner);
			break;
		default:
			c = b->jmp.type - Jjf;
			if (0 <= c && c <= NCmp) {
				if (b->link == b->s2
				|| (b->link != b->s1 && b->s1->id <= b->id && b->s2->id > b->id)) {
					s = b->s1;
					b->s1 = b->s2;
					b->s2 = s;
					n = 0;
				} else
					n = 1;
				fprintf(f, "\tj%s %sbb%d\n", ctoa[c][n],
					T.asloc, id0+b->s2->id);
				goto Jmp;
			}
			die("unhandled jump %d", b->jmp.type);
		}
	}
	id0 += fn->nblk;
	if (!T.apple && !fn->lnk.priv)
		elf_emitfnfin(fn->name, f);
}

/* Does the emitter write the reserved xmm15 scratch in fn? Mirrors
 * every TMP(XMM0+15) write in emitins: Odiv with to == arg[1], a
 * slot-to-slot (or memory-to-slot) copy, and a floating-point Oswap.
 * Any other instruction whose 2-address conversion (emitf '+'/'-')
 * copies a slot or memory operand into a slot destination is counted
 * too, which over-approximates (isel never emits one). */
static int
winabi_uses_xmm15(Fn *fn)
{
	Blk *b;
	Ins *i;
	int t0;

	for (b=fn->start; b; b=b->link)
		for (i=b->ins; i<&b->ins[b->nins]; i++) {
			if (i->op == Odiv && req(i->to, i->arg[1]))
				return 1;
			if (i->op == Oswap && KBASE(i->cls))
				return 1;
			if (req(i->to, R) || req(i->arg[0], R)
			|| req(i->to, i->arg[0]))
				continue;
			t0 = rtype(i->arg[0]);
			if (rtype(i->to) == RSlot
			&& (t0 == RSlot || t0 == RMem))
				return 1;
		}
	return 0;
}

/* Microsoft x64 frame (all offsets from %rsp after the prologue, which
 * %rbp - WinFpOff equals when used; 16-byte aligned):
 *   [0, locsz)                    slots (4*fn->slot bytes used)
 *   [locsz, locsz + 16*nxmm)      saved xmm6..xmm15, k-th at locsz+16k
 *   [.., fsz)                     8*o pad
 *   [fsz, fsz + 8*nclob)          pushed amd64_winabi_rclob GPRs
 *   [.., +8)                      saved %rbp (rbp frames)
 *   then the return address and the caller's home / stack area.
 * The order (pushes, allocation, frame register, xmm saves) is the
 * one the Windows unwinder describes with UWOP_PUSH_NONVOL,
 * UWOP_ALLOC_*, UWOP_SET_FPREG (offset WinFpOff) and UWOP_SAVE_XMM128. */
static void
winabi_layout(E *e, int fp)
{
	uint64_t f, o, npush;

	e->fp = fp;
	/* specific to NAlign == 3 */
	f = ((uint64_t)e->fn->slot + 3) & -4;
	e->locsz = 4*f;
	e->framed = e->fp == RBP || f || e->nclob || e->nxmm;
	/* %rsp is 16-byte aligned after the prologue of every framed
	 * function: entry %rsp = 8 mod 16, npush pushes, then fsz. */
	o = 0;
	npush = (uint64_t)e->nclob + (e->fp == RBP);
	if (e->framed)
		o = (npush + 1) & 1;
	e->fsz = e->locsz + 16*(uint64_t)e->nxmm + 8*o;
	if (e->fsz > INT32_MAX)
		die("stack frame too large");
}

/* What to save, the frame register and the sizes above. */
static void
winabi_framesz(E *e)
{
	int *r;

	/* Nonvolatile xmm6..xmm14 the allocator used, plus the xmm15
	 * scratch when the emitter writes it. */
	e->xmm_save = e->fn->reg & (BIT(XMM15) - BIT(XMM6));
	if (winabi_uses_xmm15(e->fn))
		e->xmm_save |= BIT(XMM15);
	e->nxmm = 0;
	for (r=amd64_winabi_xclob; *r>=0; r++)
		if (e->xmm_save & BIT(*r))
			e->nxmm++;
	e->nclob = 0;
	for (r=amd64_winabi_rclob; *r>=0; r++)
		if (e->fn->reg & BIT(*r))
			e->nclob++;
	winabi_layout(e, RSP);
	if (amd64_winabi_rbp(e->fn, (int64_t)e->fsz + 8*e->nclob))
		winabi_layout(e, RBP);
}

/* Bytes one operand saves when %rbp is the frame register. */
static int
winabi_rbpgain(Fn *fn, Ref r, int64_t caller)
{
	int64_t s, off;
	int idx;
	Mem *m;

	off = 0;
	idx = 0;
	if (r.type == RMem) {
		m = &fn->mem[r.val];
		if (m->base.type != RSlot)
			return 0;
		if (m->offset.type == CBits)
			off = m->offset.bits.i;
		idx = !req(m->index, R);
		r = m->base;
	}
	s = rsval(r);
	off += s < 0 ? 4 * -s - 8 + caller : 4 * s;
	return (off >= 128 && off < 240 ? 4 : off != 0) - idx;
}

/* Whether the frame register pays for itself in code size. `off(%rsp)` takes
 * a SIB byte and a one-byte displacement for off < 128; `off-WinFpOff(%rbp)`
 * takes no SIB byte and reaches off < 240. That has to win back `pushq`,
 * `leaq`, two unwind codes (10 bytes) and one `popq` per return, with a margin
 * that leaves small functions without the three extra instructions. `caller`
 * is the offset of the caller's area. The loop sees every operand of the
 * program, and nearly all are registers, so those cost one test. */
int
amd64_winabi_rbp(Fn *fn, int64_t caller)
{
	const uint stk = 1u << RSlot | 1u << RMem;
	int64_t gain = -24;
	Blk *b;
	Ins *i, *e;

	if (fn->vararg || fn->dynalloc)
		return 1;
	for (b=fn->start; b; b=b->link) {
		gain -= b->jmp.type == Jret0;
		for (i=b->ins, e=&b->ins[b->nins]; i<e; i++) {
			if (((1u << i->to.type | 1u << i->arg[0].type
			| 1u << i->arg[1].type) & stk) == 0)
				continue;
			if (1u << i->to.type & stk)
				gain += winabi_rbpgain(fn, i->to, caller);
			if (1u << i->arg[0].type & stk)
				gain += winabi_rbpgain(fn, i->arg[0], caller);
			if (1u << i->arg[1].type & stk)
				gain += winabi_rbpgain(fn, i->arg[1], caller);
		}
	}
	return gain > 0;
}

/* `.seh_*` directives only with --seh (pionc passes it for MSVC
 * link / lld-link, which drop .pdata with dead functions; MinGW GNU
 * ld KEEP()s every .pdata). The frame layout is the same either way. */
static void
winabi_sehreg(E *e, char *dir, int reg)
{
	if (win_seh)
		fprintf(e->f, "\t%s %%%s\n", dir, rname[reg][0]);
}

/* Offset of the k-th saved xmm register, from %rsp after the
 * prologue. */
static int64_t
winabi_xmmoff(E *e, int k)
{
	return (int64_t)(e->locsz + 16*(uint64_t)k);
}

static void
winabi_xmmsave(E *e, int restore)
{
	int *r, k;

	for (k=0, r=amd64_winabi_xclob; *r>=0; r++)
		if (e->xmm_save & BIT(*r)) {
			if (restore)
				fprintf(e->f, "\tmovups %"PRId64"(%%%s), %%xmm%d\n",
					winabi_xmmoff(e, k) - (e->fp == RBP ? WinFpOff : 0),
					rname[e->fp][0],
					*r - XMM0);
			else {
				fprintf(e->f, "\tmovups %%xmm%d, %"PRId64"(%%rsp)\n",
					*r - XMM0, winabi_xmmoff(e, k));
				if (win_seh)
					fprintf(e->f, "\t.seh_savexmm %%xmm%d, %"PRId64"\n",
						*r - XMM0, winabi_xmmoff(e, k));
			}
			k++;
		}
}

static void
winabi_prologue(Fn *fn, E *e)
{
	static int chkstk_id;
	FILE *f;
	int *r, cid;

	f = e->f;
	if (e->framed && win_seh)
		fprintf(f, "\t.seh_proc %s\n", fn->name);
	if (fn->vararg) {
		fprintf(f, "\tmovq %%rcx, 0x8(%%rsp)\n");
		fprintf(f, "\tmovq %%rdx, 0x10(%%rsp)\n");
		fprintf(f, "\tmovq %%r8, 0x18(%%rsp)\n");
		fprintf(f, "\tmovq %%r9, 0x20(%%rsp)\n");
	}
	if (!e->framed)
		return;
	if (e->fp == RBP) {
		fputs("\tpushq %rbp\n", f);
		winabi_sehreg(e, ".seh_pushreg", RBP);
	}
	for (r=amd64_winabi_rclob; *r>=0; r++)
		if (fn->reg & BIT(*r)) {
			fprintf(f, "\tpushq %%%s\n", rname[*r][0]);
			winabi_sehreg(e, ".seh_pushreg", *r);
		}
	/* Windows commits the stack on demand behind a single 4 KB
	 * guard page: a frame of 4 KB or more must touch every page in
	 * order. Probe below %rsp with the volatile %r10 / %r11 (dead
	 * here, not argument registers) and then allocate with one
	 * subq, so that .seh_stackalloc describes one instruction. */
	if (e->fsz >= 4096) {
		cid = chkstk_id++;
		fprintf(f,
			"\tleaq -%"PRIu64"(%%rsp), %%r10\n"
			"\tmovq %%rsp, %%r11\n"
			"%schkstk%d:\n"
			"\tsubq $4096, %%r11\n"
			"\tcmpq %%r10, %%r11\n"
			"\tjbe %schkstkd%d\n"
			"\torq $0, (%%r11)\n"
			"\tjmp %schkstk%d\n"
			"%schkstkd%d:\n",
			e->fsz, T.asloc, cid, T.asloc, cid, T.asloc, cid,
			T.asloc, cid);
	}
	if (e->fsz) {
		fprintf(f, "\tsubq $%"PRIu64", %%rsp\n", e->fsz);
		if (win_seh)
			fprintf(f, "\t.seh_stackalloc %"PRIu64"\n", e->fsz);
		if (e->fsz >= 4000)
			fputs("\torq $0, (%rsp)\n", f);
	}
	/* UNWIND_CODE: with a frame register, codes taking an offset
	 * come after UWOP_SET_FPREG; FrameOffset makes the frame base
	 * %rbp - WinFpOff == %rsp here, so the xmm offsets mean the same
	 * either way, also after a dynalloc moves %rsp. */
	if (e->fp == RBP) {
		fprintf(f, "\tleaq %d(%%rsp), %%rbp\n", WinFpOff);
		if (win_seh)
			fprintf(f, "\t.seh_setframe %%rbp, %d\n", WinFpOff);
	}
	winabi_xmmsave(e, 0);
	if (win_seh)
		fputs("\t.seh_endprologue\n", f);
}

/* Restore everything the prologue saved and return. In rbp frames
 * (a dynalloc moves %rsp) the epilogue starts with the `lea` form the
 * Windows unwinder recognizes. */
static void
winabi_epilogue(Fn *fn, E *e)
{
	FILE *f;
	int *r;

	f = e->f;
	winabi_xmmsave(e, 1);
	if (e->fp == RBP) {
		fprintf(f, "\tleaq %"PRId64"(%%rbp), %%rsp\n",
			(int64_t)e->fsz - WinFpOff);
	} else if (e->fsz)
		fprintf(f, "\taddq $%"PRIu64", %%rsp\n", e->fsz);
	for (r=&amd64_winabi_rclob[NCLR_WIN]; r>amd64_winabi_rclob;)
		if (fn->reg & BIT(*--r))
			fprintf(f, "\tpopq %%%s\n", rname[*r][0]);
	if (e->fp == RBP)
		fputs("\tpopq %rbp\n", f);
	fputs("\tret\n", f);
}

void
amd64_winabi_emitfn(Fn *fn, FILE *f)
{
	static char *ctoa[][2] = {
	#define X(c, s, n) [c] = {s, n},
		CMP(X)
	#undef X
	};
	static int id0;
	Blk *b, *s;
	int c, n, lbl;
	E *e;
	Ins *carry = 0, *mov64;
	char tailstub[24];

	e = &(E){.f = f, .fn = fn};
	emitfnlnk(fn->name, &fn->lnk, f);
	winabi_framesz(e);
	winabi_prologue(fn, e);

	for (lbl=0, b=fn->start; b; b=b->link) {
		/* a move carried in from the block falling into this one */
		mov64 = b->npred > 1 ? 0 : carry;
		carry = 0;
		if (lbl || b->npred > 1)
			fprintf(f, "%sbb%d:\n", T.asloc, id0+b->id);
		/* e->grouped_cvt stays 0: amd64_win keeps its scalar
		 * conversions unchanged. */
		mov64 = emitblk(b, e, 0, mov64, 1, tailstub);
		lbl = 1;
		switch (b->jmp.type) {
		case Jhlt:
			fprintf(f, "\tud2\n");
			break;
		case Jret0:
			winabi_epilogue(fn, e);
			break;
		case Jjmp: {
			Blk *ht = qbe_threaded_jtbl_target(b, fn);
			if (ht) {
				for (uint hn = 0; hn < ht->nins; hn++) {
					if (ht->ins[hn].op == Onop || ht->ins[hn].op == Odbgloc)
						continue;
					emitins(ht->ins[hn], e);
				}
				emitjtbl(ht, id0, e, 0);
				break;
			}
		}
		Jmp:
			if (b->s1 != b->link)
				fprintf(f, "\tjmp %sbb%d\n",
					T.asloc, id0+b->s1->id);
			else {
				lbl = 0;
				if (b->jmp.type == Jjmp)
					carry = amd64_lastcopy(b->ins, &b->ins[b->nins], mov64);
			}
			break;
		case Jjtbl:
			emitjtbl(b, id0, e, !b->jtbl_owner);
			break;
		default:
			c = b->jmp.type - Jjf;
			if (0 <= c && c <= NCmp) {
				if (b->link == b->s2 || c >= NCmpI
				|| (b->link != b->s1 && b->s1->id <= b->id && b->s2->id > b->id)) {
					s = b->s1;
					b->s1 = b->s2;
					b->s2 = s;
					n = 0;
				} else
					n = 1;
				fprintf(f, "\tj%s %sbb%d\n", ctoa[c][n],
					T.asloc, id0+b->s2->id);
				goto Jmp;
			}
			die("unhandled jump %d", b->jmp.type);
		}
	}
	id0 += fn->nblk;
	if (e->framed && win_seh)
		fputs("\t.seh_endproc\n", f);
}

/* ---- Post-rega intrablock zero-store register sharing ----
 *
 * Replaces `storel $0, mem` / `storew $0, mem` (8B / 7B immediate encoding)
 * with a zero-valued GPR (4B / 3-4B register encoding), using strictly
 * intrablock proofs (no reliance on potentially stale b->out):
 *   1. Reuse any GPR already known to hold 64-bit 0 in the current block
 *      (zero extra instructions).
 *   2. When >= 2 zero stores appear in a span and arithmetic flags are dead
 *      before the first one, materialize `copy Kl, TMP(r), $0` (which
 *      emit_zero_idiom encodes as 2-3B `xorl %r32, %r32`) into a caller-saved
 *      GPR proven dead within the same block (overwritten without read,
 *      clobbered by Ocall without being an arg/callee, or dead at Jhlt/Jret0). */

enum {
	Z_ALL_GPRS = 0xffffu
};

static inline uint32_t
z_gpr_bit(int r)
{
	if (r >= RAX && r <= R15 && r != RBP && r != RSP)
		return 1u << (r - RAX);
	return 0u;
}

static uint32_t
z_bits_to_gpr_mask(bits b)
{
	uint32_t m = 0;
	int r;

	for (r = RAX; r <= R15; r++)
		if (r != RBP && r != RSP && (b & BIT(r)))
			m |= 1u << (r - RAX);
	return m;
}

static int
z_is_zero_con(const Fn *fn, Ref r)
{
	return rtype(r) == RCon
		&& fn->con[r.val].type == CBits
		&& fn->con[r.val].bits.i == 0;
}

static int
z_is_zero_store(const Fn *fn, const Ins *i)
{
	return (i->op == Ostorel || i->op == Ostorew)
		&& z_is_zero_con(fn, i->arg[0]);
}

static uint32_t
z_ref_reads(const Fn *fn, Ref r)
{
	uint32_t m = 0;

	if (isreg(r))
		return z_gpr_bit(r.val);
	if (rtype(r) == RMem) {
		const Mem *mem = &fn->mem[r.val];
		if (isreg(mem->base))
			m |= z_gpr_bit(mem->base.val);
		if (isreg(mem->index))
			m |= z_gpr_bit(mem->index.val);
	}
	return m;
}

static uint32_t
z_ins_reads(const Fn *fn, const Ins *i)
{
	uint32_t m;

	if (i->op == Onop || i->op == Odbgloc)
		return 0u;
	m = z_ref_reads(fn, i->arg[0]) | z_ref_reads(fn, i->arg[1]);
	if (rtype(i->to) == RMem)
		m |= z_ref_reads(fn, i->to);
	switch (i->op) {
	case Ocopy:
	case Oaddr:
	case Osalloc:
	case Oswap:
	case Oadd: case Osub: case Oneg: case Omul: case Osqrt:
	case Obswap:
	case Oand: case Oor: case Oxor:
	case Oxcmp: case Oxtest:
	case Oxbsf: case Oxbsr:
	case Oload: case Oloadsb: case Oloadub: case Oloadsh:
	case Oloaduh: case Oloadvuh: case Oloadsw: case Oloaduw: case Oloadvuw:
	case Ostoreb: case Ostoreh: case Ostorevh: case Ostorew: case Ostorevw: case Ostorel:
	case Ostores: case Ostored:
	case Oextsb: case Oextub: case Oextsh: case Oextuh:
	case Oextsw: case Oextuw: case Oexts: case Otruncd:
	case Ostosi: case Odtosi: case Oswtof: case Osltof: case Ocast:
		return m;
	case Oshl: case Oshr: case Osar: case Oror:
		if (rtype(i->arg[1]) != RCon)
			m |= z_gpr_bit(RCX);
		return m;
	case Ocall:
		m |= rtype(i->arg[1]) == RCall
			? z_bits_to_gpr_mask(T.argregs(i->arg[1], 0))
			: Z_ALL_GPRS;
		return m;
	case Osign:
		return m | z_gpr_bit(RAX);
	case Oxmul: case Oximul:
		return m | z_gpr_bit(RAX);
	case Oxdiv: case Oxidiv:
	case Odiv: case Oudiv: case Orem: case Ourem:
		if (!KBASE(i->cls))
			m |= z_gpr_bit(RAX) | z_gpr_bit(RDX);
		return m;
	case Oblit0: case Oblit1:
		return m | z_gpr_bit(RDI) | z_gpr_bit(RSI) | z_gpr_bit(RCX);
	default:
		if (INRANGE(i->op, Oflag, Oflag1))
			return m;
		if (INRANGE(i->op, Oxsel, Oxsel1))
			return m | z_ref_reads(fn, i->to);
		return Z_ALL_GPRS;
	}
}

static uint32_t
z_ins_may_write(const Ins *i, uint32_t caller_mask)
{
	uint32_t m = 0;

	if (i->op == Onop || i->op == Odbgloc)
		return 0u;
	if (i->op == Ocopy && (req(i->to, R) || req(i->arg[0], R) || req(i->to, i->arg[0])))
		return 0u;
	if (i->op == Ocall)
		return caller_mask;
	if (i->op == Oswap) {
		if (isreg(i->arg[0]))
			m |= z_gpr_bit(i->arg[0].val);
		if (isreg(i->arg[1]))
			m |= z_gpr_bit(i->arg[1].val);
		return m;
	}
	if (isreg(i->to))
		m |= z_gpr_bit(i->to.val);
	switch (i->op) {
	case Ocopy:
	case Oaddr:
	case Osalloc:
	case Oadd: case Osub: case Oneg: case Omul: case Osqrt:
	case Obswap:
	case Oand: case Oor: case Oxor:
	case Oshl: case Oshr: case Osar: case Oror:
	case Oxcmp: case Oxtest:
	case Oxbsf: case Oxbsr:
	case Oload: case Oloadsb: case Oloadub: case Oloadsh:
	case Oloaduh: case Oloadvuh: case Oloadsw: case Oloaduw: case Oloadvuw:
	case Ostoreb: case Ostoreh: case Ostorevh: case Ostorew: case Ostorevw: case Ostorel:
	case Ostores: case Ostored:
	case Oextsb: case Oextub: case Oextsh: case Oextuh:
	case Oextsw: case Oextuw: case Oexts: case Otruncd:
	case Ostosi: case Odtosi: case Oswtof: case Osltof: case Ocast:
		return m;
	case Osign:
		return m | z_gpr_bit(RDX);
	case Oxdiv: case Oxidiv: case Oxmul: case Oximul:
	case Odiv: case Oudiv: case Orem: case Ourem:
		if (!KBASE(i->cls))
			m |= z_gpr_bit(RAX) | z_gpr_bit(RDX);
		return m;
	case Oblit0: case Oblit1:
		return m | z_gpr_bit(RDI) | z_gpr_bit(RSI) | z_gpr_bit(RCX);
	default:
		if (INRANGE(i->op, Oflag, Oflag1) || INRANGE(i->op, Oxsel, Oxsel1))
			return m;
		return Z_ALL_GPRS;
	}
}

static uint32_t
z_ins_must_write(const Ins *i)
{
	if (!isreg(i->to) || req(i->to, R) || KBASE(i->cls))
		return 0u;
	switch (i->op) {
	case Ocopy:
		if (req(i->arg[0], R) || req(i->to, i->arg[0]))
			return 0u;
		return z_gpr_bit(i->to.val);
	case Oload: case Oloadsb: case Oloadub: case Oloadsh:
	case Oloaduh: case Oloadvuh: case Oloadsw: case Oloaduw: case Oloadvuw:
	case Oaddr:
	case Oextsb: case Oextub: case Oextsh: case Oextuh:
	case Oextsw: case Oextuw: case Ostosi: case Odtosi: case Ocast:
	case Oadd: case Osub: case Oneg: case Omul: case Obswap:
	case Oand: case Oor: case Oxor:
	case Oshl: case Oshr: case Osar: case Oror:
		return z_gpr_bit(i->to.val);
	default:
		return 0u;
	}
}

static int
z_pick_from_mask(uint32_t mask)
{
	static const int pref[] = {
		RAX, RCX, RDX, RSI, RDI, RBX,
		R8, R9, R10, R11, R12, R13, R14, R15
	};
	size_t k;

	for (k = 0; k < sizeof pref / sizeof pref[0]; k++)
		if (mask & z_gpr_bit(pref[k]))
			return pref[k];
	return -1;
}

typedef struct {
	uint pos;
	int reg;
} ZInsert;

void
amd64_share_zero_stores(Fn *fn)
{
	static const int pool_sysv[] = {
		RAX, RCX, RDX, RSI, RDI, R8, R9, R10, R11
	};
	static const int pool_win[] = {
		RAX, RCX, RDX, R8, R9, R10, R11
	};
	const int *pool;
	size_t npool, k;
	uint32_t caller_mask = 0;
	Blk *b;

	if (T.windows) {
		pool = pool_win;
		npool = sizeof pool_win / sizeof pool_win[0];
	} else {
		pool = pool_sysv;
		npool = sizeof pool_sysv / sizeof pool_sysv[0];
	}
	for (k = 0; k < npool; k++)
		caller_mask |= z_gpr_bit(pool[k]);

	for (b = fn->start; b; b = b->link) {
		uint n, has_zero = 0;
		for (n = 0; n < b->nins; n++) {
			if (z_is_zero_store(fn, &b->ins[n])) {
				has_zero = 1;
				break;
			}
		}
		if (!has_zero)
			continue;

		uint8_t sbuf[256];
		uint8_t *dead = b->nins < sizeof sbuf ? sbuf : emalloc(b->nins + 1);
		dead[b->nins] = (uint8_t)(b->jmp.type == Jret0 || b->jmp.type == Jhlt
			|| b->jmp.type == Jjmp || b->jmp.type == Jjtbl);
		for (n = b->nins; n > 0; n--)
			dead[n-1] = (uint8_t)flags_dead_before(&b->ins[n-1], dead[n]);

		ZInsert sins[32];
		ZInsert *ins_list = sins;
		uint nins_cap = (uint)(sizeof sins / sizeof sins[0]);
		uint nins_cnt = 0;
		uint32_t zmask = 0;

		for (n = 0; n < b->nins; n++) {
			Ins *i = &b->ins[n];
			if (z_is_zero_store(fn, i)) {
				if (zmask != 0) {
					int r = z_pick_from_mask(zmask);
					if (r >= 0)
						i->arg[0] = TMP(r);
				} else if (dead[n]) {
					int best_r = -1;
					uint best_cnt = 1;
					for (k = 0; k < npool; k++) {
						int r = pool[k];
						uint32_t rbit = z_gpr_bit(r);
						uint j, cnt = 0;
						int proven_dead = 0;

						if (!rbit || (T.rglob & BIT(r)))
							continue;
						for (j = n; j < b->nins; j++) {
							Ins *ij = &b->ins[j];
							uint32_t rd = z_ins_reads(fn, ij);
							if (rd & rbit)
								break;
							if (z_is_zero_store(fn, ij))
								cnt++;
							uint32_t wr = z_ins_may_write(ij, caller_mask);
							if (wr & rbit) {
								if (cnt >= 2 && (ij->op == Ocall || (z_ins_must_write(ij) & rbit)))
									proven_dead = 1;
								break;
							}
						}
						if (j == b->nins && cnt >= 2) {
							if (b->jmp.type == Jhlt) {
								proven_dead = 1;
							} else if (b->jmp.type == Jret0
							|| (b->jmp.type == Jjmp && b->s1 && b->s1->nins == 0
							    && b->s1->jmp.type == Jret0)) {
								bits retm;
								if (rtype(b->jmp.arg) == RCall)
									retm = T.retregs(b->jmp.arg, 0);
								else if (b->jmp.type == Jret0 && req(b->jmp.arg, R))
									retm = 0;
								else
									retm = T.windows ? BIT(RAX) : (BIT(RAX) | BIT(RDX));
								if (!(retm & BIT(r)))
									proven_dead = 1;
							}
						}
						if (proven_dead && cnt > best_cnt) {
							best_cnt = cnt;
							best_r = r;
						}
					}
					if (best_r >= 0) {
						if (nins_cnt == nins_cap) {
							uint ncap = nins_cap * 2;
							ZInsert *nl = emalloc(ncap * sizeof *nl);
							memcpy(nl, ins_list, nins_cnt * sizeof *nl);
							if (ins_list != sins)
								free(ins_list);
							ins_list = nl;
							nins_cap = ncap;
						}
						ins_list[nins_cnt].pos = n;
						ins_list[nins_cnt].reg = best_r;
						nins_cnt++;
						i->arg[0] = TMP(best_r);
						zmask |= z_gpr_bit(best_r);
					}
				}
			}

			/* Update zmask after instruction i. */
			zmask &= ~z_ins_may_write(i, caller_mask);
			if (i->op == Ocopy && !KBASE(i->cls) && isreg(i->to) && !req(i->to, R)) {
				if (z_is_zero_con(fn, i->arg[0]))
					zmask |= z_gpr_bit(i->to.val);
				else if (isreg(i->arg[0]) && (zmask & z_gpr_bit(i->arg[0].val)))
					zmask |= z_gpr_bit(i->to.val);
			}
		}

		if (nins_cnt > 0) {
			Ref zero_ref = getcon(0, fn);
			Ins *nseq = alloc((b->nins + nins_cnt) * sizeof *nseq);
			uint dst = 0, ik = 0;
			for (n = 0; n < b->nins; n++) {
				while (ik < nins_cnt && ins_list[ik].pos == n) {
					nseq[dst].op = Ocopy;
					nseq[dst].cls = Kl;
					nseq[dst].to = TMP(ins_list[ik].reg);
					nseq[dst].arg[0] = zero_ref;
					nseq[dst].arg[1] = R;
					dst++;
					ik++;
				}
				nseq[dst++] = b->ins[n];
			}
			b->ins = nseq;
			b->nins += nins_cnt;
		}

		if (ins_list != sins)
			free(ins_list);
		if (dead != sbuf)
			free(dead);
	}
}
