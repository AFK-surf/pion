#include "all.h"

/* boring folding code */

static int
iscon(Con *c, int w, uint64_t k)
{
	if (c->type != CBits)
		return 0;
	if (w)
		return (uint64_t)c->bits.i == k;
	else
		return (uint32_t)c->bits.i == (uint32_t)k;
}

static uint64_t
sat_ftosi(double d, int w)
{
	if (!(d == d))
		return 0;
	if (w) {
		if (d <= -9223372036854775808.0)
			return (uint64_t)INT64_MIN;
		if (d >= 9223372036854775808.0)
			return (uint64_t)INT64_MAX;
		return (uint64_t)(int64_t)d;
	}
	if (d <= -2147483648.0)
		return (uint64_t)(int64_t)INT32_MIN;
	if (d >= 2147483647.0)
		return (uint64_t)(int64_t)INT32_MAX;
	return (uint64_t)(int64_t)(int32_t)d;
}

static uint64_t
sat_ftoui(double d, int w)
{
	if (!(d == d) || d <= 0.0)
		return 0;
	if (w) {
		if (d >= 18446744073709551616.0)
			return UINT64_MAX;
		return (uint64_t)d;
	}
	if (d >= 4294967295.0)
		return UINT32_MAX;
	return (uint32_t)d;
}

int
foldint(Con *res, int op, int w, Con *cl, Con *cr)
{
	union {
		int64_t s;
		uint64_t u;
		float fs;
		double fd;
	} l, r;
	uint64_t x;
	Sym sym;
	int typ;

	memset(&sym, 0, sizeof sym);
	typ = CBits;
	l.s = cl->bits.i;
	r.s = cr->bits.i;
	if (op == Oadd) {
		if (cl->type == CAddr) {
			if (cr->type == CAddr)
				return 1;
			typ = CAddr;
			sym = cl->sym;
		}
		else if (cr->type == CAddr) {
			typ = CAddr;
			sym = cr->sym;
		}
	}
	else if (op == Osub) {
		if (cl->type == CAddr) {
			if (cr->type != CAddr) {
				typ = CAddr;
				sym = cl->sym;
			} else if (!symeq(cl->sym, cr->sym))
				return 1;
		}
		else if (cr->type == CAddr)
			return 1;
	}
	else if (cl->type == CAddr || cr->type == CAddr)
		return 1;
	if (op == Odiv || op == Orem || op == Oudiv || op == Ourem) {
		if (iscon(cr, w, 0))
			return 1;
		if (op == Odiv || op == Orem) {
			x = w ? INT64_MIN : INT32_MIN;
			if (iscon(cr, w, -1))
			if (iscon(cl, w, x))
				return 1;
		}
	}
	switch (op) {
	case Oadd:  x = l.u + r.u; break;
	case Osub:  x = l.u - r.u; break;
	case Oneg:  x = -l.u; break;
	case Odiv:  x = w ? l.s / r.s : (int32_t)l.s / (int32_t)r.s; break;
	case Orem:  x = w ? l.s % r.s : (int32_t)l.s % (int32_t)r.s; break;
	case Oudiv: x = w ? l.u / r.u : (uint32_t)l.u / (uint32_t)r.u; break;
	case Ourem: x = w ? l.u % r.u : (uint32_t)l.u % (uint32_t)r.u; break;
	case Omul:  x = l.u * r.u; break;
	case Oumulh: {
		uint64_t a0 = (uint32_t)l.u, a1 = l.u >> 32;
		uint64_t b0 = (uint32_t)r.u, b1 = r.u >> 32;
		uint64_t p00 = a0 * b0, p01 = a0 * b1, p10 = a1 * b0, p11 = a1 * b1;
		uint64_t mid = (p00 >> 32) + (uint32_t)p01 + (uint32_t)p10;
		x = p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32);
		break;
	}
	case Oand:  x = l.u & r.u; break;
	case Oor:   x = l.u | r.u; break;
	case Oxor:  x = l.u ^ r.u; break;
	case Osar:  x = (w ? l.s : (int32_t)l.s) >> (r.u & (31|w<<5)); break;
	case Oshr:  x = (w ? l.u : (uint32_t)l.u) >> (r.u & (31|w<<5)); break;
	case Oshl:  x = l.u << (r.u & (31|w<<5)); break;
	case Oror: {
		uint s = (uint)(r.u & (31|w<<5));
		if (w)
			x = s == 0 ? l.u : (l.u >> s) | (l.u << (64 - s));
		else {
			uint32_t u = (uint32_t)l.u;
			x = s == 0 ? u : (u >> s) | (u << (32 - s));
		}
		break;
	}
	case Octz:
	case Oclz: {
		/* Defined at zero: ctz/clz of 0 is the class width (32 / 64). */
		uint n = w ? 64 : 32;
		uint64_t v = w ? l.u : (uint32_t)l.u;
		x = 0;
		if (op == Octz)
			while (x < n && !(v >> x & 1))
				x++;
		else
			while (x < n && !(v >> (n - 1 - x) & 1))
				x++;
		break;
	}
	case Oextsb: x = (int8_t)l.u;   break;
	case Oextub: x = (uint8_t)l.u;  break;
	case Oextsh: x = (int16_t)l.u;  break;
	case Oextuh: x = (uint16_t)l.u; break;
	case Oextsw: x = (int32_t)l.u;  break;
	case Oextuw: x = (uint32_t)l.u; break;
	case Ostosi: x = sat_ftosi((double)cl->bits.s, w); break;
	case Ostoui: x = sat_ftoui((double)cl->bits.s, w); break;
	case Odtosi: x = sat_ftosi(cl->bits.d, w); break;
	case Odtoui: x = sat_ftoui(cl->bits.d, w); break;
	case Ocast:
		x = l.u;
		if (cl->type == CAddr) {
			typ = CAddr;
			sym = cl->sym;
		}
		break;
	default:
		if (Ocmpw <= op && op <= Ocmpl1) {
			if (op <= Ocmpw1) {
				l.u = (int32_t)l.u;
				r.u = (int32_t)r.u;
			} else
				op -= Ocmpl - Ocmpw;
			switch (op - Ocmpw) {
			case Ciule: x = l.u <= r.u; break;
			case Ciult: x = l.u < r.u;  break;
			case Cisle: x = l.s <= r.s; break;
			case Cislt: x = l.s < r.s;  break;
			case Cisgt: x = l.s > r.s;  break;
			case Cisge: x = l.s >= r.s; break;
			case Ciugt: x = l.u > r.u;  break;
			case Ciuge: x = l.u >= r.u; break;
			case Cieq:  x = l.u == r.u; break;
			case Cine:  x = l.u != r.u; break;
			default: die("unreachable");
			}
		}
		else if (Ocmps <= op && op <= Ocmps1) {
			switch (op - Ocmps) {
			case Cfle: x = l.fs <= r.fs; break;
			case Cflt: x = l.fs < r.fs;  break;
			case Cfgt: x = l.fs > r.fs;  break;
			case Cfge: x = l.fs >= r.fs; break;
			case Cfne: x = l.fs != r.fs; break;
			case Cfeq: x = l.fs == r.fs; break;
			case Cfo: x = l.fs < r.fs || l.fs >= r.fs; break;
			case Cfuo: x = !(l.fs < r.fs || l.fs >= r.fs); break;
			default: die("unreachable");
			}
		}
		else if (Ocmpd <= op && op <= Ocmpd1) {
			switch (op - Ocmpd) {
			case Cfle: x = l.fd <= r.fd; break;
			case Cflt: x = l.fd < r.fd;  break;
			case Cfgt: x = l.fd > r.fd;  break;
			case Cfge: x = l.fd >= r.fd; break;
			case Cfne: x = l.fd != r.fd; break;
			case Cfeq: x = l.fd == r.fd; break;
			case Cfo: x = l.fd < r.fd || l.fd >= r.fd; break;
			case Cfuo: x = !(l.fd < r.fd || l.fd >= r.fd); break;
			default: die("unreachable");
			}
		}
		else
			die("unreachable");
	}
	*res = (Con){.type=typ, .sym=sym, .bits={.i=x}};
	return 0;
}

static uint32_t
f32_round_bits(uint32_t bits, int op)
{
	uint32_t sign = bits & 0x80000000u;
	uint32_t mag = bits & 0x7fffffffu;
	int exp = (int)(mag >> 23) - 127;
	if (exp >= 23) {
		if (mag > 0x7f800000u)
			return bits | 0x00400000u;
		return bits;
	}
	if (exp < 0) {
		if (mag == 0)
			return bits;
		if (op == Ofloor)
			return sign ? 0xbf800000u : 0x00000000u;
		if (op == Oceil)
			return sign ? 0x80000000u : 0x3f800000u;
		return sign;
	}
	uint32_t step = 1u << (23 - exp);
	uint32_t frac_mask = step - 1u;
	if ((mag & frac_mask) == 0)
		return bits;
	uint32_t trunc_bits = bits & ~frac_mask;
	if ((op == Ofloor && sign != 0) || (op == Oceil && sign == 0))
		trunc_bits += step;
	return trunc_bits;
}

static uint64_t
f64_round_bits(uint64_t bits, int op)
{
	uint64_t sign = bits & 0x8000000000000000ULL;
	uint64_t mag = bits & 0x7fffffffffffffffULL;
	int exp = (int)(mag >> 52) - 1023;
	if (exp >= 52) {
		if (mag > 0x7ff0000000000000ULL)
			return bits | 0x0008000000000000ULL;
		return bits;
	}
	if (exp < 0) {
		if (mag == 0)
			return bits;
		if (op == Ofloor)
			return sign ? 0xbff0000000000000ULL : 0x0000000000000000ULL;
		if (op == Oceil)
			return sign ? 0x8000000000000000ULL : 0x3ff0000000000000ULL;
		return sign;
	}
	uint64_t step = 1ULL << (52 - exp);
	uint64_t frac_mask = step - 1ULL;
	if ((mag & frac_mask) == 0)
		return bits;
	uint64_t trunc_bits = bits & ~frac_mask;
	if ((op == Ofloor && sign != 0) || (op == Oceil && sign == 0))
		trunc_bits += step;
	return trunc_bits;
}

static int
foldflt(Con *res, int op, int w, Con *cl, Con *cr)
{
	float xs, ls, rs;
	double xd, ld, rd;

	if (cl->type != CBits || cr->type != CBits) {
		if (cr->type == CBits &&
		    (op == Ocast || op == Oswtof || op == Ouwtof ||
		     op == Osltof || op == Oultof))
			return 1;
		err("invalid address operand for '%s'", optab[op].name);
	}
	*res = (Con){.type = CBits};
	memset(&res->bits, 0, sizeof(res->bits));
	if (w)  {
		ld = cl->bits.d;
		rd = cr->bits.d;
		switch (op) {
		case Oadd: xd = ld + rd; break;
		case Osub: xd = ld - rd; break;
		case Oneg: xd = -ld; break;
		case Odiv: xd = ld / rd; break;
		case Omul: xd = ld * rd; break;
		case Ofloor:
		case Oceil:
		case Otrunc: {
			uint64_t lb, rb;
			memcpy(&lb, &ld, sizeof(lb));
			rb = f64_round_bits(lb, op);
			memcpy(&xd, &rb, sizeof(xd));
			break;
		}
		case Oswtof: xd = (int32_t)cl->bits.i; break;
		case Ouwtof: xd = (uint32_t)cl->bits.i; break;
		case Osltof: xd = (int64_t)cl->bits.i; break;
		case Oultof: xd = (uint64_t)cl->bits.i; break;
		case Oexts: xd = cl->bits.s; break;
		case Ocast: xd = ld; break;
		default: die("unreachable");
		}
		res->bits.d = xd;
		res->flt = 2;
	} else {
		ls = cl->bits.s;
		rs = cr->bits.s;
		switch (op) {
		case Oadd: xs = ls + rs; break;
		case Osub: xs = ls - rs; break;
		case Oneg: xs = -ls; break;
		case Odiv: xs = ls / rs; break;
		case Omul: xs = ls * rs; break;
		case Ofloor:
		case Oceil:
		case Otrunc: {
			uint32_t lb, rb;
			memcpy(&lb, &ls, sizeof(lb));
			rb = f32_round_bits(lb, op);
			memcpy(&xs, &rb, sizeof(xs));
			break;
		}
		case Oswtof: xs = (int32_t)cl->bits.i; break;
		case Ouwtof: xs = (uint32_t)cl->bits.i; break;
		case Osltof: xs = (int64_t)cl->bits.i; break;
		case Oultof: xs = (uint64_t)cl->bits.i; break;
		case Otruncd: xs = cl->bits.d; break;
		case Ocast: xs = ls; break;
		default: die("unreachable");
		}
		res->bits.s = xs;
		res->flt = 1;
	}
	return 0;
}

static Ref
opfold(int op, int cls, Con *cl, Con *cr, Fn *fn)
{
	Ref r;
	Con c;

	if (cls == Kw || cls == Kl) {
		if (foldint(&c, op, cls == Kl, cl, cr))
			return R;
	} else {
		if (foldflt(&c, op, cls == Kd, cl, cr))
			return R;
	}
	if (!KWIDE(cls))
		c.bits.i &= 0xffffffff;
	r = newcon(&c, fn);
	assert(!(cls == Ks || cls == Kd) || c.flt);
	return r;
}

/* used by GVN */
Ref
foldref(Fn *fn, Ins *i)
{
	Ref rr;
	Con *cl, *cr;

	if (rtype(i->to) != RTmp)
		return R;
	if (optab[i->op].canfold) {
		if (rtype(i->arg[0]) != RCon)
			return R;
		cl = &fn->con[i->arg[0].val];
		rr = i->arg[1];
		if (req(rr, R))
		    rr = CON_Z;
		if (rtype(rr) != RCon)
			return R;
		cr = &fn->con[rr.val];

		return opfold(i->op, i->cls, cl, cr, fn);
	}
	return R;
}
