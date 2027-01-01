#if (defined(__linux__) || defined(__APPLE__)) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L /* fileno, read under -std=c99 */
#endif
#include "all.h"
#include <stdarg.h>
#if defined(__linux__) || defined(__APPLE__)
#include <errno.h>
#include <unistd.h>
#endif

int strict_jnz;
int win_seh;

enum {
	Ksb = 4, /* matches Oarg/Opar/Jret */
	Kub,
	Ksh,
	Kuh,
	Kc,
	K0,

	Ke = -2, /* erroneous mode */
	Km = Kl, /* memory pointer */
};

Op optab[NOp] = {
#undef F
#define F(cf, hi, id, co, as, im, ic, lg, cv, pn) \
	.canfold = cf, \
	.hasid = hi, .idval = id, \
	.commutes = co, .assoc = as, \
	.idemp = im, \
	.cmpeqwl = ic, .cmplgtewl = lg, .eqval = cv, \
	.pinned = pn
#define O(op, k, flags) [O##op]={.name = #op, .argcls = k, flags},
	#include "ops.h"
#undef F
};

typedef enum {
	PXXX,
	PLbl,
	PPhi,
	PIns,
	PEnd,
} PState;

enum Token {
	Txxx = 0,

	/* aliases */
	Tloadw = NPubOp,
	Tloadl,
	Tloads,
	Tloadd,
	Talloc1,
	Talloc2,

	Tblit,
	Tcall,
	Tenv,
	Tphi,
	Tjmp,
	Tjnz,
	Tjtbl,
	Tret,
	Thlt,
	Texport,
	Tweak,
	Tthread,
	Textern,
	Tcommon,
	Tfunc,
	Ttype,
	Tdata,
	Tsection,
	Talign,
	Tdbgfile,
	Tl,
	Tw,
	Tsh,
	Tuh,
	Th,
	Tsb,
	Tub,
	Tb,
	Td,
	Ts,
	Tz,

	Tint,
	Tflts,
	Tfltd,
	Ttmp,
	Tlbl,
	Tglo,
	Ttyp,
	Tstr,

	Tplus,
	Teq,
	Tcomma,
	Tlparen,
	Trparen,
	Tlbrace,
	Trbrace,
	Tnl,
	Tdots,
	Teof,

	Ntok
};

static char *kwmap[Ntok] = {
	[Tloadw] = "loadw",
	[Tloadl] = "loadl",
	[Tloads] = "loads",
	[Tloadd] = "loadd",
	[Talloc1] = "alloc1",
	[Talloc2] = "alloc2",
	[Tblit] = "blit",
	[Tcall] = "call",
	[Tenv] = "env",
	[Tphi] = "phi",
	[Tjmp] = "jmp",
	[Tjnz] = "jnz",
	[Tjtbl] = "jtbl",
	[Tret] = "ret",
	[Thlt] = "hlt",
	[Texport] = "export",
	[Tweak] = "weak",
	[Tthread] = "thread",
	[Textern] = "extern",
	[Tcommon] = "common",
	[Tfunc] = "function",
	[Ttype] = "type",
	[Tdata] = "data",
	[Tsection] = "section",
	[Talign] = "align",
	[Tdbgfile] = "dbgfile",
	[Tsb] = "sb",
	[Tub] = "ub",
	[Tsh] = "sh",
	[Tuh] = "uh",
	[Tb] = "b",
	[Th] = "h",
	[Tw] = "w",
	[Tl] = "l",
	[Ts] = "s",
	[Td] = "d",
	[Tz] = "z",
	[Tdots] = "...",
};

enum {
	NPred = 63,

	TInitCap = 256, /* initial per-function temps hash */
	BInitCap = 64,  /* initial per-function blocks hash */

	CC_ID0 = 1, /* [A-Za-z._] */
	CC_ID  = 2, /* [A-Za-z0-9._$] */
	CC_DIG = 4, /* [0-9] */

	K = 1906914119, /* found using tools/lexh.c */
	M = 22,
};

static uchar lexh[1 << (32-M)], kwlen[1 << (32-M)];
static uint64_t kwu64[1 << (32-M)];
static uchar cclass[256];
static FILE *inf;
static uchar inbuf[65536];
static uchar *incur, *inend;
static int lookbyte;
static char *inpath;
static int thead;
static struct {
	char chr;
	double fltd;
	float flts;
	int64_t num;
	char *str;
	size_t len;
	uint32_t hash;
} tokval;
static int lnum;

typedef struct { uint32_t h; int t; } TmpH;
static Fn *curf;
static TmpH *tmph;
static int cur_tmphcap;
static int tmph_alloc;
static Phi **plink;
static Blk *curb;
static Blk **blink;
static Blk **blkh;
static int cur_blkhcap;
static int blkh_alloc;
static int nblk;
static int rcls;
static uint ntyp;

void
err(char *s, ...)
{
	va_list ap;

	va_start(ap, s);
	fprintf(stderr, "qbe:%s:%d: ", inpath, lnum);
	vfprintf(stderr, s, ap);
	fprintf(stderr, "\n");
	va_end(ap);
	exit(1);
}

static void
lexinit()
{
	static int done;
	int i;
	long h;

	if (done)
		return;
	for (i=0; i<NPubOp; ++i)
		if (optab[i].name)
			kwmap[i] = optab[i].name;
	assert(Ntok <= UCHAR_MAX);
	for (i=0; i<Ntok; ++i)
		if (kwmap[i]) {
			h = hash(kwmap[i])*K >> M;
			assert(lexh[h] == Txxx && strlen(kwmap[i]) <= 8);
			lexh[h] = i;
			kwlen[h] = (uchar)strlen(kwmap[i]);
			memcpy(&kwu64[h], kwmap[i], kwlen[h]);
		}
	for (i='a'; i<='z'; ++i)
		cclass[i] = CC_ID0 | CC_ID;
	for (i='A'; i<='Z'; ++i)
		cclass[i] = CC_ID0 | CC_ID;
	for (i='0'; i<='9'; ++i)
		cclass[i] = CC_ID | CC_DIG;
	cclass['.'] = CC_ID0 | CC_ID;
	cclass['_'] = CC_ID0 | CC_ID;
	cclass['$'] = CC_ID;
	done = 1;
}

/* parse() owns its input stream until the end of this unit. */
static int
refill(void)
{
#if defined(__linux__) || defined(__APPLE__)
	ssize_t nr;
	int fd = fileno(inf);

	do {
		nr = read(fd, inbuf, sizeof inbuf);
	} while (nr < 0 && errno == EINTR);
	if (nr <= 0) {
		incur = inend = inbuf;
		return EOF;
	}
	incur = inbuf + 1;
	inend = inbuf + (size_t)nr;
	return inbuf[0];
#else
	size_t n;

	n = fread(inbuf, 1, sizeof inbuf, inf);
	if (n == 0) {
		incur = inend = inbuf;
		return EOF;
	}
	incur = inbuf + 1;
	inend = inbuf + n;
	return inbuf[0];
#endif
}

static inline int
nextbyte(void)
{
	return incur < inend ? *incur++ : refill();
}

static void
fbuf_push(int *n, int c)
{
	if (*n >= 127)
		vgrow(&tokval.str, *n + 2);
	tokval.str[(*n)++] = (char)c;
}

static int
is_xdig(int c)
{
	return (unsigned)(c - '0') < 10u
		|| (unsigned)((c | 32) - 'a') < 6u;
}

static int
is_alp(int c)
{
	return (unsigned)((c | 32) - 'a') < 26u;
}

/* Returns:
 *   1  valid floating-point literal parsed into tokval.flts / tokval.fltd
 *   0  no whitespace skipped, no float chars consumed, and lookbyte is CC_ID
 *      (caller falls back to identifier/keyword scan, e.g. s_foo -> unknown keyword sfoo)
 *  -1  malformed floating-point literal (caller must reject immediately) */
static int
parseflt(int is_double)
{
	int c, n, is_hex, skipped_ws;
	char *end;

	n = 0;
	skipped_ws = 0;
	c = nextbyte();
	while (c == ' ' || c == '\t' || c == '\r' || c == '\v' || c == '\f' || c == '\n') {
		if (c == '\n')
			lnum++;
		skipped_ws = 1;
		c = nextbyte();
	}
	if (c == '+' || c == '-') {
		fbuf_push(&n, c);
		c = nextbyte();
	}
	if (c == 'i' || c == 'I' || c == 'n' || c == 'N') {
		int is_nan = (c == 'n' || c == 'N');
		while (is_alp(c)) {
			fbuf_push(&n, c);
			c = nextbyte();
		}
		if (is_nan && c == '(') {
			fbuf_push(&n, c);
			c = nextbyte();
			while (is_alp(c) || (unsigned)(c - '0') < 10u || c == '_') {
				fbuf_push(&n, c);
				c = nextbyte();
			}
			if (c == ')') {
				fbuf_push(&n, c);
				c = nextbyte();
			}
		}
	} else {
		is_hex = 0;
		if (c == '0') {
			fbuf_push(&n, c);
			c = nextbyte();
			if (c == 'x' || c == 'X') {
				is_hex = 1;
				fbuf_push(&n, c);
				c = nextbyte();
			}
		}
		if (is_hex) {
			int seen_dot = 0;
			while (is_xdig(c) || (c == '.' && !seen_dot)) {
				if (c == '.')
					seen_dot = 1;
				fbuf_push(&n, c);
				c = nextbyte();
			}
			if (c == 'p' || c == 'P') {
				fbuf_push(&n, c);
				c = nextbyte();
				if (c == '+' || c == '-') {
					fbuf_push(&n, c);
					c = nextbyte();
				}
				while ((unsigned)(c - '0') < 10u) {
					fbuf_push(&n, c);
					c = nextbyte();
				}
			}
		} else {
			while ((unsigned)(c - '0') < 10u) {
				fbuf_push(&n, c);
				c = nextbyte();
			}
			if (c == '.') {
				fbuf_push(&n, c);
				c = nextbyte();
				while ((unsigned)(c - '0') < 10u) {
					fbuf_push(&n, c);
					c = nextbyte();
				}
			}
			if (c == 'e' || c == 'E') {
				fbuf_push(&n, c);
				c = nextbyte();
				if (c == '+' || c == '-') {
					fbuf_push(&n, c);
					c = nextbyte();
				}
				while ((unsigned)(c - '0') < 10u) {
					fbuf_push(&n, c);
					c = nextbyte();
				}
			}
		}
	}
	tokval.str[n] = 0;
	lookbyte = c;
	if (n == 0)
		return (!skipped_ws && c != EOF && (cclass[(uchar)c] & CC_ID)) ? 0 : -1;
	if (is_double)
		tokval.fltd = strtod(tokval.str, &end);
	else
		tokval.flts = strtof(tokval.str, &end);
	return end == tokval.str + n ? 1 : -1;
}

static int64_t
getint(int c)
{
	uint64_t n;
	int m;

	m = (c == '-');
	if (m) {
		c = nextbyte();
		if ((unsigned)(c - '0') >= 10u)
			err("integer expected");
	}
	n = (unsigned)(c - '0');
	for (;;) {
		uchar *p = incur;
		uchar *e = inend;
		while (p < e && (unsigned)(*p - '0') < 10u) {
			n = 10*n + (unsigned)(*p - '0');
			p++;
		}
		incur = p;
		if (p < e)
			break;
		c = refill();
		if ((unsigned)(c - '0') >= 10u) {
			lookbyte = c;
			break;
		}
		n = 10*n + (unsigned)(c - '0');
	}
	if (m)
		n = 1 + ~n;
	return *(int64_t *)&n;
}

static inline int
lex_kw(uint32_t h, int len)
{
	uint32_t kh = (h * K) >> M;
	int t = lexh[kh];
	if (t != Txxx && kwlen[kh] == (size_t)len) {
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
		uint64_t w;
		memcpy(&w, tokval.str, 8);
		if ((len == 8 ? w : (w & ((1ULL << (len * 8)) - 1))) == kwu64[kh]) return t;
#else
		if (memcmp(kwmap[t], tokval.str, (size_t)len) == 0) return t;
#endif
	}
	err("unknown keyword %s", tokval.str);
	return Txxx;
}

static int
lex_comment(void)
{
	for (;;) {
		if (incur < inend) {
			uchar *p = memchr(incur, '\n', (size_t)(inend - incur));
			if (p) { incur = p + 1; break; }
			incur = inend;
		}
		int c = refill();
		if (c == '\n' || c == EOF) break;
	}
	lnum++;
	return Tnl;
}

static int
lex_str(int t, int c)
{
	int i, esc = 0;
	tokval.str[0] = (char)c;
	for (i = 1;; i++) {
		if ((c = nextbyte()) == EOF) err("unterminated string");
		if (i >= 127) vgrow(&tokval.str, i + 2);
		tokval.str[i] = (char)c;
		if (c == '"' && !esc) { tokval.str[i + 1] = 0; tokval.len = (size_t)(i + 1); return t; }
		esc = (c == '\\' && !esc);
	}
}

static int
lex_ident_tail(int t, int i, uint32_t h, int c)
{
	for (;;) {
		if (c != EOF) {
			if (!(cclass[(uchar)c] & CC_ID)) break;
			if (i >= 127) vgrow(&tokval.str, i + 2);
			tokval.str[i++] = (char)c;
			h = (uint32_t)(uchar)c + 17u * h;
		}
		uchar *p = incur, *e = inend;
		char *s = tokval.str;
		while (p < e && (cclass[*p] & CC_ID)) {
			if (i >= 127) { vgrow(&tokval.str, i + 2); s = tokval.str; }
			s[i++] = (char)*p;
			h = (uint32_t)*p++ + 17u * h;
		}
		incur = p;
		if (p < e) { c = EOF; break; }
		if ((c = refill()) == EOF) break;
	}
	tokval.str[i] = 0; tokval.len = (size_t)i; tokval.hash = h; lookbyte = c;
	return t != Txxx ? t : lex_kw(h, i);
}

static int
lex_sd(int prev_c)
{
	int fr = parseflt(prev_c == 'd'), c;
	if (fr > 0) return prev_c == 's' ? Tflts : Tfltd;
	if (fr < 0) err("invalid floating-point literal");
	tokval.str[0] = (char)prev_c;
	c = lookbyte; lookbyte = EOF;
	return lex_ident_tail(Txxx, 1, (uint32_t)(uchar)prev_c, c);
}

#define NEXTB(dst) do { \
	if (p < e) (dst) = *p++; \
	else { incur = p; (dst) = refill(); p = incur; e = inend; } \
} while (0)

static int
lex()
{
	int c, i, t;
	uint32_t h;
	uchar *p = incur, *e = inend;

	if ((c = lookbyte) != EOF) lookbyte = EOF;
	else NEXTB(c);
	while (c == ' ' || c == '\t') {
		while (p < e && (*p == ' ' || *p == '\t')) p++;
		NEXTB(c);
	}
	t = Txxx;
	tokval.chr = (char)c;
	switch (c) {
	case EOF: incur = p; return Teof;
	case ',': incur = p; return Tcomma;
	case '(': incur = p; return Tlparen;
	case ')': incur = p; return Trparen;
	case '{': incur = p; return Tlbrace;
	case '}': incur = p; return Trbrace;
	case '=': incur = p; return Teq;
	case '+': incur = p; return Tplus;
	case '\n': incur = p; lnum++; return Tnl;
	case '#': incur = p; return lex_comment();
	case '"': incur = p; return lex_str(Tstr, c);
	case 's':
	case 'd': {
		int nxt;
		NEXTB(nxt);
		if (nxt == '_') { incur = p; return lex_sd(c); }
		tokval.str[0] = (char)c;
		h = (uint32_t)(uchar)c;
		if (nxt != EOF && (cclass[(uchar)nxt] & CC_ID)) {
			tokval.str[1] = (char)nxt;
			h = (uint32_t)(uchar)nxt + 17u * h;
			i = 2;
			goto MoreFast;
		}
		incur = p; lookbyte = nxt;
		tokval.str[1] = 0; tokval.len = 1; tokval.hash = h;
		return lex_kw(h, 1);
	}
	case '%': t = Ttmp; NEXTB(c); goto Alpha;
	case '@': t = Tlbl; NEXTB(c); goto Alpha;
	case ':': t = Ttyp; NEXTB(c); goto Alpha;
	case '$':
		t = Tglo; NEXTB(c);
		if (c == '"') { incur = p; return lex_str(Tglo, c); }
		goto Alpha;
	}
	if ((unsigned)(c - '0') < 10u || c == '-') {
		incur = p; tokval.num = getint(c); return Tint;
	}
Alpha:
	if (c == EOF || !(cclass[(uchar)c] & CC_ID0)) {
		incur = p; err("invalid character %c (%d)", c, c);
	}
	tokval.str[0] = (char)c;
	h = (uint32_t)(uchar)c;
	i = 1;
MoreFast: {
	char *s = tokval.str, *d = s + i;
	size_t avail = (size_t)(e - p), rem = (size_t)(127 - i);
	uchar *lim = p + (avail < rem ? avail : rem);
	while (p < lim && (cclass[*p] & CC_ID)) {
		uint ch = *p++;
		*d++ = (char)ch;
		h = ch + 17u * h;
	}
	i = (int)(d - s);
	incur = p;
	if (p < e && !(cclass[*p] & CC_ID)) {
		s[i] = 0; tokval.len = (size_t)i; tokval.hash = h;
		return t != Txxx ? t : lex_kw(h, i);
	}
	return lex_ident_tail(t, i, h, EOF);
}
}
#undef NEXTB

static int
peek()
{
	if (thead == Txxx)
		thead = lex();
	return thead;
}

static int
next()
{
	int t;

	t = peek();
	thead = Txxx;
	return t;
}

static int
nextnl()
{
	int t;

	while ((t = next()) == Tnl)
		;
	return t;
}

static void
expect(int t)
{
	static char *ttoa[] = {
		[Tlbl] = "label",
		[Tcomma] = ",",
		[Teq] = "=",
		[Tnl] = "newline",
		[Tlparen] = "(",
		[Trparen] = ")",
		[Tlbrace] = "{",
		[Trbrace] = "}",
		[Teof] = 0,
	};
	char buf[128], *s1, *s2;
	int t1;

	t1 = next();
	if (t == t1)
		return;
	s1 = ttoa[t] ? ttoa[t] : "??";
	s2 = ttoa[t1] ? ttoa[t1] : "??";
	sprintf(buf, "%s expected, got %s instead", s1, s2);
	err(buf);
}

static Ref
tmpref()
{
	int t;
	uint32_t i, mask, h = tokval.hash;

	if (cur_tmphcap/2 <= curf->ntmp-Tmp0) {
		int oldcap = cur_tmphcap;
		TmpH *old = alloc_raw((size_t)oldcap * sizeof *old);
		memcpy(old, tmph, (size_t)oldcap * sizeof *old);
		cur_tmphcap *= 2;
		if (cur_tmphcap > tmph_alloc) {
			free(tmph);
			tmph_alloc = cur_tmphcap;
			tmph = emalloc((size_t)tmph_alloc * sizeof tmph[0]);
		} else {
			memset(tmph, 0, (size_t)cur_tmphcap * sizeof tmph[0]);
		}
		mask = (uint32_t)(cur_tmphcap - 1);
		for (int k=0; k<oldcap; k++) {
			if (!old[k].t)
				continue;
			i = (old[k].h * 2654435761u) & mask;
			for (; tmph[i].t; i=(i+1) & mask)
				;
			tmph[i] = old[k];
		}
	}
	mask = (uint32_t)(cur_tmphcap - 1);
	i = (h * 2654435761u) & mask;
	for (; tmph[i].t; i=(i+1) & mask) {
		if (tmph[i].h == h) {
			t = tmph[i].t;
			if (strcmp(curf->tmp[t].name, tokval.str) == 0)
				return TMP(t);
		}
	}
	t = curf->ntmp;
	tmph[i].h = h;
	tmph[i].t = t;
	newtmp(0, Kx, curf);
	curf->tmp[t].name = memcpy(alloc_raw(tokval.len + 1), tokval.str, tokval.len + 1);
	return TMP(t);
}

static Ref
parseref()
{
	Con c;
	int tok;

	tok = next();
	if (tok == Ttmp)
		return tmpref();
	memset(&c, 0, sizeof c);
	switch (tok) {
	case Tint:
		c.type = CBits;
		c.bits.i = tokval.num;
		break;
	case Tflts:
		c.type = CBits;
		c.bits.s = tokval.flts;
		c.flt = 1;
		break;
	case Tfltd:
		c.type = CBits;
		c.bits.d = tokval.fltd;
		c.flt = 2;
		break;
	default:
		for (;; tok=next()) {
			switch (tok) {
			case Textern:
				c.sym.type |= SExt;
				continue;
			case Tthread:
				c.sym.type |= SThr;
				continue;
			}
			break;
		}
		if (tok != Tglo)
			return R;
		/* fall through */
	case Tglo:
		c.type = CAddr;
		c.sym.id = intern(tokval.str);
		break;
	}
	return newcon(&c, curf);
}

static int
findtyp(int i)
{
	while (--i >= 0)
		if (strcmp(tokval.str, typ[i].name) == 0)
			return i;
	err("undefined type :%s", tokval.str);
}

static int
parsecls(int *tyn)
{
	switch (next()) {
	default:
		err("invalid class specifier");
	case Ttyp:
		*tyn = findtyp(ntyp);
		return Kc;
	case Tsb:
		return Ksb;
	case Tub:
		return Kub;
	case Tsh:
		return Ksh;
	case Tuh:
		return Kuh;
	case Tw:
		return Kw;
	case Tl:
		return Kl;
	case Ts:
		return Ks;
	case Td:
		return Kd;
	}
}

static int
parserefl(int arg)
{
	int k, ty, env, hasenv, vararg;
	Ref r;

	hasenv = 0;
	vararg = 0;
	expect(Tlparen);
	while (peek() != Trparen) {
		if (curi - insb >= NIns)
			err("too many instructions");
		if (!arg && vararg)
			err("no parameters allowed after '...'");
		switch (peek()) {
		case Tdots:
			if (vararg)
				err("only one '...' allowed");
			vararg = 1;
			if (arg) {
				*curi = (Ins){.op = Oargv};
				curi++;
			}
			next();
			goto Next;
		case Tenv:
			if (hasenv)
				err("only one environment allowed");
			hasenv = 1;
			env = 1;
			next();
			k = Kl;
			break;
		default:
			env = 0;
			k = parsecls(&ty);
			break;
		}
		r = parseref();
		if (req(r, R))
			err("invalid argument");
		if (!arg && rtype(r) != RTmp)
			err("invalid function parameter");
		if (env)
			if (arg)
				*curi = (Ins){Oarge, k, R, {r}};
			else
				*curi = (Ins){Opare, k, r, {R}};
		else if (k == Kc)
			if (arg)
				*curi = (Ins){Oargc, Kl, R, {TYPE(ty), r}};
			else
				*curi = (Ins){Oparc, Kl, r, {TYPE(ty)}};
		else if (k >= Ksb)
			if (arg)
				*curi = (Ins){Oargsb+(k-Ksb), Kw, R, {r}};
			else
				*curi = (Ins){Oparsb+(k-Ksb), Kw, r, {R}};
		else
			if (arg)
				*curi = (Ins){Oarg, k, R, {r}};
			else
				*curi = (Ins){Opar, k, r, {R}};
		curi++;
	Next:
		if (peek() == Trparen)
			break;
		expect(Tcomma);
	}
	expect(Trparen);
	return vararg;
}

static Blk *
findblk()
{
	Blk *b;
	uint32_t h;

	if (nblk >= cur_blkhcap) {
		int oldcap = cur_blkhcap;
		int newcap = oldcap * 2;
		int k;
		if (newcap > blkh_alloc) {
			Blk **nb = emalloc((size_t)newcap * sizeof nb[0]);
			uint32_t nmask = (uint32_t)(newcap - 1);
			for (k = 0; k < oldcap; k++) {
				Blk *p = blkh[k], *nx;
				while (p) {
					nx = p->dlink;
					uint32_t bh = (hash(p->name) * 2654435761u) & nmask;
					p->dlink = nb[bh];
					nb[bh] = p;
					p = nx;
				}
			}
			free(blkh);
			blkh = nb;
			blkh_alloc = newcap;
		} else {
			memset(blkh + oldcap, 0, (size_t)oldcap * sizeof blkh[0]);
			for (k = 0; k < oldcap; k++) {
				Blk *p = blkh[k], *nx, *lo = 0, *hi = 0;
				while (p) {
					nx = p->dlink;
					if ((hash(p->name) * 2654435761u) & (uint32_t)oldcap) {
						p->dlink = hi;
						hi = p;
					} else {
						p->dlink = lo;
						lo = p;
					}
					p = nx;
				}
				blkh[k] = lo;
				blkh[k + oldcap] = hi;
			}
		}
		cur_blkhcap = newcap;
	}
	h = (tokval.hash * 2654435761u) & (uint32_t)(cur_blkhcap - 1);
	for (b=blkh[h]; b; b=b->dlink)
		if (strcmp(b->name, tokval.str) == 0)
			return b;
	b = newblk();
	b->id = nblk++;
	b->name = memcpy(alloc_raw(tokval.len + 1), tokval.str, tokval.len + 1);
	b->dlink = blkh[h];
	blkh[h] = b;
	return b;
}

static void
closeblk()
{
	idup(curb, insb, curi-insb);
	blink = &curb->link;
	curi = insb;
}

static PState
parseline(PState ps)
{
	Ref arg[NPred];
	Blk *blk[NPred];
	Phi *phi;
	Ref r;
	Blk *b;
	Con *c;
	int t, op, i, k, ty;

	arg[0] = R;
	arg[1] = R;
	arg[2] = R;

	t = nextnl();
	if (ps == PLbl && t != Tlbl && t != Trbrace)
		err("label or } expected");
	switch (t) {
	case Ttmp:
		r = tmpref();
		expect(Teq);
		k = parsecls(&ty);
		op = next();
		break;
	default:
		if (isstore(t) || isvstore(t)) {
		case Tblit:
		case Tcall:
		case Ovastart:
			/* operations without result */
			r = R;
			k = Kw;
			op = t;
			break;
		}
		err("label, instruction or jump expected");
	case Trbrace:
		return PEnd;
	case Tlbl:
		b = findblk();
		if (curb && curb->jmp.type == Jxxx) {
			closeblk();
			curb->jmp.type = Jjmp;
			curb->s1 = b;
		}
		if (b->jmp.type != Jxxx)
			err("multiple definitions of block @%s", b->name);
		*blink = b;
		curb = b;
		plink = &curb->phi;
		expect(Tnl);
		return PPhi;
	case Tret:
		curb->jmp.type = Jretw + rcls;
		if (peek() == Tnl)
			curb->jmp.type = Jret0;
		else if (rcls != K0) {
			r = parseref();
			if (req(r, R))
				err("invalid return value");
			curb->jmp.arg = r;
		}
		goto Close;
	case Tjmp:
		curb->jmp.type = Jjmp;
		goto Jump;
	case Tjnz:
		curb->jmp.type = Jjnz;
		r = parseref();
		if (req(r, R))
			err("invalid argument for jnz jump");
		curb->jmp.arg = r;
		expect(Tcomma);
	Jump:
		expect(Tlbl);
		curb->s1 = findblk();
		if (curb->jmp.type != Jjmp) {
			expect(Tcomma);
			expect(Tlbl);
			curb->s2 = findblk();
		}
		if (curb->s1 == curf->start || curb->s2 == curf->start)
			err("invalid jump to the start block");
		goto Close;
	case Tjtbl:
		curb->jmp.type = Jjtbl;
		r = parseref();
		if (req(r, R))
			err("invalid argument for jtbl jump");
		curb->jmp.arg = r;
		expect(Tcomma);
		expect(Tlbl);
		curb->s1 = findblk();
		if (curb->s1 == curf->start)
			err("invalid jump to the start block");
		{
			Blk **jt;
			uint32_t njt;

			jt = vnew(0, sizeof jt[0], PFn);
			njt = 0;
			while (peek() == Tcomma) {
				next();
				expect(Tlbl);
				b = findblk();
				if (b == curf->start)
					err("invalid jump to the start block");
				vgrow(&jt, ++njt);
				jt[njt - 1] = b;
			}
			if (njt == 0)
				err("jtbl requires at least one table target");
			curb->jtbl = jt;
			curb->njtbl = njt;
		}
		goto Close;
	case Thlt:
		curb->jmp.type = Jhlt;
	Close:
		expect(Tnl);
		closeblk();
		return PLbl;
	case Odbgloc:
		op = t;
		k = Kw;
		r = R;
		expect(Tint);
		arg[0] = INT(tokval.num);
		if (arg[0].val != tokval.num)
			err("line number too big");
		if (peek() == Tcomma) {
			next();
			expect(Tint);
			arg[1] = INT(tokval.num);
			if (arg[1].val != tokval.num)
				err("column number too big");
		} else
			arg[1] = INT(0);
		goto Ins;
	}
	if (op == Tcall) {
		curf->leaf = 0;
		arg[0] = parseref();
		parserefl(1);
		op = Ocall;
		expect(Tnl);
		if (k == Kc) {
			k = Kl;
			arg[1] = TYPE(ty);
		}
		if (k >= Ksb)
			k = Kw;
		goto Ins;
	}
	if (op == Tloadw)
		op = Oloadsw;
	if (op >= Tloadl && op <= Tloadd)
		op = Oload;
	if (op == Talloc1 || op == Talloc2)
		op = Oalloc;
	if (op == Ovastart && !curf->vararg)
		err("cannot use vastart in non-variadic function");
	if (k >= Ksb)
		err("size class must be w, l, s, or d");
	i = 0;
	if (peek() != Tnl)
		for (;;) {
			if (i == NPred)
				err("too many arguments");
			if (op == Tphi) {
				expect(Tlbl);
				blk[i] = findblk();
			}
			arg[i] = parseref();
			if (req(arg[i], R))
				err("invalid instruction argument");
			i++;
			t = peek();
			if (t == Tnl)
				break;
			if (t != Tcomma)
				err(", or end of line expected");
			next();
		}
	next();
	switch (op) {
	case Tphi:
		if (ps != PPhi || curb == curf->start)
			err("unexpected phi instruction");
		phi = alloc(sizeof *phi);
		phi->to = r;
		phi->cls = k;
		phi->arg = vnew(i, sizeof arg[0], PFn);
		memcpy(phi->arg, arg, i * sizeof arg[0]);
		phi->blk = vnew(i, sizeof blk[0], PFn);
		memcpy(phi->blk, blk, i * sizeof blk[0]);
		phi->narg = i;
		*plink = phi;
		plink = &phi->link;
		return PPhi;
	case Tblit:
		if (curi - insb >= NIns-1)
			err("too many instructions");
		memset(curi, 0, 2 * sizeof(Ins));
		curi->op = Oblit0;
		curi->arg[0] = arg[0];
		curi->arg[1] = arg[1];
		curi++;
		if (rtype(arg[2]) != RCon)
			err("blit size must be constant");
		c = &curf->con[arg[2].val];
		r = INT(c->bits.i);
		if (c->type != CBits
		|| rsval(r) < 0
		|| rsval(r) != c->bits.i)
			err("invalid blit size");
		curi->op = Oblit1;
		curi->arg[0] = r;
		curi++;
		return PIns;
	default:
		if (op >= NPubOp)
			err("invalid instruction");
	Ins:
		if (curi - insb >= NIns)
			err("too many instructions");
		curi->op = op;
		curi->cls = k;
		curi->to = r;
		curi->arg[0] = arg[0];
		curi->arg[1] = arg[1];
		curi++;
		return PIns;
	}
}

static int
usecheck(Ref r, int k, Fn *fn)
{
	return rtype(r) != RTmp || fn->tmp[r.val].cls == k
		|| (fn->tmp[r.val].cls == Kl && k == Kw);
}

static void
typecheck(Fn *fn)
{
	Blk *b;
	Phi *p;
	Ins *i;
	uint n;
	int k;
	Tmp *t;
	Ref r;
	BSet pb[1], ppb[1];

	fillpreds(fn);
	bsinit(pb, fn->nblk);
	bsinit(ppb, fn->nblk);
	for (b=fn->start; b; b=b->link) {
		for (p=b->phi; p; p=p->link)
			fn->tmp[p->to.val].cls = p->cls;
		for (i=b->ins; i<&b->ins[b->nins]; i++)
			if (rtype(i->to) == RTmp) {
				t = &fn->tmp[i->to.val];
				if (clsmerge(&t->cls, i->cls))
					err("temporary %%%s is assigned with"
						" multiple types", t->name);
			}
	}
	for (b=fn->start; b; b=b->link) {
		if (b->phi) {
			bszero(pb);
			for (n=0; n<b->npred; n++)
				bsset(pb, b->pred[n]->id);
			for (p=b->phi; p; p=p->link) {
				bszero(ppb);
				t = &fn->tmp[p->to.val];
				for (n=0; n<p->narg; n++) {
					k = t->cls;
					if (bshas(ppb, p->blk[n]->id))
						err("multiple entries for @%s in phi %%%s",
							p->blk[n]->name, t->name);
					if (!usecheck(p->arg[n], k, fn))
						err("invalid type for operand %%%s in phi %%%s",
							fn->tmp[p->arg[n].val].name, t->name);
					bsset(ppb, p->blk[n]->id);
				}
				if (!bsequal(pb, ppb))
					err("predecessors not matched in phi %%%s", t->name);
			}
		}
		for (i=b->ins; i<&b->ins[b->nins]; i++)
			for (n=0; n<2; n++) {
				k = optab[i->op].argcls[n][i->cls];
				r = i->arg[n];
				t = &fn->tmp[r.val];
				if (k == Ke)
					err("invalid instruction type in %s",
						optab[i->op].name);
				if (rtype(r) == RType)
					continue;
				if (rtype(r) != -1 && k == Kx)
					err("no %s operand expected in %s",
						n == 1 ? "second" : "first",
						optab[i->op].name);
				if (rtype(r) == -1 && k != Kx)
					err("missing %s operand in %s",
						n == 1 ? "second" : "first",
						optab[i->op].name);
				if (!usecheck(r, k, fn))
					err("invalid type for %s operand %%%s in %s",
						n == 1 ? "second" : "first",
						t->name, optab[i->op].name);
			}
		r = b->jmp.arg;
		if (isret(b->jmp.type)) {
			if (b->jmp.type == Jretc)
				k = Kl;
			else if (b->jmp.type >= Jretsb)
				k = Kw;
			else
				k = b->jmp.type - Jretw;
			if (!usecheck(r, k, fn))
				goto JErr;
		}
		if ((b->jmp.type == Jjnz || b->jmp.type == Jjtbl) && !usecheck(r, Kw, fn))
		JErr:
			err("invalid type for jump argument %%%s in block @%s",
				fn->tmp[r.val].name, b->name);
		if (strict_jnz && (b->jmp.type == Jjnz || b->jmp.type == Jjtbl)
			&& rtype(r) == RTmp && fn->tmp[r.val].cls != Kw)
			err("strict-jnz: %s argument %%%s in block @%s has non-w class",
				b->jmp.type == Jjnz ? "jnz" : "jtbl",
				fn->tmp[r.val].name, b->name);
		if (b->s1 && b->s1->jmp.type == Jxxx)
			err("block @%s is used undefined", b->s1->name);
		if (b->s2 && b->s2->jmp.type == Jxxx)
			err("block @%s is used undefined", b->s2->name);
		if (b->jmp.type == Jjtbl) {
			uint32_t jk;
			for (jk = 0; jk < b->njtbl; jk++)
				if (b->jtbl[jk]->jmp.type == Jxxx)
					err("block @%s is used undefined", b->jtbl[jk]->name);
		}
	}
}

static Fn *
parsefn(Lnk *lnk)
{
	Blk *b;
	int i;
	PState ps;

	curb = 0;
	nblk = 0;
	curi = insb;
	if (tmph_alloc < TInitCap) {
		free(tmph);
		tmph_alloc = TInitCap;
		tmph = emalloc((size_t)tmph_alloc * sizeof tmph[0]);
	} else {
		memset(tmph, 0, TInitCap * sizeof tmph[0]);
	}
	cur_tmphcap = TInitCap;
	if (blkh_alloc < BInitCap) {
		free(blkh);
		blkh_alloc = BInitCap;
		blkh = emalloc((size_t)blkh_alloc * sizeof blkh[0]);
	} else {
		memset(blkh, 0, BInitCap * sizeof blkh[0]);
	}
	cur_blkhcap = BInitCap;
	curf = alloc(sizeof *curf);
	curf->ntmp = 0;
	curf->ncon = 2;
	curf->tmp = fntmp_buf();
	curf->con = vnew(curf->ncon, sizeof curf->con[0], PFn);
	for (i=0; i<Tmp0; ++i)
		if (T.fpr0 <= i && i < T.fpr0 + T.nfpr)
			newtmp(0, Kd, curf);
		else
			newtmp(0, Kl, curf);
	curf->con[0].type = CBits;
	curf->con[0].bits.i = 0xdeaddead;  /* UNDEF */
	curf->con[1].type = CBits;
	curf->lnk = *lnk;
	curf->leaf = 1;
	curf->retarg = R;
	curf->retok = 0;
	blink = &curf->start;
	curf->retty = Kx;
	if (peek() != Tglo)
		rcls = parsecls(&curf->retty);
	else
		rcls = K0;
	if (next() != Tglo)
		err("function name expected");
	curf->name = pstrdup(PFn, tokval.str);
	if (lnk->weak && curf->name[0] == '"')
		err("weak function cannot have quoted name");
	curf->vararg = parserefl(0);
	if (nextnl() != Tlbrace)
		err("function body must start with {");
	ps = PLbl;
	do
		ps = parseline(ps);
	while (ps != PEnd);
	if (!curb)
		err("empty function");
	if (curb->jmp.type == Jxxx)
		err("last block misses jump");
	curf->mem = vnew(0, sizeof curf->mem[0], PFn);
	curf->nmem = 0;
	curf->nblk = nblk;
	curf->rpo = vnew_raw(nblk, sizeof curf->rpo[0]);
	for (b=curf->start; b; b=b->link)
		b->dlink = 0; /* was trashed by findblk() */
	typecheck(curf);
	return curf;
}

static void
parsefields(Field *fld, Typ *ty, int t)
{
	Typ *ty1;
	int n, c, a, al, type;
	uint64_t sz, s;

	n = 0;
	sz = 0;
	al = ty->align;
	while (t != Trbrace) {
		ty1 = 0;
		switch (t) {
		default: err("invalid type member specifier");
		case Td: type = Fd; s = 8; a = 3; break;
		case Tl: type = Fl; s = 8; a = 3; break;
		case Ts: type = Fs; s = 4; a = 2; break;
		case Tw: type = Fw; s = 4; a = 2; break;
		case Th: type = Fh; s = 2; a = 1; break;
		case Tb: type = Fb; s = 1; a = 0; break;
		case Ttyp:
			type = FTyp;
			ty1 = &typ[findtyp(ntyp-1)];
			s = ty1->size;
			a = ty1->align;
			break;
		}
		if (a > al)
			al = a;
		a = (1 << a) - 1;
		a = ((sz + a) & ~a) - sz;
		if (a) {
			if (n < NField) {
				/* padding */
				fld[n].type = FPad;
				fld[n].len = a;
				n++;
			}
		}
		t = nextnl();
		if (t == Tint) {
			c = tokval.num;
			t = nextnl();
		} else
			c = 1;
		sz += a + c*s;
		if (type == FTyp)
			s = ty1 - typ;
		for (; c>0 && n<NField; c--, n++) {
			fld[n].type = type;
			fld[n].len = s;
		}
		if (t != Tcomma)
			break;
		t = nextnl();
	}
	if (t != Trbrace)
		err(", or } expected");
	fld[n].type = FEnd;
	a = 1 << al;
	if (sz < ty->size)
		sz = ty->size;
	ty->size = (sz + a - 1) & -a;
	ty->align = al;
}

static void
parsetyp()
{
	Typ *ty;
	int t, al;
	uint n;

	/* be careful if extending the syntax
	 * to handle nested types, any pointer
	 * held to typ[] might be invalidated!
	 */
	vgrow(&typ, ntyp+1);
	ty = &typ[ntyp++];
	ty->isdark = 0;
	ty->isunion = 0;
	ty->align = -1;
	ty->size = 0;
	if (nextnl() != Ttyp ||  nextnl() != Teq)
		err("type name and then = expected");
	ty->name = pstrdup(PHeap, tokval.str);
	t = nextnl();
	if (t == Talign) {
		if (nextnl() != Tint)
			err("alignment expected");
		for (al=0; tokval.num /= 2; al++)
			;
		ty->align = al;
		t = nextnl();
	}
	if (t != Tlbrace)
		err("type body must start with {");
	t = nextnl();
	if (t == Tint) {
		ty->isdark = 1;
		ty->size = tokval.num;
		if (ty->align == -1)
			err("dark types need alignment");
		if (nextnl() != Trbrace)
			err("} expected");
		return;
	}
	n = 0;
	ty->fields = vnew(1, sizeof ty->fields[0], PHeap);
	if (t == Tlbrace) {
		ty->isunion = 1;
		do {
			if (t != Tlbrace)
				err("invalid union member");
			vgrow(&ty->fields, n+1);
			parsefields(ty->fields[n++], ty, nextnl());
			t = nextnl();
		} while (t != Trbrace);
	} else
		parsefields(ty->fields[n++], ty, t);
	ty->nunion = n;
}

static void
parsedatref(Dat *d)
{
	int t;

	d->isref = 1;
	d->u.ref.name = pstrdup(PFn, tokval.str);
	d->u.ref.off = 0;
	t = peek();
	if (t == Tplus) {
		next();
		if (next() != Tint)
			err("invalid token after offset in ref");
		d->u.ref.off = tokval.num;
	}
}

static void
parsedatstr(Dat *d)
{
	d->isstr = 1;
	d->u.str = pstrdup(PFn, tokval.str);
}

static void
parsedat(void cb(Dat *), Lnk *lnk)
{
	char *name;
	int t;
	Dat d;

	if (nextnl() != Tglo || nextnl() != Teq)
		err("data name, then = expected");
	name = pstrdup(PFn, tokval.str);
	if (lnk->weak && name[0] == '"')
		err("weak data cannot have quoted name");
	t = nextnl();
	lnk->align = 8;
	if (t == Talign) {
		if (nextnl() != Tint)
			err("alignment expected");
		if (tokval.num <= 0 || tokval.num > CHAR_MAX
		|| (tokval.num & (tokval.num-1)) != 0)
			err("invalid alignment");
		lnk->align = tokval.num;
		t = nextnl();
	}
	/* Only a strong definition guarantees this alignment at link time. */
	if (!lnk->weak && !lnk->thread && !lnk->common)
		setalign(intern(name), (uint)lnk->align);
	d.type = DStart;
	d.name = name;
	d.lnk = lnk;
	cb(&d);

	if (t != Tlbrace)
		err("expected data contents in { .. }");
	for (;;) {
		switch (nextnl()) {
		default: err("invalid size specifier %c in data", tokval.chr);
		case Trbrace: goto Done;
		case Tl: d.type = DL; break;
		case Tw: d.type = DW; break;
		case Th: d.type = DH; break;
		case Tb: d.type = DB; break;
		case Ts: d.type = DW; break;
		case Td: d.type = DL; break;
		case Tz: d.type = DZ; break;
		}
		t = nextnl();
		do {
			d.isstr = 0;
			d.isref = 0;
			memset(&d.u, 0, sizeof d.u);
			if (t == Tflts)
				d.u.flts = tokval.flts;
			else if (t == Tfltd)
				d.u.fltd = tokval.fltd;
			else if (t == Tint)
				d.u.num = tokval.num;
			else if (t == Tglo)
				parsedatref(&d);
			else if (t == Tstr)
				parsedatstr(&d);
			else
				err("constant literal expected");
			cb(&d);
			t = nextnl();
		} while (t == Tint || t == Tflts || t == Tfltd || t == Tstr || t == Tglo);
		if (t == Trbrace)
			break;
		if (t != Tcomma)
			err(", or } expected");
	}
Done:
	d.type = DEnd;
	cb(&d);
}

static int
parselnk(Lnk *lnk)
{
	int t, haslnk;

	for (haslnk=0;; haslnk=1)
		switch ((t=nextnl())) {
		case Texport:
			lnk->export = 1;
			break;
		case Tweak:
			lnk->weak = 1;
			break;
		case Tthread:
			lnk->thread = 1;
			break;
		case Tcommon:
			lnk->common = 1;
			break;
		case Tsection:
			if (lnk->sec)
				err("only one section allowed");
			if (next() != Tstr)
				err("section \"name\" expected");
			lnk->sec = pstrdup(PFn, tokval.str);
			if (peek() == Tstr) {
				next();
				lnk->secf = pstrdup(PFn, tokval.str);
			}
			break;
		default:
			if (lnk->weak && lnk->export)
				err("cannot combine export and weak linkage");
			if (lnk->weak && lnk->thread)
				err("only non-thread symbols may have weak linkage");
			if (lnk->weak && lnk->common)
				err("cannot combine common and weak linkage");
			if (lnk->weak && t != Tfunc && t != Tdata)
				err("only function and data may have weak linkage");
			if (lnk->weak && t == Tfunc && lnk->sec)
				err("cannot combine section and weak linkage");
			/* Weak data: identical read-only literals defined in several
			 * objects (one copy kept by the linker), so only the default
			 * sections or a flagless `.rodata`. */
			if (lnk->weak && t == Tdata && lnk->sec
			&& (lnk->secf || (strcmp(lnk->sec, ".rodata") != 0
			&& strcmp(lnk->sec, "\".rodata\"") != 0)))
				err("weak data must use the default or .rodata section");
			if (t == Tfunc && lnk->thread)
				err("only data may have thread linkage");
			if (haslnk && t != Tdata && t != Tfunc)
				err("only data and function have linkage");
			return t;
		}
}

void
parse(FILE *f, char *path, void dbgfile(char *), void data(Dat *), void func(Fn *))
{
	Lnk lnk;
	uint n;

	lexinit();
	inf = f;
	incur = inend = inbuf;
	lookbyte = EOF;
	inpath = path;
	lnum = 1;
	thead = Txxx;
	ntyp = 0;
	typ = vnew(0, sizeof typ[0], PHeap);
	tokval.str = vnew(128, 1, PHeap);
	for (;;) {
		lnk = (Lnk){0};
		switch (parselnk(&lnk)) {
		default:
			err("top-level definition expected");
		case Tdbgfile:
			expect(Tstr);
			dbgfile(tokval.str);
			break;
		case Tfunc:
			lnk.align = 16;
			func(parsefn(&lnk));
			break;
		case Tdata:
			parsedat(data, &lnk);
			break;
		case Ttype:
			parsetyp();
			break;
		case Teof:
			for (n=0; n<ntyp; n++) {
				free(typ[n].name);
				if (typ[n].nunion)
					vfree(typ[n].fields);
			}
			vfree(typ);
			typ = 0;
			if (tokval.str) {
				vfree(tokval.str);
				tokval.str = 0;
			}
			return;
		}
	}
}

static void
printcon(Con *c, FILE *f)
{
	switch (c->type) {
	case CUndef:
		break;
	case CAddr:
		if (c->sym.type & SExt)
			fprintf(f, "extern ");
		if (c->sym.type & SThr)
			fprintf(f, "thread ");
		fprintf(f, "$%s", str(c->sym.id));
		if (c->bits.i)
			fprintf(f, "%+"PRIi64, c->bits.i);
		break;
	case CBits:
		if (c->flt == 1)
			fprintf(f, "s_%f", c->bits.s);
		else if (c->flt == 2)
			fprintf(f, "d_%lf", c->bits.d);
		else
			fprintf(f, "%"PRIi64, c->bits.i);
		break;
	}
}

void
printref(Ref r, Fn *fn, FILE *f)
{
	int i;
	Mem *m;

	switch (rtype(r)) {
	case RTmp:
		if (r.val < Tmp0)
			fprintf(f, "R%d", r.val);
		else
			fprintf(f, "%%%s", fn->tmp[r.val].name);
		break;
	case RCon:
		if (req(r, UNDEF))
			fprintf(f, "UNDEF");
		else
			printcon(&fn->con[r.val], f);
		break;
	case RSlot:
		fprintf(f, "S%d", rsval(r));
		break;
	case RCall:
		fprintf(f, "%04x", r.val);
		break;
	case RType:
		fprintf(f, ":%s", typ[r.val].name);
		break;
	case RMem:
		i = 0;
		m = &fn->mem[r.val];
		fputc('[', f);
		if (m->offset.type != CUndef) {
			printcon(&m->offset, f);
			i = 1;
		}
		if (!req(m->base, R)) {
			if (i)
				fprintf(f, " + ");
			printref(m->base, fn, f);
			i = 1;
		}
		if (!req(m->index, R)) {
			if (i)
				fprintf(f, " + ");
			fprintf(f, "%d * ", m->scale);
			printref(m->index, fn, f);
		}
		fputc(']', f);
		break;
	case RInt:
		fprintf(f, "%d", rsval(r));
		break;
	case -1:
		fprintf(f, "R");
		break;
	}
}

void
printfn(Fn *fn, FILE *f)
{
	static char ktoc[] = "wlsd";
	static char *jtoa[NJmp] = {
	#define X(j) [J##j] = #j,
		JMPS(X)
	#undef X
	};
	Blk *b;
	Phi *p;
	Ins *i;
	uint n;

	fprintf(f, "function $%s() {\n", fn->name);
	for (b=fn->start; b; b=b->link) {
		fprintf(f, "@%s\n", b->name);
		for (p=b->phi; p; p=p->link) {
			fprintf(f, "\t");
			printref(p->to, fn, f);
			fprintf(f, " =%c phi ", ktoc[p->cls]);
			assert(p->narg);
			for (n=0;; n++) {
				fprintf(f, "@%s ", p->blk[n]->name);
				printref(p->arg[n], fn, f);
				if (n == p->narg-1) {
					fprintf(f, "\n");
					break;
				} else
					fprintf(f, ", ");
			}
		}
		for (i=b->ins; i<&b->ins[b->nins]; i++) {
			fprintf(f, "\t");
			if (!req(i->to, R)) {
				printref(i->to, fn, f);
				fprintf(f, " =%c ", ktoc[i->cls]);
			}
			assert(optab[i->op].name);
			fprintf(f, "%s", optab[i->op].name);
			if (req(i->to, R))
				switch (i->op) {
				case Oarg:
				case Oswap:
				case Oxcmp:
				case Oacmp:
				case Oacmpsx:
				case Oacmpux:
				case Oacmn:
				case Oafcmp:
				case Oxtest:
				case Oxdiv:
				case Oxidiv:
				case Oximul:
				case Oxmul:
					fputc(ktoc[i->cls], f);
				}
			if (!req(i->arg[0], R)) {
				fprintf(f, " ");
				printref(i->arg[0], fn, f);
			}
			if (!req(i->arg[1], R)) {
				fprintf(f, ", ");
				printref(i->arg[1], fn, f);
			}
			fprintf(f, "\n");
		}
		switch (b->jmp.type) {
		case Jret0:
		case Jretsb:
		case Jretub:
		case Jretsh:
		case Jretuh:
		case Jretw:
		case Jretl:
		case Jrets:
		case Jretd:
		case Jretc:
			fprintf(f, "\t%s", jtoa[b->jmp.type]);
			if (b->jmp.type != Jret0 || !req(b->jmp.arg, R)) {
				fprintf(f, " ");
				printref(b->jmp.arg, fn, f);
			}
			if (b->jmp.type == Jretc)
				fprintf(f, ", :%s", typ[fn->retty].name);
			fprintf(f, "\n");
			break;
		case Jhlt:
			fprintf(f, "\thlt\n");
			break;
		case Jjmp:
			if (b->s1 != b->link)
				fprintf(f, "\tjmp @%s\n", b->s1->name);
			break;
		case Jjtbl: {
			uint32_t jk;
			fprintf(f, "\tjtbl ");
			printref(b->jmp.arg, fn, f);
			fprintf(f, ", @%s", b->s1->name);
			for (jk = 0; jk < b->njtbl; jk++)
				fprintf(f, ", @%s", b->jtbl[jk]->name);
			fprintf(f, "\n");
			break;
		}
		default:
			fprintf(f, "\t%s ", jtoa[b->jmp.type]);
			if (b->jmp.type == Jjnz) {
				printref(b->jmp.arg, fn, f);
				fprintf(f, ", ");
			}
			assert(b->s1 && b->s2);
			fprintf(f, "@%s, @%s\n", b->s1->name, b->s2->name);
			break;
		}
	}
	fprintf(f, "}\n");
}
