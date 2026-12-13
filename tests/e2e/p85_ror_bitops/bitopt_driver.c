/* Exact-result checks for tests/e2e/p85_ror_bitops/bitopt.ssa. */
#include <stdint.h>
#include <stdio.h>

uint32_t bo_fwd_masks(uint32_t);
uint32_t bo_fwd_add(uint32_t, uint32_t);
uint32_t bo_fwd_mul(uint32_t, uint32_t);
uint64_t bo_fwd_extub_shr(uint32_t);
uint64_t bo_bwd_chain(uint64_t, uint64_t);
uint64_t bo_bwd_loop(int64_t, uint64_t);
uint64_t bo_adv_double_mask(uint64_t);
uint64_t bo_adv_multiuse(uint64_t);
uint64_t bo_adv_kw_kl(uint32_t);
void bo_bwd_storeb(uint8_t *, uint32_t);
int64_t bo_adv_zero_ext_cmp(uint32_t);
double bo_adv_zero_fp(uint32_t);
uint64_t bo_adv_allones_shl(uint64_t, uint64_t);
int64_t bo_adv_allones_alloc(int32_t, uint64_t);
extern uint32_t bo_adv_g;
double bo_adv_caddr_uwtof(void);

static int fails;

static void
check(const char *what, uint64_t want, uint64_t got)
{
	if (want != got) {
		printf("FAIL %s: want 0x%llx, got 0x%llx\n", what,
		       (unsigned long long)want, (unsigned long long)got);
		fails++;
	}
}

int
main(void)
{
	static const uint64_t vals[] = {
		0ULL, 1ULL, 0xffULL, 0x100ULL, 0xffffULL, 0x10000ULL,
		0x0fffffffULL, 0x3fffffffULL, 0x40000000ULL, 0x7fffffffULL,
		0x80000000ULL, 0xffffffffULL, 0x123456789abcdef0ULL,
		0xfedcba9876543210ULL, 0xffffffffffffffffULL,
	};
	const int n = (int)(sizeof vals / sizeof vals[0]);
	int i, j;

	for (i = 0; i < n; i++) {
		uint32_t xw = (uint32_t)vals[i];
		uint64_t xl = vals[i];
		uint8_t b = 0xaa;

		check("bo_fwd_masks", xw & 0xffffu, bo_fwd_masks(xw));
		check("bo_fwd_extub_shr", (uint64_t)((xw & 0xffu) >> 4), bo_fwd_extub_shr(xw));
		check("bo_adv_double_mask", xl & 0x3fffffffULL, bo_adv_double_mask(xl));
		check("bo_adv_multiuse", ((xl & 0x3fffffffULL) & 0xffULL) + (xl & 0x3fffffffULL),
		      bo_adv_multiuse(xl));
		check("bo_adv_kw_kl", (uint64_t)(xw & 0x0fffffffu), bo_adv_kw_kl(xw));
		bo_bwd_storeb(&b, xw);
		check("bo_bwd_storeb", (uint64_t)(uint8_t)xw, (uint64_t)b);
		check("bo_adv_zero_ext_cmp", 1ULL, (uint64_t)bo_adv_zero_ext_cmp(xw));
		if (bo_adv_zero_fp(xw) != 0.0) {
			printf("FAIL bo_adv_zero_fp(0x%x): got %f\n", xw, bo_adv_zero_fp(xw));
			fails++;
		}
		check("bo_adv_allones_shl", xl << 63, bo_adv_allones_shl(xl, xl ^ 0x55ULL));
		check("bo_adv_allones_alloc", 0ULL, (uint64_t)bo_adv_allones_alloc(0, xl));

		for (j = 0; j < n; j++) {
			uint32_t yw = (uint32_t)vals[j];
			uint64_t yl = vals[j];
			check("bo_fwd_add", (xw & 0xffu) + (yw & 0xffu), bo_fwd_add(xw, yw));
			check("bo_fwd_mul", (xw & 0xfu) * (yw & 0xfu), bo_fwd_mul(xw, yw));
			check("bo_bwd_chain",
			      (((xl & 0x3fffffffULL) * 31ULL) + (yl & 0x3fffffffULL)) & 0x0fffffffULL,
			      bo_bwd_chain(xl, yl));
		}

		for (j = 0; j <= 10; j++) {
			uint64_t acc = 1ULL;
			int k;
			for (k = 0; k < j; k++)
				acc = (acc * 31ULL + xl) & 0x3fffffffULL;
			uint64_t want = j > 0 ? (acc & 0x0fffffffULL) : 1ULL;
			check("bo_bwd_loop", want, bo_bwd_loop((int64_t)j, xl));
		}
	}

	{
		double want_g = (double)(uint32_t)(uintptr_t)&bo_adv_g;
		double got_g = bo_adv_caddr_uwtof();
		if (got_g == 0.0 || got_g != want_g) {
			printf("FAIL bo_adv_caddr_uwtof: want %f, got %f\n", want_g, got_g);
			fails++;
		}
	}

	if (fails) {
		printf("BITOPT_FAIL (%d)\n", fails);
		return 1;
	}
	puts("BITOPT_OK");
	return 0;
}
