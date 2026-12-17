/* P162 driver: callees of tco.ssa and gate.ssa and the expected results. */
#include <stdio.h>
#include <string.h>

long leafadd(long, long);
void unit(long);
long fwd(long);
long viaend(long);
long saved(long);
double fl(double);
long countdown(long, long);
long ping(long, long);
long esc(long);
long stk(long);
int trunc1(long);
long mism(double);
long va(long, ...);
struct pair { long a, b; };
struct big { long a, b, c; };
void vfwd(long);
long instk(long, long, long, long, long, long, long, long, long);
void jt(int, long);
long mixret(long);
long nv(long);
struct pair pfwd(long);
struct pair p1(long);
struct big bigfwd(long);
long ind(long (*)(long), long);
long dyn(long, long);

static long sunk;

void sink(long x) { sunk += x; }
long bump(long x) { sunk += x; return sunk; }
long g(long a, long b) { return a * 3 + b; }
long h(long a) { return a + 100; }
double fd(double d) { return d * 2.5; }
long rd(long *p, long k) { return *p + k; }
struct pair mkpair(long x) { return (struct pair){ x, x + 1 }; }
struct big mkbig(long x) { return (struct big){ x, x * 2, x * 3 }; }
long many(long a, long b, long c, long d, long e, long f, long g_, long h_,
          long i, long j)
{
	return a + 2*b + 3*c + 4*d + 5*e + 6*f + 7*g_ + 8*h_ + 9*i + 10*j;
}

int
main(void)
{
	long m, s0, s1, s2;
	double d = 3.0;
	struct pair p, q;
	struct big b;
	unit(40);
	unit(2);
	memcpy(&m, &(double){ 7.5 }, sizeof m);
	printf("leafadd=%ld unit=%ld fwd=%ld viaend=%ld,%ld saved=%ld fl=%g"
		" countdown=%ld ping=%ld esc=%ld stk=%ld trunc=%d mism=%d va=%ld\n",
		leafadd(40, 2), sunk, fwd(13), viaend(5), viaend(0), saved(2),
		fl(d), countdown(10000000, 0), ping(3000001, 0), esc(41),
		stk(1), trunc1(13), mism(3.0) == m, va(4, 1.0, 2));
	sunk = 0;
	vfwd(5);
	s0 = sunk;
	jt(0, 1);
	jt(1, 2);
	jt(9, 3);
	s1 = sunk;
	mixret(0); /* its result is undefined: only its sink(7) counts */
	s2 = sunk - s1;
	p = pfwd(10);
	q = p1(4);
	b = bigfwd(5);
	printf("vfwd=%ld instk=%ld jt=%ld mixret=%ld,%ld nv=%ld pfwd=%ld,%ld"
		" p1=%ld,%ld big=%ld,%ld,%ld ind=%ld dyn=%ld\n",
		s0, instk(1, 2, 3, 4, 5, 6, 7, 8, 9), s1, mixret(5), s2,
		nv(3), p.a, p.b, q.a, q.b, b.a, b.b, b.c, ind(h, 1), dyn(16, 6));
	return 0;
}
