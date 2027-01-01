#include "all.h"

#ifdef TEST_PMOV
	#undef assert
	#define assert(x) assert_test(#x, x)
#endif

typedef struct RMap RMap;
typedef struct SnapMap SnapMap;

struct SnapMap {
	int t[Tmp0];
	int r[Tmp0];
	int n;
};

struct RMap {
	int t[Tmp0];
	int r[Tmp0];
	int w[Tmp0];     /* wait list, for unmatched hints */
	bits rmask;      /* occupied physical registers (< Tmp0) */
	int n;
};

enum {
	NPm = 64,      /* initial capacity of a parallel move */
};

static Fn *curfn;      /* current function */
static int pmslot;     /* lazy scratch stack slot for slot-involved pm cycles */
static bits regu;      /* registers used */
static Tmp *tmp;       /* function temporaries */
static Mem *mem;       /* function mem references */
static int8_t *cur_reg; /* O(1) temp >= Tmp0 -> phys reg in active RMap, or -1 */
static int8_t *aux_reg; /* O(1) temp >= Tmp0 -> phys reg for snapshots, or -1 */
MAKESURE(tmp0_fits_int8, Tmp0 <= 127);
static bits gpr_mask;  /* bitmask of [T.gpr0, T.gpr0 + T.ngpr) */
static bits fpr_mask;  /* bitmask of [T.fpr0, T.fpr0 + T.nfpr) */
static bits rsave_mask; /* bitmask of all T.rsave[] registers */
static struct {
	Ref src, dst;
	int cls;
} *pm;                 /* parallel move constructed (grows) */
static int pm_cap;     /* capacity of pm */
static int npm;        /* size of pm */
static int loop;       /* current loop level */
static int hascall;    /* current block contains a call */

static uint stmov;     /* stats: added moves */
static uint stblk;     /* stats: added blocks */

static inline int *
hint(int t)
{
	return &tmp[phicls(t, tmp)].hint.r;
}

static void
sethint0(int t, int r, int strict)
{
	Tmp *p;
	int av;

	p = &tmp[phicls(t, tmp)];
	av = (p->hint.m & BIT(r)) != 0;
	if (av && (strict || hascall))
		return;
	if (p->hint.r == -1 || p->hint.w < loop
	|| (!av && p->hint.w == loop && (p->hint.m & BIT(p->hint.r)) != 0)) {
		p->hint.r = r;
		p->hint.w = loop;
		tmp[t].visit = -1;
	}
}

static inline void
snapshot(SnapMap *dst, RMap *src)
{
	memcpy(dst->t, src->t, src->n * sizeof src->t[0]);
	memcpy(dst->r, src->r, src->n * sizeof src->r[0]);
	dst->n = src->n;
}

static inline int
snap_find(SnapMap *m, int t)
{
	for (int i=0; i<m->n; i++)
		if (m->t[i] == t)
			return m->r[i];
	return -1;
}

static inline Ref
snap_rref(SnapMap *m, int t)
{
	int r = snap_find(m, t);
	if (r == -1) {
		int s = tmp[t].slot;
		assert(s != -1 && "should have spilled");
		return SLOT(s);
	}
	return TMP(r);
}

static inline void
snap_load(SnapMap *m, int8_t *tab)
{
	for (int i=0; i<m->n; i++) {
		int t = m->t[i];
		if (t >= Tmp0)
			tab[t] = (int8_t)m->r[i];
	}
}

static inline void
snap_unload(SnapMap *m, int8_t *tab)
{
	for (int i=0; i<m->n; i++) {
		int t = m->t[i];
		if (t >= Tmp0)
			tab[t] = -1;
	}
}

static inline Ref
tab_rref(int8_t *tab, int t)
{
	int r = (t < Tmp0) ? t : (int)tab[t];
	if (r == -1) {
		int s = tmp[t].slot;
		assert(s != -1 && "should have spilled");
		return SLOT(s);
	}
	return TMP(r);
}

static inline int
cur_has(RMap *m, int t)
{
	return t < Tmp0 ? ((m->rmask & BIT(t)) != 0) : (cur_reg[t] >= 0);
}

static inline int
cur_find(RMap *m, int t)
{
	return t < Tmp0 ? ((m->rmask & BIT(t)) ? t : -1) : (int)cur_reg[t];
}

static inline void
radd(RMap *m, int t, int r)
{
	bits rb;
	int n = m->n;
	assert((uint)r < NBit && ((gpr_mask | fpr_mask) & BIT(r)) && "invalid register");
	rb = BIT(r);
	assert(!(m->rmask & rb) && "register already allocated");
	assert(n <= T.ngpr+T.nfpr && "too many mappings");
	if (t >= Tmp0) {
		assert(cur_reg[t] < 0 && "temporary has mapping");
		cur_reg[t] = (int8_t)r;
	} else {
		assert(t == r && "invalid temporary");
		assert(!(m->rmask & BIT(t)) && "temporary has mapping");
	}
	m->rmask |= rb;
	m->t[n] = t;
	m->r[n] = r;
	m->n = n + 1;
	regu |= rb;
}

static Ref
ralloctry(RMap *m, int t, int try)
{
	bits regs, rmask_cls, avail;
	int h, r;

	if (t < Tmp0) {
		assert(m->rmask & BIT(t));
		return TMP(t);
	}
	if (cur_reg[t] >= 0)
		return TMP(cur_reg[t]);
	r = tmp[t].visit;
	if (r == -1 || (m->rmask & BIT(r)))
		r = *hint(t);
	if (r == -1 || (m->rmask & BIT(r))) {
		if (try)
			return R;
		regs = tmp[phicls(t, tmp)].hint.m | m->rmask;
		rmask_cls = KBASE(tmp[t].cls) == 0 ? gpr_mask : fpr_mask;
		avail = (~regs) & rmask_cls;
		if (avail) {
			r = bs_firstbit(avail);
			goto Found;
		}
		avail = (~m->rmask) & rmask_cls;
		if (avail) {
			r = bs_firstbit(avail);
			goto Found;
		}
		die("no more regs");
	}
Found:
	radd(m, t, r);
	sethint0(t, r, 0);
	tmp[t].visit = r;
	h = *hint(t);
	if (h != -1 && h != r
	&& (!hascall || (tmp[phicls(t, tmp)].hint.m & BIT(h)) == 0))
		m->w[h] = t;
	return TMP(r);
}

static inline Ref
ralloc(RMap *m, int t)
{
	return ralloctry(m, t, 0);
}

static int
rfree(RMap *m, int t)
{
	int i, n, r;

	assert(t >= Tmp0 || !(BIT(t) & T.rglob));
	r = cur_find(m, t);
	if (r < 0)
		return -1;
	n = m->n;
	for (i = n - 1; m->t[i] != t; i--)
		assert(i > 0);
	m->rmask &= ~BIT(r);
	if (t >= Tmp0)
		cur_reg[t] = -1;
	m->n = --n;
	for (; i < n; i++) {
		m->t[i] = m->t[i+1];
		m->r[i] = m->r[i+1];
	}
	assert(t >= Tmp0 || t == r);
	return r;
}

static void
mdump(SnapMap *m)
{
	int i;

	for (i=0; i<m->n; i++)
		if (m->t[i] >= Tmp0)
			fprintf(stderr, " (%s, R%d)",
				tmp[m->t[i]].name,
				m->r[i]);
	fprintf(stderr, "\n");
}

static void
pmadd(Ref src, Ref dst, int k)
{
	/* An edge can carry more than NPm live values (e.g. a loop
	 * rotating 70 locals): grow instead of dying.
	 */
	if (!pm) {
		pm = vnew(NPm, sizeof pm[0], PHeap);
		pm_cap = NPm;
	} else if (npm >= pm_cap) {
		vgrow(&pm, npm+1);
		pm_cap = (int)((Vec *)pm - 1)->cap;
	}
	pm[npm].src = src;
	pm[npm].dst = dst;
	pm[npm].cls = k;
	npm++;
}

enum PMStat { ToMove, Moving, Moved };

static Ref
pmscratch(void)
{
	if (pmslot == -1) {
		if (!curfn)
			die("pmscratch without fn");
		/* Reserve 4 x 4-byte units (16 bytes) so fn->slot grows by a
		 * multiple of 4, preserving 16-byte alignment of all existing
		 * slots and giving pmslot 16-byte alignment on arm64/rv64/rbp. */
		if (curfn->slot > INT_MAX - 4)
			die("stack frame too large");
		pmslot = curfn->slot;
		curfn->slot += 4;
	}
	return SLOT(pmslot);
}

static int
pmrec(enum PMStat *status, int *stk, int depth, int i, int *k, int *slotcyc)
{
	int j, c, p, pos, hasslot;
	Ref s;

	/* note, this routine might emit
	 * too many large instructions
	 */
	if (req(pm[i].src, pm[i].dst)) {
		status[i] = Moved;
		return -1;
	}
	assert(KBASE(pm[i].cls) == KBASE(*k));
	assert((Kw|Kl) == Kl && (Ks|Kd) == Kd);
	*k |= pm[i].cls;
	for (j=0; j<npm; j++)
		if (req(pm[j].dst, pm[i].src))
			break;
	switch (j == npm ? Moved : status[j]) {
	case Moving:
		c = j; /* start of cycle */
		stk[depth] = i;
		for (pos = depth; pos >= 0 && stk[pos] != j; pos--)
			;
		assert(pos >= 0);
		hasslot = 0;
		for (p = pos; p <= depth; p++) {
			int e = stk[p];
			if (rtype(pm[e].src) == RSlot || rtype(pm[e].dst) == RSlot) {
				hasslot = 1;
				break;
			}
		}
		if (hasslot) {
			/* Break any cycle involving a stack slot using copies
			 * through a scratch stack slot so Oswap is strictly
			 * register-to-register on all targets. Emitted in
			 * reverse execution order:
			 *   last  (emitted first): pm[i].dst = copy s
			 *   mid                  : pm[e].dst = copy pm[e].src
			 *   first (emitted last) : s = copy pm[i].src
			 */
			s = pmscratch();
			emit(Ocopy, pm[i].cls, pm[i].dst, s, R);
			for (p = depth - 1; p >= pos; p--) {
				int e = stk[p];
				emit(Ocopy, pm[e].cls, pm[e].dst, pm[e].src, R);
			}
			emit(Ocopy, pm[i].cls, s, pm[i].src, R);
			*slotcyc = 1;
		} else {
			emit(Oswap, *k, R, pm[i].src, pm[i].dst);
		}
		break;
	case ToMove:
		status[i] = Moving;
		stk[depth] = i;
		c = pmrec(status, stk, depth + 1, j, k, slotcyc);
		if (c == i) {
			c = -1; /* end of cycle */
			*slotcyc = 0;
			break;
		}
		if (c != -1) {
			if (!*slotcyc)
				emit(Oswap, *k, R, pm[i].src, pm[i].dst);
			break;
		}
		/* fall through */
	case Moved:
		c = -1;
		emit(Ocopy, pm[i].cls, pm[i].dst, pm[i].src, R);
		break;
	default:
		die("unreachable");
	}
	status[i] = Moved;
	return c;
}

static void
pmgen()
{
	static enum PMStat *status;
	static int *stk;
	int i, slotcyc;

	if (!npm)
		return;
	if (!status)
		status = vnew(NPm, sizeof status[0], PHeap);
	if (!stk)
		stk = vnew(NPm, sizeof stk[0], PHeap);
	vgrow(&status, npm);
	vgrow(&stk, npm);
	memset(status, 0, (size_t)npm * sizeof status[0]);
	assert(!npm || status[npm-1] == ToMove);
	for (i=0; i<npm; i++)
		if (status[i] == ToMove) {
			slotcyc = 0;
			pmrec(status, stk, 0, i, (int[]){pm[i].cls}, &slotcyc);
		}
}

static void
move(int r, Ref to, RMap *m)
{
	int n, t, r1;

	r1 = req(to, R) ? -1 : rfree(m, to.val);
	if (m->rmask & BIT(r)) {
		/* r is used and not by to */
		assert(r1 != r);
		for (n=0; m->r[n] != r; n++)
			assert(n+1 < m->n);
		t = m->t[n];
		rfree(m, t);
		m->rmask |= BIT(r);
		ralloc(m, t);
		m->rmask &= ~BIT(r);
	}
	t = req(to, R) ? r : to.val;
	radd(m, t, r);
}

static inline int
regcpy(Ins *i)
{
	return i->op == Ocopy && isreg(i->arg[0]);
}

static Ins *
dopm(Blk *b, Ins *i, RMap *m)
{
	SnapMap m0;
	int n, r, r1, t, s;
	Ins *i1, *ip;
	bits def, m0_rmask = 0, clob_drop = 0;

	snapshot(&m0, m);
	i1 = ++i;
	do {
		i--;
		move(i->arg[0].val, i->to, m);
	} while (i != b->ins && regcpy(i-1));
	assert(m0.n <= m->n);
	if (i != b->ins && (i-1)->op == Ocall) {
		def = T.retregs((i-1)->arg[1], 0) | T.rglob;
		bits rs_keep = T.argregs((i-1)->arg[1], 0) | T.rglob;
		for (r=0; T.rsave[r]>=0; r++) {
			int rr = T.rsave[r];
			if (!(BIT(rr) & def)) {
				if (!(m->rmask & BIT(rr))) {
					/* Unoccupied caller-saved reg: reserve in rmask and regu.
					 * Only materialize into m->t/m->r if Ocall keeps it. */
					m->rmask |= BIT(rr);
					regu |= BIT(rr);
					if (BIT(rr) & rs_keep) {
						m->t[m->n] = rr;
						m->r[m->n] = rr;
						m->n++;
					} else {
						clob_drop |= BIT(rr);
					}
				} else {
					move(rr, R, m);
				}
			}
		}
	}
	for (n=0; n<m0.n; n++) {
		int mt = m0.t[n];
		if (mt < Tmp0)
			m0_rmask |= BIT(mt);
		else
			aux_reg[mt] = (int8_t)m0.r[n];
	}
	for (npm=0, n=0; n<m->n; n++) {
		t = m->t[n];
		s = tmp[t].slot;
		r1 = m->r[n];
		r = (t < Tmp0) ? ((m0_rmask & BIT(t)) ? t : -1) : (int)aux_reg[t];
		if (r != -1)
			pmadd(TMP(r1), TMP(r), tmp[t].cls);
		else if (s != -1)
			pmadd(TMP(r1), SLOT(s), tmp[t].cls);
	}
	snap_unload(&m0, aux_reg);
	for (ip=i; ip<i1; ip++) {
		if (!req(ip->to, R))
			rfree(m, ip->to.val);
		r = ip->arg[0].val;
		if (!cur_has(m, r))
			radd(m, r, r);
	}
	if (clob_drop)
		m->rmask &= ~clob_drop;
	pmgen();
	return i;
}

static inline int
prio1(Ref r1, Ref r2)
{
	/* trivial heuristic to begin with,
	 * later we can use the distance to
	 * the definition instruction
	 */
	(void) r2;
	return *hint(r1.val) != -1;
}

static inline void
insert(Ref *r, Ref **rs, int p)
{
	int i;

	rs[i = p] = r;
	while (i-- > 0 && prio1(*r, *rs[i])) {
		rs[i+1] = rs[i];
		rs[i] = r;
	}
}

static void
doblk(Blk *b, RMap *cur)
{
	int t, x, r, rf, rt, nr;
	bits rs;
	Ins *i, *i1;
	Mem *m;
	Ref *ra[4];

	if (rtype(b->jmp.arg) == RTmp)
		b->jmp.arg = ralloc(cur, b->jmp.arg.val);
	curi = &insb[NIns];
	for (i1=&b->ins[b->nins]; i1!=b->ins;) {
		emiti(*--i1);
		i = curi;
		rf = -1;
		switch (i->op) {
		case Ocall:
			rs = T.argregs(i->arg[1], 0) | T.rglob;
			{
				bits drop = rsave_mask & ~rs & cur->rmask;
				if (drop) {
					bits dropped = 0;
					int w = 0;
					for (int k = 0; k < cur->n; k++) {
						int tk = cur->t[k];
						if (tk < Tmp0 && (BIT(tk) & drop)) {
							assert(cur->r[k] == tk);
							dropped |= BIT(tk);
							continue;
						}
						assert(!(BIT(cur->r[k]) & drop));
						cur->t[w] = tk;
						cur->r[w] = cur->r[k];
						w++;
					}
					assert(dropped == drop);
					cur->n = w;
					cur->rmask &= ~drop;
				}
			}
			break;
		case Ocopy:
			if (regcpy(i)) {
				curi++;
				i1 = dopm(b, i1, cur);
				stmov += i+1 - curi;
				continue;
			}
			if (isreg(i->to))
			if (rtype(i->arg[0]) == RTmp)
				sethint0(i->arg[0].val, i->to.val, 1);
			/* fall through */
		default:
			if (!req(i->to, R)) {
				assert(rtype(i->to) == RTmp);
				r = i->to.val;
				if (r < Tmp0 && (BIT(r) & T.rglob))
					break;
				rf = rfree(cur, r);
				if (rf == -1) {
					assert(!isreg(i->to));
					curi++;
					continue;
				}
				i->to = TMP(rf);
			}
			break;
		}
		for (x=0, nr=0; x<2; x++)
			switch (rtype(i->arg[x])) {
			case RMem:
				m = &mem[i->arg[x].val];
				if (rtype(m->base) == RTmp)
					insert(&m->base, ra, nr++);
				if (rtype(m->index) == RTmp)
					insert(&m->index, ra, nr++);
				break;
			case RTmp:
				insert(&i->arg[x], ra, nr++);
				break;
			}
		for (r=0; r<nr; r++)
			*ra[r] = ralloc(cur, ra[r]->val);
		if (i->op == Ocopy && req(i->to, i->arg[0]))
			curi++;

		/* try to change the register of a hinted
		 * temporary if rf is available */
		if (rf != -1 && (t = cur->w[rf]) != 0)
		if (!(cur->rmask & BIT(rf)) && *hint(t) == rf
		&& (rt = rfree(cur, t)) != -1) {
			tmp[t].visit = -1;
			ralloc(cur, t);
			assert(cur->rmask & BIT(rf));
			emit(Ocopy, tmp[t].cls, TMP(rt), TMP(rf), R);
			stmov += 1;
			cur->w[rf] = 0;
			for (r=0; r<nr; r++)
				if (req(*ra[r], TMP(rt)))
					*ra[r] = TMP(rf);
			/* one could iterate this logic with
			 * the newly freed rt, but in this case
			 * the above loop must be changed */
		}
	}
	idup(b, curi, &insb[NIns]-curi);
}

/* qsort() comparison function to peel
 * loop nests from inside out */
static int
carve(const void *a, const void *b)
{
	Blk *ba, *bb;

	/* todo, evaluate if this order is really
	 * better than the simple postorder */
	ba = *(Blk**)a;
	bb = *(Blk**)b;
	if (ba->loop != bb->loop)
		return ba->loop > bb->loop ? -1 : +1;
	if ((ba->jmp.type == Jjtbl) != (bb->jmp.type == Jjtbl))
		return ba->jmp.type == Jjtbl ? -1 : +1;
	return ba->id > bb->id ? -1 : ba->id < bb->id;
}

/* comparison function to order temporaries
 * for allocation at the end of blocks */
static inline int
prio2(int t1, int t2)
{
	if ((tmp[t1].visit ^ tmp[t2].visit) < 0)  /* != signs */
		return tmp[t1].visit != -1 ? +1 : -1;
	if ((*hint(t1) ^ *hint(t2)) < 0)
		return *hint(t1) != -1 ? +1 : -1;
	return (tmp[t1].cost > tmp[t2].cost) - (tmp[t1].cost < tmp[t2].cost);
}

/* A jump table can carry the current value in a register to every arm
 * while a minority of those arms also need the private spill home. Move
 * the shadow store onto these edges using the physical end-of-block map.
 * No reload, phi, bounds check or register assignment changes. */
static int
slotref(Ref r, Ref slot, Fn *fn)
{
	return req(r, slot) || (rtype(r) == RMem &&
		(req(fn->mem[r.val].base, slot) || req(fn->mem[r.val].index, slot)));
}

static int
touchslot(Ins *i, Ref slot, Fn *fn)
{
	return slotref(i->arg[0], slot, fn) || slotref(i->arg[1], slot, fn)
		|| slotref(i->to, slot, fn);
}

static int
sinkhome(Fn *fn, Blk *table, Blk *src, Ins *store, Ref reg,
	uchar *needed, Blk **work)
{
	Blk *b, *s, *p;
	Ins *i, *ins;
	uint n, a, top, edges, uses;
	Ref home = store->arg[1];

	memset(needed, 0, fn->nblk);
	top = 0;
	for (b=fn->start; b; b=b->link) {
		for (n=0; n<b->nins; n++) {
			i = &b->ins[n];
			if (i == store || !touchslot(i, home, fn))
				continue;
			/* The home never escapes. Reject a second definition,
			 * address formation, and references crossed by the move. */
			if (i->op == Oaddr || i->op == Oswap || i->op == Oblit0
			|| req(i->to, home)
			|| (isstore(i->op) && req(i->arg[1], home))
			|| (b == src && i > store) || (b == table && src != table))
				return 0;
			needed[b->id] = 1;
		}
		if (req(b->jmp.arg, home)) {
			if (b == src || b == table)
				return 0;
			needed[b->id] = 1;
		}
		if (needed[b->id])
			work[top++] = b;
	}
	/* Backward may-read closure stops at the unique original definition. */
	while (top) {
		b = work[--top];
		for (a=0; a<b->npred; a++) {
			p = b->pred[a];
			if (p != src && !needed[p->id]) {
				needed[p->id] = 1;
				work[top++] = p;
			}
		}
	}
	if (src != table) {
		s = src->s1 == table ? src->s2 : src->s1;
		if (s && needed[s->id])
			return 0;
	}
	uses = edges = 0;
	for (a=0; a<=table->njtbl; a++) {
		s = a ? table->jtbl[a-1] : table->s1;
		edges++;
		if (needed[s->id]) {
			if (s->npred != 1 || s == src || s == table)
				return 0;
			uses++;
		}
	}
	if (uses > edges / 2)
		return 0;
	/* Prepend only once for duplicate table entries. Every selected target
	 * has this table as its sole predecessor. The register still contains
	 * the value when the dispatch finishes, before any edge shuffle. */
	for (a=0; a<=table->njtbl; a++) {
		s = a ? table->jtbl[a-1] : table->s1;
		if (!needed[s->id])
			continue;
		needed[s->id] = 0;
		ins = alloc((s->nins+1) * sizeof *ins);
		ins[0] = *store;
		ins[0].arg[0] = reg;
		icpy(ins+1, s->ins, s->nins);
		s->ins = ins;
		s->nins++;
	}
	*store = (Ins){.op = Onop};
	return 1;
}

static uint
sinktablehomes(Fn *fn, SnapMap *end)
{
	Blk *b, *src, **work = 0;
	uchar *needed = 0, *examined = 0;
	int j, t, r, s;
	uint n, pass, moved = 0;
	/* Bound whole-CFG walks by the target register count, independently
	 * of the number of tables in a function. */
	uint budget = (uint)(2 * T.ngpr);
	Ins *i;
	for (b=fn->start; b; b=b->link) {
		if (b->jmp.type != Jjtbl || b->loop <= 1)
			continue;
		if (!needed) {
			fillpreds(fn);
			needed = alloc(fn->nblk);
			examined = alloc((size_t)fn->ntmp);
			work = alloc(fn->nblk * sizeof *work);
		}
		for (pass=0; pass<2; pass++) {
			src = b;
			if (pass) {
				if (b->npred != 1)
					continue;
				src = b->pred[0];
				if (src == b || src->jmp.type == Jjtbl)
					continue;
			}
			for (j=0; j<end[b->id].n; j++) {
				t = end[b->id].t[j];
				r = end[b->id].r[j];
				if (t < Tmp0 || examined[t] || tmp[t].ndef != 1 || KBASE(tmp[t].cls)
				|| (T.jtblclob & BIT(r)))
					continue;
				s = tmp[t].slot;
				if (s < fn->firstspill)
					continue;
				for (n=0; n<src->nins; n++) {
					i = &src->ins[n];
					if (i->op == (uint)(Ostorew + tmp[t].cls)
					&& req(i->arg[1], SLOT(s)) && isreg(i->arg[0])) {
						if (!budget)
							return moved;
						budget--;
						/* Examine only the original spill definition.
						 * Never move a store introduced on an edge. */
						examined[t] = 1;
						moved += (uint)sinkhome(fn, b, src, i,
							snap_rref(&end[b->id], t), needed, work);
						break;
					}
				}
			}
		}
	}
	return moved;
}

/* register allocation
 * depends on rpo, phi, cost, (and obviously spill)
 */
void
rega(Fn *fn)
{
	int j, t, r, x, rl[Tmp0];
	Blk *b, *b1, *s, *blist, **blk, **bp;
	SnapMap *end, *beg, *m;
	RMap cur;
	bits *entryregs;
	uchar *allocd;
	int **livein_t;
	int *nlivein_t;
	Ins *i;
	Phi *p;
	uint u, n, sunk;
	Ref src, dst;

	/* 1. setup */
	curfn = fn;
	pmslot = -1;
	stmov = 0;
	stblk = 0;
	regu = 0;
	tmp = fn->tmp;
	mem = fn->mem;
	gpr_mask = (T.ngpr >= 64 ? ~0ULL : ((1ULL << T.ngpr) - 1)) << T.gpr0;
	fpr_mask = (T.nfpr >= 64 ? ~0ULL : ((1ULL << T.nfpr) - 1)) << T.fpr0;
	rsave_mask = 0;
	for (r=0; T.rsave[r]>=0; r++)
		rsave_mask |= BIT(T.rsave[r]);
	static SnapMap *sc_end, *sc_beg;
	static size_t sc_snap_cap;
	static int8_t *sc_cur_reg, *sc_aux_reg;
	static size_t sc_reg_cap;
	size_t nreg;

	blk = alloc(fn->nblk * sizeof blk[0]);
	if ((size_t)fn->nblk > sc_snap_cap) {
		size_t nc = sc_snap_cap ? sc_snap_cap : 64;
		while (nc < (size_t)fn->nblk)
			nc *= 2;
		sc_end = realloc(sc_end, nc * sizeof *sc_end);
		sc_beg = realloc(sc_beg, nc * sizeof *sc_beg);
		if (!sc_end || !sc_beg)
			die("rega, out of memory");
		sc_snap_cap = nc;
	}
	end = sc_end;
	beg = sc_beg;
	allocd = alloc(fn->nblk * sizeof allocd[0]);
	entryregs = alloc(fn->nblk * sizeof *entryregs);
	livein_t = alloc(fn->nblk * sizeof *livein_t);
	nlivein_t = alloc(fn->nblk * sizeof *nlivein_t);
	nreg = fn->ntmp ? (size_t)fn->ntmp : 1;
	if (nreg > sc_reg_cap) {
		size_t old_cap = sc_reg_cap;
		size_t nc = old_cap ? old_cap : 256;
		while (nc < nreg)
			nc *= 2;
		sc_cur_reg = realloc(sc_cur_reg, nc * sizeof *sc_cur_reg);
		sc_aux_reg = realloc(sc_aux_reg, nc * sizeof *sc_aux_reg);
		if (!sc_cur_reg || !sc_aux_reg)
			die("rega, out of memory");
		memset(sc_cur_reg + old_cap, -1, (nc - old_cap) * sizeof *sc_cur_reg);
		memset(sc_aux_reg + old_cap, -1, (nc - old_cap) * sizeof *sc_aux_reg);
		sc_reg_cap = nc;
	}
	cur_reg = sc_cur_reg;
	aux_reg = sc_aux_reg;

	loop = 0;
	hascall = 0;
	for (t=0; t<fn->ntmp; t++) {
		tmp[t].hint.r = t < Tmp0 ? t : -1;
		tmp[t].hint.w = loop;
		tmp[t].visit = -1;
	}
	for (bp=blk, b=fn->start; b; b=b->link)
		*bp++ = b;
	qsort(blk, fn->nblk, sizeof blk[0], carve);
	for (bp=blk; bp<&blk[fn->nblk]; bp++) {
		b = *bp;
		loop = b->loop;
		hascall = b->hascall;
		for (i=b->ins; i<&b->ins[b->nins]; i++) {
			if (i->op != Ocopy)
				continue;
			if (isreg(i->arg[0]) && !(BIT(i->arg[0].val) & T.rglob)
			&& rtype(i->to) == RTmp && i->to.val >= Tmp0
			&& (BIT(i->arg[0].val) & (KBASE(tmp[i->to.val].cls) == 0 ? gpr_mask : fpr_mask)))
				sethint0(i->to.val, i->arg[0].val, 1);
			else if (isreg(i->to) && !(BIT(i->to.val) & T.rglob)
			&& rtype(i->arg[0]) == RTmp && i->arg[0].val >= Tmp0
			&& (BIT(i->to.val) & (KBASE(tmp[i->arg[0].val].cls) == 0 ? gpr_mask : fpr_mask)))
				sethint0(i->arg[0].val, i->to.val, 1);
		}
	}

	/* 2. assign registers */
	for (bp=blk; bp<&blk[fn->nblk]; bp++) {
		b = *bp;
		n = b->id;
		loop = b->loop;
		hascall = b->hascall;
		/* Seed visit registers from the hottest already-allocated
		 * successor so end[b] aligns directly with beg[s].
		 * Priority: higher loop depth > call-free block > fall-through. */
		s = 0;
		if (b->s1 && allocd[b->s1->id])
			s = b->s1;
		if (b->s2 && allocd[b->s2->id]) {
			if (!s
			|| b->s2->loop > s->loop
			|| (b->s2->loop == s->loop && !b->s2->hascall && s->hascall)
			|| (b->s2->loop == s->loop && b->s2->hascall == s->hascall
			    && b->s2 == b->link && s != b->link))
				s = b->s2;
		}
		if (s) {
			snap_load(&beg[s->id], aux_reg);
			for (int oi=0; oi<b->nliveout_t; oi++) {
				t = b->liveout_t[oi];
				r = aux_reg[t];
				if (r != -1)
					tmp[t].visit = r;
			}
			for (p=s->phi; p; p=p->link) {
				if (rtype(p->to) != RTmp)
					continue;
				int pt = p->to.val;
				r = (pt < Tmp0) ? snap_find(&beg[s->id], pt) : (int)aux_reg[pt];
				if (r == -1)
					continue;
				for (u=0; u<p->narg; u++)
					if (p->blk[u] == b) {
						if (rtype(p->arg[u]) == RTmp && p->arg[u].val >= Tmp0)
							tmp[p->arg[u].val].visit = r;
						break;
					}
			}
			snap_unload(&beg[s->id], aux_reg);
		}
		cur.n = 0;
		cur.rmask = 0;
		memset(cur.w, 0, sizeof cur.w);
		for (x=0; x<b->nliveout_t; x++) {
			t = b->liveout_t[x];
			j = x;
			rl[j] = t;
			while (j-- > 0 && prio2(t, rl[j]) > 0) {
				rl[j+1] = rl[j];
				rl[j] = t;
			}
		}
		bits outr = b->liveout_r;
		while (outr) {
			r = bs_firstbit(outr);
			radd(&cur, r, r);
			outr &= outr - 1;
		}
		if (b->jmp.type == Jjtbl && T.jtblclob) {
			bits cm = T.jtblclob & gpr_mask & ~cur.rmask;
			while (cm) {
				r = bs_firstbit(cm);
				radd(&cur, r, r);
				cm &= cm - 1;
			}
		}
		for (j=0; j<x; j++)
			ralloctry(&cur, rl[j], 1);
		for (j=0; j<x; j++)
			ralloc(&cur, rl[j]);
		if (b->jmp.type == Jjtbl && T.jtblclob) {
			bits cm = T.jtblclob & gpr_mask;
			while (cm) {
				r = bs_firstbit(cm);
				rfree(&cur, r);
				cm &= cm - 1;
			}
		}
		snapshot(&end[n], &cur);
		if (b->jmp.type == Jjtbl && T.jtblidx && rtype(b->jmp.arg) == RTmp
		&& b->jmp.arg.val >= Tmp0 && !cur_has(&cur, b->jmp.arg.val))
			radd(&cur, b->jmp.arg.val, T.jtblidx);
		doblk(b, &cur);
		snapshot(&beg[n], &cur);
		entryregs[n] = cur.rmask;
		/* Build compact sorted live-in list for Step 4 and reset cur_reg in O(cur.n). */
		for (p=b->phi; p; p=p->link)
			if (rtype(p->to) == RTmp && p->to.val >= Tmp0)
				cur_reg[p->to.val] = -1;
		int li_buf[Tmp0];
		int nli = 0;
		for (j=0; j<cur.n; j++) {
			t = cur.t[j];
			if (t >= Tmp0 && cur_reg[t] >= 0) {
				cur_reg[t] = -1;
				int pos = nli++;
				while (pos > 0 && li_buf[pos-1] > t) {
					li_buf[pos] = li_buf[pos-1];
					pos--;
				}
				li_buf[pos] = t;
			}
		}
		nlivein_t[n] = nli;
		if (nli > 0) {
			livein_t[n] = alloc_raw((size_t)nli * sizeof livein_t[n][0]);
			memcpy(livein_t[n], li_buf, (size_t)nli * sizeof li_buf[0]);
		} else {
			livein_t[n] = 0;
		}
		allocd[n] = 1;
	}

	/* 3. emit copies shared by multiple edges
	 * to the same block */
	for (s=fn->start; s; s=s->link) {
		if (s->npred <= 1)
			continue;
		m = &beg[s->id];

		/* rl maps a register that is live at the
		 * beginning of s to the one used in all
		 * predecessors (if any, -1 otherwise) */
		memset(rl, 0, sizeof rl);
		bits phi_done = 0;

		/* to find the register of a phi in a
		 * predecessor, we have to find the
		 * corresponding argument */
		if (s->phi) {
			snap_load(m, cur_reg);
			for (p=s->phi; p; p=p->link) {
				if (rtype(p->to) != RTmp)
					continue;
				int pt = p->to.val;
				r = (pt < Tmp0) ? snap_find(m, pt) : (int)cur_reg[pt];
				if (r == -1)
					continue;
				for (u=0; u<p->narg; u++) {
					b = p->blk[u];
					src = p->arg[u];
					if (rtype(src) != RTmp)
						continue;
					x = snap_find(&end[b->id], src.val);
					if (x == -1) /* spilled */
						continue;
					rl[r] = (!rl[r] || rl[r] == x) ? x : -1;
				}
				if (rl[r] == 0)
					rl[r] = -1;
				phi_done |= BIT(r);
			}
			snap_unload(m, cur_reg);
		}

		/* process non-phis temporaries (pred-outer for O(1) end[b] lookup) */
		for (bp=s->pred; bp<&s->pred[s->npred]; bp++) {
			SnapMap *eb = &end[(*bp)->id];
			snap_load(eb, aux_reg);
			for (j=0; j<m->n; j++) {
				t = m->t[j];
				r = m->r[j];
				if (t < Tmp0 || (phi_done & BIT(r)) || rl[r] == -1)
					continue;
				x = aux_reg[t];
				if (x == -1) /* spilled */
					continue;
				rl[r] = (!rl[r] || rl[r] == x) ? x : -1;
			}
			snap_unload(eb, aux_reg);
		}
		for (j=0; j<m->n; j++) {
			r = m->r[j];
			if (m->t[j] >= Tmp0 && !(phi_done & BIT(r)) && rl[r] == 0)
				rl[r] = -1;
		}

		npm = 0;
		for (j=0; j<m->n; j++) {
			t = m->t[j];
			r = m->r[j];
			x = rl[r];
			assert(x != 0 || t < Tmp0 /* todo, ditto */);
			if (x > 0 && !(entryregs[s->id] & BIT(x))) {
				pmadd(TMP(x), TMP(r), tmp[t].cls);
				m->r[j] = x;
				entryregs[s->id] |= BIT(x);
			}
		}
		curi = &insb[NIns];
		pmgen();
		j = &insb[NIns] - curi;
		if (j == 0)
			continue;
		stmov += j;
		s->nins += j;
		i = alloc(s->nins * sizeof(Ins));
		icpy(icpy(i, curi, j), s->ins, s->nins-j);
		s->ins = i;
	}

	if (debug['R'])  {
		fprintf(stderr, "\n> Register mappings:\n");
		for (n=0; n<fn->nblk; n++) {
			b = fn->rpo[n];
			fprintf(stderr, "\t%-10s beg", b->name);
			mdump(&beg[n]);
			fprintf(stderr, "\t           end");
			mdump(&end[n]);
		}
		fprintf(stderr, "\n");
	}

	/* 4. emit remaining copies in new blocks */
	blist = 0;
	for (b=fn->start;; b=b->link) {
		Blk **e2[2] = {&b->s1, &b->s2};
		uint32_t ne = 2 + (b->jmp.type == Jjtbl ? b->njtbl : 0);
		Blk ***edges = e2;
		Blk **origs = 0;
		Blk **tramps = 0;
		uint32_t ei;
		if (b->jmp.type == Jjtbl) {
			edges = alloc(ne * sizeof edges[0]);
			origs = alloc(ne * sizeof origs[0]);
			tramps = alloc(ne * sizeof tramps[0]);
			edges[0] = &b->s1;
			edges[1] = &b->s2;
			for (ei = 0; ei < b->njtbl; ei++)
				edges[2 + ei] = &b->jtbl[ei];
		}
		snap_load(&end[b->id], aux_reg);
		for (ei = 0; ei < ne; ei++) {
			s = *edges[ei];
			if (!s)
				continue;
			if (origs) {
				uint32_t ek;
				for (ek = 0; ek < ei; ek++)
					if (origs[ek] == s)
						break;
				if (ek < ei) {
					if (tramps[ek])
						*edges[ei] = tramps[ek];
					continue;
				}
				origs[ei] = s;
				tramps[ei] = 0;
			}
			npm = 0;
			snap_load(&beg[s->id], cur_reg);
			for (p=s->phi; p; p=p->link) {
				dst = p->to;
				assert(rtype(dst)==RSlot || rtype(dst)==RTmp);
				if (rtype(dst) == RTmp) {
					r = (dst.val < Tmp0) ? snap_find(&beg[s->id], dst.val) : (int)cur_reg[dst.val];
					if (r == -1)
						continue;
					dst = TMP(r);
				}
				for (u=0; p->blk[u]!=b; u++)
					assert(u+1 < p->narg);
				src = p->arg[u];
				if (rtype(src) == RTmp)
					src = (src.val < Tmp0) ? snap_rref(&end[b->id], src.val) : tab_rref(aux_reg, src.val);
				pmadd(src, dst, p->cls);
			}
			int *li = livein_t[s->id];
			int nli = nlivein_t[s->id];
			for (j = 0; j < nli; j++) {
				t = li[j];
				src = tab_rref(aux_reg, t);
				dst = tab_rref(cur_reg, t);
				pmadd(src, dst, tmp[t].cls);
			}
			snap_unload(&beg[s->id], cur_reg);
			curi = &insb[NIns];
			pmgen();
			if (curi == &insb[NIns])
				continue;
			b1 = newblk();
			b1->istramp = 1;
			b1->loop = (b->loop+s->loop) / 2;
			b1->link = blist;
			blist = b1;
			b1->id = fn->nblk++;
			b1->name = strf(PFn, "%s_%s", b->name, s->name);
			stmov += &insb[NIns]-curi;
			stblk += 1;
			idup(b1, curi, &insb[NIns]-curi);
			b1->jmp.type = Jjmp;
			b1->s1 = s;
			*edges[ei] = b1;
			if (tramps)
				tramps[ei] = b1;
		}
		snap_unload(&end[b->id], aux_reg);
		if (!b->link) {
			b->link = blist;
			break;
		}
	}
	for (b=fn->start; b; b=b->link)
		b->phi = 0;
	fn->reg = regu;
	sunk = sinktablehomes(fn, end);
	if (qbe_check) {
		for (t = 0; t < fn->ntmp; t++)
			assert(cur_reg[t] == -1 && aux_reg[t] == -1);
	}

	if (debug['R']) {
		fprintf(stderr, "\n> Register allocation statistics:\n");
		fprintf(stderr, "\tnew moves:  %d\n", stmov);
		fprintf(stderr, "\tnew blocks: %d\n", stblk);
		fprintf(stderr, "\tsunk homes: %u\n", sunk);
		fprintf(stderr, "\n> After register allocation:\n");
		printfn(fn, stderr);
	}
}
