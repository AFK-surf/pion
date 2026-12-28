#include "all.h"

enum {
	MaxIns = 3,
	MaxPhis = 3,
};

static int
okbranch(Blk *b, int *fp_arith)
{
	Ins *i;
	int n;

	n = 0;
	for (i=b->ins; i<&b->ins[b->nins]; i++)
		if (i->op != Odbgloc) {
			if (pinned(i))
				return -1;
			if (i->op != Onop) {
				if (KBASE(i->cls) != 0) {
					if (i->op == Odiv)
						return -1;
					if (i->op == Oadd || i->op == Osub || i->op == Omul)
						*fp_arith = 1;
				}
				n++;
			}
		}
	return n <= MaxIns ? n : -1;
}

static int
okjoin(Blk *b)
{
	Phi *p;
	int n;

	n = 0;
	for (p=b->phi; p; p=p->link) {
		if (KBASE(p->cls) != 0 && !T.canfsel)
			return -1;
		n++;
	}
	return n <= MaxPhis ? n : -1;
}

static int
okgraph(Blk *ifb, Blk *thenb, Blk *elseb, Blk *joinb)
{
	int nphis, nthen, nelse, fp_arith;

	if (joinb->npred != 2)
		return 0;
	nphis = okjoin(joinb);
	if (nphis < 0)
		return 0;
	assert(thenb != elseb);
	fp_arith = 0;
	nthen = thenb != ifb ? okbranch(thenb, &fp_arith) : 0;
	if (nthen < 0)
		return 0;
	nelse = elseb != ifb ? okbranch(elseb, &fp_arith) : 0;
	if (nelse < 0)
		return 0;
	if (fp_arith && (nthen + nelse > 1 || nphis > 1))
		return 0;
	return 1;
}

static void
convert(Blk *ifb, Blk *thenb, Blk *elseb, Blk *joinb)
{
	Ins *ins, sel;
	Phi *p;
	uint nins;

	ins = vnew(0, sizeof ins[0], PHeap);
	nins = 0;
	addbins(&ins, &nins, ifb);
	if (thenb != ifb)
		addbins(&ins, &nins, thenb);
	if (elseb != ifb)
		addbins(&ins, &nins, elseb);
	assert(joinb->npred == 2);
	if (joinb->phi) {
		sel = (Ins){
			.op = Osel0, .cls = Kw,
			.arg = {ifb->jmp.arg},
		};
		addins(&ins, &nins, &sel);
	}
	sel = (Ins){.op = Osel1};
	for (p=joinb->phi; p; p=p->link) {
		sel.to = p->to;
		sel.cls = p->cls;
		sel.arg[0] = phiarg(p, thenb);
		sel.arg[1] = phiarg(p, elseb);
		addins(&ins, &nins, &sel);
	}
	idup(ifb, ins, nins);
	ifb->jmp.type = Jjmp;
	ifb->jmp.arg = R;
	ifb->s1 = joinb;
	ifb->s2 = 0;
	joinb->npred = 1;
	joinb->pred[0] = ifb;
	joinb->phi = 0;
	vfree(ins);
}

/* eliminate if-then[-else] graphlets
 * using sel instructions
 * needs rpo pred use; breaks cfg use
 */
int
ifconvert(Fn *fn)
{
	Blk *ifb, *thenb, *elseb, *joinb;
	int changed = 0;

	if (debug['K'])
		fputs("\n> If-conversion:\n", stderr);

	for (ifb=fn->start; ifb; ifb=ifb->link)
		if (ifgraph(ifb, &thenb, &elseb, &joinb))
		if (okgraph(ifb, thenb, elseb, joinb)) {
			if (debug['K'])
				fprintf(stderr,
					"    @%s -> @%s, @%s -> @%s\n",
					ifb->name, thenb->name, elseb->name,
					joinb->name);
			convert(ifb, thenb, elseb, joinb);
			changed = 1;
		}

	if (debug['K']) {
		fprintf(stderr, "\n> After if-conversion:\n");
		printfn(fn, stderr);
	}
	return changed;
}

typedef struct SelMatch SelMatch;
struct SelMatch {
	uint idx;     /* index of Oand */
	uint fi_idx;  /* index of iscmp */
	uint mi_idx;  /* index of sub/neg */
	uint ei_idx;  /* index of extuw/extsw, or UINT_MAX */
	Ref other;
	Ref false_val;
};

static int
iszero(Fn *fn, Ref r, int k)
{
	int64_t v;

	if (!isconbits(fn, r, &v))
		return 0;
	return (KWIDE(k) ? v : (int64_t)(int32_t)v) == 0;
}

static int
ssa_tmp_ok(Fn *fn, Ref r)
{
	return rtype(r) == RTmp && !isreg(r) && fn->tmp[r.val].slot == -1;
}

static int
cmp_arg_ok(Fn *fn, Ref r)
{
	return rtype(r) == RCon || ssa_tmp_ok(fn, r);
}

static int
selmask_blk(Fn *fn, Blk *b)
{
	SelMatch *ms = 0;
	uint nms = 0, idx, j, k, mk;
	int side;

	for (idx=0; idx<b->nins; idx++) {
		Ins *i = &b->ins[idx];
		if (i->op != Oand || (i->cls != Kw && i->cls != Kl)
		|| !ssa_tmp_ok(fn, i->to))
			continue;
		for (side=0; side<2; side++) {
			Ref mask = i->arg[side];
			Ref other = i->arg[1 - side];
			if (!ssa_tmp_ok(fn, mask) || req(other, mask))
				continue;
			if (!ssa_tmp_ok(fn, other)
			&& !(rtype(other) == RCon && fn->con[other.val].type == CBits))
				continue;
			Tmp *tm = &fn->tmp[mask.val];
			if (tm->nuse != 1 || tm->ndef != 1 || tm->bid != b->id)
				continue;
			Ins *mi = tm->def;
			if (!mi || mi < b->ins || mi >= i || mi->cls != i->cls
			|| !req(mi->to, mask))
				continue;
			Ref nz;
			if (mi->op == Oneg)
				nz = mi->arg[0];
			else if (mi->op == Osub && iszero(fn, mi->arg[0], mi->cls))
				nz = mi->arg[1];
			else
				continue;
			if (!ssa_tmp_ok(fn, nz) || req(other, nz))
				continue;
			Tmp *tnz = &fn->tmp[nz.val];
			if (tnz->nuse != 1 || tnz->ndef != 1 || tnz->bid != b->id)
				continue;
			Ins *fi = tnz->def;
			if (!fi || fi < b->ins || fi >= mi || !req(fi->to, nz))
				continue;
			Ins *ei = 0;
			Ref cmp_ref = nz;
			if (fi->op == Oextuw || fi->op == Oextsw) {
				if (fi->cls != i->cls)
					continue;
				ei = fi;
				cmp_ref = ei->arg[0];
				if (!ssa_tmp_ok(fn, cmp_ref) || req(other, cmp_ref))
					continue;
				Tmp *tcr = &fn->tmp[cmp_ref.val];
				if (tcr->nuse != 1 || tcr->ndef != 1 || tcr->bid != b->id)
					continue;
				fi = tcr->def;
				if (!fi || fi < b->ins || fi >= ei || !req(fi->to, cmp_ref))
					continue;
			}
			int ck, cc;
			if (!iscmp(fi->op, &ck, &cc) || KBASE(ck) != 0)
				continue;
			if (fi->cls != Kw && fi->cls != Kl)
				continue;
			if (!cmp_arg_ok(fn, fi->arg[0]) || !cmp_arg_ok(fn, fi->arg[1]))
				continue;
			/* When cmp is cne(p, 0) at matching class, the false arm
			 * already holds p == 0, avoiding a zero-materializing mov/xor. */
			Ref false_val = CON_Z;
			if (cc == Cine && ck == i->cls) {
				Ref p = R;
				if (iszero(fn, fi->arg[1], ck))
					p = fi->arg[0];
				else if (iszero(fn, fi->arg[0], ck))
					p = fi->arg[1];
				if (ssa_tmp_ok(fn, p) && fn->tmp[p.val].cls == i->cls)
					false_val = p;
			}
			if (!ms)
				ms = vnew(0, sizeof ms[0], PHeap);
			vgrow(&ms, nms + 1);
			ms[nms++] = (SelMatch){
				.idx = idx,
				.fi_idx = (uint)(fi - b->ins),
				.mi_idx = (uint)(mi - b->ins),
				.ei_idx = ei ? (uint)(ei - b->ins) : UINT_MAX,
				.other = other,
				.false_val = false_val,
			};
			if (debug['K'])
				fprintf(stderr, "    selmask @%s ins %u (fi=%u mi=%u%s)\n",
					b->name, idx, (uint)(fi - b->ins), (uint)(mi - b->ins),
					!req(false_val, CON_Z) ? " zero-reuse" : "");
			break;
		}
	}
	if (!nms)
		return 0;
	char *skip = vnew(b->nins, 1, PHeap);
	memset(skip, 0, b->nins);
	for (k=0; k<nms; k++) {
		skip[ms[k].fi_idx] = 1;
		skip[ms[k].mi_idx] = 1;
		if (ms[k].ei_idx != UINT_MAX)
			skip[ms[k].ei_idx] = 1;
	}
	Ins *dst = vnew(b->nins, sizeof dst[0], PHeap);
	j = mk = 0;
	for (idx=0; idx<b->nins; idx++) {
		if (skip[idx])
			continue;
		if (mk < nms && ms[mk].idx == idx) {
			SelMatch *m = &ms[mk++];
			Ins fi_ins = b->ins[m->fi_idx];
			Ins orig = b->ins[idx];
			/* Reorder cmp right before Osel0 and narrow result to Kw so
			 * flagi/selsel fuse directly into test/cmp + cmov/csel. */
			fi_ins.cls = Kw;
			dst[j++] = fi_ins;
			dst[j++] = (Ins){.op = Osel0, .cls = Kw, .arg = {fi_ins.to}};
			dst[j++] = (Ins){
				.op = Osel1, .cls = orig.cls, .to = orig.to,
				.arg = {m->other, m->false_val},
			};
		} else {
			dst[j++] = b->ins[idx];
		}
	}
	idup(b, dst, j);
	vfree(dst);
	vfree(skip);
	vfree(ms);
	return 1;
}

/* lower branchless zero-mask `and(x, sub(0, cmp))` / `and(x, neg(cmp))`
 * into `cmp; sel0; sel1` within one basic block.
 * needs use; callers needing use[] must call filluse.
 */
int
selmask(Fn *fn)
{
	Blk *b;
	int changed = 0;

	if (debug['K'])
		fputs("\n> Selmask:\n", stderr);
	for (b=fn->start; b; b=b->link)
		changed |= selmask_blk(fn, b);
	if (changed && debug['K']) {
		fprintf(stderr, "\n> After selmask:\n");
		printfn(fn, stderr);
	}
	return changed;
}
