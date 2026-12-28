#include "all.h"

/* K1(a): backend contract check (`-K` or PION_QBE_CHECK=1, off by
 * default; SPEC.md "QBE backend contract check").
 *
 * Runs on every function after register allocation and block layout,
 * right before a text or object emitter sees it, and checks each
 * instruction against a table of what an emitter may receive: the
 * (op, class) pair, the kind of every operand (register, stack slot,
 * constant, address, call descriptor, small integer), the register
 * bank of every register against the class the operation gives it,
 * and the hard rule that `swap` exchanges two registers. At start-up
 * it also checks the target's ABI register tables (caller-saved list,
 * callee-saved lists, reserved registers) against the platform ABI,
 * written down independently of those tables (amd64/targ.c,
 * arm64/targ.c).
 *
 * A violation prints the function, block and instruction and exits
 * with status 1. The check never changes the function: the SSA and the
 * object bytes are the same with it on or off. */

int qbe_check;
int objmode;
int qbe_check_sp = -1;

enum {
	CKe = -2, /* parse.c Ke: no such (op, class) */
};

static uint64_t chk_nfn, chk_nins, chk_nbad;
static char *chk_stats;
static int chk_maxmem; /* memory operands a value operation encodes */
static int chk_all; /* PION_QBE_CHECK_ALL=1: report every violation, exit 1 at the end */

/* operand kinds */
enum {
	KN = 1, /* none (R) */
	KR = 2, /* physical register */
	KS = 4, /* stack slot */
	KC = 8, /* constant (incl. symbol address) */
	KM = 16, /* amd64 addressing mode (RMem) */
	KI = 32, /* small integer (RInt) */
	KA = 64, /* call descriptor (RCall) */
	KT = 128, /* type (RType) */
	KV = 256, /* virtual temporary (never allowed after rega) */

	KMEM = KS|KM, /* memory operands */
	KVAL = KR|KC|KS|KM, /* any value: memory operands bounded by memargs */
	KADR = KR|KC|KS|KM, /* an address */
};

/* Exceptions to the plain rules, each one a form the emitters take on
 * purpose (found on the whole compiler, all five targets): a `copy`
 * without a result (isel's use marker), the stack pointer as a result
 * (stack adjustments), two memory operands on amd64 (the first moved
 * into the result register), an SSE register stored by storel/storew on
 * amd64 (stack arguments) and a `jmp` keeping the descriptor of the
 * return it was merged from. */

/* What each operation may carry after register allocation:
 * `to`, `arg[0]`, `arg[1]` kind masks, and whether its memory operands
 * count against T.memargs(op) (value operations) or are addresses. */
typedef struct {
	short to, a0, a1;
	char vmem; /* arg memory operands are values: at most T.memargs */
} Shape;

enum { SNone, SUn, SBin, SCmp, SXcmp, SLoad, SStore, SCopy, SAddr, SAddrSlot,
	SSwap, SCall, SSalloc, SXdiv, SSign, SFlag, SXsel, SDbg, SNop, SBad, NShape };

static Shape shape[NShape] = {
	[SNone]  = {0, 0, 0, 0},
	[SUn]    = {KR, KVAL, KN, 1},
	[SBin]   = {KR, KVAL, KVAL, 1},
	[SCmp]   = {KR, KVAL, KVAL, 1},
	[SXcmp]  = {KN, KVAL, KVAL, 1},
	[SLoad]  = {KR, KADR, KN, 0},
	[SStore] = {KN, KR|KC, KADR, 0},
	[SCopy]  = {KR|KS|KN, KR|KC|KS|KM, KN, 0}, /* to R: a use marker (isel) */
	[SAddr]     = {KR, KS|KM|KC, KN, 0},
	[SAddrSlot] = {KR, KS, KN, 0},
	[SSwap]  = {KN, KR, KR, 0},
	[SCall]  = {KN, KR|KC, KA, 0},
	[SSalloc]= {KR|KN, KR|KC, KN, 0},
	[SXdiv]  = {KN|KR, KR|KS|KM, KN, 0},
	[SSign]  = {KR, KR, KN, 0},
	[SFlag]  = {KR, KN, KN, 0},
	[SXsel]  = {KR, KR|KC, KR|KC, 0},
	[SDbg]   = {KN, KI, KI, 0},
	[SNop]   = {KN|KR|KS|KC|KM|KI, KN|KR|KS|KC|KM|KI, KN|KR|KS|KC|KM|KI, 0},
	[SBad]   = {0, 0, 0, 0},
};

static uchar opshape[NOp];
static uchar opcls[NOp];

static void
initshape(void)
{
	int o, k, is_amd64, is_arm64, is_rv64;

	is_amd64 = strncmp(T.name, "amd64", 5) == 0;
	is_arm64 = strncmp(T.name, "arm64", 5) == 0;
	is_rv64 = strcmp(T.name, "rv64") == 0;

	for (o=0; o<NOp; o++) {
		opshape[o] = SBad;
		opcls[o] = 0;
		for (k=Kw; k<=Kd; k++)
			if (optab[o].argcls[0][k] != CKe)
				opcls[o] |= 1 << k;
	}

	/* Target-independent arithmetic / bitwise operations */
	opshape[Oadd] = SBin;
	opshape[Osub] = SBin;
	opshape[Odiv] = SBin;
	opshape[Omul] = SBin;
	opshape[Oand] = SBin;
	opshape[Oor] = SBin;
	opshape[Oxor] = SBin;
	opshape[Osar] = SBin;
	opshape[Oshr] = SBin;
	opshape[Oshl] = SBin;
	opshape[Oneg] = SUn;
	opshape[Osqrt] = SUn;

	for (o=Ostoreb; o<=Ostored; o++)
		opshape[o] = SStore;
	opshape[Ostorevh] = opshape[Ostorevw] = SStore;
	for (o=Oloadsb; o<=Oload; o++)
		opshape[o] = SLoad;
	opshape[Oloadvuh] = opshape[Oloadvuw] = SLoad;
	for (o=Oextsb; o<=Ocast; o++)
		opshape[o] = SUn;
	opshape[Ocopy] = SCopy;
	opshape[Odbgloc] = SDbg;
	opshape[Onop] = SNop;
	opshape[Oaddr] = is_amd64 ? SAddr : SAddrSlot;
	opshape[Oswap] = SSwap;
	opshape[Osalloc] = SSalloc;
	opshape[Ocall] = SCall;

	/* Target-specific operations & class masks (strictly matching each emitter) */
	if (is_amd64) {
		opcls[Odiv] = (1<<Ks) | (1<<Kd);
		opshape[Ostoui] = SBad;
		opshape[Odtoui] = SBad;
		opshape[Ouwtof] = SBad;
		opshape[Oultof] = SBad;
		opshape[Oror] = SBin;
		opshape[Osign] = SSign;
		opshape[Oxidiv] = SXdiv;
		opshape[Oxdiv] = SXdiv;
		opshape[Oximul] = SXdiv;
		opshape[Oxmul] = SXdiv;
		opshape[Oxbsf] = SUn;
		opshape[Oxbsr] = SUn;
		opshape[Obswap] = SUn;
		opshape[Oxcmp] = SXcmp;
		opshape[Oxtest] = SXcmp;
		for (o=Oflagieq; o<=Oflagfuo; o++)
			opshape[o] = SFlag;
		for (o=Oxselieq; o<=Oxselfuo; o++)
			opshape[o] = SXsel;
	} else if (is_arm64) {
		opshape[Oror] = SBin;
		opshape[Orem] = SBin;
		opshape[Oudiv] = SBin;
		opshape[Ourem] = SBin;
		opshape[Ofloor] = SUn;
		opshape[Oceil] = SUn;
		opshape[Otrunc] = SUn;
		opshape[Osmulh] = SBin;
		opcls[Osmulh] = 1<<Kl;
		opshape[Oumulh] = SBin;
		opcls[Oumulh] = 1<<Kl;
		opshape[Octz] = SUn;
		opshape[Oclz] = SUn;
		opshape[Opopcnt] = SUn;
		opshape[Obswap] = SUn;
		opshape[Oacmp] = SXcmp;
		opshape[Oacmpsx] = SXcmp;
		opshape[Oacmpux] = SXcmp;
		opshape[Oacmn] = SXcmp;
		opshape[Oatst] = SXcmp;
		opshape[Oafcmp] = SXcmp;
		for (o=Oflagieq; o<=Oflagfuo; o++)
			opshape[o] = SFlag;
		for (o=Oxselieq; o<=Oxselfuo; o++)
			opshape[o] = SXsel;
	} else if (is_rv64) {
		opshape[Orem] = SBin;
		opshape[Oudiv] = SBin;
		opshape[Ourem] = SBin;
		opshape[Oumulh] = SBin;
		opcls[Oumulh] = 1<<Kl;
		opshape[Oreqz] = SUn;
		opshape[Ornez] = SUn;
		opshape[Ocsltl] = SCmp;
		opshape[Ocultl] = SCmp;
		opshape[Oceqs] = SCmp;
		opshape[Ocges] = SCmp;
		opshape[Ocgts] = SCmp;
		opshape[Ocles] = SCmp;
		opshape[Oclts] = SCmp;
		opshape[Oceqd] = SCmp;
		opshape[Ocged] = SCmp;
		opshape[Ocgtd] = SCmp;
		opshape[Ocled] = SCmp;
		opshape[Ocltd] = SCmp;
	}
	/* Still SBad here: phi-like and pre-ABI/pre-isel operations (par*, arg*,
	 * alloc*, vastart, vaarg, blit0/1, sel0/1) and operations belonging to
	 * other target families. */
}

static int
kind(Ref r)
{
	switch (rtype(r)) {
	case -1: return KN;
	case RTmp: return r.val < Tmp0 ? KR : KV;
	case RCon: return KC;
	case RInt: return KI;
	case RType: return KT;
	case RSlot: return KS;
	case RCall: return KA;
	case RMem: return KM;
	}
	return 0;
}

/* register bank: 0 integer, 1 floating point, -1 not a register of
 * this target */
static int
bank(int r)
{
	if (r >= T.gpr0 && r < T.gpr0 + T.ngpr)
		return 0;
	if (r >= T.fpr0 && r < T.fpr0 + T.nfpr)
		return 1;
	return -1;
}

static void
fail(Fn *fn, Blk *b, Ins *i, char *what)
{
	static char ktoc[] = "wlsd"; /* Ins.cls is a 2-bit field: always an index here */

	fprintf(stderr, "qbe: backend contract (-K): %s: function $%s, block @%s",
		what, fn->name, b ? b->name : "?");
	if (i) {
		fprintf(stderr, ", ins %d: ", (int)(i - b->ins));
		if (!req(i->to, R)) {
			printref(i->to, fn, stderr);
			fprintf(stderr, " =%c ", ktoc[i->cls]);
		} else
			fprintf(stderr, "(%c) ", ktoc[i->cls]);
		fprintf(stderr, "%s", i->op < NOp && optab[i->op].name ? optab[i->op].name : "?");
		for (int n=0; n<2; n++)
			if (!req(i->arg[n], R)) {
				fputc(n ? ',' : ' ', stderr);
				fputc(' ', stderr);
				printref(i->arg[n], fn, stderr);
			}
	}
	fputc('\n', stderr);
	chk_nbad++;
	if (!chk_all)
		exit(1);
}

static void
chkreg(Fn *fn, Blk *b, Ins *i, Ref r, int k, char *what)
{
	int bk;

	if (rtype(r) != RTmp)
		return;
	bk = bank(r.val);
	if (bk < 0)
		fail(fn, b, i, "register outside the target's register file");
	if (k >= Kw && k <= Kd && bk != KBASE(k))
		fail(fn, b, i, what);
}

static void
chkins(Fn *fn, Blk *b, Ins *i)
{
	Shape *s;
	int k0, k1, kt, n, nmem;

	if (i->op <= Oxxx || i->op >= NOp) {
		fail(fn, b, i, "unknown operation");
		return;
	}
	s = &shape[opshape[i->op]];
	if (opshape[i->op] == SBad)
		fail(fn, b, i, "operation must be lowered before the emitter");
	if (opshape[i->op] == SNop)
		return;
	kt = kind(i->to);
	k0 = kind(i->arg[0]);
	k1 = kind(i->arg[1]);
	if (i->op == Oswap) {
		/* hard rule (#536): an exchange is register to register */
		if (k0 != KR || k1 != KR)
			fail(fn, b, i, "swap operand is not a register");
		else if (bank(i->arg[0].val) != bank(i->arg[1].val))
			fail(fn, b, i, "swap across register banks");
		else if ((T.rglob & BIT(i->arg[0].val)) || (T.rglob & BIT(i->arg[1].val)))
			fail(fn, b, i, "swap writes a globally live register");
	}
	if ((kt|k0|k1) & KV)
		fail(fn, b, i, "virtual temporary after register allocation");
	if (!(kt & s->to))
		fail(fn, b, i, "result operand kind");
	if (!(k0 & s->a0))
		fail(fn, b, i, "first operand kind");
	if (!(k1 & s->a1))
		fail(fn, b, i, "second operand kind");
	if (!(opcls[i->op] & (1 << i->cls)))
		fail(fn, b, i, "operation has no such class on this target");
	if (s->vmem) {
		/* amd64 takes spill slots and isel addresses as operands
		 * (the first one moved into the result register), arm64
		 * none in arithmetic */
		nmem = !!(k0 & KMEM) + !!(k1 & KMEM);
		if (nmem > chk_maxmem)
			fail(fn, b, i, "more memory operands than the target encodes");
	}
	/* register banks: the result has the class of the operation, the
	 * operands the class ops.h gives them (an address is Kl) */
	if (kt == KR && i->op != Ocall)
		chkreg(fn, b, i, i->to, i->cls, "result register bank");
	for (n=0; n<2; n++)
		if (kind(i->arg[n]) == KR) {
			int k = optab[i->op].argcls[n][i->cls];
			/* amd64 stores a stack argument with storel/storew
			 * whatever its class (sysv.c, winabi.c); both emitters
			 * encode an SSE source as movq/movd */
			if (n == 0 && chk_maxmem && (i->op == Ostorel || i->op == Ostorew))
				k = Kx;
			chkreg(fn, b, i, i->arg[n], k, "operand register bank");
		}
	/* globally live registers (stack and frame pointer, platform and
	 * reserved scratch registers) are never results, except the stack
	 * pointer moved by a stack adjustment */
	if (kt == KR && (T.rglob & BIT(i->to.val))) {
		if (i->to.val != qbe_check_sp
		|| (i->op != Oadd && i->op != Osub && i->op != Ocopy && i->op != Osalloc))
			fail(fn, b, i, "write to a globally live register");
	}
}

/* Terminators: a return carries the call descriptor of its returned
 * registers (abi1), a table jump or a remaining jnz its selector in a
 * register or a spill slot, every other jump nothing. */
static void
chkjmp(Fn *fn, Blk *b)
{
	int j, k, ok;

	j = b->jmp.type;
	k = kind(b->jmp.arg);
	if (j <= Jxxx || j >= NJmp)
		ok = 0;
	else if (isret(j) || j == Jretc)
		ok = k & (KN|KA);
	else if (j == Jjtbl || j == Jjnz)
		ok = k & (KR|KS);
	else if (j == Jjmp) /* a return merged into a shared exit keeps its descriptor */
		ok = k & (KN|KA);
	else
		ok = k & KN;
	if (!ok) {
		static char *jn[NJmp] = {
		#define X(j) [J##j] = #j,
			JMPS(X)
		#undef X
		};
		char m[64];
		snprintf(m, sizeof m, "operand kind %d of jump %s", k,
			j > Jxxx && j < NJmp ? jn[j] : "?");
		fail(fn, b, 0, m);
	}
	if (k == KR) {
		if (bank(b->jmp.arg.val) != 0)
			fail(fn, b, 0, "jump operand is not an integer register");
	}
	if (b->jtbl_owner) {
		Blk *o = b->jtbl_owner;
		if (j != Jjtbl || o == b || o->jtbl_owner
		|| o->jmp.type != Jjtbl || o->njtbl != b->njtbl || o->jtbl != b->jtbl
		|| o->id >= fn->nblk || fn->rpo[o->id] != o)
			fail(fn, b, 0, "invalid jtbl_owner");
	}
}

void
qbe_check_fn(Fn *fn)
{
	Blk *b;
	Ins *i;

	chk_nfn++;
	for (b=fn->start; b; b=b->link) {
		if (b->phi)
			fail(fn, b, 0, "phi after register allocation");
		for (i=b->ins; i<&b->ins[b->nins]; i++) {
			chkins(fn, b, i);
			chk_nins++;
		}
		chkjmp(fn, b);
	}
}

static void
stats(void)
{
	FILE *f;

	if (!chk_stats || !*chk_stats)
		return;
	f = fopen(chk_stats, "a");
	if (!f)
		return;
	fprintf(f, "qbe-check target=%s fns=%"PRIu64" ins=%"PRIu64" violations=%"PRIu64"\n",
		T.name, chk_nfn, chk_nins, chk_nbad);
	fclose(f);
}

static void
allexit(void)
{
	if (chk_nbad)
		_Exit(1);
}

/* Called once the target is known, before any input is read. */
void
qbe_check_init(void)
{
	if (!qbe_check)
		return;
	initshape();
	chk_maxmem = strncmp(T.name, "amd64", 5) == 0 ? 2 : 0;
	if (strncmp(T.name, "amd64", 5) == 0)
		amd64_check_abi();
	else if (strncmp(T.name, "arm64", 5) == 0)
		arm64_check_abi();
	else if (strcmp(T.name, "rv64") == 0)
		rv64_check_abi();
	if (qbe_check_sp < 0 || !(T.rglob & BIT(qbe_check_sp)))
		qbe_check_abifail("no globally live stack pointer", qbe_check_sp);
	chk_stats = getenv("PION_QBE_CHECK_STATS");
	chk_all = getenv("PION_QBE_CHECK_ALL") && strcmp(getenv("PION_QBE_CHECK_ALL"), "1") == 0;
	if (chk_all)
		atexit(allexit);
	if (chk_stats && *chk_stats)
		atexit(stats);
}

static char *(*abirname)(int);

/* Shared by the per-target ABI checks: `what` failed for T. */
void
qbe_check_abifail(char *what, int r)
{
	fprintf(stderr, "qbe: backend contract (-K): ABI table of %s: %s: %s\n",
		T.name, what, abirname ? abirname(r) : "?");
	exit(1);
}

/* The target's tables against the ABI: `vol` and `nonvol` list the
 * caller-saved and callee-saved registers of the platform (-1
 * terminated), `saved` every list of registers the emitters save in
 * prologues, `scratch` the registers an emitter writes without the
 * allocator knowing. */
void
qbe_check_abitab(int *vol, int *nonvol, int **saved, int *scratch, char *(*rname)(int))
{
	bits bvol, bnon, bsav, brs, b;
	int *r, **l, n;

	abirname = rname;
	bvol = bnon = bsav = brs = 0;
	for (r=vol; *r>=0; r++)
		bvol |= BIT(*r);
	for (r=nonvol; *r>=0; r++) {
		if (bvol & BIT(*r))
			qbe_check_abifail("register both caller- and callee-saved in the ABI spec", *r);
		bnon |= BIT(*r);
	}
	for (l=saved; *l; l++)
		for (r=*l; *r>=0; r++) {
			if (!(bnon & BIT(*r)))
				qbe_check_abifail("prologue saves a register the ABI does not preserve", *r);
			bsav |= BIT(*r);
		}
	n = 0;
	for (r=T.rsave; *r>=0; r++, n++) {
		if (bnon & BIT(*r))
			qbe_check_abifail("callee-saved register listed as caller-saved (T.rsave)", *r);
		if (!(bvol & BIT(*r)))
			qbe_check_abifail("T.rsave lists a register outside the ABI", *r);
		if (bank(*r) != (n >= T.nrsave[0]))
			qbe_check_abifail("T.rsave register in the wrong bank", *r);
		brs |= BIT(*r);
	}
	if (n != T.nrsave[0] + T.nrsave[1])
		qbe_check_abifail("T.rsave length differs from T.nrsave", n);
	for (n=0; n<T.ngpr+T.nfpr; n++) {
		int reg = n < T.ngpr ? T.gpr0 + n : T.fpr0 + n - T.ngpr;
		b = BIT(reg);
		if (T.rglob & b)
			continue;
		if (bvol & b) {
			if (!(brs & b))
				qbe_check_abifail("caller-saved register missing from T.rsave", reg);
		} else if (bnon & b) {
			if (!(bsav & b))
				qbe_check_abifail("allocatable callee-saved register no prologue saves", reg);
		} else
			qbe_check_abifail("allocatable register unknown to the ABI spec", reg);
	}
	for (r=scratch; *r>=0; r++)
		if ((bnon & BIT(*r)) && !(bsav & BIT(*r)))
			qbe_check_abifail("emitter scratch register is callee-saved but never saved", *r);
}
