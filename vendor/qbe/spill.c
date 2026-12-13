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

static void
color_spill_slots(Fn *fn)
{
	enum { MaxSpillSlots = 4096, MaxSlotRange = 32768 };
	int base, top, range, nsp, nwords, ncolors, color_cap;
	int off, id, u, v, w, c, s4, s8, base_aligned, total_spill, new_fn_slot;
	int high_to_low, changed;
	uint bi, k, nblk;
	Blk *b;
	Ins *i;
	Mem *m;

	uint8_t *slot_units = NULL;
	uint32_t *slot_freq = NULL;
	int *s2id = NULL;
	int *orig_s = NULL;
	uint8_t *units = NULL;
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
	uint32_t *color_freq = NULL;
	uint64_t *color_conflict = NULL;
	int *corder = NULL;
	int *color_off = NULL;
	int *new_s = NULL;

	base = fn->firstspill;
	top = fn->slot;
	nblk = fn->nblk;
	if (top <= base || nblk == 0)
		return;
	range = top - base;
	if (range > MaxSlotRange)
		return;

	slot_units = emalloc((size_t)range * sizeof *slot_units);
	slot_freq = emalloc((size_t)range * sizeof *slot_freq);
	memset(slot_units, 0, (size_t)range * sizeof *slot_units);
	memset(slot_freq, 0, (size_t)range * sizeof *slot_freq);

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

			/* Reject any RMem referencing a spill slot. */
			for (int a = 0; a < 2; a++) {
				if (rtype(i->arg[a]) == RMem) {
					m = &fn->mem[i->arg[a].val];
					if ((rtype(m->base) == RSlot && rsval(m->base) >= base)
					|| (rtype(m->index) == RSlot && rsval(m->index) >= base))
						goto bail;
				}
			}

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
				}
			} else if (i->op == Ocopy) {
				int u_sz = KWIDE(i->cls) ? 2 : 1;
				if (rtype(i->to) == RSlot && rsval(i->to) >= base) {
					if (!cs_record_slot(rsval(i->to), u_sz, bw, base, range, slot_units, slot_freq))
						goto bail;
				}
				if (rtype(i->arg[0]) == RSlot && rsval(i->arg[0]) >= base) {
					if (!cs_record_slot(rsval(i->arg[0]), u_sz, bw, base, range, slot_units, slot_freq))
						goto bail;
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
					}
				}
			}
		}
	}

	/* Check jmp.arg references (must refer to a slot whose width was already seen). */
	for (bi = 0; bi < nblk; bi++) {
		b = fn->rpo[bi];
		if (rtype(b->jmp.arg) == RSlot && rsval(b->jmp.arg) >= base) {
			uint32_t bw = b->loop > 0 ? (uint32_t)b->loop : 1U;
			off = rsval(b->jmp.arg) - base;
			if (off >= range || slot_units[off] == 0)
				goto bail;
			slot_freq[off] = cs_sat_add(slot_freq[off], bw);
		}
	}

	/* Verify disjoint intervals and assign compact slot IDs 0..nsp-1. */
	s2id = emalloc((size_t)range * sizeof *s2id);
	nsp = 0;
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
	if (nsp == 0 || nsp > MaxSpillSlots)
		goto bail;

	orig_s = emalloc((size_t)nsp * sizeof *orig_s);
	units = emalloc((size_t)nsp * sizeof *units);
	freq = emalloc((size_t)nsp * sizeof *freq);
	for (off = 0; off < range; off++) {
		id = s2id[off];
		if (id >= 0) {
			orig_s[id] = base + off;
			units[id] = slot_units[off];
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
	ncolors = 0;
	color_units = emalloc((size_t)color_cap * sizeof *color_units);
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
				uint32_t *nf = emalloc((size_t)ncap * sizeof *nf);
				uint64_t *nc = emalloc((size_t)ncap * (size_t)nwords * sizeof *nc);
				memcpy(nu, color_units, (size_t)color_cap * sizeof *nu);
				memcpy(nf, color_freq, (size_t)color_cap * sizeof *nf);
				memcpy(nc, color_conflict, (size_t)color_cap * (size_t)nwords * sizeof *nc);
				free(color_units);
				free(color_freq);
				free(color_conflict);
				color_units = nu;
				color_freq = nf;
				color_conflict = nc;
				color_cap = ncap;
			}
			chosen = ncolors++;
			color_units[chosen] = units[id];
			color_freq[chosen] = 0;
			memset(color_conflict + (size_t)chosen * (size_t)nwords, 0,
				(size_t)nwords * sizeof *color_conflict);
		}
		slot_color[id] = chosen;
		color_freq[chosen] = cs_sat_add(color_freq[chosen], freq[id]);
		{
			uint64_t *cc = color_conflict + (size_t)chosen * (size_t)nwords;
			const uint64_t *ar = adj + (size_t)id * (size_t)nwords;
			for (w = 0; w < nwords; w++)
				cc[w] |= ar[w];
		}
	}

	/* 5. Pack colors by total frequency descending into short-disp window. */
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
	free(new_s);
	free(color_off);
	free(corder);
	free(color_conflict);
	free(color_freq);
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
	free(units);
	free(orig_s);
	free(s2id);
	free(slot_freq);
	free(slot_units);
}

void
compact_spill_slots(Fn *fn)
{
	fuse_dead_reloads(fn);
	color_spill_slots(fn);
}
