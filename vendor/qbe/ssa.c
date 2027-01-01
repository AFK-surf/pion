#include "all.h"
#include <stdarg.h>

void
adduse(Tmp *tmp, int ty, Blk *b, ...)
{
	Use *u;
	int n;
	va_list ap;

	if (!tmp->use)
		return;
	va_start(ap, b);
	n = tmp->nuse;
	vgrow(&tmp->use, ++tmp->nuse);
	u = &tmp->use[n];
	u->type = ty;
	u->bid = b->id;
	switch (ty) {
	case UPhi:
		u->u.phi = va_arg(ap, Phi *);
		break;
	case UIns:
		u->u.ins = va_arg(ap, Ins *);
		break;
	case UJmp:
		break;
	default:
		die("unreachable");
	}
	va_end(ap);
}

static inline void
pushuse_phi(Tmp *tmp, Blk *b, Phi *p)
{
	Use *u;
	uint n;

	if (!tmp->use)
		return;
	n = tmp->nuse;
	vgrow(&tmp->use, ++tmp->nuse);
	u = &tmp->use[n];
	u->type = UPhi;
	u->bid = b->id;
	u->u.phi = p;
}

static inline void
pushuse_at(Tmp *tmp, int ty, uint bid, Ins *i)
{
	uint n = tmp->nuse;
	tmp->nuse = n + 1;
	if (n == ((Vec *)tmp->use - 1)->cap)
		vgrow_slow(&tmp->use, n + 1);
	Use *u = &tmp->use[n];
	u->type = ty;
	u->bid = bid;
	u->u.ins = i;
}

static inline Tmp *
vtmp_at(Tmp *tmp, Ref r)
{
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
	uint32_t u = ref_bits(r);
	return ((u & 7u) == 0 && u >= (Tmp0 << 3))
		? (Tmp *)((char *)tmp + ((size_t)u << 4)) : 0;
#else
	return (r.type == RTmp && r.val >= Tmp0) ? &tmp[r.val] : 0;
#endif
}

MAKESURE(tmp_size_128, sizeof(Tmp) == 128);
static uchar opwidth[NOp];

static void
init_opwidth(void)
{
	int op, x;
	for (op = 0; op < NOp; op++) {
		if (isload(op)) opwidth[op] = (uchar)(op == Oload ? WFull : Wsb + (op - Oloadsb));
		else if (isext(op)) opwidth[op] = (uchar)(Wsb + (op - Oextsb));
		else if (iscmp(op, &x, &x)) opwidth[op] = (uchar)Wub;
		else if (isparbh(op)) opwidth[op] = (uchar)(Wsb + (op - Oparsb));
	}
}

/* fill usage, width, phi, and class information
 * must not change .visit fields
 */
void
filluse(Fn *fn)
{
	static int ow_init;
	Blk *b;
	Phi *p;
	Ins *i;
	int t, tp, w;
	uint a, bid;
	Tmp *tmp, *vt;

	if (!ow_init) { init_opwidth(); ow_init = 1; }
	tmp = fn->tmp;
	for (t=Tmp0; t<fn->ntmp; t++) {
		tmp[t].def = 0;
		tmp[t].bid = -1u;
		tmp[t].ndef = 0;
		tmp[t].nuse = 0;
		tmp[t].cls = 0;
		tmp[t].phi = 0;
		tmp[t].width = WFull;
		if (tmp[t].use == 0)
			tmp[t].use = vnew_raw(4, sizeof(Use));
	}
	for (b=fn->start; b; b=b->link) {
		bid = b->id;
		for (p=b->phi; p; p=p->link) {
			assert(rtype(p->to) == RTmp);
			tp = p->to.val;
			tmp[tp].bid = bid;
			tmp[tp].ndef++;
			tmp[tp].cls = p->cls;
			tp = phicls(tp, fn->tmp);
			for (a=0; a<p->narg; a++)
				if (rtype(p->arg[a]) == RTmp) {
					t = p->arg[a].val;
					pushuse_phi(&tmp[t], b, p);
					t = phicls(t, fn->tmp);
					if (t != tp)
						tmp[t].phi = tp;
				}
		}
		for (i=b->ins; i<&b->ins[b->nins]; i++) {
			if (!req(i->to, R)) {
				assert(rtype(i->to) == RTmp);
				w = opwidth[i->op];
				if ((w == Wsw || w == Wuw) && i->cls == Kw)
					w = WFull;
				t = i->to.val;
				tmp[t].width = w;
				tmp[t].def = i;
				tmp[t].bid = bid;
				tmp[t].ndef++;
				tmp[t].cls = i->cls;
			}
			if ((vt = vtmp_at(tmp, i->arg[0]))) pushuse_at(vt, UIns, bid, i);
			if ((vt = vtmp_at(tmp, i->arg[1]))) pushuse_at(vt, UIns, bid, i);
		}
		if ((vt = vtmp_at(tmp, b->jmp.arg))) pushuse_at(vt, UJmp, bid, 0);
	}
}

static Ref
refindex(int t, Fn *fn)
{
	return newtmp(fn->tmp[t].name, fn->tmp[t].cls, fn);
}

/* A temp can affect the local rewrite only in blocks defining it.  Index
 * multi-definition temps in link order to preserve renaming and worklist order.
 * A single instruction definition already has its block in filluse's table. */
typedef struct DefBlocks DefBlocks;
struct DefBlocks {
	Blk **blocks;
	uint count;
};

/* At SSA construction phi placement queries virtual temporaries one at a
 * time. Physical-register pressure is first needed after instruction
 * selection. Project the ordinary backwards equations onto the candidates. */
typedef struct PhiFlow PhiFlow;
struct PhiFlow {
	BSet gen[1], kill[1], phi[1];
};

static void
upuse(Ref r, int *index, PhiFlow *b)
{
	if (rtype(r) == RTmp && index[r.val] && !bshas(b->kill, index[r.val]))
		bsset(b->gen, index[r.val]);
}

static void
flowedge(BSet *out, Blk *s, PhiFlow *flow)
{
	if (s)
		for (uint k=0; k<out->nt; k++)
			out->t[k] |= s->in->t[k] & ~flow[s->id].phi->t[k];
}

/* Return 1 when the unique non-entry instruction definition of temp t
 * dominates every use of t (so t is already valid SSA and needs no phi
 * insertion or renaming). */
static int
single_def_dominates_uses(Fn *f, int t)
{
	Tmp *v = &f->tmp[t];
	uint defb = v->bid;
	Blk *db = f->rpo[defb];

	for (uint i = 0; i < v->nuse; i++) {
		Use *u = &v->use[i];
		if (u->type == UPhi) {
			Phi *p = u->u.phi;
			for (uint a = 0; a < p->narg; a++)
				if (req(p->arg[a], TMP(t)) && !dom(db, p->blk[a]))
					return 0;
		} else if (u->bid == defb) {
			if (u->type == UIns && u->u.ins <= v->def)
				return 0;
		} else {
			if (!dom(db, f->rpo[u->bid]))
				return 0;
		}
	}
	return 1;
}

static int
philive(Fn *f, int **out_index)
{
	uint slots = 1;
	int *index;
	PhiFlow *flow;

	/* Preserve the general checker's target-specific call handling and
	 * validation for non-abstract operands. */
	for (Blk *b=f->start; b; b=b->link) {
		if (rtype(b->jmp.arg) == RCall)
			goto General;
		for (Ins *i=b->ins; i<&b->ins[b->nins]; i++)
			if ((!req(i->to, R) && rtype(i->to) != RTmp)
			|| rtype(i->arg[0]) == RMem || rtype(i->arg[1]) == RMem
			|| (i->op == Ocall && rtype(i->arg[1]) == RCall))
				goto General;
	}
	index = alloc(f->ntmp * sizeof *index);
	for (int t=Tmp0; t<f->ntmp; t++) {
		Tmp *v = &f->tmp[t];
		if (v->phi || !v->ndef)
			continue;
		if (v->ndef == 1) {
			if (!v->def || v->bid == f->start->id)
				continue;
			if (single_def_dominates_uses(f, t))
				continue;
		}
		index[t] = slots++;
	}
	if (slots == 1) {
		*out_index = 0;
		return 0;
	}
	flow = alloc(f->nblk * sizeof *flow);
	for (Blk *b=f->start; b; b=b->link) {
		bsinit(b->in, slots);
		bsinit(b->out, slots);
		bsinit(flow[b->id].gen, slots);
		bsinit(flow[b->id].kill, slots);
		bsinit(flow[b->id].phi, slots);
	}
	for (Blk *b=f->start; b; b=b->link) {
		PhiFlow *v = &flow[b->id];
		for (Phi *p=b->phi; p; p=p->link) {
			if (rtype(p->to)==RTmp && index[p->to.val])
				bsset(v->phi, index[p->to.val]);
			for (uint j=0; j<p->narg; j++)
				if (rtype(p->arg[j])==RTmp && index[p->arg[j].val])
					bsset(p->blk[j]->out, index[p->arg[j].val]);
		}
		for (Ins *i=b->ins; i<&b->ins[b->nins]; i++) {
			upuse(i->arg[0], index, v);
			upuse(i->arg[1], index, v);
			if (rtype(i->to)==RTmp && index[i->to.val])
				bsset(v->kill, index[i->to.val]);
		}
		upuse(b->jmp.arg, index, v);
	}
	int changed;
	do {
		changed = 0;
		for (int n=f->nblk-1; n>=0; n--) {
			Blk *b = f->rpo[n];
			PhiFlow *v = &flow[b->id];
			flowedge(b->out, b->s1, flow);
			flowedge(b->out, b->s2, flow);
			if (b->jmp.type == Jjtbl)
				for (uint j=0; j<b->njtbl; j++)
					flowedge(b->out, b->jtbl[j], flow);
			for (uint k=0; k<b->in->nt; k++) {
				bits word = v->gen->t[k] | (b->out->t[k] & ~v->kill->t[k]);
				changed |= word != b->in->t[k];
				b->in->t[k] = word;
			}
		}
	} while (changed);
	*out_index = index;
	return 1;
General:
	filllive(f);
	*out_index = 0;
	return 1;
}

static int phiins_changed;

static void
phiins(Fn *fn, int *ti)
{
	BSet u[1], defs[1];
	Blk *a, *b, **blist, **be, **bp;
	Ins *i;
	Phi *p;
	Ref r;
	int t, nt;
	uint n, defb;
	short k;
	DefBlocks *index;
	Blk **storage, *single;
	uint *seen, j, count;
	size_t cap;

	phiins_changed = 0;

	bsinit(u, fn->nblk);
	bsinit(defs, fn->nblk);
	blist = alloc_raw(fn->nblk * sizeof blist[0]);
	be = &blist[fn->nblk];
	nt = fn->ntmp;
	index = alloc(nt * sizeof *index);
	seen = alloc(fn->nblk * sizeof *seen);
	cap = 0;
	for (t=Tmp0; t<nt; t++)
		if (fn->tmp[t].ndef > 1)
			cap += fn->tmp[t].ndef;
	storage = alloc_raw(cap * sizeof *storage);
	for (t=Tmp0; t<nt; t++)
		if (fn->tmp[t].ndef > 1) {
			index[t].blocks = storage;
			storage += fn->tmp[t].ndef;
		}
	for (b=fn->start; b; b=b->link)
		for (i=b->ins; i<&b->ins[b->nins]; i++)
			if (rtype(i->to) == RTmp && i->to.val >= Tmp0) {
				DefBlocks *d = &index[i->to.val];
				if (d->blocks && (!d->count || d->blocks[d->count-1] != b))
					d->blocks[d->count++] = b;
			}
	for (t=Tmp0; t<nt; t++) {
		fn->tmp[t].visit = 0;
		if (fn->tmp[t].phi != 0 || !fn->tmp[t].ndef)
			continue;
		if (fn->tmp[t].ndef == 1) {
			defb = fn->tmp[t].bid;
			if (defb == fn->start->id || !fn->tmp[t].def)
				continue;
			if (ti) {
				if (!ti[t])
					continue;
			} else if (single_def_dominates_uses(fn, t)) {
				continue;
			}
			single = fn->rpo[defb];
			count = 1;
		} else {
			single = 0;
			count = index[t].count;
		}
		/* philive numbers exactly the temporaries queried below. */
		assert(!ti || ti[t] > 0);
		bszero(u);
		k = Kx;
		bp = be;
		for (j=0; j<count; j++) {
			b = single ? single : index[t].blocks[j];
			r = R;
			for (i=b->ins; i<&b->ins[b->nins]; i++) {
				if (!req(r, R)) {
					if (req(i->arg[0], TMP(t)))
						i->arg[0] = r;
					if (req(i->arg[1], TMP(t)))
						i->arg[1] = r;
				}
				if (req(i->to, TMP(t))) {
					if (!bshas(b->out, ti ? ti[t] : t)) {
						r = refindex(t, fn);
						i->to = r;
						phiins_changed = 1;
					} else {
						if (!bshas(u, b->id)) {
							bsset(u, b->id);
							*--bp = b;
						}
						if (clsmerge(&k, i->cls))
							die("invalid input");
					}
				}
			}
			if (!req(r, R) && req(b->jmp.arg, TMP(t)))
				b->jmp.arg = r;
		}
		bscopy(defs, u);
		while (bp != be) {
			fn->tmp[t].visit = t;
			phiins_changed = 1;
			b = *bp++;
			bsclr(u, b->id);
			for (n=0; n<b->nfron; n++) {
				a = b->fron[n];
				if (seen[a->id] == (uint)t)
					continue;
				seen[a->id] = t;
				if (bshas(a->in, ti ? ti[t] : t)) {
					p = alloc(sizeof *p);
					p->cls = k;
					p->to = TMP(t);
					p->link = a->phi;
					p->arg = vnew(0, sizeof p->arg[0], PFn);
					p->blk = vnew(0, sizeof p->blk[0], PFn);
					a->phi = p;
					if (!bshas(defs, a->id))
					if (!bshas(u, a->id)) {
						bsset(u, a->id);
						*--bp = a;
					}
				}
			}
		}
	}
}

typedef struct Name Name;
struct Name {
	Ref r;
	Blk *b;
	Name *up;
};

static Name *namel;

static Name *
nnew(Ref r, Blk *b, Name *up)
{
	Name *n;

	if (namel) {
		n = namel;
		namel = n->up;
	} else
		/* could use alloc, here
		 * but namel should be reset
		 */
		n = emalloc(sizeof *n);
	n->r = r;
	n->b = b;
	n->up = up;
	return n;
}

static void
nfree(Name *n)
{
	n->up = namel;
	namel = n;
}

static void
rendef(Ref *r, Blk *b, Name **stk, Fn *fn)
{
	Ref r1;
	int t;

	t = r->val;
	if (req(*r, R) || !fn->tmp[t].visit)
		return;
	r1 = refindex(t, fn);
	fn->tmp[r1.val].visit = t;
	stk[t] = nnew(r1, b, stk[t]);
	*r = r1;
}

static Ref
getstk(int t, Blk *b, Name **stk)
{
	Name *n, *n1;

	n = stk[t];
	while (n && !dom(n->b, b)) {
		n1 = n;
		n = n->up;
		nfree(n1);
	}
	stk[t] = n;
	if (!n) {
		/* uh, oh, warn */
		return UNDEF;
	} else
		return n->r;
}

static void
renblk(Blk *b, Name **stk, Fn *fn)
{
	Phi *p;
	Ins *i;
	Blk *s, **ps, *succ[3];
	int t, m;

	for (p=b->phi; p; p=p->link)
		rendef(&p->to, b, stk, fn);
	for (i=b->ins; i<&b->ins[b->nins]; i++) {
		for (m=0; m<2; m++) {
			t = i->arg[m].val;
			if (rtype(i->arg[m]) == RTmp)
			if (fn->tmp[t].visit)
				i->arg[m] = getstk(t, b, stk);
		}
		rendef(&i->to, b, stk, fn);
	}
	t = b->jmp.arg.val;
	if (rtype(b->jmp.arg) == RTmp)
	if (fn->tmp[t].visit)
		b->jmp.arg = getstk(t, b, stk);
	succ[0] = b->s1;
	succ[1] = b->s2 == b->s1 ? 0 : b->s2;
	succ[2] = 0;
	for (ps=succ; (s=*ps); ps++)
		for (p=s->phi; p; p=p->link) {
			t = p->to.val;
			if ((t=fn->tmp[t].visit)) {
				m = p->narg++;
				vgrow(&p->arg, p->narg);
				vgrow(&p->blk, p->narg);
				p->arg[m] = getstk(t, b, stk);
				p->blk[m] = b;
			}
		}
	if (b->jmp.type == Jjtbl) {
		uint32_t jk;
		for (jk = 0; jk < b->njtbl; jk++) {
			s = b->jtbl[jk];
			if (s == b->s1)
				continue;
			for (p=s->phi; p; p=p->link) {
				if (p->narg > 0 && p->blk[p->narg-1] == b)
					continue;
				t = p->to.val;
				if ((t=fn->tmp[t].visit)) {
					m = p->narg++;
					vgrow(&p->arg, p->narg);
					vgrow(&p->blk, p->narg);
					p->arg[m] = getstk(t, b, stk);
					p->blk[m] = b;
				}
			}
		}
	}
	for (s=b->dom; s; s=s->dlink)
		renblk(s, stk, fn);
}

/* require rpo and use */
int
ssa(Fn *fn)
{
	Name **stk, *n;
	int d, nt;
	Blk *b, *b1;

	nt = fn->ntmp;
	d = debug['L'];
	debug['L'] = 0;
	filldom(fn);
	if (debug['N']) {
		fprintf(stderr, "\n> Dominators:\n");
		for (b1=fn->start; b1; b1=b1->link) {
			if (!b1->dom)
				continue;
			fprintf(stderr, "%10s:", b1->name);
			for (b=b1->dom; b; b=b->dlink)
				fprintf(stderr, " %s", b->name);
			fprintf(stderr, "\n");
		}
	}
	int *ti;
	if (!philive(fn, &ti)) {
		for (int t = Tmp0; t < nt; t++)
			fn->tmp[t].visit = 0;
		phiins_changed = 0;
	} else {
		fillfron(fn);
		phiins(fn, ti);
	}
	if (phiins_changed) {
		stk = emalloc(nt * sizeof stk[0]);
		renblk(fn->start, stk, fn);
		while (nt--)
			while ((n=stk[nt])) {
				stk[nt] = n->up;
				nfree(n);
			}
		free(stk);
	}
	debug['L'] = d;
	if (debug['N']) {
		fprintf(stderr, "\n> After SSA construction:\n");
		printfn(fn, stderr);
	}
	return phiins_changed;
}

static int
phicheck(Phi *p, Blk *b, Ref t)
{
	Blk *b1;
	uint n;

	for (n=0; n<p->narg; n++)
		if (req(p->arg[n], t)) {
			b1 = p->blk[n];
			if (b1 != b && !sdom(b, b1))
				return 1;
		}
	return 0;
}

/* require use and ssa */
void
ssacheck(Fn *fn)
{
	Tmp *t;
	Ins *i;
	Phi *p;
	Use *u;
	Blk *b, *bu;
	Ref r;

	for (t=&fn->tmp[Tmp0]; t-fn->tmp < fn->ntmp; t++) {
		if (t->ndef > 1)
			err("ssa temporary %%%s defined more than once",
				t->name);
		if (t->nuse > 0 && t->ndef == 0) {
			bu = fn->rpo[t->use[0].bid];
			goto Err;
		}
	}
	for (b=fn->start; b; b=b->link) {
		for (p=b->phi; p; p=p->link) {
			r = p->to;
			t = &fn->tmp[r.val];
			for (u=t->use; u<&t->use[t->nuse]; u++) {
				bu = fn->rpo[u->bid];
				if (u->type == UPhi) {
					if (phicheck(u->u.phi, b, r))
						goto Err;
				} else
					if (bu != b && !sdom(b, bu))
						goto Err;
			}
		}
		for (i=b->ins; i<&b->ins[b->nins]; i++) {
			if (rtype(i->to) != RTmp)
				continue;
			r = i->to;
			t = &fn->tmp[r.val];
			for (u=t->use; u<&t->use[t->nuse]; u++) {
				bu = fn->rpo[u->bid];
				if (u->type == UPhi) {
					if (phicheck(u->u.phi, b, r))
						goto Err;
				} else {
					if (bu == b) {
						if (u->type == UIns)
							if (u->u.ins <= i)
								goto Err;
					} else
						if (!sdom(b, bu))
							goto Err;
				}
			}
		}
	}
	return;
Err:
	if (t->visit)
		die("%%%s violates ssa invariant", t->name);
	else
		err("ssa temporary %%%s is used undefined in @%s",
			t->name, bu->name);
}
