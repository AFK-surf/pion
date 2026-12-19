#include "all.h"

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
	enum { MaxSpillSlots = 4096, MaxSlotRange = 32768 };
	int base, top, range, nsp, nwords, ncolors;
	int is_amd64, do_alloc, has_spill, unified_reordered = 0;
	int off, id, u, c, w, s4, s8, base_aligned, total_spill, new_fn_slot, high_to_low;
	int changed, ai;
	uint nblk, bi, k;
	int mi;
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
	uint8_t stk_bt[64], *blk_touch = NULL;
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
	has_spill = (top > base);
	do_alloc = (is_amd64 && !T.windows && !fn->vararg && fn->nalloc > 0 && base > 0 && top > 20);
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
			alloc_owner = alloc((size_t)base * sizeof *alloc_owner);
			alloc_refs = alloc((size_t)fn->nalloc * sizeof *alloc_refs);
			alloc_freq = alloc((size_t)fn->nalloc * sizeof *alloc_freq);
			memset(alloc_owner, -1, (size_t)base * sizeof *alloc_owner);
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
		return 0;

	if (has_spill) {
		slot_units = alloc((size_t)range * sizeof *slot_units);
		slot_refs = alloc((size_t)range * sizeof *slot_refs);
		slot_freq = alloc((size_t)range * sizeof *slot_freq);
	}

	blk_touch = (nblk <= 64) ? stk_bt : alloc((size_t)nblk);

	/* 1. Pre-scan all instructions and verify safety invariants. */
	for (bi = 0; bi < nblk; bi++) {
		uint32_t bw;
		uint8_t bt = 0;
		b = fn->rpo[bi];
		assert(b->id == bi);
		bw = b->loop > 0 ? (uint32_t)b->loop : 1U;
		for (k = 0; k < b->nins; k++) {
			i = &b->ins[k];
			if (i->op == Onop || i->op == Odbgloc)
				continue;
			uint r0 = rtype(i->to), r1 = rtype(i->arg[0]), r2 = rtype(i->arg[1]);
			if (r0 != RSlot && r1 != RSlot && r2 != RSlot && r1 != RMem && r2 != RMem)
				continue;

			if (r1 == RMem) {
				m = &fn->mem[i->arg[0].val];
				if (has_spill && ((rtype(m->base) == RSlot && rsval(m->base) >= base)
				|| (rtype(m->index) == RSlot && rsval(m->index) >= base)))
					return 0;
				if (do_alloc) {
					if (rtype(m->index) == RSlot && rsval(m->index) >= 0 && rsval(m->index) < base)
						do_alloc = 0;
					else if (rtype(m->base) == RSlot)
						cs_touch_alloc(m->base, bw, base, alloc_owner, alloc_refs, alloc_freq, &do_alloc);
				}
			}
			if (r2 == RMem) {
				m = &fn->mem[i->arg[1].val];
				if (has_spill && ((rtype(m->base) == RSlot && rsval(m->base) >= base)
				|| (rtype(m->index) == RSlot && rsval(m->index) >= base)))
					return 0;
				if (do_alloc) {
					if (rtype(m->index) == RSlot && rsval(m->index) >= 0 && rsval(m->index) < base)
						do_alloc = 0;
					else if (rtype(m->base) == RSlot)
						cs_touch_alloc(m->base, bw, base, alloc_owner, alloc_refs, alloc_freq, &do_alloc);
				}
			}
			if (r0 != RSlot && r1 != RSlot && r2 != RSlot)
				continue;

			if (do_alloc) {
				if (r0 == RSlot && rsval(i->to) < base) {
					bt |= 2;
					cs_touch_alloc(i->to, bw, base, alloc_owner, alloc_refs, alloc_freq, &do_alloc);
				}
				if (r1 == RSlot && rsval(i->arg[0]) < base) {
					bt |= 2;
					cs_touch_alloc(i->arg[0], bw, base, alloc_owner, alloc_refs, alloc_freq, &do_alloc);
				}
				if (r2 == RSlot && rsval(i->arg[1]) < base) {
					bt |= 2;
					cs_touch_alloc(i->arg[1], bw, base, alloc_owner, alloc_refs, alloc_freq, &do_alloc);
				}
			}

			if (!has_spill)
				continue;

			if (i->op == Oaddr || i->op == Oblit0 || i->op == Oblit1
			|| i->op == Osalloc || i->op == Oswap) {
				if ((r0 == RSlot && rsval(i->to) >= base)
				|| (r1 == RSlot && rsval(i->arg[0]) >= base)
				|| (r2 == RSlot && rsval(i->arg[1]) >= base))
					return 0;
				continue;
			}

			if (isstore(i->op)) {
				int sz = storesz(i);
				int u_sz = (sz == 8) ? 2 : (sz == 4 ? 1 : 0);
				if ((r0 == RSlot && rsval(i->to) >= base)
				|| (r1 == RSlot && rsval(i->arg[0]) >= base))
					return 0;
				if (r2 == RSlot && rsval(i->arg[1]) >= base) {
					bt |= 1;
					if (!cs_record_slot(rsval(i->arg[1]), u_sz, bw, base, range, slot_units, slot_freq))
						return 0;
					slot_refs[rsval(i->arg[1]) - base] = cs_sat_add(slot_refs[rsval(i->arg[1]) - base], 1U);
				}
			} else if (isload(i->op)) {
				int sz = loadsz(i);
				int u_sz = (sz == 8) ? 2 : (sz == 4 ? 1 : 0);
				if ((r0 == RSlot && rsval(i->to) >= base)
				|| (r2 == RSlot && rsval(i->arg[1]) >= base))
					return 0;
				if (r1 == RSlot && rsval(i->arg[0]) >= base) {
					bt |= 1;
					if (!cs_record_slot(rsval(i->arg[0]), u_sz, bw, base, range, slot_units, slot_freq))
						return 0;
					slot_refs[rsval(i->arg[0]) - base] = cs_sat_add(slot_refs[rsval(i->arg[0]) - base], 1U);
				}
			} else if (i->op == Ocopy) {
				int u_sz = KWIDE(i->cls) ? 2 : 1;
				if (r0 == RSlot && rsval(i->to) >= base) {
					bt |= 1;
					if (!cs_record_slot(rsval(i->to), u_sz, bw, base, range, slot_units, slot_freq))
						return 0;
					slot_refs[rsval(i->to) - base] = cs_sat_add(slot_refs[rsval(i->to) - base], 1U);
				}
				if (r1 == RSlot && rsval(i->arg[0]) >= base) {
					bt |= 1;
					if (!cs_record_slot(rsval(i->arg[0]), u_sz, bw, base, range, slot_units, slot_freq))
						return 0;
					slot_refs[rsval(i->arg[0]) - base] = cs_sat_add(slot_refs[rsval(i->arg[0]) - base], 1U);
				}
				if (r2 == RSlot && rsval(i->arg[1]) >= base)
					return 0;
			} else {
				if (r0 == RSlot && rsval(i->to) >= base)
					return 0;
				for (int a = 0; a < 2; a++) {
					if (rtype(i->arg[a]) == RSlot && rsval(i->arg[a]) >= base) {
						int ac = argcls(i, a);
						int u_sz;
						bt |= 1;
						if (ac < Kw || ac > Kd)
							return 0;
						u_sz = KWIDE(ac) ? 2 : 1;
						if (!cs_record_slot(rsval(i->arg[a]), u_sz, bw, base, range, slot_units, slot_freq))
							return 0;
						slot_refs[rsval(i->arg[a]) - base] = cs_sat_add(slot_refs[rsval(i->arg[a]) - base], 1U);
					}
				}
			}
		}
		if (rtype(b->jmp.arg) == RSlot) {
			int js = rsval(b->jmp.arg);
			if (do_alloc && js < base) {
				bt |= 2;
				cs_touch_alloc(b->jmp.arg, bw, base, alloc_owner, alloc_refs, alloc_freq, &do_alloc);
			}
			if (has_spill && js >= base)
				bt |= 1;
		}
		blk_touch[bi] = bt;
	}

	if (has_spill) {
		for (bi = 0; bi < nblk; bi++) {
			if (!(blk_touch[bi] & 1))
				continue;
			b = fn->rpo[bi];
			if (rtype(b->jmp.arg) == RSlot && rsval(b->jmp.arg) >= base) {
				uint32_t bw = b->loop > 0 ? (uint32_t)b->loop : 1U;
				off = rsval(b->jmp.arg) - base;
				if (off >= range || slot_units[off] == 0)
					return 0;
				slot_refs[off] = cs_sat_add(slot_refs[off], 1U);
				slot_freq[off] = cs_sat_add(slot_freq[off], bw);
			}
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
		s2id = alloc((size_t)range * sizeof *s2id);
		memset(s2id, -1, (size_t)range * sizeof *s2id);
		for (off = 0; off < range; off++) {
			if (slot_units[off] == 0)
				continue;
			if (slot_units[off] == 2) {
				if (off + 1 >= range || slot_units[off + 1] != 0)
					return 0;
			}
			s2id[off] = nsp++;
		}
		if (nsp > MaxSpillSlots)
			return 0;
		if (nsp == 0 && (!do_alloc || fn->nalloc <= 1 || base <= 32))
			return 0;
	} else if (!do_alloc) {
		return 0;
	}

	if (nsp > 0) {
		orig_s = alloc((size_t)nsp * sizeof *orig_s);
		units = alloc((size_t)nsp * sizeof *units);
		refs = alloc((size_t)nsp * sizeof *refs);
		freq = alloc((size_t)nsp * sizeof *freq);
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
		if (nblk > 1) {
			static uint64_t *cs_sc_bs;
			static size_t cs_sc_bs_cap;
			size_t bw_tot = (size_t)nblk * (size_t)nwords;
			size_t need_u64 = bw_tot * 4;
			if (need_u64 > cs_sc_bs_cap) {
				size_t nc = cs_sc_bs_cap ? cs_sc_bs_cap : 1024;
				while (nc < need_u64) nc *= 2;
				cs_sc_bs = realloc(cs_sc_bs, nc * sizeof *cs_sc_bs);
				if (!cs_sc_bs) die("color_spill_slots, out of memory");
				cs_sc_bs_cap = nc;
			}
			memset(cs_sc_bs, 0, need_u64 * sizeof *cs_sc_bs);
			use_bs = cs_sc_bs;
			def_bs = cs_sc_bs + bw_tot;
			in_bs  = cs_sc_bs + bw_tot * 2;
			out_bs = cs_sc_bs + bw_tot * 3;

			if (nwords == 1) {
				for (bi = 0; bi < nblk; bi++) {
					if (!(blk_touch[bi] & 1))
						continue;
					uint64_t ub = 0, db = 0;
					b = fn->rpo[bi];
					for (k = 0; k < b->nins; k++) {
						int d = -1;
						i = &b->ins[k];
						if (i->op == Onop || i->op == Odbgloc)
							continue;
						uint r0 = rtype(i->to), r1 = rtype(i->arg[0]), r2 = rtype(i->arg[1]);
						if (r0 != RSlot && r1 != RSlot && r2 != RSlot)
							continue;
						if (r1 == RSlot && rsval(i->arg[0]) >= base) {
							u = s2id[rsval(i->arg[0]) - base];
							ub |= (1ULL << u) & ~db;
						}
						if (!isstore(i->op) && r2 == RSlot && rsval(i->arg[1]) >= base) {
							u = s2id[rsval(i->arg[1]) - base];
							ub |= (1ULL << u) & ~db;
						}
						if (isstore(i->op) && r2 == RSlot && rsval(i->arg[1]) >= base
						&& !req(i->arg[0], i->arg[1])) {
							int cand = s2id[rsval(i->arg[1]) - base];
							if (storesz(i) == (int)units[cand] * 4)
								d = cand;
						} else if (i->op == Ocopy && r0 == RSlot && rsval(i->to) >= base
						&& !req(i->arg[0], i->to)) {
							int cand = s2id[rsval(i->to) - base];
							if ((KWIDE(i->cls) ? 2 : 1) == (int)units[cand])
								d = cand;
						}
						if (d >= 0)
							db |= 1ULL << d;
					}
					if (rtype(b->jmp.arg) == RSlot && rsval(b->jmp.arg) >= base) {
						u = s2id[rsval(b->jmp.arg) - base];
						ub |= (1ULL << u) & ~db;
					}
					use_bs[bi] = ub;
					def_bs[bi] = db;
				}
				do {
					changed = 0;
					for (bi = nblk; bi > 0; ) {
						uint64_t o = 0, ni;
						bi--;
						b = fn->rpo[bi];
						if (b->s1) o |= in_bs[b->s1->id];
						if (b->s2) o |= in_bs[b->s2->id];
						if (b->jmp.type == Jjtbl) {
							for (uint32_t jk = 0; jk < b->njtbl; jk++)
								o |= in_bs[b->jtbl[jk]->id];
						}
						out_bs[bi] = o;
						ni = use_bs[bi] | (o & ~def_bs[bi]);
						if (ni != in_bs[bi]) {
							in_bs[bi] = ni;
							changed = 1;
						}
					}
				} while (changed);
			} else {
				int *u_lo = alloc((size_t)nblk * sizeof *u_lo);
				int *u_hi = alloc((size_t)nblk * sizeof *u_hi);
				int *in_lo = alloc((size_t)nblk * sizeof *in_lo);
				int *in_hi = alloc((size_t)nblk * sizeof *in_hi);
				for (bi = 0; bi < nblk; bi++) {
					u_lo[bi] = nwords;
					u_hi[bi] = -1;
					in_lo[bi] = nwords;
					in_hi[bi] = -1;
				}
				for (bi = 0; bi < nblk; bi++) {
					if (!(blk_touch[bi] & 1))
						continue;
					uint64_t *ub = use_bs + (size_t)bi * (size_t)nwords;
					uint64_t *db = def_bs + (size_t)bi * (size_t)nwords;
					int ulo = nwords, uhi = -1;
					b = fn->rpo[bi];
					for (k = 0; k < b->nins; k++) {
						int d = -1;
						i = &b->ins[k];
						if (i->op == Onop || i->op == Odbgloc)
							continue;
						uint r0 = rtype(i->to), r1 = rtype(i->arg[0]), r2 = rtype(i->arg[1]);
						if (r0 != RSlot && r1 != RSlot && r2 != RSlot)
							continue;
						if (r1 == RSlot && rsval(i->arg[0]) >= base) {
							u = s2id[rsval(i->arg[0]) - base];
							int wd = u / 64;
							if (!(db[wd] & (1ULL << (u % 64)))) {
								ub[wd] |= 1ULL << (u % 64);
								if (wd < ulo) ulo = wd;
								if (wd > uhi) uhi = wd;
							}
						}
						if (!isstore(i->op) && r2 == RSlot && rsval(i->arg[1]) >= base) {
							u = s2id[rsval(i->arg[1]) - base];
							int wd = u / 64;
							if (!(db[wd] & (1ULL << (u % 64)))) {
								ub[wd] |= 1ULL << (u % 64);
								if (wd < ulo) ulo = wd;
								if (wd > uhi) uhi = wd;
							}
						}
						if (isstore(i->op) && r2 == RSlot && rsval(i->arg[1]) >= base
						&& !req(i->arg[0], i->arg[1])) {
							int cand = s2id[rsval(i->arg[1]) - base];
							if (storesz(i) == (int)units[cand] * 4)
								d = cand;
						} else if (i->op == Ocopy && r0 == RSlot && rsval(i->to) >= base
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
						int wd = u / 64;
						if (!(db[wd] & (1ULL << (u % 64)))) {
							ub[wd] |= 1ULL << (u % 64);
							if (wd < ulo) ulo = wd;
							if (wd > uhi) uhi = wd;
						}
					}
					u_lo[bi] = ulo;
					u_hi[bi] = uhi;
				}
				do {
					changed = 0;
					for (bi = nblk; bi > 0; ) {
						uint64_t *ob, *ib, *ub, *db;
						int lo, hi;
						bi--;
						b = fn->rpo[bi];
						ob = out_bs + (size_t)bi * (size_t)nwords;
						ib = in_bs + (size_t)bi * (size_t)nwords;
						ub = use_bs + (size_t)bi * (size_t)nwords;
						db = def_bs + (size_t)bi * (size_t)nwords;
						lo = u_lo[bi];
						hi = u_hi[bi];
						if (b->s1) {
							uint sid = b->s1->id;
							int slo = in_lo[sid], shi = in_hi[sid];
							if (slo <= shi) {
								const uint64_t *si = in_bs + (size_t)sid * (size_t)nwords;
								for (w = slo; w <= shi; w++) ob[w] |= si[w];
								if (slo < lo) lo = slo;
								if (shi > hi) hi = shi;
							}
						}
						if (b->s2) {
							uint sid = b->s2->id;
							int slo = in_lo[sid], shi = in_hi[sid];
							if (slo <= shi) {
								const uint64_t *si = in_bs + (size_t)sid * (size_t)nwords;
								for (w = slo; w <= shi; w++) ob[w] |= si[w];
								if (slo < lo) lo = slo;
								if (shi > hi) hi = shi;
							}
						}
						if (b->jmp.type == Jjtbl) {
							for (uint32_t jk = 0; jk < b->njtbl; jk++) {
								uint sid = b->jtbl[jk]->id;
								int slo = in_lo[sid], shi = in_hi[sid];
								if (slo <= shi) {
									const uint64_t *si = in_bs + (size_t)sid * (size_t)nwords;
									for (w = slo; w <= shi; w++) ob[w] |= si[w];
									if (slo < lo) lo = slo;
									if (shi > hi) hi = shi;
								}
							}
						}
						if (lo <= hi) {
							int ilo = in_lo[bi], ihi = in_hi[bi];
							for (w = lo; w <= hi; w++) {
								uint64_t ni = ub[w] | (ob[w] & ~db[w]);
								if (ni != ib[w]) {
									ib[w] = ni;
									if (w < ilo) ilo = w;
									if (w > ihi) ihi = w;
									changed = 1;
								}
							}
							in_lo[bi] = ilo;
							in_hi[bi] = ihi;
						}
					}
				} while (changed);
			}
		}

		/* 3. Build symmetric interference graph. */
		static uint64_t *cs_sc_adj;
		static size_t cs_sc_adj_cap;
		size_t adj_need = (size_t)nsp * (size_t)nwords * 2;
		if (adj_need > cs_sc_adj_cap) {
			size_t nc = cs_sc_adj_cap ? cs_sc_adj_cap : 1024;
			while (nc < adj_need) nc *= 2;
			cs_sc_adj = realloc(cs_sc_adj, nc * sizeof *cs_sc_adj);
			if (!cs_sc_adj) die("color_spill_slots, out of memory");
			cs_sc_adj_cap = nc;
		}
		memset(cs_sc_adj, 0, adj_need * sizeof *cs_sc_adj);
		adj = cs_sc_adj;
		if (nwords == 1) {
			for (bi = 0; bi < nblk; bi++) {
				if (!(blk_touch[bi] & 1))
					continue;
				uint64_t lv = out_bs ? out_bs[bi] : 0;
				b = fn->rpo[bi];
				if (rtype(b->jmp.arg) == RSlot && rsval(b->jmp.arg) >= base) {
					u = s2id[rsval(b->jmp.arg) - base];
					lv |= 1ULL << u;
				}
				for (k = b->nins; k > 0; ) {
					int d = -1, full_kill = 0;
					k--;
					i = &b->ins[k];
					if (i->op == Onop || i->op == Odbgloc)
						continue;
					uint r0 = rtype(i->to), r1 = rtype(i->arg[0]), r2 = rtype(i->arg[1]);
					if (r0 != RSlot && r1 != RSlot && r2 != RSlot)
						continue;
					if (isstore(i->op) && r2 == RSlot && rsval(i->arg[1]) >= base) {
						d = s2id[rsval(i->arg[1]) - base];
						full_kill = (storesz(i) == (int)units[d] * 4);
					} else if (i->op == Ocopy && r0 == RSlot && rsval(i->to) >= base) {
						d = s2id[rsval(i->to) - base];
						full_kill = ((KWIDE(i->cls) ? 2 : 1) == (int)units[d]);
					}
					if (d >= 0) {
						adj[d] |= lv;
						if (full_kill)
							lv &= ~(1ULL << d);
						else
							lv |= 1ULL << d;
					}
					if (r1 == RSlot && rsval(i->arg[0]) >= base)
						lv |= 1ULL << s2id[rsval(i->arg[0]) - base];
					if (!isstore(i->op) && r2 == RSlot && rsval(i->arg[1]) >= base)
						lv |= 1ULL << s2id[rsval(i->arg[1]) - base];
				}
			}
			for (id = 0; id < nsp; id++) {
				uint64_t row = adj[id] & ~(1ULL << id);
				adj[id] = row;
				while (row) {
					int v = bs_firstbit(row);
					adj[v] |= 1ULL << id;
					row &= row - 1;
				}
			}
		} else {
			live = alloc((size_t)nwords * sizeof *live);
			for (bi = 0; bi < nblk; bi++) {
				if (!(blk_touch[bi] & 1))
					continue;
				b = fn->rpo[bi];
				if (out_bs)
					memcpy(live, out_bs + (size_t)bi * (size_t)nwords, (size_t)nwords * sizeof *live);
				else
					memset(live, 0, (size_t)nwords * sizeof *live);
				if (rtype(b->jmp.arg) == RSlot && rsval(b->jmp.arg) >= base) {
					u = s2id[rsval(b->jmp.arg) - base];
					live[u / 64] |= 1ULL << (u % 64);
				}
				for (k = b->nins; k > 0; ) {
					int d = -1, full_kill = 0;
					k--;
					i = &b->ins[k];
					if (i->op == Onop || i->op == Odbgloc)
						continue;
					uint r0 = rtype(i->to), r1 = rtype(i->arg[0]), r2 = rtype(i->arg[1]);
					if (r0 != RSlot && r1 != RSlot && r2 != RSlot)
						continue;
					if (isstore(i->op) && r2 == RSlot && rsval(i->arg[1]) >= base) {
						d = s2id[rsval(i->arg[1]) - base];
						full_kill = (storesz(i) == (int)units[d] * 4);
					} else if (i->op == Ocopy && r0 == RSlot && rsval(i->to) >= base) {
						d = s2id[rsval(i->to) - base];
						full_kill = ((KWIDE(i->cls) ? 2 : 1) == (int)units[d]);
					}
					if (d >= 0) {
						cs_add_conflict(adj, nwords, d, live);
						if (full_kill)
							live[d / 64] &= ~(1ULL << (d % 64));
						else
							live[d / 64] |= 1ULL << (d % 64);
					}
					if (r1 == RSlot && rsval(i->arg[0]) >= base) {
						u = s2id[rsval(i->arg[0]) - base];
						live[u / 64] |= 1ULL << (u % 64);
					}
					if (!isstore(i->op) && r2 == RSlot && rsval(i->arg[1]) >= base) {
						u = s2id[rsval(i->arg[1]) - base];
						live[u / 64] |= 1ULL << (u % 64);
					}
				}
			}
			for (id = 0; id < nsp; id++) {
				uint64_t *row = adj + (size_t)id * (size_t)nwords;
				row[id / 64] &= ~(1ULL << (id % 64));
				for (w = 0; w < nwords; w++) {
					uint64_t bits_w = row[w];
					while (bits_w) {
						int bit = bs_firstbit(bits_w);
						int v = w * 64 + bit;
						adj[(size_t)v * (size_t)nwords + (size_t)(id / 64)] |= 1ULL << (id % 64);
						bits_w &= bits_w - 1;
					}
				}
			}
		}

		/* 4. Greedy coloring ordered by (freq desc, units desc, orig_s asc). */
		order = alloc((size_t)nsp * sizeof *order);
		slot_color = alloc((size_t)nsp * sizeof *slot_color);
		for (id = 0; id < nsp; id++)
			order[id] = id;
		cs_sort_freq = freq;
		cs_sort_units = units;
		cs_sort_tie = orig_s;
		if (nsp > 1)
			qsort(order, (size_t)nsp, sizeof order[0], cs_cmp_desc);

		color_units = alloc((size_t)nsp * sizeof *color_units);
		color_refs = alloc((size_t)nsp * sizeof *color_refs);
		color_freq = alloc((size_t)nsp * sizeof *color_freq);
		color_conflict = cs_sc_adj + (size_t)nsp * (size_t)nwords;

		if (nwords == 1) {
			for (int oi = 0; oi < nsp; oi++) {
				int chosen = -1;
				uint64_t id_bit;
				id = order[oi];
				id_bit = 1ULL << id;
				for (c = 0; c < ncolors; c++) {
					if (color_units[c] != units[id])
						continue;
					if ((color_conflict[c] & id_bit) == 0) {
						chosen = c;
						break;
					}
				}
				if (chosen < 0) {
					chosen = ncolors++;
					color_units[chosen] = units[id];
				}
				slot_color[id] = chosen;
				color_refs[chosen] = cs_sat_add(color_refs[chosen], refs[id]);
				color_freq[chosen] = cs_sat_add(color_freq[chosen], freq[id]);
				color_conflict[chosen] |= adj[id];
			}
		} else {
			for (int oi = 0; oi < nsp; oi++) {
				int chosen = -1;
				id = order[oi];
				for (c = 0; c < ncolors; c++) {
					if (color_units[c] != units[id])
						continue;
					if ((color_conflict[(size_t)c * (size_t)nwords + (size_t)(id / 64)]
					& (1ULL << (id % 64))) == 0) {
						chosen = c;
						break;
					}
				}
				if (chosen < 0) {
					chosen = ncolors++;
					color_units[chosen] = units[id];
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
	}

	/* 5. Pack slots by density/frequency descending into short-disp window. */
	if (do_alloc) {
		int nitems = fn->nalloc + ncolors;
		int total_units, idx;

		items = alloc((size_t)nitems * sizeof *items);
		item_off = alloc((size_t)nitems * sizeof *item_off);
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
			return 0;

		high_to_low = (!T.windows && (!fn->leaf || fn->dynalloc));
		new_alloc_s = alloc((size_t)fn->nalloc * sizeof *new_alloc_s);
		if (ncolors > 0)
			color_off = alloc((size_t)ncolors * sizeof *color_off);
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
			new_s = alloc((size_t)nsp * sizeof *new_s);
			for (id = 0; id < nsp; id++)
				new_s[id] = color_off[slot_color[id]];
		}

		for (bi = 0; bi < nblk; bi++) {
			if (!(blk_touch[bi] & 3))
				continue;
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
				if (rtype(i->arg[0]) == RSlot) {
					int s = rsval(i->arg[0]);
					if (s >= base)
						i->arg[0] = SLOT(new_s[s2id[s - base]]);
					else if (s >= 0)
						i->arg[0] = SLOT(new_alloc_s[alloc_owner[s]]);
				}
				if (rtype(i->arg[1]) == RSlot) {
					int s = rsval(i->arg[1]);
					if (s >= base)
						i->arg[1] = SLOT(new_s[s2id[s - base]]);
					else if (s >= 0)
						i->arg[1] = SLOT(new_alloc_s[alloc_owner[s]]);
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
		return unified_reordered;
	}

	corder = alloc((size_t)ncolors * sizeof *corder);
	color_off = alloc((size_t)ncolors * sizeof *color_off);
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
		return 0;

	high_to_low = 0;
	if (strncmp(T.name, "rv64", 4) == 0) {
		high_to_low = 1;
	} else if (!T.windows && strncmp(T.name, "amd64", 5) == 0) {
		if (!fn->leaf || fn->vararg || fn->dynalloc)
			high_to_low = 1;
	}

	new_s = alloc((size_t)nsp * sizeof *new_s);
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

	for (bi = 0; bi < nblk; bi++) {
		if (!(blk_touch[bi] & 1))
			continue;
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

	if (fn->leaf || fn->slot < 6 || fn->nblk == 0 || pion_is_startup_sym(fn->name))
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
	{ int has_rc = 0; for (int ci = 0; ci < fn->ncon; ci++) { const Con *c = &fn->con[ci]; if (c->type == CAddr && (c->sym.type & ~SExt) == SGlo && c->bits.i == 0 && c->sym.id == rc_dec_id) { has_rc = 1; break; } } if (!has_rc) return; }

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

			{ const Ins *i0 = &b->ins[r]; if ((i0->op != Oload && i0->op != Ocopy) || i0->cls != Kl || !req(i0->to, TMP(arg0)) || rtype(i0->arg[0]) != RSlot || !bsr_match_pair(fn, b, r, arg0, rc_dec_id, unified_reordered, &next_pos, &s_val, &call_idx)) { if (w != r) b->ins[w] = b->ins[r]; w++; r++; continue; } }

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
 * Fused post-rega physical-register copy opt + constant/symbol register reuse.
 * ========================================================================= */

extern int arm64_logimm(uint64_t, int);

typedef struct CrVal CrVal;
struct CrVal {
	Sym sym;
	int64_t bits;
	uchar cls;   /* Kw or Kl */
	uchar type;  /* CBits or CAddr */
};

enum {
	CrGprMax = 32,
	PrStkBlk = 32,
	PRF_BARRIER    = 1 << 0,
	PRF_SIMPLE     = 1 << 1,
	PRF_SAFE_WRITE = 1 << 2,
	PRF_BWD_OK     = 1 << 3,
	BF_NOP         = 1 << 0,
	BF_REG_COPY    = 1 << 1,
};

static uint8_t pr_flags_x64[NOp];
static uint8_t pr_flags_a64[NOp];
static int pr_flags_inited;

static void
pr_init_flags(void)
{
	if (pr_flags_inited)
		return;
	for (int op = 0; op < NOp; op++) {
		uint8_t fx = 0, fa = 0;
		int base_safe = (op == Onop || op == Odbgloc || op == Ocopy || op == Oaddr
			|| INRANGE(op, Oadd, Obswap)
			|| op == Osmulh || op == Oumulh || op == Octz || op == Oclz
			|| op == Ofloor || op == Oceil || op == Otrunc
			|| op == Oxcmp || op == Oxtest || op == Oxbsf || op == Oxbsr
			|| op == Oacmp || op == Oacmn || op == Oatst || op == Oafcmp
			|| isload(op) || isstore(op)
			|| INRANGE(op, Oextsb, Ocast)
			|| INRANGE(op, Oflag, Oflag1)
			|| INRANGE(op, Oxsel, Oxsel1));

		if (op == Ocall || op == Oswap || op == Oblit0 || op == Oblit1 || op == Osalloc) {
			fx |= PRF_BARRIER;
			fa |= PRF_BARRIER;
		}
		if (op == Osign || op == Oxmul || op == Oximul || op == Oxdiv || op == Oxidiv
		|| op == Odiv || op == Orem || op == Oudiv || op == Ourem) {
			fx |= PRF_BARRIER;
		}

		if (base_safe && !(fx & PRF_BARRIER)) {
			fx |= PRF_SAFE_WRITE;
			if (!INRANGE(op, Oxsel, Oxsel1)
			&& op != Oshl && op != Oshr && op != Osar && op != Oror)
				fx |= PRF_SIMPLE;
		}
		if (base_safe && !(fa & PRF_BARRIER)) {
			fa |= PRF_SAFE_WRITE | PRF_SIMPLE;
		}

		if (isload(op) || op == Oaddr || op == Ocopy
		|| INRANGE(op, Oextsb, Ocast) || INRANGE(op, Oflag, Oflag1))
			fx |= PRF_BWD_OK;

		if (isload(op) || op == Oaddr || op == Ocopy
		|| op == Oadd || op == Osub || op == Oneg
		|| op == Omul || op == Osqrt || op == Obswap
		|| op == Oand || op == Oor || op == Oxor
		|| op == Oshl || op == Oshr || op == Osar || op == Oror
		|| op == Odiv || op == Oudiv || op == Orem || op == Ourem
		|| INRANGE(op, Oextsb, Ocast)
		|| INRANGE(op, Oflag, Oflag1)
		|| INRANGE(op, Oxsel, Oxsel1))
			fa |= PRF_BWD_OK;

		pr_flags_x64[op] = fx;
		pr_flags_a64[op] = fa;
	}
	pr_flags_inited = 1;
}

static inline int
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

static inline int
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

static inline int
cr_find_reg(const CrVal *rv, int gpr0, bits valid_mask, int exclude_reg,
	int type, Sym sym, int64_t bits_val, int match_sz)
{
	bits m = exclude_reg >= 0 ? (valid_mask & ~BIT(exclude_reg)) : valid_mask;

	while (m) {
		int r = bs_firstbit(m);
		const CrVal *v = &rv[r - gpr0];
		m &= m - 1;
		if (v->type != type)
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

static inline bits
pr_arg_reads(const Fn *fn, const Ins *i)
{
	bits m = 0;
	Ref a0 = i->arg[0], a1 = i->arg[1];

	if (isreg(a0))
		m |= BIT(a0.val);
	else if (rtype(a0) == RMem) {
		const Mem *mem = &fn->mem[a0.val];
		if (isreg(mem->base)) m |= BIT(mem->base.val);
		if (isreg(mem->index)) m |= BIT(mem->index.val);
	}
	if (isreg(a1))
		m |= BIT(a1.val);
	else if (rtype(a1) == RMem) {
		const Mem *mem = &fn->mem[a1.val];
		if (isreg(mem->base)) m |= BIT(mem->base.val);
		if (isreg(mem->index)) m |= BIT(mem->index.val);
	}
	return m;
}

static bits
pr_ins_reads_slow(const Fn *fn, const Ins *i, int is_amd64, bits all_regs)
{
	bits m = pr_arg_reads(fn, i);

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
	if (i->op == Osalloc)
		return m;
	if (is_amd64) {
		if (INRANGE(i->op, Oxsel, Oxsel1)) {
			if (isreg(i->to))
				m |= BIT(i->to.val);
			return m;
		}
		if (i->op == Oshl || i->op == Oshr || i->op == Osar || i->op == Oror)
			return rtype(i->arg[1]) == RCon ? m : all_regs;
	}
	return all_regs;
}

static bits
pr_ins_may_write_slow(const Fn *fn, const Ins *i, int fn_has_tls, uint8_t f, bits call_clob, bits all_regs)
{
	bits m;

	if (i->op == Ocall)
		return (rtype(i->arg[1]) == RCall)
			? (call_clob | T.retregs(i->arg[1], 0))
			: all_regs;
	if (i->op == Oswap) {
		m = 0;
		if (isreg(i->arg[0])) m |= BIT(i->arg[0].val);
		if (isreg(i->arg[1])) m |= BIT(i->arg[1].val);
		return m;
	}
	if (i->op == Osalloc)
		return (isreg(i->to) ? BIT(i->to.val) : 0) | call_clob;
	if (!(f & PRF_SAFE_WRITE))
		return all_regs;
	m = isreg(i->to) ? BIT(i->to.val) : 0;
	if (fn_has_tls && (cr_ref_is_tls(fn, i->arg[0]) || cr_ref_is_tls(fn, i->arg[1])))
		m |= call_clob;
	return m;
}

static inline bits
pr_ins_must_kill(const Ins *i, uint8_t f)
{
	if (!isreg(i->to))
		return 0;
	if (f & PRF_SIMPLE)
		return (i->op == Ocopy && req(i->to, i->arg[0])) ? 0 : BIT(i->to.val);
	if (i->op == Oswap || i->op == Ocall || i->op == Oblit0 || i->op == Oblit1)
		return 0;
	if (INRANGE(i->op, Oxsel, Oxsel1))
		return 0;
	if (i->op == Ocopy && req(i->to, i->arg[0]))
		return 0;
	return BIT(i->to.val);
}

static inline int
pr_bwd_op_ok(const Ins *p, int rB, int is_amd64, const uint8_t *opf)
{
	if (!(opf[p->op] & PRF_BWD_OK))
		return 0;
	if (is_amd64) {
		if (req(p->arg[0], p->to) || req(p->arg[1], p->to)
		|| req(p->arg[0], TMP(rB)) || req(p->arg[1], TMP(rB)))
			return 0;
	}
	return 1;
}

static void
post_rega_copy_opt(Fn *fn)
{
	int is_amd64 = strncmp(T.name, "amd64", 5) == 0;
	int is_arm64 = strncmp(T.name, "arm64", 5) == 0;
	const uint8_t *opf;
	bits forbidden, all_regs, call_clob, gpr_mask, cr_rsave_mask;
	int gpr0, r_end, ngpr, fn_has_tls = 0, any_reg_copy = 0, any_nop = 0;
	uint nblk = fn->nblk;
	size_t stride;
	static int8_t *pr_sc_src;
	static uint8_t *pr_sc_cls;
	static CrVal *pr_sc_rv;
	static size_t pr_sc_cap, pr_sc_rv_cap;
	bits stk_has[PrStkBlk], stk_rv_valid[PrStkBlk];
	bits stk_in[PrStkBlk], stk_out[PrStkBlk], stk_gen[PrStkBlk], stk_kill[PrStkBlk], stk_jmp[PrStkBlk];
	uint8_t stk_bf[PrStkBlk];
	uint stk_fc[PrStkBlk], *first_copy;
	bits *cfg_has = NULL, *blk_rv_valid = NULL;
	int8_t *cfg_src = NULL;
	uint8_t *cfg_cls = NULL;
	CrVal *rv_out = NULL;
	bits *in, *out, *bgen, *bkill, *bjmp;
	uint8_t *blk_flags;
	int converged;

	if ((!is_amd64 && !is_arm64) || nblk == 0)
		return;
	if (T.gpr0 + T.ngpr > 64 || T.fpr0 + T.nfpr > 64)
		return;

	pr_init_flags();
	opf = is_amd64 ? pr_flags_x64 : pr_flags_a64;

	for (int ci = 0; ci < fn->ncon; ci++) {
		const Con *c = &fn->con[ci];
		if (c->type == CAddr && (c->sym.type & SThr)) {
			fn_has_tls = 1;
			break;
		}
	}
	if (!fn_has_tls) {
		for (int mi = 0; mi < fn->nmem; mi++) {
			const Con *c = &fn->mem[mi].offset;
			if (c->type == CAddr && (c->sym.type & SThr)) {
				fn_has_tls = 1;
				break;
			}
		}
	}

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

	gpr0 = T.gpr0;
	r_end = gpr0 + T.ngpr;
	if (r_end > Tmp0)
		r_end = Tmp0;
	ngpr = r_end - gpr0;
	assert(ngpr > 0 && ngpr <= CrGprMax);
	stride = (size_t)ngpr;
	gpr_mask = 0;
	for (int r = gpr0; r < r_end; r++) {
		if (!(forbidden & BIT(r)))
			gpr_mask |= BIT(r);
	}
	cr_rsave_mask = call_clob & gpr_mask;

	if (nblk <= PrStkBlk) {
		blk_flags = stk_bf;
		first_copy = stk_fc;
		memset(blk_flags, 0, (size_t)nblk);
		bgen = stk_gen;
		bkill = stk_kill;
		bjmp = stk_jmp;
	} else {
		blk_flags = alloc((size_t)nblk);
		first_copy = alloc((size_t)nblk * sizeof(*first_copy));
		bgen = alloc((size_t)nblk * sizeof(*bgen));
		bkill = alloc((size_t)nblk * sizeof(*bkill));
		bjmp = alloc((size_t)nblk * sizeof(*bjmp));
	}

	if (nblk > 1) {
		if (nblk <= PrStkBlk) {
			cfg_has = stk_has;
			blk_rv_valid = stk_rv_valid;
		} else {
			cfg_has = alloc((size_t)nblk * sizeof(*cfg_has));
			blk_rv_valid = alloc((size_t)nblk * sizeof(*blk_rv_valid));
		}
		if ((size_t)nblk > pr_sc_cap) {
			size_t nc = pr_sc_cap ? pr_sc_cap : 64;
			while (nc < (size_t)nblk) nc *= 2;
			pr_sc_src = realloc(pr_sc_src, nc * 64 * sizeof(*pr_sc_src));
			pr_sc_cls = realloc(pr_sc_cls, nc * 64 * sizeof(*pr_sc_cls));
			if (!pr_sc_src || !pr_sc_cls)
				die("post_rega_copy_opt, out of memory");
			pr_sc_cap = nc;
		}
		if ((size_t)nblk * stride > pr_sc_rv_cap) {
			size_t nc = pr_sc_rv_cap ? pr_sc_rv_cap : 64 * (size_t)CrGprMax;
			while (nc < (size_t)nblk * stride) nc *= 2;
			pr_sc_rv = realloc(pr_sc_rv, nc * sizeof(*pr_sc_rv));
			if (!pr_sc_rv)
				die("post_rega_copy_opt, out of memory");
			pr_sc_rv_cap = nc;
		}
		cfg_src = pr_sc_src;
		cfg_cls = pr_sc_cls;
		rv_out = pr_sc_rv;
	}

	/* Phase 1: Fused forward copy-prop + constant-reg reuse + (bgen, bkill, bjmp). */
	for (uint bi = 0; bi < nblk; bi++) {
		Blk *b = fn->rpo[bi];
		bits has_copy = 0, copy_src_mask = 0, rv_valid = 0;
		bits g = 0, kl = 0, ju = 0;
		int8_t copy_src[64];
		uint8_t copy_cls[64];
		CrVal rv[CrGprMax];
		uint8_t bf = 0;
		uint fc = b->nins;
		int jtbl_reg = (b->jmp.type == Jjtbl && isreg(b->jmp.arg))
			? (int)b->jmp.arg.val
			: -1;

		if (bi > 0 && b->npred > 0) {
			int all_fwd;
			if (b->npred == 1) {
				all_fwd = (b->pred[0]->id < bi);
			} else {
				all_fwd = 1;
				for (uint pi = 0; pi < b->npred; pi++) {
					if (b->pred[pi]->id >= bi) {
						all_fwd = 0;
						break;
					}
				}
			}
			if (all_fwd) {
				uint p0 = b->pred[0]->id;
				has_copy = cfg_has[p0];
				rv_valid = blk_rv_valid[p0];
				if (b->npred == 1) {
					if (has_copy) {
						const int8_t *s0 = cfg_src + (size_t)p0 * 64;
						const uint8_t *c0 = cfg_cls + (size_t)p0 * 64;
						bits m = has_copy;
						while (m) {
							int r = bs_firstbit(m);
							m &= m - 1;
							copy_src[r] = s0[r];
							copy_cls[r] = c0[r];
							copy_src_mask |= BIT(s0[r]);
						}
					}
					if (rv_valid) {
						const CrVal *p0v = rv_out + (size_t)p0 * stride;
						bits m = rv_valid;
						while (m) {
							int r = bs_firstbit(m);
							m &= m - 1;
							rv[r - gpr0] = p0v[r - gpr0];
						}
					}
				} else {
					for (uint pi = 1; (has_copy | rv_valid) && pi < b->npred; pi++) {
						uint pid = b->pred[pi]->id;
						has_copy &= cfg_has[pid];
						rv_valid &= blk_rv_valid[pid];
					}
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
								copy_src_mask |= BIT(sr);
							} else {
								has_copy &= ~BIT(r);
							}
						}
					}
					if (rv_valid) {
						const CrVal *p0v = rv_out + (size_t)p0 * stride;
						bits m = rv_valid;
						while (m) {
							int r = bs_firstbit(m);
							int idx = r - gpr0;
							CrVal v0 = p0v[idx];
							int ok = 1;
							m &= m - 1;
							for (uint pi = 1; pi < b->npred; pi++) {
								const CrVal *pv = rv_out + (size_t)b->pred[pi]->id * stride + idx;
								if (pv->cls != v0.cls || pv->type != v0.type
								|| pv->bits != v0.bits
								|| (v0.type == CAddr && !symeq(pv->sym, v0.sym))) {
									ok = 0;
									break;
								}
							}
							if (ok)
								rv[idx] = v0;
							else
								rv_valid &= ~BIT(r);
						}
					}
				}
			}
		}

		for (uint k = 0; k < b->nins; k++) {
			Ins *i = &b->ins[k];
			uint8_t f;
			bits wmask, rd, ki;
			int is_tls;

			if (i->op == Onop || i->op == Odbgloc)
				continue;

			f = opf[i->op];
			is_tls = fn_has_tls && (cr_ref_is_tls(fn, i->arg[0]) || cr_ref_is_tls(fn, i->arg[1]));

			if ((f & PRF_BARRIER) || is_tls) {
				if (has_copy) {
					wmask = pr_ins_may_write_slow(fn, i, fn_has_tls, f, call_clob, all_regs);
					if (wmask) {
						has_copy &= ~wmask;
						if (has_copy && (wmask & copy_src_mask)) {
							bits m = has_copy, nsm = 0;
							while (m) {
								int r = bs_firstbit(m);
								m &= m - 1;
								if (wmask & BIT(copy_src[r]))
									has_copy &= ~BIT(r);
								else
									nsm |= BIT(copy_src[r]);
							}
							copy_src_mask = nsm;
						}
						if (!has_copy)
							copy_src_mask = 0;
					}
				}
				if (rv_valid) {
					if (is_tls || i->op == Ocall || i->op == Osalloc
					|| (is_amd64 && (f & PRF_BARRIER) && i->op != Oswap && i->op != Oblit0 && i->op != Oblit1))
						rv_valid &= ~cr_rsave_mask;
					else if (i->op == Oswap) {
						if (isreg(i->arg[0])) rv_valid &= ~BIT(i->arg[0].val);
						if (isreg(i->arg[1])) rv_valid &= ~BIT(i->arg[1].val);
					} else
						rv_valid = 0;
					if (isreg(i->to))
						rv_valid &= ~BIT(i->to.val);
				}
				rd = pr_ins_reads_slow(fn, i, is_amd64, all_regs);
				if (i->op == Ocall)
					ki = call_clob | (rtype(i->arg[1]) == RCall ? T.retregs(i->arg[1], 0) : 0);
				else
					ki = pr_ins_must_kill(i, f);
				g |= rd & ~kl;
				kl |= ki;
				continue;
			}

			/* Fast path for the common non-Ocopy, non-Oaddr, non-RCon-store simple insns. */
			if ((f & PRF_SIMPLE) && i->op != Ocopy && i->op != Oaddr
			&& (!is_amd64 || !INRANGE(i->op, Ostoreb, Ostorel) || rtype(i->arg[0]) != RCon)) {
				Ref a0 = i->arg[0], a1 = i->arg[1], to = i->to;
				bits rd_fast = 0;
				if (isreg(a0)) {
					int ar = (int)a0.val;
					if (has_copy & BIT(ar)) {
						int sr = copy_src[ar];
						if (sr != ar && !(forbidden & BIT(sr))
						&& !(is_amd64 && req(a0, to))) {
							int acls = argcls(i, 0), ccls = copy_cls[ar];
							if (acls >= 0 && ((ccls == Kl && KBASE(acls) == 0)
							|| (ccls == Kd && KBASE(acls) == 1) || ccls == acls)) {
								a0 = TMP(sr);
								i->arg[0] = a0;
								ar = sr;
							}
						}
					}
					rd_fast |= BIT(ar);
				} else if (rtype(a0) == RMem) {
					const Mem *mem = &fn->mem[a0.val];
					if (isreg(mem->base)) rd_fast |= BIT(mem->base.val);
					if (isreg(mem->index)) rd_fast |= BIT(mem->index.val);
				}
				if (isreg(a1)) {
					int ar = (int)a1.val;
					if (has_copy & BIT(ar)) {
						int sr = copy_src[ar];
						if (sr != ar && !(forbidden & BIT(sr))
						&& !(is_amd64 && req(a1, to))
						&& !(is_amd64 && i->op == Osub && isreg(to) && sr == (int)to.val && !req(a0, to))) {
							int acls = argcls(i, 1), ccls = copy_cls[ar];
							if (acls >= 0 && ((ccls == Kl && KBASE(acls) == 0)
							|| (ccls == Kd && KBASE(acls) == 1) || ccls == acls)) {
								a1 = TMP(sr);
								i->arg[1] = a1;
								ar = sr;
							}
						}
					}
					rd_fast |= BIT(ar);
				} else if (rtype(a1) == RMem) {
					const Mem *mem = &fn->mem[a1.val];
					if (isreg(mem->base)) rd_fast |= BIT(mem->base.val);
					if (isreg(mem->index)) rd_fast |= BIT(mem->index.val);
				}
				bits to_bit = isreg(to) ? BIT(to.val) : 0;
				if (to_bit) {
					rv_valid &= ~to_bit;
					if (has_copy) {
						has_copy &= ~to_bit;
						if (has_copy && (to_bit & copy_src_mask)) {
							bits m = has_copy, nsm = 0;
							while (m) {
								int r = bs_firstbit(m);
								m &= m - 1;
								if (to_bit & BIT(copy_src[r]))
									has_copy &= ~BIT(r);
								else
									nsm |= BIT(copy_src[r]);
							}
							copy_src_mask = nsm;
						}
						if (!has_copy)
							copy_src_mask = 0;
					}
				}
				g |= rd_fast & ~kl;
				kl |= to_bit;
				continue;
			}

			/* Copy propagation on non-barrier instructions */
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
					if (is_amd64 && i->op == Osub && n == 1
					&& isreg(i->to) && sr == (int)i->to.val && !req(i->arg[0], i->to))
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

			/* Redundant full-width copy elimination */
			if (i->op == Ocopy && (i->cls == Kl || i->cls == Kd)
			&& isreg(i->to) && isreg(i->arg[0])) {
				int d = (int)i->to.val;
				int sr = (int)i->arg[0].val;
				if (d == sr
				|| ((has_copy & BIT(d)) && copy_src[d] == sr && copy_cls[d] == i->cls)
				|| ((has_copy & BIT(sr)) && copy_src[sr] == d && copy_cls[sr] == i->cls)) {
					*i = (Ins){.op = Onop};
					bf |= BF_NOP;
					continue;
				}
			}

			/* Constant/symbol register reuse */
			if (rv_valid && rtype(i->arg[0]) == RCon) {
				if (is_amd64 && INRANGE(i->op, Ostoreb, Ostorel)) {
					int ssz = storesz(i);
					const Con *c = &fn->con[i->arg[0].val];
					if ((ssz == 1 || ssz == 2 || ssz == 4 || ssz == 8)
					&& (c->type == CBits
					    || (c->type == CAddr && (c->sym.type & ~SExt) == SGlo && ssz == 8))) {
						int found = cr_find_reg(rv, gpr0, rv_valid, -1,
							c->type, c->sym, c->bits.i, ssz);
						if (found >= 0)
							i->arg[0] = TMP(found);
					}
				} else if (is_amd64 && i->op == Ocopy && !KBASE(i->cls)
				&& rtype(i->to) == RSlot) {
					const Con *c = &fn->con[i->arg[0].val];
					if ((c->type == CAddr && (c->sym.type & ~SExt) == SGlo && i->cls == Kl)
					|| (c->type == CBits && (i->cls == Kl || i->cls == Kw))) {
						int msz = (i->cls == Kl) ? 8 : 4;
						int found = cr_find_reg(rv, gpr0, rv_valid, -1,
							c->type, c->sym, c->bits.i, msz);
						if (found >= 0)
							i->arg[0] = TMP(found);
					}
				}
			}

			int cr_handled = 0;
			if ((i->op == Ocopy || i->op == Oaddr) && !KBASE(i->cls)
			&& (i->op != Oaddr || i->cls == Kl)
			&& isreg(i->to) && (gpr_mask & BIT(i->to.val))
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
					if ((rv_valid & BIT(dst)) && rv[didx].cls == cls
					&& rv[didx].type == c->type && rv[didx].bits == nbits
					&& (c->type != CAddr || symeq(rv[didx].sym, c->sym))
					&& !(dst == jtbl_reg && cls == Kw)) {
						*i = (Ins){.op = Onop};
						bf |= BF_NOP;
						continue;
					}
					if (rv_valid) {
						int worth = 0;
						if (c->type == CAddr)
							worth = 1;
						else if (nbits != 0)
							worth = is_amd64 ? 1 : !cr_arm64_single_imm(nbits, cls == Kl);
						if (worth) {
							int msz = (cls == Kl) ? 8 : 4;
							int found = cr_find_reg(rv, gpr0, rv_valid, dst,
								c->type, c->sym, nbits, msz);
							if (found >= 0) {
								i->op = Ocopy;
								i->cls = cls;
								i->arg[0] = TMP(found);
								i->arg[1] = R;
							}
						}
					}
					rv_valid |= BIT(dst);
					rv[didx].cls = (uchar)cls;
					rv[didx].type = (uchar)c->type;
					rv[didx].sym = c->sym;
					rv[didx].bits = nbits;
					cr_handled = 1;
				}
			}

			if (has_copy) {
				wmask = (f & PRF_SAFE_WRITE)
					? (isreg(i->to) ? BIT(i->to.val) : 0)
					: pr_ins_may_write_slow(fn, i, fn_has_tls, f, call_clob, all_regs);
				if (wmask) {
					has_copy &= ~wmask;
					if (has_copy && (wmask & copy_src_mask)) {
						bits m = has_copy, nsm = 0;
						while (m) {
							int r = bs_firstbit(m);
							m &= m - 1;
							if (wmask & BIT(copy_src[r]))
								has_copy &= ~BIT(r);
							else
								nsm |= BIT(copy_src[r]);
						}
						copy_src_mask = nsm;
					}
					if (!has_copy)
						copy_src_mask = 0;
				}
			}

			if (i->op == Ocopy && isreg(i->to)) {
				int dst = (int)i->to.val;
				if (!(forbidden & BIT(dst))) {
					if (!(bf & BF_REG_COPY)) {
						bf |= BF_REG_COPY;
						fc = k;
					}
					any_reg_copy = 1;
				}
				if (isreg(i->arg[0])) {
					int sr = (int)i->arg[0].val;
					if (dst != sr && !(forbidden & BIT(dst)) && !(forbidden & BIT(sr))) {
						copy_src[dst] = (int8_t)sr;
						copy_cls[dst] = (uint8_t)i->cls;
						has_copy |= BIT(dst);
						copy_src_mask |= BIT(sr);
					}
					if (!cr_handled && !KBASE(i->cls) && (gpr_mask & BIT(dst))) {
						if (rv_valid & BIT(sr)) {
							int didx = dst - gpr0, sidx = sr - gpr0;
							if (i->cls == Kl && rv[sidx].cls == Kl) {
								rv[didx] = rv[sidx];
								rv_valid |= BIT(dst);
							} else if (i->cls == Kw && rv[sidx].type == CBits) {
								rv[didx].cls = Kw;
								rv[didx].type = CBits;
								rv[didx].bits = (int64_t)(uint32_t)rv[sidx].bits;
								rv_valid |= BIT(dst);
							} else {
								rv_valid &= ~BIT(dst);
							}
						} else {
							rv_valid &= ~BIT(dst);
						}
						cr_handled = 1;
					}
				}
			}

			if (!cr_handled && rv_valid) {
				if (!(f & PRF_SAFE_WRITE))
					rv_valid = 0;
				else if (isreg(i->to))
					rv_valid &= ~BIT(i->to.val);
			}

			if (f & PRF_SIMPLE) {
				rd = pr_arg_reads(fn, i);
				ki = (isreg(i->to) && !(i->op == Ocopy && req(i->to, i->arg[0])))
					? BIT(i->to.val) : 0;
			} else {
				rd = pr_ins_reads_slow(fn, i, is_amd64, all_regs);
				ki = pr_ins_must_kill(i, f);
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

		bgen[bi] = g;
		bkill[bi] = kl;
		bjmp[bi] = ju;
		blk_flags[bi] = bf;
		first_copy[bi] = fc;
		if (bf & BF_NOP)
			any_nop = 1;

		if (nblk > 1) {
			int has_fwd_succ = (b->s1 && b->s1->id > bi) || (b->s2 && b->s2->id > bi) || (b->jmp.type == Jjtbl);
			cfg_has[bi] = has_copy;
			blk_rv_valid[bi] = rv_valid;
			if (has_fwd_succ) {
			if (has_copy) {
				int8_t *ds = cfg_src + (size_t)bi * 64;
				uint8_t *dc = cfg_cls + (size_t)bi * 64;
				bits m = has_copy;
				while (m) {
					int r = bs_firstbit(m);
					m &= m - 1;
					ds[r] = copy_src[r];
					dc[r] = copy_cls[r];
				}
			}
			if (rv_valid) {
				CrVal *dv = rv_out + (size_t)bi * stride;
				bits m = rv_valid;
				while (m) {
					int r = bs_firstbit(m);
					m &= m - 1;
					dv[r - gpr0] = rv[r - gpr0];
				}
			}
			}
		}
	}



	if (any_reg_copy) {
		if (nblk <= PrStkBlk) {
			in = stk_in;
			out = stk_out;
			memset(in, 0, (size_t)nblk * sizeof(*in));
			memset(out, 0, (size_t)nblk * sizeof(*out));
		} else {
			in = alloc((size_t)nblk * sizeof(*in));
			out = alloc((size_t)nblk * sizeof(*out));
		}

		if (nblk == 1) {
			out[0] = bjmp[0];
			converged = 1;
		} else {
			converged = 0;
			for (int iter = 0; iter < 64; iter++) {
				int changed = 0;
				for (uint bi = nblk; bi > 0; ) {
					Blk *b;
					bits live;
					bi--;
					b = fn->rpo[bi];
					live = bjmp[bi];
					if (b->s1) live |= in[b->s1->id];
					if (b->s2) live |= in[b->s2->id];
					if (b->jmp.type == Jjtbl) {
						for (uint32_t j = 0; j < b->njtbl; j++)
							if (b->jtbl[j]) live |= in[b->jtbl[j]->id];
					}
					out[bi] = live;
					live = bgen[bi] | (live & ~bkill[bi]);
					if (live != in[bi]) {
						in[bi] = live;
						changed = 1;
					}
				}
				if (!changed) {
					converged = 1;
					break;
				}
			}
		}

		if (converged) {
			for (uint bi = 0; bi < nblk; bi++) {
				if (!(blk_flags[bi] & BF_REG_COPY))
					continue;
				Blk *b = fn->rpo[bi];
				bits live = out[bi];

				uint stop_k = first_copy[bi];
				for (uint k = b->nins; k > stop_k; k--) {
					Ins *i = &b->ins[k - 1];
					uint8_t f;
					if (i->op == Onop || i->op == Odbgloc)
						continue;

					if (i->op == Ocopy && isreg(i->to)) {
						int rB = (int)i->to.val;
						if (!(forbidden & BIT(rB)) && !(live & BIT(rB))) {
							*i = (Ins){.op = Onop};
							blk_flags[bi] |= BF_NOP;
							any_nop = 1;
							continue;
						}
						if (isreg(i->arg[0])) {
							int rA = (int)i->arg[0].val;
							if (rB != rA
							&& !(forbidden & BIT(rB)) && !(forbidden & BIT(rA))
							&& !(live & BIT(rA))) {
								int steps = 0, coalesced = 0;
								for (uint j = k - 1; j > 0 && steps < 6; j--) {
									Ins *p = &b->ins[j - 1];
									uint8_t pf;
									bits pread, pwrite;
									if (p->op == Onop || p->op == Odbgloc)
										continue;
									steps++;
									pf = opf[p->op];
									if ((pf & PRF_BARRIER) || (fn_has_tls && (cr_ref_is_tls(fn, p->arg[0]) || cr_ref_is_tls(fn, p->arg[1]))))
										break;
									pread = (pf & PRF_SIMPLE)
										? pr_arg_reads(fn, p)
										: pr_ins_reads_slow(fn, p, is_amd64, all_regs);
									pwrite = (pf & PRF_SAFE_WRITE)
										? (isreg(p->to) ? BIT(p->to.val) : 0)
										: pr_ins_may_write_slow(fn, p, fn_has_tls, pf, call_clob, all_regs);
									if (isreg(p->to) && (int)p->to.val == rA) {
										if (p->cls == i->cls
										&& pr_ins_must_kill(p, pf) == BIT(rA)
										&& !(pwrite & ~BIT(rA))
										&& !(p->op == Ocopy && p->cls != Kl && p->cls != Kd && req(p->arg[0], TMP(rB)))
										&& pr_bwd_op_ok(p, rB, is_amd64, opf)) {
											p->to = TMP(rB);
											*i = (Ins){.op = Onop};
											blk_flags[bi] |= BF_NOP;
											any_nop = 1;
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
					}

					f = opf[i->op];
					if (f & PRF_SIMPLE) {
						if (isreg(i->to) && !(i->op == Ocopy && req(i->to, i->arg[0])))
							live &= ~BIT(i->to.val);
						live |= pr_arg_reads(fn, i);
					} else if (i->op == Ocall) {
						bits retm = (rtype(i->arg[1]) == RCall) ? T.retregs(i->arg[1], 0) : 0;
						live &= ~(call_clob | retm);
						live |= pr_ins_reads_slow(fn, i, is_amd64, all_regs);
					} else {
						live &= ~pr_ins_must_kill(i, f);
						live |= pr_ins_reads_slow(fn, i, is_amd64, all_regs);
					}
				}
			}
		}
	}

	if (any_nop) {
		for (uint bi = 0; bi < nblk; bi++) {
			if (!(blk_flags[bi] & BF_NOP))
				continue;
			Blk *b = fn->rpo[bi];
			uint w = 0;
			for (uint k = 0; k < b->nins; k++) {
				if (b->ins[k].op != Onop) {
					if (w != k)
						b->ins[w] = b->ins[k];
					w++;
				}
			}
			b->nins = w;
		}
	}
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
	uint64_t stk_key[256];
	uint32_t stk_cnt[256];
	if (sz <= 256) {
		key = stk_key;
		cnt = stk_cnt;
		memset(cnt, 0, sz * sizeof cnt[0]);
	} else {
		key = alloc(sz * sizeof key[0]);
		cnt = alloc(sz * sizeof cnt[0]);
	}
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

static inline uint64_t
dd_mix64(uint64_t h, uint64_t v)
{
	return (h ^ v) * 0x9e3779b97f4a7c15ULL;
}

static inline uint64_t
dd_con_hash(uint64_t h, const Con *c)
{
	h = dd_mix64(h, (uint64_t)c->type);
	if (c->type == CAddr)
		h = dd_mix64(h, ((uint64_t)c->sym.type << 32) | c->sym.id);
	if (c->type == CBits || c->type == CAddr)
		h = dd_mix64(h, (uint64_t)c->bits.i);
	return h;
}

static inline uint64_t
dd_ref_hash(const Fn *fn, uint64_t h, Ref r)
{
	uint rt = rtype(r);
	if (rt != RCon && rt != RMem)
		return dd_mix64(h, ((uint64_t)rt << 32) | r.val);
	if (rt == RCon) {
		const Con *c = &fn->con[r.val];
		if (c->type != CUndef)
			return dd_con_hash(dd_mix64(h, rt), c);
		return dd_mix64(h, ((uint64_t)rt << 32) | r.val);
	}
	const Mem *m = &fn->mem[r.val];
	h = dd_con_hash(dd_mix64(h, rt), &m->offset);
	h = dd_mix64(h, ((uint64_t)m->base.type << 32) | m->base.val);
	h = dd_mix64(h, ((uint64_t)m->index.type << 32) | m->index.val);
	return dd_mix64(h, (uint64_t)(int64_t)m->scale);
}

static int
dd_eligible_hash(const Fn *fn, const Blk *b, int is_x64_a64, uint32_t *out_h)
{
	uint64_t h;
	uint i;

	if (b == fn->start || b->phi || b->jmp.type == Jjtbl)
		return 0;
	if (b->jmp.type == Jjmp && b->s1) {
		if (tm_threads_jtbl(fn, b))
			return 0;
		if (is_x64_a64
		&& b->s1 != b && b->s1->loop > 1 && b->loop >= b->s1->loop
		&& b->s1->npred >= 3 && !b->s1->phi && b->s1->s1 && b->s1->s2
		&& (dd_is_guarded_jtbl(b->s1, b->s1->s1) || dd_is_guarded_jtbl(b->s1, b->s1->s2)))
			return 0;
	}
	h = dd_mix64(0x243f6a8885a308d3ULL, (uint64_t)(uint)b->jmp.type);
	h = dd_ref_hash(fn, h, b->jmp.arg);
	h = dd_mix64(h, b->s1 ? (uint64_t)b->s1->id + 1 : 0);
	h = dd_mix64(h, b->s2 ? (uint64_t)b->s2->id + 1 : 0);
	for (i = 0; i < b->nins; i++) {
		const Ins *ins = &b->ins[i];
		int op = ins->op;
		if (op == Onop)
			continue;
		if (op == Odbgloc)
			return 0;
		h = dd_mix64(h, ((uint64_t)(uint)op << 2) | ins->cls);
		uint r0 = rtype(ins->to), r1 = rtype(ins->arg[0]), r2 = rtype(ins->arg[1]);
		if (r0 != RCon && r0 != RMem && r1 != RCon && r1 != RMem && r2 != RCon && r2 != RMem) {
			h = dd_mix64(h, ((uint64_t)r0 << 32) | ins->to.val);
			h = dd_mix64(h, ((uint64_t)r1 << 32) | ins->arg[0].val);
			h = dd_mix64(h, ((uint64_t)r2 << 32) | ins->arg[1].val);
		} else {
			h = dd_ref_hash(fn, h, ins->to);
			h = dd_ref_hash(fn, h, ins->arg[0]);
			h = dd_ref_hash(fn, h, ins->arg[1]);
		}
	}
	*out_h = (uint32_t)(h ^ (h >> 32));
	return 1;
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

typedef struct DdEnt DdEnt;
struct DdEnt {
	Blk *b;
	uint32_t h;
};

typedef struct DdSig DdSig;
struct DdSig {
	Blk *first;   /* NULL = empty; non-NULL = first eligible block */
	Blk *s1;
	Blk *s2;
	uint32_t jtype;
	uint8_t state; /* 1 = seen once (not yet hashed), 2 = >=2 blocks (hashed into ht) */
};

static int
dedup_blocks(Fn *fn, int max_rounds)
{
	DdSig stk_sig[256];
	DdEnt stk_ht[256];
	Blk *stk_remap[256];
	int is_x64_a64 = (strncmp(T.name, "amd64", 5) == 0 || strncmp(T.name, "arm64", 5) == 0);
	int round, any = 0;

	for (round = 0; round < max_rounds; round++) {
		uint nblk = fn->nblk, sz, mask, bi;
		DdSig *sig_ht;
		DdEnt *ht = NULL;
		Blk **remap = NULL;
		int changed = 0;

		if (nblk < 3)
			break;
		for (sz = 4; sz < 2 * nblk; sz *= 2)
			;
		mask = sz - 1;
		if (sz <= 256) {
			sig_ht = stk_sig;
			memset(sig_ht, 0, sz * sizeof sig_ht[0]);
		} else {
			/* alloc() zero-initializes */
			sig_ht = alloc(sz * sizeof sig_ht[0]);
		}

		for (bi = 0; bi < nblk; bi++) {
			Blk *b = fn->rpo[bi];
			uint32_t jtype;
			uint64_t sh;
			uint32_t sidx;
			Blk *s1, *s2;

			if (b == fn->start || b->phi || b->jmp.type == Jjtbl)
				continue;
			jtype = (uint32_t)(uint)b->jmp.type;
			s1 = b->s1;
			s2 = b->s2;
			sh = ((uint64_t)jtype * 0x9e3779b97f4a7c15ULL)
				^ ((uint64_t)(uintptr_t)s1 * 0xbf58476d1ce4e5b9ULL)
				^ ((uint64_t)(uintptr_t)s2 * 0x94d049bb133111ebULL);
			sidx = (uint32_t)(sh ^ (sh >> 32)) & mask;
			for (; sig_ht[sidx].state; sidx = (sidx + 1) & mask) {
				if (sig_ht[sidx].jtype == jtype
				&& sig_ht[sidx].s1 == s1
				&& sig_ht[sidx].s2 == s2)
					break;
			}
			if (sig_ht[sidx].state == 0) {
				sig_ht[sidx].first = b;
				sig_ht[sidx].s1 = s1;
				sig_ht[sidx].s2 = s2;
				sig_ht[sidx].jtype = jtype;
				sig_ht[sidx].state = 1;
				continue;
			}

			/* At least 2 blocks share (jmp.type, s1, s2): lazily allocate ht and insert first. */
			if (!ht) {
				if (sz <= 256) {
					ht = stk_ht;
					memset(ht, 0, sz * sizeof ht[0]);
				} else {
					/* alloc() zero-initializes */
					ht = alloc(sz * sizeof ht[0]);
				}
			}
			if (sig_ht[sidx].state == 1) {
				Blk *fb = sig_ht[sidx].first;
				uint32_t fbh, fidx;
				sig_ht[sidx].state = 2;
				if (dd_eligible_hash(fn, fb, is_x64_a64, &fbh)) {
					for (fidx = fbh & mask; ht[fidx].b; fidx = (fidx + 1) & mask)
						;
					ht[fidx].b = fb;
					ht[fidx].h = fbh;
				}
			}

			uint32_t bh, idx;
			if (!dd_eligible_hash(fn, b, is_x64_a64, &bh))
				continue;
			for (idx = bh & mask; ht[idx].b; idx = (idx + 1) & mask) {
				if (ht[idx].h != bh)
					continue;
				Blk *cur = ht[idx].b;
				if (dd_blk_eq(fn, cur, b)) {
					if (!remap) {
						if (nblk <= 256) {
							remap = stk_remap;
							memset(remap, 0, nblk * sizeof remap[0]);
						} else {
							remap = alloc(nblk * sizeof remap[0]);
						}
					}
					if (dd_is_cold(cur) && !dd_is_cold(b)) {
						if (cur->loop > b->loop)
							b->loop = cur->loop;
						ht[idx].b = b;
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
			ht[idx].b = b;
			ht[idx].h = bh;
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

	if (fn->slot <= 0)
		return;

	for (b = fn->start; b; b = b->link) {
		uint r, w, i, j, k, m, t, nins = b->nins;
		int n_ld = 0, n_st = 0;
		Ins *ins = b->ins;

		if (nins < 2)
			continue;
		w = 0;
		for (r = 0; r < nins; r++) {
			const Ins *p = &ins[r];
			if (p->op == Onop)
				continue;
			if (rtype(p->arg[0]) == RSlot)
				n_ld++;
			if (rtype(p->arg[1]) == RSlot || rtype(p->to) == RSlot)
				n_st++;
			if (w != r)
				ins[w] = *p;
			w++;
		}
		b->nins = w;

		if (n_ld >= 2) {
			for (i = 0; i < b->nins; ) {
				int si, ri, ci;
				uint64_t seen_gpr = 0, seen_fpr = 0;

				if (rtype(b->ins[i].arg[0]) != RSlot || !sp_slot_load(&b->ins[i], &si, &ri, &ci)) {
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

					if (rtype(b->ins[j].arg[0]) != RSlot || !sp_slot_load(&b->ins[j], &sj, &rj, &cj))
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
		}

		if (n_st >= 2) {
			for (i = 0; i < b->nins; ) {
				int si, ci;

				if ((rtype(b->ins[i].arg[1]) != RSlot && rtype(b->ins[i].to) != RSlot)
				|| !sp_slot_store(&b->ins[i], &si, &ci)) {
					i++;
					continue;
				}
				j = i + 1;
				while (j < b->nins && j - i < 64) {
					int sj, cj, wj, overlap = 0;

					if ((rtype(b->ins[j].arg[1]) != RSlot && rtype(b->ins[j].to) != RSlot)
					|| !sp_slot_store(&b->ins[j], &sj, &cj))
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
}
