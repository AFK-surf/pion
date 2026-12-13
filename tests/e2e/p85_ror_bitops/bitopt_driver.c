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
uint64_t bo_umax_mul3_add1(uint64_t);
uint64_t bo_umax_mul3_overflow(uint64_t);
uint64_t bo_umax_add_boundary(uint64_t);
uint64_t bo_umax_add_overflow(uint64_t);
uint32_t bo_umax_udiv_urem(uint32_t);
uint32_t bo_umax_kl_to_kw_trunc(uint64_t);
uint32_t bo_extub_w(uint32_t);
uint32_t bo_extuh_w(uint32_t);
uint64_t bo_extub_l(uint64_t);
uint64_t bo_extuh_l(uint64_t);
uint64_t bo_extuw_l(uint64_t);
uint32_t bo_test_eq_7f_w(uint32_t);
uint32_t bo_test_ne_7f_l(uint64_t);
uint32_t bo_test_eq_80_w(uint32_t);
uint32_t bo_test_ne_ff_l(uint64_t);
uint32_t bo_test_eq_hi32_w(uint32_t);
uint32_t bo_test_ne_neg32_l(uint64_t);
uint32_t bo_test_eq_big64_l(uint64_t);
uint32_t bo_test_eq_caddr_l(uint64_t);
uint32_t bo_test_bool_7f_w(uint32_t);
uint32_t bo_test_reg_mask_l(uint64_t, uint64_t);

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
		0ULL, 1ULL, 0x7fULL, 0x80ULL, 0xffULL, 0x100ULL, 0xffffULL, 0x10000ULL,
		0x0fffffffULL, 0x1fffffffULL, 0x3fffffffULL, 0x40000000ULL, 0x7fffffffULL,
		0x80000000ULL, 0xffffffffULL, 0x100000000ULL, 0x123456789abcdef0ULL,
		0xfedcba9876543210ULL, 0xfffffffffffffff0ULL, 0xffffffffffffffffULL,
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
		check("bo_umax_mul3_add1", (((xl & 0x0fffffffULL) * 3ULL) + 1ULL) & 0x3fffffffULL,
		      bo_umax_mul3_add1(xl));
		check("bo_umax_mul3_overflow", ((xl & 0x1fffffffULL) * 3ULL) & 0x3fffffffULL,
		      bo_umax_mul3_overflow(xl));
		check("bo_umax_add_boundary", ((xl & 0x1fffffffULL) + 0x20000000ULL) & 0x3fffffffULL,
		      bo_umax_add_boundary(xl));
		check("bo_umax_add_overflow", ((xl & 0x1fffffffULL) + 0x20000001ULL) & 0x3fffffffULL,
		      bo_umax_add_overflow(xl));
		check("bo_umax_udiv_urem", ((xw / 1000u) + (xw % 100u)) & 0x7fffffu,
		      bo_umax_udiv_urem(xw));
		check("bo_umax_kl_to_kw_trunc", (uint32_t)(((xl & 0xffffffffULL) + 1ULL)) & 0x3fffffffu,
		      bo_umax_kl_to_kw_trunc(xl));
		check("bo_extub_w", xw & 0xffu, bo_extub_w(xw));
		check("bo_extuh_w", xw & 0xffffu, bo_extuh_w(xw));
		check("bo_extub_l", xl & 0xffULL, bo_extub_l(xl));
		check("bo_extuh_l", xl & 0xffffULL, bo_extuh_l(xl));
		check("bo_extuw_l", xl & 0xffffffffULL, bo_extuw_l(xl));
		check("bo_test_eq_7f_w", (xw & 0x7fu) == 0 ? 10u : 20u, bo_test_eq_7f_w(xw));
		check("bo_test_ne_7f_l", (xl & 0x7fULL) != 0 ? 10u : 20u, bo_test_ne_7f_l(xl));
		check("bo_test_eq_80_w", (xw & 0x80u) == 0 ? 10u : 20u, bo_test_eq_80_w(xw));
		check("bo_test_ne_ff_l", (xl & 0xffULL) != 0 ? 10u : 20u, bo_test_ne_ff_l(xl));
		check("bo_test_eq_hi32_w", (xw & 0x80000000u) == 0 ? 10u : 20u, bo_test_eq_hi32_w(xw));
		check("bo_test_ne_neg32_l", (xl & ~0xfULL) != 0 ? 10u : 20u, bo_test_ne_neg32_l(xl));
		check("bo_test_eq_big64_l", (xl & 0x100000000ULL) == 0 ? 10u : 20u, bo_test_eq_big64_l(xl));
		check("bo_test_eq_caddr_l", (xl & (uintptr_t)&bo_adv_g) == 0 ? 10u : 20u,
		      bo_test_eq_caddr_l(xl));
		check("bo_test_bool_7f_w", (xw & 0x7fu) == 0 ? 1u : 0u, bo_test_bool_7f_w(xw));

		for (j = 0; j < n; j++) {
			uint32_t yw = (uint32_t)vals[j];
			uint64_t yl = vals[j];
			check("bo_fwd_add", (xw & 0xffu) + (yw & 0xffu), bo_fwd_add(xw, yw));
			check("bo_fwd_mul", (xw & 0xfu) * (yw & 0xfu), bo_fwd_mul(xw, yw));
			check("bo_bwd_chain",
			      (((xl & 0x3fffffffULL) * 31ULL) + (yl & 0x3fffffffULL)) & 0x0fffffffULL,
			      bo_bwd_chain(xl, yl));
			check("bo_test_reg_mask_l", (xl & yl) == 0 ? 10u : 20u,
			      bo_test_reg_mask_l(xl, yl));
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
