#include "all.h"
#include <stddef.h>
#include <stdarg.h>

typedef struct Bitset Bitset;
typedef struct Bucket Bucket;

struct Bucket {
	uint nstr;
	char **str;
	uchar *align;
};

enum {
	VMin = 2,
	ChunkBytes = 32 * 1024,
	FreeChunkMax = 32,
	IBits = 12,
	IMask = (1<<IBits) - 1,
};

Typ *typ;
Ins insb[NIns], *curi;

/* PFn objects are zeroed and share a lifetime.  Align each slice for
 * every scalar type used by QBE, including on C99 hosts. */
typedef union { long double ld; bits u; void *p; } Align;
typedef struct Chunk Chunk;
struct Chunk {
	Chunk *next;
	size_t cap;
	size_t used;
	Align data[];
};
typedef struct Arena Arena;
struct Arena {
	Chunk *chunks;
	Align *cursor;
	size_t left;
	Chunk *free_chunks;
	int nfree_chunks;
};
typedef struct Retired Retired;
struct Retired {
	Retired *next;
	void *p;
};
static Arena arena[2]; /* 0: zeroed (alloc), 1: raw (alloc_raw) */
static Tmp *fntmp_pool;
static Retired *fntmp_old;

static Bucket itbl[IMask+1]; /* string interning table */
static int newtmp_n;

void
util_reset(void)
{
	uint i, j;
	int raw;
	Chunk *c, *next;

	freeall();
	for (raw = 0; raw < 2; raw++) {
		for (c = arena[raw].free_chunks; c; c = next) {
			next = c->next;
			free(c);
		}
		arena[raw].free_chunks = 0;
		arena[raw].nfree_chunks = 0;
	}
	if (fntmp_pool) {
		vfree(fntmp_pool);
		fntmp_pool = 0;
	}
	newtmp_n = 0;
	for (i = 0; i <= IMask; i++) {
		if (itbl[i].nstr > 0) {
			for (j = 0; j < itbl[i].nstr; j++)
				free(itbl[i].str[j]);
			vfree(itbl[i].str);
			vfree(itbl[i].align);
			itbl[i].align = 0;
			itbl[i].str = 0;
			itbl[i].nstr = 0;
		}
	}
}

uint32_t
hash(char *s)
{
	uint32_t h;

	for (h=0; *s; ++s)
		h = *s + 17*h;
	return h;
}

void
die_(char *file, char *s, ...)
{
	va_list ap;

	fprintf(stderr, "%s: dying: ", file);
	va_start(ap, s);
	vfprintf(stderr, s, ap);
	va_end(ap);
	fputc('\n', stderr);
	abort();
}

void *
emalloc(size_t n)
{
	void *p;

	p = calloc(1, n);
	if (!p)
		die("emalloc, out of memory");
	return p;
}

static void *
alloc_refill(Arena *a, size_t units, int raw)
{
	Chunk *c;
	size_t stdcap = ChunkBytes / sizeof(Align);

	if (units > stdcap) {
		if (units > (SIZE_MAX - sizeof *c) / sizeof(Align))
			die("alloc, size overflow");
		if (raw) {
			c = malloc(sizeof *c + units * sizeof(Align));
			if (!c)
				die("alloc, out of memory");
		} else
			c = emalloc(sizeof *c + units * sizeof(Align));
		c->cap = units;
		c->used = units;
		if (a->chunks) {
			c->next = a->chunks->next;
			a->chunks->next = c;
		} else {
			c->next = 0;
			a->chunks = c;
			a->cursor = c->data + units;
			a->left = 0;
		}
		return c->data;
	}
	if (a->chunks)
		a->chunks->used = (size_t)(a->cursor - a->chunks->data);
	if (a->free_chunks) {
		c = a->free_chunks;
		a->free_chunks = c->next;
		a->nfree_chunks--;
	} else {
		if (raw) {
			c = malloc(sizeof *c + stdcap * sizeof(Align));
			if (!c)
				die("alloc, out of memory");
		} else
			c = emalloc(sizeof *c + stdcap * sizeof(Align));
		c->cap = stdcap;
	}
	c->used = 0;
	c->next = a->chunks;
	a->chunks = c;
	a->cursor = c->data + units;
	a->left = stdcap - units;
	return c->data;
}

static inline void *
alloc_in(size_t n, int raw)
{
	Arena *a = &arena[raw];
	size_t units;
	Align *p;

	if (n == 0)
		return 0;
	units = 1 + (n-1) / sizeof(Align);
	if (units > a->left)
		return alloc_refill(a, units, raw);
	p = a->cursor;
	a->cursor += units;
	a->left -= units;
	return p;
}

void *
alloc(size_t n)
{
	return alloc_in(n, 0);
}

void *
alloc_raw(size_t n)
{
	return alloc_in(n, 1);
}

void
freeall()
{
	Chunk *c, *next;
	size_t stdcap = ChunkBytes / sizeof(Align);
	int raw;

	for (Retired *r = fntmp_old; r; r = r->next)
		free(r->p);
	fntmp_old = 0;
	for (raw = 0; raw < 2; raw++) {
		Arena *a = &arena[raw];
		if (a->chunks)
			a->chunks->used = (size_t)(a->cursor - a->chunks->data);
		for (c = a->chunks; c; c = next) {
			next = c->next;
			if (c->cap == stdcap && a->nfree_chunks < FreeChunkMax) {
				if (!raw && c->used)
					memset(c->data, 0, c->used * sizeof(Align));
				c->used = 0;
				c->next = a->free_chunks;
				a->free_chunks = c;
				a->nfree_chunks++;
			} else {
				free(c);
			}
		}
		a->chunks = 0;
		a->cursor = 0;
		a->left = 0;
	}
}

static void *
vnew_in(ulong len, size_t esz, Pool pool, int raw)
{
	ulong cap;
	Vec *v;

	for (cap=VMin; cap<len; cap*=2)
		;
	if (pool == PHeap)
		v = emalloc(cap * esz + sizeof(Vec));
	else
		v = alloc_in(cap * esz + sizeof(Vec), raw);
	v->mag = VMag;
	v->cap = cap;
	v->esz = esz;
	v->pool = pool;
	return v + 1;
}

void *
vnew(ulong len, size_t esz, Pool pool)
{
	return vnew_in(len, esz, pool, 0);
}

void *
vnew_raw(ulong len, size_t esz)
{
	return vnew_in(len, esz, PFn, 1);
}

void *
fntmp_buf(void)
{
	if (!fntmp_pool)
		fntmp_pool = vnew(Tmp0 * 2, sizeof(Tmp), PHeap);
	return fntmp_pool;
}

void
vfree(void *p)
{
	Vec *v;

	v = (Vec *)p - 1;
	assert(v->mag == VMag);
	if (v->pool == PHeap) {
		v->mag = 0;
		free(v);
	}
}

void
vgrow_slow(void *vp, ulong len)
{
	Vec *v;
	void *v1;
	size_t oldb, newb;

	v = *(Vec **)vp - 1;
	assert(v+1 && v->mag == VMag);
	oldb = v->cap * v->esz;
	if (v->pool == PHeap) {
		ulong cap;
		int is_fntmp = ((void *)(v + 1) == (void *)fntmp_pool);
		for (cap=VMin; cap<len; cap*=2)
			;
		newb = cap * v->esz;
		if (is_fntmp) {
			/* Keep retired fn->tmp alive until freeall() so in-flight
			 * Alias.slot pointers stay valid until loadopt() returns. */
			Vec *nv = malloc(newb + sizeof(Vec));
			Retired *r;
			if (!nv)
				die("vgrow, out of memory");
			nv->mag = VMag;
			nv->pool = PHeap;
			nv->esz = v->esz;
			nv->cap = cap;
			memcpy(nv + 1, v + 1, oldb);
			memset((char *)(nv + 1) + oldb, 0, newb - oldb);
			r = alloc_raw(sizeof *r);
			r->p = v;
			r->next = fntmp_old;
			fntmp_old = r;
			fntmp_pool = (Tmp *)(nv + 1);
			*(Vec **)vp = nv + 1;
			return;
		}
		v1 = realloc(v, newb + sizeof(Vec));
		if (!v1)
			die("vgrow, out of memory");
		memset((char *)((Vec *)v1 + 1) + oldb, 0, newb - oldb);
		((Vec *)v1)->cap = cap;
		*(Vec **)vp = (Vec *)v1 + 1;
		return;
	}
	v1 = vnew_in(len, v->esz, PFn, 1);
	newb = ((Vec *)v1 - 1)->cap * v->esz;
	memcpy(v1, v+1, oldb);
	memset((char *)v1 + oldb, 0, newb - oldb);
	vfree(v+1);
	*(Vec **)vp = v1;
}

void
addins(Ins **pvins, uint *pnins, Ins *i)
{
	if (i->op == Onop)
		return;
	vgrow(pvins, ++(*pnins));
	(*pvins)[(*pnins)-1] = *i;
}

void
addbins(Ins **pvins, uint *pnins, Blk *b)
{
	Ins *i;

	for (i=b->ins; i<&b->ins[b->nins]; i++)
		addins(pvins, pnins, i);
}

char *
pstrdup(Pool pool, const char *s)
{
	size_t n = strlen(s) + 1;
	char *p = (pool == PFn ? alloc_raw : emalloc)(n);
	return memcpy(p, s, n);
}

/* newtmp_n is a positive int at every defined increment. */
static char *
tmpname(const char *prefix, unsigned id)
{
	char digits[sizeof id * CHAR_BIT + 1], *end, *d, *p;
	size_t n = strlen(prefix), len;

	end = digits + sizeof digits;
	d = end;
	do {
		*--d = (char)('0' + id % 10);
		id /= 10;
	} while (id);
	len = (size_t)(end - d);
	p = alloc_raw(n + 2 + len);
	memcpy(p, prefix, n);
	p[n++] = '.';
	memcpy(p + n, d, len);
	p[n + len] = 0;
	return p;
}

char *
strf(Pool pool, char *s, ...)
{
	va_list ap;
	int n;
	char *p;

	va_start(ap, s);
	n = vsnprintf(NULL, 0, s, ap);
	va_end(ap);
	p = (pool == PFn ? alloc_raw : emalloc)(n + 1);
	va_start(ap, s);
	vsnprintf(p, n + 1, s, ap);
	va_end(ap);
	return p;
}

uint32_t
intern(char *s)
{
	Bucket *b;
	uint32_t h;
	uint i, n;

	h = hash(s) & IMask;
	b = &itbl[h];
	n = b->nstr;

	for (i=0; i<n; i++)
		if (strcmp(s, b->str[i]) == 0)
			return h + (i<<IBits);

	if (n == 1<<(32-IBits))
		die("interning table overflow");
	if (n == 0) {
		b->str = vnew(1, sizeof b->str[0], PHeap);
		b->align = vnew(1, sizeof b->align[0], PHeap);
	} else if ((n & (n-1)) == 0) {
		vgrow(&b->str, n+n);
		vgrow(&b->align, n+n);
	}
	b->align[n] = 0;

	b->str[n] = emalloc(strlen(s)+1);
	b->nstr = n + 1;
	strcpy(b->str[n], s);
	return h + (n<<IBits);
}

char *
str(uint32_t id)
{
	assert(id>>IBits < itbl[id&IMask].nstr);
	return itbl[id&IMask].str[id>>IBits];
}

void
setalign(uint32_t id, uint a)
{
	Bucket *b = &itbl[id&IMask];
	uint i = id>>IBits;

	assert(i < b->nstr);
	b->align[i] = a > 128 ? 128 : (uchar)a;
}

uint
getalign(uint32_t id)
{
	Bucket *b = &itbl[id&IMask];
	uint i = id>>IBits;

	assert(i < b->nstr);
	return b->align[i];
}

void
igroup(Blk *b, Ins *i, Ins **i0, Ins **i1)
{
	Ins *ib, *ie;

	ib = b->ins;
	ie = ib + b->nins;
	switch (i->op) {
	case Oblit0:
		*i0 = i;
		*i1 = i + 2;
		return;
	case Oblit1:
		*i0 = i - 1;
		*i1 = i + 1;
		return;
	case_Opar:
		for (; i>ib && ispar((i-1)->op); i--)
			;
		*i0 = i;
		for (; i<ie && ispar(i->op); i++)
			;
		*i1 = i;
		return;
	case Ocall:
	case_Oarg:
		for (; i>ib && isarg((i-1)->op); i--)
			;
		*i0 = i;
		for (; i<ie && i->op != Ocall; i++)
			;
		assert(i < ie);
		*i1 = i + 1;
		return;
	case Osel1:
		for (; i>ib && (i-1)->op == Osel1; i--)
			;
		assert(i->op == Osel0);
		/* fall through */
	case Osel0:
		*i0 = i++;
		for (; i<ie && i->op == Osel1; i++)
			;
		*i1 = i;
		return;
	default:
		if (ispar(i->op))
			goto case_Opar;
		if (isarg(i->op))
			goto case_Oarg;
		*i0 = i;
		*i1 = i + 1;
		return;
	}
}

void
emit(int op, int k, Ref to, Ref arg0, Ref arg1)
{
	if (curi == insb)
		die("emit, too many instructions");
	*--curi = (Ins){
		.op = op, .cls = k,
		.to = to, .arg = {arg0, arg1}
	};
}

void
emiti(Ins i)
{
	emit(i.op, i.cls, i.to, i.arg[0], i.arg[1]);
}

void
idup(Blk *b, Ins *s, ulong n)
{
	vgrow(&b->ins, n);
	icpy(b->ins, s, n);
	b->nins = n;
}

Ins *
icpy(Ins *d, Ins *s, ulong n)
{
	if (n)
		memmove(d, s, n * sizeof(Ins));
	return d + n;
}

static int cmptab[][2] ={
	             /* negation swap */
	[Ciule]      = {Ciugt,   Ciuge},
	[Ciult]      = {Ciuge,   Ciugt},
	[Ciugt]      = {Ciule,   Ciult},
	[Ciuge]      = {Ciult,   Ciule},
	[Cisle]      = {Cisgt,   Cisge},
	[Cislt]      = {Cisge,   Cisgt},
	[Cisgt]      = {Cisle,   Cislt},
	[Cisge]      = {Cislt,   Cisle},
	[Cieq]       = {Cine,    Cieq},
	[Cine]       = {Cieq,    Cine},
	[NCmpI+Cfle] = {-1,      NCmpI+Cfge},
	[NCmpI+Cflt] = {-1,      NCmpI+Cfgt},
	[NCmpI+Cfgt] = {-1,      NCmpI+Cflt},
	[NCmpI+Cfge] = {-1,      NCmpI+Cfle},
	[NCmpI+Cfeq] = {-1,      NCmpI+Cfeq},
	[NCmpI+Cfne] = {-1,      NCmpI+Cfne},
	[NCmpI+Cfo]  = {-1,      NCmpI+Cfo},
	[NCmpI+Cfuo] = {-1,      NCmpI+Cfuo},
};

int
cmpop(int c)
{
	assert(0 <= c && c < NCmp);
	return cmptab[c][1];
}

int
cmpwlneg(int op)
{
	if (INRANGE(op, Ocmpw, Ocmpw1))
		return cmptab[op - Ocmpw][0] + Ocmpw;
	if (INRANGE(op, Ocmpl, Ocmpl1))
		return cmptab[op - Ocmpl][0] + Ocmpl;
	die("not a wl comparison");
}

int
clsmerge(short *pk, short k)
{
	short k1;

	k1 = *pk;
	if (k1 == Kx) {
		*pk = k;
		return 0;
	}
	if ((k1 == Kw && k == Kl) || (k1 == Kl && k == Kw)) {
		*pk = Kw;
		return 0;
	}
	return k1 != k;
}

int
phicls_slow(int t, Tmp *tmp)
{
	int t1;

	t1 = tmp[t].phi;
	if (!t1)
		return t;
	t1 = phicls_slow(t1, tmp);
	tmp[t].phi = t1;
	return t1;
}

uint
phiargn(Phi *p, Blk *b)
{
	uint n;

	if (p)
		for (n=0; n<p->narg; n++)
			if (p->blk[n] == b)
				return n;
	return -1;
}

Ref
phiarg(Phi *p, Blk *b)
{
	uint n;

	n = phiargn(p, b);
	assert(n != -1u && "block not found");
	return p->arg[n];
}

Ref
newtmp(char *prfx, int k,  Fn *fn)
{
	int t;

	t = fn->ntmp++;
	vgrow(&fn->tmp, fn->ntmp);
	memset(&fn->tmp[t], 0, sizeof(Tmp));
	if (prfx)
		fn->tmp[t].name = tmpname(prfx, (unsigned)++newtmp_n);
	fn->tmp[t].cls = k;
	fn->tmp[t].slot = -1;
	fn->tmp[t].nuse = +1;
	fn->tmp[t].ndef = +1;
	return TMP(t);
}

void
chuse(Ref r, int du, Fn *fn)
{
	if (rtype(r) == RTmp)
		fn->tmp[r.val].nuse += du;
}

static inline uint32_t
conhash(int type, Sym sym, int64_t bits_i)
{
	uint64_t h = (uint64_t)bits_i * 11400714819323198485ULL;
	h ^= ((uint64_t)(uint32_t)type << 48)
		^ ((uint64_t)(uint32_t)sym.type << 32)
		^ (uint64_t)sym.id;
	h ^= h >> 33;
	h *= 0xff51afd7ed558ccdULL;
	h ^= h >> 33;
	return (uint32_t)h;
}

static void
conh_insert(Fn *fn, int idx)
{
	Con *c0 = &fn->con[idx];
	uint32_t mask = (uint32_t)(fn->conhcap - 1);
	uint32_t h = conhash(c0->type, c0->sym, c0->bits.i) & mask;
	for (; fn->conh[h]; h = (h + 1) & mask) {
		Con *c1 = &fn->con[fn->conh[h]];
		if (c0->type == c1->type
		&& symeq(c0->sym, c1->sym)
		&& c0->bits.i == c1->bits.i)
			return; /* keep lowest index for exact linear-scan parity */
	}
	fn->conh[h] = idx;
}

static void
conh_sync(Fn *fn)
{
	int need = fn->ncon * 2 + 16;
	if (fn->conhcap < need) {
		int cap = fn->conhcap ? fn->conhcap : 64;
		while (cap < need)
			cap <<= 1;
		fn->conh = alloc((size_t)cap * sizeof fn->conh[0]);
		fn->conhcap = cap;
		fn->conh_n = 1;
	}
	while (fn->conh_n < fn->ncon) {
		conh_insert(fn, fn->conh_n);
		fn->conh_n++;
	}
}

Ref
newcon(Con *c0, Fn *fn)
{
	Con *c1;
	int i;

	if (fn->ncon >= 32) {
		conh_sync(fn);
		uint32_t mask = (uint32_t)(fn->conhcap - 1);
		uint32_t h = conhash(c0->type, c0->sym, c0->bits.i) & mask;
		for (; fn->conh[h]; h = (h + 1) & mask) {
			i = fn->conh[h];
			c1 = &fn->con[i];
			if (c0->type == c1->type
			&& symeq(c0->sym, c1->sym)
			&& c0->bits.i == c1->bits.i)
				return CON(i);
		}
		i = fn->ncon;
		vgrow(&fn->con, ++fn->ncon);
		fn->con[i] = *c0;
		fn->conh[h] = i;
		fn->conh_n = fn->ncon;
		return CON(i);
	}
	for (i=1; i<fn->ncon; i++) {
		c1 = &fn->con[i];
		if (c0->type == c1->type
		&& symeq(c0->sym, c1->sym)
		&& c0->bits.i == c1->bits.i)
			return CON(i);
	}
	vgrow(&fn->con, ++fn->ncon);
	fn->con[i] = *c0;
	return CON(i);
}

Ref
getcon(int64_t val, Fn *fn)
{
	int c;

	if (fn->ncon >= 32) {
		Con c0 = {.type = CBits, .bits.i = val};
		conh_sync(fn);
		uint32_t mask = (uint32_t)(fn->conhcap - 1);
		uint32_t h = conhash(CBits, c0.sym, val) & mask;
		for (; fn->conh[h]; h = (h + 1) & mask) {
			c = fn->conh[h];
			if (fn->con[c].type == CBits
			&& fn->con[c].bits.i == val)
				return CON(c);
		}
		c = fn->ncon;
		vgrow(&fn->con, ++fn->ncon);
		fn->con[c] = c0;
		fn->conh[h] = c;
		fn->conh_n = fn->ncon;
		return CON(c);
	}
	for (c=1; c<fn->ncon; c++)
		if (fn->con[c].type == CBits
		&& fn->con[c].bits.i == val)
			return CON(c);
	vgrow(&fn->con, ++fn->ncon);
	fn->con[c] = (Con){.type = CBits, .bits.i = val};
	return CON(c);
}

int
addcon(Con *c0, Con *c1, int m)
{
	if (m != 1 && c1->type == CAddr)
		return 0;
	if (c0->type == CUndef) {
		*c0 = *c1;
		c0->bits.i *= m;
	} else {
		if (c1->type == CAddr) {
			if (c0->type == CAddr)
				return 0;
			c0->type = CAddr;
			c0->sym = c1->sym;
		}
		c0->bits.i += c1->bits.i * m;
	}
	return 1;
}

int
isconbits(Fn *fn, Ref r, int64_t *v)
{
	Con *c;

	if (rtype(r) == RCon) {
		c = &fn->con[r.val];
		if (c->type == CBits) {
			*v = c->bits.i;
			return 1;
		}
	}
	return 0;
}

/* Hacker's Delight (Warren, Ch. 10, Fig. 10-1):
 * Exact signed division magic multiplier for |d| >= 2, d != -(1 << (W-1)).
 * Pure uint64_t arithmetic (no __int128) for full MSVC/C11 portability.
 */
static MagicS
magic_signed(int64_t d, int W)
{
	uint64_t twoW1, ad, t, anc, q1, r1, q2, r2, delta, mu;
	int64_t m;
	int p, add;

	twoW1 = 1ULL << (W - 1);
	ad = d < 0 ? (uint64_t)(0ULL - (uint64_t)d) : (uint64_t)d;
	t = twoW1 + (d < 0 ? 1ULL : 0ULL);
	anc = t - 1ULL - (t % ad);
	p = W - 1;
	q1 = twoW1 / anc;
	r1 = twoW1 - q1 * anc;
	q2 = twoW1 / ad;
	r2 = twoW1 - q2 * ad;
	do {
		p++;
		q1 = 2ULL * q1;
		r1 = 2ULL * r1;
		if (r1 >= anc) {
			q1++;
			r1 -= anc;
		}
		q2 = 2ULL * q2;
		r2 = 2ULL * r2;
		if (r2 >= ad) {
			q2++;
			r2 -= ad;
		}
		delta = ad - r2;
	} while (q1 < delta || (q1 == delta && r1 == 0));

	mu = q2 + 1ULL;
	if (W == 32) {
		uint32_t m32 = (uint32_t)mu;
		if (d < 0)
			m32 = 0U - m32;
		m = (int64_t)(int32_t)m32;
	} else {
		m = d < 0 ? (int64_t)(0ULL - mu) : (int64_t)mu;
	}
	add = 0;
	if (d > 0 && m < 0)
		add = 1;
	else if (d < 0 && m > 0)
		add = -1;
	return (MagicS){ .m = m, .s = p - W, .add = add };
}

MagicS
magic_s32(int32_t d)
{
	return magic_signed((int64_t)d, 32);
}

MagicS
magic_s64(int64_t d)
{
	return magic_signed(d, 64);
}

void
salloc(Ref rt, Ref rs, Fn *fn)
{
	Ref r0, r1;
	int64_t sz;

	/* we need to make sure
	 * the stack remains aligned
	 * (rsp = 0) mod 16
	 */
	fn->dynalloc = 1;
	if (rtype(rs) == RCon) {
		sz = fn->con[rs.val].bits.i;
		if (sz < 0 || sz >= INT_MAX-15)
			err("invalid alloc size %"PRId64, sz);
		sz = (sz + 15)  & -16;
		emit(Osalloc, Kl, rt, getcon(sz, fn), R);
	} else {
		/* r0 = (r + 15) & -16 */
		r0 = newtmp("isel", Kl, fn);
		r1 = newtmp("isel", Kl, fn);
		emit(Osalloc, Kl, rt, r0, R);
		emit(Oand, Kl, r0, r1, getcon(-16, fn));
		emit(Oadd, Kl, r1, rs, getcon(15, fn));
		if (fn->tmp[rs.val].slot != -1)
			err("unlikely alloc argument %%%s for %%%s",
				fn->tmp[rs.val].name, fn->tmp[rt.val].name);
	}
}

void
bsinit(BSet *bs, uint n)
{
	n = (n + NBit-1) / NBit;
	bs->nt = n;
	bs->t = alloc(n * sizeof bs->t[0]);
}

void
dumpts(BSet *bs, Tmp *tmp, FILE *f)
{
	int t;

	fprintf(f, "[");
	for (t=Tmp0; bsiter(bs, &t); t++)
		fprintf(f, " %s", tmp[t].name);
	fprintf(f, " ]\n");
}

void
runmatch(uchar *code, Num *tn, Ref ref, Ref *var)
{
	Ref stkbuf[20], *stk;
	uchar *s, *pc;
	int bc, i;
	int n, nl, nr;

	assert(rtype(ref) == RTmp);
	stk = stkbuf;
	pc = code;
	while ((bc = *pc))
		switch (bc) {
		case 1: /* pushsym */
		case 2: /* push */
			assert(stk < &stkbuf[20]);
			assert(rtype(ref) == RTmp);
			nl = tn[ref.val].nl;
			nr = tn[ref.val].nr;
			if (bc == 1 && nl > nr) {
				*stk++ = tn[ref.val].l;
				ref = tn[ref.val].r;
			} else {
				*stk++ = tn[ref.val].r;
				ref = tn[ref.val].l;
			}
			pc++;
			break;
		case 3: /* set */
			var[*++pc] = ref;
			if (*(pc + 1) == 0)
				return;
			/* fall through */
		case 4: /* pop */
			assert(stk > &stkbuf[0]);
			ref = *--stk;
			pc++;
			break;
		case 5: /* switch */
			assert(rtype(ref) == RTmp);
			n = tn[ref.val].n;
			s = pc + 1;
			for (i=*s++; i>0; i--, s++)
				if (n == *s++)
					break;
			pc += *s;
			break;
		default: /* jump */
			assert(bc >= 10);
			pc = code + (bc - 10);
			break;
		}
}

static int
slotref(Fn *fn, Ref r, int reg)
{
	Mem *m;

	if (rtype(r) == RSlot || (reg >= 0 && req(r, TMP(reg))))
		return 1;
	if (rtype(r) == RMem) {
		m = &fn->mem[r.val];
		return slotref(fn, m->base, reg) || slotref(fn, m->index, reg);
	}
	return 0;
}

/* No stack slot is read, written or addressed anywhere in fn (incoming
 * stack arguments included) and register reg (when >= 0, e.g. the link
 * register) is never named: the frame pointer is then never needed. */
int
qbe_noslot(Fn *fn, int reg)
{
	Blk *b;
	Ins *i;

	for (b=fn->start; b; b=b->link) {
		if (slotref(fn, b->jmp.arg, reg))
			return 0;
		for (i=b->ins; i<&b->ins[b->nins]; i++)
			if (slotref(fn, i->to, reg) || slotref(fn, i->arg[0], reg)
			|| slotref(fn, i->arg[1], reg))
				return 0;
	}
	return 1;
}

/* fn never hands a callee a pointer into its own frame: no slot address
 * (Oaddr), no dynamic allocation, no pointer derived from sp (outgoing
 * stack arguments). Popping the frame before a call is then safe. */
static int
tailfn(Fn *fn)
{
	Blk *b;
	Ins *i;

	if (fn->vararg || fn->dynalloc)
		return 0;
	for (b=fn->start; b; b=b->link)
		for (i=b->ins; i<&b->ins[b->nins]; i++) {
			if (i->op == Oaddr || i->op == Osalloc)
				return 0;
			if ((isreg(i->arg[0]) && (T.rglob & BIT(i->arg[0].val)))
			|| (isreg(i->arg[1]) && (T.rglob & BIT(i->arg[1].val))))
				return 0;
		}
	return 1;
}

static int
emptyblk(Blk *b)
{
	Ins *i;

	if (b->phi)
		return 0;
	for (i=b->ins; i<&b->ins[b->nins]; i++)
		if (i->op != Onop && i->op != Odbgloc)
			return 0;
	return 1;
}

/* The block whose Jret0 ends the path out of b, when nothing but empty
 * blocks lies between. */
static Blk *
retblk(Blk *b)
{
	Blk *t;
	int hop;

	if (b->jmp.type == Jret0)
		return b;
	if (b->jmp.type != Jjmp)
		return 0;
	for (t=b->s1, hop=0; t && hop<4; t=t->s1, hop++) {
		if (!emptyblk(t))
			return 0;
		if (t->jmp.type == Jret0)
			return t;
		if (t->jmp.type != Jjmp || t->s1 == t)
			return 0;
	}
	return 0;
}

/* The direct call ending b when nothing the emitters turn into code
 * follows it: the registers at the return are then exactly those the
 * callee returns with, so the callee may return to fn's caller itself. */
static Ins *
tailins(Fn *fn, Blk *b)
{
	Ins *i;
	Con *c;

	for (i=&b->ins[b->nins]; i>b->ins;) {
		--i;
		if (i->op == Onop || i->op == Odbgloc)
			continue;
		if (i->op == Ocopy && req(i->to, i->arg[0]))
			continue;
		if (i->op != Ocall || rtype(i->arg[0]) != RCon)
			return 0;
		c = &fn->con[i->arg[0].val];
		if (c->type != CAddr || (c->sym.type & SThr) || c->bits.i)
			return 0;
		/* simpljmp merged the returns into one block without their
		 * registers: what they returned is kept in fn->retarg */
		if (fn->retok != 1)
			return 0;
		if (!req(fn->retarg, R)) {
			if (rtype(fn->retarg) != RCall || rtype(i->arg[1]) != RCall)
				return 0;
			if (T.retregs(fn->retarg, 0) & ~T.retregs(i->arg[1], 0))
				return 0;
		}
		return i;
	}
	return 0;
}

/* Which calls leave as jumps. A frame-free result (every call a tail
 * call, epi0 == 0) takes them all. Otherwise a call followed by the
 * return in its own block always shrinks (the ret goes); calls that
 * jump to a shared return block are taken all together when that block
 * then dies and the bytes do not grow, else one by one where their own
 * epilogue copy costs no more than the call and the jump it replaces. */
void
qbe_tailplan(Fn *fn, TailPlan *tp, TailCost *c)
{
	Blk *b, *rb;
	Ins *i, **cand;
	uint n, ncall, ncand, *ref, *k;
	int64_t *old;
	int epi;

	tp->tc = alloc(fn->nblk * sizeof tp->tc[0]);
	tp->dead = alloc(fn->nblk);
	memset(tp->tc, 0, fn->nblk * sizeof tp->tc[0]);
	memset(tp->dead, 0, fn->nblk);
	tp->ntail = 0;
	ncall = 0;
	for (b=fn->start; b; b=b->link)
		for (i=b->ins; i<&b->ins[b->nins]; i++)
			ncall += i->op == Ocall;
	tp->nkeep = ncall;
	if (ncall == 0 || !tailfn(fn))
		return;
	cand = alloc(fn->nblk * sizeof cand[0]);
	ref = alloc(fn->nblk * sizeof ref[0]);
	k = alloc(fn->nblk * sizeof k[0]);
	old = alloc(fn->nblk * sizeof old[0]);
	memset(cand, 0, fn->nblk * sizeof cand[0]);
	memset(ref, 0, fn->nblk * sizeof ref[0]);
	memset(k, 0, fn->nblk * sizeof k[0]);
	memset(old, 0, fn->nblk * sizeof old[0]);
	ncand = 0;
	for (b=fn->start; b; b=b->link) {
		if (b->s1)
			ref[b->s1->id]++;
		if (b->s2)
			ref[b->s2->id]++;
		if (b->jmp.type == Jjtbl)
			for (n=0; n<b->njtbl; n++)
				ref[b->jtbl[n]->id]++;
		rb = retblk(b);
		if (rb && (cand[b->id] = tailins(fn, b)))
			ncand++;
	}
	epi = c->epi;
	if (ncand == ncall && c->epi0 == 0)
		epi = -1; /* frame-free: take every candidate */
	for (b=fn->start; b; b=b->link) {
		if (!cand[b->id] || b->jmp.type != Jjmp || epi < 0)
			continue;
		/* what the call, its jump to the return block and (counted
		 * once) that block cost when b keeps its call */
		k[b->s1->id]++;
		old[b->s1->id] += c->call + (b->link == b->s1 ? 0 : c->br);
	}
	for (b=fn->start; b; b=b->link) {
		if (!cand[b->id])
			continue;
		if (epi >= 0 && b->jmp.type == Jjmp) {
			rb = b->s1;
			if (rb->jmp.type == Jret0 && k[rb->id] == ref[rb->id]
			&& rb != fn->start) {
				/* the return block dies when all of them leave */
				if (k[rb->id] * (int64_t)(epi + c->jump)
				> old[rb->id] + epi + c->ret)
					continue;
			} else if (epi + c->jump > c->call
				+ (b->link == rb ? 0 : c->br))
				continue;
		}
		tp->tc[b->id] = cand[b->id];
		tp->ntail++;
	}
	/* an empty return block every reference of which now jumps away */
	memset(k, 0, fn->nblk * sizeof k[0]);
	for (b=fn->start; b; b=b->link)
		if (tp->tc[b->id] && b->jmp.type == Jjmp)
			k[b->s1->id]++;
	for (b=fn->start; b; b=b->link)
		if (b != fn->start && b->jmp.type == Jret0 && emptyblk(b)
		&& ref[b->id] && ref[b->id] == k[b->id])
			tp->dead[b->id] = 1;
	tp->nkeep = ncall - tp->ntail;
}
