#include "all.h"
#include <limits.h>

/* For x86_64, do the following:
 *
 * - check that constants are used only in
 *   places allowed
 * - ensure immediates always fit in 32b
 * - expose machine register contraints
 *   on instructions like division.
 * - implement fast locals (the streak of
 *   constant allocX in the first basic block)
 * - recognize complex addressing modes
 *
 * Invariant: the use counts that are used
 *            in sel() must be sound.  This
 *            is not so trivial, maybe the
 *            dce should be moved out...
 */

typedef struct {
	Num *v;
	int *touched;
	int count;
} AddrNums;

static int amatch(Addr *, AddrNums *, Ref, Fn *);

static int
noimm(Ref r, Fn *fn)
{
	int64_t val;

	if (rtype(r) != RCon)
		return 0;
	switch (fn->con[r.val].type) {
	case CAddr:
		/* we only support the 'small'
		 * code model of the ABI, this
		 * means that we can always
		 * address data with 32bits
		 */
		return 0;
	case CBits:
		val = fn->con[r.val].bits.i;
		return (val < INT32_MIN || val > INT32_MAX);
	default:
		die("invalid constant");
	}
}

static int
rslot(Ref r, Fn *fn)
{
	if (rtype(r) != RTmp)
		return -1;
	return fn->tmp[r.val].slot;
}

static int
hascon(Ref r, Con **pc, Fn *fn)
{
	switch (rtype(r)) {
	case RCon:
		*pc = &fn->con[r.val];
		return 1;
	case RMem:
		*pc = &fn->mem[r.val].offset;
		return 1;
	default:
		return 0;
	}
}

static void
fixarg(Ref *r, int k, Ins *i, Fn *fn)
{
	char buf[32];
	Addr a, *m;
	Con cc, *c;
	Ref r0, r1, r2, r3;
	int s, n, op;

	r1 = r0 = *r;
	s = rslot(r0, fn);
	op = i ? i->op : Ocopy;
	if (KBASE(k) == 1 && rtype(r0) == RCon) {
		if (op == Ocopy
		&& fn->con[r0.val].type == CBits
		&& (k == Kd ? fn->con[r0.val].bits.i == 0
		            : (uint32_t)fn->con[r0.val].bits.i == 0))
			return;
		/* load floating points from memory
		 * slots, they can't be used as
		 * immediates
		 */
		r1 = MEM(fn->nmem);
		vgrow(&fn->mem, ++fn->nmem);
		memset(&a, 0, sizeof a);
		a.offset.type = CAddr;
		n = stashbits(fn->con[r0.val].bits.i, KWIDE(k) ? 8 : 4);
		/* quote the name so that we do not
		 * add symbol prefixes on the apple
		 * target variant
		 */
		sprintf(buf, "\"%sfp%d\"", T.asloc, n);
		a.offset.sym.id = intern(buf);
		fn->mem[fn->nmem-1] = a;
	}
	else if (op == Ocall && r == &i->arg[0]
	&& rtype(r0) == RCon && fn->con[r0.val].type != CAddr) {
		/* use a temporary register so that we
		 * produce an indirect call
		 */
		r1 = newtmp("isel", Kl, fn);
		emit(Ocopy, Kl, r1, r0, R);
	}
	else if (op != Ocopy && k == Kl && noimm(r0, fn)) {
		/* load constants that do not fit in
		 * a 32bit signed integer into a
		 * long temporary
		 */
		r1 = newtmp("isel", Kl, fn);
		emit(Ocopy, Kl, r1, r0, R);
	}
	else if (s != -1) {
		/* load fast locals' addresses into
		 * temporaries right before the
		 * instruction
		 */
		r1 = newtmp("isel", Kl, fn);
		emit(Oaddr, Kl, r1, SLOT(s), R);
	}
	else if (op != Ocall && hascon(r0, &c, fn)
	&& c->type == CAddr && ((c->sym.type & SExt)
	 || (T.apple && c->sym.type == SThr)
	 || c->bits.i < -(INT64_C(1) << 24) || c->bits.i > (INT64_C(1) << 24))) {
		Con orig = *c;
		r1 = newtmp("isel", Kl, fn);
		if (orig.bits.i) {
			r2 = newtmp("isel", Kl, fn);
			/* flag-neutral: this may sit between cmp and jcc/cmov */
			r3 = R;
			memset(&a, 0, sizeof a);
			a.base = r2;
			a.scale = 1;
			if (orig.bits.i < INT32_MIN || orig.bits.i > INT32_MAX) {
				cc = (Con){.type = CBits};
				cc.bits.i = orig.bits.i;
				r3 = newcon(&cc, fn);
				a.index = newtmp("isel", Kl, fn);
			} else {
				a.offset = (Con){.type = CBits};
				a.offset.bits.i = orig.bits.i;
			}
			vgrow(&fn->mem, ++fn->nmem);
			fn->mem[fn->nmem-1] = a;
			emit(Oaddr, Kl, r1, MEM(fn->nmem-1), R);
			if (!req(a.index, R))
				emit(Ocopy, Kl, a.index, r3, R);
		} else
			r2 = r1;
		if (T.apple && (orig.sym.type & SThr)) {
			emit(Ocopy, Kl, r2, TMP(RAX), R);
			r2 = newtmp("isel", Kl, fn);
			r3 = newtmp("isel", Kl, fn);
			emit(Ocall, 0, R, r3, CALL(17));
			emit(Ocopy, Kl, TMP(RDI), r2, R);
			emit(Oload, Kl, r3, r2, R);
		}
		cc = orig;
		cc.bits.i = 0;
		r3 = newcon(&cc, fn);
		emit(Oaddr, Kl, r2, r3, R);
		if (rtype(r0) == RMem) {
			m = &fn->mem[r0.val];
			m->offset.type = CUndef;
			m->base = r1;
			r1 = r0;
		}
	}
	else if (!((isstore(op) || isvstore(op)) && r == &i->arg[1])
	&& !isload(op) && !isvload(op) && op != Ocall && rtype(r0) == RCon
	&& fn->con[r0.val].type == CAddr) {
		/* turn address operands into
		 * lea/mov instructions
		 */
		r1 = newtmp("isel", Kl, fn);
		emit(Oaddr, Kl, r1, r0, R);
	}
	else if (rtype(r0) == RMem) {
		/* eliminate memory operands of
		 * the form $foo(%rip, ...)
		 */
		m = &fn->mem[r0.val];
		if (req(m->base, R))
		if (m->offset.type == CAddr) {
			r0 = newtmp("isel", Kl, fn);
			emit(Oaddr, Kl, r0, newcon(&m->offset, fn), R);
			m->offset.type = CUndef;
			m->base = r0;
		}
	}
	else if (isxsel(op) && rtype(*r) == RCon) {
		r1 = newtmp("isel", i->cls, fn);
		emit(Ocopy, i->cls, r1, *r, R);
	}
	*r = r1;
}

static void
seladdr(Ref *r, AddrNums *tn, Fn *fn)
{
	Addr a;
	Ref r0;

	r0 = *r;
	if (rtype(r0) == RTmp) {
		memset(&a, 0, sizeof a);
		if (!amatch(&a, tn, r0, fn))
			return;
		if (!req(a.base, R))
		if (a.offset.type == CAddr) {
			/* apple as does not support
			 * $foo(%r0, %r1, M); try to
			 * rewrite it or bail out if
			 * impossible
			 */
			if (!req(a.index, R) || rtype(a.base) != RTmp)
				return;
			else {
				a.index = a.base;
				a.scale = 1;
				a.base = R;
			}
		}
		chuse(r0, -1, fn);
		vgrow(&fn->mem, ++fn->nmem);
		fn->mem[fn->nmem-1] = a;
		chuse(a.base, +1, fn);
		chuse(a.index, +1, fn);
		*r = MEM(fn->nmem-1);
	}
}

static int
cmpswap(Ref arg[2], int op)
{
	switch (op) {
	case NCmpI+Cflt:
	case NCmpI+Cfle:
		return 1;
	case NCmpI+Cfgt:
	case NCmpI+Cfge:
		return 0;
	}
	return rtype(arg[0]) == RCon;
}

static void
selcmp(Ref arg[2], int k, int swap, Fn *fn)
{
	Ref r;
	Ins *icmp;

	if (swap) {
		r = arg[1];
		arg[1] = arg[0];
		arg[0] = r;
	}
	emit(Oxcmp, k, R, arg[1], arg[0]);
	icmp = curi;
	if (rtype(arg[0]) == RCon) {
		assert(k != Kw);
		icmp->arg[1] = newtmp("isel", k, fn);
		emit(Ocopy, k, icmp->arg[1], arg[0], R);
		fixarg(&curi->arg[0], k, curi, fn);
	}
	fixarg(&icmp->arg[0], k, icmp, fn);
	fixarg(&icmp->arg[1], k, icmp, fn);
}

static int
is_zero_cbits(Ref r, int k, Fn *fn)
{
	Con *con;
	int64_t v;

	if (rtype(r) != RCon)
		return 0;
	con = &fn->con[r.val];
	if (con->type != CBits)
		return 0;
	v = KWIDE(k) ? con->bits.i : (int64_t)(int32_t)(uint32_t)con->bits.i;
	return v == 0;
}

static int
is_test_arg_ok(Ref r, int k, Fn *fn)
{
	Con *con;

	if (rtype(r) == RTmp)
		return !isreg(r);
	if (rtype(r) == RCon) {
		con = &fn->con[r.val];
		if (con->type != CBits)
			return 0;
		if (k == Kl && noimm(r, fn))
			return 0;
		return 1;
	}
	return 0;
}

static int
selandtest(Blk *b, Ins *lim, Ref arg[2], int k, int c, Fn *fn)
{
	Ref a, a0, a1;
	Tmp *ta;
	Ins *fi2, *it;

	if (KBASE(k) != 0 || (c != Cieq && c != Cine))
		return 0;
	if (is_zero_cbits(arg[1], k, fn))
		a = arg[0];
	else if (is_zero_cbits(arg[0], k, fn))
		a = arg[1];
	else
		return 0;
	if (rtype(a) != RTmp || isreg(a))
		return 0;
	ta = &fn->tmp[a.val];
	if (ta->nuse != 1 || ta->ndef != 1 || ta->bid != b->id)
		return 0;
	fi2 = ta->def;
	if (!fi2 || fi2 < b->ins || fi2 >= lim)
		return 0;
	if (fi2->op != Oand || fi2->cls != k || !req(fi2->to, a))
		return 0;
	a0 = fi2->arg[0];
	a1 = fi2->arg[1];
	if (!is_test_arg_ok(a0, k, fn) || !is_test_arg_ok(a1, k, fn))
		return 0;
	if (rtype(a0) != RTmp && rtype(a1) != RTmp)
		return 0;
	if (rtype(a1) == RCon) {
		Ref t = a0;
		a0 = a1;
		a1 = t;
	}
	*fi2 = (Ins){.op = Onop};
	chuse(a, -1, fn);
	emit(Oxtest, k, R, a0, a1);
	it = curi;
	fixarg(&it->arg[0], k, it, fn);
	fixarg(&it->arg[1], k, it, fn);
	return 1;
}

static int
match_clz_fold(Blk *b, Ins *ip, Ref x, int k, Fn *fn, int check_nuse, Ins **cpy_out, Ins **clz_out)
{
	Tmp *tx, *ty;
	Ins *d, *cpy = 0;

	if (rtype(x) != RTmp || isreg(x))
		return 0;
	tx = &fn->tmp[x.val];
	if ((check_nuse && tx->nuse != 1) || tx->ndef != 1 || tx->bid != b->id || tx->slot != -1)
		return 0;
	d = tx->def;
	if (!d || d < b->ins || d >= ip || !req(d->to, x))
		return 0;
	if (d->op == Ocopy && k == Kw && d->cls == Kw) {
		Ref y = d->arg[0];
		if (rtype(y) != RTmp || isreg(y))
			return 0;
		ty = &fn->tmp[y.val];
		if ((check_nuse && ty->nuse != 1) || ty->ndef != 1 || ty->bid != b->id || ty->slot != -1)
			return 0;
		cpy = d;
		d = ty->def;
		if (!d || d < b->ins || d >= cpy || !req(d->to, y)
		|| d->op != Oclz || d->cls != Kl)
			return 0;
	} else if (d->op != Oclz || !(d->cls == k || (k == Kw && d->cls == Kl))) {
		return 0;
	}
	if (isreg(d->arg[0]) || (rtype(d->arg[0]) == RTmp && fn->tmp[d->arg[0].val].slot != -1))
		return 0;
	*cpy_out = cpy;
	*clz_out = d;
	return 1;
}

static int
match_clz_op(Ins *ip, Blk *b, Fn *fn, int check_nuse, Ref *x_out, Ins **cpy_out, Ins **clz_out)
{
	int k, ck, nb, is_sub;
	Ref x = R, conref = R;
	Ins *cpy = 0, *clz_i = 0;
	Con *c;
	uint64_t cv;

	if (!ip || !b || (ip->op != Oxor && ip->op != Osub))
		return 0;
	k = ip->cls;
	if (k != Kw && k != Kl)
		return 0;
	is_sub = (ip->op == Osub);
	if (is_sub) {
		if (rtype(ip->arg[0]) == RCon && rtype(ip->arg[1]) == RTmp)
			conref = ip->arg[0], x = ip->arg[1];
	} else {
		if (rtype(ip->arg[0]) == RCon && rtype(ip->arg[1]) == RTmp)
			conref = ip->arg[0], x = ip->arg[1];
		else if (rtype(ip->arg[1]) == RCon && rtype(ip->arg[0]) == RTmp)
			conref = ip->arg[1], x = ip->arg[0];
	}
	if (req(x, R))
		return 0;
	c = &fn->con[conref.val];
	if (c->type != CBits)
		return 0;
	cv = KWIDE(k) ? (uint64_t)c->bits.i : (uint64_t)(uint32_t)c->bits.i;
	if (cv != 31 && cv != 63)
		return 0;
	if (!match_clz_fold(b, ip, x, k, fn, check_nuse, &cpy, &clz_i))
		return 0;
	ck = clz_i->cls;
	nb = KWIDE(ck) ? 64 : 32;
	if (cv != (uint64_t)(nb - 1))
		return 0;
	*x_out = x;
	*cpy_out = cpy;
	*clz_out = clz_i;
	return 1;
}

static int
can_fold_clz_op(Ins *ip, Blk *b, Fn *fn)
{
	Ref x;
	Ins *cpy, *clz_i;

	/* Ignore nuse here so dead lflag=1 instructions (e.g. Ocopy) dropped
	 * during sel() cannot flip a clz fold on after flagi() trusted ZF. */
	return match_clz_op(ip, b, fn, 0, &x, &cpy, &clz_i);
}

static int
try_fold_clz_op(Ins i, Blk *b, Ins *ip, Fn *fn)
{
	int k = i.cls, ck, nb;
	int is_sub = (i.op == Osub);
	Ref x = R, a, n, t, r, r0;
	Ins *cpy = 0, *clz_i = 0, *i1;

	if (!match_clz_op(ip, b, fn, 1, &x, &cpy, &clz_i))
		return 0;
	ck = clz_i->cls;
	nb = KWIDE(ck) ? 64 : 32;
	a = clz_i->arg[0];
	if (cpy) {
		chuse(cpy->arg[0], -1, fn);
		*cpy = (Ins){.op = Onop};
	}
	chuse(x, -1, fn);
	*clz_i = (Ins){.op = Onop};
	n = newtmp("isel", ck, fn);
	t = newtmp("isel", ck, fn);
	if (k != ck) {
		r = newtmp("isel", ck, fn);
		emit(Ocopy, k, i.to, r, R);
	} else {
		r = i.to;
	}
	/* bsr gives (N - 1) - clz(a) for a != 0, and ZF selects the a == 0 result:
	 * clz(0) ^ (N - 1) == 2N - 1, (N - 1) - clz(0) == -1. */
	emit(Oxselieq, ck, r, n, t);
	emit(Oxbsr, ck, t, a, R);
	i1 = curi;
	emit(Ocopy, ck, n, getcon(is_sub ? -1 : 2 * nb - 1, fn), R);
	if (rtype(a) == RCon) {
		r0 = newtmp("isel", ck, fn);
		i1->arg[0] = r0;
		emit(Ocopy, ck, r0, a, R);
		fixarg(&curi->arg[0], ck, curi, fn);
	}
	return 1;
}

static void
sel(Ins i, Blk *b, Ins *ip, AddrNums *tn, Fn *fn)
{
	Ref r0, r1, tmp[7];
	int x, j, k, kc, sh, swap;
	Ins *i0, *i1;

	if (rtype(i.to) == RTmp)
	if (!isreg(i.to) && !isreg(i.arg[0]) && !isreg(i.arg[1]))
	if (fn->tmp[i.to.val].nuse == 0) {
		chuse(i.arg[0], -1, fn);
		chuse(i.arg[1], -1, fn);
		return;
	}
	i0 = curi;
	k = i.cls;
	switch (i.op) {
	case Odiv:
	case Orem:
	case Oudiv:
	case Ourem:
		if (KBASE(k) == 1)
			goto Emit;
		if ((i.op == Odiv || i.op == Orem) && rtype(i.arg[1]) == RCon
		&& fn->con[i.arg[1].val].type == CBits) {
			int W = KWIDE(k) ? 64 : 32;
			int64_t d = KWIDE(k) ? fn->con[i.arg[1].val].bits.i
				: (int64_t)(int32_t)fn->con[i.arg[1].val].bits.i;
			int64_t min_d = KWIDE(k) ? INT64_MIN : (int64_t)INT32_MIN;
			if (d != min_d && (d >= 2 || d <= -2)) {
				uint64_t ad = d < 0 ? (uint64_t)(0ULL - (uint64_t)d) : (uint64_t)d;
				Ref rx = i.arg[0];
				int need_fix_x = (rtype(rx) == RCon || rslot(rx, fn) != -1);
				if (need_fix_x)
					rx = newtmp("div", k, fn);

				if ((ad & (ad - 1ULL)) == 0) {
					int sh = 0;
					while ((1ULL << sh) != ad)
						sh++;
					Ref q, t1, t2;
					if (i.op == Orem) {
						Ref prod = newtmp("div", k, fn);
						q = newtmp("div", k, fn);
						emit(Osub, k, i.to, rx, prod);
						emit(Oshl, k, prod, q, getcon(sh, fn));
					} else if (d < 0) {
						q = newtmp("div", k, fn);
						emit(Oneg, k, i.to, q, R);
					} else {
						q = i.to;
					}
					t2 = newtmp("div", k, fn);
					t1 = newtmp("div", k, fn);
					emit(Osar, k, q, t2, getcon(sh, fn));
					emit(Oadd, k, t2, rx, t1);
					if (sh == 1) {
						emit(Oshr, k, t1, rx, getcon(W - 1, fn));
					} else {
						Ref t0 = newtmp("div", k, fn);
						emit(Oshr, k, t1, t0, getcon(W - sh, fn));
						emit(Osar, k, t0, rx, getcon(W - 1, fn));
					}
				} else {
					MagicS mg = KWIDE(k) ? magic_s64(d) : magic_s32((int32_t)d);
					Ref q, q2, q1, q0, sgn, mreg;
					if (i.op == Orem) {
						Ref prod = newtmp("div", k, fn);
						q = newtmp("div", k, fn);
						emit(Osub, k, i.to, rx, prod);
						emit(Omul, k, prod, q, getcon(d, fn));
						fixarg(&curi->arg[1], k, curi, fn);
					} else {
						q = i.to;
					}
					q2 = newtmp("div", k, fn);
					sgn = newtmp("div", k, fn);
					emit(Oadd, k, q, q2, sgn);
					emit(Oshr, k, sgn, q2, getcon(W - 1, fn));
					if (mg.s > 0) {
						q1 = newtmp("div", k, fn);
						emit(Osar, k, q2, q1, getcon(mg.s, fn));
					} else {
						q1 = q2;
					}
					if (mg.add != 0) {
						q0 = newtmp("div", k, fn);
						emit(mg.add > 0 ? Oadd : Osub, k, q1, q0, rx);
					} else {
						q0 = q1;
					}
					mreg = newtmp("div", k, fn);
					emit(Ocopy, k, q0, TMP(RDX), R);
					emit(Ocopy, k, R, TMP(RAX), R);
					emit(Oximul, k, TMP(RDX), mreg, R);
					emit(Ocopy, k, TMP(RAX), rx, R);
					emit(Ocopy, k, mreg, getcon(mg.m, fn), R);
				}
				if (need_fix_x) {
					emit(Ocopy, k, rx, i.arg[0], R);
					fixarg(&curi->arg[0], k, curi, fn);
				}
				break;
			}
		}
		if (i.op == Odiv || i.op == Oudiv)
			r0 = TMP(RAX), r1 = TMP(RDX);
		else
			r0 = TMP(RDX), r1 = TMP(RAX);
		emit(Ocopy, k, i.to, r0, R);
		emit(Ocopy, k, R, r1, R);
		if (rtype(i.arg[1]) == RCon) {
			/* immediates not allowed for
			 * divisions in x86
			 */
			r0 = newtmp("isel", k, fn);
		} else
			r0 = i.arg[1];
		if (fn->tmp[r0.val].slot != -1)
			err("unlikely argument %%%s in %s",
				fn->tmp[r0.val].name, optab[i.op].name);
		if (i.op == Odiv || i.op == Orem) {
			emit(Oxidiv, k, R, r0, R);
			emit(Osign, k, TMP(RDX), TMP(RAX), R);
		} else {
			emit(Oxdiv, k, R, r0, R);
			emit(Ocopy, k, TMP(RDX), CON_Z, R);
		}
		emit(Ocopy, k, TMP(RAX), i.arg[0], R);
		fixarg(&curi->arg[0], k, curi, fn);
		if (rtype(i.arg[1]) == RCon)
			emit(Ocopy, k, r0, i.arg[1], R);
		break;
	case Oumulh: {
		Ref a0 = i.arg[0], a1 = i.arg[1];
		if (rtype(a1) == RCon && rtype(a0) != RCon) {
			Ref t = a0;
			a0 = a1;
			a1 = t;
		}
		emit(Ocopy, Kl, i.to, TMP(RDX), R);
		emit(Ocopy, Kl, R, TMP(RAX), R);
		if (rtype(a1) == RCon || rslot(a1, fn) != -1)
			r0 = newtmp("isel", Kl, fn);
		else
			r0 = a1;
		emit(Oxmul, Kl, TMP(RDX), r0, R);
		emit(Ocopy, Kl, TMP(RAX), a0, R);
		fixarg(&curi->arg[0], Kl, curi, fn);
		if (!req(r0, a1)) {
			emit(Ocopy, Kl, r0, a1, R);
			fixarg(&curi->arg[0], Kl, curi, fn);
		}
		break;
	}
	case Octz:
	case Oclz: {
		/* Baseline x86-64 only (no BMI1 tzcnt / ABM lzcnt).
		 * bsf/bsr set ZF on a zero source and leave their
		 * destination undefined, so a cmove supplies the
		 * defined result for 0 (N = 32 or 64):
		 *   ctz: n = N;      t = bsf a;  to = ZF ? n : t
		 *   clz: n = 2N - 1; t = bsr a;  to = (ZF ? n : t) ^ (N - 1)
		 * For a != 0, bsr is 31 - clz (63 - clz), and xor with
		 * N - 1 maps it back; 2N - 1 maps to N. Nothing between
		 * the bsf/bsr and the cmove writes the flags: the
		 * constant is materialized before them and the
		 * register allocator only inserts mov/xchg. */
		int nb = KWIDE(k) ? 64 : 32;
		Ref a = i.arg[0], n, t, r;

		n = newtmp("isel", k, fn);
		t = newtmp("isel", k, fn);
		r = i.to;
		if (i.op == Oclz) {
			r = newtmp("isel", k, fn);
			emit(Oxor, k, i.to, r, getcon(nb - 1, fn));
		}
		emit(Oxselieq, k, r, n, t);
		emit(i.op == Octz ? Oxbsf : Oxbsr, k, t, a, R);
		i1 = curi;
		emit(Ocopy, k, n, getcon(i.op == Octz ? nb : 2 * nb - 1, fn), R);
		if (rtype(a) == RCon || rslot(a, fn) != -1) {
			r0 = newtmp("isel", k, fn);
			i1->arg[0] = r0;
			emit(Ocopy, k, r0, a, R);
			fixarg(&curi->arg[0], k, curi, fn);
		}
		break;
	}
	case Osar:
	case Oshr:
	case Oshl:
	case Oror:
		r0 = i.arg[1];
		if (rtype(r0) == RCon)
			goto Emit;
		if (fn->tmp[r0.val].slot != -1)
			err("unlikely argument %%%s in %s",
				fn->tmp[r0.val].name, optab[i.op].name);
		if (ip && rtype(r0) == RTmp && !isreg(r0) && !req(i.arg[0], r0)) {
			Tmp *ta = &fn->tmp[r0.val];
			if (ta->nuse == 1 && ta->ndef == 1 && ta->bid == b->id && ta->slot == -1) {
				Ins *fi2 = ta->def;
				if (fi2 && fi2 >= b->ins && fi2 < ip
				&& fi2->op == Oand && (fi2->cls == Kw || fi2->cls == Kl)
				&& req(fi2->to, r0)) {
					Ref a0 = fi2->arg[0], a1 = fi2->arg[1], src = R, conref = R;
					if (rtype(a0) == RCon && rtype(a1) == RTmp)
						conref = a0, src = a1;
					else if (rtype(a1) == RCon && rtype(a0) == RTmp)
						conref = a1, src = a0;
					if (!req(src, R) && !isreg(src) && fn->tmp[src.val].slot == -1) {
						Con *c = &fn->con[conref.val];
						uint64_t want = (k == Kl) ? 63ULL : 31ULL;
						if (c->type == CBits && ((uint64_t)c->bits.i & want) == want) {
							*fi2 = (Ins){.op = Onop};
							chuse(r0, -1, fn);
							r0 = src;
						}
					}
				}
			}
		}
		i.arg[1] = TMP(RCX);
		emit(Ocopy, Kw, R, TMP(RCX), R);
		emiti(i);
		i1 = curi;
		emit(Ocopy, Kw, TMP(RCX), r0, R);
		fixarg(&i1->arg[0], argcls(&i, 0), i1, fn);
		break;
	case Ouwtof:
		r0 = newtmp("utof", Kl, fn);
		emit(Osltof, k, i.to, r0, R);
		emit(Oextuw, Kl, r0, i.arg[0], R);
		fixarg(&curi->arg[0], k, curi, fn);
		break;
	case Oultof:
		/* %mask =l and %arg.0, 1
		 * %isbig =l shr %arg.0, 63
		 * %divided =l shr %arg.0, %isbig
		 * %or =l or %mask, %divided
		 * %float =d sltof %or
		 * %cast =l cast %float
		 * %addend =l shl %isbig, 52
		 * %sum =l add %cast, %addend
		 * %result =d cast %sum
		 */
		r0 = newtmp("utof", k, fn);
		if (k == Ks)
			kc = Kw, sh = 23;
		else
			kc = Kl, sh = 52;
		for (j=0; j<4; j++)
			tmp[j] = newtmp("utof", Kl, fn);
		for (; j<7; j++)
			tmp[j] = newtmp("utof", kc, fn);
		emit(Ocast, k, i.to, tmp[6], R);
		emit(Oadd, kc, tmp[6], tmp[4], tmp[5]);
		emit(Oshl, kc, tmp[5], tmp[1], getcon(sh, fn));
		emit(Ocast, kc, tmp[4], r0, R);
		emit(Osltof, k, r0, tmp[3], R);
		emit(Oor, Kl, tmp[3], tmp[0], tmp[2]);
		emit(Oshr, Kl, tmp[2], i.arg[0], tmp[1]);
		sel(*curi++, b, 0, 0, fn);
		emit(Oshr, Kl, tmp[1], i.arg[0], getcon(63, fn));
		fixarg(&curi->arg[0], Kl, curi, fn);
		emit(Oand, Kl, tmp[0], i.arg[0], getcon(1, fn));
		fixarg(&curi->arg[0], Kl, curi, fn);
		break;
	case Ostoui:
		i.op = Ostosi;
		kc = Ks;
		tmp[4] = getcon(0xdf000000, fn);
		goto Oftoui;
	case Odtoui:
		i.op = Odtosi;
		kc = Kd;
		tmp[4] = getcon(0xc3e0000000000000, fn);
	Oftoui:
		if (k == Kw) {
			r0 = newtmp("ftou", Kl, fn);
			emit(Ocopy, Kw, i.to, r0, R);
			i.cls = Kl;
			i.to = r0;
			goto Emit;
		}
		/* %try0 =l {s,d}tosi %fp
		 * %mask =l sar %try0, 63
		 *
		 *    mask is all ones if the first
		 *    try was oob, all zeroes o.w.
		 *
		 * %fps ={s,d} sub %fp, (1<<63)
		 * %try1 =l {s,d}tosi %fps
		 *
		 * %tmp =l and %mask, %try1
		 * %res =l or %tmp, %try0
		 */
		r0 = newtmp("ftou", kc, fn);
		for (j=0; j<4; j++)
			tmp[j] = newtmp("ftou", Kl, fn);
		emit(Oor, Kl, i.to, tmp[0], tmp[3]);
		emit(Oand, Kl, tmp[3], tmp[2], tmp[1]);
		emit(i.op, Kl, tmp[2], r0, R);
		emit(Oadd, kc, r0, tmp[4], i.arg[0]);
		i1 = curi; /* fixarg() can change curi */
		fixarg(&i1->arg[0], kc, i1, fn);
		fixarg(&i1->arg[1], kc, i1, fn);
		emit(Osar, Kl, tmp[1], tmp[0], getcon(63, fn));
		emit(i.op, Kl, tmp[0], i.arg[0], R);
		fixarg(&curi->arg[0], Kl, curi, fn);
		break;
	case Onop:
		break;
	case Oaddr:
		/* amd64_win vastart: address of a caller (home) slot */
		if (rtype(i.arg[0]) != RSlot)
			die("unknown instruction addr");
		emiti(i);
		break;
	case Ostored:
	case Ostores:
	case Ostorel:
	case Ostorew:
	case Ostorevw:
	case Ostoreh:
	case Ostorevh:
	case Ostoreb:
		if (rtype(i.arg[0]) == RCon) {
			if (i.op == Ostored)
				i.op = Ostorel;
			if (i.op == Ostores)
				i.op = Ostorew;
		}
		seladdr(&i.arg[1], tn, fn);
		goto Emit;
	case_Oload:
		seladdr(&i.arg[0], tn, fn);
		goto Emit;
	case Odbgloc:
	case Ocall:
	case Osalloc:
	case Ocopy:
	case Oadd:
	case Oneg:
	case Obswap:
	case Omul:
	case Oand:
	case Oor:
	case Oxtest:
		goto Emit;
	case Osub:
	case Oxor:
		if (try_fold_clz_op(i, b, ip, fn))
			break;
		goto Emit;
	case Ostosi:
	case Odtosi:
	case Oswtof:
	case Osltof:
	case Oexts:
	case Otruncd:
	case Osqrt:
	case Ocast:
	case_Oxsel:
	case_Oext:
Emit:
		emiti(i);
		i1 = curi; /* fixarg() can change curi */
		fixarg(&i1->arg[0], argcls(&i, 0), i1, fn);
		fixarg(&i1->arg[1], argcls(&i, 1), i1, fn);
		break;
	case Ofloor:
	case Oceil:
	case Otrunc:
		die("unreachable");
	case Oalloc4:
	case Oalloc8:
	case Oalloc16:
		salloc(i.to, i.arg[0], fn);
		break;
	default:
		if (isext(i.op))
			goto case_Oext;
		if (isxsel(i.op))
			goto case_Oxsel;
		if (isload(i.op) || isvload(i.op))
			goto case_Oload;
		if (iscmp(i.op, &kc, &x)) {
			switch (x) {
			case NCmpI+Cfeq:
				/* zf is set when operands are
				 * unordered, so we may have to
				 * check pf
				 */
				r0 = newtmp("isel", Kw, fn);
				r1 = newtmp("isel", Kw, fn);
				emit(Oand, Kw, i.to, r0, r1);
				emit(Oflagfo, k, r1, R, R);
				i.to = r0;
				break;
			case NCmpI+Cfne:
				r0 = newtmp("isel", Kw, fn);
				r1 = newtmp("isel", Kw, fn);
				emit(Oor, Kw, i.to, r0, r1);
				emit(Oflagfuo, k, r1, R, R);
				i.to = r0;
				break;
			}
			swap = cmpswap(i.arg, x);
			if (swap)
				x = cmpop(x);
			emit(Oflag+x, k, i.to, R, R);
			if (!ip || !selandtest(b, ip, i.arg, kc, x, fn))
				selcmp(i.arg, kc, swap, fn);
			break;
		}
		die("unknown instruction %s", optab[i.op].name);
	}

	while (i0>curi && --i0) {
		assert(rslot(i0->arg[0], fn) == -1);
		assert(rslot(i0->arg[1], fn) == -1);
	}
}

static Ins *
flagi(Ins *i0, Ins *i, Blk *b, Fn *fn)
{
	while (i>i0) {
		i--;
		if (amd64_op[i->op].zflag)
			return can_fold_clz_op(i, b, fn) ? 0 : i;
		if (amd64_op[i->op].lflag)
			continue;
		return 0;
	}
	return 0;
}

static Ins*
selsel(Fn *fn, Blk *b, Ins *i, AddrNums *tn)
{
	Ref r, cr[2];
	int c, k, dk, dc, swap, gencmp, gencpy;
	Ins *isel0, *isel1, *fi, *cmpfi;
	Tmp *t;

	assert(i->op == Osel1);
	for (isel0=i; b->ins<isel0; isel0--) {
		if (isel0->op == Osel0)
			break;
		assert(isel0->op == Osel1);
	}
	assert(isel0->op == Osel0);
	r = isel0->arg[0];
	assert(rtype(r) == RTmp);
	t = &fn->tmp[r.val];
	fi = flagi(b->ins, isel0, b, fn);
	cmpfi = 0;
	cr[0] = cr[1] = R;
	gencmp = gencpy = swap = 0;
	k = Kw;
	c = Cine;
	if (!fi || !req(fi->to, r)
	|| (fi->cls != Kw && !iscmp(fi->op, &dk, &dc))) {
		gencmp = 1;
		cr[0] = r;
		cr[1] = CON_Z;
	}
	else if (iscmp(fi->op, &k, &c)) {
		if (c == NCmpI+Cfeq
		|| c == NCmpI+Cfne) {
			/* these are selected as 'and'
			 * or 'or', so we check their
			 * result with Cine
			 */
			c = Cine;
			goto Other;
		}
		swap = cmpswap(fi->arg, c);
		if (swap)
			c = cmpop(c);
		if (t->nuse == 1) {
			gencmp = 1;
			cmpfi = fi;
			cr[0] = fi->arg[0];
			cr[1] = fi->arg[1];
			*fi = (Ins){.op = Onop};
		}
	}
	else if (fi->op == Oand && t->nuse == 1
	     && (rtype(fi->arg[0]) == RTmp ||
	         rtype(fi->arg[1]) == RTmp)) {
		fi->op = Oxtest;
		fi->to = R;
		if (rtype(fi->arg[1]) == RCon) {
			r = fi->arg[1];
			fi->arg[1] = fi->arg[0];
			fi->arg[0] = r;
		}
	}
	else {
	Other:
		/* since flags are not tracked in liveness,
		 * the result of the flag-setting instruction
		 * has to be marked as live (other uses may
		 * become dead later during isel)
		 */
		gencpy = 1;
	}
	/* generate conditional moves */
	for (isel1=i; isel0<isel1; --isel1) {
		isel1->op = Oxsel+c;
		sel(*isel1, b, 0, tn, fn);
	}
	assert(!gencmp || !gencpy);
	if (gencmp) {
		if (!cmpfi || !selandtest(b, cmpfi, cr, k, c, fn))
			selcmp(cr, k, swap, fn);
	}
	if (gencpy)
		emit(Ocopy, Kw, R, r, R);
	*isel0 = (Ins){.op = Onop};
	return isel0;
}

static void
seljmp(Blk *b, Fn *fn)
{
	Ref r;
	int c, k, dk, dc, swap;
	Ins *fi;
	Tmp *t;

	if (b->jmp.type == Jret0
	|| b->jmp.type == Jjmp
	|| b->jmp.type == Jhlt)
		return;
	if (b->jmp.type == Jjtbl) {
		if (rtype(b->jmp.arg) != RTmp) {
			r = newtmp("isel", Kw, fn);
			emit(Ocopy, Kw, r, b->jmp.arg, R);
			b->jmp.arg = r;
		}
		return;
	}
	assert(b->jmp.type == Jjnz);
	r = b->jmp.arg;
	t = &fn->tmp[r.val];
	b->jmp.arg = R;
	assert(rtype(r) == RTmp);
	if (b->s1 == b->s2) {
		chuse(r, -1, fn);
		b->jmp.type = Jjmp;
		b->s2 = 0;
		return;
	}
	fi = flagi(b->ins, &b->ins[b->nins], b, fn);
	if (!fi || !req(fi->to, r)
	|| (fi->cls != Kw && !iscmp(fi->op, &dk, &dc))) {
		selcmp((Ref[2]){r, CON_Z}, Kw, 0, fn);
		b->jmp.type = Jjf + Cine;
	}
	else if (iscmp(fi->op, &k, &c)
	     && c != NCmpI+Cfeq /* see sel(), selsel() */
	     && c != NCmpI+Cfne) {
		swap = cmpswap(fi->arg, c);
		if (swap)
			c = cmpop(c);
		if (t->nuse == 1) {
			if (!selandtest(b, fi, fi->arg, k, c, fn))
				selcmp(fi->arg, k, swap, fn);
			*fi = (Ins){.op = Onop};
		}
		b->jmp.type = Jjf + c;
	}
	else if (fi->op == Oand && t->nuse == 1
	     && (rtype(fi->arg[0]) == RTmp ||
	         rtype(fi->arg[1]) == RTmp)) {
		fi->op = Oxtest;
		fi->to = R;
		b->jmp.type = Jjf + Cine;
		if (rtype(fi->arg[1]) == RCon) {
			r = fi->arg[1];
			fi->arg[1] = fi->arg[0];
			fi->arg[0] = r;
		}
	}
	else {
		/* since flags are not tracked in liveness,
		 * the result of the flag-setting instruction
		 * has to be marked as live (other uses may
		 * become dead later during isel)
		 */
		emit(Ocopy, Kw, R, r, R);
		b->jmp.type = Jjf + Cine;
	}
}

enum {
	Pob,
	Pbis,
	Pois,
	Pobis,
	Pbi1,
	Pobi1,
};

/* mgen generated code
 *
 * (with-vars (o b i s)
 *   (patterns
 *     (ob   (add (con o) (tmp b)))
 *     (bis  (add (tmp b) (mul (tmp i) (con s 1 2 4 8))))
 *     (ois  (add (con o) (mul (tmp i) (con s 1 2 4 8))))
 *     (obis (add (con o) (tmp b) (mul (tmp i) (con s 1 2 4 8))))
 *     (bi1  (add (tmp b) (tmp i)))
 *     (obi1 (add (con o) (tmp b) (tmp i)))
 * ))
 */

static int
opn(int op, int l, int r)
{
	static uchar Oaddtbl[91] = {
		2,
		2,2,
		4,4,5,
		6,6,8,8,
		4,4,9,10,9,
		7,7,5,8,9,5,
		4,4,12,10,12,12,12,
		4,4,9,10,9,9,12,9,
		11,11,5,8,9,5,12,9,5,
		7,7,5,8,9,5,12,9,5,5,
		11,11,5,8,9,5,12,9,5,5,5,
		4,4,9,10,9,9,12,9,9,9,9,9,
		7,7,5,8,9,5,12,9,5,5,5,9,5,
	};
	int t;

	if (l < r)
		t = l, l = r, r = t;
	switch (op) {
	case Omul:
		if (2 <= l)
		if (r == 0) {
			return 3;
		}
		return 2;
	case Oadd:
		return Oaddtbl[(l + l*l)/2 + r];
	default:
		return 2;
	}
}

/* Every write to the numbering table first enters here.  Nonzero
 * states distinguish touched slots; state 2 is the default temporary.
 * opn() never returns 0, so a slot is recorded at most once per block
 * and touched[] needs one entry per temporary. */
static Num *
touch(AddrNums *tn, int t)
{
	Num *v = &tn->v[t];

	if (!v->n) {
		tn->touched[tn->count++] = t;
		v->n = 2;
	}
	return v;
}

static int
refn(Ref r, AddrNums *tn, Con *con)
{
	int64_t n;

	switch (rtype(r)) {
	case RTmp:
		return touch(tn, r.val)->n;
	case RCon:
		if (con[r.val].type != CBits)
			return 1;
		n = con[r.val].bits.i;
		if (n == 8 || n == 4 || n == 2 || n == 1)
			return 0;
		return 1;
	default:
		return INT_MIN;
	}
}

static bits match[13] = {
	[4] = BIT(Pob),
	[5] = BIT(Pbi1),
	[6] = BIT(Pob) | BIT(Pois),
	[7] = BIT(Pob) | BIT(Pobi1),
	[8] = BIT(Pbi1) | BIT(Pbis),
	[9] = BIT(Pbi1) | BIT(Pobi1),
	[10] = BIT(Pbi1) | BIT(Pbis) | BIT(Pobi1) | BIT(Pobis),
	[11] = BIT(Pob) | BIT(Pobi1) | BIT(Pobis),
	[12] = BIT(Pbi1) | BIT(Pobi1) | BIT(Pobis),
};

static uchar *matcher[] = {
	[Pbi1] = (uchar[]){
		1,3,1,3,2,0
	},
	[Pbis] = (uchar[]){
		5,1,8,5,27,1,5,1,2,5,13,3,1,1,3,3,3,2,0,1,
		3,3,3,2,3,1,0,1,29
	},
	[Pob] = (uchar[]){
		1,3,0,3,1,0
	},
	[Pobi1] = (uchar[]){
		5,3,9,9,10,33,12,35,45,1,5,3,11,9,7,9,4,9,
		17,1,3,0,3,1,3,2,0,3,1,1,3,0,34,1,37,1,5,2,
		5,7,2,7,8,37,29,1,3,0,1,32
	},
	[Pobis] = (uchar[]){
		5,2,10,7,11,19,49,1,1,3,3,3,2,1,3,0,3,1,0,
		1,3,0,5,1,8,5,25,1,5,1,2,5,13,3,1,1,3,3,3,
		2,0,1,3,3,3,2,26,1,51,1,5,1,6,5,9,1,3,0,51,
		3,1,1,3,0,45
	},
	[Pois] = (uchar[]){
		1,3,0,1,3,3,3,2,0
	},
};

/* end of generated code */

static void
anumber(AddrNums *tn, Blk *b, Fn *fn)
{
	Ins *i;
	Num *n;

	for (i=b->ins; i<&b->ins[b->nins]; i++) {
		if (rtype(i->to) != RTmp)
			continue;
		n = touch(tn, i->to.val);
		if (i->op == Oshl && i->cls == Kl
		&& rtype(i->arg[0]) == RTmp && rtype(i->arg[1]) == RCon) {
			Con *sc = &fn->con[i->arg[1].val];
			if (sc->type == CBits
			&& (sc->bits.i == 1 || sc->bits.i == 2 || sc->bits.i == 3)) {
				Con c = {.type = CBits, .bits.i = 1LL << sc->bits.i};
				n->l = i->arg[0];
				n->r = newcon(&c, fn);
				n->nl = refn(n->l, tn, fn->con);
				n->nr = 0;
				n->n = opn(Omul, n->nl, n->nr);
				continue;
			}
		}
		if (i->op == Osub && i->cls == Kl && fn->tmp[i->to.val].nuse == 1
		&& rtype(i->arg[0]) == RTmp && rtype(i->arg[1]) == RCon) {
			Con *sc = &fn->con[i->arg[1].val];
			if (sc->type == CBits && sc->bits.i != INT64_MIN) {
				Con c = {.type = CBits, .bits.i = -sc->bits.i};
				n->l = i->arg[0];
				n->r = newcon(&c, fn);
				n->nl = refn(n->l, tn, fn->con);
				n->nr = refn(n->r, tn, fn->con);
				n->n = opn(Oadd, n->nl, n->nr);
				continue;
			}
		}
		n->l = i->arg[0];
		n->r = i->arg[1];
		n->nl = refn(n->l, tn, fn->con);
		n->nr = refn(n->r, tn, fn->con);
		n->n = opn(i->op, n->nl, n->nr);
	}
}

static int
addcon_disp32(Con *c0, const Con *c1, int m)
{
	int64_t base, prod, sum;
	int is_addr;

	if (m != 1 && c1->type == CAddr)
		return 0;
	if (c0->type != CUndef && c0->type == CAddr && c1->type == CAddr)
		return 0;
	if (m < 1 || m > 8)
		return 0;
	if (c1->bits.i < -(INT64_C(1) << 33) || c1->bits.i > (INT64_C(1) << 33))
		return 0;
	base = (c0->type == CUndef) ? 0 : c0->bits.i;
	if (base < INT32_MIN || base > INT32_MAX)
		return 0;
	prod = c1->bits.i * (int64_t)m;
	sum = base + prod;
	is_addr = (c0->type == CAddr || c1->type == CAddr);
	if (sum < INT32_MIN || sum > INT32_MAX)
		return 0;
	if (is_addr && (sum < -(INT64_C(1) << 24) || sum > (INT64_C(1) << 24)))
		return 0;
	if (c0->type == CUndef) {
		*c0 = *c1;
		c0->bits.i = sum;
	} else {
		if (c1->type == CAddr) {
			c0->type = CAddr;
			c0->sym = c1->sym;
		}
		c0->bits.i = sum;
	}
	return 1;
}

static uint64_t isel_total_nins;

static int
slot_disp32_ok(const Con *off, int s, const Fn *fn)
{
	uint64_t max_slot_final, max_frame, arg_extra;
	int64_t v;

	if (s < -(1 << 28) || s >= (1 << 28))
		return 0;
	v = (off->type == CUndef) ? 0 : off->bits.i;
	if (v < INT32_MIN || v > INT32_MAX)
		return 0;
	if (isel_total_nins > (UINT64_C(1) << 28) || (uint64_t)fn->ntmp > (UINT64_C(1) << 28))
		return 0;
	max_slot_final = (uint64_t)(fn->slot > 0 ? fn->slot : 0)
		+ 2ULL * ((uint64_t)fn->ntmp + 16ULL * isel_total_nins) + 8ULL;
	arg_extra = (s < 0) ? 4ULL * (uint64_t)(-(int64_t)s) : 0ULL;
	if (max_slot_final > (uint64_t)INT32_MAX / 4ULL)
		return 0;
	max_frame = 176ULL + 128ULL + 4ULL * max_slot_final + arg_extra;
	if (max_frame > (uint64_t)INT32_MAX)
		return 0;
	return v + (int64_t)max_frame <= INT32_MAX && v - (int64_t)max_frame >= INT32_MIN;
}

static Ref
adisp(Con *c, AddrNums *tn, Ref r, Fn *fn, int s)
{
	Ref v[2];
	int n;

	while (!req(r, R)) {
		assert(rtype(r) == RTmp);
		n = refn(r, tn, fn->con);
		if (!(match[n] & BIT(Pob)))
			break;
		runmatch(matcher[Pob], tn->v, r, v);
		assert(rtype(v[0]) == RCon);
		if (!addcon_disp32(c, &fn->con[v[0].val], s))
			break;
		r = v[1];
	}
	return r;
}

static int
amatch(Addr *a, AddrNums *tn, Ref r, Fn *fn)
{
	static int pat[] = {Pobis, Pobi1, Pbis, Pois, Pbi1, -1};
	Ref ro, rb, ri, rs, v[4];
	Con *c, co;
	int s, n, *p;

	if (rtype(r) != RTmp)
		return 0;

	n = refn(r, tn, fn->con);
	memset(v, 0, sizeof v);
	for (p=pat; *p>=0; p++)
		if (match[n] & BIT(*p)) {
			runmatch(matcher[*p], tn->v, r, v);
			break;
		}
	if (*p < 0)
		v[1] = r;

	memset(&co, 0, sizeof co);
	ro = v[0];
	rb = adisp(&co, tn, v[1], fn, 1);
	ri = v[2];
	rs = v[3];
	s = 1;

	if (*p < 0 && co.type != CUndef)
	if (amatch(a, tn, rb, fn)) {
		if (!addcon_disp32(&a->offset, &co, 1))
			return 0;
		if (rtype(a->base) == RSlot && !slot_disp32_ok(&a->offset, rsval(a->base), fn))
			return 0;
		return 1;
	}
	if (!req(ro, R)) {
		assert(rtype(ro) == RCon);
		c = &fn->con[ro.val];
		if (!addcon_disp32(&co, c, 1))
			return 0;
	}
	if (!req(rs, R)) {
		assert(rtype(rs) == RCon);
		c = &fn->con[rs.val];
		assert(c->type == CBits);
		s = c->bits.i;
	}
	ri = adisp(&co, tn, ri, fn, s);
	*a = (Addr){co, rb, ri, s};

	if (rtype(ri) == RTmp)
	if (fn->tmp[ri.val].slot != -1) {
		if (a->scale != 1
		|| fn->tmp[rb.val].slot != -1)
			return 0;
		a->base = ri;
		a->index = rb;
	}
	if (!req(a->base, R)) {
		assert(rtype(a->base) == RTmp);
		s = fn->tmp[a->base.val].slot;
		if (s != -1) {
			if (!slot_disp32_ok(&a->offset, s, fn))
				return 0;
			a->base = SLOT(s);
		}
	}
	return 1;
}

/* instruction selection
 * requires use counts (as given by parsing)
 */
typedef struct {
	Ins *shift;
	uint defs, uses, owner;
	int rewritten;
} IndexInfo;

static void
indexuse(Ref r, Fn *fn, IndexInfo *info)
{
	if (rtype(r) == RTmp)
		info[r.val].uses++;
	else if (rtype(r) == RMem) {
		Addr *a = &fn->mem[r.val];
		if (rtype(a->base) == RTmp)
			info[a->base.val].uses++;
		if (rtype(a->index) == RTmp)
			info[a->index.val].uses++;
	}
}

/* After local address matching, a scaled temporary may still be carried
 * over a block edge only to serve as a scale-one SIB operand. Keep the
 * unscaled SSA value live instead, with no arithmetic at the use. */
static void
rematindex(Fn *fn)
{
	static IndexInfo *sc_info;
	static size_t sc_info_cap;
	int has_cand_mem = 0, has_shl = 0, any_rewritten = 0;

	for (int m=0; m<fn->nmem; m++) {
		Addr *a = &fn->mem[m];
		if (a->scale == 1 && rtype(a->base) == RTmp && rtype(a->index) == RTmp
		&& a->base.val >= Tmp0 && a->index.val >= Tmp0) {
			has_cand_mem = 1;
			break;
		}
	}
	if (!has_cand_mem)
		return;
	for (Blk *b=fn->start; b && !has_shl; b=b->link) {
		for (uint n=0; n<b->nins; n++) {
			Ins *i = b->ins+n;
			if (i->op == Oshl && i->cls == Kl
			&& rtype(i->to) == RTmp && i->to.val >= Tmp0
			&& rtype(i->arg[0]) == RTmp && i->arg[0].val >= Tmp0
			&& rtype(i->arg[1]) == RCon) {
				Con *c = &fn->con[i->arg[1].val];
				if (c->type == CBits && c->bits.i >= 1 && c->bits.i <= 3) {
					has_shl = 1;
					break;
				}
			}
		}
	}
	if (!has_shl)
		return;
	if ((size_t)fn->ntmp > sc_info_cap) {
		size_t nc = sc_info_cap ? sc_info_cap : 256;
		while (nc < (size_t)fn->ntmp)
			nc *= 2;
		sc_info = realloc(sc_info, nc * sizeof *sc_info);
		if (!sc_info)
			die("rematindex, out of memory");
		sc_info_cap = nc;
	}
	IndexInfo *info = sc_info;
	memset(info, 0, (size_t)fn->ntmp * sizeof *info);
	for (Blk *b=fn->start; b; b=b->link) {
		for (Phi *p=b->phi; p; p=p->link)
			info[p->to.val].defs++;
		for (uint n=0; n<b->nins; n++) {
			Ins *i = b->ins+n;
			if (rtype(i->to) != RTmp || i->to.val < Tmp0)
				continue;
			IndexInfo *t = &info[i->to.val];
			t->defs++;
			if (i->op == Oshl && i->cls == Kl && rtype(i->arg[0]) == RTmp
			&& i->arg[0].val >= Tmp0 && rtype(i->arg[1]) == RCon) {
				Con *c = &fn->con[i->arg[1].val];
				if (c->type == CBits && c->bits.i >= 1 && c->bits.i <= 3) {
					t->shift = i;
					t->owner = b->id;
				}
			}
		}
	}
	for (Blk *b=fn->start; b; b=b->link) {
		for (uint n=0; n<b->nins; n++)
		for (int k=0; k<2; k++) {
			Ref r = b->ins[n].arg[k];
			if (rtype(r) != RMem)
				continue;
			Addr *a = &fn->mem[r.val];
			if (a->scale != 1 || rtype(a->base) != RTmp || rtype(a->index) != RTmp
			|| a->base.val < Tmp0 || a->index.val < Tmp0)
				continue;
			for (int swap=0; swap<2; swap++) {
				Ref scaled = swap ? a->base : a->index;
				IndexInfo *t = info+scaled.val;
				if (!t->shift || t->owner == b->id || t->defs != 1)
					continue;
				Ref src = t->shift->arg[0];
				if (info[src.val].defs != 1 || fn->tmp[src.val].slot != -1)
					continue;
				if (swap)
					a->base = a->index;
				a->index = src;
				a->scale = 1 << fn->con[t->shift->arg[1].val].bits.i;
				t->rewritten = 1;
				any_rewritten = 1;
				break;
			}
		}
	}
	if (!any_rewritten)
		return;
	for (Blk *b=fn->start; b; b=b->link) {
		for (Phi *p=b->phi; p; p=p->link)
			for (uint j=0; j<p->narg; j++)
				indexuse(p->arg[j], fn, info);
		indexuse(b->jmp.arg, fn, info);
		for (uint j=0; j<b->nins; j++) {
			indexuse(b->ins[j].arg[0], fn, info);
			indexuse(b->ins[j].arg[1], fn, info);
		}
	}
	for (int t=Tmp0; t<fn->ntmp; t++)
		if (info[t].rewritten && info[t].uses == 0)
			*info[t].shift = (Ins){.op=Onop};
}

/* Count uses in the selected IR, including address components and edges. */
static void
countselected(Ref r, Fn *fn, uint *uses)
{
	if (rtype(r) == RTmp)
		uses[r.val]++;
	else if (rtype(r) == RMem) {
		Addr *a = &fn->mem[r.val];
		if (rtype(a->base) == RTmp)
			uses[a->base.val]++;
		if (rtype(a->index) == RTmp)
			uses[a->index.val]++;
	}
}

/* Fold an adjacent single-use Oload of the same class as the sole memory
 * operand of the next instruction. Adjacent ordering guarantees no
 * intervening store, call or alias write; equal class prevents width/sign
 * mismatches.
 *  - integer Oxcmp: either operand (the other a register, or a constant when
 *    the load is the right operand).
 *  - scalar FP Osub / Odiv: only the right operand, the left one a temporary,
 *    so `subs[sd]` / `divs[sd] mem, reg` keeps the written operand order.
 *    Under XMM pressure spill may still leave the left operand of Osub in a
 *    slot (amd64_op[Osub].nmem == 2); the two-address emitters copy it into
 *    the register destination first, so no instruction gets two memory
 *    operands. Odiv (nmem == 0) always reloads it.
 *    The folded instruction computes IEEE-754 `a - [m]` / `a / [m]` exactly
 *    as a direct subs[sd] / divs[sd] (and C) does, bit for bit. When the
 *    unfolded allocation put the load temporary in the result register
 *    (req(to, arg[1])), emit lowered the sub as `neg; add`, which can flip the
 *    sign of a NaN result and, when both operands are NaN, swap which NaN
 *    payload is selected; the folded memory form has no arg[1] register and
 *    matches direct subs[sd]. IEEE-754 does not specify NaN sign or payload
 *    selection.
 * Lean: tests/lean/proofs/QbeAmd64FpRhsLoadFold.lean. */
static void
foldoperandloads(Fn *fn)
{
	static uint *sc_uses;
	static size_t sc_uses_cap;
	int has_cand = 0;

	for (Blk *b = fn->start; b && !has_cand; b = b->link) {
		for (uint j = 1; j < b->nins; j++) {
			Ins *cmp = &b->ins[j], *ld = cmp - 1;
			int fp = KBASE(cmp->cls);
			if (fp ? (cmp->op != Osub && cmp->op != Odiv) : cmp->op != Oxcmp)
				continue;
			if (ld->op != Oload
			|| ld->cls != cmp->cls || rtype(ld->to) != RTmp
			|| ld->to.val < Tmp0)
				continue;
			int side = req(cmp->arg[0], ld->to) ? 0 : 1;
			if ((fp && side != 1) || !req(cmp->arg[side], ld->to))
				continue;
			Ref other = cmp->arg[1 - side];
			if (rtype(other) != RTmp && !(!fp && side == 1 && rtype(other) == RCon))
				continue;
			if (rtype(ld->arg[0]) == RTmp || rtype(ld->arg[0]) == RMem) {
				has_cand = 1;
				break;
			}
		}
	}
	if (!has_cand)
		return;
	if ((size_t)fn->ntmp > sc_uses_cap) {
		size_t nc = sc_uses_cap ? sc_uses_cap : 256;
		while (nc < (size_t)fn->ntmp)
			nc *= 2;
		sc_uses = realloc(sc_uses, nc * sizeof *sc_uses);
		if (!sc_uses)
			die("foldoperandloads, out of memory");
		sc_uses_cap = nc;
	}
	uint *uses = sc_uses;
	memset(uses, 0, (size_t)fn->ntmp * sizeof *uses);
	for (Blk *b = fn->start; b; b = b->link) {
		for (Phi *p = b->phi; p; p = p->link)
			for (uint j = 0; j < p->narg; j++)
				countselected(p->arg[j], fn, uses);
		countselected(b->jmp.arg, fn, uses);
		for (uint j = 0; j < b->nins; j++) {
			countselected(b->ins[j].arg[0], fn, uses);
			countselected(b->ins[j].arg[1], fn, uses);
		}
	}
	for (Blk *b = fn->start; b; b = b->link) {
		for (uint j = 1; j < b->nins; j++) {
			Ins *cmp = &b->ins[j], *ld = cmp - 1;
			int fp = KBASE(cmp->cls);
			if (fp ? (cmp->op != Osub && cmp->op != Odiv) : cmp->op != Oxcmp)
				continue;
			if (ld->op != Oload
			|| ld->cls != cmp->cls || rtype(ld->to) != RTmp
			|| ld->to.val < Tmp0 || uses[ld->to.val] != 1)
				continue;
			int side = req(cmp->arg[0], ld->to) ? 0 : 1;
			if ((fp && side != 1) || !req(cmp->arg[side], ld->to))
				continue;
			Ref other = cmp->arg[1 - side];
			if (rtype(other) != RTmp && !(!fp && side == 1 && rtype(other) == RCon))
				continue;
			Ref m = ld->arg[0];
			if (rtype(m) == RTmp) {
				Addr a = {.base = m, .scale = 1};
				vgrow(&fn->mem, ++fn->nmem);
				fn->mem[fn->nmem-1] = a;
				m = MEM(fn->nmem-1);
			}
			if (rtype(m) != RMem)
				continue;
			cmp->arg[side] = m;
			*ld = (Ins){.op=Onop};
		}
	}
}

/* For a private xor/or reduction, carry the unshifted bits through
 * the loop. The old accumulator at every step is seed op (raw >> k).
 * Both entry edges use zero for raw, so skipping the loop also returns
 * seed. On amd64 this saves a shift and often a copy per iteration.
 * See QbeAmd64ShiftReduction.lean for the fold invariant. */
static void
shiftreduction(Fn *fn, Blk *b, Blk *exit, Phi *p)
{
	Tmp *t;
	Use *u;
	Phi *q;
	Ins *op, *shr;
	Ref seed, next, v, k, result, shifted;
	uint back, from, side;
	int cls = p->cls;

	if (KBASE(cls) || p->narg != 2 || isreg(p->to)
	|| fn->tmp[p->to.val].ndef != 1 || fn->tmp[p->to.val].nuse != 1)
		return;
	back = phiargn(p, b);
	if (back >= 2 || p->blk[!back] == exit)
		return;
	seed = p->arg[!back];
	next = p->arg[back];
	if (rtype(next) != RTmp || isreg(next)
	|| !((rtype(seed) == RTmp && !isreg(seed))
	|| (rtype(seed) == RCon && fn->con[seed.val].type == CBits)))
		return;
	/* Only the back edge and the exit may observe the update. */
	t = &fn->tmp[next.val];
	op = t->def;
	if (!op || t->bid != b->id || t->ndef != 1 || t->nuse != 2
	|| (op->op != Oxor && op->op != Oor) || op->cls != cls)
		return;
	u = &t->use[t->use[0].bid == b->id];
	if (u->type != UPhi || u->bid != exit->id)
		return;
	q = u->u.phi;
	if (q->cls != cls || q->narg != 2 || isreg(q->to)
	|| fn->tmp[q->to.val].ndef != 1)
		return;
	from = phiargn(q, b);
	if (from >= 2 || !req(q->arg[from], next)
	|| q->blk[!from] != p->blk[!back] || !req(q->arg[!from], seed))
		return;
	side = req(op->arg[0], p->to);
	v = op->arg[side];
	if (!req(op->arg[!side], p->to) || rtype(v) != RTmp || isreg(v))
		return;
	t = &fn->tmp[v.val];
	shr = t->def;
	if (!shr || t->bid != b->id || t->ndef != 1 || t->nuse != 1
	|| shr->op != Oshr || shr->cls != cls
	|| rtype(shr->arg[0]) != RTmp || isreg(shr->arg[0]))
		return;
	k = shr->arg[1];
	if (rtype(k) != RCon || fn->con[k.val].type != CBits
	|| fn->con[k.val].bits.i <= 0 || fn->con[k.val].bits.i >= (cls == Kw ? 32 : 64))
		return;

	/* Reuse the dead shift's name for the raw result phi. Emit
	 * backwards, as in sel(), leaving uses of the final value alone. */
	p->arg[!back] = q->arg[!from] = CON_Z;
	op->arg[side] = shr->arg[0];
	*shr = (Ins){.op = Onop};
	result = q->to;
	q->to = v;
	shifted = result;
	if (!is_zero_cbits(seed, cls, fn)) {
		shifted = newtmp("isel", cls, fn);
		emit(op->op, cls, result, shifted, seed);
	}
	emit(Oshr, cls, shifted, v, k);
}

static void
selectreductions(Fn *fn)
{
	Blk *b, *exit;
	Phi *p;
	uint n;
	int changed = 0;

	for (b=fn->start; b; b=b->link) {
		if (!b->phi || b->npred != 2 || b->jmp.type != Jjnz
		|| (b->s1 == b) == (b->s2 == b))
			continue;
		exit = b->s1 == b ? b->s2 : b->s1;
		if (!exit->phi || exit->npred != 2)
			continue;
		curi = &insb[NIns];
		for (p=b->phi; p; p=p->link)
			shiftreduction(fn, b, exit, p);
		n = &insb[NIns] - curi;
		if (n) {
			/* The two predecessors are b and its entry. The exit
			 * cannot itself be another self-loop. */
			vgrow(&exit->ins, exit->nins + n);
			icpy(exit->ins + n, exit->ins, exit->nins);
			icpy(exit->ins, curi, n);
			exit->nins += n;
			changed = 1;
		}
	}
	if (changed)
		filluse(fn);
}

void
amd64_isel(Fn *fn)
{
	static const Num znum;
	Blk *b, **sb;
	Ins *i;
	Phi *p;
	uint a;
	int n, al, maxa = 1;
	int64_t sz;
	AddrNums num;

	selectreductions(fn);

	/* assign slots to fast allocs */
	b = fn->start;
	fn->allocs = 0;
	fn->nalloc = 0;
	{
		int na = 0;
		for (al=Oalloc1, n=16; al>=Oalloc; al--, n/=2)
			for (i=b->ins; i<&b->ins[b->nins]; i++)
				if (i->op == al) {
					if (rtype(i->arg[0]) != RCon)
						break;
					na++;
				}
		if (na > 0)
			fn->allocs = alloc((size_t)na * sizeof *fn->allocs);
	}
	/* specific to NAlign == 3 */ /* or change n=16 and sz /= 4 below */
	/* Largest alignment first: every size is rounded to its own
	 * alignment, so each slot offset stays a multiple of it (an
	 * alloc16 after an alloc4 used to land 4 bytes off). */
	for (al=Oalloc1, n=16; al>=Oalloc; al--, n/=2)
		for (i=b->ins; i<&b->ins[b->nins]; i++)
			if (i->op == al) {
				if (rtype(i->arg[0]) != RCon)
					break;
				sz = fn->con[i->arg[0].val].bits.i;
				if (sz < 0 || sz >= INT_MAX-15)
					err("invalid alloc size %"PRId64, sz);
				sz = (sz + n-1) & -n;
				sz /= 4;
				if (sz > INT_MAX - fn->slot)
					die("alloc too large");
				fn->tmp[i->to.val].slot = fn->slot;
				if (fn->allocs) {
					fn->allocs[fn->nalloc].slot = fn->slot;
					fn->allocs[fn->nalloc].sz = (int)sz;
					fn->allocs[fn->nalloc].align = n / 4;
					fn->nalloc++;
				}
				if (n / 4 > maxa)
					maxa = n / 4;
				fn->slot += sz;
				if (fn->salign < 2 + al - Oalloc)
					fn->salign = 2 + al - Oalloc;
				*i = (Ins){.op = Onop};
			}
	/* Frame bases are 16-byte aligned: keep the slot area a multiple
	 * of the largest alloc alignment so offsets from either end stay
	 * aligned (both 0 + 4*s and -4*(fn->slot - s)). */
	if (maxa > 1) {
		int rem = fn->slot & (maxa - 1);
		if (rem) {
			int pad = maxa - rem;
			if (pad > INT_MAX - fn->slot)
				die("alloc too large");
			fn->slot += pad;
		}
	}

	/* process basic blocks */
	isel_total_nins = 0;
	for (b=fn->start; b; b=b->link) {
		isel_total_nins += b->nins;
		for (p=b->phi; p; p=p->link)
			isel_total_nins += p->narg;
	}
	static Num *sc_num_v;
	static int *sc_num_t;
	static size_t sc_num_cap;

	n = fn->ntmp;
	if ((size_t)n > sc_num_cap) {
		size_t old_cap = sc_num_cap;
		size_t nc = old_cap ? old_cap : 256;
		while (nc < (size_t)n)
			nc *= 2;
		sc_num_v = realloc(sc_num_v, nc * sizeof *sc_num_v);
		sc_num_t = realloc(sc_num_t, nc * sizeof *sc_num_t);
		if (!sc_num_v || !sc_num_t)
			die("amd64_isel, out of memory");
		memset(sc_num_v + old_cap, 0, (nc - old_cap) * sizeof *sc_num_v);
		sc_num_cap = nc;
	}
	num.v = sc_num_v;
	num.touched = sc_num_t;
	num.count = 0;
	for (b=fn->start; b; b=b->link) {
		curi = &insb[NIns];
		for (sb=(Blk*[3]){b->s1, b->s2, 0}; *sb; sb++)
			for (p=(*sb)->phi; p; p=p->link) {
				for (a=0; p->blk[a] != b; a++)
					assert(a+1 < p->narg);
				fixarg(&p->arg[a], p->cls, 0, fn);
			}
		if (b->jmp.type == Jjtbl) {
			uint32_t jk, jp;
			for (jk = 0; jk < b->njtbl; jk++) {
				Blk *jt = b->jtbl[jk];
				if (jt == b->s1)
					continue;
				for (jp = 0; jp < jk; jp++)
					if (b->jtbl[jp] == jt)
						break;
				if (jp < jk)
					continue;
				for (p=jt->phi; p; p=p->link) {
					for (a=0; p->blk[a] != b; a++)
						assert(a+1 < p->narg);
					fixarg(&p->arg[a], p->cls, 0, fn);
				}
			}
		}
		while (num.count)
			num.v[num.touched[--num.count]] = znum;
		anumber(&num, b, fn);
		seljmp(b, fn);
		for (i=&b->ins[b->nins]; i!=b->ins;) {
			--i;
			assert(i->op != Osel0);
			if (i->op == Osel1)
				i = selsel(fn, b, i, &num);
			else
				sel(*i, b, i, &num, fn);
		}
		idup(b, curi, &insb[NIns]-curi);
	}
	while (num.count)
		num.v[num.touched[--num.count]] = znum;
	rematindex(fn);
	foldoperandloads(fn);

	if (debug['I']) {
		fprintf(stderr, "\n> After instruction selection:\n");
		printfn(fn, stderr);
	}
}

void
amd64_hoist_consts(Fn *fn)
{
	Blk *b, *d, *p, **order;
	Ins *i, ins;
	Con *c;
	uint *nhoist;
	uint k, n, j, pos, bestloop;

	if (fn->nblk == 0)
		return;
	nhoist = alloc(fn->nblk * sizeof *nhoist);
	order = alloc(fn->nblk * sizeof *order);
	n = 0;
	for (b = fn->start; b; b = b->link) {
		b->hascall = 0;
		for (k = 0; k < b->nins; k++) {
			if (b->ins[k].op == Ocall) {
				b->hascall = 1;
				break;
			}
		}
		if (b->loop > 1)
			order[n++] = b;
	}
	for (k = 1; k < n; k++) {
		Blk *key = order[k];
		j = k;
		while (j > 0 && order[j - 1]->loop < key->loop) {
			order[j] = order[j - 1];
			j--;
		}
		order[j] = key;
	}
	for (j = 0; j < n; j++) {
		b = order[j];
		if (b->hascall)
			continue;
		for (k = 0; k < b->nins; k++) {
			i = &b->ins[k];
			if (i->op != Ocopy || i->cls != Kl)
				continue;
			if (rtype(i->arg[0]) != RCon)
				continue;
			if (rtype(i->to) != RTmp || isreg(i->to))
				continue;
			if (fn->tmp[i->to.val].slot != -1 || fn->tmp[i->to.val].ndef != 1)
				continue;
			c = &fn->con[i->arg[0].val];
			if (c->type != CBits)
				continue;
			if (c->bits.i >= INT32_MIN && c->bits.i <= INT32_MAX)
				continue;

			d = 0;
			bestloop = (uint)b->loop;
			for (p = b->idom; p; p = p->idom) {
				if ((uint)p->loop < bestloop) {
					bestloop = (uint)p->loop;
					d = p;
					if (bestloop == 1)
						break;
				}
			}
			if (!d || nhoist[d->id] >= 3)
				continue;

			ins = *i;
			pos = d->nins;
			while (pos > 0) {
				int op = d->ins[pos - 1].op;
				if (op == Oxcmp || op == Oxtest
				 || op == Oxbsf || op == Oxbsr
				 || INRANGE(op, Oflag, Oflag1)
				 || isxsel(op))
					pos--;
				else
					break;
			}
			vgrow(&d->ins, d->nins + 1);
			if (pos < d->nins)
				memmove(&d->ins[pos + 1], &d->ins[pos],
					(d->nins - pos) * sizeof(Ins));
			d->ins[pos] = ins;
			d->nins++;
			nhoist[d->id]++;
			fn->tmp[ins.to.val].bid = d->id;
			fn->tmp[ins.to.val].def = &d->ins[pos];
			b->ins[k] = (Ins){.op = Onop};
		}
	}
	for (b = fn->start; b; b = b->link) {
		if (!nhoist[b->id])
			continue;
		for (k = 0; k < b->nins; k++) {
			Ref to = b->ins[k].to;
			if (rtype(to) == RTmp && !isreg(to) && fn->tmp[to.val].ndef == 1)
				fn->tmp[to.val].def = &b->ins[k];
		}
	}
}

static void
emit_blk_ins(Ins *buf, uint *n, int op, int cls, Ref to, Ref a0, Ref a1)
{
	buf[(*n)++] = (Ins){.op = op, .cls = cls, .to = to, .arg = {a0, a1}};
}

static void
retarget_phis(Blk *succ, Blk *old_pred, Blk *new_pred)
{
	Phi *p;
	uint m;

	if (!succ)
		return;
	for (p = succ->phi; p; p = p->link)
		for (m = 0; m < p->narg; m++)
			if (p->blk[m] == old_pred)
				p->blk[m] = new_pred;
}

enum {
	AMD64_FP_INLINE_MAX = 8,
};

static uint amd64_fp_helpers_mask;

static const struct {
	const char *suffix;
	int op;
	int cls;
	int jret;
} amd64_fp_helper_specs[6] = {
	{ "floor.s", Ofloor, Ks, Jrets },
	{ "ceil.s",  Oceil,  Ks, Jrets },
	{ "trunc.s", Otrunc, Ks, Jrets },
	{ "floor.d", Ofloor, Kd, Jretd },
	{ "ceil.d",  Oceil,  Kd, Jretd },
	{ "trunc.d", Otrunc, Kd, Jretd },
};

/* Use an assembler-private dot-qualified symbol name that cannot collide with
 * any valid C / Pion `extern "C"` identifier (ELF/COFF `.Lqbe.fp.*`, Mach-O
 * quoted `"Lqbe.fp.*"` without the `_` C-symbol prefix). */
static void
amd64_fp_helper_name(int hid, char buf[32])
{
	if (T.apple)
		snprintf(buf, 32, "\"Lqbe.fp.%s\"", amd64_fp_helper_specs[hid].suffix);
	else
		snprintf(buf, 32, ".Lqbe.fp.%s", amd64_fp_helper_specs[hid].suffix);
}

int
amd64_fp_priv_id(const char *raw)
{
	int hid;
	char buf[32];

	for (hid = 0; hid < 6; hid++) {
		amd64_fp_helper_name(hid, buf);
		if (strcmp(raw, buf) == 0)
			return hid;
	}
	die("amd64: unknown private fp helper %s", raw);
}

static int
amd64_fp_helper_id(int op, int cls)
{
	int base = (cls == Kd) ? 3 : 0;
	if (op == Ofloor)
		return base + 0;
	if (op == Oceil)
		return base + 1;
	return base + 2;
}

void
amd64_reset_fp_round_helpers(void)
{
	amd64_fp_helpers_mask = 0;
}

void
amd64_emit_fp_round_helpers(void (*emit_fn)(Fn *))
{
	uint mask = amd64_fp_helpers_mask;
	int hid, i;

	amd64_fp_helpers_mask = 0;
	if (!mask)
		return;
	for (hid = 0; hid < 6; hid++) {
		Fn *h;
		Blk *b;
		Ref px, pr;
		int cls, op, jret;

		if (!(mask & (1u << hid)))
			continue;
		cls = amd64_fp_helper_specs[hid].cls;
		op = amd64_fp_helper_specs[hid].op;
		jret = amd64_fp_helper_specs[hid].jret;

		h = alloc(sizeof *h);
		h->ntmp = 0;
		h->ncon = 2;
		h->tmp = vnew(0, sizeof h->tmp[0], PFn);
		h->con = vnew(2, sizeof h->con[0], PFn);
		for (i = 0; i < Tmp0; ++i)
			if (T.fpr0 <= i && i < T.fpr0 + T.nfpr)
				newtmp(0, Kd, h);
			else
				newtmp(0, Kl, h);
		h->con[0].type = CBits;
		h->con[0].bits.i = 0xdeaddead;
		h->con[1].type = CBits;
		h->lnk = (Lnk){0};
		h->lnk.priv = (char)(hid + 1);
		h->leaf = 1;
		h->retty = Kx;
		{
			char hname[32];
			amd64_fp_helper_name(hid, hname);
			h->name = pstrdup(PFn, hname);
		}
		h->vararg = 0;

		b = newblk();
		b->name = pstrdup(PFn, "start");
		px = newtmp("x", cls, h);
		pr = newtmp("r", cls, h);
		b->ins = vnew(2, sizeof(Ins), PFn);
		b->ins[0] = (Ins){.op = Opar, .cls = cls, .to = px, .arg = {R, R}};
		b->ins[1] = (Ins){.op = op, .cls = cls, .to = pr, .arg = {px, R}};
		b->nins = 2;
		b->jmp.type = jret;
		b->jmp.arg = pr;

		h->start = b;
		h->mem = vnew(0, sizeof h->mem[0], PFn);
		h->nmem = 0;
		h->nblk = 1;
		h->rpo = vnew(1, sizeof h->rpo[0], PFn);
		emit_fn(h);
	}
}

/* Lower Ofloor/Oceil/Otrunc on amd64 (baseline SSE2, no SSE4.1) before T.abi1:
 *   - Functions with <= AMD64_FP_INLINE_MAX live rounding sites inline a single
 *     predicted fast/slow diamond in a single O(N) pass per block (zero O(N^2)
 *     suffix re-copying):
 *       * Hot fall-through @fast handles |x| < 2^23 (f32) / 2^52 (f64) directly
 *         via cvtt*2si + cvtsi2* (+ ucomis* + seta + add/sub + cvtsi2* for
 *         floor/ceil) + sign-bit OR (preserving -0.0), without ever raising
 *         FE_INVALID or SIGFPE on large integers, +-Inf, or NaN.
 *       * Out-of-line cold @slow handles |x| >= 2^23 / 2^52, +-Inf, and NaN,
 *         setting the IEEE-754 quiet bit on sNaN while preserving sign & payload
 *         (matching ARM64 frint* and QBE fold.c).
 *   - Functions with > AMD64_FP_INLINE_MAX live rounding sites rewrite each op
 *     in-place to a call to a TU-local non-exported helper ($__qbe_fp_*),
 *     emitted at most once per TU by amd64_emit_fp_round_helpers() and lowered
 *     by T.abi1 automatically for both SysV and Win64 ABIs, keeping code size
 *     and compile time O(N) with ~1x overhead even on 512-site dense kernels. */
void
amd64_lower_fp_round(Fn *fn)
{
	Blk *b, *fast, *slow, *done, *cold_head, *cold_tail, *tail;
	uint idx, m, seq, nsites;

	nsites = 0;
	for (b = fn->start; b; b = b->link) {
		for (idx = 0; idx < b->nins; idx++) {
			int op = b->ins[idx].op;
			if (op != Ofloor && op != Oceil && op != Otrunc)
				continue;
			if (req(b->ins[idx].to, R)) {
				b->ins[idx] = (Ins){.op = Onop};
				continue;
			}
			nsites++;
		}
	}
	if (nsites == 0)
		return;

	/* Dense functions (> AMD64_FP_INLINE_MAX sites): call TU-local helpers
	 * in O(N) without splitting blocks or inflating code size. */
	if (nsites > AMD64_FP_INLINE_MAX) {
		fn->leaf = 0;
		for (b = fn->start; b; b = b->link) {
			uint bsites = 0;
			for (idx = 0; idx < b->nins; idx++) {
				int op = b->ins[idx].op;
				if (op == Ofloor || op == Oceil || op == Otrunc)
					bsites++;
			}
			if (bsites == 0)
				continue;
			Ins *nb = vnew(b->nins + bsites, sizeof(Ins), PFn);
			uint nnb = 0;
			for (idx = 0; idx < b->nins; idx++) {
				Ins orig = b->ins[idx];
				if (orig.op != Ofloor && orig.op != Oceil && orig.op != Otrunc) {
					nb[nnb++] = orig;
					continue;
				}
				int hid = amd64_fp_helper_id(orig.op, orig.cls);
				char hname[32];
				amd64_fp_helper_name(hid, hname);
				amd64_fp_helpers_mask |= (1u << hid);
				Con c = {.type = CAddr};
				c.sym.type = SPriv;
				c.sym.id = intern(hname);
				Ref fnref = newcon(&c, fn);
				nb[nnb++] = (Ins){.op = Oarg, .cls = orig.cls, .to = R, .arg = {orig.arg[0], R}};
				nb[nnb++] = (Ins){.op = Ocall, .cls = orig.cls, .to = orig.to, .arg = {fnref, R}};
			}
			b->ins = nb;
			b->nins = nnb;
		}
		return;
	}

	/* Small site count (<= AMD64_FP_INLINE_MAX): inline via single-pass O(N)
	 * block splitting so each original instruction is copied at most once. */
	cold_head = cold_tail = 0;
	seq = 0;
	for (b = fn->start; b; ) {
		Blk *orig_next = b->link;
		int has_round = 0;
		for (idx = 0; idx < b->nins; idx++) {
			int op = b->ins[idx].op;
			if (op == Ofloor || op == Oceil || op == Otrunc) {
				has_round = 1;
				break;
			}
		}
		if (!has_round) {
			b = orig_next;
			continue;
		}

		Ins *orig_ins = b->ins;
		uint orig_nins = b->nins;
		short orig_jtype = b->jmp.type;
		Ref orig_jarg = b->jmp.arg;
		Blk *orig_s1 = b->s1;
		Blk *orig_s2 = b->s2;
		Blk **orig_jtbl = b->jtbl;
		uint orig_njtbl = b->njtbl;
		Blk *cur = b;
		uint seg_start = 0;
		Ins lead_cast = {0};
		int has_lead_cast = 0;

		for (idx = 0; idx < orig_nins; idx++) {
			Ins orig = orig_ins[idx];
			if (orig.op != Ofloor && orig.op != Oceil && orig.op != Otrunc)
				continue;

			int k = orig.cls;
			int isd = (k == Kd);
			int ik = isd ? Kl : Kw;
			int64_t abs_mask = isd ? 0x7fffffffffffffffLL : 0x7fffffffLL;
			int64_t thresh = isd ? 0x4330000000000000LL : 0x4b000000LL;
			int64_t inf_bits = isd ? 0x7ff0000000000000LL : 0x7f800000LL;
			int64_t qbit = isd ? 0x0008000000000000LL : 0x00400000LL;
			int cmp_ge = isd ? (Ocmpl + Ciuge) : (Ocmpw + Ciuge);
			int cmp_gt = isd ? (Ocmpl + Ciugt) : (Ocmpw + Ciugt);
			int ftoi_op = isd ? Odtosi : Ostosi;
			int itof_op = isd ? Osltof : Oswtof;
			int fgt_op = isd ? (Ocmpd + Cfgt) : (Ocmps + Cfgt);

			Ref rx = orig.arg[0];
			Ref bits = newtmp("rnd", ik, fn);
			Ref abs = newtmp("rnd", ik, fn);
			Ref outrng = newtmp("rnd", Kw, fn);
			Ref sign = newtmp("rnd", ik, fn);
			Ref iv = newtmp("rnd", ik, fn);
			Ref t0 = newtmp("rnd", k, fn);
			Ref tb = newtmp("rnd", ik, fn);
			Ref rf = newtmp("rnd", ik, fn);
			Ref isnan = newtmp("rnd", Kw, fn);
			Ref isni = isd ? newtmp("rnd", Kl, fn) : isnan;
			Ref nmask = newtmp("rnd", ik, fn);
			Ref nq = newtmp("rnd", ik, fn);
			Ref rs = newtmp("rnd", ik, fn);
			Ref rbits = newtmp("rnd", ik, fn);
			Phi *p;
			Ins *nb, *nf, *ns;
			uint seg_len, nnb, nnf, nns;

			fast = newblk();
			slow = newblk();
			done = newblk();
			fast->name = alloc(24);
			slow->name = alloc(24);
			done->name = alloc(24);
			snprintf(fast->name, 24, "rndf.%u", seq);
			snprintf(slow->name, 24, "rnds.%u", seq);
			snprintf(done->name, 24, "rndd.%u", seq);
			seq++;
			fn->nblk += 3;

			/* Build current segment + range guard -> @fast / @slow. */
			seg_len = idx - seg_start;
			nb = vnew((has_lead_cast ? 1u : 0u) + seg_len + 4u, sizeof(Ins), PFn);
			nnb = 0;
			if (has_lead_cast)
				nb[nnb++] = lead_cast;
			if (seg_len > 0) {
				memcpy(&nb[nnb], &orig_ins[seg_start], seg_len * sizeof(Ins));
				nnb += seg_len;
			}
			if (rtype(rx) != RTmp) {
				Ref tmp_x = newtmp("rnd", k, fn);
				emit_blk_ins(nb, &nnb, Ocopy, k, tmp_x, rx, R);
				rx = tmp_x;
			}
			emit_blk_ins(nb, &nnb, Ocast, ik, bits, rx, R);
			emit_blk_ins(nb, &nnb, Oand, ik, abs, bits, getcon(abs_mask, fn));
			emit_blk_ins(nb, &nnb, cmp_ge, Kw, outrng, abs, getcon(thresh, fn));
			cur->ins = nb;
			cur->nins = nnb;
			cur->jmp.type = Jjnz;
			cur->jmp.arg = outrng;
			cur->s1 = slow;
			cur->s2 = fast;
			cur->jtbl = 0;
			cur->njtbl = 0;

			/* Hot fall-through @fast: |rx| < 2^23 / 2^52 guaranteed. */
			nf = vnew(10, sizeof(Ins), PFn);
			nnf = 0;
			emit_blk_ins(nf, &nnf, Oxor, ik, sign, bits, abs);
			emit_blk_ins(nf, &nnf, ftoi_op, ik, iv, rx, R);
			emit_blk_ins(nf, &nnf, itof_op, k, t0, iv, R);
			if (orig.op != Otrunc) {
				Ref adj = newtmp("rnd", Kw, fn);
				Ref adji = isd ? newtmp("rnd", Kl, fn) : adj;
				Ref iv2 = newtmp("rnd", ik, fn);
				Ref t = newtmp("rnd", k, fn);
				if (orig.op == Ofloor)
					emit_blk_ins(nf, &nnf, fgt_op, Kw, adj, t0, rx);
				else
					emit_blk_ins(nf, &nnf, fgt_op, Kw, adj, rx, t0);
				if (isd)
					emit_blk_ins(nf, &nnf, Oextuw, Kl, adji, adj, R);
				emit_blk_ins(nf, &nnf, orig.op == Ofloor ? Osub : Oadd, ik, iv2, iv, adji);
				emit_blk_ins(nf, &nnf, itof_op, k, t, iv2, R);
				emit_blk_ins(nf, &nnf, Ocast, ik, tb, t, R);
			} else {
				emit_blk_ins(nf, &nnf, Ocast, ik, tb, t0, R);
			}
			emit_blk_ins(nf, &nnf, Oor, ik, rf, tb, sign);
			fast->ins = nf;
			fast->nins = nnf;
			fast->jmp.type = Jjmp;
			fast->jmp.arg = R;
			fast->s1 = done;

			/* Cold out-of-line @slow: |rx| >= 2^23 / 2^52, +-Inf, or NaN. */
			ns = vnew(5, sizeof(Ins), PFn);
			nns = 0;
			emit_blk_ins(ns, &nns, cmp_gt, Kw, isnan, abs, getcon(inf_bits, fn));
			if (isd)
				emit_blk_ins(ns, &nns, Oextuw, Kl, isni, isnan, R);
			emit_blk_ins(ns, &nns, Oneg, ik, nmask, isni, R);
			emit_blk_ins(ns, &nns, Oand, ik, nq, nmask, getcon(qbit, fn));
			emit_blk_ins(ns, &nns, Oor, ik, rs, bits, nq);
			slow->ins = ns;
			slow->nins = nns;
			slow->jmp.type = Jjmp;
			slow->jmp.arg = R;
			slow->s1 = done;

			/* Join phi at @done; defer cast + remainder to next segment/tail. */
			p = alloc(sizeof *p);
			p->cls = ik;
			p->to = rbits;
			p->narg = 2;
			p->arg = vnew(2, sizeof p->arg[0], PFn);
			p->blk = vnew(2, sizeof p->blk[0], PFn);
			p->arg[0] = rf;
			p->blk[0] = fast;
			p->arg[1] = rs;
			p->blk[1] = slow;
			p->link = 0;
			done->phi = p;

			cur->link = fast;
			fast->link = done;

			if (cold_tail)
				cold_tail->link = slow;
			else
				cold_head = slow;
			cold_tail = slow;

			lead_cast = (Ins){.op = Ocast, .cls = k, .to = orig.to, .arg = {rbits, R}};
			has_lead_cast = 1;
			cur = done;
			seg_start = idx + 1;
		}

		/* Finalize tail block `cur` with remaining original suffix + terminator. */
		uint tail_len = orig_nins - seg_start;
		Ins *nt = vnew((has_lead_cast ? 1u : 0u) + tail_len, sizeof(Ins), PFn);
		uint nnt = 0;
		if (has_lead_cast)
			nt[nnt++] = lead_cast;
		if (tail_len > 0) {
			memcpy(&nt[nnt], &orig_ins[seg_start], tail_len * sizeof(Ins));
			nnt += tail_len;
		}
		cur->ins = nt;
		cur->nins = nnt;
		cur->jmp.type = orig_jtype;
		cur->jmp.arg = orig_jarg;
		cur->s1 = orig_s1;
		cur->s2 = orig_s2;
		cur->jtbl = orig_jtbl;
		cur->njtbl = orig_njtbl;
		cur->link = orig_next;

		if (cur != b) {
			retarget_phis(cur->s1, b, cur);
			retarget_phis(cur->s2, b, cur);
			if (cur->jmp.type == Jjtbl)
				for (m = 0; m < cur->njtbl; m++)
					retarget_phis(cur->jtbl[m], b, cur);
		}
		b = orig_next;
	}
	if (cold_head) {
		tail = fn->start;
		while (tail->link)
			tail = tail->link;
		tail->link = cold_head;
	}
}
