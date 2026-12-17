/* P165 driver: callees of rs.ssa, a recording pion_rc_inc / pion_rc_dec,
 * and (x86_64 ELF) the register stubs the runtime defines next to them
 * (runtime/pion_rt.c). */
#include <stdio.h>
#include <string.h>

long mb(long);
int mbw(int);
long mbst(long);
long mbx(long, long);
long rc_bl(long, long);
void rc_tailcs(long, long);
void rc_ftail(long, long);
void rc_finc(long, long);
void rc_other(long, long);
void bad_tailcs(long, long);
long xb(long, long, long *, long);
extern long glob;

static char trace[512];
static void *subject;

static void
rec(const char *op, void *o)
{
	size_t n = strlen(trace);
	if (o && o == subject)
		snprintf(trace + n, sizeof trace - n, "%s%s:s", n ? " " : "", op);
	else
		snprintf(trace + n, sizeof trace - n, "%s%s:%lx", n ? " " : "", op, (unsigned long)o);
}

void pion_rc_inc(void *o) { rec("inc", o); }
void pion_rc_dec(void *o) { rec("dec", o); }
void rc_other_fn(void *o) { rec("oth", o); }
int mbf(long p) { return (int)(p % 1000) + 1; }
long mbg(long p, int t) { return p * 10 + t; }
int mbfw(int p) { return p + 7; }
int mbgw(int p, int t) { return p * 3 + t; }

/* xb.ssa's callees: a map lookup that hits (value 0x99 or 0) or misses. */
char xb_hdr[32];
long xb_concat(void *a, long b) { (void)a; return 0x50 + b; }
int xb_try_get(long map, long key, long *out)
{
	(void)key;
	if (map == 0x77) { *out = 0x99; return 1; }
	if (map == 0x79) { *out = 0; return 1; }
	return 0;
}
long xb_lookup(long a, long b) { return a + b; }
long xb_box2(int tag, long a, long *b) { return tag + a * 16 + (b ? 1 : 0); }

#define STUB(op, r) ".globl pion_rc_" #op "_" #r "\n" \
	"pion_rc_" #op "_" #r ":\nmovq %" #r ", %rdi\njmp pion_rc_" #op "\n"
#define STUB2(r) STUB(dec, r) STUB(inc, r)
__asm__(".text\n"
	STUB2(rax) STUB2(rcx) STUB2(rdx) STUB2(rsi) STUB2(r8) STUB2(r9) STUB2(r10)
	STUB2(r11) STUB2(rbx) STUB2(r12) STUB2(r13) STUB2(r14) STUB2(r15)
	/* The shape the backend must never emit (mutation control): a stub of
	 * a callee-saved register entered after the epilogue popped it reads
	 * the caller's value. */
	".globl bad_tailcs\nbad_tailcs:\n"
	"pushq %rbx\nmovq %rdi, %rbx\nmovq %rsi, %rdi\ncall pion_rc_inc\n"
	"popq %rbx\njmp pion_rc_dec_rbx\n");

/* fn with a known value in every callee-saved register of its caller: a
 * stub entered after the epilogue popped one records 5eed. */
static void
call_pinned(void (*fn)(long, long), long a, long b)
{
	register long p1 __asm__("rbx") = 0x5eed;
	register long p2 __asm__("r12") = 0x5eed;
	register long p3 __asm__("r13") = 0x5eed;
	register long p4 __asm__("r14") = 0x5eed;
	register long p5 __asm__("r15") = 0x5eed;
	__asm__ volatile("" : "+r"(p1), "+r"(p2), "+r"(p3), "+r"(p4), "+r"(p5));
	fn(a, b);
	__asm__ volatile("" : "+r"(p1), "+r"(p2), "+r"(p3), "+r"(p4), "+r"(p5));
}

int
main(void)
{
	long r1, r3, r4, map, s[2];
	int r2, k;

	r1 = mb(123456);
	r2 = mbw(1000);
	r3 = mbst(777);
	r4 = mbx(4242, 5);
	printf("mb=%ld mbw=%d mbst=%ld mbx=%ld glob=%ld\n", r1, r2, r3, r4, glob);
	r1 = rc_bl(0x1000, 0x2000);
	call_pinned(rc_tailcs, 0x3000, 0x4000);
	rc_ftail(0x5000, 0x6000);
	rc_finc(0x7000, 0x8000);
	rc_other(0x9000, 0xa000);
	printf("rc_bl=%lx %s\n", r1, trace);
	trace[0] = 0;
	call_pinned(bad_tailcs, 0x3000, 0x4000);
	printf("bad=%s\n", trace);
	/* no subject, a hit, a miss, a hit on 0 (through the carried move) */
	s[0] = 0;
	s[1] = (long)&map - 176;
	subject = s;
	trace[0] = 0;
	r1 = xb(0x1000, 0x234, 0, 1);
	printf("xb=%lx", r1);
	for (k = 0; k < 3; k++) {
		map = 0x77 + k;
		printf(" %lx", xb(0x1000, 0x234, s, 1));
	}
	printf(" %s\n", trace);
	return 0;
}
