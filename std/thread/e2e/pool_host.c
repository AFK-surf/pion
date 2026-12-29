/* C host driver for std/thread::Pool e2e tests (POSIX).
 * On Linux, linked with GNU ld --wrap=pthread_create and
 * --wrap=pion_thread_{pack,run,drop}_task to verify thread lifetimes, closure
 * token balance, and partial-start/blocking refusal under a thread budget.
 * On macOS, built normally for race/basic/rejected/reuse/exit-busy and with
 * -DREFUSE (overriding pthread_create to return EAGAIN) for refuse. */
#ifdef __linux__
#define _GNU_SOURCE
#endif
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int32_t pl_basic(int32_t n);
int32_t pl_rejected(int32_t n);
int32_t pl_race_round(int32_t cpu, int32_t blk, int32_t per, int32_t round);
int32_t pl_close_only(int32_t n, int32_t cpu);
int32_t pl_joined(int32_t n, int32_t cpu);
int32_t pl_forgotten(int32_t n, int32_t cpu);
int32_t pl_refused(int32_t cpu, int32_t blk, int32_t n);
int32_t pl_reuse(int32_t n, int32_t blk);
void pl_exit_busy(int32_t n);

#if defined(REFUSE)
int pthread_create(pthread_t *restrict t, const pthread_attr_t *restrict attr, void *(*run)(void *),
                   void *restrict arg) {
    (void)t, (void)attr, (void)run, (void)arg;
    return EAGAIN;
}
int main(void) {
    int32_t got = pl_refused(4, 4, 20);
    if (got != -2) {
        fprintf(stderr, "pool refuse: got %d, want -2\n", (int)got);
        return 1;
    }
    puts("pool refuse ok");
    return 0;
}
#else

#ifdef __linux__
/* Counts threads, and refuses them once `budget` is used up. */
static atomic_long budget = 1L << 40, created, alive, max_alive, packed, ran, dropped;
int __real_pthread_create(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);
int64_t __real_pion_thread_pack_task(void *slot);
void __real_pion_thread_run_task(int64_t t);
void __real_pion_thread_drop_task(int64_t t);
struct go { void *(*run)(void *); void *arg; };
static void *body(void *p) {
    struct go g = *(struct go *)p;
    free(p);
    void *r = g.run(g.arg);
    atomic_fetch_sub(&alive, 1);
    return r;
}
int __wrap_pthread_create(pthread_t *t, const pthread_attr_t *a, void *(*run)(void *), void *arg) {
    if (atomic_fetch_sub(&budget, 1) <= 0) return EAGAIN;
    struct go *g = malloc(sizeof *g);
    g->run = run; g->arg = arg;
    long now = atomic_fetch_add(&alive, 1) + 1, m = atomic_load(&max_alive);
    while (now > m && !atomic_compare_exchange_weak(&max_alive, &m, now)) {}
    atomic_fetch_add(&created, 1);
    int e = __real_pthread_create(t, a, body, g);
    if (e) { atomic_fetch_sub(&alive, 1); atomic_fetch_sub(&created, 1); free(g); }
    return e;
}
int64_t __wrap_pion_thread_pack_task(void *slot) { atomic_fetch_add(&packed, 1); return __real_pion_thread_pack_task(slot); }
void __wrap_pion_thread_run_task(int64_t t) { __real_pion_thread_run_task(t); atomic_fetch_add(&ran, 1); }
void __wrap_pion_thread_drop_task(int64_t t) { atomic_fetch_add(&dropped, 1); __real_pion_thread_drop_task(t); }

static void mem(const char *what) {
    FILE *f = fopen("/proc/self/status", "r");
    if (!f) return;
    char l[256];
    long vm = 0, rss = 0, th = 0;
    while (fgets(l, sizeof l, f)) {
        sscanf(l, "VmSize: %ld", &vm);
        sscanf(l, "VmRSS: %ld", &rss);
        sscanf(l, "Threads: %ld", &th);
    }
    fclose(f);
    printf("%s: VmSize=%ld MB VmRSS=%.1f MB kernel threads=%ld\n", what, vm / 1024, rss / 1024.0, th);
}
static void settle(long want) { for (int i = 0; i < 2000 && atomic_load(&alive) > want; i++) usleep(1000); usleep(20000); }
static int fin(const char *mode, int bad) {
    long p = packed, r = ran, d = dropped;
    printf("%s %s: threads created=%ld alive=%ld max=%ld tokens packed=%ld ran=%ld dropped=%ld%s\n",
           bad || p != r + d ? "BAD" : "ok",
           mode, (long)created, (long)alive, (long)max_alive, p, r, d,
           p == r + d ? "" : " TOKENS UNBALANCED");
    return bad || p != r + d;
}
#else
static int fin(const char *mode, int bad) {
    printf("%s %s\n", bad ? "BAD" : "ok", mode);
    return bad;
}
#endif

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    const char *m = argv[1];
    int32_t n = argc > 2 ? atoi(argv[2]) : 0, x = argc > 3 ? atoi(argv[3]) : 0;
    if (!strcmp(m, "basic")) {
        int32_t got = pl_basic(n), want = n * 2 + (n + 2) / 3 * 2;
        if (got != want) fprintf(stderr, "basic: got %d want %d\n", got, want);
#ifdef __linux__
        return fin(m, got != want || alive != 0);
#else
        return fin(m, got != want);
#endif
    }
    if (!strcmp(m, "rejected")) {
        int32_t got = pl_rejected(n);
#ifdef __linux__
        return fin(m, got != 2 * n || alive != 0);
#else
        return fin(m, got != 2 * n);
#endif
    }
    if (!strcmp(m, "race")) {
        int bad = 0;
#ifdef __linux__
        long d0 = 0, rounds_with_drop = 0;
#endif
        for (int32_t i = 0; i < n; i++) {
            int32_t cpu = 1 + i % 4, blk = 1 + i / 4 % 5;
#ifdef __linux__
            long c0 = created;
#endif
            int32_t diff = pl_race_round(cpu, blk, x, i);
            if (diff) { fprintf(stderr, "round %d: diff %d\n", i, diff); bad++; }
#ifdef __linux__
            if (alive != 0) { fprintf(stderr, "round %d: %ld threads outlive join\n", i, (long)alive); bad++; }
            if (created - c0 > cpu + blk + 8) { fprintf(stderr, "round %d: %ld threads\n", i, created - c0); bad++; }
            if (dropped != d0) { rounds_with_drop++; d0 = dropped; }
#endif
        }
#ifdef __linux__
        printf("rounds that dropped a packed token: %ld of %d\n", rounds_with_drop, n);
#endif
        return fin(m, bad);
    }
    if (!strcmp(m, "reuse")) {
        int32_t got = pl_reuse(n, x ? x : 8);
#ifdef __linux__
        return fin(m, got != n || alive != 0);
#else
        return fin(m, got != n);
#endif
    }
    if (!strcmp(m, "exit-busy")) {
        pl_exit_busy(n);
        return 3;
    }
#ifdef __linux__
    if (!strcmp(m, "close-only")) { mem("before"); pl_close_only(n, x); settle(0); mem("after close, no join"); return fin(m, 0); }
    if (!strcmp(m, "joined")) { mem("before"); pl_joined(n, x); settle(0); mem("after join"); return fin(m, alive != 0); }
    if (!strcmp(m, "forgotten")) { mem("before"); pl_forgotten(n, x); usleep(300000); mem("after pools were let go"); return fin(m, 0); }
    if (!strcmp(m, "refuse")) { /* refuse <threads allowed> <n> <cpu> <blk> */
        if (argc != 6) return 2;
        int32_t cpu = atoi(argv[4]), blk = atoi(argv[5]);
        budget = n;
        int32_t got = pl_refused(cpu, blk, x);
        int32_t want = n < cpu ? -2 : (n == cpu ? x * 10000 : x * 10000 + x);
        printf("allowed=%d cpu asked=%d blocking max=%d: got=%d want=%d\n", n, cpu, blk, (int)got, (int)want);
        return fin(m, got != want || alive != 0);
    }
#endif
    return 2;
}
#endif
