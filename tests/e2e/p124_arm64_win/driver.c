/* P124 arm64_win execution driver: Windows ARM64 natively, or Linux ARM64
 * with the same QBE text assembled as ELF (fixed-argument calls of
 * arm64_win are plain AAPCS64; variadic calls only go QBE -> QBE there). */
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef long long ll;
typedef ll (*fn3)(ll, ll, ll);

ll p124_vsum(int n, ...);
double p124_vdsum(int n, ...);
double p124_vmix(double a, double b, int n, ...);
ll p124_callv(void);
ll p124_big(ll k);
ll p124_huge(ll k);
ll p124_mid(ll k);
ll p124_dyn(ll n);
ll p124_pressure(ll a, ll b, ll cb);
int p124_sw(int x);
ll p124_addr(ll i);
ll p124_sat(double x);
ll p124_callv2(void);
ll p124_bigoff(int k);
extern ll p124_tbl[];
typedef struct { ll x, y; } s16;
ll p124_vlast(ll a1, ll a2, ll a3, ll a4, ll a5, ll a6, int n, s16 s, ...);
ll p124_vbig(int n, ...);
ll p124_cs_call(fn3 fn, ll a, ll b, ll c, unsigned long long *bad);
#ifdef P124_CXX
ll p124_cxx_catch(ll a, ll b, ll c);
#endif

static int fails;

static void
check(const char *what, ll got, ll want)
{
	if (got != want) {
		printf("FAIL %s: got %lld want %lld\n", what, got, want);
		fails++;
	} else
		printf("ok %s = %lld\n", what, got);
}

static ll
twice(ll b)
{
	return 2 * b;
}

static ll
pressure_thunk(ll a, ll b, ll c)
{
	return p124_pressure(a, b, c);
}

static ll
big_thunk(ll a, ll b, ll c)
{
	(void)b;
	(void)c;
	return p124_big(a) + p124_huge(a) + p124_mid(a) + p124_dyn(a);
}

int
main(void)
{
	unsigned long long bad;
	static const ll tbl[8] = {11, 22, 33, 44, 55, 66, 77, 88};
	int i;

	check("callv", p124_callv(), 60661633LL);
	check("big", p124_big(5), 2 * 5 + 7);
	/* vbig(7, 8, 9) = 24 + 5 + 6; vlast = 21 + 30 + 400 + 300000 */
	check("callv2", p124_callv2(), 35LL * 1000000 + 300451);
	check("tbl+16MiB", p124_bigoff(0) - (ll)(intptr_t)p124_tbl, 16777216LL);
	check("tbl-16MiB", p124_bigoff(1) - (ll)(intptr_t)p124_tbl, -16777216LL);
	check("tbl+4TiB", p124_bigoff(2) - (ll)(intptr_t)p124_tbl, 4398046511104LL);
	check("huge", p124_huge(9), 27);
	check("mid", p124_mid(4), 12);
	check("dyn", p124_dyn(300), 299);
	check("pressure", p124_pressure(3, 8, (ll)(intptr_t)twice), 21 * 3 + 123 + 16);
	for (i = 0; i < 8; i++) {
		static const int want[8] = {100, 101, 102, 203, 104, 99, 99, 99};
		char name[16];
		snprintf(name, sizeof name, "sw(%d)", i);
		check(name, p124_sw(i), want[i]);
	}
	check("sw(-1)", p124_sw(-1), 99);
	for (i = 0; i < 8; i++)
		check("addr", p124_addr(i), 33 + 4242 + 4343 + tbl[i]);
	check("sat(1e300)", p124_sat(1e300), INT64_MAX);
	check("sat(-1e300)", p124_sat(-1e300), INT64_MIN);
	check("sat(-7.9)", p124_sat(-7.9), -7);

	bad = ~0ull;
	check("cs pressure", p124_cs_call(pressure_thunk, 5, 6, (ll)(intptr_t)twice, &bad), 21 * 5 + 123 + 12);
	check("cs pressure mask", (ll)bad, 0);
	bad = ~0ull;
	check("cs frames", p124_cs_call(big_thunk, 7, 0, 0, &bad), (2 * 7 + 7) + 21 + 21 + 6);
	check("cs frames mask", (ll)bad, 0);
	bad = ~0ull;
	check("cs direct", p124_cs_call((fn3)p124_pressure, 2, 9, (ll)(intptr_t)twice, &bad), 21 * 2 + 123 + 18);
	check("cs direct mask", (ll)bad, 0);

#ifdef _WIN32
	/* C -> QBE and QBE -> C variadic calls with the real Windows ARM64
	 * convention on both sides. */
	check("C->vsum", p124_vsum(10, 1LL, 2LL, 3LL, 4LL, 5LL, 6LL, 7LL, 8LL, 9LL, 10LL), 55);
	check("C->vdsum*4", (ll)(4 * p124_vdsum(9, 0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.25)), 45);
	check("C->vmix", (ll)p124_vmix(3.0, 4.0, 2, 1LL, 0.5, 2LL, 1.5), 3000 + 400 + 3 + 20);
	{
		s16 sv = {3, 4};
		check("C->vlast", p124_vlast(1, 2, 3, 4, 5, 6, 2, sv, 100LL, 200LL), 300451);
	}
	check("C->vbig", p124_vbig(3, 7LL, 8LL, 9LL), 35);
#endif
#ifdef P124_CXX
	/* a C++ exception thrown below p124_pressure unwinds through its
	 * frame (.pdata / .xdata from qbe --seh) and restores x19-x28 /
	 * d8-d15 from the unwind codes */
	bad = ~0ull;
	check("cxx catch", p124_cs_call(p124_cxx_catch, 5, 77, 0, &bad), 4242 + 5);
	check("cxx catch mask", (ll)bad, 0);
	bad = ~0ull;
	check("cxx no-throw", p124_cs_call(p124_cxx_catch, 5, 6, 0, &bad), 21 * 5 + 123 + 12);
	check("cxx no-throw mask", (ll)bad, 0);
#endif
	if (fails) {
		printf("P124 FAIL (%d)\n", fails);
		return 1;
	}
	printf("P124 OK\n");
	return 0;
}
