/* Test-only: the race that `memory_barrier` exists for, on the C functions
 * themselves (the use counts of `SharedMap` are atomic and hide it). Two
 * threads each write their own word and then read the other's. With a barrier
 * between, they cannot both miss the other's write; without one they do, now
 * and then, on ARM64 and on x86. */
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#define YIELD() SwitchToThread()
#else
#include <sched.h>
#define YIELD() sched_yield()
#endif

#include <stdint.h>

void pion_fs_std_map_barrier(void);
void pion_fs_std_map_read(int64_t at, uint8_t *dst, int32_t len);
void pion_fs_std_map_write(int64_t at, const uint8_t *src, int32_t len);

#if defined(__GNUC__) || defined(__clang__)
#define SET(p, v) __atomic_store_n(p, v, __ATOMIC_SEQ_CST)
#define GET(p) __atomic_load_n(p, __ATOMIC_SEQ_CST)
#else
#define SET(p, v) ((void)InterlockedExchange((volatile long *)(p), v))
#define GET(p) InterlockedOr((volatile long *)(p), 0)
#endif

#define ROUNDS 20000

static int32_t started[2];
static uint8_t missed[2][ROUNDS];

/* One side (0 or 1) of ROUNDS rounds; both run at once. `mine` and `theirs`
 * are words of the mapping, zero at first. */
void pion_fs_test_barrier_side(int32_t side, int64_t mine, int64_t theirs) {
    for (int32_t k = 1; k <= ROUNDS; k++) {
        uint32_t v = (uint32_t)k, seen;
        SET(&started[side], k);
        for (int spins = 0; GET(&started[!side]) < k;) {
            if (++spins > 2000) YIELD();
        }
        pion_fs_std_map_write(mine, (const uint8_t *)&v, 4);
        pion_fs_std_map_barrier();
        pion_fs_std_map_read(theirs, (uint8_t *)&seen, 4);
        missed[side][k - 1] = seen != v;
    }
}

/* After both sides returned: the rounds in which both missed. Starts over. */
int32_t pion_fs_test_barrier_missed(void) {
    int32_t n = 0;
    for (int32_t k = 0; k < ROUNDS; k++) n += missed[0][k] && missed[1][k];
    started[0] = started[1] = 0;
    return n;
}
