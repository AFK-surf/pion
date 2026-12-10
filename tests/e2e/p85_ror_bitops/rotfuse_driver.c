/* Differential check of rotfuse.ssa against C (QBE masks shift counts to the width). */
#include <stdint.h>
#include <stdio.h>
extern uint32_t p_or_w(uint32_t), p_xor_w(uint32_t), p_add_w(uint32_t), p_copy_w(uint32_t);
extern uint64_t p_or_l(uint64_t), p_xor_l(uint64_t), p_add_l(uint64_t);
extern uint32_t n_sar_w(uint32_t), n_sum_w(uint32_t), n_zero_w(uint32_t), n_var_w(uint32_t, uint32_t);
extern uint32_t n_diff_w(uint32_t, uint32_t), n_and_w(uint32_t), n_sub_w(uint32_t), n_same_w(uint32_t);
extern uint64_t n_sar_l(uint64_t), n_sum_l(uint64_t);
extern uint32_t p_call_w(uint32_t), n_twocalls_w(uint32_t);
extern uint64_t n_twocalls_l(uint64_t);
uint32_t rf_first(uint32_t x) { return 128u + x * 2654435761u; }
uint32_t rf_second(uint32_t x) { return 1u + (x ^ 0x9e3779b9u) * (x != 0); }
uint64_t rf_first_l(uint64_t x) { return 0x8000ull + x * 0x9e3779b97f4a7c15ull; }
uint64_t rf_second_l(uint64_t x) { return 3ull + (x ^ 0xdeadbeefcafef00dull) * (x != 0); }
static uint32_t rw(uint32_t x, unsigned c) { return (x >> c) | (x << (32 - c)); }
static uint64_t rl(uint64_t x, unsigned c) { return (x >> c) | (x << (64 - c)); }
int main(void) {
	uint64_t s = 0x9e3779b97f4a7c15ull;
	int bad = 0;
	if (n_twocalls_w(0) != 0x02000001u) { printf("MISMATCH n_twocalls_w(0) = %08x\n", n_twocalls_w(0)); bad = 1; }
	for (int k = 0; k < 4096; k++) {
		s = s * 6364136223846793005ull + 1442695040888963407ull;
		uint64_t X = s ^ (s >> 29);
		uint32_t x = (uint32_t)X, y = (uint32_t)(X >> 32), n = (uint32_t)(X >> 59);
		int32_t sx = (int32_t)x;
		int64_t sX = (int64_t)X;
#define CHK(e, v) if ((e) != (v)) { printf("MISMATCH %s x=%llx\n", #e, (unsigned long long)X); bad = 1; }
		CHK(p_or_w(x), rw(x, 7)); CHK(p_xor_w(x), rw(x, 13)); CHK(p_add_w(x), rw(x, 1)); CHK(p_copy_w(x), rw(x, 9));
		CHK(p_or_l(X), rl(X, 11)); CHK(p_xor_l(X), rl(X, 63)); CHK(p_add_l(X), rl(X, 32));
		CHK(n_sar_w(x), (uint32_t)(sx >> 7) | (x << 25));
		CHK(n_sar_l(X), (uint64_t)(sX >> 11) ^ (X << 53));
		CHK(n_sum_w(x), (x >> 7) | (x << 24));
		CHK(n_sum_l(X), (X >> 7) | (X << 25));
		CHK(n_zero_w(x), x);
		CHK(n_var_w(x, n), (x >> (n & 31)) | (x << ((32 - n) & 31)));
		CHK(n_diff_w(x, y), (x >> 7) | (y << 25));
		CHK(n_and_w(x), (x >> 7) & (x << 25));
		CHK(n_sub_w(x), (x >> 7) - (x << 25));
		CHK(n_same_w(x), x >> 16);
		CHK(p_call_w(x), rw(rf_first(x), 7));
		CHK(n_twocalls_w(x), (rf_first(x) >> 7) | (rf_second(x) << 25));
		CHK(n_twocalls_l(X), (rf_first_l(X) >> 11) ^ (rf_second_l(X) << 53));
	}
	puts(bad ? "ROTFUSE_BAD" : "ROTFUSE_OK");
	return bad;
}
