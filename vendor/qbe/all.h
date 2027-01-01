#include <assert.h>
#include <inttypes.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAKESURE(what, x) typedef char make_sure_##what[(x)?1:-1]
#define die(...) die_(__FILE__, __VA_ARGS__)

typedef unsigned char uchar;
typedef unsigned int uint;
typedef unsigned long ulong;
typedef unsigned long long bits;

typedef struct BSet BSet;
typedef struct Ref Ref;
typedef struct Op Op;
typedef struct Ins Ins;
typedef struct Phi Phi;
typedef struct Blk Blk;
typedef struct Use Use;
typedef struct Sym Sym;
typedef struct Num Num;
typedef struct Alias Alias;
typedef struct Tmp Tmp;
typedef struct Con Con;
typedef struct Addr Mem;
typedef struct Fn Fn;
typedef struct Typ Typ;
typedef struct Field Field;
typedef struct Dat Dat;
typedef struct Lnk Lnk;
typedef struct Target Target;

enum {
	NIns    = 1 << 20,
	NAlign  = 3,
	NField  = 32,
	NBit    = CHAR_BIT * sizeof(bits),
};

struct Target {
	char name[16];
	char apple;
	char windows;
	int gpr0;   /* first general purpose reg */
	int ngpr;
	int fpr0;   /* first floating point reg */
	int nfpr;
	bits rglob; /* globally live regs (e.g., sp, fp) */
	int nrglob;
	int *rsave; /* caller-save */
	int nrsave[2];
	bits (*retregs)(Ref, int[2]);
	bits (*argregs)(Ref, int[2]);
	int (*memargs)(int);
	void (*abi0)(Fn *);
	void (*abi1)(Fn *);
	void (*isel)(Fn *);
	void (*emitfn)(Fn *, FILE *);
	void (*emitfin)(FILE *);
	char asloc[4];
	char assym[4];
	uint cansel:1;
	uint canfsel:1;
	bits jtblclob; /* scratch regs clobbered by jtbl */
	int njtblclob;
	int jtblidx; /* scratch that can hold a dying table selector */
};

#define BIT(n) ((bits)1 << (n))

enum {
	RXX = 0,
	Tmp0 = NBit, /* first non-reg temporary */
};

struct BSet {
	uint nt;
	bits *t;
};

struct Ref {
	uint type:3;
	uint val:29;
};

enum {
	RTmp,
	RCon,
	RInt,
	RType, /* last kind to come out of the parser */
	RSlot,
	RCall,
	RMem,
};

#define R        (Ref){RTmp, 0}
#define UNDEF    (Ref){RCon, 0}  /* represents uninitialized data */
#define CON_Z    (Ref){RCon, 1}
#define TMP(x)   (Ref){RTmp, x}
#define CON(x)   (Ref){RCon, x}
#define SLOT(x)  mkslot(x)
#define TYPE(x)  (Ref){RType, x}
#define CALL(x)  (Ref){RCall, x}
#define MEM(x)   (Ref){RMem, x}
#define INT(x)   (Ref){RInt, (x)&0x1fffffff}

MAKESURE(ref_is_u32, sizeof(Ref) == sizeof(uint32_t));

static inline uint32_t ref_bits(Ref r)
{
	uint32_t u;
	memcpy(&u, &r, sizeof u);
	return u;
}

static inline int req(Ref a, Ref b)
{
	return ref_bits(a) == ref_bits(b);
}

static inline int rtype(Ref r)
{
	return ref_bits(r) == 0 ? -1 : (int)r.type;
}

static inline int rsval(Ref r)
{
	return ((int)r.val ^ 0x10000000) - 0x10000000;
}

enum CmpI {
	Cieq,
	Cine,
	Cisge,
	Cisgt,
	Cisle,
	Cislt,
	Ciuge,
	Ciugt,
	Ciule,
	Ciult,
	NCmpI,
};

enum CmpF {
	Cfeq,
	Cfge,
	Cfgt,
	Cfle,
	Cflt,
	Cfne,
	Cfo,
	Cfuo,
	NCmpF,
	NCmp = NCmpI + NCmpF,
};

enum O {
	Oxxx,
#define O(op, x, y) O##op,
	#include "ops.h"
	NOp,
};

enum J {
	Jxxx,
#define JMPS(X)                                 \
	X(retw)   X(retl)   X(rets)   X(retd)   \
	X(retsb)  X(retub)  X(retsh)  X(retuh)  \
	X(retc)   X(ret0)   X(jmp)    X(jnz)    \
	X(jfieq)  X(jfine)  X(jfisge) X(jfisgt) \
	X(jfisle) X(jfislt) X(jfiuge) X(jfiugt) \
	X(jfiule) X(jfiult) X(jffeq)  X(jffge)  \
	X(jffgt)  X(jffle)  X(jfflt)  X(jffne)  \
	X(jffo)   X(jffuo)  X(hlt)    X(jtbl)
#define X(j) J##j,
	JMPS(X)
#undef X
	NJmp
};

enum {
	Ocmpw = Oceqw,
	Ocmpw1 = Ocultw,
	Ocmpl = Oceql,
	Ocmpl1 = Ocultl,
	Ocmps = Oceqs,
	Ocmps1 = Ocuos,
	Ocmpd = Oceqd,
	Ocmpd1 = Ocuod,
	Oalloc = Oalloc4,
	Oalloc1 = Oalloc16,
	Oflag = Oflagieq,
	Oflag1 = Oflagfuo,
	Oxsel = Oxselieq,
	Oxsel1 = Oxselfuo,
	NPubOp = Onop,
	Jjf = Jjfieq,
	Jjf1 = Jjffuo,
};

#define INRANGE(x, l, u) ((unsigned)(x) - l <= u - l) /* linear in x */
#define isstore(o) INRANGE(o, Ostoreb, Ostored)
#define isload(o) INRANGE(o, Oloadsb, Oload)
#define isvstore(o) ((o) == Ostorevh || (o) == Ostorevw)
#define isvload(o) ((o) == Oloadvuh || (o) == Oloadvuw)
#define isalloc(o) INRANGE(o, Oalloc4, Oalloc16)
#define isext(o) INRANGE(o, Oextsb, Oextuw)
#define ispar(o) INRANGE(o, Opar, Opare)
#define isarg(o) INRANGE(o, Oarg, Oargv)
#define isret(j) INRANGE(j, Jretw, Jret0)
#define isparbh(o) INRANGE(o, Oparsb, Oparuh)
#define isargbh(o) INRANGE(o, Oargsb, Oarguh)
#define isretbh(j) INRANGE(j, Jretsb, Jretuh)
#define isxsel(o) INRANGE(o, Oxsel, Oxsel1)

enum {
	Kx = -1, /* "top" class (see usecheck() and clsmerge()) */
	Kw,
	Kl,
	Ks,
	Kd
};

#define KWIDE(k) ((k)&1)
#define KBASE(k) ((k)>>1)

struct Op {
	char *name;
	short argcls[2][4];
	uint canfold:1;
	uint hasid:1;     /* op identity value? */
	uint idval:1;     /* identity value 0/1 */
	uint commutes:1;  /* commutative op? */
	uint assoc:1;     /* associative op? */
	uint idemp:1;     /* idempotent op? */
	uint cmpeqwl:1;   /* Kl/Kw cmp eq/ne? */
	uint cmplgtewl:1; /* Kl/Kw cmp lt/gt/le/ge? */
	uint eqval:1;     /* 1 for eq; 0 for ne */
	uint pinned:1;    /* GCM pinned op? */
};

struct Ins {
	uint op:30;
	uint cls:2;
	Ref to;
	Ref arg[2];
};

struct Phi {
	Ref to;
	short cls;
	int visit;
	uint narg;
	Ref *arg;
	Blk **blk;
	Phi *link;
};

struct Blk {
	Phi *phi;
	Ins *ins;
	uint nins;
	struct {
		short type;
		Ref arg;
	} jmp;
	Blk *s1;
	Blk *s2;
	Blk **jtbl;
	uint32_t njtbl;
	Blk *jtbl_owner;
	Blk *link;

	uint id;
	uint visit;
	uint reachgen;

	Blk *idom;
	Blk *dom, *dlink;
	Blk **fron;
	uint nfron;
	int depth;

	Blk **pred;
	uint npred;
	BSet in[1], out[1], gen[1];
	uint in_lo, in_hi;
	uint out_lo, out_hi;
	int *livein_t;
	int *liveout_t;
	int nlivein_t;
	int nliveout_t;
	bits livein_r;
	bits liveout_r;
	int nlive[2];
	int loop;
	char hascall;
	char loopcall;
	char istramp;
	char *name;
};

struct Use {
	enum {
		UXXX,
		UPhi,
		UIns,
		UJmp,
	} type;
	uint bid;
	union {
		Ins *ins;
		Phi *phi;
	} u;
};

struct Sym {
	enum {
		SGlo  = 0, /* direct access */
		SThr  = 1, /* local-exec TLS */
		SExt  = 2, /* GOT/PLT access */
		SExtThr = SExt|SThr, /* initial-exec TLS */
		SPriv = 4, /* compiler-private TU-local symbol (distinct from user symbols) */
	} type;
	uint32_t id;
};

struct Num {
	uchar n;
	uchar nl, nr;
	Ref l, r;
};

enum {
	NoAlias,
	MayAlias,
	MustAlias
};

struct Alias {
	enum {
		ABot = 0,
		ALoc = 1, /* stack local */
		ACon = 2,
		AEsc = 3, /* stack escaping */
		ASym = 4,
		AUnk = 6,
	#define astack(t) ((t) & 1)
	} type;
	int base;
	int64_t offset;
	union {
		Sym sym;
		struct {
			int sz; /* -1 if > NBit */
			bits m;
		} loc;
	} u;
	Alias *slot;
};

struct Tmp {
	char *name;
	Ins *def;
	Use *use;
	uint ndef, nuse;
	uint bid; /* id of a defining block */
	uint cost;
	int slot; /* -1 for unset */
	short cls;
	struct {
		int r;  /* register or -1 */
		int w;  /* weight */
		bits m; /* avoid these registers */
	} hint;
	int phi;
	Alias alias;
	enum {
		WFull,
		Wsb, /* must match Oload/Oext order */
		Wub,
		Wsh,
		Wuh,
		Wsw,
		Wuw
	} width;
	int visit;
	uint gcmbid;
};

struct Con {
	enum {
		CUndef,
		CBits,
		CAddr,
	} type;
	Sym sym;
	union {
		int64_t i;
		double d;
		float s;
	} bits;
	char flt; /* 1 to print as s, 2 to print as d */
};

typedef struct Addr Addr;

struct Addr { /* amd64 addressing */
	Con offset;
	Ref base;
	Ref index;
	int scale;
};

struct Lnk {
	char export;
	char weak;
	char thread;
	char common;
	char align;
	char priv;
	char *sec;
	char *secf;
};

typedef struct AllocSlot AllocSlot;
struct AllocSlot {
	int slot;
	int sz;
	int align;
};

struct Fn {
	Blk *start;
	Tmp *tmp;
	Con *con;
	Mem *mem;
	int ntmp;
	int ncon;
	int nmem;
	int *conh;
	int conhcap;
	int conh_n;
	uint nblk;
	uint reachgen;
	int retty; /* index in typ[], -1 if no aggregate return */
	Ref retr;
	Ref retarg; /* return registers (CALL) all Jret0 agreed on before simpljmp */
	int retok; /* 1: retarg is valid (first simpljmp); 0: not yet; -1: none or differing */
	Blk **rpo;
	bits reg;
	int slot;
	int firstspill; /* first compiler-private spill slot */
	AllocSlot *allocs;
	int nalloc;
	int salign;
	char vararg;
	char dynalloc;
	char leaf;
	char *name;
	Lnk lnk;
};

struct Typ {
	char *name;
	char isdark;
	char isunion;
	int align;
	uint64_t size;
	uint nunion;
	struct Field {
		enum {
			FEnd,
			Fb,
			Fh,
			Fw,
			Fl,
			Fs,
			Fd,
			FPad,
			FTyp,
		} type;
		uint len; /* or index in typ[] for FTyp */
	} (*fields)[NField+1];
};

struct Dat {
	enum {
		DStart,
		DEnd,
		DB,
		DH,
		DW,
		DL,
		DZ
	} type;
	char *name;
	Lnk *lnk;
	union {
		int64_t num;
		double fltd;
		float flts;
		char *str;
		struct {
			char *name;
			int64_t off;
		} ref;
	} u;
	char isref;
	char isstr;
};

/* main.c */
extern Target T;
extern char debug['Z'+1];
extern int strict_jnz;
extern int win_seh; /* amd64_win: emit .seh_* unwind directives */

/* check.c (K1: -K / PION_QBE_CHECK=1) */
extern int qbe_check;
extern int objmode;
extern int qbe_check_sp; /* the stack pointer, set by <target>_check_abi */
void qbe_check_init(void);
void qbe_check_fn(Fn *);
void qbe_check_abifail(char *, int) __attribute__((noreturn));
void qbe_check_abitab(int *, int *, int **, int *, char *(*)(int));
void amd64_check_abi(void);
void arm64_check_abi(void);
void rv64_check_abi(void);

/* util.c */
typedef enum {
	PHeap, /* free() necessary */
	PFn, /* discarded after processing the function */
	PFnRaw, /* PFn vector whose tail is never read zeroed */
} Pool;

typedef struct Vec Vec;
struct Vec {
	ulong mag;
	Pool pool;
	size_t esz;
	ulong cap;
	union {
		long long ll;
		long double ld;
		void *ptr;
	} align[];
};

enum {
	VMag = 0xcabba9e,
};

extern Typ *typ;
extern Ins insb[NIns], *curi;
uint32_t hash(char *);
void die_(char *, char *, ...) __attribute__((noreturn));

static inline Ref mkslot(int s)
{
	if (s < -(1 << 28) || s >= (1 << 28))
		die("qbe: stack slot index out of 29-bit range");
	return (Ref){RSlot, (uint)s & 0x1fffffffu};
}
void *emalloc(size_t);
void *alloc(size_t);
void *alloc_raw(size_t);
void freeall(void);
void util_reset(void);
void *vnew(ulong, size_t, Pool);
void *vnew_raw(ulong, size_t);
void *fntmp_buf(void);
void vfree(void *);
void vgrow_slow(void *, ulong);
static inline void
vgrow(void *vp, ulong len)
{
	Vec *v = *(Vec **)vp - 1;
	assert(v + 1 && v->mag == VMag);
	if (v->cap >= len)
		return;
	vgrow_slow(vp, len);
}
void addins(Ins **, uint *, Ins *);
void addbins(Ins **, uint *, Blk *);
char *pstrdup(Pool, const char *);
/* Direct tail calls of the arm64 and amd64 SysV emitters (never COFF):
 * tc[b->id] is the direct call that ends block b and leaves as a jump
 * once the frame is torn down; dead[b->id] marks an empty return block
 * reached only from such blocks; nkeep counts the calls left. */
typedef struct {
	Ins **tc;
	char *dead;
	uint ntail;
	uint nkeep;
} TailPlan;
/* Code bytes the target spends, so that a tail call is taken only where
 * it does not grow the function: a direct call, a tail jump, a jump to
 * another block, a return, the epilogue with the frame kept (epi) and
 * the epilogue once every call is a tail call (epi0, 0 when frame-free). */
typedef struct {
	int call, jump, br, ret;
	int epi, epi0;
} TailCost;
void qbe_tailplan(Fn *, TailPlan *, TailCost *);
int qbe_noslot(Fn *, int);
char *strf(Pool, char *, ...);
uint32_t intern(char *);
char *str(uint32_t);
void setalign(uint32_t, uint);
uint getalign(uint32_t);
static inline int
isreg(Ref r)
{
	return rtype(r) == RTmp && r.val < Tmp0;
}
static inline int
iscmp(int op, int *pk, int *pc)
{
	if (Ocmpw <= op && op <= Ocmpw1) {
		*pc = op - Ocmpw;
		*pk = Kw;
	}
	else if (Ocmpl <= op && op <= Ocmpl1) {
		*pc = op - Ocmpl;
		*pk = Kl;
	}
	else if (Ocmps <= op && op <= Ocmps1) {
		*pc = NCmpI + op - Ocmps;
		*pk = Ks;
	}
	else if (Ocmpd <= op && op <= Ocmpd1) {
		*pc = NCmpI + op - Ocmpd;
		*pk = Kd;
	}
	else
		return 0;
	return 1;
}
void igroup(Blk *, Ins *, Ins **, Ins **);
static inline void
emit(int op, int k, Ref to, Ref arg0, Ref arg1)
{
	if (curi == insb)
		die("emit, too many instructions");
	*--curi = (Ins){
		.op = op, .cls = k,
		.to = to, .arg = {arg0, arg1}
	};
}
static inline void
emiti(Ins i)
{
	if (curi == insb)
		die("emit, too many instructions");
	*--curi = i;
}
void idup(Blk *, Ins *, ulong);
Ins *icpy(Ins *, Ins *, ulong);
int cmpop(int);
int cmpwlneg(int);
int clsmerge(short *, short);
int phicls_slow(int, Tmp *);
static inline int
phicls(int t, Tmp *tmp)
{
	int p = tmp[t].phi;
	if (!p)
		return t;
	return tmp[p].phi ? phicls_slow(t, tmp) : p;
}
uint phiargn(Phi *, Blk *);
Ref phiarg(Phi *, Blk *);
Ref newtmp(char *, int, Fn *);
void chuse(Ref, int, Fn *);
static inline int
symeq(Sym s0, Sym s1)
{
	return s0.type == s1.type && s0.id == s1.id;
}
Ref newcon(Con *, Fn *);
Ref getcon(int64_t, Fn *);
int addcon(Con *, Con *, int);
int isconbits(Fn *fn, Ref r, int64_t *v);
typedef struct {
	int64_t m;
	int s;
	int add;
} MagicS;
MagicS magic_s32(int32_t);
MagicS magic_s64(int64_t);
void salloc(Ref, Ref, Fn *);
void dumpts(BSet *, Tmp *, FILE *);
void runmatch(uchar *, Num *, Ref, Ref *);
void bsinit(BSet *, uint);

MAKESURE(NBit_is_64, NBit == 64);

static inline uint
bs_popcnt(bits b)
{
#if (defined(__GNUC__) || defined(__clang__)) && \
	(defined(__POPCNT__) || defined(__aarch64__) || defined(_M_ARM64))
	return (uint)__builtin_popcountll(b);
#else
	b -= (b >> 1) & 0x5555555555555555ULL;
	b = (b & 0x3333333333333333ULL) + ((b >> 2) & 0x3333333333333333ULL);
	b = (b + (b >> 4)) & 0x0f0f0f0f0f0f0f0fULL;
	return (uint)((b * 0x0101010101010101ULL) >> 56);
#endif
}

static inline int
bs_firstbit(bits b)
{
#if defined(__GNUC__) || defined(__clang__)
	/* bsiter only calls bs_firstbit on a nonzero word. */
	return __builtin_ctzll(b);
#else
	int n = 0;
	if (!(b & 0xffffffff)) {
		n += 32;
		b >>= 32;
	}
	if (!(b & 0xffff)) {
		n += 16;
		b >>= 16;
	}
	if (!(b & 0xff)) {
		n += 8;
		b >>= 8;
	}
	if (!(b & 0xf)) {
		n += 4;
		b >>= 4;
	}
	n += (char[16]){4,0,1,0,2,0,1,0,3,0,1,0,2,0,1,0}[b & 0xf];
	return n;
#endif
}

static inline uint
bsmax(BSet *bs)
{
	return bs->nt * NBit;
}

static inline void
bszero(BSet *bs)
{
	if (bs->nt)
		memset(bs->t, 0, bs->nt * sizeof bs->t[0]);
}

static inline uint
bscount(BSet *bs)
{
	uint i, n = 0;
	for (i = 0; i < bs->nt; i++)
		n += bs_popcnt(bs->t[i]);
	return n;
}

static inline void
bsset(BSet *bs, uint elt)
{
	assert(elt < bsmax(bs));
	bs->t[elt/NBit] |= BIT(elt%NBit);
}

static inline void
bsclr(BSet *bs, uint elt)
{
	assert(elt < bsmax(bs));
	bs->t[elt/NBit] &= ~BIT(elt%NBit);
}

static inline void
bscopy(BSet *a, BSet *b)
{
	assert(a->nt == b->nt);
	if (a->nt && a->t != b->t)
		memmove(a->t, b->t, a->nt * sizeof a->t[0]);
}

static inline void
bsunion(BSet *a, BSet *b)
{
	uint i;
	assert(a->nt == b->nt);
	for (i = 0; i < a->nt; i++)
		a->t[i] |= b->t[i];
}

static inline void
bsinter(BSet *a, BSet *b)
{
	uint i;
	assert(a->nt == b->nt);
	for (i = 0; i < a->nt; i++)
		a->t[i] &= b->t[i];
}

static inline void
bsdiff(BSet *a, BSet *b)
{
	uint i;
	assert(a->nt == b->nt);
	for (i = 0; i < a->nt; i++)
		a->t[i] &= ~b->t[i];
}

static inline int
bsequal(BSet *a, BSet *b)
{
	assert(a->nt == b->nt);
	return !a->nt || !memcmp(a->t, b->t, a->nt * sizeof a->t[0]);
}

/* iterates on a bitset:
 *   for (i=0; bsiter(set, &i); i++)
 *       use(i);
 */
static inline int
bsiter(BSet *bs, int *elt)
{
	bits b;
	uint t, i;

	i = *elt;
	t = i / NBit;
	if (t >= bs->nt)
		return 0;
	b = bs->t[t];
	b &= ~(BIT(i % NBit) - 1);
	while (!b) {
		++t;
		while (t < bs->nt && bs->nt - t >= 4 &&
		       !(bs->t[t] | bs->t[t+1] | bs->t[t+2] | bs->t[t+3]))
			t += 4;
		if (t >= bs->nt)
			return 0;
		b = bs->t[t];
	}
	*elt = NBit * t + bs_firstbit(b);
	return 1;
}

static inline int
bshas(BSet *bs, uint elt)
{
	assert(elt < bs->nt * NBit);
	return (bs->t[elt/NBit] & BIT(elt%NBit)) != 0;
}

/* parse.c */
extern Op optab[NOp];
static inline int
argcls(Ins *i, int n)
{
	return optab[i->op].argcls[n][i->cls];
}
void parse(FILE *, char *, void (char *), void (Dat *), void (Fn *));
void printfn(Fn *, FILE *);
void printref(Ref, Fn *, FILE *);
void err(char *, ...) __attribute__((noreturn));

/* abi.c */
void elimsb(Fn *);

/* cfg.c */
Blk *newblk(void);
void fillpreds(Fn *);
void fillcfg(Fn *);
void filldom(Fn *);
int sdom(Blk *, Blk *);
int dom(Blk *, Blk *);
void fillfron(Fn *);
void loopiter(Fn *, void (*)(Blk *, Blk *));
void filldepth(Fn *);
Blk *lca(Blk *, Blk *);
int fillloop(Fn *);
void simpljmp(Fn *);
int reaches(Fn *, Blk *, Blk *);
int reachesnotvia(Fn *, Blk *, Blk *, Blk *);
int ifgraph(Blk *, Blk **, Blk **, Blk **);
void simplcfg(Fn *);
int threadjmp(Fn *);

/* mem.c */
int promote(Fn *);
int coalesce(Fn *);

/* alias.c */
void fillalias(Fn *);
void getalias(Alias *, Ref, Fn *);
int alias(Ref, int, int, Ref, int, int *, Fn *);
int escapes(Ref, Fn *);

/* load.c */
int loadsz(Ins *);
int storesz(Ins *);
int loadopt(Fn *);

/* ssa.c */
void adduse(Tmp *, int, Blk *, ...);
void filluse(Fn *);
int ssa(Fn *);
void ssacheck(Fn *);

/* copy.c */
int narrowpars(Fn *fn);
int narrow_ext32_uses(Fn *fn);
void widen_load_ext32(Fn *fn);
Ref copyref(Fn *, Blk *, Ins *);
Ref phicopyref(Fn *, Blk *, Phi *);

/* fold.c */
int foldint(Con *, int, int, Con *, Con *);
Ref foldref(Fn *, Ins *);
int bitopt(Fn *, int *);

/* gvn.c */
extern Ref con01[2];  /* 0 and 1 */
int zeroval(Fn *, Blk *, Ref, int, int *);
void gvn(Fn *);

/* gcm.c */
int pinned(Ins *);
int pinned_fn(Fn *, Ins *);
void gcm(Fn *);

/* ifopt.c */
int ifconvert(Fn *fn);
int selmask(Fn *fn);

/* simpl.c */
void simpl(Fn *);

/* live.c */
void liveon(BSet *, Blk *, Blk *);
void filllive(Fn *);
void live_free_scratch(void);

/* spill.c */
void fillcost(Fn *);
void spill(Fn *);

/* postopt.c */
void compact_spill_slots(Fn *);
void postopt_free_scratch(void);
void sort_slot_runs(Fn *);

/* rega.c */
void rega(Fn *);

/* emit.c */
/* `init_consts`, `init_consts__body` or `init_chunk_<digits>`: the names
 * `qbe_p3.pion` gives a package's constant initializers after its prefix. */
static inline int
pion_is_init_const_suffix(const char *s)
{
	if (strcmp(s, "init_consts") == 0 || strcmp(s, "init_consts__body") == 0)
		return 1;
	if (strncmp(s, "init_chunk_", 11) != 0 || s[11] == '\0')
		return 0;
	for (s += 11; *s; s++)
		if (*s < '0' || *s > '9')
			return 0;
	return 1;
}

/* Functions that run exactly once before the user's `main` body: the C
 * entry `main` and the compiler-generated constant initializers it calls
 * across the whole package graph: `pion_init_const*`, `pion_icp_*`,
 * `pion_unit_init_all_*`, and `pion_<prefix>init_{consts,consts__body,
 * chunk_<n>}` where <prefix> is empty or `qbe_pkg_prefix_for`'s
 * `pkg_<alnum>_` / `pkg_0L<len>_<len chars>_` (so a package's own
 * `pion_pkg_<p>_fn_init_consts` stays out).
 * ELF writers place them in `.text.startup.<sym>` instead of `.text.<sym>`
 * so the linker packs them into a few adjacent pages instead of faulting
 * in one fault-around window per initializer scattered across `.text`. */
static inline int
pion_is_startup_sym(const char *n)
{
	if (strcmp(n, "main") == 0 ||
	    strncmp(n, "pion_init_const", 15) == 0 ||
	    strncmp(n, "pion_icp_", 9) == 0 ||
	    strncmp(n, "pion_unit_init_all_", 19) == 0)
		return 1;
	if (strncmp(n, "pion_", 5) != 0)
		return 0;
	n += 5;
	if (strncmp(n, "pkg_", 4) == 0) {
		n += 4;
		if (n[0] == '0' && n[1] == 'L') {
			unsigned long len = 0;
			for (n += 2; *n >= '0' && *n <= '9'; n++)
				len = len * 10 + (unsigned long)(*n - '0');
			if (*n != '_' || strlen(n + 1) < len + 1)
				return 0;
			n += 1 + len;
		} else {
			const char *p = n;
			while ((*n >= 'a' && *n <= 'z') || (*n >= 'A' && *n <= 'Z') || (*n >= '0' && *n <= '9'))
				n++;
			if (n == p)
				return 0;
		}
		if (*n != '_')
			return 0;
		n++;
	}
	return pion_is_init_const_suffix(n);
}
void emitfnlnk(char *, Lnk *, FILE *);
int is_pion_internal_sym(const char *);
void emitdat(Dat *, FILE *);
void emitdbgfile(char *, FILE *);
void emitdbgloc(uint, uint, FILE *);
int stashbits(bits, int);
void iterstash(void (*)(int, bits, int, void *), void *);
void emit_reset(void);
void elf_emitfnfin(char *, FILE *);
void elf_emitfin(FILE *);
void macho_emitfin(FILE *);
void pe_addrsig_sym(char *);
void pe_emitfin(FILE *);

/* Shared direct object-writer definitions (PE/COFF & ELF64) */
#define IMAGE_FILE_MACHINE_AMD64         0x8664u
#define IMAGE_FILE_MACHINE_ARM64         0xaa64u
/* GNU BFD reads the standard COFF symbol SectionNumber as signed 16-bit.
 * Use BigObj as soon as a positive section index can no longer fit. */
#define COFF_MAX_STD_SECTIONS            32767u

#define IMAGE_SCN_CNT_CODE               0x00000020u
#define IMAGE_SCN_CNT_INITIALIZED_DATA   0x00000040u
#define IMAGE_SCN_CNT_UNINITIALIZED_DATA 0x00000080u
#define IMAGE_SCN_LNK_REMOVE             0x00000800u
#define IMAGE_SCN_LNK_COMDAT             0x00001000u
#define IMAGE_SCN_LNK_NRELOC_OVFL        0x01000000u
#define IMAGE_SCN_MEM_EXECUTE            0x20000000u
#define IMAGE_SCN_MEM_READ               0x40000000u
#define IMAGE_SCN_MEM_WRITE              0x80000000u

#define IMAGE_SYM_CLASS_EXTERNAL         2u
#define IMAGE_SYM_CLASS_STATIC           3u
#define IMAGE_SYM_DTYPE_FUNCTION         0x20u

#define IMAGE_COMDAT_SELECT_NODUPLICATES 1u
#define IMAGE_COMDAT_SELECT_ANY          2u
#define IMAGE_COMDAT_SELECT_ASSOCIATIVE  5u

#define EI_NIDENT        16
#define ELFCLASS64       2
#define ELFDATA2LSB      1
#define EV_CURRENT       1
#define ELFOSABI_NONE    0
#define ET_REL           1
#define EM_X86_64        62
#define EM_AARCH64       183

#define SHT_NULL         0u
#define SHT_PROGBITS     1u
#define SHT_SYMTAB       2u
#define SHT_STRTAB       3u
#define SHT_RELA         4u
#define SHT_NOBITS       8u
#define SHT_SYMTAB_SHNDX 18u
#define SHT_LLVM_ADDRSIG 0x6fff4c03u

#define SHF_WRITE        0x1ULL
#define SHF_ALLOC        0x2ULL
#define SHF_EXECINSTR    0x4ULL
#define SHF_MERGE        0x10ULL
#define SHF_INFO_LINK    0x40ULL
#define SHF_TLS          0x400ULL
#define SHF_EXCLUDE      0x80000000ULL

#define SHN_UNDEF        0u
#define SHN_LORESERVE    0xff00u
#define SHN_ABS          0xfff1u
#define SHN_COMMON       0xfff2u
#define SHN_XINDEX       0xffffu

#define STB_LOCAL        0u
#define STB_GLOBAL       1u
#define STB_WEAK         2u

#define STT_NOTYPE       0u
#define STT_OBJECT       1u
#define STT_FUNC         2u
#define STT_SECTION      3u
#define STT_FILE         4u
#define STT_TLS          6u

#define STV_HIDDEN       2u

#define ELF64_ST_INFO(b, t) ((uint8_t)(((b) << 4) | ((t) & 0xfu)))
#define ELF64_R_INFO(s, t)  ((((uint64_t)(s)) << 32) | ((uint64_t)(t) & 0xffffffffULL))

typedef struct {
	uint8_t  e_ident[EI_NIDENT];
	uint16_t e_type;
	uint16_t e_machine;
	uint32_t e_version;
	uint64_t e_entry;
	uint64_t e_phoff;
	uint64_t e_shoff;
	uint32_t e_flags;
	uint16_t e_ehsize;
	uint16_t e_phentsize;
	uint16_t e_phnum;
	uint16_t e_shentsize;
	uint16_t e_shnum;
	uint16_t e_shstrndx;
} Elf64_Ehdr;

typedef struct {
	uint32_t sh_name;
	uint32_t sh_type;
	uint64_t sh_flags;
	uint64_t sh_addr;
	uint64_t sh_offset;
	uint64_t sh_size;
	uint32_t sh_link;
	uint32_t sh_info;
	uint64_t sh_addralign;
	uint64_t sh_entsize;
} Elf64_Shdr;

typedef struct {
	uint32_t st_name;
	uint8_t  st_info;
	uint8_t  st_other;
	uint16_t st_shndx;
	uint64_t st_value;
	uint64_t st_size;
} Elf64_Sym;

typedef struct {
	uint64_t r_offset;
	uint64_t r_info;
	int64_t  r_addend;
} Elf64_Rela;

MAKESURE(elf64_ehdr_size, sizeof(Elf64_Ehdr) == 64);
MAKESURE(elf64_shdr_size, sizeof(Elf64_Shdr) == 64);
MAKESURE(elf64_sym_size,  sizeof(Elf64_Sym)  == 24);
MAKESURE(elf64_rela_size, sizeof(Elf64_Rela) == 24);

typedef struct {
	uint8_t *data;
	size_t len;
	size_t cap;
} ObjBuf;

typedef struct {
	uint64_t offset;
	uint32_t sym_idx;
	uint32_t type;
	int64_t  addend;
	uint8_t  pcrel;
	uint8_t  length;
	uint8_t  is_extern;      /* COFF: 0 = section symbol; Mach-O: 1 = extern */
	uint8_t  is_direct_call; /* COFF: direct call reloc excluded from .llvm_addrsig */
} ObjReloc;

typedef struct {
	uint32_t offset;
	uint8_t  is_data; /* 0 = "$x", 1 = "$d" */
} ObjMapSym;

typedef struct {
	const char *name;
	const ObjBuf *buf;
	uint64_t size;
	uint32_t sh_type;
	uint64_t flags;
	uint64_t align;
	uint64_t entsize;        /* ELF SHF_MERGE entry size, else 0 */
	int      is_nobits;
	int      has_sym;
	int      private_literal;
	const ObjReloc *relocs;
	size_t   nrelocs;
	const ObjMapSym *maps;
	size_t   nmaps;
	uint8_t  comdat_sel;
	int      comdat_sym;
	int      assoc_sec;
} ObjSec;

typedef struct {
	const char *name;
	uint64_t value; /* offset, ELF common align, or COFF common size */
	uint64_t size;  /* ELF st_size */
	int      sec_idx;
	uint8_t  defined;
	uint8_t  is_export;
	uint8_t  is_weak;
	uint8_t  is_common;
	uint8_t  st_type;
	uint8_t  keep_name;
} ObjSym;

void obj_buf_reserve_slow(ObjBuf *, size_t);
void obj_buf_put(ObjBuf *, const void *, size_t);
void obj_buf_put_zeros(ObjBuf *, size_t);
uint32_t obj_log2_align(uint64_t, uint32_t);
int macho_dat_is_common(const Lnk *, int64_t);
uint32_t obj_fnv1a(const char *);
uint32_t obj_strtab_add(ObjBuf *, const char *);
void obj_uleb128(ObjBuf *, uint32_t);
int obj_is_literal_label(const char *);
int obj_is_weak_str_name(const char *);
int obj_is_weak_str(const ObjSym *);
void obj_emit_ascii_str(ObjBuf *, const char *);
void obj_coff_encode_name8(const char *, uint8_t[8], ObjBuf *, int);
void obj_coff_emit_sym(ObjBuf *, int, const uint8_t[8], uint32_t, int32_t, uint16_t, uint8_t, uint8_t);
void obj_coff_emit_aux_sec(ObjBuf *, int, uint32_t, uint16_t, uint32_t, uint32_t, uint8_t);
void obj_elf_finish(FILE *, uint16_t, int, int, uint32_t, uint32_t, ObjSec *, size_t, ObjSym *, size_t);
void obj_coff_finish(FILE *, uint16_t, uint32_t, int, const ObjSec *, size_t, const ObjSym *, size_t);

static inline void
obj_buf_reserve(ObjBuf *b, size_t extra)
{
	if (extra > b->cap - b->len)
		obj_buf_reserve_slow(b, extra);
}

static inline void
obj_buf_put_u8(ObjBuf *b, uint8_t v)
{
	obj_buf_reserve(b, 1);
	b->data[b->len++] = v;
}

static inline void
obj_buf_put_u16(ObjBuf *b, uint16_t v)
{
	uint8_t *p;
	obj_buf_reserve(b, 2);
	p = b->data + b->len;
	p[0] = (uint8_t)(v & 0xffu);
	p[1] = (uint8_t)((v >> 8) & 0xffu);
	b->len += 2;
}

static inline void
obj_buf_put_u32(ObjBuf *b, uint32_t v)
{
	uint8_t *p;
	obj_buf_reserve(b, 4);
	p = b->data + b->len;
	p[0] = (uint8_t)(v & 0xffu);
	p[1] = (uint8_t)((v >> 8) & 0xffu);
	p[2] = (uint8_t)((v >> 16) & 0xffu);
	p[3] = (uint8_t)((v >> 24) & 0xffu);
	b->len += 4;
}

static inline void
obj_buf_put_u64(ObjBuf *b, uint64_t v)
{
	uint8_t *p;
	obj_buf_reserve(b, 8);
	p = b->data + b->len;
	p[0] = (uint8_t)(v & 0xffu);
	p[1] = (uint8_t)((v >> 8) & 0xffu);
	p[2] = (uint8_t)((v >> 16) & 0xffu);
	p[3] = (uint8_t)((v >> 24) & 0xffu);
	p[4] = (uint8_t)((v >> 32) & 0xffu);
	p[5] = (uint8_t)((v >> 40) & 0xffu);
	p[6] = (uint8_t)((v >> 48) & 0xffu);
	p[7] = (uint8_t)((v >> 56) & 0xffu);
	b->len += 8;
}

static inline void
obj_patch_u32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v & 0xffu);
	p[1] = (uint8_t)((v >> 8) & 0xffu);
	p[2] = (uint8_t)((v >> 16) & 0xffu);
	p[3] = (uint8_t)((v >> 24) & 0xffu);
}

static inline uint64_t
obj_align_up(uint64_t v, uint64_t a)
{
	if (a <= 1)
		return v;
	return (v + a - 1) & ~(a - 1);
}

static inline int
obj_sym_is_global(const ObjSym *e)
{
	return e->is_export || e->is_weak;
}

/* arm64/isel.c */
void arm64_hoist_consts(Fn *);

/* amd64/isel.c */
void amd64_lower_fp_round(Fn *);
void amd64_reset_fp_round_helpers(void);
void amd64_emit_fp_round_helpers(void (*)(Fn *));
int amd64_fp_priv_id(const char *);
void amd64_hoist_consts(Fn *);

/* arm64/macho.c (Mach-O for arm64_apple/ios_arm64/ios_sim_arm64 + PE/COFF for arm64_win + ELF64 for arm64) */
#define MACHO_PLATFORM_MACOS   1u
#define MACHO_PLATFORM_IOS     2u
#define MACHO_PLATFORM_IOSSIM  7u
void arm64_macho_begin(uint32_t platform, uint32_t minos_ver);
void arm64_macho_dat(Dat *);
void arm64_macho_fn(Fn *);
void arm64_macho_finish(FILE *);
void arm64_coff_begin(void);
void arm64_coff_dat(Dat *);
void arm64_coff_fn(Fn *);
void arm64_coff_finish(FILE *);
void arm64_elf_begin(void);
void arm64_elf_dat(Dat *);
void arm64_elf_fn(Fn *);
void arm64_elf_finish(FILE *);

/* amd64/elf.c (ELF64 for amd64_sysv + PE/COFF for amd64_win) */
void amd64_elf_begin(void);
void amd64_elf_dat(Dat *);
void amd64_elf_fn(Fn *);
void amd64_elf_finish(FILE *);
void amd64_coff_begin(void);
void amd64_coff_dat(Dat *);
void amd64_coff_fn(Fn *);
void amd64_coff_finish(FILE *);

/* Shared-table threaded Jjtbl dispatch predicate used by all amd64/arm64 emitters. */
static inline int
qbe_ref_no_reloc(Ref r, const Fn *fn)
{
	if (rtype(r) == RCon)
		return fn->con[r.val].type == CBits;
	if (rtype(r) == RMem)
		return fn->mem[r.val].offset.type != CAddr;
	return 1;
}

static inline int
qbe_is_threaded_jtbl(const Blk *h, const Fn *fn)
{
	if (!h || h->jmp.type != Jjtbl || h->njtbl < 64)
		return 0;
	uint real = 0;
	for (uint n = 0; n < h->nins; n++) {
		const Ins *i = &h->ins[n];
		int op = i->op;
		if (op == Onop || op == Odbgloc)
			continue;
		if (++real > 6)
			return 0;
		if (KBASE(i->cls) != 0)
			return 0;
		int ok = isload(op) || op == Ocopy || op == Oand || op == Oshl
			|| op == Oshr || op == Osar || op == Oadd || op == Osub
			|| (op >= Oextsb && op <= Oextuw);
		if (!ok)
			return 0;
		if (!qbe_ref_no_reloc(i->arg[0], fn) || !qbe_ref_no_reloc(i->arg[1], fn))
			return 0;
	}
	return 1;
}

static inline Blk *
qbe_threaded_jtbl_target(const Blk *b, const Fn *fn)
{
	if (b->jmp.type != Jjmp || b->s1 == b->link)
		return 0;
	Blk *ht = b->s1;
	for (int hop = 0; hop < 3 && ht && ht->nins == 0 && ht->jmp.type == Jjmp && ht->s1 != ht; hop++)
		ht = ht->s1;
	if (ht != b && qbe_is_threaded_jtbl(ht, fn))
		return ht;
	return 0;
}

/* True when b->jmp.arg (as Kw) is statically guaranteed < b->njtbl by instructions
 * inside b, so the range check (cmp + jae/bhs) before table lookup is dead. */
static inline int
qbe_jtbl_bounds_proven(const Blk *b, const Fn *fn)
{
	if (!b || b->jmp.type != Jjtbl || !isreg(b->jmp.arg) || b->njtbl == 0)
		return 0;
	Ref cur = b->jmp.arg;
	for (uint n = b->nins; n; n--) {
		const Ins *i = &b->ins[n - 1];
		if (i->op == Onop || i->op == Odbgloc)
			continue;
		if (req(i->to, cur)) {
			switch (i->op) {
			case Oloadub:
			case Oextub:
				return b->njtbl >= 256u;
			case Oloaduh:
			case Oextuh:
				return b->njtbl >= 65536u;
			case Oand:
				if (i->cls == Kw || i->cls == Kl) {
					Ref cr = rtype(i->arg[1]) == RCon ? i->arg[1]
						: (rtype(i->arg[0]) == RCon ? i->arg[0] : R);
					if (rtype(cr) == RCon && fn->con[cr.val].type == CBits) {
						uint32_t m = (uint32_t)fn->con[cr.val].bits.i;
						return m < b->njtbl;
					}
				}
				return 0;
			case Oextuw:
			case Oextsw:
			case Ocopy:
				if ((i->cls == Kw || i->cls == Kl) && isreg(i->arg[0])) {
					cur = i->arg[0];
					continue;
				}
				return 0;
			default:
				return 0;
			}
		}
		if (i->op == Ocall || i->op == Oswap || i->op == Osign
		|| i->op == Oxdiv || i->op == Oxidiv || i->op == Oximul || i->op == Oxmul
		|| i->op == Odiv || i->op == Oudiv || i->op == Orem || i->op == Ourem)
			return 0;
	}
	return 0;
}
