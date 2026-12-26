#include <stdio.h>
#include <stdint.h>
extern int64_t spill_l(int64_t);
extern uint32_t spill_w(uint32_t);
extern int64_t many_l(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t);
extern uint32_t many_w(uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t);
extern int64_t bigframe(int64_t);
extern int64_t user_alloc(int64_t, int64_t);
extern int64_t vsum(int64_t, ...);
extern int64_t dyn(int64_t, int64_t);
extern double fp_pair(double, double, float, float);
extern int64_t zero_slot_pair(int64_t, uint32_t);
extern uint64_t loaduw_pair(const uint32_t *, uint32_t, uint32_t);
extern int64_t heap_zero_desc(int64_t *, const int64_t *, int64_t);
extern uint64_t sort_overlap_neg(uint64_t, uint32_t, uint64_t);
extern int64_t heap_base_clobber(const int64_t *);
extern int64_t sort_reordered_pos(int64_t, int64_t, int64_t, int64_t);
int main(void) {
	int64_t A = 0x1234567;
	uint32_t W = 0x89abcdefu;
	int64_t l[8];
	uint32_t w[8];
	for (int k = 0; k < 8; k++) {
		l[k] = 3 + (int64_t)k * 1000003;
		w[k] = 0xfedcba98u + (uint32_t)k * 977u;
	}
	uint32_t hwords[2] = {0x90000001u, 0xfffffffeu};
	int64_t hdst[4] = {0x1111, 0x2222, 0x3333, 0x4444};
	int64_t hsrc[2] = {100, 1000};
	int64_t hres = heap_zero_desc(hdst, hsrc, 0x55aa);
	int64_t hok = (hdst[0] == 0 && hdst[1] == 0x55aa && hdst[2] == 0 && hdst[3] == 0) ? 1 : 0;
	int64_t htarget = 0x1234;
	int64_t hnode[2] = {0x9999, (int64_t)(uintptr_t)&htarget};
	printf("spill_l=%llx spill_w=%x many_l=%llx many_w=%x bigframe=%llx user_alloc=%llx vsum=%llx dyn=%llx fp_pair=%.2f zero_slot=%llx loaduw=%llx heap_zd=%lld:%lld sort_ov=%llx heap_bc=%llx sort_pos=%lld\n",
		(unsigned long long)spill_l(A), spill_w(W),
		(unsigned long long)many_l(l[0], l[1], l[2], l[3], l[4], l[5], l[6], l[7]),
		many_w(w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]),
		(unsigned long long)bigframe(A), (unsigned long long)user_alloc(A, 77),
		(unsigned long long)vsum(2, A, (int64_t)99), (unsigned long long)dyn(A, 64),
		fp_pair(1.5, 2.25, 0.5f, 0.75f),
		(unsigned long long)zero_slot_pair(0x100000000LL, 0x80000005u),
		(unsigned long long)loaduw_pair(hwords, 0x80000005u, 0xffffffffu),
		(long long)hres, (long long)hok,
		(unsigned long long)sort_overlap_neg(0x1122334455667788ULL, 0xaabbccddu, 0x0102030405060708ULL),
		(unsigned long long)heap_base_clobber(hnode),
		(long long)sort_reordered_pos(11, 22, 33, 44));
	return 0;
}
