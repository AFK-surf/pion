#ifndef MC_COMMON_H
#define MC_COMMON_H

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifdef __GENMC__
/* The GenMC pthread header owns these types while the runtime also includes
 * glibc networking headers that would otherwise redeclare them. */
#define _BITS_PTHREADTYPES_COMMON_H 1
#define __have_pthread_attr_t 1
#endif
#include <assert.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifndef MC_MUTANT
#define MC_MUTANT 0
#endif

static _Thread_local uintptr_t mc_tp;
static inline uintptr_t pion_mc_tp_read(void) { return mc_tp; }

#ifdef __GENMC__
#include <genmc.h>
#define PION_MC_JITTER() ((void)0)
#define PION_MC_SPIN_ASSUME(cond) __VERIFIER_assume(cond)
#define mc_await(cond) __VERIFIER_assume(cond)

/* GenMC interprets these byte accesses, including dynamic-length zeroing and
 * copies, directly. Its libc stubs reject an actual memcpy/memset call. */
#define MC_TLS_LISTS 360u /* offsetof(PionSlabTLS, med_free) */
static void *mc_memset(void *dest, int value, size_t size) {
#ifdef MC_SLAB
    /* Slab metadata is zeroed field by field: GenMC matches a load only with
     * stores of its own address and size. All of it is 8-byte words but the
     * remote counts, which end the lists a thread exit clears. */
    if (!value && !(((uintptr_t)dest | size) & 7u)) {
        size_t words = size == MC_TLS_LISTS ? 2u * 18u : size / 8u;
        for (size_t i = 0; i < words; ++i) ((uint64_t *)dest)[i] = 0;
        for (size_t i = words * 2u; i < size / 4u; ++i) ((uint32_t *)dest)[i] = 0;
        return dest;
    }
#endif
    unsigned char *bytes = dest;
    for (size_t i = 0; i < size; ++i) bytes[i] = (unsigned char)value;
    return dest;
}
static void *mc_memcpy(void *dest, const void *src, size_t size) {
#ifdef MC_SLAB
    if (!(((uintptr_t)dest | (uintptr_t)src | size) & 7u)) {
        for (size_t i = 0; i < size / 8u; ++i) ((void **)dest)[i] = ((void *const *)src)[i];
        return dest;
    }
#endif
    unsigned char *bytes = dest;
    const unsigned char *input = src;
    for (size_t i = 0; i < size; ++i) bytes[i] = input[i];
    return dest;
}
#define memset mc_memset
#define memcpy mc_memcpy

/* GenMC's libc provides malloc/free. Preserve zeroing and realloc's copy
 * semantics using the runtime's existing allocator override interface. */
typedef union {
    max_align_t align;
    size_t size;
} McAllocation;

static void *mc_malloc(size_t size) {
    McAllocation *p = malloc(sizeof(*p) + size);
    if (!p) return NULL;
    p->size = size;
    return p + 1;
}
static void mc_free(void *ptr) {
    if (ptr) free((McAllocation *)ptr - 1);
}
static void *mc_calloc(size_t n, size_t size) {
    if (n && size > SIZE_MAX / n) return NULL;
    void *p = mc_malloc(n * size);
    if (p) memset(p, 0, n * size);
    return p;
}
static void *mc_realloc(void *ptr, size_t size) {
    void *p = mc_malloc(size);
    if (p && ptr) {
        size_t old = ((McAllocation *)ptr - 1)->size;
        memcpy(p, ptr, old < size ? old : size);
        mc_free(ptr);
    }
    return p;
}
#define PION_RT_MALLOC mc_malloc
#define PION_RT_CALLOC mc_calloc
#define PION_RT_REALLOC mc_realloc
#define PION_RT_FREE mc_free

/* GenMC's reduced libc headers omit these declarations. They are referenced
 * by core runtime entry points outside the modeled cases. */
#include <sys/types.h>
_Noreturn void abort(void);
int fputc(int, FILE *);
int fputs(const char *restrict, FILE *restrict);
int snprintf(char *restrict, size_t, const char *restrict, ...);
ssize_t getline(char **restrict, size_t *restrict, FILE *restrict);
double strtod(const char *restrict, char **restrict);
long long strtoll(const char *restrict, char **restrict, int);
unsigned long long strtoull(const char *restrict, char **restrict, int);
void qsort(void *, size_t, size_t, int (*)(const void *, const void *));

/* GenMC's C pthread header omits condition variables. Register a waiter
 * before releasing the caller's mutex. Each notification consumes one
 * registration (signal) or all registrations (broadcast). */
typedef struct McWaiter {
    struct McWaiter *next;
    _Atomic int ready;
} McWaiter;

typedef struct {
    pthread_mutex_t mu;
    McWaiter *head;
#ifdef MC_DRAIN
    _Atomic unsigned registrations;
#endif
} McCond;

static void mc_cv_init(McCond *cv) {
    assert(pthread_mutex_init(&cv->mu, NULL) == 0);
    cv->head = NULL;
#ifdef MC_DRAIN
    atomic_init(&cv->registrations, 0);
#endif
}
static void mc_cv_destroy(McCond *cv) {
    assert(!cv->head);
    assert(pthread_mutex_destroy(&cv->mu) == 0);
}
static void mc_cv_wait(McCond *cv, pthread_mutex_t *mu) {
    McWaiter waiter = {0};
    pthread_mutex_lock(&cv->mu);
    waiter.next = cv->head;
    cv->head = &waiter;
#ifdef MC_DRAIN
    atomic_fetch_add_explicit(&cv->registrations, 1, memory_order_release);
#endif
    pthread_mutex_unlock(&cv->mu);
    pthread_mutex_unlock(mu);
    while (!atomic_load_explicit(&waiter.ready, memory_order_acquire)) {}
    pthread_mutex_lock(mu);
}
static void mc_cv_wake(McCond *cv, int all) {
    pthread_mutex_lock(&cv->mu);
    do {
        McWaiter *waiter = cv->head;
        if (!waiter) break;
        cv->head = waiter->next;
        atomic_store_explicit(&waiter->ready, 1, memory_order_release);
    } while (all);
    pthread_mutex_unlock(&cv->mu);
}
#else
static unsigned mc_seed;
static _Thread_local unsigned mc_rng;
static _Atomic unsigned mc_arrived;
static unsigned mc_workers;

static void pion_mc_yield_jitter(void) {
    if (!mc_rng) mc_rng = (mc_seed + 1u) ^ (unsigned)mc_tp;
    mc_rng = mc_rng * 1664525u + 1013904223u;
    if (mc_rng >> 31) sched_yield();
}
#define PION_MC_JITTER() pion_mc_yield_jitter()
#define PION_MC_SPIN_ASSUME(cond) PION_MC_JITTER()
#define mc_await(cond) do { while (!(cond)) PION_MC_JITTER(); } while (0)
#endif

#ifdef MC_SLAB
/* Thread-owned slab pages over a static arena. Unmapping a page writes it, so
 * a read that is not ordered before the unmap is a data race. */
#include <sys/mman.h>
#include <unistd.h>
#define PION_SLAB_VM 1
#define PION_SLAB_SEG_ROOTS 1u /* One page: keep executions short. */
#define MC_CHUNK 65536u
static unsigned mc_unmapped;
#ifdef __GENMC__
/* The one page these models map is a heap object: GenMC tracks globals byte by
 * byte, so a static arena costs minutes, and any access after free() fails. */
static char *mc_page;
static void *mc_mmap(void) {
    assert(!mc_page);
    uint64_t *page = aligned_alloc(MC_CHUNK, MC_CHUNK);
    for (size_t i = 0; i < 6u; ++i) if (i != 3u) page[i] = 0;
    for (size_t i = 12; i < 16u; ++i) ((uint16_t *)page)[i] = 0; /* capacity .. advised_mask */
    mc_page = (char *)page;
    return page;
}
static int mc_munmap(void *addr, size_t len) {
    /* pion_slab_map_page trims the spare last chunk off its mapping. */
    if ((char *)addr != mc_page) return 0;
    assert(len == MC_CHUNK);
    free(addr);
    ++mc_unmapped;
    return 0;
}
#else
static char mc_arena[34u * MC_CHUNK];
static uintptr_t mc_base(void) { return ((uintptr_t)mc_arena + MC_CHUNK - 1u) & ~(uintptr_t)(MC_CHUNK - 1u); }
static void *mc_mmap(void) { return (void *)mc_base(); }
static int mc_munmap(void *addr, size_t len) {
    if ((uintptr_t)addr - mc_base() >= 32u * MC_CHUNK) return 0;
    for (; len; len -= MC_CHUNK, addr = (char *)addr + MC_CHUNK) {
        *(void **)addr = NULL;
        ((uint16_t *)addr)[12] = 0;
        ((uint16_t *)addr)[14] = 0;
        ++mc_unmapped;
    }
    return 0;
}
#endif
#define mmap(addr, len, prot, flags, fd, off) mc_mmap()
#define munmap(addr, len) mc_munmap(addr, len)
#define madvise(addr, len, advice) 0
#define sysconf(name) 4096L
#endif

#include "../../runtime/pion_rt.c"
#ifdef MC_SLAB
_Static_assert(offsetof(PionSlabPage, next) == 0 && offsetof(PionSlabPage, capacity) == 24 &&
               offsetof(PionSlabPage, free_cls) == 28, "mc_munmap writes these fields");
#ifdef __GENMC__
_Static_assert(offsetof(PionSlabTLS, remote_count) == 288 && offsetof(PionSlabTLS, med_free) == MC_TLS_LISTS,
               "mc_memset clears these fields");
#endif
#endif

static void mc_setup(void) {
#ifndef __GENMC__
    const char *seed = getenv("MC_SEED");
    mc_seed = seed ? (unsigned)strtoul(seed, NULL, 10) : 0;
#endif
    mc_tp = 64u;
}

static pthread_t mc_start(void *(*fn)(void *), uintptr_t id) {
    pthread_t thread;
    assert(pthread_create(&thread, NULL, fn, (void *)id) == 0);
    return thread;
}

static void mc_join(pthread_t thread) {
    assert(pthread_join(thread, NULL) == 0);
}

static void mc_phase_threads(unsigned count) {
#ifndef __GENMC__
    atomic_store_explicit(&mc_arrived, 0, memory_order_relaxed);
    mc_workers = count;
#else
    (void)count;
#endif
}

static void mc_worker(uintptr_t id) {
    /* Distinct live pointers with identical TP-cache hashes. */
    mc_tp = 64u + (id << 18);
#ifndef __GENMC__
    if (mc_workers) {
        atomic_fetch_add_explicit(&mc_arrived, 1, memory_order_acq_rel);
        while (atomic_load_explicit(&mc_arrived, memory_order_acquire) < mc_workers) sched_yield();
    }
#endif
    PION_MC_JITTER();
}

static void mc_thread_cleanup(void) {
#ifdef __GENMC__
    /* The model has no pthread-key destructors. Run the real callback. */
    if (pion_mc_tls) {
        if (tls_state.ed) pion_thread_exit(tls_state.ed);
        mc_free(pion_mc_tls);
        pion_mc_tls = NULL;
    }
#endif
}

#endif
