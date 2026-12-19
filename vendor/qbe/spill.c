#include "all.h"

static void
aggreg(Blk *hd, Blk *b)
{
	int k;

	/* aggregate looping information at
	 * loop headers */
	bsunion(hd->gen, b->gen);
	if (b->hascall)
		hd->loopcall = 1;
	for (k=0; k<2; k++)
		if (b->nlive[k] > hd->nlive[k])
			hd->nlive[k] = b->nlive[k];
}

static void
tmpuse(Ref r, int use, int loop, Fn *fn)
{
	Mem *m;
	Tmp *t;

	if (rtype(r) == RMem) {
		m = &fn->mem[r.val];
		tmpuse(m->base, 1, loop, fn);
		tmpuse(m->index, 1, loop, fn);
	}
	else if (rtype(r) == RTmp && r.val >= Tmp0) {
		t = &fn->tmp[r.val];
		t->nuse += use;
		t->ndef += !use;
		t->cost += loop;
	}
}

/* evaluate spill costs of temporaries,
 * this also fills usage information
 * requires rpo, preds
 */
void
fillcost(Fn *fn)
{
	int n;
	uint a;
	Blk *b;
	Ins *i;
	Tmp *t;
	Phi *p;

	for (b=fn->start; b; b=b->link) {
		b->hascall = 0;
		b->loopcall = 0;
		for (i=b->ins; i<&b->ins[b->nins]; i++)
			if (i->op == Ocall) {
				b->hascall = 1;
				break;
			}
	}
	loopiter(fn, aggreg);
	if (debug['S']) {
		fprintf(stderr, "\n> Loop information:\n");
		for (b=fn->start; b; b=b->link) {
			for (a=0; a<b->npred; ++a)
				if (b->id <= b->pred[a]->id)
					break;
			if (a != b->npred) {
				fprintf(stderr, "\t%-10s", b->name);
				fprintf(stderr, " (% 3d ", b->nlive[0]);
				fprintf(stderr, "% 3d) ", b->nlive[1]);
				dumpts(b->gen, fn->tmp, stderr);
			}
		}
	}
	for (t=fn->tmp; t-fn->tmp < fn->ntmp; t++) {
		t->cost = t-fn->tmp < Tmp0 ? UINT_MAX : 0;
		t->nuse = 0;
		t->ndef = 0;
	}
	for (b=fn->start; b; b=b->link) {
		for (p=b->phi; p; p=p->link) {
			t = &fn->tmp[p->to.val];
			tmpuse(p->to, 0, 0, fn);
			for (a=0; a<p->narg; a++) {
				n = p->blk[a]->loop;
				t->cost += n;
				tmpuse(p->arg[a], 1, n, fn);
			}
		}
		n = b->loop;
		for (i=b->ins; i<&b->ins[b->nins]; i++) {
			tmpuse(i->to, 0, n, fn);
			tmpuse(i->arg[0], 1, n, fn);
			tmpuse(i->arg[1], 1, n, fn);
		}
		tmpuse(b->jmp.arg, 1, n, fn);
	}
	if (debug['S']) {
		fprintf(stderr, "\n> Spill costs:\n");
		for (n=Tmp0; n<fn->ntmp; n++)
			fprintf(stderr, "\t%-10s %d\n",
				fn->tmp[n].name,
				fn->tmp[n].cost);
		fprintf(stderr, "\n");
	}
}

static Tmp *tmp;  /* current temporaries (for tcmpX) */
static int ntmp;  /* current # of temps */
static int locs;  /* stack size used by locals */
static int slot4; /* next slot of 4 bytes */
static int slot8; /* ditto, 8 bytes */
static BSet mask[2][1]; /* class masks (for back-edge hd path) */
static bits mask0_w0, mask1_w0;

/* Tracked active set for v: exact list of live temps >= Tmp0 + per-class counts. */
static int *v_list;
static int *v_pos;
static int v_n;
static int v_tcnt[2];

/* Stamp array for preferred/favorite sets (avoids bszero(w) per instruction). */
static uint32_t *fav_mark;
static uint32_t fav_gen;

/* Reusable sort buffers for limit/limit2_v/reloads. */
static int *tarr0, *tarr1;
static int tarr_cap;

static void
ensure_tarr(int need)
{
	if (need <= tarr_cap)
		return;
	int nc = tarr_cap ? tarr_cap : 128;
	while (nc < need)
		nc *= 2;
	free(tarr0);
	free(tarr1);
	tarr0 = emalloc((size_t)nc * sizeof tarr0[0]);
	tarr1 = emalloc((size_t)nc * sizeof tarr1[0]);
	tarr_cap = nc;
}

/* Next use of each temporary in the block being processed (Belady order).
 *
 * The loop-weighted use count `cost` cannot tell apart the temporaries of a
 * long straight-line block: in an unrolled hash round (SHA-256: 344 temps of
 * equal cost) or a field multiplication, every short-lived intermediate and
 * every value loaded at the top costs the same, and the tie-break on the temp
 * number then evicts the value needed by the very next instruction while
 * keeping one used a hundred instructions later.  When one instruction does
 * not fit, the candidates are therefore ordered by their next use in the
 * block (Belady): the temporaries not used again in the block are evicted
 * first (among them the lowest cost first, as before), then the ones used
 * later in the block, furthest next use first.  The block's jump argument is
 * not recorded as a use: the flag or comparison a `jnz` reads is computed
 * just before it, after every eviction point, and recording it changed no
 * output (compiler, invar, crypto kernels).
 *
 * This only applies where register pressure is a property of the block:
 * blocks inside a loop (`loop > 1`) and blocks of at least SpillNearIns
 * instructions.  Call sites (`dopm`) and block boundaries keep the cost order,
 * which measured better there (live-through values around calls).
 *
 * Both limits are empirical, chosen on a handful of workloads (the
 * compiler itself, invar's jsx_app, pion-packages crypto kernels), not
 * derived: with 128 a single-block field squaring (between 128 and 256
 * instructions by the time it is spilled) still benefits and the compiler's
 * own amd64 .text shrinks by 5.4 KB of 7.57 MB; with 256 the squaring loses
 * it; ordering every eviction this way grew the compiler by 1.8%, mostly in
 * call-dense driver functions.  SpillNearGpr = 16 keeps the rule to amd64
 * (14 allocatable): on an Apple M4 (28) it made the Ed25519 field
 * multiplication 3.0% and signing 1.8% slower (stack loads in fe_mul 32 ->
 * 59), for no gain on SHA-256 or PBKDF2 beyond what the rotate fusion gives.
 */
enum {
	SpillNearIns = 128,
	SpillNearGpr = 16,
};
static int *nu_pos;          /* index in the block of the nearest later use */
static uint32_t *nu_stamp;   /* nu_gen of the block nu_pos was set in */
static uint32_t nu_gen;
static int nu_order;         /* comparing inside one instruction's eviction */

static inline uint
nextuse(int t)
{
	return nu_stamp[t] == nu_gen ? (uint)nu_pos[t] : UINT_MAX;
}

static inline void
nu_note(Ref r, int pos)
{
	if (rtype(r) == RTmp && r.val >= Tmp0) {
		nu_pos[r.val] = pos;
		nu_stamp[r.val] = nu_gen;
	}
}

static void
nu_args(Fn *fn, Ins *i, int pos)
{
	int n;
	Mem *m;

	for (n=0; n<2; n++)
		if (rtype(i->arg[n]) == RMem) {
			m = &fn->mem[i->arg[n].val];
			nu_note(m->base, pos);
			nu_note(m->index, pos);
		} else
			nu_note(i->arg[n], pos);
}

static int
tcmp0(const void *pa, const void *pb)
{
	int ta, tb;
	uint ca, cb;

	ta = *(const int *)pa;
	tb = *(const int *)pb;
	ca = tmp[ta].cost;
	cb = tmp[tb].cost;
	if (ca != cb)
		return (cb < ca) ? -1 : 1;
	return (ta > tb) - (ta < tb);
}

static int
tcmp_fav(const void *pa, const void *pb)
{
	int ta = *(const int *)pa;
	int tb = *(const int *)pb;
	int c = (fav_mark[tb] == fav_gen) - (fav_mark[ta] == fav_gen);
	return c ? c : tcmp0(pa, pb);
}

/* tcmp_fav, then next use within the block, then tcmp0 (see nu_pos) */
static int
tcmp_fav_near(const void *pa, const void *pb)
{
	int ta = *(const int *)pa;
	int tb = *(const int *)pb;
	int c = (fav_mark[tb] == fav_gen) - (fav_mark[ta] == fav_gen);
	uint na, nb;

	if (c)
		return c;
	na = nextuse(ta);
	nb = nextuse(tb);
	if (na != nb)
		return (na < nb) ? -1 : 1;
	return tcmp0(pa, pb);
}

static Ref
slot(int t)
{
	int s;

	assert(t >= Tmp0 && "cannot spill register");
	s = tmp[t].slot;
	if (s == -1) {
		/* specific to NAlign == 3 */
		/* nice logic to pack stack slots
		 * on demand, there can be only
		 * one hole and slot4 points to it
		 *
		 * invariant: slot4 <= slot8
		 */
		if (KWIDE(tmp[t].cls)) {
			s = slot8;
			if (slot4 == slot8)
				slot4 += 2;
			slot8 += 2;
		} else {
			s = slot4;
			if (slot4 == slot8) {
				slot8 += 2;
				slot4 += 1;
			} else
				slot4 = slot8;
		}
		s += locs;
		tmp[t].slot = s;
	}
	return SLOT(s);
}

/* Portable 64-bit population count (same SWAR form as util.c popcnt);
 * avoids compiler builtins so every gated host C compiler accepts it. */
static inline uint
fitcount(bits b)
{
	b = (b & 0x5555555555555555) + ((b>>1) & 0x5555555555555555);
	b = (b & 0x3333333333333333) + ((b>>2) & 0x3333333333333333);
	b = (b & 0x0f0f0f0f0f0f0f0f) + ((b>>4) & 0x0f0f0f0f0f0f0f0f);
	b += (b>>8);
	b += (b>>16);
	b += (b>>32);
	return b & 0xff;
}

static inline void
v_clear(BSet *v)
{
	v->t[0] = 0;
	for (int i=0; i<v_n; i++) {
		int t = v_list[i];
		bsclr(v, t);
		v_pos[t] = -1;
	}
	v_n = 0;
	v_tcnt[0] = 0;
	v_tcnt[1] = 0;
}

static inline void
v_add(BSet *v, int t)
{
	if (t < Tmp0) {
		v->t[0] |= BIT(t);
		return;
	}
	if (v_pos[t] < 0) {
		bsset(v, t);
		v_pos[t] = v_n;
		v_list[v_n++] = t;
		v_tcnt[KBASE(tmp[t].cls)]++;
	}
}

static inline void
v_del(BSet *v, int t)
{
	if (t < Tmp0) {
		v->t[0] &= ~BIT(t);
		return;
	}
	int p = v_pos[t];
	if (p >= 0) {
		bsclr(v, t);
		int last = v_list[--v_n];
		v_list[p] = last;
		v_pos[last] = p;
		v_pos[t] = -1;
		v_tcnt[KBASE(tmp[t].cls)]--;
	}
}

static inline int
v_fits(BSet *v, int kg, int kf)
{
	int gpr = (int)fitcount(v->t[0] & mask0_w0) + v_tcnt[0];
	int fpr = (int)fitcount(v->t[0] & mask1_w0) + v_tcnt[1];
	return gpr <= kg && fpr <= kf;
}

static inline void
sort_ints_asc(int *a, int n)
{
	for (int i=1; i<n; i++) {
		int x = a[i];
		int j = i - 1;
		while (j >= 0 && a[j] > x) {
			a[j+1] = a[j];
			j--;
		}
		a[j+1] = x;
	}
}

static void
save_compact_v(BSet *v, int **out_t, int *out_n, bits *out_r)
{
	*out_r = v->t[0];
	*out_n = v_n;
	if (v_n > 0) {
		int *arr = alloc((size_t)v_n * sizeof *arr);
		memcpy(arr, v_list, (size_t)v_n * sizeof *arr);
		sort_ints_asc(arr, v_n);
		*out_t = arr;
	} else {
		*out_t = 0;
	}
}

/* restricts b to hold at most k
 * temporaries, preferring those
 * with the largest spill cost
 * (used by back-edge loop-header path)
 */
static void
limit_bs(BSet *b, int k)
{
	int i, t, nt;

	nt = bscount(b);
	if (nt <= k)
		return;
	ensure_tarr(nt);
	for (i=0, t=0; bsiter(b, &t); t++) {
		bsclr(b, t);
		tarr0[i++] = t;
	}
	if (nt > 1)
		qsort(tarr0, nt, sizeof tarr0[0], tcmp0);
	for (i=0; i<k && i<nt; i++)
		bsset(b, tarr0[i]);
	for (; i<nt; i++)
		slot(tarr0[i]);
}

/* Fast O(|v|) limit2 over tracked active set v.
 * Preserves exact slot() allocation order (GPR class then FPR class, sorted
 * by tcmp0/tcmp_fav) and optionally records evicted temps in ev_out. */
static void
limit2_v(BSet *v, int k1, int k2, int use_fav, int *ev_out, int ev_cap, int *nev_out)
{
	int gpr_regs = (int)fitcount(v->t[0] & mask0_w0);
	int fpr_regs = (int)fitcount(v->t[0] & mask1_w0);
	int lim0 = (T.ngpr - k1) - gpr_regs;
	int lim1 = (T.nfpr - k2) - fpr_regs;
	int over0 = v_tcnt[0] > lim0;
	int over1 = v_tcnt[1] > lim1;

	if (!over0 && !over1)
		return;
	if (lim0 < 0)
		lim0 = 0;
	if (lim1 < 0)
		lim1 = 0;

	ensure_tarr(v_n);
	int n0 = 0, n1 = 0;
	for (int i=0; i<v_n; i++) {
		int t = v_list[i];
		if (KBASE(tmp[t].cls) == 0) {
			if (over0)
				tarr0[n0++] = t;
		} else {
			if (over1)
				tarr1[n1++] = t;
		}
	}

	int (*cmp)(const void *, const void *) =
		use_fav ? (nu_order ? tcmp_fav_near : tcmp_fav) : tcmp0;
	if (over0) {
		if (n0 > 1)
			qsort(tarr0, n0, sizeof tarr0[0], cmp);
		for (int i=lim0; i<n0; i++) {
			int t = tarr0[i];
			slot(t);
			v_del(v, t);
			if (ev_out) {
				assert(*nev_out < ev_cap);
				ev_out[(*nev_out)++] = t;
			}
		}
	}
	if (over1) {
		if (n1 > 1)
			qsort(tarr1, n1, sizeof tarr1[0], cmp);
		for (int i=lim1; i<n1; i++) {
			int t = tarr1[i];
			slot(t);
			v_del(v, t);
			if (ev_out) {
				assert(*nev_out < ev_cap);
				ev_out[(*nev_out)++] = t;
			}
		}
	}
}

static inline void
sethint_v(bits r)
{
	/* T.rglob registers are globally occupied in cur_rmask and never allocated;
	 * skipping pure T.rglob avoids touching all live temps on >95% of insns. */
	bits rr = r & ~T.rglob;
	if (!rr)
		return;
	for (int i=0; i<v_n; i++)
		tmp[phicls(v_list[i], tmp)].hint.m |= rr;
}

static inline void
emit_reloads_sorted(int *ev, int nev)
{
	if (nev <= 0)
		return;
	if (nev > 1)
		sort_ints_asc(ev, nev);
	for (int i=0; i<nev; i++) {
		int t = ev[i];
		if (t >= Tmp0)
			emit(Oload, tmp[t].cls, TMP(t), slot(t), R);
	}
}

static inline void
store(Ref r, int s)
{
	if (s != -1)
		emit(Ostorew + tmp[r.val].cls, 0, R, r, SLOT(s));
}

static inline int
regcpy(Ins *i)
{
	return i->op == Ocopy && isreg(i->arg[0]);
}

static Ins *
dopm(Blk *b, Ins *i, BSet *v)
{
	int n, t;
	Ins *i1;
	bits r;
	int ev_buf[256];
	int *ev = ev_buf;
	int ev_cap = (int)(sizeof ev_buf / sizeof ev_buf[0]);
	int nev = 0;

	i1 = ++i;
	do {
		i--;
		t = i->to.val;
		if (!req(i->to, R))
		if (bshas(v, t)) {
			v_del(v, t);
			store(i->to, tmp[t].slot);
		}
		v_add(v, i->arg[0].val);
	} while (i != b->ins && regcpy(i-1));
	if (v_n > ev_cap) {
		ev_cap = v_n;
		ev = alloc((size_t)ev_cap * sizeof *ev);
	}
	if (i != b->ins && (i-1)->op == Ocall) {
		v->t[0] &= ~T.retregs((i-1)->arg[1], 0);
		limit2_v(v, T.nrsave[0], T.nrsave[1], 0, ev, ev_cap, &nev);
		for (n=0, r=0; T.rsave[n]>=0; n++)
			r |= BIT(T.rsave[n]);
		v->t[0] |= T.argregs((i-1)->arg[1], 0);
	} else {
		limit2_v(v, 0, 0, 0, ev, ev_cap, &nev);
		r = v->t[0];
	}
	sethint_v(r);
	emit_reloads_sorted(ev, nev);
	do
		emiti(*--i1);
	while (i1 != i);
	return i;
}

static void
merge_succ_compact(BSet *v, Blk *bu, Blk *bv, int is_first, uint32_t prev_gen)
{
	Phi *p;
	uint a;
	int keep_all = (bu->loop <= bv->loop);

	v->t[0] |= bv->livein_r;
	for (int k=0; k<bv->nlivein_t; k++) {
		int t = bv->livein_t[k];
		if (is_first || fav_mark[t] == prev_gen)
			fav_mark[t] = fav_gen;
		if (keep_all || tmp[t].slot == -1)
			v_add(v, t);
	}
	for (p=bv->phi; p; p=p->link)
		for (a=0; a<p->narg; a++)
			if (p->blk[a] == bu && rtype(p->arg[a]) == RTmp) {
				int t = p->arg[a].val;
				if (t < Tmp0) {
					v->t[0] |= BIT(t);
				} else {
					if (is_first || fav_mark[t] == prev_gen)
						fav_mark[t] = fav_gen;
					if (keep_all || tmp[t].slot == -1)
						v_add(v, t);
				}
			}
}

/* spill code insertion
 * requires spill costs, rpo, liveness
 *
 * Note: this populates each block's compact post-spill liveout_t/livein_t
 * (and updates b->out when debug['S'] is set) for rega().
 */
void
spill(Fn *fn)
{
	Blk *b, *s1, *s2, *hd, **bp;
	int j, l, t, k, lvarg[2];
	int preferred[5], np, pi, selector;
	uint n;
	BSet u[1], v[1], w[1];
	Ins *i;
	Phi *p;
	Mem *m;
	bits r;

	tmp = fn->tmp;
	ntmp = fn->ntmp;
	bsinit(u, ntmp);
	bsinit(v, ntmp);
	bsinit(w, ntmp);
	bsinit(mask[0], ntmp);
	bsinit(mask[1], ntmp);
	locs = fn->firstspill = fn->slot;
	slot4 = 0;
	slot8 = 0;
	for (t=0; t<ntmp; t++) {
		k = 0;
		if (t >= T.fpr0 && t < T.fpr0 + T.nfpr)
			k = 1;
		if (t >= Tmp0)
			k = KBASE(tmp[t].cls);
		bsset(mask[k], t);
	}
	mask0_w0 = mask[0]->t[0];
	mask1_w0 = mask[1]->t[0];

	v_list = alloc((size_t)(ntmp ? ntmp : 1) * sizeof *v_list);
	v_pos = alloc((size_t)(ntmp ? ntmp : 1) * sizeof *v_pos);
	memset(v_pos, -1, (size_t)(ntmp ? ntmp : 1) * sizeof *v_pos);
	v_n = 0;
	v_tcnt[0] = 0;
	v_tcnt[1] = 0;
	fav_mark = alloc((size_t)(ntmp ? ntmp : 1) * sizeof *fav_mark);
	fav_gen = 0;
	nu_pos = 0;   /* allocated on the first eviction that needs it */
	nu_stamp = 0;
	nu_gen = 0;
	nu_order = 0;

	for (bp=&fn->rpo[fn->nblk]; bp!=fn->rpo;) {
		b = *--bp;
		/* invariant: all blocks with bigger rpo got
		 * their livein_t/livein_r updated. */

		/* 1. find temporaries in registers at
		 * the end of the block (put them in v) */
		curi = 0;
		s1 = b->s1;
		s2 = b->s2;
		hd = 0;
		if (s1 && s1->id <= b->id)
			hd = s1;
		if (s2 && s2->id <= b->id)
		if (!hd || s2->id >= hd->id)
			hd = s2;
		if (b->jmp.type == Jjtbl) {
			uint32_t jk;
			for (jk = 0; jk < b->njtbl; jk++)
				if (b->jtbl[jk]->id <= b->id)
				if (!hd || b->jtbl[jk]->id >= hd->id)
					hd = b->jtbl[jk];
		}
		int clob = (b->jmp.type == Jjtbl) ? T.njtblclob : 0;
		v_clear(v);
		if (hd) {
			/* back-edge */
			hd->gen->t[0] |= T.rglob; /* don't spill registers */
			for (k=0; k<2; k++) {
				n = k == 0 ? (uint)(T.ngpr - clob) : (uint)T.nfpr;
				bscopy(u, b->out);
				bsinter(u, mask[k]);
				bscopy(w, u);
				bsinter(u, hd->gen);
				bsdiff(w, hd->gen);
				if (bscount(u) < n) {
					j = bscount(w); /* live through */
					l = hd->nlive[k];
					/* Do not pull already-spilled live-through
					 * temps (unused in loop hd) back into regs. */
					for (t=Tmp0; bsiter(w, &t); t++)
						if (tmp[t].slot != -1)
							bsclr(w, t);
					if (k == 0 && hd->loopcall) {
						int ncallee = T.ngpr - T.nrsave[0] - clob;
						int nlim = (int)n - (l - j);
						int budget = ncallee - (int)bscount(u);
						if (budget < nlim)
							nlim = budget;
						limit_bs(w, nlim);
					} else
						limit_bs(w, (int)n - (l - j));
					bsunion(u, w);
				} else
					limit_bs(u, n);
				v->t[0] |= u->t[0];
				if (b->out_hi >= 1) {
					uint wlo = b->out_lo > 0 ? b->out_lo : 1;
					for (uint wi=wlo; wi<=b->out_hi; wi++) {
						bits word = u->t[wi];
						while (word) {
							int bit = bs_firstbit(word);
							v_add(v, (int)(wi * NBit) + bit);
							word &= word - 1;
						}
					}
				}
			}
		} else if (s1) {
			/* avoid reloading temporaries
			 * in the middle of loops */
			fav_gen++;
			merge_succ_compact(v, b, s1, 1, 0);
			if (s2) {
				uint32_t pg = fav_gen++;
				merge_succ_compact(v, b, s2, 0, pg);
			}
			if (b->jmp.type == Jjtbl) {
				uint32_t jk;
				for (jk = 0; jk < b->njtbl; jk++) {
					uint32_t pg = fav_gen++;
					merge_succ_compact(v, b, b->jtbl[jk], 0, pg);
				}
			}
			limit2_v(v, clob, 0, 1, NULL, 0, NULL);
		} else {
			v->t[0] = b->out->t[0];
			if (b->out_hi >= 1) {
				uint wlo = b->out_lo > 0 ? b->out_lo : 1;
				for (uint wi=wlo; wi<=b->out_hi; wi++) {
					bits word = b->out->t[wi];
					while (word) {
						int bit = bs_firstbit(word);
						v_add(v, (int)(wi * NBit) + bit);
						word &= word - 1;
					}
				}
			}
			if (rtype(b->jmp.arg) == RCall)
				v->t[0] |= T.retregs(b->jmp.arg, 0);
		}
		/* A selector dead on every successor only lives up to dispatch.
		 * It can occupy a table scratch without evicting a live-out. */
		selector = -1;
		if (b->jmp.type == Jjtbl && T.jtblidx && rtype(b->jmp.arg) == RTmp
		&& b->jmp.arg.val >= Tmp0 && !bshas(b->out, b->jmp.arg.val)) {
			selector = b->jmp.arg.val;
			assert(KBASE(tmp[selector].cls) == 0);
		} else if (rtype(b->jmp.arg) == RTmp) {
			t = b->jmp.arg.val;
			assert(KBASE(tmp[t].cls) == 0);
			v_add(v, t);
			limit2_v(v, clob, 0, 0, NULL, 0, NULL);
			if (!bshas(v, t))
				b->jmp.arg = slot(t);
		}
		if (b->jmp.type == Jjtbl && T.jtblclob)
			sethint_v(T.jtblclob);
		if (b->out_hi >= 1) {
			uint wlo = b->out_lo > 0 ? b->out_lo : 1;
			for (uint wi=wlo; wi<=b->out_hi; wi++) {
				bits word = b->out->t[wi] & ~v->t[wi];
				while (word) {
					int bit = bs_firstbit(word);
					slot((int)(wi * NBit) + bit);
					word &= word - 1;
				}
			}
		}
		save_compact_v(v, &b->liveout_t, &b->nliveout_t, &b->liveout_r);
		if (debug['S']) {
			bszero(b->out);
			b->out->t[0] = v->t[0];
			for (int vi=0; vi<v_n; vi++)
				bsset(b->out, v_list[vi]);
		}
		if (selector >= 0)
			v_add(v, selector);

		/* 2. process the block instructions */
		curi = &insb[NIns];
		int near = T.ngpr <= SpillNearGpr
			&& (b->loop > 1 || b->nins >= SpillNearIns);
		/* next uses are only recorded once the block first needs an
		 * eviction (catching up on the instructions already passed), so
		 * blocks that never overflow pay nothing */
		int nu_live = 0;
		nu_gen++;
		for (i=&b->ins[b->nins]; i!=b->ins;) {
			i--;
			if (nu_live)
				nu_args(fn, i, (int)(i - b->ins));
			if (regcpy(i)) {
				i = dopm(b, i, v);
				continue;
			}
			np = 0;
			if (!req(i->to, R)) {
				assert(rtype(i->to) == RTmp);
				t = i->to.val;
				if (bshas(v, t))
					v_del(v, t);
				else {
					/* make sure we have a reg
					 * for the result */
					assert(t >= Tmp0 && "dead reg");
					v_add(v, t);
					preferred[np++] = t;
				}
			}
			j = T.memargs(i->op);
			for (n=0; n<2; n++)
				if (rtype(i->arg[n]) == RMem)
					j--;
			for (n=0; n<2; n++)
				switch (rtype(i->arg[n])) {
				case RMem:
					t = i->arg[n].val;
					m = &fn->mem[t];
					if (rtype(m->base) == RTmp) {
						v_add(v, m->base.val);
						preferred[np++] = m->base.val;
					}
					if (rtype(m->index) == RTmp) {
						v_add(v, m->index.val);
						preferred[np++] = m->index.val;
					}
					break;
				case RTmp:
					t = i->arg[n].val;
					lvarg[n] = bshas(v, t);
					v_add(v, t);
					if (j-- <= 0)
						preferred[np++] = t;
					break;
				}
			if (!v_fits(v, T.ngpr, T.nfpr)) {
				int ev[32];
				int nev = 0;
				if (near && !nu_live) {
					Ins *k;
					if (!nu_pos) {
						nu_pos = alloc((size_t)ntmp * sizeof *nu_pos);
						nu_stamp = alloc((size_t)ntmp * sizeof *nu_stamp);
						memset(nu_stamp, 0, (size_t)ntmp * sizeof *nu_stamp);
					}
					for (k=&b->ins[b->nins]; k!=i;) {
						k--;
						nu_args(fn, k, (int)(k - b->ins));
					}
					nu_live = 1;
				}
				fav_gen++;
				for (pi=0; pi<np; pi++)
					if (preferred[pi] >= Tmp0)
						fav_mark[preferred[pi]] = fav_gen;
				nu_order = near;
				limit2_v(v, 0, 0, 1, ev, (int)(sizeof ev / sizeof ev[0]), &nev);
				nu_order = 0;
				for (n=0; n<2; n++)
					if (rtype(i->arg[n]) == RTmp) {
						t = i->arg[n].val;
						if (!bshas(v, t)) {
							/* do not reload if the
							 * argument is dead
							 */
							if (!lvarg[n]) {
								for (int ei=0; ei<nev; ei++)
									if (ev[ei] == t)
										ev[ei] = -1;
							}
							i->arg[n] = slot(t);
						}
					}
				emit_reloads_sorted(ev, nev);
			}
			if (!req(i->to, R)) {
				t = i->to.val;
				store(i->to, tmp[t].slot);
				if (t >= Tmp0)
					/* in case i->to was a
					 * dead temporary */
					v_del(v, t);
			}
			emiti(*i);
			r = v->t[0]; /* Tmp0 is NBit */
			if (r)
				sethint_v(r);
		}
		if (b == fn->start)
			assert(v->t[0] == (T.rglob | fn->reg));
		else
			assert(v->t[0] == T.rglob);

		for (p=b->phi; p; p=p->link) {
			assert(rtype(p->to) == RTmp);
			t = p->to.val;
			if (bshas(v, t)) {
				v_del(v, t);
				store(p->to, tmp[t].slot);
			} else if (bshas(b->in, t))
				/* only if the phi is live */
				p->to = slot(p->to.val);
		}
		save_compact_v(v, &b->livein_t, &b->nlivein_t, &b->livein_r);
		idup(b, curi, &insb[NIns]-curi);
	}

	/* align the locals to a 16 byte boundary */
	/* specific to NAlign == 3 */
	slot8 += slot8 & 3;
	fn->slot += slot8;

	if (debug['S']) {
		fprintf(stderr, "\n> Block information:\n");
		for (b=fn->start; b; b=b->link) {
			fprintf(stderr, "\t%-10s (% 5d) ", b->name, b->loop);
			dumpts(b->out, fn->tmp, stderr);
		}
		fprintf(stderr, "\n> After spilling:\n");
		printfn(fn, stderr);
	}
}

/* =========================================================================
 * Post-rega dead two-step reload fusion + spill-slot liveness graph coloring
 * and hot-slot short-displacement layout.
 * ========================================================================= */

static int
ins_reads_physreg(Fn *fn, Ins *ins, int r)
{
	int n;
	Mem *m;

	if (ins->op == Oxidiv || ins->op == Oxdiv
	|| ins->op == Oximul || ins->op == Oxmul)
		return 1;
	for (n = 0; n < 2; n++) {
		if (isreg(ins->arg[n]) && (int)ins->arg[n].val == r)
			return 1;
		if (rtype(ins->arg[n]) == RMem) {
			m = &fn->mem[ins->arg[n].val];
			if ((isreg(m->base) && (int)m->base.val == r)
			|| (isreg(m->index) && (int)m->index.val == r))
				return 1;
		}
	}
	if (ins->op == Ocall) {
		if (rtype(ins->arg[1]) != RCall)
			return 1;
		if (T.argregs(ins->arg[1], 0) & BIT(r))
			return 1;
	}
	return 0;
}

static void
fuse_dead_reloads(Fn *fn)
{
	bits rsave_mask;
	uint bi, k, k1, j;
	int n, r, dead;
	Blk *b;
	Ins *i0, *i1, *ins;

	rsave_mask = 0;
	for (n = 0; T.rsave[n] >= 0; n++)
		rsave_mask |= BIT(T.rsave[n]);

	for (bi = 0; bi < fn->nblk; bi++) {
		b = fn->rpo[bi];
		for (k = 0; k + 1 < b->nins; k++) {
		retry_k:
			i0 = &b->ins[k];
			if ((i0->op != Oload && i0->op != Ocopy)
			|| !isreg(i0->to)
			|| (T.rglob & BIT(i0->to.val))
			|| rtype(i0->arg[0]) != RSlot)
				continue;

			for (k1 = k + 1; k1 < b->nins; k1++) {
				if (b->ins[k1].op != Onop && b->ins[k1].op != Odbgloc)
					break;
			}
			if (k1 >= b->nins)
				continue;

			i1 = &b->ins[k1];
			if (i1->op != Ocopy
			|| !isreg(i1->to)
			|| (T.rglob & BIT(i1->to.val))
			|| !req(i1->arg[0], i0->to)
			|| req(i1->to, i0->to)
			|| i1->cls != i0->cls)
				continue;

			r = (int)i0->to.val;
			dead = 0;
			for (j = k1 + 1; j < b->nins; j++) {
				ins = &b->ins[j];
				if (ins->op == Onop || ins->op == Odbgloc)
					continue;
				if (ins_reads_physreg(fn, ins, r))
					break;
				if (isreg(ins->to) && (int)ins->to.val == r) {
					dead = 1;
					break;
				}
				if (ins->op == Ocall && (rsave_mask & BIT(r))) {
					dead = 1;
					break;
				}
			}
			if (dead) {
				i0->to = i1->to;
				*i1 = (Ins){.op = Onop};
				/* Re-inspect i0 in case of a chained dead copy. */
				goto retry_k;
			}
		}
	}
}

static const uint32_t *cs_sort_freq;
static const uint8_t *cs_sort_units;
static const int *cs_sort_tie;

static int
cs_cmp_desc(const void *pa, const void *pb)
{
	int a = *(const int *)pa;
	int b = *(const int *)pb;

	if (cs_sort_freq[a] != cs_sort_freq[b])
		return cs_sort_freq[a] > cs_sort_freq[b] ? -1 : 1;
	if (cs_sort_units[a] != cs_sort_units[b])
		return cs_sort_units[a] > cs_sort_units[b] ? -1 : 1;
	if (cs_sort_tie)
		return (cs_sort_tie[a] > cs_sort_tie[b]) - (cs_sort_tie[a] < cs_sort_tie[b]);
	return (a > b) - (a < b);
}

static inline uint32_t
cs_sat_add(uint32_t a, uint32_t b)
{
	return (UINT32_MAX - a < b) ? UINT32_MAX : (a + b);
}

static int
cs_record_slot(int s, int units, uint32_t weight, int base, int range, uint8_t *slot_units, uint32_t *slot_freq)
{
	int off;

	if (s < base)
		return 1;
	off = s - base;
	if (off >= range)
		return 0;
	if (units != 1 && units != 2)
		return 0;
	/* All QBE targets are little-endian: a 4-byte read of an 8-byte spill
	 * slot reads its low 4 bytes at the same base slot. Promote to the max
	 * observed width (overlap with off+1 is still rejected below, and only
	 * full-width writes kill the slot in liveness). */
	if ((uint8_t)units > slot_units[off])
		slot_units[off] = (uint8_t)units;
	slot_freq[off] = cs_sat_add(slot_freq[off], weight);
	return 1;
}

static void
cs_add_conflict(uint64_t *adj, int nwords, int u, const uint64_t *live)
{
	uint64_t *row = adj + (size_t)u * (size_t)nwords;
	int w;

	for (w = 0; w < nwords; w++)
		row[w] |= live[w];
}

typedef struct PackItem PackItem;
struct PackItem {
	int kind; /* 0 = alloc, 1 = spill color */
	int idx;
	int sz;
	int align;
	uint32_t refs;   /* static instruction reference count */
	uint32_t weight; /* loop-weighted reference count */
	int tie;
};

static int
cs_pack_cmp(const void *pa, const void *pb)
{
	const PackItem *a = (const PackItem *)pa;
	const PackItem *b = (const PackItem *)pb;
	int a_big = (a->sz > 32);
	int b_big = (b->sz > 32);
	uint64_t lhs, rhs;

	/* Objects > 128B cannot fit inside [-128, -1](%rbp); never let them
	 * block smaller objects from using the disp8 window. */
	if (a_big != b_big)
		return a_big ? 1 : -1;
	lhs = (uint64_t)a->refs * (uint64_t)b->sz;
	rhs = (uint64_t)b->refs * (uint64_t)a->sz;
	if (lhs != rhs)
		return lhs > rhs ? -1 : 1;
	lhs = (uint64_t)a->weight * (uint64_t)b->sz;
	rhs = (uint64_t)b->weight * (uint64_t)a->sz;
	if (lhs != rhs)
		return lhs > rhs ? -1 : 1;
	if (a->sz != b->sz)
		return a->sz < b->sz ? -1 : 1;
	if (a->refs != b->refs)
		return a->refs > b->refs ? -1 : 1;
	return (a->tie > b->tie) - (a->tie < b->tie);
}

static inline void
cs_touch_alloc(Ref r, uint32_t bw, int base, const int *alloc_owner,
	uint32_t *alloc_refs, uint32_t *alloc_freq, int *do_alloc)
{
	int s, ai;

	if (!*do_alloc || rtype(r) != RSlot)
		return;
	s = rsval(r);
	if (s < 0 || s >= base)
		return;
	ai = alloc_owner[s];
	if (ai < 0) {
		*do_alloc = 0;
		return;
	}
	alloc_refs[ai] = cs_sat_add(alloc_refs[ai], 1U);
	alloc_freq[ai] = cs_sat_add(alloc_freq[ai], bw);
}

static int
cs_pack_unified(const PackItem *items, int nitems, int *item_off)
{
	enum { MaxHoles = 64 };
	struct { int s, e; } holes[MaxHoles];
	int nholes = 0;
	int cur = 0;
	int pass, idx;

	for (idx = 0; idx < nitems; idx++)
		item_off[idx] = -1;

	/* Pass 0: greedily fill the 128B (32-unit) disp8 window with the
	 * densest items that fit completely inside [0, 32).
	 * Pass 1: pack all remaining items compactly with hole reuse. */
	for (pass = 0; pass < 2; pass++) {
		for (idx = 0; idx < nitems; idx++) {
			int sz, align, placed;

			if (item_off[idx] >= 0)
				continue;
			sz = items[idx].sz;
			align = items[idx].align;
			if (pass == 0 && sz > 32)
				continue;
			placed = -1;

			/* Holes are only created by align padding (width 1..3 units). */
			if (sz <= 3 && nholes > 0) {
				int hi;
				for (hi = 0; hi < nholes; hi++) {
					int hs = holes[hi].s;
					int he = holes[hi].e;
					int a = (hs + align - 1) & ~(align - 1);
					if (a + sz <= he) {
						placed = a;
						if (a > hs && a + sz < he) {
							holes[hi].e = a;
							if (nholes < MaxHoles) {
								holes[nholes].s = a + sz;
								holes[nholes].e = he;
								nholes++;
							}
						} else if (a > hs) {
							holes[hi].e = a;
						} else if (a + sz < he) {
							holes[hi].s = a + sz;
						} else {
							int mj;
							for (mj = hi + 1; mj < nholes; mj++)
								holes[mj - 1] = holes[mj];
							nholes--;
						}
						break;
					}
				}
			}
			if (placed < 0) {
				int a = (cur + align - 1) & ~(align - 1);
				if (pass == 0 && a + sz > 32)
					continue;
				if (a > cur && nholes < MaxHoles) {
					holes[nholes].s = cur;
					holes[nholes].e = a;
					nholes++;
				}
				placed = a;
				cur = a + sz;
			}
			item_off[idx] = placed;
		}
	}
	return cur;
}

static int
color_spill_slots(Fn *fn)
{
	int unified_reordered = 0;
	enum { MaxSpillSlots = 4096, MaxSlotRange = 32768 };
	int base, top, range, nsp, nwords, ncolors, color_cap;
	int off, id, u, v, w, c, s4, s8, base_aligned, total_spill, new_fn_slot;
	int high_to_low, changed, is_amd64, do_alloc, has_spill, ai, mi;
	uint bi, k, nblk;
	Blk *b;
	Ins *i;
	Mem *m;

	int *alloc_owner = NULL;
	uint32_t *alloc_refs = NULL;
	uint32_t *alloc_freq = NULL;
	int *new_alloc_s = NULL;
	PackItem *items = NULL;
	int *item_off = NULL;
	uint8_t *slot_units = NULL;
	uint32_t *slot_refs = NULL;
	uint32_t *slot_freq = NULL;
	int *s2id = NULL;
	int *orig_s = NULL;
	uint8_t *units = NULL;
	uint32_t *refs = NULL;
	uint32_t *freq = NULL;
	uint64_t *use_bs = NULL;
	uint64_t *def_bs = NULL;
	uint64_t *in_bs = NULL;
	uint64_t *out_bs = NULL;
	uint64_t *live = NULL;
	uint64_t *adj = NULL;
	int *order = NULL;
	int *slot_color = NULL;
	uint8_t *color_units = NULL;
	uint32_t *color_refs = NULL;
	uint32_t *color_freq = NULL;
	uint64_t *color_conflict = NULL;
	int *corder = NULL;
	int *color_off = NULL;
	int *new_s = NULL;

	base = fn->firstspill;
	top = fn->slot;
	nblk = fn->nblk;
	if (nblk == 0)
		return 0;
	is_amd64 = (strncmp(T.name, "amd64", 5) == 0);
	/* amd64_win pins its outgoing call shadow/stack-arg area (winabi.c
	 * prealloc_outargs) at slot 0 (0(%rsp)), so unified alloc+spill
	 * reordering is restricted to SysV/Apple amd64 (!T.windows). */
	do_alloc = (is_amd64 && !T.windows && !fn->vararg && fn->nalloc > 0 && base > 0);
	has_spill = (top > base);
	if (!has_spill) {
		if (!do_alloc || fn->nalloc <= 1 || base <= 32)
			return 0;
		range = 0;
	} else {
		range = top - base;
		if (range > MaxSlotRange)
			return 0;
	}

	if (do_alloc) {
		if (base > MaxSlotRange) {
			do_alloc = 0;
		} else {
			alloc_owner = emalloc((size_t)base * sizeof *alloc_owner);
			alloc_refs = emalloc((size_t)fn->nalloc * sizeof *alloc_refs);
			alloc_freq = emalloc((size_t)fn->nalloc * sizeof *alloc_freq);
			for (off = 0; off < base; off++)
				alloc_owner[off] = -1;
			memset(alloc_refs, 0, (size_t)fn->nalloc * sizeof *alloc_refs);
			memset(alloc_freq, 0, (size_t)fn->nalloc * sizeof *alloc_freq);
			for (ai = 0; ai < fn->nalloc; ai++) {
				AllocSlot *a = &fn->allocs[ai];
				if (a->sz <= 0
				|| (a->align != 1 && a->align != 2 && a->align != 4)
				|| (a->sz % a->align) != 0
				|| a->slot < 0 || a->slot > base - a->sz) {
					do_alloc = 0;
					break;
				}
				for (off = a->slot; off < a->slot + a->sz; off++) {
					if (alloc_owner[off] != -1) {
						do_alloc = 0;
						break;
					}
				}
				if (!do_alloc)
					break;
				alloc_owner[a->slot] = ai;
				for (off = a->slot + 1; off < a->slot + a->sz; off++)
					alloc_owner[off] = -2;
			}
		}
	}
	if (!has_spill && !do_alloc)
		goto bail;

	if (has_spill) {
		slot_units = emalloc((size_t)range * sizeof *slot_units);
		slot_refs = emalloc((size_t)range * sizeof *slot_refs);
		slot_freq = emalloc((size_t)range * sizeof *slot_freq);
		memset(slot_units, 0, (size_t)range * sizeof *slot_units);
		memset(slot_refs, 0, (size_t)range * sizeof *slot_refs);
		memset(slot_freq, 0, (size_t)range * sizeof *slot_freq);
	}

	/* 1. Pre-scan all instructions and verify safety invariants. */
	for (bi = 0; bi < nblk; bi++) {
		uint32_t bw;
		b = fn->rpo[bi];
		assert(b->id == bi);
		bw = b->loop > 0 ? (uint32_t)b->loop : 1U;
		for (k = 0; k < b->nins; k++) {
			i = &b->ins[k];
			if (i->op == Onop || i->op == Odbgloc)
				continue;

			/* Check RMem operands: reject spill slots; track/validate alloc slots. */
			for (int a = 0; a < 2; a++) {
				if (rtype(i->arg[a]) == RMem) {
					m = &fn->mem[i->arg[a].val];
					if (has_spill && ((rtype(m->base) == RSlot && rsval(m->base) >= base)
					|| (rtype(m->index) == RSlot && rsval(m->index) >= base)))
						goto bail;
					if (do_alloc) {
						if (rtype(m->index) == RSlot && rsval(m->index) >= 0 && rsval(m->index) < base)
							do_alloc = 0;
						else
							cs_touch_alloc(m->base, bw, base, alloc_owner, alloc_refs, alloc_freq, &do_alloc);
					}
				}
			}

			/* Track direct RSlot references into [0, base) across all ops. */
			if (do_alloc) {
				cs_touch_alloc(i->to, bw, base, alloc_owner, alloc_refs, alloc_freq, &do_alloc);
				cs_touch_alloc(i->arg[0], bw, base, alloc_owner, alloc_refs, alloc_freq, &do_alloc);
				cs_touch_alloc(i->arg[1], bw, base, alloc_owner, alloc_refs, alloc_freq, &do_alloc);
			}

			if (!has_spill)
				continue;

			/* Reject address-taking, blit, salloc, or Oswap on spill slots. */
			if (i->op == Oaddr || i->op == Oblit0 || i->op == Oblit1
			|| i->op == Osalloc || i->op == Oswap) {
				if ((rtype(i->to) == RSlot && rsval(i->to) >= base)
				|| (rtype(i->arg[0]) == RSlot && rsval(i->arg[0]) >= base)
				|| (rtype(i->arg[1]) == RSlot && rsval(i->arg[1]) >= base))
					goto bail;
				continue;
			}

			if (isstore(i->op)) {
				int sz = storesz(i);
				int u_sz = (sz == 8) ? 2 : (sz == 4 ? 1 : 0);
				if (rtype(i->to) == RSlot && rsval(i->to) >= base)
					goto bail;
				if (rtype(i->arg[0]) == RSlot && rsval(i->arg[0]) >= base)
					goto bail;
				if (rtype(i->arg[1]) == RSlot && rsval(i->arg[1]) >= base) {
					if (!cs_record_slot(rsval(i->arg[1]), u_sz, bw, base, range, slot_units, slot_freq))
						goto bail;
					slot_refs[rsval(i->arg[1]) - base] = cs_sat_add(slot_refs[rsval(i->arg[1]) - base], 1U);
				}
			} else if (isload(i->op)) {
				int sz = loadsz(i);
				int u_sz = (sz == 8) ? 2 : (sz == 4 ? 1 : 0);
				if (rtype(i->to) == RSlot && rsval(i->to) >= base)
					goto bail;
				if (rtype(i->arg[1]) == RSlot && rsval(i->arg[1]) >= base)
					goto bail;
				if (rtype(i->arg[0]) == RSlot && rsval(i->arg[0]) >= base) {
					if (!cs_record_slot(rsval(i->arg[0]), u_sz, bw, base, range, slot_units, slot_freq))
						goto bail;
					slot_refs[rsval(i->arg[0]) - base] = cs_sat_add(slot_refs[rsval(i->arg[0]) - base], 1U);
				}
			} else if (i->op == Ocopy) {
				int u_sz = KWIDE(i->cls) ? 2 : 1;
				if (rtype(i->to) == RSlot && rsval(i->to) >= base) {
					if (!cs_record_slot(rsval(i->to), u_sz, bw, base, range, slot_units, slot_freq))
						goto bail;
					slot_refs[rsval(i->to) - base] = cs_sat_add(slot_refs[rsval(i->to) - base], 1U);
				}
				if (rtype(i->arg[0]) == RSlot && rsval(i->arg[0]) >= base) {
					if (!cs_record_slot(rsval(i->arg[0]), u_sz, bw, base, range, slot_units, slot_freq))
						goto bail;
					slot_refs[rsval(i->arg[0]) - base] = cs_sat_add(slot_refs[rsval(i->arg[0]) - base], 1U);
				}
				if (rtype(i->arg[1]) == RSlot && rsval(i->arg[1]) >= base)
					goto bail;
			} else {
				if (rtype(i->to) == RSlot && rsval(i->to) >= base)
					goto bail;
				for (int a = 0; a < 2; a++) {
					if (rtype(i->arg[a]) == RSlot && rsval(i->arg[a]) >= base) {
						int ac = argcls(i, a);
						int u_sz;
						if (ac < Kw || ac > Kd)
							goto bail;
						u_sz = KWIDE(ac) ? 2 : 1;
						if (!cs_record_slot(rsval(i->arg[a]), u_sz, bw, base, range, slot_units, slot_freq))
							goto bail;
						slot_refs[rsval(i->arg[a]) - base] = cs_sat_add(slot_refs[rsval(i->arg[a]) - base], 1U);
					}
				}
			}
		}
	}

	/* Check jmp.arg references. */
	for (bi = 0; bi < nblk; bi++) {
		uint32_t bw;
		b = fn->rpo[bi];
		bw = b->loop > 0 ? (uint32_t)b->loop : 1U;
		if (do_alloc)
			cs_touch_alloc(b->jmp.arg, bw, base, alloc_owner, alloc_refs, alloc_freq, &do_alloc);
		if (has_spill && rtype(b->jmp.arg) == RSlot && rsval(b->jmp.arg) >= base) {
			off = rsval(b->jmp.arg) - base;
			if (off >= range || slot_units[off] == 0)
				goto bail;
			slot_refs[off] = cs_sat_add(slot_refs[off], 1U);
			slot_freq[off] = cs_sat_add(slot_freq[off], bw);
		}
	}

	/* Defensive check over fn->mem[] before any alloc rewrite. */
	if (do_alloc) {
		for (mi = 0; mi < fn->nmem; mi++) {
			m = &fn->mem[mi];
			if (rtype(m->index) == RSlot && rsval(m->index) >= 0 && rsval(m->index) < base) {
				do_alloc = 0;
				break;
			}
			if (rtype(m->base) == RSlot && rsval(m->base) >= 0 && rsval(m->base) < base) {
				if (alloc_owner[rsval(m->base)] < 0) {
					do_alloc = 0;
					break;
				}
			}
		}
	}

	nsp = 0;
	ncolors = 0;
	if (has_spill) {
		/* Verify disjoint intervals and assign compact slot IDs 0..nsp-1. */
		s2id = emalloc((size_t)range * sizeof *s2id);
		for (off = 0; off < range; off++) {
			s2id[off] = -1;
			if (slot_units[off] == 0)
				continue;
			if (slot_units[off] == 2) {
				if (off + 1 >= range || slot_units[off + 1] != 0)
					goto bail;
			}
			s2id[off] = nsp++;
		}
		if (nsp > MaxSpillSlots)
			goto bail;
		if (nsp == 0 && (!do_alloc || fn->nalloc <= 1 || base <= 32))
			goto bail;
	} else if (!do_alloc) {
		goto bail;
	}

	if (nsp > 0) {
		orig_s = emalloc((size_t)nsp * sizeof *orig_s);
		units = emalloc((size_t)nsp * sizeof *units);
		refs = emalloc((size_t)nsp * sizeof *refs);
		freq = emalloc((size_t)nsp * sizeof *freq);
		for (off = 0; off < range; off++) {
			id = s2id[off];
			if (id >= 0) {
				orig_s[id] = base + off;
				units[id] = slot_units[off];
				refs[id] = slot_refs[off];
				freq[id] = slot_freq[off];
			}
		}

		/* 2. Exact backward liveness dataflow over nsp slots. */
		nwords = (nsp + 63) / 64;
		use_bs = emalloc((size_t)nblk * (size_t)nwords * sizeof *use_bs);
		def_bs = emalloc((size_t)nblk * (size_t)nwords * sizeof *def_bs);
		in_bs = emalloc((size_t)nblk * (size_t)nwords * sizeof *in_bs);
		out_bs = emalloc((size_t)nblk * (size_t)nwords * sizeof *out_bs);
		memset(use_bs, 0, (size_t)nblk * (size_t)nwords * sizeof *use_bs);
		memset(def_bs, 0, (size_t)nblk * (size_t)nwords * sizeof *def_bs);
		memset(in_bs, 0, (size_t)nblk * (size_t)nwords * sizeof *in_bs);
		memset(out_bs, 0, (size_t)nblk * (size_t)nwords * sizeof *out_bs);

		for (bi = 0; bi < nblk; bi++) {
			uint64_t *ub = use_bs + (size_t)bi * (size_t)nwords;
			uint64_t *db = def_bs + (size_t)bi * (size_t)nwords;
			b = fn->rpo[bi];
			for (k = 0; k < b->nins; k++) {
				int d = -1;
				i = &b->ins[k];
				if (i->op == Onop || i->op == Odbgloc)
					continue;
				/* Reads first (arg[0], and arg[1] when not a store). */
				if (rtype(i->arg[0]) == RSlot && rsval(i->arg[0]) >= base) {
					u = s2id[rsval(i->arg[0]) - base];
					if (!(db[u / 64] & (1ULL << (u % 64))))
						ub[u / 64] |= 1ULL << (u % 64);
				}
				if (!isstore(i->op) && rtype(i->arg[1]) == RSlot && rsval(i->arg[1]) >= base) {
					u = s2id[rsval(i->arg[1]) - base];
					if (!(db[u / 64] & (1ULL << (u % 64))))
						ub[u / 64] |= 1ULL << (u % 64);
				}
				/* Pure write (Kill): only full-width writes kill the slot. */
				if (isstore(i->op) && rtype(i->arg[1]) == RSlot && rsval(i->arg[1]) >= base
				&& !req(i->arg[0], i->arg[1])) {
					int cand = s2id[rsval(i->arg[1]) - base];
					if (storesz(i) == (int)units[cand] * 4)
						d = cand;
				} else if (i->op == Ocopy && rtype(i->to) == RSlot && rsval(i->to) >= base
				&& !req(i->arg[0], i->to)) {
					int cand = s2id[rsval(i->to) - base];
					if ((KWIDE(i->cls) ? 2 : 1) == (int)units[cand])
						d = cand;
				}
				if (d >= 0)
					db[d / 64] |= 1ULL << (d % 64);
			}
			if (rtype(b->jmp.arg) == RSlot && rsval(b->jmp.arg) >= base) {
				u = s2id[rsval(b->jmp.arg) - base];
				if (!(db[u / 64] & (1ULL << (u % 64))))
					ub[u / 64] |= 1ULL << (u % 64);
			}
		}

		do {
			changed = 0;
			for (bi = nblk; bi > 0; ) {
				uint64_t *ob, *ib, *ub, *db;
				bi--;
				b = fn->rpo[bi];
				ob = out_bs + (size_t)bi * (size_t)nwords;
				ib = in_bs + (size_t)bi * (size_t)nwords;
				ub = use_bs + (size_t)bi * (size_t)nwords;
				db = def_bs + (size_t)bi * (size_t)nwords;

				memset(ob, 0, (size_t)nwords * sizeof *ob);
				if (b->s1) {
					const uint64_t *si = in_bs + (size_t)b->s1->id * (size_t)nwords;
					for (w = 0; w < nwords; w++)
						ob[w] |= si[w];
				}
				if (b->s2) {
					const uint64_t *si = in_bs + (size_t)b->s2->id * (size_t)nwords;
					for (w = 0; w < nwords; w++)
						ob[w] |= si[w];
				}
				if (b->jmp.type == Jjtbl) {
					uint32_t jk;
					for (jk = 0; jk < b->njtbl; jk++) {
						const uint64_t *si = in_bs + (size_t)b->jtbl[jk]->id * (size_t)nwords;
						for (w = 0; w < nwords; w++)
							ob[w] |= si[w];
					}
				}
				for (w = 0; w < nwords; w++) {
					uint64_t ni = ub[w] | (ob[w] & ~db[w]);
					if (ni != ib[w]) {
						ib[w] = ni;
						changed = 1;
					}
				}
			}
		} while (changed);

		/* 3. Build conflict graph via backward scan per block. */
		live = emalloc((size_t)nwords * sizeof *live);
		adj = emalloc((size_t)nsp * (size_t)nwords * sizeof *adj);
		memset(adj, 0, (size_t)nsp * (size_t)nwords * sizeof *adj);

		for (bi = 0; bi < nblk; bi++) {
			b = fn->rpo[bi];
			memcpy(live, out_bs + (size_t)bi * (size_t)nwords, (size_t)nwords * sizeof *live);

			if (rtype(b->jmp.arg) == RSlot && rsval(b->jmp.arg) >= base) {
				u = s2id[rsval(b->jmp.arg) - base];
				cs_add_conflict(adj, nwords, u, live);
				live[u / 64] |= 1ULL << (u % 64);
			}

			for (k = b->nins; k > 0; ) {
				int d = -1;
				k--;
				i = &b->ins[k];
				if (i->op == Onop || i->op == Odbgloc)
					continue;

				/* Write conflicts with live-out (protects dead stores); only full-width
				 * pure writes kill the slot. */
				if (isstore(i->op) && rtype(i->arg[1]) == RSlot && rsval(i->arg[1]) >= base
				&& !req(i->arg[0], i->arg[1])) {
					d = s2id[rsval(i->arg[1]) - base];
					cs_add_conflict(adj, nwords, d, live);
					if (storesz(i) == (int)units[d] * 4)
						live[d / 64] &= ~(1ULL << (d % 64));
				} else if (i->op == Ocopy && rtype(i->to) == RSlot && rsval(i->to) >= base
				&& !req(i->arg[0], i->to)) {
					d = s2id[rsval(i->to) - base];
					cs_add_conflict(adj, nwords, d, live);
					if ((KWIDE(i->cls) ? 2 : 1) == (int)units[d])
						live[d / 64] &= ~(1ULL << (d % 64));
				}

				/* Reads conflict with live and become live. */
				if (rtype(i->arg[0]) == RSlot && rsval(i->arg[0]) >= base) {
					u = s2id[rsval(i->arg[0]) - base];
					cs_add_conflict(adj, nwords, u, live);
					live[u / 64] |= 1ULL << (u % 64);
				}
				if (!isstore(i->op) && rtype(i->arg[1]) == RSlot && rsval(i->arg[1]) >= base) {
					u = s2id[rsval(i->arg[1]) - base];
					cs_add_conflict(adj, nwords, u, live);
					live[u / 64] |= 1ULL << (u % 64);
				}
			}
		}

		/* Defensive: any slots live at function entry mutually conflict. */
		{
			const uint64_t *ein = in_bs + (size_t)fn->start->id * (size_t)nwords;
			for (w = 0; w < nwords; w++) {
				uint64_t bits_w = ein[w];
				while (bits_w) {
					int bit = bs_firstbit(bits_w);
					u = w * 64 + bit;
					cs_add_conflict(adj, nwords, u, ein);
					bits_w &= bits_w - 1;
				}
			}
		}

		/* Symmetrize adjacency matrix and clear self-loops. */
		for (u = 0; u < nsp; u++) {
			uint64_t *row = adj + (size_t)u * (size_t)nwords;
			row[u / 64] &= ~(1ULL << (u % 64));
			for (w = 0; w < nwords; w++) {
				uint64_t bits_w = row[w];
				while (bits_w) {
					int bit = bs_firstbit(bits_w);
					v = w * 64 + bit;
					adj[(size_t)v * (size_t)nwords + (size_t)(u / 64)] |= 1ULL << (u % 64);
					bits_w &= bits_w - 1;
				}
			}
		}

		/* 4. Greedy coloring sorted by static frequency descending. */
		order = emalloc((size_t)nsp * sizeof *order);
		for (id = 0; id < nsp; id++)
			order[id] = id;
		cs_sort_freq = freq;
		cs_sort_units = units;
		cs_sort_tie = orig_s;
		if (nsp > 1)
			qsort(order, (size_t)nsp, sizeof order[0], cs_cmp_desc);

		slot_color = emalloc((size_t)nsp * sizeof *slot_color);
		color_cap = nsp < 32 ? nsp : 32;
		color_units = emalloc((size_t)color_cap * sizeof *color_units);
		color_refs = emalloc((size_t)color_cap * sizeof *color_refs);
		color_freq = emalloc((size_t)color_cap * sizeof *color_freq);
		color_conflict = emalloc((size_t)color_cap * (size_t)nwords * sizeof *color_conflict);

		for (int idx = 0; idx < nsp; idx++) {
			int chosen = -1;
			uint64_t id_bit;
			int id_word;

			id = order[idx];
			id_word = id / 64;
			id_bit = 1ULL << (id % 64);

			for (c = 0; c < ncolors; c++) {
				if (color_units[c] != units[id])
					continue;
				if ((color_conflict[(size_t)c * (size_t)nwords + (size_t)id_word] & id_bit) == 0) {
					chosen = c;
					break;
				}
			}
			if (chosen < 0) {
				if (ncolors == color_cap) {
					int ncap = color_cap * 2;
					uint8_t *nu = emalloc((size_t)ncap * sizeof *nu);
					uint32_t *nr = emalloc((size_t)ncap * sizeof *nr);
					uint32_t *nf = emalloc((size_t)ncap * sizeof *nf);
					uint64_t *nc = emalloc((size_t)ncap * (size_t)nwords * sizeof *nc);
					memcpy(nu, color_units, (size_t)color_cap * sizeof *nu);
					memcpy(nr, color_refs, (size_t)color_cap * sizeof *nr);
					memcpy(nf, color_freq, (size_t)color_cap * sizeof *nf);
					memcpy(nc, color_conflict, (size_t)color_cap * (size_t)nwords * sizeof *nc);
					free(color_units);
					free(color_refs);
					free(color_freq);
					free(color_conflict);
					color_units = nu;
					color_refs = nr;
					color_freq = nf;
					color_conflict = nc;
					color_cap = ncap;
				}
				chosen = ncolors++;
				color_units[chosen] = units[id];
				color_refs[chosen] = 0;
				color_freq[chosen] = 0;
				memset(color_conflict + (size_t)chosen * (size_t)nwords, 0,
					(size_t)nwords * sizeof *color_conflict);
			}
			slot_color[id] = chosen;
			color_refs[chosen] = cs_sat_add(color_refs[chosen], refs[id]);
			color_freq[chosen] = cs_sat_add(color_freq[chosen], freq[id]);
			{
				uint64_t *cc = color_conflict + (size_t)chosen * (size_t)nwords;
				const uint64_t *ar = adj + (size_t)id * (size_t)nwords;
				for (w = 0; w < nwords; w++)
					cc[w] |= ar[w];
			}
		}
	}

	/* 5. Pack slots by density/frequency descending into short-disp window. */
	if (do_alloc) {
		int nitems = fn->nalloc + ncolors;
		int total_units, idx;

		items = emalloc((size_t)nitems * sizeof *items);
		item_off = emalloc((size_t)nitems * sizeof *item_off);
		for (ai = 0; ai < fn->nalloc; ai++) {
			items[ai].kind = 0;
			items[ai].idx = ai;
			items[ai].sz = fn->allocs[ai].sz;
			items[ai].align = fn->allocs[ai].align;
			items[ai].refs = alloc_refs[ai];
			items[ai].weight = alloc_freq[ai];
			items[ai].tie = fn->allocs[ai].slot;
		}
		for (c = 0; c < ncolors; c++) {
			int pos = fn->nalloc + c;
			items[pos].kind = 1;
			items[pos].idx = c;
			items[pos].sz = (int)color_units[c];
			items[pos].align = (int)color_units[c];
			items[pos].refs = color_refs[c];
			items[pos].weight = color_freq[c];
			items[pos].tie = base + c;
		}
		if (nitems > 1)
			qsort(items, (size_t)nitems, sizeof items[0], cs_pack_cmp);

		total_units = cs_pack_unified(items, nitems, item_off);
		new_fn_slot = (total_units + 3) & ~3;
		if (new_fn_slot >= (1 << 28))
			goto bail;

		high_to_low = (!T.windows && (!fn->leaf || fn->dynalloc));
		new_alloc_s = emalloc((size_t)fn->nalloc * sizeof *new_alloc_s);
		if (ncolors > 0)
			color_off = emalloc((size_t)ncolors * sizeof *color_off);
		for (idx = 0; idx < nitems; idx++) {
			int sn = high_to_low
				? (new_fn_slot - item_off[idx] - items[idx].sz)
				: item_off[idx];
			assert(sn >= 0 && sn + items[idx].sz <= new_fn_slot);
			assert((sn % items[idx].align) == 0);
			if (items[idx].kind == 0)
				new_alloc_s[items[idx].idx] = sn;
			else
				color_off[items[idx].idx] = sn;
		}
		if (nsp > 0) {
			new_s = emalloc((size_t)nsp * sizeof *new_s);
			for (id = 0; id < nsp; id++)
				new_s[id] = color_off[slot_color[id]];
		}

		/* Rewrite all alloc and spill RSlot operands in instructions and jmp.arg. */
		for (bi = 0; bi < nblk; bi++) {
			b = fn->rpo[bi];
			for (k = 0; k < b->nins; k++) {
				i = &b->ins[k];
				if (i->op == Onop || i->op == Odbgloc)
					continue;
				if (rtype(i->to) == RSlot) {
					int s = rsval(i->to);
					if (s >= base)
						i->to = SLOT(new_s[s2id[s - base]]);
					else if (s >= 0)
						i->to = SLOT(new_alloc_s[alloc_owner[s]]);
				}
				for (int a = 0; a < 2; a++) {
					if (rtype(i->arg[a]) == RSlot) {
						int s = rsval(i->arg[a]);
						if (s >= base)
							i->arg[a] = SLOT(new_s[s2id[s - base]]);
						else if (s >= 0)
							i->arg[a] = SLOT(new_alloc_s[alloc_owner[s]]);
					}
				}
			}
			if (rtype(b->jmp.arg) == RSlot) {
				int s = rsval(b->jmp.arg);
				if (s >= base)
					b->jmp.arg = SLOT(new_s[s2id[s - base]]);
				else if (s >= 0)
					b->jmp.arg = SLOT(new_alloc_s[alloc_owner[s]]);
			}
		}
		/* Rewrite each fn->mem[] entry exactly once (never per instruction). */
		for (mi = 0; mi < fn->nmem; mi++) {
			m = &fn->mem[mi];
			if (rtype(m->base) == RSlot) {
				int s = rsval(m->base);
				if (s >= 0 && s < base)
					m->base = SLOT(new_alloc_s[alloc_owner[s]]);
			}
		}
		for (ai = 0; ai < fn->nalloc; ai++)
			fn->allocs[ai].slot = new_alloc_s[ai];
		fn->slot = new_fn_slot;
		unified_reordered = 1;
		goto bail;
	}

	corder = emalloc((size_t)ncolors * sizeof *corder);
	color_off = emalloc((size_t)ncolors * sizeof *color_off);
	for (c = 0; c < ncolors; c++)
		corder[c] = c;
	cs_sort_freq = color_freq;
	cs_sort_units = color_units;
	cs_sort_tie = NULL;
	if (ncolors > 1)
		qsort(corder, (size_t)ncolors, sizeof corder[0], cs_cmp_desc);

	s4 = 0;
	s8 = 0;
	for (int ci = 0; ci < ncolors; ci++) {
		c = corder[ci];
		if (color_units[c] == 2) {
			color_off[c] = s8;
			if (s4 == s8)
				s4 += 2;
			s8 += 2;
		} else {
			color_off[c] = s4;
			if (s4 == s8) {
				s8 += 2;
				s4 += 1;
			} else {
				s4 = s8;
			}
		}
	}

	base_aligned = (base + 1) & ~1;
	total_spill = (s8 + 3) & ~3;
	new_fn_slot = base_aligned + total_spill;
	if (new_fn_slot >= (1 << 28))
		goto bail;

	/* Architecture-sensitive direction:
	 * - rv64 always uses -4*(fn->slot - s) (high-to-low).
	 * - amd64 SysV/Apple uses -4*(fn->slot - s) when fp == RBP
	 *   (!fn->leaf || fn->vararg || fn->dynalloc), and 4*s when fp == RSP.
	 * - amd64_win and arm64* always grow upward from 0 (low-to-high). */
	high_to_low = 0;
	if (strncmp(T.name, "rv64", 4) == 0) {
		high_to_low = 1;
	} else if (!T.windows && strncmp(T.name, "amd64", 5) == 0) {
		if (!fn->leaf || fn->vararg || fn->dynalloc)
			high_to_low = 1;
	}

	new_s = emalloc((size_t)nsp * sizeof *new_s);
	for (id = 0; id < nsp; id++) {
		int sn;
		c = slot_color[id];
		if (high_to_low)
			sn = new_fn_slot - color_off[c] - (int)color_units[c];
		else
			sn = base_aligned + color_off[c];
		assert(sn >= fn->firstspill);
		assert(sn + (int)color_units[c] <= new_fn_slot);
		if (color_units[c] == 2)
			assert((sn & 1) == 0);
		new_s[id] = sn;
	}

	/* Rewrite all spill-slot references and update fn->slot. */
	for (bi = 0; bi < nblk; bi++) {
		b = fn->rpo[bi];
		for (k = 0; k < b->nins; k++) {
			i = &b->ins[k];
			if (i->op == Onop || i->op == Odbgloc)
				continue;
			if (rtype(i->to) == RSlot && rsval(i->to) >= base)
				i->to = SLOT(new_s[s2id[rsval(i->to) - base]]);
			if (rtype(i->arg[0]) == RSlot && rsval(i->arg[0]) >= base)
				i->arg[0] = SLOT(new_s[s2id[rsval(i->arg[0]) - base]]);
			if (rtype(i->arg[1]) == RSlot && rsval(i->arg[1]) >= base)
				i->arg[1] = SLOT(new_s[s2id[rsval(i->arg[1]) - base]]);
		}
		if (rtype(b->jmp.arg) == RSlot && rsval(b->jmp.arg) >= base)
			b->jmp.arg = SLOT(new_s[s2id[rsval(b->jmp.arg) - base]]);
	}
	fn->slot = new_fn_slot;

bail:
	free(item_off);
	free(items);
	free(new_alloc_s);
	free(alloc_freq);
	free(alloc_refs);
	free(alloc_owner);
	free(new_s);
	free(color_off);
	free(corder);
	free(color_conflict);
	free(color_freq);
	free(color_refs);
	free(color_units);
	free(slot_color);
	free(order);
	free(adj);
	free(live);
	free(out_bs);
	free(in_bs);
	free(def_bs);
	free(use_bs);
	free(freq);
	free(refs);
	free(units);
	free(orig_s);
	free(s2id);
	free(slot_freq);
	free(slot_refs);
	free(slot_units);
	return unified_reordered;
}

/* =========================================================================
 * Target-independent post-rega spill-slot pion_rc_dec batching.
 *
 * After color_spill_slots(), every 8-byte compiler-private spill slot s
 * satisfies (s & 1) == 0 and on all 7 targets maps monotonically to
 * base_const + 4 * s. Consecutive loads of distinct private spill slots
 * immediately passed to $pion_rc_dec can therefore be replaced by a single
 * call to $pion_rc_dec_mask(addr(SLOT(s_base)), bitmask), with +0 B in
 * libpionrt.
 * ========================================================================= */

typedef struct BsrSlotPair BsrSlotPair;
struct BsrSlotPair {
	int s;
	Ins i0;
	Ins i1;
};

static int
bsr_is_priv_slot(const Fn *fn, int s, int unified_reordered)
{
	int ai;

	if (s < 0 || s + 2 > fn->slot || (s & 1) != 0)
		return 0;
	if (!unified_reordered)
		return s >= fn->firstspill;
	for (ai = 0; ai < fn->nalloc; ai++) {
		int a0 = fn->allocs[ai].slot;
		int a1 = a0 + fn->allocs[ai].sz;
		if (s < a1 && s + 2 > a0)
			return 0;
	}
	return 1;
}

static int
bsr_match_pair(const Fn *fn, const Blk *b, uint pos, int arg0, uint32_t rc_dec_id,
	int unified_reordered, uint *next_pos, int *slot_out, uint *call_idx)
{
	const Ins *i0 = &b->ins[pos];
	const Ins *i1;
	const Con *c;
	uint j;
	int s;

	if ((i0->op != Oload && i0->op != Ocopy) || i0->cls != Kl
	|| !req(i0->to, TMP(arg0)) || rtype(i0->arg[0]) != RSlot)
		return 0;
	s = rsval(i0->arg[0]);
	if (!bsr_is_priv_slot(fn, s, unified_reordered))
		return 0;

	/* Only skip Onop between load/copy and call; break on Odbgloc. */
	j = pos + 1;
	while (j < b->nins && b->ins[j].op == Onop)
		j++;
	if (j >= b->nins)
		return 0;
	i1 = &b->ins[j];
	if (i1->op != Ocall || !req(i1->to, R)
	|| rtype(i1->arg[0]) != RCon || rtype(i1->arg[1]) != RCall)
		return 0;
	if ((T.argregs(i1->arg[1], 0) & ~BIT(arg0)) != 0)
		return 0;
	c = &fn->con[i1->arg[0].val];
	if (c->type != CAddr || (c->sym.type & ~SExt) != SGlo
	|| c->bits.i != 0 || c->sym.id != rc_dec_id)
		return 0;

	*next_pos = j + 1;
	*slot_out = s;
	*call_idx = j;
	return 1;
}

static void
batch_slot_rc_dec(Fn *fn, int unified_reordered)
{
	int arg0, arg1, is_arm64 = 0;
	Ref call2;
	uint32_t rc_dec_id;
	uint bi;
	int mask_con_ready = 0;
	uint32_t mask_con_sym_type = 0;
	Ref mask_fn_con = R;

	if (pion_is_startup_sym(fn->name))
		return;
	if ((fn->slot & 1) != 0)
		return;
	if (unified_reordered ? (fn->slot <= 0) : (fn->slot <= fn->firstspill))
		return;

	if (strncmp(T.name, "amd64", 5) == 0) {
		arg0 = T.rsave[0];
		arg1 = T.rsave[1];
		call2 = T.windows ? CALL(3 << 4) : CALL(2 << 4);
	} else if (strncmp(T.name, "arm64", 5) == 0) {
		arg0 = T.gpr0;
		arg1 = T.gpr0 + 1;
		call2 = CALL(2 << 5);
		is_arm64 = 1;
	} else if (strcmp(T.name, "rv64") == 0) {
		bits m1 = T.argregs(CALL(1 << 4), 0);
		bits m2 = T.argregs(CALL(2 << 4), 0);
		assert(m1 && (m2 & ~m1));
		arg0 = bs_firstbit(m1);
		arg1 = bs_firstbit(m2 & ~m1);
		call2 = CALL(2 << 4);
	} else {
		return;
	}
	assert(T.argregs(call2, 0) == (BIT(arg0) | BIT(arg1)));

	rc_dec_id = intern("pion_rc_dec");

	for (bi = 0; bi < fn->nblk; bi++) {
		Blk *b = fn->rpo[bi];
		uint r = 0, w = 0;
		BsrSlotPair stk_slots[64];
		BsrSlotPair *slots = stk_slots;
		int slot_cap = 64;

		if (b->nins < 6)
			continue;

		while (r < b->nins) {
			uint next_pos, call_idx;
			int s_val;

			if (!bsr_match_pair(fn, b, r, arg0, rc_dec_id, unified_reordered,
					&next_pos, &s_val, &call_idx)) {
				b->ins[w++] = b->ins[r++];
				continue;
			}

			uint run_start = r;
			uint run_end = next_pos;
			uint32_t run_sym_type = fn->con[b->ins[call_idx].arg[0].val].sym.type;
			int run_call_cls = b->ins[call_idx].cls;
			int nslots = 1;
			slots[0].s = s_val;
			slots[0].i0 = b->ins[r];
			slots[0].i1 = b->ins[call_idx];

			for (;;) {
				uint p = run_end;
				int dup = 0;
				/* Skip Onop between pairs, but break on Odbgloc. */
				while (p < b->nins && b->ins[p].op == Onop)
					p++;
				if (p >= b->nins)
					break;
				if (!bsr_match_pair(fn, b, p, arg0, rc_dec_id, unified_reordered,
						&next_pos, &s_val, &call_idx))
					break;
				if (fn->con[b->ins[call_idx].arg[0].val].sym.type != run_sym_type)
					break;
				for (int si = 0; si < nslots; si++) {
					if (slots[si].s == s_val) {
						dup = 1;
						break;
					}
				}
				if (dup)
					break;
				if (nslots == slot_cap) {
					int ncap = slot_cap * 2;
					BsrSlotPair *ns = emalloc((size_t)ncap * sizeof *ns);
					memcpy(ns, slots, (size_t)nslots * sizeof *ns);
					if (slots != stk_slots)
						free(slots);
					slots = ns;
					slot_cap = ncap;
				}
				slots[nslots].s = s_val;
				slots[nslots].i0 = b->ins[p];
				slots[nslots].i1 = b->ins[call_idx];
				nslots++;
				run_end = next_pos;
			}

			if (nslots < 3) {
				for (uint k = run_start; k < run_end; k++)
					b->ins[w++] = b->ins[k];
				r = run_end;
				continue;
			}

			/* Insertion sort slots ascending by slot index. */
			for (int i = 1; i < nslots; i++) {
				BsrSlotPair key = slots[i];
				int j = i - 1;
				while (j >= 0 && slots[j].s > key.s) {
					slots[j + 1] = slots[j];
					j--;
				}
				slots[j + 1] = key;
			}

			/* Check if at least one 64-slot window qualifies for batching. */
			int any_batch = 0;
			for (int g0 = 0; g0 < nslots; ) {
				int s_base = slots[g0].s;
				int g1 = g0 + 1;
				uint64_t mask = 1ULL;
				while (g1 < nslots && slots[g1].s - s_base < 128) {
					mask |= 1ULL << ((slots[g1].s - s_base) / 2);
					g1++;
				}
				int cnt = g1 - g0;
				int min_cnt = is_arm64 ? (mask <= 0xffffffffULL ? 3 : 4) : 3;
				if (cnt >= min_cnt) {
					any_batch = 1;
					break;
				}
				g0 = g1;
			}

			if (!any_batch) {
				for (uint k = run_start; k < run_end; k++)
					b->ins[w++] = b->ins[k];
				r = run_end;
				continue;
			}

			if (!mask_con_ready || mask_con_sym_type != run_sym_type) {
				Con cm;
				memset(&cm, 0, sizeof cm);
				cm.type = CAddr;
				cm.sym.type = run_sym_type;
				cm.sym.id = intern("pion_rc_dec_mask");
				cm.bits.i = 0;
				mask_fn_con = newcon(&cm, fn);
				mask_con_sym_type = run_sym_type;
				mask_con_ready = 1;
			}
			fn->reg |= BIT(arg1);

			for (int g0 = 0; g0 < nslots; ) {
				int s_base = slots[g0].s;
				int g1 = g0 + 1;
				uint64_t mask = 1ULL;
				while (g1 < nslots && slots[g1].s - s_base < 128) {
					mask |= 1ULL << ((slots[g1].s - s_base) / 2);
					g1++;
				}
				int cnt = g1 - g0;
				int min_cnt = is_arm64 ? (mask <= 0xffffffffULL ? 3 : 4) : 3;
				if (cnt >= min_cnt) {
					b->ins[w++] = (Ins){.op = Oaddr, .cls = Kl, .to = TMP(arg0), .arg = {SLOT(s_base), R}};
					b->ins[w++] = (Ins){.op = Ocopy, .cls = Kl, .to = TMP(arg1), .arg = {getcon((int64_t)mask, fn), R}};
					b->ins[w++] = (Ins){.op = Ocall, .cls = run_call_cls, .to = R, .arg = {mask_fn_con, call2}};
				} else {
					for (int j = g0; j < g1; j++) {
						b->ins[w++] = slots[j].i0;
						b->ins[w++] = slots[j].i1;
					}
				}
				g0 = g1;
			}

			r = run_end;
		}

		b->nins = w;
		if (slots != stk_slots)
			free(slots);
	}
}

/* =========================================================================
 * Post-rega forward-CFG live constant/symbol register reuse.
 * ========================================================================= */

extern int arm64_logimm(uint64_t, int);

typedef struct CrVal CrVal;
struct CrVal {
	Sym sym;
	int64_t bits;
	uchar valid;
	uchar cls;   /* Kw or Kl */
	uchar type;  /* CBits or CAddr */
};

static int
cr_arm64_single_imm(int64_t n, int wide)
{
	uint64_t u = wide ? (uint64_t)n : (uint64_t)(uint32_t)n;
	uint64_t inv = wide ? ~u : ((~u) & 0xffffffffULL);
	int nchunks = wide ? 4 : 2;

	for (int s = 0; s < nchunks; s++) {
		uint64_t mask = 0xffffULL << (s * 16);
		if ((u & ~mask) == 0 || (inv & ~mask) == 0)
			return 1;
	}
	return arm64_logimm(u, wide ? Kl : Kw);
}

enum { CrGprMax = 32 };

static void
cr_clear_mask(CrVal *rv, int gpr0, bits m)
{
	while (m) {
		int r = bs_firstbit(m);
		m &= m - 1;
		rv[r - gpr0].valid = 0;
	}
}

static int
cr_ref_is_tls(const Fn *fn, Ref r)
{
	if (rtype(r) == RCon) {
		const Con *c = &fn->con[r.val];
		return c->type == CAddr && (c->sym.type & SThr) != 0;
	}
	if (rtype(r) == RMem) {
		const Con *c = &fn->mem[r.val].offset;
		return c->type == CAddr && (c->sym.type & SThr) != 0;
	}
	return 0;
}

static int
cr_find_reg(const CrVal *rv, int gpr0, bits gpr_mask, int exclude_reg,
	int type, Sym sym, int64_t bits_val, int match_sz)
{
	bits m = gpr_mask;

	while (m) {
		int r = bs_firstbit(m);
		const CrVal *v = &rv[r - gpr0];
		m &= m - 1;
		if (r == exclude_reg || !v->valid || v->type != type)
			continue;
		if (type == CAddr) {
			if (v->cls == Kl && symeq(v->sym, sym) && v->bits == bits_val)
				return r;
		} else {
			if (match_sz == 8) {
				if (v->cls == Kl && v->bits == bits_val)
					return r;
			} else if (match_sz == 4) {
				if ((uint32_t)v->bits == (uint32_t)bits_val)
					return r;
			} else if (match_sz == 2) {
				if ((uint16_t)v->bits == (uint16_t)bits_val)
					return r;
			} else if (match_sz == 1) {
				if ((uint8_t)v->bits == (uint8_t)bits_val)
					return r;
			}
		}
	}
	return -1;
}

static int
pr_is_barrier(const Fn *fn, const Ins *i, int is_amd64)
{
	switch (i->op) {
	case Ocall:
	case Oswap:
	case Oblit0:
	case Oblit1:
	case Osalloc:
		return 1;
	case Osign:
	case Oxmul:
	case Oximul:
	case Oxdiv:
	case Oxidiv:
	case Odiv:
	case Orem:
	case Oudiv:
	case Ourem:
		return is_amd64;
	default:
		break;
	}
	if (cr_ref_is_tls(fn, i->arg[0]) || cr_ref_is_tls(fn, i->arg[1]))
		return 1;
	return 0;
}

static bits
pr_ins_reads(const Fn *fn, const Ins *i, int is_amd64, bits all_regs)
{
	bits m = 0;

	for (int n = 0; n < 2; n++) {
		Ref a = i->arg[n];
		if (isreg(a))
			m |= BIT(a.val);
		else if (rtype(a) == RMem) {
			const Mem *mem = &fn->mem[a.val];
			if (isreg(mem->base))
				m |= BIT(mem->base.val);
			if (isreg(mem->index))
				m |= BIT(mem->index.val);
		}
	}
	if (i->op == Ocall) {
		m |= (rtype(i->arg[1]) == RCall)
			? T.argregs(i->arg[1], 0)
			: all_regs;
		return m;
	}
	if (i->op == Oswap)
		return m;
	if (i->op == Oblit0 || i->op == Oblit1)
		return all_regs;
	if (is_amd64) {
		if (INRANGE(i->op, Oxsel, Oxsel1)) {
			if (isreg(i->to))
				m |= BIT(i->to.val);
			return m;
		}
		if ((i->op == Oshl || i->op == Oshr || i->op == Osar || i->op == Oror)
		&& rtype(i->arg[1]) != RCon)
			return all_regs;
		switch (i->op) {
		case Osign:
		case Oxmul:
		case Oximul:
		case Oxdiv:
		case Oxidiv:
		case Odiv:
		case Orem:
		case Oudiv:
		case Ourem:
		case Oreqz:
		case Ornez:
			return all_regs;
		default:
			break;
		}
	}
	if (i->op == Onop || i->op == Odbgloc || i->op == Ocopy
	|| i->op == Oaddr || i->op == Osalloc
	|| INRANGE(i->op, Oadd, Obswap) || i->op == Osmulh
	|| i->op == Oxcmp || i->op == Oxtest
	|| i->op == Oxbsf || i->op == Oxbsr
	|| i->op == Oacmp || i->op == Oacmn
	|| i->op == Oatst || i->op == Oafcmp
	|| isload(i->op) || isstore(i->op)
	|| INRANGE(i->op, Oextsb, Ocast)
	|| INRANGE(i->op, Oflag, Oflag1)
	|| INRANGE(i->op, Oxsel, Oxsel1))
		return m;
	return all_regs;
}

static bits
pr_ins_must_kill(const Ins *i, int is_amd64)
{
	if (!isreg(i->to))
		return 0;
	if (i->op == Oswap || i->op == Ocall || i->op == Oblit0 || i->op == Oblit1)
		return 0;
	if (is_amd64 && INRANGE(i->op, Oxsel, Oxsel1))
		return 0;
	if (i->op == Ocopy && req(i->to, i->arg[0]))
		return 0;
	return BIT(i->to.val);
}

static bits
pr_ins_may_write(const Fn *fn, const Ins *i, int is_amd64, bits call_clob, bits all_regs)
{
	bits m;

	if (i->op == Onop || i->op == Odbgloc)
		return 0;
	if (i->op == Ocall)
		return (rtype(i->arg[1]) == RCall)
			? (call_clob | T.retregs(i->arg[1], 0))
			: all_regs;
	if (i->op == Oswap) {
		m = 0;
		if (isreg(i->arg[0]))
			m |= BIT(i->arg[0].val);
		if (isreg(i->arg[1]))
			m |= BIT(i->arg[1].val);
		return m;
	}
	if (i->op == Oblit0 || i->op == Oblit1)
		return all_regs;
	if (is_amd64) {
		switch (i->op) {
		case Osign:
		case Oxmul:
		case Oximul:
		case Oxdiv:
		case Oxidiv:
		case Odiv:
		case Orem:
		case Oudiv:
		case Ourem:
			return all_regs;
		default:
			break;
		}
	}
	m = isreg(i->to) ? BIT(i->to.val) : 0;
	if (i->op == Osalloc || cr_ref_is_tls(fn, i->arg[0]) || cr_ref_is_tls(fn, i->arg[1]))
		m |= call_clob;
	return m;
}

static int
pr_bwd_op_ok(const Ins *p, int is_amd64, int is_arm64)
{
	if (is_amd64) {
		if (req(p->arg[0], p->to) || req(p->arg[1], p->to))
			return 0;
		return isload(p->op)
			|| p->op == Oaddr || p->op == Ocopy
			|| INRANGE(p->op, Oextsb, Ocast)
			|| INRANGE(p->op, Oflag, Oflag1);
	}
	if (is_arm64) {
		return isload(p->op)
			|| p->op == Oaddr || p->op == Ocopy
			|| p->op == Oadd || p->op == Osub || p->op == Oneg
			|| p->op == Omul || p->op == Osqrt || p->op == Obswap
			|| p->op == Oand || p->op == Oor || p->op == Oxor
			|| p->op == Oshl || p->op == Oshr || p->op == Osar || p->op == Oror
			|| p->op == Odiv || p->op == Oudiv || p->op == Orem || p->op == Ourem
			|| INRANGE(p->op, Oextsb, Ocast)
			|| INRANGE(p->op, Oflag, Oflag1)
			|| INRANGE(p->op, Oxsel, Oxsel1);
	}
	return 0;
}

static void
post_rega_copy_opt(Fn *fn)
{
	int is_amd64 = strncmp(T.name, "amd64", 5) == 0;
	int is_arm64 = strncmp(T.name, "arm64", 5) == 0;
	bits forbidden, all_regs, call_clob;
	bits stk_has[8];
	int8_t stk_src[8 * 64];
	uint8_t stk_cls[8 * 64];
	bits *cfg_has;
	int8_t *cfg_src;
	uint8_t *cfg_cls;
	bits stk_in[16], stk_out[16], stk_gen[16], stk_kill[16], stk_jmp[16];
	uint8_t stk_nop[16];
	bits *in, *out, *bgen, *bkill, *bjmp;
	uint8_t *blk_nop;
	int converged;

	if ((!is_amd64 && !is_arm64) || fn->nblk == 0)
		return;
	if (T.gpr0 + T.ngpr > 64 || T.fpr0 + T.nfpr > 64)
		return;

	forbidden = T.rglob | T.jtblclob;
	all_regs = 0;
	for (int r = T.gpr0; r < T.gpr0 + T.ngpr; r++)
		all_regs |= BIT(r);
	for (int r = T.fpr0; r < T.fpr0 + T.nfpr; r++)
		all_regs |= BIT(r);
	call_clob = 0;
	for (int ri = 0; T.rsave[ri] >= 0; ri++) {
		if (T.rsave[ri] < 64)
			call_clob |= BIT(T.rsave[ri]);
	}

	blk_nop = (fn->nblk <= 16) ? stk_nop : emalloc((size_t)fn->nblk);
	memset(blk_nop, 0, (size_t)fn->nblk);

	/* Phase 1: Forward-CFG physical-register copy propagation and redundant copy removal. */
	if (fn->nblk <= 8) {
		cfg_has = stk_has;
		cfg_src = stk_src;
		cfg_cls = stk_cls;
	} else {
		cfg_has = emalloc((size_t)fn->nblk * sizeof(*cfg_has));
		cfg_src = emalloc((size_t)fn->nblk * 64 * sizeof(*cfg_src));
		cfg_cls = emalloc((size_t)fn->nblk * 64 * sizeof(*cfg_cls));
	}

	for (uint bi = 0; bi < fn->nblk; bi++) {
		Blk *b = fn->rpo[bi];
		bits has_copy;
		int8_t copy_src[64];
		uint8_t copy_cls[64];
		int all_fwd = (bi > 0 && b->npred > 0);

		for (uint pi = 0; all_fwd && pi < b->npred; pi++) {
			if (b->pred[pi]->id >= bi)
				all_fwd = 0;
		}
		if (all_fwd) {
			uint p0 = b->pred[0]->id;
			has_copy = cfg_has[p0];
			for (uint pi = 1; has_copy && pi < b->npred; pi++)
				has_copy &= cfg_has[b->pred[pi]->id];
			if (has_copy) {
				const int8_t *s0 = cfg_src + (size_t)p0 * 64;
				const uint8_t *c0 = cfg_cls + (size_t)p0 * 64;
				bits m = has_copy;
				while (m) {
					int r = bs_firstbit(m);
					int8_t sr = s0[r];
					uint8_t cl = c0[r];
					int ok = 1;
					m &= m - 1;
					for (uint pi = 1; pi < b->npred; pi++) {
						uint pid = b->pred[pi]->id;
						if (cfg_src[(size_t)pid * 64 + r] != sr
						|| cfg_cls[(size_t)pid * 64 + r] != cl) {
							ok = 0;
							break;
						}
					}
					if (ok) {
						copy_src[r] = sr;
						copy_cls[r] = cl;
					} else {
						has_copy &= ~BIT(r);
					}
				}
			}
		} else {
			has_copy = 0;
		}

		for (uint k = 0; k < b->nins; k++) {
			Ins *i = &b->ins[k];
			bits wmask;

			if (i->op == Onop || i->op == Odbgloc)
				continue;

			if (pr_is_barrier(fn, i, is_amd64)) {
				if (has_copy) {
					wmask = pr_ins_may_write(fn, i, is_amd64, call_clob, all_regs);
					if (wmask) {
						has_copy &= ~wmask;
						bits m = has_copy;
						while (m) {
							int r = bs_firstbit(m);
							m &= m - 1;
							if (wmask & BIT(copy_src[r]))
								has_copy &= ~BIT(r);
						}
					}
				}
				continue;
			}

			if (has_copy) {
				for (int n = 0; n < 2; n++) {
					Ref a = i->arg[n];
					int ar, sr, acls, ccls;
					if (!isreg(a))
						continue;
					ar = (int)a.val;
					if (!(has_copy & BIT(ar)))
						continue;
					sr = copy_src[ar];
					if (sr == ar || (forbidden & BIT(sr)))
						continue;
					acls = argcls(i, n);
					ccls = copy_cls[ar];
					if (acls < 0)
						continue;
					if (!((ccls == Kl && KBASE(acls) == 0)
					|| (ccls == Kd && KBASE(acls) == 1)
					|| ccls == acls))
						continue;
					if (is_amd64 && i->op != Ocopy && req(i->arg[n], i->to))
						continue;
					if (is_amd64 && n == 1
					&& (i->op == Oshl || i->op == Oshr || i->op == Osar || i->op == Oror))
						continue;
					if (is_amd64 && INRANGE(i->op, Oxsel, Oxsel1)
					&& i->cls == Kw && isreg(i->to) && sr == (int)i->to.val)
						continue;
					if (i->op == Ocopy && i->cls != Kl && i->cls != Kd
					&& isreg(i->to) && sr == (int)i->to.val)
						continue;
					i->arg[n] = TMP(sr);
				}
			}

			/* Redundant full-width copy elimination (never delete Kw self-copy zero-ext). */
			if (i->op == Ocopy && (i->cls == Kl || i->cls == Kd)
			&& isreg(i->to) && isreg(i->arg[0])) {
				int d = (int)i->to.val;
				int sr = (int)i->arg[0].val;
				if (d == sr
				|| ((has_copy & BIT(d)) && copy_src[d] == sr && copy_cls[d] == i->cls)
				|| ((has_copy & BIT(sr)) && copy_src[sr] == d && copy_cls[sr] == i->cls)) {
					*i = (Ins){.op = Onop};
					blk_nop[b->id] = 1;
					continue;
				}
			}

			if (has_copy) {
				wmask = pr_ins_may_write(fn, i, is_amd64, call_clob, all_regs);
				if (wmask) {
					has_copy &= ~wmask;
					bits m = has_copy;
					while (m) {
						int r = bs_firstbit(m);
						m &= m - 1;
						if (wmask & BIT(copy_src[r]))
							has_copy &= ~BIT(r);
					}
				}
			}

			if (i->op == Ocopy && isreg(i->to) && isreg(i->arg[0])) {
				int d = (int)i->to.val;
				int sr = (int)i->arg[0].val;
				if (d != sr && !(forbidden & BIT(d)) && !(forbidden & BIT(sr))) {
					copy_src[d] = (int8_t)sr;
					copy_cls[d] = (uint8_t)i->cls;
					has_copy |= BIT(d);
				}
			}
		}

		cfg_has[b->id] = has_copy;
		if (has_copy) {
			int8_t *ds = cfg_src + (size_t)b->id * 64;
			uint8_t *dc = cfg_cls + (size_t)b->id * 64;
			bits m = has_copy;
			while (m) {
				int r = bs_firstbit(m);
				m &= m - 1;
				ds[r] = copy_src[r];
				dc[r] = copy_cls[r];
			}
		}
	}

	if (cfg_has != stk_has) {
		free(cfg_has);
		free(cfg_src);
		free(cfg_cls);
	}

	/* Phase 2: Exact post-Phase-1 physical-register backward liveness via per-block (gen, kill). */
	if (fn->nblk <= 16) {
		in = stk_in;
		out = stk_out;
		bgen = stk_gen;
		bkill = stk_kill;
		bjmp = stk_jmp;
	} else {
		in = emalloc((size_t)fn->nblk * sizeof(*in));
		out = emalloc((size_t)fn->nblk * sizeof(*out));
		bgen = emalloc((size_t)fn->nblk * sizeof(*bgen));
		bkill = emalloc((size_t)fn->nblk * sizeof(*bkill));
		bjmp = emalloc((size_t)fn->nblk * sizeof(*bjmp));
	}

	for (uint bi = 0; bi < fn->nblk; bi++) {
		Blk *b = fn->rpo[bi];
		bits g = 0, kl = 0, ju = 0;

		for (uint k = 0; k < b->nins; k++) {
			const Ins *i = &b->ins[k];
			bits rd, ki;
			if (i->op == Onop || i->op == Odbgloc)
				continue;
			rd = pr_ins_reads(fn, i, is_amd64, all_regs);
			if (i->op == Ocall) {
				bits retm = (rtype(i->arg[1]) == RCall)
					? T.retregs(i->arg[1], 0)
					: 0;
				ki = call_clob | retm;
			} else {
				ki = pr_ins_must_kill(i, is_amd64);
			}
			g |= rd & ~kl;
			kl |= ki;
		}
		if (b->jmp.type == Jret0) {
			if (rtype(b->jmp.arg) == RCall)
				ju |= T.retregs(b->jmp.arg, 0);
			else if (fn->retok == 1 && rtype(fn->retarg) == RCall)
				ju |= T.retregs(fn->retarg, 0);
			else
				ju |= all_regs;
		} else if (isret(b->jmp.type)) {
			ju |= all_regs;
		} else if (rtype(b->jmp.arg) == RCall) {
			ju |= T.retregs(b->jmp.arg, 0);
		} else if (isreg(b->jmp.arg)) {
			ju |= BIT(b->jmp.arg.val);
		}

		bgen[b->id] = g;
		bkill[b->id] = kl;
		bjmp[b->id] = ju;
		in[b->id] = 0;
		out[b->id] = 0;
	}

	converged = 0;
	for (int iter = 0; iter < 64; iter++) {
		int changed = 0;

		for (uint bi = fn->nblk; bi > 0; bi--) {
			Blk *b = fn->rpo[bi - 1];
			bits live = bjmp[b->id];

			if (b->s1)
				live |= in[b->s1->id];
			if (b->s2)
				live |= in[b->s2->id];
			if (b->jmp.type == Jjtbl) {
				for (uint32_t j = 0; j < b->njtbl; j++) {
					if (b->jtbl[j])
						live |= in[b->jtbl[j]->id];
				}
			}

			out[b->id] = live;
			live = bgen[b->id] | (live & ~bkill[b->id]);

			if (live != in[b->id]) {
				in[b->id] = live;
				changed = 1;
			}
		}

		if (!changed) {
			converged = 1;
			break;
		}
	}

	/* Phase 3: Backward dead-copy elimination, def-copy coalescing, and Onop compaction. */
	if (converged) {
		for (uint bi = 0; bi < fn->nblk; bi++) {
			Blk *b = fn->rpo[bi];
			bits live = out[b->id];

			for (uint k = b->nins; k > 0; k--) {
				Ins *i = &b->ins[k - 1];
				if (i->op == Onop || i->op == Odbgloc)
					continue;

				if (i->op == Ocopy && isreg(i->to)
				&& !(forbidden & BIT(i->to.val))
				&& !(live & BIT(i->to.val))) {
					*i = (Ins){.op = Onop};
					blk_nop[b->id] = 1;
					continue;
				}

				if (i->op == Ocopy && isreg(i->to) && isreg(i->arg[0])) {
					int rB = (int)i->to.val;
					int rA = (int)i->arg[0].val;
					if (rB != rA
					&& !(forbidden & BIT(rB)) && !(forbidden & BIT(rA))
					&& !(live & BIT(rA))) {
						int steps = 0;
						int coalesced = 0;
						for (uint j = k - 1; j > 0 && steps < 6; j--) {
							Ins *p = &b->ins[j - 1];
							bits pread, pwrite;
							if (p->op == Onop || p->op == Odbgloc)
								continue;
							steps++;
							if (pr_is_barrier(fn, p, is_amd64))
								break;
							pread = pr_ins_reads(fn, p, is_amd64, all_regs);
							pwrite = pr_ins_may_write(fn, p, is_amd64, call_clob, all_regs);
							if (isreg(p->to) && (int)p->to.val == rA) {
								if (p->cls == i->cls
								&& pr_ins_must_kill(p, is_amd64) == BIT(rA)
								&& !(pwrite & ~BIT(rA))
								&& !(p->op == Ocopy && p->cls != Kl && p->cls != Kd && req(p->arg[0], TMP(rB)))
								&& pr_bwd_op_ok(p, is_amd64, is_arm64)) {
									p->to = TMP(rB);
									*i = (Ins){.op = Onop};
									blk_nop[b->id] = 1;
									coalesced = 1;
								}
								break;
							}
							if ((pread | pwrite) & (BIT(rA) | BIT(rB)))
								break;
						}
						if (coalesced)
							continue;
					}
				}

				if (i->op == Ocall) {
					bits retm = (rtype(i->arg[1]) == RCall)
						? T.retregs(i->arg[1], 0)
						: 0;
					live &= ~(call_clob | retm);
					live |= pr_ins_reads(fn, i, is_amd64, all_regs);
				} else {
					live &= ~pr_ins_must_kill(i, is_amd64);
					live |= pr_ins_reads(fn, i, is_amd64, all_regs);
				}
			}
		}
	}

	if (in != stk_in) {
		free(in);
		free(out);
		free(bgen);
		free(bkill);
		free(bjmp);
	}

	for (uint bi = 0; bi < fn->nblk; bi++) {
		Blk *b = fn->rpo[bi];
		uint w = 0;
		if (!blk_nop[b->id])
			continue;
		for (uint k = 0; k < b->nins; k++) {
			if (b->ins[k].op != Onop) {
				if (w != k)
					b->ins[w] = b->ins[k];
				w++;
			}
		}
		b->nins = w;
	}

	if (blk_nop != stk_nop)
		free(blk_nop);
}

static void
reuse_const_regs(Fn *fn)
{
	int is_amd64 = strncmp(T.name, "amd64", 5) == 0;
	int is_arm64 = strncmp(T.name, "arm64", 5) == 0;
	bits gpr_mask = 0;
	bits rsave_mask = 0;
	int gpr0, r_end, ngpr;
	size_t stride, row_bytes;
	CrVal stk_out[8 * CrGprMax];
	CrVal *rv_out;

	if ((!is_amd64 && !is_arm64) || fn->nblk == 0)
		return;

	gpr0 = T.gpr0;
	r_end = gpr0 + T.ngpr;
	if (r_end > Tmp0)
		r_end = Tmp0;
	ngpr = r_end - gpr0;
	if (ngpr <= 0)
		return;
	assert(ngpr <= CrGprMax);
	stride = (size_t)ngpr;
	row_bytes = stride * sizeof(CrVal);

	for (int r = gpr0; r < r_end; r++) {
		if ((T.rglob | T.jtblclob) & BIT(r))
			continue;
		gpr_mask |= BIT(r);
	}
	for (int ri = 0; T.rsave[ri] >= 0; ri++) {
		int r = T.rsave[ri];
		if (r < Tmp0 && (gpr_mask & BIT(r)))
			rsave_mask |= BIT(r);
	}

	rv_out = ((size_t)fn->nblk * stride <= 8 * CrGprMax)
		? stk_out
		: emalloc((size_t)fn->nblk * row_bytes);

	for (uint bi = 0; bi < fn->nblk; bi++) {
		Blk *b = fn->rpo[bi];
		CrVal rv[CrGprMax];
		int all_fwd = (bi > 0 && b->npred > 0);
		int jtbl_reg = (b->jmp.type == Jjtbl && isreg(b->jmp.arg))
			? (int)b->jmp.arg.val
			: -1;

		for (uint pi = 0; all_fwd && pi < b->npred; pi++) {
			if (b->pred[pi]->id >= bi)
				all_fwd = 0;
		}
		if (all_fwd) {
			memcpy(rv, rv_out + (size_t)b->pred[0]->id * stride, row_bytes);
			for (uint pi = 1; pi < b->npred; pi++) {
				const CrVal *pv = rv_out + (size_t)b->pred[pi]->id * stride;
				bits m = gpr_mask;
				while (m) {
					int r = bs_firstbit(m);
					int idx = r - gpr0;
					m &= m - 1;
					if (!rv[idx].valid)
						continue;
					if (!pv[idx].valid || pv[idx].cls != rv[idx].cls
					|| pv[idx].type != rv[idx].type || pv[idx].bits != rv[idx].bits
					|| (rv[idx].type == CAddr && !symeq(pv[idx].sym, rv[idx].sym)))
						rv[idx].valid = 0;
				}
			}
		} else {
			memset(rv, 0, row_bytes);
		}

		for (uint k = 0; k < b->nins; k++) {
			Ins *i = &b->ins[k];

			if (i->op == Onop || i->op == Odbgloc)
				continue;

			/* (1a) amd64 integer Ostore* constant operand reuse. */
			if (is_amd64 && INRANGE(i->op, Ostoreb, Ostorel)
			&& rtype(i->arg[0]) == RCon && !cr_ref_is_tls(fn, i->arg[1])) {
				int ssz = storesz(i);
				const Con *c = &fn->con[i->arg[0].val];
				if ((ssz == 1 || ssz == 2 || ssz == 4 || ssz == 8)
				&& (c->type == CBits
				    || (c->type == CAddr && (c->sym.type & ~SExt) == SGlo && ssz == 8))) {
					int found = cr_find_reg(rv, gpr0, gpr_mask, -1,
						c->type, c->sym, c->bits.i, ssz);
					if (found >= 0)
						i->arg[0] = TMP(found);
				}
			}

			/* (1b) amd64 Ocopy SLOT(s), RCon(c) reuse. */
			if (is_amd64 && i->op == Ocopy && !KBASE(i->cls)
			&& rtype(i->to) == RSlot && rtype(i->arg[0]) == RCon) {
				const Con *c = &fn->con[i->arg[0].val];
				if ((c->type == CAddr && (c->sym.type & ~SExt) == SGlo && i->cls == Kl)
				|| (c->type == CBits && (i->cls == Kl || i->cls == Kw))) {
					int msz = (i->cls == Kl) ? 8 : 4;
					int found = cr_find_reg(rv, gpr0, gpr_mask, -1,
						c->type, c->sym, c->bits.i, msz);
					if (found >= 0)
						i->arg[0] = TMP(found);
				}
			}

			/* (2) Ocopy/Oaddr constant load into a tracked GPR. */
			if ((i->op == Ocopy || i->op == Oaddr) && !KBASE(i->cls)
			&& (i->op != Oaddr || i->cls == Kl)
			&& isreg(i->to) && i->to.val < Tmp0 && (gpr_mask & BIT(i->to.val))
			&& rtype(i->arg[0]) == RCon) {
				int dst = (int)i->to.val;
				int didx = dst - gpr0;
				int cls = (i->op == Oaddr) ? Kl : i->cls;
				const Con *c = &fn->con[i->arg[0].val];
				if ((c->type == CAddr && (c->sym.type & ~SExt) == SGlo && cls == Kl)
				|| (c->type == CBits && (cls == Kw || cls == Kl))) {
					int64_t nbits = (c->type == CBits && cls == Kw)
						? (int64_t)(uint32_t)c->bits.i
						: c->bits.i;
					if (rv[didx].valid && rv[didx].cls == cls
					&& rv[didx].type == c->type && rv[didx].bits == nbits
					&& (c->type != CAddr || symeq(rv[didx].sym, c->sym))
					&& !(dst == jtbl_reg && cls == Kw)) {
						*i = (Ins){.op = Onop};
						continue;
					}
					int worth = 0;
					if (c->type == CAddr) {
						worth = 1;
					} else if (nbits != 0) {
						if (is_amd64)
							worth = 1;
						else if (is_arm64 && !cr_arm64_single_imm(nbits, cls == Kl))
							worth = 1;
					}
					if (worth) {
						int msz = (cls == Kl) ? 8 : 4;
						int found = cr_find_reg(rv, gpr0, gpr_mask, dst,
							c->type, c->sym, nbits, msz);
						if (found >= 0) {
							i->op = Ocopy;
							i->cls = cls;
							i->arg[0] = TMP(found);
							i->arg[1] = R;
						}
					}
					rv[didx].valid = 1;
					rv[didx].cls = (uchar)cls;
					rv[didx].type = (uchar)c->type;
					rv[didx].sym = c->sym;
					rv[didx].bits = nbits;
					continue;
				}
			}

			/* (3) Register-to-register Ocopy propagation. */
			if (i->op == Ocopy && !KBASE(i->cls)
			&& isreg(i->to) && isreg(i->arg[0])) {
				int dst = (int)i->to.val;
				int src = (int)i->arg[0].val;
				if (dst < Tmp0 && (gpr_mask & BIT(dst))) {
					int didx = dst - gpr0;
					if (src < Tmp0 && (gpr_mask & BIT(src)) && rv[src - gpr0].valid) {
						int sidx = src - gpr0;
						if (i->cls == Kl && rv[sidx].cls == Kl) {
							rv[didx] = rv[sidx];
						} else if (i->cls == Kw && rv[sidx].type == CBits) {
							rv[didx].valid = 1;
							rv[didx].cls = Kw;
							rv[didx].type = CBits;
							rv[didx].bits = (int64_t)(uint32_t)rv[sidx].bits;
						} else {
							rv[didx].valid = 0;
						}
					} else {
						rv[didx].valid = 0;
					}
				}
				continue;
			}

			/* (4) Conservative clobber invalidation. */
			if (cr_ref_is_tls(fn, i->arg[0]) || cr_ref_is_tls(fn, i->arg[1]))
				cr_clear_mask(rv, gpr0, rsave_mask);
			switch (i->op) {
			case Ocall:
			case Osalloc:
				cr_clear_mask(rv, gpr0, rsave_mask);
				break;
			case Oswap:
				if (isreg(i->arg[0]) && i->arg[0].val < Tmp0
				&& (gpr_mask & BIT(i->arg[0].val)))
					rv[i->arg[0].val - gpr0].valid = 0;
				if (isreg(i->arg[1]) && i->arg[1].val < Tmp0
				&& (gpr_mask & BIT(i->arg[1].val)))
					rv[i->arg[1].val - gpr0].valid = 0;
				break;
			case Oblit0:
			case Oblit1:
				cr_clear_mask(rv, gpr0, gpr_mask);
				break;
			case Oxdiv: case Oxidiv: case Oxmul: case Oximul:
			case Odiv: case Oudiv: case Orem: case Ourem:
			case Osign:
				if (is_amd64)
					cr_clear_mask(rv, gpr0, rsave_mask);
				break;
			case Ocopy:
			case Oaddr:
			case Oadd: case Osub: case Oneg: case Omul: case Osqrt:
			case Obswap: case Oand: case Oor: case Oxor:
			case Oshl: case Oshr: case Osar: case Oror:
			case Osmulh: case Oumulh: case Octz: case Oclz:
			case Ofloor: case Oceil: case Otrunc:
			case Oxcmp: case Oxtest: case Oxbsf: case Oxbsr:
			case Oacmp: case Oacmn: case Oatst: case Oafcmp:
				break;
			default:
				if (!isload(i->op) && !isstore(i->op)
				&& !INRANGE(i->op, Oextsb, Ocast)
				&& !INRANGE(i->op, Oflag, Oflag1)
				&& !INRANGE(i->op, Oxsel, Oxsel1))
					cr_clear_mask(rv, gpr0, gpr_mask);
				break;
			}
			if (isreg(i->to) && i->to.val < Tmp0 && (gpr_mask & BIT(i->to.val)))
				rv[i->to.val - gpr0].valid = 0;
		}

		memcpy(rv_out + (size_t)bi * stride, rv, row_bytes);
	}

	if (rv_out != stk_out)
		free(rv_out);
}

/* =========================================================================
 * Target-independent post-rega cold Jhlt tail merging.
 * ========================================================================= */

typedef struct HltCand HltCand;
struct HltCand {
	Blk *b;
	uint32_t sym_id;
	uint32_t sym_type;
	int64_t sym_off;
	uint32_t call_val;
	uint rpo_id;
};

static int
hlt_cand_cmp(const void *pa, const void *pb)
{
	const HltCand *a = (const HltCand *)pa;
	const HltCand *b = (const HltCand *)pb;

	if (a->sym_type != b->sym_type)
		return a->sym_type < b->sym_type ? -1 : 1;
	if (a->sym_id != b->sym_id)
		return a->sym_id < b->sym_id ? -1 : 1;
	if (a->sym_off != b->sym_off)
		return a->sym_off < b->sym_off ? -1 : 1;
	if (a->call_val != b->call_val)
		return a->call_val < b->call_val ? -1 : 1;
	return (a->rpo_id > b->rpo_id) - (a->rpo_id < b->rpo_id);
}

/* A total order on the operands of allocated instructions, by content:
 * constants by value and memory operands by their address (offset, base,
 * index, scale), so equal code compares equal whatever entry of fn->con or
 * fn->mem it names. Merging keeps one copy of each instruction and drops
 * the others, so no fn->mem entry ends up named twice (the amd64 text
 * emitter rewrites entries in place). An undefined constant equals only
 * itself. */
static int
tail_cmp_u(uint64_t x, uint64_t y)
{
	return (x > y) - (x < y);
}

static int
tail_con_cmp(const Con *cx, const Con *cy, int undef_eq)
{
	int c;

	if ((c = tail_cmp_u(cx->type, cy->type)))
		return c;
	switch (cx->type) {
	case CBits:
		if ((c = tail_cmp_u((uint64_t)cx->bits.i, (uint64_t)cy->bits.i)))
			return c;
		return tail_cmp_u((uchar)cx->flt, (uchar)cy->flt);
	case CAddr:
		if ((c = tail_cmp_u(cx->sym.type, cy->sym.type)))
			return c;
		if ((c = tail_cmp_u(cx->sym.id, cy->sym.id)))
			return c;
		return tail_cmp_u((uint64_t)cx->bits.i, (uint64_t)cy->bits.i);
	default:
		return undef_eq ? 0 : 1;
	}
}

static int
tail_ref_cmp(const Fn *fn, Ref x, Ref y)
{
	int c;

	if ((c = tail_cmp_u(rtype(x), rtype(y))))
		return c;
	if (req(x, y))
		return 0;
	if (rtype(x) == RCon) {
		const Con *cx = &fn->con[x.val];
		const Con *cy = &fn->con[y.val];
		if ((c = tail_con_cmp(cx, cy, 0)) && cx->type == cy->type
		&& cx->type != CBits && cx->type != CAddr)
			return tail_cmp_u(x.val, y.val);
		return c;
	}
	if (rtype(x) == RMem) {
		const Mem *mx = &fn->mem[x.val];
		const Mem *my = &fn->mem[y.val];
		if ((c = tail_con_cmp(&mx->offset, &my->offset, 1)))
			return c;
		if ((c = tail_cmp_u(rtype(mx->base), rtype(my->base)))
		|| (c = tail_cmp_u(mx->base.val, my->base.val))
		|| (c = tail_cmp_u(rtype(mx->index), rtype(my->index)))
		|| (c = tail_cmp_u(mx->index.val, my->index.val)))
			return c;
		return tail_cmp_u((uint64_t)(int64_t)mx->scale, (uint64_t)(int64_t)my->scale);
	}
	return tail_cmp_u(x.val, y.val);
}

static int
tail_ins_cmp(const Fn *fn, const Ins *a, const Ins *b)
{
	int c;

	if ((c = tail_cmp_u(a->op, b->op)) || (c = tail_cmp_u(a->cls, b->cls)))
		return c;
	if ((c = tail_ref_cmp(fn, a->to, b->to))
	|| (c = tail_ref_cmp(fn, a->arg[0], b->arg[0])))
		return c;
	return tail_ref_cmp(fn, a->arg[1], b->arg[1]);
}

static int
hlt_ins_eq(const Fn *fn, const Ins *a, const Ins *b)
{
	return tail_ins_cmp(fn, a, b) == 0;
}

/* Return index of the k-th real instruction from the end (k = 0 is the last
 * non-Onop/non-Odbgloc instruction), or -1 if fewer than k+1 real ins exist. */
static int
hlt_nth_from_end(const Blk *b, int k)
{
	int idx;
	int seen = 0;

	for (idx = (int)b->nins - 1; idx >= 0; idx--) {
		int op = b->ins[idx].op;
		if (op == Onop || op == Odbgloc)
			continue;
		if (seen == k)
			return idx;
		seen++;
	}
	return -1;
}

static int
hlt_count_real(const Blk *b)
{
	uint idx;
	int n = 0;

	for (idx = 0; idx < b->nins; idx++) {
		int op = b->ins[idx].op;
		if (op != Onop && op != Odbgloc)
			n++;
	}
	return n;
}

static int
hlt_blk_real_eq(const Fn *fn, const Blk *a, const Blk *b)
{
	uint ia = 0, ib = 0;

	for (;;) {
		while (ia < a->nins && (a->ins[ia].op == Onop || a->ins[ia].op == Odbgloc))
			ia++;
		while (ib < b->nins && (b->ins[ib].op == Onop || b->ins[ib].op == Odbgloc))
			ib++;
		if (ia == a->nins || ib == b->nins)
			return ia == a->nins && ib == b->nins;
		if (!hlt_ins_eq(fn, &a->ins[ia], &b->ins[ib]))
			return 0;
		ia++;
		ib++;
	}
}

/* Returns whether it merged: the caller then runs simpljmp and fillcfg
 * (the new blocks are numbered past fn->rpo). */
static int
merge_hlt_tails(Fn *fn)
{
	HltCand *cands = NULL;
	int ncand = 0, cap = 0;
	int g0, g1, i, j;
	uint bi, seq = 0;
	int merged = 0;
	Blk *link_tail;

	if (fn->nblk < 3)
		return 0;

	for (bi = 0; bi < fn->nblk; bi++) {
		Blk *b = fn->rpo[bi];
		int last_idx;
		Ins *last;
		Con *c;

		if (b == fn->start || b->jmp.type != Jhlt || b->nins == 0)
			continue;
		last_idx = hlt_nth_from_end(b, 0);
		if (last_idx < 0)
			continue;
		last = &b->ins[last_idx];
		if (last->op != Ocall || rtype(last->arg[0]) != RCon)
			continue;
		c = &fn->con[last->arg[0].val];
		if (c->type != CAddr || (c->sym.type & SThr))
			continue;
		if (ncand == cap) {
			int ncap = cap ? cap * 2 : 16;
			HltCand *nc = emalloc((size_t)ncap * sizeof *nc);
			if (cands) {
				memcpy(nc, cands, (size_t)ncand * sizeof *nc);
				free(cands);
			}
			cands = nc;
			cap = ncap;
		}
		cands[ncand].b = b;
		cands[ncand].sym_id = c->sym.id;
		cands[ncand].sym_type = c->sym.type;
		cands[ncand].sym_off = c->bits.i;
		cands[ncand].call_val = last->arg[1].val;
		cands[ncand].rpo_id = bi;
		ncand++;
	}
	if (ncand < 2) {
		free(cands);
		return 0;
	}

	qsort(cands, (size_t)ncand, sizeof cands[0], hlt_cand_cmp);

	link_tail = fn->start;
	while (link_tail->link)
		link_tail = link_tail->link;

	for (g0 = 0; g0 < ncand; g0 = g1) {
		Blk *b0 = cands[g0].b;
		Blk *shared = NULL;
		int common_k = 0;

		g1 = g0 + 1;
		while (g1 < ncand
		&& cands[g1].sym_type == cands[g0].sym_type
		&& cands[g1].sym_id == cands[g0].sym_id
		&& cands[g1].sym_off == cands[g0].sym_off
		&& cands[g1].call_val == cands[g0].call_val)
			g1++;

		if (g1 - g0 < 2)
			continue;

		/* Compute longest common real-instruction suffix across the group
		 * without splitting across live CPU condition flags (Oflag or Oxsel
		 * vs flag-producing ops) or Oblit0/Oblit1 pairs. */
		{
			int need_flags = 0;
			int need_blit = 0;
			int best_k = 0;

			for (;;) {
				int idx0 = hlt_nth_from_end(b0, common_k);
				int ok = 1;
				int op;
				if (idx0 < 0)
					break;
				for (i = g0 + 1; i < g1; i++) {
					int idxi = hlt_nth_from_end(cands[i].b, common_k);
					if (idxi < 0 || !hlt_ins_eq(fn, &b0->ins[idx0], &cands[i].b->ins[idxi])) {
						ok = 0;
						break;
					}
				}
				if (!ok)
					break;
				op = b0->ins[idx0].op;
				if (INRANGE(op, Oflag, Oflag1) || isxsel(op))
					need_flags = 1;
				else if (op == Oxcmp || op == Oxtest || op == Oxbsf || op == Oxbsr
				|| op == Oacmp || op == Oacmn || op == Oatst || op == Oafcmp)
					need_flags = 0;
				if (op == Oblit1)
					need_blit = 1;
				else if (op == Oblit0)
					need_blit = 0;
				common_k++;
				if (!need_flags && !need_blit)
					best_k = common_k;
			}
			common_k = best_k;
		}
		if (common_k < 1)
			continue;

		/* Reuse a block whose entire real body equals the common suffix. */
		for (i = g0; i < g1; i++) {
			if (hlt_count_real(cands[i].b) == common_k) {
				shared = cands[i].b;
				break;
			}
		}
		if (!shared) {
			Ins *suf = emalloc((size_t)common_k * sizeof *suf);
			shared = newblk();
			shared->name = strf(PFn, "hlt.%u", seq++);
			for (i = 0; i < common_k; i++) {
				int idx0 = hlt_nth_from_end(b0, common_k - 1 - i);
				suf[i] = b0->ins[idx0];
			}
			idup(shared, suf, (ulong)common_k);
			free(suf);
			shared->jmp.type = Jhlt;
			shared->jmp.arg = R;
			shared->s1 = 0;
			shared->s2 = 0;
			shared->id = fn->nblk++;
			link_tail->link = shared;
			link_tail = shared;
		}

		for (i = g0; i < g1; i++) {
			Blk *b = cands[i].b;
			int cut_idx;
			uint ki;

			if (b == shared)
				continue;
			if (hlt_count_real(b) == common_k) {
				b->nins = 0;
			} else {
				cut_idx = hlt_nth_from_end(b, common_k - 1);
				assert(cut_idx >= 0);
				for (ki = (uint)cut_idx; ki < b->nins; ki++)
					b->ins[ki] = (Ins){.op = Onop};
			}
			b->jmp.type = Jjmp;
			b->jmp.arg = R;
			b->s1 = shared;
			b->s2 = 0;
			b->istramp = 1;
			merged = 1;
		}

		/* Deduplicate identical non-empty prefixes now jumping to `shared`. */
		for (i = g0; i < g1; i++) {
			Blk *bi_blk = cands[i].b;
			if (bi_blk == shared || bi_blk->nins == 0 || bi_blk->s1 != shared)
				continue;
			for (j = i + 1; j < g1; j++) {
				Blk *bj_blk = cands[j].b;
				if (bj_blk == shared || bj_blk->nins == 0 || bj_blk->s1 != shared)
					continue;
				if (hlt_blk_real_eq(fn, bi_blk, bj_blk)) {
					bj_blk->nins = 0;
					bj_blk->s1 = bi_blk;
					bj_blk->istramp = 1;
					merged = 1;
				}
			}
		}
	}

	free(cands);
	return merged;
}

/* =========================================================================
 * Target-independent post-rega Jjmp tail merging.
 *
 * Blocks that jump to the same successor and end with the same real
 * instructions (the cleanup ending the arms of a `match` or an `if`, the
 * release before an early return to the shared return block) keep one copy
 * of that common tail: each cuts it off and jumps to a block holding it,
 * which jumps on to the successor; a block whose whole body is the tail
 * becomes that block. Registers and stack slots are already allocated, so
 * every path runs exactly the instructions it ran before and no register
 * pressure changes: only where the instructions sit does. Members within a
 * loop stay apart (one more jump each trip), and so do the jumps an
 * interpreter's dispatch threads (qbe_is_threaded_jtbl). A cut never
 * separates CPU flags from their reader or the two halves of a blit, and a
 * group merges only when it saves instructions on this count: each member
 * drops the tail; a cut member that fell through to the successor takes a
 * jump; a new tail block costs the tail and its jump.
 * ========================================================================= */

enum { TmMaxK = 64 }; /* longest tail compared, in real instructions */

typedef struct TmCand TmCand;
struct TmCand {
	Blk *b;
	uint rpo_id;
	uint s1;    /* tm_succ(b)->id */
	uint32_t h; /* hash of b's last real instruction (equal if equal) */
};

static const Fn *tm_fn;

static int
tail_noins(int op)
{
	return op == Onop || op == Odbgloc;
}

static uint32_t
tm_mix(uint32_t h, uint64_t v)
{
	h ^= (uint32_t)v + 0x9e3779b9u + (h << 6) + (h >> 2);
	h ^= (uint32_t)(v >> 32) + 0x9e3779b9u + (h << 6) + (h >> 2);
	return h;
}

static uint32_t
tm_con_hash(uint32_t h, const Con *c)
{
	h = tm_mix(h, c->type);
	if (c->type == CAddr)
		h = tm_mix(h, ((uint64_t)c->sym.type << 32) | c->sym.id);
	if (c->type == CBits || c->type == CAddr)
		h = tm_mix(h, (uint64_t)c->bits.i);
	return h;
}

/* Agrees with tail_ref_cmp: operands that compare equal hash equal. */
static uint32_t
tm_ref_hash(const Fn *fn, uint32_t h, Ref r)
{
	h = tm_mix(h, rtype(r));
	if (rtype(r) == RCon && fn->con[r.val].type != CUndef)
		return tm_con_hash(h, &fn->con[r.val]);
	if (rtype(r) == RMem) {
		const Mem *m = &fn->mem[r.val];
		h = tm_con_hash(h, &m->offset);
		h = tm_mix(h, ((uint64_t)m->base.type << 32) | m->base.val);
		h = tm_mix(h, ((uint64_t)m->index.type << 32) | m->index.val);
		return tm_mix(h, (uint64_t)(int64_t)m->scale);
	}
	return tm_mix(h, r.val);
}

/* Order by successor, then by the real instructions read from the end, so
 * that the blocks of one successor sharing the longest tails are adjacent. */
static int
tm_cand_cmp(const void *pa, const void *pb)
{
	const TmCand *a = (const TmCand *)pa;
	const TmCand *b = (const TmCand *)pb;
	const Blk *x = a->b, *y = b->b;
	int ix, iy, n, c;

	if (a->s1 != b->s1)
		return a->s1 < b->s1 ? -1 : 1;
	if (a->h != b->h)
		return a->h < b->h ? -1 : 1;
	ix = (int)x->nins;
	iy = (int)y->nins;
	for (n = 0; n < TmMaxK; n++) {
		while (ix > 0 && tail_noins(x->ins[ix - 1].op))
			ix--;
		while (iy > 0 && tail_noins(y->ins[iy - 1].op))
			iy--;
		if (ix == 0 || iy == 0) {
			if (ix != iy)
				return ix == 0 ? -1 : 1;
			break;
		}
		if ((c = tail_ins_cmp(tm_fn, &x->ins[ix - 1], &y->ins[iy - 1])))
			return c;
		ix--;
		iy--;
	}
	return (a->rpo_id > b->rpo_id) - (a->rpo_id < b->rpo_id);
}

/* Number of equal real instructions ending a and b, at most TmMaxK. */
static int
tm_common(const Fn *fn, const Blk *a, const Blk *b)
{
	int ia = (int)a->nins, ib = (int)b->nins, n;

	for (n = 0; n < TmMaxK; n++) {
		while (ia > 0 && tail_noins(a->ins[ia - 1].op))
			ia--;
		while (ib > 0 && tail_noins(b->ins[ib - 1].op))
			ib--;
		if (ia == 0 || ib == 0
		|| !hlt_ins_eq(fn, &a->ins[ia - 1], &b->ins[ib - 1]))
			break;
		ia--;
		ib--;
	}
	return n;
}

/* The longest tail of b of at most m real instructions whose cut leaves no
 * CPU flags live across it and no blit split. */
static int
tm_valid_k(const Blk *b, int m)
{
	int need_flags = 0, need_blit = 0, best = 0, k = 0, idx;

	for (idx = (int)b->nins - 1; idx >= 0 && k < m; idx--) {
		int op = b->ins[idx].op;
		if (tail_noins(op))
			continue;
		if (INRANGE(op, Oflag, Oflag1) || isxsel(op))
			need_flags = 1;
		else if (op == Oxcmp || op == Oxtest || op == Oxbsf || op == Oxbsr
		|| op == Oacmp || op == Oacmn || op == Oatst || op == Oafcmp)
			need_flags = 0;
		if (op == Oblit1)
			need_blit = 1;
		else if (op == Oblit0)
			need_blit = 0;
		k++;
		if (!need_flags && !need_blit)
			best = k;
	}
	return best;
}

/* Index where the last k real instructions of b start, and whether b holds
 * nothing else real (*whole). */
static int
tm_cut(const Blk *b, int k, int *whole)
{
	int idx, seen = 0, cut = -1;

	for (idx = (int)b->nins - 1; idx >= 0; idx--) {
		if (tail_noins(b->ins[idx].op))
			continue;
		if (seen == k) {
			*whole = 0;
			return cut;
		}
		cut = idx;
		seen++;
	}
	*whole = seen == k;
	return cut;
}

typedef struct TmState TmState;
struct TmState {
	Fn *fn;
	Blk *link_tail;
	Blk **buf; /* the units of the range merging */
	Blk **rep; /* the blocks standing for a range, from its start */
	int *nrep; /* how many, at the range's start */
	uint nblk0; /* blocks numbered by the rpo; later ones are tail blocks */
	uint seq;
	int merged;
};

/* Keep the candidates another one shares its successor and last
 * instruction hash with: about half share neither and need no sort.
 * Returns how many are left, in their order. */
static int
tm_keep_pairs(TmCand *c, int n)
{
	uint64_t *key;
	uint32_t *cnt;
	uint mask, sz, h;
	int i, m;

	if (n < 2)
		return n;
	for (sz = 4; sz < 2 * (uint)n; sz *= 2)
		;
	mask = sz - 1;
	key = emalloc(sz * sizeof key[0]);
	cnt = emalloc(sz * sizeof cnt[0]);
	memset(cnt, 0, sz * sizeof cnt[0]);
	for (i = 0; i < n; i++) {
		uint64_t k = ((uint64_t)c[i].s1 << 32) | c[i].h;
		for (h = (c[i].h ^ c[i].s1 * 0x9e3779b1u) & mask; cnt[h] && key[h] != k; h = (h + 1) & mask)
			;
		key[h] = k;
		cnt[h]++;
	}
	for (i = m = 0; i < n; i++) {
		uint64_t k = ((uint64_t)c[i].s1 << 32) | c[i].h;
		for (h = (c[i].h ^ c[i].s1 * 0x9e3779b1u) & mask; key[h] != k; h = (h + 1) & mask)
			;
		if (cnt[h] >= 2)
			c[m++] = c[i];
	}
	free(key);
	free(cnt);
	return m;
}

/* Where b's jump leads past blocks merge_hlt_tails emptied (simpljmp
 * threads them only afterwards). */
static Blk *
tm_succ(Blk *b)
{
	Blk *t = b->s1;
	int hop;

	for (hop = 0; hop < 4 && t->nins == 0 && t->jmp.type == Jjmp && t->s1 && t->s1 != t; hop++)
		t = t->s1;
	return t;
}

/* Falls through to its successor in the block order the emitters start
 * from (reverse post-order); a tail block made here does not. */
static int
tm_falls(const TmState *st, const Blk *b)
{
	return b->id + 1 < st->nblk0 && st->fn->rpo[b->id] == b
		&& st->fn->rpo[b->id + 1] == b->s1;
}

/* Merge the common tail of u[0..n). Returns the block holding it, or 0. */
static Blk *
tm_merge(TmState *st, Blk **u, int n)
{
	Fn *fn = st->fn;
	Blk *shared = 0, *s1 = tm_succ(u[0]);
	int k = TmMaxK, i, net, loop = 0, whole, cut;

	for (i = 1; i < n; i++)
		assert(tm_succ(u[i]) == s1);
	for (i = 1; i < n && k > 0; i++) {
		int c = tm_common(fn, u[0], u[i]);
		if (c < k)
			k = c;
	}
	k = tm_valid_k(u[0], k);
	if (k < 1)
		return 0;
	net = 0;
	for (i = 0; i < n; i++) {
		tm_cut(u[i], k, &whole);
		if (whole && !shared) {
			shared = u[i];
			continue;
		}
		net += k;
		if (!whole && tm_falls(st, u[i]))
			net--;
	}
	if (!shared)
		net -= k + 1;
	if (net < 1)
		return 0;
	if (!shared) {
		shared = newblk();
		shared->name = strf(PFn, "jt.%u", st->seq++);
		cut = tm_cut(u[0], k, &whole);
		vgrow(&shared->ins, (ulong)k);
		for (i = 0; cut < (int)u[0]->nins; cut++)
			if (!tail_noins(u[0]->ins[cut].op))
				shared->ins[i++] = u[0]->ins[cut];
		shared->nins = (uint)k;
		shared->jmp.type = Jjmp;
		shared->jmp.arg = R;
		shared->s1 = s1;
		shared->id = fn->nblk++;
		/* cold (main.c layout_cold_blocks) when what it leads to is */
		shared->istramp = 1;
		for (i = 0; i < n; i++)
			if (u[i]->loop > loop)
				loop = u[i]->loop;
		shared->loop = loop;
		st->link_tail->link = shared;
		st->link_tail = shared;
	}
	for (i = 0; i < n; i++) {
		Blk *b = u[i];
		uint ki;
		if (b == shared)
			continue;
		cut = tm_cut(b, k, &whole);
		if (whole)
			b->nins = 0;
		else
			for (ki = (uint)cut; ki < b->nins; ki++)
				b->ins[ki] = (Ins){.op = Onop};
		b->s1 = shared;
	}
	st->merged = 1;
	return shared;
}

/* Merge the sorted candidates c[lo..hi) of one successor, the deepest
 * groups first: lcp[i] is the common tail of c[i] and c[i+1]. A group
 * whose members share more than their parent merges first, and the block
 * holding its tail stands for it in the parent. Leaves at st->rep[lo..]
 * the blocks that stand for the range, all still jumping straight to the
 * successor, and returns how many: the one holding the range's tail when
 * it merged as one, else those its children left. A block a deeper merge
 * cut (it now jumps to that merge's tail) is never one of them. */
static int
tm_solve(TmState *st, TmCand *c, const int *lcp, int lo, int hi)
{
	Blk **u, *shared;
	int m = TmMaxK, i, j, k, n = 0;

	for (i = lo; i + 1 < hi; i++)
		if (lcp[i] < m)
			m = lcp[i];
	/* the children first, each leaving its blocks at st->rep[its start] */
	for (i = lo; i < hi; i = j + 1) {
		for (j = i; j + 1 < hi && lcp[j] > m; j++)
			;
		if (j == i) {
			st->rep[i] = c[i].b;
			st->nrep[i] = 1;
		} else
			st->nrep[i] = tm_solve(st, c, lcp, i, j + 1);
	}
	u = st->buf;
	for (i = lo; i < hi; i = j + 1) {
		for (j = i; j + 1 < hi && lcp[j] > m; j++)
			;
		for (k = 0; k < st->nrep[i]; k++)
			u[n++] = st->rep[i + k];
	}
	if (m > 0 && n >= 2 && (shared = tm_merge(st, u, n))) {
		st->rep[lo] = shared;
		return 1;
	}
	memcpy(&st->rep[lo], u, (size_t)n * sizeof u[0]);
	return n;
}

/* The successor is (after empty blocks) a dispatch whose table the
 * emitters copy into each jump to it: keep those jumps apart. */
static int
tm_threads_jtbl(const Fn *fn, const Blk *b)
{
	const Blk *ht = b->s1;
	int hop;

	for (hop = 0; hop < 3 && ht && ht->nins == 0 && ht->jmp.type == Jjmp && ht->s1 != ht; hop++)
		ht = ht->s1;
	return qbe_is_threaded_jtbl(ht, fn);
}

static int
tm_cand(const Fn *fn, const Blk *b)
{
	return b != fn->start && b->jmp.type == Jjmp && b->s1 && b->s1 != b
		&& b->loop <= 1;
}


/* nrpo: the blocks fn->rpo holds (merge_hlt_tails may have added more).
 * Returns whether it merged, as merge_hlt_tails. */
static int
merge_jmp_tails(Fn *fn, uint nrpo)
{
	TmCand *cands;
	uint *npred;
	int *lcp;
	int ncand = 0, g0, g1, i, last;
	uint bi;
	TmState st = {0};

	if (nrpo < 3)
		return 0;
	/* only successors two candidates jump to */
	npred = emalloc(fn->nblk * sizeof npred[0]);
	memset(npred, 0, fn->nblk * sizeof npred[0]);
	for (bi = 0; bi < nrpo; bi++)
		if (tm_cand(fn, fn->rpo[bi]))
			npred[tm_succ(fn->rpo[bi])->id]++;
	cands = 0;
	for (bi = 0; bi < nrpo; bi++) {
		Blk *b = fn->rpo[bi], *t;
		if (!tm_cand(fn, b))
			continue;
		t = tm_succ(b);
		if (npred[t->id] < 2
		|| (last = hlt_nth_from_end(b, 0)) < 0 || tm_threads_jtbl(fn, b))
			continue;
		if (!cands)
			cands = emalloc(nrpo * sizeof cands[0]);
		cands[ncand].b = b;
		cands[ncand].rpo_id = bi;
		cands[ncand].s1 = t->id;
		{
			const Ins *l = &b->ins[last];
			uint32_t h = tm_mix(0, ((uint64_t)l->op << 2) | l->cls);
			h = tm_ref_hash(fn, h, l->to);
			h = tm_ref_hash(fn, h, l->arg[0]);
			cands[ncand].h = tm_ref_hash(fn, h, l->arg[1]);
		}
		ncand++;
	}
	free(npred);
	ncand = tm_keep_pairs(cands, ncand);
	if (ncand < 2) {
		free(cands);
		return 0;
	}
	tm_fn = fn;
	qsort(cands, (size_t)ncand, sizeof cands[0], tm_cand_cmp);
	lcp = emalloc((size_t)ncand * sizeof *lcp);
	for (i = 0; i + 1 < ncand; i++)
		lcp[i] = cands[i].s1 == cands[i + 1].s1 && cands[i].h == cands[i + 1].h
			? tm_common(fn, cands[i].b, cands[i + 1].b) : 0;
	st.fn = fn;
	st.nblk0 = nrpo;
	st.buf = emalloc((size_t)ncand * sizeof st.buf[0]);
	st.rep = emalloc((size_t)ncand * sizeof st.rep[0]);
	st.nrep = emalloc((size_t)ncand * sizeof st.nrep[0]);
	st.link_tail = fn->start;
	while (st.link_tail->link)
		st.link_tail = st.link_tail->link;
	for (g0 = 0; g0 < ncand; g0 = g1) {
		for (g1 = g0 + 1; g1 < ncand && lcp[g1 - 1] > 0; g1++)
			;
		if (g1 - g0 >= 2)
			tm_solve(&st, cands, lcp, g0, g1);
	}
	free(st.buf);
	free(st.rep);
	free(st.nrep);
	free(lcp);
	free(cands);
	return st.merged;
}

static int
dd_is_cold_leaf(const Blk *b)
{
	if (b->jmp.type == Jhlt)
		return 1;
	if (!b->name)
		return 0;
	return strncmp(b->name, "_rci_slow_", 10) == 0
		|| strncmp(b->name, "_rcd_slow_", 10) == 0
		|| strncmp(b->name, "_rcd_drop_", 10) == 0
		|| strncmp(b->name, "rnds.", 5) == 0;
}

static int
dd_is_cold(const Blk *b)
{
	const Blk *t = b;
	int depth;

	if (dd_is_cold_leaf(b))
		return 1;
	for (depth = 0; depth < 4 && t->istramp && t->jmp.type == Jjmp && t->s1; depth++) {
		t = t->s1;
		if (dd_is_cold_leaf(t))
			return 1;
	}
	return 0;
}

static int
dd_is_guarded_jtbl(const Blk *head, const Blk *t)
{
	return t && t->jmp.type == Jjtbl && t->npred == 1 && t->pred[0] == head
		&& !t->phi && t->njtbl <= 32;
}

static int
dd_eligible(const Fn *fn, const Blk *b)
{
	uint i;

	if (b == fn->start || b->phi || b->jmp.type == Jjtbl)
		return 0;
	if (qbe_is_threaded_jtbl(b, fn))
		return 0;
	if (b->jmp.type == Jjmp && b->s1 && tm_threads_jtbl(fn, b))
		return 0;
	/* Keep amd64/arm64 guarded-dispatch loop arms distinct for replicatedispatch. */
	if ((strncmp(T.name, "amd64", 5) == 0 || strncmp(T.name, "arm64", 5) == 0)
	&& b->jmp.type == Jjmp && b->s1
	&& b->s1 != b && b->s1->loop > 1 && b->loop >= b->s1->loop
	&& b->s1->npred >= 3 && !b->s1->phi && b->s1->s1 && b->s1->s2
	&& (dd_is_guarded_jtbl(b->s1, b->s1->s1) || dd_is_guarded_jtbl(b->s1, b->s1->s2)))
		return 0;
	for (i = 0; i < b->nins; i++)
		if (b->ins[i].op == Odbgloc)
			return 0;
	return 1;
}

static uint32_t
dd_blk_hash(const Fn *fn, const Blk *b)
{
	uint32_t h = tm_mix(0, (uint64_t)(uint)b->jmp.type);
	uint i;

	h = tm_ref_hash(fn, h, b->jmp.arg);
	h = tm_mix(h, b->s1 ? (uint64_t)b->s1->id + 1 : 0);
	h = tm_mix(h, b->s2 ? (uint64_t)b->s2->id + 1 : 0);
	for (i = 0; i < b->nins; i++) {
		const Ins *ins = &b->ins[i];
		if (ins->op == Onop)
			continue;
		h = tm_mix(h, ((uint64_t)ins->op << 2) | ins->cls);
		h = tm_ref_hash(fn, h, ins->to);
		h = tm_ref_hash(fn, h, ins->arg[0]);
		h = tm_ref_hash(fn, h, ins->arg[1]);
	}
	return h;
}

static int
dd_blk_eq(const Fn *fn, const Blk *a, const Blk *b)
{
	uint ia = 0, ib = 0;

	if (a->jmp.type != b->jmp.type || a->s1 != b->s1 || a->s2 != b->s2)
		return 0;
	if (tail_ref_cmp(fn, a->jmp.arg, b->jmp.arg) != 0)
		return 0;
	for (;;) {
		while (ia < a->nins && a->ins[ia].op == Onop)
			ia++;
		while (ib < b->nins && b->ins[ib].op == Onop)
			ib++;
		if (ia == a->nins || ib == b->nins)
			return ia == a->nins && ib == b->nins;
		if (!hlt_ins_eq(fn, &a->ins[ia], &b->ins[ib]))
			return 0;
		ia++;
		ib++;
	}
}

/* Whole-block deduplication after register allocation. Identical blocks
 * (same real instructions, terminator, and successors) collapse to one
 * survivor without adding any dynamic instructions. */
static int
dedup_blocks(Fn *fn, int max_rounds)
{
	Blk *stk_ht[64], *stk_remap[64];
	int round, any = 0;

	for (round = 0; round < max_rounds; round++) {
		uint nblk = fn->nblk, sz, mask, bi;
		Blk **ht, **remap;
		int changed = 0;

		if (nblk < 3)
			break;
		for (sz = 4; sz < 2 * nblk; sz *= 2)
			;
		mask = sz - 1;
		ht = sz <= 64 ? stk_ht : emalloc(sz * sizeof ht[0]);
		remap = nblk <= 64 ? stk_remap : emalloc(nblk * sizeof remap[0]);
		memset(ht, 0, sz * sizeof ht[0]);
		memset(remap, 0, nblk * sizeof remap[0]);

		for (bi = 0; bi < nblk; bi++) {
			Blk *b = fn->rpo[bi];
			uint32_t h;
			if (!dd_eligible(fn, b))
				continue;
			for (h = dd_blk_hash(fn, b) & mask; ht[h]; h = (h + 1) & mask) {
				Blk *cur = ht[h];
				if (dd_blk_eq(fn, cur, b)) {
					if (dd_is_cold(cur) && !dd_is_cold(b)) {
						if (cur->loop > b->loop)
							b->loop = cur->loop;
						ht[h] = b;
						remap[cur->id] = b;
					} else {
						if (b->loop > cur->loop)
							cur->loop = b->loop;
						remap[b->id] = cur;
					}
					changed = 1;
					goto next_blk;
				}
			}
			ht[h] = b;
		next_blk:;
		}

		if (changed) {
			for (bi = 0; bi < nblk; bi++) {
				Blk *b = fn->rpo[bi];
				if (b->s1) {
					Blk *t = b->s1;
					while (remap[t->id])
						t = remap[t->id];
					b->s1 = t;
				}
				if (b->s2) {
					Blk *t = b->s2;
					while (remap[t->id])
						t = remap[t->id];
					b->s2 = t;
				}
				if (b->jmp.type == Jjtbl) {
					uint32_t j;
					for (j = 0; j < b->njtbl; j++) {
						Blk *t = b->jtbl[j];
						if (t) {
							while (remap[t->id])
								t = remap[t->id];
							b->jtbl[j] = t;
						}
					}
				}
			}
		}

		if (ht != stk_ht)
			free(ht);
		if (remap != stk_remap)
			free(remap);

		if (!changed)
			break;
		any = 1;
		simpljmp(fn);
		fillcfg(fn);
	}
	return any;
}

void
compact_spill_slots(Fn *fn)
{
	uint nrpo = fn->nblk;
	int merged;

	int unified_reordered;

	fuse_dead_reloads(fn);
	unified_reordered = color_spill_slots(fn);
	batch_slot_rc_dec(fn, unified_reordered);
	post_rega_copy_opt(fn);
	reuse_const_regs(fn);
	merged = merge_hlt_tails(fn);
	merged |= merge_jmp_tails(fn, nrpo);
	if (merged) {
		/* thread the emptied blocks, number the new ones in rpo */
		simpljmp(fn);
		fillcfg(fn);
	}
	if (dedup_blocks(fn, 2)) {
		if (merge_jmp_tails(fn, fn->nblk)) {
			simpljmp(fn);
			fillcfg(fn);
			dedup_blocks(fn, 1);
		}
	}
}

static int
sp_slot_load(const Ins *x, int *out_s, int *out_r, int *out_cls)
{
	int c, r;

	if ((x->op != Oload && x->op != Ocopy && x->op != Oloaduw)
	|| rtype(x->arg[0]) != RSlot || rsval(x->arg[0]) < 0
	|| !isreg(x->to))
		return 0;
	c = x->op == Oloaduw ? Kw : x->cls;
	if (c != Kw && c != Kl && c != Ks && c != Kd)
		return 0;
	r = x->to.val;
	if (KBASE(c) == 0) {
		/* Exclude arm64's trailing 3 GPR slots: FP, LR, SP. */
		if (r < T.gpr0 || r >= T.gpr0 + T.ngpr - 3)
			return 0;
	} else {
		if (r < T.fpr0 || r >= T.fpr0 + T.nfpr)
			return 0;
	}
	*out_s = rsval(x->arg[0]);
	*out_r = r;
	*out_cls = c;
	return 1;
}

static int
sp_slot_store(const Ins *x, int *out_s, int *out_cls)
{
	int c;
	Ref s, src;

	if ((x->op == Ostorew || x->op == Ostorel)
	&& rtype(x->arg[1]) == RSlot && rsval(x->arg[1]) >= 0) {
		c = x->op == Ostorel ? Kl : Kw;
		s = x->arg[1];
		src = x->arg[0];
	} else if ((x->op == Ostores || x->op == Ostored)
	&& rtype(x->arg[1]) == RSlot && rsval(x->arg[1]) >= 0) {
		c = x->op == Ostored ? Kd : Ks;
		s = x->arg[1];
		src = x->arg[0];
	} else if (x->op == Ocopy
	&& rtype(x->to) == RSlot && rsval(x->to) >= 0) {
		c = x->cls;
		if (c != Kw && c != Kl && c != Ks && c != Kd)
			return 0;
		s = x->to;
		src = x->arg[0];
	} else
		return 0;

	if (KBASE(c) == 0) {
		/* Exclude arm64's trailing 3 GPR slots: FP, LR, SP. */
		if (!((isreg(src) && src.val >= T.gpr0 && src.val < T.gpr0 + T.ngpr - 3)
		   || (rtype(src) == RCon && req(src, CON_Z))))
			return 0;
	} else {
		if (!(isreg(src) && src.val >= T.fpr0 && src.val < T.fpr0 + T.nfpr))
			return 0;
	}
	*out_s = rsval(s);
	*out_cls = c;
	return 1;
}

void
sort_slot_runs(Fn *fn)
{
	Blk *b;

	for (b = fn->start; b; b = b->link) {
		uint r, w, i, j, k, m, t;

		/* Compact dead Onop instructions that would break adjacent pairs. */
		w = 0;
		for (r = 0; r < b->nins; r++)
			if (b->ins[r].op != Onop)
				b->ins[w++] = b->ins[r];
		b->nins = w;

		/* Sort maximal contiguous pure RSlot load runs by (eff_cls, slot). */
		for (i = 0; i < b->nins; ) {
			int si, ri, ci;
			uint64_t seen_gpr = 0, seen_fpr = 0;

			if (!sp_slot_load(&b->ins[i], &si, &ri, &ci)) {
				i++;
				continue;
			}
			if (KBASE(ci) == 0)
				seen_gpr |= 1ULL << (uint)(ri - T.gpr0);
			else
				seen_fpr |= 1ULL << (uint)(ri - T.fpr0);
			j = i + 1;
			while (j < b->nins) {
				int sj, rj, cj;
				uint64_t bit;

				if (!sp_slot_load(&b->ins[j], &sj, &rj, &cj))
					break;
				if (KBASE(cj) == 0) {
					bit = 1ULL << (uint)(rj - T.gpr0);
					if (seen_gpr & bit)
						break;
					seen_gpr |= bit;
				} else {
					bit = 1ULL << (uint)(rj - T.fpr0);
					if (seen_fpr & bit)
						break;
					seen_fpr |= bit;
				}
				j++;
			}
			if (j - i >= 2) {
				for (k = i + 1; k < j; k++) {
					Ins key = b->ins[k];
					int ks, kr, kc;
					sp_slot_load(&key, &ks, &kr, &kc);
					m = k;
					while (m > i) {
						int ms, mr, mc;
						sp_slot_load(&b->ins[m - 1], &ms, &mr, &mc);
						if (mc < kc || (mc == kc && ms <= ks))
							break;
						b->ins[m] = b->ins[m - 1];
						m--;
					}
					b->ins[m] = key;
				}
			}
			i = j;
		}

		/* Sort maximal contiguous pure RSlot store runs by (eff_cls, slot),
		 * cutting the run if a later store overlaps any earlier slot range. */
		for (i = 0; i < b->nins; ) {
			int si, ci;

			if (!sp_slot_store(&b->ins[i], &si, &ci)) {
				i++;
				continue;
			}
			j = i + 1;
			while (j < b->nins && j - i < 64) {
				int sj, cj, wj, overlap = 0;

				if (!sp_slot_store(&b->ins[j], &sj, &cj))
					break;
				wj = (cj == Kl || cj == Kd) ? 2 : 1;
				for (t = i; t < j; t++) {
					int st, ct, wt;
					sp_slot_store(&b->ins[t], &st, &ct);
					wt = (ct == Kl || ct == Kd) ? 2 : 1;
					if (sj < st + wt && st < sj + wj) {
						overlap = 1;
						break;
					}
				}
				if (overlap)
					break;
				j++;
			}
			if (j - i >= 2) {
				for (k = i + 1; k < j; k++) {
					Ins key = b->ins[k];
					int ks, kc;
					sp_slot_store(&key, &ks, &kc);
					m = k;
					while (m > i) {
						int ms, mc;
						sp_slot_store(&b->ins[m - 1], &ms, &mc);
						if (mc < kc || (mc == kc && ms <= ks))
							break;
						b->ins[m] = b->ins[m - 1];
						m--;
					}
					b->ins[m] = key;
				}
			}
			i = j;
		}
	}
}
