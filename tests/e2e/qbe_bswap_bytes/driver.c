/* Runs bswap.ssa's functions against a C reference; prints one line. */
#include <stdint.h>
#include <stdio.h>

uint32_t bw(uint32_t);
uint64_t bl(uint64_t);
uint32_t bw_keep(uint32_t);
uint64_t bl_keep(uint64_t);
uint64_t bw_of_l(uint64_t);
uint32_t bw_const(void);
uint64_t bl_const(void);
uint64_t bl_const_neg(void);
uint64_t bl_pressure(const uint64_t *);
uint32_t bw_pressure(const uint32_t *);

static uint64_t
ref64(uint64_t v)
{
	uint64_t r = 0;
	for (int i = 0; i < 8; i++, v >>= 8)
		r = r << 8 | (v & 0xff);
	return r;
}

static uint32_t
ref32(uint32_t v)
{
	return (uint32_t)(ref64(v) >> 32);
}

static int fails;

static void
check(const char *what, uint64_t got, uint64_t want, uint64_t in)
{
	if (got != want && fails++ < 10)
		printf("FAIL %s(0x%016llx) = 0x%016llx, want 0x%016llx\n", what,
			(unsigned long long)in, (unsigned long long)got,
			(unsigned long long)want);
}

int
main(void)
{
	static const uint64_t edge[] = {
		0, 1, 0xff, 0x80, 0x7f, 0x8000000000000000ull, 0x7fffffffffffffffull,
		0xffffffffffffffffull, 0x0102030405060708ull, 0x00000000ffffffffull,
		0xffffffff00000000ull, 0x0000000080000000ull, 0x00000000000000ffull,
		0xff00000000000000ull, 0x12345678ull, 0xdeadbeefcafebabeull,
	};
	uint64_t s = 0x9e3779b97f4a7c15ull, sum = 0;
	uint64_t a64[16];
	uint32_t a32[16];
	int n = 0;

	for (int i = 0; i < 4096 + 16; i++) {
		uint64_t x;
		if (i < 16) {
			x = edge[i];
		} else {
			s = s * 6364136223846793005ull + 1442695040888963407ull;
			x = s ^ (s >> 29);
		}
		uint32_t xw = (uint32_t)x;
		check("bw", bw(xw), ref32(xw), x);
		check("bl", bl(x), ref64(x), x);
		check("bw_keep", bw_keep(xw), ref32(xw) ^ (uint32_t)(xw * 3u), x);
		check("bl_keep", bl_keep(x), ref64(x) ^ (x * 3u), x);
		check("bw_of_l", bw_of_l(x), ref32(xw), x);
		sum = sum * 1000003u + bl(x) + bw(xw);
		a64[i & 15] = x;
		a32[i & 15] = xw;
		if ((i & 15) == 15) {
			uint64_t w64 = 0;
			uint32_t w32 = 0;
			for (int k = 0; k < 16; k++) {
				w64 = w64 * 31u + (ref64(a64[k]) ^ a64[15 - k]);
				w32 = w32 * 31u + (ref32(a32[k]) ^ a32[15 - k]);
			}
			check("bl_pressure", bl_pressure(a64), w64, a64[0]);
			check("bw_pressure", bw_pressure(a32), w32, a32[0]);
			sum = sum * 1000003u + w64 + w32;
		}
		n++;
	}
	check("bw_const", bw_const(), 0x78563412u, 0x12345678u);
	check("bl_const", bl_const(), 0x0807060504030201ull, 0x0102030405060708ull);
	check("bl_const_neg", bl_const_neg(), 0xfeffffffffffffffull, (uint64_t)-2);
	if (fails) {
		printf("bswap FAILED %d\n", fails);
		return 1;
	}
	printf("bswap ok %d %016llx\n", n, (unsigned long long)sum);
	return 0;
}
