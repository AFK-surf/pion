/* Exact-result driver for tests/tv/qbe_bugs/sroa_jmp.ssa */
#include <stdint.h>
#include <stdio.h>

void
sroa_helper_bump(int64_t *p)
{
	*p += 37;
}

int64_t sroa_pos_2field(int32_t, int64_t, int32_t);
int64_t sroa_pos_3field_dead(int64_t, int64_t, int64_t);
int64_t sroa_pos_copy_chain(int64_t, int64_t);
int64_t sroa_neg_overlap(int64_t, int32_t);
int64_t sroa_neg_selfstore(int64_t);
int64_t sroa_neg_phi_escape(int32_t, int64_t, int64_t);
int64_t sroa_neg_call_escape(int64_t);
int64_t sroa_neg_float_loadsw(int32_t, int64_t);
int64_t sroa_neg_readonly_off(int64_t);
int64_t jmp_pos_2way_enum(int32_t, int64_t, int64_t);
int64_t jmp_pos_4way_jtbl(int32_t, int64_t, int64_t, int64_t, int64_t);
int64_t jmp_pos_partial_thread(int32_t, int32_t, int64_t);
int64_t jmp_neg_shared_merge_phi(int32_t, int64_t, int64_t);
int64_t jmp_neg_dup_pred_phi(int32_t, int32_t, int64_t, int64_t);
int64_t crash_cross_phi_step1(int32_t, int64_t, int64_t);
int64_t crash_cross_phi_partial2(int32_t, int32_t, int32_t, int64_t, int64_t, int64_t, int64_t *);
int64_t crash_multiblk_stale_use(int32_t, int32_t, int64_t, int64_t);
int64_t sroa_neg_float_loaduw(int32_t, int64_t);
int64_t sroa_neg_double_narrow_int(double, int64_t);
double sroa_pos_float_partial(int32_t, float, double);
int64_t sroa_pos_storel_narrow_loads(int64_t, int64_t);
int64_t sroa_pos_storew_kl_ext(int64_t, int64_t);
int64_t jmp_pos_jtbl_dup_oob(int32_t, int64_t, int64_t, int64_t);

static int fails;

static void
check(const char *what, int64_t want, int64_t got)
{
	if (want != got) {
		printf("FAIL %s: want %lld (0x%llx), got %lld (0x%llx)\n", what,
		       (long long)want, (unsigned long long)want,
		       (long long)got, (unsigned long long)got);
		fails++;
	}
}

int
main(void)
{
	static const int64_t vals[] = {
		0, 1, -1, 42, -99, 0x7fffffffLL, 0x80000000LL,
		0x123456789abcdef0LL, -0x100000005LL,
	};
	const int n = (int)(sizeof vals / sizeof vals[0]);
	char buf[96];
	int i;

	for (i = 0; i < n; i++) {
		int64_t a = vals[i];
		int64_t b = vals[(i + 3) % n];
		int32_t w = (int32_t)(uint32_t)b;

		snprintf(buf, sizeof buf, "sroa_pos_2field(1, %d)", i);
		check(buf, a + 10, sroa_pos_2field(1, a, w));
		snprintf(buf, sizeof buf, "sroa_pos_2field(0, %d)", i);
		check(buf, (int64_t)w + 20, sroa_pos_2field(0, a, w));

		snprintf(buf, sizeof buf, "sroa_pos_3field_dead(%d)", i);
		check(buf, (int64_t)(int32_t)(uint32_t)a + b,
		      sroa_pos_3field_dead(a, b, a ^ b));

		snprintf(buf, sizeof buf, "sroa_pos_copy_chain(%d)", i);
		check(buf, (int64_t)((uint64_t)a - (uint64_t)b),
		      sroa_pos_copy_chain(a, b));

		snprintf(buf, sizeof buf, "sroa_neg_overlap(%d)", i);
		{
			uint64_t exp = ((uint64_t)(uint32_t)a) | ((uint64_t)(uint32_t)w << 32);
			check(buf, (int64_t)exp, sroa_neg_overlap(a, w));
		}

		snprintf(buf, sizeof buf, "sroa_neg_selfstore(%d)", i);
		check(buf, a, sroa_neg_selfstore(a));

		snprintf(buf, sizeof buf, "sroa_neg_phi_escape(1, %d)", i);
		check(buf, a + 100, sroa_neg_phi_escape(1, a, b));
		snprintf(buf, sizeof buf, "sroa_neg_phi_escape(0, %d)", i);
		check(buf, b + 200, sroa_neg_phi_escape(0, a, b));

		snprintf(buf, sizeof buf, "sroa_neg_call_escape(%d)", i);
		check(buf, a + 42, sroa_neg_call_escape(a));

		snprintf(buf, sizeof buf, "sroa_neg_float_loadsw(%d)", i);
		check(buf, (int64_t)w + a, sroa_neg_float_loadsw(w, a));

		snprintf(buf, sizeof buf, "sroa_neg_readonly_off(%d)", i);
		check(buf, (int64_t)((uint64_t)a >> 32), sroa_neg_readonly_off(a));

		snprintf(buf, sizeof buf, "jmp_pos_2way_enum(1, %d)", i);
		check(buf, a + 100, jmp_pos_2way_enum(1, a, b));
		snprintf(buf, sizeof buf, "jmp_pos_2way_enum(0, %d)", i);
		check(buf, b + 200, jmp_pos_2way_enum(0, a, b));

		snprintf(buf, sizeof buf, "jmp_pos_4way_jtbl(%d)", i);
		check(buf, a + 1, jmp_pos_4way_jtbl(0, a, b, a + 7, b + 9));
		check(buf, b + 2, jmp_pos_4way_jtbl(1, a, b, a + 7, b + 9));
		check(buf, a + 10, jmp_pos_4way_jtbl(2, a, b, a + 7, b + 9));
		check(buf, b + 13, jmp_pos_4way_jtbl(3, a, b, a + 7, b + 9));

		snprintf(buf, sizeof buf, "jmp_pos_partial_thread(%d)", i);
		check(buf, (a + 10) * 5, jmp_pos_partial_thread(0, 1, a));
		check(buf, (a + 20) * 3, jmp_pos_partial_thread(1, 0, a));
		check(buf, (a + 30) * 3, jmp_pos_partial_thread(2, 1, a));
		check(buf, (a + 30) * 5, jmp_pos_partial_thread(2, 0, a));

		snprintf(buf, sizeof buf, "jmp_neg_shared_merge_phi(%d)", i);
		check(buf, a + 7, jmp_neg_shared_merge_phi(1, a, b));
		check(buf, b + 11, jmp_neg_shared_merge_phi(0, a, b));

		snprintf(buf, sizeof buf, "jmp_neg_dup_pred_phi(1, 0, %d)", i);
		check(buf, a + 2, jmp_neg_dup_pred_phi(1, 0, a, b));
		snprintf(buf, sizeof buf, "jmp_neg_dup_pred_phi(0, 1, %d)", i);
		check(buf, a + 1, jmp_neg_dup_pred_phi(0, 1, a, b));
		snprintf(buf, sizeof buf, "jmp_neg_dup_pred_phi(0, 0, %d)", i);
		check(buf, b + 1, jmp_neg_dup_pred_phi(0, 0, a, b));

		snprintf(buf, sizeof buf, "crash_cross_phi_step1(0, %d)", i);
		check(buf, a, crash_cross_phi_step1(0, a, b));
		snprintf(buf, sizeof buf, "crash_cross_phi_step1(1, %d)", i);
		check(buf, a, crash_cross_phi_step1(1, a, b));

		{
			int64_t sink = 0;
			snprintf(buf, sizeof buf, "crash_cross_phi_partial2(1,1,0,%d)", i);
			check(buf, a, crash_cross_phi_partial2(1, 1, 0, a, b, 333, &sink));
			check("crash_cross_phi_partial2 sink", a, sink);
			snprintf(buf, sizeof buf, "crash_cross_phi_partial2(0,0,0,%d)", i);
			check(buf, 333, crash_cross_phi_partial2(0, 0, 0, a, b, 333, &sink));
		}

		snprintf(buf, sizeof buf, "crash_multiblk_stale_use(1,1,%d)", i);
		check(buf, a + 10, crash_multiblk_stale_use(1, 1, a, b));
		snprintf(buf, sizeof buf, "crash_multiblk_stale_use(1,0,%d)", i);
		check(buf, b + 20, crash_multiblk_stale_use(1, 0, a, b));
		snprintf(buf, sizeof buf, "crash_multiblk_stale_use(0,1,%d)", i);
		check(buf, b + 20, crash_multiblk_stale_use(0, 1, a, b));

		snprintf(buf, sizeof buf, "sroa_neg_float_loaduw(%d)", i);
		check(buf, (int64_t)(uint32_t)w + a, sroa_neg_float_loaduw(w, a));

		{
			union { double d; uint64_t u; } du;
			du.u = (uint64_t)a;
			snprintf(buf, sizeof buf, "sroa_neg_double_narrow_int(%d)", i);
			check(buf, (int64_t)(int32_t)(uint32_t)du.u + b,
			      sroa_neg_double_narrow_int(du.d, b));
		}

		{
			int32_t w_sw = (int32_t)(uint32_t)a;
			int32_t w_uw = (int32_t)(uint32_t)a;
			int32_t w_sb = (int32_t)(int8_t)(uint8_t)a;
			int32_t w_ub = (int32_t)(uint8_t)a;
			int32_t w_sh = (int32_t)(int16_t)(uint16_t)a;
			int32_t w_uh = (int32_t)(uint16_t)a;
			int32_t t4 = (int32_t)((uint32_t)w_sw + (uint32_t)w_uw
			           + (uint32_t)w_sb + (uint32_t)w_ub
			           + (uint32_t)w_sh + (uint32_t)w_uh);
			uint64_t want = (uint64_t)(int64_t)w_sw + (uint64_t)(uint32_t)a
			              + (uint64_t)(int64_t)(int8_t)(uint8_t)a + (uint64_t)(uint8_t)a
			              + (uint64_t)(int64_t)(int16_t)(uint16_t)a + (uint64_t)(uint16_t)a
			              + (uint64_t)(int64_t)t4 + (uint64_t)b;
			snprintf(buf, sizeof buf, "sroa_pos_storel_narrow_loads(%d)", i);
			check(buf, (int64_t)want, sroa_pos_storel_narrow_loads(a, b));
		}

		snprintf(buf, sizeof buf, "sroa_pos_storew_kl_ext(%d)", i);
		check(buf, (int64_t)(int32_t)(uint32_t)a + (int64_t)(uint32_t)b,
		      sroa_pos_storew_kl_ext(a, b));

		snprintf(buf, sizeof buf, "jmp_pos_jtbl_dup_oob(%d)", i);
		check(buf, a + 10, jmp_pos_jtbl_dup_oob(0, a, b, a + 5));
		check(buf, b + 10, jmp_pos_jtbl_dup_oob(1, a, b, a + 5));
		check(buf, a + 25, jmp_pos_jtbl_dup_oob(2, a, b, a + 5));
		check(buf, a + 30, jmp_pos_jtbl_dup_oob(3, a, b, a + 5));
	}

	/* Explicit P0-1 canonical regression check + float partial-path CON_Z check. */
	{
		int64_t sink = 0;
		check("P0-1 crash_cross_phi_partial2(1,1,0,111,222,333)",
		      111, crash_cross_phi_partial2(1, 1, 0, 111, 222, 333, &sink));
		check("P0-1 crash_cross_phi_partial2 sink", 111, sink);
		if (sroa_pos_float_partial(1, 1.5f, 2.25) != 3.75) {
			printf("FAIL sroa_pos_float_partial(1)\n");
			fails++;
		}
		if (sroa_pos_float_partial(0, 1.5f, 2.25) != 0.0) {
			printf("FAIL sroa_pos_float_partial(0)\n");
			fails++;
		}
	}

	if (fails) {
		printf("sroa_jmp: %d check(s) failed\n", fails);
		return 1;
	}
	printf("sroa_jmp: all checks passed\n");
	return 0;
}
